# VoluTally

[日本語](#volutally-について) · [English](#about-volutally)

## VoluTally について

VoluTally は、CPU 使用率、再利用可能なメモリ、ストレージの空き容量を確認できる macOS メニューバーアプリです。デスクトップのグラフには最長7日間の履歴を表示します。接続されたローカルの外部ボリュームを最大4つ追跡し、接続されていない期間はグラフに空白を表示します。

### 検証環境

- Apple silicon（arm64）、macOS 27.2.1（26B131）。
- この環境で SwiftPM のテストに合格しました。同じ Mac で、ソースから作成したアプリバンドルの厳格なローカル署名検証と、メニューバーへの起動を確認しました。
- ビルドの対象は macOS 13 以降です。実行を確認した環境は上記の arm64 Mac です。

### 必要な環境とツール

- macOS SDK と Swift 5.10 以降を含む Xcode または Xcode Command Line Tools が必要です。Command Line Tools が未導入の場合は `xcode-select --install` で導入し、`swift --version` で選択中の Swift を確認してください。
- AppKit、Foundation、ImageIO などの macOS 標準フレームワークを使用します。追加でインストールする外部ライブラリ、Swift パッケージ、Homebrew パッケージはありません。
- アプリバンドルの作成には Apple のツールチェーンに含まれる `xcrun` と `codesign` を使います。ストレージ診断では macOS 標準の `du` と `lsof`を使います。

### ビルドと実行

リポジトリのルートで実行してください。

```sh
swift test
swift run MacStorageMonitor
```

単体の実行ファイルでは基本的な監視と直近の履歴を確認できます。診断機能を使うには、ヘルパーを組み込んだアプリバンドルが必要です。アプリはローカルデータのディレクトリごとに多重起動を防ぎます。同じ履歴を使う別のビルドを起動する前に、実行中の Mac Storage Monitor を終了してください。

### ローカル用アプリバンドルの作成

ソースのディレクトリで次のコマンドを実行すると、アプリ本体と診断ヘルパーをビルドし、新しいバンドルを作成して起動します。アドホック署名はローカルでの使用を想定しています。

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

ヘルパーは既知のローカル開発キャッシュやユーザーが所有する場所を計測します。計測できる対象は macOS のアクセス権限と利用可能なボリュームに依存します。計測が不完全な場合は結果に状態を表示します。ヘルパーが表示するのはファイルシステム上の割り当て量です。スナップショットや共有ブロックによって、解放できる容量は変わります。

### ローカルデータ

履歴は `~/Library/Logs/MacStorageMonitor` に保存されます。容量のサンプルは最長30日、詳細・追加診断のスナップショットは7日、1時間ごとのスナップショットと容量変更イベントは最長90日保持します。空き容量が不足すると、履歴の保持期間が短くなることがあります。アプリが管理するログは所有者のみがアクセスできる権限で保存されます。**共有用にコピー**で出力する要約には、ローカルパス、プロセス ID、ボリューム名や識別子を含みません。

### フィードバック

不具合や機能の要望は[コントリビューションガイド](CONTRIBUTING.md)、脆弱性の報告は[セキュリティポリシー](SECURITY.md)を参照してください。

### ライセンス

[MIT ライセンス](LICENSE)で公開しています。

## About VoluTally

VoluTally is a macOS menu bar app for keeping track of CPU usage, reclaimable memory, and free storage. Its desktop graph shows up to seven days of history. It can track up to four available local external volumes and shows gaps when a volume is missing.

### Verified environment

- Apple silicon (arm64), macOS 27.2.1 (26B131).
- SwiftPM test suite passed on this host. The source-built app bundle passed strict local signature verification and launched to the menu bar on the same Mac.
- The macOS 13 deployment target is a build setting. The arm64 environment above is the runtime configuration covered by this verification.

### Requirements

- Build target: macOS 13 or later. See the verified environment above for runtime coverage.
- Install Xcode or the Command Line Tools for Xcode with Swift 5.10 or later and the macOS SDK. If you need the command-line tools, run `xcode-select --install`. Check the selected toolchain with `swift --version`.
- The app uses Apple frameworks shipped with macOS, including AppKit, Foundation, and ImageIO. There are no third-party Swift packages, libraries, or Homebrew packages to install.
- The app bundle build uses the Apple toolchain commands `xcrun` and `codesign`. Storage diagnostics use `du` and `lsof` from macOS.

### Build and run

```sh
swift test
swift run MacStorageMonitor
```

The standalone executable provides basic monitoring and recent history. The diagnostic features need the helper inside an app bundle. The app uses a single-instance lock for its local data directory. Quit an existing Mac Storage Monitor instance before running a second build against the same history.

### Build a local app bundle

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

### Local data

History is stored in `~/Library/Logs/MacStorageMonitor`. Capacity samples are retained for up to 30 days, detailed and additional diagnostic snapshots for 7 days, and hourly snapshots and capacity-change events for up to 90 days. Storage pressure can shorten the retained history. Recognized logs use owner-only file permissions. The app’s **共有用にコピー** (Copy for sharing) button exports a summary that omits local paths, process identifiers, and volume names and identifiers.

### Feedback

See [Contributing](CONTRIBUTING.md) for bug reports and [Security](SECURITY.md) for vulnerability reports.

### License

Released under the [MIT License](LICENSE).
