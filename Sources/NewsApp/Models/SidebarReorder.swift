import Foundation

// MARK: - Sidebar drag-and-drop reordering

/// What the user is dragging in the macOS sidebar.
enum SidebarDragItem: Equatable {
    case folder(name: String, accountID: String)
    case feed(id: String, folder: String, accountID: String)
    case topic(id: String)
    case account(id: String)
}

/// The sidebar row currently under the pointer, described by value so the drop
/// rules below stay free of any view code. `next*` fields name the following
/// *visible* sibling (nil = last), which is where a "drop in the lower half"
/// insertion lands.
struct SidebarDropRow: Equatable {
    enum Kind: Equatable {
        case topicsHeader
        case topic
        case account
        case folder
        case feed
    }

    var kind: Kind
    /// Unique render key; indicators address rows by it.
    var key: String
    var accountID: String = ""
    /// Enclosing folder for folder and feed rows.
    var folder: String?
    /// Feed UUID, topic UUID or account UUID, depending on `kind`.
    var itemID: String?
    /// Next visible sibling in the row's own group: the next feed (feed rows),
    /// the first topic (Topics header), the next topic (topic rows) or the
    /// next account (account rows).
    var nextSibling: String?
    /// Next visible folder after the row's enclosing folder (folder and feed rows).
    var nextFolder: String?
    /// Key of the enclosing folder's header row.
    var blockHeaderKey: String = ""
    /// Key of the last row belonging to the block (the folder's last visible
    /// feed, or the header when it is collapsed or empty). For account rows,
    /// the last row of the account section.
    var blockEndKey: String = ""
    /// For feed rows: whether the row sits in the first half of its folder block.
    var inFirstHalfOfBlock: Bool = false
}

enum SidebarDropEdge: Equatable {
    case top
    case bottom
}

/// Visual feedback for the pending drop: an insertion line on a row edge, or a
/// highlight around a folder that would receive the feed.
enum SidebarDropIndicator: Equatable {
    case line(rowKey: String, edge: SidebarDropEdge)
    case highlight(rowKey: String)
}

/// A validated change a drop would make.
enum SidebarDropPlan: Equatable {
    case moveFolder(name: String, accountID: String, before: String?)
    /// `positioned` writes the feed's slot in the destination folder's custom
    /// order (Custom sort only); without it the move only changes membership.
    case moveFeed(id: String, accountID: String, from: String, to: String, before: String?, positioned: Bool)
    case moveTopic(id: String, before: String?)
    case moveAccount(id: String, before: String?)
}

struct SidebarDropResolution: Equatable {
    var plan: SidebarDropPlan
    var indicator: SidebarDropIndicator
}

enum SidebarReorder {
    // MARK: Rules

