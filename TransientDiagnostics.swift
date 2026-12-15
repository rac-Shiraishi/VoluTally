import Foundation
import Darwin

enum StoragePathState: String, Codable { case present, absent, unavailable }
struct ObservationNote: Codable { var probe: String; var status: String; var detail: String }
struct SystemMemoryObservation: Codable {
    var timestamp: Date
    var bootTime: Date?
    var swapTotalBytes: Int64?
    var swapUsedBytes: Int64?
    var notes: [ObservationNote]
}
struct DeletedOpenFileReference: Codable { var pid: Int32; var command: String }
struct DeletedOpenFile: Codable {
    var device: String; var inode: UInt64; var logicalBytes: Int64
    var references: [DeletedOpenFileReference]
}
struct DeletedOpenFilesObservation: Codable {
    var timestamp: Date; var uid: UInt32; var complete: Bool
    var logicalBytes: Int64?; var fileCount: Int?
    var files: [DeletedOpenFile]; var notes: [String]
}
struct TransientObservation: Codable {
    var memory: SystemMemoryObservation
    var deletedOpenFiles: DeletedOpenFilesObservation
    var userTempPath: String?
    var notes: [String]
}
enum TransientDiagnostics {
    static func systemMemory() -> SystemMemoryObservation {
        var result = SystemMemoryObservation(timestamp: Date(), notes: [])
        var boot = timeval(); var length = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &boot, &length, nil, 0) == 0 {
            result.bootTime = Date(timeIntervalSince1970: Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000)
        } else { result.notes.append(.init(probe: "kern.boottime", status: "unavailable", detail: "errno \(errno)")) }
        var swap = xsw_usage(); length = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &length, nil, 0) == 0 {
            result.swapTotalBytes = Int64(clamping: swap.xsu_total)
            result.swapUsedBytes = Int64(clamping: swap.xsu_used)
        } else { result.notes.append(.init(probe: "vm.swapusage", status: "unavailable", detail: "errno \(errno)")) }
        return result
    }
    // Lexical normalization only: Foundation may rewrite /private/tmp to /tmp.
    static func canonicalPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." { guard !parts.isEmpty else { return nil }; parts.removeLast() }
            else { parts.append(part) }
        }
        var value = "/" + parts.joined(separator: "/")
        if value == "/var" || value.hasPrefix("/var/") || value == "/tmp" || value.hasPrefix("/tmp/") { value = "/private" + value }
        return value
    }
    static func validateUserTemp(_ path: String, uid: uid_t) -> String? {
        guard let path = canonicalPath(path), path.hasPrefix("/private/var/folders/"), path.hasSuffix("/T") else { return nil }
        var current = ""
        for component in path.split(separator: "/") {
            current += "/" + component
            var info = stat()
            guard lstat(current, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
            if current == path && info.st_uid != uid { return nil }
        }
        return path
    }
    static func userTempPath() -> String? {
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard size > 1, size <= 4096 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, size) == size else { return nil }
        return validateUserTemp(String(cString: buffer), uid: getuid())
    }
    static func parseDeletedFiles(_ data: Data, uid: UInt32, exitStatus: Int32, stderr: Data = Data(), limited: Bool = false) -> DeletedOpenFilesObservation {
        var notes = ["current UID の削除済み regular file の論理容量。物理回収量ではありません。共有 inode の参照先への容量帰属は重複し得ます。表示は上位10 inode・各10参照まで。"]
        var valid = !limited && stderr.isEmpty && exitStatus == 0 && !data.isEmpty
        if limited { notes.append("time/output limit: partial") }
        if !stderr.isEmpty { notes.append("lsof diagnostic output: permission or other failure; incomplete") }
        if exitStatus != 0 { notes.append("lsof exit \(exitStatus): unknown") }
        if data.isEmpty { notes.append("empty output: unknown; zero cannot be established") }
        var sawProcess = false
        var pid: Int32?; var command = ""; var processUID: UInt32?
        var fields: [Character: String] = [:]
        var found: [String: DeletedOpenFile] = [:]
        func flush() {
            guard !fields.isEmpty else { return }
            defer { fields.removeAll(keepingCapacity: true) }
            guard let pid, processUID == uid, fields["t"] == "REG", fields["k"] == "0",
                  let raw = fields["D"], let device = UInt64(raw.hasPrefix("0x") ? String(raw.dropFirst(2)) : raw, radix: 16),
                  let inodeRaw = fields["i"], let inode = UInt64(inodeRaw),
                  let sizeRaw = fields["s"], let size = Int64(sizeRaw), size >= 0 else { valid = false; return }
            let key = "\(device):\(inode)"
            if var file = found[key] {
                if file.logicalBytes != size { valid = false; file.logicalBytes = max(file.logicalBytes, size) }
                if !file.references.contains(where: { $0.pid == pid }) && file.references.count < 10 { file.references.append(.init(pid: pid, command: command)) }
                found[key] = file
            } else { found[key] = .init(device: String(device), inode: inode, logicalBytes: size, references: [.init(pid: pid, command: command)]) }
        }
        for raw in data.split(separator: 0) {
            let field = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .newlines)
            guard let tag = field.first else { continue }
            let value = String(field.dropFirst())
            switch tag {
            case "p":
                flush()
                if sawProcess && (pid == nil || processUID != uid) { valid = false }
                sawProcess = true; pid = Int32(value); command = ""; processUID = nil
            case "c": command = String(value.prefix(128))
            case "u": processUID = UInt32(value)
            case "f": flush(); fields[tag] = value
            default: fields[tag] = value
            }
        }
        flush()
        if !sawProcess || pid == nil || processUID != uid { valid = false }
        if !data.isEmpty && data.last != 0 && data.last != 10 { valid = false }
        var total: Int64 = 0
        for file in found.values { let sum = total.addingReportingOverflow(file.logicalBytes); if sum.overflow { valid = false } else { total = sum.partialValue } }
        if !valid { notes.append("不完全な観測: 合計は不明。取得できた参照は部分標本です。") }
        return .init(timestamp: Date(), uid: uid, complete: valid, logicalBytes: valid ? total : nil, fileCount: valid ? found.count : nil,
                     files: Array(found.values.sorted { $0.logicalBytes > $1.logicalBytes }.prefix(10)), notes: notes)
    }
    static func deletedOpenFiles() -> DeletedOpenFilesObservation {
        let process = Process(); let output = Pipe(); let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-a", "-u", String(getuid()), "+L1", "-F0pcuftDiks"]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardOutput = output; process.standardError = errors
        defer { try? output.fileHandleForReading.close(); try? errors.fileHandleForReading.close() }
        let fds = [output.fileHandleForReading.fileDescriptor, errors.fileHandleForReading.fileDescriptor]
        guard fds.allSatisfy({ fcntl($0, F_SETFL, O_NONBLOCK) == 0 }) else {
            return parseDeletedFiles(Data(), uid: getuid(), exitStatus: -1, limited: true)
        }
        do { try process.run() } catch { return parseDeletedFiles(Data(), uid: getuid(), exitStatus: -1) }
        try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
        var chunks = [Data(), Data()]; var ended = [false, false]; var limited = false
        let limits = [1_048_576, 65_536]; let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        var buffer = [UInt8](repeating: 0, count: 8192)
        while ProcessInfo.processInfo.systemUptime < deadline {
            for index in 0..<2 where !ended[index] {
                let n = read(fds[index], &buffer, min(buffer.count, limits[index] - chunks[index].count))
                if n > 0 { chunks[index].append(contentsOf: buffer.prefix(n)) }
                else if n == 0 { ended[index] = true }
                else if errno != EAGAIN && errno != EINTR { limited = true; ended[index] = true }
                if chunks[index].count >= limits[index] { limited = true }
            }
            if limited || (ended.allSatisfy { $0 } && !process.isRunning) { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
        if process.isRunning || !ended.allSatisfy({ $0 }) { limited = true }
        if process.isRunning {
            process.terminate()
            let grace = ProcessInfo.processInfo.systemUptime + 0.1
            while process.isRunning && ProcessInfo.processInfo.systemUptime < grace { Thread.sleep(forTimeInterval: 0.005) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        return parseDeletedFiles(chunks[0], uid: getuid(), exitStatus: process.isRunning ? -1 : process.terminationStatus, stderr: chunks[1], limited: limited)
    }
}
