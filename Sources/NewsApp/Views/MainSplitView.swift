import SwiftUI
import AppKit

/// Which of the three main columns keyboard input is routed to.
enum FocusedPane: Equatable {
    case sidebar, articleList, reader
}

/// Publishes the keyboard-focused pane to the three hosted columns so each can
/// draw its focus cue. Deliberately not part of `UIStateStore`: the sidebar
/// stays un-subscribed from UI state (search keystrokes, selection churn), and
/// this object only publishes when focus actually moves between panes.
final class PaneFocusModel: ObservableObject {
    @Published var pane: FocusedPane = .sidebar

    /// Live mirror of the sidebar's visibility for code called from the
    /// one-shot NSEvent key monitor. The monitor closure captures the view
    /// struct at registration, and `@AppStorage` reads from that stale copy
    /// are frozen at their launch value (`@State` stays live; `@AppStorage`
    /// does not) — the view syncs this on appear and on every change instead.
    /// Not published: nothing renders from it.
    var isSidebarVisible = true

    /// Whether the focus cue is drawn at all. Keyboard navigation shows it,
    /// any mouse press hides it — mouse users always know where they clicked,
    /// so the cue only earns its pixels while the keyboard is driving
    /// (the `:focus-visible` convention).
    @Published private(set) var showsIndicator = false

    /// The selection-sync `onChange`s assign on every navigation keystroke;
    /// publishing only real moves keeps the three subscribed panes from
    /// re-rendering per key.
    func move(to pane: FocusedPane) {
        if self.pane != pane { self.pane = pane }
    }

    func keyboardDidNavigate() {
        if !showsIndicator { showsIndicator = true }
    }

    func pointerDidInteract() {
        if showsIndicator { showsIndicator = false }
    }
}

/// The single hairline color for all window chrome edges — the header bar's
/// bottom rule and the split-view column dividers. One source of truth so the
/// two can never drift apart: near-invisible dark lines in both directions
/// (a whisper of black on light themes, a deeper black on dark themes).
enum ChromeHairline {
    static func color(wash: Color?, darkAppearance: Bool) -> NSColor {
        color(wash: wash.map { NSColor($0) }, darkAppearance: darkAppearance)
    }

    static func color(wash: NSColor?, darkAppearance: Bool) -> NSColor {
        let isDark: Bool
        if let rgb = wash?.usingColorSpace(.sRGB) {
            let luminance = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
            isDark = luminance <= 0.5
        } else {
            isDark = darkAppearance
        }
        return isDark ? NSColor(white: 0.0, alpha: 0.55) : NSColor(white: 0.0, alpha: 0.06)
    }
}

