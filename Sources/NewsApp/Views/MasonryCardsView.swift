import SwiftUI
import ImageIO

struct MasonryCardsView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var uiState: UIStateStore
    @EnvironmentObject private var settings: SettingsStore
    @Binding var isPresented: Bool
    @State private var selectedArticle: Article?
    @State private var showReader = false
    @State private var isReaderExpanded = false
    /// Cached, deduplicated, grouped view data. Recomputed on a debounce (~1s) when
    /// the underlying article corpus changes during a refresh — without this snapshot,
    /// every per-flush invalidation would re-run the dedup + grouping passes on the
    /// main thread and beach-ball the cards view.
    @State private var snapshot: MasonrySnapshot = .empty
    /// True once this view instance has published (or adopted) a real digest.
    /// The empty state is only legitimate after that, or when the store has
    /// genuinely nothing to show; before it the pane renders nothing instead of
    /// flashing "No stories yet" while the first build is still in flight.
    @State private var snapshotReady = false
    /// Last digest per selection, kept for the process lifetime. Switching
    /// Columns -> Cards recreates this view, and the cache lets the first frame
    /// show the previous digest immediately while a refresh runs in background.
    private static var snapshotCache: [SidebarSelection: MasonrySnapshot] = [:]
    @State private var snapshotTask: Task<Void, Never>?
    @State private var discoverTask: Task<Void, Never>?
    @StateObject private var engagement = ReadingEngagementStore.shared
    private let imagePrefetcher = ImagePrefetcher.shared

    /// Upper bound on cards rendered per category section. The newspaper shows as
    /// many stories as a category has, capped here so an enormous category (or the
    /// all-feeds firehose) can't lay out thousands of cards in one section.
    private static let maxStoriesPerCategory = 30

    /// Stories in the lead block: one hero plus the side list.
    nonisolated private static let leadCount = 8

    var body: some View {
        Group {
            if isReaderExpanded {
                ExpandedReaderView(isExpanded: $isReaderExpanded, showReaderPane: $showReader)
                    .frame(minWidth: 800, minHeight: 600)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ZStack {
                    cardsContent
                    if showReader, selectedArticle != nil {
                        readerOverlay
                    }
                }
                // No .liquidGlassPane() here: the overlay container in
                // MainSplitView already applies the glass wash behind all
                // full-window overlays; stacking a second wash doubles the
                // opacity and defeats the slider.
            }
        }
        // ESC routing for closing Newspaper view goes through the main
        // keyboard monitor instead of `.focusable() + .onKeyPress`. The
        // SwiftUI focusable modifier inserts an NSResponder above the
        // ScrollView that on macOS 26 swallows mouse-wheel events — the
        // symptom is "scrollbar drag works, keyboard works, wheel doesn't."
        .onChange(of: showReader) { _, new in
            if !new {
                selectedArticle = nil
                uiState.selectedArticleID = nil
            }
        }
        .onAppear { adoptInitialSnapshot() }
        .task {
            rebuildSnapshot(immediate: true)
            prefetchImages()
            discoverImagesForSelection()
            prewarmLeadStories()
        }
        .onChange(of: feedStore.selectedSidebarItem) { _, _ in
            rebuildSnapshot(immediate: true)
            prefetchImages()
            discoverImagesForSelection()
            prewarmLeadStories()
        }
        // No `onChange(of: refreshCompletedCount)`. Snapshot rebuilds during a
        // refresh are intentionally skipped (the dictionary swap was what
        // reset accumulated scroll-wheel deltas), and observing this @Published
        // value here just invalidates the view body every refresh tick for
        // nothing. The final update arrives via `lastRefreshTime` below.
        .onChange(of: feedStore.lastRefreshTime) { _, _ in
            rebuildSnapshot(immediate: true)
            discoverImagesForSelection()
        }
        // Fires when a selection's sorted list is built for the very first
        // time this session. Snapshot pulls that ran before it (the `.task`
        // and selection-change handlers above) saw an empty list — the
        // store returns [] while a cold large corpus sorts off-main — so
        // re-pull now that real data exists. Never fires on routine refresh
        // invalidations, so mid-refresh scroll position is unaffected.
        .onChange(of: feedStore.sortedListsPrimedVersion) { _, _ in
            rebuildSnapshot(immediate: true)
            prefetchImages()
            discoverImagesForSelection()
        }
        .onChange(of: settings.sidebarSortMode) { _, _ in
            rebuildSnapshot(immediate: true)
        }
        .onChange(of: settings.customCategoryOrderJSON) { _, _ in
            rebuildSnapshot(immediate: true)
        }
        .onChange(of: settings.personalizedTodayEnabled) { _, _ in
            rebuildSnapshot(immediate: true)
        }
        .onChange(of: engagement.revision) { _, _ in
            rebuildSnapshot(immediate: true)
        }
    }

    // MARK: - Cards Content

    private var cardsContent: some View {
        GeometryReader { geo in
            let columns = columnCount(for: geo.size.width)
            let padding: CGFloat = geo.size.width > 1200 ? 48 : (geo.size.width > 800 ? 32 : 20)

            ScrollView {
                // LazyVStack defers category-section construction until each section
                // scrolls into view. With thousands of articles this is the difference
                // between a long beach ball on first appear and a snappy initial paint.
                LazyVStack(alignment: .leading, spacing: 0) {
                    // Newspaper Masthead
                    mastheadView
                        .padding(.horizontal, padding)
                        .padding(.top, Space.lg)

                    // Lead story section — reads from the cached snapshot so the heavy
                    // dedup + grouping work doesn't re-run on every view body pass.
                    let shown = displaySnapshot
                    let allArticles = shown.leadArticles
                    if !allArticles.isEmpty {
                        leadStorySection(
                            articles: allArticles,
                            width: geo.size.width,
                            padding: padding
                        )
                        .padding(.horizontal, padding)
                        .padding(.top, Space.xs)
                    }

                    // Category sections
                    let groupedArticles = shown.groupedByCategory

                    if groupedArticles.isEmpty && allArticles.isEmpty {
                        if snapshotReady && !storeStillLoading {
                            emptyState
                                .padding(.horizontal, padding)
                        }
                    } else {
                        ForEach(groupedArticles, id: \.category) { group in
                            categorySection(
                                category: group.category,
                                articles: group.articles,
                                columns: columns,
                                padding: padding
                            )
                        }
                    }

                    // Footer
                    if !(allArticles.isEmpty && groupedArticles.isEmpty && !(snapshotReady && !storeStillLoading)) {
                        newspaperFooter
                            .padding(.horizontal, padding)
                            .padding(.top, 32)
                            .padding(.bottom, 48)
                    }
                }
                .background(TrackpadScrollFix())
                .background(NewspaperKeyScrollReceiver())
            }
            // Hidden-until-scrolling scrollbars (app-wide policy).
            .scrollIndicators(.automatic)
            // Same themed surface the Columns panes use (the overlay's own
            // translucent wash alone reads as neutral gray over the blur).
            .background {
                if let wash = settings.themeWash { wash }
            }
        }
    }

    // MARK: - Masthead

    /// Spacing scale shared by the cards layout (points).
    private enum Space {
        static let xs: CGFloat = 8
        static let sm: CGFloat = 12
        static let md: CGFloat = 16
        static let lg: CGFloat = 24
        static let xl: CGFloat = 32
    }

    /// Corner radius shared by the hero photo, thumbnails and story photos.
    fileprivate static let imageCornerRadius: CGFloat = 6

    /// Hairline in the theme-aware system separator color.
    private var hairline: some View {
        Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
    }

    private var headlineColor: Color { settings.themeHeadline ?? .primary }

    /// A quiet page header: section title over a small date line, closed by a
    /// single hairline. The title follows the reader typography preset.
    private var mastheadView: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(mastheadTitle)
                    .font(settings.readerFont(size: 26, weight: .bold))
                    .foregroundStyle(headlineColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(formattedDate)
                    .font(settings.listFont(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            hairline
        }
    }

    private var mastheadTitle: String {
        switch feedStore.selectedSidebarItem {
        case .list(let id):
            if id == FeedStore.allFeedsID { return "The Daily Digest" }
            if id == FeedStore.favoritesID { return "Bookmarks" }
            return "The Daily Digest"
        case .feed(let id):
            return feedStore.feedName(for: id) ?? "Feed"
        case .category(let name, _):
            return name
        case .account(let id):
            return feedStore.accountsStore.account(for: id)?.sidebarDisplayName ?? "The Daily Digest"
        case .topic(let id):
            return feedStore.topicName(for: id) ?? "The Daily Digest"
        case .radioBrowse, .radioStation, .radioCategory, .radioFavorites, .radioUserStations:
            return "Radio"
        case .none:
            return "The Daily Digest"
        }
    }

    // MARK: - Lead Story Section

    private func leadStorySection(articles: [Article], width: CGFloat, padding: CGFloat) -> some View {
        let lead = articles[0]
        let secondaries = Array(articles.dropFirst())
        let useWideLayout = width > 900
        let scale = max(1, settings.typeScale)
        let sideWidth = min(width * 0.30 * scale, 440)
        let contentWidth = width - 2 * padding
        // Fixed hero photo height (never depends on the loaded bitmap), so the
        // lead block and the side-list fit don't jump as images arrive.
        let heroWidth = useWideLayout ? contentWidth - sideWidth - 2 * Space.lg - 1 : contentWidth
        let heroHeight = min(heroWidth * 9 / 16, useWideLayout ? 520 : 420)

        return VStack(alignment: .leading, spacing: 0) {
            if useWideLayout {
                // Wide layout: lead on the left, a list of secondaries on the
                // right that carries enough stories to balance the lead's height.
                HStack(alignment: .top, spacing: Space.lg) {
                    leadArticleView(lead, imageHeight: heroHeight)
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(width: 1)

                    // Sized by the hero; the overlay shows as many side stories
                    // as fit that height, so no dead space remains below them.
                    Color.clear
                        .frame(width: sideWidth)
                        .overlay(alignment: .top) {
                            FitHeightLayout {
                                secondaryRows(secondaries)
                            }
                        }
                        .clipped()
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                // Narrow layout: lead stacked above the same secondary list.
                leadArticleView(lead, imageHeight: heroHeight)
                hairline.padding(.vertical, Space.md)
                secondaryList(Array(secondaries.prefix(5)))
            }
        }
    }

    private func secondaryList(_ articles: [Article]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(articles.enumerated()), id: \.element.id) { index, article in
                if index > 0 { hairline }
                secondaryArticleView(article)
            }
        }
    }

    @ViewBuilder
    private func secondaryRows(_ articles: [Article]) -> some View {
        ForEach(Array(articles.enumerated()), id: \.element.id) { index, article in
            VStack(spacing: 0) {
                if index > 0 { hairline }
                secondaryArticleView(article)
            }
        }
    }

    private func leadArticleView(_ article: Article, imageHeight: CGFloat) -> some View {
        Button { selectArticle(article) } label: {
            VStack(alignment: .leading, spacing: Space.sm) {
                // Hero photo: same leading edge and width as the text below it.
                if let url = article.imageURL {
                    LeadImageView(url: url, height: imageHeight)
                        .padding(.bottom, Space.xs)
                }

                if let source = feedStore.feedName(for: article.feedID) {
                    Text(source.uppercased())
                        .font(settings.listFont(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .tracking(1.2)
                        .lineLimit(1)
                }

                Text(article.title)
                    .font(settings.readerFont(size: article.imageURL == nil ? 36 : 28, weight: .bold))
                    .lineSpacing(settings.scaled(3.5))
                    .foregroundStyle(headlineColor)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                if let summary = article.summary, !summary.isEmpty {
                    Text(summary)
                        .font(settings.readerFont(size: article.imageURL == nil ? 16 : 14))
                        .lineSpacing(settings.scaled(3.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }

                HStack(spacing: 6) {
                    if let author = article.author, !author.isEmpty {
                        Text("By \(author)")
                            .fontWeight(.medium)
                    }
                    if let time = relativeTime(for: article) {
                        if let author = article.author, !author.isEmpty { Text("•") }
                        Text(time)
                    }
                }
                .font(settings.listFont(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverPrewarm { feedStore.prewarmContent(for: article.id) }
    }

    /// Compact side story: kicker and age on one line, then the headline with
    /// a fixed-size thumbnail whose top edge sits on the headline's first line.
    private func secondaryArticleView(_ article: Article) -> some View {
        Button { selectArticle(article) } label: {
            // Thumbnail shares a top edge with the kicker line; the row is as
            // tall as the taller of the text column and the thumbnail.
            HStack(alignment: .top, spacing: Space.sm) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let source = feedStore.feedName(for: article.feedID) {
                            Text(source.uppercased())
                                .font(settings.listFont(size: 10, weight: .bold))
                                .tracking(1)
                                .lineLimit(1)
                        }
                        if let time = relativeTime(for: article) {
                            Text("·")
                            Text(time).lineLimit(1).layoutPriority(1)
                        }
                    }
                    .font(settings.listFont(size: 10))
                    .foregroundStyle(.secondary)

                    Text(article.title)
                        .font(settings.readerFont(size: 15, weight: .semibold))
                        .lineSpacing(settings.scaled(2.5))
                        .foregroundStyle(headlineColor)
                        .lineLimit(settings.typeScale > 1.2 ? 4 : 3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)

                // Slot presence is decided from data alone (an image URL exists),
                // never from load state, so rows keep their geometry as photos arrive or fail.
                if let url = article.imageURL {
                    CardImageView(url: url, variant: .thumbnail(width: 64, height: 64), keepSlotOnFailure: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Space.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverPrewarm { feedStore.prewarmContent(for: article.id) }
    }

    // MARK: - Category Section

    private func categorySection(category: String, articles: [Article], columns: Int, padding: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            // Section header: title with a trailing hairline.
            HStack(spacing: Space.sm) {
                Text(category)
                    .font(settings.listFont(size: 13, weight: .bold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
            }
            .padding(.horizontal, padding)
            .padding(.top, Space.lg)

            // Editorial story columns — stories with a column-width photo when
            // one is available (no card chrome), stacked with hairline rules
            // between them and a thin vertical rule between columns, matching
            // the lead section's stories.
            // Rows carry their own 8pt inner inset (hover highlight), so the
            // block is outdented by the same amount to line up with the header.
            storyColumns(articles: articles, columns: columns)
                .padding(.horizontal, padding - Space.xs)
        }
    }

    @ViewBuilder
    private func storyColumns(articles: [Article], columns: Int) -> some View {
        let buckets = distributeIntoColumns(articles, columns: columns)
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(buckets.enumerated()), id: \.offset) { columnIndex, bucket in
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(bucket.enumerated()), id: \.element.id) { rowIndex, article in
                        DigestStoryRow(
                            article: article,
                            source: feedStore.feedName(for: article.feedID),
                            onTap: { selectArticle(article) },
                            onPrewarm: { feedStore.prewarmContent(for: article.id) }
                        )
                        if rowIndex < bucket.count - 1 {
                            Rectangle()
                                .fill(Color(nsColor: .separatorColor))
                                .frame(height: 1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)

                // Vertical rule between columns (stretches to the tallest column).
                if columnIndex < buckets.count - 1 {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(width: 1)
                        .padding(.horizontal, Space.md)
                }
            }
        }
    }

    /// Split stories into `columns` roughly-equal sequential chunks so each
    /// column reads top-to-bottom like a newspaper column.
    private func distributeIntoColumns(_ articles: [Article], columns: Int) -> [[Article]] {
        guard columns > 1, articles.count > 1 else { return [articles] }
        let perColumn = Int((Double(articles.count) / Double(columns)).rounded(.up))
        var result: [[Article]] = []
        var index = 0
        for _ in 0..<columns {
            guard index < articles.count else { break }
            let end = min(index + perColumn, articles.count)
            result.append(Array(articles[index..<end]))
            index = end
        }
        return result
    }

    // MARK: - Footer

    private var newspaperFooter: some View {
        Text("End of stories")
            .font(settings.listFont(size: 11))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "newspaper")
                .font(.system(size: 48))
                .foregroundStyle(.tertiary)
            Text("No stories yet")
                .font(.system(size: settings.scaled(18), weight: .medium, design: .serif))
            Text("Select a feed or refresh to load stories")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    // MARK: - Reader Overlay

    private var readerOverlay: some View {
        GeometryReader { geo in
            let modalWidth = min(max(geo.size.width * 0.75, 700), 1200)
            let modalHeight = min(max(geo.size.height * 0.85, 500), geo.size.height - 60)

            ZStack {
                Color.black.opacity(0.5)
                    .ignoresSafeArea()
                    .onTapGesture { showReader = false }

                VStack(spacing: 0) {
                    ReaderView(
                        onExpand: { isReaderExpanded = true },
                        onClose: { showReader = false }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                // Register with the main key monitor so arrows scroll/navigate
                // in the popout (same treatment as the expanded readers), and
                // close on the esc-driven notification.
                .onAppear { ReaderPopoutPresence.count += 1 }
                .onDisappear { ReaderPopoutPresence.count -= 1 }
                .onReceive(NotificationCenter.default.publisher(for: .closeReaderPopout)) { _ in
                    showReader = false
                }
                .frame(width: modalWidth, height: modalHeight)
                .background(Color(nsColor: .windowBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .shadow(color: .black.opacity(0.4), radius: 40, y: 12)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.95)))
        .animation(.easeOut(duration: 0.2), value: showReader)
    }

    // MARK: - Helpers

    /// Formatter is static — this property re-evaluates with every body pass
    /// (every FeedStore publish), and DateFormatter construction is expensive.
    private static let mastheadDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE, MMMM d, yyyy"
        return f
    }()

    private var formattedDate: String {
        Self.mastheadDateFormatter.string(from: Date())
    }

    // MARK: - Snapshot rebuild

    /// The digest to draw this frame: the live snapshot, else the cached one
    /// for the current selection (so a mode switch never starts blank).
    private var displaySnapshot: MasonrySnapshot {
        if !snapshot.leadArticles.isEmpty || !snapshot.groupedByCategory.isEmpty { return snapshot }
        return Self.snapshotCache[feedStore.selectedSidebarItem ?? .list(FeedStore.allFeedsID)] ?? snapshot
    }

    /// Only true while a cold selection is still sorting off-main (nothing
    /// published yet). Once the sorted list exists an empty result is genuine.
    private var storeStillLoading: Bool {
        feedStore.sortedArticles(for: feedStore.selectedSidebarItem).isEmpty
            && !feedStore.articles(for: feedStore.selectedSidebarItem).isEmpty
    }

    /// First render: build the digest synchronously from the already-loaded
    /// (cached) sorted list when that is cheap, so the first frame is real.
    private func adoptInitialSnapshot() {
        guard snapshot.leadArticles.isEmpty, snapshot.groupedByCategory.isEmpty else { return }
        let selection = feedStore.selectedSidebarItem
        let key = selection ?? .list(FeedStore.allFeedsID)
        if let cached = Self.snapshotCache[key] {
            snapshot = cached
            snapshotReady = true
        }
        let raw = feedStore.sortedArticles(for: selection)
        guard !raw.isEmpty, raw.count <= 6000, settings.personalizedTodayEnabled == false || key != .list(FeedStore.allFeedsID) else {
            if raw.isEmpty, feedStore.articles(for: selection).isEmpty { snapshotReady = true }
            return
        }
        snapshot = Self.computeSnapshot(raw: raw, feedInfo: feedStore.feedInfoSnapshot(),
                                        sortMode: settings.sidebarSortMode,
                                        customOrder: settings.customCategoryOrder)
        Self.snapshotCache[key] = snapshot
        prefetchSectionImages(snapshot)
        snapshotReady = true
    }

    private func rebuildSnapshot(immediate: Bool) {
        // Skip non-immediate rebuilds while a refresh is in flight. Each rebuild
        // swaps the snapshot dictionary, which redraws the LazyVStack and resets
        // the underlying NSScrollView's accumulated wheel-scroll deltas — the
        // visible symptom is "my scroll wheel does nothing while a refresh is
        // running". The final immediate rebuild fires from `lastRefreshTime`'s
        // `.onChange` once refresh completes.
        //
        // Important: this return must come BEFORE cancelling the in-flight task —
        // otherwise selecting a category mid-refresh would queue an `immediate`
        // rebuild, then a refresh tick's `immediate: false` call would cancel
        // that work AND return early, leaving the snapshot empty.
        //
        // Read through FeedStore's reference, not an observed store: this is
        // gating logic, not rendering, so subscribing this whole pane to the
        // progress store's ticks would defeat the point of the split.
        if !immediate, feedStore.refreshProgress.isRefreshing {
            return
        }
        snapshotTask?.cancel()
        snapshotTask = Task { [weak feedStore] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled, let feedStore else { return }

            // Pull the raw inputs on the main actor (FeedStore is @MainActor).
            let raw: [Article]
            let feedInfo: [UUID: (name: String, category: String?)]
            let sortMode: SidebarSortMode
            let customOrder: [String]
            let feedsByID: [UUID: Feed]
            let preferenceProfile: ReadingPreferenceProfile?
            (raw, feedInfo, sortMode, customOrder, feedsByID, preferenceProfile) = await MainActor.run {
                let selection = feedStore.selectedSidebarItem
                let articles = feedStore.sortedArticles(for: selection)
                let info = feedStore.feedInfoSnapshot()
                let feeds = Dictionary(uniqueKeysWithValues: feedStore.feeds.map { ($0.id, $0) })
                let profile = settings.personalizedTodayEnabled && selection == .list(FeedStore.allFeedsID)
                    ? ReadingEngagementStore.shared.snapshot : nil
                return (articles, info, settings.sidebarSortMode, settings.customCategoryOrder, feeds, profile)
            }
            guard !Task.isCancelled else { return }

            // Heavy work genuinely off-main: a plain `Task {}` created in this
            // @MainActor view inherits the main actor, so without the detached
            // hop the dedup + grouping ran on the main thread and held up the
            // newspaper's first paint behind it.
            let newSnapshot = await Task.detached(priority: .userInitiated) {
                let ranked = preferenceProfile.map {
                    PersonalizedArticleRanker(profile: $0).rank(raw, feedsByID: feedsByID)
                } ?? raw
                return Self.computeSnapshot(raw: ranked, feedInfo: feedInfo,
                                            sortMode: sortMode, customOrder: customOrder)
            }.value

            guard !Task.isCancelled else { return }
            await MainActor.run {
                snapshot = newSnapshot
                snapshotReady = true
                Self.snapshotCache[feedStore.selectedSidebarItem ?? .list(FeedStore.allFeedsID)] = newSnapshot
                prefetchSectionImages(newSnapshot)
            }
        }
    }

    /// The newspaper is today's paper: only stories published since the start
    /// of yesterday (local calendar). A selection with nothing that recent (a
    /// slow blog) keeps its stories rather than showing a blank page.
    nonisolated static func freshArticles(_ raw: [Article], now: Date = Date(),
                                          calendar: Calendar = .current) -> [Article] {
        guard let cutoff = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
        else { return raw }
        let fresh = raw.filter { ($0.publishedAt ?? $0.addedAt) >= cutoff }
        return fresh.isEmpty ? raw : fresh
    }

    /// Dedup by link/externalID, group by category, sort + cap. With 50k+
    /// articles this is where the beach ball lived; always run it detached.
    nonisolated private static func computeSnapshot(
        raw: [Article],
        feedInfo: [UUID: (name: String, category: String?)],
        sortMode: SidebarSortMode,
        customOrder: [String]
    ) -> MasonrySnapshot {
        var seen = Set<String>()
        seen.reserveCapacity(raw.count)
        var leadArticles: [Article] = []
        leadArticles.reserveCapacity(Self.leadCount)
        var totalArticleCount = 0
        var groupedDict: [String: [Article]] = [:]
        var categoryCounts: [String: Int] = [:]
        for article in freshArticles(raw) {
            let key = article.link?.absoluteString ?? article.externalID
            if seen.insert(key).inserted {
                totalArticleCount += 1
                if leadArticles.count < Self.leadCount {
                    leadArticles.append(article)
                    continue
                }
                let info = feedInfo[article.feedID]
                let category = info?.category ?? info?.name ?? "Other"
                categoryCounts[category, default: 0] += 1
                // Count every category member for ordering, but retain only what
                // can actually be laid out. This avoids a second in-memory copy
                // of a 50k-article corpus inside the cards snapshot.
                if (groupedDict[category]?.count ?? 0) < 30 {
                    groupedDict[category, default: []].append(article)
                }
            }
        }
        // Decide the section order. Custom uses the user's saved drag-drop
        // arrangement; otherwise keep the long-standing biggest-section-first
        // heuristic that defines the newspaper look.
        let categoryNames = Array(groupedDict.keys)
        let orderedCategories: [String]
        switch sortMode {
        case .custom:
            orderedCategories = CategorySorting.applyCustom(order: customOrder, to: categoryNames)
        default:
            orderedCategories = categoryNames.sorted {
                (categoryCounts[$0] ?? 0) > (categoryCounts[$1] ?? 0)
            }
        }
        let grouped = orderedCategories.map { name in
            (category: name, articles: groupedDict[name] ?? [])
        }
        let leadCount = leadArticles.count
        let sectionCount = grouped.reduce(0) { $0 + $1.articles.count }
        return MasonrySnapshot(
            leadArticles: leadArticles,
            totalArticleCount: totalArticleCount,
            groupedByCategory: grouped,
            renderedCount: leadCount + sectionCount
        )
    }

    private func columnCount(for width: CGFloat) -> Int {
        if width > 1600 { return 4 }
        if width > 1200 { return 3 }
        if width > 800 { return 2 }
        return 1
    }

    private func selectArticle(_ article: Article) {
        selectedArticle = article
        uiState.selectedArticleID = article.id
        withAnimation(.easeOut(duration: 0.2)) {
            showReader = true
        }
    }

    /// Warms the photos of the stories the first category sections actually
    /// show (the sections group by category, so they aren't the next N articles
    /// in global order).
    private func prefetchSectionImages(_ snap: MasonrySnapshot) {
        let urls = snap.groupedByCategory.prefix(6).flatMap { $0.articles.prefix(8) }.compactMap { $0.imageURL }
        imagePrefetcher.prefetch(urls: urls, maxDimension: 400)
    }

    private func prefetchImages() {
        let articles = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
        // The lead block renders large — keep its images crisp at full decode.
        let leadURLs = articles.prefix(1).compactMap { $0.imageURL }
        imagePrefetcher.prefetch(urls: leadURLs, maxDimension: 1400)
        let sideURLs = articles.dropFirst(1).prefix(Self.leadCount - 1).compactMap { $0.imageURL }
        imagePrefetcher.prefetch(urls: sideURLs, maxDimension: 400)
        // Story rows show card-sized photos again; warm roughly the first
        // screenful-and-a-half at thumbnail decode so scrolling into the top
        // sections doesn't pop. Rows further down load lazily on appear.
        let cardURLs = articles.dropFirst(Self.leadCount).prefix(40).compactMap { $0.imageURL }
        imagePrefetcher.prefetch(urls: cardURLs, maxDimension: 400)
    }

    private func prewarmLeadStories() {
        for article in feedStore.sortedArticles(for: feedStore.selectedSidebarItem).prefix(1) {
            feedStore.prewarmContent(for: article.id)
        }
    }

    /// Fill in missing images (og:image) for the *currently selected* articles, then
    /// rebuild the snapshot so the lead story and cards actually render the images
    /// that were just discovered.
    ///
    /// This reads from `sortedArticles(for:)` directly rather than `snapshot.allArticles`,
    /// because `rebuildSnapshot` runs asynchronously — at the moment `.task`/`.onChange`
    /// fire, the snapshot is still the previous (or empty) value. Passing the stale
    /// snapshot here is why filtered category views often showed no hero image: the top
    /// story's image only exists as an og:image, and discovery was never actually run on it.
    private func discoverImagesForSelection() {
        discoverTask?.cancel()
        discoverTask = Task { [weak feedStore] in
            guard let feedStore else { return }
            let articles = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
            let updated = await feedStore.discoverImages(for: articles, limit: 30)
            guard !Task.isCancelled, updated > 0 else { return }
            rebuildSnapshot(immediate: true)
        }
    }

    private func relativeTime(for article: Article) -> String? {
        CardsTime.string(for: article)
    }

}

/// View-side snapshot of the cards layout. Both arrays are pre-deduplicated and
/// pre-grouped; the view body just iterates them. Computed off the main thread by
/// `rebuildSnapshot(immediate:)`.
private struct MasonrySnapshot {
    let leadArticles: [Article]
    let totalArticleCount: Int
    let groupedByCategory: [(category: String, articles: [Article])]
    /// Stories actually laid out on the page: the lead block plus each capped
    /// category section. The masthead shows this, not the corpus size.
    let renderedCount: Int

    static let empty = MasonrySnapshot(leadArticles: [], totalArticleCount: 0, groupedByCategory: [], renderedCount: 0)
}

// MARK: - Lead Image View

private struct LeadImageView: View {
    let url: URL
    let height: CGFloat
    @State private var image: NSImage?
    @State private var failed = false

    init(url: URL, height: CGFloat) {
        self.url = url
        self.height = height
        _image = State(initialValue: ImagePrefetcher.shared.image(for: url))
    }

    var body: some View {
        if !failed {
            // Fixed height: the photo fills and crops, so the layout is the
            // same before and after the bitmap arrives.
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .overlay {
                    if let img = image {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        PhotoPlaceholderGlyph(size: 28)
                    }
                }
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: MasonryCardsView.imageCornerRadius, style: .continuous))
                .task(id: url) {
                    if let cached = ImagePrefetcher.shared.image(for: url) { image = cached; return }
                    if let loaded = await ImagePrefetcher.shared.loadImage(for: url) { image = loaded }
                    else if ImagePrefetcher.shared.hasFailed(url) { failed = true }
                }
        }
    }
}

/// Faint photo glyph shown in empty image slots while a photo loads.
private struct PhotoPlaceholderGlyph: View {
    let size: CGFloat
    var body: some View {
        Image(systemName: "photo")
            .font(.system(size: size, weight: .light))
            .foregroundStyle(Color.secondary.opacity(0.28))
    }
}

/// Relative-time label shared by every story in the cards layout (same
/// formatter the rest of the app uses for story ages).
private enum CardsTime {
    private static let formatter: StoryRelativeDateFormatter = {
        let f = StoryRelativeDateFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func string(for article: Article) -> String? {
        guard let date = article.publishedAt else { return nil }
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

/// Places children top to bottom and shows only those that fit entirely in the
/// proposed height; the rest are parked out of view (the host clips).
private struct FitHeightLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)) }
        var used: CGFloat = 0
        var fit = 0
        for size in sizes where used + size.height <= bounds.height + 0.5 {
            used += size.height
            fit += 1
        }
        // Spread the leftover (always less than one story) between the shown
        // stories so the column ends level with the hero instead of trailing off.
        // Capped so a short story list never spreads into big gaps; any
        // remainder stays at the bottom.
        let extra = fit > 1 ? min((bounds.height - used) / CGFloat(fit - 1), 10) : 0
        var y = bounds.minY
        for (index, sub) in subviews.enumerated() {
            let size = sizes[index]
            if index < fit {
                sub.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: size.height))
                y += size.height + extra
            } else {
                sub.place(at: CGPoint(x: bounds.minX, y: bounds.maxY + 5000), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: size.height))
            }
        }
    }
}

// MARK: - Keyboard Scrolling

/// Scrolls the newspaper's enclosing NSScrollView in response to the main key
/// monitor's `.scrollNewspaper` posts. Keyboard handling can't live on this
/// view via `.focusable() + .onKeyPress` for the same reason ESC routing
/// doesn't (see the note near the top of MasonryCardsView): the focusable
/// NSResponder swallows mouse-wheel events on macOS 26.
private struct NewspaperKeyScrollReceiver: NSViewRepresentable {
    func makeNSView(context: Context) -> ReceiverView { ReceiverView() }
    func updateNSView(_ nsView: ReceiverView, context: Context) {}

    final class ReceiverView: NSView {
        nonisolated(unsafe) private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                subscribe()
            } else {
                unsubscribe()
            }
        }

        private func subscribe() {
            guard observer == nil else { return }
            observer = NotificationCenter.default.addObserver(
                forName: .scrollNewspaper, object: nil, queue: .main
            ) { [weak self] note in
                // Extracted before the actor hop: Notification isn't Sendable.
                let direction = (note.userInfo?["direction"] as? Int) ?? 1
                let unit = ReaderScrollUnit(userInfo: note.userInfo)
                MainActor.assumeIsolated {
                    self?.scroll(direction: direction, unit: unit)
                }
            }
        }

        private func unsubscribe() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            observer = nil
        }

        private func scroll(direction: Int, unit: ReaderScrollUnit) {
            guard let scrollView = enclosingScrollView,
                  let documentView = scrollView.documentView else { return }
            let clip = scrollView.contentView
            // Same steps and limits as the reader's keyboard scroll.
            let step = unit.distance(viewportHeight: clip.bounds.height)
            let current = clip.bounds.origin
            let minY = -scrollView.contentInsets.top
            let maxY = max(minY, documentView.frame.height - clip.bounds.height + scrollView.contentInsets.bottom)
            let newY = min(max(current.y + CGFloat(direction) * step, minY), maxY)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                clip.setBoundsOrigin(NSPoint(x: current.x, y: newY))
                scrollView.reflectScrolledClipView(clip)
            }
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}

// MARK: - Hover Prewarm

/// Debounced hover prewarm: content prewarming downloads and parses the full
/// article page, so sweeping the cursor across a column must not start a fetch
/// per row crossed. The action fires only once the pointer has rested on a
/// story for a beat.
private struct HoverPrewarmModifier: ViewModifier {
    let action: () -> Void
    @State private var pending: Task<Void, Never>?

    func body(content: Content) -> some View {
        content.onHover { hovering in
            pending?.cancel()
            guard hovering else { return }
            pending = Task {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                action()
            }
        }
    }
}

extension View {
    fileprivate func hoverPrewarm(_ action: @escaping () -> Void) -> some View {
        modifier(HoverPrewarmModifier(action: action))
    }
}

// MARK: - Card Images

/// Photo slot for a story. `Color.clear` sizes the slot (Color reports no
/// intrinsic size) and the image fills it via `.overlay`; filling an overlay
/// can't push the parent wider, so a wide photo is clipped to the slot instead
/// of bleeding past it. The slot collapses entirely once a load fails, rather
/// than leaving a permanent gray box for dead og:image links.
///
/// Two variants share the one load/failure path:
/// - `.columnWidth`: flexible width, fixed height, rounded corners — the
///   column-width photo atop a digest story row.
/// - `.thumbnail`: fixed size with slightly rounded corners — the small
///   trailing thumbnail on the lead section's secondary stories.
private struct CardImageView: View {
    enum Variant {
        case columnWidth(height: CGFloat)
        case thumbnail(width: CGFloat, height: CGFloat)
    }

    let url: URL
    var variant: Variant = .columnWidth(height: 160)
    /// Side-list thumbnails keep their slot (showing the placeholder) when a
    /// load fails, so the row never reflows.
    var keepSlotOnFailure = false
    @State private var image: NSImage?
    @State private var failed = false

    init(url: URL, variant: Variant = .columnWidth(height: 160), keepSlotOnFailure: Bool = false) {
        self.url = url
        self.variant = variant
        self.keepSlotOnFailure = keepSlotOnFailure
        // Seed from the warm cache so a re-created view (mode switch) paints
        // the photo on its first frame instead of a placeholder.
        _image = State(initialValue: ImagePrefetcher.shared.image(for: url, maxDimension: 400))
    }

    var body: some View {
        if !failed || keepSlotOnFailure {
            slot
                .task(id: url) { await load() }
        }
    }

    /// The photo's true aspect ratio (width/height) when known — from the
    /// loaded bitmap or the prefetcher's persistent ratio table — clamped so
    /// one extreme panorama or skyscraper crop can't dominate the column.
    /// Outside the clamp the image renders fill-and-crop into the clamped box.
    private var knownAspectRatio: CGFloat? {
        let ratio: CGFloat?
        if let image, image.size.height > 0 {
            ratio = image.size.width / image.size.height
        } else {
            ratio = ImagePrefetcher.shared.aspectRatio(for: url)
        }
        return ratio.map { min(max($0, 0.8), 2.4) }
    }

    @ViewBuilder
    private var slot: some View {
        switch variant {
        case .columnWidth(let height):
            if let ratio = knownAspectRatio {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .aspectRatio(ratio, contentMode: .fit)
                    .overlay { imageOverlay }
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: MasonryCardsView.imageCornerRadius, style: .continuous))
            } else {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .overlay { imageOverlay }
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: MasonryCardsView.imageCornerRadius, style: .continuous))
            }
        case .thumbnail(let width, let height):
            Color.clear
                .frame(width: width, height: height)
                .overlay { imageOverlay }
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: MasonryCardsView.imageCornerRadius, style: .continuous))
        }
    }

    @ViewBuilder
    private var imageOverlay: some View {
        if let img = image {
            Image(nsImage: img)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else if case .thumbnail = variant {
            PhotoPlaceholderGlyph(size: 14)
        } else {
            PhotoPlaceholderGlyph(size: 22)
        }
    }

    private func load() async {
        // Card images decode at 400px — ~6x cheaper than the lead image's
        // 1400px decode, so a screenful of them fits in cache (see ImagePrefetcher).
        if let cached = ImagePrefetcher.shared.image(for: url, maxDimension: 400) {
            image = cached
            return
        }
        if ImagePrefetcher.shared.hasFailed(url) {
            failed = true
            return
        }
        if let loaded = await ImagePrefetcher.shared.loadImage(for: url, maxDimension: 400) {
            image = loaded
        } else {
            failed = true
        }
    }
}

