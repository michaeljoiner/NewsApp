import XCTest
@testable import NewsApp

/// The refresh flush replaces each feed's article list wholesale from
/// `refreshArticleBuffer`, so every bulk mutation made between a merge
/// commit and the flush tick must patch the buffer or be silently
/// reverted — mark-all-as-read flipped back, iCloud read/star state
/// permanently dropped (its change token has already advanced), and
/// retention-pruned articles resurrected.
@MainActor
final class RefreshBufferIntegrityTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RefreshBufferIntegrityTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    func testMarkAllAsReadSurvivesBufferFlush() {
        let store = makeStore()
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let article = Article(feedID: feed.id, externalID: "guid-1", title: "Story")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]

        // A refresh merge committed to the buffer before the user acted:
        // same article identity, still unread in the buffered snapshot.
        store.refreshArticleBuffer = [feed.id: [article]]

        store.markAllAsRead(for: nil)
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, true)

        store.flushRefreshBatch()
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, true,
                       "The flush must not revert a mark-all-as-read staged after the buffered merge")
    }

    func testRemoteReadStateSurvivesBufferFlush() {
        let store = makeStore()
        let feedURL = URL(string: "https://example.com/rss.xml")!
        let feed = Feed(name: "Local", feedURL: feedURL)
        let article = Article(feedID: feed.id, externalID: "guid-1", title: "Story")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]
        store.refreshArticleBuffer = [feed.id: [article]]

        store.applyRemoteArticleState(feedURL: feedURL, articleRef: "guid-1", isRead: true, isStarred: true)
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, true)
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isStarred, true)

        store.flushRefreshBatch()
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, true,
                       "iCloud state is served exactly once; a flush revert loses it permanently")
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isStarred, true)
    }

    /// The batched apply (one commit for a whole fetched sync batch) must
    /// keep every per-record behavior: bind by externalID, keep counters
    /// true, materialize aged-out bookmarks from their snapshot, and hold
    /// states whose feed hasn't synced in until it does.
    func testBatchedRemoteStatesBindMaterializeAndPend() {
        let store = makeStore()
        let feedURL = URL(string: "https://example.com/rss.xml")!
        let feed = Feed(name: "Local", feedURL: feedURL)
        let first = Article(feedID: feed.id, externalID: "guid-1", title: "One")
        let second = Article(feedID: feed.id, externalID: "guid-2", title: "Two")
        store.feeds = [feed]
        // Seed through the flush path so `unreadCountByFeed` is maintained.
        store.refreshArticleBuffer = [feed.id: [first, second]]
        store.flushRefreshBatch()
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 2)

        let missingFeedURL = URL(string: "https://example.com/missing.xml")!
        store.applyRemoteArticleStates([
            .init(feedURL: feedURL, articleRef: "guid-1", isRead: true, isStarred: false, snapshot: nil),
            .init(feedURL: feedURL, articleRef: "guid-2", isRead: false, isStarred: true, snapshot: nil),
            // Bookmark whose article aged out of the feed: materializes.
            .init(feedURL: feedURL, articleRef: "guid-3", isRead: true, isStarred: true,
                  snapshot: FeedStore.RemoteArticleSnapshot(
                      title: "Aged Out", summary: nil, contentText: "body",
                      link: nil, author: nil, publishedAt: nil, imageURL: nil)),
            // Feed hasn't synced in yet: held as pending.
            .init(feedURL: missingFeedURL, articleRef: "guid-9", isRead: true, isStarred: false, snapshot: nil),
        ])

        XCTAssertEqual(store.article(for: first.id)?.isRead, true)
        XCTAssertEqual(store.article(for: second.id)?.isStarred, true)
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 1)
        XCTAssertEqual(store.starredCount, 2, "guid-2's star plus the materialized bookmark")
        let materialized = store.articlesByFeed[feed.id]?.first { $0.externalID == "guid-3" }
        XCTAssertEqual(materialized?.isStarred, true)
        XCTAssertEqual(materialized?.title, "Aged Out")

        // The held state binds once its feed (and article) sync in.
        let late = Feed(name: "Late", feedURL: missingFeedURL)
        let lateArticle = Article(feedID: late.id, externalID: "guid-9", title: "Nine")
        store.feeds = [feed, late]
        store.articlesByFeed[late.id] = [lateArticle]
        store.applyPendingRemoteStates()
        XCTAssertEqual(store.article(for: lateArticle.id)?.isRead, true)
    }

    /// A refresh that raced the launch disk decode merged against an empty
    /// corpus. Reconciling with the loaded corpus must append disk-only
    /// stories and transfer read/star state onto re-fetched copies, so the
    /// flush can't overwrite the feed's history.
    func testLoadedCorpusSurvivesRefreshThatRacedLaunchDecode() {
        let store = makeStore()
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        store.feeds = [feed]

        // Disk history: story A read+starred, story C aged out of the feed.
        var diskA = Article(feedID: feed.id, externalID: "guid-a", title: "Story A")
        diskA.isRead = true
        diskA.isStarred = true
        let diskC = Article(feedID: feed.id, externalID: "guid-c", title: "Story C (aged out)")

        // The raced refresh minted fresh copies: A again (new UUID, default
        // state) plus a genuinely new story B.
        let freshA = Article(feedID: feed.id, externalID: "guid-a", title: "Story A")
        let freshB = Article(feedID: feed.id, externalID: "guid-b", title: "Story B")
        store.refreshArticleBuffer = [feed.id: [freshA, freshB]]

        store.reconcileRefreshBuffer(withLoadedCorpus: [feed.id: [diskA, diskC]])
        store.articlesByFeed = [feed.id: [diskA, diskC]]
        store.flushRefreshBatch()

        let final = store.articlesByFeed[feed.id] ?? []
        XCTAssertEqual(Set(final.map(\.externalID)), ["guid-a", "guid-b", "guid-c"],
                       "Aged-out disk stories must survive the flush")
        let a = final.first { $0.externalID == "guid-a" }
        XCTAssertEqual(a?.isRead, true, "Read state must transfer onto the re-fetched copy")
        XCTAssertEqual(a?.isStarred, true, "Star state must transfer onto the re-fetched copy")
        XCTAssertEqual(final.filter { $0.externalID == "guid-a" }.count, 1, "No duplicate copies of the same story")
    }
}
