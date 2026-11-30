import XCTest
@testable import NewsApp

final class WebsiteScraperTests: XCTestCase {
    private let base = URL(string: "https://example.com")!

    private let schemaListPage = """
    <html><head>
      <meta property="og:site_name" content="Example News">
      <meta property="og:description" content="News about examples">
      <script type="application/ld+json">
      {
        "@type": "ItemList",
        "itemListElement": [
          {"@type": "ListItem", "url": "https://example.com/s1", "name": "Schema Story One"},
          {"@type": "ListItem", "url": "https://example.com/s2", "name": "Schema Story Two"}
        ]
      }
      </script>
    </head><body></body></html>
    """

    private let semanticPage = """
    <html><body>
      <div class="story"><h2><a href="/a">Pattern Story Alpha</a></h2></div>
      <div class="story"><h2><a href="/b">Pattern Story Beta</a></h2></div>
      <div class="story"><h2><a href="/c">Pattern Story Gamma</a></h2></div>
    </body></html>
    """

    // MARK: - Detection

    func testDetectPrefersSchemaOrgOverMarkupHeuristics() throws {
        // A page with both structured data and repeating markup: JSON-LD wins
        // because its fields are declared, not guessed.
        let combined = schemaListPage.replacingOccurrences(
            of: "<body></body>",
            with: "<body>\(semanticPage)</body>"
        )
        let detection = try XCTUnwrap(WebsiteScraper.detect(inHTML: combined, baseURL: base))
        XCTAssertEqual(detection.config.mode, .schemaOrg)
        XCTAssertEqual(detection.articles.map(\.title), ["Schema Story One", "Schema Story Two"])
        XCTAssertEqual(detection.pageTitle, "Example News")
        XCTAssertEqual(detection.pageDescription, "News about examples")
    }

    func testDetectFallsBackToSemanticHTML() throws {
        let detection = try XCTUnwrap(WebsiteScraper.detect(inHTML: semanticPage, baseURL: base))
        XCTAssertEqual(detection.config.mode, .semanticHTML)
        XCTAssertEqual(detection.config.articleSelector, "div.story")
        XCTAssertEqual(detection.articles.count, 3)
    }

    func testDetectFallsBackToPlainHeadlineLinks() throws {
        let links = (1...10).map { index in
            "<a href=\"https://publisher\(index).example/story\">Breaking story number \(index) develops tonight...</a><br>"
        }.joined()
        let page = "<html><head><title>Wire Page</title></head><body>\(links)</body></html>"

        let detection = try XCTUnwrap(WebsiteScraper.detect(inHTML: page, baseURL: base))

        XCTAssertEqual(detection.config.mode, .linkedHeadlines)
        XCTAssertEqual(detection.articles.count, 10)
        XCTAssertEqual(detection.articles.first?.title, "Breaking story number 1 develops tonight...")
    }

    func testLinkedHeadlineFallbackRejectsMastheadsDirectoriesAndUntrustedImages() throws {
        let stories = (1...8).map { index in
            "<a href=\"https://publisher.example/news/story-\(index)\"><img src=\"/logo.png\">Breaking report number \(index) develops tonight...</a><br>"
        }.joined()
        let page = """
        <html><body>
          <a href="https://www.example.com/">ANDROID...</a>
          \(stories)
          <a href="https://publisher-directory.example/">WORLD NEWSPAPERS PAGE ONES</a>
          <a href="https://ads.example/advertise">BE SEEN! RUN ADS ON EXAMPLE...</a>
        </body></html>
        """

        let detection = try XCTUnwrap(WebsiteScraper.detect(inHTML: page, baseURL: base))

        XCTAssertEqual(detection.config.mode, .linkedHeadlines)
        XCTAssertEqual(detection.articles.count, 8)
        XCTAssertTrue(detection.articles.allSatisfy { $0.imageURL == nil })
        XCTAssertFalse(detection.articles.contains { $0.title.contains("ANDROID") })
        XCTAssertFalse(detection.articles.contains { $0.title.contains("RUN ADS") })
    }

