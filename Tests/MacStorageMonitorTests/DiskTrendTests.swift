import XCTest
@testable import MacStorageMonitor

final class DiskTrendTests: XCTestCase {
    let gib: Int64 = 1_073_741_824
    func sample(_ seconds: Double, _ freeGiB: Double) -> UsageSample {
        UsageSample(timestamp: Date(timeIntervalSince1970: 1_000_000 + seconds),
                    diskFreeBytes: Int64(freeGiB * Double(gib)), memoryReclaimableFraction: 0.5)
    }

    func testGradualThirteenGiBDropIsDetectedWithoutTwoGiBSample() {
        var tracker = DiskTrendDetector()
        var events: [DiskTrendEvent] = []
        for n in 0...20 { events += tracker.observe(sample(Double(n * 30), 100 - Double(n) * 0.67)) }
        XCTAssertTrue(events.contains { $0.rule == "10分で5 GiB" })
        XCTAssertTrue(events.contains { $0.rule == "30分で8 GiB" })
        XCTAssertFalse(events.contains { $0.rule == "30秒で2 GiB" })
    }

    func testRestartKeepsLongTrendAndDoesNotFloodDuplicates() {
        let initial = sample(0, 150)
        let later = sample(6 * 86400, 105)
        var first = DiskTrendDetector(history: [initial])
        let recorded = first.observe(later)
        XCTAssertTrue(recorded.contains { $0.rule == "7日で10 GiB" })
        var restarted = DiskTrendDetector(history: [initial, later], previousEvents: recorded)
        XCTAssertTrue(restarted.observe(sample(6 * 86400 + 30, 105)).isEmpty)
        XCTAssertTrue(restarted.observe(sample(6 * 86400 + 60, 102)).contains { $0.rule == "7日で10 GiB" })
    }

    func testRecoveryRearmsDetectionAndClockReversalIsIgnored() {
        let rule = DiskTrendRule(name: "test", seconds: 600, thresholdBytes: 5 * gib)
        var detector = DiskTrendDetector(rules: [rule])
        _ = detector.observe(sample(0, 100))
        XCTAssertEqual(detector.observe(sample(300, 94)).count, 1)
        XCTAssertTrue(detector.observe(sample(270, 80)).isEmpty)
        XCTAssertTrue(detector.observe(sample(330, 100)).filter { $0.effectiveDirection == .decrease }.isEmpty)
        XCTAssertEqual(detector.observe(sample(360, 94)).count, 1)
    }

    func testExpiredHistoryDoesNotFabricateFastDropAcrossOutage() {
        var d = DiskTrendDetector(history: [sample(0, 100)])
        let events = d.observe(sample(900, 90))
        XCTAssertFalse(events.contains { $0.rule == "30秒で2 GiB" || $0.rule == "10分で5 GiB" })
        XCTAssertTrue(events.contains { $0.rule == "30分で8 GiB" && $0.observationGapSeconds == 900 })
    }

