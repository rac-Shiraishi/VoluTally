import AppKit
import Darwin.Mach
import Foundation

private struct DiskUsage {
    let total: Int64
    let available: Int64

    var used: Int64 { total - available }
    var availableFraction: Double { total == 0 ? 0 : Double(available) / Double(total) }
}

private struct MemoryUsage {
    let total: UInt64
    let reclaimable: UInt64
    let pressure: MemoryPressureLevel?

    var reclaimableFraction: Double { total == 0 ? 0 : Double(reclaimable) / Double(total) }
}

private enum GraphStyleSetting: String, CaseIterable {
    case marker, stroke, width, dashLength, dashGap

    var title: String {
        switch self {
        case .marker: return "マーカー"
        case .stroke: return "線の種類"
        case .width: return "線の太さ"
        case .dashLength: return "破線の長さ"
        case .dashGap: return "点線・破線の間隔"
        }
    }

    var options: [(value: Double, title: String)] {
        switch self {
        case .marker: return [(0, "なし"), (1, "● 円"), (2, "■ 四角"), (3, "▲ 三角"), (4, "◆ ひし形")]
        case .stroke: return [(0, "実線"), (1, "点線"), (2, "破線")]
        case .width: return [(1, "1 pt"), (1.8, "1.8 pt"), (2.5, "2.5 pt"), (3.5, "3.5 pt")]
        case .dashLength: return [(3, "3 pt"), (6, "6 pt"), (10, "10 pt")]
        case .dashGap: return [(2, "2 pt"), (4, "4 pt"), (7, "7 pt")]
        }
    }

    var initial: Double {
        switch self {
        case .marker, .stroke: return 0
        case .width: return 1.8
        case .dashLength: return 6
        case .dashGap: return 4
        }
    }
}

private struct GraphStyleSelection {
    let series: GraphColorChoice
    let setting: GraphStyleSetting
    let value: Double
}

private struct GraphColorChoice {
    let label: String
    let key: String
    let automatic: NSColor

    static let cpu = Self(label: "CPU使用率", key: "cpu.usage", automatic: rgb(0xFFE58C))
    static let memory = Self(label: "再利用可能率", key: "memory.reclaimable", automatic: rgb(0x9CF2AE))
    static let pressure = Self(label: "メモリプレッシャー", key: "memory.pressure",
                               automatic: rgb(0xDDC2FF))
    static let internalDisk = Self(label: "Macintosh", key: "disk.internal", automatic: rgb(0x66F2D7))
    private static let externalPalette: [NSColor] = [
        rgb(0x91C9FF), rgb(0xD6BFFF), rgb(0xFFE58C), rgb(0xFBF4DF)
    ]

    private static func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: Double((hex >> 16) & 255) / 255,
                green: Double((hex >> 8) & 255) / 255,
                blue: Double(hex & 255) / 255, alpha: 1)
    }

    static func external(_ volume: ExternalVolumeUsage, slot: Int) -> Self {
        Self(label: volume.name, key: "disk.external.slot.\(slot + 1)", automatic: externalPalette[slot])
    }

    private var preferenceKey: String { "graphColor." + key }

    var custom: NSColor? {
        guard let components = UserDefaults.standard.array(forKey: preferenceKey) as? [Double],
              components.count == 3, components.allSatisfy({ (0...1).contains($0) }) else { return nil }
        return NSColor(srgbRed: components[0], green: components[1], blue: components[2], alpha: 1)
    }

    func color(for tone: WallpaperTone?) -> NSColor {
        custom ?? tone?.adjusted(automatic) ?? automatic
    }

    func value(_ setting: GraphStyleSetting) -> Double {
        let stored = UserDefaults.standard.double(forKey: "graphStyle.\(key).\(setting.rawValue)")
        return setting.options.contains { $0.value == stored } ? stored : setting.initial
    }

    func save(_ value: Double, for setting: GraphStyleSetting) {
        UserDefaults.standard.set(value, forKey: "graphStyle.\(key).\(setting.rawValue)")
    }

    var marker: String? {
        switch value(.marker) {
        case 1: return "●"
        case 2: return "■"
        case 3: return "▲"
        case 4: return "◆"
        default: return nil
        }
    }

    var legend: String {
        marker.map { "\($0) \(label)" } ?? label
    }


    func save(_ color: NSColor) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return }
        let components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { min(1, max(0, Double($0))) }
        UserDefaults.standard.set(components, forKey: preferenceKey)
    }

    func reset() {
        UserDefaults.standard.removeObject(forKey: preferenceKey)
    }
}

private struct ExternalGraphSeries {
    let volume: ExternalVolumeUsage
    let slot: Int

    var color: GraphColorChoice { .external(volume, slot: slot) }
}

private enum DesktopGraphSection: String, CaseIterable {
    case cpu, memory, storage

    static let hiddenPreferenceKey = "desktopHiddenGraphSections"

    var title: String {
        switch self {
        case .cpu: return "CPU使用率"
        case .memory: return "メモリ"
        case .storage: return "ストレージ"
        }
    }

    var height: CGFloat {
        switch self {
        case .cpu: return 110
        case .memory: return 119
        case .storage: return 139
        }
    }

    static func size(for sections: [Self]) -> NSSize {
        let footer: CGFloat = sections.contains(.storage) ? 0 : 21
        return NSSize(width: 320, height: sections.reduce(footer) { $0 + $1.height })
    }
}

private final class DesktopGraphView: NSView {
    var sections = DesktopGraphSection.allCases
    private static let bytesPerGiB = 1_073_741_824.0
    private var samples: [UsageSample] = []
    private var external: [ExternalGraphSeries] = []
    private var rangeTitle = GraphRange.twoHours.title
    var wallpaperTone: WallpaperTone? {
        didSet {
            if wallpaperTone != oldValue { needsDisplay = true }
        }
    }

    var menuForSeries: ((GraphColorChoice) -> NSMenu?)?
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let choice = colorChoice(at: point) else { return nil }
        return menuForSeries?(choice)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let choice = colorChoice(at: point), let menu = menuForSeries?(choice) {
            menu.popUp(positioning: nil, at: point, in: self)
        } else {
            window?.performDrag(with: event)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for (_, rect) in legendLayout + [(.cpu, cpuTitleFrame)] where !rect.isEmpty {
            addCursorRect(rect, cursor: .pointingHand)
        }
    }

    func colorChoice(at point: NSPoint) -> GraphColorChoice? {
        if cpuTitleFrame.contains(point) { return .cpu }
        return legendLayout.first { $0.rect.contains(point) }?.choice
    }

    private var cpuTitleFrame: NSRect {
        guard sections.contains(.cpu) else { return .zero }
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        return NSRect(x: 14, y: top(of: .cpu) - 23,
                      width: ceil(title(for: .cpu).size(withAttributes: [.font: font]).width) + 4, height: 15)
    }

    private func top(of section: DesktopGraphSection) -> CGFloat {
        bounds.maxY - sections.prefix { $0 != section }.reduce(0) { $0 + $1.height }
    }

    private func title(for section: DesktopGraphSection) -> String {
        let label = section == .storage ? "ストレージの空き容量 · GiB" : section.title
        return section == sections.first ? "\(label) · \(rangeTitle)" : label
    }

