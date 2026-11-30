import Foundation
import SwiftSoup

/// Heuristic article-list detection for pages with neither a feed nor
/// structured data. Two passes: honest semantic markup (<article> elements)
/// first, then repeating class patterns around headline links. The detected
/// container selector is reported back so refreshes can reuse it instead of
/// re-guessing.
enum SemanticHTMLExtractor {
    /// Fewer repeating items than this reads as page furniture (hero + promo
    /// boxes), not an article list worth turning into a feed.
    static let minimumArticleCount = 3
    /// Headlines shorter than this are almost always navigation ("Home",
    /// "About", section names) that slipped into a heading tag.
    private static let minimumTitleLength = 6
    private static let maximumArticles = 60

    struct Detection: Sendable {
        var articleSelector: String
        var articles: [ScrapedArticle]
        var titleSelector: String?
        var linkSelector: String?
        var dateSelector: String?

        init(
            articleSelector: String,
            articles: [ScrapedArticle],
            titleSelector: String? = nil,
            linkSelector: String? = nil,
            dateSelector: String? = nil
        ) {
            self.articleSelector = articleSelector
            self.articles = articles
            self.titleSelector = titleSelector
            self.linkSelector = linkSelector
            self.dateSelector = dateSelector
        }
    }

    // MARK: - Auto-detection

    static func detect(inHTML html: String, baseURL: URL) -> Detection? {
        SwiftSoupSafety.withParsedDocument(html) { document in
            try detect(in: document, baseURL: baseURL)
        } ?? nil
    }

    private static func detect(in document: Document, baseURL: URL) throws -> Detection? {
        let dateParser = FeedDateParser()

        // h-feed/h-entry is HTML-native syndication markup. Treat its named
        // properties as structured data, ahead of generic container guesses.
        let microformatSelector = ".h-entry, .hentry"
        let microformatTitle = ".p-name, .entry-title"
        let microformatLink = "a.u-url[href], a[rel=bookmark][href], .p-name a[href], .entry-title a[href]"
        let microformatDate = "time.dt-published, .dt-published, time.published, .published"
        let microformat = extract(
            containers: try document.select(microformatSelector).array(),
            baseURL: baseURL,
            dateParser: dateParser,
            titleSelector: microformatTitle,
            linkSelector: microformatLink,
            dateSelector: microformatDate
        )
        if microformat.count >= minimumArticleCount {
            return Detection(
                articleSelector: microformatSelector,
                articles: microformat,
                titleSelector: microformatTitle,
                linkSelector: microformatLink,
                dateSelector: microformatDate
            )
        }

        let semantic = extract(
            containers: try document.select("article").array(),
            baseURL: baseURL,
            dateParser: dateParser
        )
        if semantic.count >= minimumArticleCount {
            return Detection(articleSelector: "article", articles: semantic)
        }

        // No usable <article> markup. Find the repeating container pattern:
        // group each headline link's nearest classed ancestor by tag+class and
        // take the largest group that still extracts enough distinct stories.
        let headingAnchors = try document.select("h1 a[href], h2 a[href], h3 a[href], h4 a[href]").array()
        var containersBySelector: [String: [Element]] = [:]
        var selectorOrder: [String] = []
        for anchor in headingAnchors {
            guard let container = itemRoot(for: anchor),
                  let selector = simpleSelector(for: container) else { continue }
            if containersBySelector[selector] == nil { selectorOrder.append(selector) }
            if containersBySelector[selector]?.contains(where: { $0 === container }) != true {
                containersBySelector[selector, default: []].append(container)
            }
        }

        let ranked = selectorOrder.sorted {
            (containersBySelector[$0]?.count ?? 0) > (containersBySelector[$1]?.count ?? 0)
        }
        for selector in ranked {
            let articles = extract(
                containers: containersBySelector[selector] ?? [],
                baseURL: baseURL,
                dateParser: dateParser
            )
            if articles.count >= minimumArticleCount {
                return Detection(articleSelector: selector, articles: articles)
            }
        }
        return nil
    }

    // MARK: - Extraction with a known selector

    /// Re-apply a previously detected (or user-supplied) container selector.
    /// Returns whatever matches; the caller decides whether a thin result
    /// means the selector went stale.
    static func articles(
        matching selector: String,
        titleSelector: String? = nil,
        linkSelector: String? = nil,
        dateSelector: String? = nil,
        inHTML html: String,
        baseURL: URL
    ) -> [ScrapedArticle] {
        SwiftSoupSafety.withParsedDocument(html) { document in
            let containers = (try? document.select(selector).array()) ?? []
            return extract(
                containers: containers,
                baseURL: baseURL,
                dateParser: FeedDateParser(),
                titleSelector: titleSelector,
                linkSelector: linkSelector,
                dateSelector: dateSelector
            )
        } ?? []
    }

    // MARK: - Per-container extraction

