import XCTest
@testable import MacStorageMonitor

final class LogRetentionTests: XCTestCase {
    struct Entry: Codable {
        let timestamp: Date
        let value: String

        enum CodingKeys: String, CodingKey {
            case timestamp, value, finishedAt, freeBytes, measurements, discoveryNotes
            case id, rule, startedAt, endedAt, observedAt, freeBeforeBytes, freeAfterBytes
            case observationGapSeconds, sampleCount, cacheDeltas
        }

        init(timestamp: Date, value: String) {
            self.timestamp = timestamp
            self.value = value
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            timestamp = try fields.decode(Date.self, forKey: .timestamp)
            value = try fields.decode(String.self, forKey: .value)
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            for key in [CodingKeys.timestamp, .finishedAt, .startedAt, .endedAt, .observedAt] {
                try fields.encode(timestamp, forKey: key)
            }
            try fields.encode(value, forKey: .value)
            try fields.encode("fixture", forKey: .rule)
            try fields.encode(UUID(), forKey: .id)
            for key in [CodingKeys.freeBytes, .freeBeforeBytes, .freeAfterBytes, .observationGapSeconds, .sampleCount] {
                try fields.encode(0, forKey: key)
            }
            for key in [CodingKeys.measurements, .discoveryNotes, .cacheDeltas] {
                try fields.encode([String](), forKey: key)
            }
        }
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func fixture(_ body: (URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp/monitor-retention-tests").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }
    private func write(_ entries: [Entry], _ url: URL) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(entries).write(to: url)
    }
    func testExpiryTriesOtherFilesAndRetriesAfterReplacementFailure() throws {
        try fixture { root in
            let first = root.appendingPathComponent("storage-snapshots.json")
            let second = root.appendingPathComponent("broad-storage-snapshots.json")
            let entries = [Entry(timestamp: now.addingTimeInterval(-8 * 86400), value: "old"),
                           Entry(timestamp: now, value: "retained")]
            try write(entries, first)
            try write(entries, second)
            let original = try Data(contentsOf: first)
            let failing = RetainedLogs(root: root, atomicWrite: { data, url in
                if url == first { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: url, options: .atomic)
            })
            XCTAssertThrowsError(try failing.maintain(now: now, force: true))
            XCTAssertEqual(try Data(contentsOf: first), original)
            XCTAssertEqual(try failing.load(Entry.self, from: second).map(\.value), ["retained"])

            let recovered = RetainedLogs(root: root)
            try recovered.maintain(now: now, force: true)
            XCTAssertEqual(try recovered.load(Entry.self, from: first).map(\.value), ["retained"])
        }
    }

    func testLegacyModesAndUnknownCapacityRecordsArePreserved() throws {
        try fixture { root in
            let sample = root.appendingPathComponent("capacity-samples.jsonl")
            let date = ISO8601DateFormatter().string(from: now.addingTimeInterval(-40 * 86400))
            let unknown = Data("{\"ts\":\"\(date)\",\"future_format\":true}\n".utf8)
            try unknown.write(to: sample)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sample.path)
            let store = RetainedLogs(root: root)
            try store.maintain(now: now, force: true)
            XCTAssertEqual(try Data(contentsOf: sample), unknown)
            XCTAssertTrue(store.status.protectedFiles.contains(sample.lastPathComponent))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber, 0o700)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: sample.path)[.posixPermissions] as? NSNumber, 0o600)
        }
    }

    func testSharedCapacityCopyDiscardsIdentifiers() {
        let line = #"{"ts":"2026-12-15T12:00:00Z","free_bytes":123,"reclaimable_memory_bytes":456,"external_volumes":[{"name":"private name","id":"private id"}],"system_observation_notes":["private path"]}"#
        let copy = RetainedLogs.sharedCapacitySummary(line)
        XCTAssertTrue(copy.contains("free_bytes=123"))
        XCTAssertFalse(copy.contains("private"))
        XCTAssertFalse(copy.contains("2026-12-15"))
    }

    func testCapacityReadbackKeepsLegacySeparateFromNewMountSeries() throws {
        try fixture { root in
            let url = root.appendingPathComponent("capacity-samples.jsonl")
            let parser = ISO8601DateFormatter()
            let stamp = parser.string(from: now)
            let store = RetainedLogs(root: root)
            let series = UUID()
            let legacy = #"{"ts":"\#(stamp)","free_bytes":9,"reclaimable_memory_bytes":25,"external_volumes":[{"name":"Backup","id":"legacy","freeBytes":7,"seriesID":"\#(series)"}]}"#
            let identified = (1...5).map {
                ExternalVolumeUsage(name: "Backup", totalBytes: 100, freeBytes: Int64($0),
                                    mountPath: "/SyntheticMounts/Synthetic", seriesID: $0 == 1 ? series : UUID())
            }
            let gap = ExternalVolumeUsage(name: "Backup", totalBytes: nil, freeBytes: nil, seriesID: series)
            let currentOnly = ExternalVolumeUsage(name: "Backup", totalBytes: 100, freeBytes: 55)
            let observations = ExternalVolumeUsage.Inventory(volumes: identified + [currentOnly], unresolvedMountPaths: [])
            func append(_ volumes: [ExternalVolumeUsage], includeInternal: Bool = true) throws {
                var fields: [String: Any] = [
                    "capacity_version": 3, "ts": stamp, "cpu_usage_fraction": 0.25,
                    "external_volumes": try JSONSerialization.jsonObject(with: JSONEncoder().encode(volumes))
                ]
                if includeInternal {
                    fields["free_bytes"] = 10
                    fields["reclaimable_memory_bytes"] = 50
                }
                let row = try JSONSerialization.data(withJSONObject: fields)
                try store.appendLine(String(decoding: row, as: UTF8.self) + "\n", to: url, now: now)
            }
            try store.appendLine(legacy + "\n", to: url, now: now)
            try append(observations.historyObservations)
            try append([gap], includeInternal: false)
            let restarted = RetainedLogs(root: root)
            try restarted.maintain(now: now, force: true)
            let text = try restarted.readText(from: url)
            XCTAssertFalse(text.contains("Synthetic"))
            let samples = try text.split(separator: "\n").map {
                try XCTUnwrap(RetainedLogs.capacitySample(from: Data($0.utf8), dateParser: parser, physicalMemory: 100))
            }
            XCTAssertEqual(samples.count, 3)
            XCTAssertEqual(samples[0].externalVolumes?.first?.id, "legacy")
            XCTAssertEqual(samples[0].externalVolumes?.first?.freeBytes, 7)
            XCTAssertNil(identified[0].freeBytes(in: samples[0]))
            XCTAssertEqual(samples[1].externalVolumes?.compactMap(\.seriesID), identified.compactMap(\.seriesID))
            XCTAssertEqual(identified[0].freeBytes(in: samples[1]), 1)
            XCTAssertEqual(samples[2].externalVolumes?.first?.seriesID, series)
            XCTAssertNil(identified[0].freeBytes(in: samples[2]))
            XCTAssertNil(samples[2].diskFreeBytes)
            XCTAssertNil(samples[2].memoryReclaimableFraction)
            XCTAssertEqual(samples[2].cpuUsageFraction, 0.25)
            XCTAssertEqual(samples[1].diskFreeBytes, 10)
            XCTAssertEqual(samples[1].memoryReclaimableFraction, 0.5)
            XCTAssertEqual(samples[1].cpuUsageFraction, 0.25)
        }
    }

    func testAgeBoundaryAndRestart() throws {
        try fixture { root in
            let url = root.appendingPathComponent("storage-snapshots.json")
            try write([Entry(timestamp: now.addingTimeInterval(-7 * 86400 - 1), value: "old"), Entry(timestamp: now.addingTimeInterval(-7 * 86400), value: "boundary")], url)
            let store = RetainedLogs(root: root)
            try store.maintain(now: now, force: true)
            XCTAssertEqual(try store.load(Entry.self, from: url).map(\.value), ["boundary"])
            let restarted = RetainedLogs(root: root)
            try restarted.maintain(now: now.addingTimeInterval(1), force: true)
            XCTAssertTrue(try restarted.load(Entry.self, from: url).isEmpty)
        }
    }
    func testAllRetentionPolicies() throws {
        try fixture { root in
            let policies = [("storage-snapshots.json", 7), ("broad-storage-snapshots.json", 7),
                            ("storage-hourly-snapshots.json", 90), ("capacity-trend-events.json", 90),
                            ("disk-drop-episodes.json", 90)]
            for (name, days) in policies {
                try write([Entry(timestamp: now.addingTimeInterval(-Double(days) * 86400 - 1), value: "old"), Entry(timestamp: now, value: "new")], root.appendingPathComponent(name))
            }
            let samples = root.appendingPathComponent("capacity-samples.jsonl")
            let iso = ISO8601DateFormatter()
            try Data("{\"free_bytes\":100,\"reclaimable_memory_bytes\":200,\"ts\":\"\(iso.string(from: now.addingTimeInterval(-30 * 86400 - 1)))\"}\n".utf8).write(to: samples)
            let legacy = root.appendingPathComponent("disk-drop-events.log")
            try Data("\(iso.string(from: now.addingTimeInterval(-90 * 86400 - 1))) free_before_gib=100 free_after_gib=90\ndeleted_open_files=not_scanned_to_preserve_privacy\n\n".utf8).write(to: legacy)
            let store = RetainedLogs(root: root)
            try store.maintain(now: now, force: true)
            for (name, _) in policies { XCTAssertEqual(try store.load(Entry.self, from: root.appendingPathComponent(name)).map(\.value), ["new"]) }
            XCTAssertEqual(try store.readText(from: samples), "")
            XCTAssertEqual(try String(contentsOf: legacy), "")
        }
    }
    func testProtectedFilesAndNoAdmissionWhenOverLimit() throws {
        try fixture { root in
            let unknown = root.appendingPathComponent("unknown.bin")
            let corrupt = root.appendingPathComponent("storage-snapshots.json")
            try Data(repeating: 9, count: 1000).write(to: unknown)
            try Data("broken".utf8).write(to: corrupt)
            let store = RetainedLogs(root: root, byteLimit: 1000)
            XCTAssertThrowsError(try store.maintain(now: now, force: true))
            XCTAssertThrowsError(try store.append([Entry(timestamp: now, value: "new")], to: root.appendingPathComponent("capacity-trend-events.json"), now: now))
            XCTAssertEqual(try Data(contentsOf: unknown).count, 1000)
            XCTAssertEqual(try String(contentsOf: corrupt), "broken")
            XCTAssertNotNil(store.status.lastError)
        }
    }
    func testEmptyArrayFileIsProtected() throws {
        try fixture { root in
            let url = root.appendingPathComponent("storage-snapshots.json")
            try Data().write(to: url)
            let store = RetainedLogs(root: root)
            try store.maintain(now: now, force: true)
            XCTAssertTrue(store.status.protectedFiles.contains("storage-snapshots.json"))
            XCTAssertThrowsError(try store.append([Entry(timestamp: now, value: "new")], to: url, now: now))
            XCTAssertEqual(try Data(contentsOf: url).count, 0)
        }
    }
    func testSymlinkAndNestedProtectedBytes() throws {
        try fixture { root in
            let directory = root.appendingPathComponent("unknown")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent("target")
            try Data(repeating: 0, count: 200).write(to: target)
            let link = root.appendingPathComponent("storage-snapshots.json")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let store = RetainedLogs(root: root)
            try store.maintain(now: now, force: true)
            XCTAssertGreaterThanOrEqual(store.status.bytes, 200)
            XCTAssertThrowsError(try store.append([Entry(timestamp: now, value: "bad")], to: link, now: now))
            XCTAssertEqual(try Data(contentsOf: target).count, 200)
        }
    }
    func testAtomicFailurePreservesOriginal() throws {
        try fixture { root in
            let url = root.appendingPathComponent("storage-snapshots.json")
            try write([Entry(timestamp: now, value: "existing")], url)
            let before = try Data(contentsOf: url)
            let store = RetainedLogs(root: root, atomicWrite: { _, _ in throw CocoaError(.fileWriteUnknown) })
            XCTAssertThrowsError(try store.append([Entry(timestamp: now, value: "new")], to: url, now: now))
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
    }
    func testCommittedWriteDoesNotFailWhenStatusRefreshFails() throws {
        try fixture { fixtureRoot in
            let root = fixtureRoot.appendingPathComponent("logs")
            let moved = fixtureRoot.appendingPathComponent("moved")
            let url = root.appendingPathComponent("capacity-trend-events.json")
            let store = RetainedLogs(root: root, atomicWrite: { data, url in
                try data.write(to: url, options: .atomic)
                try FileManager.default.moveItem(at: root, to: moved)
                try FileManager.default.createSymbolicLink(at: root, withDestinationURL: moved)
            })
            try store.append([Entry(timestamp: now, value: "saved")], to: url, now: now)
            XCTAssertNotNil(store.status.lastError)
            try FileManager.default.removeItem(at: root)
            try FileManager.default.moveItem(at: moved, to: root)
            XCTAssertEqual(try store.load(Entry.self, from: url).map(\.value), ["saved"])
        }
    }

    func testCapacityEvictsOldestAcrossFilesAndReservesTransient() throws {
        try fixture { root in
            let older = root.appendingPathComponent("storage-hourly-snapshots.json")
            let newer = root.appendingPathComponent("capacity-trend-events.json")
            try write([Entry(timestamp: now.addingTimeInterval(-200), value: String(repeating: "x", count: 180)), Entry(timestamp: now.addingTimeInterval(-100), value: "keep")], older)
            try write([Entry(timestamp: now, value: "recent")], newer)
            let bytes = try [older, newer].reduce(0) { try $0 + Data(contentsOf: $1).count }
            let store = RetainedLogs(root: root, byteLimit: (bytes + 320) * 2)
            try store.append([Entry(timestamp: now, value: "addition")], to: newer, now: now)
            XCTAssertEqual(try store.load(Entry.self, from: older).map(\.value), ["keep"])
            XCTAssertEqual(try store.load(Entry.self, from: newer).map(\.value), ["recent", "addition"])
            XCTAssertLessThanOrEqual(store.status.bytes, (bytes + 320) * 2)
        }
    }
    func testRepeatedPressureContinuesMakingProgress() throws {
        try fixture { root in
            let store = RetainedLogs(root: root, byteLimit: 4000)
            let url = root.appendingPathComponent("storage-snapshots.json")
            for index in 0..<30 {
                try store.append([Entry(timestamp: now.addingTimeInterval(Double(index)), value: String(repeating: "x", count: 150))], to: url, now: now)
                XCTAssertLessThanOrEqual(store.status.bytes, 2000)
            }
            let entries = try store.load(Entry.self, from: url)
            XCTAssertFalse(entries.isEmpty)
            XCTAssertLessThan(entries.count, 30)
        }
    }
    func testConcurrentAppendsAreSerialized() throws {
        try fixture { root in
            let store = RetainedLogs(root: root)
            let url = root.appendingPathComponent("capacity-samples.jsonl")
            let date = ISO8601DateFormatter().string(from: now)
            let failures = NSLock(); var errors = 0
            DispatchQueue.concurrentPerform(iterations: 40) { index in
                do { try store.appendLine("{\"free_bytes\":100,\"reclaimable_memory_bytes\":200,\"ts\":\"\(date)\",\"n\":\(index)}\n", to: url, now: now) }
                catch { failures.lock(); errors += 1; failures.unlock() }
            }
            XCTAssertEqual(errors, 0)
            XCTAssertEqual(try store.readText(from: url).split(separator: "\n").count, 40)
        }
    }
}
