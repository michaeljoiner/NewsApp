import SwiftUI
import AppKit
import os

private struct ReaderIsActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var readerIsActive: Bool {
        get { self[ReaderIsActiveKey.self] }
        set { self[ReaderIsActiveKey.self] = newValue }
    }
}

struct ReaderView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var uiState: UIStateStore
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.readerIsActive) private var readerIsActive
    @Environment(\.scenePhase) private var scenePhase
    let isExpanded: Bool
    let expandedMargin: CGFloat
    /// Measured width of the control cluster the expanded container floats
    /// over the header's top-right corner (including its trailing padding).
    /// Zero when nothing floats there.
    let floatingControlsWidth: CGFloat
    let onExpand: (() -> Void)?
    let onClose: (() -> Void)?
    @Binding var externalModeOverride: ReaderDisplayMode?
    @State private var internalModeOverride: ReaderDisplayMode?
    @State private var readerFallbackNotice: String?
    @State private var lastFallbackArticleID: UUID?
    @State private var isHeaderCompact = false
    /// Delayed expand scheduled by updateHeaderCompact — see the comment there.
    @State private var pendingHeaderExpand: Task<Void, Never>?
    /// Body payloads fetched from the content store for the article on screen.
    /// The model carries only has-flags, so the reader loads the text async
    /// (usually a cache hit or one small file read) and renders from state —
    /// the same fetch-then-cache pattern as the render-chunk cache below.
    @State private var loadedContent: ArticleContent?
    /// Which article `loadedContent` belongs to, so a stale payload never
    /// renders while the fetch for a newly selected story is in flight.
    @State private var loadedContentID: UUID?
    /// The last article this view auto-marked read. The content task re-runs
    /// when extraction flips the has-content flags; without this guard it
    /// would re-mark an article the user had toggled back to unread. Not
    /// reset on article change — the ID comparison scopes it per article,
    /// and clearing it would re-arm the re-mark.
    @State private var autoMarkedReadArticleID: UUID?
    @State private var dwell = ReaderDwellTimer()
    @State private var readerViewVisible = false
    /// The full-story pipeline for the article on screen: whether it is
    /// running, and why the last run ended short (the terminal status line).
    @State private var pipeline = ReaderPipelineRun()
    /// Bumped by Try Again to rerun the pipeline.
    @State private var pipelineAttempt = 0

    private var displayModeOverride: ReaderDisplayMode? {
        get { isExpanded ? externalModeOverride : internalModeOverride }
    }

    init(
        isExpanded: Bool = false,
        expandedMargin: CGFloat = 0,
        floatingControlsWidth: CGFloat = 0,
        onExpand: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil,
        modeOverride: Binding<ReaderDisplayMode?>? = nil
    ) {
        self.isExpanded = isExpanded
        self.expandedMargin = expandedMargin
        self.floatingControlsWidth = floatingControlsWidth
        self.onExpand = onExpand
        self.onClose = onClose
        self._externalModeOverride = modeOverride ?? .constant(nil)
    }

    var body: some View {
        if let article = feedStore.article(for: uiState.selectedArticleID) {
            let currentDisplayMode = effectiveDisplayMode(for: article)
            let source = feedStore.feedName(for: article.feedID) ?? article.link?.host
            let content = loadedContentID == article.id ? loadedContent : nil
            VStack(spacing: 0) {
                ReaderHeader(
                    article: article,
                    bodyText: content?.contentText,
                    source: source,
                    link: article.link,
                    // Built lazily at press time: the payload concatenates the
                    // full article text and was previously rebuilt on every
                    // body evaluation just to sit unused behind the button.
                    makeCopyText: { copyText(for: article, source: source, bodyText: content?.contentText) },
                    displayMode: currentDisplayMode,
                    maxWidth: contentMaxWidth,
                    isCompact: isHeaderCompact,
                    isExpanded: isExpanded,
                    horizontalMargin: expandedMargin,
                    floatingControlsWidth: floatingControlsWidth,
                    onExpand: onExpand,
                    onClose: onClose,
                    modeOverride: modeBinding
                )
                if let notice = readerFallbackNotice {
                    ReaderNoticeBanner(message: notice, buttonTitle: "Show Preview") {
                        setModeOverride(.web)
                    }
                }
                Divider()
                ZStack {
                    if currentDisplayMode == .reader {
                        if article.isPolymarketArticle {
                            // Custom Polymarket reader view
                            PolymarketReaderView(article: article)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        } else if let videoID = article.youTubeVideoID {
                            // Custom YouTube reader: embedded player + description.
                            YouTubeReaderView(
                                article: article,
                                videoID: videoID,
                                channelName: source,
                                maxWidth: contentMaxWidth,
                                isExpanded: isExpanded
                            )
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        } else if article.isRedditArticle,
                                  let redditMeta = article.redditMetadata(contentHTML: content?.contentHTML) {
                            // Custom Reddit reader: image + clean byline + buttons.
                            // The post body upgrades in place once the stored
                            // HTML arrives (link/author/image render without it).
                            RedditReaderView(
                                article: article,
                                metadata: redditMeta,
                                maxWidth: contentMaxWidth,
                                isExpanded: isExpanded
                            )
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        } else {
                            ReaderTextView(
                                article: article,
                                content: content,
                                maxWidth: contentMaxWidth,
                                isExpanded: isExpanded,
                                horizontalMargin: expandedMargin,
                                loadStatus: loadStatus(for: article, content: content),
                                onScroll: { offset in
                                    updateHeaderCompact(forOffset: offset)
                                },
                                onRetry: {
                                    feedStore.resetFullExtraction(for: article.id)
                                    pipelineAttempt += 1
                                },
                                onOpenOriginal: { setModeOverride(.web) }
                            )
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    } else {
                        if article.isRedditArticle {
                            // Reddit's Cloudflare check blocks sandboxed WKWebView
                            // requests outright (no cookies / no JS auth), so the
                            // preview either spins on the logo or shows a blank
                            // page. Surface that explicitly with an open-in-browser
                            // CTA instead of pretending it's loading.
                            UnavailablePreviewView(
                                title: "Reddit previews aren't available",
                                message: "Reddit blocks in-app previews. Open the post in your browser to view it.",
                                link: article.link
                            )
                            .transition(.opacity)
                        } else {
                            WebView(
                                url: article.link,
                                blockAds: settings.blockAdsEnabled,
                                userAgent: webUserAgent,
                                onScroll: { offset in
                                    updateHeaderCompact(forOffset: offset)
                                }
                            )
                                .transition(.opacity)
                        }
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: currentDisplayMode)
            }
            // The task id carries the content flags: when extraction lands,
            // the flags flip on the model and this re-runs to pull the new
            // payload from the store (this replaces the old
            // `.onChange(of: article.contentText)` re-evaluation). It only
            // re-reads content: the pipeline runs in its own task below,
            // which a flag flip must not cancel (the static pass's result
            // used to cancel the hydrated pass mid-load).
            .task(id: ReaderTaskID(
                articleID: article.id,
                isActive: readerIsActive,
                hasContentHTML: article.hasContentHTML,
                hasContentText: article.hasContentText,
                hasReaderHTML: article.hasReaderHTML
            )) {
                guard readerIsActive else { return }
                if settings.markReadOnOpen, autoMarkedReadArticleID != article.id {
                    feedStore.markRead(article)
                    autoMarkedReadArticleID = article.id
                }
                // Kick off (non-blocking) before the content awaits below, so
                // the neighbors' bitmaps are usually decoded by the time j/k
                // reaches them and the hero image renders with no flash.
                prewarmAdjacentHeroImages(around: article)
                await refreshLoadedContent(for: article)
                evaluateReaderFallback(for: article)
            }
            .task(id: ReaderPipelineID(
                articleID: article.id,
                isActive: readerIsActive,
                mode: currentDisplayMode,
                attempt: pipelineAttempt
            )) {
                await runContentPipeline(for: article)
            }
            .onReceive(ArticleContentSignal.shared.changed.filter { [id = article.id] in $0 == id }) { _ in
                // Each tier paints as it lands, before the flush flips flags.
                Task { await refreshLoadedContent(for: article) }
            }
            .onChange(of: article.id) { _, _ in
                setModeOverride(nil)
                // Ends the previous story's dwell and starts this one's. When
                // both stories have text and share a mode, nothing else
                // changes that would start it.
                updateReaderDwell(for: article, mode: effectiveDisplayMode(for: article, override: nil))
                readerFallbackNotice = nil
                pendingHeaderExpand?.cancel()
                pendingHeaderExpand = nil
                isHeaderCompact = false
            }
            .onChange(of: currentDisplayMode) { _, newValue in
                updateReaderDwell(for: article, mode: newValue)
            }
            .onAppear {
                readerViewVisible = true
                updateReaderDwell(for: article, mode: currentDisplayMode)
            }
            .onDisappear {
                readerViewVisible = false
                flushReaderDwell()
            }
            .onChange(of: scenePhase) { _, _ in updateReaderDwell(for: article, mode: currentDisplayMode) }
            .onChange(of: readerIsActive) { _, _ in updateReaderDwell(for: article, mode: currentDisplayMode) }
            .onChange(of: article.hasContentText) { _, _ in updateReaderDwell(for: article, mode: currentDisplayMode) }
            .onChange(of: settings.personalizedTodayEnabled) { _, _ in updateReaderDwell(for: article, mode: currentDisplayMode) }
        } else {
            ContentUnavailableView("Select an Article", systemImage: "doc.text.magnifyingglass", description: Text("Choose a story to begin reading."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func runContentPipeline(for article: Article) async {
        // YouTube and Reddit articles have dedicated views — the extractor
        // scrapes their landing pages and ends up with sidebar/footer chrome
        // as the body. Skip the scrape for them.
        guard readerIsActive, effectiveDisplayMode(for: article) == .reader, article.forceWebView != true,
              !article.isYouTubeArticle, !article.isRedditArticle, !article.isPolymarketArticle else {
            pipeline.begin(running: false)
            return
        }
        let id = article.id
        let current = feedStore.article(for: id)
        let run = pipeline.begin(running: current?.fullExtractionExhausted != true)
        await feedStore.ensureFullContent(for: id)
        guard !Task.isCancelled, feedStore.article(for: id) != nil else {
            pipeline.end(run, outcome: nil)
            return
        }
        pipeline.end(run, outcome: feedStore.fullExtractionOutcome(for: id))
        await refreshLoadedContent(for: article)
        evaluateReaderFallback(for: article)
    }

    /// The document's status line for the article on screen.
    private func loadStatus(for article: Article, content: ArticleContent?) -> ReaderDocumentStatus {
        // Runs on every body pass: count no further than the threshold, and
        // only when a status depends on it.
        var isThin: Bool {
            (content?.contentText?.prefix(FeedStore.thinContentThreshold).count ?? 0) < FeedStore.thinContentThreshold
        }
        if pipeline.isRunning, isThin { return .upgrading }
        switch pipeline.outcome {
        case .offline: return .offline
        case .unreachable: return .unreachable
        case .summaryOnly: return isThin ? .excerpt : .none
        case nil: return .none
        }
    }

    private func updateReaderDwell(for article: Article, mode: ReaderDisplayMode) {
        let eligible = readerViewVisible && scenePhase == .active && readerIsActive && mode == .reader
            && settings.personalizedTodayEnabled && article.hasContentText
            && article.forceWebView != true && !article.isYouTubeArticle
            && !article.isRedditArticle && !article.isPolymarketArticle
        recordDwell(dwell.update(articleID: article.id, eligible: eligible))
    }

    private func flushReaderDwell() {
        recordDwell(dwell.stop())
    }

    private func recordDwell(_ finished: ReaderDwellTimer.Finished?) {
        guard let finished, finished.seconds >= 5,
              let article = feedStore.article(for: finished.articleID) else { return }
        ReadingEngagementStore.shared.recordRead(
            article: article,
            feed: feedStore.feed(withID: article.feedID),
            activeSeconds: finished.seconds
        )
    }

    private var contentMaxWidth: CGFloat? {
        // Always fill available width - no max constraint
        nil
    }

    private var modeBinding: Binding<ReaderDisplayMode?> {
        Binding(
            get: { displayModeOverride },
            set: { newValue in
                if isExpanded {
                    externalModeOverride = newValue
                } else {
                    internalModeOverride = newValue
                }
            }
        )
    }

    private func setModeOverride(_ mode: ReaderDisplayMode?) {
        if isExpanded {
            externalModeOverride = mode
        } else {
            internalModeOverride = mode
        }
    }

    private var webUserAgent: String {
        settings.preferMobileSite ? BrowserUserAgent.mobile : BrowserUserAgent.desktop
    }

    private func effectiveDisplayMode(for article: Article) -> ReaderDisplayMode {
        effectiveDisplayMode(for: article, override: displayModeOverride)
    }

    private func effectiveDisplayMode(for article: Article, override: ReaderDisplayMode?) -> ReaderDisplayMode {
        if article.forceWebView == true {
            return .web
        }
        // Per-feed "Open Stories in Web View" replaces the app-wide default,
        // but an explicit mode picked in the header still wins for this story.
        if override == nil,
           let feed = feedStore.feeds.first(where: { $0.id == article.feedID }),
           feedStore.feedOptions(for: feed).openInWebView {
            return .web
        }
        return override ?? settings.defaultReaderMode
    }

    /// Warm the lead images of the stories next/previous in the current list
    /// order, so j/k navigation renders them from cache in the first frame
    /// instead of flashing a placeholder. Fire-and-forget: `prefetch` skips
    /// URLs that are cached, in flight, or known-dead. Decodes at the same
    /// 1400px the reader's hero image uses, so the cache keys match.
    private func prewarmAdjacentHeroImages(around article: Article) {
        let list = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
        guard let index = list.firstIndex(where: { $0.id == article.id }) else { return }
        let neighbors = [index + 1, index - 1, index + 2].filter { list.indices.contains($0) }
        ImagePrefetcher.shared.prefetch(urls: neighbors.compactMap { list[$0].imageURL })
        // j/k usually lands on the next story: have its page downloaded so
        // a teaser upgrades without a network wait.
        if let next = neighbors.first {
            feedStore.warmArticlePage(for: list[next].id)
        }
    }

    private func updateHeaderCompact(forOffset scrollOffset: CGFloat) {
        // Compacting resizes the scroll viewport, which can transiently clamp
        // or reset the scroll offset — if that transient immediately expanded
        // the header again, the two would feed each other and the header
        // flashed in a loop on short articles. So: compact immediately on a
        // real scroll, but expand only after the offset has stayed near the
        // top for a beat, so resize transients can't flip it back.
        if scrollOffset > 60 {
            // Only touch the @State when there's actually a pending task:
            // writing nil over nil still invalidates the view (Task isn't
            // Equatable), and this runs on every offset callback — each body
            // eval triggers another callback via updateNSView, so a redundant
            // write here becomes a self-sustaining ~25Hz re-render loop that
            // saturates the main thread whenever the reader sits scrolled.
            if pendingHeaderExpand != nil {
                pendingHeaderExpand?.cancel()
                pendingHeaderExpand = nil
            }
            if !isHeaderCompact {
                withAnimation(.smooth(duration: 0.35)) {
                    isHeaderCompact = true
                }
            }
        } else if scrollOffset < 20 {
            guard isHeaderCompact, pendingHeaderExpand == nil else { return }
            pendingHeaderExpand = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                pendingHeaderExpand = nil
                withAnimation(.smooth(duration: 0.35)) {
                    isHeaderCompact = false
                }
            }
        } else {
            // Dead band between the thresholds: a settling offset; don't
            // expand from here. Same redundant-write guard as above.
            if pendingHeaderExpand != nil {
                pendingHeaderExpand?.cancel()
                pendingHeaderExpand = nil
            }
        }
    }

    /// Pull the article's stored payloads into view state. Cheap when nothing
    /// exists yet (flags short-circuit without touching the store).
    private func refreshLoadedContent(for article: Article) async {
        // A task started for the previous story may still be unwinding.
        guard uiState.selectedArticleID == article.id else { return }
        // The caller's copy can predate a body that was just staged; the
        // store's copy carries the new flags before the flush publishes them.
        let current = feedStore.article(for: article.id) ?? article
        guard current.hasContentHTML || current.hasContentText || current.hasReaderHTML else {
            if loadedContentID != article.id {
                loadedContent = nil
                loadedContentID = article.id
            }
            return
        }
        let fetched = await feedStore.articleContent(for: article.id)
        // The selection may have moved on while the store read ran.
        guard uiState.selectedArticleID == article.id else { return }
        loadedContent = fetched
        loadedContentID = article.id
    }

    private func evaluateReaderFallback(for article: Article) {
        guard uiState.selectedArticleID == article.id, loadedContentID == article.id,
              let text = loadedContent?.contentText, !text.isEmpty else { return }
        let fallbackDetected = ReaderFallbackDetector.shouldFallback(text: text)
        if fallbackDetected {
            let notice = "Reader mode blocked by publisher. Switched to preview."
            if lastFallbackArticleID != article.id {
                lastFallbackArticleID = article.id
                readerFallbackNotice = notice
                setModeOverride(.web)
            } else {
                readerFallbackNotice = notice
            }
        } else {
            readerFallbackNotice = nil
        }
    }

    private func copyText(for article: Article, source: String?, bodyText: String?) -> String {
        var lines: [String] = []
        lines.append(article.title)
        if let source = source { lines.append(source) }
        let date = article.publishedAt ?? article.addedAt
        lines.append(ReaderView.copyDateFormatter.string(from: date))
        if let body = bodyText ?? article.summary {
            lines.append(body)
        }
        if let link = article.link?.absoluteString {
            lines.append(link)
        }
        return lines.joined(separator: "\n\n")
    }

    private static let copyDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

private struct ReaderPipelineID: Equatable {
    let articleID: UUID
    let isActive: Bool
    let mode: ReaderDisplayMode
    let attempt: Int
}

private struct ReaderTaskID: Equatable {
    let articleID: UUID
    let isActive: Bool
    let hasContentHTML: Bool
    let hasContentText: Bool
    let hasReaderHTML: Bool
}

private enum ReaderFallbackDetector {
    private static let phrases = [
        "disable ad blocker",
        "disable any ad blocker",
        "turn off your ad blocker",
        "please enable javascript",
        "enable javascript",
        "enable js",
        "please enable js",
        "subscribe to continue",
        "sign in to continue",
        "access denied",
        "not authorized"
    ]

    static func shouldFallback(text: String) -> Bool {
        let lower = text.lowercased()
        let isShort = lower.count < 800
        let hasPhrase = phrases.contains { lower.contains($0) }
        return isShort && hasPhrase
    }
}

private struct ReaderNoticeBanner: View {
    let message: String
    let buttonTitle: String
    let action: () -> Void

    var body: some View {
        HStack {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
            Spacer()
            Button(buttonTitle) { action() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.18))
    }
}

struct ReaderHeader: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    let article: Article
    /// Stored story text, fetched by the parent; drives the reading-time
    /// estimate (falls back to the resident summary while absent).
    let bodyText: String?
    let source: String?
    let link: URL?
    let makeCopyText: () -> String
    let displayMode: ReaderDisplayMode
    let maxWidth: CGFloat?
    let isCompact: Bool
    let isExpanded: Bool
    let horizontalMargin: CGFloat
    /// Measured width of the container's floating control cluster
    /// (mode picker + window buttons) overlapping the top-right corner.
    let floatingControlsWidth: CGFloat
    let onExpand: (() -> Void)?
    let onClose: (() -> Void)?
    @Binding var modeOverride: ReaderDisplayMode?
    /// Briefly true after a copy, to flash confirmation on the Copy button.
    @State private var justCopied = false
    @State private var readingTimeCache = ReadingTimeCache()

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: isCompact ? 4 : 6) {
                headerTopRow

                Text(article.title)
                    .font(settings.readerFont(size: isCompact ? settings.readerFontSize + 1 : settings.readerFontSize + 6, weight: .bold))
                    .foregroundStyle(settings.themeHeadline ?? Color.primary)
                    // Wrap fully in the regular header: a 3-line cap truncated
                    // long headlines with an ellipsis in narrow panes. Compact
                    // keeps one line by design.
                    .lineLimit(isCompact ? 1 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    // In expanded mode the mode picker and window controls
                    // float over the header's top-right corner; once the
                    // centering margin no longer clears their measured width,
                    // inset the headline so it wraps instead of running
                    // underneath.
                    .padding(.trailing, isExpanded ? max(0, floatingControlsWidth - horizontalMargin) : 0)
                    // Interpolate the glyphs between the two type sizes.
                    // (The default crossfade rendered scattered overlapping
                    // letters; .interpolate morphs the text instead and falls
                    // back to a clean fade for fonts that can't interpolate.)
                    .contentTransition(.interpolate)

                // One concatenated Text (not an HStack of fragments) so the
                // whole line WRAPS in narrow panes instead of truncating.
                metadataFlow
                    .font(settings.readerFont(size: max(11, settings.readerFontSize - (isCompact ? 6 : 5)), weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(isCompact ? 1 : nil)
                    .fixedSize(horizontal: false, vertical: true)

                if !isCompact {
                    // ViewThatFits: labeled buttons normally; icon-only in
                    // narrow panes (an HStack can't wrap, so squeezed labels
                    // were truncating to "Open in B…" and worse).
                    ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        Button {
                            feedStore.toggleStar(article)
                        } label: {
                            Label {
                                Text(article.isStarred ? "Bookmarked" : "Bookmark")
                            } icon: {
                                Image(systemName: article.isStarred ? "bookmark.fill" : "bookmark")
                            }
                        }
                        .buttonStyle(.borderless)

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(makeCopyText(), forType: .string)
                            justCopied = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_400_000_000)
                                justCopied = false
                            }
                        } label: {
                            // The toast below is the confirmation; keeping the
                            // label static avoids showing "Copied" twice and
                            // keeps the row from reflowing.
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        // Toast pops above the button so the confirmation is
                        // obvious even at a glance; accent-tinted per theme.
                        .overlay(alignment: .bottom) {
                            if justCopied {
                                Text("Copied")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(settings.themeAccent ?? Color.accentColor))
                                    .offset(y: -22)
                                    .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
                                    .allowsHitTesting(false)
                            }
                        }
                        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: justCopied)

                        if let link = link {
                            Button {
                                NSWorkspace.shared.open(link)
                            } label: {
                                Label("Open in Browser", systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(.borderless)
                        }

                        if let link = link {
                            ShareLink(item: link) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(.borderless)
                        }

                        Spacer()
                    }
                    .labelStyle(ReaderActionLabelStyle(iconBox: settings.scaled(max(10, settings.readerFontSize - 6)) * 1.3))
                    HStack(spacing: 14) {
                        Button {
                            feedStore.toggleStar(article)
                        } label: {
                            Image(systemName: article.isStarred ? "bookmark.fill" : "bookmark")
                        }
                        .buttonStyle(.borderless)
                        .help(article.isStarred ? "Remove Bookmark" : "Bookmark")
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(makeCopyText(), forType: .string)
                            justCopied = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_400_000_000)
                                justCopied = false
                            }
                        } label: {
                            Image(systemName: justCopied ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("Copy")
                        if let link = link {
                            Button { NSWorkspace.shared.open(link) } label: {
                                Image(systemName: "arrow.up.right.square")
                            }
                            .buttonStyle(.borderless)
                            .help("Open in Browser")
                            ShareLink(item: link) { Image(systemName: "square.and.arrow.up") }
                                .buttonStyle(.borderless)
                                .help("Share")
                        }
                        Spacer()
                    }
                    }
                    .font(settings.readerFont(size: max(10, settings.readerFontSize - 6), weight: .regular))
                    .foregroundStyle(.secondary)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .frame(maxWidth: isExpanded ? 900 : (maxWidth ?? .infinity), alignment: .leading)
            .padding(.horizontal, isExpanded ? max(20, horizontalMargin) : 20)
            // Expanded mode has no bar above the header anymore (the controls
            // float over its corner), so it needs real breathing room on top.
            .padding(.top, isExpanded ? 10 : (isCompact ? 8 : 12))
            .padding(.bottom, isCompact ? 6 : 10)
            .animation(.spring(response: 0.42, dampingFraction: 0.86), value: isCompact)
        }
        .frame(maxWidth: .infinity)
        // With liquid glass on, the header wears the same translucent wash as
        // the pane (a touch more opaque so scrolled content stays separable)
        // — an in-window material here composited as a solid slab against
        // otherwise see-through columns. With glass off, keep the material:
        // the bare material samples whatever sits behind the window (a beige
        // desktop turned the Lavender header beige), so themed modes lay
        // their wash over it and let only a hint of the blur through.
        .background {
            if settings.liquidGlassEnabled {
                (settings.themeWash ?? Color(nsColor: .windowBackgroundColor))
                    .opacity(min(settings.liquidGlassOpacity + 0.25, 1))
            } else if let wash = settings.themeWash {
                Rectangle().fill(.thinMaterial).overlay(wash.opacity(0.85))
            } else {
                Rectangle().fill(.thinMaterial)
            }
        }
    }

    @ViewBuilder
    private var headerTopRow: some View {
        // In expanded mode, source badge and picker are handled elsewhere
        if isExpanded {
            EmptyView()
        } else {
            HStack(alignment: .center) {
                if let source = source, !source.isEmpty {
                    Text(source.uppercased())
                        .font(.system(size: settings.scaled(10), weight: .semibold, design: .rounded))
                        .tracking(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                }
                Spacer()

                Picker("", selection: Binding(
                    get: { displayMode },
                    set: { modeOverride = $0 }
                )) {
                    ForEach(ReaderDisplayMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 104)

                if let onExpand {
                    Button {
                        onExpand()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 8)
                    .help("Expand to full width")
                }

                if let onClose {
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Hide reader pane")
                }
            }
        }
    }

    private var relativeTime: String {
        let date = article.publishedAt ?? article.addedAt
        return ReaderHeader.relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private var publishedLine: String {
        let date = article.publishedAt ?? article.addedAt
        let absolute = ReaderHeader.absoluteFormatter.string(from: date)
        let relative = ReaderHeader.relativeFormatter.localizedString(for: date, relativeTo: Date())
        return "\(absolute) • \(relative)"
    }

    private var readingTime: String? {
        readingTimeCache.minutes(for: bodyText ?? article.summary ?? "").map { "\($0) min read" }
    }

    private var metadataItems: [AnyView] {
        var parts: [AnyView] = []
        if isExpanded, let source, !source.isEmpty {
            parts.append(AnyView(Text(source).fontWeight(.medium)))
        }
        // Show author only if it's distinct from the source feed name —
        // otherwise YouTube channels and single-author blogs render as
        // "Channel • Channel • 1 day ago".
        if !isCompact,
           let author = article.author,
           !author.isEmpty,
           author.compare(source ?? "", options: .caseInsensitive) != .orderedSame {
            parts.append(AnyView(Text(author).fontWeight(.medium)))
        }
        parts.append(AnyView(Text(relativeTime)))
        if !isCompact, let readingTime {
            parts.append(AnyView(Text(readingTime)))
        }
        // The offline-download glyph rides with the last item (no separator
        // before it), sized from the byline font so it scales with the text.
        if article.hasContentText, let last = parts.popLast() {
            let size = settings.scaled(max(11, settings.readerFontSize - (isCompact ? 6 : 5)))
            parts.append(AnyView(
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    last
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: size * 0.85, weight: .regular))
                        .help("Article downloaded for offline reading")
                        .accessibilityLabel("Article downloaded for offline reading")
                }
            ))
        }
        return parts
    }

    /// Byline items flow like words but never break internally, and each
    /// separator bullet travels with the item that follows it, so a wrapped
    /// line never starts or ends with a bullet or splits "1 min read".
    private var metadataFlow: some View {
        ReaderMetaFlowLayout(spacing: 6, lineSpacing: 2) {
            ForEach(Array(metadataItems.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Text("•").layoutValue(key: ReaderMetaSeparatorKey.self, value: true)
                }
                item.lineLimit(1).fixedSize()
            }
        }
        .clipped()
    }

    private static let absoluteFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let relativeFormatter = StoryRelativeDateFormatter()
}

private struct ReaderMetaSeparatorKey: LayoutValueKey {
    static let defaultValue = false
}

/// Left-aligned wrapping layout for the byline: items keep their ideal
/// size and move to the next line when they would overflow.
struct ReaderMetaFlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 2

    /// Separators are subviews of their own, placed only when they sit
    /// between two items on one line; a separator that would start or end a
    /// line is parked off-screen (the host clips).
    private func rows(_ subviews: Subviews, maxWidth: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames = [CGRect](repeating: CGRect(x: -100_000, y: 0, width: 0, height: 0), count: subviews.count)
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        var pendingSeparator: (index: Int, size: CGSize)?
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if subview[ReaderMetaSeparatorKey.self] {
                pendingSeparator = (index, size)
                continue
            }
            let separatorWidth = pendingSeparator.map { $0.size.width + spacing } ?? 0
            if x > 0, x + separatorWidth + size.width > maxWidth {
                y += rowHeight + lineSpacing
                x = 0
                rowHeight = 0
                pendingSeparator = nil
            }
            if let separator = pendingSeparator, x > 0 {
                frames[separator.index] = CGRect(origin: CGPoint(x: x, y: y), size: separator.size)
                x += separator.size.width + spacing
                rowHeight = max(rowHeight, separator.size.height)
            }
            pendingSeparator = nil
            frames[index] = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, x - spacing)
        }
        return (frames, CGSize(width: usedWidth, height: y + rowHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(subviews, maxWidth: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = rows(subviews, maxWidth: bounds.width)
        for (subview, frame) in zip(subviews, layout.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }
}

struct ReaderTextView: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    let article: Article
    /// Stored body payloads, fetched by the parent from the content store —
    /// the model itself carries only has-flags.
    let content: ArticleContent?
    let maxWidth: CGFloat?
    let isExpanded: Bool
    let horizontalMargin: CGFloat
    /// Loading / terminal state from the parent's content pipeline.
    var loadStatus: ReaderDocumentStatus = .none
    var onScroll: ((CGFloat) -> Void)?
    var onRetry: (() -> Void)?
    var onOpenOriginal: (() -> Void)?
    @State private var contentHeight: CGFloat = 1
    /// Bumped when the hero image finishes loading; part of the scroll
    /// container's layoutKey so the document height is re-measured.
    @State private var heroImageLoadTick = 0
    /// The sanitized reader document body, rebuilt off-main when the
    /// story's markup changes (see `ReaderDocument`).
    @State private var document = ReaderDocumentSlot()
    /// Memoizes the expensive text derivation (sanitizing, paragraph splitting,
    /// garbled-content detection) so it runs only when the article's content
    /// actually changes — not on every `body` re-evaluation. Without this, any
    /// re-render (e.g. the compact-header toggle, or on a high-refresh display
    /// where scroll callbacks fire ~2x as often) re-scans the whole article on
    /// the main thread and makes scrolling stutter.
    @State private var derivedCache = DerivedContentCache()

    var body: some View {
        let derived = derivedContent()
        let htmlContent = derived.htmlContent
        let paragraphs = derived.paragraphs
        let isImageOnly = derived.isImageOnly
        Group {
            if let htmlContent, !htmlContent.isEmpty, !isImageOnly {
                // Stories with markup render as a reader document — the
                // page's own headings, lists, tables, figures, links and
                // emphasis in a WebKit page styled by the active Look. Same
                // builder and stylesheet as the iOS reader.
                ReaderDocumentWebView(
                    articleID: article.id,
                    header: ReaderDocumentHeader(
                        title: "",
                        heroURL: article.imageURL,
                        standfirst: derived.showSummary ? derived.summaryText : nil
                    ),
                    body: ReaderDocumentBody(html: document.html(for: article.id), status: loadStatus),
                    theme: ReaderDocumentTheme.current(
                        settings: settings,
                        colorScheme: colorScheme,
                        horizontalPadding: isExpanded ? max(24, horizontalMargin) : 24,
                        maxWidth: isExpanded ? 900 : (maxWidth ?? 720)
                    ),
                    onScroll: onScroll,
                    onRetry: onRetry,
                    onOpenOriginal: onOpenOriginal
                )
                .id(article.id)
            } else {
                plainTextReader(paragraphs: paragraphs, isImageOnly: isImageOnly, summaryText: derived.summaryText, showSummary: derived.showSummary)
            }
        }
        .textSelection(.enabled)
        .background(readerBackground)
        .task(id: ReaderDocumentTaskID(article: article, content: content, html: htmlContent)) {
            guard let htmlContent, !htmlContent.isEmpty else {
                document.clear()
                return
            }
            let generation = document.begin()
            let articleID = article.id
            let link = article.link
            let hero = article.imageURL
            let title = article.title
            let byline = article.author
            let fallback = ReaderDocumentTaskID.fallbackText(article: article, content: content)
            let markup = await Task.detached(priority: .userInitiated) { () -> String in
                let cleaned = ReaderDocument.sanitizedBody(from: htmlContent, baseURL: link, heroURL: hero, title: title, byline: byline)
                if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return ReaderDocument.body(fromPlainText: fallback)
                }
                // Offline image sources are rewritten here, off-main, once
                // per body instead of on every render pass.
                return OfflineImageStore.rewritingImageSources(in: cleaned)
            }.value
            document.finish(generation, articleID: articleID, html: markup)
        }
    }

    /// Stories with no markup at all (plain extracted text, or only a feed
    /// summary), and image-only posts: the AppKit-backed scroller with the
    /// hero and paragraph stack.
    private func plainTextReader(paragraphs: [String], isImageOnly: Bool, summaryText: String, showSummary: Bool) -> some View {
        GeometryReader { proxy in
            ReaderScrollContainer(
                resetID: article.id,
                // Everything that changes the content's laid-out height. The
                // measured contentHeight is included so async changes (the
                // hero image finishing loading) trigger a re-measure even
                // when the other inputs are unchanged.
                layoutKey: AnyHashable([
                    AnyHashable(article.id),
                    AnyHashable(content?.contentText?.count ?? 0),
                    AnyHashable(paragraphs.count),
                    AnyHashable(isImageOnly),
                    AnyHashable(settings.readerFontSize),
                    AnyHashable(settings.readerLineSpacing),
                    AnyHashable(settings.typeScale),
                    AnyHashable(settings.readerFontFamily),
                    AnyHashable(isExpanded),
                    AnyHashable(Int(horizontalMargin)),
                    AnyHashable(Int(contentHeight)),
                    AnyHashable(heroImageLoadTick),
                ] as [AnyHashable]),
                onScrolled: { newY, overflow in
                    // Report the offset for the compact-header gate only.
                    // Deliberately no @State writes here: this fires on every
                    // scroll frame, and mutating state per frame would re-run
                    // body (and its text derivation) on every tick.
                    //
                    // Rubber-band bounces on short articles report a
                    // transient positive offset, which would compact the
                    // header only for it to snap back — report "top" unless
                    // the content meaningfully overflows.
                    onScroll?(overflow > 120 ? max(0, newY) : 0)
                }
            ) {
                VStack(alignment: .leading, spacing: 16) {
                    if let imageURL = article.imageURL {
                        Button {
                            NotificationCenter.default.post(name: .previewReaderImage, object: imageURL)
                        } label: {
                            ReaderHeroImage(
                                url: imageURL,
                                maxWidth: maxWidth,
                                maxHeight: isImageOnly ? 500 : 360,
                                onLoaded: { heroImageLoadTick += 1 }
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Open Image") {
                                NSWorkspace.shared.open(imageURL)
                            }
                        }
                    }

                    if !isImageOnly {
                        // Only show summary if it's different from the main content
                        if showSummary {
                            Text(summaryText)
                                .font(settings.readerFont(size: settings.readerFontSize - 2, weight: .medium))
                                .foregroundStyle(.secondary)
                        }

                        if loadStatus.isLoading {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(paragraphs.isEmpty ? "Loading story" : "Excerpt · Loading full story")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .textCase(.uppercase)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                        if paragraphs.isEmpty {
                            if article.imageURL == nil, !loadStatus.isLoading {
                                Text("Loading article...")
                                    .font(settings.readerFont)
                                    .lineSpacing(settings.readerLineSpacing)
                            }
                        } else {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                                    Text(paragraph)
                                        .font(settings.readerFont)
                                        .lineSpacing(settings.readerLineSpacing)
                                        .foregroundStyle(settings.themeHeadline ?? Color.primary)
                                }
                            }
                        }
                    } else if article.link != nil {
                        Text("Tap image to view full size, or switch to Preview for more details.")
                            .font(settings.readerFont(size: settings.readerFontSize - 2, weight: .regular))
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                }
                .frame(maxWidth: isExpanded ? 900 : (maxWidth ?? .infinity), alignment: .leading)
                .padding(.horizontal, isExpanded ? max(24, horizontalMargin) : 24)
                // Keep the plain-text fallback aligned with reader documents:
                // enough breathing room below the native title/actions divider
                // without a visually detached article.
                .padding(.top, 24)
                .padding(.bottom, 24)
                .background(
                    GeometryReader { contentGeo in
                        Color.clear
                            .preference(key: ReaderContentHeightKey.self, value: contentGeo.size.height)
                    }
                )
            }
            .onPreferenceChange(ReaderContentHeightKey.self) { height in
                contentHeight = height
            }
        }
    }

    nonisolated private static func paragraphs(from text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let parts = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if parts.count > 1 {
            return parts
        }
        return text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Detects if text is empty, too short, or contains garbled/non-readable content
    nonisolated private static func isGarbledOrEmpty(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }

        // Check if text is too short to be meaningful content
        if trimmed.count < 20 { return true }

        // Count readable vs non-readable characters
        var readableCount = 0
        var totalCount = 0
        for scalar in trimmed.unicodeScalars {
            totalCount += 1
            // Letters, numbers, common punctuation, and whitespace are readable
            if scalar.properties.isAlphabetic ||
               scalar.properties.isWhitespace ||
               scalar.value >= 0x30 && scalar.value <= 0x39 || // 0-9
               scalar.value >= 0x20 && scalar.value <= 0x7E {  // Basic ASCII printable
                readableCount += 1
            }
        }

        // If less than 60% readable, consider it garbled
        let readableRatio = totalCount > 0 ? Double(readableCount) / Double(totalCount) : 0
        return readableRatio < 0.6
    }

    private var readerBackground: some View {
        let glassFactor = settings.liquidGlassEnabled ? min(settings.liquidGlassOpacity + 0.15, 1) : 1
        return Group {
            if let wash = settings.themeWash {
                wash.opacity(glassFactor)
            } else if colorScheme == .dark {
                LinearGradient(colors: [Color.black.opacity(0.2), Color.black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                    .opacity(glassFactor)
            } else {
                Color(.windowBackgroundColor)
                    .opacity(glassFactor)
            }
        }
    }

    // MARK: - Memoized content derivation

    /// Returns the derived content, recomputing the expensive parts only when the
    /// article's content actually changed. `derivedCache` is a reference type held
    /// in `@State`, so mutating it here doesn't trigger a SwiftUI invalidation —
    /// it's a pure per-view memo across `body` re-evaluations.
    private func derivedContent() -> DerivedContent {
        let key = DerivedContentKey(article: article, content: content)
        if derivedCache.key == key, let value = derivedCache.value {
            return value
        }
        let value = ReaderTextView.buildDerived(article: article, content: content)
        derivedCache.key = key
        derivedCache.value = value
        return value
    }

    /// A cheap O(1) fingerprint of the inputs to `buildDerived`. Uses content
    /// lengths (not the content itself) so it never re-scans the article just to
    /// decide whether to re-scan the article.
    nonisolated private static func buildDerived(article: Article, content: ArticleContent?) -> DerivedContent {
        let htmlContent = content?.readerHTML ?? content?.contentHTML
        let rawText = content?.contentText ?? article.summary ?? ""
        let cleanedText = rawText.sanitizingProblematicCharacters()
        let paragraphs = ReaderTextView.paragraphs(from: cleanedText)
        let isImageOnly = article.imageURL != nil && isGarbledOrEmpty(cleanedText)
        let summaryText = article.summary?.sanitizingProblematicCharacters() ?? ""
        // The standfirst only shows when the story doesn't already carry it.
        // Compared loosely (case, spacing, punctuation) and anywhere in the
        // opening: publishers like the Guardian repeat the feed summary a
        // block or two in, with different whitespace.
        func squashed(_ text: Substring) -> String {
            String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
        }
        let summaryKey = squashed(summaryText.prefix(160))
        let opening = squashed(cleanedText.prefix(2000))
        let contentIsDifferent = summaryKey.count < 20
            ? !cleanedText.hasPrefix(summaryText.prefix(100))
            : !opening.contains(summaryKey.prefix(80)) && !summaryKey.hasPrefix(opening.prefix(80))
        let showSummary = !summaryText.isEmpty && !isGarbledOrEmpty(summaryText) && contentIsDifferent
        return DerivedContent(
            htmlContent: htmlContent,
            paragraphs: paragraphs,
            isImageOnly: isImageOnly,
            summaryText: summaryText,
            showSummary: showSummary
        )
    }
}

/// Derived reader content, computed once per article (see `buildDerived`) and
/// cached so `body` doesn't re-scan the article text on every re-render.
/// Progress of the reader's full-story pipeline. Selecting another story
/// starts a new run before the cancelled one has unwound, so a run may only
/// report its end while it is still the current one.
struct ReaderPipelineRun: Equatable {
    private(set) var isRunning = false
    private(set) var outcome: FullExtractionOutcome?
    private var current = 0

    @discardableResult
    mutating func begin(running: Bool) -> Int {
        current += 1
        isRunning = running
        outcome = nil
        return current
    }

    mutating func end(_ run: Int, outcome: FullExtractionOutcome?) {
        guard run == current else { return }
        isRunning = false
        self.outcome = outcome
    }
}

/// Times how long one story is actively read. Moving to another story ends the
/// first timing and starts the next in the same step.
struct ReaderDwellTimer: Equatable {
    struct Finished: Equatable {
        let articleID: UUID
        let seconds: TimeInterval
    }

    private var articleID: UUID?
    private var startedAt: Date?

    /// Returns the timing this ended, if any. An eligible story that is
    /// already being timed keeps its start.
    mutating func update(articleID id: UUID, eligible: Bool, now: Date = Date()) -> Finished? {
        if eligible, articleID == id { return nil }
        let finished = stop(now: now)
        if eligible {
            articleID = id
            startedAt = now
        }
        return finished
    }

    mutating func stop(now: Date = Date()) -> Finished? {
        defer {
            articleID = nil
            startedAt = nil
        }
        guard let articleID, let startedAt else { return nil }
        return Finished(articleID: articleID, seconds: now.timeIntervalSince(startedAt))
    }
}

/// Everything the reader document is built from; a change rebuilds it.
struct ReaderDocumentTaskID: Equatable {
    let articleID: UUID
    let html: String?
    let fallback: String
    let imageURL: URL?
    let title: String
    let byline: String?
    let baseURL: URL?

    init(article: Article, content: ArticleContent?, html: String?) {
        articleID = article.id
        self.html = html
        fallback = Self.fallbackText(article: article, content: content)
        imageURL = article.imageURL
        title = article.title
        byline = article.author
        baseURL = article.link
    }

    /// Shown when nothing in the markup survives sanitizing.
    static func fallbackText(article: Article, content: ArticleContent?) -> String {
        content?.contentText ?? article.summary ?? ""
    }
}

/// The sanitized markup the reader document shows, tagged with its story.
/// Sanitizing runs detached and can't be cancelled, so a slow result for the
/// previous story can land after the reader has moved on: only the newest
/// request may store one, and it is only ever served to its own story.
struct ReaderDocumentSlot {
    private var articleID: UUID?
    private var html = ""
    private var generation = 0

    func html(for id: UUID) -> String { articleID == id ? html : "" }

    /// Starts a request. The current markup stays up until the result lands,
    /// so upgrading a story in place doesn't blank it.
    mutating func begin() -> Int {
        generation += 1
        return generation
    }

    mutating func finish(_ request: Int, articleID: UUID, html: String) {
        guard request == generation else { return }
        self.articleID = articleID
        self.html = html
    }

    /// The story has no markup; also abandons any request still running.
    mutating func clear() {
        generation += 1
        articleID = nil
        html = ""
    }
}

struct DerivedContent {
    var htmlContent: String?
    var paragraphs: [String]
    var isImageOnly: Bool
    var summaryText: String
    var showSummary: Bool
}

/// Reference-type box for the memoized `DerivedContent`, held in `@State` so it
/// survives `body` re-evaluations without itself triggering invalidations.
/// Everything the derived text depends on. Holds the strings themselves:
/// lengths miss a same-length edit, and comparing a string with an unchanged
/// copy of itself is a pointer check where counting it is a full scan.
struct DerivedContentKey: Equatable {
    let articleID: UUID
    let readerHTML: String?
    let contentHTML: String?
    let contentText: String?
    let summary: String?
    let imageURL: URL?

    init(article: Article, content: ArticleContent?) {
        articleID = article.id
        readerHTML = content?.readerHTML
        contentHTML = content?.contentHTML
        contentText = content?.contentText
        summary = article.summary
        imageURL = article.imageURL
    }
}

final class DerivedContentCache {
    var key: DerivedContentKey?
    var value: DerivedContent?
}

/// Remembers the header's word count, which scans the whole article and would
/// otherwise run on every store publish.
final class ReadingTimeCache {
    private var text: String?
    private var cached: Int?

    /// Minutes at 200 words each, or nil for a text with no words.
    func minutes(for text: String) -> Int? {
        if self.text == text { return cached }
        let words = text.split { $0.isWhitespace || $0.isNewline }.count
        self.text = text
        cached = words > 0 ? max(1, Int(round(Double(words) / 200.0))) : nil
        return cached
    }
}

/// Article hero image with a rounded-corner mask that's stable across the
/// placeholder → loaded transition.
///
/// Flicker-free across story-to-story navigation, which reuses this view's
/// identity (the reader isn't re-identified per article):
/// - `body` reads the prefetcher's cache synchronously, keyed by the *current*
///   URL — a cached image renders in the very first frame with no placeholder
///   flash and no animation, and a stale bitmap from the previous article can
///   never linger while the next one loads.
/// - The image renders scaled-to-fit at its ORIGINAL aspect ratio, capped
///   at `maxHeight` — never cropped, and the displayed shape never depends
///   on the column width. For cached images — the common case, thanks to
///   adjacent-story prefetch — the bitmap (and so the final layout) is
///   known synchronously, so the first frame is the final frame.
/// - A genuinely async load reserves a 16:9 placeholder and snaps to the
///   real shape instantly on arrival — never animated, so there is no zoom
///   or easing, just one reflow for the rare uncached story.
private struct ReaderHeroImage: View {
    let url: URL
    let maxWidth: CGFloat?
    let maxHeight: CGFloat
    /// Fired once the real image is on screen — its height differs from the
    /// placeholder's, and the scroll container must re-measure the document.
    var onLoaded: (() -> Void)? = nil
    /// The async-load result, tagged with the URL it belongs to. Also pins the
    /// bitmap of the on-screen article against NSCache eviction. `body` prefers
    /// the shared cache (so navigating back to an already-warmed story is a
    /// synchronous first-frame hit) and falls back to this.
    @State private var asyncLoaded: (url: URL, image: NSImage)?

    private static let cornerRadius: CGFloat = 14
    private static let decodeDimension: CGFloat = 1400
    /// Aspect ratio the placeholder reserves when the image's true shape
    /// isn't known yet (see `placeholderAspect`).
    private static let fallbackPlaceholderAspect: CGFloat = 16.0 / 9.0

    private func displayedImage() -> NSImage? {
        // Any decoded variant works: a 400px card thumbnail has the final
        // geometry, so showing it (briefly soft) while the 1400px decode runs
        // means the layout is right from the first frame.
        if let cached = ImagePrefetcher.shared.imageAtAnyDimension(for: url, preferred: Self.decodeDimension) {
            return cached
        }
        if let asyncLoaded, asyncLoaded.url == url {
            return asyncLoaded.image
        }
        return nil
    }

    /// The shape the placeholder reserves. If this URL has ever been decoded
    /// (any size, any launch) the prefetcher knows its true ratio and the
    /// eventual image causes no reflow at all; 16:9 is only the cold-start
    /// guess for a never-before-seen image.
    private var placeholderAspect: CGFloat {
        ImagePrefetcher.shared.aspectRatio(for: url) ?? Self.fallbackPlaceholderAspect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius)
        // scaledToFit: the whole photo, at its own aspect ratio, at every
        // column width. (A fill-and-crop aspect box was tried and rejected:
        // inside a vertical scroller its height derives from the column
        // width before the maxHeight cap clips it, so how much of the photo
        // survived depended on how wide the pane was.)
        Group {
            if let image = displayedImage() {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(shape)
            } else {
                shape.fill(Color.gray.opacity(0.2))
                    .aspectRatio(placeholderAspect, contentMode: .fit)
            }
        }
        .frame(maxWidth: maxWidth ?? .infinity)
        .frame(maxHeight: maxHeight)
        .clipShape(shape)
        .task(id: url) {
            let requested = url
            if let cached = ImagePrefetcher.shared.image(for: requested, maxDimension: Self.decodeDimension) {
                // Already rendered synchronously by body — just pin the bitmap
                // (see `asyncLoaded`), with animation explicitly suppressed so
                // the no-op state write can't inherit an ambient transaction.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    asyncLoaded = (requested, cached)
                }
                return
            }
            let loaded = await ImagePrefetcher.shared.loadImage(for: requested, maxDimension: Self.decodeDimension)
            guard let loaded, !Task.isCancelled, requested == url else { return }
            // Deliberately unanimated: an eased size change reads as a zoom,
            // which the owner explicitly rejected. Snap once and be still.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                asyncLoaded = (requested, loaded)
            }
            onLoaded?()
        }
    }
}

