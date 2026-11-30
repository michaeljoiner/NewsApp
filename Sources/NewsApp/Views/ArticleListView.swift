import SwiftUI
import AppKit

struct ArticleListView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var uiState: UIStateStore
    @EnvironmentObject private var settings: SettingsStore
    @State private var visibleCount = 120
    /// Rows currently on screen, for deciding whether a refresh that adds
    /// stories above should scroll. A plain reference box: updating it on
    /// every row appear/disappear must not re-render the list.
    @State private var visibleRows = VisibleRowTracker()

    var body: some View {
        // One filter pass per body evaluation: the list and the empty-state
        // overlay share this snapshot. Each pass scans the whole sorted corpus
        // when a query is active, so evaluating the property twice doubled a
        // main-thread cost that's already ~50 ms at 50k articles.
        let filtered = filteredArticles
        VStack(spacing: 0) {
            // Polymarket sort picker bar
            if let polymarketFeed = selectedPolymarketFeed {
                HStack {
                    Image(systemName: "chart.pie")
                        .foregroundStyle(.purple)
                    Text("Polymarket")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("Sort:")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    PolymarketSortPicker(feed: polymarketFeed)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
                Divider()
            }

            // Main list
            listView(filtered)
            .modifier(ArticleListChromeModifier())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay {
            if filtered.isEmpty {
                emptyStateView
            }
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if !feedStore.hasLoadedArticles {
            // The library is still loading from disk; "No Articles" here
            // would flash on every launch.
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !uiState.searchText.isEmpty {
            ContentUnavailableView {
                Label("No Search Results", systemImage: "magnifyingglass")
            } description: {
                Text("No articles match “\(uiState.searchText)” in this selection. Sidebar counts include articles outside this search.")
            } actions: {
                Button("Clear Search") { uiState.searchText = "" }
            }
        } else if feedStore.selectedSidebarItem == .list(FeedStore.unreadID) {
            ContentUnavailableView(
                "All caught up",
                systemImage: "checkmark.circle",
                description: Text("You've read every story in your feeds.")
            )
        } else if let feed = selectedFailingFeed {
            ContentUnavailableView {
                Label("Couldn't Load \(feed.name)", systemImage: "exclamationmark.triangle")
            } description: {
                Text(Self.failureDescription(for: feed))
            } actions: {
                Button("Try Again") {
                    Task { await feedStore.refresh(feedID: feed.id, bypassThrottle: true) }
                }
            }
        } else {
            ContentUnavailableView(
                "No Articles",
                systemImage: "newspaper",
                description: Text("Refresh to load the latest stories.")
            )
        }
    }

    /// The selected single feed, when its most recent fetch failed.
    private var selectedFailingFeed: Feed? {
        guard case .feed(let id) = feedStore.selectedSidebarItem,
              let feed = feedStore.feed(withID: id), feed.failureCount > 0 else { return nil }
        return feed
    }

    private static func failureDescription(for feed: Feed) -> String {
        var parts: [String] = []
        if let status = feed.lastFailureStatus {
            let reason = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
            parts.append("The server responded with \(status) (\(reason)).")
        } else {
            parts.append("The last attempt to fetch this feed failed.")
        }
        if let attempt = feed.lastAttemptAt {
            parts.append("Last tried \(attempt.formatted(.relative(presentation: .named))).")
        }
        if feed.failureCount > 1 {
            parts.append("\(feed.failureCount) attempts in a row have failed.")
        }
        return parts.joined(separator: " ")
    }

    private var selectedPolymarketFeed: Feed? {
        guard case .feed(let feedID) = feedStore.selectedSidebarItem else { return nil }
        return feedStore.polymarketFeed(for: feedID)
    }

    private func listView(_ filtered: [Article]) -> some View {
        let articles = filtered.count <= visibleCount ? filtered : Array(filtered.prefix(visibleCount))
        let totalCount = filtered.count
        let lastID = articles.last?.id
        let showSource = feedStore.selectedSidebarItem?.listID != nil
        let firstID = articles.first?.id
        return ScrollViewReader { proxy in
        List(selection: $uiState.selectedArticleID) {
            let style: ArticleListStyle = settings.articleListStyle == .newspaper ? .newspaper : .standard
            ForEach(articles) { article in
                ArticleRow(article: article, feedName: feedStore.feedName(for: article.feedID), style: style, showSource: showSource)
                    .id(article.id)
                    .tag(Optional(article.id))
                    .onAppear {
                        visibleRows.ids.insert(article.id)
                        loadMoreIfNeeded(currentID: article.id, lastID: lastID, totalCount: totalCount)
                    }
                    .onDisappear { visibleRows.ids.remove(article.id) }
                    .contextMenu { ArticleContextMenu(article: article) }
            }
        }
        .tint(settings.themeAccent)
        .id(feedStore.selectedSidebarItem)
        .onAppear {
            scrollToTop(proxy, firstID: firstID)
        }
        .onChange(of: feedStore.selectedSidebarItem) { _, _ in
            visibleCount = 120
            uiState.selectedArticleID = nil
            scrollToTop(proxy, firstID: firstID)
        }
        .onChange(of: uiState.searchText) { _, _ in
            visibleCount = 120
            uiState.selectedArticleID = nil
            scrollToTop(proxy, firstID: firstID)
        }
        .onChange(of: articles.first?.id) { oldFirstID, newFirstID in
            // A refresh added stories above. Follow them only when the reader
            // was already at the top; someone scrolled down the list keeps
            // their place. (Selection and search changes scroll above.)
            if oldFirstID == nil || oldFirstID.map({ visibleRows.ids.contains($0) }) == true {
                scrollToTop(proxy, firstID: newFirstID)
            }
        }
        .onChange(of: uiState.articleNavScroll) { _, request in
            // Keyboard navigation only. Minimal scroll (no anchor) to reveal
            // the row one step past the selection, so the highlighted story
            // stays fully visible with the next one showing beyond it — but a
            // row that's already on screen isn't dragged to an edge. A mouse
            // click never posts this, so clicking a partially-visible row
            // doesn't yank the list around.
            guard let request else { return }
            withAnimation { proxy.scrollTo(request.revealID) }
        }
        .frame(maxHeight: .infinity)
        } // ScrollViewReader
    }

    private func scrollToTop(_ proxy: ScrollViewProxy, firstID: UUID?) {
        // Scroll the first story to the very top. Using the first article's id (instead of
        // a separate spacer row) means there's no extra reserved row height above it, so
        // its top spacing matches the gap between every other story.
        guard let firstID else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(firstID, anchor: .top)
        }
    }

    /// The same filter j/k navigation walks (title, summary, author), so the
    /// keyboard never lands on a story the list isn't showing.
    private var filteredArticles: [Article] {
        feedStore.filteredSortedArticles()
    }

    private func loadMoreIfNeeded(currentID: UUID, lastID: UUID?, totalCount: Int) {
        guard let lastID, currentID == lastID else { return }
        if visibleCount < totalCount {
            visibleCount += 80
        }
    }
}

struct ArticleRow: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var uiState: UIStateStore
    @EnvironmentObject private var settings: SettingsStore
    let article: Article
    let feedName: String?
    let style: ArticleListStyle
    let showSource: Bool

    var body: some View {
        let condensed = style == .newspaper && settings.listDensity == .compact
        let isSelected = uiState.selectedArticleID == article.id
        let metaSize = max(settings.articleMetaSize, settings.articleTitleSize * 0.72)
        let metaFont = settings.listFont(size: metaSize)

        // Muffled stories collapse to a one-line quiet stub. The row keeps its
        // tag/selection wiring, so clicking still opens the story.
        if feedStore.isMuffled(article.id) {
            muffledRow(isSelected: isSelected)
        } else if article.isPolymarketArticle {
            // Use special display for Polymarket articles
            polymarketRow(isSelected: isSelected, metaFont: metaFont)
        } else {
            standardRow(condensed: condensed, isSelected: isSelected, metaSize: metaSize, metaFont: metaFont)
        }
    }

    /// One quiet line: speaker.slash, the headline in tertiary, and the name
    /// of the muffle rule trailing — enough to see what was caught and why
    /// without the story taking a full row of attention.
    @ViewBuilder
    private func muffledRow(isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.slash")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Text(article.title)
                .font(settings.listFont(size: max(11, settings.articleTitleSize - 2)))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if let ruleName = feedStore.muffleRuleName(for: article.id) {
                Text(ruleName)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help("Muffled by the \"\(ruleName)\" rule")
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .listRowBackground(
            ZStack {
                if isSelected { Color.accentColor.opacity(0.25) }
                ListSelectionHighlightDisabler()
                ListTopInsetZeroer()
            }
        )
    }

    @ViewBuilder
    private func polymarketRow(isSelected: Bool, metaFont: Font) -> some View {
        HStack(alignment: .center, spacing: 0) {
            // Unread indicator column - fixed width, dot centered vertically
            ZStack(alignment: .trailing) {
                Color.clear
                    .frame(width: 14)
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .opacity(article.isRead ? 0 : 1)
                    .padding(.trailing, 4)
            }

            // Probability badge - compact colored badge
            if let data = article.polymarketData {
                Text("\(data.probabilityPercent)%")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(probabilityColor(data.probability))
                    )
                    .padding(.trailing, 10)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(article.title)
                    .font(settings.listFont(size: settings.articleTitleSize, weight: .semibold))
                    .lineLimit(2)
                    .foregroundStyle(headlineColor)

                // Stats row with leading label for multi-outcome
                VStack(alignment: .leading, spacing: 4) {
                    if let data = article.polymarketData {
                        // Show leading outcome label for multi-outcome markets
                        if data.isMultiOutcome, let label = data.leadingLabel, !label.isEmpty {
                            Text(label)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color(red: 0.55, green: 0.5, blue: 0.65))  // Muted purple
                                .lineLimit(nil)
                        }

                        HStack(spacing: 8) {
                            offlineIndicator
                            Label(data.formattedVolume24hr, systemImage: "chart.line.uptrend.xyaxis")
                                .font(metaFont)
                                .foregroundStyle(.secondary)

                            if let timeLeft = data.timeRemaining {
                                Label(timeLeft, systemImage: "clock")
                                    .font(metaFont)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            if article.isStarred {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                    .help("Bookmarked")
                    .accessibilityLabel("Bookmarked")
            }
        }
    }

    private func probabilityColor(_ probability: Double) -> Color {
        let percent = probability * 100
        if percent >= 60 {
            return Color(red: 0.2, green: 0.7, blue: 0.4)  // Muted green
        } else if percent >= 35 {
            return Color(red: 0.55, green: 0.55, blue: 0.6)  // Slate gray
        } else {
            return Color(red: 0.6, green: 0.45, blue: 0.45)  // Muted red-gray
        }
    }

    @ViewBuilder
    private func standardRow(condensed: Bool, isSelected: Bool, metaSize: CGFloat, metaFont: Font) -> some View {
        HStack(alignment: .top, spacing: 0) {
            // Unread indicator column. An invisible single line of the headline font sizes
            // this column to exactly one headline line, and the dot is centered over it —
            // so it stays aligned with the first headline line at any font size instead of
            // drifting with a fixed top padding.
            Text(" ")
                .font(headlineFont)
                .frame(width: 14)
                .overlay(alignment: .trailing) {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .opacity(article.isRead ? 0 : 1)
                        .padding(.trailing, 4)
                }

            // Main content - cleanly left aligned
            VStack(alignment: .leading, spacing: condensed ? 4 : 6) {
                Text(headlineText)
                    .font(headlineFont)
                    .textCase(condensed ? .uppercase : nil)
                    .foregroundStyle(headlineColor)

                if showSummary, let summary = article.summary, !summary.isEmpty {
                    Text(summary)
                        .font(settings.listFont(size: settings.articleSummarySize))
                        .foregroundStyle(.secondary)
                        .lineLimit(settings.listDensity.summaryLines)
                }

                ArticleMetadataFlow {
                    if let source = sourceText {
                        MetaPill(text: source, font: metaFont)
                    }
                    if let author = article.author, !author.isEmpty, !condensed {
                        Text(author)
                            .font(metaFont)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if hasPublishedDate {
                        ArticleMetadataTime(text: relativeTime, isDownloaded: article.hasContentText)
                            .font(metaFont)
                        if !condensed {
                            Text(absoluteTime)
                                .font(metaFont)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        offlineIndicator
                    }
                }

            }

            Spacer(minLength: 8)

            if article.isStarred {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                    .help("Bookmarked")
                    .accessibilityLabel("Bookmarked")
            }
        }
        .padding(.vertical, settings.listDensity == .comfortable ? 8 : 4)
        .contentShape(Rectangle())
        .listRowBackground(
            ZStack {
                if isSelected { Color.accentColor.opacity(0.25) }
                ListSelectionHighlightDisabler()
                ListTopInsetZeroer()
            }
        )
    }

    @ViewBuilder
    private var offlineIndicator: some View {
        if article.hasContentText {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 9, weight: .regular))
                .foregroundStyle(.secondary)
                .help("Article downloaded for offline reading")
                .accessibilityLabel("Article downloaded for offline reading")
        }
    }

    private var headlineText: String {
        if style == .newspaper && settings.listDensity == .compact {
            return article.title.uppercased()
        }
        return article.title
    }

    /// Headline color: the theme's content tint when it defines one (terminal
    /// amber), otherwise the standard primary/secondary read-state pair.
    private var headlineColor: Color {
        if let tint = settings.themeHeadline {
            return article.isRead ? tint.opacity(0.55) : tint
        }
        return article.isRead ? Color.secondary : Color.primary
    }

    private var headlineFont: Font {
        // Newspaper headlines run a touch larger than standard, but every story
        // gets the same size/weight — the top story is not treated specially.
        let baseSize = settings.articleTitleSize + (style == .newspaper ? 2 : 0)
        return settings.listFont(size: baseSize, weight: .semibold)
    }

    private var showSummary: Bool {
        if style == .newspaper {
            // Every story is treated the same: summaries in comfortable density,
            // headline-only in compact. The top story is not singled out.
            return settings.listDensity == .comfortable
        }
        return true
    }

    private var sourceText: String? {
        if showSource, let feedName = feedName {
            return feedName
        }
        return article.link?.host ?? feedName
    }

    private var relativeTime: String {
        guard let date = article.publishedAt else { return "" }
        return ArticleRow.relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private var absoluteTime: String {
        guard let date = article.publishedAt else { return "" }
        return ArticleRow.absoluteFormatter.string(from: date)
    }

    private var hasPublishedDate: Bool {
        article.publishedAt != nil
    }

    private static let absoluteFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let relativeFormatter = StoryRelativeDateFormatter()
}

/// Row formatting belongs to ArticleRow. The column always uses a full-width
/// list: AppKit's inset table style adds 10pt before row zero independently
/// of NSScrollView.contentInsets, exposing a strip above its selection.
struct ArticleListChromeModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.listStyle(.plain)
            .scrollIndicators(.automatic)
            .modifier(ZeroTopScrollMarginModifier())
            .modifier(HardScrollEdgeModifier())
    }
}

/// Removes the List's built-in top content inset so the first story sits flush under the
/// toolbar. `contentMargins` is macOS 14+, the deployment floor.
private struct ZeroTopScrollMarginModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.contentMargins(.top, 0, for: .scrollContent)
    }
}

/// Non-observable set of on-screen row IDs (see ArticleListView.visibleRows).
final class VisibleRowTracker {
    var ids: Set<UUID> = []
}

/// The one context menu for an article, shared by every list style.
struct ArticleContextMenu: View {
    @EnvironmentObject private var feedStore: FeedStore
    let article: Article

    var body: some View {
        Button(article.isRead ? "Mark as Unread" : "Mark as Read") {
            feedStore.markRead(article, isRead: !article.isRead)
        }
        Button(article.isStarred ? "Remove Bookmark" : "Bookmark") {
            feedStore.toggleStar(article)
        }
        if let link = article.link {
            Divider()
            Button("Open in Browser") {
                NSWorkspace.shared.open(link)
            }
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.absoluteString, forType: .string)
            }
            ShareLink(item: link, subject: Text(article.title)) {
                Text("Share\u{2026}")
            }
        }
    }
}

