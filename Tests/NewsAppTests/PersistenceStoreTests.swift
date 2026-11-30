import XCTest
@testable import NewsApp

final class PersistenceStoreTests: XCTestCase {
    func testPerFeedSaveDoesNotRewriteOrDropOtherFeeds() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = PersistenceStore(baseURL: directory)
        let firstFeedID = UUID()
        let secondFeedID = UUID()
        var first = Article(feedID: firstFeedID, externalID: "first", title: "First")
        let second = Article(feedID: secondFeedID, externalID: "second", title: "Second")

        store.saveArticles([first, second])
        first.isRead = true
        store.saveArticles([first], for: firstFeedID)

        // loadArticles returns the slim models plus any legacy inline payloads.
        let loadedOptional = await store.loadArticles()
        let loaded = try XCTUnwrap(loadedOptional).articles
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded.first(where: { $0.id == first.id })?.isRead, true)
        XCTAssertEqual(loaded.first(where: { $0.id == second.id })?.title, "Second")
    }

    func testFailedShardWritesPreserveLegacyMonolith() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Seed a legacy monolith that is the only copy of the library.
        let store = PersistenceStore(baseURL: directory)
        let article = Article(feedID: UUID(), externalID: "only-copy", title: "Only Copy")
        let monolithURL = directory.appendingPathComponent("articles.json")
        try JSONEncoder().encode([article]).write(to: monolithURL)

        // A file squatting on the shard directory's path makes every shard
        // write fail — a stand-in for a full disk or a sandbox denial.
        let shardsURL = directory.appendingPathComponent("articles")
        try Data("not a directory".utf8).write(to: shardsURL)

        store.saveArticles([article])

        // The checkpoint could not verify a single shard write, so the
        // monolith must survive and the corpus must still load from it.
        XCTAssertTrue(FileManager.default.fileExists(atPath: monolithURL.path))
        let loadedOptional = await store.loadArticles()
        let loaded = try XCTUnwrap(loadedOptional)
        XCTAssertEqual(loaded.articles.map(\.id), [article.id])
    }

    func testCorruptShardSurfacesLoadFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = PersistenceStore(baseURL: directory)
        let good = Article(feedID: UUID(), externalID: "good", title: "Good")
        store.saveArticles([good])

        var loadedOptional = await store.loadArticles()
        var loaded = try XCTUnwrap(loadedOptional)
        XCTAssertFalse(loaded.hadLoadFailures)

        // One corrupt shard must not masquerade as an empty feed: the flag
        // is what stops the launch orphan sweep from deleting the unreadable
        // articles' content files.
        let corruptURL = directory
            .appendingPathComponent("articles", isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString).json")
        try Data("{corrupt".utf8).write(to: corruptURL)

        loadedOptional = await store.loadArticles()
        loaded = try XCTUnwrap(loadedOptional)
        XCTAssertTrue(loaded.hadLoadFailures)
        XCTAssertEqual(loaded.articles.map(\.id), [good.id])
    }

    func testFeedRoundTripsAllMetadataAndScrapedConfig() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = PersistenceStore(baseURL: directory)
        let scrapedConfig = ScrapedFeedConfig(
            mode: .semanticHTML,
            articleSelector: "div.story",
            titleSelector: "h2",
            linkSelector: "a.permalink",
            dateSelector: "time",
            autoDetected: true
        )
        let feed = Feed(
            name: "Example",
            feedURL: URL(string: "https://example.com")!,
            siteURL: URL(string: "https://example.com")!,
            categories: ["News"],
            sourceKind: .scraped,
            scrapedConfig: scrapedConfig,
            iconURL: URL(string: "https://example.com/icon.png"),
            feedDescription: "All the example news",
            language: "en-us",
            ttlMinutes: 60
        )

        store.saveFeeds([feed])
        let loaded = try XCTUnwrap(store.loadFeeds())

        XCTAssertEqual(loaded.count, 1)
        let restored = try XCTUnwrap(loaded.first)
        XCTAssertEqual(restored, feed)
        XCTAssertEqual(restored.sourceKind, .scraped)
        XCTAssertEqual(restored.scrapedConfig, scrapedConfig)
        XCTAssertEqual(restored.iconURL?.absoluteString, "https://example.com/icon.png")
        XCTAssertEqual(restored.feedDescription, "All the example news")
        XCTAssertEqual(restored.language, "en-us")
        XCTAssertEqual(restored.ttlMinutes, 60)
    }

    func testDecodesFeedsSavedBeforeMetadataFieldsExisted() throws {
        // Shape of a feeds.json entry written by an older release: no
        // scrapedConfig/feedDescription/language/ttlMinutes, legacy single
        // `category`, and no sourceKind.
        let legacyJSON = """
        [{
          "id": "11111111-2222-3333-4444-555555555555",
          "name": "Old Feed",
          "feedURL": "https://legacy.example.com/rss.xml",
          "category": "Tech",
          "failureCount": 2
        }]
        """

        let feeds = try JSONDecoder().decode([Feed].self, from: Data(legacyJSON.utf8))
        let feed = try XCTUnwrap(feeds.first)

        XCTAssertEqual(feed.name, "Old Feed")
        XCTAssertEqual(feed.categories, ["Tech"])
        XCTAssertEqual(feed.sourceKind, .rss)
        XCTAssertTrue(feed.isEnabled)
        XCTAssertEqual(feed.failureCount, 2)
        XCTAssertNil(feed.scrapedConfig)
        XCTAssertNil(feed.iconURL)
        XCTAssertNil(feed.feedDescription)
        XCTAssertNil(feed.language)
        XCTAssertNil(feed.ttlMinutes)
    }

    func testUnknownScrapedConfigModeDegradesToNilInsteadOfFailing() throws {
        // A config written by a future build with a mode this build doesn't
        // know must not take the whole feed list down with it.
        let futureJSON = """
        [{
          "id": "11111111-2222-3333-4444-555555555555",
          "name": "Future Feed",
          "feedURL": "https://example.com",
          "categories": [],
          "sourceKind": "scraped",
          "scrapedConfig": { "mode": "quantum", "autoDetected": true },
          "isEnabled": true,
          "failureCount": 0
        }]
        """

        let feeds = try JSONDecoder().decode([Feed].self, from: Data(futureJSON.utf8))
        let feed = try XCTUnwrap(feeds.first)
        XCTAssertEqual(feed.sourceKind, .scraped)
        XCTAssertNil(feed.scrapedConfig)
    }

    func testEmptyFeedShardRemovesOnlyThatFeed() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = PersistenceStore(baseURL: directory)
        let firstFeedID = UUID()
        let secondFeedID = UUID()
        let first = Article(feedID: firstFeedID, externalID: "first", title: "First")
        let second = Article(feedID: secondFeedID, externalID: "second", title: "Second")
        store.saveArticles([first, second])

        store.saveArticles([], for: firstFeedID)

        let loadedOptional = await store.loadArticles()
        let loaded = try XCTUnwrap(loadedOptional).articles
        XCTAssertEqual(loaded.map(\.id), [second.id])
    }

    /// The parallel shard decode must load every shard and still let shard
    /// contents override the legacy monolith by stable ID.
    func testParallelShardDecodeRoundTripsManyFeedsAndOverridesLegacy() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = PersistenceStore(baseURL: directory)

        // A legacy monolith entry that a shard later supersedes.
        var monolithArticle = Article(feedID: UUID(), externalID: "legacy", title: "Legacy Title")
        let legacyData = try JSONEncoder().encode([monolithArticle])
        try legacyData.write(to: directory.appendingPathComponent("articles.json"))

        // Enough shards to exercise real fan-out.
        var expectedByID: [UUID: Article] = [:]
        for feedIndex in 0..<24 {
            var shardArticles: [Article] = []
            let feedID = UUID()
            for articleIndex in 0..<20 {
                let article = Article(
                    feedID: feedID,
                    externalID: "feed\(feedIndex)-article\(articleIndex)",
                    title: "Feed \(feedIndex) Article \(articleIndex)"
                )
                shardArticles.append(article)
                expectedByID[article.id] = article
            }
            store.saveArticles(shardArticles, for: feedID)
        }
        // Shard copy of the monolith article carries newer state.
        monolithArticle.isRead = true
        monolithArticle.title = "Sharded Title"
        store.saveArticles([monolithArticle], for: monolithArticle.feedID)
        expectedByID[monolithArticle.id] = monolithArticle

        let loadedOptional = await store.loadArticles()
        let loaded = try XCTUnwrap(loadedOptional).articles

        XCTAssertEqual(loaded.count, expectedByID.count)
        for article in loaded {
            let expected = try XCTUnwrap(expectedByID[article.id])
            XCTAssertEqual(article.title, expected.title)
            XCTAssertEqual(article.isRead, expected.isRead)
            XCTAssertEqual(article.externalID, expected.externalID)
        }
    }

    /// When a session's load couldn't read a shard, a full checkpoint must
    /// not prune "stale" files — the unreadable shard's file is the only
    /// copy of that feed's articles.
    func testCheckpointWithoutPruningKeepsUnrepresentedShards() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = PersistenceStore(baseURL: directory)
        let survivingFeed = UUID()
        let unrepresentedFeed = UUID()
        let inMemory = Article(feedID: survivingFeed, externalID: "in-memory", title: "In Memory")
        let onDiskOnly = Article(feedID: unrepresentedFeed, externalID: "disk-only", title: "Disk Only")
        store.saveArticles([inMemory, onDiskOnly])

        // Checkpoint a corpus that's missing the second feed (its shard
        // "failed to load" this session).
        store.saveArticles([inMemory], pruneStaleShards: false)
        let afterSafeCheckpoint = await store.loadArticles()
        var loaded = try XCTUnwrap(afterSafeCheckpoint).articles
        XCTAssertTrue(loaded.contains { $0.id == onDiskOnly.id },
                      "pruneStaleShards: false must keep the unrepresented feed's shard")

        // The default (pruning) checkpoint removes it — the behavior the
        // load-failure gate exists to suppress.
        store.saveArticles([inMemory])
        let afterPruningCheckpoint = await store.loadArticles()
        loaded = try XCTUnwrap(afterPruningCheckpoint).articles
        XCTAssertFalse(loaded.contains { $0.id == onDiskOnly.id })
    }
}
