import SwiftUI
import AppKit

/// Widths for the sidebar's icon-only mode. Shared with the split view in
/// MainSplitView.swift, whose divider snapping produces exactly these two zones:
/// the rail width, or at/above the full sidebar minimum.
enum SidebarRailMetrics {
    /// Pixel width of the icon-only rail the divider snaps to.
    static let railWidth: CGFloat = 72
    /// Below this measured width the sidebar renders as the icon rail. Sits in the
    /// unreachable dead zone between the rail width and the full sidebar minimum.
    static let iconModeThreshold: CGFloat = 110
    /// Width the hidden full sidebar lays out at while the rail shows, so its
    /// List isn't squeezed into the 72pt rail.
    static let hiddenFullSidebarWidth: CGFloat = 200

    /// Width the full sidebar lays out at for a measured column width. On show
    /// it must match the column, or its unread counts run under the divider.
    static func fullSidebarWidth(column: CGFloat) -> CGFloat {
        column < iconModeThreshold ? hiddenFullSidebarWidth : column
    }
}

struct FeedListView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    /// Observed for the account sections only; with no service accounts the
    /// sidebar renders the exact pre-accounts layout and this store never
    /// publishes.
    @EnvironmentObject private var accountsStore: AccountsStore
    @StateObject private var radioStore = RadioStore.shared
    @StateObject private var radioPlayer = RadioPlayer.shared
    /// Drives the Edit Feed sheet via `.sheet(item:)` — guarantees the feed is non-nil
    /// when SwiftUI evaluates the sheet's content. Avoids the
    /// `.sheet(isPresented:) { if let … }` race where the sheet could render empty.
    @State private var feedToEdit: Feed?
    /// Drag state for inline sidebar reordering. Held but not observed here:
    /// only the per-row indicator overlays subscribe, so a drag hover doesn't
    /// re-render the whole list.
    /// Drives the topic editor via `.sheet(item:)` for the same non-nil guarantee
    /// as `feedToEdit`; `.create` and `.edit` share one sheet.
    @State private var topicSheet: TopicSheetMode?

    var body: some View {
        // The split view snaps this column to either the icon rail width or a
        // full-size width, so the measured width picks the rendering mode.
        GeometryReader { proxy in
            // One grouped-feeds snapshot per body pass: every derived value
            // below (category names, visibility, sort, per-category feeds)
            // reads this dictionary instead of re-asking the store.
            let grouped = feedStore.feedsByCategory()
            let isRail = proxy.size.width < SidebarRailMetrics.iconModeThreshold
            // The full sidebar's List stays mounted in rail mode, hidden. Tearing
            // it down mid divider-drag destroys its NSOutlineView inside AppKit's
            // live resize, and SwiftUI then reads the dead graph and aborts
            // (AG precondition failure in OutlineListCoordinator). Only the rail,
            // a plain ScrollView, is inserted and removed.
            ZStack(alignment: .topLeading) {
                fullSidebar(grouped: grouped)
                    .frame(width: SidebarRailMetrics.fullSidebarWidth(column: proxy.size.width),
                           height: proxy.size.height, alignment: .topLeading)
                    .opacity(isRail ? 0 : 1)
                    .allowsHitTesting(!isRail)
                    .accessibilityHidden(isRail)
                if isRail {
                    SidebarIconRail(feeds: railFeeds(grouped: grouped))
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .clipped()
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .sheet(item: $feedToEdit) { feed in
            EditFeedSheet(feed: feed, isPresented: Binding(
                get: { feedToEdit != nil },
                set: { if !$0 { feedToEdit = nil } }
            ))
        }
        .sheet(item: $topicSheet) { mode in
            TopicEditorView(
                topic: mode.topic,
                isPresented: Binding(
                    get: { topicSheet != nil },
                    set: { if !$0 { topicSheet = nil } }
                )
            )
            .environmentObject(feedStore)
            .environmentObject(settings)
        }
        .onReceive(StageHarness.viewCommands) { handleStageCommand($0) }
    }

    private func fullSidebar(grouped: [String: [Feed]]) -> some View {
        VStack(spacing: 0) {
            SidebarControlBar(
                allCategoryNames: Array(grouped.keys),
                // Account sections only render (and are foldable) once a service
                // account exists; then every account, local included, is a
                // collapsible section.
                collapsibleAccountIDs: accountsStore.hasServiceAccounts
                    ? accountsStore.allAccounts.map { $0.id.uuidString }
                    : [],
                hasTopics: !feedStore.topics.isEmpty
            )
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 4)
                // Above the List so the bar's hover tips can draw over its rows.
                .zIndex(1)
            ScrollViewReader { proxy in
            List(selection: $feedStore.selectedSidebarItem) {
                Section {
                    let allSelected = feedStore.selectedSidebarItem == .list(FeedStore.allFeedsID)
                    ListEntryRow(
                        listID: FeedStore.allFeedsID,
                        title: "All Feeds",
                        iconSystemName: "tray.full",
                        iconURL: nil
                    )
                    .tag(Optional(SidebarSelection.list(FeedStore.allFeedsID)))
                    .id(SidebarSelection.list(FeedStore.allFeedsID))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        feedStore.selectedSidebarItem = .list(FeedStore.allFeedsID)
                    }
                    .listRowBackground(selectionBackground(allSelected))

                    let unreadSelected = feedStore.selectedSidebarItem == .list(FeedStore.unreadID)
                    ListEntryRow(
                        listID: FeedStore.unreadID,
                        title: "Unread",
                        iconSystemName: "circle.inset.filled",
                        iconURL: nil
                    )
                    .tag(Optional(SidebarSelection.list(FeedStore.unreadID)))
                    .id(SidebarSelection.list(FeedStore.unreadID))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        feedStore.selectedSidebarItem = .list(FeedStore.unreadID)
                    }
                    .listRowBackground(selectionBackground(unreadSelected))

                    let bookmarksSelected = feedStore.selectedSidebarItem == .list(FeedStore.favoritesID)
                    ListEntryRow(
                        listID: FeedStore.favoritesID,
                        title: "Bookmarks",
                        iconSystemName: "bookmark.fill",
                        iconURL: nil,
                        showBookmarkCount: true
                    )
                    .tag(Optional(SidebarSelection.list(FeedStore.favoritesID)))
                    .id(SidebarSelection.list(FeedStore.favoritesID))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        feedStore.selectedSidebarItem = .list(FeedStore.favoritesID)
                    }
                    .listRowBackground(selectionBackground(bookmarksSelected))

                }

                topicsSection

                // With only the local account the pre-accounts layout renders
                // untouched (PRD §5.2: "nothing changes"). Account sections
                // exist only once a service account is configured.
                if accountsStore.hasServiceAccounts {
                    let accounts = orderedAccounts
                    ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                        accountSection(account, nextAccountID: index + 1 < accounts.count
                            ? accounts[index + 1].id.uuidString : nil)
                    }
                } else {
                    let categories = globalCategoryList(grouped: grouped)
                    ForEach(Array(categories.enumerated()), id: \.element) { index, category in
                        categorySection(
                            category,
                            grouped: grouped,
                            nextFolder: index + 1 < categories.count ? categories[index + 1] : nil
                        )
                    }
                }
                // MARK: - Radio Section (user-added stream URLs only)
                if settings.radioEnabled {
                    Section {
                        let stationCount = radioStore.allStations.count
                        let radioBrowseSelected = feedStore.selectedSidebarItem == .radioBrowse
                        MediaSectionRow(
                            title: "My Stations",
                            count: stationCount,
                            icon: "radio.fill",
                            isSelected: radioBrowseSelected
                        )
                        .tag(Optional(SidebarSelection.radioBrowse))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            feedStore.selectedSidebarItem = .radioBrowse
                        }
                        .listRowBackground(selectionBackground(radioBrowseSelected))

                        // Favorites
                        if !radioStore.favorites.isEmpty {
                            let radioFavSelected = feedStore.selectedSidebarItem == .radioFavorites
                            MediaSectionRow(
                                title: "Favorites",
                                count: radioStore.favorites.count,
                                icon: "star.fill",
                                isSelected: radioFavSelected
                            )
                            .tag(Optional(SidebarSelection.radioFavorites))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                feedStore.selectedSidebarItem = .radioFavorites
                            }
                            .listRowBackground(selectionBackground(radioFavSelected))
                        }
                    } header: {
                        Text("Radio")
                            .padding(.leading, settings.scaled(6))
                            .font(settings.listFont(size: settings.feedTitleSize, weight: .semibold))
                            .foregroundStyle(SidebarRowColors.title(for: colorScheme))
                    }
                }

            }
            .listStyle(.sidebar)
            // Hidden-until-scrolling scrollbars (app-wide policy).
            .scrollIndicators(.automatic)
            .tint(settings.themeAccent)
            .modifier(HardScrollEdgeModifier())
            .frame(maxHeight: .infinity)
            .onChange(of: feedStore.selectedSidebarItem) { _, newValue in
                // Not animated: inside withAnimation, scrolling this List to a
                // row that is off screen does nothing.
                if case .feed(let feedID) = newValue {
                    // A clicked row is already on screen; scrolling could jump
                    // to the same feed's row in another category.
                    if let event = NSApp.currentEvent?.type, [.leftMouseDown, .leftMouseUp].contains(event) { return }
                    // The ForEach's id. The List doesn't know the row's own
                    // .id() until that row has been built.
                    proxy.scrollTo(feedID)
                } else if let newValue {
                    proxy.scrollTo(newValue)
                }
            }
            } // ScrollViewReader

            // Pinned Now Playing mini player at bottom
            if let station = radioPlayer.currentStation {
                Divider()
                SidebarMiniPlayer(station: station, isPlaying: radioPlayer.isPlaying)
            }
        }
        .environment(\.sidebarIconScale, CGFloat(settings.scaled(1)))
    }

    /// Feeds for the icon rail, flattened in the same order as the full sidebar's
    /// category sections (collapse state is ignored — the rail has no headers to
    /// collapse under). A feed appearing in several categories shows once.
    private func railFeeds(grouped: [String: [Feed]]) -> [Feed] {
        // With service accounts the full sidebar orders each account section
        // on its own, so the rail walks the sections the same way.
        if accountsStore.hasServiceAccounts {
            var seen = Set<UUID>()
            var result: [Feed] = []
            for account in orderedAccounts {
                let scoped = feedStore.feedsByCategory(forAccount: account.id)
                for category in accountCategoryList(account, scopedGrouped: scoped) {
                    for feed in visibleFeeds(in: category, grouped: scoped, accountID: account.id)
                    where seen.insert(feed.id).inserted {
                        result.append(feed)
                    }
                }
            }
            return result
        }
        let categories: [String]
        if settings.sidebarSortMode == .custom {
            categories = orderedCustomSidebarItems(grouped: grouped).compactMap { item in
                item.kind == .category ? item.value : nil
            }
        } else {
            categories = sortedCategories(grouped: grouped)
        }
        var seen = Set<UUID>()
        var result: [Feed] = []
        for category in categories {
            for feed in visibleFeeds(in: category, grouped: grouped) where seen.insert(feed.id).inserted {
                result.append(feed)
            }
        }
        return result
    }

    /// Account sections in the user's custom arrangement; accounts the user
    /// hasn't placed keep the store's default order (local first).
    private var orderedAccounts: [Account] {
        CategorySorting.applyCustomIDOrder(
            order: settings.customAccountOrder,
            to: accountsStore.allAccounts
        ) { $0.id.uuidString }
    }

    private func visibleCategoryNames(grouped: [String: [Feed]]) -> [String] {
        grouped.keys.filter { category in
            if !settings.sidebarFilterUnreadOnly { return true }
            return categoryUnreadCount(category, grouped: grouped) > 0
        }
    }

    private func defaultCustomSidebarItems(grouped: [String: [Feed]]) -> [SidebarCustomOrderItem] {
        CategorySorting
            .applyCustom(order: settings.customCategoryOrder, to: visibleCategoryNames(grouped: grouped))
            .map { SidebarCustomOrderItem.category($0) }
    }

    private func orderedCustomSidebarItems(grouped: [String: [Feed]]) -> [SidebarCustomOrderItem] {
        CategorySorting.applyCustomSidebarOrder(
            order: settings.customSidebarItemOrder,
            to: defaultCustomSidebarItems(grouped: grouped)
        )
    }

    /// Categories that should appear in the sidebar — filtered if the user toggled the
    /// "show only with unread" filter on, then sorted per the chosen sort mode.
    private func sortedCategories(grouped: [String: [Feed]]) -> [String] {
        let visible = visibleCategoryNames(grouped: grouped)

        switch settings.sidebarSortMode {
        case .alphabetical:
            return visible.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        case .byUnreadCount:
            return visible.sorted { cat1, cat2 in
                let a = categoryUnreadCount(cat1, grouped: grouped)
                let b = categoryUnreadCount(cat2, grouped: grouped)
                if a != b { return a > b }
                return cat1 < cat2
            }
        case .custom:
            return CategorySorting.applyCustom(order: settings.customCategoryOrder, to: Array(visible))
        }
    }

    /// Feeds inside a category after applying the unread filter and the chosen
    /// sort. `accountID` scopes the custom feed order to the account section
    /// being rendered; the global (no service accounts) sidebar and the icon
    /// rail hold local feeds only, so they default to the local account.
    private func visibleFeeds(in category: String, grouped: [String: [Feed]], accountID: UUID = Account.localAccountID) -> [Feed] {
        var feeds = grouped[category] ?? []
        if settings.sidebarFilterUnreadOnly {
            feeds = feeds.filter { feedStore.feedBadgeCount(for: $0.id, mode: .unread) > 0 }
        }
        switch settings.sidebarSortMode {
        case .alphabetical:
            return feeds.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .byUnreadCount:
            return feeds.sorted { a, b in
                let aCount = feedStore.feedBadgeCount(for: a.id, mode: .unread)
                let bCount = feedStore.feedBadgeCount(for: b.id, mode: .unread)
                if aCount != bCount { return aCount > bCount }
                return a.name < b.name
            }
        case .custom:
            // Hand-ordered feeds first, the rest alphabetical so new
            // subscriptions stay visible.
            return CategorySorting.applyCustomIDOrder(
                order: settings.feedOrder(accountID: accountID.uuidString, category: category),
                to: feeds.sorted { $0.name < $1.name }
            ) { $0.id.uuidString }
        }
    }

    private func categoryUnreadCount(_ category: String, grouped: [String: [Feed]]) -> Int {
        (grouped[category] ?? []).reduce(0) { partial, feed in
            // Disabled feeds are hidden from the category's article list, so keep
            // their unread out of the category badge too.
            guard feed.isEnabled else { return partial }
            return partial + feedStore.feedBadgeCount(for: feed.id, mode: .unread)
        }
    }

    /// Folder order for the single-account sidebar. Custom lists were merged
    /// into categories, so only category entries remain of the custom order.
    private func globalCategoryList(grouped: [String: [Feed]]) -> [String] {
        guard settings.sidebarSortMode == .custom else { return sortedCategories(grouped: grouped) }
        let visible = Set(visibleCategoryNames(grouped: grouped))
        return orderedCustomSidebarItems(grouped: grouped).compactMap { item in
            item.kind == .category && visible.contains(item.value) ? item.value : nil
        }
    }

    // MARK: - UI test harness (SCREENSHOT_STAGE=1 only)

    private func handleStageCommand(_ command: String) {
        if command == "newTopic" {
            topicSheet = .create
        } else if command == "closeSheet" {
            topicSheet = nil
            feedToEdit = nil
        } else if command.hasPrefix("reorder:") {
            StageHarness.result = stageReorder(String(command.dropFirst("reorder:".count)))
        }
    }

    /// Replays a sidebar drop without a pointer: builds the same drag item and
    /// drop row the rows would hand the drop delegate, then runs the same
    /// `SidebarReorder.resolve` + `dragContext.perform` path.
    ///
    /// JSON: `{"item":{"kind":"feed|folder|topic|account","name":"…","folder":"…","account":"…"},
    ///         "target":{"kind":"feed|folder|topic|topicsHeader|account","name":"…","folder":"…","account":"…"},
    ///         "upper":true,"dryRun":false}`
    /// `folder` defaults to the feed's first category, `account` to Local.
    private func stageReorder(_ json: String) -> String {
        struct Ref: Decodable {
            var kind: String
            var name: String?
            var folder: String?
            var account: String?
        }
        struct Spec: Decodable {
            var item: Ref
            var target: Ref
            var upper: Bool?
            var dryRun: Bool?
        }
        guard let data = json.data(using: .utf8), let spec = try? JSONDecoder().decode(Spec.self, from: data) else {
            return "error: bad reorder JSON"
        }

        func account(_ ref: Ref) -> Account? {
            guard let key = ref.account else { return accountsStore.allAccounts.first { $0.isLocal } }
            return accountsStore.allAccounts.first {
                $0.id.uuidString.caseInsensitiveCompare(key) == .orderedSame
                    || $0.sidebarDisplayName.caseInsensitiveCompare(key) == .orderedSame
            }
        }
        func feed(_ ref: Ref) -> Feed? {
            feedStore.feeds.first { $0.name.caseInsensitiveCompare(ref.name ?? "") == .orderedSame }
        }
        func topic(_ ref: Ref) -> Topic? {
            feedStore.topics.first { $0.name.caseInsensitiveCompare(ref.name ?? "") == .orderedSame }
        }
        /// Folder order and per-folder visible feeds as the account's section renders them.
        func layout(_ account: Account) -> (folders: [String], grouped: [String: [Feed]]) {
            if accountsStore.hasServiceAccounts {
                let scoped = feedStore.feedsByCategory(forAccount: account.id)
                return (accountCategoryList(account, scopedGrouped: scoped), scoped)
            }
            let grouped = feedStore.feedsByCategory()
            return (globalCategoryList(grouped: grouped), grouped)
        }
        func shown(_ folder: String, _ account: Account, _ grouped: [String: [Feed]]) -> [Feed] {
            settings.collapsedCategories.contains(folder)
                ? [] : visibleFeeds(in: folder, grouped: grouped, accountID: account.id)
        }

        guard let itemAccount = account(spec.item), let targetAccount = account(spec.target) else {
            return "error: unknown account"
        }

        let item: SidebarDragItem
        switch spec.item.kind {
        case "feed":
            guard let f = feed(spec.item),
                  let folder = spec.item.folder ?? layout(itemAccount).folders.first(where: {
                      (layout(itemAccount).grouped[$0] ?? []).contains { $0.id == f.id }
                  }) else { return "error: item feed/folder not found" }
            item = .feed(id: f.id.uuidString, folder: folder, accountID: itemAccount.id.uuidString)
        case "folder":
            guard let name = spec.item.name else { return "error: item folder needs name" }
            item = .folder(name: name, accountID: itemAccount.id.uuidString)
        case "topic":
            guard let t = topic(spec.item) else { return "error: item topic not found" }
            item = .topic(id: t.id.uuidString)
        case "account":
            item = .account(id: itemAccount.id.uuidString)
        default:
            return "error: unknown item kind"
        }

        let accountString = targetAccount.id.uuidString
        let (folders, grouped) = layout(targetAccount)
        let row: SidebarDropRow
        switch spec.target.kind {
        case "folder":
            guard let name = spec.target.name, let index = folders.firstIndex(of: name) else {
                return "error: target folder not visible"
            }
            row = folderDropRow(name, accountID: accountString,
                                nextFolder: index + 1 < folders.count ? folders[index + 1] : nil,
                                shownFeeds: shown(name, targetAccount, grouped))
        case "feed":
            guard let f = feed(spec.target),
                  let folder = spec.target.folder ?? folders.first(where: {
                      shown($0, targetAccount, grouped).contains { $0.id == f.id }
                  }),
                  let folderIndex = folders.firstIndex(of: folder) else { return "error: target feed not visible" }
            let feeds = shown(folder, targetAccount, grouped)
            guard let index = feeds.firstIndex(where: { $0.id == f.id }) else { return "error: target feed not visible" }
            row = feedDropRow(f, index: index, in: folder, accountID: accountString,
                              nextFolder: folderIndex + 1 < folders.count ? folders[folderIndex + 1] : nil,
                              shownFeeds: feeds)
        case "topic":
            let topics = feedStore.topics
            guard let t = topic(spec.target), let index = topics.firstIndex(where: { $0.id == t.id }) else {
                return "error: target topic not found"
            }
            row = SidebarDropRow(kind: .topic, key: "topic|\(t.id.uuidString)", itemID: t.id.uuidString,
                                 nextSibling: index + 1 < topics.count ? topics[index + 1].id.uuidString : nil)
        case "topicsHeader":
            row = SidebarDropRow(kind: .topicsHeader, key: "topics-header",
                                 nextSibling: feedStore.topics.first?.id.uuidString)
        case "account":
            let accounts = orderedAccounts
            guard let index = accounts.firstIndex(where: { $0.id == targetAccount.id }) else {
                return "error: target account not visible"
            }
            let endKey: String = {
                guard !settings.collapsedAccountIDs.contains(accountString), let last = folders.last else {
                    return "acct|\(accountString)"
                }
                return folderEndKey(accountString, last, shownFeeds: shown(last, targetAccount, grouped))
            }()
            row = SidebarDropRow(kind: .account, key: "acct|\(accountString)", accountID: accountString,
                                 itemID: accountString,
                                 nextSibling: index + 1 < accounts.count ? accounts[index + 1].id.uuidString : nil,
                                 blockEndKey: endKey)
        default:
            return "error: unknown target kind"
        }

        guard let resolved = SidebarReorder.resolve(
            item: item, row: row, isUpperHalf: spec.upper ?? true, sortMode: settings.sidebarSortMode
        ) else { return "rejected (resolve returned nil)" }
        if spec.dryRun != true { applyReorder(resolved.plan) }
        return "\(spec.dryRun == true ? "would-apply" : "applied") \(resolved.plan)"
    }

    // MARK: - Drag and drop

    /// Reordering by drag is a Custom-sort feature; other sort modes derive
    /// the order, so their saved custom order must stay untouched.
    private var reorderEnabled: Bool { settings.sidebarSortMode == .custom }

    private var localAccountString: String { Account.localAccountID.uuidString }

    private func applyReorder(_ plan: SidebarDropPlan) {
        SidebarReorder.apply(plan, feedStore: feedStore, settings: settings, accountsStore: accountsStore)
    }

    /// Reordering inside a folder uses the List's native move (NSOutlineView's
    /// own drag). Custom `onDrag`/`onDrop` rows inside this List wedged
    /// AppKit's drag session after a drop, so the sidebar has no other drags:
    /// folders, accounts and cross-folder moves live in Manage Sources >
    /// Organize, and feeds also get Move to Folder in their context menu.
    private func feedMoveHandler(
        _ shownFeeds: [Feed], accountID: String, category: String
    ) -> ((IndexSet, Int) -> Void)? {
        guard reorderEnabled else { return nil }
        return { offsets, target in
            guard let first = offsets.first, shownFeeds.indices.contains(first) else { return }
            let moving = shownFeeds[first].id.uuidString
            let before = target < shownFeeds.count ? shownFeeds[target].id.uuidString : nil
            guard before != moving else { return }
            applyReorder(.moveFeed(id: moving, accountID: accountID, from: category, to: category,
                                   before: before, positioned: true))
        }
    }

    /// Every folder the feed could move to within its own account.
    @ViewBuilder
    private func moveToFolderMenu(_ feed: Feed, from folder: String, accountID: String) -> some View {
        let grouped: [String: [Feed]] = accountsStore.hasServiceAccounts
            ? UUID(uuidString: accountID).map { feedStore.feedsByCategory(forAccount: $0) } ?? [:]
            : feedStore.feedsByCategory()
        let targets = grouped.keys.filter { $0 != folder }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if !targets.isEmpty {
            Menu {
                ForEach(targets, id: \.self) { target in
                    Button(target) {
                        applyReorder(.moveFeed(id: feed.id.uuidString, accountID: accountID, from: folder,
                                               to: target, before: nil, positioned: reorderEnabled))
                    }
                }
            } label: {
                Label("Move to Folder", systemImage: "folder")
            }
        }
    }

    private func folderKey(_ accountID: String, _ category: String) -> String {
        "cat|\(accountID)|\(category)"
    }

    private func feedKey(_ accountID: String, _ category: String, _ feed: Feed) -> String {
        "feed|\(accountID)|\(category)|\(feed.id.uuidString)"
    }

    /// Key of the last row of a folder block: its last shown feed, or the
    /// header when collapsed or empty.
    private func folderEndKey(_ accountID: String, _ category: String, shownFeeds: [Feed]) -> String {
        shownFeeds.last.map { feedKey(accountID, category, $0) } ?? folderKey(accountID, category)
    }

    private func folderDropRow(
        _ category: String, accountID: String, nextFolder: String?, shownFeeds: [Feed]
    ) -> SidebarDropRow {
        SidebarDropRow(
            kind: .folder,
            key: folderKey(accountID, category),
            accountID: accountID,
            folder: category,
            nextFolder: nextFolder,
            blockHeaderKey: folderKey(accountID, category),
            blockEndKey: folderEndKey(accountID, category, shownFeeds: shownFeeds)
        )
    }

    private func feedDropRow(
        _ feed: Feed, index: Int, in category: String, accountID: String,
        nextFolder: String?, shownFeeds: [Feed]
    ) -> SidebarDropRow {
        SidebarDropRow(
            kind: .feed,
            key: feedKey(accountID, category, feed),
            accountID: accountID,
            folder: category,
            itemID: feed.id.uuidString,
            nextSibling: index + 1 < shownFeeds.count ? shownFeeds[index + 1].id.uuidString : nil,
            nextFolder: nextFolder,
            blockHeaderKey: folderKey(accountID, category),
            blockEndKey: folderEndKey(accountID, category, shownFeeds: shownFeeds),
            // Row 0 of the block is the header, so feed i is row i + 1 of count + 1.
            inFirstHalfOfBlock: (index + 1) * 2 < shownFeeds.count + 1
        )
    }

    /// Themed selection fill that also turns off the table's native system-blue
    /// highlight, so a selected sidebar row always uses the theme accent.
    @ViewBuilder
    private func selectionBackground(_ isSelected: Bool, opacity: Double = 0.25) -> some View {
        ZStack {
            if isSelected { Color.accentColor.opacity(opacity) }
            ListSelectionHighlightDisabler()
        }
    }

    // MARK: - Topics

    /// Saved keyword searches, pinned under the smart lists. The header's +
    /// is the entry point for creating one; when none exist yet, a placeholder
    /// row keeps the feature discoverable.
    private var topicsSection: some View {
        Section {
            // Rendered as a row (not a Section header) so its chevron, label,
            // and insets line up exactly with the category dropdowns below.
            topicsHeaderRow

            if feedStore.topics.isEmpty {
                if !settings.topicsSectionCollapsed {
                    // Same icon slot and label column as the feed rows above and
                    // below, so the placeholder lines up with them.
                    Button {
                        topicSheet = .create
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: settings.scaled(15)))
                                .foregroundStyle(.secondary)
                                .frame(width: settings.scaled(28), height: settings.scaled(28))
                            Text("New Topic…")
                                .font(settings.listFont(size: settings.feedTitleSize, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Follow a subject by keywords across all your feeds")
                }
            } else if !settings.topicsSectionCollapsed {
                let topics = feedStore.topics
                ForEach(topics, id: \.id) { topic in
                    topicRow(topic)
                }
                .onMove(perform: reorderEnabled ? { offsets, target in
                    guard let first = offsets.first, topics.indices.contains(first) else { return }
                    let before = target < topics.count ? topics[target].id.uuidString : nil
                    applyReorder(.moveTopic(id: topics[first].id.uuidString, before: before))
                } : nil)
            }
        }
    }

    /// Mirrors `CategoryHeader`'s layout (14pt chevron slot, 8pt spacing,
    /// title-1 semibold secondary label) so Topics reads as a peer of the
    /// category dropdowns; the + sits where their count badge does. The
    /// chevron always shows (collapsing also hides the empty-state row).
    private var topicsHeaderRow: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    settings.topicsSectionCollapsed.toggle()
                }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: settings.scaled(10), weight: .semibold))
                    .foregroundStyle(Color.secondary)
                    .rotationEffect(.degrees(settings.topicsSectionCollapsed ? 0 : 90))
                    .frame(width: settings.scaled(14), height: settings.scaled(14))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(settings.topicsSectionCollapsed ? "Show topics" : "Hide topics")

            Text("Topics")
                .font(settings.listFont(size: settings.feedTitleSize, weight: .semibold))
                .foregroundStyle(SidebarRowColors.title(for: colorScheme))

            Spacer(minLength: 4)

            // With no topics the placeholder row below is the only add
            // affordance; the header + appears once there is something to add to.
            if !feedStore.topics.isEmpty {
                Button {
                    topicSheet = .create
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: settings.scaled(10), weight: .semibold))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("New Topic")
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) {
                settings.topicsSectionCollapsed.toggle()
            }
        }
    }

    @ViewBuilder
    private func topicRow(_ topic: Topic) -> some View {
        let isSelected = feedStore.selectedSidebarItem == .topic(topic.id)
        let topicID = topic.id.uuidString
        TopicRow(topic: topic)
            .tag(Optional(SidebarSelection.topic(topic.id)))
            .id(SidebarSelection.topic(topic.id))
            .contentShape(Rectangle())
            .onTapGesture {
                feedStore.selectedSidebarItem = .topic(topic.id)
            }
            .listRowBackground(selectionBackground(isSelected))
            .contextMenu {
                Button {
                    topicSheet = .edit(topic)
                } label: {
                    Label("Edit Topic", systemImage: "pencil")
                }

                Button {
                    feedStore.markAllAsRead(for: .topic(topic.id))
                } label: {
                    Label("Mark All as Read", systemImage: "checkmark.circle")
                }

                Divider()

                Button(role: .destructive) {
                    feedStore.deleteTopic(id: topic.id)
                } label: {
                    Label("Delete Topic", systemImage: "trash")
                }
            }
    }

    @ViewBuilder
    private func categorySection(_ category: String, grouped: [String: [Feed]], nextFolder: String?) -> some View {
        Section {
            let selection = SidebarSelection.category(category, accountID: nil)
            let categorySelected = feedStore.selectedSidebarItem == selection
            let accountID = localAccountString
            let shownFeeds = settings.collapsedCategories.contains(category)
                ? [] : visibleFeeds(in: category, grouped: grouped)
            CategoryHeader(
                category: category,
                unreadCount: categoryUnreadCount(category, grouped: grouped),
                isSelected: categorySelected,
                isCollapsed: settings.collapsedCategories.contains(category),
                onToggleCollapse: { settings.toggleCategoryCollapsed(category) }
            )
            .equatable()
            .tag(Optional(selection))
            .id(selection)
            .onTapGesture {
                feedStore.selectedSidebarItem = selection
            }
            .listRowBackground(selectionBackground(categorySelected))
            .contextMenu {
                Button {
                    feedStore.markAllAsRead(for: selection)
                } label: {
                    Label("Mark All as Read", systemImage: "checkmark.circle")
                }
            }

            ForEach(shownFeeds, id: \.id) { feed in
                feedRow(
                    feed, in: category,
                    accountID: accountID
                )
            }
            .onMove(perform: feedMoveHandler(shownFeeds, accountID: accountID, category: category))
        }
    }

    // MARK: - Account sections (rendered only once service accounts exist)

    /// One sidebar section per account: a collapse-only header (accounts are
    /// not selectable, mirroring how categories collapse) with the account's
    /// own categories and feeds inside (PRD §5.2). Smart lists and Topics
    /// above stay global and aggregate across accounts.
    @ViewBuilder
    private func accountSection(_ account: Account, nextAccountID: String?) -> some View {
        let isCollapsed = settings.collapsedAccountIDs.contains(account.id.uuidString)
        let scopedGrouped = feedStore.feedsByCategory(forAccount: account.id)
        let categories = accountCategoryList(account, scopedGrouped: scopedGrouped)
        let accountString = account.id.uuidString
        // Last row of the section, where "drop after this account" draws.
        let sectionEndKey: String = {
            guard !isCollapsed, let last = categories.last else { return "acct|\(accountString)" }
            let shown = settings.collapsedCategories.contains(last)
                ? [] : visibleFeeds(in: last, grouped: scopedGrouped, accountID: account.id)
            return folderEndKey(accountString, last, shownFeeds: shown)
        }()
        let selection = SidebarSelection.account(account.id)
        let accountSelected = feedStore.selectedSidebarItem == selection
        Section {
            AccountSectionHeader(
                account: account,
                unreadCount: feedStore.accountUnreadCount(for: account.id),
                status: account.isLocal ? nil : accountsStore.status(for: account.id),
                isSelected: accountSelected,
                isCollapsed: isCollapsed,
                onToggleCollapse: { settings.toggleAccountCollapsed(account.id) },
                onSelect: { feedStore.selectedSidebarItem = selection }
            )
            .id(selection)
            .listRowBackground(selectionBackground(accountSelected))

            if !isCollapsed {
                ForEach(Array(categories.enumerated()), id: \.element) { index, category in
                    accountCategorySection(
                        category,
                        grouped: scopedGrouped,
                        account: account,
                        nextFolder: index + 1 < categories.count ? categories[index + 1] : nil
                    )
                }
            }
        }
    }

    /// One account section's folders in display order. Custom sort uses the
    /// section's own arrangement (the global order is the not-yet-customized
    /// fallback).
    private func accountCategoryList(_ account: Account, scopedGrouped: [String: [Feed]]) -> [String] {
        if settings.sidebarSortMode == .custom {
            return CategorySorting.applyCustom(
                order: settings.categoryOrder(forAccount: account.id.uuidString),
                to: visibleCategoryNames(grouped: scopedGrouped)
            )
        }
        return sortedCategories(grouped: scopedGrouped)
    }

    /// `categorySection` scoped to one account section. Emits rows (no
    /// nested Section) and scopes both the row id and the selection by
    /// account — the same category name can legitimately exist in several
    /// accounts ("Other" almost always does), and an unscoped selection
    /// highlighted every same-named header at once and made keyboard
    /// navigation loop back to the first duplicate.
    @ViewBuilder
    private func accountCategorySection(
        _ category: String, grouped: [String: [Feed]], account: Account, nextFolder: String?
    ) -> some View {
        let selection = SidebarSelection.category(category, accountID: account.id)
        let categorySelected = feedStore.selectedSidebarItem == selection
        let accountString = account.id.uuidString
        let shownFeeds = settings.collapsedCategories.contains(category)
            ? [] : visibleFeeds(in: category, grouped: grouped, accountID: account.id)
        CategoryHeader(
            category: category,
            unreadCount: categoryUnreadCount(category, grouped: grouped),
            isSelected: categorySelected,
            isCollapsed: settings.collapsedCategories.contains(category),
            onToggleCollapse: { settings.toggleCategoryCollapsed(category) }
        )
        .equatable()
        // Children nest inside the account "folder": a small indent makes the
        // containment read the way the folder glyph promises.
        .padding(.leading, 12)
        .tag(Optional(selection))
        .id(selection)
        .onTapGesture {
            feedStore.selectedSidebarItem = selection
        }
        .listRowBackground(selectionBackground(categorySelected))
        .contextMenu {
            Button {
                feedStore.markAllAsRead(for: selection)
            } label: {
                Label("Mark All as Read", systemImage: "checkmark.circle")
            }
        }

        ForEach(shownFeeds, id: \.id) { feed in
            // The composite "category" string only feeds the row's List
            // id, which must be unique per (account, category, feed).
            feedRow(
                feed, in: "\(accountString)\u{1}\(category)",
                accountID: accountString,
                folder: category
            )
            .padding(.leading, 12)
        }
        .onMove(perform: feedMoveHandler(shownFeeds, accountID: accountString, category: category))
    }

    @ViewBuilder
    private func feedRow(
        _ feed: Feed, in category: String, accountID: String, folder: String? = nil
    ) -> some View {
        let isSelected = feedStore.selectedSidebarItem == .feed(feed.id)
        FeedRow(
            feed: feed,
            unreadCount: feedStore.feedBadgeCount(for: feed.id, mode: .unread),
            isSelected: isSelected
        )
        .equatable()
        .tag(Optional(SidebarSelection.feed(feed.id)))
        // Unique per section so a feed in several categories renders under each
        // (a plain feed.id would collide across category sections).
        .id("\(category)\u{1}\(feed.id.uuidString)")
        .contentShape(Rectangle())
        .onTapGesture {
            feedStore.selectedSidebarItem = .feed(feed.id)
        }
        .listRowBackground(selectionBackground(isSelected, opacity: 0.2))
        .contextMenu {
            Button {
                feedStore.markAllAsRead(for: .feed(feed.id))
            } label: {
                Label("Mark All as Read", systemImage: "checkmark.circle")
            }

            Button {
                feedToEdit = feed
            } label: {
                Label("Edit Feed", systemImage: "pencil")
            }

            moveToFolderMenu(feed, from: folder ?? category, accountID: accountID)

            Divider()

            Button {
                feedStore.toggleFeedEnabled(feed)
            } label: {
                Label(feed.isEnabled ? "Disable Feed" : "Enable Feed",
                      systemImage: feed.isEnabled ? "pause.circle" : "play.circle")
            }

            Divider()

            Button(role: .destructive) {
                feedStore.deleteFeed(id: feed.id)
            } label: {
                Label("Delete Feed", systemImage: "trash")
            }
        }
    }

}

