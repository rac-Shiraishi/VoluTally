import XCTest
import Darwin
@testable import MacStorageMonitor

final class StorageDiagnosticsTests: XCTestCase {
    func testConfiguredRootsAdmitsLegacyFileAndRejectsUnsafeModeAndExcessBytes() throws {
        let home = URL(fileURLWithPath: "/private/tmp/mac-storage-ledger-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("Library/Logs/MacStorageMonitor")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ledger = directory.appendingPathComponent("owned-roots.json")
        let json = #"[{"name":"fixture","path":"/private/tmp/storage-fixture","owner":"fixture owner"}]"#
        try Data(json.utf8).write(to: ledger)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledger.path)
        XCTAssertEqual(StorageDiagnostics.configuredRoots(home: home.path).roots.map(\.name), ["fixture"])
        try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: ledger.path)
        XCTAssertTrue(StorageDiagnostics.configuredRoots(home: home.path).roots.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ledger.path)
        try Data(repeating: 32, count: 65_537).write(to: ledger)
        XCTAssertTrue(StorageDiagnostics.configuredRoots(home: home.path).roots.isEmpty)
    }

    func testReplacementAtTheSamePathIsExcludedFromComparison() throws {
        try withDirectory { directory in
            let root = directory + "/observed"
            let fm = FileManager.default
            try fm.createDirectory(atPath: root, withIntermediateDirectories: false)
            let target = StorageDiagnostics.Root(name: "fixture", path: root, owner: "fixture owner")
            let now = Date()
            let before = StorageSnapshot(timestamp: now, finishedAt: now, freeBytes: 10,
                                         measurements: StorageDiagnostics.measure(roots: [target]), discoveryNotes: [])
            try fm.moveItem(atPath: root, toPath: directory + "/original")
            try fm.createDirectory(atPath: root, withIntermediateDirectories: false)
            let after = StorageSnapshot(timestamp: now, finishedAt: now, freeBytes: 10,
                                        measurements: StorageDiagnostics.measure(roots: [target]), discoveryNotes: [])
            XCTAssertNotNil(before.measurements.first?.rootIdentity)
            XCTAssertNotEqual(before.measurements.first?.rootIdentity, after.measurements.first?.rootIdentity)
            let comparison = StorageComparison.compare(before: before, after: after)
            XCTAssertTrue(comparison.deltas.isEmpty)
            XCTAssertFalse(comparison.stableScope)
        }
    }

    func testRootSymlinkIsNotReportedAsMeasured() throws {
        try withDirectory { directory in
            let alias = directory + "/alias"
            XCTAssertEqual(symlink(directory, alias), 0)
            let measurement = try XCTUnwrap(StorageDiagnostics.measure(
                roots: [.init(name: "alias", path: alias, owner: "test")]).first)
            XCTAssertEqual(measurement.state, .unavailable)
            XCTAssertFalse(measurement.complete)
            XCTAssertEqual(measurement.entries, 0)
        }
    }

    func testDiagnosticCommandBoundsAndRecovery() throws {
        func run(_ executable: String, _ argument: String, timeout: TimeInterval, limit: Int)
            -> Result<Data, StorageDiagnostics.DiagnosticCommandFailure> {
            StorageDiagnostics.runDiagnosticCommand(executable, arguments: [argument], timeout: timeout, limit: limit)
        }
        XCTAssertEqual(run("/bin/sleep", "1", timeout: 0.05, limit: 3), .failure(.timeout))
        XCTAssertEqual(run("/bin/echo", "abc", timeout: 1, limit: 3), .failure(.outputLimit))
        XCTAssertEqual(try run("/bin/echo", "abc", timeout: 1, limit: 4).get(), Data("abc\n".utf8))
    }

    func testLargeUserOwnedRootsAreDisjointAndExplicit() {
        let home = "/Users/example"
        let roots = StorageDiagnostics.monitoredUserRoots(home: home)
        XCTAssertEqual(Set(roots.map(\.name)), Set([
            "Apple 壁紙データ", "Xcode DeviceSupport", "Docker コンテナデータ"
        ]))
        XCTAssertEqual(Set(roots.map(\.path)).count, roots.count)
        XCTAssertTrue(roots.allSatisfy { $0.path.hasPrefix(home + "/") && !$0.owner.isEmpty })
    }

    private func withDirectory(_ body: (String) throws -> Void) throws {
        let root = "/private/tmp/storage-diagnostics-test-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try body(root)
    }

    private func makeHelper(in root: String, note: String, command: String) throws -> URL {
        let snapshot = StorageSnapshot(timestamp: Date(), finishedAt: Date(), freeBytes: 42,
                                       swapUsedBytes: nil, measurements: [], discoveryNotes: [note])
        try JSONEncoder().encode(snapshot).write(to: URL(fileURLWithPath: root + "/payload.json"))
        let helper = URL(fileURLWithPath: root + "/helper")
        try ("#!/bin/sh\n" + command + "\n").write(to: helper, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(helper.path, 0o700), 0)
        return helper
    }

    func testHelperDrainsLargeSnapshotWhileRunning() throws {
        try withDirectory { root in
            let note = String(repeating: "x", count: 1024 * 1024)
            let helper = try makeHelper(in: root, note: note, command: #"exec /bin/cat "${0%/*}/payload.json""#)
            let snapshot = StorageDiagnostics.collectUsingHelper(helper, freeBytes: 0, timeout: 5)
            XCTAssertEqual(snapshot.freeBytes, 42)
            XCTAssertTrue(snapshot.discoveryNotes == [note])
        }
    }

    func testHelperClosingStdoutStillTimesOutIfItDoesNotExit() throws {
        try withDirectory { root in
            let helper = try makeHelper(in: root, note: "must not publish", command: #"""
                /bin/cat "${0%/*}/payload.json"
                exec >/dev/null
                exec /bin/sleep 10
                """#)
            let start = ProcessInfo.processInfo.systemUptime
            let snapshot = StorageDiagnostics.collectUsingHelper(helper, freeBytes: 0, timeout: 0.35)
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
            XCTAssertEqual(snapshot.freeBytes, 0)
            XCTAssertEqual(snapshot.discoveryNotes, ["storage diagnostics helper hard timeout; no partial measurements promoted"])
        }
    }

    func testHelperOutputLimitDoesNotPromoteTruncatedSnapshot() throws {
        try withDirectory { root in
            let helper = try makeHelper(in: root, note: String(repeating: "x", count: 64 * 1024),
                                        command: #"exec /bin/cat "${0%/*}/payload.json""#)
            let snapshot = StorageDiagnostics.collectUsingHelper(helper, freeBytes: 0, timeout: 5, outputLimit: 8 * 1024)
            XCTAssertEqual(snapshot.freeBytes, 0)
            XCTAssertEqual(snapshot.discoveryNotes, ["storage diagnostics helper output limit reached; no partial measurements promoted"])
        }
    }

    func testRealGitWorktreeDiscoveryReachesEOF() throws {
        try withDirectory { root in
            let repo = root + "/repo"
            let worktree = root + "/registered tree"
            func git(_ args: [String]) throws {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                process.arguments = args
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0)
            }
            try git(["init", repo])
            try git(["-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-m", "fixture"])
            try git(["-C", repo, "worktree", "add", "--detach", worktree])
            let result = StorageDiagnostics.registeredWorktrees(repo)
            XCTAssertEqual(Set(result.paths), Set([repo, worktree]))
            XCTAssertFalse(result.notes.contains { $0.contains("incomplete") })
        }
    }
    func testHardlinksAndOverlappingRootsAreCountedOnce() throws {
        try withDirectory { root in
            let child = root + "/child"
            try FileManager.default.createDirectory(atPath: child, withIntermediateDirectories: false)
            try Data(repeating: 42, count: 4096).write(to: URL(fileURLWithPath: child + "/a"))
            XCTAssertEqual(link(child + "/a", child + "/b"), 0)
            let one = StorageDiagnostics.measure(roots: [.init(name: "root", path: root, owner: "test")])
            let overlap = StorageDiagnostics.measure(roots: [.init(name: "root", path: root, owner: "test"), .init(name: "child", path: child, owner: "test")])
            XCTAssertTrue(one.allSatisfy(\.complete))
            XCTAssertTrue(overlap.allSatisfy(\.complete))
            XCTAssertEqual(one.reduce(0) { $0 + $1.entries }, 3)
            XCTAssertEqual(one.reduce(0) { $0 + $1.logicalBytes }, overlap.reduce(0) { $0 + $1.logicalBytes })
            XCTAssertEqual(one.reduce(0) { $0 + $1.allocatedBytes }, overlap.reduce(0) { $0 + $1.allocatedBytes })
        }
    }
    func testSymlinksAreNotFollowedIncludingAncestor() throws {
        try withDirectory { root in
            let outside = root + "/outside"
            let scan = root + "/scan"
            try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(atPath: scan, withIntermediateDirectories: false)
            try Data(repeating: 3, count: 65536).write(to: URL(fileURLWithPath: outside + "/payload"))
            try FileManager.default.createSymbolicLink(atPath: scan + "/link", withDestinationPath: outside)
            let result = StorageDiagnostics.measure(roots: [.init(name: "scan", path: scan, owner: "test")])
            XCTAssertEqual(result[0].entries, 2)
            XCTAssertLessThan(result[0].logicalBytes, 65536)
            let ancestor = StorageDiagnostics.measure(roots: [.init(name: "unsafe", path: scan + "/link/payload", owner: "test")])
            XCTAssertFalse(ancestor[0].complete)
            XCTAssertEqual(ancestor[0].entries, 0)
        }
    }
    func testEntryBudgetIsGlobalAndFairAndMarksPartial() throws {
        try withDirectory { root in
            var roots: [StorageDiagnostics.Root] = []
            for i in 0..<3 {
                let path = root + "/\(i)"
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
                for j in 0..<10 { try Data([1]).write(to: URL(fileURLWithPath: path + "/\(j)")) }
                roots.append(.init(name: "\(i)", path: path, owner: "test"))
            }
            let result = StorageDiagnostics.measure(roots: roots, maximumEntries: 6)
            XCTAssertEqual(result.map(\.entries), [2, 2, 2])
            XCTAssertTrue(result.allSatisfy { !$0.complete && $0.reason == "entry budget reached" })
            let timed = StorageDiagnostics.measure(roots: roots, timeBudget: 0)
            XCTAssertTrue(timed.allSatisfy { !$0.complete && $0.reason == "time budget reached" })
        }
    }
    func testMusicCachePreferenceControlsMeasurementAndComparison() throws {
        try withDirectory { home in
            let off = StorageDiagnostics.userCacheRoot(home: home)
            let on = StorageDiagnostics.userCacheRoot(home: home, includeMusicCaches: true)
            let media = off.path + "/com.apple.MusicCache"
            try FileManager.default.createDirectory(atPath: media, withIntermediateDirectories: true)
            try Data(repeating: 0, count: 32_768).write(to: URL(fileURLWithPath: media + "/fixture"))
            try Data([0]).write(to: URL(fileURLWithPath: off.path + "/ordinary"))
            let excluded = try XCTUnwrap(StorageDiagnostics.measure(roots: [off]).first)
            let included = try XCTUnwrap(StorageDiagnostics.measure(roots: [on]).first)
            XCTAssertTrue(excluded.complete && included.complete)
            XCTAssertEqual(excluded.entries, 2)
            XCTAssertEqual(included.entries, 4)
            XCTAssertGreaterThan(included.logicalBytes - excluded.logicalBytes, 32_768)

            func snapshot(_ item: StorageMeasurement) -> StorageSnapshot {
                StorageSnapshot(timestamp: Date(), finishedAt: Date(), freeBytes: 0,
                                swapUsedBytes: nil, measurements: [item], discoveryNotes: [])
            }
            let comparison = StorageComparison.compare(before: snapshot(excluded), after: snapshot(included))
            XCTAssertTrue(comparison.deltas.isEmpty)
            XCTAssertNil(comparison.unexplainedFreeDeltaBytes)
            var legacy = excluded
            legacy.excludedChildPrefixes = nil
            let legacyComparison = StorageComparison.compare(before: snapshot(legacy), after: snapshot(included))
            XCTAssertTrue(legacyComparison.deltas.isEmpty)
        }
    }

    func testMusicCacheOptInIsPassedToHelperOnlyWhenEnabled() throws {
        try withDirectory { root in
            let automatic = try makeHelper(in: root, note: "default invocation", command: #"""
                [ "$#" -eq 1 ] && exec /bin/cat "${0%/*}/payload.json"
                exit 64
                """#)
            XCTAssertEqual(StorageDiagnostics.collectUsingHelper(automatic, freeBytes: 0).freeBytes, 42)
            let optIn = try makeHelper(in: root, note: "opt in", command: #"""
                [ "$#" -eq 2 ] && [ "$2" = --include-music-caches ] && exec /bin/cat "${0%/*}/payload.json"
                exit 64
                """#)
            XCTAssertEqual(StorageDiagnostics.collectUsingHelper(optIn, freeBytes: 0).freeBytes, 0)
            XCTAssertEqual(StorageDiagnostics.collectUsingHelper(optIn, freeBytes: 0, includeMusicCaches: true).freeBytes, 42)
        }
    }

    func testFamilyExclusionAndMissingPaths() throws {
        try withDirectory { root in
            let family = root + "/family"
            try FileManager.default.createDirectory(atPath: family, withIntermediateDirectories: false)
            try Data([1, 2, 3]).write(to: URL(fileURLWithPath: family + "/a"))
            let result = StorageDiagnostics.measure(roots: [.init(name: "rest", path: root, owner: "test", excluded: [family]), .init(name: "family", path: family, owner: "test"), .init(name: "missing", path: root + "/missing", owner: "test")])
            XCTAssertEqual(result[0].entries, 1)
            XCTAssertEqual(result[1].entries, 2)
            XCTAssertFalse(result[2].complete)
        }
    }
}