    private var legendLayout: [(choice: GraphColorChoice, rect: NSRect)] {
        var frames: [(GraphColorChoice, NSRect)] = []
        if sections.contains(.memory) {
            frames += legendFrames([.memory, .pressure], y: top(of: .memory) - 116)
        }
        if sections.contains(.storage) {
            frames += legendFrames([.internalDisk] + external.map(\.color), y: 10)
        }
        return frames
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("履歴グラフ")
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    func update(samples: [UsageSample], rangeTitle: String, external: [ExternalGraphSeries]) {
        self.samples = samples
        self.rangeTitle = rangeTitle
        self.external = external
        let externalNames = external.map { $0.volume.name }.joined(separator: "、")
        let externalSummary = external.isEmpty ? "" : "。ストレージ右軸は外付けの\(externalNames)"
        window?.invalidateCursorRects(for: self)
        let descriptions = sections.map { section in
            switch section {
            case .cpu: return section.title
            case .memory: return "メモリ左軸は再利用可能率、右軸はメモリプレッシャー"
            case .storage: return "ストレージ左軸はMacintosh\(externalSummary)"
            }
        }
        setAccessibilityValue(([rangeTitle] + descriptions).joined(separator: "。"))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        for section in sections {
            let top = top(of: section)
            let chart = NSRect(x: 48, y: top - (section == .storage ? 94 : 95),
                               width: bounds.width - 104, height: section == .cpu ? 62 : 61)
            drawLabel(title(for: section), x: 14, y: top - (section == .cpu ? 23 : 24),
                      width: bounds.width - 28, color: .white)
            switch section {
            case .cpu: drawCPU(chart: chart)
            case .memory: drawMemory(chart: chart)
            case .storage: drawStorage(chart: chart)
            }
            if section == sections.last {
                drawTimes(chart: chart, y: section == .storage ? chart.minY - 17 : 8)
            }
        }
        for (choice, rect) in legendLayout {
            drawLabel(choice.legend, x: rect.minX, y: rect.minY, width: rect.width,
                      color: choice.color(for: wallpaperTone), fontSize: 10)
        }
    }

    private func drawCPU(chart: NSRect) {
        let cpu: GraphColorChoice = .cpu
        let cpuAxis = AxisScale(lower: 0, upper: 100, step: 25)
        drawAxis(cpuAxis, chart: chart, unit: "%", color: cpu.color(for: wallpaperTone), maxTicks: 5)
        drawSeries(samples.map { $0.cpuUsageFraction.map { $0 * 100 } }, chart: chart, axis: cpuAxis, style: cpu)
    }

    private func drawMemory(chart: NSRect) {
        let memory: GraphColorChoice = .memory
        let pressure: GraphColorChoice = .pressure
        let memoryValues = samples.map { $0.memoryReclaimableFraction.map { $0 * 100 } }
        let memoryAxis = AxisScale.nice(values: memoryValues.compactMap { $0 }, minimumSpan: 10, bounds: 0...100)
        drawAxis(memoryAxis, chart: chart, unit: "%", color: memory.color(for: wallpaperTone))
        let pressureAxis = AxisScale(lower: 0, upper: 2, step: 1)
        drawAxis(pressureAxis, chart: chart, unit: "", color: pressure.color(for: wallpaperTone), right: true,
                 labels: [0: "正常", 1: "注意", 2: "逼迫"])
        drawSeries(samples.map { $0.memoryPressure?.chartLevel }, chart: chart,
                   axis: pressureAxis, style: pressure, stepped: true)
        drawSeries(memoryValues, chart: chart, axis: memoryAxis, style: memory)
    }

    private func drawStorage(chart: NSRect) {
        let disk: GraphColorChoice = .internalDisk
        let diskValues = samples.map { $0.diskFreeBytes.map { Double($0) / Self.bytesPerGiB } }
        let centeredDiskAxis = AxisScale.nice(values: diskValues.compactMap { $0 }, minimumSpan: 40, bounds: 0...Int.max)
        let externalValues = external.map { series in
            samples.map { series.volume.freeBytes(in: $0).map { Double($0) / Self.bytesPerGiB } }
        }
        // Make room on opposite sides of the two scales when both lines can be drawn.
        let separateAxes = diskValues.contains { $0 != nil } && externalValues.contains { $0.contains { $0 != nil } }
        let diskAxis = separateAxes ? centeredDiskAxis.addingHeadroom(above: true) : centeredDiskAxis

        drawAxis(diskAxis, chart: chart, unit: "", color: disk.color(for: wallpaperTone))
        drawSeries(diskValues, chart: chart, axis: diskAxis, style: disk,
                   stabilizeSubpixelMovement: true)
        if !external.isEmpty {
            let valuesForScale = externalValues.flatMap { $0.compactMap { $0 } }
                + external.compactMap { $0.volume.freeBytes.map { Double($0) / Self.bytesPerGiB } }
            let centeredAxis = AxisScale.nice(values: valuesForScale, minimumSpan: 40, bounds: 0...Int.max)
            let axis = separateAxes ? centeredAxis.addingHeadroom(above: false) : centeredAxis
            drawAxis(axis, chart: chart, unit: "", color: .white, right: true)
            for (index, series) in external.enumerated() {
                drawSeries(externalValues[index], chart: chart, axis: axis,
                           style: series.color, markerOffset: series.slot)
            }
        }
    }

    private func legendFrames(_ series: [GraphColorChoice], y: CGFloat) -> [(GraphColorChoice, NSRect)] {
        let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        let gaps: CGFloat = 6
        let plotWidth = bounds.width - 104
        let gapWidth = gaps * CGFloat(series.count - 1)
        let available = plotWidth - gapWidth
        let widths = series.map { ceil($0.legend.size(withAttributes: [.font: font]).width) + 1 }
        // Give short names only the space they need, then divide what remains among longer names.
        var fitted = widths
        fitted[0] = min(widths[0], available / (series.count > 1 ? 2 : 1))
        var remaining = available - fitted[0]
        let right = widths.indices.dropFirst().sorted { widths[$0] < widths[$1] }
        for (offset, index) in right.enumerated() {
            fitted[index] = min(widths[index], remaining / CGFloat(right.count - offset))
            remaining -= fitted[index]
        }

        var x = 48 + (plotWidth - fitted.reduce(0, +) - gapWidth) / 2
        return zip(series, fitted).map { choice, width in
            let rect = NSRect(x: x, y: y, width: width, height: 15)
            x += width + gaps
            return (choice, rect)
        }
    }

    private func drawLabel(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat, color: NSColor, fontSize: CGFloat = 11) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        text.draw(in: NSRect(x: x, y: y, width: width, height: 15), withAttributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ])
    }

    private func drawAxis(_ axis: AxisScale, chart: NSRect, unit: String, color: NSColor, right: Bool = false,
                          labels: [Int: String] = [:], maxTicks: Int = 4) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
            .foregroundColor: color
        ]
        for tick in axis.labeledTicks(maxCount: maxTicks) {
            let y = ordinate(Double(tick), axis: axis, chart: chart)
            let text = labels[tick] ?? "\(tick)\(unit)"
            let x = right ? chart.maxX + 5 : chart.minX - 5 - text.size(withAttributes: attributes).width
            text.draw(at: NSPoint(x: x, y: y - 5), withAttributes: attributes)
            (right ? color.withAlphaComponent(0.55) : NSColor(calibratedWhite: 1, alpha: 0.13)).setStroke()
            let start = right ? chart.maxX : chart.minX
            let end = right ? chart.maxX + 3 : chart.maxX
            NSBezierPath.strokeLine(from: NSPoint(x: start, y: y), to: NSPoint(x: end, y: y))
        }
    }

    private func drawTimes(chart: NSRect, y: CGFloat) {
        guard let first = samples.first?.timestamp, let last = samples.last?.timestamp else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d H:mm"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
            .foregroundColor: NSColor(calibratedWhite: 0.78, alpha: 1)
        ]
        formatter.string(from: first).draw(at: NSPoint(x: chart.minX, y: y), withAttributes: attributes)
        if last > first {
            let end = formatter.string(from: last)
            end.draw(at: NSPoint(x: chart.maxX - end.size(withAttributes: attributes).width, y: y), withAttributes: attributes)
        }
    }

    private func ordinate(_ value: Double, axis: AxisScale, chart: NSRect) -> CGFloat {
        let fraction = (value - Double(axis.lower)) / Double(axis.upper - axis.lower)
        return chart.minY + chart.height * min(1, max(0, fraction))
    }

    private func drawSeries(_ values: [Double?], chart: NSRect, axis: AxisScale,
                            style: GraphColorChoice, stepped: Bool = false, markerOffset: Int = 0,
                            stabilizeSubpixelMovement: Bool = false) {
        guard let first = samples.first?.timestamp, let last = samples.last?.timestamp else { return }
        let color = style.color(for: wallpaperTone)
        let marker = style.marker
        let span = max(last.timeIntervalSince(first), 1)
        let path = NSBezierPath()
        let markerStride = max(4, values.count / 6)
        // Keep subpixel fluctuations from changing antialiasing along a nearly flat line.
        let tolerance = stabilizeSubpixelMovement ? 0.25 / (window?.backingScaleFactor ?? 1) : 0
        var previous: (timestamp: Date, point: NSPoint)?
        var connected = false
        var marks: [NSPoint] = []
        func finishSegment() {
            guard let previous, !connected else { return }
            let point = previous.point
            path.move(to: NSPoint(x: max(chart.minX, point.x - 1), y: point.y))
            path.line(to: NSPoint(x: min(chart.maxX, point.x + 1), y: point.y))
        }
        for (index, observation) in zip(samples, values).enumerated() {
            let (sample, value) = observation
            guard let value else {
                finishSegment()
                previous = nil
                continue
            }
            let x = chart.minX + chart.width * sample.timestamp.timeIntervalSince(first) / span
            var point = NSPoint(x: x, y: ordinate(value, axis: axis, chart: chart))
            if let previous, sample.timestamp.timeIntervalSince(previous.timestamp) <= 90 {
                if abs(point.y - previous.point.y) < tolerance { point.y = previous.point.y }
                if stepped { path.line(to: NSPoint(x: x, y: previous.point.y)) }
                path.line(to: point)
                connected = true
            } else {
                finishSegment()
                path.move(to: point)
                connected = false
            }
            previous = (sample.timestamp, point)
            if marker != nil, index % markerStride == markerOffset * markerStride / 4 {
                marks.append(point)
            }
        }
        finishSegment()
        let width = style.value(.width)
        let gap = style.value(.dashGap)
        path.lineWidth = width
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        switch style.value(.stroke) {
        case 1: path.setLineDash([0.1, width + gap], count: 2, phase: 0)
        case 2: path.setLineDash([style.value(.dashLength), width + gap], count: 2, phase: 0)
        default: break
        }
        color.setStroke()
        path.stroke()
        if let marker {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: max(8, width * 3), weight: .bold), .foregroundColor: color
            ]
            let size = marker.size(withAttributes: attributes)
            if marks.isEmpty, let previous { marks.append(previous.point) }
            for point in marks {
                marker.draw(at: NSPoint(x: point.x - size.width / 2, y: point.y - size.height / 2),
                            withAttributes: attributes)
            }
        }
    }

}

