import Foundation
import SwiftSoup

/// Conservative last-resort extraction for old-school link pages that have
/// no RSS/Atom/JSON feed, schema.org data, or repeating semantic containers.
/// Drudge Report is the canonical example: the stories are plain anchors in
/// table-era HTML. We only accept a page when it yields a substantial set of
/// headline-like links, so a normal site's navigation menu never becomes a
/// synthetic feed by accident.
enum LinkedHeadlineExtractor {
    static let minimumArticleCount = 8
    private static let maximumArticles = 80
    private static let minimumTitleLength = 10

    private static let navigationLabels: Set<String> = [
        "about", "advertise", "archive", "careers", "contact", "donate",
        "home", "log in", "login", "menu", "newsletters", "privacy",
        "register", "search", "sign in", "sign up", "subscribe", "terms",
    ]

    private static let directoryPhrases = [
        "approval tracker", "boxoffice", "front pages", "media charts",
        "newspaper page ones", "podcast ranks", "poll: key issues",
        "trending searches", "tv ratings", "world newspapers",
    ]

    private static let promotionalPhrases = [
        "advertise with", "download our app", "join our newsletter",
        "run ads on", "sign up for", "subscribe to our",
    ]

    private static let nonPageExtensions: Set<String> = [
        "7z", "avi", "css", "csv", "doc", "docx", "gif", "gz", "ico",
        "jpeg", "jpg", "js", "m4a", "mov", "mp3", "mp4", "pdf", "png",
        "ppt", "pptx", "svg", "tar", "webm", "webp", "xls", "xlsx", "zip",
    ]

    static func articles(inHTML html: String, baseURL: URL) -> [ScrapedArticle] {
        SwiftSoupSafety.withParsedDocument(html) { document in
            // Prefer the declared main region. It sharply lowers navigation
            // link density on modern pages while old table-era pages still
            // fall back to body.
            let root = (try? document.select("main, [role=main]").first())
                ?? document.body()
            let anchors = root.flatMap { try? $0.select("a[href]").array() } ?? []
            var seen = Set<String>()
            var result: [ScrapedArticle] = []

            for anchor in anchors {
                guard result.count < maximumArticles else { break }
                guard !isInsidePageChrome(anchor) else { continue }
                let rawTitle = (try? anchor.text()) ?? ""
                let title = FeedXMLParserDelegate.cleanInlineText(rawTitle)
                guard isHeadlineLike(title) else { continue }

                let href = ((try? anchor.attr("href")) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !href.isEmpty, !href.hasPrefix("#"),
                      !href.lowercased().hasPrefix("javascript:"),
                      !href.lowercased().hasPrefix("mailto:"),
                      let link = URL(string: href, relativeTo: baseURL)?.absoluteURL,
                      link.scheme == "http" || link.scheme == "https" else { continue }

                let canonical = canonicalized(link)
                guard isPlausibleArticle(title: title, link: canonical, baseURL: baseURL),
                      seen.insert(canonical.absoluteString).inserted else { continue }

                // Link-list HTML is frequently malformed. SwiftSoup repairs
                // the tree, but that can make an unrelated masthead/logo look
                // like a child of the preceding anchor. Never infer story art
                // at this lowest-confidence extraction tier; article-page OG
                // and reader extraction remain authoritative later.
                result.append(ScrapedArticle(
                    title: title,
                    link: canonical,
                    summary: nil,
                    author: nil,
                    publishedAt: nil,
                    imageURL: nil
                ))
            }
            return result
        } ?? []
    }

    private static func isHeadlineLike(_ title: String) -> Bool {
        guard title.count >= minimumTitleLength else { return false }
        let lower = title.lowercased()
        guard !navigationLabels.contains(lower),
              !directoryPhrases.contains(where: lower.contains),
              !promotionalPhrases.contains(where: lower.contains) else { return false }

        // Link directories and mastheads often use terse all-caps publisher
        // names. Real all-caps headlines normally contain more words or
        // headline punctuation, so retain those.
        let letters = title.filter(\.isLetter)
        let isAllCaps = !letters.isEmpty && letters.allSatisfy(\.isUppercase)
        let wordCount = title.split(whereSeparator: { $0.isWhitespace }).count
        // One-word labels ("ANDROID...", "SEARCH", publisher mastheads)
        // are overwhelmingly page chrome. Two/three-word all-caps labels are
        // directory entries even when an apostrophe or ellipsis is present.
        if wordCount < 2 || (isAllCaps && wordCount <= 3) { return false }
        return true
    }

    /// Shared with the merge migration so bad candidates saved by an older
    /// build disappear on the next refresh (bookmarks are preserved there).
    static func isPlausibleArticle(title: String, link: URL?, baseURL: URL) -> Bool {
        guard isHeadlineLike(title), let link else { return false }
        let canonical = canonicalized(link)
        return !isSamePage(canonical, as: baseURL)
            && !isDirectoryTarget(canonical)
            && !nonPageExtensions.contains(canonical.pathExtension.lowercased())
    }

    private static func canonicalized(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.fragment = nil
        let trackingNames = Set(["fbclid", "gclid", "mc_cid", "mc_eid", "ref", "source"])
        components.queryItems = components.queryItems?.filter { item in
            let name = item.name.lowercased()
            return !name.hasPrefix("utm_") && !trackingNames.contains(name)
        }
        if components.queryItems?.isEmpty == true { components.queryItems = nil }
        return components.url ?? url
    }

    private static func normalizedHost(_ url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func normalizedPath(_ url: URL) -> String {
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return path.lowercased()
    }

    private static func isSamePage(_ candidate: URL, as baseURL: URL) -> Bool {
        normalizedHost(candidate) == normalizedHost(baseURL)
            && normalizedPath(candidate) == normalizedPath(baseURL)
            && candidate.query == baseURL.query
    }

    /// Publisher-directory links usually point to a site's homepage; actual
    /// news links nearly always carry an article path or identifier.
    private static func isDirectoryTarget(_ url: URL) -> Bool {
        normalizedPath(url).isEmpty && url.query == nil
    }

    private static func isInsidePageChrome(_ element: Element) -> Bool {
        var current = element.parent()
        var hops = 0
        while let ancestor = current, hops < 8 {
            switch ancestor.tagName().lowercased() {
            case "nav", "header", "footer": return true
            case "body", "html": return false
            default: break
            }
            current = ancestor.parent()
            hops += 1
        }
        return false
    }
}
