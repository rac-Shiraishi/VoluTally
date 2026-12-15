import XCTest
@testable import MacStorageMonitor

final class MonitorCoreTests: XCTestCase {
    func testStorageAxisHeadroomSeparatesPreviouslyCenteredTraces() {
        let internalAxis = AxisScale.nice(values: [78, 82], minimumSpan: 40, bounds: 0...Int.max)
        let externalAxis = AxisScale.nice(values: [898, 902], minimumSpan: 40, bounds: 0...Int.max)
        let left = internalAxis.addingHeadroom(above: true)
        let right = externalAxis.addingHeadroom(above: false)
        func height(_ value: Int, on axis: AxisScale) -> Double {
            Double(value - axis.lower) / Double(axis.upper - axis.lower)
        }

        XCTAssertLessThan(height(82, on: left), height(898, on: right))
        XCTAssertEqual(left.lower, internalAxis.lower)
        XCTAssertEqual(right.upper, externalAxis.upper)
        XCTAssertEqual(left.step, internalAxis.step)
        XCTAssertEqual(right.step, externalAxis.step)
        XCTAssertEqual(AxisScale(lower: 0, upper: 40, step: 10).addingHeadroom(above: false).lower, 0)
    }

    func testCPUUsageUsesOnlyTicksInTheSamplingInterval() {
        let previous = CPUTicks(user: 10_000, system: 30_000, idle: 1_000_000, nice: 100)
        let current = CPUTicks(user: 10_020, system: 30_010, idle: 1_000_065, nice: 105)
        XCTAssertEqual(current.usageFraction(since: previous), 0.35)
        XCTAssertNil(current.usageFraction(since: current))
    }

    func testCPUUsageHandlesWrappedCounters() {
        let previous = CPUTicks(user: UInt32.max - 1, system: 2, idle: UInt32.max, nice: 1)
        let current = CPUTicks(user: 1, system: 3, idle: 3, nice: 1)
        XCTAssertEqual(current.usageFraction(since: previous), 0.5)
    }