struct MainSplitView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var uiState: UIStateStore
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var showingFeedManager = false
    @EnvironmentObject private var deepLinkRouter: DeepLinkRouter
    @State private var routeError: String?
    @State private var showingNewspaper = false
    @State private var showingTVView = false
    /// Whether the left nav (feed sidebar) column is shown. Persisted so a hidden
    /// sidebar stays hidden across launches; its width is persisted separately.
    @AppStorage("sidebarVisible") private var showSidebar = true
    @State private var showReaderPane = true
    @State private var isReaderExpanded = false
    @StateObject private var paneFocus = PaneFocusModel()
    @State private var previewImageURL: URL?
    @State private var keyMonitor: Any?
    @State private var mouseMonitor: Any?
    /// The NSWindow hosting this view, resolved by HostingWindowReader. The
    /// key monitor is app-wide; it must ignore events destined for any other
    /// window (Settings, sibling main windows).
    @State private var hostWindow: NSWindow?
    @State private var pendingMarkAllScope: SidebarSelection?
    @State private var pendingMarkAllCount: Int = 0
    /// The overlay (newspaper/TV) a search interrupted, so it can be restored
    /// when the query is cleared. nil when search started from the columns list.
    @State private var preSearchOverlay: PreSearchOverlay?

    /// Show a confirmation dialog when Mark All as Read would affect more than this many articles.
    private let markAllConfirmThreshold = 25

    private enum PreSearchOverlay {
        case newspaper, tv
    }

    private var isMainView: Bool {
        !showingTVView && !showingNewspaper && !isReaderExpanded
    }

    // MARK: - Unified Toolbar (structurally stable: always 2 ToolbarItems)

    // MARK: - Header title (based on sidebar selection)

    private var headerTitle: String {
        guard let selection = feedStore.selectedSidebarItem else { return "All Feeds" }
        switch selection {
        case .feed(let id):
            return feedStore.feedName(for: id) ?? "Feed"
        case .list(let id):
            if id == FeedStore.allFeedsID { return "All Feeds" }
            if id == FeedStore.favoritesID { return "Bookmarks" }
            return feedStore.listName(for: id) ?? "Feeds"
        case .category(let name, _):
            return name
        case .account(let id):
            return feedStore.accountsStore.account(for: id)?.sidebarDisplayName ?? "Account"
        case .topic(let id):
            return feedStore.topicName(for: id) ?? "Topic"
        case .radioBrowse:
            return "Radio"
        case .radioFavorites:
            return "Favorite Stations"
        case .radioStation:
            return "Radio"
        case .radioCategory:
            return "Radio"
        case .radioUserStations:
            return "My Stations"
        }
    }

    // MARK: - Main toolbar

    // The item set never changes structurally (NSToolbar reconciliation
    // drops items that come and go); only their contents change. Overlay
    // views live outside the NavigationStack for the same reason.
    @ToolbarContentBuilder
    private var unifiedToolbarContent: some ToolbarContent {
        plainToolbarItem(.navigation) {
            Button {
                showSidebar.toggle()
            } label: {
                Label(showSidebar ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.leading")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(showSidebar ? "Hide Sidebar (\u{2303}\u{2318}S)" : "Show Sidebar (\u{2303}\u{2318}S)")
        }

        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) { toolbarTitle }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) { toolbarTitle }
        }

        // One item for the whole action cluster: separate ToolbarItems get
        // NSToolbar inter-item spacing plus macOS 26 per-item padding, which
        // produced uneven gaps. Inside one HStack the rhythm is explicit.
        plainToolbarItem(.navigation) { toolbarActionCluster }

        plainToolbarItem(.primaryAction) { mainToolbarTrailingContent }
    }

    /// A toolbar item with no shared glass background, so its icons sit
    /// directly on the toolbar instead of inside a capsule (macOS 26 groups
    /// adjacent items into one automatically).
    @ToolbarContentBuilder
    private func plainToolbarItem<Content: View>(
        _ placement: ToolbarItemPlacement,
        @ViewBuilder content: () -> Content
    ) -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: placement, content: content)
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: placement, content: content)
        }
    }

    private var addSourceButton: some View {
        Button {
            showingFeedManager = true
        } label: {
            Label("Add Feed", systemImage: "plus")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("Add Feed")
    }

    /// Fixed-width, leading-aligned slot so the icons after it never move
    /// when the sidebar selection (and thus the title) changes.
    private var toolbarTitle: some View {
        Text(headerTitle)
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: 76, alignment: .leading)
            .help(headerTitle)
    }

    /// Layout trio, add, refresh and mark-all-read with one consistent
    /// 14pt gap between groups (8pt inside the layout trio).
    private var toolbarActionCluster: some View {
        let unread = markAllAsReadUnreadCount
        return HStack(spacing: 14) {
            layoutButtons
            addSourceButton
            RefreshToolbarControl()
            Button {
                requestMarkAllAsRead()
            } label: {
                Label("Mark All as Read", systemImage: "checkmark.circle")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(markAllAsReadTooltip(count: unread))
            .disabled(unread == 0)
        }
    }

    private var currentLayout: MainLayoutMode {
        if showingTVView { return .tv }
        if showingNewspaper { return .cards }
        return .columns
    }

    /// Columns / Cards / TV as plain icon buttons; the active mode is shown
    /// by the filled symbol and accent tint. Radio has no articles to lay
    /// out, so Cards and TV are disabled there (radio selection already
    /// returns the window to Columns).
    private var layoutButtons: some View {
        HStack(spacing: 8) {
            layoutButton(.columns, symbol: "rectangle.split.3x1", filled: "rectangle.split.3x1.fill",
                         label: "Columns", help: "Columns (1)")
            layoutButton(.cards, symbol: "square.grid.2x2", filled: "square.grid.2x2.fill",
                         label: "Cards", help: "Cards (2)")
            layoutButton(.tv, symbol: "tv", filled: "tv.fill",
                         label: "TV", help: "TV (3)")
        }
    }

    private func layoutButton(_ mode: MainLayoutMode, symbol: String, filled: String,
                              label: String, help: String) -> some View {
        let selected = currentLayout == mode
        return Button {
            setLayout(mode)
        } label: {
            Label(label, systemImage: selected ? filled : symbol)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(selected ? Color.accentColor : Color.primary)
        .disabled(isRadioSelected && mode != .columns)
        .help(isRadioSelected && mode != .columns ? "Cards and TV aren't available for radio" : help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func setLayout(_ mode: MainLayoutMode) {
        switch mode {
        case .columns:
            showingNewspaper = false
            showingTVView = false
            // "Columns" means the standard three-pane layout. A stale
            // expanded reader from before an overlay was opened would
            // otherwise resurface here, full screen, possibly with no
            // article selected.
            isReaderExpanded = false
        case .cards:
            guard !isRadioSelected else { return }
            showingTVView = false
            showingNewspaper = true
        case .tv:
            guard !isRadioSelected else { return }
            showingNewspaper = false
            showingTVView = true
        }
    }

    private func performArticleMenuAction(_ action: ArticleMenuAction) {
        switch action {
        case .next: feedStore.navigateArticle(direction: 1)
        case .previous: feedStore.navigateArticle(direction: -1)
        case .toggleBookmark: feedStore.toggleStarCurrentArticle()
        case .toggleRead: feedStore.toggleReadCurrentArticle()
        case .openInBrowser: feedStore.openCurrentArticleInBrowser()
        }
    }

    /// Screenshot-staging commands (see the SCREENSHOT_STAGE-gated onReceive):
    /// "columns" / "cards" / "tv" switch layouts, "select:<n>" selects the nth
    /// article of the current list, "sidebar:<name>" selects a feed or topic
    /// by name ("sidebar:all" / "sidebar:unread" for the built-in lists).
    private func handleStageCommand(_ command: String) {
        switch command {
        case "columns": setLayout(.columns)
        case "cards": setLayout(.cards)
        case "tv": setLayout(.tv)
        case "expandReader":
            if uiState.selectedArticleID != nil { isReaderExpanded = true }
        case "collapseReader": isReaderExpanded = false
        case "closeSheet":
            showingFeedManager = false
            pendingMarkAllScope = nil
        case "markAllRead": requestMarkAllAsRead()
        case "confirmMarkAll":
            // Accepts the Mark All as Read confirmation dialog, if it is up.
            if let scope = pendingMarkAllScope { feedStore.markAllAsRead(for: scope) }
            pendingMarkAllScope = nil
        default:
            if command.hasPrefix("openArticle:"), let index = Int(command.dropFirst("openArticle:".count)) {
                // Like select:, but also brings the reader pane into view.
                let list = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
                if list.indices.contains(index) {
                    isReaderExpanded = false
                    showReaderPane = true
                    uiState.selectedArticleID = list[index].id
                }
            } else if command.hasPrefix("manageSources") {
                // manageSources[:accounts|addSource|feeds|categories|topics|rules]
                StageHarness.pendingManagerTab = command.contains(":")
                    ? String(command.drop { $0 != ":" }.dropFirst()) : nil
                showingFeedManager = true
                if let tab = StageHarness.pendingManagerTab {
                    NotificationCenter.default.post(name: .stageViewCommand, object: "managerTab:\(tab)")
                }
            } else if command.hasPrefix("select:"), let index = Int(command.dropFirst("select:".count)) {
                let list = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
                if list.indices.contains(index) {
                    uiState.selectedArticleID = list[index].id
                }
            } else if command.hasPrefix("selectTitle:") {
                let needle = String(command.dropFirst("selectTitle:".count))
                let list = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
                if let match = list.first(where: { $0.title.localizedCaseInsensitiveContains(needle) }) {
                    uiState.selectedArticleID = match.id
                }
            } else if command.hasPrefix("sidebar:") {
                let name = String(command.dropFirst("sidebar:".count))
                if name == "all" {
                    feedStore.selectedSidebarItem = .list(FeedStore.allFeedsID)
                } else if name == "unread" {
                    feedStore.selectedSidebarItem = .list(FeedStore.unreadID)
                } else if let topic = feedStore.topics.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    feedStore.selectedSidebarItem = .topic(topic.id)
                } else if let feed = feedStore.feeds.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    feedStore.selectedSidebarItem = .feed(feed.id)
                }
            } else if command == "toggleSidebar" {
                // Screenshot-stage only: exercises the column show/hide path
                // hands-free (ghost-divider regression testing).
                showSidebar.toggle()
            } else if command.hasPrefix("readerWidth:"), let width = Double(command.dropFirst("readerWidth:".count)) {
                // Screenshot-stage only: divider drags can't be scripted, so
                // move the content/reader divider directly — same delegate
                // re-tile path (ghost-divider regression testing).
                if let split = stagedSplitView() {
                    let index = split.arrangedSubviews.count - 2
                    if index >= 0 {
                        split.setPosition(split.bounds.width - CGFloat(width) - split.dividerThickness,
                                          ofDividerAt: index)
                    }
                }
            } else if command.hasPrefix("dragReaderDivider:"), let delta = Double(command.dropFirst("dragReaderDivider:".count)) {
                // Screenshot-stage only: replay a real divider drag through
                // the queue — mouseDown enters NSSplitView's tracking loop,
                // which then consumes the queued drags and mouse-up. This is
                // the path setPosition can't reach (ghost-divider testing).
                if let split = stagedSplitView(), let window = split.window {
                    let index = split.arrangedSubviews.count - 2
                    if index >= 0 {
                        let leftPane = split.arrangedSubviews[index]
                        let start = split.convert(
                            NSPoint(x: leftPane.frame.maxX + split.dividerThickness / 2,
                                    y: split.bounds.height / 2), to: nil)
                        var timestamp = ProcessInfo.processInfo.systemUptime
                        func mouse(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent? {
                            timestamp += 0.01
                            return NSEvent.mouseEvent(
                                with: type, location: point, modifierFlags: [],
                                timestamp: timestamp, windowNumber: window.windowNumber,
                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                        }
                        let down = mouse(.leftMouseDown, start)
                        let steps = 16
                        var drags: [NSEvent] = []
                        for i in 1...steps {
                            let p = NSPoint(x: start.x + CGFloat(delta) * CGFloat(i) / CGFloat(steps),
                                            y: start.y)
                            mouse(.leftMouseDragged, p).map { drags.append($0) }
                        }
                        mouse(.leftMouseUp, NSPoint(x: start.x + CGFloat(delta), y: start.y))
                            .map { drags.append($0) }
                        // Queue the drags/up first, then deliver the down
                        // straight to the split view: its tracking loop
                        // consumes the queued events and returns at mouse-up.
                        if let down {
                            drags.forEach { NSApp.postEvent($0, atStart: false) }
                            split.mouseDown(with: down)
                        }
                    }
                }
            } else if command.hasPrefix("snapshot:") {
                // Screenshot-stage only: render the whole window content into
                // the sandbox container (tmp/<name>.png) for visual checks
                // when screen-recording TCC is lapsed. layer.render re-draws,
                // so this shows current UI state (vibrancy and WKWebView
                // content excepted) — fine for layout/chrome verification.
                let name = String(command.dropFirst("snapshot:".count))
                if let root = hostWindow?.contentView, let layer = root.layer {
                    let scale = hostWindow?.backingScaleFactor ?? 2
                    let w = Int(root.bounds.width * scale)
                    let h = Int(root.bounds.height * scale)
                    if w > 0, h > 0,
                       let space = CGColorSpace(name: CGColorSpace.sRGB),
                       let ctx = CGContext(data: nil, width: w, height: h,
                                           bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                        ctx.scaleBy(x: scale, y: scale)
                        DividerPaintAudit.suspended = true
                        layer.render(in: ctx)
                        DividerPaintAudit.suspended = false
                        let dir = NSHomeDirectory() + "/tmp"
                        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                        if let image = ctx.makeImage() {
                            let rep = NSBitmapImageRep(cgImage: image)
                            try? rep.representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: dir + "/\(name).png"))
                        }
                    }
                }
            } else if command.hasPrefix("dividerAudit:") {
                // Screenshot-stage only, and TCC-free (screen-recording
                // approval lapses block screencapture): render the split
                // view's OWN layer — which holds nothing but the painted
                // dividers, stale pixels included — with the pane layers
                // hidden, and dump the column frames beside it. A hairline
                // strip that doesn't sit between two column frames is a
                // ghost. Files land in the sandbox container under tmp/.
                let name = String(command.dropFirst("dividerAudit:".count))
                if let split = stagedSplitView(), let layer = split.layer {
                    // Snapshot BEFORE the render below: render(in:) re-invokes
                    // drawDivider, which would refresh this map and hide
                    // exactly the staleness the audit exists to catch.
                    let painted = DividerPaintAudit.lastPainted
                    let scale = split.window?.backingScaleFactor ?? 2
                    let w = Int(split.bounds.width * scale)
                    let h = Int(split.bounds.height * scale)
                    if w > 0, h > 0,
                       let space = CGColorSpace(name: CGColorSpace.sRGB),
                       let ctx = CGContext(data: nil, width: w, height: h,
                                           bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                        ctx.scaleBy(x: scale, y: scale)
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        let paneLayers = split.arrangedSubviews.compactMap(\.layer)
                        paneLayers.forEach { $0.isHidden = true }
                        DividerPaintAudit.suspended = true
                        layer.render(in: ctx)
                        DividerPaintAudit.suspended = false
                        paneLayers.forEach { $0.isHidden = false }
                        CATransaction.commit()
                        let dir = NSHomeDirectory() + "/tmp"
                        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                        if let image = ctx.makeImage() {
                            let rep = NSBitmapImageRep(cgImage: image)
                            try? rep.representation(using: .png, properties: [:])?
                                .write(to: URL(fileURLWithPath: dir + "/\(name).png"))
                        }
                        var lines = ["bounds=\(split.bounds)", "scale=\(scale)"]
                        for (i, sub) in split.arrangedSubviews.enumerated() {
                            lines.append("sub\(i)=\(sub.frame)")
                        }
                        for (i, rect) in painted.sorted(by: { $0.key < $1.key }) {
                            lines.append("painted\(i)=\(rect)")
                        }
                        try? lines.joined(separator: "\n")
                            .write(toFile: dir + "/\(name).txt", atomically: true, encoding: .utf8)
                    }
                }
            }
        }
    }

    /// The window's column NSSplitView, for the screenshot-stage commands
    /// that exercise divider layout hands-free.
    private func stagedSplitView() -> NSSplitView? {
        func find(_ view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView { return split }
            for sub in view.subviews {
                if let found = find(sub) { return found }
            }
            return nil
        }
        guard let root = hostWindow?.contentView else { return nil }
        return find(root)
    }

    /// Tint of the 1px rule under the header bar: the same ChromeHairline the
    /// column dividers use, so the two always match exactly.
    private var headerHairlineColor: Color? {
        Color(nsColor: ChromeHairline.color(wash: settings.themeWash, darkAppearance: colorScheme == .dark))
    }

    // MARK: - Mark All as Read

    /// Cards and TV layouts only make sense for article feeds. Radio selections
    /// don't have articles to render, so we disable those toggles outright.
    private var isRadioSelected: Bool {
        guard let selection = feedStore.selectedSidebarItem else { return false }
        switch selection {
        case .radioBrowse, .radioStation, .radioCategory, .radioFavorites, .radioUserStations:
            return true
        default:
            return false
        }
    }

    private var markAllAsReadUnreadCount: Int {
        feedStore.badgeCount(for: feedStore.selectedSidebarItem, mode: .unread)
    }

    private func markAllAsReadTooltip(count: Int) -> String {
        guard count > 0 else { return "Mark All as Read" }
        let scope = scopeName(for: feedStore.selectedSidebarItem) ?? "this view"
        let noun = count == 1 ? "article" : "articles"
        return "Mark all \(count) \(noun) in \(scope) as read"
    }

    private func requestMarkAllAsRead() {
        // Never nil: the confirmation dialog is shown by a non-nil pending
        // scope, so a nil one would drop the request silently.
        let scope = SidebarSelection.bulkActionScope(for: feedStore.selectedSidebarItem)
        // Count what will actually be marked (hidden duplicates included).
        let count = feedStore.markAllAsReadCount(for: scope)
        guard count > 0 else { return }
        if count > markAllConfirmThreshold {
            pendingMarkAllScope = scope
            pendingMarkAllCount = count
        } else {
            feedStore.markAllAsRead(for: scope)
        }
    }

    private var markAllConfirmationTitle: String {
        let scope = scopeName(for: pendingMarkAllScope) ?? "this view"
        let noun = pendingMarkAllCount == 1 ? "article" : "articles"
        return "Mark \(pendingMarkAllCount) \(noun) in \(scope) as read?"
    }

    private func scopeName(for selection: SidebarSelection?) -> String? {
        guard let selection else { return "All Feeds" }
        switch selection {
        case .feed(let id):
            return feedStore.feedName(for: id)
        case .list(let id):
            return feedStore.listName(for: id)
        case .category(let name, _):
            return name
        case .account(let id):
            return feedStore.accountsStore.account(for: id)?.sidebarDisplayName
        case .topic(let id):
            return feedStore.topicName(for: id)
        case .radioBrowse, .radioStation, .radioCategory, .radioFavorites, .radioUserStations:
            return nil
        }
    }

    private var mainToolbarTrailingContent: some View {
        HStack(spacing: 8) {
            HeaderSearchField(uiState: uiState)

            SettingsLink {
                Label("Settings", systemImage: "gearshape")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Settings")

            if !showReaderPane {
                Button {
                    withAnimation { showReaderPane = true }
                } label: {
                    Label("Show Reader", systemImage: "sidebar.trailing")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Show Reader")
            }
        }
    }

    // Stable content for NavigationStack — NEVER changes structurally.
    // Overlay views (Cards, TV, Expanded Reader) live OUTSIDE NavigationStack
    // so they cannot disrupt macOS NSToolbar item reconciliation.
    private var stableMainContent: some View {
        MainPanesView(
            showSidebar: $showSidebar,
            showReaderPane: $showReaderPane,
            isReaderExpanded: $isReaderExpanded,
            paneFocus: paneFocus
        )
    }

    // MARK: - Keyboard Navigation

    private var hasRadioFavorites: Bool {
        !RadioStore.shared.favorites.isEmpty
    }
    private var hasUserStations: Bool {
        !RadioStore.shared.userStations.isEmpty
    }

    /// When focus enters the article-list pane, make sure a row is selected so the user
    /// gets immediate visual feedback that keyboard input is now driving this column.
    /// Skip if the existing selection is still valid for the current filtered list.
    private func ensureArticleSelected() {
        let articles = feedStore.filteredSortedArticles()
        guard !articles.isEmpty else { return }
        if let id = uiState.selectedArticleID, articles.contains(where: { $0.id == id }) {
            return
        }
        uiState.selectedArticleID = articles.first?.id
    }

    private func moveFocusLeft() {
        paneFocus.keyboardDidNavigate()
        switch paneFocus.pane {
        case .reader:
            paneFocus.pane = .articleList
        case .articleList:
            // A hidden sidebar can't take focus — arrows would silently change
            // the source selection with no visual feedback.
            if paneFocus.isSidebarVisible {
                paneFocus.pane = .sidebar
            }
        case .sidebar:
            break
        }
    }

    private func moveFocusRight() {
        paneFocus.keyboardDidNavigate()
        switch paneFocus.pane {
        case .sidebar:
            // Don't move focus into an empty article list — the user would be "in" the
            // middle column with nothing to act on and no visual cue that pressing right
            // again won't help. Keep focus on the sidebar so up/down can find content.
            guard !feedStore.filteredSortedArticles().isEmpty else { return }
            paneFocus.pane = .articleList
            ensureArticleSelected()
        case .articleList:
            if showReaderPane {
                paneFocus.pane = .reader
            } else if uiState.selectedArticleID != nil {
                withAnimation { showReaderPane = true }
                paneFocus.pane = .reader
            }
        case .reader:
            break
        }
    }

    private func navigateUp() {
        paneFocus.keyboardDidNavigate()
        switch paneFocus.pane {
        case .sidebar:
            feedStore.navigateSidebar(direction: -1, settings: settings, radioEnabled: settings.radioEnabled, hasRadioFavorites: hasRadioFavorites, hasUserStations: hasUserStations)
        case .articleList:
            feedStore.navigateArticle(direction: -1)
        case .reader:
            NotificationCenter.default.post(name: .scrollReader, object: nil, userInfo: ["direction": -1])
        }
    }

    private func navigateDown() {
        paneFocus.keyboardDidNavigate()
        switch paneFocus.pane {
        case .sidebar:
            feedStore.navigateSidebar(direction: 1, settings: settings, radioEnabled: settings.radioEnabled, hasRadioFavorites: hasRadioFavorites, hasUserStations: hasUserStations)
        case .articleList:
            feedStore.navigateArticle(direction: 1)
        case .reader:
            NotificationCenter.default.post(name: .scrollReader, object: nil, userInfo: ["direction": 1])
        }
    }

    private func handleEnter() {
        paneFocus.keyboardDidNavigate()
        switch paneFocus.pane {
        case .sidebar:
            paneFocus.pane = .articleList
        case .articleList:
            if uiState.selectedArticleID != nil {
                if showReaderPane {
                    paneFocus.pane = .reader
                }
            }
        case .reader:
            if uiState.selectedArticleID != nil {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isReaderExpanded = true
                }
            }
        }
    }

    private func handleEscape() {
        paneFocus.keyboardDidNavigate()
        switch paneFocus.pane {
        case .sidebar:
            break
        case .articleList:
            uiState.selectedArticleID = nil
            if paneFocus.isSidebarVisible {
                paneFocus.pane = .sidebar
            }
        case .reader:
            paneFocus.pane = .articleList
        }
    }

    private func handleSpace(backward: Bool) {
        paneFocus.keyboardDidNavigate()
        switch paneFocus.pane {
        case .sidebar:
            // On a collapsible row (account/category header), space toggles
            // the fold — the keyboard's counterpart to clicking the folder or
            // chevron. Other rows keep space's move-into-articles behavior.
            switch feedStore.selectedSidebarItem {
            case .account(let id):
                settings.toggleAccountCollapsed(id)
            case .category(let name, _):
                settings.toggleCategoryCollapsed(name)
            default:
                paneFocus.pane = .articleList
            }
        case .articleList:
            if uiState.selectedArticleID != nil && showReaderPane {
                paneFocus.pane = .reader
            }
        case .reader:
            // Page the article, like Space in Safari; Shift-Space pages back.
            NotificationCenter.default.post(name: .scrollReader, object: nil,
                                            userInfo: ["direction": backward ? -1 : 1, "unit": "page"])
        }
    }

    /// Down, up, space, page down, page up, end, home.
    private static let readerScrollKeyCodes: Set<UInt16> = [125, 126, 49, 121, 116, 119, 115]

    /// Lets the focused reader scroll itself. Returns nil when the event
    /// should go through the pane navigation below.
    ///
    /// The reader pane used to be focused only logically: the window's first
    /// responder stayed on the article list's table and this monitor turned
    /// every arrow into a `.scrollReader` post, which the reader document web
    /// view (the view most stories render in) never observed, so up/down did
    /// nothing; page up/down and home/end fell through to the table and moved
    /// the list. Now the reader view is first responder while its pane is
    /// focused, and its scroll keys are left for it to handle natively.
    private func routeReaderScrollKey(_ event: NSEvent) -> Bool? {
        let window = event.window
        let readerHasFocus = ReaderKeyboardFocus.isReaderScrollTarget(window?.firstResponder)

        // A click into the story makes it first responder; follow it.
        if readerHasFocus, paneFocus.pane != .reader {
            paneFocus.move(to: .reader)
        }

        guard paneFocus.pane == .reader,
              Self.readerScrollKeyCodes.contains(event.keyCode) else { return nil }
        if readerHasFocus { return false }

        // Focus slipped (the reader view was rebuilt for another story, or a
        // click landed elsewhere). Hand it back, and if the reader took it,
        // let AppKit deliver this key there.
        ReaderKeyboardFocus.focusReader(in: window)
        if ReaderKeyboardFocus.isReaderScrollTarget(window?.firstResponder) {
            return false
        }

        // No focusable reader on screen (Preview mode's web page, which keeps
        // its own keys): scroll it by notification.
        let shift = event.modifierFlags.contains(.shift)
        let (direction, unit): (Int, String) = switch event.keyCode {
        case 126: (-1, "line")
        case 49: (shift ? -1 : 1, "page")
        case 121: (1, "page")
        case 116: (-1, "page")
        case 119: (1, "document")
        case 115: (-1, "document")
        default: (1, "line")
        }
        NotificationCenter.default.post(name: .scrollReader, object: nil,
                                        userInfo: ["direction": direction, "unit": unit])
        return true
    }

    /// Sends a paging key to the overlay on top. Left alone, these keys reach
    /// the hidden sidebar's table and scroll that instead.
    private static func postPagingKey(_ keyCode: UInt16, to name: Notification.Name) {
        let direction = keyCode == 121 || keyCode == 119 ? 1 : -1
        let unit = keyCode == 121 || keyCode == 116 ? "page" : "document"
        NotificationCenter.default.post(name: name, object: nil,
                                        userInfo: ["direction": direction, "unit": unit])
    }

    private func handleKeyboardEvent(_ event: NSEvent) -> Bool {
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            return false
        }

        if previewImageURL != nil {
            if event.keyCode == 53 {
                previewImageURL = nil
                return true
            }
            // Consume everything else: unconsumed keys reach the hidden
            // table views and change the article selection (and reader)
            // underneath the full-window preview.
            return true
        }

        // ESC closes the Newspaper / TV / expanded reader overlays. We handle
        // it here (above the `isMainView` gate) instead of via `.focusable() +
        // .onKeyPress` on those views because focusable wraps an NSResponder
        // that on macOS 26 absorbs mouse-wheel events meant for the inner
        // ScrollView.
        if event.keyCode == 53 {
            if isReaderExpanded {
                isReaderExpanded = false
                return true
            }
            // Newspaper's own expanded reader: collapse it back to the
            // newspaper instead of closing the whole newspaper overlay.
            if ExpandedReaderPresence.isActive {
                NotificationCenter.default.post(name: .collapseExpandedReader, object: nil)
                return true
            }
            // Newspaper's reader popout: close just the modal.
            if ReaderPopoutPresence.isActive {
                NotificationCenter.default.post(name: .closeReaderPopout, object: nil)
                return true
            }
            if showingNewspaper {
                showingNewspaper = false
                return true
            }
            // TV view's article reader: close just the modal, not the
            // whole broadcast.
            if TVReaderPresence.isActive {
                NotificationCenter.default.post(name: .closeTVReader, object: nil)
                return true
            }
            if showingTVView {
                showingTVView = false
                return true
            }
        }

        // Expanded reader: handle keys here in the monitor. The SwiftUI
        // .onKeyPress on the overlay never reliably has focus — unhandled
        // events fall through to the hidden article list's NSTableView, whose
        // native arrow handling changes the selection (up/down jumped between
        // stories and left/right did nothing).
        if isReaderExpanded || ExpandedReaderPresence.isActive || ReaderPopoutPresence.isActive || TVReaderPresence.isActive {
            switch event.keyCode {
            case 126: // up — scroll the article, like everywhere else
                NotificationCenter.default.post(name: .scrollReader, object: nil, userInfo: ["direction": -1])
                return true
            case 125: // down
                NotificationCenter.default.post(name: .scrollReader, object: nil, userInfo: ["direction": 1])
                return true
            case 123: // left — previous story
                feedStore.navigateArticle(direction: -1)
                return true
            case 124: // right — next story
                feedStore.navigateArticle(direction: 1)
                return true
            case 49 where TVReaderPresence.isActive:
                // Space is consumed over the TV overlay: transport is paused
                // while the reader is up, and the hidden table views must not
                // see the event.
                return true
            case 121, 116, 119, 115: // page down, page up, end, home
                Self.postPagingKey(event.keyCode, to: .scrollReader)
                return true
            case 49: // space pages the article; shift-space pages back
                NotificationCenter.default.post(name: .scrollReader, object: nil,
                    userInfo: ["direction": event.modifierFlags.contains(.shift) ? -1 : 1, "unit": "page"])
                return true
            default:
                break
            }
            switch event.charactersIgnoringModifiers?.lowercased() ?? "" {
            case "k":
                feedStore.navigateArticle(direction: -1)
                return true
            case "j":
                feedStore.navigateArticle(direction: 1)
                return true
            case "s":
                feedStore.toggleStarCurrentArticle()
                return true
            case "u":
                feedStore.toggleReadCurrentArticle()
                return true
            case "o":
                feedStore.openCurrentArticleInBrowser()
                return true
            default:
                return false
            }
        }

        // Newspaper overlay: arrows (and j/k, space) scroll the edition
        // itself. Without this gate the monitor returns false below
        // (isMainView is false with the overlay up) and the events reach the
        // hidden sidebar's NSTableView, whose native arrow handling silently
        // changes the source selection underneath the newspaper.
        if showingNewspaper {
            switch event.keyCode {
            case 126: // up
                NotificationCenter.default.post(name: .scrollNewspaper, object: nil, userInfo: ["direction": -1])
                return true
            case 125: // down
                NotificationCenter.default.post(name: .scrollNewspaper, object: nil, userInfo: ["direction": 1])
                return true
            case 123, 124: // left/right — consumed so they never traverse sources
                return true
            case 121, 116, 119, 115: // page down, page up, end, home
                Self.postPagingKey(event.keyCode, to: .scrollNewspaper)
                return true
            case 49: // space pages through the edition; shift-space pages back
                let direction = event.modifierFlags.contains(.shift) ? -1 : 1
                NotificationCenter.default.post(name: .scrollNewspaper, object: nil, userInfo: ["direction": direction, "unit": "page"])
                return true
            default:
                break
            }
            switch event.charactersIgnoringModifiers?.lowercased() ?? "" {
            case "k":
                NotificationCenter.default.post(name: .scrollNewspaper, object: nil, userInfo: ["direction": -1])
                return true
            case "j":
                NotificationCenter.default.post(name: .scrollNewspaper, object: nil, userInfo: ["direction": 1])
                return true
            default:
                break
            }
        }

        // TV overlay: transport keys post the notifications TVView observes.
        // Same reasoning as the newspaper gate above — with the overlay up,
        // isMainView is false, so anything the monitor doesn't consume falls
        // through to the hidden sidebar/list table views and silently changes
        // their selection. Command shortcuts are unaffected: modified events
        // already returned false at the top of this function. The TV reader
        // modal never reaches here — the reader-presence gate above handles
        // it.
        if showingTVView {
            switch event.keyCode {
            case 49: // space — play/pause
                NotificationCenter.default.post(name: .tvPlayPause, object: nil)
            case 123: // left — previous story
                NotificationCenter.default.post(name: .tvPreviousStory, object: nil)
            case 124: // right — next story
                NotificationCenter.default.post(name: .tvNextStory, object: nil)
            default:
                // Consumed so nothing leaks under the overlay.
                break
            }
            return true
        }

        guard isMainView else { return false }

        if let consumed = routeReaderScrollKey(event) {
            return consumed
        }

        switch event.keyCode {
        case 48: // tab
            if event.modifierFlags.contains(.shift) {
                moveFocusLeft()
            } else {
                moveFocusRight()
            }
            return true
        case 36, 76: // return, keypad enter
            handleEnter()
            return true
        case 53: // escape
            handleEscape()
            return true
        case 49: // space
            handleSpace(backward: event.modifierFlags.contains(.shift))
            return true
        case 123: // left arrow
            moveFocusLeft()
            return true
        case 124: // right arrow
            moveFocusRight()
            return true
        case 125: // down arrow
            navigateDown()
            return true
        case 126: // up arrow
            navigateUp()
            return true
        default:
            break
        }

        let char = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if char == "a", event.modifierFlags.contains(.shift) {
            // Same confirmation the toolbar path gets — one stray keypress
            // must not irreversibly mark thousands of articles read.
            requestMarkAllAsRead()
            return true
        }

        switch char {
        case "k":
            navigateUp()
        case "j":
            navigateDown()
        case "h":
            moveFocusLeft()
        case "l":
            moveFocusRight()
        case "s":
            feedStore.toggleStarCurrentArticle()
        case "u":
            feedStore.toggleReadCurrentArticle()
        case "o":
            feedStore.openCurrentArticleInBrowser()
        case "r":
            Task { await feedStore.refreshAll(force: true) }
        case "0":
            // Not `showSidebar.toggle()`: this runs in the key monitor, where
            // the @AppStorage read is frozen (see PaneFocusModel.isSidebarVisible)
            // and toggling a frozen value only ever writes one state.
            showSidebar = !paneFocus.isSidebarVisible
        case "1":
            setLayout(.columns)
        case "2":
            setLayout(.cards)
        case "3":
            setLayout(.tv)
        default:
            return false
        }
        return true
    }

    /// Opening a newspaper/TV overlay by hand while a query is active would
    /// leave a dead search field, so clear the query (and the restore target).
    /// A query still waiting to be committed counts: it would close the overlay.
    private func clearSearchForManualOverlay(_ isShowing: Bool) {
        guard isShowing else { return }
        preSearchOverlay = nil
        uiState.clearSearch()
    }

    // Overlay views rendered outside NavigationStack
    @ViewBuilder
    private var overlayViews: some View {
        if showingTVView {
            TVView(isPresented: $showingTVView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if showingNewspaper {
            MasonryCardsView(isPresented: $showingNewspaper)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if isReaderExpanded, uiState.selectedArticleID != nil {
            ExpandedReaderView(
                isExpanded: $isReaderExpanded,
                showReaderPane: $showReaderPane
            )
            .frame(minWidth: 800, minHeight: 600)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private var imagePreviewOverlay: some View {
        if let previewImageURL {
            FullWindowImagePreview(url: previewImageURL) {
                self.previewImageURL = nil
            }
            .transition(.opacity)
        }
    }

    private var hasOverlay: Bool {
        // The expanded reader only counts when it can actually render — an
        // expanded flag with no selected article would otherwise block hit
        // testing on the main view while drawing nothing.
        showingTVView || showingNewspaper || (isReaderExpanded && uiState.selectedArticleID != nil)
    }

    var body: some View {
        // NavigationStack is ALWAYS fully visible (opacity 1).
        // Setting opacity(0) on NavigationStack causes macOS to
        // garbage-collect NSToolbar items permanently.
        // Overlay views use .overlay modifier (not ZStack siblings)
        // so they don't change the NavigationStack's structural content.
        NavigationStack {
            stableMainContent
                // Keep the preserved toolbar/split hierarchy alive behind overlays,
                // but suspend its ReaderView side effects. The visible cards/TV
                // reader remains active and owns mark-read/content loading.
                .environment(\.readerIsActive, !hasOverlay)
                .allowsHitTesting(!hasOverlay)
                // Hide the column panes while a full-window overlay is up so a
                // translucent overlay shows the desktop through the glass, not
                // the sidebar/list/reader bleeding through. Opacity goes on
                // this subview, NOT the NavigationStack — opacity(0) on the
                // stack makes macOS garbage-collect NSToolbar items.
                .opacity(hasOverlay ? 0 : 1)
                .background(LiquidGlassWindowBackground().ignoresSafeArea())
                // Keep every scroll view in this window on overlay scrollers
                // (hidden until scrolling), even with a mouse connected.
                .background(OverlayScrollersEnforcer())
                .overlay {
                    if hasOverlay {
                        overlayViews
                            .background {
                                // Match the panes' liquid-glass treatment: the
                                // user's wash at the Glass Opacity setting when
                                // glass is on, the old opaque wash otherwise.
                                if settings.liquidGlassEnabled {
                                    (settings.themeWash ?? Color(nsColor: .windowBackgroundColor))
                                        .opacity(settings.liquidGlassOpacity)
                                } else {
                                    settings.themeWash ?? Color(nsColor: .windowBackgroundColor)
                                }
                            }
                    }
                }
                .overlay { imagePreviewOverlay }
                .toolbar { unifiedToolbarContent }
                .modifier(ToolbarBackgroundModifier())
                // Hairline under the header bar for themed modes: the pane
                // dividers otherwise hang off an edgeless toolbar, which makes
                // them read heavier than they are. Matches the divider tint.
                .overlay(alignment: .top) {
                    if let hairline = headerHairlineColor {
                        Rectangle()
                            .fill(hairline)
                            .frame(height: 1)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .task {
                    feedStore.loadIfNeeded()
                    feedStore.configureAutoRefresh(enabled: settings.autoRefreshEnabled, intervalMinutes: settings.refreshIntervalMinutes)
                    Task { await ContentBlockerStore.shared.load() }
                    // Screenshot/diagnostic hooks: `-openArticle <uuid>` selects
                    // a specific story once the library has loaded;
                    // `-autoSelectFirst 1` selects the first story in the list.
                    let defaults = UserDefaults.standard
                    let wanted = defaults.string(forKey: "openArticle").flatMap(UUID.init(uuidString:))
                    if wanted != nil || defaults.bool(forKey: "autoSelectFirst") {
                        for _ in 0..<50 where feedStore.filteredSortedArticles().isEmpty {
                            try? await Task.sleep(for: .milliseconds(100))
                        }
                        try? await Task.sleep(for: .milliseconds(500))
                        if let wanted, feedStore.article(for: wanted) != nil {
                            uiState.selectedArticleID = wanted
                        } else {
                            uiState.selectedArticleID = feedStore.filteredSortedArticles().first?.id
                        }
                        showReaderPane = true
                    }
                }
                .onChange(of: settings.autoRefreshEnabled) { _, newValue in
                    feedStore.configureAutoRefresh(enabled: newValue, intervalMinutes: settings.refreshIntervalMinutes)
                }
                .onChange(of: settings.refreshIntervalMinutes) { _, newValue in
                    feedStore.configureAutoRefresh(enabled: settings.autoRefreshEnabled, intervalMinutes: newValue)
                }
                .onChange(of: uiState.selectedArticleID) { _, newValue in
                    if newValue != nil && !showReaderPane {
                        withAnimation { showReaderPane = true }
                    }
                    // Stop any in-flight YouTube playback when the user jumps
                    // to a different article so audio doesn't bleed across.
                    NotificationCenter.default.post(name: .pauseAllYouTubePlayers, object: nil)
                }
                .onChange(of: isReaderExpanded) { _, _ in
                    // Fullscreen toggle creates a second YouTubeEmbedPlayer in the
                    // overlay; the underlying one is hidden but still playing audio.
                    // Pause both so the user controls playback explicitly.
                    NotificationCenter.default.post(name: .pauseAllYouTubePlayers, object: nil)
                }
                .onChange(of: uiState.searchText) { _, newValue in
                    // Search results only render in the columns list, so an
                    // active query must never coexist with the newspaper/TV
                    // overlays (which don't filter).
                    if newValue.isEmpty {
                        // Query cleared: return to the overlay search bumped us
                        // out of, if the user is still in the list.
                        if let overlay = preSearchOverlay, !showingNewspaper, !showingTVView {
                            switch overlay {
                            case .newspaper: showingNewspaper = true
                            case .tv: showingTVView = true
                            }
                        }
                        preSearchOverlay = nil
                    } else if showingNewspaper || showingTVView {
                        // Any non-empty query (including replacing one query with
                        // another) leaves the overlay for the filtered list.
                        if preSearchOverlay == nil {
                            preSearchOverlay = showingNewspaper ? .newspaper : .tv
                        }
                        showingNewspaper = false
                        showingTVView = false
                    }
                }
                .onChange(of: showSidebar) { _, isVisible in
                    paneFocus.isSidebarVisible = isVisible
                    // Hiding the sidebar while it has keyboard focus would strand
                    // focus on an invisible pane. Move it to the article list and
                    // make sure a row is selected so the landing spot is visible.
                    // Re-showing the sidebar leaves focus where it is.
                    if !isVisible, paneFocus.pane == .sidebar {
                        paneFocus.pane = .articleList
                        ensureArticleSelected()
                    }
                }
                .onChange(of: paneFocus.pane) { oldPane, newPane in
                    // Move real AppKit focus with the logical pane: the reader
                    // takes first responder so it gets arrow, space and page
                    // keys; leaving it returns focus to the article list with
                    // its selection untouched.
                    if newPane == .reader {
                        // Next runloop: moving right can also reveal the reader
                        // pane, which isn't in the window until this update
                        // has been laid out.
                        DispatchQueue.main.async {
                            ReaderKeyboardFocus.focusReader(in: hostWindow)
                        }
                    } else if oldPane == .reader {
                        ReaderKeyboardFocus.releaseReader(in: hostWindow)
                    }
                }
                .onChange(of: showingNewspaper) { _, isShowing in
                    clearSearchForManualOverlay(isShowing)
                }
                .onChange(of: showingTVView) { _, isShowing in
                    clearSearchForManualOverlay(isShowing)
                }
                .onChange(of: uiState.selectedArticleID) { _, newValue in
                    // The expanded reader is a full-window view of one article;
                    // with no article it's just a giant empty-state. If the
                    // selection is cleared while expanded (mark all read, feed
                    // removal, overlay flows), collapse back to columns.
                    if newValue == nil, isReaderExpanded {
                        isReaderExpanded = false
                    }
                    // Mouse-clicking an article row selects it through the List
                    // binding without touching pane focus, so keyboard routing
                    // stayed on whichever pane had it last — left-arrow looked
                    // dead and up/down drove the wrong column. Any selection
                    // made while the columns are up means the user is working
                    // the middle column. Keyboard paths that select (navigate,
                    // ensureArticleSelected) are already in `.articleList`, so
                    // this is idempotent there. Overlay-driven selection (TV,
                    // expanded reader's j/k) is gated out by `isMainView`.
                    if newValue != nil, isMainView {
                        paneFocus.move(to: .articleList)
                    }
                }
                .onChange(of: feedStore.selectedSidebarItem) { _, _ in
                    // Mouse-clicking a sidebar row never updated `paneFocus.pane`, so the
                    // stored focus would drift away from where the user thinks they are
                    // and right-arrow would silently no-op. Sync focus on any selection
                    // change — keyboard sidebar nav is already in `.sidebar`, so this is
                    // idempotent there. With the sidebar hidden the change came from
                    // somewhere else (search, notification), so focus the article list.
                    paneFocus.move(to: showSidebar ? .sidebar : .articleList)
                    // Cards / TV overlays render articles. Switching into a radio
                    // selection while one of those overlays is up would leave the user
                    // looking at stale article cards with no obvious way back, so
                    // collapse to the standard three-pane layout.
                    if isRadioSelected, showingNewspaper || showingTVView {
                        showingNewspaper = false
                        showingTVView = false
                    }
                }
        }
        .task(id: deepLinkRouter.pendingURL) {
            guard let url = deepLinkRouter.pendingURL else { return }
            await feedStore.loadArticlesIfNeeded()
            guard !Task.isCancelled, deepLinkRouter.pendingURL == url else { return }
            deepLinkRouter.pendingURL = nil
            guard let route = NewsAppDeepLink(url: url) else { return }
            showingTVView = false
            showingNewspaper = false
            switch route {
            case .surface(let surface):
                uiState.clearSearch()
                showingNewspaper = surface == .today
                if surface == .search {
                    NotificationCenter.default.post(name: .newsAppFocusSearch, object: nil)
                }
            case .article(let id):
                guard feedStore.article(for: id) != nil else {
                    routeError = "This story is no longer in your library. Refresh your feeds and try again."
                    return
                }
                uiState.clearSearch()
                feedStore.selectedSidebarItem = .list(FeedStore.allFeedsID)
                uiState.selectedArticleID = id
            case .feedURL(let url):
                uiState.clearSearch()
                if let feed = feedStore.feeds.first(where: { $0.feedURL == url }) {
                    feedStore.selectedSidebarItem = .feed(feed.id)
                } else { feedStore.selectedSidebarItem = .list(FeedStore.allFeedsID) }
                uiState.selectedArticleID = nil
            case .feed(let id):
                guard feedStore.feed(withID: id) != nil else { return }
                uiState.clearSearch()
                feedStore.selectedSidebarItem = .feed(id)
                uiState.selectedArticleID = nil
            case .topic(let id):
                guard feedStore.topics.contains(where: { $0.id == id }) || feedStore.filterRule(for: id) != nil else {
                    routeError = "This topic is no longer in your library."
                    return
                }
                uiState.clearSearch()
                feedStore.selectedSidebarItem = feedStore.topic(for: id) != nil ? .topic(id) : .list(FeedStore.allFeedsID)
                uiState.selectedArticleID = nil
            case .save(let url, let title):
                feedStore.saveLink(url, title: title)
                await feedStore.flushPendingPersistenceAsync()
            }
        }
        .alert("Link Unavailable", isPresented: Binding(get: { routeError != nil }, set: { if !$0 { routeError = nil } })) {
            Button("OK") { routeError = nil }
        } message: { Text(routeError ?? "") }
        .sheet(isPresented: $showingFeedManager) {
            FeedManagementView(isPresented: $showingFeedManager)
                .environmentObject(feedStore)
                .environmentObject(uiState)
                .environmentObject(settings)
                .environmentObject(feedStore.accountsStore)
                .environmentObject(feedStore.refreshProgress)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openFeedManager)) { _ in
            showingFeedManager = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .setMainLayout)) { note in
            guard let raw = note.userInfo?["mode"] as? String,
                  let mode = MainLayoutMode(rawValue: raw) else { return }
            setLayout(mode)
        }
        .onReceive(NotificationCenter.default.publisher(for: .articleMenuAction)) { note in
            guard let raw = note.userInfo?["action"] as? String,
                  let action = ArticleMenuAction(rawValue: raw) else { return }
            performArticleMenuAction(action)
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleSidebar)) { _ in
            showSidebar.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .refreshAllFeeds)) { _ in
            Task { await feedStore.refreshAll(force: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .previewReaderImage)) { notification in
            guard let url = notification.object as? URL else { return }
            previewImageURL = url
        }
        .onReceive(NotificationCenter.default.publisher(for: .increaseFontSize)) { _ in
            settings.typeScale = min(settings.typeScale + 0.1, 3.5)
        }
        .onReceive(NotificationCenter.default.publisher(for: .decreaseFontSize)) { _ in
            settings.typeScale = max(settings.typeScale - 0.1, 0.75)
        }
        .onReceive(NotificationCenter.default.publisher(for: .markAllAsRead)) { _ in
            requestMarkAllAsRead()
        }
        // Screenshot-staging remote control: StageHarness (inert unless the
        // process was launched with SCREENSHOT_STAGE=1) re-broadcasts the
        // commands that need this view's state.
        .onReceive(StageHarness.viewCommands) { handleStageCommand($0) }
        .confirmationDialog(
            markAllConfirmationTitle,
            isPresented: Binding(
                get: { pendingMarkAllScope != nil },
                set: { if !$0 { pendingMarkAllScope = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Mark as Read") {
                if let scope = pendingMarkAllScope {
                    feedStore.markAllAsRead(for: scope)
                }
                pendingMarkAllScope = nil
            }
            Button("Cancel", role: .cancel) {
                pendingMarkAllScope = nil
            }
        } message: {
            Text("This will mark every unread article in this view as read. You can't undo this.")
        }
        .background(HostingWindowReader { hostWindow = $0 })
        .onAppear {
            paneFocus.isSidebarVisible = showSidebar

            // The default focused pane is the sidebar, but `sidebarVisible`
            // persists across launches — starting hidden must not leave
            // keyboard focus on the invisible column.
            if !showSidebar, paneFocus.pane == .sidebar {
                paneFocus.pane = .articleList
            }

            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // Local monitors are app-wide: scope to this view's window,
                // or a press in Settings runs this window's handlers invisibly — Space toggling pane focus,
                // `r` refreshing, `2`/`3` flipping overlays.
                guard let window = event.window, window === hostWindow else { return event }
                // A sheet or dialog owns the keyboard while attached (edit
                // feed, topic editor, the mark-all confirmation): Return,
                // Escape, and Tab must reach it, not the columns beneath.
                guard window.attachedSheet == nil else { return event }
                // Don't intercept while a text field or a web page has focus:
                // pages have their own inputs and keyboard handling (arrows,
                // Space, and letters belong to the page there).
                if let responder = window.firstResponder,
                   PlainKeyShortcutGuard.responderTakesTyping(responder) {
                    return event
                }
                return handleKeyboardEvent(event) ? nil : event
            }

            // Any mouse press hides the keyboard-focus cue (see
            // PaneFocusModel.showsIndicator). Observe-only: always pass the
            // event through.
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
                paneFocus.pointerDidInteract()
                return event
            }

            // The onboarding flow's text fields (feed URL, city search) can
            // leave their field editor as the window's first responder when
            // onboarding completes and this view takes over. The key monitor
            // then forwards arrow keys to that now-invisible editor, so
            // keyboard nav silently does nothing until the user clicks
            // somewhere and moves focus — "it works after a few tries." Clear
            // a stale text-field responder once the view has settled. On a
            // normal launch nothing is focused, so this is a no-op.
            DispatchQueue.main.async {
                let window = NSApp.keyWindow ?? NSApp.mainWindow
                if let responder = window?.firstResponder,
                   responder is NSTextView || responder is NSTextField {
                    window?.makeFirstResponder(nil)
                }
            }
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
            if let monitor = mouseMonitor {
                NSEvent.removeMonitor(monitor)
                mouseMonitor = nil
            }
        }
    }
}

/// Reports the NSWindow hosting this view (and nil when it leaves one), so
/// the app-wide key monitor can scope itself to its own window's events.
private struct HostingWindowReader: NSViewRepresentable {
    var onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ResolverView {
        let view = ResolverView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: ResolverView, context: Context) {
        nsView.onResolve = onResolve
    }

    final class ResolverView: NSView {
        var onResolve: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = self.window
            // Defer: viewDidMoveToWindow runs during view-tree updates, and
            // writing SwiftUI @State mid-update is undefined behavior.
            DispatchQueue.main.async { [weak self] in
                self?.onResolve?(window)
            }
        }
    }
}

/// Ghost-divider regression bookkeeping, live only under SCREENSHOT_STAGE:
/// the last rect actually painted for each divider index, so the stage
/// audit can prove the paint followed the columns (a stale entry here IS
/// the ghost-divider bug, no pixel capture needed).
@MainActor
enum DividerPaintAudit {
    static let enabled = ProcessInfo.processInfo.environment["SCREENSHOT_STAGE"] == "1"
    static var lastPainted: [Int: NSRect] = [:]
    /// True while the stage audit renders the layer for its own snapshot —
    /// that render re-invokes drawDivider and must not count as real paint.
    static var suspended = false
}

/// Three-column split view backed by `NSSplitView` directly so we can pin the sidebar's
/// width across every relayout. SwiftUI's `HSplitView` re-runs proportional redistribution
/// whenever its inner subviews re-render (which happens on every `feedStore` change), and
/// the sidebar would creep wider on every story or category click. Using a custom
/// `NSSplitViewDelegate` we hold the sidebar's exact pixel width and let only the
/// article-list / reader columns absorb size changes.
private struct MainPanesView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var uiState: UIStateStore
    @EnvironmentObject private var settings: SettingsStore
    @Binding var showSidebar: Bool
    @Binding var showReaderPane: Bool
    @Binding var isReaderExpanded: Bool
    let paneFocus: PaneFocusModel

    var body: some View {
        // Each hosted pane gets the stores it observes injected explicitly
        // (the hosting-view boundary doesn't reliably carry environment
        // objects). The sidebar deliberately does NOT receive the UI-state
        // store: none of its rows read selection/search, so it stays
        // un-subscribed and skips those publishes entirely. No pane here
        // receives the refresh-progress store — only the toolbar chip
        // observes it.
        PinnedSidebarSplitView(sidebarVisible: $showSidebar, detailVisible: $showReaderPane) {
            FeedListView()
                .liquidGlassPane()
                .modifier(PaneFocusHairline(pane: .sidebar))
                .environmentObject(feedStore)
                .environmentObject(settings)
                .environmentObject(paneFocus)
                // Account sections: publishes rarely (account add/remove,
                // sync completion), so subscribing the sidebar costs nothing
                // in the steady state.
                .environmentObject(feedStore.accountsStore)
        } content: {
            ContentListView()
                .liquidGlassPane(boost: 0.05)
                .modifier(PaneFocusHairline(pane: .articleList))
                .environmentObject(feedStore)
                .environmentObject(uiState)
                .environmentObject(settings)
                .environmentObject(paneFocus)
        } detail: {
            ReaderPaneView(
                showReaderPane: $showReaderPane,
                isExpanded: $isReaderExpanded
            )
            .liquidGlassPane(boost: 0.1)
            .modifier(PaneFocusHairline(pane: .reader))
            .environmentObject(feedStore)
            .environmentObject(uiState)
            .environmentObject(settings)
            .environmentObject(paneFocus)
        }
        // One minimum for both reader states: a state-dependent minimum made
        // the window jump wider whenever the reader pane reopened. Fits the
        // three column minimums (240 + 340 + 400) plus dividers.
        .frame(minWidth: 990, minHeight: 680)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Subtle cue for which column keyboard input drives: a 2pt hairline in the
/// theme accent along the top edge of the focused pane. Applied inside each
/// hosted pane (rather than overlaid on the split view) so it rides along
/// with column show/hide and divider drags for free.
private struct PaneFocusHairline: ViewModifier {
    @EnvironmentObject private var focus: PaneFocusModel
    @EnvironmentObject private var settings: SettingsStore
    let pane: FocusedPane

    func body(content: Content) -> some View {
        let isVisible = focus.showsIndicator && focus.pane == pane
        content.overlay(alignment: .top) {
            Rectangle()
                .fill(settings.themeAccent ?? Color.accentColor)
                .frame(height: 1)
                .opacity(isVisible ? 0.35 : 0)
                .animation(.easeInOut(duration: 0.15), value: isVisible)
                .allowsHitTesting(false)
        }
    }
}

/// Column-width constants for `PinnedSidebarSplitView`. Lifted out of the generic
/// `Coordinator` class because Swift does not allow static stored properties on nested
/// types of generic types.
private enum SplitViewMetrics {
    static let minSidebarWidth: CGFloat = 150
    static let maxSidebarWidth: CGFloat = 500
    static let defaultSidebarWidth: CGFloat = 420
    /// Width of the icon-only sidebar rail the divider snaps to when dragged below
    /// `minSidebarWidth`. Shared with FeedListView, which switches to icon-only rows
    /// whenever its measured width falls under `SidebarRailMetrics.iconModeThreshold`.
    static let iconSidebarWidth: CGFloat = SidebarRailMetrics.railWidth
    /// Divider positions below this snap to the icon rail; between here and
    /// `minSidebarWidth` they snap up to the full sidebar. Nothing rests in between.
    static let iconSnapThreshold: CGFloat = SidebarRailMetrics.iconModeThreshold
    static let minContentWidth: CGFloat = 340
    static let defaultContentWidth: CGFloat = 480
    static let minDetailWidth: CGFloat = 400
    /// UserDefaults key for the persisted sidebar width, so the divider stays where the
    /// user left it across launches. Also readable via `@AppStorage("sidebarWidth")`.
    static let sidebarWidthKey = "sidebarWidth"

    /// Sidebar widths live in exactly two zones: the icon rail, or [min, max]. Anything
    /// that lands below the full-size minimum collapses to the rail width.
    static func normalizedSidebarWidth(_ width: CGFloat) -> CGFloat {
        // The rail decision uses the unscaled minimum so raising the text size
        // never turns a full sidebar into the rail; full widths are then lifted
        // to the scaled minimum so enlarged labels have room.
        width < minSidebarWidth ? iconSidebarWidth : min(maxSidebarWidth, max(scaledMinSidebarWidth, width))
    }

    /// The full-size sidebar's minimum. It used to grow with the text-size
    /// setting, but at large type that pushed the floor past 200pt and left
    /// no narrow full-size widths at all; rows truncate with an ellipsis instead.
    static var scaledMinSidebarWidth: CGFloat { minSidebarWidth }

    /// The last sidebar width the user set (either the icon rail or a full-size width);
    /// falls back to the default when nothing has been saved yet.
    static func savedSidebarWidth() -> CGFloat {
        let saved = UserDefaults.standard.double(forKey: sidebarWidthKey)
        guard saved > 0 else { return defaultSidebarWidth }
        return normalizedSidebarWidth(saved)
    }

    /// UserDefaults key for the persisted reader (detail) column width, so it stays put
    /// across launches. The middle column flexes to fill what's left.
    static let detailWidthKey = "readerWidth"

    /// The last reader width the user set, or nil when nothing has been saved yet (so the
    /// proportional default applies on a first run).
    static func savedDetailWidth() -> CGFloat? {
        let saved = UserDefaults.standard.double(forKey: detailWidthKey)
        guard saved > 0 else { return nil }
        return max(minDetailWidth, saved)
    }
}

/// NSViewRepresentable wrapping `NSSplitView` with custom delegate logic that pins the
/// sidebar to its current pixel width. The middle and trailing columns absorb all
/// resizing — both window resizes and the detail pane appearing/disappearing.
///
/// Why not SwiftUI's `HSplitView`? When any subview re-renders (which SwiftUI does
/// constantly via @Published observation), HSplitView invalidates its layout and
/// redistributes proportionally, walking the sidebar's width away from the user's
/// dragged position. `NSSplitView` with a delegate that overrides
/// `splitView(_:resizeSubviewsWithOldSize:)` keeps the sidebar fixed.
private struct PinnedSidebarSplitView<Sidebar: View, Content: View, Detail: View>: NSViewRepresentable {
    @EnvironmentObject private var settings: SettingsStore
    @Binding var sidebarVisible: Bool
    @Binding var detailVisible: Bool
    let sidebar: Sidebar
    let content: Content
    let detail: Detail

    /// Theme inputs the divider drawing needs. The split view resolves the
    /// actual colors itself against its `effectiveAppearance` at draw time:
    /// resolving here against the SwiftUI `colorScheme` raced the forced
    /// appearance at launch (a Light-theme window on a dark-mode Mac briefly
    /// reports dark), freezing the dividers on the heavy dark hairline while
    /// the header rule re-evaluated to the light one.
    private var dividerTheme: TrackedSplitView.DividerTheme {
        .init(wash: settings.themeWash.map { NSColor($0) },
              washOpacity: settings.liquidGlassOpacity,
              glassEnabled: settings.liquidGlassEnabled)
    }

    init(
        sidebarVisible: Binding<Bool>,
        detailVisible: Binding<Bool>,
        @ViewBuilder sidebar: () -> Sidebar,
        @ViewBuilder content: () -> Content,
        @ViewBuilder detail: () -> Detail
    ) {
        self._sidebarVisible = sidebarVisible
        self._detailVisible = detailVisible
        self.sidebar = sidebar()
        self.content = content()
        self.detail = detail()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// NSSplitView whose divider drags run inside `mouseDown`'s tracking loop.
    /// A real drag delivers hundreds of tiny moves whose resize notifications
    /// coalesce, so the tracking's own adjacent-view re-tile (from geometry it
    /// cached at mouse-down) can land *after* the delegate's last correction —
    /// leaving the article list rendered at a stale width with a dead gap
    /// beside it. `super.mouseDown` doesn't return until the drag ends, which
    /// makes the closure below the one spot guaranteed to have the final word.
    final class TrackedSplitView: NSSplitView {
        var onDividerDragEnded: (() -> Void)?

        /// Theme inputs for divider drawing: the pane wash and how the glass
        /// treatment composites it. Colors are resolved from these at draw
        /// time so they always agree with the view's actual appearance.
        struct DividerTheme: Equatable {
            var wash: NSColor?
            var washOpacity: Double
            var glassEnabled: Bool
        }

        var dividerTheme = DividerTheme(wash: nil, washOpacity: 1, glassEnabled: false) {
            didSet {
                guard dividerTheme != oldValue else { return }
                needsDisplay = true
            }
        }

        /// Always ChromeHairline (never the system divider color, which
        /// renders nearly black in dark appearance and vanishes against dark
        /// washes), so the dividers and the header bar's bottom rule are
        /// literally the same color in every theme. Darkness comes from the
        /// wash, falling back to the view's own effectiveAppearance — not the
        /// SwiftUI colorScheme, which can lag the forced theme appearance.
        override var dividerColor: NSColor {
            let isDarkAppearance = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return ChromeHairline.color(wash: dividerTheme.wash, darkAppearance: isDarkAppearance)
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        /// Redraw the whole split view whenever layout moves the columns.
        /// AppKit only dirties the new divider rects, so the underlay +
        /// hairline painted at a divider's old position survives a column
        /// show/hide — invisible under opaque panes, but at low glass
        /// opacity the translucent panes let the stale line show through.
        /// The split view draws nothing but dividers, so this is cheap.
        override func layout() {
            super.layout()
            needsDisplay = true
        }

        /// The delegate tiles the columns by assigning subview frames
        /// directly (resizeSubviewsWithOldSize, the list-minimum backstop),
        /// which never reaches layout() and bypasses NSSplitView's own
        /// divider invalidation — the hairline stays painted at the
        /// divider's old position and never appears at the new one.
        /// Invalidate on this path too.
        override func resizeSubviews(withOldSize oldSize: NSSize) {
            super.resizeSubviews(withOldSize: oldSize)
            needsDisplay = true
        }

        /// The header rule sits on the panes' translucent wash, but the
        /// divider gap exposes the raw glass material — grayer than a light
        /// wash, so the same 6%-black hairline read darker between columns.
        /// Replicate the pane wash under the divider so both edges composite
        /// over the identical stack. With glass off the window background
        /// already equals the pane wash, so no underlay is needed.
        override func drawDivider(in rect: NSRect) {
            if DividerPaintAudit.enabled, !DividerPaintAudit.suspended {
                let index = arrangedSubviews.filter { $0.frame.maxX <= rect.minX + 0.5 }.count - 1
                DividerPaintAudit.lastPainted[max(0, index)] = rect
            }
            if dividerTheme.glassEnabled {
                let wash = dividerTheme.wash ?? .windowBackgroundColor
                wash.withAlphaComponent(dividerTheme.washOpacity).setFill()
                rect.fill(using: .sourceOver)
            }
            super.drawDivider(in: rect)
        }

        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            onDividerDragEnded?()
        }
    }

    func makeNSView(context: Context) -> NSSplitView {
        let splitView = TrackedSplitView()
        // Own backing layer, so a full needsDisplay actually clears stale
        // divider pixels instead of leaving them in a shared backing store.
        splitView.wantsLayer = true
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.dividerTheme = dividerTheme
        splitView.delegate = context.coordinator
        splitView.translatesAutoresizingMaskIntoConstraints = true
        splitView.autoresizesSubviews = false
        splitView.onDividerDragEnded = { [weak coordinator = context.coordinator, weak splitView] in
            guard let coordinator, let splitView else { return }
            coordinator.dividerDragEnded(in: splitView)
        }

        // One-time rootView assignment — see updateNSView for why these are
        // never reassigned.
        let sidebarHost = NSHostingView(rootView: AnyView(sidebar))
        let contentHost = NSHostingView(rootView: AnyView(content))
        let detailHost = NSHostingView(rootView: AnyView(detail))
        context.coordinator.sidebarHost = sidebarHost
        context.coordinator.contentHost = contentHost
        context.coordinator.detailHost = detailHost
        context.coordinator.watchTextScale(of: splitView)

        // Restore the reader width the user last left, so it stays put across launches.
        // shouldRestoreDetailWidth makes the first 3-column layout pass apply it instead
        // of the proportional fallback.
        context.coordinator.rememberedDetailWidth = SplitViewMetrics.savedDetailWidth()
        context.coordinator.shouldRestoreDetailWidth = SplitViewMetrics.savedDetailWidth() != nil

        if sidebarVisible {
            splitView.addArrangedSubview(sidebarHost)
        }
        splitView.addArrangedSubview(contentHost)
        if detailVisible {
            splitView.addArrangedSubview(detailHost)
        }

        // Seed initial divider positions on the next layout pass, restoring the user's
        // last sidebar width so it stays put across launches.
        DispatchQueue.main.async { [coordinator = context.coordinator] in
            let totalWidth = splitView.bounds.width
            guard totalWidth > 0 else { return }
            var leadingEdge: CGFloat = 0
            var contentDividerIndex = 0
            if splitView.arrangedSubviews.first === coordinator.sidebarHost {
                let savedSidebar = SplitViewMetrics.savedSidebarWidth()
                splitView.setPosition(savedSidebar, ofDividerAt: 0)
                leadingEdge = savedSidebar
                contentDividerIndex = 1
            }
            if splitView.arrangedSubviews.count == contentDividerIndex + 2 {
                let dividerThickness = splitView.dividerThickness
                // Position the content/detail divider so the reader column keeps the
                // width the user last left it at; the middle column fills the rest.
                // Without this, forcing the content column to a default width snaps
                // the reader back.
                let detailWidth = SplitViewMetrics.savedDetailWidth() ?? SplitViewMetrics.minDetailWidth
                let contentTrailing: CGFloat
                if SplitViewMetrics.savedDetailWidth() != nil {
                    contentTrailing = max(leadingEdge + SplitViewMetrics.minContentWidth,
                                          totalWidth - detailWidth - dividerThickness)
                } else {
                    contentTrailing = leadingEdge + SplitViewMetrics.defaultContentWidth
                }
                splitView.setPosition(contentTrailing, ofDividerAt: contentDividerIndex)
            }
        }

        return splitView
    }

    func updateNSView(_ nsView: NSSplitView, context: Context) {
        // Keep the divider legible when the theme changes at runtime.
        (nsView as? TrackedSplitView)?.dividerTheme = dividerTheme

        // Text-size changes raise the sidebar's minimum; re-run the manual
        // layout so a too-narrow full-size sidebar grows to it (the rail and
        // wider widths are left alone by normalizedSidebarWidth).
        if let sidebar = nsView.arrangedSubviews.first, sidebar === context.coordinator.sidebarHost {
            let w = sidebar.frame.width
            if w >= SplitViewMetrics.minSidebarWidth, w < SplitViewMetrics.scaledMinSidebarWidth {
                context.coordinator.liftSidebarToScaledMinimum(nsView)
            }
        }

        // The pane rootViews are assigned once, in makeNSView, and never
        // reassigned here. Their structure is static; everything dynamic
        // inside them updates through the stores each pane observes and the
        // environment SwiftUI bridges into hosted views, and the only
        // bindings crossing the boundary are write-only (the reader pane's
        // expand/close closures), whose state locations stay valid for this
        // view's lifetime. Reassigning per update forced all three hosted
        // trees to re-render on every publish from any store this view's
        // ancestors observe — turning, say, a search keystroke into a
        // sidebar + list + reader re-render. This method now only reconciles
        // what AppKit actually owns: divider color and column membership.

        // Add or remove the sidebar column. Its width is persisted on every divider
        // move, so re-showing restores exactly where the user left it (icon rail
        // included) via the one-shot restore flag consumed by the next layout pass.
        let hasSidebar = nsView.arrangedSubviews.first === context.coordinator.sidebarHost
        if sidebarVisible && !hasSidebar, let sidebarHost = context.coordinator.sidebarHost {
            context.coordinator.needsSidebarWidthRestore = true
            nsView.insertArrangedSubview(sidebarHost, at: 0)
        } else if !sidebarVisible && hasSidebar, let sidebarHost = context.coordinator.sidebarHost {
            sidebarHost.removeFromSuperview()
        }

        // Add or remove the detail column without disturbing the sidebar's width.
        let hasDetail = nsView.arrangedSubviews.last === context.coordinator.detailHost
            && nsView.arrangedSubviews.count >= 2
        if detailVisible && !hasDetail, let detailHost = context.coordinator.detailHost {
            // Flag a one-shot restoration so the upcoming layout pass uses the user's
            // last detail-column width instead of the proportional fallback.
            context.coordinator.shouldRestoreDetailWidth = context.coordinator.rememberedDetailWidth != nil
            nsView.addArrangedSubview(detailHost)
        } else if !detailVisible && hasDetail, let detailHost = context.coordinator.detailHost {
            context.coordinator.rememberedDetailWidth = detailHost.frame.width
            context.coordinator.persistDetailWidth(detailHost.frame.width)
            detailHost.removeFromSuperview()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSplitViewDelegate {
        nonisolated(unsafe) private var textScaleObserver: NSObjectProtocol?
        private var lastSeenTypeScale: Double = 0

        /// Raising the text size lifts the full sidebar's minimum width; the
        /// split view isn't re-laid out by that setting on its own, so nudge it
        /// when the stored scale changes.
        func watchTextScale(of splitView: NSSplitView) {
            lastSeenTypeScale = UserDefaults.standard.object(forKey: "typeScale") as? Double ?? 1.0
            textScaleObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { [weak self, weak splitView] _ in
                guard let self, let splitView else { return }
                MainActor.assumeIsolated {
                    let now = UserDefaults.standard.object(forKey: "typeScale") as? Double ?? 1.0
                    guard now != self.lastSeenTypeScale else { return }
                    let shrank = now < self.lastSeenTypeScale
                    self.lastSeenTypeScale = now
                    if shrank { self.relaxSidebarToScaledMinimum(splitView) }
                    self.liftSidebarToScaledMinimum(splitView)
                }
            }
        }

        /// The width the user last chose for the full sidebar. A narrow window
        /// squeezes the live frame below it; growing the window restores it.
        var preferredSidebarWidth: CGFloat = 0

        /// Set while the live width was raised by the text scale rather than
        /// chosen by the user; `userSidebarWidth` is what they had before.
        /// A divider drag clears both.
        private var sidebarAutoLifted = false
        private var userSidebarWidth: CGFloat?

        /// Lowering the text size gives back width the scale had added: shrink
        /// an auto-lifted sidebar to the larger of the user's own width and
        /// the new scaled minimum. A width the user dragged is left alone.
        func relaxSidebarToScaledMinimum(_ splitView: NSSplitView) {
            guard sidebarAutoLifted, let sidebar = splitView.arrangedSubviews.first, sidebar === sidebarHost else { return }
            let w = sidebar.frame.width
            guard w >= SplitViewMetrics.minSidebarWidth else { return }
            let floorWidth = max(userSidebarWidth ?? 0, SplitViewMetrics.scaledMinSidebarWidth)
            if let user = userSidebarWidth, floorWidth <= user { sidebarAutoLifted = false }
            guard floorWidth < w else { return }
            preferredSidebarWidth = floorWidth
            splitView.setPosition(floorWidth, ofDividerAt: 0)
            splitView.needsLayout = true
            DispatchQueue.main.async { [weak self, weak splitView] in
                guard let self, let splitView, let sb = splitView.arrangedSubviews.first,
                      sb === self.sidebarHost, sb.frame.width >= SplitViewMetrics.minSidebarWidth else { return }
                UserDefaults.standard.set(Double(sb.frame.width), forKey: SplitViewMetrics.sidebarWidthKey)
            }
        }

        /// Grow a too-narrow full-size sidebar to the text-scaled minimum by
        /// moving the divider (adjustSubviews alone never consulted the
        /// scaled minimum). The icon rail and wider widths are left alone.
        func liftSidebarToScaledMinimum(_ splitView: NSSplitView) {
            guard let sidebar = splitView.arrangedSubviews.first, sidebar === sidebarHost else { return }
            let target = SplitViewMetrics.scaledMinSidebarWidth
            let w = sidebar.frame.width
            guard w >= SplitViewMetrics.minSidebarWidth, w < target else { return }
            preferredSidebarWidth = max(preferredSidebarWidth, target)
            if !sidebarAutoLifted { userSidebarWidth = w }
            sidebarAutoLifted = true
            splitView.setPosition(target, ofDividerAt: 0)
            splitView.needsLayout = true
            DispatchQueue.main.async { [weak self, weak splitView] in
                guard let self, let splitView, let sb = splitView.arrangedSubviews.first,
                      sb === self.sidebarHost else { return }
                // Re-persist whatever width we ended on (the scaled minimum).
                if sb.frame.width >= SplitViewMetrics.minSidebarWidth {
                    UserDefaults.standard.set(Double(sb.frame.width), forKey: SplitViewMetrics.sidebarWidthKey)
                }
            }
        }

        deinit {
            if let textScaleObserver { NotificationCenter.default.removeObserver(textScaleObserver) }
        }

        var sidebarHost: NSHostingView<AnyView>?
        var contentHost: NSHostingView<AnyView>?
        var detailHost: NSHostingView<AnyView>?
        /// Last detail-column width before the user closed the reader pane. Restored
        /// on the next reopen so the column doesn't snap back to a default size.
        var rememberedDetailWidth: CGFloat?
        /// Set to true for the single resize pass that follows re-adding the detail
        /// column; tells the layout to apply `rememberedDetailWidth` instead of the
        /// proportional content/detail redistribution.
        var shouldRestoreDetailWidth = false
        /// True while the next layout pass should apply the persisted sidebar width —
        /// set at launch and whenever the sidebar column is re-inserted after being
        /// hidden. Also gates persistence so the momentary default width the initial
        /// layout reports can't clobber the saved value before we apply it.
        var needsSidebarWidthRestore = true

        /// Whether the sidebar column is currently in the split view. Identity-checked
        /// against the host because the subview count alone is ambiguous once both the
        /// sidebar and the reader pane can be hidden independently.
        private func sidebarPresent(in splitView: NSSplitView) -> Bool {
            splitView.arrangedSubviews.first === sidebarHost
        }

        /// Guards the backstop re-tile against re-entering itself via the
        /// resize notifications its own frame changes can post.
        private var isCascading = false

        /// Final pass after a divider drag's tracking loop returns: the
        /// tracking's own re-tiling can outrace the notification-driven
        /// backstop, so re-assert the invariant and persist the widths the
        /// user actually ended up with.
        func dividerDragEnded(in splitView: NSSplitView) {
            enforceListMinimum(splitView)
            // The drag tracking and the backstop above both move column
            // frames without dirtying the divider's old rect; repaint so the
            // hairline lands where the columns actually ended up.
            splitView.needsDisplay = true
            let subviews = splitView.arrangedSubviews
            if !needsSidebarWidthRestore, let sidebar = subviews.first, sidebar === sidebarHost {
                let width = sidebar.frame.width
                let isIconRail = abs(width - SplitViewMetrics.iconSidebarWidth) < 0.5
                if isIconRail || (width >= SplitViewMetrics.minSidebarWidth && width <= SplitViewMetrics.maxSidebarWidth) {
                    UserDefaults.standard.set(Double(width), forKey: SplitViewMetrics.sidebarWidthKey)
                    preferredSidebarWidth = isIconRail ? 0 : width
                    sidebarAutoLifted = false
                    userSidebarWidth = nil
                }
            }
            if subviews.count > 2, let detail = subviews.last, detail === detailHost {
                persistDetailWidth(detail.frame.width)
            }
        }

        /// Post-layout backstop: no matter what moved — a divider drag, the
        /// reader pane toggling, a width restore, or a window resize — the
        /// article list must never render below its minimum. Take the
        /// shortfall from the reader first (down to its minimum), then from
        /// the sidebar (down to its full-size minimum; the icon rail is left
        /// alone). This runs on every resize notification, so a layout pass
        /// that violates the invariant is corrected before it's visible.
        /// It must happen post-layout — moving the second divider from inside
        /// the constrain callbacks corrupts NSSplitView's drag tracking (the
        /// columns end up rendered at stale widths).
        private func enforceListMinimum(_ splitView: NSSplitView) {
            guard !isCascading else { return }
            let subviews = splitView.arrangedSubviews
            guard subviews.count >= 2, sidebarPresent(in: splitView) else { return }
            let divider = splitView.dividerThickness
            let total = splitView.bounds.width
            let height = splitView.bounds.height
            guard total > 0 else { return }
            let sidebar = subviews[0]
            let content = subviews[1]
            let detail = subviews.count > 2 ? subviews[2] : nil

            var sidebarWidth = sidebar.frame.width
            var detailWidth = detail?.frame.width ?? 0
            let dividers = divider * CGFloat(subviews.count - 1)
            var shortfall = SplitViewMetrics.minContentWidth
                - (total - dividers - sidebarWidth - detailWidth)

            if shortfall > 0.5 {
                if detail != nil {
                    let give = min(shortfall, max(0, detailWidth - SplitViewMetrics.minDetailWidth))
                    detailWidth -= give
                    shortfall -= give
                }
                if shortfall > 0.5 {
                    let give = min(shortfall, max(0, sidebarWidth - SplitViewMetrics.scaledMinSidebarWidth))
                    sidebarWidth -= give
                }
            }
            let contentWidth = total - dividers - sidebarWidth - detailWidth

            // The available-width math above assumes the columns tile edge to
            // edge, but a sidebar-divider drag can break that: the tracking
            // loop re-tiles the list from geometry cached at mouse-down, so
            // after this backstop shrinks the reader, the list snaps back to
            // its stale narrow width with a dead gap beside it. The gap makes
            // the subtraction read as "no shortfall", so checking shortfall
            // alone would leave the list undersized. Instead, compare the
            // rendered frames against the computed tiling and re-assert
            // whenever any column is out of place.
            let sidebarFrame = NSRect(x: 0, y: 0, width: sidebarWidth, height: height)
            let contentFrame = NSRect(x: sidebarWidth + divider, y: 0, width: contentWidth, height: height)
            let detailFrame = NSRect(x: total - detailWidth, y: 0, width: detailWidth, height: height)
            func inPlace(_ view: NSView, _ frame: NSRect) -> Bool {
                abs(view.frame.minX - frame.minX) <= 0.5 && abs(view.frame.width - frame.width) <= 0.5
            }
            if inPlace(sidebar, sidebarFrame), inPlace(content, contentFrame),
               detail.map({ inPlace($0, detailFrame) }) ?? true {
                return
            }

            isCascading = true
            defer { isCascading = false }
            sidebar.frame = sidebarFrame
            content.frame = contentFrame
            detail?.frame = detailFrame
        }

        /// Persist the sidebar and reader widths when a divider moves. Skips writes
        /// while a restore is pending, so the initial layout passes don't overwrite
        /// the user's saved values.
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let splitView = notification.object as? NSSplitView else { return }
            enforceListMinimum(splitView)
            // Fires continuously during divider drags and on every
            // delegate-driven re-tile: repaint the dividers each move so no
            // hairline is left behind at a stale position mid-drag.
            splitView.needsDisplay = true
            let subviews = splitView.arrangedSubviews
            if !needsSidebarWidthRestore, let sidebar = subviews.first, sidebar === sidebarHost {
                let width = sidebar.frame.width
                let isIconRail = abs(width - SplitViewMetrics.iconSidebarWidth) < 0.5
                if isIconRail || (width >= SplitViewMetrics.minSidebarWidth && width <= SplitViewMetrics.maxSidebarWidth) {
                    let stored = UserDefaults.standard.double(forKey: SplitViewMetrics.sidebarWidthKey)
                    if abs(stored - Double(width)) > 0.5 {
                        UserDefaults.standard.set(Double(width), forKey: SplitViewMetrics.sidebarWidthKey)
                    }
                }
            }
            // Persist the reader width only when it's actually on screen and not mid-restore.
            if subviews.count >= 2, let detail = subviews.last, detail === detailHost, !shouldRestoreDetailWidth {
                persistDetailWidth(detail.frame.width)
            }
        }

        /// Write the reader width to UserDefaults, clamped to its minimum.
        func persistDetailWidth(_ width: CGFloat) {
            guard width >= SplitViewMetrics.minDetailWidth else { return }
            let stored = UserDefaults.standard.double(forKey: SplitViewMetrics.detailWidthKey)
            if abs(stored - Double(width)) > 0.5 {
                UserDefaults.standard.set(Double(width), forKey: SplitViewMetrics.detailWidthKey)
                rememberedDetailWidth = width
            }
        }

        /// Widen the divider's hit and cursor zone without changing its
        /// visual thickness. A `.thin` divider is ~1pt, so the resize cursor
        /// and the drag only register on a sliver that's easy to miss and slip
        /// off of — the symptom is "the resize cursor barely shows." Padding a
        /// few points on each side makes the divider comfortable to grab while
        /// the visible hairline stays the same.
        func splitView(_ splitView: NSSplitView, additionalEffectiveRectOfDividerAt dividerIndex: Int) -> NSRect {
            let subviews = splitView.arrangedSubviews
            guard dividerIndex >= 0, dividerIndex < subviews.count - 1 else { return .zero }
            let grab: CGFloat = 6
            let dividerLeft = subviews[dividerIndex].frame.maxX
            return NSRect(
                x: dividerLeft - grab,
                y: 0,
                width: splitView.dividerThickness + grab * 2,
                height: splitView.bounds.height
            )
        }

        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMin: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            let hasSidebar = sidebarPresent(in: splitView)
            switch (dividerIndex, hasSidebar) {
            case (0, true):
                // Allow dragging down to the icon rail; constrainSplitPosition snaps
                // everything below minSidebarWidth to exactly the rail width.
                return SplitViewMetrics.iconSidebarWidth
            case (0, false):
                return SplitViewMetrics.minContentWidth
            case (1, true):
                let sidebarTrailing = splitView.arrangedSubviews.first?.frame.maxX ?? SplitViewMetrics.iconSidebarWidth
                return sidebarTrailing + SplitViewMetrics.minContentWidth
            default:
                return proposedMin
            }
        }

        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMax: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            let hasSidebar = sidebarPresent(in: splitView)
            switch (dividerIndex, hasSidebar) {
            case (0, true):
                // The ceiling reserves every trailing column's minimum (the
                // list, plus the reader when it's open). Room between the
                // list's current width and that ceiling is reclaimed from the
                // reader by the cascade in constrainSplitPosition.
                let subviews = splitView.arrangedSubviews
                let divider = splitView.dividerThickness
                var reservedTrailing = SplitViewMetrics.minContentWidth + divider
                if subviews.count > 2 {
                    reservedTrailing += SplitViewMetrics.minDetailWidth + divider
                }
                return min(SplitViewMetrics.maxSidebarWidth, splitView.bounds.width - reservedTrailing, proposedMax)
            case (1, true), (0, false):
                // Reserve at least minDetailWidth for the detail column.
                return proposedMax - SplitViewMetrics.minDetailWidth
            default:
                return proposedMax
            }
        }

        /// Snap the sidebar divider: below the threshold it lands on the icon rail,
        /// otherwise it can't rest below the full sidebar's minimum. The dead zone in
        /// between is unreachable, so the sidebar is always either a rail or full-size.
        func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            guard dividerIndex == 0, sidebarPresent(in: splitView) else { return proposedPosition }
            if proposedPosition < SplitViewMetrics.iconSnapThreshold {
                return SplitViewMetrics.iconSidebarWidth
            }
            return max(SplitViewMetrics.scaledMinSidebarWidth, proposedPosition)
        }

        /// Hand-roll subview resizing so the sidebar holds its current pixel width and
        /// only the article list / reader absorb the change. NSSplitView's default
        /// implementation redistributes proportionally to all subviews' ranges, which is
        /// what made the sidebar grow on every inner state change.
        func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
            let subviews = splitView.arrangedSubviews
            guard !subviews.isEmpty else { return }

            let totalWidth = splitView.bounds.width
            let totalHeight = splitView.bounds.height
            let dividerThickness = splitView.dividerThickness

            var trailingX: CGFloat = 0
            var trailing = subviews

            if sidebarPresent(in: splitView) {
                // Sidebar holds its current width (icon rail or full-size). When a
                // restore is pending — launch, or the column reappearing after being
                // hidden — seed from the persisted width so it stays put.
                var sidebarWidth: CGFloat
                if needsSidebarWidthRestore {
                    sidebarWidth = SplitViewMetrics.savedSidebarWidth()
                    needsSidebarWidthRestore = false
                } else {
                    sidebarWidth = subviews[0].frame.width
                    if sidebarWidth <= 0 { sidebarWidth = SplitViewMetrics.defaultSidebarWidth }
                    // Window grew back after being squeezed: return to the
                    // width the user chose rather than staying narrow.
                    if sidebarWidth >= SplitViewMetrics.minSidebarWidth, preferredSidebarWidth > sidebarWidth {
                        sidebarWidth = preferredSidebarWidth
                    }
                }
                sidebarWidth = SplitViewMetrics.normalizedSidebarWidth(sidebarWidth)
                if sidebarWidth >= SplitViewMetrics.minSidebarWidth, preferredSidebarWidth == 0 {
                    preferredSidebarWidth = sidebarWidth
                }

                // Don't let the sidebar squeeze the trailing columns below their minimums.
                let trailingCount = subviews.count - 1
                let trailingMin: CGFloat
                switch trailingCount {
                case 1: trailingMin = SplitViewMetrics.minContentWidth
                case 2: trailingMin = SplitViewMetrics.minContentWidth + SplitViewMetrics.minDetailWidth + dividerThickness
                default: trailingMin = 0
                }
                let maxAllowedSidebar = totalWidth - trailingMin - dividerThickness * CGFloat(trailingCount)
                if sidebarWidth > maxAllowedSidebar {
                    sidebarWidth = max(SplitViewMetrics.iconSidebarWidth, maxAllowedSidebar)
                }

                subviews[0].frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: totalHeight)
                trailingX = sidebarWidth + dividerThickness
                trailing = Array(subviews.dropFirst())
            }

            if trailing.count == 1 {
                let contentWidth = max(SplitViewMetrics.minContentWidth, totalWidth - trailingX)
                trailing[0].frame = NSRect(x: trailingX, y: 0, width: contentWidth, height: totalHeight)
                return
            }

            if trailing.count == 2 {
                let availableWidth = totalWidth - trailingX - dividerThickness

                var contentWidth: CGFloat
                var detailWidth: CGFloat

                if shouldRestoreDetailWidth, let remembered = rememberedDetailWidth {
                    // The reader pane was just reopened — restore the user's last
                    // detail width and give whatever's left to the content column,
                    // clamped to the per-column minimums.
                    detailWidth = remembered
                    detailWidth = min(detailWidth, availableWidth - SplitViewMetrics.minContentWidth)
                    detailWidth = max(SplitViewMetrics.minDetailWidth, detailWidth)
                    contentWidth = availableWidth - detailWidth
                    shouldRestoreDetailWidth = false
                } else {
                    let oldContentWidth = trailing[0].frame.width
                    let oldDetailWidth = trailing[1].frame.width
                    let oldTrailingTotal = oldContentWidth + oldDetailWidth
                    if oldTrailingTotal > 1 {
                        let contentRatio = oldContentWidth / oldTrailingTotal
                        contentWidth = availableWidth * contentRatio
                        detailWidth = availableWidth - contentWidth
                    } else {
                        contentWidth = SplitViewMetrics.defaultContentWidth
                        detailWidth = availableWidth - contentWidth
                    }

                    if contentWidth < SplitViewMetrics.minContentWidth {
                        contentWidth = SplitViewMetrics.minContentWidth
                        detailWidth = availableWidth - contentWidth
                    }
                    if detailWidth < SplitViewMetrics.minDetailWidth {
                        detailWidth = SplitViewMetrics.minDetailWidth
                        contentWidth = availableWidth - detailWidth
                    }
                }

                let detailX = trailingX + contentWidth + dividerThickness
                trailing[0].frame = NSRect(x: trailingX, y: 0, width: contentWidth, height: totalHeight)
                trailing[1].frame = NSRect(x: detailX, y: 0, width: detailWidth, height: totalHeight)
            }
        }
    }
}

private struct FullWindowImagePreview: View {
    let url: URL
    let onClose: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let horizontalInset = min(max(proxy.size.width * 0.03, 24), 56)
            let verticalInset = min(max(proxy.size.height * 0.035, 24), 48)
            let imageWidth = max(160, proxy.size.width - horizontalInset * 2)
            let imageHeight = max(160, proxy.size.height - verticalInset * 2)

            ZStack {
                Color.black.opacity(0.96)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onClose)

                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: imageWidth, maxHeight: imageHeight)
                            .contentShape(Rectangle())
                            .onTapGesture { }
                    case .failure:
                        VStack(spacing: 10) {
                            Image(systemName: "photo")
                                .font(.system(size: 40, weight: .regular))
                            Text("Failed to load image")
                                .font(.headline)
                        }
                        .foregroundStyle(.white.opacity(0.72))
                    case .empty:
                        ProgressView()
                            .tint(.white)
                            .controlSize(.large)
                    @unknown default:
                        EmptyView()
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)

                VStack {
                    HStack {
                        Spacer()
                        Button(action: onClose) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 30, weight: .semibold))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.escape, modifiers: [])
                        .padding(.top, 18)
                        .padding(.trailing, 20)
                    }
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.96))
    }
}

