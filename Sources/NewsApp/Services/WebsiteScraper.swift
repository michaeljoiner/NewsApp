import Foundation

/// Turns a plain web page into a synthetic feed: detects an article listing
/// (JSON-LD first, then repeating-markup heuristics), remembers how it was
/// found, and re-applies that strategy on refresh. Detection is pure and
/// offline-testable; only `refresh(config:siteURL:)` touches the network.
final class WebsiteScraper: Sendable {
    /// Injected page loader so tests run against fixture HTML. Throws map to
    /// feed fetch failures upstream (failure counting, backoff).
    typealias HTMLLoader = @Sendable (URL) async throws -> String

    /// Everything discovery learned about a scrapable page, enough to build
    /// the Feed and its first batch of articles without a second fetch.
    struct Detection: Sendable {
        var config: ScrapedFeedConfig
        var articles: [ScrapedArticle]
        var pageTitle: String?
        var pageDescription: String?
    }

    /// Result of re-scraping on refresh. `updatedConfig` is set when the
    /// stored selectors went stale and auto-detection found a replacement,
    /// so the store can persist the new strategy.
    struct RefreshResult: Sendable {
        var entries: [FeedEntry]
        var updatedConfig: ScrapedFeedConfig?
    }

    /// What a dry run of a draft config yielded: enough for an editor to
    /// show "would this work?" without touching the feed's stored state.
    struct SelectorTestResult: Sendable {
        var matchedCount: Int
        /// The first few extracted titles, so the user can confirm the
        /// selectors grabbed stories and not navigation chrome.
        var sampleTitles: [String]
    }

    enum ScrapeError: Error {
        case pageYieldedNoArticles
    }

    /// Bytes of page HTML kept for parsing. Matches the parser's own cap so
    /// oversized pages degrade to truncation instead of memory spikes.
    static let maxHTMLBytes = SwiftSoupSafety.maxParseBytes
    /// A schema.org listing needs at least this many articles to count as a
    /// list; a single Article object just means "this page is one article".
    static let minimumSchemaArticles = 2
    /// A previously working selector matching fewer stories than this is
    /// treated as stale and re-detected (auto-detected configs only).
    static let staleSelectorThreshold = 2

    private let loadHTML: HTMLLoader
    private let allowsHydratedFallback: Bool

