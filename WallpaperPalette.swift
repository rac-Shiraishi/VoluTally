import AppKit
import ImageIO

struct WallpaperTone: Equatable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    init(red: CGFloat, green: CGFloat, blue: CGFloat) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init?(color: NSColor) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        self.init(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent)
    }

    func adjusted(_ color: NSColor) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return color }
        let wallpaper = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        var wallpaperHue: CGFloat = 0
        var wallpaperSaturation: CGFloat = 0
        wallpaper.getHue(&wallpaperHue, saturation: &wallpaperSaturation, brightness: nil, alpha: nil)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        rgb.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        // The default palette is tuned for warm walls. Rotate all series together,
        // preserving their hue distances, and keep them bright over the dark HUD.
        let rotation = 0.25 * sin(2 * .pi * wallpaperHue)
        let shifted = (hue + rotation * min(1, wallpaperSaturation * 2) + 1)
            .truncatingRemainder(dividingBy: 1)
        let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        // Light and dark regions of a monochromatic wallpaper can share a hue.
        // Use their brightness to choose between clearer and softer tints.
        let lightness = min(1, max(0, (luminance - 0.16) / 0.64))
        let tintSaturation = min(1, saturation * (1.17 - 0.6 * lightness))
        return NSColor(calibratedHue: shifted, saturation: tintSaturation,
                       brightness: max(brightness, 0.88 + 0.12 * lightness), alpha: alpha)
    }
}

final class WallpaperPaletteSampler {
    private struct Source: Equatable {
        let url: URL
        let modificationDate: Date?
        let creationDate: Date?
        let size: UInt64
        let inode: UInt64

        init?(url: URL?) {
            guard let input = url, input.isFileURL else { return nil }
            let url = input.resolvingSymlinksInPath()
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attributes[.size] as? NSNumber,
                  (1...128 * 1024 * 1024).contains(bytes.uint64Value)
            else { return nil }
            self.url = url
            self.modificationDate = attributes[.modificationDate] as? Date
            self.creationDate = attributes[.creationDate] as? Date
            self.size = bytes.uint64Value
            self.inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }
    }

    private struct Placement: Equatable {
        let url: URL?
        let screen: CGRect
        let footprint: CGRect
        let backingScale: CGFloat
        let scaling: NSImageScaling
        let clips: Bool
        let fill: WallpaperTone?
    }

    struct Thumbnail {
        let width: Int
        let height: Int
        let original: CGSize
        let pixels: [UInt8]

        init(width: Int, height: Int, original: CGSize, pixels: [UInt8]) {
            self.width = width
            self.height = height
            self.original = original
            self.pixels = pixels
        }