private final class LogWindowController: NSWindowController {
    private let textView: NSTextView
    private let logURL: URL
    private var sharedText = ""

    init(title: String, text: String, sharedText: String, logURL: URL) {
        self.logURL = logURL
        textView = NSTextView(frame: .zero)

        let visibleFrame = NSScreen.main?.visibleFrame
            ?? NSRect(origin: .zero, size: NSSize(width: 1_440, height: 900))
        let windowSize = NSSize(
            width: max(420, min(720, visibleFrame.width - 80)),
            height: max(260, min(520, visibleFrame.height - 80))
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.level = .normal
        window.minSize = NSSize(width: 420, height: 260)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)

        let contentView = NSView()
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.setAccessibilityLabel("\(title)の内容")
        scrollView.documentView = textView

        let copyButton = NSButton(title: "共有用にコピー", target: self, action: #selector(copyLog(_:)))
        let revealButton = NSButton(title: "Finderで表示", target: self, action: #selector(revealLog(_:)))
        let closeButton = NSButton(title: "閉じる", target: window, action: #selector(NSWindow.performClose(_:)))
        for button in [copyButton, revealButton, closeButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.bezelStyle = .rounded
            contentView.addSubview(button)
        }
        closeButton.keyEquivalent = "\r"

        contentView.addSubview(scrollView)
        window.contentView = contentView
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 16),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            scrollView.bottomAnchor.constraint(equalTo: closeButton.topAnchor, constant: -12),
            copyButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            copyButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16),
            revealButton.leadingAnchor.constraint(equalTo: copyButton.trailingAnchor, constant: 8),
            revealButton.bottomAnchor.constraint(equalTo: copyButton.bottomAnchor),
            closeButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            closeButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16),
            closeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 90)
        ])
        update(text: text, sharedText: sharedText)
    }

    required init?(coder: NSCoder) { nil }

    func update(text: String, sharedText: String) {
        self.sharedText = sharedText
        textView.string = text
        textView.scrollToBeginningOfDocument(nil)
    }

    @objc private func copyLog(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sharedText, forType: .string)
    }

    @objc private func revealLog(_ sender: Any?) {
        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logURL])
        } else {
            NSWorkspace.shared.open(logURL.deletingLastPathComponent())
        }
    }
}