    func testCPUHistorySupportsSamplesWithAndWithoutCPUUsage() throws {
        var sample = UsageSample(timestamp: Date(), diskFreeBytes: 99, memoryReclaimableFraction: 0.5)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(UsageSample.self, from: encoder.encode(sample)).cpuUsageFraction)
        sample.cpuUsageFraction = 0.25
        XCTAssertEqual(try decoder.decode(UsageSample.self, from: encoder.encode(sample)).cpuUsageFraction, 0.25)
    }

    func testMonitoringSelectsAtMostFourDistinctExternalVolumesInNameOrder() {
        let volumes = ["E", "C", "A", "B", "B", "D"].map {
            ExternalVolumeUsage(id: $0, name: $0, totalBytes: 100, freeBytes: 50)
        }
        XCTAssertEqual(ExternalVolumeUsage.monitored(volumes).map(\.name), ["A", "B", "C", "D"])
        XCTAssertTrue(ExternalVolumeUsage.monitored([]).isEmpty)
    }

    func testExternalHistoryUsesVolumeUUIDAndLeavesUnobservedSamplesEmpty() throws {
        let drive = ExternalVolumeUsage(id: "ssd-a", name: "Backup", totalBytes: 1_000, freeBytes: 500)
        let other = ExternalVolumeUsage(id: "ssd-b", name: "Backup", totalBytes: 1_000, freeBytes: 700)
        let reconnect = ExternalVolumeUsage(id: "ssd-a", name: "Renamed", totalBytes: 1_000, freeBytes: 400)
        let legacy = UsageSample(timestamp: Date(), diskFreeBytes: 99, memoryReclaimableFraction: 0.5)
        var sample = legacy
        sample.externalVolumes = [other, reconnect]
        let decoded = try JSONDecoder().decode(UsageSample.self, from: JSONEncoder().encode(sample))
        XCTAssertEqual(drive.freeBytes(in: decoded), 400)
        XCTAssertEqual(other.freeBytes(in: decoded), 700)
        XCTAssertNil(drive.freeBytes(in: legacy))
        sample.externalVolumes = [other]
        XCTAssertNil(drive.freeBytes(in: sample))
        let decodedLegacy = try JSONDecoder().decode(UsageSample.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(decodedLegacy.externalVolumes)
    }

    func testMemoryPressureIsOptionalAndUsesKernelLevels() throws {
        var sample = UsageSample(timestamp: Date(), diskFreeBytes: 99, memoryReclaimableFraction: 0.5)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(UsageSample.self, from: encoder.encode(sample)).memoryPressure)
        for (code, chartLevel) in [(Int32(1), 0.0), (2, 1.0), (4, 2.0)] {
            sample.memoryPressure = try XCTUnwrap(MemoryPressureLevel(rawValue: code))
            let restored = try decoder.decode(UsageSample.self, from: encoder.encode(sample))
            XCTAssertEqual(restored.memoryPressure?.chartLevel, chartLevel)
        }
        XCTAssertNil(MemoryPressureLevel(rawValue: 3))
    }

    func testNiceAxisUsesReadableIntegerSteps() {
        let disk = AxisScale.nice(values: [132.8, 134.3], minimumSpan: 8)
        XCTAssertEqual(disk.step, 2)
        XCTAssertTrue(disk.ticks.allSatisfy { $0 % 2 == 0 })

        let memory = AxisScale.nice(values: [21.0, 27.0], minimumSpan: 10, bounds: 0...100)
        XCTAssertEqual(memory.step, 5)
        XCTAssertTrue(memory.ticks.allSatisfy { $0 % 5 == 0 })

        let lowDisk = AxisScale.nice(values: [1.0, 2.0], minimumSpan: 8, bounds: 0...Int.max)
        XCTAssertGreaterThanOrEqual(lowDisk.lower, 0)
        XCTAssertTrue(lowDisk.ticks.allSatisfy { $0 >= 0 })
    }

    func testDiskAxisUsesFortyGiBMinimumSpanAndAtMostFourLabels() {
        let axis = AxisScale.nice(
            values: [132.8, 134.3],
            minimumSpan: 40,
            targetIntervals: 8,
            bounds: 0...Int.max
        )
        XCTAssertGreaterThanOrEqual(axis.upper - axis.lower, 40)
        XCTAssertEqual(axis.step, 5)
        XCTAssertLessThanOrEqual(axis.labeledTicks(maxCount: 4).count, 4)
        XCTAssertEqual(axis.labeledTicks(maxCount: 4).first, axis.ticks.first)
        XCTAssertEqual(axis.labeledTicks(maxCount: 4).last, axis.ticks.last)
    }

    func testDiskAxisExpandsBeyondMinimumSpanForLargeChanges() {
        let axis = AxisScale.nice(
            values: [90, 155],
            minimumSpan: 40,
            targetIntervals: 8,
            bounds: 0...Int.max
        )
        XCTAssertLessThanOrEqual(axis.lower, 90)
        XCTAssertGreaterThanOrEqual(axis.upper, 155)
        XCTAssertGreaterThan(axis.upper - axis.lower, 40)
        XCTAssertLessThanOrEqual(axis.labeledTicks(maxCount: 4).count, 4)
    }

    func testDiskDropsMergeIntoOneEpisode() {
        var tracker = DiskDropTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        let gib: Int64 = 1_073_741_824

        let first = tracker.observe(at: start, before: 100 * gib, after: 97 * gib)
        let second = tracker.observe(at: start.addingTimeInterval(30), before: 97 * gib, after: 94 * gib)

        XCTAssertEqual(first?.sampleCount, 1)
        XCTAssertEqual(second?.sampleCount, 2)
        XCTAssertEqual(second?.droppedBytes, 6 * gib)
        XCTAssertEqual(first?.id, second?.id)
    }

    func testCacheDeltasOnlyIncludeGrowth() {
        let result = cacheDeltas(
            before: [("A", 100), ("B", 200)],
            after: [("A", 150), ("B", 180)]
        )
        XCTAssertEqual(result, [CacheDelta(name: "A", bytes: 50)])
    }

    func testLegacyDiskDropLogIsGroupedWithoutLosingHistory() {
        let text = """
        2026-07-10T13:22:19Z free_before_gib=140 free_after_gib=136
        deleted_open_files=not_scanned_to_preserve_privacy

        2026-07-10T13:22:49Z free_before_gib=136 free_after_gib=133
        deleted_open_files=not_scanned_to_preserve_privacy
        """
        let episodes = parseLegacyDiskDropEpisodes(text)
        XCTAssertEqual(episodes.count, 1)
        XCTAssertEqual(episodes[0].sampleCount, 2)
        XCTAssertEqual(episodes[0].droppedBytes, 7 * 1_073_741_824)
    }
}
