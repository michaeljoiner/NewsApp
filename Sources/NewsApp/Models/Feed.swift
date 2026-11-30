import Foundation

struct Feed: Identifiable, Codable, Hashable, @unchecked Sendable {
    var id: UUID
    var name: String
    var feedURL: URL
    var siteURL: URL?
    var categories: [String]
    var country: String?
    var sourceKind: FeedSourceKind
    var gdeltConfig: GDELTSourceConfig?
    var polymarketConfig: PolymarketSourceConfig?
    /// Extraction strategy for `.scraped` feeds; nil for every other kind.
    var scrapedConfig: ScrapedFeedConfig?
    var iconURL: URL?
    /// Owning sync-service account; nil = the implicit local account. Feeds
    /// saved before accounts existed decode to nil, which is the entire
    /// migration story (PRD §7).
    var accountID: UUID?
    /// The service's identifier for this subscription (its feed id or stream
    /// id). nil for local feeds; state pushes and unsubscribes need it.
    var serviceFeedID: String?
    /// Channel metadata from the feed itself (RSS <description>/<language>/
    /// <ttl>, Atom <subtitle>/xml:lang). All optional: absent in older saves
    /// and in feeds that never declare them.
    var feedDescription: String?
    var language: String?
    /// Publisher-suggested refresh interval (RSS <ttl>).
    var ttlMinutes: Int?
    var isEnabled: Bool
    var lastUpdated: Date?
    var lastFetchedAt: Date?
    var lastAttemptAt: Date?
    var etag: String?
    var lastModified: String?
    var failureCount: Int
    /// SHA-256 of the last parsed response body; a byte-identical body is
    /// treated as not modified. Local fetch state, absent in older saves.
    var contentHash: String?
    /// HTTP status of the most recent failed fetch, when it was an HTTP
    /// error. 404/410 back off for hours instead of minutes.
    var lastFailureStatus: Int?

    init(
        id: UUID = UUID(),
        name: String,
        feedURL: URL,
        siteURL: URL? = nil,
        categories: [String] = [],
        country: String? = nil,
        sourceKind: FeedSourceKind = .rss,
        gdeltConfig: GDELTSourceConfig? = nil,
        polymarketConfig: PolymarketSourceConfig? = nil,
        scrapedConfig: ScrapedFeedConfig? = nil,
        iconURL: URL? = nil,
        accountID: UUID? = nil,
        serviceFeedID: String? = nil,
        feedDescription: String? = nil,
        language: String? = nil,
        ttlMinutes: Int? = nil,
        isEnabled: Bool = true,
        lastUpdated: Date? = nil,
        lastFetchedAt: Date? = nil,
        lastAttemptAt: Date? = nil,
        etag: String? = nil,
        lastModified: String? = nil,
        failureCount: Int = 0,
        contentHash: String? = nil,
        lastFailureStatus: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.feedURL = feedURL
        self.siteURL = siteURL
        self.categories = Feed.normalizeCategories(categories)
        self.country = country
        self.sourceKind = sourceKind
        self.gdeltConfig = gdeltConfig
        self.polymarketConfig = polymarketConfig
        self.scrapedConfig = scrapedConfig
        self.iconURL = iconURL
        self.accountID = accountID
        self.serviceFeedID = serviceFeedID
        self.feedDescription = feedDescription
        self.language = language
        self.ttlMinutes = ttlMinutes
        self.isEnabled = isEnabled
        self.lastUpdated = lastUpdated
        self.lastFetchedAt = lastFetchedAt
        self.lastAttemptAt = lastAttemptAt
        self.etag = etag
        self.lastModified = lastModified
        self.failureCount = failureCount
        self.contentHash = contentHash
        self.lastFailureStatus = lastFailureStatus
    }

    /// First category, used where a single representative is needed (e.g. the
    /// newspaper digest places a story under one section).
    var primaryCategory: String? { categories.first }