    init(htmlLoader: HTMLLoader? = nil) {
        if let htmlLoader {
            loadHTML = htmlLoader
            allowsHydratedFallback = false
        } else {
            allowsHydratedFallback = true
            let session: URLSession = {
                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 15
                config.timeoutIntervalForResource = 30
                return URLSession(configuration: config)
            }()
            loadHTML = { url in
                var request = URLRequest(url: url)
                request.setValue(BrowserUserAgent.desktop, forHTTPHeaderField: "User-Agent")
                request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw URLError(.badServerResponse)
                }
                return String(decoding: data.prefix(WebsiteScraper.maxHTMLBytes), as: UTF8.self)
            }
        }
    }

    // MARK: - Detection (pure)

    /// Analyze a page for an extractable article listing. Order matches
    /// reliability: JSON-LD names its fields outright, markup heuristics
    /// guess. Returns nil when the page doesn't yield enough distinct
    /// stories to be worth a synthetic feed — a one-article page or a nav
    /// menu must not become a feed that never updates.
    static func detect(inHTML html: String, baseURL: URL) -> Detection? {
        let og = OpenGraphExtractor.metadata(inHTML: html, baseURL: baseURL)
        let pageTitle = og?.siteName ?? og?.title
        let pageDescription = og?.description

        let schemaArticles = SchemaOrgExtractor.articles(inHTML: html, baseURL: baseURL)
        if schemaArticles.count >= minimumSchemaArticles {
            return Detection(
                config: ScrapedFeedConfig(mode: .schemaOrg, autoDetected: true),
                articles: schemaArticles,
                pageTitle: pageTitle,
                pageDescription: pageDescription
            )
        }

        if let semantic = SemanticHTMLExtractor.detect(inHTML: html, baseURL: baseURL) {
            return Detection(
                config: ScrapedFeedConfig(
                    mode: .semanticHTML,
                    articleSelector: semantic.articleSelector,
                    titleSelector: semantic.titleSelector,
                    linkSelector: semantic.linkSelector,
                    dateSelector: semantic.dateSelector,
                    autoDetected: true
                ),
                articles: semantic.articles,
                pageTitle: pageTitle,
                pageDescription: pageDescription
            )
        }

        let linkedHeadlines = LinkedHeadlineExtractor.articles(inHTML: html, baseURL: baseURL)
        if linkedHeadlines.count >= LinkedHeadlineExtractor.minimumArticleCount {
            return Detection(
                config: ScrapedFeedConfig(mode: .linkedHeadlines, autoDetected: true),
                articles: linkedHeadlines,
                pageTitle: pageTitle,
                pageDescription: pageDescription
            )
        }

        return nil
    }

    /// Apply a stored config to fresh HTML. Falls back to full re-detection
    /// when an auto-detected strategy stops matching — sites redesign, and a
    /// scraped feed that silently goes empty looks like the site went quiet.
    /// User-supplied (custom) selectors are never second-guessed.
    static func extract(
        config: ScrapedFeedConfig?,
        html: String,
        baseURL: URL
    ) -> (articles: [ScrapedArticle], updatedConfig: ScrapedFeedConfig?) {
        guard let config else {
            guard let detection = detect(inHTML: html, baseURL: baseURL) else { return ([], nil) }
            return (detection.articles, detection.config)
        }

        let articles: [ScrapedArticle]
        switch config.mode {
        case .schemaOrg:
            articles = SchemaOrgExtractor.articles(inHTML: html, baseURL: baseURL)
        case .linkedHeadlines:
            articles = LinkedHeadlineExtractor.articles(inHTML: html, baseURL: baseURL)
        case .semanticHTML, .custom:
            guard let selector = config.articleSelector else {
                articles = []
                break
            }
            articles = SemanticHTMLExtractor.articles(
                matching: selector,
                titleSelector: config.titleSelector,
                linkSelector: config.linkSelector,
                dateSelector: config.dateSelector,
                inHTML: html,
                baseURL: baseURL
            )
        }

        if articles.count < staleSelectorThreshold, config.autoDetected, config.mode != .custom {
            if let detection = detect(inHTML: html, baseURL: baseURL),
               detection.articles.count > articles.count {
                return (detection.articles, detection.config)
            }
        }
        return (articles, nil)
    }

    // MARK: - Refresh (network)

    /// Re-scrape a synthetic feed's page. URL-level dedupe against existing
    /// articles happens downstream in the store's merge, which is keyed on
    /// each entry's externalID (the article URL).
    func refresh(config: ScrapedFeedConfig?, siteURL: URL) async throws -> RefreshResult {
        let html = try await loadHTML(siteURL)
        var (articles, updatedConfig) = Self.extract(config: config, html: html, baseURL: siteURL)
        if articles.isEmpty, allowsHydratedFallback, config?.autoDetected != false,
           let hydrated = await HydratedPageLoader.shared.hydratedHTML(url: siteURL) {
            (articles, updatedConfig) = Self.extract(config: config, html: hydrated, baseURL: siteURL)
        }
        guard !articles.isEmpty else {
            throw ScrapeError.pageYieldedNoArticles
        }
        return RefreshResult(entries: articles.map(\.feedEntry), updatedConfig: updatedConfig)
    }

    /// Dry-run a draft config against the live page for the selector editor.
    /// Same loader (timeouts, size cap) as a real refresh, but nothing is
    /// stored and zero matches is a result, not an error — the editor needs
    /// to say "matched nothing", not fail. `autoDetected` is stripped so
    /// `extract` can't quietly swap in a re-detected strategy: the count must
    /// describe the config the user is looking at.
    func testExtraction(config: ScrapedFeedConfig, siteURL: URL) async throws -> SelectorTestResult {
        let html = try await loadHTML(siteURL)
        var draft = config
        draft.autoDetected = false
        let (articles, _) = Self.extract(config: draft, html: html, baseURL: siteURL)
        return SelectorTestResult(
            matchedCount: articles.count,
            sampleTitles: articles.prefix(3).map(\.title)
        )
    }
}
