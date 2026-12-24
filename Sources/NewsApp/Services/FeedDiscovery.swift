import Foundation
import SwiftSoup

enum FeedDiscoveryError: LocalizedError, Equatable {
    case invalidAddress
    case siteUnavailable
    case noUsableSource

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Enter a valid website or feed address."
        case .siteUnavailable:
            return "News App couldn’t load that website. Check your connection and the address, then try again."
        case .noUsableSource:
            return "The website loaded, but News App couldn’t find a feed or a reliable list of recent stories to follow. Try its home or news page, or paste its feed URL."
        }
    }
}

struct DiscoveredFeed: Hashable {
    var title: String
    var url: URL
}

/// A page with no feed of its own but an extractable article listing —
/// discovery's last stop before giving up. Carries the detection output so
/// the store can create the synthetic feed and its first articles without
/// fetching the page again.
struct ScrapedSiteCandidate: Sendable {
    var title: String
    var siteURL: URL
    var config: ScrapedFeedConfig
    var articles: [ScrapedArticle]
    var description: String?
}

struct FeedDiscoveryResult: Sendable {
    var siteURL: URL
    var feeds: [DiscoveredFeed]
    /// Only set when `feeds` is empty: a real feed always beats scraping.
    var scrapedCandidate: ScrapedSiteCandidate?

    init(siteURL: URL, feeds: [DiscoveredFeed], scrapedCandidate: ScrapedSiteCandidate? = nil) {
        self.siteURL = siteURL
        self.feeds = feeds
        self.scrapedCandidate = scrapedCandidate
    }
}

final class FeedDiscovery: @unchecked Sendable {

    private enum VerificationOutcome: Sendable {
        case verified(DiscoveredFeed)
        case rateLimited
        case notAFeed

