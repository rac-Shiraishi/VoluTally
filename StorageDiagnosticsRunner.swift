import Foundation
import Darwin

@main
struct StorageDiagnosticsRunner {
    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count == 4 && arguments[1] == "--du" {
            runDiskUsage(path: arguments[2], expectedIdentity: arguments[3])
        }
        guard CommandLine.arguments.count == 2, let freeBytes = Int64(CommandLine.arguments[1]) else { exit(64) }
        let encoder = JSONEncoder()
        try FileHandle.standardOutput.write(contentsOf: encoder.encode(StorageDiagnostics.collect(freeBytes: freeBytes)))
    }

    private static func runDiskUsage(path: String, expectedIdentity: String) -> Never {
        guard let directory = StorageDiagnostics.openRootDirectory(path),
              directory.identity.commandArgument == expectedIdentity,
              fchdir(directory.fd) == 0 else { exit(65) }
        close(directory.fd)
        // The helper is replaced by du. The parent bounds the same process
        // and no path is resolved again for the measured directory.
        var arguments = [strdup("du"), strdup("-sk"), strdup("."), nil]
        guard arguments.dropLast().allSatisfy({ $0 != nil }) else { exit(71) }
        _ = arguments.withUnsafeMutableBufferPointer { execv("/usr/bin/du", $0.baseAddress!) }
        exit(69)
    }
}
