import Foundation
import CoreGraphics
import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Pixel statistics for one favicon, computed once when the image loads.
/// Everything the render-time decision needs, so views never touch pixels.
struct IconStats: Codable, Equatable, Sendable {
    static let binCount = 16
    /// Gamma used to spread dark tones across histogram bins.
    static let binGamma = 2.2

    /// Fraction of pixels that are (nearly) transparent. Full-bleed square
    /// icons are ~0; logo-on-transparent artwork is typically 0.3+.
    var transparentFraction: Double
    /// Alpha-weighted mean WCAG relative luminance of the visible pixels.
    var meanLuminance: Double
    /// Alpha-weighted histogram of visible-pixel relative luminance
    /// (normalised to sum 1; bins are even in L^(1/2.2)).
    var histogram: [Double]

    /// Relative luminance at the center of a histogram bin.
    static func binLuminance(_ index: Int) -> Double {
        pow((Double(index) + 0.5) / Double(binCount), binGamma)
    }

    /// Alpha-weighted luminance at the given quantile (0...1) of visible pixels.
    func luminance(atQuantile q: Double) -> Double {
        var running = 0.0
        for (i, w) in histogram.enumerated() {
            running += w
            if running >= q { return Self.binLuminance(i) }
        }
        return Self.binLuminance(Self.binCount - 1)
    }

    /// True when there is nothing visible to judge (fully transparent image).
    var isEmpty: Bool { histogram.allSatisfy { $0 == 0 } }
}

enum IconAnalyzer {
    /// Side of the downsampled raster the statistics are taken from.
    static let sampleSize = 32
    /// Pixels with alpha below this count as transparent background.
    static let transparentAlpha = 0.10

    /// Analyze an image. Pure and thread-safe; call off the main thread.
    static func analyze(_ image: CGImage) -> IconStats? {
        let n = sampleSize
        var bytes = [UInt8](repeating: 0, count: n * n * 4)
        let drew = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8,
                bytesPerRow: n * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drew else { return nil }

        var transparent = 0
        var weightSum = 0.0
        var lumSum = 0.0
        var bins = [Double](repeating: 0, count: IconStats.binCount)
        for p in 0..<(n * n) {
            let a = Double(bytes[p * 4 + 3]) / 255
            if a < transparentAlpha { transparent += 1; continue }
            // Un-premultiply, then linearize sRGB.
            let r = linear(min(1, Double(bytes[p * 4]) / 255 / a))
            let g = linear(min(1, Double(bytes[p * 4 + 1]) / 255 / a))
            let b = linear(min(1, Double(bytes[p * 4 + 2]) / 255 / a))
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            weightSum += a
            lumSum += lum * a
            let bin = min(IconStats.binCount - 1,
                          Int(pow(lum, 1 / IconStats.binGamma) * Double(IconStats.binCount)))
            bins[bin] += a
        }
        if weightSum > 0 { bins = bins.map { $0 / weightSum } }
        return IconStats(
            transparentFraction: Double(transparent) / Double(n * n),
            meanLuminance: weightSum > 0 ? lumSum / weightSum : 0,
            histogram: bins
        )
    }

    /// Aspect ratio beyond which (either way) trimmed artwork is a wordmark
    /// that can't be read in a square slot.
    static let maxContentAspect = 2.2
    /// Content covering less than this share of the canvas is too small to see.
    static let minContentArea = 0.02
    /// Visible pixels averaging less alpha than this are too faint to read.
    static let minMeanAlpha = 0.35

