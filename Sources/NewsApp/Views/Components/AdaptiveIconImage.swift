import SwiftUI
#if canImport(AppKit)
import AppKit
typealias PlatformIconImage = NSImage
#elseif canImport(UIKit)
import UIKit
typealias PlatformIconImage = UIImage
#endif

private extension Image {
    init(platformImage: PlatformIconImage) {
        #if canImport(AppKit)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

private struct SidebarIconScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// Multiplier for icon slots, set by the sidebar from the text-size
    /// setting so icons keep pace with enlarged labels. Other screens leave it at 1.
    var sidebarIconScale: CGFloat {
        get { self[SidebarIconScaleKey.self] }
        set { self[SidebarIconScaleKey.self] = newValue }
    }
}

/// A decoded favicon plus the stats the backplate decision needs.
final class LoadedIcon: @unchecked Sendable {
    let image: PlatformIconImage
    let stats: IconStats?
    /// True when the artwork is unreadable in a square slot (wordmark, tiny,
    /// faint); callers draw the letter avatar instead. Decided once at load.
    let prefersAvatar: Bool
    init(image: PlatformIconImage, stats: IconStats?, prefersAvatar: Bool = false) {
        self.image = image; self.stats = stats; self.prefersAvatar = prefersAvatar
    }
}

/// Loads favicons once, analyzes them off the main thread, and caches both
/// together (memory; the HTTP bytes ride URLSession's disk-backed URLCache).
@MainActor
final class IconImageStore {
    static let shared = IconImageStore()

    private let cache: NSCache<NSURL, LoadedIcon> = {
        let c = NSCache<NSURL, LoadedIcon>()
        c.countLimit = 600
        return c
    }()
    private var inflight: [URL: Task<LoadedIcon?, Never>] = [:]
    private var failed: Set<URL> = []

    func cached(_ url: URL) -> LoadedIcon? { cache.object(forKey: url as NSURL) }

    func load(_ url: URL) async -> LoadedIcon? {
        if let hit = cached(url) { return hit }
        if failed.contains(url) { return nil }
        if let task = inflight[url] { return await task.value }
        let task = Task.detached(priority: .utility) { () -> LoadedIcon? in
            let data: Data?
            if url.isFileURL {
                data = try? Data(contentsOf: url)
            } else {
                data = try? await URLSession.shared.data(from: url).0
            }
            guard let data, let image = PlatformIconImage(data: data) else { return nil }
            #if canImport(AppKit)
            guard image.isValid else { return nil }
            #endif
            // Stats come from the original so the backplate decision doesn't
            // shift when padding is trimmed; the drawn image is the trimmed one.
            let stats = IconAnalyzer.analyze(image)
            #if canImport(AppKit)
            let avatar = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                .map(IconAnalyzer.shouldUseAvatar) ?? false
            return LoadedIcon(image: IconAnalyzer.trimmedToContent(image), stats: stats, prefersAvatar: avatar)
            #else
            let avatar = image.cgImage.map(IconAnalyzer.shouldUseAvatar) ?? false
            return LoadedIcon(image: image, stats: stats, prefersAvatar: avatar)
            #endif
        }
        inflight[url] = task
        let result = await task.value
        inflight[url] = nil
        if let result { cache.setObject(result, forKey: url as NSURL) } else { failed.insert(url) }
        return result
    }
}

/// The one place favicons are drawn. Renders the icon exactly as before unless
/// the analysis says it would be unreadable on the current theme surface
/// (dark artwork on a dark theme, light on light); then it sits the icon on a
/// soft tile.
struct AdaptiveIconImage<Placeholder: View>: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sidebarIconScale) private var iconScale

    let url: URL
    var size: CGFloat = 28
    /// Corner radius of the clip/tile; nil clips to a circle.
    var cornerRadius: CGFloat? = 4.5
    /// Fill the frame (cropping) when stock; plated icons always fit with an inset.
    var fills = false
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var loaded: LoadedIcon?

    /// Visible icon edge as a share of its slot.
    static var glyphRatio: CGFloat { 0.72 }

    var body: some View {
        // The slot keeps the row's 28pt icon column (so text lines up), but the
        // favicon itself is drawn at SF-Symbol visual weight inside it.
        content
            .frame(width: size * iconScale * Self.glyphRatio, height: size * iconScale * Self.glyphRatio)
            .frame(width: size * iconScale, height: size * iconScale)
            .task(id: url) {
                if let hit = IconImageStore.shared.cached(url) { loaded = hit; return }
                loaded = nil
                loaded = await IconImageStore.shared.load(url)
            }
    }

    @ViewBuilder
    private var content: some View {
        if let icon = loaded ?? IconImageStore.shared.cached(url), !icon.prefersAvatar {
            let plate = backplate(for: icon)
            if plate == .none {
                stock(icon)
            } else {
                ZStack {
                    tileShape.fill(plate == .light ? Color(white: 0.94).opacity(0.9)
                                                   : Color(white: 0.10).opacity(0.88))
                    Image(platformImage: icon.image)
                        .resizable()
                        .scaledToFit()
                        .padding(size * iconScale * Self.glyphRatio * 0.07)
                }
                .clipShape(tileShape)
            }
        } else {
            placeholder()
        }
    }

    private func stock(_ icon: LoadedIcon) -> some View {
        let image = Image(platformImage: icon.image).resizable()
        // Only near-square artwork fills (and crops to) the slot; wide or tall
        // marks fit inside it so a wordmark isn't sliced to its middle.
        let ratio = icon.image.size.height > 0 ? icon.image.size.width / icon.image.size.height : 1
        let nearSquare = ratio > 0.8 && ratio < 1.25
        return Group {
            if fills && nearSquare { image.scaledToFill() } else { image.scaledToFit() }
        }
        .clipShape(tileShape)
    }

    private var tileShape: AnyShape {
        if let r = cornerRadius { return AnyShape(RoundedRectangle(cornerRadius: r)) }
        return AnyShape(Circle())
    }

    private func backplate(for icon: LoadedIcon) -> IconBackplate {
        guard let stats = icon.stats else { return .none }
        let isDark: Bool = {
            if let scheme = settings.colorScheme { return scheme == .dark }
            return colorScheme == .dark
        }()
        let surface = IconContrast.surfaceLuminance(mode: settings.appearanceMode, isDark: isDark)
        return IconContrast.backplate(for: stats, surfaceLuminance: surface)
    }
}