private final class StorageMonitor: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let refreshQueue = DispatchQueue(label: "jp.ra.mac-storage-monitor", qos: .utility)
    private var timer: Timer?
    // Accessed only on refreshQueue.
    private var previousCPUTicks: CPUTicks?
    private var latestStorageSnapshot: StorageSnapshot?
    private static let storageMenuLimit = 10
    private static let includeMusicCachesKey = "includeMusicCachesInDiagnostics"
    private var history: [UsageSample] = []
    // The refresh queue owns the live mount descriptors.
    private let externalMounts = ExternalMountHistory()
    private let launchTime = Date()
    private var externalInventory: ExternalVolumeUsage.Inventory?
    private var externalGraphCandidates: [ExternalVolumeUsage] = []
    private var preferredExternalKey: String?
    private var externalSeries: [ExternalGraphSeries] = []
    private var hiddenExternalKeys = Set<String>()
    private var editingGraphColor: GraphColorChoice?
    private var allowsOtherWindowsFront = true
    private var graphRange = GraphRange.twoHours
    private var visibleGraphSections = DesktopGraphSection.allCases
    private var trendDetector = DiskTrendDetector()
    private let diagnosticsQueue = DispatchQueue(label: "jp.ra.mac-storage-monitor.diagnostics", qos: .utility)
    private let broadDiagnosticsQueue = DispatchQueue(label: "jp.ra.mac-storage-monitor.broad-diagnostics", qos: .utility)
    // Owned exclusively by diagnosticsQueue, independent from the 30-second sampler.
    private var lastDiagnosticScan: Date?
    private var lastBroadDiagnosticScan: Date?
    private enum LogIssue: String, CaseIterable {
        case capacity = "容量履歴の保存失敗"
        case trend = "増減ログの保存失敗"
        case regions = "領域ログの保存失敗"
        case broadRegions = "追加領域ログの保存失敗"
        case retention = "ログ整理の失敗"
    }
    private var logIssues: [LogIssue: String] = [:]
    private var capacityDetails: [String] = []
    private let retainedLogs = RetainedLogs(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacStorageMonitor"))
    private let reportQueue = DispatchQueue(label: "jp.ra.mac-storage-monitor.reports", qos: .userInitiated)
    private var desktopPanel: NSPanel?
    private let wallpaperSampler = WallpaperPaletteSampler()
    private var pendingWallpaperRefresh: DispatchWorkItem?
    private var desktopGraph: DesktopGraphView?
    private var sampleLogWindowController: LogWindowController?
    private var diskDropLogWindowController: LogWindowController?
    private var storageDetailsWindowController: LogWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        restorePreferences()
        createDesktopWidget()
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(externalMountChanged(_:)),
                                                              name: name, object: nil)
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        menuNeedsUpdate(menu)
        statusItem.menu = menu
        refreshQueue.async { [weak self] in
            guard let self else { return }
            self.maintainLogs(force: true)
            let saved = self.loadRecentSamples()
            let events = (try? self.retainedLogs.load(DiskTrendEvent.self, from: self.trendLogURL())) ?? []
            self.trendDetector = DiskTrendDetector(history: saved, previousEvents: events)
            DispatchQueue.main.async {
                self.history = saved
                self.refresh()
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    @objc private func refreshNow(_ sender: Any?) {
        refresh()
    }

    @objc private func openStorageSettings(_ sender: Any?) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    @objc private func toggleDesktopWidget(_ sender: Any?) {
        guard let desktopPanel else { return }
        if desktopPanel.isVisible {
            desktopPanel.orderOut(nil)
            UserDefaults.standard.set(false, forKey: "desktopWidgetVisible")
        } else {
            desktopPanel.orderFrontRegardless()
            refreshWallpaperPalette()
            UserDefaults.standard.set(true, forKey: "desktopWidgetVisible")
        }
    }

    private func restorePreferences() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "allowsOtherWindowsFront") != nil {
            allowsOtherWindowsFront = defaults.bool(forKey: "allowsOtherWindowsFront")
        }
        let hidden = defaults.stringArray(forKey: DesktopGraphSection.hiddenPreferenceKey) ?? []
        let sections = DesktopGraphSection.allCases.filter { !hidden.contains($0.rawValue) }
        if !sections.isEmpty {
            visibleGraphSections = sections
        }
        if let savedRange = GraphRange(rawValue: defaults.integer(forKey: "graphRangeHours")) {
            graphRange = savedRange
        }
    }

    @objc private func externalMountChanged(_ notification: Notification) {
        refreshQueue.async { [weak self] in
            self?.externalMounts.handleMountNotification(notification)
        }
    }

    private func refresh() {
        refreshQueue.async { [weak self] in
            guard let self else { return }
            self.maintainLogs()
            let disk = self.readDiskUsage()
            let memory = self.readMemoryUsage()
            let cpuUsage = self.readCPUUsage()
            let externalVolumes = self.externalMounts.observe()
            var trendTriggered = false
            let system = TransientDiagnostics.systemMemory()
            let sample = UsageSample(timestamp: system.timestamp, diskFreeBytes: disk?.available,
                                     memoryReclaimableFraction: memory?.reclaimableFraction,
                                     bootTime: system.bootTime, swapUsedBytes: system.swapUsedBytes,
                                     swapTotalBytes: system.swapTotalBytes,
                                     systemObservationNotes: system.notes.map { "\($0.probe): \($0.status) (\($0.detail))" },
                                     externalVolumes: externalVolumes?.historyObservations,
                                     memoryPressure: memory?.pressure, cpuUsageFraction: cpuUsage)
            self.appendSample(sample)
            if disk != nil {
                do {
                    let events = try self.trendDetector.observePersisting(sample) { events in
                        try self.retainedLogs.append(events, to: self.trendLogURL())
                    }
                    trendTriggered = !events.isEmpty
                    reportLogIssue(.trend)
                } catch {
                    trendTriggered = true
                    reportLogIssue(.trend, error: error)
                }
            }
            if let disk { self.enqueueDiagnostics(freeBytes: disk.available, urgent: trendTriggered) }
            if let disk { self.enqueueBroadDiagnostics(freeBytes: disk.available, urgent: trendTriggered) }
            DispatchQueue.main.async {
                self.render(disk: disk, memory: memory, cpuUsage: cpuUsage,
                            externalVolumes: externalVolumes, sample: sample)
            }
        }
    }

    private func render(disk: DiskUsage?, memory: MemoryUsage?, cpuUsage: Double?,
                        externalVolumes: ExternalVolumeUsage.Inventory?,
                        sample: UsageSample) {
        externalInventory = externalVolumes
        let volumes = externalVolumes?.volumes ?? []
        let statusVolumes = Array(volumes.prefix(ExternalVolumeUsage.monitorLimit))
        guard let button = statusItem.button else { return }
        let warning = disk.map { $0.availableFraction < 0.10 || $0.available < 50 * 1_024 * 1_024 * 1_024 } ?? false
        button.attributedTitle = statusBarTitle(disk: disk, memory: memory, cpuUsage: cpuUsage,
                                                externalVolumes: statusVolumes, warning: warning)
        button.contentTintColor = nil
        let diskSummary = disk.map { "空き \(format(bytes: $0.available))" } ?? "空き容量を確認中"
        let memorySummary = memory.map { "再利用可能 \(Int($0.reclaimableFraction * 100))%" } ?? "メモリを確認中"
        let externalSummary = statusVolumes.map { volume in
            volume.freeBytes.map { "\(volume.displayName) 空き \(format(bytes: $0))" }
                ?? "\(volume.displayName) 容量の取得失敗"
        }
        let cpuSummary = cpuUsage.map { "CPU使用率 \(wholePercent($0))" } ?? "CPU使用率を計測中"
        let accessibilitySummary = (externalSummary + [diskSummary, memorySummary, cpuSummary]).joined(separator: "、")
        button.setAccessibilityLabel(accessibilitySummary)
        button.toolTip = accessibilitySummary
        history.append(sample)
        updateDesktopGraph()
        refreshWallpaperPalette()

        capacityDetails = [disk.map {
            "Macintosh: 使用 \(format(bytes: $0.used)) / \(format(bytes: $0.total))（空き \(format(bytes: $0.available))）"
        } ?? "Macintosh: 容量を取得できませんでした"]
        for volume in volumes {
            let details: String
            if let total = volume.totalBytes, let free = volume.freeBytes {
                let used = max(0, total - free)
                details = "使用 \(format(bytes: used)) / \(format(bytes: total))（空き \(format(bytes: free))）"
            } else {
                let free = volume.freeBytes.map { format(bytes: $0) } ?? "取得失敗"
                let total = volume.totalBytes.map { format(bytes: $0) } ?? "取得失敗"
                details = "空き \(free) / 全体 \(total)"
            }
            let historyNote = volume.seriesID == nil ? "（マウントの監視不可・現在値のみ）" : ""
            capacityDetails.append("\(volume.displayName): \(details)\(historyNote)")
        }
        if let externalVolumes {
            let describedPaths = Set(volumes.compactMap(\.mountPath))
            for path in externalVolumes.unresolvedMountPaths.subtracting(describedPaths).sorted() {
                let label = URL(fileURLWithPath: path).lastPathComponent
                capacityDetails.append("\(label): マウント中・ボリューム情報の取得失敗")
            }
        } else {
            capacityDetails.append("外付けボリュームの接続状態を取得できませんでした")
        }

        capacityDetails.append(memory.map {
            "メモリ: 再利用可能目安 \(format(bytes: Int64($0.reclaimable))) / \(format(bytes: Int64($0.total)))"
        } ?? "メモリ: 容量を取得できませんでした")

    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !externalGraphCandidates.isEmpty {
            let selection = NSMenuItem(title: "外付けグラフの表示対象（同時に最大4台）", action: nil, keyEquivalent: "")
            let volumeMenu = NSMenu()
            let drawn = Set(externalSeries.map { $0.volume.selectionKey })
            for volume in externalGraphCandidates {
                let title = "\(volume.displayName)（\(externalStatus(volume))）"
                let item = volumeMenu.addItem(withTitle: title, action: #selector(toggleExternalVolume(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = volume.selectionKey
                item.state = hiddenExternalKeys.contains(volume.selectionKey) ? .off
                    : drawn.contains(volume.selectionKey) ? .on : .mixed
            }
            selection.submenu = volumeMenu
            menu.addItem(selection)
            menu.addItem(.separator())
        }

        addStorageMenuItems(to: menu)
        let settingsItem = NSMenuItem(title: "診断設定", action: nil, keyEquivalent: "")
        let settings = NSMenu()
        let musicItem = settings.addItem(withTitle: "Music・iTunesのキャッシュを診断対象に含める",
                                         action: #selector(toggleMusicCacheDiagnostics(_:)), keyEquivalent: "")
        musicItem.target = self
        musicItem.state = UserDefaults.standard.bool(forKey: Self.includeMusicCachesKey) ? .on : .off
        let explanation = settings.addItem(withTitle: "オンにするとmacOSがアクセス許可を求めることがあります。",
                                           action: nil, keyEquivalent: "")
        explanation.isEnabled = false
        settingsItem.submenu = settings
        menu.addItem(settingsItem)
        for issue in LogIssue.allCases {
            guard let message = logIssues[issue] else { continue }
            let action = issue == .regions || issue == .broadRegions
                ? #selector(showStorageDetails(_:)) : #selector(showDiskDropLog(_:))
            menu.addItem(withTitle: message, action: action, keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        let widgetTitle = desktopPanel?.isVisible == true ? "デスクトップグラフを隠す" : "デスクトップグラフを表示"
        menu.addItem(withTitle: widgetTitle, action: #selector(toggleDesktopWidget(_:)), keyEquivalent: "g").target = self
        menu.addItem(withTitle: "今すぐ更新", action: #selector(refreshNow(_:)), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "容量変動・増減の内訳を表示", action: #selector(showDiskDropLog(_:)), keyEquivalent: "d").target = self
        menu.addItem(withTitle: "容量履歴ログを表示", action: #selector(showSampleLog(_:)), keyEquivalent: "h").target = self
        addGraphVisibilityMenu(to: menu)
        let rangeItem = NSMenuItem(title: "グラフの表示期間", action: nil, keyEquivalent: "")
        let rangeMenu = NSMenu()
        for range in GraphRange.allCases {
            let item = NSMenuItem(title: range.title, action: #selector(selectGraphRange(_:)), keyEquivalent: "")
            item.target = self
            item.tag = range.rawValue
            item.state = range == graphRange ? .on : .off
            rangeMenu.addItem(item)
        }
        rangeItem.submenu = rangeMenu
        menu.addItem(rangeItem)
        addGraphColorMenu(to: menu)
        menu.addItem(withTitle: allowsOtherWindowsFront ? "この表示を最前面にする" : "他のウィンドウを前面にする", action: #selector(toggleFrontmost(_:)), keyEquivalent: "f").target = self
        menu.addItem(withTitle: "ストレージ設定を開く", action: #selector(openStorageSettings(_:)), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: versionDescription(), action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "終了", action: #selector(quit(_:)), keyEquivalent: "q").target = self
    }

    @objc private func toggleMusicCacheDiagnostics(_ sender: NSMenuItem) {
        let defaults = UserDefaults.standard
        let enabled = !defaults.bool(forKey: Self.includeMusicCachesKey)
        defaults.set(enabled, forKey: Self.includeMusicCachesKey)
        sender.state = enabled ? .on : .off
    }

    private func orderedStorageMeasurements(in snapshot: StorageSnapshot) -> [StorageMeasurement] {
        snapshot.measurements.sorted { lhs, rhs in
            if lhs.complete != rhs.complete { return lhs.complete }
            if lhs.allocatedBytes != rhs.allocatedBytes { return lhs.allocatedBytes > rhs.allocatedBytes }
            return (lhs.name, lhs.path) < (rhs.name, rhs.path)
        }
    }

    private func addStorageMenuItems(to menu: NSMenu) {
        let complete = latestStorageSnapshot.map { orderedStorageMeasurements(in: $0).filter(\.complete) } ?? []
        let title = complete.count > Self.storageMenuLimit ? "領域別の容量（上位10件）" : "領域別の容量"
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        for entry in complete.prefix(Self.storageMenuLimit) {
            menu.addItem(withTitle: "  \(entry.name): \(format(bytes: entry.allocatedBytes))", action: nil, keyEquivalent: "")
        }
        if complete.isEmpty {
            let status = latestStorageSnapshot == nil ? "初回計測中…" : "完了した計測項目なし"
            menu.addItem(withTitle: "  \(status)", action: nil, keyEquivalent: "")
        }
        let detailsTitle = latestStorageSnapshot.map { "容量と領域の詳細を表示（全\($0.measurements.count)件）…" }
            ?? "容量と領域の詳細を表示…"
        menu.addItem(withTitle: detailsTitle, action: #selector(showStorageDetails(_:)), keyEquivalent: "").target = self
    }

    @objc private func showStorageDetails(_ sender: Any?) {
        var sections = ["現在の容量\n" + (capacityDetails.isEmpty ? "取得中…" : capacityDetails.joined(separator: "\n"))]
        let issues = [LogIssue.regions, .broadRegions].compactMap { logIssues[$0] }
        if !issues.isEmpty { sections.append(issues.joined(separator: "\n")) }
        if let snapshot = latestStorageSnapshot {
            let timestamp = snapshot.finishedAt.formatted(date: .abbreviated, time: .standard)
            let incomplete = snapshot.measurements.count { !$0.complete }
            let rows = orderedStorageMeasurements(in: snapshot).map { entry in
                let result = entry.complete ? format(bytes: entry.allocatedBytes) : "計測未完了: \(entry.reason ?? "理由不明")"
                return "\(entry.name) — \(result)\n  \(entry.path)"
            }
            let contents = rows.isEmpty ? "計測項目なし" : rows.joined(separator: "\n\n")
            sections.append("領域ごとの割当容量\n計測日時  \(timestamp) · 未完了 \(incomplete)件\n\n\(contents)")
            if !snapshot.discoveryNotes.isEmpty {
                sections.append(snapshot.discoveryNotes.joined(separator: "\n"))
            }
        } else {
            sections.append("領域ごとの割当容量\n初回計測中…")
        }
        let text = sections.joined(separator: "\n\n")

        let sharedText = StorageComparison.sharedSummary(
            detailed: latestStorageSnapshot.map { [$0] } ?? [], hourly: [], broad: [], events: [])
        if let controller = storageDetailsWindowController {
            controller.update(text: text, sharedText: sharedText)
        } else {
            storageDetailsWindowController = LogWindowController(
                title: "容量と領域の詳細", text: text, sharedText: sharedText, logURL: snapshotLogURL()
            )
        }
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        storageDetailsWindowController?.showWindow(nil)
        storageDetailsWindowController?.window?.makeKeyAndOrderFront(nil)
    }

    private func updateExternalSeries(_ volumes: [ExternalVolumeUsage]) {
        let oldSlots = Dictionary(uniqueKeysWithValues: externalSeries.map { ($0.volume.selectionKey, $0.slot) })
        var available = Set(0..<ExternalVolumeUsage.monitorLimit)
        available.subtract(volumes.compactMap { oldSlots[$0.selectionKey] })
        externalSeries = volumes.map { volume in
            if let slot = oldSlots[volume.selectionKey] { return ExternalGraphSeries(volume: volume, slot: slot) }
            let slot = available.min()!
            available.remove(slot)
            return ExternalGraphSeries(volume: volume, slot: slot)
        }
    }

    private func externalStatus(_ volume: ExternalVolumeUsage) -> String {
        if let current = externalInventory?.volumes.first(where: { $0.seriesID == volume.seriesID }) {
            return current.freeBytes == nil
                ? "接続中・取得失敗" : "接続中"
        }
        if let observedAt = volume.observedAt, observedAt < launchTime { return "過去の系列" }
        guard externalInventory?.unresolvedMountPaths.isEmpty == true else { return "過去の系列・接続状態不明" }
        return "切断・監視終了"
    }

    private func updateDesktopGraph() {
        let now = Date()
        history.removeAll { $0.timestamp < now.addingTimeInterval(-GraphRange.sevenDays.duration) }
        let visible = history.filter { $0.timestamp >= now.addingTimeInterval(-graphRange.duration) }
        externalGraphCandidates = ExternalVolumeUsage.graphCandidates(current: externalInventory?.volumes ?? [], samples: visible)
        updateExternalSeries(ExternalVolumeUsage.graphVolumes(candidates: externalGraphCandidates, hidden: hiddenExternalKeys, preferred: preferredExternalKey))
        desktopGraph?.update(samples: visible, rangeTitle: graphRange.title, external: externalSeries)
    }

    @objc private func toggleExternalVolume(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        if externalSeries.contains(where: { $0.volume.selectionKey == key }) {
            hiddenExternalKeys.insert(key)
            if preferredExternalKey == key { preferredExternalKey = nil }
        } else {
            hiddenExternalKeys.remove(key)
            preferredExternalKey = key
        }
        updateDesktopGraph()
    }

    private func addGraphVisibilityMenu(to menu: NSMenu) {
        let item = NSMenuItem(title: "表示するグラフ", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for section in DesktopGraphSection.allCases {
            let row = submenu.addItem(withTitle: section.title, action: #selector(toggleGraphSection(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = section.rawValue
            let visible = visibleGraphSections.contains(section)
            row.state = visible ? .on : .off
            row.isEnabled = !visible || visibleGraphSections.count > 1
        }
        item.submenu = submenu
        menu.addItem(item)
    }

    @objc private func toggleGraphSection(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let section = DesktopGraphSection(rawValue: key),
              let panel = desktopPanel, let graph = desktopGraph else { return }
        var visible = Set(visibleGraphSections)
        if visible.contains(section) {
            guard visible.count > 1 else { return }
            visible.remove(section)
        } else {
            visible.insert(section)
        }
        visibleGraphSections = DesktopGraphSection.allCases.filter { visible.contains($0) }
        let hidden = DesktopGraphSection.allCases.filter { !visible.contains($0) }.map(\.rawValue)
        UserDefaults.standard.set(hidden, forKey: DesktopGraphSection.hiddenPreferenceKey)

        graph.sections = visibleGraphSections
        let height = DesktopGraphSection.size(for: visibleGraphSections).height
        var frame = panel.frame
        frame.origin.y = frame.maxY - height
        if let visibleFrame = panel.screen?.visibleFrame {
            frame.origin.y = max(visibleFrame.minY, min(frame.origin.y, visibleFrame.maxY - height))
        }
        frame.size.height = height
        panel.setFrame(frame, display: true)
        updateDesktopGraph()
        refreshWallpaperPalette()
    }

    private func addGraphColorMenu(to menu: NSMenu) {
        let item = NSMenuItem(title: "グラフの色と線", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let builtIn: [GraphColorChoice] = [.cpu, .memory, .pressure, .internalDisk]
        let choices = builtIn.map { ($0.label, $0) } + externalSeries.map { series in
            ("外付け枠\(series.slot + 1)（\(series.volume.displayName)）", series.color)
        }
        for (title, choice) in choices {
            let seriesItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let options = graphStyleMenu(for: choice)
            seriesItem.submenu = options
            submenu.addItem(seriesItem)
        }
        item.submenu = submenu
        menu.addItem(item)
    }

    private func graphStyleMenu(for choice: GraphColorChoice) -> NSMenu {
        let options = NSMenu()
        let automatic = options.addItem(withTitle: "自動（Auto）", action: #selector(resetGraphColor(_:)), keyEquivalent: "")
        automatic.target = self
        automatic.representedObject = choice
        automatic.state = choice.custom == nil ? .on : .off
        let custom = options.addItem(withTitle: "色を選択…", action: #selector(chooseGraphColor(_:)), keyEquivalent: "")
        custom.target = self
        custom.representedObject = choice
        custom.state = choice.custom == nil ? .off : .on
        options.addItem(.separator())
        for setting in GraphStyleSetting.allCases {
            let settingItem = NSMenuItem(title: setting.title, action: nil, keyEquivalent: "")
            let values = NSMenu()
            let selected = choice.value(setting)
            for option in setting.options {
                let row = values.addItem(withTitle: option.title, action: #selector(setGraphStyle(_:)), keyEquivalent: "")
                row.target = self
                row.state = option.value == selected ? .on : .off
                row.representedObject = GraphStyleSelection(series: choice, setting: setting, value: option.value)
            }
            settingItem.submenu = values
            options.addItem(settingItem)
        }
        return options
    }

    @objc private func setGraphStyle(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? GraphStyleSelection else { return }
        selection.series.save(selection.value, for: selection.setting)
        for option in sender.menu?.items ?? [] { option.state = option === sender ? .on : .off }
        if let graph = desktopGraph {
            graph.window?.invalidateCursorRects(for: graph)
            graph.needsDisplay = true
        }
    }

    @objc private func chooseGraphColor(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? GraphColorChoice else { return }
        let panel = NSColorPanel.shared
        panel.setTarget(nil)
        panel.color = choice.color(for: desktopGraph?.wallpaperTone)
        panel.showsAlpha = false
        panel.isContinuous = false
        editingGraphColor = choice
        panel.setTarget(self)
        panel.setAction(#selector(saveGraphColor(_:)))
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func saveGraphColor(_ sender: NSColorPanel) {
        guard let choice = editingGraphColor else { return }
        choice.save(sender.color)
        updateGraphColorMenuState(for: choice)
        desktopGraph?.needsDisplay = true
    }

    private func updateGraphColorMenuState(for choice: GraphColorChoice) {
        let graphColors = statusItem.menu?.item(withTitle: "グラフの色と線")?.submenu
        for series in graphColors?.items ?? [] {
            guard let options = series.submenu?.items, options.count >= 2,
                  (options[0].representedObject as? GraphColorChoice)?.key == choice.key else { continue }
            options[0].state = choice.custom == nil ? .on : .off
            options[1].state = choice.custom == nil ? .off : .on
        }
    }

    @objc private func resetGraphColor(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? GraphColorChoice else { return }
        if editingGraphColor?.key == choice.key {
            NSColorPanel.shared.setTarget(nil)
            NSColorPanel.shared.orderOut(nil)
            editingGraphColor = nil
        }
        choice.reset()
        updateGraphColorMenuState(for: choice)
        sender.state = .on
        sender.menu?.item(withTitle: "色を選択…")?.state = .off
        desktopGraph?.needsDisplay = true
    }

    @objc private func toggleFrontmost(_ sender: Any?) {
        allowsOtherWindowsFront.toggle()
        desktopPanel?.level = allowsOtherWindowsFront ? .normal : .floating
        UserDefaults.standard.set(allowsOtherWindowsFront, forKey: "allowsOtherWindowsFront")
    }

    @objc private func selectGraphRange(_ sender: NSMenuItem) {
        guard let range = GraphRange(rawValue: sender.tag) else { return }
        graphRange = range
        UserDefaults.standard.set(range.rawValue, forKey: "graphRangeHours")
        updateDesktopGraph()
    }

    @objc private func showSampleLog(_ sender: Any?) {
        let text = (try? retainedLogs.readText(from: sampleLogURL())) ?? "記録はまだありません。"
        let displayText = String(text.suffix(24_000))
        let sharedText = RetainedLogs.sharedCapacitySummary(displayText)
        if let sampleLogWindowController {
            sampleLogWindowController.update(text: displayText, sharedText: sharedText)
            sampleLogWindowController.showWindow(nil)
            sampleLogWindowController.window?.makeKeyAndOrderFront(nil)
        } else {
            sampleLogWindowController = LogWindowController(
                title: "容量履歴ログ",
                text: displayText,
                sharedText: sharedText,
                logURL: sampleLogURL()
            )
            sampleLogWindowController?.showWindow(nil)
        }
    }

    @objc private func showDiskDropLog(_ sender: Any?) {
        reportQueue.async { [weak self] in
            guard let self else { return }
            let (text, sharedText) = self.formattedDiskDropEpisodes()
            DispatchQueue.main.async {
                if let controller = self.diskDropLogWindowController {
                    controller.update(text: text, sharedText: sharedText)
                    controller.showWindow(nil)
                    controller.window?.makeKeyAndOrderFront(nil)
                } else {
                    self.diskDropLogWindowController = LogWindowController(
                        title: "容量変動・増減の内訳", text: text, sharedText: sharedText, logURL: self.snapshotLogURL())
                    self.diskDropLogWindowController?.showWindow(nil)
                }
            }
        }
    }

    private func reportLogIssue(_ issue: LogIssue, error: Error? = nil) {
        let message = error.map { "\(issue.rawValue): \($0.localizedDescription)" }
        DispatchQueue.main.async { self.logIssues[issue] = message }
    }

    private func maintainLogs(force: Bool = false) {
        do {
            _ = try retainedLogs.maintain(force: force)
            reportLogIssue(.retention)
        } catch {
            reportLogIssue(.retention, error: error)
        }
    }

    private func sampleLogURL() -> URL {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacStorageMonitor/capacity-samples.jsonl")
        return url
    }

    private func appendSample(_ sample: UsageSample) {
        let url = sampleLogURL()
        let iso = ISO8601DateFormatter()
        var record: [String: Any] = ["capacity_version": 3,
                                     "ts": iso.string(from: sample.timestamp)]
        if let free = sample.diskFreeBytes { record["free_bytes"] = free }
        if let reclaimable = sample.memoryReclaimableFraction {
            record["reclaimable_memory_bytes"] = UInt64(Double(ProcessInfo.processInfo.physicalMemory) * reclaimable)
        }
        if let boot = sample.bootTime { record["boot_ts"] = iso.string(from: boot) }
        if let used = sample.swapUsedBytes { record["swap_used_bytes"] = used }
        if let total = sample.swapTotalBytes { record["swap_total_bytes"] = total }
        if let pressure = sample.memoryPressure { record["memory_pressure"] = pressure.rawValue }
        if let cpu = sample.cpuUsageFraction { record["cpu_usage_fraction"] = cpu }
        if let notes = sample.systemObservationNotes { record["system_observation_notes"] = notes }
        do {
            if let volumes = sample.externalVolumes {
                record["external_volumes"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(volumes))
            }
            let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            let line = String(decoding: data, as: UTF8.self) + "\n"
            try retainedLogs.appendLine(line, to: url)
            reportLogIssue(.capacity)
        } catch {
            reportLogIssue(.capacity, error: error)
        }
    }

    private func loadRecentSamples() -> [UsageSample] {
        guard let text = try? retainedLogs.readText(from: sampleLogURL()) else { return [] }
        let iso = ISO8601DateFormatter()
        let cutoff = Date().addingTimeInterval(-GraphRange.sevenDays.duration)
        return text.split(separator: "\n").suffix(80_640).compactMap { line in
            guard let sample = RetainedLogs.capacitySample(from: Data(line.utf8), dateParser: iso,
                                                           physicalMemory: ProcessInfo.processInfo.physicalMemory),
                  sample.timestamp >= cutoff else { return nil }
            return sample
        }
    }

    private func readDiskUsage() -> DiskUsage? {
        guard let values = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
              let total = values[.systemSize] as? NSNumber,
              let available = values[.systemFreeSize] as? NSNumber else { return nil }
        return DiskUsage(total: total.int64Value, available: available.int64Value)
    }

    private func refreshWallpaperPalette() {
        guard pendingWallpaperRefresh == nil,
              let window = desktopPanel, window.isVisible else { return }
        wallpaperSampler.refresh(for: window) { [weak self] tone in
            self?.desktopGraph?.wallpaperTone = tone
        }
    }

    func windowDidMove(_ notification: Notification) {
        pendingWallpaperRefresh?.cancel()
        let refresh = DispatchWorkItem { [weak self] in
            self?.pendingWallpaperRefresh = nil
            self?.refreshWallpaperPalette()
        }
        pendingWallpaperRefresh = refresh
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: refresh)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        windowDidMove(notification)
    }

    private func createDesktopWidget() {
        let size = DesktopGraphSection.size(for: visibleGraphSections)
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(origin: .zero, size: NSSize(width: 1_440, height: 900))
        let origin = NSPoint(x: visibleFrame.maxX - size.width - 24, y: visibleFrame.minY + 42)
        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = allowsOtherWindowsFront ? .normal : .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.setFrameAutosaveName("MacStorageMonitorDesktopWidget")
        var frame = panel.frame
        frame.size = size
        if let screen = panel.screen {
            frame.origin.y = min(frame.origin.y, screen.visibleFrame.maxY - size.height)
        }
        panel.setFrame(frame, display: false)
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.appearance = NSAppearance(named: .vibrantDark)
        let material = NSVisualEffectView(frame: content.bounds)
        material.autoresizingMask = [.width, .height]
        material.alphaValue = 0.92
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 16
        material.layer?.masksToBounds = true
        let graph = DesktopGraphView(frame: material.bounds)
        graph.sections = visibleGraphSections
        graph.autoresizingMask = [.width, .height]
        graph.menuForSeries = { [weak self] choice in self?.graphStyleMenu(for: choice) }
        content.addSubview(material)
        content.addSubview(graph)
        panel.contentView = content
        desktopPanel = panel
        desktopGraph = graph
        panel.delegate = self
        let defaults = UserDefaults.standard
        let shouldShow = defaults.object(forKey: "desktopWidgetVisible") == nil
            ? true
            : defaults.bool(forKey: "desktopWidgetVisible")
        if shouldShow {
            panel.orderFrontRegardless()
            refreshWallpaperPalette()
        }
    }

    private func versionDescription() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "開発版"
        let commit = info?["BuildCommit"] as? String
        return commit.map { "バージョン \(version) (\($0))" } ?? "バージョン \(version)"
    }

    private func statusBarTitle(disk: DiskUsage?, memory: MemoryUsage?, cpuUsage: Double?,
                                externalVolumes: [ExternalVolumeUsage], warning: Bool) -> NSAttributedString {
        let title = NSMutableAttributedString()
        let textColor = warning ? NSColor.systemOrange : NSColor.labelColor
        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: textColor
        ]
        for volume in externalVolumes {
            if title.length > 0 { title.append(NSAttributedString(string: "   ")) }
            appendSymbol("externaldrive", to: title, color: .labelColor)
            var externalAttributes = textAttributes
            externalAttributes[.foregroundColor] = NSColor.labelColor
            let free = volume.freeBytes.map { formatWholeGigabytes($0) } ?? "—"
            title.append(NSAttributedString(string: " \(free)", attributes: externalAttributes))
        }
        if let disk {
            if title.length > 0 { title.append(NSAttributedString(string: "   ")) }
            appendSymbol("internaldrive", to: title, color: textColor)
            title.append(NSAttributedString(string: " \(formatWholeGigabytes(disk.available))", attributes: textAttributes))
        }
        if let memory {
            if title.length > 0 { title.append(NSAttributedString(string: "   ")) }
            appendSymbol("memorychip", to: title, color: .white)
            title.append(NSAttributedString(string: " \(Int(memory.reclaimableFraction * 100))%", attributes: textAttributes))
        }
        if title.length > 0 { title.append(NSAttributedString(string: "   ")) }
        appendSymbol("cpu", to: title, color: .white)
        let cpuText = cpuUsage.map { wholePercent($0) } ?? "—"
        var cpuAttributes = textAttributes
        cpuAttributes[.foregroundColor] = NSColor.labelColor
        title.append(NSAttributedString(string: " \(cpuText)", attributes: cpuAttributes))
        return title
    }

    private func appendSymbol(_ name: String, to title: NSMutableAttributedString, color: NSColor) {
        guard let source = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        let size = NSSize(width: 13, height: 13)
        let image = NSImage(size: size)
        image.lockFocus()
        source.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))?
            .draw(in: NSRect(origin: .zero, size: size))
        let previousOperation = NSGraphicsContext.current?.compositingOperation
        NSGraphicsContext.current?.compositingOperation = .sourceAtop
        color.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        NSGraphicsContext.current?.compositingOperation = previousOperation ?? .sourceOver
        image.unlockFocus()
        image.isTemplate = false
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: -2, width: 13, height: 13)
        title.append(NSAttributedString(attachment: attachment))
    }

    private func wholePercent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    private func readCPUUsage() -> Double? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var load = host_cpu_load_info_data_t()
        let fields = MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(fields)
        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: fields) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == fields else {
            previousCPUTicks = nil
            return nil
        }
        // CPU_STATE_USER, CPU_STATE_SYSTEM, CPU_STATE_IDLE, CPU_STATE_NICE.
        let (user, system, idle, nice) = load.cpu_ticks
        let current = CPUTicks(user: user, system: system, idle: idle, nice: nice)
        defer { previousCPUTicks = current }
        return previousCPUTicks.flatMap { current.usageFraction(since: $0) }
    }

    private func readMemoryUsage() -> MemoryUsage? {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else { return nil }
        // inactive/speculative はmacOSが必要に応じて速やかに再利用するページ。
        let pages = vm.free_count + vm.inactive_count + vm.speculative_count
        var pressureCode: Int32 = 0
        var pressureSize = MemoryLayout<Int32>.size
        let pressureResult = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureCode, &pressureSize, nil, 0)
        let pressure = pressureResult == 0 && pressureSize == MemoryLayout<Int32>.size
            ? MemoryPressureLevel(rawValue: pressureCode)
            : nil
        return MemoryUsage(total: ProcessInfo.processInfo.physicalMemory,
                           reclaimable: UInt64(pages) * UInt64(pageSize), pressure: pressure)
    }

    private func trendLogURL() -> URL {
        sampleLogURL().deletingLastPathComponent().appendingPathComponent("capacity-trend-events.json")
    }

    private func snapshotLogURL() -> URL {
        sampleLogURL().deletingLastPathComponent().appendingPathComponent("storage-snapshots.json")
    }

    private func broadSnapshotLogURL() -> URL {
        sampleLogURL().deletingLastPathComponent().appendingPathComponent("broad-storage-snapshots.json")
    }

    private func hourlySnapshotLogURL() -> URL {
        sampleLogURL().deletingLastPathComponent().appendingPathComponent("storage-hourly-snapshots.json")
    }

    private func enqueueDiagnostics(freeBytes: Int64, urgent: Bool) {
        diagnosticsQueue.async { [weak self] in
            guard let self else { return }
            let elapsed = self.lastDiagnosticScan.map { Date().timeIntervalSince($0) } ?? .infinity
            guard elapsed >= (urgent ? 60 : 300) else { return }
            self.lastDiagnosticScan = Date()
            let snapshot = StorageDiagnostics.collectUsingHelper(
                self.diagnosticsHelper, freeBytes: freeBytes,
                includeMusicCaches: UserDefaults.standard.bool(forKey: Self.includeMusicCachesKey)
            )
            do {
                try self.retainedLogs.append([snapshot], to: self.snapshotLogURL())
                let hourly = try self.retainedLogs.load(StorageSnapshot.self, from: self.hourlySnapshotLogURL())
                if hourly.last.map({ snapshot.timestamp.timeIntervalSince($0.timestamp) >= 3600 }) ?? true {
                    try self.retainedLogs.append([snapshot], to: self.hourlySnapshotLogURL())
                }
                self.reportLogIssue(.regions)
                DispatchQueue.main.async { self.latestStorageSnapshot = snapshot }
            } catch {
                self.reportLogIssue(.regions, error: error)
            }
        }
    }

    private var diagnosticsHelper: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/StorageDiagnosticsRunner")
    }

    private func enqueueBroadDiagnostics(freeBytes: Int64, urgent: Bool) {
        broadDiagnosticsQueue.async { [weak self] in
            guard let self else { return }
            let elapsed = self.lastBroadDiagnosticScan.map { Date().timeIntervalSince($0) } ?? .infinity
            guard elapsed >= (urgent ? 60 : 300) else { return }
            self.lastBroadDiagnosticScan = Date()
            let snapshot = StorageDiagnostics.collectBroad(freeBytes: freeBytes, helper: self.diagnosticsHelper)
            do {
                try self.retainedLogs.append([snapshot], to: self.broadSnapshotLogURL())
                self.reportLogIssue(.broadRegions)
            } catch {
                self.reportLogIssue(.broadRegions, error: error)
            }
        }
    }

    private func formattedDiskDropEpisodes() -> (String, String) {
        var lines = ["容量変動の原因候補を調べるための記録", retainedLogs.status.summary,
                     "保持期間: 容量30日・詳細7日・毎時90日・増減イベント90日。合計1 GB上限。",
                     "期限は起動時と毎時、容量は書込み時に確認。古い監視記録だけを削減します。\n"]
        var sharedText = "共有用容量診断: 記録を取得できませんでした。"
        do {
            // Hold the lock only while reading a consistent set of logs.
            let (events, snapshots, hourly, broadResult) = try {
                RetainedLogs.lock.lock()
                defer { RetainedLogs.lock.unlock() }
                return (
                    try retainedLogs.load(DiskTrendEvent.self, from: trendLogURL()),
                    try retainedLogs.load(StorageSnapshot.self, from: snapshotLogURL()),
                    try retainedLogs.load(StorageSnapshot.self, from: hourlySnapshotLogURL()),
                    Result { try retainedLogs.load(StorageSnapshot.self, from: broadSnapshotLogURL()) }
                )
            }()
            lines.append(StorageComparison.report(detailed: snapshots, hourly: hourly, events: events))
            let broad = try broadResult.get()
            lines.append("\n追加の大容量ユーザー領域（割当容量のみ・領域間合計なし）")
            lines.append(StorageComparison.report(detailed: broad, hourly: [], events: [], allocatedOnly: true))
            sharedText = StorageComparison.sharedSummary(detailed: snapshots, hourly: hourly, broad: broad, events: events)
        } catch {
            lines.append("ログ読取り失敗: \(error.localizedDescription)。")
        }
        return (lines.joined(separator: "\n"), sharedText)
    }

    private func format(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    private func formatWholeGigabytes(_ bytes: Int64) -> String {
        let gibibytes = Double(bytes) / 1_073_741_824
        return "\(Int(gibibytes.rounded())) GiB"
    }
}

@main
private struct MacStorageMonitorApp {
    static func main() {
        let logRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacStorageMonitor")
        do { try RetainedLogs(root: logRoot).validateRoot() }
        catch { return }
        let fd = open(logRoot.appendingPathComponent(".instance.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return }
        defer { close(fd) }
        let app = NSApplication.shared
        let monitor = StorageMonitor()
        app.delegate = monitor
        app.run()
    }
}