private struct ReaderContentHeightKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: CGFloat = 1
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Reader Scroll Support

/// Points scrolled per line unit of a non-precise (mouse wheel) event.
/// AppKit's default line scroll (~19pt) makes a wheel notch feel sluggish
/// next to trackpad scrolling; 30pt/line ≈ 90pt per standard 3-line notch.
let readerPointsPerWheelLine: CGFloat = 30

/// AppKit-backed vertical scroller for the article body.
///
/// SwiftUI's `ScrollView` can lose or cancel precise trackpad wheel streams when
/// the surrounding view relayouts during the same gesture (the compacting reader
/// header is one such relayout). `NSScrollView` handles scrollbar dragging,
/// mouse wheels, and precise trackpad deltas through the same AppKit path, while
/// `NSHostingView` keeps the article content in SwiftUI.
private struct ReaderScrollContainer<Content: View>: NSViewRepresentable {
    let resetID: UUID
    /// Changes whenever anything that affects the content's laid-out height
    /// changes (article, chunk count, fonts, measured content height…). The
    /// coordinator re-measures the document height when it changes.
    let layoutKey: AnyHashable
    /// (offset, scrollableOverflow). Overflow comes from AppKit's own
    /// document/clip geometry rather than SwiftUI-side measurements — the
    /// compact-header gate depends on it, and a stale SwiftUI measurement
    /// used to silently disable compacting for a whole story.
    var onScrolled: ((CGFloat, CGFloat) -> Void)?
    var onViewportChanged: ((CGFloat) -> Void)?
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ReaderNSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        // Overlay scrollers: hidden until actively scrolling, floating over
        // content (matches the app-wide hidden-by-default scrollbar policy).
        scrollView.scrollerStyle = .overlay
        scrollView.usesPredominantAxisScrolling = true
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none