    func testBoundedLogRetainsRecentValuesAndPreservesCorruption() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("events.json")
        try BoundedJSONLog.append([1, 2, 3, 4], to: url, maxCount: 2, maxBytes: 100)
        XCTAssertEqual(try BoundedJSONLog.load(Int.self, from: url), [3, 4])
        try Data("corrupt".utf8).write(to: url)
        XCTAssertThrowsError(try BoundedJSONLog.append([5], to: url, maxCount: 2, maxBytes: 100))
        XCTAssertEqual(try String(contentsOf: url), "corrupt")
    }

    func testBoundedLogAlsoEnforcesByteLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("events.json")
        try BoundedJSONLog.append(Array(repeating: String(repeating: "x", count: 40), count: 50),
                                  to: url, maxCount: 100, maxBytes: 200)
        XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, 200)
        XCTAssertFalse(try BoundedJSONLog.load(String.self, from: url).isEmpty)
    }

    func testSlowFiveGiBPerDayIsDetectedBeforeFiftyGiBIsLost() {
        var detector = DiskTrendDetector()
        var events: [DiskTrendEvent] = []
        for hour in 0...144 { events += detector.observe(sample(Double(hour * 3600), 150 - Double(hour) * 5 / 24)) }
        XCTAssertTrue(events.contains { $0.rule == "7日で10 GiB" && $0.droppedBytes <= 11 * gib })
    }

    func testFailedPersistenceRetriesEvenWhenFreeSpaceIsFlat() throws {
        var detector = DiskTrendDetector(history: [sample(0, 100)])
        enum Failure: Error { case diskFull }
        XCTAssertThrowsError(try detector.observePersisting(sample(300, 94)) { _ in throw Failure.diskFull })
        var saved: [DiskTrendEvent] = []
        _ = try detector.observePersisting(sample(330, 94)) { saved += $0 }
        XCTAssertEqual(saved.filter { $0.rule == "10分で5 GiB" }.count, 1)
        _ = try detector.observePersisting(sample(360, 94)) { saved += $0 }
        XCTAssertEqual(saved.filter { $0.rule == "10分で5 GiB" }.count, 1)
    }

    func testCorruptHistoryIsNotOverwrittenOnRotation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("samples.jsonl")
        let corrupt = Data(repeating: 0xFF, count: 100)
        try corrupt.write(to: url)
        XCTAssertThrowsError(try BoundedLineLog.append("{}\n", to: url, maxCount: 10, maxBytes: 80))
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }

    func testHistoryRotationKeepsNewestLinesWithinByteLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("samples.jsonl")
        for n in 0..<20 { try BoundedLineLog.append("{\"n\":\(n)}\n", to: url, maxCount: 5, maxBytes: 55) }
        let text = try String(contentsOf: url)
        XCTAssertLessThanOrEqual(text.utf8.count, 55)
        XCTAssertTrue(text.contains("{\"n\":19}"))
    }


    func testRecoveryBeforeRestartRearmsAnotherDrop() {
        let rule = DiskTrendRule(name: "test", seconds: 600, thresholdBytes: 5 * gib)
        var detector = DiskTrendDetector(rules: [rule])
        _ = detector.observe(sample(0, 100))
        let first = detector.observe(sample(60, 94))
        _ = detector.observe(sample(90, 100))
        var restarted = DiskTrendDetector(history: detector.history, previousEvents: first, rules: [rule])
        XCTAssertEqual(restarted.observe(sample(120, 94)).count, 1)
    }

    func testRecoveryAndUnsavedRedropBeforeRestartStillRetries() {
        let rule = DiskTrendRule(name: "test", seconds: 600, thresholdBytes: 5 * gib)
        var detector = DiskTrendDetector(rules: [rule])
        _ = detector.observe(sample(0, 100))
        let first = detector.observe(sample(60, 94))
        let savedReadings = [sample(0, 100), sample(60, 94), sample(90, 100), sample(120, 94)]
        var restarted = DiskTrendDetector(history: savedReadings, previousEvents: first, rules: [rule])
        XCTAssertEqual(restarted.observe(sample(150, 94)).count, 1)
        XCTAssertEqual(restarted.observe(sample(180, 94)).count, 0)
    }

    func testIncreaseUsesEveryExistingHorizonAndThreshold() {
        for rule in DiskTrendRule.defaults {
            var detector = DiskTrendDetector(history: [sample(0, 100)], rules: [rule])
            let events = detector.observe(sample(rule.seconds, 100 + Double(rule.thresholdBytes) / Double(gib)))
            XCTAssertEqual(events.count, 1, rule.name)
            XCTAssertEqual(events.first?.direction, .increase)
            XCTAssertEqual(events.first?.changedBytes, rule.thresholdBytes)
        }
    }

    func testAlternatingDirectionsRearmIndependentlyAcrossRestart() {
        let rule = DiskTrendRule(name: "test", seconds: 600, thresholdBytes: 5 * gib)
        var detector = DiskTrendDetector(history: [sample(0, 100)], rules: [rule])
        var saved: [DiskTrendEvent] = []
        for (time, free, expected) in [(30.0, 94.0, DiskTrendDirection.decrease),
                                       (60, 100, .increase), (90, 94, .decrease), (120, 100, .increase)] {
            let events = detector.observe(sample(time, free))
            XCTAssertEqual(events.map(\.effectiveDirection), [expected])
            saved += events
            detector = DiskTrendDetector(history: detector.history, previousEvents: saved, rules: [rule])
            XCTAssertTrue(detector.observe(sample(time + 1, free)).isEmpty)
        }
    }

    func testFailedIncreasePersistenceRetriesFlatAfterRestart() throws {
        let rule = DiskTrendRule(name: "test", seconds: 600, thresholdBytes: 5 * gib)
        var detector = DiskTrendDetector(history: [sample(0, 100)], rules: [rule])
        let first = detector.observe(sample(30, 106))
        let readings = detector.history + [sample(60, 100), sample(90, 106)]
        detector = DiskTrendDetector(history: readings, previousEvents: first, rules: [rule])
        enum Failure: Error { case diskFull }
        XCTAssertThrowsError(try detector.observePersisting(sample(120, 106)) { _ in throw Failure.diskFull })
        XCTAssertEqual(detector.history, readings)
        var saved: [DiskTrendEvent] = []
        let retried = try detector.observePersisting(sample(150, 106)) { saved += $0 }
        XCTAssertEqual(retried.map(\.effectiveDirection), [.increase])
        XCTAssertEqual(saved.count, 1)
        XCTAssertTrue(try detector.observePersisting(sample(180, 106)) { saved += $0 }.isEmpty)
    }

    func testBootGainAndSwapMetadataSurviveRoundTrip() throws {
        var before = sample(0, 100)
        before.bootTime = Date(timeIntervalSince1970: 900_000)
        before.swapUsedBytes = 5_300_000_000
        before.swapTotalBytes = 6_000_000_000
        var after = sample(300, 119.465)
        after.bootTime = Date(timeIntervalSince1970: 1_000_200)
        after.swapUsedBytes = 0
        after.swapTotalBytes = 0
        var detector = DiskTrendDetector(history: [before])
        let events = detector.observe(after)
        XCTAssertTrue(events.contains { $0.effectiveDirection == .increase && $0.rule == "6時間で10 GiB" })
        XCTAssertTrue(events.allSatisfy { $0.crossedBoot == true })
        XCTAssertEqual(try JSONDecoder().decode(UsageSample.self, from: JSONEncoder().encode(before)), before)
        let data = try JSONEncoder().encode(events)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"direction\":\"increase\""))
        XCTAssertEqual(try JSONDecoder().decode([DiskTrendEvent].self, from: data), events)
    }

    func testLegacyJSONDoesNotInventBootAndDerivesDirection() throws {
        let oldSample = Data(#"{"timestamp":0,"diskFreeBytes":100,"memoryReclaimableFraction":0.5}"#.utf8)
        let reading = try JSONDecoder().decode(UsageSample.self, from: oldSample)
        XCTAssertNil(reading.bootTime)
        XCTAssertNil(reading.swapUsedBytes)
        XCTAssertNil(reading.swapTotalBytes)
        let oldEvent = Data(#"{"id":"00000000-0000-0000-0000-000000000001","rule":"test","startedAt":0,"observedAt":30,"freeBeforeBytes":100,"freeAfterBytes":90,"observationGapSeconds":30}"#.utf8)
        let event = try JSONDecoder().decode(DiskTrendEvent.self, from: oldEvent)
        XCTAssertNil(event.direction)
        XCTAssertEqual(event.effectiveDirection, .decrease)
        XCTAssertNil(event.crossedBoot)
        var after = sample(30, 110)
        after.bootTime = Date(timeIntervalSince1970: 1_000_010)
        var detector = DiskTrendDetector(history: [sample(0, 100)])
        XCTAssertTrue(detector.observe(after).allSatisfy { $0.crossedBoot == nil })
    }

    func testSubsecondBootSerializationDoesNotInventReboot() {
        var before = sample(0, 100)
        before.bootTime = Date(timeIntervalSince1970: 900_000)
        var after = sample(30, 106)
        after.bootTime = Date(timeIntervalSince1970: 900_000.987)
        var detector = DiskTrendDetector(history: [before])
        let events = detector.observe(after)
        XCTAssertFalse(events.isEmpty)
        XCTAssertTrue(events.allSatisfy { $0.crossedBoot == false })
    }

}
