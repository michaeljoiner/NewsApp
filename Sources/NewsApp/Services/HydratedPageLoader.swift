import Foundation
import WebKit

/// A parsed article from the Readability engine.
struct ReadabilityArticle: Sendable {
    let title: String
    let byline: String
    let contentHTML: String
    let textContent: String
    let excerpt: String

    /// Paragraph-preserving plain text for the native reader (see
    /// `HTMLText`).
    var paragraphText: String {
        HTMLText.paragraphText(fromHTML: contentHTML)
    }
}

struct HydratedExtractionResult: Sendable {
    enum Status: Sendable, Equatable {
        case completed
        case timedOut
        case cancelled
    }

    let article: ReadabilityArticle?
    let status: Status
}

/// The reading pipeline's answer to "Safari Reader always gets the full
/// story": Safari Reader is Apple's tuned fork of Readability.js running
/// against the live, script-hydrated DOM inside WebKit. This engine does
/// the same with the open Mozilla Readability (Apache-2.0, bundled as
/// Readability.js). The output stays native: themed, offline, synced,
/// searchable.
///
/// Two modes:
/// - `extractArticle(html:baseURL:)` parses HTML already fetched
///   statically. The string goes through `DOMParser` inside a parked
///   parser page, so nothing navigates, no page script runs, and no
///   subresource is requested (the Firefox reader-worker model). Typically
///   50–200 ms, and it never waits on the hydrated slot.
/// - `extractArticle(url:)` does the full hydrated load for
///   JavaScript-rendered and bot-walled pages. Images, fonts, media, and
///   known ad/tracker hosts are blocked (Readability reads attributes,
///   never pixels), and the parse fires once the DOM holds article-sized
///   text instead of waiting for every subresource's `didFinish`.
///
/// Hydrated loads run one at a time. An interactive request preempts a
/// running background (prefetch/discovery) job so the story the user
/// tapped never waits behind the offline queue.
@MainActor
final class HydratedPageLoader: NSObject {
    static let shared = HydratedPageLoader()

    enum LoadPriority: Sendable, Equatable {
        case interactive
        case background
    }

    private var busy = false
    /// Background offline/feed-discovery work may enqueue dozens of pages.
    /// Count foreground waiters so the story the user tapped gets the next
    /// WebKit turn instead of sitting behind that entire queue.
    private var interactiveWaiters = 0
    /// Priority and cancel hook of the job holding the hydrated slot, so an
    /// interactive arrival can preempt background work mid-load.
    private var activePriority: LoadPriority?
    private var preemptActiveJob: (() -> Void)?