/// AppKit half of the flush-top treatment: `contentMargins` no longer
/// reaches the NSTableView-backed List, which keeps an ~8pt top content
/// inset — visible as a pane-colored strip above the first row, glaring
/// when that row is selected. Rides each row's background (already inside
/// the table's hierarchy) and zeroes the enclosing scroll view's insets.
struct ListTopInsetZeroer: NSViewRepresentable {
    func makeNSView(context: Context) -> Zeroer { Zeroer() }
    func updateNSView(_ nsView: Zeroer, context: Context) {}

    final class Zeroer: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            zero()
        }

        override func layout() {
            super.layout()
            zero()
        }

        private func zero() {
            guard let scroll = enclosingScrollView else { return }
            if scroll.automaticallyAdjustsContentInsets || scroll.contentInsets.top != 0 {
                scroll.automaticallyAdjustsContentInsets = false
                scroll.contentInsets = NSEdgeInsets()
            }
        }
    }
}

private struct HardScrollEdgeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            content
        }
    }
}

private struct MetaPill: View {
    let text: String
    let font: Font

    var body: some View {
        Text(text)
            .font(font)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            // A plain primary tint, not a material: materials vanish against
            // opaque dark rows (terminal), leaving the pill's padding to read
            // as a random indent on unselected rows.
            .background(Capsule().fill(Color.primary.opacity(0.08)))
    }
}