    func testDetectsMicroformatsFeedBeforeGenericHTML() throws {
        let entries = (1...3).map { index in
            """
            <article class="h-entry">
              <h2 class="p-name"><a class="u-url" href="/post/\(index)">Microformat story \(index)</a></h2>
              <time class="dt-published" datetime="2026-08-2\(index)"></time>
            </article>
            """
        }.joined()
        let page = "<html><body><main class=\"h-feed\">\(entries)</main></body></html>"

        let detection = try XCTUnwrap(WebsiteScraper.detect(inHTML: page, baseURL: base))

        XCTAssertEqual(detection.config.mode, .semanticHTML)
        XCTAssertEqual(detection.config.articleSelector, ".h-entry, .hentry")
        XCTAssertEqual(detection.config.linkSelector, "a.u-url[href], a[rel=bookmark][href], .p-name a[href], .entry-title a[href]")
        XCTAssertEqual(detection.articles.map(\.title), [
            "Microformat story 1", "Microformat story 2", "Microformat story 3"
        ])
    }

    func testPlainNavigationLinksDoNotBecomeAFeed() {
        let links = (1...12).map { index in
            "<a href=\"/section/\(index)\">Section directory \(index)</a>"
        }.joined()
        let page = "<html><body><header>\(links)</header><p>Welcome.</p></body></html>"

        XCTAssertNil(WebsiteScraper.detect(inHTML: page, baseURL: base))
    }

    func testDetectReturnsNilForSingleArticlePage() {
        // One JSON-LD Article means "this page is an article", not a listing;
        // it must not become a feed that can never update.
        let page = """
        <html><head><script type="application/ld+json">
        {"@type": "NewsArticle", "headline": "Lone Story", "url": "https://example.com/lone"}
        </script></head><body><p>Body text.</p></body></html>
        """
        XCTAssertNil(WebsiteScraper.detect(inHTML: page, baseURL: base))
    }

    // MARK: - Extraction with stored config

    func testExtractReusesStoredSelector() {
        let config = ScrapedFeedConfig(mode: .semanticHTML, articleSelector: "div.story", autoDetected: true)
        let (articles, updatedConfig) = WebsiteScraper.extract(config: config, html: semanticPage, baseURL: base)
        XCTAssertEqual(articles.count, 3)
        XCTAssertNil(updatedConfig)
    }

    func testExtractReusesLinkedHeadlineMode() {
        let links = (1...9).map { index in
            "<a href=\"/story/\(index)\">A substantial linked headline number \(index)...</a>"
        }.joined()
        let page = "<html><body>\(links)</body></html>"
        let config = ScrapedFeedConfig(mode: .linkedHeadlines, autoDetected: true)

        let (articles, updatedConfig) = WebsiteScraper.extract(config: config, html: page, baseURL: base)

        XCTAssertEqual(articles.count, 9)
        XCTAssertNil(updatedConfig)
    }

    func testLinkedHeadlineRefreshPrunesPreviouslySavedChromeButKeepsBookmarks() {
        let feed = Feed(
            name: "Link Page",
            feedURL: base,
            sourceKind: .scraped,
            scrapedConfig: ScrapedFeedConfig(mode: .linkedHeadlines)
        )
        let bad = Article(
            feedID: feed.id,
            externalID: "https://www.example.com/",
            title: "ANDROID...",
            link: URL(string: "https://www.example.com/")
        )
        var bookmarkedBad = bad
        bookmarkedBad.id = UUID()
        bookmarkedBad.externalID = "https://www.example.com/#saved"
        bookmarkedBad.isStarred = true
        let entry = FeedEntry(
            externalID: "https://publisher.example/story/1",
            title: "A substantial real headline appears here...",
            link: "https://publisher.example/story/1"
        )

        let merged = FeedStore.mergeEntries(entries: [entry], existing: [bad, bookmarkedBad], feed: feed)

        XCTAssertFalse(merged.articles.contains { $0.id == bad.id })
        XCTAssertTrue(merged.articles.contains { $0.id == bookmarkedBad.id })
        XCTAssertTrue(merged.prunedArticleIDs.contains(bad.id))
    }