// MARK: - Sidebar Icon Rail (narrow snap mode)

/// Icon-only sidebar shown when the user drags the divider below the full sidebar's
/// minimum width: smart lists on top, then every visible feed's icon, then radio.
/// Tooltips carry the names; a small accent dot marks feeds with unread articles.
private struct SidebarIconRail: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    @StateObject private var radioStore = RadioStore.shared
    @StateObject private var radioPlayer = RadioPlayer.shared
    let feeds: [Feed]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    railButton(selection: .list(FeedStore.allFeedsID), help: "All Feeds") {
                        ListIconView(name: "All Feeds", iconSystemName: "tray.full", iconURL: nil)
                    }
                    railButton(selection: .list(FeedStore.unreadID), help: "Unread") {
                        ListIconView(name: "Unread", iconSystemName: "circle.inset.filled", iconURL: nil)
                    }
                    railButton(selection: .list(FeedStore.favoritesID), help: "Bookmarks") {
                        ListIconView(name: "Bookmarks", iconSystemName: "bookmark.fill", iconURL: nil)
                    }

                    if !feedStore.topics.isEmpty {
                        railDivider

                        ForEach(feedStore.topics) { topic in
                            railButton(selection: .topic(topic.id), help: topic.name) {
                                TopicIconView(topic: topic)
                            }
                        }
                    }

                    railDivider

                    ForEach(feeds) { feed in
                        railButton(selection: .feed(feed.id), help: feed.name) {
                            feedIcon(feed)
                        }
                    }

                    if settings.radioEnabled {
                        railDivider

                        railButton(selection: .radioBrowse, help: "My Stations") {
                            railSymbol("radio.fill", isSelected: feedStore.selectedSidebarItem == .radioBrowse)
                        }
                        if !radioStore.favorites.isEmpty {
                            railButton(selection: .radioFavorites, help: "Favorite Stations") {
                                railSymbol("star.fill", isSelected: feedStore.selectedSidebarItem == .radioFavorites)
                            }
                        }
                        if !radioStore.userStations.isEmpty {
                            railButton(selection: .radioUserStations, help: "My Stations") {
                                railSymbol("antenna.radiowaves.left.and.right.circle", isSelected: feedStore.selectedSidebarItem == .radioUserStations)
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)

            // Compact stand-in for the pinned mini player: just play/pause,
            // with the station name in the tooltip.
            if let station = radioPlayer.currentStation {
                Divider()
                Button {
                    radioPlayer.togglePlayPause()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 32, height: 32)
                        if radioPlayer.isBuffering {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: radioPlayer.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .buttonStyle(.borderless)
                .help(radioPlayer.isPlaying ? "Pause \(station.name)" : "Play \(station.name)")
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var railDivider: some View {
        Divider()
            .padding(.horizontal, 18)
            .padding(.vertical, 5)
    }

    private func railButton<Icon: View>(
        selection: SidebarSelection,
        help: String,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        let isSelected = feedStore.selectedSidebarItem == selection
        return Button {
            feedStore.selectedSidebarItem = selection
        } label: {
            icon()
                .frame(width: 38, height: 38)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(isSelected ? Color.accentColor.opacity(0.25) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.borderless)
        .help(help)
    }

    private func feedIcon(_ feed: Feed) -> some View {
        ZStack(alignment: .topTrailing) {
            FeedIconView(iconURL: feed.iconURL, siteURL: feed.siteURL ?? feed.feedURL, fallbackText: feed.name)
            if feedStore.feedBadgeCount(for: feed.id, mode: .unread) > 0 {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .offset(x: 3, y: -3)
            }
        }
        .opacity(feed.isEnabled ? 1 : 0.5)
    }

    private func railSymbol(_ systemName: String, isSelected: Bool) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 15))
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
    }
}

// MARK: - Sidebar Control Bar (Sort + Expand/Collapse + Unread filter)

/// Hover label for the control-bar icons. Neither `.help` nor an AppKit
/// `toolTip` shows here: the controls are AppKit-backed buttons above the
/// hosting view's tooltip tracking, and a click-through overlay view never
/// receives the hover. SwiftUI's `onHover` does, so the bar draws its own tip.
private struct SidebarBarToolTip: ViewModifier {
    let text: String
    @State private var isHovering = false
    @State private var anchor = ToolTipAnchor()

    func body(content: Content) -> some View {
        content
            .background(ToolTipAnchorView(anchor: anchor))
            .onHover { inside in
                isHovering = inside
                if inside {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        if isHovering, let view = anchor.view { SidebarToolTipWindow.shared.show(text, below: view) }
                    }
                } else {
                    SidebarToolTipWindow.shared.hide()
                }
            }
            .onChange(of: text) { _, newText in
                if isHovering, let view = anchor.view { SidebarToolTipWindow.shared.show(newText, below: view) }
            }
            .onDisappear { SidebarToolTipWindow.shared.hide() }
    }
}

