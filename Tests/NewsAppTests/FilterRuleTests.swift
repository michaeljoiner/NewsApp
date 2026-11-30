import XCTest
@testable import NewsApp

/// The triage layer: FilterRule model coding, the matcher lowering into the
/// topic pipeline, mute/muffle visibility, markRead/star actions with the
/// createdAt gate and undo-respecting ledger, scope filtering, per-feed
/// options, and the duplicate-story index.
@MainActor
final class FilterRuleTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        UserDefaults.standard.removeObject(forKey: "hideDuplicateStories")
        super.tearDown()
    }

    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilterRuleTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    private func makeFeed(name: String, category: String? = nil) -> Feed {
        Feed(
            name: name,
            feedURL: URL(string: "https://example.com/\(UUID().uuidString).xml")!,
            categories: category.map { [$0] } ?? []
        )
    }

    private func makeArticle(feedID: UUID, title: String, publishedAt: Date? = nil, addedAt: Date? = nil) -> Article {
        var article = Article(
            feedID: feedID,
            externalID: UUID().uuidString,
            title: title,
            publishedAt: publishedAt
        )
        if let addedAt { article.addedAt = addedAt }
        return article
    }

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

    // MARK: - Model

    func testCodableRoundTripAllScopes() throws {
        let rules = [
            FilterRule(name: "A", keywords: ["crypto"], action: .mute, scope: .everywhere),
            FilterRule(name: "B", keywords: ["nfl", "nba"], matchScope: .headlineAndBody, action: .muffle, scope: .category("Sports")),
            FilterRule(name: "C", keywords: ["deal"], action: .markRead, scope: .feed(feedURL: "https://example.com/deals.xml"), isEnabled: false),
        ]
        let data = try JSONEncoder().encode(rules)
        let decoded = try JSONDecoder().decode([FilterRule].self, from: data)
        XCTAssertEqual(decoded, rules)
    }

    func testDecodeToleratesMissingOptionalFields() throws {
        // A payload from a build that predates createdAt/scope must decode
        // with safe defaults, not fail the whole rules record.
        let json = """
        [{"id":"\(UUID().uuidString)","name":"Old","keywords":["x"]}]
        """
        let decoded = try JSONDecoder().decode([FilterRule].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].action, .mute)
        XCTAssertEqual(decoded[0].scope, .everywhere)
        XCTAssertTrue(decoded[0].isEnabled)
        XCTAssertEqual(decoded[0].createdAt, .distantPast)
    }

    func testMatcherTopicCarriesNotifyFlag() {
        let notify = FilterRule(name: "N", keywords: ["earthquake"], action: .notify)
        XCTAssertTrue(notify.matcherTopic.notificationsEnabled)
        XCTAssertEqual(notify.matcherTopic.id, notify.id)
        let mute = FilterRule(name: "M", keywords: ["x"], action: .mute)
        XCTAssertFalse(mute.matcherTopic.notificationsEnabled)
    }

    // MARK: - Mute / muffle

    func testMuteHidesFromAggregateListsButNotBookmarks() {
        let store = makeStore()
        let feed = makeFeed(name: "Tech")
        store.feeds.append(feed)
        var muted = makeArticle(feedID: feed.id, title: "Bitcoin hits new all-time high")
        muted.isStarred = true
        let kept = makeArticle(feedID: feed.id, title: "Swift 7 released with new concurrency model")
        store.articlesByFeed[feed.id] = [muted, kept]

        store.addFilterRule(FilterRule(name: "No crypto", keywords: ["bitcoin"], action: .mute))

        XCTAssertTrue(store.mutedArticleIDs.contains(muted.id))
        let all = store.articles(for: .list(FeedStore.allFeedsID))
        XCTAssertFalse(all.contains { $0.id == muted.id })
        XCTAssertTrue(all.contains { $0.id == kept.id })
        // Bookmarks keep explicit saves even when a rule matches.
        let bookmarks = store.articles(for: .list(FeedStore.favoritesID))
        XCTAssertTrue(bookmarks.contains { $0.id == muted.id })
        // The feed's own list hides muted stories too.
        let feedList = store.articles(for: .feed(feed.id))
        XCTAssertFalse(feedList.contains { $0.id == muted.id })
    }

    func testMuffleCollapsesWithoutHiding() {
        let store = makeStore()
        let feed = makeFeed(name: "News")
        store.feeds.append(feed)
        let article = makeArticle(feedID: feed.id, title: "Election coverage continues all week")
        store.articlesByFeed[feed.id] = [article]

        store.addFilterRule(FilterRule(name: "Quiet elections", keywords: ["election"], action: .muffle))

        XCTAssertTrue(store.isMuffled(article.id))
        XCTAssertEqual(store.muffleRuleName(for: article.id), "Quiet elections")
        // Muffled stories stay in lists.
        let all = store.articles(for: .list(FeedStore.allFeedsID))
        XCTAssertTrue(all.contains { $0.id == article.id })
    }

    func testDisableRuleClearsEffects() {
        let store = makeStore()
        let feed = makeFeed(name: "Tech")
        store.feeds.append(feed)
        let article = makeArticle(feedID: feed.id, title: "Bitcoin discussion thread")
        store.articlesByFeed[feed.id] = [article]

        var rule = FilterRule(name: "No crypto", keywords: ["bitcoin"], action: .mute)
        store.addFilterRule(rule)
        XCTAssertTrue(store.mutedArticleIDs.contains(article.id))

        rule.isEnabled = false
        store.updateFilterRule(rule)
        XCTAssertFalse(store.mutedArticleIDs.contains(article.id))
    }

    func testDeleteRuleClearsEffects() {
        let store = makeStore()
        let feed = makeFeed(name: "Tech")
        store.feeds.append(feed)
        let article = makeArticle(feedID: feed.id, title: "Bitcoin discussion thread")
        store.articlesByFeed[feed.id] = [article]

        let rule = FilterRule(name: "No crypto", keywords: ["bitcoin"], action: .mute)
        store.addFilterRule(rule)
        XCTAssertTrue(store.mutedArticleIDs.contains(article.id))
        store.deleteFilterRule(id: rule.id)
        XCTAssertTrue(store.mutedArticleIDs.isEmpty)
    }

    // MARK: - Scope

    func testCategoryScopeLimitsRule() {
        let store = makeStore()
        let sports = makeFeed(name: "ESPN", category: "Sports")
        let tech = makeFeed(name: "Verge", category: "Tech")
        store.feeds.append(contentsOf: [sports, tech])
        let sportsArticle = makeArticle(feedID: sports.id, title: "Trade rumors heat up")
        let techArticle = makeArticle(feedID: tech.id, title: "Trade war hits chip makers")
        store.articlesByFeed[sports.id] = [sportsArticle]
        store.articlesByFeed[tech.id] = [techArticle]

        store.addFilterRule(FilterRule(
            name: "No trades", keywords: ["trade"], action: .mute, scope: .category("Sports")
        ))

        XCTAssertTrue(store.mutedArticleIDs.contains(sportsArticle.id))
        XCTAssertFalse(store.mutedArticleIDs.contains(techArticle.id))
    }

    func testFeedScopeLimitsRule() {
        let store = makeStore()
        let feedA = makeFeed(name: "A")
        let feedB = makeFeed(name: "B")
        store.feeds.append(contentsOf: [feedA, feedB])
        let inScope = makeArticle(feedID: feedA.id, title: "Giveaway announcement today")
        let outOfScope = makeArticle(feedID: feedB.id, title: "Giveaway winners posted")
        store.articlesByFeed[feedA.id] = [inScope]
        store.articlesByFeed[feedB.id] = [outOfScope]

        store.addFilterRule(FilterRule(
            name: "No giveaways", keywords: ["giveaway"], action: .mute,
            scope: .feed(feedURL: feedA.feedURL.absoluteString)
        ))

        XCTAssertTrue(store.mutedArticleIDs.contains(inScope.id))
        XCTAssertFalse(store.mutedArticleIDs.contains(outOfScope.id))
    }

    // MARK: - Actions

    func testMarkReadActionOnlyTouchesNewArrivals() {
        let store = makeStore()
        let feed = makeFeed(name: "Deals")
        store.feeds.append(feed)
        let old = makeArticle(feedID: feed.id, title: "Sponsored post: old offer",
                              addedAt: Date().addingTimeInterval(-3600))
        store.articlesByFeed[feed.id] = [old]

        // Rule created NOW: the hour-old story must not be rewritten.
        store.addFilterRule(FilterRule(name: "Skip sponsored", keywords: ["sponsored"], action: .markRead))
        XCTAssertFalse(store.article(for: old.id)?.isRead ?? true)

        // A story arriving after the rule exists gets marked read.
        let fresh = makeArticle(feedID: feed.id, title: "Sponsored post: new offer",
                                addedAt: Date().addingTimeInterval(60))
        store.articlesByFeed[feed.id] = [old, fresh]
        _ = store.articles(for: .topic(UUID()))  // nudge evaluation
        store.rebuildRuleEffects()
        XCTAssertTrue(store.article(for: fresh.id)?.isRead ?? false)
        XCTAssertFalse(store.article(for: old.id)?.isRead ?? true)
    }

    func testMarkReadActionRespectsUndo() {
        let store = makeStore()
        let feed = makeFeed(name: "Deals")
        store.feeds.append(feed)
        store.addFilterRule(FilterRule(name: "Skip sponsored", keywords: ["sponsored"], action: .markRead))

        let fresh = makeArticle(feedID: feed.id, title: "Sponsored: limited time",
                                addedAt: Date().addingTimeInterval(60))
        store.articlesByFeed[feed.id] = [fresh]
        _ = store.articles(for: .topic(UUID()))
        store.rebuildRuleEffects()
        XCTAssertTrue(store.article(for: fresh.id)?.isRead ?? false)

        // The user marks it unread; the ledger must stop the rule from
        // re-marking it on the next effects rebuild.
        if let current = store.article(for: fresh.id) {
            store.markRead(current, isRead: false)
        }
        store.rebuildRuleEffects()
        XCTAssertFalse(store.article(for: fresh.id)?.isRead ?? true)
    }

    func testStarActionStarsNewArrivals() {
        let store = makeStore()
        let feed = makeFeed(name: "Blog")
        store.feeds.append(feed)
        store.addFilterRule(FilterRule(name: "Keep reviews", keywords: ["review"], action: .star))

        let fresh = makeArticle(feedID: feed.id, title: "Review: the year's best keyboard",
                                addedAt: Date().addingTimeInterval(60))
        store.articlesByFeed[feed.id] = [fresh]
        _ = store.articles(for: .topic(UUID()))
        store.rebuildRuleEffects()
        XCTAssertTrue(store.article(for: fresh.id)?.isStarred ?? false)
    }

    // MARK: - Per-feed options

    func testFeedOptionsRoundTripAndDefaultElision() {
        let store = makeStore()
        let feed = makeFeed(name: "A")
        store.feeds.append(feed)
        XCTAssertEqual(store.feedOptions(for: feed), FeedStore.FeedOptions())

        var options = FeedStore.FeedOptions()
        options.openInWebView = true
        options.offlineEnabled = false
        store.setFeedOptions(options, for: feed)
        XCTAssertEqual(store.feedOptions(for: feed), options)

        // Resetting to all-defaults removes the entry entirely.
        store.setFeedOptions(FeedStore.FeedOptions(), for: feed)
        XCTAssertTrue(store.feedOptionsByURL.isEmpty)
    }

    // MARK: - Duplicates

    func testDuplicateScanMarksLaterCopiesAcrossFeeds() async throws {
        let store = makeStore()
        let feedA = makeFeed(name: "Wire A")
        let feedB = makeFeed(name: "Wire B")
        store.feeds.append(contentsOf: [feedA, feedB])
        let headline = "Breaking: markets tumble on surprise rate decision"
        let first = makeArticle(feedID: feedA.id, title: headline, publishedAt: Date().addingTimeInterval(-600))
        let copy = makeArticle(feedID: feedB.id, title: headline, publishedAt: Date().addingTimeInterval(-60))
        let unrelated = makeArticle(feedID: feedB.id, title: "Local bakery wins statewide award again")
        store.articlesByFeed[feedA.id] = [first]
        store.articlesByFeed[feedB.id] = [copy, unrelated]

        store.scheduleDuplicateScan()
        try await waitUntil { store.duplicateArticleIDs.contains(copy.id) }

        XCTAssertFalse(store.duplicateArticleIDs.contains(first.id))
        XCTAssertFalse(store.duplicateArticleIDs.contains(unrelated.id))

        // Aggregate list hides the copy; the carrying feed's own list keeps it.
        let all = store.articles(for: .list(FeedStore.allFeedsID))
        XCTAssertFalse(all.contains { $0.id == copy.id })
        XCTAssertTrue(all.contains { $0.id == first.id })
        let feedBList = store.articles(for: .feed(feedB.id))
        XCTAssertTrue(feedBList.contains { $0.id == copy.id })

        // Toggle off: the copy returns to aggregate lists.
        store.hideDuplicateStories = false
        let allWithDupes = store.articles(for: .list(FeedStore.allFeedsID))
        XCTAssertTrue(allWithDupes.contains { $0.id == copy.id })
    }

    func testShortTitlesNeverDedupe() async throws {
        let store = makeStore()
        let feedA = makeFeed(name: "A")
        let feedB = makeFeed(name: "B")
        store.feeds.append(contentsOf: [feedA, feedB])
        let one = makeArticle(feedID: feedA.id, title: "Open Thread")
        let two = makeArticle(feedID: feedB.id, title: "Open Thread")
        store.articlesByFeed[feedA.id] = [one]
        store.articlesByFeed[feedB.id] = [two]

        store.scheduleDuplicateScan()
        // Let the detached scan land, then confirm nothing was marked.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(store.duplicateArticleIDs.isEmpty)
    }

    // MARK: - Persistence

    func testRulesAndOptionsSurviveRelaunch() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilterRuleTests-persist-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)

        let rule = FilterRule(name: "Persisted", keywords: ["x"], action: .muffle)
        persistence.saveFilterRules([rule])
        persistence.saveFeedOptions(["https://example.com/feed.xml": FeedStore.FeedOptions(openInWebView: true)])
        persistence.saveRuleActionLedger([rule.id: [UUID()]])

        XCTAssertEqual(persistence.loadFilterRules(), [rule])
        XCTAssertEqual(persistence.loadFeedOptions()?.count, 1)
        XCTAssertEqual(persistence.loadRuleActionLedger()?[rule.id]?.count, 1)
    }
}