    private static func extract(
        containers: [Element],
        baseURL: URL,
        dateParser: FeedDateParser,
        titleSelector: String? = nil,
        linkSelector: String? = nil,
        dateSelector: String? = nil
    ) -> [ScrapedArticle] {
        var seenLinks = Set<URL>()
        var results: [ScrapedArticle] = []
        for container in containers {
            guard results.count < maximumArticles else { break }
            guard let article = article(
                from: container,
                baseURL: baseURL,
                dateParser: dateParser,
                titleSelector: titleSelector,
                linkSelector: linkSelector,
                dateSelector: dateSelector
            ) else { continue }
            // The page URL itself and repeated hrefs (image link + headline
            // link to the same story) collapse to one item.
            guard article.link.absoluteString != baseURL.absoluteString,
                  seenLinks.insert(article.link).inserted else { continue }
            results.append(article)
        }
        return results
    }

    private static func article(
        from container: Element,
        baseURL: URL,
        dateParser: FeedDateParser,
        titleSelector: String?,
        linkSelector: String?,
        dateSelector: String?
    ) -> ScrapedArticle? {
        let anchor: Element?
        if let linkSelector {
            anchor = try? container.select(linkSelector).first()
        } else {
            // Prefer the headline's own link; fall back to any link for
            // card layouts where the whole tile is the anchor.
            anchor = (try? container.select("h1 a[href], h2 a[href], h3 a[href], h4 a[href]").first())
                ?? (try? container.select("a[href]").first())
        }
        guard let anchor, let link = resolvedLink(from: anchor, baseURL: baseURL) else { return nil }

        var rawTitle = ""
        if let titleSelector {
            rawTitle = (try? container.select(titleSelector).first()?.text()) ?? ""
        } else {
            rawTitle = (try? container.select("h1, h2, h3, h4").first()?.text()) ?? ""
            if rawTitle.isEmpty {
                rawTitle = (try? anchor.text()) ?? ""
            }
        }
        let title = FeedXMLParserDelegate.cleanInlineText(rawTitle)
        guard title.count >= minimumTitleLength else { return nil }

        var publishedAt: Date?
        if let dateSelector {
            if let element = try? container.select(dateSelector).first() {
                publishedAt = date(from: element, dateParser: dateParser)
            }
        } else if let time = try? container.select("time").first() {
            publishedAt = date(from: time, dateParser: dateParser)
        }

        let summary = (try? container.select("p").first()?.text())
            .map(FeedXMLParserDelegate.cleanInlineText)
            .flatMap { $0.isEmpty || $0 == title ? nil : String($0.prefix(500)) }

        let imageSrc = (try? container.select("img[src]").first()?.attr("src"))
            ?? (try? container.select("img[data-src]").first()?.attr("data-src"))
        let imageURL = imageSrc.flatMap { $0.isEmpty ? nil : URL(string: $0, relativeTo: baseURL)?.absoluteURL }

        return ScrapedArticle(
            title: title,
            link: link,
            summary: summary,
            author: nil,
            publishedAt: publishedAt,
            imageURL: imageURL
        )
    }

    private static func resolvedLink(from anchor: Element, baseURL: URL) -> URL? {
        let href = ((try? anchor.attr("href")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty, !href.hasPrefix("#"),
              !href.lowercased().hasPrefix("javascript:"),
              !href.lowercased().hasPrefix("mailto:") else { return nil }
        guard let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
              url.scheme == "http" || url.scheme == "https" else { return nil }
        return url
    }

    private static func date(from element: Element, dateParser: FeedDateParser) -> Date? {
        let datetime = (try? element.attr("datetime")) ?? ""
        if !datetime.isEmpty, let parsed = dateParser.parse(datetime) { return parsed }
        let text = (try? element.text()) ?? ""
        return dateParser.parse(text)
    }

    // MARK: - Repeating-pattern helpers

    /// Nearest ancestor that plausibly bounds one list item: a classed
    /// li/div/section (or an article, classed or not). Stops at body — a
    /// headline whose only classed ancestor is the page wrapper isn't part of
    /// a repeating pattern.
    private static func itemRoot(for anchor: Element) -> Element? {
        var current: Element? = anchor.parent()
        var hops = 0
        while let element = current, hops < 6 {
            let tag = element.tagName().lowercased()
            if tag == "body" || tag == "html" || tag == "main" { return nil }
            if tag == "article" { return element }
            if tag == "li" || tag == "div" || tag == "section" {
                if firstValidClass(of: element) != nil { return element }
            }
            current = element.parent()
            hops += 1
        }
        return nil
    }

    /// tag.class selector using the container's first CSS-safe class name.
    /// One class keeps the selector resilient to the state classes (is-active,
    /// js-loaded) that sites toggle between visits.
    private static func simpleSelector(for element: Element) -> String? {
        let tag = element.tagName().lowercased()
        if tag == "article" { return "article" }
        guard let className = firstValidClass(of: element) else { return nil }
        return "\(tag).\(className)"
    }

    private static func firstValidClass(of element: Element) -> String? {
        let classNames = ((try? element.className()) ?? "")
            .split(separator: " ")
            .map(String.init)
        return classNames.first { name in
            guard let first = name.first, first.isLetter || first == "_" else { return false }
            return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }
}