/// The hovered control's backing view, for placing the tip in screen space.
private final class ToolTipAnchor {
    weak var view: NSView?
}

private struct ToolTipAnchorView: NSViewRepresentable {
    let anchor: ToolTipAnchor
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { anchor.view = nsView }
}

/// One borderless child window shared by the bar's tips. Drawn in the
/// sidebar itself, a tip got clipped by the column's edge; a window floats
/// over the neighbouring column like a system tooltip.
@MainActor
private final class SidebarToolTipWindow {
    static let shared = SidebarToolTipWindow()
    private var panel: NSPanel?

    func show(_ text: String, below view: NSView) {
        guard let host = view.window else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let hosting = NSHostingView(rootView: SidebarToolTipBubble(text: text))
        panel.contentView = hosting
        let size = hosting.fittingSize
        let anchor = host.convertToScreen(view.convert(view.bounds, to: nil))
        var origin = NSPoint(x: anchor.minX + 2, y: anchor.minY - 6 - size.height)
        if let screen = host.screen?.visibleFrame {
            origin.x = min(max(origin.x, screen.minX + 4), screen.maxX - size.width - 4)
            origin.y = max(origin.y, screen.minY + 4)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent !== host {
            panel.parent?.removeChildWindow(panel)
            host.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        return panel
    }
}

private struct SidebarToolTipBubble: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.separator))
            .fixedSize()
            .padding(4)
            .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
    }
}

