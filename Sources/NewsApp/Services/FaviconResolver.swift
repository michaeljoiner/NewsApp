import Foundation

/// Finds the best available icon for a feed by cascading through sources:
///
/// 1. The icon the feed itself declared (RSS <image>, Atom <icon>/<logo>)
/// 2. <link rel="icon"> / <link rel="apple-touch-icon"> from the site's HTML
/// 3. /favicon.ico at the site root
/// 4. Google's favicon service (always resolvable, so resolution never fails)
///
/// Each candidate except the last is fetched and sniffed before being accepted,
/// because dead icon URLs are common (sites serve their 404 page with a 200
/// status) and a broken image in the sidebar is worse than the service fallback.
struct FaviconResolver: Sendable {
    /// Injected transport so tests can resolve against fixture bytes without
    /// touching the network. Returns nil for any failure — resolution treats
    /// every transport error as "candidate unavailable, try the next one".
    typealias DataLoader = @Sendable (URL) async -> (data: Data, response: HTTPURLResponse)?

    /// Icons larger than this are rejected; anything bigger is a mislabeled
    /// page asset, and AsyncImage would re-download it on every appearance.
    static let maxIconBytes = 1_500_000
    /// How many HTML-declared candidates to try before giving up on the page.
    /// Sites list many sizes; if the best three are dead the rest will be too.
    private static let maxHTMLCandidateChecks = 3

    private let load: DataLoader

    init(dataLoader: DataLoader? = nil) {
        if let dataLoader {
            load = dataLoader
        } else {
            let session: URLSession = {
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 10
                config.timeoutIntervalForResource = 15
                return URLSession(configuration: config)
            }()
            load = { url in
                var request = URLRequest(url: url)
                request.setValue("NewsApp/1.0 (macOS; RSS Reader)", forHTTPHeaderField: "User-Agent")
                guard let (data, response) = try? await session.data(for: request),
                      let http = response as? HTTPURLResponse else { return nil }
                return (data, http)
            }
        }
    }

    /// Resolve the icon for a feed. `feedIconURL` is the icon the feed's own
    /// XML declared, if any; `siteURL` is the site the feed belongs to.
    /// Always returns a URL when `siteURL` has a host (the service fallback
    /// needs one); returns nil only when there is nothing to work from.
    func resolveIconURL(feedIconURL: URL?, siteURL: URL?) async -> URL? {
        if let feedIconURL, await isUsableIcon(at: feedIconURL) {
            return feedIconURL
        }

        guard let siteURL, let host = siteURL.host else {
            return nil
        }

        if let declared = await htmlDeclaredIcon(for: siteURL) {
            return declared
        }

        if let root = URL(string: "/favicon.ico", relativeTo: siteURL)?.absoluteURL,
           await isUsableIcon(at: root) {
            return root
        }

        return FaviconService.url(for: host)
    }

    // MARK: - HTML <link rel> discovery

    private func htmlDeclaredIcon(for siteURL: URL) async -> URL? {
        guard let (data, response) = await load(siteURL),
              (200...299).contains(response.statusCode) else { return nil }
        // Icons are declared in <head>; cap what we hand the parser so a
        // multi-megabyte page body can't balloon this lookup.
        let html = String(decoding: data.prefix(SwiftSoupSafety.maxParseBytes), as: UTF8.self)
        let candidates = Self.iconLinkCandidates(inHTML: html, baseURL: siteURL)
        for candidate in candidates.prefix(Self.maxHTMLCandidateChecks) {
            if await isUsableIcon(at: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Icon URLs declared in the page head, best first. Apple touch icons come
    /// before rel="icon" because they are 180px where favicons are usually
    /// 16-32px, and the sidebar renders at 2x. Within each group the largest
    /// declared size wins; SVG counts as effectively unbounded.
    static func iconLinkCandidates(inHTML html: String, baseURL: URL) -> [URL] {
        struct Candidate {
            var url: URL
            var isTouchIcon: Bool
            var size: Int
        }

        let parsed: [Candidate]? = SwiftSoupSafety.withParsedDocument(html, headOnly: true) { document in
            var found: [Candidate] = []
            let links = try document.select("link[rel~=(?i)icon]")
            for link in links.array() {
                let rel = ((try? link.attr("rel")) ?? "").lowercased()
                // rel~= also matches unrelated values like "mask-icon", whose
                // targets are monochrome outlines that look wrong as feed icons.
                guard rel == "icon" || rel == "shortcut icon"
                    || rel == "apple-touch-icon" || rel == "apple-touch-icon-precomposed" else { continue }
                let href = (try? link.attr("href")) ?? ""
                guard !href.isEmpty,
                      let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
                      url.scheme == "http" || url.scheme == "https" || url.scheme == nil else { continue }
                let sizes = ((try? link.attr("sizes")) ?? "").lowercased()
                let type = ((try? link.attr("type")) ?? "").lowercased()
                let declaredSize = sizes.split(separator: "x").first.flatMap { Int($0) } ?? 0
                let isSVG = type.contains("svg") || url.path.lowercased().hasSuffix(".svg")
                found.append(Candidate(
                    url: url,
                    isTouchIcon: rel.hasPrefix("apple-touch-icon"),
                    size: isSVG ? Int.max : declaredSize
                ))
            }
            return found
        }
        guard var candidates = parsed else { return [] }

        candidates.sort { a, b in
            if a.isTouchIcon != b.isTouchIcon { return a.isTouchIcon }
            return a.size > b.size
        }
        var seen = Set<URL>()
        return candidates.compactMap { seen.insert($0.url).inserted ? $0.url : nil }
    }

    // MARK: - Validation

    private func isUsableIcon(at url: URL) async -> Bool {
        guard let (data, response) = await load(url),
              (200...299).contains(response.statusCode),
              !data.isEmpty, data.count <= Self.maxIconBytes else { return false }
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
        return Self.looksLikeImage(data: data, contentType: contentType)
    }

    /// Accept only responses that are plausibly an image. Content-Type alone
    /// isn't trusted for the reject path because /favicon.ico is frequently
    /// served as application/octet-stream — magic bytes settle it.
    static func looksLikeImage(data: Data, contentType: String?) -> Bool {
        if let contentType = contentType?.lowercased() {
            if contentType.contains("image") { return true }
            // A 200 with an HTML body is a soft 404; never accept it.
            if contentType.contains("html") { return false }
        }
        guard data.count >= 4 else { return false }
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return true }              // PNG
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return true }                    // JPEG
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return true }              // GIF
        if bytes.starts(with: [0x00, 0x00, 0x01, 0x00]) { return true }              // ICO
        if bytes.starts(with: [0x42, 0x4D]) { return true }                          // BMP
        if bytes.count >= 12,
           bytes[0...3] == [0x52, 0x49, 0x46, 0x46],
           bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return true }                 // WebP
        let textPrefix = String(decoding: data.prefix(256), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if textPrefix.hasPrefix("<svg") || textPrefix.hasPrefix("<?xml"), textPrefix.contains("<svg") {
            return true
        }
        return false
    }
}