// MARK: - Digest Story Row

/// A single story rendered as editorial text — source kicker, serif headline,
/// summary, timestamp — topped by a column-width photo when the story has one,
/// with no card chrome. Category sections stack these in newspaper columns
/// separated by hairline rules, so they read like the lead section's side
/// stories rather than boxed cards.
struct DigestStoryRow: View {
    @EnvironmentObject private var settings: SettingsStore
    let article: Article
    let source: String?
    let onTap: () -> Void
    var onPrewarm: (() -> Void)? = nil

    @State private var isHovered = false
    @State private var prewarmTask: Task<Void, Never>?

    private var isPolymarket: Bool {
        article.isPolymarketArticle
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                // Story photo. Prediction markets keep their gauge-only layout —
                // market banner art is promotional, not editorial.
                if !isPolymarket, let url = article.imageURL {
                    CardImageView(url: url)
                        .padding(.bottom, 4)
                }

                // Source kicker
                if let source = source {
                    Text(source.uppercased())
                        .font(settings.listFont(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .tracking(1)
                        .lineLimit(1)
                }

                // Headline in serif
                Text(article.title)
                    .font(settings.readerFont(size: 16, weight: .semibold))
                    .lineSpacing(settings.scaled(2.5))
                    .foregroundStyle(settings.themeHeadline ?? .primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)

                // Prediction markets keep their probability readout; every other
                // story shows its summary.
                if isPolymarket, let data = article.polymarketData {
                    polymarketLine(data)
                } else if let summary = article.summary, !summary.isEmpty {
                    Text(summary)
                        .font(settings.listFont(size: 12))
                        .lineSpacing(settings.scaled(2))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                // Timestamp
                if let time = timeAgo {
                    Text(time)
                        .font(settings.listFont(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: MasonryCardsView.imageCornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.05 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            // Hover highlight reacts immediately; the prewarm (a full page
            // fetch + parse) waits until the pointer actually rests here.
            isHovered = hovering
            prewarmTask?.cancel()
            if hovering {
                prewarmTask = Task {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard !Task.isCancelled else { return }
                    onPrewarm?()
                }
            }
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }

    // MARK: - Polymarket probability line

    private func polymarketLine(_ data: PolymarketData) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if data.isMultiOutcome, let label = data.leadingLabel, !label.isEmpty {
                Text(label)
                    .font(.system(size: settings.scaled(11)))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                Text("\(data.probabilityPercent)%")
                    .font(.system(size: settings.scaled(13), weight: .bold, design: .rounded))
                    .foregroundStyle(polymarketColor(data.probability))
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.primary.opacity(0.08))
                        Capsule()
                            .fill(polymarketColor(data.probability))
                            .frame(width: geo.size.width * data.probability)
                    }
                }
                .frame(height: 3)
            }
        }
    }

    private func polymarketColor(_ probability: Double) -> Color {
        let pct = probability * 100
        if pct >= 80 { return .green }
        if pct >= 50 { return Color(red: 0.3, green: 0.7, blue: 0.4) }
        if pct >= 20 { return .orange }
        return .red
    }

    private var timeAgo: String? {
        CardsTime.string(for: article)
    }
}

// MARK: - Weather Widget for Cards View

private struct CardsWeatherWidget: View {
    @EnvironmentObject private var settings: SettingsStore
    @StateObject private var weather = SharedWeatherService.shared
    @State private var showingPopover = false

