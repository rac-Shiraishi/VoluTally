import Foundation
import Darwin

struct StorageMeasurement: Codable {
    var name: String
    var path: String
    var owner: String
    var allocatedBytes: Int64 = 0
    var logicalBytes: Int64 = 0
    var entries: Int = 0
    var complete: Bool = true
    var reason: String?
    var state: StoragePathState? = nil
    var rootIdentity: StorageRootIdentity? = nil
}

struct StorageRootIdentity: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let birthSeconds: Int
    let birthNanoseconds: Int

    var commandArgument: String { "\(device):\(inode):\(birthSeconds):\(birthNanoseconds)" }

    init(_ metadata: stat) {
        device = metadata.st_dev
        inode = metadata.st_ino
        birthSeconds = metadata.st_birthtimespec.tv_sec
        birthNanoseconds = metadata.st_birthtimespec.tv_nsec
    }
}

struct StorageSnapshot: Codable {
    var timestamp: Date
    var finishedAt: Date
    var freeBytes: Int64
    var swapUsedBytes: Int64?
    var measurements: [StorageMeasurement]
    var discoveryNotes: [String]
    var transient: TransientObservation? = nil
}

enum StorageDiagnostics {
    static func collectUsingHelper(
        _ executable: URL,
        freeBytes: Int64,
        timeout: TimeInterval = 50,
        outputLimit: Int = 16 * 1024 * 1024
    ) -> StorageSnapshot {
        let started = Date()
        func incomplete(_ reason: String) -> StorageSnapshot {
            StorageSnapshot(timestamp: started, finishedAt: Date(), freeBytes: freeBytes,
                            swapUsedBytes: nil, measurements: [], discoveryNotes: [reason])
        }

        let process = Process()
        let output = Pipe()
        let reader = output.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            return incomplete("storage diagnostics helper pipe setup failed")
        }
        process.executableURL = executable
        process.arguments = [String(freeBytes)]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { return incomplete("storage diagnostics helper unavailable: \(error.localizedDescription)") }
        try? output.fileHandleForWriting.close()
        defer {
            if process.isRunning {
                process.terminate()
                let grace = ProcessInfo.processInfo.systemUptime + 0.5
                while process.isRunning && ProcessInfo.processInfo.systemUptime < grace {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                // Process reaps the child asynchronously, including after SIGKILL.
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var eof = false
        while !eof || process.isRunning {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                return incomplete("storage diagnostics helper hard timeout; no partial measurements promoted")
            }
            if eof {
                // A helper may close stdout while still doing work.
                Thread.sleep(forTimeInterval: min(remaining, 0.02))
                continue
            }

            var readiness = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&readiness, 1, Int32((min(remaining, 0.02) * 1_000).rounded(.up)))
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return incomplete("storage diagnostics helper pipe read failed") }

            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard count <= outputLimit - data.count else {
                    return incomplete("storage diagnostics helper output limit reached; no partial measurements promoted")
                }
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                eof = true
            } else if errno != EAGAIN && errno != EINTR {
                return incomplete("storage diagnostics helper pipe read failed")
            }
        }

        guard process.terminationStatus == 0,
              let snapshot = try? JSONDecoder().decode(StorageSnapshot.self, from: data) else {
            return incomplete("storage diagnostics helper returned no valid snapshot")
        }
        return snapshot
    }

    struct Root {
        var name: String
        var path: String
        var owner: String
        var excluded: Set<String> = []
    }
    private struct Identity: Hashable { let device: Int32; let inode: UInt64 }

    static func collect(freeBytes: Int64) -> StorageSnapshot {
        let start = Date()
        let memory = TransientDiagnostics.systemMemory()
        let deleted = TransientDiagnostics.deletedOpenFiles()
        let tempPath = TransientDiagnostics.userTempPath()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var roots = [Root(name: "Simulator デバイス", path: home + "/Library/Developer/CoreSimulator/Devices", owner: "既存監視対象: Xcode"),
                     Root(name: "Xcode DerivedData", path: home + "/Library/Developer/Xcode/DerivedData", owner: "既存監視対象: Xcode"),
                     Root(name: "ユーザーキャッシュ", path: home + "/Library/Caches", owner: "既存監視対象: ユーザー"),
                     Root(name: "ユーザーキャッシュ", path: home + "/.cache", owner: "既存監視対象: ユーザー"),
                     Root(name: "npm キャッシュ", path: home + "/.npm", owner: "既存監視対象: npm")]
        var notes = ["稼働中の非原子的なmetadata標本です。走査中の変更・削除で差が出る場合があります。上限はsoft deadlineでありOS I/O停止の厳密な時間保証はありません。", "割当容量は st_blocks × 512。hardlink は全対象共通の device/inode で一度だけ計上。APFS clone・snapshot の排他的物理容量や削除回収量ではありません。", "対象外領域は未調査。登録のない tmp・隔離・作業領域の自動推測や全 host 探索は行いません。"]
        #if LOCAL_DIAGNOSTIC_CONFIGURATION
        let local = LocalDiagnosticConfiguration.repositoryRoots()
        roots.append(contentsOf: local.roots)
        notes.append(contentsOf: local.notes)
        #endif
        let configured = configuredRoots(home: home)
        roots.append(contentsOf: configured.roots)
        notes.append(contentsOf: configured.notes)
        if let tempPath { roots.append(Root(name: "ユーザー専用一時領域", path: tempPath, owner: "confstr current UID \(getuid()) validated")) }
        else { notes.append("current UID user temp unavailable or ownership/symlink validation failed") }
        // Preserve the established round-robin scan. Large additional roots are
        // disjoint and get their own small budget so they cannot consume the
        // repository/cache scan's global entry budget.
        var scan = measure(roots: roots, maximumEntries: 1_500_000, timeBudget: max(0, 35 - Date().timeIntervalSince(start)))
        for root in monitoredUserRoots(home: home) {
            scan.append(contentsOf: measure(roots: [root], maximumEntries: 100_000,
                                            timeBudget: max(0, min(2, 45 - Date().timeIntervalSince(start)))))
        }
        return StorageSnapshot(timestamp: start, finishedAt: Date(), freeBytes: freeBytes,
                               swapUsedBytes: memory.swapUsedBytes,
                               measurements: scan, discoveryNotes: notes,
                               transient: TransientObservation(memory: memory, deletedOpenFiles: deleted, userTempPath: tempPath, notes: []))
    }

    // Large, user-owned roots observed outside the original cache/repository scope.
    // Keep these disjoint from the existing roots so global inode deduplication does
    // not make ordinary comparisons depend on root order.
    static func monitoredUserRoots(home: String) -> [Root] {
        [
            Root(name: "Apple 壁紙データ", path: home + "/Library/Application Support/com.apple.wallpaper", owner: "ユーザーLibrary: Apple wallpaper"),
            Root(name: "Xcode DeviceSupport", path: home + "/Library/Developer/Xcode/iOS DeviceSupport", owner: "ユーザーLibrary: Xcode"),
            Root(name: "Docker コンテナデータ", path: home + "/Library/Containers/com.docker.docker", owner: "ユーザーLibrary: Docker Desktop")
        ]
    }

    static func collectBroad(freeBytes: Int64, helper: URL) -> StorageSnapshot {
        let start = Date()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let measurements = monitoredUserRoots(home: home).map { measureWithDU($0, helper: helper, timeout: 4) }
        return StorageSnapshot(timestamp: start, finishedAt: Date(), freeBytes: freeBytes,
                               swapUsedBytes: nil, measurements: measurements,
                               discoveryNotes: ["追加大容量領域は各rootを独立したdu subprocessで計測。4秒で終了しないrootはpartial。領域間の合計はhardlinkを二重計上し得るため算出しません。"])
    }

    private static func measureWithDU(_ root: Root, helper: URL, timeout: TimeInterval) -> StorageMeasurement {
        var value = StorageMeasurement(name: root.name, path: root.path, owner: root.owner,
                                       complete: false, state: .unavailable)
        guard let directory = openRootDirectory(root.path) else {
            if errno == ENOENT { value.state = .absent; value.reason = "root absent" }
            else { value.reason = "root unavailable or symbolic-link ancestor" }
            return value
        }
        close(directory.fd)
        let result = runDiagnosticCommand(helper.path,
                                          arguments: ["--du", root.path, directory.identity.commandArgument],
                                          timeout: timeout, limit: 8192)
        guard case let .success(data) = result,
              let first = String(decoding: data, as: UTF8.self).split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).first,
              let kib = Int64(first), kib >= 0, kib <= Int64.max / 1024 else {
            if case let .failure(reason) = result { value.reason = "du " + reason.rawValue }
            else { value.reason = "du result unavailable" }
            return value
        }
        value.rootIdentity = directory.identity
        value.allocatedBytes = kib * 1024
        value.complete = true; value.state = .present
        value.reason = "allocated-only du measurement; logical bytes and entries unavailable"
        return value
    }

    // Round-robin, descriptor-relative metadata traversal avoids Foundation's
    // per-entry URL/property work. O_NOFOLLOW also rejects directory replacement
    // with a symlink between metadata lookup and opening the child.
    static func measure(roots: [Root], maximumEntries: Int = 1_000_000, timeBudget: TimeInterval = 20) -> [StorageMeasurement] {
        let deadline = Date().addingTimeInterval(max(0, timeBudget))
        var seen: Set<Identity> = []
        var count = 0
        final class Cursor {
            var measurement: StorageMeasurement
            var stack: [(path: String, directory: UnsafeMutablePointer<DIR>)] = []
            var initial = true
            var finished = false
            init(_ root: Root) {
                measurement = StorageMeasurement(name: root.name, path: root.path, owner: root.owner)
            }
            func fail(_ reason: String) {
                measurement.complete = false
                measurement.reason = reason
            }
            deinit { for frame in stack { closedir(frame.directory) } }
        }
        let cursors = roots.map(Cursor.init)
        while cursors.contains(where: { !$0.finished }) && count < maximumEntries && Date() < deadline {
            for (index, cursor) in cursors.enumerated() where !cursor.finished {
                if count >= maximumEntries || Date() >= deadline { break }
                let isRoot = cursor.initial
                cursor.initial = false
                var metadata = stat()
                let path: String
                let name: String
                let parentFD: Int32
                var openedParent: Int32 = -1
                defer { if openedParent >= 0 { close(openedParent) } }
                if isRoot {
                    path = roots[index].path
                    guard let location = openParent(of: path) else {
                        cursor.measurement.state = errno == ENOENT ? .absent : .unavailable
                        cursor.fail("parent unavailable; traversal refused")
                        cursor.finished = true
                        continue
                    }
                    openedParent = location.fd
                    parentFD = location.fd
                    name = location.name
                } else {
                    guard let frame = cursor.stack.last else { cursor.finished = true; continue }
                    errno = 0
                    guard let entry = readdir(frame.directory) else {
                        if errno != 0 { cursor.fail("enumeration error (errno \(errno))") }
                        closedir(frame.directory)
                        cursor.stack.removeLast()
                        if cursor.stack.isEmpty { cursor.finished = true }
                        continue
                    }
                    name = withUnsafePointer(to: &entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                    }
                    if name == "." || name == ".." { continue }
                    path = frame.path + "/" + name
                    parentFD = dirfd(frame.directory)
                }
                count += 1
                if roots[index].excluded.contains(path) { continue }
                guard fstatat(parentFD, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if isRoot { cursor.measurement.state = errno == ENOENT ? .absent : .unavailable }
                    cursor.fail("metadata unavailable (errno \(errno)); absent, permission, or concurrent change")
                    if isRoot { cursor.finished = true }
                    continue
                }
                if isRoot {
                    if metadata.st_mode & S_IFMT == S_IFLNK {
                        cursor.measurement.state = .unavailable
                        cursor.fail("symbolic-link root; traversal refused")
                        cursor.finished = true
                        continue
                    }
                    cursor.measurement.state = .present
                    cursor.measurement.rootIdentity = StorageRootIdentity(metadata)
                }
                let directory = (metadata.st_mode & S_IFMT) == S_IFDIR
                let identity = Identity(device: metadata.st_dev, inode: metadata.st_ino)
                guard seen.insert(identity).inserted else {
                    if isRoot { cursor.finished = true }
                    continue
                }
                cursor.measurement.entries += 1
                cursor.measurement.allocatedBytes += Int64(metadata.st_blocks) * 512
                cursor.measurement.logicalBytes += Int64(metadata.st_size)
                if directory {
                    let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else {
                        cursor.fail("directory unavailable (errno \(errno))")
                        if isRoot { cursor.finished = true }
                        continue
                    }
                    var opened = stat()
                    guard fstat(fd, &opened) == 0, opened.st_dev == metadata.st_dev, opened.st_ino == metadata.st_ino else {
                        close(fd)
                        cursor.fail("directory changed during scan")
                        if isRoot { cursor.finished = true }
                        continue
                    }
                    if let stream = fdopendir(fd) { cursor.stack.append((path, stream)) }
                    else {
                        let error = errno
                        close(fd)
                        cursor.fail("enumeration unavailable (errno \(error))")
                        if isRoot { cursor.finished = true }
                    }
                } else if isRoot { cursor.finished = true }
            }
        }
        for cursor in cursors where !cursor.finished {
            if cursor.measurement.state == nil { cursor.measurement.state = .unavailable }
            cursor.measurement.complete = false
            cursor.measurement.reason = [cursor.measurement.reason, count >= maximumEntries ? "entry budget reached" : "time budget reached"].compactMap { $0 }.joined(separator: "; ")
        }
        return cursors.map(\.measurement)
    }

    static func openRootDirectory(_ path: String) -> (fd: Int32, identity: StorageRootIdentity)? {
        guard let parent = openParent(of: path) else { return nil }
        let fd = openat(parent.fd, parent.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let openError = errno
        close(parent.fd)
        guard fd >= 0 else { errno = openError; return nil }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else {
            let error = errno
            close(fd)
            errno = error
            return nil
        }
        return (fd, StorageRootIdentity(metadata))
    }

    // Traverse from the filesystem root. Each lookup uses the directory
    // descriptor from the previous component and refuses symbolic links.
    private static func openParent(of path: String) -> (fd: Int32, name: String)? {
        guard path.hasPrefix("/"), !path.contains("\0") else { errno = EINVAL; return nil }
        var components = path.split(separator: "/")
        guard !components.contains("."), !components.contains("..") else { errno = EINVAL; return nil }
        let name = components.popLast().map(String.init) ?? "."
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open("/", flags)
        guard fd >= 0 else { return nil }
        for component in components {
            let next = openat(fd, String(component), flags)
            let error = errno
            close(fd)
            guard next >= 0 else { errno = error; return nil }
            fd = next
        }
        return (fd, name)
    }

    private struct ConfiguredRoot: Decodable { let name: String; let path: String; let owner: String }
    static func configuredRoots(home: String) -> (roots: [Root], notes: [String]) {
        let path = home + "/Library/Logs/MacStorageMonitor/owned-roots.json"
        let rejected = ([], ["owned-roots.json rejected: expected a user-owned regular file, at most 64 records / 64 KiB"]) as ([Root], [String])
        guard let parent = openParent(of: path) else { return errno == ENOENT ? ([], []) : rejected }
        defer { close(parent.fd) }
        let fd = openat(parent.fd, parent.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? ([], []) : rejected }
        defer { close(fd) }
        var info = stat()
        let limit = 65_536
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), (info.st_mode & 0o022) == 0,
              info.st_size <= limit else { return rejected }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, min(buffer.count, limit + 1 - data.count))
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, count <= limit - data.count else { return rejected }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let items = try? JSONDecoder().decode([ConfiguredRoot].self, from: data),
              items.count <= 64 else { return rejected }
        var roots: [Root] = []
        var notes: [String] = []
        for item in items {
            guard let canonical = TransientDiagnostics.canonicalPath(item.path), canonical.hasPrefix("/private/tmp/"), canonical != "/private/tmp/",
                  !item.owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !item.name.isEmpty else {
                notes.append("owned-roots.json record rejected: explicit tmp child and ownership required")
                continue
            }
            roots.append(Root(name: item.name, path: canonical, owner: item.owner))
        }
        notes.append("明示所有台帳 owned-roots.json: \(roots.count) 件。所有記載は調査範囲の根拠であり回収許可ではありません。")
        return (roots, notes)
    }

    static func registeredWorktrees(_ repo: String) -> (paths: [String], notes: [String]) {
        let data: Data
        switch runDiagnosticCommand("/usr/bin/git", arguments: ["-C", repo, "worktree", "list", "--porcelain", "-z"],
                                    timeout: 2, limit: 256 * 1024,
                                    environment: ["GIT_OPTIONAL_LOCKS": "0", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]) {
        case let .success(output): data = output
        case let .failure(reason):
            return ([], [repo + ": worktree discovery " + reason.rawValue + "; no partial paths admitted"])
        }
        let paths = String(decoding: data, as: UTF8.self).split(separator: "\0").compactMap { field -> String? in
            guard field.hasPrefix("worktree /") else { return nil }
            let path = String(field.dropFirst("worktree ".count))
            return path.hasPrefix("/tmp/") ? "/private" + path : path
        }
        return (paths, [repo + ": git registration returned \(paths.count) worktree(s)"])
    }

    enum DiagnosticCommandFailure: String, Error {
        case unavailable, failed
        case pipe = "pipe failed"
        case timeout = "time budget reached"
        case outputLimit = "output limit reached"
    }

    static func runDiagnosticCommand(
        _ executable: String, arguments: [String], timeout: TimeInterval, limit: Int,
        environment: [String: String] = [:]
    ) -> Result<Data, DiagnosticCommandFailure> {
        let process = Process()
        let output = Pipe()
        let reader = output.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return .failure(.pipe) }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"].merging(environment) { _, value in value }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .failure(.unavailable) }
        try? output.fileHandleForWriting.close()
        defer {
            if process.isRunning {
                process.terminate()
                let grace = ProcessInfo.processInfo.systemUptime + 0.1
                while process.isRunning && ProcessInfo.processInfo.systemUptime < grace {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var ended = false
        while !ended || process.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return .failure(.timeout) }
            if !ended {
                let count = read(fd, &buffer, min(buffer.count, limit - data.count + 1))
                if count > 0 {
                    guard count <= limit - data.count else { return .failure(.outputLimit) }
                    data.append(contentsOf: buffer.prefix(count))
                    continue
                }
                if count == 0 { ended = true }
                else if errno != EAGAIN && errno != EINTR { return .failure(.pipe) }
            }
            if !ended || process.isRunning { Thread.sleep(forTimeInterval: 0.005) }
        }
        return process.terminationStatus == 0 ? .success(data) : .failure(.failed)

    }
}
