import CoreFoundation
import Foundation
import Darwin

/// All application log producers share this lock. Unknown and undecodable files are never reclaimed.
final class RetainedLogs {
    static let lock = NSRecursiveLock()
    struct Status {
        var bytes = 0
        var backupBytes = 0
        var protectedFiles: [String] = []
        var lastMaintenance: Date?
        var lastError: String?
        var limit = 1_000_000_000
        var summary: String {
            let formatter = DateFormatter(); formatter.dateStyle = .short; formatter.timeStyle = .short
            let amount = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal)
            let ceiling = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .decimal)
            return "ログ保存: \(amount) / \(ceiling)、移行元 \(ByteCountFormatter.string(fromByteCount: Int64(backupBytes), countStyle: .decimal))、保護対象 \(protectedFiles.count)件、最終整理 \(lastMaintenance.map { formatter.string(from: $0) } ?? "未実行")、\(lastError ?? "正常")"
        }
    }
    enum Failure: Error { case unsafePath(String), corruptLog, capacity, invalidRecord, staging(Error) }
    private enum Format { case array, snapshots, lines, legacy }
    private struct Policy { let days: Double; let format: Format }
    private struct Record { let date: Date; let data: Data }
    private static let policies: [String: Policy] = [
        "capacity-samples.jsonl": Policy(days: 30, format: .lines),
        "storage-snapshots.json": Policy(days: 7, format: .snapshots),
        "broad-storage-snapshots.json": Policy(days: 7, format: .snapshots),
        "storage-hourly-snapshots.json": Policy(days: 90, format: .snapshots),
        "capacity-trend-events.json": Policy(days: 90, format: .array),
        "disk-drop-episodes.json": Policy(days: 90, format: .array),
        "disk-drop-events.log": Policy(days: 90, format: .legacy)
    ]
    let root: URL
    let byteLimit: Int
    private var current = Status()
    private var corruptNames: Set<String> = []
    private var lastMaintenanceAttempt: Date?
    private var lastMaintenanceFailure: Error?
    private struct LineState {
        let stamp: String
        let last: Date?
        let terminated: Bool
    }
    private var validatedLines: [String: LineState] = [:]
    var status: Status { Self.lock.lock(); defer { Self.lock.unlock() }; return current }
    // Injection permits proving failed replacements preserve existing data.
    private let atomicWrite: (Data, URL) throws -> Void
    private let publishLines: (URL, URL) throws -> Void
    init(root: URL, byteLimit: Int = 1_000_000_000,
         atomicWrite: @escaping (Data, URL) throws -> Void = RetainedLogs.writePrivate,
         publishLines: @escaping (URL, URL) throws -> Void = RetainedLogs.renameFile) {
        self.root = root.absoluteURL; self.byteLimit = max(0, byteLimit); self.atomicWrite = atomicWrite; self.current.limit = self.byteLimit
        self.publishLines = publishLines
    }
    private func guarded<T>(_ work: () throws -> T) throws -> T {
        Self.lock.lock(); defer { Self.lock.unlock() }
        do { return try work() }
        catch { current.lastError = String(describing: error); throw error }
    }
    func validateRoot() throws {
        let fm = FileManager.default
        // Do not follow a changed root or a symlink in its ancestry.
        var node = root
        while node.path != "/" {
            if let attrs = try? fm.attributesOfItem(atPath: node.path), attrs[.type] as? FileAttributeType == .typeSymbolicLink { throw Failure.unsafePath(node.path) }
            node.deleteLastPathComponent()
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafePath(root.path) }
        defer { close(fd) }
        try Self.restrict(fd, at: root, mode: 0o700, kind: S_IFDIR)
    }
    private static func restrict(_ fd: Int32, at url: URL, mode: mode_t, kind: mode_t) throws {
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == kind, kind == S_IFDIR || metadata.st_nlink == 1 else {
            throw Failure.unsafePath(url.path)
        }
        guard metadata.st_mode & 0o777 == mode || fchmod(fd, mode) == 0 else {
            throw Failure.unsafePath(url.path)
        }
    }
    private static func renameFile(_ source: URL, _ destination: URL) throws {
        guard rename(source.path, destination.path) == 0 else { throw POSIXError(.EIO) }
    }

    private static func writePrivate(_ data: Data, _ url: URL) throws {
        var template = Array(url.deletingLastPathComponent().appendingPathComponent(".mac-storage-log.XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let staging = String(cString: template)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlink(staging)
        }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(staging, url.path) == 0 else { throw POSIXError(.EIO) }
    }
    private func name(_ url: URL) throws -> String {
        guard url.deletingLastPathComponent().path == root.path,
              Self.isManagedName(url.lastPathComponent) else { throw Failure.unsafePath(url.path) }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            guard errno == ENOENT else { throw Failure.unsafePath(url.path) }
        } else {
            defer { close(fd) }
            try Self.restrict(fd, at: url, mode: 0o600, kind: S_IFREG)
        }
        return url.lastPathComponent
    }
    private static func isManagedName(_ name: String) -> Bool {
        policies[name] != nil || (name.hasSuffix(".jsonl")
            && policies[String(name.dropLast())]?.format == .snapshots)
    }

    @discardableResult private func inventory() throws -> Int {
        try validateRoot()
        var total = 0; var archived = 0; var protected: [String] = []
        func visit(_ directory: URL) throws {
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let type = attrs[.type] as? FileAttributeType
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                let isBackup = directory.path == root.path && type == .typeRegular
                    && Self.policies[url.lastPathComponent]?.format == .snapshots
                    && isArchived(url)
                guard size >= 0 else { throw Failure.capacity }
                if isBackup && size <= byteLimit / 2 - archived {
                    archived += size
                } else {
                    guard total <= Int.max - size else { throw Failure.capacity }
                    total += size
                }
                if directory.path != root.path || isBackup || !Self.isManagedName(url.lastPathComponent) || type != .typeRegular {
                    if protected.count < 64 { protected.append(String(url.path.dropFirst(root.path.count + 1))) }
                }
                if type == .typeDirectory { try visit(url) }
            }
        }
        try visit(root); current.bytes = total; current.backupBytes = archived; current.protectedFiles = Array(Set(protected).union(corruptNames)).sorted().prefix(64).map { $0 }
        return total
    }
    private func read(_ url: URL) throws -> Data {
        guard url.deletingLastPathComponent().path == root.path, Self.policies[url.lastPathComponent] != nil else {
            throw Failure.unsafePath(url.path)
        }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return Data() }
        guard fd >= 0 else { throw Failure.unsafePath(url.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try Self.restrict(fd, at: url, mode: 0o600, kind: S_IFREG)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw Failure.unsafePath(url.path) }
        guard metadata.st_size <= byteLimit else { throw Failure.capacity }
        if metadata.st_size == 0, Self.policies[url.lastPathComponent]?.format == .array { throw Failure.corruptLog }
        let data = try handle.read(upToCount: Int(metadata.st_size) == Int.max ? Int.max : Int(metadata.st_size) + 1) ?? Data()
        guard data.count == metadata.st_size else { throw Failure.unsafePath(url.path) }
        return data
    }
    static func capacityFields(from data: Data) -> [String: Any]? {
        guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              fields["ts"] is String else { return nil }
        if let version = (fields["capacity_version"] as? NSNumber)?.intValue, version == 2 || version == 3 {
            let numericKeys = ["free_bytes", "total_bytes", "reclaimable_memory_bytes"]
            guard numericKeys.allSatisfy({ key in
                guard let value = fields[key] else { return true }
                return (value as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() && $0.int64Value >= 0 } ?? false
            }) else { return nil }
            if let volumes = fields["external_volumes"] {
                guard JSONSerialization.isValidJSONObject(volumes),
                      let encoded = try? JSONSerialization.data(withJSONObject: volumes),
                      (try? JSONDecoder().decode([ExternalVolumeUsage].self, from: encoded)) != nil else { return nil }
            }
        } else {
            guard fields["free_bytes"] is NSNumber,
                  fields["reclaimable_memory_bytes"] is NSNumber else { return nil }
        }
        return fields
    }
    static func capacitySample(from data: Data, dateParser: ISO8601DateFormatter,
                               physicalMemory: UInt64) -> UsageSample? {
        guard let json = capacityFields(from: data),
              let timestampText = json["ts"] as? String,
              let timestamp = dateParser.date(from: timestampText) else { return nil }
        let free = (json["free_bytes"] as? NSNumber)?.int64Value
        let reclaimable = (json["reclaimable_memory_bytes"] as? NSNumber)?.uint64Value
        let version = (json["capacity_version"] as? NSNumber)?.intValue
        let externalVolumes = json["external_volumes"].flatMap { value -> [ExternalVolumeUsage]? in
            guard JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
            return (try? JSONDecoder().decode([ExternalVolumeUsage].self, from: data))?.map { volume in
                var volume = volume
                if version != 3 || volume.id != nil { volume.seriesID = nil }
                return volume
            }
        }
        let cpu = (json["cpu_usage_fraction"] as? NSNumber)?.doubleValue
        return UsageSample(
            timestamp: timestamp,
            diskFreeBytes: free,
            memoryReclaimableFraction: reclaimable.map { Double($0) / Double(physicalMemory) },
            bootTime: (json["boot_ts"] as? String).flatMap { dateParser.date(from: $0) },
            swapUsedBytes: (json["swap_used_bytes"] as? NSNumber)?.int64Value,
            swapTotalBytes: (json["swap_total_bytes"] as? NSNumber)?.int64Value,
            systemObservationNotes: json["system_observation_notes"] as? [String],
            externalVolumes: externalVolumes,
            memoryPressure: (json["memory_pressure"] as? NSNumber).flatMap { MemoryPressureLevel(rawValue: $0.int32Value) },
            cpuUsageFraction: cpu.flatMap { (0...1).contains($0) ? $0 : nil }
        )
    }

    // Date parsing is serialized by the shared retention lock.
    private let standardDateParser = ISO8601DateFormatter()
    private let fractionalDateParser: ISO8601DateFormatter = {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser
    }()

    private func date(_ text: String) -> Date? {
        standardDateParser.date(from: text) ?? fractionalDateParser.date(from: text)
    }
    private func record(_ object: Any) throws -> Record {
        guard let object = object as? [String: Any],
              let text = (object["ts"] ?? object["timestamp"] ?? object["observedAt"] ?? object["startedAt"]) as? String,
              let timestamp = date(text) else { throw Failure.invalidRecord }
        return Record(date: timestamp, data: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }
    private func decode(_ data: Data, key: String, policy: Policy) throws -> [Record] {
        if data.isEmpty { return [] }
        switch policy.format {
        case .snapshots: throw Failure.invalidRecord
        case .array:
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            switch key {
            case "capacity-trend-events.json": _ = try decoder.decode([DiskTrendEvent].self, from: data)
            case "disk-drop-episodes.json": _ = try decoder.decode([DiskDropEpisode].self, from: data)
            default: _ = try decoder.decode([StorageSnapshot].self, from: data)
            }
            guard let objects = try JSONSerialization.jsonObject(with: data) as? [Any] else { throw Failure.corruptLog }
            return try objects.map(record)
        case .lines:
            guard let text = String(data: data, encoding: .utf8) else { throw Failure.corruptLog }
            return try text.split(separator: "\n").map { line in
                guard let fields = Self.capacityFields(from: Data(line.utf8)) else { throw Failure.invalidRecord }
                return try record(fields)
            }
        case .legacy:
            guard let text = String(data: data, encoding: .utf8) else { throw Failure.corruptLog }
            var result: [Record] = []
            for block in text.components(separatedBy: "\n\n") where !block.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let header = block.split(separator: "\n").first,
                      let (timestamp, _, _) = parseLegacyDiskDropReading(header, date: date) else { throw Failure.corruptLog }
                result.append(Record(date: timestamp, data: Data((block + "\n\n").utf8)))
            }
            return result
        }
    }
    private func encode(_ records: [Record], policy: Policy) -> Data {
        var result = Data()
        if policy.format == .array { result.append(91) }
        for (index, record) in records.enumerated() {
            if policy.format == .array && index > 0 { result.append(44) }
            result.append(record.data)
            if policy.format == .lines { result.append(10) }
        }
        if policy.format == .array { result.append(93) }
        return result
    }
    private func replace(_ data: Data, at url: URL) throws {
        _ = try name(url)
        let total = try inventory()
        // Atomic replacement temporarily retains both old and new bytes.
        guard data.count <= byteLimit, total <= byteLimit - data.count else { throw Failure.capacity }
        try atomicWrite(data, url)
        // The write has committed. A status refresh failure must not cause a retry.
        refreshInventoryAfterWrite()
    }
    private func refreshInventoryAfterWrite() {
        do {
            _ = try inventory()
            current.lastError = nil
        } catch {
            current.lastError = String(describing: error)
        }
    }
    private func lineURL(for key: String) -> URL {
        root.appendingPathComponent(Self.policies[key]!.format == .snapshots ? key + "l" : key)
    }

    private func openReader(_ url: URL) throws -> HistoryReader? {
        _ = try name(url)
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unsafePath(url.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try Self.restrict(fd, at: url, mode: 0o600, kind: S_IFREG)
        let size = try handle.seekToEnd()
        guard size <= byteLimit else { throw Failure.capacity }
        try handle.seek(toOffset: 0)
        return HistoryReader(handle)
    }

    private func lineRecord(_ data: Data, key: String) throws -> Record {
        if Self.policies[key]!.format == .snapshots {
            let snapshot = try snapshotDecoder.decode(StorageSnapshot.self, from: data)
            return Record(date: snapshot.timestamp, data: data)
        }
        guard let text = Self.capacityFields(from: data)?["ts"] as? String,
              let timestamp = date(text) else { throw Failure.invalidRecord }
        return Record(date: timestamp, data: data)
    }

    private let snapshotDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private func stagingURL(for url: URL) -> URL {
        root.appendingPathComponent(".retained-" + url.lastPathComponent + ".staging")
    }

    // The application's instance lock and the retention lock cover all writers to these paths.
    private func clearStagedLines(at url: URL) throws {
        let staging = stagingURL(for: url)
        let fd = open(staging.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return }
        guard fd >= 0 else { throw Failure.unsafePath(staging.path) }
        defer { close(fd) }
        try Self.restrict(fd, at: staging, mode: 0o600, kind: S_IFREG)
        guard unlink(staging.path) == 0 else { throw POSIXError(.EIO) }
    }

    private func withStagedLines(at url: URL, total: Int,
                                 archiveStamp: String? = nil,
                                 write: (FileHandle, Int) throws -> Void) throws {
        _ = try name(url)
        let staging = stagingURL(for: url)
        let fd = open(staging.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unsafePath(staging.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlink(staging.path)
        }
        try write(handle, max(0, byteLimit - total))
        do {
            if let archiveStamp {
                let bytes = Data(archiveStamp.utf8)
                let result = bytes.withUnsafeBytes {
                    fsetxattr(fd, Self.archiveAttribute, $0.baseAddress, $0.count, 0, 0)
                }
                guard result == 0 else { throw POSIXError(.EIO) }
            }
            try handle.synchronize()
            try handle.close()
            try publishLines(staging, url)
        } catch { throw Failure.staging(error) }
    }

    private func writeLine(_ data: Data, to handle: FileHandle, remaining: inout Int) throws {
        guard data.count < remaining else { throw Failure.capacity }
        try handle.write(contentsOf: data + Data([10]))
        remaining -= data.count + 1
    }

    // Keep the legacy array untouched. A staged file is never a readable history.
    private func migrate(_ key: String) throws {
        let url = lineURL(for: key)
        let legacy = root.appendingPathComponent(key)
        let original = try stamp(legacy)
        if try stamp(url) != "absent" {
            guard original == "absent" || archiveStamp(at: url) == original else { throw Failure.corruptLog }
            return
        }
        guard let source = try openReader(legacy) else { return }
        try clearStagedLines(at: url)
        let total = try inventory()
        // A JSON Lines copy is no larger than the source array: record separators
        // become line feeds, outer brackets disappear, and string bytes are kept.
        let sourceBytes = try fileSize(legacy)
        // The old committed budget also bounds the one-time archive. During
        // conversion the source still belongs to the active budget.
        guard sourceBytes <= byteLimit / 2 - current.backupBytes,
              sourceBytes <= byteLimit - total else { throw Failure.capacity }
        try withStagedLines(at: url, total: total, archiveStamp: original) { handle, available in
            var remaining = available
            while let row = try source.nextArrayObject() {
                try autoreleasepool {
                    _ = try lineRecord(row, key: key)
                    try writeLine(row, to: handle, remaining: &remaining)
                }
            }
            try source.rewind()
            try handle.seek(toOffset: 0)
            let staged = HistoryReader(handle)
            while let row = try source.nextArrayObject() {
                guard try staged.nextLine() == row, staged.terminated else { throw Failure.corruptLog }
            }
            guard try staged.nextLine() == nil else { throw Failure.corruptLog }
            guard try stamp(legacy) == original, try stamp(url) == "absent" else {
                throw Failure.unsafePath(legacy.path)
            }
        }
    }

    private func stamp(_ url: URL) throws -> String {
        _ = try name(url)
        var a = stat()
        if lstat(url.path, &a) != 0 {
            if errno == ENOENT { return "absent" }
            throw Failure.unsafePath(url.path)
        }
        return "\(a.st_dev)|\(a.st_ino)|\(a.st_size)|\(a.st_mtimespec.tv_sec)|\(a.st_mtimespec.tv_nsec)|\(a.st_ctimespec.tv_sec)|\(a.st_ctimespec.tv_nsec)"
    }

    private func visitLines(_ key: String, _ body: (Int, Record) throws -> Void) throws -> LineState {
        let url = lineURL(for: key)
        let original = try stamp(url)
        var last: Date?
        var index = 0
        var terminated = true
        if let reader = try openReader(url) {
            while let row = try reader.nextLine() {
                terminated = reader.terminated
                if row.isEmpty { continue }
                try autoreleasepool {
                    let record = try lineRecord(row, key: key)
                    try body(index, record)
                    last = record.date
                }
                index += 1
            }
        }
        guard try stamp(url) == original else { throw Failure.unsafePath(url.path) }
        return LineState(stamp: original, last: last, terminated: terminated)
    }

    private func lineState(_ key: String) throws -> LineState {
        if let cached = validatedLines[key], try cached.stamp == stamp(lineURL(for: key)) { return cached }
        let state = try visitLines(key) { _, _ in }
        validatedLines[key] = state
        return state
    }

    private func streamPolicy(_ policy: Policy) -> Bool {
        policy.format == .lines || policy.format == .snapshots
    }

    private func rewriteLines(_ key: String, total: Int, keeping: (Int, Record) -> Bool) throws {
        let url = lineURL(for: key)
        try withStagedLines(at: url, total: total, archiveStamp: archiveStamp(at: url)) { handle, available in
            var remaining = available
            _ = try visitLines(key) { index, record in
                if keeping(index, record) { try writeLine(record.data, to: handle, remaining: &remaining) }
            }
        }
        validatedLines.removeValue(forKey: key)
        refreshInventoryAfterWrite()
    }

    @discardableResult func maintain(now: Date = Date(), force: Bool = false) throws -> Status {
        try guarded {
            if !force, let last = lastMaintenanceAttempt,
               now.timeIntervalSince(last) >= 0, now.timeIntervalSince(last) < 3600 {
                if let lastMaintenanceFailure { throw lastMaintenanceFailure }
                return current
            }
            _ = try inventory()
            lastMaintenanceAttempt = now
            var maintenanceError: Error?
            var failedKeys: Set<String> = []
            for (key, policy) in Self.policies.sorted(by: { $0.key < $1.key }) {
                let cutoff = now.addingTimeInterval(-policy.days * 86400)
                let source = root.appendingPathComponent(key)
                var validated = false
                var inspectedName = key
                do {
                    if streamPolicy(policy) {
                        let active = lineURL(for: key)
                        try clearStagedLines(at: active)
                        if policy.format == .snapshots { try migrate(key) }
                        inspectedName = active.lastPathComponent
                        var expired = false
                        let state = try visitLines(key) { _, record in
                            if record.date < cutoff { expired = true }
                        }
                        validatedLines[key] = state
                        validated = true
                        if expired {
                            try rewriteLines(key, total: inventory()) { _, record in record.date >= cutoff }
                        }
                    } else {
                        let records = try decode(read(source), key: key, policy: policy)
                        validated = true
                        let kept = records.filter { $0.date >= cutoff }
                        if kept.count != records.count { try replace(encode(kept, policy: policy), at: source) }
                    }
                    corruptNames.remove(key)
                    corruptNames.remove(inspectedName)
                } catch {
                    failedKeys.insert(key)
                    corruptNames.insert(inspectedName)
                    validatedLines.removeValue(forKey: key)
                    if validated || isStagingError(error) {
                        if maintenanceError == nil { maintenanceError = error }
                    }
                }
            }
            do { try admit(0, excluding: failedKeys) }
            catch { if maintenanceError == nil { maintenanceError = error } }
            lastMaintenanceFailure = maintenanceError
            if let maintenanceError { throw maintenanceError }
            current.lastError = nil
            current.lastMaintenance = now
            return current
        }
    }

    private func isStagingError(_ error: Error) -> Bool {
        if case Failure.staging = error { return true }
        return false
    }

    private func fileSize(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else { throw Failure.unsafePath(url.path) }
        return size.intValue
    }

    private static let archiveAttribute = "jp.ra.storage-monitor.legacy-source"

    private func archiveStamp(at url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard (try? Self.restrict(fd, at: url, mode: 0o600, kind: S_IFREG)) != nil else { return nil }
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = bytes.withUnsafeMutableBytes {
            fgetxattr(fd, Self.archiveAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        guard count > 0 else { return nil }
        return String(bytes: bytes.prefix(count), encoding: .utf8)
    }

    private func isArchived(_ source: URL) -> Bool {
        guard let original = try? stamp(source), original != "absent" else { return false }
        return archiveStamp(at: lineURL(for: source.lastPathComponent)) == original
    }

    private struct Eviction {
        let key: String
        let index: Int
        let date: Date
        let bytes: Int
    }

    // Only record metadata is retained for global pressure ordering.
    @discardableResult
    private func admit(_ required: Int, excluding failedKeys: Set<String> = []) throws -> Set<String> {
        var total = try inventory()
        let limit = byteLimit / 2
        guard required <= limit else { throw Failure.capacity }
        if total <= limit - required { return [] }

        var ordered: [Eviction] = []
        for (key, policy) in Self.policies where !failedKeys.contains(key) {
            var candidates: [Eviction] = []
            func collect(_ index: Int, _ record: Record) {
                candidates.append(Eviction(key: key, index: index, date: record.date, bytes: record.data.count))
            }
            do {
                if streamPolicy(policy) {
                    if policy.format == .snapshots {
                        let source = root.appendingPathComponent(key)
                        guard try stamp(source) == "absent" || isArchived(source) else { continue }
                    }
                    _ = try visitLines(key, collect)
                } else {
                    for (index, record) in try decode(read(root.appendingPathComponent(key)), key: key, policy: policy).enumerated() {
                        collect(index, record)
                    }
                }
                ordered.append(contentsOf: candidates)
            } catch {
                corruptNames.insert(key)
            }
        }
        ordered.sort { ($0.date, $0.key, $0.index) < ($1.date, $1.key, $1.index) }
        var removed: [String: Set<Int>] = [:]
        var estimated = total
        for candidate in ordered {
            if estimated <= limit - required { break }
            removed[candidate.key, default: []].insert(candidate.index)
            estimated -= candidate.bytes
        }
        guard estimated <= limit - required else { throw Failure.capacity }
        var replacementError: Error?
        for (key, indices) in removed.sorted(by: { $0.key < $1.key }) {
            do {
                let policy = Self.policies[key]!
                if streamPolicy(policy) {
                    try rewriteLines(key, total: total) { index, _ in !indices.contains(index) }
                } else {
                    let url = root.appendingPathComponent(key)
                    let records = try decode(read(url), key: key, policy: policy)
                    let kept = records.enumerated().filter { !indices.contains($0.offset) }.map(\.element)
                    try replace(encode(kept, policy: policy), at: url)
                }
                total = try inventory()
            } catch { if replacementError == nil { replacementError = error } }
        }
        if let replacementError { throw replacementError }
        guard total <= limit - required else { throw Failure.capacity }
        return Set(removed.keys)
    }

    private func appendRecords(_ records: [Record], key: String) throws {
        guard !records.isEmpty else { return }
        let url = lineURL(for: key)
        let before = try lineState(key)
        var data = encode(records, policy: Policy(days: 0, format: .lines))
        let evicted = try admit(data.count + (before.terminated ? 0 : 1))
        let terminated = evicted.contains(key) || before.terminated
        if !terminated { data.insert(10, at: 0) }
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unsafePath(url.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try Self.restrict(fd, at: url, mode: 0o600, kind: S_IFREG)
        let offset = try handle.seekToEnd()
        do { try handle.write(contentsOf: data) }
        catch { try? handle.truncate(atOffset: offset); throw error }
        if let written = try? stamp(url) {
            validatedLines[key] = LineState(stamp: written, last: records.last?.date, terminated: true)
        }
        refreshInventoryAfterWrite()
    }

    func appendLine(_ line: String, to url: URL, now: Date = Date()) throws {
        try guarded {
            try validateRoot()
            let key = try name(url)
            guard let policy = Self.policies[key], policy.format == .lines else { throw Failure.invalidRecord }
            let addition = try decode(Data(line.utf8), key: key, policy: policy)
            guard addition.allSatisfy({ $0.date >= now.addingTimeInterval(-policy.days * 86400) }) else { throw Failure.invalidRecord }
            // Maintenance reports through its own status. The target and shared budget
            // are checked again below, independently from another log's rewrite.
            _ = try? maintain(now: now)
            try appendRecords(addition, key: key)
        }
    }

    func append<T: Codable>(_ values: [T], to url: URL, now: Date = Date()) throws {
        try guarded {
            try validateRoot()
            let key = try name(url)
            guard let policy = Self.policies[key], policy.format == .array || policy.format == .snapshots else { throw Failure.invalidRecord }
            _ = try? maintain(now: now)
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            let cutoff = now.addingTimeInterval(-policy.days * 86400)
            if policy.format == .snapshots {
                try migrate(key)
                let additions = try values.map { try lineRecord(encoder.encode($0), key: key) }
                try appendRecords(additions.filter { $0.date >= cutoff }, key: key)
                return
            }
            let additions = try decode(encoder.encode(values), key: key, policy: policy)
            func mergedData() throws -> Data {
                let records = try decode(read(url), key: key, policy: policy) + additions
                return encode(records.filter { $0.date >= cutoff }, policy: policy)
            }
            var data = try mergedData()
            let evicted = try admit(data.count)
            if evicted.contains(key) { data = try mergedData() }
            try replace(data, at: url)
        }
    }

    func appendDiagnosticSnapshot(_ snapshot: StorageSnapshot, to detailed: URL,
                                  hourly: URL, now: Date = Date()) throws {
        let detailedResult = Result { try append([snapshot], to: detailed, now: now) }
        let hourlyResult = Result { try appendHourlySnapshot(snapshot, to: hourly, now: now) }
        try detailedResult.get()
        try hourlyResult.get()
    }

    func appendHourlySnapshot(_ snapshot: StorageSnapshot, to url: URL, now: Date = Date()) throws {
        try guarded {
            try validateRoot()
            let key = try name(url)
            guard Self.policies[key]?.format == .snapshots else { throw Failure.invalidRecord }
            _ = try? maintain(now: now)
            try migrate(key)
            if let last = try lineState(key).last, snapshot.timestamp.timeIntervalSince(last) < 3600 { return }
            try append([snapshot], to: url, now: now)
        }
    }

    func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> [T] {
        try guarded {
            try validateRoot()
            let key = try name(url)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            if Self.policies[key]?.format == .snapshots {
                var values: [T] = []
                let activeURL = lineURL(for: key)
                let original = try stamp(url)
                if (original == "absent" || isArchived(url)), let active = try openReader(activeURL) {
                    while let row = try active.nextLine() {
                        try autoreleasepool { values.append(try decoder.decode(T.self, from: row)) }
                    }
                } else if let legacy = try openReader(url) {
                    while let row = try legacy.nextArrayObject() {
                        try autoreleasepool { values.append(try decoder.decode(T.self, from: row)) }
                    }
                }
                return values
            }
            let data = try read(url)
            return data.isEmpty ? [] : try decoder.decode([T].self, from: data)
        }
    }

    func recentSamples(from url: URL, cutoff: Date, physicalMemory: UInt64) throws -> [UsageSample] {
        try guarded {
            try validateRoot()
            guard let reader = try openReader(url) else { return [] }
            var samples: [(Int, UsageSample)] = []
            let limit = 80_640
            var index = 0
            while let row = try reader.nextLine() {
                if row.isEmpty { continue }
                index += 1
                autoreleasepool {
                    if let sample = Self.capacitySample(from: row, dateParser: standardDateParser,
                                                        physicalMemory: physicalMemory), sample.timestamp >= cutoff {
                        samples.append((index, sample))
                    }
                }
                if samples.count == limit + 1024 {
                    samples.removeFirst(1024)
                }
            }
            return Array(samples.lazy.filter { $0.0 > index - limit }.map { $0.1 })
        }
    }

    static func sharedCapacitySummary(_ displayedLines: String) -> String {
        let numericKeys = ["free_bytes", "reclaimable_memory_bytes", "swap_used_bytes",
                           "swap_total_bytes", "memory_pressure", "cpu_usage_fraction"]
        let rows = displayedLines.split(separator: "\n").compactMap { line -> String? in
            guard let record = capacityFields(from: Data(line.utf8)) else { return nil }
            let fields = numericKeys.compactMap { key -> String? in
                guard let value = record[key] as? NSNumber else { return nil }
                return key + "=" + value.stringValue
            }
            return fields.isEmpty ? nil : fields.joined(separator: " ")
        }
        return (["共有用容量履歴（各行は表示順）"] + rows).joined(separator: "\n")
    }

    func readText(from url: URL) throws -> String {
        try guarded { try validateRoot(); guard let text = String(data: try read(url), encoding: .utf8) else { throw Failure.corruptLog }; return text }
    }
}


// Reads one record at a time. Legacy arrays may contain pretty-printed, nested objects.
private final class HistoryReader {
    private let handle: FileHandle
    private var chunk = Data()
    private var cursor = 0
    private var arrayStarted = false
    private var arrayEnded = false
    private(set) var terminated = true

    init(_ handle: FileHandle) { self.handle = handle }

    func rewind() throws {
        try handle.seek(toOffset: 0)
        chunk = Data()
        cursor = 0
        arrayStarted = false
        arrayEnded = false
    }

    private func refill() throws -> Bool {
        if cursor < chunk.count { return true }
        chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
        cursor = 0
        return !chunk.isEmpty
    }

    func nextLine() throws -> Data? {
        var row = Data()
        while try refill() {
            if let end = chunk[cursor...].firstIndex(of: 10) {
                row.append(contentsOf: chunk[cursor..<end])
                cursor = end + 1
                terminated = true
                return row
            }
            row.append(contentsOf: chunk[cursor...])
            cursor = chunk.count
        }
        if row.isEmpty { return nil }
        terminated = false
        return row
    }

    private func nextByte() throws -> UInt8? {
        guard try refill() else { return nil }
        defer { cursor += 1 }
        return chunk[cursor]
    }

    private func nextToken() throws -> UInt8? {
        while let byte = try nextByte() {
            if byte != 32 && byte != 9 && byte != 10 && byte != 13 { return byte }
        }
        return nil
    }

    func nextArrayObject() throws -> Data? {
        if arrayEnded { return nil }
        let token: UInt8?
        if arrayStarted {
            let separator = try nextToken()
            if separator == 93 { return try finishArray() }
            guard separator == 44 else { throw RetainedLogs.Failure.corruptLog }
            token = try nextToken()
        } else {
            guard try nextToken() == 91 else { throw RetainedLogs.Failure.corruptLog }
            token = try nextToken()
            if token == 93 { return try finishArray() }
            arrayStarted = true
        }
        guard token == 123 else { throw RetainedLogs.Failure.corruptLog }
        var row = Data([123])
        var depth = 1
        var quoted = false
        var escaped = false
        while let byte = try nextByte() {
            if quoted {
                guard byte != 10 && byte != 13 else { throw RetainedLogs.Failure.corruptLog }
                row.append(byte)
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else {
                // Replace JSON formatting whitespace without changing tokens or string bytes.
                row.append(byte == 10 || byte == 13 ? 32 : byte)
                if byte == 34 { quoted = true }
                if byte == 123 { depth += 1 }
                if byte == 125 {
                    depth -= 1
                    if depth == 0 { return row }
                }
            }
        }
        throw RetainedLogs.Failure.corruptLog
    }

    private func finishArray() throws -> Data? {
        guard try nextToken() == nil else { throw RetainedLogs.Failure.corruptLog }
        arrayEnded = true
        return nil
    }
}