// MARK: - Polymarket Sort Picker

struct PolymarketSortPicker: View {
    @EnvironmentObject private var feedStore: FeedStore
    let feed: Feed

    private var currentSort: PolymarketSort {
        feed.polymarketConfig?.sort ?? .volume24hr
    }

    private var isLoading: Bool {
        feedStore.polymarketLoadingFeedID == feed.id
    }

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                Section("Sort By") {
                    ForEach(PolymarketSort.allCases) { sort in
                        Button {
                            feedStore.updatePolymarketSort(feedID: feed.id, sort: sort)
                        } label: {
                            HStack {
                                Text(sort.label)
                                if currentSort == sort {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        .disabled(isLoading)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down")
                    Text(currentSort.label)
                }
                .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isLoading)
    }
}

/// Turns off the table view's built-in selection highlight so the themed
/// `listRowBackground` shows through instead of the fixed system-accent fill.
/// macOS draws the List selection with `selectedContentBackgroundColor`, which
/// ignores the app tint — disabling it lets each appearance own its highlight.
struct ListSelectionHighlightDisabler: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in apply(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in apply(from: nsView) }
    }

    private func apply(from view: NSView?) {
        guard let view else { return }
        // The row-background view lives inside the table, so the enclosing
        // NSTableView is one of its ancestors. Fall back to the scroll view's
        // document view if the walk comes up empty.
        var ancestor = view.superview
        while let current = ancestor {
            if let table = current as? NSTableView {
                table.selectionHighlightStyle = .none
                return
            }
            ancestor = current.superview
        }
        if let table = view.enclosingScrollView?.documentView as? NSTableView {
            table.selectionHighlightStyle = .none
        }
    }
}

