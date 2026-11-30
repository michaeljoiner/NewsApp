import Foundation

struct Article: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var feedID: UUID
    var externalID: String
    /// The sync service's entry id (its numeric or long-form id), set when the
    /// article arrived through a service account. `externalID` stays what the
    /// item itself said — dedupe and merge key on it — while state pushes
    /// (read/star) need the service's own id. nil for local-account articles.
    var serviceEntryID: String?
    var title: String
    var summary: String?
    /// Compact structured payload from special sources (prediction-market
    /// gauge data). Stays resident — list rows and cards render it
    /// synchronously — unlike story bodies, which live in ArticleContentStore.
    var sourceData: String?
    /// Body payloads live in `ArticleContentStore`, keyed by `id`; the model
    /// carries only these flags so hot paths (short-circuit checks, "does this
    /// article have content?" UI) never touch disk.
    var hasContentHTML: Bool
    var hasContentText: Bool
    var hasReaderHTML: Bool
    var link: URL?
    var author: String?
    var publishedAt: Date?
    var imageURL: URL?
    var forceWebView: Bool?
    /// True once the full-content pipeline (static Readability + hydrated
    /// load) completed against a reachable page and still came back thin —
    /// a paywall or teaser-only page. Persisted so cold launches don't
    /// re-run the whole two-tier pipeline every time the reader opens the
    /// story. nil/false means the pipeline may still be worth running.
    var fullExtractionExhausted: Bool?
    var isRead: Bool
    var isStarred: Bool
    var addedAt: Date

    init(
        id: UUID = UUID(),
        feedID: UUID,
        externalID: String,
        serviceEntryID: String? = nil,
        title: String,
        summary: String? = nil,
        sourceData: String? = nil,
        hasContentHTML: Bool = false,
        hasContentText: Bool = false,
        hasReaderHTML: Bool = false,
        link: URL? = nil,
        author: String? = nil,
        publishedAt: Date? = nil,
        imageURL: URL? = nil,
        forceWebView: Bool? = nil,
        fullExtractionExhausted: Bool? = nil,
        isRead: Bool = false,
        isStarred: Bool = false,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.feedID = feedID
        self.externalID = externalID
        self.serviceEntryID = serviceEntryID
        self.title = title
        self.summary = summary
        self.sourceData = sourceData
        self.hasContentHTML = hasContentHTML
        self.hasContentText = hasContentText
        self.hasReaderHTML = hasReaderHTML
        self.link = link
        self.author = author
        self.publishedAt = publishedAt
        self.imageURL = imageURL
        self.forceWebView = forceWebView
        self.fullExtractionExhausted = fullExtractionExhausted
        self.isRead = isRead
        self.isStarred = isStarred
        self.addedAt = addedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case feedID
        case externalID
        case serviceEntryID
        case title
        case summary
        case sourceData
        case hasContentHTML
        case hasContentText
        case hasReaderHTML
        case link
        case author
        case publishedAt
        case imageURL
        case forceWebView
        case fullExtractionExhausted
        case isRead
        case isStarred
        case addedAt
    }

    /// Custom decode so archives written before the flags existed (payloads
    /// inline, no `has…` keys) still load; `StoredArticleRecord` layers the
    /// legacy payload capture on top of this.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        feedID = try container.decode(UUID.self, forKey: .feedID)
        externalID = try container.decode(String.self, forKey: .externalID)
        serviceEntryID = try container.decodeIfPresent(String.self, forKey: .serviceEntryID)
        title = try container.decode(String.self, forKey: .title)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        sourceData = try container.decodeIfPresent(String.self, forKey: .sourceData)
        hasContentHTML = try container.decodeIfPresent(Bool.self, forKey: .hasContentHTML) ?? false
        hasContentText = try container.decodeIfPresent(Bool.self, forKey: .hasContentText) ?? false
        hasReaderHTML = try container.decodeIfPresent(Bool.self, forKey: .hasReaderHTML) ?? false
        link = try container.decodeIfPresent(URL.self, forKey: .link)
        author = try container.decodeIfPresent(String.self, forKey: .author)
        publishedAt = try container.decodeIfPresent(Date.self, forKey: .publishedAt)
        imageURL = try container.decodeIfPresent(URL.self, forKey: .imageURL)
        forceWebView = try container.decodeIfPresent(Bool.self, forKey: .forceWebView)
        fullExtractionExhausted = try container.decodeIfPresent(Bool.self, forKey: .fullExtractionExhausted)
        isRead = try container.decode(Bool.self, forKey: .isRead)
        isStarred = try container.decode(Bool.self, forKey: .isStarred)
        addedAt = try container.decode(Date.self, forKey: .addedAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(feedID, forKey: .feedID)
        try container.encode(externalID, forKey: .externalID)
        try container.encodeIfPresent(serviceEntryID, forKey: .serviceEntryID)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encodeIfPresent(sourceData, forKey: .sourceData)
        try container.encode(hasContentHTML, forKey: .hasContentHTML)
        try container.encode(hasContentText, forKey: .hasContentText)
        try container.encode(hasReaderHTML, forKey: .hasReaderHTML)
        try container.encodeIfPresent(link, forKey: .link)
        try container.encodeIfPresent(author, forKey: .author)
        try container.encodeIfPresent(publishedAt, forKey: .publishedAt)
        try container.encodeIfPresent(imageURL, forKey: .imageURL)
        try container.encodeIfPresent(forceWebView, forKey: .forceWebView)
        try container.encodeIfPresent(fullExtractionExhausted, forKey: .fullExtractionExhausted)
        try container.encode(isRead, forKey: .isRead)
        try container.encode(isStarred, forKey: .isStarred)
        try container.encode(addedAt, forKey: .addedAt)
    }
}