    /// True when an icon would render as an unreadable sliver in a square
    /// slot (long wordmark, microscopic or ghost-faint artwork), so the letter
    /// avatar should be drawn instead. Judged on the opaque content box, so
    /// padding does not hide a wide mark. Pure and thread-safe.
    static func shouldUseAvatar(_ image: CGImage) -> Bool {
        guard image.width > 0, image.height > 0 else { return false }
        let longSide = 128.0
        let k = longSide / Double(max(image.width, image.height))
        let w = max(1, Int((Double(image.width) * k).rounded()))
        let h = max(1, Int((Double(image.height) * k).rounded()))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drew = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return false }
        var minX = w, minY = h, maxX = -1, maxY = -1
        var alphaSum = 0.0, visible = 0
        let cutoff = UInt8(transparentAlpha * 255)
        for y in 0..<h {
            for x in 0..<w {
                let a = bytes[(y * w + x) * 4 + 3]
                guard a > cutoff else { continue }
                visible += 1
                alphaSum += Double(a) / 255
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard visible > 0 else { return false }
        let bw = Double(maxX - minX + 1), bh = Double(maxY - minY + 1)
        let aspect = bw / bh
        if aspect > maxContentAspect || aspect < 1 / maxContentAspect { return true }
        if bw * bh / Double(w * h) < minContentArea { return true }
        if alphaSum / Double(visible) < minMeanAlpha { return true }
        return false
    }

#if canImport(AppKit)
    /// Crop transparent padding off an icon so wide wordmarks and logos with
    /// big margins fill their square slot instead of rendering as thin strips.
    /// Returns the original when there is nothing meaningful to trim (full-bleed
    /// artwork, opaque images) or the image can't be read as a bitmap. Keeps a
    /// small margin and never crops to less than a few source pixels.
    static func trimmedToContent(_ image: NSImage) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width >= 8, cg.height >= 8 else { return image }
        let longSide = 128.0
        let k = longSide / Double(max(cg.width, cg.height))
        let w = max(1, Int((Double(cg.width) * k).rounded()))
        let h = max(1, Int((Double(cg.height) * k).rounded()))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drew = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return image }
        var minX = w, minY = h, maxX = -1, maxY = -1
        let cutoff = UInt8(transparentAlpha * 255)
        for y in 0..<h {
            for x in 0..<w where bytes[(y * w + x) * 4 + 3] > cutoff {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return image }
        // Rows are top-down in the buffer, as CGImage.cropping expects.
        let contentW = Double(maxX - minX + 1) / Double(w)
        let contentH = Double(maxY - minY + 1) / Double(h)
        guard contentW < 0.9 || contentH < 0.9 else { return image }
        let margin = 0.03
        let x0 = max(0, Double(minX) / Double(w) - margin)
        let x1 = min(1, Double(maxX + 1) / Double(w) + margin)
        let y0 = max(0, Double(minY) / Double(h) - margin)
        let y1 = min(1, Double(maxY + 1) / Double(h) + margin)
        let rect = CGRect(x: (x0 * Double(cg.width)).rounded(.down),
                          y: (y0 * Double(cg.height)).rounded(.down),
                          width: ((x1 - x0) * Double(cg.width)).rounded(.up),
                          height: ((y1 - y0) * Double(cg.height)).rounded(.up))
            .intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard rect.width >= 4, rect.height >= 4, let cropped = cg.cropping(to: rect) else { return image }
        return NSImage(cgImage: cropped, size: NSSize(width: rect.width, height: rect.height))
    }

    /// Rasterize any NSImage (bitmap, PDF, SVG) into a small CGImage and analyze it.
    static func analyze(_ image: NSImage) -> IconStats? {
        let n = 64
        guard let ctx = CGContext(
            data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gc
        image.draw(in: NSRect(x: 0, y: 0, width: n, height: n),
                   from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return analyze(cg)
    }
#elseif canImport(UIKit)
    /// Rasterize a UIImage into a small CGImage and analyze it.
    static func analyze(_ image: UIImage) -> IconStats? {
        let n = 64
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: n, height: n), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: n, height: n))
        }
        guard let cg = rendered.cgImage else { return nil }
        return analyze(cg)
    }
#endif

    private static func linear(_ c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
}

/// What to draw behind a favicon so it stays legible.
enum IconBackplate: Equatable, Sendable {
    case none
    /// Soft near-white tile, for dark artwork on a dark surface.
    case light
    /// Soft near-black tile, for light artwork on a light surface.
    case dark
}

enum IconContrast {
    /// Minimum WCAG contrast ratio between icon content and the surface
    /// before the stock rendering is considered legible.
    static let minimumContrast = 2.0
    /// Share of visible pixels that must be below `minimumContrast` before a
    /// backplate is used; mostly-legible icons with a few dark details stay stock.
    static let lowContrastShare = 0.8
    /// Icons with less transparency than this are full-bleed tiles that bring
    /// their own background, so they are never plated.
    static let minimumTransparency = 0.12

    static func contrastRatio(_ a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Decide the backplate for an icon on a surface of the given relative luminance.
    static func backplate(for stats: IconStats, surfaceLuminance: Double) -> IconBackplate {
        guard !stats.isEmpty, stats.transparentFraction >= minimumTransparency else { return .none }
        var low = 0.0
        for (i, w) in stats.histogram.enumerated()
        where contrastRatio(IconStats.binLuminance(i), surfaceLuminance) < minimumContrast {
            low += w
        }
        guard low >= lowContrastShare else { return .none }
        return surfaceLuminance < 0.18 ? .light : .dark
    }

    /// WCAG relative luminance of a color.
    static func luminance(of color: Color) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if canImport(AppKit)
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return 0 }
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return 0 }
        #endif
        func lin(_ v: CGFloat) -> Double {
            let v = Double(v)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// Approximate luminance of the pane surface icons sit on for a theme.
    /// Wash modes use their wash color; system/light/dark use the typical
    /// window background for the effective scheme.
    static func surfaceLuminance(mode: AppearanceMode, isDark: Bool) -> Double {
        if let wash = mode.washColor { return luminance(of: wash) }
        return isDark ? 0.015 : 0.87
    }
}
