import SwiftUI
import AppKit

/// Behind-window blur that makes the whole window read as liquid glass.
/// Sits at the root of the window; panes above it draw a translucent
/// window-background wash whose opacity the user controls in Settings.
struct LiquidGlassWindowBackground: NSViewRepresentable {
    @EnvironmentObject private var settings: SettingsStore

    func makeNSView(context: Context) -> GlassEffectHostView {
        let view = GlassEffectHostView()
        view.effectView.blendingMode = .behindWindow
        view.effectView.state = .active
        return view
    }

    func updateNSView(_ nsView: GlassEffectHostView, context: Context) {
        nsView.glassEnabled = settings.liquidGlassEnabled
        nsView.wash = settings.themeWash.map { NSColor($0) }
        nsView.applyWindowAppearance()
    }

    final class GlassEffectHostView: NSView {
        let effectView = NSVisualEffectView()
        var glassEnabled = true
        var wash: NSColor?

        /// `.underWindowBackground` renders nearly opaque in light appearance,
        /// so the light-based themes (Light, Sepia, Rosé, Lavender) showed no
        /// desktop at any Glass Opacity. Light appearance instead uses
        /// `.hudWindow`, whose light rendition is genuinely translucent; dark
        /// keeps the original material.
        private var resolvedMaterial: NSVisualEffectView.Material {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return isDark ? .underWindowBackground : .hudWindow
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            effectView.material = resolvedMaterial
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            effectView.autoresizingMask = [.width, .height]
            addSubview(effectView)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func layout() {
            super.layout()
            effectView.frame = bounds
        }

        /// Window state we last applied, so render passes that change nothing
        /// don't touch the window at all. Compared against our own record
        /// rather than reading back from NSWindow, which can normalize colors
        /// into a different-but-equal-looking representation.
        private var appliedWindowState: (isOpaque: Bool, background: NSColor)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // New window (or re-parenting): whatever we applied before doesn't
            // describe this window.
            appliedWindowState = nil
            applyWindowAppearance()
        }

        func applyWindowAppearance() {
            // Idempotent: updateNSView calls this on every SwiftUI render pass
            // of the split view, and re-setting NSWindow.backgroundColor or
            // isOpaque — even to their current values — makes the window
            // server re-composite the transparent titlebar, which shows up as
            // a visible flash of the toolbar contents (title, search field).
            let material = resolvedMaterial
            if effectView.material != material { effectView.material = material }
            if effectView.isHidden != !glassEnabled { effectView.isHidden = !glassEnabled }
            guard let window else { return }
            let desired = (isOpaque: !glassEnabled,
                           background: glassEnabled ? NSColor.clear : (wash ?? .windowBackgroundColor))
            if appliedWindowState?.isOpaque != desired.isOpaque
                || appliedWindowState?.background != desired.background {
                window.isOpaque = desired.isOpaque
                window.backgroundColor = desired.background
                appliedWindowState = desired
            }
        }
    }
}

/// Translucent pane wash over the behind-window blur. With glass disabled the
/// pane keeps the standard opaque window background, so the app looks exactly
/// as before.
private struct LiquidGlassPaneModifier: ViewModifier {
    @EnvironmentObject private var settings: SettingsStore
    /// Extra opacity stacked on the user setting, for panes that need a bit
    /// more separation (e.g. the reader).
    var boost: Double = 0

    func body(content: Content) -> some View {
        if settings.liquidGlassEnabled {
            content
                .scrollContentBackground(.hidden)
                .background(
                    washColor
                        .opacity(min(settings.liquidGlassOpacity + boost, 1))
                )
        } else if let wash = settings.themeWash {
            content
                .scrollContentBackground(.hidden)
                .background(wash)
        } else {
            content
        }
    }

    private var washColor: Color {
        settings.themeWash ?? Color(nsColor: .windowBackgroundColor)
    }
}

extension View {
    /// Apply the user-controlled liquid glass treatment to a pane.
    func liquidGlassPane(boost: Double = 0) -> some View {
        modifier(LiquidGlassPaneModifier(boost: boost))
    }
}