    /// Decides what dropping `item` on `row` would do, or nil when the drop is
    /// not allowed. Reordering (anything that picks a position) needs Custom
    /// sort; moving a feed into another folder by dropping on that folder is
    /// allowed in every mode, because it changes membership, not order.
    static func resolve(
        item: SidebarDragItem,
        row: SidebarDropRow,
        isUpperHalf: Bool,
        sortMode: SidebarSortMode
    ) -> SidebarDropResolution? {
        let custom = sortMode == .custom
        switch item {
        case let .feed(id, from, accountID):
            guard row.accountID == accountID, let targetFolder = row.folder else { return nil }
            switch row.kind {
            case .folder:
                guard targetFolder != from else { return nil }
                return SidebarDropResolution(
                    plan: .moveFeed(id: id, accountID: accountID, from: from, to: targetFolder,
                                    before: nil, positioned: custom),
                    indicator: .highlight(rowKey: row.key)
                )
            case .feed:
                if targetFolder == from {
                    // Same folder: pure reorder.
                    guard custom, row.itemID != id else { return nil }
                    return feedInsertion(id: id, accountID: accountID, from: from, row: row, isUpperHalf: isUpperHalf)
                }
                if custom {
                    return feedInsertion(id: id, accountID: accountID, from: from, row: row, isUpperHalf: isUpperHalf)
                }
                // Other sort modes have no positions, so a drop anywhere in
                // another folder files the feed under that folder.
                return SidebarDropResolution(
                    plan: .moveFeed(id: id, accountID: accountID, from: from, to: targetFolder,
                                    before: nil, positioned: false),
                    indicator: .highlight(rowKey: row.blockHeaderKey)
                )
            default:
                return nil
            }

        case let .folder(name, accountID):
            guard custom, row.accountID == accountID, let targetFolder = row.folder,
                  targetFolder != name,
                  row.kind == .folder || row.kind == .feed else { return nil }
            let before: Bool
            switch row.kind {
            case .folder: before = isUpperHalf
            default: before = row.inFirstHalfOfBlock
            }
            if before {
                return SidebarDropResolution(
                    plan: .moveFolder(name: name, accountID: accountID, before: targetFolder),
                    indicator: .line(rowKey: row.blockHeaderKey, edge: .top)
                )
            }
            // The lower half of the folder just above the dragged one lands
            // where it already is; without this guard `reorder` can't find
            // the anchor (it is the moving folder) and sends it to the end.
            if row.nextFolder == name { return nil }
            return SidebarDropResolution(
                plan: .moveFolder(name: name, accountID: accountID, before: row.nextFolder),
                indicator: .line(rowKey: row.blockEndKey, edge: .bottom)
            )

        case let .topic(id):
            guard custom else { return nil }
            switch row.kind {
            case .topic:
                guard row.itemID != id, let target = row.itemID else { return nil }
                if isUpperHalf {
                    return SidebarDropResolution(plan: .moveTopic(id: id, before: target),
                                                 indicator: .line(rowKey: row.key, edge: .top))
                }
                if row.nextSibling == id { return nil }
                return SidebarDropResolution(plan: .moveTopic(id: id, before: row.nextSibling),
                                             indicator: .line(rowKey: row.key, edge: .bottom))
            case .topicsHeader:
                guard row.nextSibling != id else { return nil }
                return SidebarDropResolution(plan: .moveTopic(id: id, before: row.nextSibling),
                                             indicator: .line(rowKey: row.key, edge: .bottom))
            default:
                return nil
            }

        case let .account(id):
            guard custom, row.kind == .account, let target = row.itemID, target != id else { return nil }
            if isUpperHalf {
                return SidebarDropResolution(plan: .moveAccount(id: id, before: target),
                                             indicator: .line(rowKey: row.key, edge: .top))
            }
            if row.nextSibling == id { return nil }
            return SidebarDropResolution(plan: .moveAccount(id: id, before: row.nextSibling),
                                         indicator: .line(rowKey: row.blockEndKey, edge: .bottom))
        }
    }

    private static func feedInsertion(
        id: String, accountID: String, from: String, row: SidebarDropRow, isUpperHalf: Bool
    ) -> SidebarDropResolution? {
        guard let folder = row.folder, let target = row.itemID else { return nil }
        let before = isUpperHalf ? target : row.nextSibling
        // Dropping a feed right before or after itself changes nothing.
        if before == id { return nil }
        return SidebarDropResolution(
            plan: .moveFeed(id: id, accountID: accountID, from: from, to: folder, before: before, positioned: true),
            indicator: .line(rowKey: row.key, edge: isUpperHalf ? .top : .bottom)
        )
    }

    // MARK: Pure order helpers

    /// `list` with `moving` taken out and re-inserted before `anchor` (or at the
    /// end when `anchor` is nil or not present).
    static func reorder<T: Hashable>(_ list: [T], moving: T, before anchor: T?) -> [T] {
        // "Before itself" is not a position: leave the list alone rather than
        // failing the anchor lookup and sending the item to the end.
        if let anchor, anchor == moving, list.contains(moving) { return list }
        var result = list.filter { $0 != moving }
        if let anchor, let index = result.firstIndex(of: anchor) {
            result.insert(moving, at: index)
        } else {
            result.append(moving)
        }
        return result
    }

    /// The saved order extended with anything not yet ranked, in the same
    /// fallback sequence the sidebar renders unranked items in. Saved entries
    /// that no longer exist are kept (a folder that is briefly empty keeps its
    /// slot), so only the explicit move changes the stored order.
    static func workingOrder<T: Hashable>(stored: [T], available: [T], fallback: (T, T) -> Bool) -> [T] {
        let known = Set(stored)
        return stored + available.filter { !known.contains($0) }.sorted(by: fallback)
    }

    /// New category list for a feed dragged out of `from` into `to`. "Other" is
    /// the implicit bucket for an empty list, so moving into it clears the
    /// feed's folders and moving out of it just adds the destination.
    static func categories(afterMoving current: [String], from: String, to: String) -> [String] {
        if to == "Other" { return [] }
        var result: [String] = []
        var placed = false
        for category in current {
            if category == from {
                if !placed { result.append(to); placed = true }
            } else {
                if category == to { placed = true }
                result.append(category)
            }
        }
        if !placed { result.append(to) }
        return Feed.normalizeCategories(result)
    }

    // MARK: Applying a plan

