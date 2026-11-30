import Foundation
import SwiftSoup

/// Removes publisher metadata leaked into the opening of an extracted article.
/// It deliberately relies on document structure instead of publisher names.
enum ReaderMetadataCleanup {
    private static let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    private static let protectedBlocks: Set<String> = ["figure", "figcaption", "blockquote", "table", "dl", "details", "pre", "code"]
    private static let blockTags: Set<String> = [
        "p", "div", "section", "article", "blockquote", "li", "figure", "figcaption",
        "h1", "h2", "h3", "h4", "h5", "h6", "pre", "td", "th", "dd", "dt", "ul", "ol",
        "table", "aside", "header", "main", "tr", "dl", "address", "details", "summary"
    ]

    /// Metadata is a preamble. The bounded opening scan leaves identical
    /// shapes later in a story alone, where they may be prose or a footnote.
    static func removeLeadingMetadata(in root: Element, byline: String?) throws {
        let normalizedByline = normalized(byline ?? "")
        var pendingKicker: Element?

        for element in try leadingBlocks(in: root, limit: 10, normalizedByline: normalizedByline) {
            guard element.parent() != nil else { continue }
            let text = squish(try element.text())
            if headings.contains(element.tagName()) || protectedBlocks.contains(element.tagName()) { break }
            guard !text.isEmpty else { continue }

            if isMetadata(element, text: text, normalizedByline: normalizedByline) {
                // An author alone does not prove the preceding text is a
                // kicker: it might be a genuine dek. Publication metadata
                // supplies a second independent signal for the short label.
                if isPublicationMetadata(element, text: text) {
                    if let pendingKicker, pendingKicker.parent() != nil { try pendingKicker.remove() }
                    pendingKicker = nil
                }
                try element.remove()
                continue
            }

            // A short non-heading label before proven metadata is a kicker
            // (for example, "In Brief"). Actual headings and prose stop the
            // scan and are never inferred to be metadata from their wording.
            if pendingKicker == nil, isPossibleKicker(element, text: text) {
                pendingKicker = element
                continue
            }
            break
        }
    }

    /// Some layouts put the lead video or photo, with its caption, ahead of
    /// the author card, so the caption (a protected block) ends the leading
    /// scan before the card is reached. Look for author cards anywhere before
    /// the first real body paragraph; paragraphs inside captions and figures
    /// do not count as body. Same strict card test as above, so ordinary
    /// illustrated lists are left alone.
    static func removeEarlyAuthorCards(in root: Element, byline: String?) throws {
        let normalizedByline = normalized(byline ?? "")
        let candidates = try root.select("ul, ol, div, section, aside").array().filter { element in
            (try? element.select("img").isEmpty()) == false
        }
        guard !candidates.isEmpty else { return }
        let all = try root.getAllElements().array()
        var order: [ObjectIdentifier: Int] = [:]
        for (index, element) in all.enumerated() { order[ObjectIdentifier(element)] = index }

        var bodyStart = Int.max
        for element in all where element.tagName() == "p" {
            guard squish((try? element.text()) ?? "").count >= 80 else { continue }
            var inCaption = false
            var ancestor = element.parent()
            while let current = ancestor {
                if ["figure", "figcaption", "blockquote", "aside", "li"].contains(current.tagName())
                    || attributeContains(current, "class", anyOf: ["caption", "figure", "gallery"]) {
                    inCaption = true
                    break
                }
                ancestor = current.parent()
            }
            if !inCaption, let index = order[ObjectIdentifier(element)] {
                bodyStart = index
                break
            }
        }

        var removed: [Element] = []
        for element in candidates {
            guard let index = order[ObjectIdentifier(element)], index < bodyStart else { continue }
            guard element.parent() != nil, !removed.contains(where: { $0 === element || isDescendant(element, of: $0) }) else { continue }
            // Only the tight list/card shapes; never a generic div wrapper
            // that merely contains the card plus other content.
            guard ["ul", "ol"].contains(element.tagName()) || ((try? element.select("p").isEmpty()) ?? false),
                  isAuthorProfileContainer(element, normalizedByline: normalizedByline) else { continue }
            removed.append(element)
        }
        for element in removed {
            let parent = element.parent()
            try element.remove()
            if let parent, parent.children().isEmpty(), squish((try? parent.text()) ?? "").isEmpty { try? parent.remove() }
        }
    }

