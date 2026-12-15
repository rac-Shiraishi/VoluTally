import Darwin
import XCTest
@testable import MacStorageMonitor

final class StorageComparisonTests: XCTestCase {
    private func measurement(_ path: String, _ bytes: Int64, owner: String = "fixture", complete: Bool = true) -> StorageMeasurement {
        StorageMeasurement(name: path, path: path, owner: owner, allocatedBytes: bytes, logicalBytes: bytes * 2, entries: Int(bytes), complete: complete, rootIdentity: StorageRootIdentity(stat()))
    }
    private func snapshot(_ time: Double, _ items: [StorageMeasurement], free: Int64 = 1000, swap: Int64? = 10) -> StorageSnapshot {
        StorageSnapshot(timestamp: Date(timeIntervalSince1970: time), finishedAt: Date(timeIntervalSince1970: time + 1), freeBytes: free, swapUsedBytes: swap, measurements: items, discoveryNotes: [])
    }
    func testBothDirectionsAggregateAndSwapNotDoubleAdded() {
        let result = StorageComparison.compare(before: snapshot(0, [measurement("/a", 100), measurement("/b", 50)]),
                                               after: snapshot(10, [measurement("/a", 160), measurement("/b", 30)], free: 950, swap: 20))
        XCTAssertEqual(result.deltas.map(\.allocatedBytes), [60, -20])
        XCTAssertEqual(result.allocatedDeltaBytes, 40)
        XCTAssertEqual(result.logicalDeltaBytes, 80)
        XCTAssertEqual(result.entryDelta, 40)
        XCTAssertEqual(result.swapDeltaBytes, 10)
        XCTAssertEqual(result.unexplainedFreeDeltaBytes, -10)
    }
    func testLegacyMeasurementsRemainReadableWithoutClaimingStableScope() {
        var legacy = measurement("/a", 50)
        legacy.rootIdentity = nil
        var grown = legacy
        grown.allocatedBytes = 75
        let result = StorageComparison.compare(before: snapshot(0, [legacy]), after: snapshot(10, [grown]))
        XCTAssertEqual(result.deltas.map(\.allocatedBytes), [25])
        XCTAssertFalse(result.stableScope)
        XCTAssertNil(result.unexplainedFreeDeltaBytes)
    }

    func testAdditionalDiagnosticReportsOnlyPerRootAllocation() {
        let samples = [snapshot(0, [measurement("/a", 50)]), snapshot(10, [measurement("/a", 75)])]
        let report = StorageComparison.report(detailed: samples, hourly: [], events: [],
                                              now: Date(timeIntervalSince1970: 11), allocatedOnly: true)
        XCTAssertTrue(report.contains("  /a: 割当 +0.00 GiB (+25 bytes)"))
        XCTAssertFalse(report.contains("比較可能な全"))
        XCTAssertFalse(report.contains(", 論理"))
        XCTAssertFalse(report.contains("説明できない空き容量差"))
        let summary = StorageComparison.sharedSummary(detailed: [], hourly: [], broad: samples, events: [])
        XCTAssertTrue(summary.contains("割当 75"))
        XCTAssertFalse(summary.contains("論理"))
    }

