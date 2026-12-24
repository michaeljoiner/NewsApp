import XCTest
@testable import NewsApp

/// Covers the stale-while-revalidate sorted-article cache, dedupe-key
/// memoization, the maintained bookmark counter, the feedsByCategory memo,
/// and the detached retention cleanup. All offline: every store points its
/// persistence at a throwaway temp directory.
@MainActor
final class FeedStoreCacheTests: XCTestCase {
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
            .appendingPathComponent("NewsAppFeedStoreTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        return FeedStore(
            persistence: PersistenceStore(baseURL: directory),
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true))
        )
    }

    private func makeArticle(
        feedID: UUID,
        externalID: String = UUID().uuidString,
        title: String,
        link: String? = nil,
        publishedAt: Date? = nil,
        isStarred: Bool = false,
        hasContentHTML: Bool = false
    ) -> Article {
        Article(
            feedID: feedID,
            externalID: externalID,
            title: title,
            hasContentHTML: hasContentHTML,
            link: link.flatMap(URL.init(string:)),
            publishedAt: publishedAt,
            isStarred: isStarred
        )
    }

    /// Poll on the main actor until the condition holds; the rebuild hops
    /// back via MainActor.run, so sleeping here lets it land.
    private func waitUntil(
        timeout: TimeInterval = 10,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: - Staged content

    /// The reader paints a body as soon as it is staged. A copy of the article
    /// taken earlier still says there is none, so it must ask the store.
    func testStagedBodyIsVisibleThroughTheStoreBeforeTheFlush() async {
        let store = makeStore()
        let feed = Feed(name: "F", feedURL: URL(string: "https://example.com/rss")!)
        let article = makeArticle(feedID: feed.id, title: "No body yet")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]

        store.updateArticle(articleID: article.id, contentText: "Body text", imageURL: nil)

        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.hasContentText, false)
        XCTAssertEqual(store.article(for: article.id)?.hasContentText, true)
        let content = await store.articleContent(for: article.id)
        XCTAssertEqual(content?.contentText, "Body text")
    }

    // MARK: - Topic match cache

    func testPersistedTopicMatchesDropArticlesThatNoLongerExist() {
        let feedA = UUID(), feedB = UUID(), topic = UUID(), emptyTopic = UUID(), deleted = UUID()
        let a = makeArticle(feedID: feedA, title: "A")
        let b = makeArticle(feedID: feedB, title: "B")

        let snapshot = FeedStore.prunedTopicMatches(
            fingerprint: "f",
            evaluated: [a.id, b.id, deleted],
            matches: [topic: [b.id, deleted], emptyTopic: [deleted]],
            articlesByFeed: [feedA: [a], feedB: [b]]
        )

        XCTAssertEqual(snapshot.fingerprint, "f")
        XCTAssertEqual(Set(snapshot.evaluatedArticleIDs), [a.id, b.id])
        XCTAssertEqual(snapshot.matchesByTopic[topic], [b.id])
        XCTAssertEqual(snapshot.matchesByTopic[emptyTopic], [])
    }

    // MARK: - Ordering + dedupe semantics (inline path)

    func testSortedArticlesDedupesAcrossFeedsNewestFirst() {
        let store = makeStore()
        let feedA = UUID()
        let feedB = UUID()
        let now = Date()

        let newest = makeArticle(feedID: feedA, title: "Newest", link: "https://example.com/new", publishedAt: now)
        // Same story delivered by a second feed: differs only by case and
        // trailing slash, which the dedupe key normalizes away.
        let duplicate = makeArticle(feedID: feedB, title: "Newest Copy", link: "HTTPS://EXAMPLE.COM/new/", publishedAt: now.addingTimeInterval(-10))
        let older = makeArticle(feedID: feedB, title: "Older", link: "https://example.com/old", publishedAt: now.addingTimeInterval(-100))
        let dateless = makeArticle(feedID: feedA, title: "Dateless", link: "https://example.com/dateless")

        store.articlesByFeed = [feedA: [newest, dateless], feedB: [duplicate, older]]

        let sorted = store.sortedArticles(for: nil)

        XCTAssertEqual(sorted.map(\.id), [newest.id, older.id, dateless.id])
    }

    func testPointMutationIsVisibleWithoutInvalidation() {
        let store = makeStore()
        let feedID = UUID()
        let article = makeArticle(feedID: feedID, title: "Story", link: "https://example.com/a", publishedAt: Date())
        store.articlesByFeed = [feedID: [article]]

        XCTAssertEqual(store.sortedArticles(for: nil).first?.isRead, false)
        store.markRead(article)
        // The cached sorted list must be patched in place — same membership
        // and order, updated value.
        let served = store.sortedArticles(for: nil)
        XCTAssertEqual(served.map(\.id), [article.id])
        XCTAssertEqual(served.first?.isRead, true)
    }

    func testExhaustedReaderExtractionImmediatelyFallsBackToPublisherPage() async {
        let store = makeStore()
        let feedID = UUID()
        let article = Article(
            feedID: feedID,
            externalID: "blocked",
            title: "Blocked publisher",
            link: URL(string: "https://example.invalid/story"),
            forceWebView: false,
            fullExtractionExhausted: true
        )
        store.articlesByFeed = [feedID: [article]]

        await store.ensureFullContent(for: article.id)
        store.flushContentMutations()

        XCTAssertEqual(store.article(for: article.id)?.forceWebView, true)
    }

    // MARK: - Dedupe key memo revalidation

    func testDedupeKeyMemoRevalidatesWhenTitleChanges() {
        let store = makeStore()
        let feedA = UUID()
        let feedB = UUID()
        let now = Date()

        // No links: identity falls back to the lowercased title.
        let first = makeArticle(feedID: feedA, title: "Same Story", publishedAt: now)
        var second = makeArticle(feedID: feedB, title: "SAME STORY", publishedAt: now.addingTimeInterval(-5))
        store.articlesByFeed = [feedA: [first], feedB: [second]]
        XCTAssertEqual(store.sortedArticles(for: nil).count, 1, "Title-keyed duplicates collapse")

        // A merge can rewrite the title; the memoized key must not survive it.
        second.title = "Completely Different"
        store.articlesByFeed = [feedA: [first], feedB: [second]]
        XCTAssertEqual(store.sortedArticles(for: nil).count, 2, "Changed title must produce a fresh key")
    }

    func testDedupeKeyMemoRevalidatesWhenLinkAppears() {
        let store = makeStore()
        let feedA = UUID()
        let feedB = UUID()
        let now = Date()

        let first = makeArticle(feedID: feedA, title: "Same Story", publishedAt: now)
        var second = makeArticle(feedID: feedB, title: "same story", publishedAt: now.addingTimeInterval(-5))
        store.articlesByFeed = [feedA: [first], feedB: [second]]
        XCTAssertEqual(store.sortedArticles(for: nil).count, 1)

        // The feed later delivers a link; identity switches from title to URL.
        second.link = URL(string: "https://example.com/unique")
        store.articlesByFeed = [feedA: [first], feedB: [second]]
        XCTAssertEqual(store.sortedArticles(for: nil).count, 2, "Link arrival must switch the key to the URL")
    }

    func testMemoizedDedupeMatchesUnmemoizedKeys() {
        // The memoized path must produce exactly crossFeedDedupeKey's output.
        let withLink = Article(
            feedID: UUID(), externalID: "a", title: "Ignored",
            link: URL(string: "HTTPS://Example.com/Path/#fragment")
        )
        XCTAssertEqual(FeedStore.crossFeedDedupeKey(for: withLink), "https://example.com/path")
        let withoutLink = Article(feedID: UUID(), externalID: "b", title: "Some TITLE")
        XCTAssertEqual(FeedStore.crossFeedDedupeKey(for: withoutLink), "some title")
    }

    // MARK: - Stale-while-revalidate (detached path)

    /// Above the inline limit, the first request returns [] and the built
    /// list must arrive via a later publish (primed version bump).
    func testColdLargeCorpusFillsOnePublishLater() async throws {
        let store = makeStore()
        var corpus: [UUID: [Article]] = [:]
        let base = Date()
        var expectedCount = 0
        for _ in 0..<3 {
            let feedID = UUID()
            var list: [Article] = []
            for index in 0..<2_000 {
                expectedCount += 1
                list.append(makeArticle(
                    feedID: feedID,
                    title: "Story \(expectedCount)",
                    link: "https://example.com/\(feedID)/\(index)",
                    publishedAt: base.addingTimeInterval(-Double(expectedCount))
                ))
            }
            corpus[feedID] = list
        }
        store.articlesByFeed = corpus

        let primedBefore = store.sortedListsPrimedVersion
        let first = store.sortedArticles(for: nil)
        XCTAssertTrue(first.isEmpty, "Cold large corpus returns [] while the sort runs detached")

        try await waitUntil { !store.sortedArticles(for: nil).isEmpty }

        let built = store.sortedArticles(for: nil)
        XCTAssertEqual(built.count, expectedCount)
        XCTAssertGreaterThan(store.sortedListsPrimedVersion, primedBefore,
                             "Cold fill must publish so snapshotting views re-pull")
        // Spot-check ordering: strictly newest-first by construction.
        XCTAssertEqual(built.first?.title, "Story 1")
        XCTAssertEqual(built.last?.title, "Story \(expectedCount)")
    }

    /// A rebuild whose inputs changed mid-build must never publish over
    /// fresher data — the generation bump forces a rebuild from current state.
    func testRebuildDiscardedWhenCorpusChangesMidBuild() async throws {
        let store = makeStore()
        let feedID = UUID()
        var list: [Article] = []
        let base = Date()
        for index in 0..<6_000 {
            list.append(makeArticle(
                feedID: feedID,
                title: "Story \(index)",
                link: "https://example.com/a/\(index)",
                publishedAt: base.addingTimeInterval(-Double(index + 60))
            ))
        }
        store.articlesByFeed = [feedID: list]

        // Schedules the detached rebuild with the 6k corpus…
        XCTAssertTrue(store.sortedArticles(for: nil).isEmpty)

        // …and immediately supersedes it with a newer corpus.
        let lateFeedID = UUID()
        let lateArrival = makeArticle(
            feedID: lateFeedID,
            title: "Late Arrival",
            link: "https://example.com/late",
            publishedAt: base
        )
        store.articlesByFeed[lateFeedID] = [lateArrival]

        try await waitUntil {
            store.sortedArticles(for: nil).first?.id == lateArrival.id
        }
        let built = store.sortedArticles(for: nil)
        XCTAssertEqual(built.count, 6_001)
        XCTAssertEqual(built.first?.id, lateArrival.id, "The published list must reflect the latest corpus")
    }

    func testPointMutationPatchesBuiltLargeCorpusList() async throws {
        let store = makeStore()
        let feedID = UUID()
        var list: [Article] = []
        let base = Date()
        for index in 0..<6_000 {
            list.append(makeArticle(
                feedID: feedID,
                title: "Story \(index)",
                link: "https://example.com/b/\(index)",
                publishedAt: base.addingTimeInterval(-Double(index))
            ))
        }
        store.articlesByFeed = [feedID: list]
        _ = store.sortedArticles(for: nil)
        try await waitUntil { !store.sortedArticles(for: nil).isEmpty }

        let target = store.sortedArticles(for: nil)[10]
        store.markRead(target)

        // Patched in place: still served instantly (no empty window), value
        // updated, membership and order identical.
        let served = store.sortedArticles(for: nil)
        XCTAssertEqual(served.count, 6_000)
        XCTAssertEqual(served[10].id, target.id)
        XCTAssertTrue(served[10].isRead)
    }

    // MARK: - feedsByCategory memo

    func testFeedsByCategoryInvalidatesOnFeedsMutation() {
        let store = makeStore()
        let tech = Feed(name: "Tech Blog", feedURL: URL(string: "https://tech.example.com/rss")!, categories: ["Tech"])
        store.feeds = [tech]

        XCTAssertEqual(store.feedsByCategory()["Tech"]?.map(\.id), [tech.id])
        XCTAssertNil(store.feedsByCategory()["News"])

        // Appending must invalidate the memo.
        let news = Feed(name: "News Site", feedURL: URL(string: "https://news.example.com/rss")!, categories: ["News"])
        store.feeds.append(news)
        XCTAssertEqual(store.feedsByCategory()["News"]?.map(\.id), [news.id])

        // In-place element mutation must too (category edits mutate elements).
        store.feeds[0].categories = ["Sports"]
        XCTAssertNil(store.feedsByCategory()["Tech"])
        XCTAssertEqual(store.feedsByCategory()["Sports"]?.map(\.id), [tech.id])

        // Uncategorized feeds group under "Other".
        store.feeds[0].categories = []
        XCTAssertEqual(store.feedsByCategory()["Other"]?.map(\.id), [tech.id])
    }

    // MARK: - starredCount maintenance

    func testStarredCountMaintainedThroughToggleStar() {
        let store = makeStore()
        let feedID = UUID()
        let starred = makeArticle(feedID: feedID, title: "Kept", isStarred: true)
        let plain = makeArticle(feedID: feedID, title: "Plain")
        store.articlesByFeed = [feedID: [starred, plain]]
        store.rebuildStarredCount()
        XCTAssertEqual(store.starredCount, 1)

        store.toggleStar(plain)
        XCTAssertEqual(store.starredCount, 2)
        // toggleStar finds the article by ID, so the (stale) original value
        // still addresses the updated copy.
        store.toggleStar(plain)
        XCTAssertEqual(store.starredCount, 1)
        store.toggleStar(starred)
        XCTAssertEqual(store.starredCount, 0)
    }

    func testStarredCountAdjustsWhenFeedIsDeleted() {
        let store = makeStore()
        let feed = Feed(name: "Doomed", feedURL: URL(string: "https://doomed.example.com/rss")!)
        let keeper = Feed(name: "Keeper", feedURL: URL(string: "https://keeper.example.com/rss")!)
        store.feeds = [feed, keeper]
        store.articlesByFeed = [
            feed.id: [
                makeArticle(feedID: feed.id, title: "Starred A", isStarred: true),
                makeArticle(feedID: feed.id, title: "Starred B", isStarred: true)
            ],
            keeper.id: [makeArticle(feedID: keeper.id, title: "Starred C", isStarred: true)]
        ]
        store.rebuildStarredCount()
        XCTAssertEqual(store.starredCount, 3)

        store.deleteFeed(id: feed.id)
        XCTAssertEqual(store.starredCount, 1)
    }

    /// Deleting a feed cancels its Polymarket refresh, and a cancelled
    /// refresh exits before its own cleanup; the delete must clear the
    /// loading flag itself or the spinner sticks on a feed that's gone.
    func testDeletingFeedClearsItsPolymarketLoadingFlag() {
        let store = makeStore()
        let feed = Feed(name: "Markets", feedURL: URL(string: "https://markets.example.com/rss")!)
        let other = Feed(name: "Other", feedURL: URL(string: "https://other.example.com/rss")!)
        store.feeds = [feed, other]

        store.polymarketLoadingFeedID = feed.id
        store.deleteFeed(id: feed.id)
        XCTAssertNil(store.polymarketLoadingFeedID)

        // Another feed's flag is left alone.
        store.polymarketLoadingFeedID = other.id
        store.removeRemoteFeed(feedURL: URL(string: "https://nothing.example.com/rss")!)
        XCTAssertEqual(store.polymarketLoadingFeedID, other.id)
    }

    // MARK: - Detached retention cleanup

    func testCleanupPrunesOldArticlesKeepsStarredAndFloor() async throws {
        let store = makeStore()
        let feedID = UUID()
        let now = Date()
        var list: [Article] = []
        // 3 recent articles…
        for index in 0..<3 {
            list.append(makeArticle(
                feedID: feedID,
                title: "Recent \(index)",
                publishedAt: now.addingTimeInterval(-Double(index) * 3600)
            ))
        }
        // …and 12 well past a 30-day retention window; the oldest is starred.
        for index in 0..<12 {
            list.append(makeArticle(
                feedID: feedID,
                title: "Old \(index)",
                publishedAt: now.addingTimeInterval(-Double(60 + index) * 86_400),
                isStarred: index == 11
            ))
        }
        store.articlesByFeed = [feedID: list]

        store.cleanupOldArticles(retentionDays: 30)

        // Floor keeps the 10 newest (3 recent + 7 old); the starred one
        // survives on top of that; the remaining 4 old unstarred are pruned.
        try await waitUntil { store.articlesByFeed[feedID]?.count == 11 }
        let survivors = try XCTUnwrap(store.articlesByFeed[feedID])
        XCTAssertTrue(survivors.contains { $0.title == "Old 11" }, "Starred article must survive cleanup")
        XCTAssertTrue(survivors.contains { $0.title == "Old 6" }, "Floor keeps the 10 newest")
        XCTAssertFalse(survivors.contains { $0.title == "Old 8" }, "Past the floor and unstarred: pruned")
        for index in 0..<3 {
            XCTAssertTrue(survivors.contains { $0.title == "Recent \(index)" })
        }
    }

    // MARK: - Content-load failure memo

    func testSavedLinkPlaceholderTitleUsesExtractedHeadline() {
        let link = URL(string: "https://www.example.com/story")!
        XCTAssertEqual(
            FeedStore.replacementTitle(
                current: "www.example.com", link: link, isSavedLink: true,
                extracted: "The Real Story Headline"
            ),
            "The Real Story Headline"
        )
        XCTAssertEqual(
            FeedStore.replacementTitle(
                current: link.absoluteString, link: link, isSavedLink: true,
                extracted: "The Real Story Headline"
            ),
            "The Real Story Headline"
        )
    }

    func testSavedLinkUserTitleRemainsAuthoritative() {
        XCTAssertNil(FeedStore.replacementTitle(
            current: "My saved headline",
            link: URL(string: "https://www.example.com/story")!,
            isSavedLink: true,
            extracted: "Publisher Headline"
        ))
    }

    func testFailedExtractionIsMemoizedAndExplicitOpenRetries() async throws {
        let store = makeStore()
        let feedID = UUID()
        // contentHTML that strips to nothing: extraction "succeeds" with an
        // empty result, which must be memoized as a failure. New contract:
        // payloads live in the injected content store and the model carries
        // only has-flags, so the fixture seeds the store directly.
        let article = makeArticle(
            feedID: feedID,
            title: "Empty Body",
            hasContentHTML: true
        )
        await store.contentStore.save(
            ArticleContent(contentHTML: "<div><span></span></div>"), for: article.id
        )
        store.articlesByFeed = [feedID: [article]]

        await store.ensureContent(for: article.id)
        XCTAssertEqual(store.article(for: article.id)?.hasContentText, false)
        XCTAssertTrue(store.contentLoadFailedIDs.contains(article.id))

        // Prewarm must now be a no-op (guarded by the memo) — nothing to
        // await, and the article must stay unchanged.
        store.prewarmContent(for: article.id)
        XCTAssertEqual(store.article(for: article.id)?.hasContentText, false)

        // The feed re-serves real content; an explicit open retries and the
        // memo entry clears. The produced text lands in the content store;
        // the model just flips hasContentText.
        await store.contentStore.save(
            ArticleContent(contentHTML: "<p>Actual readable body text.</p>"), for: article.id
        )
        await store.ensureContent(for: article.id)
        XCTAssertEqual(store.article(for: article.id)?.hasContentText, true)
        let produced = await store.articleContent(for: article.id)
        XCTAssertEqual(produced?.contentText, "Actual readable body text.")
        XCTAssertFalse(store.contentLoadFailedIDs.contains(article.id))
    }

    // MARK: - Per-category unread memo

    /// `categoryUnreadCount` sums `unreadCountByFeed` over the category's
    /// enabled feeds through a memo cleared by `feeds` and count mutations.
    /// Covers the multi-category fan-out, the "Other" bucket, disabled-feed
    /// exclusion, and both invalidation edges (mark-read, re-categorize).
    func testCategoryUnreadCountTracksReadsAndFeedEdits() {
        let store = makeStore()
        let tech = Feed(name: "Tech", feedURL: URL(string: "https://example.com/tech.xml")!,
                        categories: ["Tech"])
        let multi = Feed(name: "Multi", feedURL: URL(string: "https://example.com/multi.xml")!,
                         categories: ["Tech", "News"])
        let loose = Feed(name: "Loose", feedURL: URL(string: "https://example.com/loose.xml")!)
        let paused = Feed(name: "Paused", feedURL: URL(string: "https://example.com/paused.xml")!,
                          categories: ["Tech"], isEnabled: false)
        store.feeds = [tech, multi, loose, paused]

        let techArticles = [
            makeArticle(feedID: tech.id, title: "A"),
            makeArticle(feedID: tech.id, title: "B"),
        ]
        // The flush path maintains `unreadCountByFeed`, exactly as a real
        // refresh would.
        store.refreshArticleBuffer = [
            tech.id: techArticles,
            multi.id: [makeArticle(feedID: multi.id, title: "C")],
            loose.id: [makeArticle(feedID: loose.id, title: "D")],
            paused.id: [makeArticle(feedID: paused.id, title: "E")],
        ]
        store.flushRefreshBatch()

        XCTAssertEqual(store.categoryUnreadCount(for: "Tech"), 3,
                       "Two from Tech, one from Multi; the paused feed's article must not count")
        XCTAssertEqual(store.categoryUnreadCount(for: "News"), 1)
        XCTAssertEqual(store.categoryUnreadCount(for: "Other"), 1,
                       "Uncategorized feeds bucket under Other")

        store.markRead(techArticles[0])
        XCTAssertEqual(store.categoryUnreadCount(for: "Tech"), 2,
                       "A mark-read must invalidate the category memo")

        store.setCategories(["News"], forFeed: multi.id)
        XCTAssertEqual(store.categoryUnreadCount(for: "Tech"), 1,
                       "Re-categorizing a feed must invalidate the category memo")
        XCTAssertEqual(store.categoryUnreadCount(for: "News"), 1)
    }
}
