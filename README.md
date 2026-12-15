# VoluTally

VoluTally is a macOS menu bar app for keeping track of CPU usage, reclaimable memory, and free storage. Its desktop graph shows up to seven days of history. It can track up to four available local external volumes and shows gaps when a volume is missing.

## Verified environment

- Apple silicon (arm64), macOS 27.2.1 (26B131).
- SwiftPM test suite passed on this host. The source-built app bundle passed strict local signature verification and launched to the menu bar on the same Mac.
- The macOS 13 deployment target is a build setting. The arm64 environment above is the runtime configuration covered by this verification.

## Build and run

The package declares macOS 13 or later and requires Swift 5.10 or later with the macOS SDK. Use Xcode or its Command Line Tools.

```sh
swift test
swift run MacStorageMonitor
```

The standalone executable provides basic monitoring and recent history. The diagnostic features need the helper inside an app bundle. The app uses a single-instance lock for its local data directory. Quit an existing Mac Storage Monitor instance before running a second build against the same history.

## Build a local app bundle

From the source directory, build the app and its diagnostic helper into a new bundle at the path shown below. The ad hoc signature is for local use.

```sh
(
set -eu
destination="$PWD/MacStorageMonitor.app"
test ! -e "$destination" && test ! -L "$destination" || exit 1
swift build -c release
bin_dir="$(swift build -c release --show-bin-path)"
stage="$(mktemp -d "$PWD/.bundle.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
app="$stage/MacStorageMonitor.app"
mkdir -p "$app/Contents/MacOS"
cp "$bin_dir/MacStorageMonitor" "$app/Contents/MacOS/"
xcrun swiftc -target "$(uname -m)-apple-macos13.0" -O \
  MonitorCore.swift StorageDiagnostics.swift TransientDiagnostics.swift \
  StorageDiagnosticsRunner.swift -o "$app/Contents/MacOS/StorageDiagnosticsRunner"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.mac-storage-monitor.oss</string>
  <key>CFBundleExecutable</key><string>MacStorageMonitor</string>
  <key>CFBundleName</key><string>Mac Storage Monitor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$app/Contents/MacOS/StorageDiagnosticsRunner"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
mv -n "$app" "$PWD/"
test ! -e "$app" || exit 1
open "$destination"
)
```

The helper measures known local development caches and user-owned locations. Some measurements depend on macOS permissions and available volumes. The app shows incomplete results with their status. The helper reports filesystem allocation. Snapshots and shared blocks can affect reclaimable free space.

## Local data

History is stored in `~/Library/Logs/MacStorageMonitor`. Capacity samples are retained for up to 30 days, detailed and additional diagnostic snapshots for 7 days, and hourly snapshots and capacity-change events for up to 90 days. Storage pressure can shorten the retained history. Recognized logs use owner-only file permissions. The app’s **共有用にコピー** (Copy for sharing) button exports a summary that omits local paths, process identifiers, and volume names and identifiers.

## Feedback

See [Contributing](CONTRIBUTING.md) for bug reports and [Security](SECURITY.md) for vulnerability reports.

## License

Released under the [MIT License](LICENSE).