    func testExtractRedetectsWhenAutoDetectedSelectorGoesStale() throws {
        // The site redesigned: the stored selector matches nothing, but the
        // new markup is still detectable.
        let config = ScrapedFeedConfig(mode: .semanticHTML, articleSelector: "div.old-layout", autoDetected: true)
        let (articles, updatedConfig) = WebsiteScraper.extract(config: config, html: semanticPage, baseURL: base)
        XCTAssertEqual(articles.count, 3)
        let newConfig = try XCTUnwrap(updatedConfig)
        XCTAssertEqual(newConfig.articleSelector, "div.story")
    }

    func testExtractNeverRewritesCustomConfig() {
        let config = ScrapedFeedConfig(mode: .custom, articleSelector: "div.user-chosen", autoDetected: false)
        let (articles, updatedConfig) = WebsiteScraper.extract(config: config, html: semanticPage, baseURL: base)
        XCTAssertTrue(articles.isEmpty)
        XCTAssertNil(updatedConfig)
    }

    func testExtractWithNilConfigRunsDetection() throws {
        let (articles, updatedConfig) = WebsiteScraper.extract(config: nil, html: semanticPage, baseURL: base)
        XCTAssertEqual(articles.count, 3)
        XCTAssertEqual(try XCTUnwrap(updatedConfig).mode, .semanticHTML)
    }

    // MARK: - Refresh

    func testRefreshProducesEntriesKeyedByURL() async throws {
        let html = schemaListPage
        let scraper = WebsiteScraper(htmlLoader: { _ in html })
        let config = ScrapedFeedConfig(mode: .schemaOrg, autoDetected: true)

        let result = try await scraper.refresh(config: config, siteURL: base)
        XCTAssertEqual(result.entries.count, 2)
        XCTAssertEqual(result.entries.first?.externalID, "https://example.com/s1")
        XCTAssertEqual(result.entries.first?.link, "https://example.com/s1")
        XCTAssertNil(result.updatedConfig)
    }

    func testRefreshThrowsWhenPageYieldsNothing() async {
        let scraper = WebsiteScraper(htmlLoader: { _ in "<html><body><p>Nothing here.</p></body></html>" })
        do {
            _ = try await scraper.refresh(config: nil, siteURL: base)
            XCTFail("Expected pageYieldedNoArticles")
        } catch {
            XCTAssertTrue(error is WebsiteScraper.ScrapeError)
        }
    }

