import AppKit
import ImageIO
import XCTest
@testable import MacStorageMonitor

final class WallpaperPaletteTests: XCTestCase {
    private let red = WallpaperTone(red: 1, green: 0, blue: 0)
    private let blue = WallpaperTone(red: 0, green: 0, blue: 1)

    func testSamplingUsesWindowAreaAndAppKitTopOriginConversion() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: path) }
        let data = Data([255, 0, 0, 255, 0, 0, 255, 255])
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try XCTUnwrap(CGImage(width: 1, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
                                          bytesPerRow: 4, space: space,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: false,
                                          intent: .defaultIntent))
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        let thumbnail = try XCTUnwrap(WallpaperPaletteSampler.Thumbnail(url: path))
        let screen = CGRect(x: -100, y: 40, width: 100, height: 200)
        let upper = CGRect(x: -90, y: 170, width: 45, height: 45)
        let lower = CGRect(x: -90, y: 55, width: 45, height: 45)
        XCTAssertEqual(thumbnail.tone(in: upper, on: screen, scaling: .scaleAxesIndependently,
                                      clips: false, backingScale: 1, fill: nil), red)
        XCTAssertEqual(thumbnail.tone(in: lower, on: screen, scaling: .scaleAxesIndependently,
                                      clips: false, backingScale: 1, fill: nil), blue)
    }

    func testFitUsesFillAndCoverUsesTheClippedCenterOfImage() {
        let thumbnail = WallpaperPaletteSampler.Thumbnail(width: 1, height: 2, original: CGSize(width: 100, height: 200),
                                                         pixels: [255, 0, 0, 255, 0, 0, 255, 255])
        let screen = CGRect(x: 0, y: 0, width: 200, height: 100)
        let upperLeft = CGRect(x: 20, y: 75, width: 25, height: 25)
        let fill = WallpaperTone(red: 0, green: 1, blue: 0)
        XCTAssertEqual(thumbnail.tone(in: upperLeft, on: screen, scaling: .scaleProportionallyUpOrDown,
                                      clips: false, backingScale: 1, fill: fill), fill)
        XCTAssertEqual(thumbnail.tone(in: upperLeft, on: screen, scaling: .scaleProportionallyUpOrDown,
                                      clips: true, backingScale: 1, fill: fill), red)
    }

    func testDarkAndLightAreasOfTheSameHueProduceDifferentAutoTints() {
        let dark = WallpaperTone(red: 0.2, green: 0.15, blue: 0.1)
        let light = WallpaperTone(red: 0.8, green: 0.6, blue: 0.4)
        let line = NSColor(srgbRed: 1, green: 0.9, blue: 0.55, alpha: 1)
        let darkTint = dark.adjusted(line)
        let lightTint = light.adjusted(line)
        XCTAssertEqual(darkTint.hueComponent, lightTint.hueComponent, accuracy: 0.0001)
        XCTAssertGreaterThan(darkTint.saturationComponent - lightTint.saturationComponent, 0.15)
    }

    func testPaletteKeepsSeriesHueSpacingWhenWallpaperChanges() {
        let left = NSColor(srgbRed: 0.2, green: 0.9, blue: 0.4, alpha: 1)
        let right = NSColor(srgbRed: 0.6, green: 0.3, blue: 0.9, alpha: 1)
        func separation(_ left: NSColor, _ right: NSColor) -> CGFloat {
            let a = left.hueComponent
            let b = right.hueComponent
            let difference = abs(a - b)
            return min(difference, 1 - difference)
        }
        XCTAssertNotEqual(red.adjusted(left).hueComponent, blue.adjusted(left).hueComponent)
        XCTAssertEqual(separation(red.adjusted(left), red.adjusted(right)),
                       separation(blue.adjusted(left), blue.adjusted(right)), accuracy: 0.0001)
    }
}