    private static let readabilitySource: String? = {
        guard let url = Bundle.module.url(forResource: "Readability", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return source
    }()

    // MARK: - Static pass

    /// Parse statically fetched HTML through Readability without loading it
    /// as a page.
    func extractArticle(
        html: String,
        baseURL: URL,
        timeout: TimeInterval = 6,
        priority: LoadPriority = .interactive
    ) async -> ReadabilityArticle? {
        let result = await extractArticleDetailed(html: html, baseURL: baseURL, timeout: timeout, priority: priority)
        return result.article
    }

    func extractArticleDetailed(
        html: String,
        baseURL: URL,
        timeout: TimeInterval = 6,
        priority: LoadPriority = .interactive
    ) async -> HydratedExtractionResult {
        guard Self.readabilitySource != nil else {
            AppLogger.shared.error("Readability source missing from bundle")
            return HydratedExtractionResult(article: nil, status: .completed)
        }
        guard let webView = await readyParserWebView() else {
            return HydratedExtractionResult(article: nil, status: .timedOut)
        }
        if Task.isCancelled { return HydratedExtractionResult(article: nil, status: .cancelled) }

        let gate = JobGate<HydratedExtractionResult>()
        let worker = Task { @MainActor in
            let article = await self.parseDetached(html: html, baseURL: baseURL, in: webView)
            await gate.finish(HydratedExtractionResult(article: article, status: .completed))
        }
        let watchdog = Task { @MainActor [weak self, weak webView] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            worker.cancel()
            // A parse that overran its budget means a wedged JS context;
            // start the next one on a fresh process.
            if let webView, self?.parserWebView === webView {
                self?.discardParser()
            }
            await gate.finish(HydratedExtractionResult(article: nil, status: .timedOut))
        }
        let result = await withTaskCancellationHandler(operation: {
            await gate.wait()
        }, onCancel: {
            worker.cancel()
            Task { await gate.finish(HydratedExtractionResult(article: nil, status: .cancelled)) }
        })
        watchdog.cancel()
        return result
    }

    /// A parked blank page used only as a JavaScript context for `DOMParser`
    /// + Readability. Separate from the hydrated view so static parses never
    /// queue behind a live page load.
    private var parserWebView: WKWebView?
    private var parserNavigator: LoadNavigator?
    private var parserReady = false
    private var parserPreparing: Task<Void, Never>?

    private func readyParserWebView() async -> WKWebView? {
        if parserReady, let parserWebView { return parserWebView }
        if let parserPreparing {
            await parserPreparing.value
            return parserReady ? parserWebView : nil
        }
        let preparing = Task { @MainActor in
            // The first WebContent spawn can take several seconds while the
            // app is still launching. A slow start is not a failure: the view
            // stays and keeps loading, and the next call picks it up. Only a
            // crashed process starts over.
            if self.parserWebView == nil {
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = .nonPersistent()
                configuration.mediaTypesRequiringUserActionForPlayback = .all
                let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                let navigator = LoadNavigator()
                webView.navigationDelegate = navigator
                navigator.expect(webView.loadHTMLString("<!doctype html><html><head></head><body></body></html>", baseURL: nil))
                self.parserWebView = webView
                self.parserNavigator = navigator
            }
            guard let webView = self.parserWebView, let navigator = self.parserNavigator else { return }
            let deadline = Date().addingTimeInterval(6)
            while !navigator.finished, !navigator.terminated, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            if navigator.terminated || (navigator.finished && !navigator.succeeded) {
                AppLogger.shared.error("Readability parser page failed error=\(navigator.lastError ?? "none")")
                self.discardParser()
                return
            }
            guard navigator.succeeded, let source = Self.readabilitySource else {
                AppLogger.shared.log("Readability parser page still starting")
                return
            }
            do {
                _ = try await webView.evaluateJavaScript(source + "\n;true;", in: nil, contentWorld: .defaultClient)
            } catch {
                AppLogger.shared.error("Readability install failed: \(error.localizedDescription)")
                self.discardParser()
                return
            }
            self.parserReady = true
        }
        parserPreparing = preparing
        await preparing.value
        parserPreparing = nil
        return parserReady ? parserWebView : nil
    }

    private func discardParser() {
        parserWebView?.navigationDelegate = nil
        parserWebView?.stopLoading()
        parserWebView = nil
        parserNavigator = nil
        parserReady = false
    }

    // MARK: - Hydrated pass

    /// Full hydrated load: fetch the live page with the real web engine,
    /// let its scripts run, then parse what actually rendered.
    func extractArticle(
        url: URL,
        timeout: TimeInterval = 14,
        priority: LoadPriority = .interactive
    ) async -> ReadabilityArticle? {
        let result = await extractArticleDetailed(url: url, timeout: timeout, priority: priority)
        return result.article
    }

    func extractArticleDetailed(
        url: URL,
        timeout: TimeInterval = 14,
        priority: LoadPriority = .interactive
    ) async -> HydratedExtractionResult {
        await withWebView(timeout: timeout, priority: priority) { webView, navigator in
            navigator.expect(webView.load(URLRequest(url: url, timeoutInterval: timeout)))
            return .init(
                article: await self.awaitAndParse(webView: webView, navigator: navigator, timeout: timeout, settle: 1.2),
                status: .completed
            )
        }
    }

    /// Snapshot the live, script-hydrated DOM for feedless listing discovery.
    /// Called only after the fast static HTML path finds no usable source.
    func hydratedHTML(url: URL, timeout: TimeInterval = 12) async -> String? {
        let result = await withWebView(timeout: timeout, priority: .background) { webView, navigator in
            navigator.expect(webView.load(URLRequest(url: url, timeoutInterval: timeout)))
            await self.awaitReadable(webView: webView, navigator: navigator, until: Date().addingTimeInterval(max(2, timeout - 2)))
            await self.settleDOM(webView: webView, maxWait: 1.2)
            if Task.isCancelled { return .init(article: nil, status: .cancelled) }
            let html = try? await webView.evaluateJavaScript("document.documentElement.outerHTML") as? String
            return .init(
                article: html.map { ReadabilityArticle(title: "", byline: "", contentHTML: $0, textContent: "", excerpt: "") },
                status: .completed
            )
        }
        return result.article?.contentHTML
    }

    /// One long-lived offscreen web view, created on first use and reused
    /// for every hydrated load. A fresh WKWebView per pass spawned a new
    /// WebContent process (~150–400 ms on device), and `.nonPersistent()`
    /// denied the pass any HTTP cache. Loads serialize through `busy`, so
    /// one view is exactly enough. Cancellation keeps it; only a watchdog
    /// timeout or a crashed content process throws it away.
    private var reusableWebView: WKWebView?
    private var reusableNavigator: LoadNavigator?

    /// Blocks everything Readability never looks at. Compiled once.
    private static let resourceBlockRules = """
    [{"trigger":{"url-filter":".*","resource-type":["image","font","media","popup"]},"action":{"type":"block"}}]
    """
    private var resourceBlockList: WKContentRuleList?
    private var resourceBlockCompiled = false

    private func prepareRuleLists() async {
        if !resourceBlockCompiled {
            resourceBlockCompiled = true
            resourceBlockList = try? await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "NewsAppHydrationResources",
                encodedContentRuleList: Self.resourceBlockRules
            )
        }
        await ContentBlockerStore.shared.load()
    }