    /// Trim, drop blanks and the reserved "Other" bucket, and de-duplicate while
    /// preserving order.
    static func normalizeCategories(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in raw {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "Other", !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            result.append(trimmed)
        }
        return result
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case feedURL
        case siteURL
        case categories
        case category // legacy single value, pre multi-membership
        case country
        case sourceKind
        case gdeltConfig
        case polymarketConfig
        case scrapedConfig
        case iconURL
        case accountID
        case serviceFeedID
        case feedDescription
        case language
        case ttlMinutes
        case isEnabled
        case lastUpdated
        case lastFetchedAt
        case lastAttemptAt
        case etag
        case lastModified
        case failureCount
        case contentHash
        case lastFailureStatus
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        feedURL = try container.decode(URL.self, forKey: .feedURL)
        siteURL = try container.decodeIfPresent(URL.self, forKey: .siteURL)
        if let cats = try container.decodeIfPresent([String].self, forKey: .categories) {
            categories = Feed.normalizeCategories(cats)
        } else if let legacy = try container.decodeIfPresent(String.self, forKey: .category) {
            categories = Feed.normalizeCategories([legacy])
        } else {
            categories = []
        }
        country = try container.decodeIfPresent(String.self, forKey: .country)
        sourceKind = try container.decodeIfPresent(FeedSourceKind.self, forKey: .sourceKind) ?? .rss
        gdeltConfig = try container.decodeIfPresent(GDELTSourceConfig.self, forKey: .gdeltConfig)
        polymarketConfig = try container.decodeIfPresent(PolymarketSourceConfig.self, forKey: .polymarketConfig)
        // try? so a config written by a newer build (unknown mode) degrades to
        // "re-detect on next refresh" instead of failing the whole feed list.
        scrapedConfig = try? container.decodeIfPresent(ScrapedFeedConfig.self, forKey: .scrapedConfig)
        iconURL = try container.decodeIfPresent(URL.self, forKey: .iconURL)
        accountID = try container.decodeIfPresent(UUID.self, forKey: .accountID)
        serviceFeedID = try container.decodeIfPresent(String.self, forKey: .serviceFeedID)
        feedDescription = try container.decodeIfPresent(String.self, forKey: .feedDescription)
        language = try container.decodeIfPresent(String.self, forKey: .language)
        ttlMinutes = try container.decodeIfPresent(Int.self, forKey: .ttlMinutes)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        lastUpdated = try container.decodeIfPresent(Date.self, forKey: .lastUpdated)
        lastFetchedAt = try container.decodeIfPresent(Date.self, forKey: .lastFetchedAt)
        lastAttemptAt = try container.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        etag = try container.decodeIfPresent(String.self, forKey: .etag)
        lastModified = try container.decodeIfPresent(String.self, forKey: .lastModified)
        failureCount = try container.decodeIfPresent(Int.self, forKey: .failureCount) ?? 0
        contentHash = try? container.decodeIfPresent(String.self, forKey: .contentHash)
        lastFailureStatus = try? container.decodeIfPresent(Int.self, forKey: .lastFailureStatus)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(feedURL, forKey: .feedURL)
        try container.encodeIfPresent(siteURL, forKey: .siteURL)
        try container.encode(categories, forKey: .categories)
        try container.encodeIfPresent(country, forKey: .country)
        try container.encode(sourceKind, forKey: .sourceKind)
        try container.encodeIfPresent(gdeltConfig, forKey: .gdeltConfig)
        try container.encodeIfPresent(polymarketConfig, forKey: .polymarketConfig)
        try container.encodeIfPresent(scrapedConfig, forKey: .scrapedConfig)
        try container.encodeIfPresent(iconURL, forKey: .iconURL)
        try container.encodeIfPresent(accountID, forKey: .accountID)
        try container.encodeIfPresent(serviceFeedID, forKey: .serviceFeedID)
        try container.encodeIfPresent(feedDescription, forKey: .feedDescription)
        try container.encodeIfPresent(language, forKey: .language)
        try container.encodeIfPresent(ttlMinutes, forKey: .ttlMinutes)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encodeIfPresent(lastUpdated, forKey: .lastUpdated)
        try container.encodeIfPresent(lastFetchedAt, forKey: .lastFetchedAt)
        try container.encodeIfPresent(lastAttemptAt, forKey: .lastAttemptAt)
        try container.encodeIfPresent(etag, forKey: .etag)
        try container.encodeIfPresent(lastModified, forKey: .lastModified)
        try container.encode(failureCount, forKey: .failureCount)
        try container.encodeIfPresent(contentHash, forKey: .contentHash)
        try container.encodeIfPresent(lastFailureStatus, forKey: .lastFailureStatus)
    }
}