/// Decode wrapper for one persisted article: the slim model plus any body
/// payloads a pre-offload archive stored inline. Persistence decodes through
/// this (rather than `[Article]`) so a single tolerant pass reads both formats
/// and hands the old payloads to the one-time content-store migration.
struct StoredArticleRecord: Decodable, Sendable {
    var article: Article
    /// Inline payloads found in an old-format record; nil for slim records.
    var legacyContent: ArticleContent?

    private enum LegacyKeys: String, CodingKey {
        case contentHTML
        case contentText
        case readerHTML
    }

    /// Prefix that marks a prediction-market metadata blob, historically
    /// smuggled through `contentHTML`.
    static let marketDataPrefix = "POLYMARKET_DATA:"

    init(from decoder: Decoder) throws {
        var article = try Article(from: decoder)
        let container = try decoder.container(keyedBy: LegacyKeys.self)
        var contentHTML = try container.decodeIfPresent(String.self, forKey: .contentHTML)
        let contentText = try container.decodeIfPresent(String.self, forKey: .contentText)
        let readerHTML = try container.decodeIfPresent(String.self, forKey: .readerHTML)

        if let html = contentHTML, html.hasPrefix(Self.marketDataPrefix) {
            // Market gauge JSON is hot metadata for list rows, so it moves to
            // the resident sourceData field rather than to the content store.
            if article.sourceData == nil {
                article.sourceData = html
            }
            contentHTML = nil
        }

        var content = ArticleContent()
        if let contentHTML, !contentHTML.isEmpty { content.contentHTML = contentHTML }
        if let contentText, !contentText.isEmpty { content.contentText = contentText }
        if let readerHTML, !readerHTML.isEmpty { content.readerHTML = readerHTML }

        if !content.isEmpty {
            // The payloads are the source of truth for the flags in an
            // old-format record — presence of a key alone can lie (empty
            // strings were never meaningful).
            article.hasContentHTML = article.hasContentHTML || content.contentHTML != nil
            article.hasContentText = article.hasContentText || content.contentText != nil
            article.hasReaderHTML = article.hasReaderHTML || content.readerHTML != nil
            legacyContent = content
        } else {
            legacyContent = nil
        }
        self.article = article
    }
}

// MARK: - Publish-date sanity

extension Article {
    /// How far past "now" a parsed publish date may sit before ingest treats it
    /// as a feed timezone/clock error rather than a real timestamp.
    nonisolated static let futureDateTolerance: TimeInterval = 120

    /// A publish date that is more than `futureDateTolerance` ahead of `now`
    /// is clamped to `now`; anything else passes through untouched. Applied
    /// once when an article is first stored (or when a previously stored
    /// future date is repaired), so a refresh never re-clamps and reorders.
    nonisolated static func clampedPublishDate(_ date: Date?, now: Date = Date()) -> Date? {
        guard let date else { return nil }
        return date.timeIntervalSince(now) > futureDateTolerance ? now : date
    }
}

/// Relative-time formatter for story timestamps. Never produces future
/// phrasing ("in 37 minutes"): a date ahead of the reference reads as "now"
/// (abbreviated) or "just now". Everything else is stock
/// `RelativeDateTimeFormatter` output, so style is unchanged.
final class StoryRelativeDateFormatter: RelativeDateTimeFormatter, @unchecked Sendable {
    override func localizedString(for date: Date, relativeTo referenceDate: Date) -> String {
        if date > referenceDate {
            return unitsStyle == .abbreviated || unitsStyle == .short ? "now" : "just now"
        }
        return super.localizedString(for: date, relativeTo: referenceDate)
    }
}
