import SwiftUI
import WebKit
import AppKit

struct WebView: NSViewRepresentable {
    let url: URL?
    let blockAds: Bool
    let userAgent: String?
    var onScroll: ((CGFloat) -> Void)?

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let webView = makeWebView()
        context.coordinator.webView = webView
        webView.navigationDelegate = context.coordinator
        context.coordinator.currentMode = (blockAds, userAgent)
        context.coordinator.onScroll = onScroll
        context.coordinator.observeScroll(in: webView)
        context.coordinator.observeReaderScroll()
        container.addSubview(webView)
        webView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let signature = (blockAds, userAgent)
        context.coordinator.onScroll = onScroll
        if context.coordinator.currentMode != signature {
            context.coordinator.currentMode = signature
            replaceWebView(in: nsView, coordinator: context.coordinator)
        }

        guard let webView = context.coordinator.webView else { return }
        if let url = url {
            let rewritten = Self.rewriteForPreview(url)
            // Compare against the URL we last *requested*, never webView.url:
            // that reflects the final URL after server redirects (feedproxy,
            // http→https — routine in RSS), so a redirected article compared
            // permanently unequal and reloaded to the top on every store
            // publish — including refresh ticks mid-scroll — and yanked the
            // user back after any in-page navigation.
            if context.coordinator.requestedURL != rewritten {
                context.coordinator.requestedURL = rewritten
                webView.load(URLRequest(url: rewritten))
            }
        }
    }

    /// Rewrites URLs that don't render well in `WKWebView` without JavaScript /
    /// authentication. Currently:
    ///   - Modern `www.reddit.com` and `reddit.com` show a perpetual logo spinner
    ///     because the SPA never bootstraps; redirect to `old.reddit.com` which
    ///     serves static HTML that renders cleanly in the preview pane.
    static func rewriteForPreview(_ url: URL) -> URL {
        guard let host = url.host?.lowercased() else { return url }
        let isReddit = (host == "www.reddit.com" || host == "reddit.com")
        guard isReddit else { return url }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.host = "old.reddit.com"
        return components.url ?? url
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // JavaScript stays on: most major sites (NYT, WaPo, Bloomberg) render a
        // "please enable JS" stub without it. Privacy comes from the
        // non-persistent data store (no cookies/storage survive the pane) and
        // the content-blocker rules, not from disabling scripts.
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = userAgent
        webView.allowsBackForwardNavigationGestures = true
        if blockAds, let ruleList = ContentBlockerStore.shared.ruleList {
            webView.configuration.userContentController.add(ruleList)
        }
        return webView
    }

    @MainActor
    private func replaceWebView(in container: NSView, coordinator: Coordinator) {
        if let oldWebView = coordinator.webView {
            oldWebView.stopLoading()
            oldWebView.navigationDelegate = nil
            oldWebView.removeFromSuperview()
        }
        coordinator.expandedClipHeight = .greatestFiniteMagnitude
        let newWebView = makeWebView()
        coordinator.webView = newWebView
        newWebView.navigationDelegate = coordinator
        coordinator.observeScroll(in: newWebView)
        container.addSubview(newWebView)
        newWebView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            newWebView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            newWebView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            newWebView.topAnchor.constraint(equalTo: container.topAnchor),
            newWebView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        if let url = url {
            let rewritten = Self.rewriteForPreview(url)
            coordinator.requestedURL = rewritten
            newWebView.load(URLRequest(url: rewritten))
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.teardown()
    }
}

@MainActor
final class Coordinator: NSObject, WKNavigationDelegate {
    var currentMode: (Bool, String?) = (false, nil)
    weak var webView: WKWebView?
    /// The URL updateNSView last asked the web view to load. Reload
    /// decisions compare against this — not `webView.url`, which changes
    /// with server redirects and the user's own in-page navigation.
    var requestedURL: URL?
    var onScroll: ((CGFloat) -> Void)?
    /// Smallest clip height observed — the viewport with the header expanded.
    var expandedClipHeight: CGFloat = .greatestFiniteMagnitude
    private nonisolated(unsafe) var scrollObserver: NSObjectProtocol?

    // Note: scrollObserver is automatically removed when NotificationCenter deallocates it

    /// Called when SwiftUI removes the pane: stop the page and drop the
    /// observers now rather than whenever the coordinator happens to deinit.
    func teardown() {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        if let readerScrollObserver {
            NotificationCenter.default.removeObserver(readerScrollObserver)
            self.readerScrollObserver = nil
        }
        if let webView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.loadHTMLString("", baseURL: nil)
        }
    }

    func observeScroll(in webView: WKWebView, attempt: Int = 0) {
        if let scrollObserver = scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        guard let scrollView = findScrollView(in: webView) else {
            // Bounded: a web view that never grows a scroll view (or was
            // replaced) must not keep rescheduling forever.
            guard attempt < 20 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak webView] in
                guard let self, let webView, self.webView === webView else { return }
                self.observeScroll(in: webView, attempt: attempt + 1)
            }
            return
        }
        let contentView = scrollView.contentView
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: contentView,
            queue: .main
        ) { [weak self, weak contentView] _ in
            MainActor.assumeIsolated {
                guard let self, let contentView else { return }
                // Short pages rubber-band: the bounce reports a transient
                // positive offset that would compact the reader header only
                // for it to snap straight back. Report "top" unless the page
                // meaningfully overflows the viewport. Measure against the
                // smallest clip height seen (the expanded-header viewport):
                // compacting grows the clip, and a gate based on the live
                // height can flip below its own threshold and loop.
                self.expandedClipHeight = min(self.expandedClipHeight, contentView.bounds.height)
                let documentHeight = contentView.documentView?.frame.height ?? 0
                let scrollable = documentHeight - self.expandedClipHeight
                self.onScroll?(scrollable > 120 ? max(0, contentView.bounds.origin.y) : 0)
            }
        }
        contentView.postsBoundsChangedNotifications = true
    }

    private nonisolated(unsafe) var readerScrollObserver: NSObjectProtocol?

    func observeReaderScroll() {
        if let readerScrollObserver {
            NotificationCenter.default.removeObserver(readerScrollObserver)
        }

        readerScrollObserver = NotificationCenter.default.addObserver(
            forName: .scrollReader, object: nil, queue: .main
        ) { [weak self] note in
            let direction = (note.userInfo?["direction"] as? Int) ?? 1
            // Space pages by 90% of the visible height; arrows step 80pt;
            // home/end go to the top or bottom.
            let delta = ReaderScrollUnit(userInfo: note.userInfo).javaScriptDistance(direction: direction)
            Task { @MainActor in
                guard let self, let webView = self.webView else { return }
                _ = try? await webView.evaluateJavaScript("window.scrollBy({top: \(delta), behavior: 'smooth'})")
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        preferences.allowsContentJavaScript = true
        decisionHandler(.allow, preferences)
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view.enclosingScrollView {
            return scrollView
        }
        for subview in view.subviews {
            if let scrollView = subview as? NSScrollView {
                return scrollView
            }
            if let found = findScrollView(in: subview) {
                return found
            }
        }
        return nil
    }

    deinit {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
        }
        if let readerScrollObserver {
            NotificationCenter.default.removeObserver(readerScrollObserver)
        }
    }
}
