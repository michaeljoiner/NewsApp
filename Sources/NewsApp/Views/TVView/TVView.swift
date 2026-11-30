import SwiftUI

/// Tracks whether the TV overlay's article reader modal is on screen. The
/// main window's key monitor needs to know so ESC closes just the modal
/// (not the whole TV view) and arrows scroll the reader instead of driving
/// the rundown.
@MainActor
enum TVReaderPresence {
    static var count = 0
    static var isActive: Bool { count > 0 }
}

/// TV View - CNN/BBC/PBS NewsHour style news presentation
struct TVView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var uiState: UIStateStore
    @EnvironmentObject private var settings: SettingsStore
    @Binding var isPresented: Bool

    @StateObject private var viewModel = TVViewModel()
    @State private var showControls = false
    @State private var controlsTimer: Timer?
    /// When the hide timer was last restarted. A reference box so hover
    /// bookkeeping never re-renders the view.
    @State private var controlsKick = ControlsKickClock()
    @State private var showArticleReader = false
    @State private var resumePlaybackAfterReader = false
    /// Built once and rebuilt only when the pool changes. Computing this in
    /// `body` ran HTML-stripping regexes over two dozen summaries on every
    /// re-evaluation, which starved the marquee of frames while the view
    /// settled after launch.
    @State private var tickerItems: [TVTickerItem] = []
    /// True when the small-scope fallback (rundown minus current story)
    /// built the items; only then does a story change alter the crawl.
    @State private var tickerUsesFallback = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Background
                Color.black
                    .ignoresSafeArea()

                if viewModel.articles.isEmpty {
                    emptyState
                } else {
                    // Main story display
                    storyView(geometry: geometry)

                    // Lower third at bottom with title-safe margins
                    VStack {
                        Spacer()

                        if let article = viewModel.currentArticle {
                            LowerThirdView(
                                article: article,
                                source: feedStore.feedName(for: article.feedID) ?? "News",
                                category: feedStore.feedCategory(for: article.feedID),
                                faviconURL: feedStore.feeds.first(where: { $0.id == article.feedID })?.iconURL,
                                accentColor: feedAccentColor(for: article.feedID),
                                isVisible: viewModel.showLowerThird,
                                bottomInset: bottomClusterHeight,
                                onOpenReader: { openCurrentArticleReader() }
                            )
                        }
                    }

                    // Persistent bottom cluster: rundown progress riding on top
                    // of the headline ticker. Unlike the lower third this never
                    // animates out between stories — a real channel's ticker
                    // keeps rolling through graphics wipes.
                    VStack(spacing: 0) {
                        Spacer()

                        if settings.tvShowProgress {
                            TVRundownProgressStrip(
                                playback: viewModel,
                                totalStories: viewModel.articles.count,
                                currentIndex: viewModel.currentIndex,
                                onSelectStory: { index in
                                    viewModel.jump(to: index)
                                    showControlsTemporarily()
                                }
                            )
                            .padding(.horizontal, 10)
                            .padding(.bottom, 8)
                        }

                        if tickerVisible, viewModel.currentArticle != nil {
                            TVTickerView(
                                items: tickerItems,
                                isPaused: showArticleReader,
                                onSelect: { openArticleReader(articleID: $0) }
                            )
                        }
                    }

                    // Control bar (shows on mouse movement)
                    if showControls {
                        TVControlBar(
                            isPlaying: viewModel.isPlaying,
                            currentIndex: viewModel.currentIndex,
                            totalStories: viewModel.articles.count,
                            storyDurationSeconds: settings.tvStoryDuration,
                            onPlayPause: { viewModel.togglePlayPause() },
                            onPrevious: { viewModel.previousStory() },
                            onNext: { viewModel.nextStory() },
                            onSetStoryDuration: { settings.tvStoryDuration = $0 },
                            onClose: { isPresented = false }
                        )
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }

                if showArticleReader {
                    readerOverlay(geometry: geometry)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .onAppear {
                setupView()
            }
            // A cold large corpus sorts off-main; if this view appeared before
            // the first build landed, `setupView` snapshotted an empty list.
            // Re-pull when the store announces the first fill.
            .onChange(of: feedStore.sortedListsPrimedVersion) { _, _ in
                if viewModel.articles.isEmpty {
                    setupView()
                } else {
                    rebuildTickerItems()
                }
            }
            // The rundown is replaced when playback wraps; the crawl's
            // exclusion set is stale until rebuilt against the new list.
            .onChange(of: viewModel.articles.map(\.id)) { _, _ in
                rebuildTickerItems()
            }
            // Only the small-scope fallback keys the crawl off the current
            // story; the wider pool is deliberately stable across changes.
            .onChange(of: viewModel.currentIndex) { _, _ in
                if tickerUsesFallback {
                    rebuildTickerItems()
                }
            }
            .onChange(of: settings.tvStoryDuration) { _, newValue in
                viewModel.updateStoryDuration(seconds: newValue)
            }
            .onDisappear {
                viewModel.stop()
                controlsTimer?.invalidate()
            }
            .onContinuousHover { phase in
                // Fires on every mouse move. While the controls are already
                // up, restart the hide timer at most every half second rather
                // than rebuilding it per event.
                if case .active = phase {
                    if showControls, Date().timeIntervalSince(controlsKick.last) < 0.5 { return }
                    showControlsTemporarily()
                }
            }
            // Transport keys arrive from the main window's key monitor. The
            // old .focusable()/.onKeyPress pair only worked when this view
            // happened to hold focus, and its NSResponder wrapper absorbs
            // scroll-wheel events meant for the reader modal on macOS 26.
            .onReceive(NotificationCenter.default.publisher(for: .tvPlayPause)) { _ in
                guard !showArticleReader else { return }
                viewModel.togglePlayPause()
                showControlsTemporarily()
            }
            .onReceive(NotificationCenter.default.publisher(for: .tvNextStory)) { _ in
                guard !showArticleReader else { return }
                viewModel.nextStory()
                showControlsTemporarily()
            }
            .onReceive(NotificationCenter.default.publisher(for: .tvPreviousStory)) { _ in
                guard !showArticleReader else { return }
                viewModel.previousStory()
                showControlsTemporarily()
            }
            .onReceive(NotificationCenter.default.publisher(for: .closeTVReader)) { _ in
                if showArticleReader {
                    closeArticleReader()
                }
            }
        }
        .preferredColorScheme(.dark) // TV view always dark for cinematic feel
    }

    private func readerOverlay(geometry: GeometryProxy) -> some View {
        let modalWidth = min(max(geometry.size.width * 0.78, 720), 1220)
        let modalHeight = min(max(geometry.size.height * 0.82, 520), geometry.size.height - 72)

        return ZStack {
            Color.black.opacity(0.68)
                .ignoresSafeArea()
                .onTapGesture { closeArticleReader() }

            ReaderView(
                onClose: { closeArticleReader() }
            )
            .environmentObject(feedStore)
            .environmentObject(uiState)
            .environmentObject(settings)
            .frame(width: modalWidth, height: modalHeight)
            .background(Color(nsColor: .windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.55), radius: 44, y: 16)
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
        .onAppear { TVReaderPresence.count += 1 }
        .onDisappear { TVReaderPresence.count -= 1 }
    }

    // MARK: - Story View

    @ViewBuilder
    private func storyView(geometry: GeometryProxy) -> some View {
        if let article = viewModel.currentArticle {
            ZStack {
                // Image with Ken Burns effect - full screen, no heavy overlays
                KenBurnsImage(
                    article: article,
                    effect: viewModel.currentEffect,
                    duration: Double(settings.tvStoryDuration),
                    enabled: settings.tvKenBurnsEnabled,
                    geometry: geometry
                )
                .id(article.id) // Force recreation on article change
                // Directed cut: the incoming picture settles from a slight
                // over-zoom while the old one fades — reads as a deliberate
                // take change rather than a plain dissolve.
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 1.045)),
                    removal: .opacity
                ))

                // Subtle vignette for cinematic feel (doesn't obscure image)
                RadialGradient(
                    colors: [Color.clear, Color.black.opacity(0.3)],
                    center: .center,
                    startRadius: geometry.size.width * 0.3,
                    endRadius: geometry.size.width * 0.8
                )
                .allowsHitTesting(false)
            }
            .transition(.opacity)
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 20) {
            Image(systemName: "tv")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)

            Text("Nothing to Broadcast")
                .font(.title2)
                .foregroundStyle(.secondary)

            Text("This view has no stories yet. Pick a feed or refresh, then come back.")
                .font(.subheadline)
                .foregroundStyle(.tertiary)

            Button("Close") {
                isPresented = false
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Bottom Cluster

    /// One story on loop has nothing else to run in the ticker.
    private var tickerVisible: Bool {
        viewModel.articles.count > 1
    }

    /// How much vertical room the persistent bottom cluster occupies, so the
    /// lower third can sit clear of it.
    private var bottomClusterHeight: CGFloat {
        (tickerVisible ? TVTickerView.barHeight : 0) + (settings.tvShowProgress ? 11 : 0)
    }

    /// The crawl deliberately covers a WIDER pool than the rundown: stories
    /// from the same scope that didn't make the on-screen cut (including
    /// imageless ones, which can never be Ken Burns stories) — otherwise the
    /// ticker just repeats what the big screen is about to show. Excluding
    /// the whole rundown also keeps the run stable across story changes, so
    /// the marquee never visibly reshuffles mid-scroll. Small scopes fall
    /// back to rundown-minus-current rather than an empty bar.
    private func rebuildTickerItems() {
        let rundownIDs = Set(viewModel.articles.map(\.id))
        let wider = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
            .lazy
            .filter { !rundownIDs.contains($0.id) }
            .prefix(24)
            .map(tickerItem(for:))
        if wider.count >= 4 {
            tickerItems = Array(wider)
            tickerUsesFallback = false
            return
        }
        tickerUsesFallback = true
        guard let currentID = viewModel.currentArticle?.id else {
            tickerItems = Array(wider)
            return
        }
        tickerItems = viewModel.articles
            .filter { $0.id != currentID }
            .prefix(16)
            .map(tickerItem(for:))
    }

    private func tickerItem(for article: Article) -> TVTickerItem {
        TVTickerItem(
            id: article.id,
            title: article.title,
            detail: Self.tickerDetail(summary: article.summary, title: article.title)
        )
    }

    /// First sentence of the story summary, cleaned of markup, for the crawl.
    /// Returns nil when the summary is empty or just restates the headline,
    /// so those entries fall back to headline-only.
    static func tickerDetail(summary: String?, title: String) -> String? {
        guard let summary, !summary.isEmpty else { return nil }
        // Some feeds ship the whole story as the "summary"; only the first
        // sentence can ever appear in the crawl, so don't regex-clean
        // kilobytes of HTML to find it.
        let cleaned = String(summary.prefix(1200))
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&hellip;", with: "...")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // Take the first sentence, ignoring terminators inside the first few
        // characters (initials, "U.S.", numbered leads).
        var sentence = cleaned
        for (offset, char) in cleaned.enumerated() where offset > 20 {
            if char == "." || char == "!" || char == "?" {
                sentence = String(cleaned.prefix(offset + 1))
                break
            }
        }

        // A one-line crawl entry shouldn't run a paragraph long.
        if sentence.count > 180 {
            sentence = String(sentence.prefix(177)).trimmingCharacters(in: .whitespaces) + "..."
        }

        // Many feeds put the headline verbatim at the top of the summary;
        // repeating it right after the uppercased title reads broken.
        let normalizedSentence = sentence.lowercased().trimmingCharacters(in: .punctuationCharacters)
        let normalizedTitle = title.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if normalizedSentence == normalizedTitle
            || normalizedSentence.hasPrefix(normalizedTitle)
            || normalizedTitle.hasPrefix(normalizedSentence) {
            return nil
        }

        return sentence
    }

    // MARK: - Helpers

    private func setupView() {
        viewModel.configure(
            articles: buildRundown(),
            storyDuration: settings.tvStoryDuration,
            autoplay: settings.tvAutoplay
        )
        // When the rundown loops, rebuild it so an hour-long session picks up
        // stories that arrived after the overlay opened.
        viewModel.refreshRundown = { [weak feedStore] in
            guard let feedStore else { return [] }
            return TVStorySelection.rundown(
                from: feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
            )
        }
        viewModel.start()
        rebuildTickerItems()

        // Initial controls show
        showControlsTemporarily()
    }

    private func buildRundown() -> [Article] {
        TVStorySelection.rundown(
            from: feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
        )
    }

    private func openCurrentArticleReader() {
        guard let article = viewModel.currentArticle else { return }
        openArticleReader(articleID: article.id)
    }

    private func openArticleReader(articleID: UUID) {
        uiState.selectedArticleID = articleID
        resumePlaybackAfterReader = viewModel.isPlaying
        viewModel.pause()
        withAnimation(.easeOut(duration: 0.18)) {
            showArticleReader = true
            showControls = false
        }
    }

    private func closeArticleReader() {
        withAnimation(.easeOut(duration: 0.16)) {
            showArticleReader = false
        }
        if resumePlaybackAfterReader {
            viewModel.resume()
        }
        resumePlaybackAfterReader = false
    }

    private func showControlsTemporarily() {
        controlsKick.last = Date()
        if !showControls {
            withAnimation(.easeInOut(duration: 0.2)) {
                showControls = true
            }
        }

        controlsTimer?.invalidate()
        controlsTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [self] _ in
            Task { @MainActor in
                withAnimation(.easeInOut(duration: 0.3)) {
                    showControls = false
                }
            }
        }
    }

    private func feedAccentColor(for feedID: UUID) -> Color {
        // Deterministic per feed so a source keeps its color across launches.
        Color(hue: TVStorySelection.stableHue(for: feedID), saturation: 0.7, brightness: 0.8)
    }
}