    func testRefreshPropagatesLoaderFailure() async {
        let scraper = WebsiteScraper(htmlLoader: { _ in throw URLError(.timedOut) })
        do {
            _ = try await scraper.refresh(config: nil, siteURL: base)
            XCTFail("Expected the loader error to propagate")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
    }

    func testLiveDrudgeLinkPageQualityWhenOptedIn() async throws {
        guard ProcessInfo.processInfo.environment["NEWSAPP_LIVE_SCRAPE_TEST"] == "1" else {
            throw XCTSkip("Set NEWSAPP_LIVE_SCRAPE_TEST=1 for the live integration check")
        }
        let url = URL(string: "https://www.drudgereport.com/")!
        var request = URLRequest(url: url)
        request.setValue(BrowserUserAgent.desktop, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        let detection = try XCTUnwrap(WebsiteScraper.detect(
            inHTML: String(decoding: data, as: UTF8.self), baseURL: url
        ))

        XCTAssertEqual(detection.config.mode, .linkedHeadlines)
        XCTAssertGreaterThan(detection.articles.count, 20)
        XCTAssertFalse(detection.articles.contains { $0.title.uppercased().contains("ANDROID") })
        XCTAssertTrue(detection.articles.allSatisfy { $0.imageURL == nil })
    }

    // MARK: - Selector dry run (editor's Test button)

    func testSelectorDryRunReportsCountAndSampleTitles() async throws {
        let scraper = WebsiteScraper(htmlLoader: { [semanticPage] _ in semanticPage })
        let config = ScrapedFeedConfig(mode: .custom, articleSelector: "div.story", autoDetected: false)

        let result = try await scraper.testExtraction(config: config, siteURL: base)
        XCTAssertEqual(result.matchedCount, 3)
        XCTAssertEqual(result.sampleTitles, ["Pattern Story Alpha", "Pattern Story Beta", "Pattern Story Gamma"])
    }

    func testSelectorDryRunReturnsZeroMatchesInsteadOfThrowing() async throws {
        // Unlike refresh, a dry run must surface "matched nothing" as data —
        // that's exactly the answer the selector editor exists to show.
        let scraper = WebsiteScraper(htmlLoader: { [semanticPage] _ in semanticPage })
        let config = ScrapedFeedConfig(mode: .custom, articleSelector: "div.missing", autoDetected: false)

        let result = try await scraper.testExtraction(config: config, siteURL: base)
        XCTAssertEqual(result.matchedCount, 0)
        XCTAssertTrue(result.sampleTitles.isEmpty)
    }

    func testSelectorDryRunNeverSubstitutesRedetection() async throws {
        // A stale auto-detected config would normally be re-detected on
        // refresh; the dry run must instead report what THIS config matches.
        let scraper = WebsiteScraper(htmlLoader: { [semanticPage] _ in semanticPage })
        let config = ScrapedFeedConfig(mode: .semanticHTML, articleSelector: "div.old-layout", autoDetected: true)

        let result = try await scraper.testExtraction(config: config, siteURL: base)
        XCTAssertEqual(result.matchedCount, 0)
    }

    func testSelectorDryRunPropagatesLoaderFailure() async {
        let scraper = WebsiteScraper(htmlLoader: { _ in throw URLError(.timedOut) })
        let config = ScrapedFeedConfig(mode: .custom, articleSelector: "div.story", autoDetected: false)
        do {
            _ = try await scraper.testExtraction(config: config, siteURL: base)
            XCTFail("Expected the loader error to propagate")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
    }

    // MARK: - Re-scrape dedupe against existing articles

    func testRescrapeDoesNotDuplicateExistingArticles() async throws {
        let feed = Feed(
            name: "Example",
            feedURL: base,
            siteURL: base,
            sourceKind: .scraped,
            scrapedConfig: ScrapedFeedConfig(mode: .semanticHTML, articleSelector: "div.story", autoDetected: true)
        )
        let scraper = WebsiteScraper(htmlLoader: { [semanticPage] _ in semanticPage })

        let first = try await scraper.refresh(config: feed.scrapedConfig, siteURL: base)
        let initial = FeedStore.mergeEntries(entries: first.entries, existing: [], feed: feed).articles
        XCTAssertEqual(initial.count, 3)

        // Second scrape returns the same page plus one new story: only the
        // new story may be added, existing ones merge by URL.
        let updatedPage = semanticPage.replacingOccurrences(
            of: "</body>",
            with: "<div class=\"story\"><h2><a href=\"/d\">Pattern Story Delta</a></h2></div></body>"
        )
        let secondScraper = WebsiteScraper(htmlLoader: { _ in updatedPage })
        let second = try await secondScraper.refresh(config: feed.scrapedConfig, siteURL: base)
        let merged = FeedStore.mergeEntries(entries: second.entries, existing: initial, feed: feed).articles

        XCTAssertEqual(merged.count, 4)
        XCTAssertEqual(Set(merged.map(\.externalID)).count, 4)
        // Read state on the surviving articles is untouched by the re-merge.
        let originalIDs = Set(initial.map(\.id))
        XCTAssertEqual(merged.filter { originalIDs.contains($0.id) }.count, 3)
    }
}
