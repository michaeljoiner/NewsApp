import AppKit
import SwiftUI
import WebKit

// MARK: - Theme bridge (macOS)

extension ReaderDocumentTheme {
    /// The active Look and typography settings as reader CSS tokens.
    @MainActor
    static func current(settings: SettingsStore, colorScheme: ColorScheme, horizontalPadding: Double, maxWidth: Double) -> ReaderDocumentTheme {
        let isDark = colorScheme == .dark
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        func css(_ color: NSColor) -> String {
            var resolved = color
            appearance?.performAsCurrentDrawingAppearance {
                resolved = NSColor(cgColor: color.cgColor) ?? color
            }
            return cssColor(resolved)
        }
        func css(_ color: Color) -> String { css(NSColor(color)) }

        let paper: String
        if let wash = settings.themeWash {
            paper = css(wash)
        } else {
            paper = css(NSColor.windowBackgroundColor)
        }
        let headline = settings.themeHeadline.map(css) ?? css(NSColor.labelColor)
        let accent = settings.themeAccent.map(css) ?? css(NSColor.controlAccentColor)
        let size = settings.scaled(settings.readerFontSize)
        let lineHeight = (1.2 * size + settings.readerLineSpacing) / size
        let family = settings.readerFontFamily
        return ReaderDocumentTheme(
            paper: paper,
            ink: headline,
            headline: headline,
            secondary: settings.themeHeadline.map { css($0.opacity(0.7)) } ?? css(NSColor.secondaryLabelColor),
            accent: accent,
            link: isDark ? "color-mix(in srgb, \(accent) 70%, white)" : accent,
            hairline: isDark ? "rgba(255,255,255,0.14)" : "rgba(0,0,0,0.14)",
            codeBackground: isDark ? "rgba(255,255,255,0.08)" : "rgba(0,0,0,0.05)",
            stripe: isDark ? "rgba(255,255,255,0.045)" : "rgba(0,0,0,0.03)",
            isDark: isDark,
            fontFamily: family.cssFontFamily,
            fontFaces: family == .terminal ? ReaderDocumentTheme.bergoomFontFaces : "",
            bodyFontSize: size,
            lineHeight: max(1.3, min(2.2, lineHeight)),
            horizontalPadding: horizontalPadding,
            maxWidth: maxWidth
        )
    }

    private static func cssColor(_ color: NSColor) -> String {
        guard let c = color.usingColorSpace(.sRGB) else { return "#000" }
        let r = Int((c.redComponent * 255).rounded()), g = Int((c.greenComponent * 255).rounded()), b = Int((c.blueComponent * 255).rounded())
        if c.alphaComponent >= 0.999 { return String(format: "#%02x%02x%02x", r, g, b) }
        return "rgba(\(r),\(g),\(b),\(String(format: "%.3f", c.alphaComponent)))"
    }
}

// MARK: - Representable (macOS)

