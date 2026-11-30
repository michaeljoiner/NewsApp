import Foundation
import SwiftSoup

/// Resolve feed-relative resources before the reader switches to the article
/// URL. Keep structural markup intact; the reader owns the final safe allowlist.
enum FeedMarkup {
    static func resolvingURLs(in html: String, baseURL: URL?) -> String {
        guard let baseURL else { return html }
        // Most feed bodies carry only absolute URLs. A SwiftSoup parse plus
        // re-serialization of every entry body was the single largest parse
        // cost; skip it when no URL attribute could change.
        guard containsRelativeURLAttribute(html) else { return html }
        return SwiftSoupSafety.withParsedBodyFragment(html) { document in
            for element in try document.select("*").array() {
                for attribute in ["href", "src", "poster", "data-src", "data-lazy-src", "data-original", "data-url"] where element.hasAttr(attribute) {
                    let raw = try element.attr(attribute)
                    guard !raw.hasPrefix("#"), let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL else { continue }
                    try element.attr(attribute, url.absoluteString)
                }
                for attribute in ["srcset", "data-srcset"] where element.hasAttr(attribute) {
                    try element.attr(attribute, resolvedSrcset(try element.attr(attribute), baseURL: baseURL))
                }
            }
            _ = document.outputSettings().prettyPrint(pretty: false)
            return try document.body()?.html() ?? html
        } ?? html
    }

    /// Attribute names `resolvingURLs` rewrites (lowercase ASCII).
    private static let urlAttributeNames: Set<[UInt8]> = Set([
        "href", "src", "poster", "data-src", "data-lazy-src", "data-original", "data-url",
        "srcset", "data-srcset"
    ].map { Array($0.utf8) })

    /// Conservative prefilter: true when any URL-bearing attribute holds a
    /// value that resolution could change. Values with a scheme (http:,
    /// data:, mailto:, tel:, javascript: ...) and fragments resolve to
    /// themselves, so a body containing only those is returned untouched.
    /// Protocol-relative `//host` values do change (they gain the base's
    /// scheme), as does anything unusual (entity-encoded values); both count
    /// as relative. A `name=value` in prose can only cause a false positive,
    /// which costs the SwiftSoup pass the prefilter would otherwise skip.
    ///
    /// Byte scan, not NSRegularExpression: the regex spent ~16 ms on a
    /// 77 KB body, more than the SwiftSoup parse it was meant to avoid.
    static func containsRelativeURLAttribute(_ html: String) -> Bool {
        var html = html
        return html.withUTF8 { bytes in
            let n = bytes.count
            var i = 0
            while i < n {
                guard bytes[i] == UInt8(ascii: "=") else { i += 1; continue }
                // Attribute name: letters and '-' immediately before '='
                // (optionally separated by spaces).
                var nameEnd = i
                while nameEnd > 0, isSpace(bytes[nameEnd - 1]) { nameEnd -= 1 }
                var nameStart = nameEnd
                while nameStart > 0, isNameByte(bytes[nameStart - 1]) { nameStart -= 1 }
                let nameLength = nameEnd - nameStart
                guard nameLength >= 3, nameLength <= 15 else { i += 1; continue }
                var name = [UInt8](repeating: 0, count: nameLength)
                for k in 0..<nameLength { name[k] = bytes[nameStart + k] | 0x20 }
                guard urlAttributeNames.contains(name) else { i += 1; continue }

                // Value: quoted or unquoted.
                var j = i + 1
                while j < n, isSpace(bytes[j]) { j += 1 }
                guard j < n else { return false }
                let valueStart: Int
                let valueEnd: Int
                if bytes[j] == UInt8(ascii: "\"") || bytes[j] == UInt8(ascii: "'") {
                    let quote = bytes[j]
                    var k = j + 1
                    while k < n, bytes[k] != quote { k += 1 }
                    valueStart = j + 1
                    valueEnd = k
                } else {
                    var k = j
                    while k < n, !isSpace(bytes[k]), bytes[k] != UInt8(ascii: ">") { k += 1 }
                    valueStart = j
                    valueEnd = k
                }
                let value = UnsafeBufferPointer(rebasing: bytes[valueStart..<valueEnd])
                let isSrcset = name.count >= 6 && name.suffix(6).elementsEqual("srcset".utf8)
                if isSrcset {
                    if srcsetHasRelativeCandidate(value) { return true }
                } else if isRelativeURLValue(value[...]) {
                    return true
                }
                i = max(valueEnd, i + 1)
            }
            return false
        }
    }

    private static func isSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
    }

    private static func isNameByte(_ b: UInt8) -> Bool {
        let lower = b | 0x20
        return (lower >= UInt8(ascii: "a") && lower <= UInt8(ascii: "z")) || b == UInt8(ascii: "-")
    }

    private static func srcsetHasRelativeCandidate(_ value: UnsafeBufferPointer<UInt8>) -> Bool {
        // resolvedSrcset leaves any srcset mentioning data: untouched.
        if value.count >= 5 {
            for k in 0...(value.count - 5) where value[k] | 0x20 == UInt8(ascii: "d")
                && value[k + 1] | 0x20 == UInt8(ascii: "a") && value[k + 2] | 0x20 == UInt8(ascii: "t")
                && value[k + 3] | 0x20 == UInt8(ascii: "a") && value[k + 4] == UInt8(ascii: ":") {
                return false
            }
        }
        var k = 0
        while k < value.count {
            // Each candidate: skip separators, take the URL up to whitespace
            // or a comma, then skip its descriptor to the next comma.
            while k < value.count, isSpace(value[k]) || value[k] == UInt8(ascii: ",") { k += 1 }
            let start = k
            while k < value.count, !isSpace(value[k]), value[k] != UInt8(ascii: ",") { k += 1 }
            if k > start, isRelativeURLValue(value[start..<k]) { return true }
            while k < value.count, value[k] != UInt8(ascii: ",") { k += 1 }
        }
        return false
    }

    private static func isRelativeURLValue(_ raw: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        var index = raw.startIndex
        while index < raw.endIndex, isSpace(raw[index]) { index += 1 }
        guard index < raw.endIndex else { return false }
        let first = raw[index]
        if first == UInt8(ascii: "#") { return false }
        if first == UInt8(ascii: "&") { return true }
        if first == UInt8(ascii: "/") { return true } // path-absolute or //host
        // RFC 3986 scheme: ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ) ":"
        let lower = first | 0x20
        guard lower >= UInt8(ascii: "a"), lower <= UInt8(ascii: "z") else { return true }
        index += 1
        while index < raw.endIndex {
            let b = raw[index]
            if b == UInt8(ascii: ":") { return false }
            let l = b | 0x20
            let isSchemeByte = (l >= UInt8(ascii: "a") && l <= UInt8(ascii: "z"))
                || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || b == UInt8(ascii: "+") || b == UInt8(ascii: "-") || b == UInt8(ascii: ".")
            if !isSchemeByte { return true }
            index += 1
        }
        return true
    }

    static func resolvedSrcset(_ value: String, baseURL: URL?) -> String {
        // Data URLs contain commas; leave those untouched for the reader's
        // resource policy rather than accidentally interpreting them as links.
        guard !value.lowercased().contains("data:") else { return value }
        return value.split(separator: ",").map { candidate in
            let parts = candidate.split(whereSeparator: \.isWhitespace)
            guard let source = parts.first,
                  let url = URL(string: String(source), relativeTo: baseURL)?.absoluteURL else { return String(candidate) }
            return ([url.absoluteString] + parts.dropFirst().map(String.init)).joined(separator: " ")
        }.joined(separator: ", ")
    }
}