        init?(url: URL) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let pixelWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                  let pixelHeight = properties[kCGImagePropertyPixelHeight] as? NSNumber,
                  (1...32768).contains(pixelWidth.intValue), (1...32768).contains(pixelHeight.intValue),
                  pixelWidth.intValue * pixelHeight.intValue <= 64_000_000,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 64
                  ] as CFDictionary)
            else { return nil }
            let width = image.width
            let height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let drew = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drew else { return nil }
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let w = pixelWidth.doubleValue
            let h = pixelHeight.doubleValue
            self.init(width: width, height: height,
                      original: orientation >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h),
                      pixels: bytes)
        }

        func tone(in footprint: CGRect, on screen: CGRect, scaling: NSImageScaling,
                  clips: Bool, backingScale: CGFloat, fill: WallpaperTone?) -> WallpaperTone? {
            guard !footprint.isEmpty else { return nil }
            let imageFrame: CGRect
            if scaling == .scaleAxesIndependently {
                imageFrame = screen
            } else {
                let xScale = screen.width / original.width
                let yScale = screen.height / original.height
                let fit = min(xScale, yScale)
                let scale: CGFloat
                switch scaling {
                case .scaleNone: scale = 1 / backingScale
                case .scaleProportionallyDown: scale = min(1 / backingScale, fit)
                default: scale = clips ? max(xScale, yScale) : fit
                }
                let size = CGSize(width: original.width * scale, height: original.height * scale)
                imageFrame = CGRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                                    width: size.width, height: size.height)
            }

            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var count: CGFloat = 0
            let grid = 8
            for row in 0..<grid {
                for column in 0..<grid {
                    let point = CGPoint(x: footprint.minX + (CGFloat(column) + 0.5) / CGFloat(grid) * footprint.width,
                                        y: footprint.minY + (CGFloat(row) + 0.5) / CGFloat(grid) * footprint.height)
                    if imageFrame.contains(point) {
                        let x = Int((point.x - imageFrame.minX) / imageFrame.width * CGFloat(width))
                        let y = Int((imageFrame.maxY - point.y) / imageFrame.height * CGFloat(height))
                        let offset = (min(height - 1, y) * width + min(width - 1, x)) * 4
                        // CGContext pixels are premultiplied. Composite any transparent
                        // portion with the desktop fill before including it.
                        let alpha = CGFloat(pixels[offset + 3]) / 255
                        red += CGFloat(pixels[offset]) / 255 + (1 - alpha) * (fill?.red ?? 0)
                        green += CGFloat(pixels[offset + 1]) / 255 + (1 - alpha) * (fill?.green ?? 0)
                        blue += CGFloat(pixels[offset + 2]) / 255 + (1 - alpha) * (fill?.blue ?? 0)
                    } else if let fill {
                        red += fill.red
                        green += fill.green
                        blue += fill.blue
                    } else {
                        continue
                    }
                    count += 1
                }
            }

            guard count > 0 else { return nil }
            return WallpaperTone(red: min(1, red / count), green: min(1, green / count), blue: min(1, blue / count))
        }
    }

    private let queue = DispatchQueue(label: "jp.ra.mac-storage-monitor.wallpaper", qos: .utility)
    // Only utility-queue code reads and writes these caches.
    private var cachedSource: Source?
    private var thumbnail: Thumbnail?
    private var cachedPlacement: Placement?
    private var cachedTone: WallpaperTone?
    // These fields are used only on the main thread.
    private var revision: UInt64 = 0
    private var displayedTone: WallpaperTone?

    func refresh(for window: NSWindow, onChange: @escaping (WallpaperTone?) -> Void) {
        guard let screen = window.screen else { return }
        let workspace = NSWorkspace.shared
        let options = workspace.desktopImageOptions(for: screen)
        let scalingValue = (options?[.imageScaling] as? NSNumber)?.uintValue
        let scaling = scalingValue.flatMap(NSImageScaling.init(rawValue:)) ?? .scaleProportionallyUpOrDown
        let placement = Placement(url: workspace.desktopImageURL(for: screen),
                                  screen: screen.frame, footprint: window.frame.intersection(screen.frame),
                                  backingScale: screen.backingScaleFactor, scaling: scaling,
                                  clips: (options?[.allowClipping] as? NSNumber)?.boolValue ?? false,
                                  fill: (options?[.fillColor] as? NSColor).flatMap { WallpaperTone(color: $0) })
        revision &+= 1
        let request = revision
        queue.async { [weak self] in
            guard let self else { return }
            let source = Source(url: placement.url)
            let wallpaperChanged = source != self.cachedSource
            if wallpaperChanged {
                self.cachedSource = source
                self.thumbnail = source.flatMap { Thumbnail(url: $0.url) }
            }
            if wallpaperChanged || placement != self.cachedPlacement {
                self.cachedPlacement = placement
                self.cachedTone = self.thumbnail?.tone(in: placement.footprint, on: placement.screen,
                                                      scaling: placement.scaling, clips: placement.clips,
                                                      backingScale: placement.backingScale, fill: placement.fill)
                    ?? (placement.url == nil ? placement.fill : nil)
            }
            let tone = self.cachedTone
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == request, tone != self.displayedTone else { return }
                self.displayedTone = tone
                onChange(tone)
            }
        }
    }
}
