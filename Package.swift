// swift-tools-version: 5.10
import Foundation
import PackageDescription

let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let excludedPaths = ["README.md", "LICENSE", "CONTRIBUTING.md", "SECURITY.md", "install.sh", "uninstall.sh", "Tests", "Assets",
                     "StorageDiagnosticsRunner.swift", "docs", "release", "install-state.zsh", "LocalDiagnosticConfiguration.swift"]
    .filter { FileManager.default.fileExists(atPath: packageDirectory.appendingPathComponent($0).path) }

let package = Package(
    name: "MacStorageMonitor",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MacStorageMonitor", targets: ["MacStorageMonitor"])
    ],
    targets: [
        .executableTarget(
            name: "MacStorageMonitor",
            path: ".",
            exclude: excludedPaths,
            sources: ["MacStorageMonitor.swift", "WallpaperPalette.swift", "MonitorCore.swift", "StorageDiagnostics.swift", "LogRetention.swift", "StorageComparison.swift", "TransientDiagnostics.swift"]
        ),
        .testTarget(
            name: "MacStorageMonitorTests",
            dependencies: ["MacStorageMonitor"],
            path: "Tests/MacStorageMonitorTests"
        )
    ]
)
