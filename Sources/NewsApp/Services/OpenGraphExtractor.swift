import Foundation
import SwiftSoup

/// Metadata a page declares about itself via Open Graph and article: meta
/// tags. Unlike JSON-LD this only ever describes the page as a whole, so in
/// the discovery flow it serves two jobs: naming a synthetic feed
/// (og:site_name/og:title beat <title> tags full of SEO noise), and
/// representing single-article pages.
struct OpenGraphMetadata: Equatable, Sendable {
    var type: String?
    var title: String?
    var description: String?
    var url: URL?
    var imageURL: URL?
    var siteName: String?
    var publishedAt: Date?
    var author: String?

    var isArticle: Bool {
        type?.lowercased().contains("article") == true
    }
}

enum OpenGraphExtractor {
    /// First declaration of an og:/article: meta key in an already-parsed
    /// document, tolerating the `name=` authoring mistake alongside the
    /// spec's `property=`. Document-based so callers holding a parsed tree
    /// (ReaderExtractor) don't pay for a second parse.
    static func metaContent(_ key: String, in document: Document) -> String? {
        let elements = (try? document.select("meta[property=\(key)], meta[name=\(key)]").array()) ?? []
        for meta in elements {
            let content = ((try? meta.attr("content")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty { return content }
        }
        return nil
    }

    /// nil when the page declares no Open Graph tags at all, so callers can
    /// distinguish "no OG markup" from "OG markup with missing fields".
    static func metadata(inHTML html: String, baseURL: URL?) -> OpenGraphMetadata? {
        let values = SwiftSoupSafety.withParsedDocument(html, headOnly: true) { document -> [String: String] in
            var found: [String: String] = [:]
            // property= is the spec; name= is a widespread authoring mistake
            // that every consumer tolerates.
            let metas = try document.select("meta[property^=og:], meta[name^=og:], meta[property^=article:], meta[name^=article:]")
            for meta in metas.array() {
                let key = ((try? meta.attr("property")) ?? "").isEmpty
                    ? ((try? meta.attr("name")) ?? "")
                    : ((try? meta.attr("property")) ?? "")
                let content = ((try? meta.attr("content")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !content.isEmpty else { continue }
                // First declaration wins, matching how OG consumers behave
                // when a tag is repeated.
                if found[key.lowercased()] == nil {
                    found[key.lowercased()] = content
                }
            }
            return found
        } ?? [:]

        guard !values.isEmpty else { return nil }

        func resolvedURL(_ key: String) -> URL? {
            values[key].flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
        }

        let dateParser = FeedDateParser()
        return OpenGraphMetadata(
            type: values["og:type"],
            title: values["og:title"].map(FeedXMLParserDelegate.cleanInlineText),
            description: values["og:description"].map(FeedXMLParserDelegate.cleanInlineText),
            url: resolvedURL("og:url"),
            imageURL: resolvedURL("og:image"),
            siteName: values["og:site_name"].map(FeedXMLParserDelegate.cleanInlineText),
            publishedAt: values["article:published_time"].flatMap { dateParser.parse($0) },
            author: values["article:author"].map(FeedXMLParserDelegate.cleanInlineText)
        )
    }

    /// The page itself as an article, when its og:type says it is one. Used to
    /// enrich extraction results, never to fabricate a one-entry feed.
    static func article(inHTML html: String, baseURL: URL?) -> ScrapedArticle? {
        guard let meta = metadata(inHTML: html, baseURL: baseURL), meta.isArticle,
              let title = meta.title, !title.isEmpty,
              let link = meta.url ?? baseURL else { return nil }
        return ScrapedArticle(
            title: title,
            link: link,
            summary: meta.description,
            author: meta.author,
            publishedAt: meta.publishedAt,
            imageURL: meta.imageURL
        )
    }
}