private extension View {
    func sidebarBarToolTip(_ text: String) -> some View {
        modifier(SidebarBarToolTip(text: text))
    }
}

private extension Image {
    /// Fixed optical box for the control-bar symbols so the three glyphs read
    /// at one size regardless of their intrinsic bounds. Menu labels ignore
    /// `.font`, so all three are sized as resizable images.
    func barGlyph(_ settings: SettingsStore) -> some View {
        resizable().scaledToFit()
            .frame(width: settings.scaled(15), height: settings.scaled(15))
    }
}

/// One right-aligned row of plain icon buttons at the top of the sidebar.
private struct SidebarControlBar: View {
    @EnvironmentObject private var settings: SettingsStore
    let allCategoryNames: [String]
    let collapsibleAccountIDs: [String]
    let hasTopics: Bool

    private var anyCollapsed: Bool {
        !settings.collapsedCategories.intersection(Set(allCategoryNames)).isEmpty
            || !settings.collapsedAccountIDs.intersection(Set(collapsibleAccountIDs)).isEmpty
            || settings.topicsSectionCollapsed
    }

    var body: some View {
        let unreadOnly = settings.sidebarFilterUnreadOnly
        HStack(spacing: settings.scaled(4)) {
            // A button-style Menu with a SwiftUI label: the glyph keeps the same
            // size/tint as its siblings and the whole fixed box is the hit area.
            Menu {
                Picker("Sort Feeds", selection: $settings.sidebarSortMode) {
                    ForEach(SidebarSortMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .barGlyph(settings)
                    .foregroundStyle(Color.secondary)
                    .frame(width: settings.scaled(26), height: settings.scaled(24))
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: settings.scaled(26), height: settings.scaled(24))
            .sidebarBarToolTip("Sort: \(settings.sidebarSortMode.label)")
            .accessibilityLabel("Sort Feeds")

            Button {
                if anyCollapsed {
                    settings.expandAllSections()
                } else {
                    settings.collapseAllSections(categories: allCategoryNames,
                        accountIDs: collapsibleAccountIDs, hasTopics: hasTopics)
                }
            } label: {
                Image(systemName: anyCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                    .barGlyph(settings)
                    .foregroundStyle(Color.secondary)
                    .frame(width: settings.scaled(26), height: settings.scaled(24))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .sidebarBarToolTip(anyCollapsed ? "Expand All Folders" : "Collapse All Folders")
            .accessibilityLabel(anyCollapsed ? "Expand All Sections" : "Collapse All Sections")

            Button {
                settings.sidebarFilterUnreadOnly.toggle()
            } label: {
                Image(systemName: unreadOnly
                      ? "line.3.horizontal.decrease.circle.fill"
                      : "line.3.horizontal.decrease.circle")
                    .barGlyph(settings)
                    .foregroundStyle(unreadOnly ? Color.accentColor : Color.secondary)
                    .frame(width: settings.scaled(26), height: settings.scaled(24))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .sidebarBarToolTip(unreadOnly ? "Showing Unread Only: Click to Show All" : "Show Feeds with Unread Only")
            .accessibilityLabel(unreadOnly ? "Show All Feeds" : "Show Unread Feeds Only")

            Spacer(minLength: 0)
        }
    }
}

/// Sidebar section header for one account. Clicking anywhere toggles the
/// section's collapse; keyboard navigation can land on (and highlight) the
/// row, selecting the account's aggregated articles. Shows the account's
/// unread sum and, on a sync error, a small warning glyph (PRD §6.7).
/// Sidebar identity for an account group header. Per-service glyph and tint
/// live on `AccountProvider`, whose host resolution is the single UI-side
/// GReader-flavor sniff; only the kinds with no provider row (local,
/// Inoreader) are decided here.
private extension Account {
    var sidebarGlyph: String {
        if let provider = AccountProvider.matching(self) { return provider.sidebarGlyph }
        return kind == .inoreader ? "i.circle.fill" : "desktopcomputer"
    }

    var sidebarTint: Color {
        if let provider = AccountProvider.matching(self) { return provider.sidebarTint }
        return kind == .inoreader ? .blue : .secondary
    }
}

/// SF Symbols has no "open folder" variant (probed at runtime: folder.open
/// and friends don't exist even on macOS 26), so the expanded state draws
/// one: the folder's back panel behind a front flap hinged toward the
/// viewer. Geometry is normalized, so it scales with the sidebar font.
private struct OpenFolderIcon: View {
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                // Back panel + tab, dimmed so the lifted flap reads in front.
                Path { p in
                    p.addRoundedRect(
                        in: CGRect(x: 0, y: 0.08 * h, width: 0.42 * w, height: 0.30 * h),
                        cornerSize: CGSize(width: 1.2, height: 1.2)
                    )
                    p.addRoundedRect(
                        in: CGRect(x: 0, y: 0.20 * h, width: 0.86 * w, height: 0.70 * h),
                        cornerSize: CGSize(width: 1.5, height: 1.5)
                    )
                }
                .fill(tint.opacity(0.45))

                // Front flap, hinged at the bottom-left and leaning right —
                // the classic "open" silhouette.
                Path { p in
                    p.move(to: CGPoint(x: 0.04 * w, y: 0.90 * h))
                    p.addLine(to: CGPoint(x: 0.22 * w, y: 0.42 * h))
                    p.addLine(to: CGPoint(x: 1.00 * w, y: 0.42 * h))
                    p.addLine(to: CGPoint(x: 0.86 * w, y: 0.90 * h))
                    p.closeSubpath()
                }
                .fill(tint)
            }
        }
    }
}

private struct AccountSectionHeader: View {
    @EnvironmentObject private var settings: SettingsStore
    let account: Account
    let unreadCount: Int
    /// nil for the local account, which has no sync lifecycle.
    let status: AccountsStore.SyncStatus?
    let isSelected: Bool
    let isCollapsed: Bool
    let onToggleCollapse: () -> Void
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            // The folder IS the disclosure affordance — no chevron. Accounts
            // read as containers; the one remaining chevron level belongs to
            // the categories inside, so the two levels stop looking alike.
            // Closed folders are the system glyph; open ones visibly open.
            Button(action: onToggleCollapse) {
                Group {
                    if isCollapsed {
                        Image(systemName: "folder.fill")
                            .font(.system(size: settings.scaled(13), weight: .medium))
                            .foregroundStyle(account.sidebarTint.opacity(0.9))
                    } else {
                        OpenFolderIcon(tint: account.sidebarTint.opacity(0.9))
                            .frame(width: settings.scaled(16), height: settings.scaled(13))
                    }
                }
                .frame(width: settings.scaled(18))
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(isCollapsed ? "Show \(account.sidebarDisplayName) feeds" : "Hide \(account.sidebarDisplayName) feeds")
            // The folder and the account-select tap-gesture share the row;
            // this higher-priority gesture keeps folder clicks from also
            // selecting the account (same pattern as CategoryHeader's chevron).
            .onTapGesture {
                onToggleCollapse()
            }

            SidebarBadgedContent(
                count: unreadCount,
                isSelected: isSelected,
                selectedBackground: Color.accentColor.opacity(0.3)
            ) {
                // Service name only — the credential lives in the hover help and
                // in Manage Sources.
                Text(account.sidebarDisplayName)
                    .font(settings.listFont(size: settings.feedTitleSize + 1, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(account.label)

                statusView
            }
        }
        // Whitespace, not rules, separates account groups from the rows above.
        .padding(.top, 14)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .help("Show all \(account.sidebarDisplayName) articles")
    }

    @ViewBuilder
    private var statusView: some View {
        if let status {
            switch status {
            case .syncing:
                ProgressView()
                    .controlSize(.mini)
            case .paused(let until):
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: settings.scaled(9)))
                    .foregroundStyle(.orange)
                    .help(SyncEngineError.pausedDescription(until: until))
            case .error(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: settings.scaled(9)))
                    .foregroundStyle(.yellow)
                    .help(message)
            case .unavailable(let message):
                Image(systemName: "questionmark.circle")
                    .font(.system(size: settings.scaled(9)))
                    .foregroundStyle(.tertiary)
                    .help(message)
            case .idle, .synced:
                EmptyView()
            }
        }
    }
}