/// The reader document in a WKWebView: sanitized story markup styled by the
/// active Look. Same document builder as the iOS reader; this host handles
/// macOS specifics — link clicks open in the browser, clicks on the hero
/// open the image lightbox, and scroll offset feeds the compact header.
struct ReaderDocumentWebView: NSViewRepresentable {
    let articleID: UUID
    let header: ReaderDocumentHeader
    let body: ReaderDocumentBody
    let theme: ReaderDocumentTheme
    var onScroll: ((CGFloat) -> Void)?
    /// Try Again / Open Original from the reader's terminal status.
    var onRetry: (() -> Void)?
    var onOpenOriginal: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.setURLSchemeHandler(OfflineImageSchemeHandler(), forURLScheme: OfflineImageStore.scheme)
        // Our own markup; page scripts never run. `evaluateJavaScript`
        // (body swaps, restyles) is unaffected.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        if let rules = ContentBlockerStore.shared.ruleList {
            configuration.userContentController.add(rules)
        }
        let webView = ReaderDocumentWKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        // Longstanding private WebKit key for a transparent web view;
        // guarded so a future rename degrades to an opaque background
        // instead of an NSUndefinedKeyException crash.
        if webView.responds(to: Selector(("_setDrawsBackground:")))
            || webView.responds(to: Selector(("setDrawsBackground:"))) {
            webView.setValue(false, forKey: "drawsBackground")
        }
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        context.coordinator.webView = webView
        context.coordinator.onScroll = onScroll
        context.coordinator.onRetry = onRetry
        context.coordinator.onOpenOriginal = onOpenOriginal
        context.coordinator.observeScroll(in: webView)
        context.coordinator.observeKeyboard()
        context.coordinator.render(articleID: articleID, header: header, body: body, theme: theme)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onScroll = onScroll
        context.coordinator.onRetry = onRetry
        context.coordinator.onOpenOriginal = onOpenOriginal
        context.coordinator.render(articleID: articleID, header: header, body: body, theme: theme)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stopObserving()
        coordinator.stopObservingKeyboard()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        weak var webView: WKWebView?
        var onScroll: ((CGFloat) -> Void)?
        var onRetry: (() -> Void)?
        var onOpenOriginal: (() -> Void)?

        private var loadedArticleID: UUID?
        private var loadedHeader: ReaderDocumentHeader?
        private var loadedTheme: ReaderDocumentTheme?
        private var appliedBody: ReaderDocumentBody?
        private var pendingBody: ReaderDocumentBody?
        private var pageReady = false
        /// The navigation for the current page load; finishes from any other
        /// navigation (a superseded load) are ignored.
        private var currentNavigation: WKNavigation?
        private var scrollObserver: NSObjectProtocol?
        private var minimumClipHeight: CGFloat = .greatestFiniteMagnitude

        /// `body.html` arrives with offline image sources already rewritten
        /// off-main by `ReaderTextView`; this runs on every SwiftUI update,
        /// so it stays comparisons only.
        func render(articleID: UUID, header: ReaderDocumentHeader, body: ReaderDocumentBody, theme: ReaderDocumentTheme) {
            guard let webView else { return }
            if loadedArticleID == articleID, loadedHeader == header, loadedTheme == theme,
               body == (pendingBody ?? appliedBody) {
                return
            }
            let needsLoad = loadedArticleID != articleID || loadedTheme?.fontFaces != theme.fontFaces
            if needsLoad {
                loadedArticleID = articleID
                loadedHeader = header
                loadedTheme = theme
                appliedBody = body
                pendingBody = nil
                pageReady = false
                minimumClipHeight = .greatestFiniteMagnitude
                currentNavigation = webView.loadHTMLString(
                    OfflineImageStore.rewritingImageSources(inDocument: ReaderDocument.page(header: header, body: body, theme: theme)),
                    baseURL: Bundle.module.bundleURL
                )
                onScroll?(0)
                return
            }
            if loadedHeader != header {
                loadedHeader = header
                if pageReady { webView.evaluateJavaScript(ReaderDocument.updateHeaderScript(header: header)) }
            }
            if loadedTheme != theme {
                loadedTheme = theme
                if pageReady { webView.evaluateJavaScript(ReaderDocument.restyleScript(theme: theme)) }
            }
            if appliedBody != body {
                if pageReady {
                    appliedBody = body
                    webView.evaluateJavaScript(ReaderDocument.updateScript(body: body))
                } else {
                    pendingBody = body
                }
            }
        }

        // MARK: Scroll reporting (compact header)

        func observeScroll(in webView: WKWebView) {
            stopObserving()
            guard let scrollView = Self.findScrollView(in: webView) else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak webView] in
                    guard let self, let webView else { return }
                    self.observeScroll(in: webView)
                }
                return
            }
            let contentView = scrollView.contentView
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: contentView, queue: .main
            ) { [weak self, weak contentView] _ in
                MainActor.assumeIsolated {
                    guard let self, let contentView else { return }
                    // Short pages rubber-band: report "top" unless the page
                    // meaningfully overflows the smallest viewport seen.
                    let clipHeight = contentView.bounds.height
                    self.minimumClipHeight = min(self.minimumClipHeight, clipHeight)
                    let documentHeight = contentView.documentView?.frame.height ?? 0
                    let overflow = documentHeight - self.minimumClipHeight
                    let offset = contentView.bounds.origin.y
                    self.onScroll?(overflow > 120 ? max(0, offset) : 0)
                }
            }
        }

        func stopObserving() {
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
            }
            scrollObserver = nil
        }

        // MARK: Keyboard (focus handoff and scroll requests)

        private var keyboardObservers: [NSObjectProtocol] = []

        /// Takes first responder when keyboard focus moves into the reader
        /// pane, so WebKit's own arrow, space, page and home/end scrolling
        /// applies; and scrolls for `.scrollReader` (j/k, the expanded
        /// reader, and keys that arrive while something else has focus).
        func observeKeyboard() {
            stopObservingKeyboard()
            let center = NotificationCenter.default
            keyboardObservers.append(center.addObserver(
                forName: .focusReaderPane, object: nil, queue: .main
            ) { [weak self] note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let webView = self?.webView else { return }
                    ReaderKeyboardFocus.takeFocus(webView, requestedFor: window)
                }
            })
            keyboardObservers.append(center.addObserver(
                forName: .scrollReader, object: nil, queue: .main
            ) { [weak self] note in
                let direction = (note.userInfo?["direction"] as? Int) ?? 1
                let unit = ReaderScrollUnit(userInfo: note.userInfo)
                MainActor.assumeIsolated {
                    guard let webView = self?.webView, webView.window != nil,
                          !webView.isHiddenOrHasHiddenAncestor else { return }
                    // Page scripts are off, but evaluateJavaScript still runs.
                    let distance = unit.javaScriptDistance(direction: direction)
                    webView.evaluateJavaScript("window.scrollBy({top: \(distance), behavior: 'smooth'})")
                }
            })
        }

        func stopObservingKeyboard() {
            keyboardObservers.forEach { NotificationCenter.default.removeObserver($0) }
            keyboardObservers.removeAll()
        }

        private static func findScrollView(in view: NSView) -> NSScrollView? {
            if let scrollView = view.enclosingScrollView { return scrollView }
            for subview in view.subviews {
                if let scrollView = subview as? NSScrollView { return scrollView }
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        // MARK: WKNavigationDelegate

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let url = navigationAction.request.url, url.scheme == "newsapp-reader" {
            switch url.host {
            case "retry": onRetry?()
            case "open-original": onOpenOriginal?()
            default: break
            }
            return .cancel
        }
        if let target = navigationAction.request.url, target.fragment?.hasPrefix("reader-anchor-") == true {
            var destination = URLComponents(url: target, resolvingAgainstBaseURL: true)
            var current = webView.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: true) }
            destination?.fragment = nil
            current?.fragment = nil
            if destination?.url == current?.url { return .allow }
        }
            switch navigationAction.navigationType {
            case .linkActivated:
                if let url = navigationAction.request.url { open(url) }
                return .cancel
            case .other:
                let url = navigationAction.request.url
                if url == nil || url?.isFileURL == true || url?.absoluteString == "about:blank" {
                    return .allow
                }
                if let url { open(url) }
                return .cancel
            default:
                return .cancel
            }
        }

        private func open(_ url: URL) {
            if url == loadedHeader?.heroURL || ["jpg", "jpeg", "png", "gif", "webp", "avif"].contains(url.pathExtension.lowercased()) {
                NotificationCenter.default.post(name: .previewReaderImage, object: url)
                return
            }
            NSWorkspace.shared.open(url)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation == currentNavigation else { return }
            pageReady = true
            if let pendingBody {
                self.pendingBody = nil
                appliedBody = pendingBody
                webView.evaluateJavaScript(ReaderDocument.updateScript(body: pendingBody))
            }
            if let loadedTheme {
                webView.evaluateJavaScript(ReaderDocument.restyleScript(theme: loadedTheme))
            }
            if let loadedHeader {
                webView.evaluateJavaScript(ReaderDocument.updateHeaderScript(header: loadedHeader))
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let loadedHeader, let loadedTheme else { return }
            pageReady = false
            currentNavigation = webView.loadHTMLString(
                OfflineImageStore.rewritingImageSources(inDocument: ReaderDocument.page(header: loadedHeader, body: appliedBody ?? .empty, theme: loadedTheme)),
                baseURL: Bundle.module.bundleURL
            )
        }

        // MARK: WKUIDelegate

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url { open(url) }
            return nil
        }
    }
}

/// The reader document's web view. A marker type, so keyboard routing can tell
/// the story (no inputs; scroll keys belong to it, app shortcuts still apply)
/// from Preview mode's arbitrary web pages.
final class ReaderDocumentWKWebView: WKWebView, ReaderKeyboardScrollTarget {}