// MARK: - TV View Model

/// Owns the rundown and the playback clock. Published state is low-frequency
/// only (story changes, play/pause); per-frame progress is derived from the
/// clock anchor by the progress bar's TimelineView leaf, so nothing in the
/// wide TV tree re-evaluates on a timer tick.
@MainActor
final class TVViewModel: ObservableObject {
    @Published var articles: [Article] = []
    @Published var currentIndex = 0
    @Published var isPlaying = false
    @Published var showLowerThird = false
    @Published var currentEffect: KenBurnsEffect = .zoomIn

    /// Rebuilds the rundown when playback wraps past the last story.
    var refreshRundown: (() -> [Article])?

    private var storyDuration: TimeInterval = 20
    private var autoplay = true

    // Playback clock: progress is (elapsedBeforePause + now - storyStartedAt)
    // / storyDuration. Not published — the progress bar samples it per frame.
    private var storyStartedAt: Date?
    private var elapsedBeforePause: TimeInterval = 0

    /// Single-shot timer that advances to the next story; no 50ms progress
    /// ticker exists anymore.
    private var advanceTimer: Timer?
    /// The in-flight story transition; replaced (cancelled) when the user
    /// skips again before it finishes, so rapid skipping can't stack delayed
    /// blocks that fight over state.
    private var transitionTask: Task<Void, Never>?