    private func sharedWebView() -> (WKWebView, LoadNavigator) {
        if let webView = reusableWebView, let navigator = reusableNavigator {
            navigator.reset()
            return (webView, navigator)
        }
        let configuration = WKWebViewConfiguration()
        // The app-scoped store: the hydrated pass gets WebKit's HTTP cache,
        // so a story reopened (or escalated twice) doesn't re-download every
        // subresource from scratch.
        configuration.websiteDataStore = .default()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // Offscreen views are "inactive": WebKit throttles their timers and
        // rAF, which stalls lazy hydration. Run them at full speed.
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        if let resourceBlockList {
            configuration.userContentController.add(resourceBlockList)
        }
        if let adRules = ContentBlockerStore.shared.ruleList {
            configuration.userContentController.add(adRules)
        }
        if let source = Self.readabilitySource {
            // Installed once as a user script, Readability.js (~90 KB) is
            // compiled per process with bytecode caching and re-injected by
            // WebKit on each navigation.
            let userScript = WKUserScript(
                source: source,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: .defaultClient
            )
            configuration.userContentController.addUserScript(userScript)
        }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1080, height: 1920), configuration: configuration)
        webView.customUserAgent = BrowserUserAgent.desktop
        let navigator = LoadNavigator()
        webView.navigationDelegate = navigator
        reusableWebView = webView
        reusableNavigator = navigator
        return (webView, navigator)
    }

    private func withWebView(
        timeout: TimeInterval,
        priority: LoadPriority,
        _ body: @escaping @MainActor (WKWebView, LoadNavigator) async -> HydratedExtractionResult
    ) async -> HydratedExtractionResult {
        guard Self.readabilitySource != nil else {
            AppLogger.shared.error("Readability source missing from bundle")
            return HydratedExtractionResult(article: nil, status: .completed)
        }
        await prepareRuleLists()
        guard await acquire(priority, timeout: timeout) else {
            return HydratedExtractionResult(article: nil, status: Task.isCancelled ? .cancelled : .timedOut)
        }
        defer {
            busy = false
            activePriority = nil
            preemptActiveJob = nil
        }

        let (webView, navigator) = sharedWebView()
        let gate = JobGate<HydratedExtractionResult>()
        let worker = Task { @MainActor in
            let result = await body(webView, navigator)
            if Task.isCancelled {
                await gate.finish(HydratedExtractionResult(article: nil, status: .cancelled))
            } else {
                await gate.finish(result)
            }
        }
        activePriority = priority
        preemptActiveJob = {
            worker.cancel()
            Task { await gate.finish(HydratedExtractionResult(article: nil, status: .cancelled)) }
        }
        let watchdog = Task { @MainActor [weak self, weak webView] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            worker.cancel()
            if let webView {
                self?.discard(webView: webView)
            }
            await gate.finish(HydratedExtractionResult(article: nil, status: .timedOut))
        }
        let result = await withTaskCancellationHandler(operation: {
            await gate.wait()
        }, onCancel: {
            // Keep the warm view: cancellation (a swipe, a back-out) is the
            // common case, and discarding here cost the next story a fresh
            // WebContent spawn.
            worker.cancel()
            Task { await gate.finish(HydratedExtractionResult(article: nil, status: .cancelled)) }
        })
        watchdog.cancel()
        if navigator.terminated {
            discard(webView: webView)
        } else if reusableWebView === webView {
            webView.stopLoading()
            // Drop the page between uses so the parked view isn't holding a
            // full article's DOM and JS heap alive. Its late completion must
            // not read as the next job's success.
            navigator.ignore(webView.loadHTMLString("", baseURL: nil))
        }
        return result
    }

    private func acquire(_ priority: LoadPriority, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        if priority == .interactive { interactiveWaiters += 1 }
        defer {
            if priority == .interactive { interactiveWaiters -= 1 }
        }
        while busy || (priority == .background && interactiveWaiters > 0) {
            if priority == .interactive, busy, activePriority == .background, let preempt = preemptActiveJob {
                preemptActiveJob = nil
                AppLogger.shared.log("Readability preempting background load for interactive open")
                preempt()
            }
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(40))
            if Task.isCancelled { return false }
        }
        guard !Task.isCancelled else { return false }
        busy = true
        return true
    }

    /// Wait until the page holds something worth parsing. `didFinish` waits
    /// for every subresource, which on ad-heavy news sites lands long after
    /// the article DOM is ready (and used to share its deadline with the
    /// watchdog, so those pages never parsed at all). Never bail on a
    /// "failed" navigation: pages cancel their first navigation from script
    /// (-999) and start another, and consent-wall or partially failed loads
    /// still carry a parsable DOM. The parse result is the arbiter.
    private func awaitReadable(webView: WKWebView, navigator: LoadNavigator, until parseBy: Date) async {
        let started = Date()
        var lastProbe = Date.distantPast
        while Date() < parseBy {
            if Task.isCancelled || navigator.terminated { return }
            if navigator.succeeded { return }
            if navigator.finished, !webView.isLoading, Date() >= navigator.quietSince.addingTimeInterval(0.8) {
                return
            }
            if Date().timeIntervalSince(started) > 1.0, Date().timeIntervalSince(lastProbe) > 0.3 {
                lastProbe = Date()
                let raw = try? await webView.evaluateJavaScript(
                    "[document.readyState, document.body ? document.body.innerText.length : 0]") as? [Any]
                if Task.isCancelled { return }
                let state = raw?.first as? String ?? "loading"
                let length = (raw?.last as? NSNumber)?.intValue ?? 0
                if state != "loading", length >= 1500 { return }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func awaitAndParse(
        webView: WKWebView, navigator: LoadNavigator, timeout: TimeInterval, settle: TimeInterval
    ) async -> ReadabilityArticle? {
        // Reserve time for settle + parse inside the watchdog budget.
        let parseBy = Date().addingTimeInterval(max(2, timeout - 2.5))
        await awaitReadable(webView: webView, navigator: navigator, until: parseBy)
        if Task.isCancelled || navigator.terminated { return nil }
        // Let late-running scripts (client-side routers, lazy content)
        // finish painting the article body, probing for DOM stability
        // instead of sleeping the full window.
        await settleDOM(webView: webView, maxWait: settle)
        if Task.isCancelled { return nil }
        if let error = navigator.lastError {
            AppLogger.shared.log("Readability navigation note: \(error)")
        }
        let article = await parseLive(in: webView)
        if article == nil {
            let probe = try? await webView.evaluateJavaScript(
                "[document.readyState, document.body ? document.body.innerText.length : -1, typeof Readability]") as? [Any]
            AppLogger.shared.log("Readability hydrated empty state=\(probe?.map { "\($0)" }.joined(separator: ",") ?? "nil") succeeded=\(navigator.succeeded)")
        }
        return article
    }

    private func settleDOM(webView: WKWebView, maxWait: TimeInterval) async {
        let deadline = Date().addingTimeInterval(maxWait)
        var lastLength = -1
        while Date() < deadline {
            if Task.isCancelled { return }
            let raw = try? await webView.evaluateJavaScript(
                "document.body ? document.body.innerText.length : 0")
            if Task.isCancelled { return }
            let length = (raw as? NSNumber)?.intValue ?? 0
            if length > 0, length == lastLength { return }
            lastLength = length
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    private func discard(webView: WKWebView) {
        guard reusableWebView === webView else { return }
        reusableWebView = nil
        reusableNavigator = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    private actor JobGate<Value: Sendable> {
        private var continuation: CheckedContinuation<Value, Never>?
        private var resolved = false
        private var result: Box?

        private struct Box {
            let value: Value
        }

        func wait() async -> Value {
            if resolved { return result!.value }
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        func finish(_ result: Value) {
            guard !resolved else { return }
            resolved = true
            self.result = Box(value: result)
            continuation?.resume(returning: result)
            continuation = nil
        }
    }

    /// Readability's post-parse scrub, shared by both passes. Expects
    /// `article` (Readability's result) in scope and returns the dictionary
    /// `readArticle` decodes.
    private static let cleanupScript = """
        const doc = new DOMParser().parseFromString(article.content, "text/html");
        const root = doc.body;
        const squish = t => t.replace(/\\s+/g, " ").trim();

        // ---- Structural strip: interactive and AV scaffolding ----
        root.querySelectorAll("button, [role='button'], video, audio, iframe, form, input, select, textarea, svg, noscript, nav")
            .forEach(el => el.remove());

        // ---- Label chrome: blocks whose entire text is UI furniture ----
        const junkLabels = new Set([
            "play", "pause", "close", "replay", "share", "copy link", "link copied",
            "read more", "advertisement", "sponsored", "watch", "video", "mute",
            "unmute", "fullscreen", "gallery", "expand", "collapse", "skip",
            "next", "previous", "menu", "search", "subscribe", "sign in",
            "sign up", "log in", "register", "follow", "comments", "view comments",
            "related articles", "related stories", "more from", "trending",
            "recommended", "top stories", "most read", "most popular",
            "skip to content", "print", "email", "save", "bookmark", "getty images",
            "consent", "accept", "accept all", "reject all", "manage settings",
            "watch live", "site search", "live", "breaking", "more news", "deep dive",
            "privacy policy", "cookie policy", "ok", "got it", "dismiss", "caption",
            "image source", "image caption", "attribution", "listen", "audio"
        ]);
        const junkPrefixes = [
            "skip to", "sign up for", "subscribe to", "follow us", "download the app",
            "listen to this article", "read next", "watch:", "more:", "related:",
            "click here", "tap here", "more from"
        ];
        const durationOnly = /^\\(?\\d{1,2}:\\d{2}\\)?$/;
        const endsWithClipLength = /\\(\\d{1,2}:\\d{2}\\)\\s*$/;
        const monthDate = /(January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)\\.?\\s+\\d{1,2},?\\s+\\d{4}/;
        const photoCredit = /^(?:photo(?:graph)?s?\\s*(?:by|:)|image\\s*(?:by|:)|credit:|source:)|\\b(?:getty images|reuters|ap photo|associated press|afp|epa|bloomberg|shutterstock|usa today sports|imagn|nurphoto|zuma|alamy|invision|wireimage|filmmagic|sipa|anadolu|xinhua|pa media|pa wire|pool photo|via ap|via reuters)\\b/i;
        const allCapsPromo = t => {
            if (t.length < 12 || t.length > 200) { return false; }
            const letters = t.replace(/[^A-Za-z]/g, "");
            return letters.length >= 8 && letters === letters.toUpperCase() && t.split(" ").length >= 4;
        };

        root.querySelectorAll("p, li, div, h1, h2, h3, h4, h5, h6, span, a, figcaption, section").forEach(el => {
            if (el.closest("figcaption, pre, code, table, [role='doc-endnotes'], [role='doc-footnote']")) { return; }
            if (el.querySelector("p, div, section, article, blockquote, ul, ol, table, figure, pre")) { return; }
            const text = squish(el.textContent);
            if (!text) { return; }
            const lower = text.toLowerCase();
            if (junkLabels.has(lower) || durationOnly.test(text)) { el.remove(); return; }
            if (text.length < 130 && endsWithClipLength.test(text)) { el.remove(); return; }
            // Glued byline/date rows: short blocks that are mostly a date.
            if (text.length < 100 && monthDate.test(text)) { el.remove(); return; }
            // Standalone photo-agency credits and short credit captions.
            if (text.length < 90 && (/^(?:photo(?:graph)?s?\\s*(?:by|:)|image\\s*(?:by|:)|credit:|source:)/i.test(text)
                || /^(?:getty images|reuters|associated press|ap photo|afp|bloomberg|shutterstock)$/i.test(text))) { el.remove(); return; }
            if (allCapsPromo(text)) { el.remove(); return; }
            if (text.length < 130 && junkPrefixes.some(p => lower.startsWith(p))) { el.remove(); return; }
            // Newsletter/app CTAs: short blocks selling a signup, not prose
            // that merely mentions a newsletter.
            if (text.length < 150 && /newsletter|briefing/i.test(text)
                && /(sign up|subscribe|inbox|delivered|join|get our|click here)/i.test(text)) { el.remove(); return; }
            if (text.length < 300 && /(get the latest updates from|discover special offers|special offers, top stories|sign up to our|by signing up you agree)/i.test(text)) { el.remove(); return; }
            if (text.length < 300 && /(protected by recaptcha|google privacy policy)/i.test(text)) { el.remove(); return; }
            // Consent-manager remnants: the label-sized pieces...
            if (text.length < 300 && /(we use cookies|cookies? (?:policy|settings)|manage (?:your )?consent|consent preferences|privacy preferences|gdpr)/i.test(text)) { el.remove(); return; }
            // ...and the CCPA/cookie preference panels sites append whole
            // (Penske Media and friends). These phrases never occur in
            // journalism prose, so match aggressively.
            if (text.length < 2500 && /(these cookies (?:are|do)|strictly necessary cookies?|performance cookies|targeting cookies|functional cookies|advertising cookies|your privacy choices|opt-out request|manage preferences|do not sell my|share or sale of personal information|personally identifiable information|cookie preferences|iab tcf|vendor list)/i.test(text)) { el.remove(); return; }
            // Comment counts and "Courtesy of <studio>" credits.
            if (/^\\d+\\s+comments?$/i.test(text)) { el.remove(); return; }
            if (text.length < 60 && /^courtesy of\\b/i.test(text)) { el.remove(); return; }
            // "Photographer / Agency" figure credits.
            if (text.length < 60 && /^[A-Z][\\w.'’ -]{1,30}\\/\\s?[A-Z][\\w.'’ -]{1,30}$/.test(text)) { el.remove(); return; }
        });

        // ---- Staff author-bio boxes ----
        // Two independent signals required — a reporting verb plus a tenure
        // or residence credit — and the block must sit near the article's
        // boundaries, where bios live. Keeps prose like "he has covered
        // every position since 2015" safe in the middle of a story.
        const nameStart = /^[A-Z][\\w.'’-]+ [A-Z][\\w.'’-]+/;
        const bioVerb = /\\b(?:is (?:a|an|the) [\\w ]{0,40}?(?:writer|reporter|editor|journalist|correspondent|columnist|contributor|analyst|anchor|producer|host)|covers?\\b|has (?:covered|reported|written)\\b|reports? on\\b|writes? about\\b)/i;
        const bioTenure = /\\b(?:joined [A-Z][\\w.]{1,20} in (?:19|20)\\d{2}|since (?:19|20)\\d{2}|can be (?:heard|seen)\\b)/;
        const bioResidence = /\\b(?:lives in|based in|resides in)\\b/i;
        const rootTextForBio = squish(root.textContent);
        root.querySelectorAll("p, li, div").forEach(el => {
            if (!el.isConnected) { return; }
            const text = squish(el.textContent);
            if (text.length < 40 || text.length > 1400) { return; }
            // Edges by character position, not block count: trailing comment
            // stubs and empty wrappers otherwise push a tail bio out of a
            // block-index window.
            const at = rootTextForBio.indexOf(text.slice(0, 60));
            const frac = at < 0 ? 0.5 : at / Math.max(1, rootTextForBio.length);
            if (frac > 0.15 && frac < 0.72) { return; }
            if (!/^[A-Z]/.test(text)) { return; }
            const twoSignal = bioVerb.test(text) && (bioTenure.test(text) || bioResidence.test(text));
            // One-line staff credit: "<Name> is a sports writer for Fox News
            // Digital." — is-a + role + outlet, short, at an edge.
            const shortCredit = text.length < 220 && nameStart.test(text)
                && /\\bis (?:a|an|the) [\\w ]{0,40}?(?:writer|reporter|editor|journalist|correspondent|columnist|contributor|analyst|anchor|producer|host)\\b/i.test(text)
                && /\\b(?:for|at|of) [A-Z]/.test(text);
            if (twoSignal || shortCredit) {
                if (text.length < rootTextForBio.length * 0.5) { el.remove(); }
            }
        });

        // ---- In-content duplicate of the headline ----
        // The reader draws its own title; Readability often keeps the h1.
        const titleSquished = squish(article.title || "").toLowerCase();
        if (titleSquished.length > 12) {
            let checked = 0;
            for (const el of Array.from(root.querySelectorAll("h1, h2"))) {
                if (!el.isConnected) { continue; }
                const t = squish(el.textContent).toLowerCase();
                if (!t) { continue; }
                // Containers wrap the whole article; skip without spending
                // the budget on them.
                if (t.length > titleSquished.length + 60) { continue; }
                if (++checked > 8) { break; }
                if (t === titleSquished) {
                    el.remove();
                    break;
                }
            }
        }

        // ---- Trailing "Related" sections: chop from the label onward ----
        const relatedLabel = /^(?:related(?: (?:articles|stories|posts|coverage|content))?|read more|more on this story|more stories|most viewed|most read|most popular|explore more|pictures & video|pictures and video|you may also like|recommended(?: for you)?|more from [\\w .&'’-]{1,40}|trending(?: now)?|around the web|top picks|editor'?s picks|what to read next|up next|filed (?:in|under):?)$/i;
        const rootTextForChop = squish(root.textContent);
        root.querySelectorAll("h2, h3, h4, h5, strong, p, div, span").forEach(el => {
            if (!el.isConnected) { return; }
            const t = squish(el.textContent);
            if (!t || t.length > 45 || !relatedLabel.test(t)) { return; }
            const at = rootTextForChop.indexOf(t.slice(0, 40));
            if (at < 0 || at / Math.max(1, rootTextForChop.length) < 0.5) { return; }
            // Remove the label and everything after it in its container.
            let node = el;
            while (node.nextElementSibling) { node.nextElementSibling.remove(); }
            // Also drop following siblings of its ancestors up to root.
            let parent = el.parentElement;
            let hops = 0;
            while (parent && parent !== root && hops < 4) {
                while (parent.nextElementSibling) { parent.nextElementSibling.remove(); }
                parent = parent.parentElement;
                hops += 1;
            }
            el.remove();
        });

        // ---- Link farms: related-story rails and tag rows ----
        // A block that is mostly link text is navigation, not prose.
        root.querySelectorAll("ul, ol, div, section, p").forEach(el => {
            if (!el.isConnected) { return; }
            const total = squish(el.textContent).length;
            if (total < 60) { return; }
            let linkLength = 0;
            el.querySelectorAll("a").forEach(a => { linkLength += squish(a.textContent).length; });
            const linkCount = el.querySelectorAll("a").length;
            if (linkCount >= 2 && linkLength / total > 0.7) { el.remove(); }
        });

        // ---- Story-card list items: an image plus a headline, no prose ----
        // Related-story rails built as <li><picture/><h3>headline</h3></li>
        // carry no anchors after sanitizing, so link density can't see
        // them. Their signature: the item's entire text is its headings.
        root.querySelectorAll("li").forEach(el => {
            const headings = Array.from(el.querySelectorAll("h1, h2, h3, h4, h5, h6"));
            if (headings.length === 0) { return; }
            const headingText = squish(headings.map(h => h.textContent).join(" "));
            if (headingText && squish(el.textContent) === headingText) { el.remove(); }
        });

        // ---- List skeletons: bullets with no words render as dots ----
        // Applies regardless of images: an avatar or tracking pixel inside
        // an otherwise wordless <li> is chrome, not content.
        root.querySelectorAll("li").forEach(el => {
            if (squish(el.textContent) === "") { el.remove(); }
        });

        // ---- Repeated passes: drop what the removals left empty ----
        for (let pass = 0; pass < 4; pass++) {
            let removed = false;
            root.querySelectorAll("p, li, ul, ol, div, section, figure, span, em, strong, blockquote, table, tr")
                .forEach(el => {
                    if (el.tagName !== "LI" && el.querySelector("img, picture")) { return; }
                    if (el.textContent.trim() === "") {
                        // `Liverpool<b> </b>and`: an inline spacer keeps its space.
                        if (/^(SPAN|EM|STRONG)$/.test(el.tagName) && el.textContent.length > 0) {
                            el.replaceWith(doc.createTextNode(" "));
                        } else {
                            el.remove();
                        }
                        removed = true;
                    }
                });
            if (!removed) { break; }
        }

        return {
            title: article.title || "",
            byline: article.byline || "",
            content: root.innerHTML,
            textContent: root.textContent || "",
            excerpt: article.excerpt || ""
        };
        """

    private static let liveParseScript = """
        if (typeof Readability === "undefined") { return null; }
        const article = new Readability(document.cloneNode(true), { charThreshold: 250, keepClasses: true }).parse();
        if (!article || !article.content) { return null; }
        """ + cleanupScript

    /// `html` and `baseURL` arrive as call arguments. A prepended `<base>`
    /// makes Readability resolve relative links and images against the
    /// article's URL rather than the parser page's.
    private static let detachedParseScript = """
        if (typeof Readability === "undefined") { return { missing: true }; }
        const source = new DOMParser().parseFromString(html, "text/html");
        if (source.head) {
            const base = source.createElement("base");
            base.setAttribute("href", baseURL);
            source.head.prepend(base);
        }
        const article = new Readability(source, { charThreshold: 250, keepClasses: true }).parse();
        if (!article || !article.content) { return null; }
        """ + cleanupScript

    private func parseLive(in webView: WKWebView) async -> ReadabilityArticle? {
        // Readability mutates its document, so it gets a clone. Runs in the
        // client content world, where the user script installed Readability
        // itself: the page's own scripts can't see or break either.
        do {
            let raw = try await webView.callAsyncJavaScript(Self.liveParseScript, contentWorld: .defaultClient)
            return readArticle(raw)
        } catch {
            AppLogger.shared.error("Readability parse threw: \(error.localizedDescription)")
            return nil
        }
    }

    private func parseDetached(html: String, baseURL: URL, in webView: WKWebView) async -> ReadabilityArticle? {
        do {
            let raw = try await webView.callAsyncJavaScript(
                Self.detachedParseScript,
                arguments: ["html": html, "baseURL": baseURL.absoluteString],
                contentWorld: .defaultClient
            )
            if let dict = raw as? [String: Any], dict["missing"] != nil {
                // The parser's content process restarted and lost the
                // installed engine; rebuild it for the next parse.
                discardParser()
                return nil
            }
            return readArticle(raw)
        } catch {
            AppLogger.shared.error("Readability static parse threw: \(error.localizedDescription)")
            return nil
        }
    }

    private func readArticle(_ raw: Any?) -> ReadabilityArticle? {
        guard let dict = raw as? [String: Any],
              let content = dict["content"] as? String, !content.isEmpty else {
            AppLogger.shared.log("Readability parse returned no article")
            return nil
        }
        return ReadabilityArticle(
            title: dict["title"] as? String ?? "",
            byline: dict["byline"] as? String ?? "",
            contentHTML: content,
            textContent: dict["textContent"] as? String ?? "",
            excerpt: dict["excerpt"] as? String ?? ""
        )
    }

    private final class LoadNavigator: NSObject, WKNavigationDelegate {
        private(set) var finished = false
        private(set) var succeeded = false
        private(set) var terminated = false
        private(set) var lastError: String?
        /// Timestamp of the last navigation event, so the waiter can tell a
        /// superseded first navigation (another starts right after) from a
        /// load that has genuinely gone quiet.
        private(set) var quietSince = Date()
        /// The between-uses blank load. Its completion can land after the
        /// next job has started and must not read as that job's success.
        private var ignored: WKNavigation?

        /// Clears state left by a previous extraction (the view is reused).
        func reset() {
            finished = false
            succeeded = false
            lastError = nil
            quietSince = Date()
        }

        func expect(_ navigation: WKNavigation?) {
            reset()
        }

        func ignore(_ navigation: WKNavigation?) {
            ignored = navigation
        }

        private func isIgnored(_ navigation: WKNavigation!) -> Bool {
            guard let ignored, let navigation else { return false }
            return ignored === navigation
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            guard !isIgnored(navigation) else { return }
            finished = false
            succeeded = false
            quietSince = Date()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !isIgnored(navigation) else { ignored = nil; return }
            succeeded = true
            finished = true
            quietSince = Date()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard !isIgnored(navigation) else { ignored = nil; return }
            finished = true
            lastError = error.localizedDescription
            quietSince = Date()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard !isIgnored(navigation) else { ignored = nil; return }
            finished = true
            lastError = error.localizedDescription
            quietSince = Date()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            terminated = true
            finished = true
            lastError = "web content process terminated"
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            // No popups, no app-store/tel/mailto hops from an offscreen page.
            if navigationAction.targetFrame == nil {
                decisionHandler(.cancel)
                return
            }
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            decisionHandler(["http", "https", "about", "data", "blob"].contains(scheme) ? .allow : .cancel)
        }
    }
}
