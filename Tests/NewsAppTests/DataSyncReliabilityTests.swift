import XCTest
@testable import NewsApp

/// Data-layer and sync reliability: cleared-state uploads, held remote-state
/// expiry, service-sync queue precedence and coalescing, checkpoint retry
/// backoff, alert-record retention, offline image eviction, and widget
/// snapshot change detection.
@MainActor
final class DataSyncReliabilityTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DataSync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeStore(root: URL) -> FeedStore {
        let persistence = PersistenceStore(baseURL: root)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: root.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    private func ephemeralDefaults() -> UserDefaults {
        let name = "DataSyncReliabilityTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return defaults
    }

    // MARK: - Cleared article states (mark unread after relaunch)

    func testClearedStateMaterializesWithoutCachedServerRecord() throws {
        let store = makeStore(root: try directory())
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        store.feeds = [feed]
        let manager = CloudSyncManager()
        manager.feedStore = store
        let name = manager.recordName(feedURL: feed.feedURL, articleRef: "guid-1")
        // Simulates a relaunch: nothing staged this session, no cached
        // server record, only the persisted cleared entry.
        manager.stagedStateRefs = [:]
        manager.clearedStates = [name: .init(feedURL: feed.feedURL, ref: "guid-1")]

        let index = try XCTUnwrap(manager.buildPendingRecordIndex(recordNames: [name]))
        let state = try XCTUnwrap(index.states[name])
        XCTAssertFalse(state.isRead)
        XCTAssertFalse(state.isStarred)
        XCTAssertEqual(state.ref, "guid-1")
    }

