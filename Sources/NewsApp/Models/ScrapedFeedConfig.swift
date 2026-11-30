import Foundation

/// One article lifted out of a web page by structured-data or markup-pattern
/// extraction. `link` is required: without a URL an item can't be opened or
/// deduplicated, so it isn't worth surfacing.
struct ScrapedArticle: Hashable, Sendable {
    var title: String
    var link: URL
    var summary: String?
    var author: String?
    var publishedAt: Date?
    var imageURL: URL?
}

extension ScrapedArticle {
    /// Bridge into the feed pipeline. Keyed by URL so re-scrapes merge into
    /// the same articles instead of duplicating them.
    var feedEntry: FeedEntry {
        FeedEntry(
            externalID: link.absoluteString,
            title: title,
            link: link.absoluteString,
            summary: summary,
            contentHTML: nil,
            author: author,
            publishedAt: publishedAt,
            imageURL: imageURL?.absoluteString
        )
    }
}

/// How a synthetic (scraped) feed pulls articles out of its page on refresh.
/// Stored on the Feed so the same extraction strategy that worked at add time
/// is reused, instead of re-guessing on every fetch.
struct ScrapedFeedConfig: Codable, Hashable, Sendable {
    enum Mode: String, Codable, Sendable {
        /// JSON-LD structured data (Article/NewsArticle/BlogPosting/ItemList).
        case schemaOrg
        /// Repeating markup pattern; `articleSelector` identifies the item
        /// containers.
        case semanticHTML
        /// Plain headline anchors on a link-driven page with no repeating
        /// article containers (for example, Drudge Report).
        case linkedHeadlines
        /// User-supplied selectors. Never rewritten by auto-detection.
        case custom
    }

    var mode: Mode
    /// CSS selector for the per-article container elements.
    var articleSelector: String?
    var titleSelector: String?
    var linkSelector: String?
    var dateSelector: String?
    /// True when detection chose the strategy, which licenses a refresh to
    /// re-detect if the page's markup changes and the selectors go stale.
    var autoDetected: Bool

    init(
        mode: Mode,
        articleSelector: String? = nil,
        titleSelector: String? = nil,
        linkSelector: String? = nil,
        dateSelector: String? = nil,
        autoDetected: Bool = true
    ) {
        self.mode = mode
        self.articleSelector = articleSelector
        self.titleSelector = titleSelector
        self.linkSelector = linkSelector
        self.dateSelector = dateSelector
        self.autoDetected = autoDetected
    }
}