    private static func isDescendant(_ element: Element, of ancestor: Element) -> Bool {
        var current = element.parent()
        while let node = current {
            if node === ancestor { return true }
            current = node.parent()
        }
        return false
    }

    private static func leadingBlocks(in root: Element, limit: Int, normalizedByline: String) throws -> [Element] {
        // A bounded, depth-first walk keeps source order without materializing
        // the page's entire descendant list. Inline nodes never become their
        // own candidates, so wrapper text is not selected twice.
        var result: [Element] = []
        var visited = 0
        func walk(_ parent: Element) throws {
            for child in parent.children() {
                guard result.count < limit, visited < 40 else { return }
                visited += 1
                let tag = child.tagName()
                // Some publishers put the author avatar, name, and a bio or
                // social-link list in one card. Treat the card as one opening
                // candidate before descending into its list; otherwise the
                // list becomes a content boundary and the card leaks through.
                if isAuthorProfileContainer(child, normalizedByline: normalizedByline) {
                    result.append(child)
                    continue
                }
                // A bare lead image sits above the byline on many layouts;
                // step over it rather than ending the preamble there. A
                // captioned figure is content and still ends the preamble.
                if tag == "figure", result.isEmpty,
                   squish((try? child.select("figcaption").text()) ?? "").isEmpty {
                    continue
                }
                // These are meaningful content boundaries. A caption, quote,
                // table cell, footnote, or disclosure never belongs to a
                // leading metadata preamble.
                if protectedBlocks.contains(tag) {
                    result.append(child)
                    return
                }
                if ["ul", "ol"].contains(tag) {
                    result.append(child) // never inspect individual <li>s
                    continue
                }
                if headings.contains(tag) || ["p", "address", "time"].contains(tag) {
                    result.append(child)
                    continue
                }
                if ["div", "section", "article", "header", "main", "aside"].contains(tag) {
                    if child.children().contains(where: { blockTags.contains($0.tagName()) }) {
                        try walk(child)
                    } else {
                        result.append(child)
                    }
                } else if child.children().isEmpty(), !(try child.text()).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result.append(child)
                } else {
                    try walk(child)
                }
            }
        }
        try walk(root)
        return result
    }

    private static func isMetadata(_ element: Element, text: String, normalizedByline: String) -> Bool {
        if isAuthorProfileContainer(element, normalizedByline: normalizedByline) { return true }
        guard text.count <= 180 else { return false }
        if !normalizedByline.isEmpty && authorValue(text) == authorValue(normalizedByline) { return true }
        if hasSemanticAuthorMarkup(element), isCompactMetadataValue(text) { return true }
        if ["ul", "ol"].contains(element.tagName()) { return false }
        return isPublicationMetadata(element, text: text)
    }

    private static func hasSemanticAuthorMarkup(_ element: Element) -> Bool {
        if isAuthorElement(element) { return true }
        let text = authorValue((try? element.text()) ?? "")
        return semanticDescendants(in: element).contains {
            isAuthorElement($0) && authorValue((try? $0.text()) ?? "") == text
        }
    }

    /// A long biography is not itself metadata. It is removable only when it
    /// is part of an opening author card with a small portrait, a compact
    /// author value, and a list-shaped profile detail. This deliberately
    /// excludes containers with article paragraphs, headings, or figures.
    private static func isAuthorProfileContainer(_ element: Element, normalizedByline: String) -> Bool {
        guard ["div", "section", "article", "aside", "ul", "ol"].contains(element.tagName()) else { return false }
        guard hasPortraitImage(element) else { return false }
        let isList = ["ul", "ol"].contains(element.tagName())
        guard isList || ((try? element.select("ul, ol").isEmpty()) == false) else { return false }
        guard !hasSubstantiveContentBoundary(element) else { return false }

        let text = normalized((try? element.text()) ?? "")
        guard text.count <= 700 else { return false }
        // Readability strips ESPN's useful classes and author name, leaving a
        // nested list whose only lead content is a 40px portrait and the bio.
        // A nested list plus portrait-only lead item is still an author-card
        // shape; ordinary lists have visible lead text or article boundaries.
        if hasPortraitOnlyNestedListShape(element) && hasBiographyLanguage(text) { return true }
        if hasCompactSemanticAuthorValue(element) { return true }
        guard !normalizedByline.isEmpty else { return false }
        return hasExactBylineValue(element, normalizedByline: normalizedByline)
    }

    private static func hasPortraitImage(_ element: Element) -> Bool {
        guard let images = try? element.select("img") else { return false }
        return images.array().contains { image in
            if attributeContains(image, "class", anyOf: ["avatar", "portrait", "mugshot", "author"]) { return true }
            let width = Int((try? image.attr("width")) ?? "")
            let height = Int((try? image.attr("height")) ?? "")
            return (width ?? 0) > 0 && (height ?? 0) > 0 && (width ?? 0) <= 160 && (height ?? 0) <= 160
        }
    }

    private static func hasSubstantiveContentBoundary(_ element: Element) -> Bool {
        guard let content = try? element.select("p, h1, h2, h3, h4, h5, h6, figure, figcaption, blockquote, table, pre") else { return true }
        return content.array().contains { candidate in
            let text = squish((try? candidate.text()) ?? "")
            return candidate.tagName() != "p" || !text.isEmpty
        }
    }

    private static func hasPortraitOnlyNestedListShape(_ element: Element) -> Bool {
        guard ["ul", "ol"].contains(element.tagName()) else { return false }
        guard let nestedLists = try? element.select("ul, ol"), nestedLists.array().contains(where: { $0 != element }) else { return false }
        guard let directItems = try? element.select("> li"), directItems.count == 1, let item = directItems.first() else { return false }
        guard squish((try? item.ownText()) ?? "").isEmpty else { return false }

        // The list item may have a wrapper paragraph around the avatar, but
        // that wrapper must not contain article text. This is what separates
        // an anonymized reader author card from a real illustrated list item.
        guard let paragraphs = try? item.select("p") else { return false }
        return paragraphs.array().allSatisfy { squish((try? $0.text()) ?? "").isEmpty }
    }

    private static func hasBiographyLanguage(_ text: String) -> Bool {
        let lower = normalized(text)
        let roles = ["reporter", "journalist", "editor", "correspondent", "columnist", "writer", "producer", "anchor"]
        let careerCues = ["covered", "previously", "worked", "joined", "based", "reports for", "reporting on"]
        return roles.contains(where: lower.contains) && careerCues.contains(where: lower.contains)
    }

    private static func hasCompactSemanticAuthorValue(_ element: Element) -> Bool {
        ([element] + semanticDescendants(in: element)).contains {
            isAuthorElement($0) && isCompactAuthorProfileValue((try? $0.text()) ?? "")
        }
    }

    private static func isCompactAuthorProfileValue(_ text: String) -> Bool {
        guard text.count <= 140, text.split(whereSeparator: { $0.isWhitespace }).count <= 20 else { return false }
        // Author rows often carry a clock time, so unlike generic metadata a
        // colon is permitted here. Sentence-ending punctuation still means
        // this is prose rather than a name/date row.
        return !text.contains(".") && !text.contains("!") && !text.contains("?")
    }

    private static func hasExactBylineValue(_ element: Element, normalizedByline: String) -> Bool {
        semanticDescendants(in: element).contains {
            let text = normalized((try? $0.text()) ?? "")
            return authorValue(text) == authorValue(normalizedByline)
        }
    }

    private static func hasSemanticDateMarkup(_ element: Element) -> Bool {
        if isDateElement(element) { return true }
        let text = normalized((try? element.text()) ?? "")
        let value = labeledDateValue(text) ?? text
        return semanticDescendants(in: element).contains {
            isDateElement($0) && normalized((try? $0.text()) ?? "") == value
        }
    }

    private static func attributeContains(_ element: Element, _ attribute: String, anyOf needles: [String]) -> Bool {
        let value = ((try? element.attr(attribute)) ?? "").lowercased()
        let tokens = value.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return needles.contains { tokens.contains($0) }
    }

    private static func semanticDescendants(in element: Element) -> [Element] {
        // Only inspect compact candidate blocks; cap even malformed markup.
        var pending = Array(element.children().prefix(40))
        var result: [Element] = []
        while let next = pending.popLast(), result.count < 40 {
            result.append(next)
            pending.append(contentsOf: next.children().prefix(max(0, 40 - result.count - pending.count)))
        }
        return result
    }

    private static func isAuthorElement(_ element: Element) -> Bool {
        attributeContains(element, "class", anyOf: ["author", "authors", "byline", "contributor", "contributors"]) ||
        attributeContains(element, "id", anyOf: ["author", "authors", "byline", "contributor", "contributors"]) ||
        attributeContains(element, "rel", anyOf: ["author"]) ||
        attributeContains(element, "itemprop", anyOf: ["author"])
    }

    private static func isDateElement(_ element: Element) -> Bool {
        (element.tagName() == "time" && element.hasAttr("datetime")) ||
        attributeContains(element, "itemprop", anyOf: ["datepublished", "datemodified", "datecreated"])
    }

    private static func isPublicationMetadata(_ element: Element, text: String) -> Bool {
        let lower = normalized(text)
        if isDateLabel(lower) || FeedBoilerplate.isBareDateLine(text) { return true }
        if let value = labeledDateValue(lower), FeedBoilerplate.isBareDateLine(value) { return true }
        return text.count <= 100 && hasSemanticDateMarkup(element)
    }

    private static func authorValue(_ text: String) -> String {
        let value = normalized(text)
        for prefix in ["written by ", "reported by ", "by "] where value.hasPrefix(prefix) {
            return String(value.dropFirst(prefix.count))
        }
        return value
    }

    private static func labeledDateValue(_ lower: String) -> String? {
        for label in ["posted", "published", "updated"] where lower.hasPrefix(label) {
            var remainder = String(lower.dropFirst(label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.hasPrefix("on") { remainder = String(remainder.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines) }
            if remainder.hasPrefix(":") { remainder = String(remainder.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
            return remainder
        }
        return nil
    }

    private static func isDateLabel(_ lower: String) -> Bool {
        ["posted", "posted:", "published", "published:", "updated", "updated:"].contains(lower)
    }

    private static func isPossibleKicker(_ element: Element, text: String) -> Bool {
        guard ["p", "div", "span", "section"].contains(element.tagName()), text.count <= 50 else { return false }
        guard text.split(whereSeparator: { $0.isWhitespace }).count <= 6 else { return false }
        return !text.contains(".") && !text.contains("!") && !text.contains("?") && !text.contains(":")
    }

    /// Semantic inline markup alone is insufficient: a real paragraph can
    /// contain an author link or a time element. The surrounding block must
    /// itself read as a compact metadata value before it can be deleted.
    private static func isCompactMetadataValue(_ text: String) -> Bool {
        guard text.count <= 100, text.split(whereSeparator: { $0.isWhitespace }).count <= 14 else { return false }
        return !text.contains(".") && !text.contains("!") && !text.contains("?") && !text.contains(":")
    }

    private static func normalized(_ text: String) -> String { squish(text).lowercased() }
    private static func squish(_ text: String) -> String { text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
}