        // Manual document sizing via NSHostingController.sizeThatFits.
        //
        // The previous approach constrained an NSHostingView's edges and let
        // Auto Layout take its height from intrinsicContentSize — but that is
        // SwiftUI's IDEAL size, measured at unconstrained width. At narrow
        // pane widths the ideal height is far shorter than the height the
        // text actually needs once wrapped, so the document came up short and
        // SwiftUI compressed the article into it: every paragraph truncated
        // with an ellipsis and the tail of the story got no height at all.
        // Measuring height *for the actual width* is the only correct sizing.
        let controller = NSHostingController(rootView: content())
        let hostingView = controller.view
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        scrollView.documentView = hostingView
        context.coordinator.hostingController = controller
        context.coordinator.resetID = resetID
        context.coordinator.onScrolled = onScrolled
        context.coordinator.onViewportChanged = onViewportChanged

        context.coordinator.attach(to: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.hostingController?.rootView = content()
        context.coordinator.onScrolled = onScrolled
        context.coordinator.onViewportChanged = onViewportChanged
        context.coordinator.measureIfNeeded(layoutKey: layoutKey, in: scrollView)

        if context.coordinator.resetID != resetID {
            context.coordinator.resetID = resetID
            // New article: the header re-expands, so the expanded-viewport
            // baseline must re-learn (see minClipHeight).
            context.coordinator.minClipHeight = .greatestFiniteMagnitude
            context.coordinator.scrollToTop(in: scrollView)
        }

        // Only schedule a viewport/offset report when the values could actually
        // have changed. updateNSView runs on every upstream SwiftUI update
        // (font size, theme, header compaction…) — unconditionally dispatching
        // here fed each render's report back into the compact-header logic,
        // wasted GCD hops, and on slow machines amplified render churn.
        DispatchQueue.main.async { [weak scrollView, weak coordinator = context.coordinator] in
            guard let scrollView else { return }
            coordinator?.reportViewportAndOffsetIfChanged(from: scrollView)
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    @MainActor
    final class Coordinator {
        var resetID: UUID?
        var onScrolled: ((CGFloat, CGFloat) -> Void)?
        var onViewportChanged: ((CGFloat) -> Void)?
        var hostingController: NSHostingController<Content>?
        private weak var scrollView: NSScrollView?
        private var boundsObserver: NSObjectProtocol?
        private var frameObserver: NSObjectProtocol?
        private var keyboardObserver: NSObjectProtocol?
        private var focusObserver: NSObjectProtocol?
        private var lastLayoutKey: AnyHashable?
        private var lastMeasuredWidth: CGFloat = 0
        private var measureScheduled = false

        func attach(to scrollView: NSScrollView) {
            self.scrollView = scrollView
            observeBounds(in: scrollView)
            observeFrame(in: scrollView)
            observeKeyboardScroll()
            DispatchQueue.main.async { [weak self, weak scrollView] in
                guard let self, let scrollView else { return }
                self.measureNow(in: scrollView)
                self.reportViewportAndOffset(from: scrollView)
            }
        }

        /// Re-measure when the layout inputs or the pane width changed.
        /// Coalesced to one measurement per run-loop pass: sizeThatFits is a
        /// full text layout of the article, so it must not run once per
        /// upstream SwiftUI update.
        func measureIfNeeded(layoutKey: AnyHashable, in scrollView: NSScrollView) {
            let width = scrollView.contentView.bounds.width
            guard layoutKey != lastLayoutKey || width != lastMeasuredWidth else { return }
            lastLayoutKey = layoutKey
            scheduleMeasure()
        }

        private func scheduleMeasure() {
            guard !measureScheduled else { return }
            measureScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.measureScheduled = false
                if let scrollView = self.scrollView { self.measureNow(in: scrollView) }
            }
        }

        /// Size the document view to the content's height AT THE CURRENT
        /// WIDTH. sizeThatFits proposes (width, unbounded), so wrapped text
        /// reports its full height — the document can never come up short and
        /// force SwiftUI to truncate paragraphs to fit.
        func measureNow(in scrollView: NSScrollView) {
            guard let controller = hostingController else { return }
            let clip = scrollView.contentView
            let width = clip.bounds.width
            guard width > 0 else { return }
            let size = controller.sizeThatFits(
                in: NSSize(width: width, height: .greatestFiniteMagnitude))
            lastMeasuredWidth = width
            let newFrame = NSRect(x: 0, y: 0, width: width, height: ceil(size.height))
            if controller.view.frame != newFrame {
                controller.view.frame = newFrame
                // Content got shorter than the current scroll position allows:
                // clamp back into range so the view isn't stuck past the end.
                let maxY = max(-clip.contentInsets.top,
                               newFrame.height - clip.bounds.height + clip.contentInsets.bottom)
                if clip.bounds.origin.y > maxY {
                    clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: maxY))
                    scrollView.reflectScrolledClipView(clip)
                }
            }
        }

