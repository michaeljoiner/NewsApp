import XCTest
import CloudKit
@testable import NewsApp

/// Sidebar arrangement through the iCloud preference record: what drag and
/// drop writes is what uploads, a fetched record restores it, and applying a
/// fetched record never re-triggers an upload. No CloudKit access.
@MainActor
final class CloudSidebarSyncTests: XCTestCase {
    private let keys = [
        "sidebarSortMode", "customCategoryOrderJSON", "customSidebarItemOrderJSON",
        "customCategoryOrderByAccountJSON", "customFeedOrderJSON", "customAccountOrderJSON",
    ]
    private var saved: [String: Any] = [:]
    private var dirs: [URL] = []

    override func setUp() {
        super.setUp()
        saved = [:]
        for key in keys {
            if let v = UserDefaults.standard.object(forKey: key) { saved[key] = v }
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        for key in keys {
            if let v = saved[key] { UserDefaults.standard.set(v, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        super.tearDown()
    }

    private func makeStore() -> FeedStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSidebarSync-\(UUID().uuidString)", isDirectory: true)
        dirs.append(dir)
        let persistence = PersistenceStore(baseURL: dir)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: dir.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    private func feed(_ name: String, _ categories: [String]) -> Feed {
        Feed(name: name, feedURL: URL(string: "https://example.com/\(UUID().uuidString).xml")!, categories: categories)
    }

    private func uploadedPrefs(_ manager: CloudSyncManager) async throws -> CKRecord {
        let record = await manager.materialize(recordID: manager.sidebarPrefsRecordID, index: .init())
        return try XCTUnwrap(record)
    }

    func testEveryDragWrittenOrderRidesTheSidebarPrefsRecordAndRestores() async throws {
        let store = makeStore()
        let settings = SettingsStore()
        let manager = CloudSyncManager()
        manager.feedStore = store
        manager.settings = settings
        store.feeds = [feed("a1", ["Alpha"]), feed("a2", ["Alpha"]), feed("b1", ["Beta"])]
        settings.sidebarSortMode = .custom
        let local = Account.localAccountID.uuidString

        SidebarReorder.apply(.moveFolder(name: "Beta", accountID: local, before: "Alpha"),
                             feedStore: store, settings: settings, accountsStore: store.accountsStore)
        let a2 = store.feeds[1].id.uuidString
        let a1 = store.feeds[0].id.uuidString
        SidebarReorder.apply(.moveFeed(id: a2, accountID: local, from: "Alpha", to: "Alpha", before: a1, positioned: true),
                             feedStore: store, settings: settings, accountsStore: store.accountsStore)
        settings.customAccountOrder = ["x", "y"]
        settings.setCategoryOrder(["Z", "Y"], forAccount: "acct")

        let record = try await uploadedPrefs(manager)
        XCTAssertEqual(record["sidebarSortMode"] as? String, "custom")
        for key in ["categoryOrder", "sidebarItemOrder", "categoryOrderByAccount", "feedOrder", "accountOrder"] {
            XCTAssertNotNil(record[key] as? String, key)
        }

        // A second device: empty defaults, then the fetched record applies.
        let expected = (settings.customCategoryOrder, settings.customSidebarItemOrder,
                        settings.customCategoryOrderByAccount, settings.customFeedOrderByCategory,
                        settings.customAccountOrder)
        settings.customCategoryOrderJSON = "[]"
        settings.customSidebarItemOrderJSON = "[]"
        settings.customCategoryOrderByAccountJSON = "{}"
        settings.customFeedOrderJSON = "{}"
        settings.customAccountOrderJSON = "[]"
        settings.applyRemoteSidebarSortMode(.alphabetical)
        XCTAssertTrue(settings.customSidebarItemOrder.isEmpty)
        manager.applyPreferenceRecord(record)
        XCTAssertEqual(settings.sidebarSortMode, .custom)
        XCTAssertEqual(settings.customCategoryOrder, expected.0)
        XCTAssertEqual(settings.customSidebarItemOrder, expected.1)
        XCTAssertEqual(settings.customCategoryOrderByAccount, expected.2)
        XCTAssertEqual(settings.customFeedOrderByCategory, expected.3)
        XCTAssertEqual(settings.customAccountOrder, expected.4)
    }

    func testApplyingRemoteRecordPostsNoArrangementNotification() async throws {
        let store = makeStore()
        let settings = SettingsStore()
        let manager = CloudSyncManager()
        manager.feedStore = store
        manager.settings = settings
        settings.customAccountOrder = ["x"]
        settings.applyRemoteSidebarSortMode(.custom)
        let record = try await uploadedPrefs(manager)
        settings.customAccountOrderJSON = "[]"
        settings.applyRemoteSidebarSortMode(.alphabetical)

        var posts = 0
        let token = NotificationCenter.default.addObserver(forName: .sidebarArrangementChanged, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        manager.applyPreferenceRecord(record)
        XCTAssertEqual(settings.sidebarSortMode, .custom)
        XCTAssertEqual(posts, 0, "A fetched sort mode must not echo back as an upload")
    }

    func testSwitchingSortModeNeverRewritesStoredOrders() {
        let settings = SettingsStore()
        settings.customAccountOrder = ["x", "y"]
        settings.setFeedOrder(["f1", "f2"], accountID: "a", category: "C")
        let before = (settings.customAccountOrderJSON, settings.customFeedOrderJSON)
        for mode in [SidebarSortMode.custom, .alphabetical, .byUnreadCount] { settings.sidebarSortMode = mode }
        XCTAssertEqual(before.0, settings.customAccountOrderJSON)
        XCTAssertEqual(before.1, settings.customFeedOrderJSON)
    }

    func testDropsPostArrangementChangeOnlyWhenOrdersChange() {
        let store = makeStore()
        let settings = SettingsStore()
        store.feeds = [feed("a1", ["Alpha"]), feed("b1", ["Beta"])]
        settings.sidebarSortMode = .custom
        let local = Account.localAccountID.uuidString
        var posts = 0
        let token = NotificationCenter.default.addObserver(forName: .sidebarArrangementChanged, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        SidebarReorder.apply(.moveFolder(name: "Beta", accountID: local, before: "Alpha"),
                             feedStore: store, settings: settings, accountsStore: store.accountsStore)
        XCTAssertGreaterThan(posts, 0)
        // Two writes (flat order + legacy category order) both land in one
        // prefs record id, which the engine's pending set collapses.
        let afterMove = posts
        SidebarReorder.apply(.moveFolder(name: "Beta", accountID: local, before: "Alpha"),
                             feedStore: store, settings: settings, accountsStore: store.accountsStore)
        XCTAssertEqual(posts, afterMove, "Repeating an identical drop must not stage again")
    }

    func testCategoryMoveChangesTheLocalFeedRecordPayload() async throws {
        let store = makeStore()
        let settings = SettingsStore()
        let manager = CloudSyncManager()
        manager.feedStore = store
        manager.settings = settings
        let f = feed("a1", ["Alpha"])
        store.feeds = [f]
        let local = Account.localAccountID.uuidString
        SidebarReorder.apply(.moveFeed(id: f.id.uuidString, accountID: local, from: "Alpha", to: "Beta", before: nil, positioned: false),
                             feedStore: store, settings: settings, accountsStore: store.accountsStore)
        let index = CloudSyncManager.RecordIndex(feeds: [manager.recordName(feedURL: f.feedURL): store.feeds[0]])
        let id = CKRecord.ID(recordName: manager.recordName(feedURL: f.feedURL), zoneID: manager.zoneID)
        let materialized = await manager.materialize(recordID: id, index: index)
        let record = try XCTUnwrap(materialized)
        XCTAssertEqual(record["categories"] as? [String], ["Beta"])
        XCTAssertEqual(CloudSyncManager.cloudSyncableFeeds(store.feeds).count, 1)
    }

    func testServiceAccountFeedsNeverStageForCloud() {
        var service = feed("svc", ["Alpha"])
        service.accountID = UUID()
        XCTAssertTrue(CloudSyncManager.cloudSyncableFeeds([service]).isEmpty)
    }

    // MARK: - Feed order across devices (device-local Feed.id)

    private func twoDevices(urls: [String]) -> (a: (FeedStore, SettingsStore, CloudSyncManager), b: (FeedStore, SettingsStore, CloudSyncManager)) {
        func device() -> (FeedStore, SettingsStore, CloudSyncManager) {
            let store = makeStore()
            let settings = SettingsStore()
            let manager = CloudSyncManager()
            manager.feedStore = store
            manager.settings = settings
            store.feeds = urls.map { Feed(name: $0, feedURL: URL(string: $0)!, categories: ["Alpha"]) }
            return (store, settings, manager)
        }
        return (device(), device())
    }

    func testFeedOrderTranslatesBetweenDevicesWithDifferentFeedIDs() async throws {
        let urls = ["https://one.test/a.xml", "https://one.test/b.xml", "https://one.test/c.xml"]
        let (a, b) = twoDevices(urls: urls)
        let local = Account.localAccountID.uuidString
        // Device A orders c, a, b.
        a.1.setFeedOrder([a.0.feeds[2], a.0.feeds[0], a.0.feeds[1]].map { $0.id.uuidString }, accountID: local, category: "Alpha")
        let record = try await uploadedPrefs(a.2)
        let wire = try XCTUnwrap(record["feedOrder"] as? String)
        let decoded = try JSONDecoder().decode([String: [String]].self, from: Data(wire.utf8))
        XCTAssertEqual(decoded.values.first, urls.indices.map { [2, 0, 1][$0] }.map { urls[$0] })
        XCTAssertFalse(wire.contains(a.0.feeds[0].id.uuidString))

        var posts = 0
        let token = NotificationCenter.default.addObserver(forName: .sidebarArrangementChanged, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        b.2.applyPreferenceRecord(record)
        XCTAssertEqual(b.1.feedOrder(accountID: local, category: "Alpha"),
                       [b.0.feeds[2], b.0.feeds[0], b.0.feeds[1]].map { $0.id.uuidString })
        XCTAssertNotEqual(b.0.feeds[0].id, a.0.feeds[0].id)
        XCTAssertEqual(posts, 0)
    }

    func testFeedOrderEntriesForFeedsThatArriveLaterResolveAfterFeedApply() async throws {
        let urls = ["https://two.test/a.xml", "https://two.test/b.xml"]
        let (a, b) = twoDevices(urls: urls)
        let local = Account.localAccountID.uuidString
        a.1.setFeedOrder([a.0.feeds[1].id.uuidString, a.0.feeds[0].id.uuidString], accountID: local, category: "Alpha")
        let record = try await uploadedPrefs(a.2)

        // Device B has only the first feed when the prefs record lands.
        let late = b.0.feeds[1]
        b.0.feeds = [b.0.feeds[0]]
        b.2.applyPreferenceRecord(record)
        let partial = b.1.feedOrder(accountID: local, category: "Alpha")
        XCTAssertEqual(partial.count, 2)
        XCTAssertTrue(partial.contains("https://two.test/b.xml"), "Unresolved URL is preserved, not dropped")
        XCTAssertTrue(partial.contains(b.0.feeds[0].id.uuidString))

        var posts = 0
        let token = NotificationCenter.default.addObserver(forName: .sidebarArrangementChanged, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        b.0.feeds.append(late)
        b.2.resolvePendingFeedOrderURLs(in: b.1)
        XCTAssertEqual(b.1.feedOrder(accountID: local, category: "Alpha"), [late.id.uuidString, b.0.feeds[0].id.uuidString])
        XCTAssertEqual(posts, 0)
    }

    func testLegacyUUIDFeedOrderRecordStillApplies() {
        let urls = ["https://three.test/a.xml", "https://three.test/b.xml"]
        let b = twoDevices(urls: urls).b
        let local = Account.localAccountID.uuidString
        let key = SettingsStore.feedOrderKey(accountID: local, category: "Alpha")
        let ids = [b.0.feeds[1].id.uuidString, b.0.feeds[0].id.uuidString]
        let legacy = CKRecord(recordType: "Preference", recordID: b.2.sidebarPrefsRecordID)
        let data = try! JSONEncoder().encode([key: ids])
        legacy["feedOrder"] = String(data: data, encoding: .utf8)! as CKRecordValue
        b.2.applyPreferenceRecord(legacy)
        XCTAssertEqual(b.1.feedOrder(accountID: local, category: "Alpha"), ids)
    }

    func testServiceAccountFeedOrderIsNeitherUploadedNorOverwritten() async throws {
        let (a, b) = twoDevices(urls: ["https://four.test/a.xml"])
        let svc = UUID().uuidString
        a.1.setFeedOrder(["x", "y"], accountID: svc, category: "Alpha")
        let record = try await uploadedPrefs(a.2)
        XCTAssertFalse((record["feedOrder"] as? String ?? "").contains(svc))

        b.1.setFeedOrder(["p", "q"], accountID: svc, category: "Alpha")
        b.2.applyPreferenceRecord(record)
        XCTAssertEqual(b.1.feedOrder(accountID: svc, category: "Alpha"), ["p", "q"])
    }
}
