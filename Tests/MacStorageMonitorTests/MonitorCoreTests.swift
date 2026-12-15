import AppKit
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

    func testMountHistoryReusesOnlyAContinuouslyVerifiedLease() throws {
        let first = "/SyntheticMounts/Backup"
        let second = "/SyntheticMounts/Backup 1"
        var listed: [String]? = [first, second, first]
        var generation = 0
        var capacity: Int64? = 0
        var opened = 0
        let open: (String) -> ExternalMountHistory.OpenResult = { path in
            opened += 1
            let mountedGeneration = generation
            return .monitored(.init(read: {
                guard listed?.contains(path) == true, generation == mountedGeneration else { return nil }
                return .init(name: "Backup", totalBytes: 100, freeBytes: capacity)
            }))
        }
        let history = ExternalMountHistory(paths: { listed }, openMount: open)
        func observe(_ path: String) throws -> ExternalVolumeUsage {
            try XCTUnwrap(history.observe()?.volumes.first { $0.mountPath == path })
        }
        let original = try observe(first)
        let simultaneous = try observe(second)
        XCTAssertNotNil(original.seriesID)
        XCTAssertNotEqual(original.seriesID, simultaneous.seriesID)
        XCTAssertEqual(original.freeBytes, 0)
        XCTAssertEqual(opened, 2)

        capacity = nil
        let missing = try observe(first)
        XCTAssertEqual(original.seriesID, missing.seriesID)
        let gap = UsageSample(timestamp: Date(), diskFreeBytes: 20, memoryReclaimableFraction: 0.5,
                              externalVolumes: [missing], cpuUsageFraction: 0.25)
        XCTAssertNil(original.freeBytes(in: gap))

        generation += 1 // Replacement between enumerations, with the same display name and path.
        let replacement = try observe(first)
        XCTAssertNotEqual(original.seriesID, replacement.seriesID)
        history.invalidate(path: first)
        let afterNotification = try observe(first)
        XCTAssertNotEqual(replacement.seriesID, afterNotification.seriesID)
        listed = [second]
        XCTAssertEqual(history.observe()?.volumes.count, 1)
        listed = [first, second]
        let reconnected = try observe(first)
        XCTAssertNotEqual(afterNotification.seriesID, reconnected.seriesID)
        listed = nil
        XCTAssertNil(history.observe())
        listed = [first]
        let recovered = try observe(first)
        XCTAssertNotEqual(reconnected.seriesID, recovered.seriesID)
        let restarted = ExternalMountHistory(paths: { listed }, openMount: open)
        XCTAssertNotEqual(recovered.seriesID, restarted.observe()?.volumes.first?.seriesID)
    }

    func testOtherVolumeRenameKeepsExistingWatchAndSeries() throws {
        let first = "/SyntheticMounts/Backup"
        let second = "/SyntheticMounts/Archive"
        let renamedSecond = "/SyntheticMounts/Archive Renamed"
        var listed = [first, second]
        var opens: [String: Int] = [:]
        let history = ExternalMountHistory(paths: { listed }, openMount: { path in
            opens[path, default: 0] += 1
            return .monitored(.init(read: {
                .init(name: URL(fileURLWithPath: path).lastPathComponent, totalBytes: 100, freeBytes: 40)
            }))
        })
        let before = try XCTUnwrap(history.observe()).historyObservations
        let original = try XCTUnwrap(before.first { $0.mountPath == first }?.seriesID)
        let originalSecond = try XCTUnwrap(before.first { $0.mountPath == second }?.seriesID)

        listed = [first, renamedSecond]
        history.handleMountNotification(Notification(name: NSWorkspace.didRenameVolumeNotification, userInfo: [
            NSWorkspace.oldVolumeURLUserInfoKey: URL(fileURLWithPath: second),
            NSWorkspace.volumeURLUserInfoKey: URL(fileURLWithPath: renamedSecond)
        ]))

        let after = try XCTUnwrap(history.observe()).historyObservations
        XCTAssertEqual(after.first { $0.mountPath == first }?.seriesID, original)
        XCTAssertEqual(opens[first], 1)
        XCTAssertNil(after.first { $0.mountPath == second })
        let renamedSeries = try XCTUnwrap(after.first { $0.mountPath == renamedSecond }?.seriesID)
        XCTAssertNotEqual(renamedSeries, originalSecond)
    }

    func testMountHistoryDoesNotPersistUnmonitoredOrInvalidatedReadings() throws {
        let path = "/SyntheticMounts/Backup"
        let value = ExternalMountHistory.Reading(name: "Backup", totalBytes: 100, freeBytes: 40)
        let currentOnly = ExternalMountHistory(paths: { [path] }, openMount: { _ in .currentOnly(value) })
        let current = try XCTUnwrap(currentOnly.observe())
        XCTAssertEqual(current.volumes.first?.freeBytes, 40)
        XCTAssertTrue(current.historyObservations.isEmpty)
        XCTAssertTrue(ExternalVolumeUsage.graphCandidates(current: current.volumes, samples: []).isEmpty)

        let removedDuringOpen = ExternalMountHistory(paths: { [path] }, openMount: { _ in
            .monitored(.init(read: { nil }))
        })
        let unavailable = try XCTUnwrap(removedDuringOpen.observe())
        XCTAssertEqual(unavailable.unresolvedMountPaths, [path])
        XCTAssertTrue(unavailable.volumes.isEmpty)
    }

    func testMountInspectionWithoutWatchRequiresStableLocalExternalRoot() throws {
        let path = "/SyntheticMounts/Backup"
        let root = ExternalMountHistory.RootIdentity(device: 7, inode: 2)
        var identity = root
        var mountPath = path
        var isLocal = true
        var isInternal = false
        var replacesRootDuringClassification = false
        let history = ExternalMountHistory(paths: { [path] }, openMount: { path in
            ExternalMountHistory.inspectMount(path, identity: { identity }, fileSystem: {
                .init(path: mountPath, id: [7], isLocal: isLocal, totalBytes: 100, freeBytes: 40)
            }, watch: { nil }, classify: {
                if replacesRootDuringClassification {
                    identity = .init(device: 8, inode: 2)
                }
                return (isInternal, "Backup")
            })
        })

        let inventory = try XCTUnwrap(history.observe())
        XCTAssertEqual(inventory.volumes.first?.freeBytes, 40)
        XCTAssertNil(inventory.volumes.first?.seriesID)
        XCTAssertTrue(inventory.historyObservations.isEmpty)
        XCTAssertTrue(inventory.unresolvedMountPaths.isEmpty)

        mountPath = "/SyntheticMounts"
        XCTAssertEqual(history.observe()?.unresolvedMountPaths, [path])
        mountPath = path
        isLocal = false
        XCTAssertEqual(history.observe()?.volumes, [])
        isLocal = true
        isInternal = true
        XCTAssertEqual(history.observe()?.volumes, [])
        isInternal = false
        replacesRootDuringClassification = true
        XCTAssertEqual(history.observe()?.unresolvedMountPaths, [path])
    }

    func testMountInspectionKeepsCapacityGapsOnlyWithVerifiedContinuity() throws {
        let path = "/SyntheticMounts/Backup"
        let root = ExternalMountHistory.RootIdentity(device: 7, inode: 2)
        let fs = ExternalMountHistory.MountedFileSystem(
            path: path, id: [7], isLocal: true, totalBytes: 100, freeBytes: 40
        )
        var pathFS: ExternalMountHistory.MountedFileSystem? = fs
        var descriptorFS: ExternalMountHistory.MountedFileSystem? = fs
        var pathIdentity: ExternalMountHistory.RootIdentity? = root
        var noInvalidation = true
        var displayName = "Backup"
        let history = ExternalMountHistory(paths: { [path] }, openMount: { path in
            ExternalMountHistory.inspectMount(path, identity: { pathIdentity }, fileSystem: { pathFS },
                                              watch: {
                .init(identity: { root }, fileSystem: { descriptorFS }, hasNoInvalidation: { noInvalidation })
            }, classify: { (false, displayName) })
        })

        let original = try XCTUnwrap(history.observe()?.historyObservations.first)
        XCTAssertNotNil(original.seriesID)
        XCTAssertEqual(original.freeBytes, 40)

        descriptorFS = nil
        let descriptorGap = try XCTUnwrap(history.observe()?.historyObservations.first)
        XCTAssertEqual(descriptorGap.seriesID, original.seriesID)
        XCTAssertNil(descriptorGap.totalBytes)
        XCTAssertNil(descriptorGap.freeBytes)

        descriptorFS = fs
        pathFS = nil
        let pathGap = try XCTUnwrap(history.observe()?.historyObservations.first)
        XCTAssertEqual(pathGap.seriesID, original.seriesID)
        XCTAssertNil(pathGap.totalBytes)
        XCTAssertNil(pathGap.freeBytes)
        pathFS = fs
        XCTAssertEqual(history.observe()?.historyObservations.first, original)

        displayName = "Renamed Backup"
        let url = URL(fileURLWithPath: path)
        history.handleMountNotification(Notification(name: NSWorkspace.didRenameVolumeNotification, userInfo: [
            NSWorkspace.oldVolumeURLUserInfoKey: url,
            NSWorkspace.volumeURLUserInfoKey: url
        ]))
        let renamed = try XCTUnwrap(history.observe()?.historyObservations.first)
        XCTAssertEqual(renamed.name, displayName)
        XCTAssertEqual(renamed.seriesID, original.seriesID)

        noInvalidation = false
        descriptorFS = nil
        XCTAssertEqual(history.observe()?.unresolvedMountPaths, [path])
        noInvalidation = true
        descriptorFS = fs
        let recovered = try XCTUnwrap(history.observe()?.historyObservations.first)
        XCTAssertNotEqual(recovered.seriesID, original.seriesID)

        pathIdentity = nil
        descriptorFS = nil
        XCTAssertEqual(history.observe()?.unresolvedMountPaths, [path])
        pathIdentity = root
        descriptorFS = fs
        XCTAssertNotNil(history.observe()?.historyObservations.first)

        pathFS = nil
        descriptorFS = .init(path: path, id: [8], isLocal: true, totalBytes: 100, freeBytes: 40)
        XCTAssertEqual(history.observe()?.unresolvedMountPaths, [path])
    }

    func testGraphRestoresSeriesByTimeAndIgnoresLegacyUUIDs() throws {
        let previous = ExternalVolumeUsage(name: "Backup", totalBytes: 100, freeBytes: 0, seriesID: UUID())
        let legacy = ExternalVolumeUsage(id: "duplicate", name: "Backup", totalBytes: 200, freeBytes: 30)
        let timestamp = Date()
        let sample = UsageSample(timestamp: timestamp, diskFreeBytes: 50, memoryReclaimableFraction: 0.5,
                                 externalVolumes: [legacy, previous, legacy])
        let neverMeasured = ExternalVolumeUsage(name: "No readings", totalBytes: nil, freeBytes: nil, seriesID: UUID())
        let gap = UsageSample(timestamp: timestamp.addingTimeInterval(30), diskFreeBytes: nil,
                              memoryReclaimableFraction: nil, externalVolumes: [neverMeasured])
        let active = (1...4).map {
            ExternalVolumeUsage(name: "Backup \($0)", totalBytes: 200, freeBytes: 140, seriesID: UUID())
        }
        let candidates = ExternalVolumeUsage.graphCandidates(current: active + [neverMeasured], samples: [sample, gap])
        XCTAssertEqual(candidates.compactMap(\.seriesID), active.compactMap(\.seriesID) + [try XCTUnwrap(previous.seriesID)])
        let restored = try XCTUnwrap(candidates.last)
        XCTAssertEqual(restored.observedAt, timestamp)
        XCTAssertEqual(restored.freeBytes(in: sample), 0)
        XCTAssertNil(restored.freeBytes(in: gap))
        XCTAssertNil(restored.freeBytes)
        XCTAssertNil(legacy.freeBytes(in: sample))
        XCTAssertEqual(ExternalVolumeUsage.graphVolumes(candidates: candidates, hidden: []), active)
        let selected = ExternalVolumeUsage.graphVolumes(candidates: candidates, hidden: [],
                                                        preferred: previous.selectionKey)
        XCTAssertEqual(selected, Array(active.prefix(3)) + [restored])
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
