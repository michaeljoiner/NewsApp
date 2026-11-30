import Foundation
import SwiftSoup

/// Resolve responsive/lazy media before either extraction or sanitizing removes
/// source elements. Kept shared so feed HTML and scraped pages render alike.
enum ReaderMediaRepair {
    private static let renditionQueryNames: Set<String> = [
        "w", "h", "width", "height", "q", "quality", "dpr", "fm", "format"
    ]

    /// Stable identity for comparing media URLs. Some image services wrap the
    /// publisher URL in a path or a source query parameter. Only unwrap an
    /// explicit HTTP(S) URL; the source path and query remain significant.
    static func identityKey(for url: URL) -> String {
        var source = url.absoluteURL
        for _ in 0..<4 {
            guard let nested = explicitSourceURL(in: source), nested != source else { break }
            source = nested.absoluteURL
        }

        var components = URLComponents(url: source, resolvingAgainstBaseURL: true)
        let normalizedScheme = components?.scheme?.lowercased()
        let normalizedHost = components?.host?.lowercased()
        components?.scheme = normalizedScheme
        components?.fragment = nil
        components?.host = normalizedHost
        if let items = components?.queryItems {
            let identityItems = items.filter { !isRenditionQueryItem($0, among: items) }
            let names = identityItems.map { $0.name.lowercased() }
            components?.queryItems = Set(names).count == names.count
                ? identityItems.sorted { ($0.name.lowercased(), $0.value ?? "") < ($1.name.lowercased(), $1.value ?? "") }
                : identityItems
            if identityItems.isEmpty { components?.queryItems = nil }
        }
        return components?.string ?? source.absoluteString
    }

    private static let sourceQueryNames: Set<String> = [
        "url", "src", "source", "source_url", "sourceurl",
        "image", "image_url", "imageurl", "imgurl", "media_url", "mediaurl"
    ]

    private static func explicitSourceURL(in url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        let items = components.queryItems ?? []
        if !items.isEmpty {
            for (index, item) in items.enumerated() where sourceQueryNames.contains(item.name.lowercased()) {
                let otherItems = items.enumerated().filter { $0.offset != index }.map(\.element)
                guard otherItems.allSatisfy({ isRenditionQueryItem($0, among: otherItems) }) else { continue }
                if let value = item.value, let nested = decodedHTTPURL(value) { return nested }
            }
        }

        guard items.allSatisfy({ isRenditionQueryItem($0, among: items) }) else { return nil }
        let encodedPath = components.percentEncodedPath
        var path = encodedPath
        for _ in 0..<4 {
            if let nested = HTTPURL(in: path) { return nested }
            guard let decoded = path.removingPercentEncoding, decoded != path else { break }
            path = decoded
        }
        return HTTPURL(in: path)
    }

    private static func decodedHTTPURL(_ value: String) -> URL? {
        var candidate = value
        for _ in 0..<4 {
            if let url = HTTPURL(candidate) { return url }
            guard let decoded = candidate.removingPercentEncoding, decoded != candidate else { break }
            candidate = decoded
        }
        return HTTPURL(candidate)
    }

    private static func HTTPURL(in text: String) -> URL? {
        let http = text.range(of: "http://", options: .caseInsensitive)
        let https = text.range(of: "https://", options: .caseInsensitive)
        guard let start = [http, https].compactMap({ $0 }).min(by: { $0.lowerBound < $1.lowerBound }) else {
            return nil
        }
        return HTTPURL(String(text[start.lowerBound...]))
    }

    private static func HTTPURL(_ text: String) -> URL? {
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else { return nil }
        return url
    }

    private static func isRenditionQueryItem(_ item: URLQueryItem, among items: [URLQueryItem]) -> Bool {
        let name = item.name.lowercased()
        if renditionQueryNames.contains(name) { return true }
        if name == "resize" { return isDimensionPair(item.value) }
        guard name == "crop",
              ["1", "true", "yes", "default"].contains(item.value?.lowercased() ?? "") else { return false }

        let validNames = Set(items.compactMap { candidate -> String? in
            let candidateName = candidate.name.lowercased()
            guard ["w", "width", "h", "height"].contains(candidateName),
                  isPositiveNumber(candidate.value) else { return nil }
            return candidateName
        })
        let hasWidth = validNames.contains("w") || validNames.contains("width")
        let hasHeight = validNames.contains("h") || validNames.contains("height")
        return (hasWidth && hasHeight) || items.contains {
            $0.name.lowercased() == "resize" && isDimensionPair($0.value)
        }
    }

    private static func isPositiveNumber(_ value: String?) -> Bool {
        guard let value, let number = Double(value) else { return false }
        return number.isFinite && number > 0
    }

    private static func isDimensionPair(_ value: String?) -> Bool {
        guard let value else { return false }
        let pieces: [String]
        if value.contains(",") {
            pieces = value.components(separatedBy: ",")
        } else {
            pieces = value.lowercased().components(separatedBy: "x")
        }
        return pieces.count == 2 && pieces.allSatisfy { isPositiveNumber($0) }
    }

    static func largestCandidate(_ srcset: String) -> String? {
        guard !srcset.lowercased().contains("data:") else { return nil }
        let trimmed = srcset.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"(?:^|,\s*)(\S+)\s+([0-9]+(?:\.[0-9]+)?)(?:w|x)(?=\s*,|\s*$)"#
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(srcset.startIndex..<srcset.endIndex, in: srcset)
        let candidates = expression.matches(in: srcset, range: range).compactMap { match -> (String, Double)? in
            guard let urlRange = Range(match.range(at: 1), in: srcset),
                  let scoreRange = Range(match.range(at: 2), in: srcset),
                  let score = Double(srcset[scoreRange]) else { return nil }
            return (String(srcset[urlRange]), score)
        }
        if let largest = candidates.max(by: { $0.1 < $1.1 }) { return largest.0 }
        guard !trimmed.contains(where: \.isWhitespace),
              URL(string: trimmed) != nil else { return nil }
        return trimmed
    }

    static func repair(in root: Element) throws {
        for picture in try root.select("picture").array() {
            let existing = try picture.select("img").first()
            let img = try existing ?? Element(Tag.valueOf("img"), picture.getBaseUri())
            // Prefer the fallback image's responsive set; source-only pictures
            // still deserve a usable image when their publisher omits a fallback.
            if try img.attr("srcset").isEmpty && img.attr("data-srcset").isEmpty {
                for source in try picture.select("source").array() {
                    let set = try source.attr("srcset").isEmpty ? source.attr("data-srcset") : source.attr("srcset")
                    if !set.isEmpty {
                        try img.attr("srcset", set)
                        break
                    }
                }
            }
            if existing == nil { try picture.appendChild(img) }
        }
        for img in try root.select("img").array() {
            var src = try img.attr("src")
            for name in ["data-src", "data-lazy-src", "data-original", "data-url", "data-hi-res-src", "data-native-src"] {
                let value = try img.attr(name)
                if !value.isEmpty, !value.lowercased().hasPrefix("data:") { src = value; break }
            }
            let set = try img.attr("srcset").isEmpty ? img.attr("data-srcset") : img.attr("srcset")
            if let candidate = largestCandidate(set) { src = candidate }
            if !src.isEmpty { try img.attr("src", src) }
        }
    }
}