        var feed: DiscoveredFeed? {
            if case .verified(let feed) = self { return feed }
            return nil
        }
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    func discover(from input: String) async throws -> FeedDiscoveryResult {
        let normalizedURL = try normalizeInput(input)

        if let youtubeFeed = await discoverYouTubeFeed(from: normalizedURL) {
            return FeedDiscoveryResult(siteURL: normalizedURL, feeds: [youtubeFeed])
        }

        // Platforms with deterministic feed URLs that never appear in their
        // page HTML (JS-rendered apps): construct and verify directly.
        let platformCandidates = platformFeedCandidates(for: normalizedURL)
        if !platformCandidates.isEmpty {
            let candidates = platformCandidates.map { DiscoveredFeed(title: $0.title, url: $0.url) }
            let (verified, sawRateLimit) = await verifyFeeds(candidates, limit: 4)
            if !verified.isEmpty {
                return FeedDiscoveryResult(siteURL: normalizedURL, feeds: verified)
            }
            // These URLs are structurally known-good (constructed from the
            // platform's documented pattern), so a rate-limit response means
            // "feed exists, server busy" — accept it rather than failing the
            // add. Reddit in particular 429s bursts of unauthenticated hits;
            // the refresh pipeline's backoff handles it fine afterward.
            if sawRateLimit {
                return FeedDiscoveryResult(siteURL: normalizedURL, feeds: candidates)
            }
        }

        // First, check if the input URL itself is a valid feed
        if case .verified(let feed) = await verifyFeed(url: normalizedURL) {
            return FeedDiscoveryResult(siteURL: normalizedURL, feeds: [feed])
        }

        // Fetch the page and look for autodiscovery links. The HTML is kept
        // around: if every feed-finding step fails it feeds the scrape
        // detection below without a second request.
        var feeds: [DiscoveredFeed] = []
        let pageHTML: String?
        do {
            pageHTML = try await fetchHTML(url: normalizedURL)
        } catch {
            pageHTML = nil
        }

        if let html = pageHTML {
          _ = SwiftSoupSafety.withParsedDocument(html) { document in

            // Look for standard autodiscovery links
            if let linkElements = try? document.select("link[rel=alternate]") {
                for link in linkElements.array() {
                    let type = (try? link.attr("type")) ?? ""
                    let href = (try? link.attr("href")) ?? ""
                    if type.contains("rss") || type.contains("atom") || type.contains("json") || type.contains("xml") {
                        if let absoluteURL = URL(string: href, relativeTo: normalizedURL)?.absoluteURL {
                            let title = (try? link.attr("title")) ?? absoluteURL.lastPathComponent
                            feeds.append(DiscoveredFeed(title: title, url: absoluteURL))
                        }
                    }
                }
            }

            // Also look for links with rel="feed" (less common but valid)
            if let feedLinks = try? document.select("link[rel=feed]") {
                for link in feedLinks.array() {
                    let href = (try? link.attr("href")) ?? ""
                    if let absoluteURL = URL(string: href, relativeTo: normalizedURL)?.absoluteURL {
                        let title = (try? link.attr("title")) ?? "Feed"
                        if !feeds.contains(where: { $0.url == absoluteURL }) {
                            feeds.append(DiscoveredFeed(title: title, url: absoluteURL))
                        }
                    }
                }
            }

            // Look for common feed links in the page content (a tags with feed URLs)
            if let anchors = try? document.select("a[href*=feed], a[href*=rss], a[href*=atom], a[href$=.xml]") {
                for anchor in anchors.array().prefix(5) { // Limit to avoid too many
                    let href = (try? anchor.attr("href")) ?? ""
                    if let absoluteURL = URL(string: href, relativeTo: normalizedURL)?.absoluteURL,
                       self.isLikelyFeedURL(absoluteURL),
                       !feeds.contains(where: { $0.url == absoluteURL }) {
                        let title = (try? anchor.text()) ?? absoluteURL.lastPathComponent
                        feeds.append(DiscoveredFeed(title: title.isEmpty ? "Feed" : title, url: absoluteURL))
                    }
                }
            }
          }
        }

        // If no feeds found via autodiscovery, probe common fallback URLs
        if feeds.isEmpty {
            feeds = await probeCommonFeedURLs(for: normalizedURL)
        }

        // Verify discovered feeds actually work (in parallel, with limit)
        if !feeds.isEmpty {
            feeds = await verifyFeeds(feeds, limit: 8).feeds
        }

        // No feed anywhere. Before failing, check whether the page itself
        // exposes an article listing (JSON-LD, Open Graph, repeating markup)
        // that can back a synthetic feed.
        var scrapedCandidate: ScrapedSiteCandidate?
        var loadedAWebPage = pageHTML != nil
        if feeds.isEmpty, let html = pageHTML,
           let detection = WebsiteScraper.detect(inHTML: html, baseURL: normalizedURL) {
            scrapedCandidate = ScrapedSiteCandidate(
                title: detection.pageTitle ?? htmlTitle(in: html) ?? normalizedURL.host ?? "Feed",
                siteURL: normalizedURL,
                config: detection.config,
                articles: detection.articles,
                description: detection.pageDescription
            )
        }

        // Client-rendered sites often ship an empty app shell to URLSession.
        // Pay for one offscreen WebKit load only after every feed and static
        // listing strategy failed, then run the exact same detector over the
        // hydrated DOM.
        if feeds.isEmpty, scrapedCandidate == nil,
           let html = await HydratedPageLoader.shared.hydratedHTML(url: normalizedURL) {
            loadedAWebPage = true
            if let detection = WebsiteScraper.detect(inHTML: html, baseURL: normalizedURL) {
                scrapedCandidate = ScrapedSiteCandidate(
                    title: detection.pageTitle ?? htmlTitle(in: html) ?? normalizedURL.host ?? "Feed",
                    siteURL: normalizedURL,
                    config: detection.config,
                    articles: detection.articles,
                    description: detection.pageDescription
                )
            }
        }

        if feeds.isEmpty, !loadedAWebPage {
            throw FeedDiscoveryError.siteUnavailable
        }

        return FeedDiscoveryResult(siteURL: normalizedURL, feeds: feeds, scrapedCandidate: scrapedCandidate)
    }

