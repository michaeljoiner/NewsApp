import XCTest
@testable import NewsApp

/// Inline sidebar drag-and-drop: the drop rules (what a drop on a row does in
/// each sort mode), the order arithmetic, and the stores they write to.
@MainActor
final class SidebarReorderTests: XCTestCase {
    private var tempDirectories: [URL] = []
    private let defaultsKeys = [
        "sidebarSortMode", "customCategoryOrderJSON", "customSidebarItemOrderJSON",
        "customCategoryOrderByAccountJSON", "customFeedOrderJSON", "customAccountOrderJSON",
    ]
    private var savedDefaults: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedDefaults = [:]
        for key in defaultsKeys {
            if let value = defaults.object(forKey: key) { savedDefaults[key] = value }
            defaults.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        for key in defaultsKeys {
            if let value = savedDefaults[key] { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        for directory in tempDirectories { try? FileManager.default.removeItem(at: directory) }
        tempDirectories = []
        super.tearDown()
    }

    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SidebarReorderTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    private func feed(_ name: String, _ categories: [String]) -> Feed {
        Feed(name: name, feedURL: URL(string: "https://example.com/\(UUID().uuidString).xml")!, categories: categories)
    }

    private let local = Account.localAccountID.uuidString

    // MARK: Pure order helpers

    func testReorderInsertsBeforeAnchorOrAtEnd() {
        XCTAssertEqual(SidebarReorder.reorder(["a", "b", "c"], moving: "c", before: "a"), ["c", "a", "b"])
        XCTAssertEqual(SidebarReorder.reorder(["a", "b", "c"], moving: "a", before: nil), ["b", "c", "a"])
        XCTAssertEqual(SidebarReorder.reorder(["a", "b", "c"], moving: "a", before: "c"), ["b", "a", "c"])
        XCTAssertEqual(SidebarReorder.reorder(["a", "b"], moving: "x", before: "b"), ["a", "x", "b"])
    }

    func testWorkingOrderKeepsStaleEntriesAndAppendsNewOnesAlphabetically() {
        let working = SidebarReorder.workingOrder(
            stored: ["Gone", "B", "A"], available: ["A", "B", "Zed", "New"], fallback: <
        )
        XCTAssertEqual(working, ["Gone", "B", "A", "New", "Zed"])
    }

    func testCategoriesAfterMoving() {
        XCTAssertEqual(SidebarReorder.categories(afterMoving: ["News", "Tech"], from: "News", to: "Sports"), ["Sports", "Tech"])
        XCTAssertEqual(SidebarReorder.categories(afterMoving: [], from: "Other", to: "Tech"), ["Tech"])
        XCTAssertEqual(SidebarReorder.categories(afterMoving: ["News", "Tech"], from: "News", to: "Tech"), ["Tech"])
        XCTAssertEqual(SidebarReorder.categories(afterMoving: ["News"], from: "News", to: "Other"), [])
    }

    // MARK: Drop rules

    private func feedRow(_ id: String, folder: String, next: String? = nil, account: String? = nil) -> SidebarDropRow {
        SidebarDropRow(kind: .feed, key: "feed|\(id)", accountID: account ?? local, folder: folder, itemID: id,
                       nextSibling: next, nextFolder: "Z", blockHeaderKey: "hdr|\(folder)", blockEndKey: "end|\(folder)",
                       inFirstHalfOfBlock: true)
    }

    private func folderRow(_ name: String, account: String? = nil) -> SidebarDropRow {
        SidebarDropRow(kind: .folder, key: "hdr|\(name)", accountID: account ?? local, folder: name, nextFolder: "Z",
                       blockHeaderKey: "hdr|\(name)", blockEndKey: "end|\(name)")
    }

    func testFeedReorderWithinFolderOnlyInCustomMode() {
        let item = SidebarDragItem.feed(id: "f1", folder: "A", accountID: local)
        let row = feedRow("f2", folder: "A", next: "f3")
        let upper = SidebarReorder.resolve(item: item, row: row, isUpperHalf: true, sortMode: .custom)
        XCTAssertEqual(upper?.plan, .moveFeed(id: "f1", accountID: local, from: "A", to: "A", before: "f2", positioned: true))
        XCTAssertEqual(upper?.indicator, .line(rowKey: "feed|f2", edge: .top))
        let lower = SidebarReorder.resolve(item: item, row: row, isUpperHalf: false, sortMode: .custom)
        XCTAssertEqual(lower?.plan, .moveFeed(id: "f1", accountID: local, from: "A", to: "A", before: "f3", positioned: true))
        XCTAssertEqual(lower?.indicator, .line(rowKey: "feed|f2", edge: .bottom))

        for mode in [SidebarSortMode.alphabetical, .byUnreadCount] {
            XCTAssertNil(SidebarReorder.resolve(item: item, row: row, isUpperHalf: true, sortMode: mode), "\(mode)")
            XCTAssertNil(SidebarReorder.resolve(item: item, row: row, isUpperHalf: false, sortMode: mode), "\(mode)")
        }
    }

    func testDroppingFeedBesideItselfIsNoOp() {
        let item = SidebarDragItem.feed(id: "f1", folder: "A", accountID: local)
        XCTAssertNil(SidebarReorder.resolve(item: item, row: feedRow("f1", folder: "A"), isUpperHalf: true, sortMode: .custom))
        // Lower half of the row just above the dragged feed lands where it already is.
        XCTAssertNil(SidebarReorder.resolve(item: item, row: feedRow("f0", folder: "A", next: "f1"), isUpperHalf: false, sortMode: .custom))
    }

    func testFeedDroppedOnOtherFolderMovesInAnySortMode() {
        let item = SidebarDragItem.feed(id: "f1", folder: "A", accountID: local)
        for mode in SidebarSortMode.allCases {
            let r = SidebarReorder.resolve(item: item, row: folderRow("B"), isUpperHalf: true, sortMode: mode)
            XCTAssertEqual(r?.plan, .moveFeed(id: "f1", accountID: local, from: "A", to: "B", before: nil,
                                             positioned: mode == .custom), "\(mode)")
            XCTAssertEqual(r?.indicator, .highlight(rowKey: "hdr|B"))
            // Its own folder is not a target.
            XCTAssertNil(SidebarReorder.resolve(item: item, row: folderRow("A"), isUpperHalf: true, sortMode: mode))
        }
    }

    func testFeedOverFeedInOtherFolderPositionsInCustomAndFilesInOthers() {
        let item = SidebarDragItem.feed(id: "f1", folder: "A", accountID: local)
        let row = feedRow("g1", folder: "B", next: "g2")
        let custom = SidebarReorder.resolve(item: item, row: row, isUpperHalf: false, sortMode: .custom)
        XCTAssertEqual(custom?.plan, .moveFeed(id: "f1", accountID: local, from: "A", to: "B", before: "g2", positioned: true))
        let alpha = SidebarReorder.resolve(item: item, row: row, isUpperHalf: false, sortMode: .alphabetical)
        XCTAssertEqual(alpha?.plan, .moveFeed(id: "f1", accountID: local, from: "A", to: "B", before: nil, positioned: false))
        XCTAssertEqual(alpha?.indicator, .highlight(rowKey: "hdr|B"))
    }

    func testFeedCannotCrossAccounts() {
        let item = SidebarDragItem.feed(id: "f1", folder: "A", accountID: local)
        let other = UUID().uuidString
        XCTAssertNil(SidebarReorder.resolve(item: item, row: folderRow("B", account: other), isUpperHalf: true, sortMode: .custom))
        XCTAssertNil(SidebarReorder.resolve(item: item, row: feedRow("g", folder: "B", account: other), isUpperHalf: true, sortMode: .custom))
    }

    func testFolderReorderCustomOnly() {
        let item = SidebarDragItem.folder(name: "A", accountID: local)
        let upper = SidebarReorder.resolve(item: item, row: folderRow("B"), isUpperHalf: true, sortMode: .custom)
        XCTAssertEqual(upper?.plan, .moveFolder(name: "A", accountID: local, before: "B"))
        XCTAssertEqual(upper?.indicator, .line(rowKey: "hdr|B", edge: .top))
        let lower = SidebarReorder.resolve(item: item, row: folderRow("B"), isUpperHalf: false, sortMode: .custom)
        XCTAssertEqual(lower?.plan, .moveFolder(name: "A", accountID: local, before: "Z"))
        XCTAssertEqual(lower?.indicator, .line(rowKey: "end|B", edge: .bottom))
        XCTAssertNil(SidebarReorder.resolve(item: item, row: folderRow("A"), isUpperHalf: true, sortMode: .custom))
        for mode in [SidebarSortMode.alphabetical, .byUnreadCount] {
            XCTAssertNil(SidebarReorder.resolve(item: item, row: folderRow("B"), isUpperHalf: true, sortMode: mode))
        }
    }

    func testTopicAndAccountReorderCustomOnly() {
        let topicRow = SidebarDropRow(kind: .topic, key: "topic|t2", itemID: "t2", nextSibling: "t3")
        let topic = SidebarDragItem.topic(id: "t1")
        XCTAssertEqual(SidebarReorder.resolve(item: topic, row: topicRow, isUpperHalf: false, sortMode: .custom)?.plan,
                       .moveTopic(id: "t1", before: "t3"))
        XCTAssertNil(SidebarReorder.resolve(item: topic, row: topicRow, isUpperHalf: false, sortMode: .alphabetical))

        let acctRow = SidebarDropRow(kind: .account, key: "acct|b", accountID: "b", itemID: "b", nextSibling: nil, blockEndKey: "end|b")
        let account = SidebarDragItem.account(id: "a")
        let r = SidebarReorder.resolve(item: account, row: acctRow, isUpperHalf: false, sortMode: .custom)
        XCTAssertEqual(r?.plan, .moveAccount(id: "a", before: nil))
        XCTAssertEqual(r?.indicator, .line(rowKey: "end|b", edge: .bottom))
        XCTAssertNil(SidebarReorder.resolve(item: account, row: acctRow, isUpperHalf: true, sortMode: .byUnreadCount))
    }

    // MARK: Stores

    func testFolderMoveWritesCustomOrderAndKeepsItAcrossSortModes() {
        let store = makeStore()
        let settings = SettingsStore()
        store.feeds = [feed("a1", ["Alpha"]), feed("b1", ["Beta"]), feed("c1", ["Gamma"])]
        settings.sidebarSortMode = .custom

        SidebarReorder.apply(.moveFolder(name: "Gamma", accountID: local, before: "Alpha"),
                             feedStore: store, settings: settings, accountsStore: store.accountsStore)
        XCTAssertEqual(settings.customCategoryOrder, ["Gamma", "Alpha", "Beta"])
        XCTAssertEqual(settings.customSidebarItemOrder.map(\.value), ["Gamma", "Alpha", "Beta"])

        let savedCategories = settings.customCategoryOrderJSON
        let savedItems = settings.customSidebarItemOrderJSON
        let savedFeeds = settings.customFeedOrderJSON

        // Cycle through the derived sort modes, adding a folder meanwhile.
        settings.sidebarSortMode = .alphabetical
        settings.sidebarSortMode = .byUnreadCount
        store.feeds.append(feed("d1", ["Delta"]))
        XCTAssertEqual(settings.customCategoryOrderJSON, savedCategories)
        XCTAssertEqual(settings.customSidebarItemOrderJSON, savedItems)
        XCTAssertEqual(settings.customFeedOrderJSON, savedFeeds)

        // Back in Custom, the saved order is intact and the new folder trails.
        settings.sidebarSortMode = .custom
        let rendered = CategorySorting.applyCustomSidebarOrder(
            order: settings.customSidebarItemOrder,
            to: CategorySorting.applyCustom(order: settings.customCategoryOrder, to: Array(store.feedsByCategory().keys))
                .map { SidebarCustomOrderItem.category($0) }
        ).map(\.value)
        XCTAssertEqual(rendered, ["Gamma", "Alpha", "Beta", "Delta"])
    }

    func testFeedMoveIntoFolderChangesCategoryInAnySortModeWithoutTouchingOrder() {
        let store = makeStore()
        let settings = SettingsStore()
        let moving = feed("m", ["Alpha"])
        store.feeds = [moving, feed("x", ["Beta"]), feed("y", ["Beta"])]
        settings.setFeedOrder(["saved"], accountID: local, category: "Beta")
        let before = settings.customFeedOrderJSON

        for mode in [SidebarSortMode.alphabetical, .byUnreadCount] {
            settings.sidebarSortMode = mode
            SidebarReorder.apply(
                .moveFeed(id: moving.id.uuidString, accountID: local, from: "Alpha", to: "Beta", before: nil, positioned: false),
                feedStore: store, settings: settings, accountsStore: store.accountsStore)
            XCTAssertEqual(store.feeds.first { $0.id == moving.id }?.categories, ["Beta"], "\(mode)")
            XCTAssertEqual(settings.customFeedOrderJSON, before, "membership move must not write an order (\(mode))")
            // Put it back for the next mode.
            store.setCategories(["Alpha"], forFeed: moving.id)
        }
    }

    func testFeedMoveInCustomModePlacesItAtPositionInDestination() {
        let store = makeStore()
        let settings = SettingsStore()
        let moving = feed("m", ["Alpha"])
        let x = feed("x", ["Beta"]), y = feed("y", ["Beta"])
        store.feeds = [moving, x, y]
        settings.sidebarSortMode = .custom
        settings.setFeedOrder([moving.id.uuidString, "stale-other"], accountID: local, category: "Alpha")

        SidebarReorder.apply(
            .moveFeed(id: moving.id.uuidString, accountID: local, from: "Alpha", to: "Beta",
                      before: y.id.uuidString, positioned: true),
            feedStore: store, settings: settings, accountsStore: store.accountsStore)

        XCTAssertEqual(store.feeds.first { $0.id == moving.id }?.categories, ["Beta"])
        XCTAssertEqual(settings.feedOrder(accountID: local, category: "Beta"),
                       [x.id.uuidString, moving.id.uuidString, y.id.uuidString])
        // The source folder's order no longer carries the moved feed; other
        // (stale) entries are tolerated and left alone.
        XCTAssertEqual(settings.feedOrder(accountID: local, category: "Alpha"), ["stale-other"])
    }

    func testReorderWithinFolderDoesNotChangeMembership() {
        let store = makeStore()
        let settings = SettingsStore()
        let x = feed("x", ["Beta", "Gamma"]), y = feed("y", ["Beta"])
        store.feeds = [x, y]
        SidebarReorder.apply(
            .moveFeed(id: y.id.uuidString, accountID: local, from: "Beta", to: "Beta",
                      before: x.id.uuidString, positioned: true),
            feedStore: store, settings: settings, accountsStore: store.accountsStore)
        XCTAssertEqual(settings.feedOrder(accountID: local, category: "Beta"), [y.id.uuidString, x.id.uuidString])
        XCTAssertEqual(store.feeds.first { $0.id == x.id }?.categories, ["Beta", "Gamma"])
    }

    // MARK: Regressions: dropping next to itself

    func testReorderBeforeItselfLeavesListAlone() {
        XCTAssertEqual(SidebarReorder.reorder(["a", "b", "c"], moving: "b", before: "b"), ["a", "b", "c"])
    }

    func testDroppingTopicFolderAccountJustAboveItselfIsNoOp() {
        // Lower half of the row directly above the dragged item: the anchor is the item itself.
        let topicRow = SidebarDropRow(kind: .topic, key: "topic|t1", itemID: "t1", nextSibling: "t2")
        XCTAssertNil(SidebarReorder.resolve(item: .topic(id: "t2"), row: topicRow, isUpperHalf: false, sortMode: .custom))

        let above = SidebarDropRow(kind: .folder, key: "hdr|A", accountID: local, folder: "A", nextFolder: "B",
                                   blockHeaderKey: "hdr|A", blockEndKey: "end|A")
        XCTAssertNil(SidebarReorder.resolve(item: .folder(name: "B", accountID: local), row: above,
                                            isUpperHalf: false, sortMode: .custom))

        let acct = SidebarDropRow(kind: .account, key: "acct|a", accountID: "a", itemID: "a", nextSibling: "b", blockEndKey: "end|a")
        XCTAssertNil(SidebarReorder.resolve(item: .account(id: "b"), row: acct, isUpperHalf: false, sortMode: .custom))
    }

    func testUnchangedOrderDoesNotWrite() {
        let store = makeStore()
        let settings = SettingsStore()
        let x = feed("x", ["Beta"]), y = feed("y", ["Beta"])
        store.feeds = [x, y]
        settings.sidebarSortMode = .custom
        let before = settings.customFeedOrderJSON
        // x already sits right before y (upper half of the row after it).
        SidebarReorder.apply(
            .moveFeed(id: x.id.uuidString, accountID: local, from: "Beta", to: "Beta", before: y.id.uuidString, positioned: true),
            feedStore: store, settings: settings, accountsStore: store.accountsStore)
        XCTAssertEqual(settings.customFeedOrderJSON, before)
    }

    // MARK: Keyboard order

    func testKeyboardOrderSkipsTopicsWhileTopicsHeaderCollapsed() {
        let store = makeStore()
        let settings = SettingsStore()
        let topic = Topic(name: "T", keywords: ["x"])
        store.addTopic(topic)
        let saved = settings.topicsSectionCollapsed
        defer { settings.topicsSectionCollapsed = saved }
        settings.topicsSectionCollapsed = false
        XCTAssertTrue(store.orderedSidebarItems(settings: settings, radioEnabled: false, hasRadioFavorites: false,
                                                hasUserStations: false).contains(.topic(topic.id)))
        settings.topicsSectionCollapsed = true
        XCTAssertFalse(store.orderedSidebarItems(settings: settings, radioEnabled: false, hasRadioFavorites: false,
                                                 hasUserStations: false).contains(.topic(topic.id)))
    }
}
