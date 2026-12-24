import XCTest
import Combine
@testable import NewsApp

/// Covers the FeedStore / UIStateStore / RefreshProgressStore split: data
/// mutations must publish only the data store, UI mutations only the UI
/// store, refresh progress only its own store, and the flows that straddle
/// the boundaries (keyboard navigation, search filtering, refresh progress)
/// must behave exactly as they did when everything lived on FeedStore. All
/// offline: persistence points at a throwaway temp directory.
@MainActor
final class UIStateStoreTests: XCTestCase {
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
            .appendingPathComponent("NewsAppUIStateTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        return FeedStore(
            persistence: PersistenceStore(baseURL: directory),
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true))
        )
    }

    private func makeArticle(
        feedID: UUID,
        title: String,
        summary: String? = nil,
        author: String? = nil,
        publishedAt: Date? = nil
    ) -> Article {
        Article(
            feedID: feedID,
            externalID: UUID().uuidString,
            title: title,
            summary: summary,
            link: URL(string: "https://example.com/\(UUID().uuidString)"),
            author: author,
            publishedAt: publishedAt
        )
    }

    // MARK: - Publish isolation

    /// The point of the split: article/data mutations must never fire the UI
    /// or progress stores' objectWillChange (which would re-render
    /// selection/search observers and the toolbar chip), and UI mutations
    /// must never fire FeedStore's (which would re-render the sidebar and
    /// every data observer).
    func testDataMutationsDoNotPublishUIStateOrRefreshProgress() {
        let store = makeStore()
        let feedID = UUID()
        let article = makeArticle(feedID: feedID, title: "Story", publishedAt: Date())

        var uiPublishes = 0
        var progressPublishes = 0
        let uiSubscription = store.uiState.objectWillChange.sink { _ in uiPublishes += 1 }
        let progressSubscription = store.refreshProgress.objectWillChange.sink { _ in progressPublishes += 1 }
        defer {
            uiSubscription.cancel()
            progressSubscription.cancel()
        }

        store.articlesByFeed = [feedID: [article]]
        store.rebuildStarredCount()
        _ = store.sortedArticles(for: nil)
        store.markRead(article)
        store.toggleStar(article)

        XCTAssertEqual(uiPublishes, 0, "Corpus swaps and point mutations are FeedStore-only publishes")
        XCTAssertEqual(progressPublishes, 0, "Data mutations never touch refresh progress")
    }

    func testUIStateMutationsDoNotPublishFeedStoreOrRefreshProgress() {
        let store = makeStore()
        let feedID = UUID()
        store.articlesByFeed = [feedID: [makeArticle(feedID: feedID, title: "Story", publishedAt: Date())]]

        var feedStorePublishes = 0
        var progressPublishes = 0
        let feedSubscription = store.objectWillChange.sink { _ in feedStorePublishes += 1 }
        let progressSubscription = store.refreshProgress.objectWillChange.sink { _ in progressPublishes += 1 }
        defer {
            feedSubscription.cancel()
            progressSubscription.cancel()
        }

        store.uiState.selectedArticleID = UUID()
        store.uiState.searchText = "query"

        XCTAssertEqual(feedStorePublishes, 0, "Selection/search publish only through UIStateStore")
        XCTAssertEqual(progressPublishes, 0, "Selection/search never touch the progress store")
    }

    /// The third leg of the split: progress ticks re-render only the toolbar
    /// chip. When no articles landed (nothing flushed into the data model),
    /// a full refresh lifecycle must be invisible to both other stores.
    func testRefreshProgressTicksDoNotPublishUIStateOrFeedStore() {
        let store = makeStore()
        let feedID = UUID()
        store.articlesByFeed = [feedID: [makeArticle(feedID: feedID, title: "Story", publishedAt: Date())]]

        var feedStorePublishes = 0
        var uiPublishes = 0
        let feedSubscription = store.objectWillChange.sink { _ in feedStorePublishes += 1 }
        let uiSubscription = store.uiState.objectWillChange.sink { _ in uiPublishes += 1 }
        defer {
            feedSubscription.cancel()
            uiSubscription.cancel()
        }

        store.refreshProgress.refreshDidStart()
        store.refreshProgress.setRefreshProgress(total: 10, completed: 0)
        store.refreshProgress.updateRefreshCompleted(3)
        store.refreshProgress.updateRefreshCompleted(7)
        store.refreshProgress.refreshDidEnd()

        XCTAssertEqual(feedStorePublishes, 0, "Progress ticks must not re-render data observers")
        XCTAssertEqual(uiPublishes, 0, "Progress ticks must not re-render selection/search observers")
    }

    // MARK: - Keyboard navigation round-trip

    func testNavigateArticleWalksTheFilteredSortedList() {
        let store = makeStore()
        let feedID = UUID()
        let now = Date()
        let first = makeArticle(feedID: feedID, title: "First", publishedAt: now)
        let second = makeArticle(feedID: feedID, title: "Second", publishedAt: now.addingTimeInterval(-10))
        let third = makeArticle(feedID: feedID, title: "Third", publishedAt: now.addingTimeInterval(-20))
        store.articlesByFeed = [feedID: [first, second, third]]

        XCTAssertNil(store.uiState.selectedArticleID)
        store.navigateArticle(direction: 1)
        XCTAssertEqual(store.uiState.selectedArticleID, first.id, "No selection + down picks the top story")
        store.navigateArticle(direction: 1)
        XCTAssertEqual(store.uiState.selectedArticleID, second.id)
        store.navigateArticle(direction: -1)
        XCTAssertEqual(store.uiState.selectedArticleID, first.id)
        store.navigateArticle(direction: -1)
        XCTAssertEqual(store.uiState.selectedArticleID, first.id, "Navigation clamps at the ends")
    }

    func testNavigateSidebarClearsArticleSelection() {
        let store = makeStore()
        let feed = Feed(name: "News", feedURL: URL(string: "https://news.example.com/rss")!)
        store.feeds = [feed]
        let article = makeArticle(feedID: feed.id, title: "Story", publishedAt: Date())
        store.articlesByFeed = [feed.id: [article]]
        store.uiState.selectedArticleID = article.id

        store.navigateSidebar(
            direction: 1,
            settings: SettingsStore(),
            radioEnabled: false,
            hasRadioFavorites: false,
            hasUserStations: false
        )

        XCTAssertNil(store.uiState.selectedArticleID, "Moving the sidebar selection drops the article selection")
    }

    // MARK: - Search filtering through the injected UI state

    func testFilteredSortedArticlesMatchesTitleSummaryAndAuthor() {
        let store = makeStore()
        let feedID = UUID()
        let now = Date()
        let byTitle = makeArticle(feedID: feedID, title: "Quantum leap", publishedAt: now)
        let bySummary = makeArticle(feedID: feedID, title: "Other", summary: "A quantum breakthrough", publishedAt: now.addingTimeInterval(-10))
        let byAuthor = makeArticle(feedID: feedID, title: "Third", author: "Q. Uantum", publishedAt: now.addingTimeInterval(-20))
        let miss = makeArticle(feedID: feedID, title: "Unrelated", publishedAt: now.addingTimeInterval(-30))
        store.articlesByFeed = [feedID: [byTitle, bySummary, byAuthor, miss]]

        XCTAssertEqual(store.filteredSortedArticles().count, 4, "Empty query returns the full sorted list")

        store.uiState.searchText = "quantum"
        let matched = store.filteredSortedArticles().map(\.id)
        XCTAssertEqual(matched, [byTitle.id, bySummary.id], "Title and summary match case-insensitively")

        store.uiState.searchText = "uantum"
        XCTAssertTrue(store.filteredSortedArticles().map(\.id).contains(byAuthor.id), "Author field participates in matching")

        store.uiState.searchText = ""
        XCTAssertEqual(store.filteredSortedArticles().count, 4)
    }

    // MARK: - Pending search

    /// Opening the newspaper right after typing used to leave the first query
    /// pending; it then committed and closed the newspaper.
    func testClearingSearchDropsAQueryThatWasNeverCommitted() async throws {
        let uiState = UIStateStore()
        uiState.scheduleSearch("q", after: .milliseconds(20))
        XCTAssertEqual(uiState.searchText, "")
        uiState.clearSearch()
        XCTAssertEqual(uiState.searchClearSeq, 1, "The field must be told to drop its draft")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(uiState.searchText, "")
    }

    func testOnlyTheLastScheduledSearchCommits() async throws {
        let uiState = UIStateStore()
        var committed: [String] = []
        let subscription = uiState.$searchText.dropFirst().sink { committed.append($0) }
        defer { subscription.cancel() }
        uiState.scheduleSearch("q", after: .milliseconds(20))
        uiState.scheduleSearch("qu", after: .milliseconds(20))
        for _ in 0..<100 where committed.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(committed, ["qu"])

        uiState.clearSearch()
        XCTAssertEqual(uiState.searchText, "")
        uiState.clearSearch()
        XCTAssertEqual(uiState.searchClearSeq, 1, "Nothing left to clear, nothing to publish")
    }

    // MARK: - Refresh progress semantics

    // These two exercised UIStateStore before the counters moved to their
    // own store; only the constructed type changed, the semantics under
    // test are identical.

    func testRefreshProgressLifecycle() {
        let progress = RefreshProgressStore()
        XCTAssertFalse(progress.isRefreshing)

        progress.refreshDidStart()
        XCTAssertTrue(progress.isRefreshing)

        progress.setRefreshProgress(total: 100, completed: 0)
        progress.updateRefreshCompleted(42)
        XCTAssertEqual(progress.refreshTotalCount, 100)
        XCTAssertEqual(progress.refreshCompletedCount, 42)

        progress.refreshDidEnd()
        XCTAssertFalse(progress.isRefreshing)
        XCTAssertEqual(progress.refreshTotalCount, 0)
        XCTAssertEqual(progress.refreshCompletedCount, 0)
    }

    /// Ticks where no feed finished must not publish — this mirrors the old
    /// `if refreshCompletedCount != inFlightCompletedCount` guard in the
    /// flush loop, which kept idle flush ticks invisible to the toolbar.
    func testUpdateRefreshCompletedPublishesOnlyOnChange() {
        let progress = RefreshProgressStore()
        progress.setRefreshProgress(total: 10, completed: 0)

        var publishes = 0
        let subscription = progress.objectWillChange.sink { _ in publishes += 1 }
        defer { subscription.cancel() }

        progress.updateRefreshCompleted(0)
        XCTAssertEqual(publishes, 0, "Unchanged completion count is a no-op")
        progress.updateRefreshCompleted(1)
        XCTAssertEqual(publishes, 1)
        progress.updateRefreshCompleted(1)
        XCTAssertEqual(publishes, 1)
    }
}
