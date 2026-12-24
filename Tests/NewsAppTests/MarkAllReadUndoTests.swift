import XCTest
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

@MainActor
final class MarkAllReadUndoTests: XCTestCase {
    private func makeStore() -> (FeedStore, PersistenceStore) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MarkAllReadUndoTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let persistence = PersistenceStore(baseURL: directory)
        let store = FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
        return (store, persistence)
    }

    func testNoSidebarSelectionMarksAllFeeds() {
        let (store, _) = makeStore()
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: (0..<30).map {
            Article(feedID: feed.id, externalID: "\($0)", title: "Story \($0)")
        }]

        let scope = SidebarSelection.bulkActionScope(for: nil)
        XCTAssertEqual(scope, .list(FeedStore.allFeedsID))
        XCTAssertEqual(SidebarSelection.bulkActionScope(for: .feed(feed.id)), .feed(feed.id))
        XCTAssertEqual(store.markAllAsReadCount(for: scope), store.markAllAsReadCount(for: nil))
        XCTAssertEqual(store.markAllAsRead(for: scope).count, 30)
    }

    func testUndoUsesCurrentRecordsAndRestoresOnlyTheCapturedIDs() {
        let (store, _) = makeStore()
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let changedByMarkAll = Article(feedID: feed.id, externalID: "target", title: "Original")
        var previouslyRead = Article(feedID: feed.id, externalID: "old-read", title: "Already Read")
        previouslyRead.isRead = true
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [changedByMarkAll, previouslyRead]]

        let undoIDs = store.markAllAsRead(for: .feed(feed.id))
        XCTAssertEqual(undoIDs, [changedByMarkAll.id])
        XCTAssertTrue(store.markAllAsRead(for: .feed(feed.id)).isEmpty,
                      "A no-op repeat must not manufacture a replacement undo operation")

        // Simulate a refresh replacing the live value while the banner is up,
        // plus an article that arrived after the operation.
        var current = store.articlesByFeed[feed.id] ?? []
        let targetIndex = current.firstIndex { $0.id == changedByMarkAll.id }!
        current[targetIndex].title = "Updated During Refresh"
        current[targetIndex].isStarred = true
        var newArrival = Article(feedID: feed.id, externalID: "new", title: "New Arrival")
        newArrival.isRead = true
        current.append(newArrival)
        store.articlesByFeed = [feed.id: current]

        XCTAssertEqual(store.restoreArticlesToUnread(undoIDs), [changedByMarkAll.id])
        let restored = store.article(for: changedByMarkAll.id)
        XCTAssertEqual(restored?.isRead, false)
        XCTAssertEqual(restored?.title, "Updated During Refresh")
        XCTAssertEqual(restored?.isStarred, true)
        XCTAssertEqual(store.article(for: previouslyRead.id)?.isRead, true)
        XCTAssertEqual(store.article(for: newArrival.id)?.isRead, true)
    }

    func testRealRepeatReturnsOnlyNewChangesForTheCallerToCombine() {
        let (store, _) = makeStore()
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let first = Article(feedID: feed.id, externalID: "first", title: "First")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [first]]

        let firstUndoIDs = store.markAllAsRead(for: .feed(feed.id))
        let second = Article(feedID: feed.id, externalID: "second", title: "Second")
        store.articlesByFeed[feed.id]?.append(second)
        let secondUndoIDs = store.markAllAsRead(for: .feed(feed.id))

        XCTAssertEqual(firstUndoIDs, [first.id])
        XCTAssertEqual(secondUndoIDs, [second.id])
        store.restoreArticlesToUnread(firstUndoIDs.union(secondUndoIDs))
        XCTAssertEqual(store.article(for: first.id)?.isRead, false)
        XCTAssertEqual(store.article(for: second.id)?.isRead, false)
    }

    func testUndoSurvivesPendingRefreshBufferFlush() {
        let (store, _) = makeStore()
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let article = Article(feedID: feed.id, externalID: "target", title: "Story")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]
        store.refreshArticleBuffer = [feed.id: [article]]

        let undoIDs = store.markAllAsRead(for: .feed(feed.id))
        store.restoreArticlesToUnread(undoIDs)
        store.flushRefreshBatch()

        XCTAssertEqual(store.article(for: article.id)?.isRead, false,
                       "A buffered refresh must not replay the intermediate read state after undo")
    }

    func testUndoPersistsAndCancelsTheQueuedServiceRead() async throws {
        let (store, persistence) = makeStore()
        let account = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
        let feed = Feed(
            name: "Service",
            feedURL: URL(string: "https://service.example.com/rss.xml")!,
            accountID: account.id,
            serviceFeedID: "feed/1"
        )
        let article = Article(
            feedID: feed.id,
            externalID: "target",
            serviceEntryID: "entry-1",
            title: "Story"
        )
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]

        let undoIDs = store.markAllAsRead(for: .feed(feed.id))
        XCTAssertEqual(store.accountsStore.operationQueue.operations(for: account.id).map(\.kind), [.markRead])
        store.restoreArticlesToUnread(undoIDs)

        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty,
                      "The service queue should collapse mark-read followed by its undo")
        XCTAssertTrue(store.flushPendingPersistence())
        let loadedOptional = await persistence.loadArticles()
        let loaded = try XCTUnwrap(loadedOptional)
        XCTAssertEqual(loaded.articles.first(where: { $0.id == article.id })?.isRead, false)
    }
}
