import Foundation

/// Read-only comparisons of metadata observations, never producer attribution.
enum StorageComparison {
    static func sharedSummary(detailed: [StorageSnapshot], hourly: [StorageSnapshot],
                              broad: [StorageSnapshot], events: [DiskTrendEvent]) -> String {
        var lines = ["共有用容量診断（容量はバイト）", "増減イベント \(events.count) 件"]
        for event in events.suffix(30) {
            lines.append("空き容量 \(event.freeBeforeBytes) → \(event.freeAfterBytes)")
        }
        for (label, snapshots, allocatedOnly) in [("詳細", detailed, false), ("毎時", hourly, false), ("追加", broad, true)] {
            lines.append("\(label)標本 \(snapshots.count) 件")
            if let latest = snapshots.max(by: { $0.timestamp < $1.timestamp }) {
                lines.append("最新標本の空き容量 \(latest.freeBytes)")
                if let swap = latest.swapUsedBytes { lines.append("スワップ使用量 \(swap)") }
                for (index, measurement) in latest.measurements.enumerated() {
                    if measurement.state == .unavailable || measurement.state == .absent {
                        lines.append("領域 \(index + 1): 未取得")
                    } else {
                        let availability = measurement.complete ? "完了" : "一部取得"
                        let allocated = "領域 \(index + 1): \(availability)、割当 \(measurement.allocatedBytes)"
                        lines.append(allocatedOnly ? allocated : allocated + "、論理 \(measurement.logicalBytes)")
                    }
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    struct Delta {
        let name: String
        let path: String
        let owner: String
        let allocatedBytes: Int64
        let logicalBytes: Int64
        let entries: Int
    }
    struct Result {
        let deltas: [Delta]
        let exclusions: [String]
        let stableScope: Bool
        let freeDeltaBytes: Int64
        let swapDeltaBytes: Int64?
        let allocatedDeltaBytes: Int64
        let logicalDeltaBytes: Int64
        let entryDelta: Int
        // Swap is intentionally NOT added: it is a separate system metric and
        // may overlap a configured root. Positive means unexplained free growth.
        var unexplainedFreeDeltaBytes: Int64? { stableScope ? freeDeltaBytes + allocatedDeltaBytes : nil }
    }

    static func compare(before: StorageSnapshot, after: StorageSnapshot, allocatedOnly: Bool = false) -> Result {
        let left = Dictionary(grouping: before.measurements, by: \.path)
        let right = Dictionary(grouping: after.measurements, by: \.path)
        var deltas: [Delta] = []
        var exclusions: [String] = []
        for path in Set(left.keys).union(right.keys).sorted() {
            guard let a = left[path] else { exclusions.append("新規対象（以前は未計測）: \(path)"); continue }
            guard let b = right[path] else { exclusions.append("対象消失（削除とは断定不可）: \(path)"); continue }
            guard a.count == 1, b.count == 1 else { exclusions.append("重複pathで比較不可: \(path)"); continue }
            let old = a[0], new = b[0]
            guard old.owner == new.owner, !old.owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                exclusions.append("所有記載変更/不明: \(path) [\(old.owner) → \(new.owner)]"); continue
            }
            guard old.excludedChildPrefixes == new.excludedChildPrefixes else {
                exclusions.append("診断対象の設定変更: \(path)")
                continue
            }
            if old.complete && old.state != .absent && new.state == .absent {
                exclusions.append("既知領域が不存在（ENOENT）: \(path) / 直前割当 \(signed(old.allocatedBytes))。回収量とは断定できず、容量差には加算しません。")
                continue
            }
            guard old.complete, new.complete else {
                exclusions.append("未完了: \(path) [前: \(old.reason ?? (old.complete ? "完了" : "理由不明")) / 後: \(new.reason ?? (new.complete ? "完了" : "理由不明"))]"); continue
            }
            guard old.rootIdentity == new.rootIdentity else {
                exclusions.append("対象実体変更または片側の識別情報なし: \(path)")
                continue
            }
            deltas.append(Delta(name: new.name, path: path, owner: new.owner,
                                allocatedBytes: new.allocatedBytes - old.allocatedBytes,
                                logicalBytes: new.logicalBytes - old.logicalBytes, entries: new.entries - old.entries))
        }
        // Ordered roots and discovery notes are the available scope evidence.
        // Changed order can redistribute globally deduplicated hardlink counts.
        let sameOrder = before.measurements.map { [$0.path, $0.owner] } == after.measurements.map { [$0.path, $0.owner] }
        let stable = !allocatedOnly && exclusions.isEmpty && sameOrder && !deltas.isEmpty
            && before.discoveryNotes == after.discoveryNotes
            && before.measurements.allSatisfy { $0.rootIdentity != nil }
        return Result(deltas: deltas, exclusions: exclusions, stableScope: stable,
                      freeDeltaBytes: after.freeBytes - before.freeBytes,
                      swapDeltaBytes: before.swapUsedBytes.flatMap { old in after.swapUsedBytes.map { $0 - old } },
                      allocatedDeltaBytes: allocatedOnly ? 0 : deltas.reduce(0) { $0 + $1.allocatedBytes },
                      logicalDeltaBytes: allocatedOnly ? 0 : deltas.reduce(0) { $0 + $1.logicalBytes },
                      entryDelta: allocatedOnly ? 0 : deltas.reduce(0) { $0 + $1.entries })
    }

    static func report(detailed: [StorageSnapshot], hourly: [StorageSnapshot], events: [DiskTrendEvent], now: Date = Date(), timeZone: TimeZone = .current, allocatedOnly: Bool = false) -> String {
        // Detailed wins duplicate timestamps; future or backwards scans are invalid.
        var indexed: [Date: StorageSnapshot] = [:]
        for sample in hourly + detailed where sample.timestamp <= now && sample.finishedAt >= sample.timestamp {
            indexed[sample.timestamp] = sample
        }
        let samples = indexed.values.sorted { $0.timestamp < $1.timestamp }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy年MM月dd日 HH:mm:ss.SSS 'UTC'XXX"
        func stamp(_ date: Date) -> String { formatter.string(from: date) }
        var lines = ["領域容量の増減比較",
                     "符号は後−前。容量はGiB（1 GiB = 1,073,741,824 bytes）、括弧内は正確なbytes。割当容量は回収可能量ではありません。未計測を0に補完しません。",
                     allocatedOnly
                         ? "領域ごとの割当容量のみ。独立計測のため領域間の合計や残差は算出しません。"
                         : "同一path/所有記載・両端完了のみ比較。hardlinkは全対象で重複排除されるため領域間の配賦が移る場合があります。",
                     "非原子的な走査です。プロセス・生成元の原因断定はできません。swapは別指標で、領域合計に加算しません。"]
        guard let latest = samples.last else { return (lines + ["比較可能な領域ログなし"]).joined(separator: "\n") }
        lines.append("最新標本の経過: \(seconds(now.timeIntervalSince(latest.timestamp)))秒")
        if !allocatedOnly {
            lines.append("\n【最新の一時容量観測】")
            if let transient = latest.transient {
                let memory = transient.memory
                lines.append("システム取得時刻: \(stamp(memory.timestamp)); boot時刻: \(memory.bootTime.map { stamp($0) } ?? "不明")")
                lines.append("swap使用量: \(memory.swapUsedBytes.map(signed) ?? "不明"); swap確保枠: \(memory.swapTotalBytes.map(signed) ?? "不明")")
                lines.append(contentsOf: memory.notes.map { clipped("\($0.probe): \($0.status) \($0.detail)") })
                lines.append("ユーザー専用一時領域: \(transient.userTempPath.map(clipped) ?? "不明")")
                let deleted = transient.deletedOpenFiles
                lines.append("削除済みopen file 取得時刻: \(stamp(deleted.timestamp)); UID \(deleted.uid); 完全取得: \(deleted.complete ? "はい" : "いいえ")")
                lines.append("削除済みopen file 論理量: \(deleted.complete ? (deleted.logicalBytes.map(signed) ?? "不明") : "不明（部分標本）"); inode数: \(deleted.complete ? (deleted.fileCount.map(String.init) ?? "不明") : "不明")")
                lines.append("以下の共有inode参照は容量のプロセス別所有を意味しません。論理量・swap確保枠は物理容量差や領域合計へ加算しません。")
                for file in deleted.files.prefix(10) {
                    let refs = file.references.prefix(10).map { "PID \($0.pid) \(clipped($0.command))" }.joined(separator: ", ")
                    lines.append("  inode \(file.inode) device \(clipped(file.device)): 論理 \(signed(file.logicalBytes)); 参照 \(refs)")
                }
                lines.append(contentsOf: (deleted.notes + transient.notes).prefix(30).map(clipped))
            } else { lines.append("一時容量観測は未取得（旧形式ログを含む）。boot・swap確保枠・削除済みopen fileは不明。") }
        }
        func section(_ title: String, start: Date, end: Date, before: StorageSnapshot?, after: StorageSnapshot?) {
            lines.append("\n【\(title)】要求時刻 \(stamp(start)) → \(stamp(end))")
            guard let before, let after, before.timestamp < after.timestamp else {
                lines.append("比較不能: 要求区間を挟む異なる2標本がありません（保存期限・計測停止・初回計測など）。")
                return
            }
            lines.append("実標本 \(stamp(before.timestamp)) → \(stamp(after.timestamp)) / 間隔 \(seconds(after.timestamp.timeIntervalSince(before.timestamp)))秒")
            lines.append("要求との差: 開始 \(seconds(before.timestamp.timeIntervalSince(start)))秒 / 終了 \(seconds(after.timestamp.timeIntervalSince(end)))秒。時刻ずれが大きい場合、区間外の変化を含みます。")
            lines.append("走査終了 \(stamp(before.finishedAt)) → \(stamp(after.finishedAt))（走査時間 \(seconds(before.finishedAt.timeIntervalSince(before.timestamp)))/\(seconds(after.finishedAt.timeIntervalSince(after.timestamp)))秒）")
            let result = compare(before: before, after: after, allocatedOnly: allocatedOnly)
            if !allocatedOnly {
                lines.append("空き容量変化: \(signed(result.freeDeltaBytes)); swap使用量変化: \(result.swapDeltaBytes.map(signed) ?? "未計測")")
                let oldMemory = before.transient?.memory, newMemory = after.transient?.memory
                let swapTotalDelta = oldMemory?.swapTotalBytes.flatMap { old in newMemory?.swapTotalBytes.map { $0 - old } }
                lines.append("swap確保枠変化: \(swapTotalDelta.map(signed) ?? "不明")（物理割当・回収量とは異なる別指標）")
                if let oldBoot = oldMemory?.bootTime, let newBoot = newMemory?.bootTime {
                    lines.append("boot時刻: \(stamp(oldBoot)) → \(stamp(newBoot)); 再起動差: \(abs(newBoot.timeIntervalSince(oldBoot)) > 1 ? "あり" : "なし")")
                } else { lines.append("再起動差: 不明（両端のboot時刻が必要）") }
                if let old = before.transient?.deletedOpenFiles, let new = after.transient?.deletedOpenFiles,
                   old.uid == new.uid, old.complete, new.complete, let a = old.logicalBytes, let b = new.logicalBytes {
                    lines.append("削除済みopen file 論理量変化: \(signed(b - a)); UID \(new.uid)。物理容量差には加算しません。")
                } else { lines.append("削除済みopen file 論理量変化: 不明（同UID・両端完全取得が必要）") }
                lines.append("比較可能な全\(result.deltas.count)領域の合計: 割当 \(signed(result.allocatedDeltaBytes)) / 論理 \(signed(result.logicalDeltaBytes)) / entry \(result.entryDelta)")
                if let residual = result.unexplainedFreeDeltaBytes {
                    lines.append("領域割当変化で説明できない空き容量差（空き変化＋割当変化）: \(signed(residual))。同じ計測範囲の近似値で、swap・対象外・APFS共有・走査時差等を含みます。")
                } else {
                    lines.append("説明できない差: 算出しません。対象実体・順序・探索情報または計測の完全性により共通hardlink集計範囲の安定を確認できません。合計も参考値です。")
                }
            }
            func row(_ delta: Delta) -> String {
                let allocated = "  \(clipped(delta.name)): 割当 \(signed(delta.allocatedBytes))"
                let other = allocatedOnly ? "" : ", 論理 \(signed(delta.logicalBytes)), entry \(delta.entries)"
                return allocated + other + " | \(clipped(delta.path)) | \(clipped(delta.owner))"
            }
            for increasing in [true, false] {
                let ranked = result.deltas.filter { increasing ? $0.allocatedBytes > 0 : $0.allocatedBytes < 0 }.sorted {
                    $0.allocatedBytes == $1.allocatedBytes ? $0.path < $1.path : (increasing ? $0.allocatedBytes > $1.allocatedBytes : $0.allocatedBytes < $1.allocatedBytes)
                }
                lines.append("割当\(increasing ? "増加" : "減少") 上位10件（全\(ranked.count)件）")
                lines.append(contentsOf: ranked.prefix(10).map(row))
            }
            if !allocatedOnly {
                let other = result.deltas.filter { $0.allocatedBytes == 0 && ($0.logicalBytes != 0 || $0.entries != 0) }.sorted {
                    if $0.logicalBytes.magnitude != $1.logicalBytes.magnitude { return $0.logicalBytes.magnitude > $1.logicalBytes.magnitude }
                    if $0.entries.magnitude != $1.entries.magnitude { return $0.entries.magnitude > $1.entries.magnitude }
                    return $0.path < $1.path
                }
                if !other.isEmpty {
                    lines.append("割当変化なし・論理/entry変化 上位5件（全\(other.count)件）")
                    lines.append(contentsOf: other.prefix(5).map(row))
                }
            }
            lines.append("比較除外 \(result.exclusions.count)件（先頭20件）")
            lines.append(contentsOf: result.exclusions.prefix(20).map { clipped($0) })
        }
        section("直近", start: samples.dropLast().last?.timestamp ?? latest.timestamp, end: latest.timestamp,
                before: samples.dropLast().last, after: latest)
        for (name, interval) in [("24時間", 86_400.0), ("7日", 604_800.0)] {
            let start = latest.timestamp.addingTimeInterval(-interval)
            section(name, start: start, end: latest.timestamp, before: samples.last { $0.timestamp <= start }, after: latest)
        }
        for event in events.filter({ $0.observedAt <= now }).sorted(by: { $0.observedAt > $1.observedAt }).prefix(10) {
            section("空き\(event.effectiveDirection == .increase ? "増加" : "減少")イベント \(clipped(event.rule))", start: event.startedAt, end: event.observedAt,
                    before: samples.last { $0.timestamp <= event.startedAt }, after: samples.first { $0.timestamp >= event.observedAt })
            lines.append("イベントの再起動差: \(event.crossedBoot.map { $0 ? "あり" : "なし" } ?? "不明")")
            lines.append("イベント自身の空き変化: \(signed(event.freeAfterBytes - event.freeBeforeBytes)) / 観測gap \(seconds(event.observationGapSeconds))秒。領域標本との時刻差により直接一致しない場合があります。")
        }
        return lines.joined(separator: "\n")
    }
    private static func signed(_ bytes: Int64) -> String {
        let exact = bytes > 0 ? "+\(bytes)" : "\(bytes)"
        return String(format: "%+.2f GiB", Double(bytes) / 1_073_741_824) + " (\(exact) bytes)"
    }
    private static func seconds(_ value: TimeInterval) -> String { String(format: "%+.0f", value) }
    private static func clipped(_ text: String) -> String { String(text.replacingOccurrences(of: "\n", with: " ").prefix(512)) }
}
