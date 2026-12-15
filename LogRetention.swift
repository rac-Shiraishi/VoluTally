import CoreFoundation
import Foundation
import Darwin

/// All application log producers share this lock. Unknown and undecodable files are never reclaimed.
final class RetainedLogs {
    static let lock = NSRecursiveLock()
    struct Status {
        var bytes = 0
        var protectedFiles: [String] = []
        var lastMaintenance: Date?
        var lastError: String?
        var limit = 1_000_000_000
        var summary: String {
            let formatter = DateFormatter(); formatter.dateStyle = .short; formatter.timeStyle = .short
            let amount = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal)
            let ceiling = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .decimal)
            return "ログ保存: \(amount) / \(ceiling)、保護対象 \(protectedFiles.count)件、最終整理 \(lastMaintenance.map { formatter.string(from: $0) } ?? "未実行")、\(lastError ?? "正常")"
        }
    }
    enum Failure: Error { case unsafePath(String), corruptLog, capacity, invalidRecord }
    private enum Format { case array, lines, legacy }
    private struct Policy { let days: Double; let format: Format }
    private struct Record { let date: Date; let data: Data }
    private static let policies: [String: Policy] = [
        "capacity-samples.jsonl": Policy(days: 30, format: .lines),
        "storage-snapshots.json": Policy(days: 7, format: .array),
        "broad-storage-snapshots.json": Policy(days: 7, format: .array),
        "storage-hourly-snapshots.json": Policy(days: 90, format: .array),
        "capacity-trend-events.json": Policy(days: 90, format: .array),
        "disk-drop-episodes.json": Policy(days: 90, format: .array),
        "disk-drop-events.log": Policy(days: 90, format: .legacy)
    ]
    let root: URL
    let byteLimit: Int
    private var current = Status()
    private var corruptNames: Set<String> = []
    private var validatedLines: [String: String] = [:]
    var status: Status { Self.lock.lock(); defer { Self.lock.unlock() }; return current }
    // Injection permits proving failed replacements preserve existing data.
    private let atomicWrite: (Data, URL) throws -> Void
    init(root: URL, byteLimit: Int = 1_000_000_000,
         atomicWrite: @escaping (Data, URL) throws -> Void = RetainedLogs.writePrivate) {
        self.root = root.absoluteURL; self.byteLimit = max(0, byteLimit); self.atomicWrite = atomicWrite; self.current.limit = self.byteLimit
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
              Self.policies[url.lastPathComponent] != nil else { throw Failure.unsafePath(url.path + " root=" + root.path) }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            guard errno == ENOENT else { throw Failure.unsafePath(url.path) }
        } else {
            defer { close(fd) }
            try Self.restrict(fd, at: url, mode: 0o600, kind: S_IFREG)
        }
        return url.lastPathComponent
    }
    @discardableResult private func inventory() throws -> Int {
        try validateRoot()
        var total = 0; var protected: [String] = []
        func visit(_ directory: URL) throws {
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let type = attrs[.type] as? FileAttributeType
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                guard size >= 0, total <= Int.max - size else { throw Failure.capacity }
                total += size
                if directory.path != root.path || Self.policies[url.lastPathComponent] == nil || type != .typeRegular {
                    if protected.count < 64 { protected.append(String(url.path.dropFirst(root.path.count + 1))) }
                }
                if type == .typeDirectory { try visit(url) }
            }
        }
        try visit(root); current.bytes = total; current.protectedFiles = Array(Set(protected).union(corruptNames)).sorted().prefix(64).map { $0 }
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
    private func histories() throws -> [String: [Record]] {
        var result: [String: [Record]] = [:]
        for (key, policy) in Self.policies {
            do { result[key] = try decode(read(root.appendingPathComponent(key)), key: key, policy: policy); corruptNames.remove(key) }
            catch { corruptNames.insert(key); if current.protectedFiles.count < 64 { current.protectedFiles.append(key) } }
        }
        return result
    }
    @discardableResult func maintain(now: Date = Date(), force: Bool = false) throws -> Status {
        try guarded {
            if !force, let last = current.lastMaintenance, now.timeIntervalSince(last) >= 0, now.timeIntervalSince(last) < 3600 { return current }
            _ = try inventory()
            let all = try histories()
            let protected = current.protectedFiles
            var maintenanceError: Error?
            var failedKeys: Set<String> = []
            let expiryWrites = all.compactMap { key, records -> (String, Data)? in
                let policy = Self.policies[key]!
                let kept = records.filter { $0.date >= now.addingTimeInterval(-policy.days * 86400) }
                return kept.count == records.count ? nil : (key, encode(kept, policy: policy))
            }.sorted { $0.1.count < $1.1.count }
            for (key, data) in expiryWrites {
                do { try replace(data, at: root.appendingPathComponent(key)) }
                catch {
                    failedKeys.insert(key)
                    if maintenanceError == nil { maintenanceError = error }
                }
            }
            current.protectedFiles = protected
            do { try admit(0, excluding: failedKeys) }
            catch { if maintenanceError == nil { maintenanceError = error } }
            if let maintenanceError { throw maintenanceError }
            current.lastError = nil
            current.lastMaintenance = now
            return current
        }
    }
    private func stamp(_ url: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "absent" }
        let a = try FileManager.default.attributesOfItem(atPath: url.path)
        return "\(a[.size]!)|\(a[.modificationDate]!)|\(a[.systemFileNumber]!)"
    }
    // Make room by removing the oldest known record globally; protected data counts toward admission.
    @discardableResult
    private func admit(_ required: Int, excluding failedKeys: Set<String> = []) throws -> Set<String> {
        // Keep half the hard ceiling free for the largest possible atomic replacement.
        let committedLimit = byteLimit / 2
        guard required <= committedLimit else { throw Failure.capacity }
        if try inventory() <= committedLimit - required { return [] }
        var all = try histories()
        let protected = current.protectedFiles
        let original = all
        var estimated = current.bytes
        let ordered = all.filter { !failedKeys.contains($0.key) }.flatMap { key, values in values.enumerated().map { (key, $0.offset, $0.element.date, $0.element.data.count) } }.sorted { $0.2 < $1.2 }
        var removed: [String: Set<Int>] = [:]
        for candidate in ordered {
            if estimated <= committedLimit - required { break }
            removed[candidate.0, default: []].insert(candidate.1)
            // Conservative underestimate excludes record delimiters.
            estimated -= candidate.3
        }
        guard estimated <= committedLimit - required else { throw Failure.capacity }
        for (key, indices) in removed {
            all[key] = original[key]!.enumerated().filter { !indices.contains($0.offset) }.map { $0.element }
        }
        let writes = removed.keys.map { ($0, encode(all[$0]!, policy: Self.policies[$0]!)) }.sorted { $0.1.count < $1.1.count }
        var replacementError: Error?
        for (key, data) in writes {
            do { try replace(data, at: root.appendingPathComponent(key)) }
            catch { if replacementError == nil { replacementError = error } }
        }
        defer { current.protectedFiles = protected }
        if let replacementError { throw replacementError }
        guard try inventory() <= committedLimit - required else { throw Failure.capacity }
        return Set(removed.keys)
    }
    func appendLine(_ line: String, to url: URL, now: Date = Date()) throws {
        try guarded {
            try validateRoot()
            let key = try name(url)
            guard Self.policies[key]!.format == .lines else { throw Failure.invalidRecord }
            let addition = try decode(Data(line.utf8), key: key, policy: Self.policies[key]!)
            guard addition.allSatisfy({ $0.date >= now.addingTimeInterval(-Self.policies[key]!.days * 86400) }) else { throw Failure.invalidRecord }
            _ = try maintain(now: now)
            // Validate once per maintenance and before pressure; existing corrupt targets always refuse writes.
            if validatedLines[key] != (try stamp(url)) {
                _ = try decode(read(url), key: key, policy: Self.policies[key]!)
                validatedLines[key] = try stamp(url)
            }
            let data = encode(addition, policy: Self.policies[key]!)
            try admit(data.count)
            if FileManager.default.fileExists(atPath: url.path) {
                let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw Failure.unsafePath(url.path) }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                try Self.restrict(fd, at: url, mode: 0o600, kind: S_IFREG)
                let offset = try handle.seekToEnd()
                do { try handle.write(contentsOf: data) }
                catch { try? handle.truncate(atOffset: offset); throw error }
            } else {
                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Failure.unsafePath(url.path) }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                do { try handle.write(contentsOf: data) }
                catch { try? handle.truncate(atOffset: 0); throw error }
            }
            validatedLines[key] = try? stamp(url)
            refreshInventoryAfterWrite()
        }
    }
    func append<T: Codable>(_ values: [T], to url: URL, now: Date = Date()) throws {
        try guarded {
            try validateRoot()
            let key = try name(url); let policy = Self.policies[key]!
            guard policy.format == .array else { throw Failure.invalidRecord }
            _ = try maintain(now: now)
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            let additions = try decode(encoder.encode(values), key: key, policy: policy)
            func mergedData() throws -> Data {
                let cutoff = now.addingTimeInterval(-policy.days * 86400)
                let records = try decode(read(url), key: key, policy: policy) + additions
                return encode(records.filter { $0.date >= cutoff }, policy: policy)
            }
            var data = try mergedData()
            let evicted = try admit(data.count)
            if evicted.contains(key) {
                data = try mergedData()
            }
            try replace(data, at: url)
        }
    }
    func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> [T] {
        try guarded {
            try validateRoot()
            let data = try read(url)
            if data.isEmpty { return [] }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([T].self, from: data)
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