    private func htmlTitle(in html: String) -> String? {
        let title = SwiftSoupSafety.withParsedDocument(html, headOnly: true) { document in
            try document.title()
        }
        guard let title, !title.isEmpty else { return nil }
        let cleaned = FeedXMLParserDelegate.cleanInlineText(title)
        return cleaned.isEmpty ? nil : cleaned
    }

    // MARK: - URL Normalization

    private func normalizeInput(_ input: String) throws -> URL {
        var cleaned = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw FeedDiscoveryError.invalidAddress }

        // feed:// and feed: schemes (copied from other readers) wrap a normal
        // URL: "feed://example.com/rss" and "feed:https://example.com/rss".
        for prefix in ["feed://", "feed:"] where cleaned.lowercased().hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count))
            if !cleaned.lowercased().hasPrefix("http") {
                cleaned = "https://" + cleaned
            }
            break
        }

        // Remove trailing slashes for consistency
        while cleaned.hasSuffix("/") && cleaned.count > 1 {
            cleaned.removeLast()
        }

        if let url = URL(string: cleaned), url.scheme != nil,
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           url.host?.isEmpty == false {
            return url
        }
        if let url = URL(string: "https://\(cleaned)"), url.host?.isEmpty == false {
            return url
        }
        throw FeedDiscoveryError.invalidAddress
    }

    // MARK: - Platform shortcuts

    /// Deterministic feed URLs for platforms whose pages are JS-rendered (so
    /// autodiscovery finds nothing) or whose feeds live at conventional paths.
    private func platformFeedCandidates(for url: URL) -> [(title: String, url: URL)] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = path.split(separator: "/").map(String.init)
        var out: [(String, URL)] = []
        func add(_ title: String, _ string: String) {
            if let u = URL(string: string) { out.append((title, u)) }
        }

        switch true {
        case host == "reddit.com" || host.hasSuffix(".reddit.com"):
            // Any subreddit/user/front page has an .rss twin.
            add("Reddit: \(path.isEmpty ? "Front Page" : path)",
                "https://www.reddit.com/\(path.isEmpty ? "" : path + "/").rss")

        case host == "medium.com" && parts.count >= 1:
            // medium.com/@user and medium.com/publication → /feed/…
            if parts[0] != "feed" {
                add("Medium: \(parts[0])", "https://medium.com/feed/\(parts[0])")
            }

        case host.hasSuffix(".tumblr.com"):
            add("Tumblr: \(host)", "https://\(host)/rss")

        case host == "bsky.app" && parts.count >= 2 && parts[0] == "profile":
            add("Bluesky: \(parts[1])", "https://bsky.app/profile/\(parts[1])/rss")

        case host == "github.com" && parts.count >= 2:
            add("\(parts[0])/\(parts[1]) releases",
                "https://github.com/\(parts[0])/\(parts[1])/releases.atom")
            add("\(parts[0])/\(parts[1]) commits",
                "https://github.com/\(parts[0])/\(parts[1])/commits.atom")

        case parts.count == 1 && parts[0].hasPrefix("@"):
            // Mastodon-style profile on any instance: /@user → /@user.rss
            add("\(parts[0])@\(host)", "https://\(host)/\(parts[0]).rss")

        default:
            break
        }
        return out
    }

    // MARK: - Feed Detection

    private func isLikelyFeedURL(_ url: URL) -> Bool {
        let lower = url.absoluteString.lowercased()
        let feedIndicators = ["rss", "atom", "feed", "xml", "json"]
        return feedIndicators.contains { lower.contains($0) }
    }

    private func verifyFeed(url: URL) async -> VerificationOutcome {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(BrowserUserAgent.desktop, forHTTPHeaderField: "User-Agent")
        request.setValue("application/rss+xml, application/atom+xml, application/xml, application/json, text/xml, */*", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                if let http = response as? HTTPURLResponse, http.statusCode == 429 {
                    return .rateLimited
                }
                return .notAFeed
            }

            // Check content type
            let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            let isFeedContentType = contentType.contains("xml") ||
                                    contentType.contains("rss") ||
                                    contentType.contains("atom") ||
                                    contentType.contains("json")

            // Check content body for feed signatures. 4 KB window: some
            // feeds open with long comment/stylesheet prologs that pushed
            // the <rss>/<feed> tag past a 1 KB sniff.
            let preview = String(decoding: data.prefix(4000), as: UTF8.self).lowercased()
            let isFeedContent = preview.contains("<rss") ||
                               preview.contains("<feed") ||
                               preview.contains("<rdf:rdf") ||
                               preview.contains("\"version\"") ||  // JSON Feed
                               preview.contains("<?xml") && (preview.contains("<channel") || preview.contains("<entry"))

            if isFeedContentType || isFeedContent {
                // Extract title from feed if possible
                let title = extractFeedTitle(from: data) ?? url.host ?? "Feed"
                return .verified(DiscoveredFeed(title: title, url: url))
            }
        } catch {
            // URL doesn't work or isn't a feed
        }

        return .notAFeed
    }

    private func verifyFeeds(_ feeds: [DiscoveredFeed], limit: Int) async -> (feeds: [DiscoveredFeed], sawRateLimit: Bool) {
        let feedsToCheck = Array(feeds.prefix(limit))

        return await withTaskGroup(of: VerificationOutcome.self) { group in
            for feed in feedsToCheck {
                group.addTask {
                    await self.verifyFeed(url: feed.url)
                }
            }

            var verified: [DiscoveredFeed] = []
            var sawRateLimit = false
            for await result in group {
                switch result {
                case .verified(let feed):
                    verified.append(feed)
                case .rateLimited:
                    sawRateLimit = true
                case .notAFeed:
                    break
                }
            }
            return (verified, sawRateLimit)
        }
    }

    private func discoverYouTubeFeed(from url: URL) async -> DiscoveredFeed? {
        if let playlistID = youtubePlaylistID(in: url) {
            return await verifyYouTubePlaylistFeed(playlistID: playlistID)
        }

        guard isYouTubeChannelURL(url) else { return nil }

        if let channelID = youtubeChannelID(in: url),
           let feed = await verifyYouTubeFeed(channelID: channelID) {
            return feed
        }

        guard let html = try? await fetchHTML(url: url) else { return nil }
        let channelID = firstMatch(in: html, pattern: #"/feeds/videos\.xml\?channel_id=([A-Za-z0-9_-]+)"#)
            ?? firstMatch(in: html, pattern: #""externalId":"([A-Za-z0-9_-]+)""#)
        guard let channelID else { return nil }
        return await verifyYouTubeFeed(channelID: channelID)
    }

    private func isYouTubeChannelURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              host == "youtube.com" || host == "www.youtube.com" || host == "m.youtube.com" else {
            return false
        }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty else { return false }
        let first = path.split(separator: "/").first.map(String.init) ?? ""
        return first.hasPrefix("@") || first == "channel" || first == "c" || first == "user"
    }

    private func youtubePlaylistID(in url: URL) -> String? {
        guard let host = url.host?.lowercased(),
              host == "youtube.com" || host == "www.youtube.com" || host == "m.youtube.com",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let isPlaylistPage = path == "playlist"
            || path == "watch"
            || path.split(separator: "/").first == "playlist"
        guard isPlaylistPage else { return nil }
        return components.queryItems?.first(where: { $0.name == "list" })?.value
    }

    private func youtubeChannelID(in url: URL) -> String? {
        let parts = url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .map(String.init)
        guard parts.count >= 2, parts[0] == "channel" else { return nil }
        return parts[1]
    }

    private func verifyYouTubeFeed(channelID: String) async -> DiscoveredFeed? {
        guard let feedURL = URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelID)") else {
            return nil
        }
        return await verifyFeed(url: feedURL).feed
    }

    private func verifyYouTubePlaylistFeed(playlistID: String) async -> DiscoveredFeed? {
        guard let feedURL = URL(string: "https://www.youtube.com/feeds/videos.xml?playlist_id=\(playlistID)") else {
            return nil
        }
        return await verifyFeed(url: feedURL).feed
    }

    private func firstMatch(in string: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              let range = Range(match.range(at: 1), in: string) else {
            return nil
        }
        return String(string[range])
    }

    private func extractFeedTitle(from data: Data) -> String? {
        let content = String(decoding: data.prefix(5000), as: UTF8.self)

        // Try to extract <title> from RSS/Atom
        if let range = content.range(of: "<title>"),
           let endRange = content.range(of: "</title>", range: range.upperBound..<content.endIndex) {
            let title = String(content[range.upperBound..<endRange.lowerBound])
                .replacingOccurrences(of: "<![CDATA[", with: "")
                .replacingOccurrences(of: "]]>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty && title.count < 200 {
                return title
            }
        }

        // Try JSON Feed title
        if let data = content.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let title = json["title"] as? String {
            return title
        }

        return nil
    }

    // MARK: - Fallback URL Probing

    private func probeCommonFeedURLs(for baseURL: URL) async -> [DiscoveredFeed] {
        // Comprehensive list of common feed URL patterns
        let paths = [
            // Most common
            "/feed",
            "/feed.xml",
            "/rss",
            "/rss.xml",
            "/atom.xml",
            "/index.xml",

            // WordPress patterns
            "/feed/",
            "/feed/rss",
            "/feed/rss2",
            "/feed/atom",
            "/?feed=rss",
            "/?feed=rss2",
            "/?feed=atom",
            "/comments/feed",

            // Blogger/other patterns
            "/feeds/posts/default",
            "/rss/",
            "/atom/",
            "/rss.php",

            // Common alternatives
            "/feed.rss",
            "/feed.atom",
            "/index.rss",
            "/index.atom",
            "/blog/feed",
            "/blog/rss",
            "/blog.xml",
            "/posts.xml",
            "/posts.rss",
            "/articles.xml",
            "/news/feed",
            "/news/rss",
            "/news.xml",

            // Query string patterns
            "?format=rss",
            "?format=atom",
            "?format=feed",
            "?rss=1",
            "?atom=1",

            // Substack/Ghost/etc
            "/rss/",
            "/public/rss",

            // Tumblr
            "/rss",

            // Medium
            "/feed",

            // Jekyll/Hugo/static sites
            "/feed.xml",
            "/index.xml",
            "/sitemap.xml", // Sometimes contains feed info
        ]

        // Remove duplicates while preserving order
        var seen = Set<String>()
        let uniquePaths = paths.filter { seen.insert($0).inserted }

        // Build URLs
        let urls = uniquePaths.compactMap { path -> URL? in
            if path.hasPrefix("?") {
                // Query string - append to base URL
                var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true)
                let queryItems = path.dropFirst().split(separator: "=").map { String($0) }
                if queryItems.count == 2 {
                    components?.queryItems = [URLQueryItem(name: queryItems[0], value: queryItems[1])]
                }
                return components?.url
            } else {
                return URL(string: path, relativeTo: baseURL)?.absoluteURL
            }
        }

        // Probe URLs in parallel (limit concurrent requests)
        return await withTaskGroup(of: DiscoveredFeed?.self) { group in
            for url in urls.prefix(20) { // Limit to avoid hammering servers
                group.addTask {
                    await self.verifyFeed(url: url).feed
                }
            }

            var found: [DiscoveredFeed] = []
            for await result in group {
                if let feed = result {
                    found.append(feed)
                    // Return early once we find a few valid feeds
                    if found.count >= 3 {
                        group.cancelAll()
                        break
                    }
                }
            }
            return found
        }
    }

    // MARK: - HTTP Helpers

    private func fetchHTML(url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue(BrowserUserAgent.desktop, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw FeedDiscoveryError.siteUnavailable
        }
        // Cap at the parser's own limit — everything downstream (autodiscovery
        // links, scrape detection) lives near the top of the document anyway.
        return String(decoding: data.prefix(SwiftSoupSafety.maxParseBytes), as: UTF8.self)
    }
}
