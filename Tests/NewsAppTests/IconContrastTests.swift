import CoreGraphics
import XCTest
@testable import NewsApp

final class IconContrastTests: XCTestCase {
    /// 64x64 image: transparent background, a centered square of `fill` (gray) at full alpha.
    private func logo(gray: CGFloat, coverage: CGFloat = 0.4, opaque: Bool = false) -> CGImage {
        let n = 64
        let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if opaque {
            ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.2, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: n, height: n))
            ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1))
            ctx.fill(CGRect(x: 16, y: 16, width: 32, height: 32))
        } else {
            ctx.setFillColor(CGColor(gray: gray, alpha: 1))
            let side = CGFloat(n) * coverage.squareRoot()
            let o = (CGFloat(n) - side) / 2
            ctx.fill(CGRect(x: o, y: o, width: side, height: side))
        }
        return ctx.makeImage()!
    }

    private let darkSurface = IconContrast.surfaceLuminance(mode: .dark, isDark: true)
    private let lightSurface = IconContrast.surfaceLuminance(mode: .light, isDark: false)

    func testBlackOnTransparentStats() throws {
        let s = try XCTUnwrap(IconAnalyzer.analyze(logo(gray: 0)))
        XCTAssertGreaterThan(s.transparentFraction, 0.5)
        XCTAssertLessThan(s.meanLuminance, 0.01)
    }

    func testWhiteOnTransparentStats() throws {
        let s = try XCTUnwrap(IconAnalyzer.analyze(logo(gray: 1)))
        XCTAssertGreaterThan(s.transparentFraction, 0.5)
        XCTAssertGreaterThan(s.meanLuminance, 0.95)
    }

    func testOpaqueColorfulHasNoTransparency() throws {
        let s = try XCTUnwrap(IconAnalyzer.analyze(logo(gray: 0, opaque: true)))
        XCTAssertLessThan(s.transparentFraction, 0.01)
    }

    func testBlackLogoGetsLightPlateOnDarkThemes() throws {
        let s = try XCTUnwrap(IconAnalyzer.analyze(logo(gray: 0)))
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: darkSurface), .light)
        for mode in [AppearanceMode.midnight, .ocean, .forest, .terminal] {
            let surface = IconContrast.surfaceLuminance(mode: mode, isDark: true)
            XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: surface), .light, "\(mode)")
        }
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: lightSurface), .none)
    }

    func testWhiteLogoGetsDarkPlateOnLightThemes() throws {
        let s = try XCTUnwrap(IconAnalyzer.analyze(logo(gray: 1)))
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: lightSurface), .dark)
        for mode in [AppearanceMode.sepia, .linen, .rose, .lavender] {
            let surface = IconContrast.surfaceLuminance(mode: mode, isDark: false)
            XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: surface), .dark, "\(mode)")
        }
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: darkSurface), .none)
    }

    func testOpaqueIconNeverPlated() throws {
        let s = try XCTUnwrap(IconAnalyzer.analyze(logo(gray: 0, opaque: true)))
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: darkSurface), .none)
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: lightSurface), .none)
    }

    func testMidGrayLogoReadsOnBothThemes() throws {
        let s = try XCTUnwrap(IconAnalyzer.analyze(logo(gray: 0.5)))
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: darkSurface), .none)
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: lightSurface), .none)
    }

    func testFullyTransparentImageIsLeftAlone() throws {
        let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let s = try XCTUnwrap(IconAnalyzer.analyze(ctx.makeImage()!))
        XCTAssertTrue(s.isEmpty)
        XCTAssertEqual(IconContrast.backplate(for: s, surfaceLuminance: darkSurface), .none)
    }

    // MARK: Avatar fallback

    private func rect(canvasW: Int, canvasH: Int, box: CGRect, alpha: CGFloat = 1) -> CGImage {
        let ctx = CGContext(data: nil, width: canvasW, height: canvasH, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.8, alpha: alpha))
        ctx.fill(box)
        return ctx.makeImage()!
    }

    func testWideWordmarkUsesAvatar() {
        XCTAssertTrue(IconAnalyzer.shouldUseAvatar(rect(canvasW: 256, canvasH: 64, box: CGRect(x: 0, y: 20, width: 256, height: 24))))
    }

    func testWideWordmarkInSquareCanvasUsesAvatar() {
        // Padding must not hide the wide content box.
        XCTAssertTrue(IconAnalyzer.shouldUseAvatar(rect(canvasW: 64, canvasH: 64, box: CGRect(x: 2, y: 28, width: 60, height: 8))))
    }

    func testTallMarkUsesAvatar() {
        XCTAssertTrue(IconAnalyzer.shouldUseAvatar(rect(canvasW: 64, canvasH: 64, box: CGRect(x: 28, y: 2, width: 8, height: 60))))
    }

    func testSquareKeepsImage() {
        XCTAssertFalse(IconAnalyzer.shouldUseAvatar(rect(canvasW: 64, canvasH: 64, box: CGRect(x: 8, y: 8, width: 48, height: 48))))
        XCTAssertFalse(IconAnalyzer.shouldUseAvatar(logo(gray: 0)))
        XCTAssertFalse(IconAnalyzer.shouldUseAvatar(logo(gray: 0, opaque: true)))
    }

    func testNearSquareKeepsImage() {
        XCTAssertFalse(IconAnalyzer.shouldUseAvatar(rect(canvasW: 64, canvasH: 64, box: CGRect(x: 4, y: 12, width: 56, height: 40))))
    }

    func testTinyContentUsesAvatar() {
        XCTAssertTrue(IconAnalyzer.shouldUseAvatar(rect(canvasW: 64, canvasH: 64, box: CGRect(x: 30, y: 30, width: 6, height: 6))))
    }

    func testFaintContentUsesAvatar() {
        XCTAssertTrue(IconAnalyzer.shouldUseAvatar(rect(canvasW: 64, canvasH: 64, box: CGRect(x: 8, y: 8, width: 48, height: 48), alpha: 0.2)))
    }
}