    func testPendingIndexFallsBackWhenStateIsUnknown() throws {
        let store = makeStore(root: try directory())
        store.feeds = [Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)]
        let manager = CloudSyncManager()
        manager.feedStore = store
        manager.clearedStates = [:]
        XCTAssertNil(manager.buildPendingRecordIndex(recordNames: ["state_unknown"]),
                     "An unresolvable pending state must force the full index build")
    }

    func testStagedStateResolvesCurrentLocalFlags() throws {
        let store = makeStore(root: try directory())
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        var article = Article(feedID: feed.id, externalID: "guid-2", title: "Story")
        article.isRead = true
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]
        let manager = CloudSyncManager()
        manager.feedStore = store
        manager.clearedStates = [:]
        let name = manager.recordName(feedURL: feed.feedURL, articleRef: "guid-2")
        manager.stagedStateRefs = [name: .init(feedURL: feed.feedURL, ref: "guid-2", articleID: article.id)]

        let index = try XCTUnwrap(manager.buildPendingRecordIndex(recordNames: [name]))
        XCTAssertEqual(index.states[name]?.isRead, true)
        XCTAssertEqual(index.feeds[manager.recordName(feedURL: feed.feedURL)]?.id, feed.id)
    }

    func testClearedStatesPruneOnlySavedNames() throws {
        let manager = CloudSyncManager()
        let url = URL(string: "https://example.com/rss.xml")!
        manager.clearedStates = ["state_a": .init(feedURL: url, ref: "a"), "state_b": .init(feedURL: url, ref: "b")]
        manager.pruneClearedStates(savedRecordNames: ["state_a"])
        XCTAssertEqual(Array(manager.clearedStates.keys), ["state_b"])
        manager.pruneClearedStates(savedRecordNames: ["state_b"])
        XCTAssertTrue(manager.clearedStates.isEmpty)
    }

    // MARK: - Held remote states

    func testLegacyPendingRemoteStateDecodesWithoutArrivalTime() throws {
        let json = #"{"isRead":true,"isStarred":false}"#
        let state = try JSONDecoder().decode(FeedStore.PendingRemoteState.self, from: Data(json.utf8))
        XCTAssertTrue(state.isRead)
        XCTAssertNil(state.receivedAt)
    }

    func testExpiredHeldRemoteStatesAreDroppedOnLaunch() async throws {
        let root = try directory()
        let persistence = PersistenceStore(baseURL: root)
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        XCTAssertTrue(persistence.saveFeeds([feed]))
        XCTAssertTrue(persistence.saveArticles([Article(feedID: feed.id, externalID: "present", title: "Here")]))
        let old = Date().addingTimeInterval(-(FeedStore.pendingRemoteStateMaxAge + 86_400))
        let orphanFeed = "https://gone.example.com/rss.xml"
        persistence.savePendingRemoteStates([
            "\(orphanFeed)\u{1}stale": .init(isRead: true, isStarred: false, snapshot: nil, receivedAt: old),
            "\(orphanFeed)\u{1}fresh": .init(isRead: true, isStarred: false, snapshot: nil, receivedAt: Date()),
            "\(orphanFeed)\u{1}legacy": .init(isRead: true, isStarred: false, snapshot: nil, receivedAt: nil)
        ])

        let store = makeStore(root: root)
        await store.loadArticlesIfNeeded()
        // The buffer write rides the serial persistence queue; a flush is
        // ordered after it.
        _ = await store.flushPendingPersistenceAsync()

        let stored = try XCTUnwrap(persistence.loadPendingRemoteStates())
        XCTAssertNil(stored["\(orphanFeed)\u{1}stale"], "Entries past the max age expire")
        XCTAssertNotNil(stored["\(orphanFeed)\u{1}fresh"])
        XCTAssertNotNil(stored["\(orphanFeed)\u{1}legacy"]?.receivedAt, "Pre-expiry entries are stamped, not dropped")
    }

    // MARK: - Service sync

    func testServiceMergeKeepsQueuedLocalState() async throws {
        let store = makeStore(root: try directory())
        let account = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
        let feed = Feed(name: "Service", feedURL: URL(string: "https://service.example.com/a.xml")!,
                        accountID: account.id, serviceFeedID: "feed/1")
        let local = Article(feedID: feed.id, externalID: "g1", serviceEntryID: "e1", title: "Queued", isRead: true)
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [local]]
        store.accountsStore.operationQueue.enqueueStateChange(.markRead, serviceEntryIDs: ["e1"], accountID: account.id)

        await store.mergeServiceEntries([
            ServiceEntry(serviceEntryID: "e1", serviceFeedID: "feed/1", externalID: "g1",
                         title: "Queued", isRead: false, isStarred: false)
        ], for: account)

        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, true,
                       "A queued, unpushed mark-read must survive the pull's stream state")
    }

    func testApplyServiceEntryStatesSkipsExcludedIDs() {
        let feedID = UUID()
        var articles = [
            Article(feedID: feedID, externalID: "g1", serviceEntryID: "e1", title: "A", isRead: true),
            Article(feedID: feedID, externalID: "g2", serviceEntryID: "e2", title: "B", isRead: true)
        ]
        FeedStore.applyServiceEntryStates([
            ServiceEntry(serviceEntryID: "e1", serviceFeedID: "f", externalID: "g1", title: "A", isRead: false),
            ServiceEntry(serviceEntryID: "e2", serviceFeedID: "f", externalID: "g2", title: "B", isRead: false)
        ], to: &articles, excluding: ["e1"])
        XCTAssertEqual(articles.map(\.isRead), [true, false])
    }

    func testConcurrentServiceSyncsForOneAccountCoalesce() async throws {
        let store = makeStore(root: try directory())
        let account = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
        let engine = MockSyncEngine()
        store.accountsStore.engineRegistry.register(engine, for: .feedbin)

        async let first: Void = store.syncServiceAccount(account)
        async let second: Void = store.syncServiceAccount(account)
        _ = await (first, second)

        XCTAssertEqual(engine.subscriptionFetchCount, 1, "The second call joins the in-flight pass")
        XCTAssertEqual(store.accountsStore.cursor(for: account.id)?.payload, "cursor-1")

        await store.syncServiceAccount(account)
        XCTAssertEqual(engine.subscriptionFetchCount, 2, "A call after completion starts a fresh pass")
    }

    // MARK: - Checkpoint retry backoff

    func testPersistenceRetryBackoffDoublesAndCaps() {
        XCTAssertEqual(FeedStore.persistenceRetryDelay(attempt: 0), 5)
        XCTAssertEqual(FeedStore.persistenceRetryDelay(attempt: 1), 10)
        XCTAssertEqual(FeedStore.persistenceRetryDelay(attempt: 3), 40)
        XCTAssertEqual(FeedStore.persistenceRetryDelay(attempt: 6), 300)
        XCTAssertEqual(FeedStore.persistenceRetryDelay(attempt: 1_000), 300)
    }

    // MARK: - Alert record retention

    func testOwnedAlertRecordsExpireByKind() {
        let defaults = ephemeralDefaults()
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        OwnedAlertRecordLedger.record(claims: ["alert_claim_v2_a", "alert_claim_v2_b"], event: "alert_v2_e",
                                      at: created, defaults: defaults)

        XCTAssertEqual(OwnedAlertRecordLedger.takeExpired(now: created.addingTimeInterval(3_600), defaults: defaults), [])
        XCTAssertEqual(OwnedAlertRecordLedger.takeExpired(now: created.addingTimeInterval(49 * 3_600), defaults: defaults),
                       ["alert_v2_e"], "Events go after 48 hours")
        XCTAssertEqual(OwnedAlertRecordLedger.takeExpired(now: created.addingTimeInterval(6 * 86_400), defaults: defaults), [],
                       "Claims outlive the event while the notification ledger still dedupes on them")
        XCTAssertEqual(OwnedAlertRecordLedger.takeExpired(now: created.addingTimeInterval(8 * 86_400), defaults: defaults),
                       ["alert_claim_v2_a", "alert_claim_v2_b"])
        XCTAssertEqual(OwnedAlertRecordLedger.takeExpired(now: created.addingTimeInterval(30 * 86_400), defaults: defaults), [],
                       "Taken records are removed from the ledger")
    }

    // MARK: - Offline image eviction

    func testOfflineImageSweepEvictsByAgeThenLRU() throws {
        let root = try directory()
        let now = Date()
        func makeFile(_ name: String, bytes: Int, age: TimeInterval) throws {
            let url = root.appendingPathComponent(name)
            try Data(repeating: 1, count: bytes).write(to: url)
            let date = now.addingTimeInterval(-age)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            var values = URLResourceValues()
            values.contentAccessDate = date
            var mutable = url
            try mutable.setResourceValues(values)
        }
        try makeFile("stale", bytes: 1_000, age: 40 * 86_400)
        try makeFile("oldest", bytes: 40_000, age: 3 * 86_400)
        try makeFile("middle", bytes: 40_000, age: 2 * 86_400)
        try makeFile("newest", bytes: 40_000, age: 86_400)

        let removed = OfflineImageStore.sweep(directory: root, now: now, maxAge: 30 * 86_400, maxBytes: 100_000)

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        XCTAssertEqual(remaining, ["middle", "newest"])
        XCTAssertEqual(removed, 2)
    }

    // MARK: - Widget snapshot

    func testWidgetSnapshotSignatureIgnoresGeneratedAt() {
        let headline = WidgetSnapshot.Headline(id: UUID(), title: "One", feedName: "Feed")
        let a = WidgetSnapshot(generatedAt: Date(), unreadCount: 3, headlines: [headline], continueReading: nil)
        var b = a
        b.generatedAt = Date().addingTimeInterval(600)
        var c = a
        c.unreadCount = 4
        XCTAssertEqual(WidgetSnapshotWriter.signature(of: a), WidgetSnapshotWriter.signature(of: b))
        XCTAssertNotEqual(WidgetSnapshotWriter.signature(of: a), WidgetSnapshotWriter.signature(of: c))
    }
}