/// One text run gives time and its symbol the same font metrics and baseline
/// as the source, author and absolute date, including custom font families.
struct ArticleMetadataTime: View {
    let text: String
    let isDownloaded: Bool

    var body: some View {
        Group {
            if isDownloaded {
                Text("\(text) \(Image(systemName: "arrow.down.circle.fill"))")
                    .help("Article downloaded for offline reading")
                    .accessibilityLabel("\(text), article downloaded for offline reading")
            } else {
                Text(text)
            }
        }
        .monospacedDigit()
        .imageScale(.small)
        .lineLimit(1)
    }
}

/// Packs metadata into the available width, keeping time and download status together.
private struct ArticleMetadataFlow: Layout {
    private let spacing: CGFloat = 6
    private let rowSpacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (index, frame) in result.frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        let limit = max(0, width)
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowStart = 0
        var baselines: [CGFloat] = []
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var usedWidth: CGFloat = 0
        func finishRow() {
            for index in rowStart..<frames.count {
                frames[index].origin.y = y + ascent - baselines[index]
            }
            y += ascent + descent
        }
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let dimensions = subview.dimensions(in: ProposedViewSize(width: min(ideal.width, limit), height: nil))
            let size = CGSize(width: dimensions.width, height: dimensions.height)
            if x > 0 && x + size.width > limit {
                finishRow()
                x = 0
                y += rowSpacing
                rowStart = frames.count
                ascent = 0
                descent = 0
            }
            let baseline = dimensions[VerticalAlignment.firstTextBaseline]
            baselines.append(baseline)
            ascent = max(ascent, baseline)
            descent = max(descent, size.height - baseline)
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
        }
        finishRow()
        return (CGSize(width: usedWidth, height: y), frames)
    }
}