private struct ToolbarBackgroundModifier: ViewModifier {
    @EnvironmentObject private var settings: SettingsStore

    func body(content: Content) -> some View {
        let wash = settings.themeWash ?? Color(nsColor: .windowBackgroundColor)
        if #available(macOS 15.0, *) {
            content
                .toolbarBackground(wash, for: .windowToolbar)
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        } else {
            // toolbarBackground and its visibility overload are macOS 13+;
            // only the toolbarBackgroundVisibility spelling needs 15.
            content
                .toolbarBackground(wash, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
        }
    }
}

private struct ReaderPaneView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @Binding var showReaderPane: Bool
    @Binding var isExpanded: Bool

    var body: some View {
        ContentReaderView(
            onExpand: {
                withAnimation(.easeInOut(duration: 0.25)) {
                    isExpanded = true
                }
            },
            onClose: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showReaderPane = false
                }
            }
        )
    }
}


// MARK: - Refresh Progress Chip

/// The toolbar's refresh button, swapping to the progress chip while a
/// multi-feed refresh runs. It is the only view that observes
/// `RefreshProgressStore`: keeping the observation inside this leaf means
/// the ~500ms progress ticks re-render just this control, not the whole
/// toolbar owner and the selection-observing panes.
private struct RefreshToolbarControl: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var refreshProgress: RefreshProgressStore

    var body: some View {
        if refreshProgress.isRefreshing {
            RefreshProgressChip(
                completed: refreshProgress.refreshCompletedCount,
                total: refreshProgress.refreshTotalCount
            )
        } else {
            Button {
                // User-initiated refresh = hard refresh (ignore stored
                // etag / last-modified) so 304-stuck feeds recover.
                Task { await feedStore.refreshAll(force: true) }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .labelStyle(.iconOnly)
            .help("Refresh All (\u{2318}R)")
        }
    }
}