struct CategoryHeader: View, Equatable {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    let category: String
    let unreadCount: Int
    let isSelected: Bool
    let isCollapsed: Bool
    let onToggleCollapse: () -> Void

    /// Like `FeedRow`, this row is on the hot path and must skip body execution when
    /// its displayed values haven't changed. The closure is excluded from equality —
    /// it captures the category name (which is in the equality check) and the
    /// settings store reference, both stable across renders.
    nonisolated static func == (lhs: CategoryHeader, rhs: CategoryHeader) -> Bool {
        lhs.category == rhs.category
            && lhs.unreadCount == rhs.unreadCount
            && lhs.isSelected == rhs.isSelected
            && lhs.isCollapsed == rhs.isCollapsed
    }

    var body: some View {
        let count = unreadCount
        let chevronColor: Color = isSelected
            ? SidebarRowColors.title(for: colorScheme)
            : .secondary
        HStack(spacing: 8) {
            Button(action: onToggleCollapse) {
                Image(systemName: "chevron.right")
                    .font(.system(size: settings.scaled(10), weight: .semibold))
                    .foregroundStyle(chevronColor)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .frame(width: settings.scaled(14), height: settings.scaled(14))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(isCollapsed ? "Expand \(category)" : "Collapse \(category)")
            // The chevron and the category-select tap-gesture share the row; this
            // higher-priority gesture keeps chevron clicks from also selecting the
            // category.
            .onTapGesture {
                onToggleCollapse()
            }

            SidebarBadgedContent(
                count: count,
                isSelected: isSelected,
                selectedBackground: Color.accentColor.opacity(0.3)
            ) {
                Text(category)
                    .font(settings.listFont(size: settings.feedTitleSize, weight: .semibold))
                    .foregroundStyle(SidebarRowColors.title(for: colorScheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct FeedRow: View, Equatable {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    let feed: Feed
    let unreadCount: Int
    let isSelected: Bool

    /// Hot path during refresh — sidebar may have hundreds of these. Equatable lets
    /// SwiftUI skip body execution for rows whose displayed values didn't change in
    /// the current update tick. `feedStore` is intentionally NOT observed here so
    /// per-flush invalidations don't propagate through every row.
    nonisolated static func == (lhs: FeedRow, rhs: FeedRow) -> Bool {
        lhs.feed.id == rhs.feed.id
            && lhs.feed.name == rhs.feed.name
            && lhs.feed.iconURL == rhs.feed.iconURL
            && lhs.feed.isEnabled == rhs.feed.isEnabled
            && lhs.unreadCount == rhs.unreadCount
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        let titleColor = SidebarRowColors.title(for: colorScheme)
        HStack(spacing: 8) {
            FeedIconView(iconURL: feed.iconURL, siteURL: feed.siteURL ?? feed.feedURL, fallbackText: feed.name)
            SidebarBadgedContent(count: unreadCount) {
                Text(feed.name)
                    .font(settings.listFont(size: settings.feedTitleSize, weight: .medium))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .opacity(feed.isEnabled ? 1 : 0.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(feed.name)
    }
}

struct FeedIconView: View {
    let iconURL: URL?
    let siteURL: URL?
    let fallbackText: String

    var body: some View {
        if let iconURL {
            AdaptiveIconImage(url: iconURL) {
                FaviconView(url: siteURL, fallbackText: fallbackText)
            }
        } else {
            FaviconView(url: siteURL, fallbackText: fallbackText)
        }
    }
}

/// Which topic editor the sheet shows: a blank one or an existing topic.
enum TopicSheetMode: Identifiable {
    case create
    case edit(Topic)

    var id: String {
        switch self {
        case .create: return "create"
        case .edit(let topic): return topic.id.uuidString
        }
    }

    var topic: Topic? {
        switch self {
        case .create: return nil
        case .edit(let topic): return topic
        }
    }
}

/// Icon for a topic: a custom SF Symbol when one is set, otherwise a lettered
/// monogram avatar ("Los Angeles Lakers" → "LA") so topics stay
/// distinguishable in the icon-only rail where no name is shown.
struct TopicIconView: View {
    let topic: Topic

    var body: some View {
        if let symbol = topic.iconSystemName, !symbol.isEmpty {
            ListIconView(name: topic.name, iconSystemName: symbol, iconURL: nil)
        } else {
            IconAvatar(text: topic.monogram)
        }
    }
}

/// Sidebar row for a saved topic — mirrors ListEntryRow's layout.
struct TopicRow: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    let topic: Topic

    var body: some View {
        let count = feedStore.badgeCount(for: .topic(topic.id), mode: settings.badgeCountMode)
        HStack(spacing: 8) {
            TopicIconView(topic: topic)
            SidebarBadgedContent(count: count) {
                Text(topic.name)
                    .font(settings.listFont(size: settings.feedTitleSize, weight: .semibold))
                    .foregroundStyle(SidebarRowColors.title(for: colorScheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if topic.notificationsEnabled {
                    Image(systemName: "bell.fill")
                        .font(.system(size: settings.scaled(8)))
                        .foregroundStyle(.secondary)
                        .help("Notifications on")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(topic.keywords.joined(separator: ", "))
    }
}

struct ListEntryRow: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    let listID: UUID
    let title: String
    let iconSystemName: String?
    let iconURL: URL?
    var showBookmarkCount: Bool = false

    var body: some View {
        let titleColor = SidebarRowColors.title(for: colorScheme)
        // For bookmarks, always show total count; for other lists, use badge mode.
        // The bookmark count is maintained incrementally in the store — deriving
        // it here via favoritesArticles() flatMapped the whole corpus per render.
        let count = showBookmarkCount
            ? feedStore.starredCount
            : feedStore.listBadgeCount(for: listID, mode: settings.badgeCountMode)
        HStack(spacing: 8) {
            if let iconSystemName, iconURL == nil {
                // Smart lists: a plain accent symbol, Mail-style, in the same
                // 28pt slot feed favicons use so every row lines up.
                Image(systemName: iconSystemName)
                    .font(.system(size: settings.scaled(15)))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: settings.scaled(28), height: settings.scaled(28))
            } else {
                ListIconView(name: title, iconSystemName: iconSystemName, iconURL: iconURL)
            }
            SidebarBadgedContent(count: count, semanticLabel: semanticBadgeLabel) {
                Text(title)
                    .font(settings.listFont(size: settings.feedTitleSize, weight: .semibold))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(title)
    }

    /// Tooltip label for the badge on the three smart-list rows. nil for user-created lists,
    /// which keep the existing mode-aware tooltip.
    private var semanticBadgeLabel: String? {
        if listID == FeedStore.allFeedsID {
            return "Total stories across all feeds"
        }
        if listID == FeedStore.unreadID {
            return "Unread articles"
        }
        if showBookmarkCount {
            return "Bookmarked articles"
        }
        return nil
    }
}

private enum SidebarRowMetrics {
    /// Space between a row's name and its count. The badge is only as wide as its
    /// numerals, so this is the layout gap before the name truncates. A truncated
    /// name can show a little more, since the ellipsis replaces whole characters;
    /// `allowsTightening` keeps that slack small.
    static let badgeGap: CGFloat = 4
}

/// A row's leading content followed by its count badge. The content takes every point
/// the count doesn't, so a long name truncates `badgeGap` short of the numerals, and the
/// counts of all rows share the trailing edge (a right-aligned column). With no count
/// showing, the content runs to the row's edge.
///
/// Replaces `Spacer(minLength: 4)` + a 30pt min-width badge box: the box padded short
/// counts on the left and the row's 8pt spacing applied on both sides of the spacer,
/// so a name like "Music News" truncated 30-40pt before a "10".
private struct SidebarBadgedContent<Content: View>: View {
    @EnvironmentObject private var settings: SettingsStore
    let count: Int
    var isSelected: Bool = false
    var selectedBackground: Color? = nil
    var semanticLabel: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: settings.scaled(SidebarRowMetrics.badgeGap)) {
            HStack(spacing: 8) { content }
                // Squeeze letter spacing slightly before truncating, so the cut
                // lands as close to the count as the glyphs allow.
                .allowsTightening(true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if count > 0 {
                SidebarCountBadge(
                    count: count,
                    isSelected: isSelected,
                    selectedBackground: selectedBackground,
                    semanticLabel: semanticLabel
                )
            }
        }
    }
}

private struct SidebarCountBadge: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    let count: Int
    var isSelected: Bool = false
    var selectedBackground: Color? = nil
    /// When set, this label is shown in the hover tooltip in place of the mode-derived
    /// default. Used by smart-list rows (All Feeds = total, Unread, Bookmarks) whose
    /// badge semantics don't match the user-controlled `BadgeCountMode`.
    var semanticLabel: String? = nil

    var body: some View {
        // Plain secondary numerals, no capsule: the counts are reference
        // information and shouldn't compete with the names beside them. The
        // "new since" modes keep a subtle accent so they stay distinct from
        // plain unread counts.
        let textColor: Color
        if isSelected, selectedBackground != nil {
            textColor = SidebarRowColors.title(for: colorScheme)
        } else if semanticLabel == nil, settings.badgeCountMode != .unread {
            textColor = Color.accentColor
        } else {
            textColor = SidebarRowColors.badgeText(for: colorScheme)
        }

        let tooltipText: String = {
            if let semanticLabel {
                return count == 0 ? semanticLabel : "\(semanticLabel): \(count.formatted(.number))"
            }
            if count == 0 {
                switch settings.badgeCountMode {
                case .unread: return "All read"
                case .newSinceSession: return "No new articles this session"
                case .newSinceRefresh: return "No new articles since refresh"
                }
            }
            return "\(count) \(settings.badgeCountMode.shortLabel)"
        }()

        return Text(count, format: .number)
            .font(.system(size: settings.scaled(11)))
            .foregroundStyle(count > 0 ? textColor : .clear)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .help(tooltipText)
    }
}

private enum SidebarRowColors {
    static func title(for scheme: ColorScheme) -> Color {
        switch scheme {
        case .dark:
            return Color(.labelColor).opacity(0.95)
        default:
            return Color(.labelColor)
        }
    }

    static func badgeText(for scheme: ColorScheme) -> Color {
        Color(.secondaryLabelColor)
    }
}

// MARK: - Edit Feed Sheet

// MARK: - Media Section Helper Views

struct MediaSectionRow: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let count: Int
    let icon: String
    let isSelected: Bool

    var body: some View {
        let titleColor = SidebarRowColors.title(for: colorScheme)
        // Same one-line layout as the smart-list rows above it; selection is
        // shown by the row background alone, like every other sidebar row.
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: settings.scaled(15)))
                .foregroundStyle(Color.accentColor)
                .frame(width: settings.scaled(28), height: settings.scaled(28))
            SidebarBadgedContent(count: count) {
                Text(title)
                    .font(settings.listFont(size: settings.feedTitleSize, weight: .semibold))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Sidebar Mini Player (Pinned to Bottom)

struct SidebarMiniPlayer: View {
    @StateObject private var radioPlayer = RadioPlayer.shared
    @EnvironmentObject private var feedStore: FeedStore
    let station: RadioStation
    let isPlaying: Bool

    var body: some View {
        HStack(spacing: 12) {
            // Play/Pause button
            Button {
                radioPlayer.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 36, height: 36)

                    if radioPlayer.isBuffering {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .buttonStyle(.borderless)

            // Station info (tappable to navigate)
            Button {
                feedStore.selectedSidebarItem = .radioStation(station.id)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(station.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if isPlaying {
                            Image(systemName: "waveform")
                                .font(.system(size: 9))
                                .foregroundStyle(Color.accentColor)
                                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: true)
                        }
                        Text(isPlaying ? "Playing" : "Paused")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.borderless)

            Spacer()

            // Stop button
            Button {
                radioPlayer.stop()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Stop")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

struct MediaCategoryHeader: View {
    @EnvironmentObject private var settings: SettingsStore
    let title: String
    let icon: String
    let count: Int
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: settings.scaled(12)))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .frame(width: settings.scaled(20))
            SidebarBadgedContent(
                count: count,
                isSelected: isSelected,
                selectedBackground: Color.accentColor.opacity(0.3)
            ) {
                Text(title)
                    .font(settings.listFont(size: settings.feedTitleSize - 1, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MediaCategoryRow: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let icon: String
    let count: Int
    let isSelected: Bool

    var body: some View {
        let titleColor = SidebarRowColors.title(for: colorScheme)
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: settings.scaled(14)))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .frame(width: settings.scaled(28), height: settings.scaled(28))
            SidebarBadgedContent(count: count) {
                Text(title)
                    .font(settings.listFont(size: settings.feedTitleSize, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Edit Feed Sheet

private struct HardScrollEdgeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            content
        }
    }
}

struct EditFeedSheet: View {
    @EnvironmentObject private var feedStore: FeedStore
    let feed: Feed
    @Binding var isPresented: Bool

    @State private var name: String
    @State private var categoriesText: String
    @State private var isEnabled: Bool
    @State private var showDeleteConfirmation = false
    /// Per-feed options draft. nil until the user touches a toggle — the
    /// bindings read the live store value until then, and Cancel discards
    /// edits because nothing is written until Save.
    @State private var draftOptions: FeedStore.FeedOptions?

    init(feed: Feed, isPresented: Binding<Bool>) {
        self.feed = feed
        self._isPresented = isPresented
        self._name = State(initialValue: feed.name)
        self._categoriesText = State(initialValue: feed.categories.joined(separator: ", "))
        self._isEnabled = State(initialValue: feed.isEnabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Edit Feed")
                    .font(.headline)
                Spacer()
                Button("Cancel") {
                    isPresented = false
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)

                Button("Save") {
                    save()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()

            Divider()

            // Form
            Form {
                Section("General") {
                    TextField("Name", text: $name)
                        .textFieldStyle(.roundedBorder)

                    Toggle("Enabled", isOn: $isEnabled)
                }

                Section("Categories") {
                    TextField("e.g. Tech, Primo", text: $categoriesText)
                        .textFieldStyle(.roundedBorder)
                    Text("Separate multiple categories with commas. A feed can be in several.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Stories") {
                    Toggle("Open Stories in Web View", isOn: optionBinding(\.openInWebView))
                    Toggle("Notify About New Stories", isOn: optionBinding(\.notifyNewStories))
                    Toggle("Download for Offline", isOn: optionBinding(\.offlineEnabled))
                }

                Section("Feed Info") {
                    LabeledContent("Type") {
                        Text(feed.sourceKind.rawValue.capitalized)
                            .foregroundStyle(.secondary)
                    }

                    LabeledContent("URL") {
                        Text(feed.feedURL.absoluteString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }

                    // Channel metadata comes from the feed itself, so it's
                    // shown read-only: the next fetch would overwrite edits.
                    if let description = feed.feedDescription, !description.isEmpty {
                        LabeledContent("Description") {
                            Text(description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .multilineTextAlignment(.trailing)
                        }
                    }

                    if let language = feed.language, !language.isEmpty {
                        LabeledContent("Language") {
                            Text(language)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let lastUpdated = feed.lastUpdated {
                        LabeledContent("Last Updated") {
                            Text(lastUpdated, style: .relative)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if feed.sourceKind == .scraped {
                    ScrapedSelectorSection(feed: feed)
                }

                Section {
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        HStack {
                            Image(systemName: "trash")
                            Text("Delete Feed")
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        // Scraped feeds carry the extraction section, whose editor needs the
        // extra height; the form scrolls either way.
        .frame(width: 400, height: feed.sourceKind == .scraped ? 620 : 520)
        // Ask for system permission the moment notifications are switched on,
        // so the decision happens in context (same pattern as the topic editor).
        .onChange(of: draftOptions?.notifyNewStories) { _, newValue in
            guard newValue == true else { return }
            Task { await TopicNotificationManager.shared.ensureAuthorization() }
        }
        .confirmationDialog("Delete Feed?", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                feedStore.deleteFeed(id: feed.id)
                isPresented = false
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete \"\(feed.name)\"? This cannot be undone.")
        }
    }

    /// Reads the draft when one exists, the live store value otherwise, so the
    /// section shows current options with zero setup and Cancel stays free.
    private func optionBinding(_ keyPath: WritableKeyPath<FeedStore.FeedOptions, Bool>) -> Binding<Bool> {
        Binding(
            get: { (draftOptions ?? feedStore.feedOptions(for: feed))[keyPath: keyPath] },
            set: { newValue in
                var options = draftOptions ?? feedStore.feedOptions(for: feed)
                options[keyPath: keyPath] = newValue
                draftOptions = options
            }
        )
    }

    private func save() {
        // Rebase on the live feed, not the snapshot this sheet opened with:
        // fields that change while the sheet is up (a refresh's validators
        // and metadata, selectors applied from the extraction section) must
        // survive the whole-feed write below.
        var updated = feedStore.feeds.first(where: { $0.id == feed.id }) ?? feed
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.isEnabled = isEnabled
        updated.categories = Feed.normalizeCategories(categoriesText.split(separator: ",").map(String.init))
        feedStore.updateFeed(updated)
        if let draftOptions {
            feedStore.setFeedOptions(draftOptions, for: feed)
        }
        isPresented = false
    }
}
