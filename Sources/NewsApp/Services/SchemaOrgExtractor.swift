import Foundation
import SwiftSoup

/// Pulls article listings out of a page's JSON-LD structured data. Many sites
/// without a feed still annotate their pages for search engines, and that
/// markup is the most reliable scrape source available: it names the exact
/// fields we need (headline, url, datePublished) with none of the layout
/// guesswork that HTML heuristics require.
enum SchemaOrgExtractor {
    private static let articleTypes: Set<String> = [
        "article", "newsarticle", "blogposting", "reportagenewsarticle",
        "analysisnewsarticle", "opinionnewsarticle", "liveblogposting"
    ]

    /// All articles declared in the page's ld+json blocks, deduplicated by URL
    /// and in document order. Malformed blocks are skipped, never fatal — a
    /// page often mixes valid Article markup with broken unrelated blocks.
    static func articles(inHTML html: String, baseURL: URL?) -> [ScrapedArticle] {
        let blocks = SwiftSoupSafety.withParsedDocument(html) { document -> [String] in
            try document.select("script[type*=ld+json]").array().compactMap { element in
                let payload = element.data()
                return payload.isEmpty ? nil : payload
            }
        } ?? []

        let dateParser = FeedDateParser()
        var results: [ScrapedArticle] = []
        var seenLinks = Set<URL>()

        for block in blocks {
            guard let json = try? JSONSerialization.jsonObject(with: Data(block.utf8)) else { continue }
            for object in flattened(json) {
                for article in articles(fromObject: object, baseURL: baseURL, dateParser: dateParser) {
                    if seenLinks.insert(article.link).inserted {
                        results.append(article)
                    }
                }
            }
        }
        return results
    }

    /// Expand a decoded ld+json payload into its top-level objects: a bare
    /// object, a top-level array, and the @graph envelope all occur in the wild.
    private static func flattened(_ json: Any) -> [[String: Any]] {
        if let array = json as? [Any] {
            return array.flatMap(flattened)
        }
        guard let object = json as? [String: Any] else { return [] }
        if let graph = object["@graph"] as? [Any] {
            return [object] + graph.flatMap(flattened)
        }
        return [object]
    }

    private static func articles(fromObject object: [String: Any], baseURL: URL?, dateParser: FeedDateParser) -> [ScrapedArticle] {
        let types = typeNames(of: object)

        if !types.isDisjoint(with: articleTypes) {
            return article(fromObject: object, baseURL: baseURL, dateParser: dateParser).map { [$0] } ?? []
        }

        if types.contains("itemlist") {
            return itemListArticles(fromObject: object, baseURL: baseURL, dateParser: dateParser)
        }

        // CollectionPage wraps its listing in mainEntity/hasPart rather than
        // being a list itself.
        if types.contains("collectionpage") || types.contains("webpage") {
            var nested: [Any] = []
            if let mainEntity = object["mainEntity"] { nested.append(mainEntity) }
            if let hasPart = object["hasPart"] { nested.append(hasPart) }
            return nested
                .flatMap(flattened)
                .flatMap { articles(fromObject: $0, baseURL: baseURL, dateParser: dateParser) }
        }

        return []
    }

    private static func itemListArticles(fromObject object: [String: Any], baseURL: URL?, dateParser: FeedDateParser) -> [ScrapedArticle] {
        guard let elements = object["itemListElement"] as? [Any] else { return [] }
        return elements.compactMap { element -> ScrapedArticle? in
            guard let listItem = element as? [String: Any] else { return nil }
            // ListItem either points at a URL directly (url + name) or nests
            // the full item object.
            if let nested = listItem["item"] as? [String: Any] {
                return article(fromObject: nested, baseURL: baseURL, dateParser: dateParser)
            }
            return article(fromObject: listItem, baseURL: baseURL, dateParser: dateParser)
        }
    }

    /// Build one article from any object carrying at least a resolvable URL
    /// and some name. Works for Article subtypes, ListItems, and plain
    /// WebPage references inside lists.
    private static func article(fromObject object: [String: Any], baseURL: URL?, dateParser: FeedDateParser) -> ScrapedArticle? {
        guard let link = url(from: object, baseURL: baseURL) else { return nil }

        let rawTitle = stringValue(object["headline"]) ?? stringValue(object["name"]) ?? ""
        let title = FeedXMLParserDelegate.cleanInlineText(rawTitle)
        guard !title.isEmpty else { return nil }

        let summary = stringValue(object["description"])
            .map(FeedXMLParserDelegate.cleanInlineText)
            .flatMap { $0.isEmpty ? nil : $0 }
        let publishedAt = (stringValue(object["datePublished"]) ?? stringValue(object["dateCreated"]))
            .flatMap { dateParser.parse($0) }

        return ScrapedArticle(
            title: title,
            link: link,
            summary: summary,
            author: authorName(from: object["author"]),
            publishedAt: publishedAt,
            imageURL: imageURL(from: object["image"], baseURL: baseURL)
        )
    }

    private static func url(from object: [String: Any], baseURL: URL?) -> URL? {
        // mainEntityOfPage is either the URL string or a WebPage whose @id is
        // the URL.
        let candidate = stringValue(object["url"])
            ?? stringValue(object["mainEntityOfPage"])
            ?? stringValue((object["mainEntityOfPage"] as? [String: Any])?["@id"])
        guard let candidate, let url = URL(string: candidate, relativeTo: baseURL)?.absoluteURL,
              url.scheme == "http" || url.scheme == "https" else { return nil }
        return url
    }

    /// author can be a string, a Person/Organization object, or an array of
    /// either. First name found wins.
    private static func authorName(from value: Any?) -> String? {
        if let text = stringValue(value) {
            let cleaned = FeedXMLParserDelegate.cleanInlineText(text)
            return cleaned.isEmpty ? nil : cleaned
        }
        if let object = value as? [String: Any] {
            return authorName(from: object["name"])
        }
        if let array = value as? [Any] {
            for element in array {
                if let name = authorName(from: element) { return name }
            }
        }
        return nil
    }

    /// image can be a URL string, an ImageObject, or an array of either.
    private static func imageURL(from value: Any?, baseURL: URL?) -> URL? {
        if let text = stringValue(value) {
            return URL(string: text, relativeTo: baseURL)?.absoluteURL
        }
        if let object = value as? [String: Any] {
            return imageURL(from: object["url"] ?? object["contentUrl"], baseURL: baseURL)
        }
        if let array = value as? [Any] {
            for element in array {
                if let url = imageURL(from: element, baseURL: baseURL) { return url }
            }
        }
        return nil
    }

    /// @type may be a single string or an array of strings.
    private static func typeNames(of object: [String: Any]) -> Set<String> {
        if let single = object["@type"] as? String {
            return [single.lowercased()]
        }
        if let many = object["@type"] as? [String] {
            return Set(many.map { $0.lowercased() })
        }
        return []
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