    var body: some View {
        Group {
            if settings.weatherEnabled && hasLocation {
                Button {
                    showingPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        if let data = weather.current {
                            Image(systemName: data.icon)
                                .font(.system(size: 12))
                                .foregroundStyle(data.iconColor)
                            Text("\(data.temperature)°")
                                .font(.system(size: 12, weight: .medium))
                            Text(data.city)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else if weather.isLoading {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                }
                .buttonStyle(.plain)
                .help(weather.current.map { data in
                    let sym = data.units.temperatureSymbol
                    return "\(data.description) in \(data.city)\n\(data.temperature)\(sym) • Feels like \(data.feelsLike)\(sym)"
                } ?? "Weather")
                .popover(isPresented: $showingPopover) {
                    CardsWeatherPopover(data: weather.current, city: displayCity)
                }
                .task(id: "\(settings.weatherDisplayName)|\(settings.weatherLatitude)|\(settings.weatherLongitude)") {
                    WeatherPlaceResolver.resolveIfNeeded(settings: settings)
                    weather.configure(
                        city: displayCity,
                        lat: settings.weatherLatitude,
                        lon: settings.weatherLongitude,
                        units: settings.weatherUnits
                    )
                    weather.fetchIfNeeded()
                }
                .onChange(of: settings.weatherUnits) { _, _ in
                    weather.configure(
                        city: displayCity,
                        lat: settings.weatherLatitude,
                        lon: settings.weatherLongitude,
                        units: settings.weatherUnits
                    )
                    weather.forceRefresh()
                }
            }
        }
    }

    private var hasLocation: Bool {
        settings.weatherLatitude != 0 && settings.weatherLongitude != 0
    }

    private var displayCity: String {
        let full = settings.weatherDisplayName
        if let comma = full.firstIndex(of: ",") {
            return String(full[..<comma])
        }
        return full.isEmpty ? "" : full
    }
}

private struct CardsWeatherPopover: View {
    @EnvironmentObject private var settings: SettingsStore
    let data: SharedWeatherService.WeatherData?
    let city: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let data = data {
                let tempSym = data.units.temperatureSymbol
                HStack {
                    Image(systemName: data.icon)
                        .font(.system(size: 28))
                        .foregroundStyle(data.iconColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(data.temperature)\(tempSym)")
                            .font(.system(size: 24, weight: .medium, design: .rounded))
                        Text(data.description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                Divider()

                HStack {
                    Image(systemName: "mappin.circle.fill")
                        .foregroundStyle(settings.themeAccent ?? .blue)
                    Text(city)
                        .font(.subheadline)
                }

                HStack(spacing: 16) {
                    Label("\(data.feelsLike)\(tempSym)", systemImage: "thermometer.medium")
                    Label("\(data.windSpeed) \(data.units.windSpeedLabel)", systemImage: "wind")
                    Label("\(data.humidity)%", systemImage: "humidity.fill")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text("Loading weather...")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 240)
    }
}

// MARK: - Image Prefetcher (Shared Singleton)

@MainActor
final class ImagePrefetcher: ObservableObject {
    static let shared = ImagePrefetcher()

    @Published private(set) var loadedCount = 0

    // Cache is keyed by (url, target size) so a small card thumbnail and the
    // large lead image of the same URL are distinct entries and don't evict each
    // other. Card-sized thumbnails are ~6x cheaper than the old 1400px decode, so
    // a screen of newspaper images now fits in cache instead of thrashing.
    private let cache = NSCache<NSString, NSImage>()
    private var inFlightTasks: [String: Task<NSImage?, Never>] = [:]
    private var failedURLs = Set<URL>()

    /// Aspect ratio (width / height) of every image this app has ever decoded,
    /// keyed by URL string. Lets a hero placeholder reserve the image's real
    /// shape before the bitmap arrives, so the layout never reflows when the
    /// load completes. Persisted (bounded) because the shape is stable across
    /// launches even when the bitmap cache is not.
    private var knownAspectRatios: [String: CGFloat]
    private var aspectRatioSaveScheduled = false
    private static let aspectRatioDefaultsKey = "ImagePrefetcher.aspectRatios"
    private static let aspectRatioLimit = 1000

    private init() {
        cache.countLimit = 400
        cache.totalCostLimit = 100_000_000
        if let stored = UserDefaults.standard.dictionary(forKey: Self.aspectRatioDefaultsKey) as? [String: Double] {
            knownAspectRatios = stored.mapValues { CGFloat($0) }
        } else {
            knownAspectRatios = [:]
        }
    }

    /// The image's true aspect ratio if this URL has ever been decoded
    /// (this launch or a previous one), regardless of decode size.
    func aspectRatio(for url: URL) -> CGFloat? {
        knownAspectRatios[url.absoluteString]
    }

    /// Any cached bitmap for this URL at some other decode size. A card-sized
    /// thumbnail already has the final geometry — showing it (softly) while
    /// the full-size decode runs beats showing a gray placeholder.
    func imageAtAnyDimension(for url: URL, preferred: CGFloat = 1400) -> NSImage? {
        if let exact = cache.object(forKey: cacheKey(url, preferred)) { return exact }
        for dimension in [1400, 800, 400] as [CGFloat] where dimension != preferred {
            if let hit = cache.object(forKey: cacheKey(url, dimension)) { return hit }
        }
        return nil
    }

    private func recordAspectRatio(_ image: NSImage, for url: URL) {
        guard image.size.height > 0 else { return }
        let ratio = image.size.width / image.size.height
        let key = url.absoluteString
        if let existing = knownAspectRatios[key], abs(existing - ratio) < 0.01 { return }
        // Crude bound: reset rather than LRU-evict; the table refills fast and
        // a full reset every ~1000 images is invisible in practice.
        if knownAspectRatios.count >= Self.aspectRatioLimit { knownAspectRatios.removeAll() }
        knownAspectRatios[key] = ratio
        scheduleAspectRatioSave()
    }

    private func scheduleAspectRatioSave() {
        guard !aspectRatioSaveScheduled else { return }
        aspectRatioSaveScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            self.aspectRatioSaveScheduled = false
            UserDefaults.standard.set(
                self.knownAspectRatios.mapValues { Double($0) },
                forKey: Self.aspectRatioDefaultsKey
            )
        }
    }

    private func cacheKey(_ url: URL, _ maxDimension: CGFloat) -> NSString {
        "\(url.absoluteString)#\(Int(maxDimension))" as NSString
    }

    func prefetch(urls: [URL], maxDimension: CGFloat = 1400) {
        for url in urls {
            let key = cacheKey(url, maxDimension)
            guard inFlightTasks[key as String] == nil,
                  !failedURLs.contains(url),
                  cache.object(forKey: key) == nil else { continue }
            Task(priority: .utility) { [weak self] in
                _ = await self?.loadImage(for: url, maxDimension: maxDimension, priority: .utility)
            }
        }
    }

    /// What an entry really costs: the decoded bitmap, not the compressed
    /// download. Costing by download size let the cache hold 20-30x more
    /// memory than totalCostLimit intends.
    nonisolated static func bitmapCost(of image: NSImage) -> Int {
        Int(image.size.width * image.size.height) * 4
    }

    /// Decode off the calling actor and cap the pixel size. Feeds routinely ship
    /// 4000px hero images that get rendered into ~180-560pt slots; decoding them
    /// full-size on the main actor was a measurable hitch and bloated the cache.
    nonisolated static func decodeDownsampled(_ data: Data, maxDimension: CGFloat = 1400) -> NSImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return NSImage(data: data)
        }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else {
            return NSImage(data: data)
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    func image(for url: URL, maxDimension: CGFloat = 1400) -> NSImage? {
        cache.object(forKey: cacheKey(url, maxDimension))
    }

    func clearCache() {
        cache.removeAllObjects()
        for task in inFlightTasks.values { task.cancel() }
        inFlightTasks.removeAll()
        failedURLs.removeAll()
        loadedCount = 0
    }

    func hasFailed(_ url: URL) -> Bool {
        failedURLs.contains(url)
    }

    /// Remember a URL whose bytes can't decode into an image (dead og:image
    /// links usually serve an HTML error page). Session-permanent: the views'
    /// `hasFailed` fast path collapses the slot and `prefetch` skips the URL
    /// until `clearCache()` resets the set.
    private func markFailed(_ url: URL) {
        failedURLs.insert(url)
    }

    func isLoading(_ url: URL, maxDimension: CGFloat = 1400) -> Bool {
        inFlightTasks[cacheKey(url, maxDimension) as String] != nil
    }

    func loadImage(
        for url: URL,
        maxDimension: CGFloat = 1400,
        priority: TaskPriority = .userInitiated
    ) async -> NSImage? {
        let key = cacheKey(url, maxDimension)
        if let cached = cache.object(forKey: key) {
            return cached
        }
        if hasFailed(url) { return nil }

        if let task = inFlightTasks[key as String] {
            return await task.value
        }

        let task = Task.detached(priority: priority) { [weak self] () -> NSImage? in
            guard !Task.isCancelled,
                  let (data, _) = try? await URLSession.shared.data(from: url) else {
                // Download errors (offline, timeout, cancellation) are
                // transient — leave the URL retryable, exactly as the
                // pre-rewrite fetchImage/loadImage catch blocks did.
                return nil
            }
            guard let image = Self.decodeDownsampled(data, maxDimension: maxDimension) else {
                // The download succeeded but the bytes aren't image data —
                // a dead og:image link. Mark it failed (skip if we were
                // cancelled by clearCache, which just reset the set).
                if !Task.isCancelled { await self?.markFailed(url) }
                return nil
            }
            return image
        }
        inFlightTasks[key as String] = task
        let image = await task.value
        inFlightTasks[key as String] = nil
        if let image {
            cache.setObject(image, forKey: key, cost: Self.bitmapCost(of: image))
            recordAspectRatio(image, for: url)
            loadedCount += 1
        }
        return image
    }
}

#Preview {
    Text("Cards View")
}
