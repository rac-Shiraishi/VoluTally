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
        let scratch = ProcessInfo.processInfo.environment["TMP"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = scratch.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }
    private func write(_ entries: [Entry], _ url: URL, pretty: Bool = false) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        if pretty { encoder.outputFormatting = .prettyPrinted }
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
            let failing = RetainedLogs(root: root, publishLines: { staging, url in
                if url.lastPathComponent == first.lastPathComponent + "l",
                   FileManager.default.fileExists(atPath: url.path) {
                    throw CocoaError(.fileWriteUnknown)
                }
                guard rename(staging.path, url.path) == 0 else { throw POSIXError(.EIO) }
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

    func testMigrationPreservesOriginalAndAppendsWithoutReplacingHistory() throws {
        try fixture { root in
            let url = root.appendingPathComponent("storage-snapshots.json")
            let active = root.appendingPathComponent("storage-snapshots.jsonl")
            let large = String(repeating: "{ \"\n ] 雪", count: 12_000)
            try write([Entry(timestamp: now, value: large), Entry(timestamp: now, value: "second")], url, pretty: true)
            let original = try Data(contentsOf: url)
            let store = RetainedLogs(root: root)
            try store.maintain(now: now, force: true)
            let before = try Data(contentsOf: active)
            let fileNumber = try FileManager.default.attributesOfItem(atPath: active.path)[.systemFileNumber] as? NSNumber
            try store.append([Entry(timestamp: now, value: "appended")], to: url, now: now)
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertTrue(try Data(contentsOf: active).starts(with: before))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: active.path)[.systemFileNumber] as? NSNumber, fileNumber)
            let restarted = RetainedLogs(root: root)
            XCTAssertEqual(try restarted.load(Entry.self, from: url).map(\.value), [large, "second", "appended"])
        }
    }

    func testMalformedLegacyTailNeverPublishesValidPrefix() throws {
        try fixture { root in
            let url = root.appendingPathComponent("storage-snapshots.json")
            try write([Entry(timestamp: now, value: "valid")], url)
            var original = try Data(contentsOf: url)
            original.removeLast()
            original.append(contentsOf: ",]".utf8)
            try original.write(to: url)
            let store = RetainedLogs(root: root)
            XCTAssertTrue(try store.maintain(now: now, force: true).protectedFiles.contains(url.lastPathComponent))
            XCTAssertThrowsError(try store.append([Entry(timestamp: now, value: "new")], to: url, now: now))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("storage-snapshots.jsonl").path))
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testMigrationAtCommittedLimitPreservesOriginalsAndAllowsContinuedWrites() throws {
        try fixture { root in
            let detail = root.appendingPathComponent("storage-snapshots.json")
            let hourly = root.appendingPathComponent("storage-hourly-snapshots.json")
            let samples = root.appendingPathComponent("capacity-samples.jsonl")
            let evictable = Entry(timestamp: now.addingTimeInterval(-600), value: String(repeating: "x", count: 3500))
            try write([evictable, Entry(timestamp: now, value: "keep detail")], detail)
            try write([Entry(timestamp: now, value: "keep hourly")], hourly)
            let detailOriginal = try Data(contentsOf: detail)
            let hourlyOriginal = try Data(contentsOf: hourly)
            let committed = detailOriginal.count + hourlyOriginal.count
            let first = RetainedLogs(root: root, byteLimit: committed * 2)
            let initial = try first.maintain(now: now, force: true)
            XCTAssertEqual(initial.backupBytes, committed)
            XCTAssertEqual(try first.load(Entry.self, from: detail).map(\.value), [evictable.value, "keep detail"])
            let restarted = RetainedLogs(root: root, byteLimit: committed * 2)
            let stamp = ISO8601DateFormatter().string(from: now)
            try restarted.appendLine("{\"ts\":\"\(stamp)\",\"capacity_version\":3}", to: samples, now: now)
            try restarted.append([Entry(timestamp: now, value: "new detail")], to: detail, now: now)
            XCTAssertEqual(try restarted.load(Entry.self, from: detail).map(\.value), ["keep detail", "new detail"])
            XCTAssertEqual(try restarted.load(Entry.self, from: hourly).map(\.value), ["keep hourly"])
            XCTAssertFalse(try restarted.readText(from: samples).isEmpty)
            XCTAssertEqual(try Data(contentsOf: detail), detailOriginal)
            XCTAssertEqual(try Data(contentsOf: hourly), hourlyOriginal)
            XCTAssertLessThanOrEqual(restarted.status.bytes, committed)
            XCTAssertEqual(restarted.status.backupBytes, committed)
        }
    }

    func testUnverifiedActiveFileCannotHideLegacyOrClaimArchiveAllowance() throws {
        try fixture { root in
            let legacy = root.appendingPathComponent("storage-snapshots.json")
            let active = root.appendingPathComponent("storage-snapshots.jsonl")
            try write([Entry(timestamp: now, value: "original")], legacy)
            try Data().write(to: active)
            let store = RetainedLogs(root: root)
            XCTAssertEqual(try store.maintain(now: now, force: true).backupBytes, 0)
            XCTAssertEqual(try store.load(Entry.self, from: legacy).map(\.value), ["original"])
            XCTAssertThrowsError(try store.append([Entry(timestamp: now, value: "new")], to: legacy, now: now))
            XCTAssertEqual(try Data(contentsOf: active), Data())
        }
    }

    func testStartupDiscardsInterruptedMigrationStageAndProtectsUnsafeActiveFile() throws {
        try fixture { root in
            let url = root.appendingPathComponent("storage-snapshots.json")
            let stage = root.appendingPathComponent(".retained-storage-snapshots.jsonl.staging")
            try write([Entry(timestamp: now, value: "original")], url)
            try Data(repeating: 32, count: 5000).write(to: stage)
            let unsafe = root.appendingPathComponent("broad-storage-snapshots.jsonl")
            try FileManager.default.createSymbolicLink(at: unsafe, withDestinationURL: url)
            let store = RetainedLogs(root: root, byteLimit: 5000)
            try store.append([Entry(timestamp: now, value: "appended")], to: url, now: now)
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
            XCTAssertEqual(try store.load(Entry.self, from: url).map(\.value), ["original", "appended"])
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: unsafe.path), url.path)
        }
    }

    func testFailedDetailMigrationDoesNotSkipHourlyOrCapacityWrites() throws {
        try fixture { root in
            let detailed = root.appendingPathComponent("storage-snapshots.json")
            let hourly = root.appendingPathComponent("storage-hourly-snapshots.json")
            let samples = root.appendingPathComponent("capacity-samples.jsonl")
            try write([Entry(timestamp: now, value: "original")], detailed)
            let store = RetainedLogs(root: root, publishLines: { staging, url in
                if url.lastPathComponent == "storage-snapshots.jsonl" { throw POSIXError(.EIO) }
                guard rename(staging.path, url.path) == 0 else { throw POSIXError(.EIO) }
            })
            let snapshot = StorageSnapshot(timestamp: now, finishedAt: now, freeBytes: 1,
                                           measurements: [], discoveryNotes: [])
            XCTAssertThrowsError(try store.appendDiagnosticSnapshot(snapshot, to: detailed, hourly: hourly, now: now))
            XCTAssertEqual(try store.load(StorageSnapshot.self, from: hourly).map(\.timestamp), [now])
            let date = ISO8601DateFormatter().string(from: now)
            try store.appendLine("{\"ts\":\"\(date)\",\"capacity_version\":3}", to: samples, now: now)
            XCTAssertThrowsError(try store.maintain(now: now))
            XCTAssertEqual(try store.load(Entry.self, from: detailed).map(\.value), ["original"])
        }
    }

    func testHourlyCadenceAcrossRestartAndReplacement() throws {
        try fixture { root in
            let url = root.appendingPathComponent("storage-hourly-snapshots.json")
            let active = root.appendingPathComponent("storage-hourly-snapshots.jsonl")
            func snapshot(_ offset: TimeInterval) -> StorageSnapshot {
                let time = now.addingTimeInterval(offset)
                return StorageSnapshot(timestamp: time, finishedAt: time, freeBytes: 0,
                                       measurements: [], discoveryNotes: [])
            }
            let first = RetainedLogs(root: root)
            try first.appendHourlySnapshot(snapshot(0), to: url, now: now)
            let restarted = RetainedLogs(root: root)
            try restarted.appendHourlySnapshot(snapshot(3599), to: url, now: now.addingTimeInterval(3599))
            try restarted.appendHourlySnapshot(snapshot(3600), to: url, now: now.addingTimeInterval(3600))
            XCTAssertEqual(try restarted.load(StorageSnapshot.self, from: url).map(\.timestamp),
                           [now, now.addingTimeInterval(3600)])
            try Data().write(to: active, options: .atomic)
            try restarted.appendHourlySnapshot(snapshot(3610), to: url, now: now.addingTimeInterval(3610))
            XCTAssertEqual(try restarted.load(StorageSnapshot.self, from: url).map(\.timestamp),
                           [now.addingTimeInterval(3610)])
        }
    }

    func testStreamingStartupFiltersOldAndMalformedSamples() throws {
        try fixture { root in
            let url = root.appendingPathComponent("capacity-samples.jsonl")
            let parser = ISO8601DateFormatter()
            func row(_ offset: TimeInterval, _ bytes: Int) -> String {
                "{\"ts\":\"\(parser.string(from: now.addingTimeInterval(offset)))\",\"capacity_version\":3,\"free_bytes\":\(bytes)}"
            }
            try Data([row(-1, 1), "bad", row(0, 2), row(1, 3)].joined(separator: "\n").utf8).write(to: url)
            let store = RetainedLogs(root: root)
            XCTAssertEqual(try store.recentSamples(from: url, cutoff: now, physicalMemory: 10).map(\.diskFreeBytes), [2, 3])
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
            let store = RetainedLogs(root: root, publishLines: { _, _ in throw CocoaError(.fileWriteUnknown) })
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
            let initial = RetainedLogs(root: root)
            try initial.append([Entry(timestamp: now.addingTimeInterval(-200), value: String(repeating: "x", count: 180)),
                                Entry(timestamp: now.addingTimeInterval(-100), value: "keep")], to: older, now: now)
            try write([Entry(timestamp: now, value: "recent")], newer)
            let bytes = initial.status.bytes + (try Data(contentsOf: newer).count)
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
