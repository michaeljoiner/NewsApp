import XCTest
@testable import NewsApp

/// Covers the one-time offload of inline article bodies into the content
/// store: tolerant decode of old-format shards (including the legacy
/// articles.json monolith path), the FeedStore launch migration and its
/// idempotency, content deletion on retention/feed removal, the topic
/// scanner's store-backed body matching, and the reader pipeline over an
/// injected content fixture. All offline against temp directories.
@MainActor
final class ContentMigrationTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppMigrationTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeStore(in directory: URL) -> FeedStore {
        FeedStore(
            persistence: PersistenceStore(baseURL: directory),
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true))
        )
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
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// One article in the exact shape a pre-offload release persisted: body
    /// payloads inline, no has-flags. addedAt uses the default Date coding
    /// (seconds since reference date), matching old archives.
    private func legacyArticleJSON(
        id: UUID, feedID: UUID, contentHTML: String? = nil,
        contentText: String? = nil, readerHTML: String? = nil
    ) -> String {
        var fields = [
            "\"id\": \"\(id.uuidString)\"",
            "\"feedID\": \"\(feedID.uuidString)\"",
            "\"externalID\": \"legacy-\(id.uuidString)\"",
            "\"title\": \"Legacy Story\"",
            "\"isRead\": false",
            "\"isStarred\": false",
            "\"addedAt\": 700000000.0"
        ]
        if let contentHTML { fields.append("\"contentHTML\": \"\(contentHTML)\"") }
        if let contentText { fields.append("\"contentText\": \"\(contentText)\"") }
        if let readerHTML { fields.append("\"readerHTML\": \"\(readerHTML)\"") }
        return "{\(fields.joined(separator: ", "))}"
    }

    // MARK: - Tolerant decode of old formats

    func testLoadArticlesLiftsInlinePayloadsFromOldShard() async throws {
        let directory = makeDirectory()
        let persistence = PersistenceStore(baseURL: directory)
        let feedID = UUID()
        let articleID = UUID()
        let shardJSON = "[\(legacyArticleJSON(id: articleID, feedID: feedID, contentHTML: "<p>old body</p>", contentText: "old text", readerHTML: "<p>old reader</p>"))]"
        let shardsDirectory = directory.appendingPathComponent("articles", isDirectory: true)
        try FileManager.default.createDirectory(at: shardsDirectory, withIntermediateDirectories: true)
        try Data(shardJSON.utf8).write(to: shardsDirectory.appendingPathComponent("\(feedID.uuidString).json"))

        let loadedOptional = await persistence.loadArticles()
        let loaded = try XCTUnwrap(loadedOptional)
        let article = try XCTUnwrap(loaded.articles.first)

        XCTAssertEqual(article.id, articleID)
        XCTAssertTrue(article.hasContentHTML)
        XCTAssertTrue(article.hasContentText)
        XCTAssertTrue(article.hasReaderHTML)
        let content = try XCTUnwrap(loaded.legacyContent[articleID])
        XCTAssertEqual(content.contentHTML, "<p>old body</p>")
        XCTAssertEqual(content.contentText, "old text")
        XCTAssertEqual(content.readerHTML, "<p>old reader</p>")
    }

    func testLegacyMonolithDecodesThroughSameTolerantPath() async throws {
        let directory = makeDirectory()
        let persistence = PersistenceStore(baseURL: directory)
        let articleID = UUID()
        let json = "[\(legacyArticleJSON(id: articleID, feedID: UUID(), contentText: "monolith text"))]"
        try Data(json.utf8).write(to: directory.appendingPathComponent("articles.json"))

        let loadedOptional = await persistence.loadArticles()
        let loaded = try XCTUnwrap(loadedOptional)
        XCTAssertEqual(loaded.articles.first?.hasContentText, true)
        XCTAssertEqual(loaded.legacyContent[articleID]?.contentText, "monolith text")
    }

    func testLegacyMarketPayloadStaysResidentInsteadOfOffloading() async throws {
        // Prediction-market articles smuggled gauge JSON through contentHTML;
        // that must land in the resident sourceData field, not the store.
        let directory = makeDirectory()
        let persistence = PersistenceStore(baseURL: directory)
        let feedID = UUID()
        let articleID = UUID()
        let payload = "POLYMARKET_DATA:{\\\"eventID\\\": \\\"e1\\\", \\\"probability\\\": 0.5, \\\"volume24hr\\\": 0, \\\"totalVolume\\\": 0, \\\"outcomes\\\": [], \\\"prices\\\": [], \\\"commentCount\\\": 0, \\\"isMultiOutcome\\\": false}"
        let shardJSON = "[\(legacyArticleJSON(id: articleID, feedID: feedID, contentHTML: payload))]"
        let shardsDirectory = directory.appendingPathComponent("articles", isDirectory: true)
        try FileManager.default.createDirectory(at: shardsDirectory, withIntermediateDirectories: true)
        try Data(shardJSON.utf8).write(to: shardsDirectory.appendingPathComponent("\(feedID.uuidString).json"))

        let loadedOptional = await persistence.loadArticles()
        let loaded = try XCTUnwrap(loadedOptional)
        let article = try XCTUnwrap(loaded.articles.first)

        XCTAssertTrue(article.isPolymarketArticle)
        XCTAssertEqual(article.polymarketData?.eventID, "e1")
        XCTAssertFalse(article.hasContentHTML)
        XCTAssertNil(loaded.legacyContent[articleID], "Market metadata must not be offloaded")
    }

    // MARK: - Launch migration (idempotent)

    func testLaunchMigrationWritesContentFilesAndSlimsShards() async throws {
        let directory = makeDirectory()
        let feedID = UUID()
        let articleID = UUID()
        let shardsDirectory = directory.appendingPathComponent("articles", isDirectory: true)
        let shardURL = shardsDirectory.appendingPathComponent("\(feedID.uuidString).json")
        try FileManager.default.createDirectory(at: shardsDirectory, withIntermediateDirectories: true)
        let shardJSON = "[\(legacyArticleJSON(id: articleID, feedID: feedID, contentHTML: "<p>migrate me</p>", contentText: "migrate text"))]"
        try Data(shardJSON.utf8).write(to: shardURL)
        // The feed must exist so the launch retention pass doesn't matter here.
        let feed = Feed(id: feedID, name: "Legacy Feed", feedURL: URL(string: "https://example.com/rss")!)
        PersistenceStore(baseURL: directory).saveFeeds([feed])

        let store = makeStore(in: directory)
        store.loadIfNeeded()
        try await waitUntil { store.articlesByFeed[feedID]?.isEmpty == false }

        // Payload is in the content store (the write completes before the
        // model goes live, so this read cannot race the migration)...
        let migrated = await store.contentStore.content(for: articleID)
        XCTAssertEqual(migrated?.contentHTML, "<p>migrate me</p>")
        XCTAssertEqual(migrated?.contentText, "migrate text")

        // ...and the full checkpoint rewrites the shard without payloads.
        try await waitUntil {
            guard let data = try? Data(contentsOf: shardURL),
                  let raw = String(data: data, encoding: .utf8) else { return false }
            return !raw.contains("migrate me") && raw.contains("hasContentHTML")
        }
        let slimmedOptional = await PersistenceStore(baseURL: directory).loadArticles()
        let slimmed = try XCTUnwrap(slimmedOptional)
        XCTAssertTrue(slimmed.legacyContent.isEmpty, "Slim shards carry no inline payloads")
        XCTAssertEqual(slimmed.articles.first?.hasContentText, true)

        // Idempotency: a second launch over the migrated state (fresh stores,
        // same directories) finds nothing to migrate and leaves content intact.
        let secondStore = makeStore(in: directory)
        secondStore.loadIfNeeded()
        try await waitUntil { secondStore.articlesByFeed[feedID]?.isEmpty == false }
        let stillThere = await secondStore.contentStore.content(for: articleID)
        XCTAssertEqual(stillThere?.contentText, "migrate text")
        XCTAssertEqual(secondStore.article(for: articleID)?.hasContentText, true)
    }

    // MARK: - Deletion hygiene

    func testDeleteFeedRemovesItsContentFiles() async throws {
        let directory = makeDirectory()
        let store = makeStore(in: directory)
        let feed = Feed(name: "Doomed", feedURL: URL(string: "https://doomed.example.com/rss")!)
        let keeperFeed = Feed(name: "Keeper", feedURL: URL(string: "https://keeper.example.com/rss")!)
        let doomedArticle = Article(feedID: feed.id, externalID: "a", title: "Doomed", hasContentText: true)
        let keeperArticle = Article(feedID: keeperFeed.id, externalID: "b", title: "Keeper", hasContentText: true)
        await store.contentStore.save(ArticleContent(contentText: "doomed body"), for: doomedArticle.id)
        await store.contentStore.save(ArticleContent(contentText: "keeper body"), for: keeperArticle.id)
        store.feeds = [feed, keeperFeed]
        store.articlesByFeed = [feed.id: [doomedArticle], keeperFeed.id: [keeperArticle]]

        store.deleteFeed(id: feed.id)

        // The delete rides the coalesced content flush; the overlay hides it
        // immediately, the file follows.
        let hidden = await store.articleContent(for: doomedArticle.id)
        XCTAssertNil(hidden)
        let contentDirectory = directory.appendingPathComponent("content", isDirectory: true)
        let doomedFile = contentDirectory.appendingPathComponent("\(doomedArticle.id.uuidString).json")
        try await waitUntil { !FileManager.default.fileExists(atPath: doomedFile.path) }
        let kept = await store.articleContent(for: keeperArticle.id)
        XCTAssertEqual(kept?.contentText, "keeper body")
    }

    func testRetentionCleanupRemovesContentOfPrunedArticles() async throws {
        let directory = makeDirectory()
        let store = makeStore(in: directory)
        let feedID = UUID()
        var articles: [Article] = []
        // Fill past the retention floor with fresh stories, then one stale
        // unstarred story past the cutoff whose body must be deleted with it.
        for index in 0..<10 {
            articles.append(Article(
                feedID: feedID, externalID: "fresh-\(index)", title: "Fresh \(index)",
                publishedAt: Date().addingTimeInterval(-Double(index) * 3600)
            ))
        }
        let stale = Article(
            feedID: feedID, externalID: "stale", title: "Stale",
            hasContentText: true,
            publishedAt: Date().addingTimeInterval(-90 * 86_400)
        )
        articles.append(stale)
        await store.contentStore.save(ArticleContent(contentText: "stale body"), for: stale.id)
        store.articlesByFeed = [feedID: articles]

        store.cleanupOldArticles(retentionDays: 30)

        try await waitUntil { store.articlesByFeed[feedID]?.count == 10 }
        let contentFile = directory
            .appendingPathComponent("content", isDirectory: true)
            .appendingPathComponent("\(stale.id.uuidString).json")
        try await waitUntil { !FileManager.default.fileExists(atPath: contentFile.path) }
    }

    // MARK: - Reader pipeline over the store

    func testUpdateArticlePayloadIsReadableBeforeFlushAndPersists() async throws {
        let directory = makeDirectory()
        let store = makeStore(in: directory)
        let feedID = UUID()
        let article = Article(feedID: feedID, externalID: "a", title: "Story")
        store.articlesByFeed = [feedID: [article]]

        store.updateArticle(
            articleID: article.id,
            contentText: "extracted text",
            imageURL: nil,
            readerHTML: "<p>reader body</p>"
        )

        // Flags flip in the same turn as staging, and the staged payload is
        // readable through the overlay before any file lands.
        XCTAssertEqual(store.article(for: article.id)?.hasContentText, true)
        XCTAssertEqual(store.article(for: article.id)?.hasReaderHTML, true)
        let immediate = await store.articleContent(for: article.id)
        XCTAssertEqual(immediate?.contentText, "extracted text")
        XCTAssertEqual(immediate?.readerHTML, "<p>reader body</p>")

        // And the coalesced flush lands it on disk.
        let contentFile = directory
            .appendingPathComponent("content", isDirectory: true)
            .appendingPathComponent("\(article.id.uuidString).json")
        try await waitUntil { FileManager.default.fileExists(atPath: contentFile.path) }
        let persisted = await store.contentStore.content(for: article.id)
        XCTAssertEqual(persisted?.contentText, "extracted text")
    }

    // MARK: - Topic scanning over stored bodies

    func testTopicBodyMatchingReadsStoredText() async throws {
        let directory = makeDirectory()
        let store = makeStore(in: directory)
        let feedID = UUID()
        let matching = Article(feedID: feedID, externalID: "m", title: "Plain headline", hasContentText: true)
        let other = Article(feedID: feedID, externalID: "o", title: "Other headline", hasContentText: true)
        await store.contentStore.save(ArticleContent(contentText: "story about quantum computing"), for: matching.id)
        await store.contentStore.save(ArticleContent(contentText: "story about gardening"), for: other.id)
        store.articlesByFeed = [feedID: [matching, other]]

        // Draft preview counts must see the offloaded bodies.
        let draft = Topic(name: "Quantum", keywords: ["quantum"], matchScope: .headlineAndBody)
        let count = await store.matchCount(for: draft)
        XCTAssertEqual(count, 1)

        // And a saved topic's membership must converge on the same result via
        // the async scan (stored bodies force the background path).
        store.addTopic(draft)
        try await waitUntil { store.articlesForTopic(draft.id).map(\.id) == [matching.id] }

        // Headline-only scope ignores bodies entirely.
        let headlineOnly = Topic(name: "Quantum", keywords: ["quantum"], matchScope: .headline)
        let headlineCount = await store.matchCount(for: headlineOnly)
        XCTAssertEqual(headlineCount, 0)
    }
}