    /// Persists a resolved plan. Category membership goes through
    /// `FeedStore.setCategories` (so service accounts push the folder change
    /// and iCloud syncs the feed record); orders go through `SettingsStore`
    /// setters, which stage the sidebar prefs record. Orders are only touched
    /// by moves that pick a position, i.e. only ever in Custom sort mode.
    @MainActor
    static func apply(
        _ plan: SidebarDropPlan,
        feedStore: FeedStore,
        settings: SettingsStore,
        accountsStore: AccountsStore
    ) {
        let hasServiceAccounts = accountsStore.hasServiceAccounts
        switch plan {
        case let .moveTopic(id, before):
            guard let uuid = UUID(uuidString: id) else { return }
            var ids = feedStore.topics.map { $0.id.uuidString }
            ids = reorder(ids, moving: id, before: before)
            if let index = ids.firstIndex(of: id) { feedStore.moveTopic(id: uuid, toIndex: index) }

        case let .moveAccount(id, before):
            let displayed = CategorySorting.applyCustomIDOrder(
                order: settings.customAccountOrder,
                to: accountsStore.allAccounts
            ) { $0.id.uuidString }.map { $0.id.uuidString }
            let moved = reorder(displayed, moving: id, before: before)
            // Dropping next to where it already sits is not a change; skip
            // the write so it doesn't stage an iCloud update.
            if moved != displayed { settings.customAccountOrder = moved }

        case let .moveFolder(name, accountID, before):
            let available = Array(folderGrouping(feedStore, accountID: accountID, hasServiceAccounts: hasServiceAccounts).keys)
            if hasServiceAccounts {
                let working = workingOrder(
                    stored: settings.categoryOrder(forAccount: accountID),
                    available: available, fallback: <
                )
                let moved = reorder(working, moving: name, before: before)
                if moved != working { settings.setCategoryOrder(moved, forAccount: accountID) }
            } else {
                // Same rule the sidebar renders with: the flat item order wins,
                // unranked folders follow the legacy category order.
                let defaults = CategorySorting
                    .applyCustom(order: settings.customCategoryOrder, to: available)
                    .map { SidebarCustomOrderItem.category($0) }
                let stored = settings.customSidebarItemOrder
                let known = Set(stored)
                let working = stored + defaults.filter { !known.contains($0) }
                let moved = reorder(working, moving: .category(name), before: before.map { .category($0) })
                guard moved != working else { return }
                settings.customSidebarItemOrder = moved
                settings.customCategoryOrder = moved.compactMap { $0.kind == .category ? $0.value : nil }
            }

        case let .moveFeed(id, accountID, from, to, before, positioned):
            guard let uuid = UUID(uuidString: id),
                  let feed = feedStore.feeds.first(where: { $0.id == uuid }) else { return }
            if positioned {
                let grouping = folderGrouping(feedStore, accountID: accountID, hasServiceAccounts: hasServiceAccounts)
                // Includes the moving feed when it already belongs to `to`, so an
                // unchanged order is recognised as such.
                let inFolder = grouping[to] ?? []
                let working = workingOrder(
                    stored: settings.feedOrder(accountID: accountID, category: to),
                    available: inFolder.map { $0.id.uuidString },
                    fallback: { a, b in
                        let nameA = inFolder.first { $0.id.uuidString == a }?.name ?? ""
                        let nameB = inFolder.first { $0.id.uuidString == b }?.name ?? ""
                        return nameA < nameB
                    }
                )
                // Moving between folders always records the slot; inside one
                // folder, an unchanged order isn't written.
                let moved = reorder(working, moving: id, before: before)
                if from != to || moved != working {
                    settings.setFeedOrder(moved, accountID: accountID, category: to)
                }
            }
            if from != to {
                let updated = categories(afterMoving: feed.categories, from: from, to: to)
                if updated != feed.categories {
                    feedStore.setCategories(updated, forFeed: uuid)
                    // The feed left `from`; drop its slot from that folder's
                    // stored order so the list doesn't keep a stale id.
                    if !updated.contains(from) {
                        let sourceOrder = settings.feedOrder(accountID: accountID, category: from)
                        if sourceOrder.contains(id) {
                            settings.setFeedOrder(sourceOrder.filter { $0 != id }, accountID: accountID, category: from)
                        }
                    }
                }
            }
        }
    }

    /// The folder grouping that backs the sections `accountID` is shown in:
    /// the account's own with service accounts, the global one otherwise.
    @MainActor
    private static func folderGrouping(
        _ feedStore: FeedStore, accountID: String, hasServiceAccounts: Bool
    ) -> [String: [Feed]] {
        if hasServiceAccounts, let uuid = UUID(uuidString: accountID) {
            return feedStore.feedsByCategory(forAccount: uuid)
        }
        return feedStore.feedsByCategory()
    }
}