    /// How many upcoming story images to warm. Two covers the default 20s
    /// cadence with slow feeds; more would just churn the shared cache.
    private let prefetchDepth = 3

    var currentArticle: Article? {
        guard currentIndex >= 0 && currentIndex < articles.count else { return nil }
        return articles[currentIndex]
    }

    func configure(articles: [Article], storyDuration: Int, autoplay: Bool) {
        self.articles = articles
        self.storyDuration = TimeInterval(max(storyDuration, 1))
        self.autoplay = autoplay
        self.currentIndex = 0
        self.currentEffect = selectEffect(for: 0)
    }

    func start() {
        guard !articles.isEmpty else { return }
        isPlaying = autoplay
        showLowerThird = false
        beginStoryClock()
        prefetchUpcomingImages()

        // Animate in lower third after short delay
        transitionTask?.cancel()
        transitionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.4)) {
                self.showLowerThird = true
            }
        }
    }

    func stop() {
        advanceTimer?.invalidate()
        advanceTimer = nil
        transitionTask?.cancel()
        transitionTask = nil
        storyStartedAt = nil
        elapsedBeforePause = 0
        isPlaying = false
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        guard isPlaying else { return }
        if let start = storyStartedAt {
            elapsedBeforePause += Date().timeIntervalSince(start)
        }
        storyStartedAt = nil
        advanceTimer?.invalidate()
        advanceTimer = nil
        isPlaying = false
    }

    func resume() {
        guard !articles.isEmpty, !isPlaying else { return }
        isPlaying = true
        storyStartedAt = Date()
        scheduleAdvance()
    }

    func nextStory() {
        guard !articles.isEmpty else { return }
        let next = currentIndex + 1
        if next < articles.count {
            transition(to: next)
            return
        }
        // Wrapping: refresh the rundown so new stories join the loop. Keep
        // the old list if the rebuild comes back empty (mid-refresh store).
        if let updated = refreshRundown?(), !updated.isEmpty {
            articles = updated
        }
        transition(to: 0)
    }

    func previousStory() {
        guard !articles.isEmpty else { return }
        let newIndex = currentIndex > 0 ? currentIndex - 1 : articles.count - 1
        transition(to: newIndex)
    }

    /// Jump straight to a story (progress-bar segment click).
    func jump(to index: Int) {
        guard index >= 0, index < articles.count, index != currentIndex else { return }
        transition(to: index)
    }

    /// The story-duration setting changed mid-session: keep the current
    /// story's elapsed time and re-anchor the advance around the new length.
    func updateStoryDuration(seconds: Int) {
        storyDuration = TimeInterval(max(seconds, 1))
        if isPlaying {
            scheduleAdvance()
        }
    }

    /// Fraction of the current story elapsed at `date`. Sampled by the
    /// progress bar's TimelineView; deliberately not @Published.
    func progress(at date: Date) -> Double {
        guard storyDuration > 0 else { return 0 }
        var elapsed = elapsedBeforePause
        if let start = storyStartedAt {
            elapsed += date.timeIntervalSince(start)
        }
        return min(max(elapsed / storyDuration, 0), 1)
    }

    // MARK: - Internals

    private func transition(to index: Int) {
        transitionTask?.cancel()
        advanceTimer?.invalidate()
        advanceTimer = nil

        transitionTask = Task { [weak self] in
            guard let self else { return }
            // Hide lower third
            withAnimation(.easeIn(duration: 0.2)) {
                self.showLowerThird = false
            }

            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }

            withAnimation(.easeInOut(duration: 0.5)) {
                self.currentIndex = index
                self.currentEffect = self.selectEffect(for: index)
            }
            self.beginStoryClock()
            self.prefetchUpcomingImages()

            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }

            withAnimation(.easeOut(duration: 0.4)) {
                self.showLowerThird = true
            }
        }
    }

    /// Reset the clock for the story now on screen and, if playing, schedule
    /// its advance.
    private func beginStoryClock() {
        elapsedBeforePause = 0
        storyStartedAt = isPlaying ? Date() : nil
        if isPlaying {
            scheduleAdvance()
        }
    }

    private func scheduleAdvance() {
        advanceTimer?.invalidate()
        let remaining = max(storyDuration * (1 - progress(at: Date())), 0.1)
        advanceTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.nextStory()
            }
        }
    }

    /// Warm the next stories' images in the shared cache so transitions cut
    /// straight to the picture instead of a loading placeholder. Same decode
    /// cap as KenBurnsImage's own load, so the cache entries are shared.
    private func prefetchUpcomingImages() {
        guard !articles.isEmpty else { return }
        let urls = (1...prefetchDepth).compactMap { offset in
            articles[(currentIndex + offset) % articles.count].imageURL
        }
        ImagePrefetcher.shared.prefetch(urls: urls)
    }

    private func selectEffect(for index: Int) -> KenBurnsEffect {
        // Cycle through effects for variety
        let effects: [KenBurnsEffect] = [.zoomIn, .panLeft, .zoomOut, .panRight, .diagonal, .panUp]
        return effects[index % effects.count]
    }
}

// MARK: - Preview

#Preview {
    Text("TV View Preview")
        .frame(width: 800, height: 600)
}

/// Non-observable timestamp for TVView's hover throttle.
private final class ControlsKickClock {
    var last = Date.distantPast
}