    func testMissingIncompleteAndOwnerChangesNeverBecomeZero() {
        let result = StorageComparison.compare(before: snapshot(0, [measurement("/gone", 100), measurement("/owner", 30), measurement("/partial", 20)]),
                                               after: snapshot(10, [measurement("/new", 200), measurement("/owner", 40, owner: "other"), measurement("/partial", 50, complete: false)]))
        XCTAssertTrue(result.deltas.isEmpty)
        XCTAssertEqual(result.exclusions.count, 4)
        XCTAssertNil(result.unexplainedFreeDeltaBytes)
    }
    func testChangedRootOrderAndDiscoveryDisableResidual() {
        let a = measurement("/a", 10), b = measurement("/b", 20)
        let original = snapshot(0, [a, b])
        XCTAssertFalse(StorageComparison.compare(before: original, after: snapshot(10, [b, a])).stableScope)
        var changed = snapshot(10, [a, b]); changed.discoveryNotes = ["worktree discovery failed"]
        XCTAssertFalse(StorageComparison.compare(before: original, after: changed).stableScope)
    }
    func testDuplicatePathsAndMissingSwapAreExplicit() {
        let a = measurement("/a", 10)
        let result = StorageComparison.compare(before: snapshot(0, [a, a], swap: nil), after: snapshot(10, [a]))
        XCTAssertTrue(result.deltas.isEmpty)
        XCTAssertNil(result.swapDeltaBytes)
        XCTAssertEqual(result.exclusions.count, 1)
    }
    func testLongHistoryAndEventUseHourlyAndExposeMisalignment() {
        let day = 86_400.0
        let first = snapshot(0, [measurement("/a", 10)])
        let mid = snapshot(day, [measurement("/a", 20)])
        let last = snapshot(8 * day, [measurement("/a", 40)])
        let event = DiskTrendEvent(id: UUID(), rule: "fixture", startedAt: Date(timeIntervalSince1970: 100), observedAt: Date(timeIntervalSince1970: day - 100), freeBeforeBytes: 2000, freeAfterBytes: 1000, observationGapSeconds: 60)
        let report = StorageComparison.report(detailed: [last], hourly: [first, mid], events: [event], now: Date(timeIntervalSince1970: 8 * day + 1), timeZone: TimeZone(secondsFromGMT: 9 * 3600)!)
        XCTAssertTrue(report.contains("【7日】"))
        XCTAssertTrue(report.contains("【空き減少イベント fixture】"))
        XCTAssertTrue(report.contains("開始 -100秒 / 終了 +100秒"))
        XCTAssertTrue(report.contains("実標本 1970年01月01日 09:00:00.000 UTC+09:00 → 1970年01月02日 09:00:00.000 UTC+09:00"))
    }
    func testNoPreviousHistoryDoesNotPretendDailyComparison() {
        let report = StorageComparison.report(detailed: [snapshot(100, [])], hourly: [], events: [], now: Date(timeIntervalSince1970: 101))
        XCTAssertEqual(report.components(separatedBy: "比較不能:").count - 1, 3)
    }
    func testReadableGiBAndLogicalOnlyChangeAppearsOnce() {
        let base = measurement("/large", 20 * 1_073_741_824)
        let grown = measurement("/large", 30 * 1_073_741_824)
        var logical = measurement("/logical", 0)
        logical.logicalBytes = 4096
        logical.entries = 2
        let report = StorageComparison.report(detailed: [snapshot(0, [base, measurement("/logical", 0)]), snapshot(10, [grown, logical])], hourly: [], events: [], now: Date(timeIntervalSince1970: 11))
        XCTAssertTrue(report.contains("+10.00 GiB (+10737418240 bytes)"))
        XCTAssertTrue(report.contains("割当変化なし・論理/entry変化 上位5件（全1件）"))
        XCTAssertEqual(report.components(separatedBy: "  /logical:").count - 1, 1)
        XCTAssertFalse(report.contains("論理増加 上位10件"))
    }
    func testRankLimitDoesNotLimitAggregates() {
        let before = (0..<15).map { measurement("/\($0)", 1) }
        let after = (0..<15).map { measurement("/\($0)", 2) }
        XCTAssertEqual(StorageComparison.compare(before: snapshot(0, before), after: snapshot(10, after)).allocatedDeltaBytes, 15)
        let report = StorageComparison.report(detailed: [snapshot(0, before), snapshot(10, after)], hourly: [], events: [], now: Date(timeIntervalSince1970: 11))
        XCTAssertTrue(report.contains("上位10件（全15件）"))
        XCTAssertTrue(report.contains("比較可能な全15領域の合計: 割当 +0.00 GiB (+15 bytes)"))
    }
    private func withTransient(_ snapshot: StorageSnapshot, boot: Double?, total: Int64 = 100, deleted: Int64 = 50, uid: UInt32 = 501, complete: Bool = true) -> StorageSnapshot {
        var value = snapshot
        value.transient = .init(memory: .init(timestamp: snapshot.timestamp, bootTime: boot.map(Date.init(timeIntervalSince1970:)), swapTotalBytes: total, swapUsedBytes: snapshot.swapUsedBytes, notes: []),
                                deletedOpenFiles: .init(timestamp: snapshot.timestamp, uid: uid, complete: complete, logicalBytes: deleted, fileCount: 1,
                                                       files: [.init(device: "1", inode: 2, logicalBytes: deleted, references: [.init(pid: 123, command: "fixture-process")])], notes: ["fixture-note"]), userTempPath: "/private/var/folders/test/T", notes: [])
        return value
    }
    func testTransientLatestAndDeltasStayOutsidePhysicalAccounting() {
        let before = withTransient(snapshot(0, [measurement("/a", 100)]), boot: -100, total: 100, deleted: 50)
        let after = withTransient(snapshot(10, [measurement("/a", 90)], free: 1010), boot: 5, total: 0, deleted: 0)
        let report = StorageComparison.report(detailed: [before, after], hourly: [], events: [], now: Date(timeIntervalSince1970: 11))
        XCTAssertTrue(report.contains("swap確保枠変化: -0.00 GiB (-100 bytes)"))
        XCTAssertTrue(report.contains("論理量変化: -0.00 GiB (-50 bytes)"))
        XCTAssertTrue(report.contains("再起動差: あり"))
        XCTAssertTrue(report.contains("UID 501; 完全取得: はい"))
        XCTAssertTrue(report.contains("PID 123 fixture-process"))
        XCTAssertTrue(report.contains("fixture-note"))
        XCTAssertEqual(StorageComparison.compare(before: before, after: after).unexplainedFreeDeltaBytes, 0)
    }
    func testUnknownAndUIDMismatchNeverProduceDeletedDelta() {
        let before = withTransient(snapshot(0, []), boot: nil)
        for after in [withTransient(snapshot(10, []), boot: 5, uid: 502), withTransient(snapshot(10, []), boot: 5, complete: false)] {
            let report = StorageComparison.report(detailed: [before, after], hourly: [], events: [], now: Date(timeIntervalSince1970: 11))
            XCTAssertTrue(report.contains("論理量変化: 不明"))
            XCTAssertTrue(report.contains("再起動差: 不明"))
            XCTAssertFalse(report.contains("論理量変化: +"))
        }
    }
    func testConfirmedAbsenceReportsPriorAllocationWithoutCountingReclaim() {
        var absent = measurement("/known", 0, complete: false); absent.state = .absent
        let before = snapshot(0, [measurement("/known", 4096)])
        let after = snapshot(10, [absent])
        let result = StorageComparison.compare(before: before, after: after)
        XCTAssertTrue(result.deltas.isEmpty); XCTAssertNil(result.unexplainedFreeDeltaBytes)
        XCTAssertTrue(result.exclusions.first?.contains("直前割当 +0.00 GiB (+4096 bytes)") == true)
        XCTAssertTrue(result.exclusions.first?.contains("回収量とは断定できず") == true)
        absent.state = .unavailable
        XCTAssertFalse(StorageComparison.compare(before: before, after: snapshot(10, [absent])).exclusions.joined().contains("既知領域が不存在"))
    }
    func testIncreaseEventAndLegacyUnknownBootDisplay() {
        let event = DiskTrendEvent(id: UUID(), rule: "gain", startedAt: Date(timeIntervalSince1970: 0), observedAt: Date(timeIntervalSince1970: 10), freeBeforeBytes: 100, freeAfterBytes: 200, observationGapSeconds: 10, direction: .increase, bootTimeBefore: Date(timeIntervalSince1970: -100), bootTimeAfter: Date(timeIntervalSince1970: 5))
        let report = StorageComparison.report(detailed: [snapshot(0, []), snapshot(10, [])], hourly: [], events: [event], now: Date(timeIntervalSince1970: 11))
        XCTAssertTrue(report.contains("【空き増加イベント gain】"))
        XCTAssertTrue(report.contains("イベントの再起動差: あり"))
        XCTAssertTrue(report.contains("一時容量観測は未取得"))
    }
}