        /// Pane/window resizes change the clip width — re-measure so text
        /// re-wraps into the right height instead of truncating.
        private func observeFrame(in scrollView: NSScrollView) {
            if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
            let clip = scrollView.contentView
            clip.postsFrameChangedNotifications = true
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: clip,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let scrollView = self.scrollView else { return }
                    if scrollView.contentView.bounds.width != self.lastMeasuredWidth {
                        self.scheduleMeasure()
                    }
                }
            }
        }

        func scrollToTop(in scrollView: NSScrollView) {
            let clip = scrollView.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: 0))
            scrollView.reflectScrolledClipView(clip)
            reportViewportAndOffset(from: scrollView)
        }

        private var lastReportedOffset: CGFloat = -1
        private var lastReportedViewport: CGFloat = -1
        /// Smallest clip height seen for the current article — its height
        /// with the header fully expanded. Overflow is measured against this,
        /// not the live clip: compacting grows the clip, and a gate based on
        /// the live value can flip below its own threshold and drive an
        /// expand/compact loop on barely-overflowing articles. Reset per
        /// article alongside resetID.
        var minClipHeight: CGFloat = .greatestFiniteMagnitude

        func reportViewportAndOffset(from scrollView: NSScrollView) {
            let clip = scrollView.contentView
            lastReportedViewport = clip.bounds.height
            lastReportedOffset = max(0, clip.bounds.origin.y)
            minClipHeight = min(minClipHeight, clip.bounds.height)
            let overflow = max(0, (scrollView.documentView?.frame.height ?? 0) - minClipHeight)
            onViewportChanged?(lastReportedViewport)
            onScrolled?(lastReportedOffset, overflow)
        }

        /// Skip the callbacks when neither value moved since the last report —
        /// used by updateNSView, which fires on every SwiftUI update.
        func reportViewportAndOffsetIfChanged(from scrollView: NSScrollView) {
            let clip = scrollView.contentView
            let viewport = clip.bounds.height
            let offset = max(0, clip.bounds.origin.y)
            guard viewport != lastReportedViewport || offset != lastReportedOffset else { return }
            reportViewportAndOffset(from: scrollView)
        }

        private func observeBounds(in scrollView: NSScrollView) {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clip,
                queue: .main
            ) { [weak self, weak scrollView] _ in
                MainActor.assumeIsolated {
                    guard let self, let scrollView else { return }
                    self.reportViewportAndOffset(from: scrollView)
                }
            }
        }

        private func observeKeyboardScroll() {
            guard keyboardObserver == nil else { return }
            keyboardObserver = NotificationCenter.default.addObserver(
                forName: .scrollReader,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let direction = (note.userInfo?["direction"] as? Int) ?? 1
                let unit = ReaderScrollUnit(userInfo: note.userInfo)
                MainActor.assumeIsolated {
                    guard let self,
                          let scrollView = self.scrollView as? ReaderNSScrollView else { return }
                    scrollView.keyboardScroll(direction: direction, unit: unit)
                    self.reportViewportAndOffset(from: scrollView)
                }
            }
            focusObserver = NotificationCenter.default.addObserver(
                forName: .focusReaderPane,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let window = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let scrollView = self?.scrollView else { return }
                    ReaderKeyboardFocus.takeFocus(scrollView, requestedFor: window)
                }
            }
        }

        func invalidate() {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
            boundsObserver = nil
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
            }
            frameObserver = nil
            if let keyboardObserver {
                NotificationCenter.default.removeObserver(keyboardObserver)
            }
            keyboardObserver = nil
            if let focusObserver {
                NotificationCenter.default.removeObserver(focusObserver)
            }
            focusObserver = nil
        }
    }

    /// Takes first responder when keyboard focus moves into the reader pane
    /// (right arrow from the article list) and scrolls the story for the
    /// standard reading keys. Other keys continue up the responder chain.
    private final class ReaderNSScrollView: NSScrollView, ReaderKeyboardScrollTarget {
        override var acceptsFirstResponder: Bool { true }

        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            let shift = event.modifierFlags.contains(.shift)
            switch event.keyCode {
            case 125: keyboardScroll(direction: 1, unit: .line)        // down arrow
            case 126: keyboardScroll(direction: -1, unit: .line)       // up arrow
            case 49: keyboardScroll(direction: shift ? -1 : 1, unit: .page) // space
            case 121: keyboardScroll(direction: 1, unit: .page)        // page down
            case 116: keyboardScroll(direction: -1, unit: .page)       // page up
            case 119: keyboardScroll(direction: 1, unit: .document)    // end
            case 115: keyboardScroll(direction: -1, unit: .document)   // home
            default: super.keyDown(with: event)
            }
        }

        /// Animated keyboard scroll, clamped like the wheel path.
        func keyboardScroll(direction: Int, unit: ReaderScrollUnit) {
            guard let documentView else { return }
            let clip = contentView
            let current = clip.bounds.origin
            let minY = -contentInsets.top
            let maxY = max(minY, documentView.frame.height - clip.bounds.height + contentInsets.bottom)
            let delta = CGFloat(direction) * unit.distance(viewportHeight: clip.bounds.height)
            let newY = min(max(current.y + delta, minY), maxY)
            guard newY != current.y else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                clip.setBoundsOrigin(NSPoint(x: current.x, y: newY))
                reflectScrolledClipView(clip)
            }
        }

        override func scrollWheel(with event: NSEvent) {
            guard event.hasPreciseScrollingDeltas else {
                let delta = event.scrollingDeltaY
                guard delta != 0 else { return }
                scrollVertically(by: -delta * readerPointsPerWheelLine)
                return
            }

            // Apply precise trackpad deltas directly to the clip view instead
            // of routing them through NSScrollView's wheel machinery. On some
            // hardware (MacBook Neo) super.scrollWheel applied *zero* points
            // of every precise delta — the constant SwiftUI relayout of the
            // hosted content kept cancelling the queued wheel scroll — while
            // direct clip positioning (scrollbar drag, keyboard nav) always
            // worked. Deltas here are already in points, momentum events
            // included, so 1:1 application matches system scrolling feel.
            let delta = event.scrollingDeltaY
            if event.momentumPhase != [] {
            }
            guard delta != 0 else { return }

            let beforeY = contentView.bounds.origin.y
            scrollVertically(by: -delta)
            let appliedDelta = contentView.bounds.origin.y - beforeY
            if appliedDelta == 0 {
            }
        }

        private func scrollVertically(by delta: CGFloat) {
            guard let documentView else { return }
            let clip = contentView
            let current = clip.bounds.origin
            // Same inset-aware clamp as TrackpadScrollFix: the resting top of
            // an inset scroll view is -contentInsets.top, not 0.
            let minY = -contentInsets.top
            let maxY = max(minY, documentView.frame.height - clip.bounds.height + contentInsets.bottom)
            let newY = min(max(current.y + delta, minY), maxY)
            guard newY != current.y else { return }
            clip.scroll(to: NSPoint(x: current.x, y: newY))
            reflectScrolledClipView(clip)
        }
    }
}

/// Replaces the WebView in Preview mode when a site is known not to render inside
/// `WKWebView` (currently: Reddit, which sits behind Cloudflare's bot check). Gives
/// the user a clear explanation plus a one-click open-in-browser action so they're
/// not staring at a blank pane wondering whether it's still loading.
struct UnavailablePreviewView: View {
    let title: String
    let message: String
    let link: URL?
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(.secondary)
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            if let link {
                Button {
                    openURL(link)
                } label: {
                    Label("Open in Browser", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}


/// Label style for the reader's action row: the icon sits in a fixed square
/// box (so SF Symbols with different aspect ratios, e.g. the taller share
/// glyph, can't change the row height or shift the title) and both parts are
/// centered on one line, giving every title the same baseline.
struct ReaderActionLabelStyle: LabelStyle {
    let iconBox: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 5) {
            configuration.icon
                .frame(width: iconBox, height: iconBox, alignment: .center)
            configuration.title
                .lineLimit(1)
                .fixedSize()
        }
    }
}
