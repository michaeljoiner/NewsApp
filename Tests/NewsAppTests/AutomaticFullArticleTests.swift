import XCTest
@testable import NewsApp

@MainActor
final class AutomaticFullArticleTests: XCTestCase {
    func testDisabledExtractionKeepsFeedBodyWithoutEscalating() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let content = ArticleContentStore(directory: root.appendingPathComponent("content"))
        let store = FeedStore(persistence: PersistenceStore(baseURL: root), contentStore: content,
                              automaticFullArticles: { false })
        let feed = Feed(name: "Feed", feedURL: URL(string: "https://example.invalid/feed")!)
        let article = Article(feedID: feed.id, externalID: "brief", title: "Brief",
                              hasContentHTML: true, link: URL(string: "https://example.invalid/story")!)
        let saved = await content.save(ArticleContent(contentHTML: "<p>A short feed-provided story.</p>"), for: article.id)
        XCTAssertTrue(saved)
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]
        await store.ensureFullContent(for: article.id)
        let result = await store.articleContent(for: article.id)
        XCTAssertEqual(result?.contentText, "A short feed-provided story.")
        XCTAssertNil(store.article(for: article.id)?.fullExtractionExhausted)
        XCTAssertNotEqual(store.article(for: article.id)?.forceWebView, true)
    }

    func testDisabledExtractionDoesNotMarkSummaryOnlyStoryAsFailed() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FeedStore(persistence: PersistenceStore(baseURL: root),
                              contentStore: ArticleContentStore(directory: root.appendingPathComponent("content")),
                              automaticFullArticles: { false })
        let feed = Feed(name: "Feed", feedURL: URL(string: "https://example.invalid/feed")!)
        let article = Article(feedID: feed.id, externalID: "summary", title: "Summary",
                              summary: "Available from the feed.", link: URL(string: "https://example.invalid/story")!)
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]
        await store.ensureFullContent(for: article.id)
        XCTAssertFalse(store.article(for: article.id)?.hasContentText ?? true)
        XCTAssertNil(store.article(for: article.id)?.fullExtractionExhausted)
        XCTAssertEqual(store.article(for: article.id)?.summary, article.summary)
    }
}