/// Small toolbar chip shown while a multi-feed refresh is in flight. Replaces the bare
/// spinner with concrete progress ("423 / 1,104") so users with many feeds can see how
/// far along they are. Backed by `RefreshProgressStore.refreshCompletedCount` /
/// `refreshTotalCount`, both of which are throttled (~5/sec) by the refresh batcher.
private struct RefreshProgressChip: View {
    let completed: Int
    let total: Int

    var body: some View {
        HStack(spacing: 5) {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.85)
                .frame(width: 12, height: 12)
            if total > 0 {
                Text(progressLabel)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
        .fixedSize(horizontal: true, vertical: false)
        .help(tooltipLabel)
    }

    /// Compact form ("72/1104") so the chip stays narrow enough to coexist with the
    /// rest of the leading toolbar without forcing macOS to truncate it. Full count
    /// with comma-formatted thousands separator lives in the hover tooltip.
    private var progressLabel: String { "\(completed)/\(total)" }

    private var tooltipLabel: String {
        if total == 0 { return "Refreshing\u{2026}" }
        let percent = Int((Double(completed) / Double(total)) * 100)
        return "Refreshing \(completed.formatted(.number)) of \(total.formatted(.number)) feeds (\(percent)%)"
    }
}

// MARK: - Header Search Field

private struct HeaderSearchField: View {
    @ObservedObject var uiState: UIStateStore
    @FocusState private var focused: Bool
    @State private var draft: String = ""

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField("Search", text: $draft)
                .focused($focused)
                .onReceive(NotificationCenter.default.publisher(for: .newsAppFocusSearch)) { _ in focused = true }
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .onAppear { draft = uiState.searchText }
                .onChange(of: draft) { _, newValue in
                    // Debounce so each keystroke doesn't re-filter the whole
                    // article set; large libraries make that visibly laggy.
                    if newValue.isEmpty {
                        uiState.clearSearch()
                    } else {
                        uiState.scheduleSearch(newValue)
                    }
                }
                .onChange(of: uiState.searchText) { _, newValue in
                    if newValue != draft { draft = newValue }
                }
                .onChange(of: uiState.searchClearSeq) { _, _ in
                    draft = ""
                }
            if !draft.isEmpty {
                Button {
                    draft = ""
                    uiState.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .frame(width: 180)
    }
}

extension Notification.Name {
    static let newsAppFocusSearch = Notification.Name("newsapp.focusSearch")
}
