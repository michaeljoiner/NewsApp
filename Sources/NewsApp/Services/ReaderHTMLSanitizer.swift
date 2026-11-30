import Foundation
import SwiftSoup

enum ReaderHTMLSanitizer {
    private static let mediaSelector = """
    img, picture, source, figure, object, embed, video, audio, canvas, iframe, svg,
    noscript, template, meta, link
    """

    static func sanitizeFragment(_ html: String) -> String {
        let withoutObjectPlaceholders = removeObjectPlaceholders(from: html)

        let sanitizedResult = SwiftSoupSafety.withParsedBodyFragment(withoutObjectPlaceholders) { document -> String in
            try document.select(mediaSelector).remove()
            try document.select("script, style").remove()
            try document.select("[aria-hidden=true]").remove()
            try document.select("[hidden]").remove()

            // Publisher boilerplate goes before the empty-block pass so a
            // wrapper that held only a CTA collapses with it.
            try removeBoilerplateBlocks(in: document)

            // Collapse blocks that used to host the media we just removed. Without
            // this, an audio embed wrapped in <figure><iframe/></figure> leaves an
            // empty <figure> behind that still pads vertical space, producing the
            // large blank gap users see between "Listen to this post:" and the
            // article body.
            try removeEmptyBlocks(in: document)

            return try document.body()?.html() ?? ""
        }
        guard let sanitized = sanitizedResult else {
            return fallbackSanitize(withoutObjectPlaceholders)
        }
        return removeObjectPlaceholders(from: sanitized).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Drop paragraph-level publisher boilerplate: "The post … appeared first
    /// on …" footers, link-only CTA paragraphs ("Read full article",
    /// "Comments"), follow-us/newsletter plugs, and inline "Continue reading …"
    /// anchors inside otherwise-real paragraphs (digest-style feeds).
    private static func removeBoilerplateBlocks(in document: SwiftSoup.Document) throws {
        let containerTags: Set<String> = ["p", "div", "section", "figure", "aside", "blockquote", "ul", "ol", "table"]
        for node in try document.select("p, div, section, aside, blockquote, li").array() {
            // Never judge a wrapper by its combined text — only leaf blocks.
            guard !node.children().contains(where: { containerTags.contains($0.tagName().lowercased()) }) else { continue }
            let text = ((try? node.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if FeedBoilerplate.isJunkBlock(text) {
                try? node.remove()
            }
        }
        // Anchors whose visible text is purely a CTA ("Continue reading …",
        // "Read more") vanish even when embedded in a real paragraph.
        for anchor in try document.select("a").array() {
            let text = ((try? anchor.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if FeedBoilerplate.isCTALinkText(text) {
                try? anchor.remove()
            }
        }
    }

    /// Iteratively remove `<p>`, `<div>`, `<section>`, `<figure>`, and `<aside>`
    /// nodes whose visible text and remaining children are empty (or just `<br>`).
    /// Two passes: the first wipes the most-deeply-nested empties, the second
    /// catches parents that became empty as a result.
    private static func removeEmptyBlocks(in document: SwiftSoup.Document) throws {
        let blockSelector = "p, div, section, figure, aside, blockquote"
        for _ in 0..<3 {
            let candidates = try document.select(blockSelector)
            var removedAny = false
            for node in candidates {
                let text = (try? node.text())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard text.isEmpty else { continue }
                // Keep blocks that still have non-br element children (e.g. nested
                // div with an image we want to preserve).
                let nonBrChildren = node.children().filter { $0.tagName().lowercased() != "br" }
                guard nonBrChildren.isEmpty else { continue }
                try? node.remove()
                removedAny = true
            }
            if !removedAny { break }
        }
    }

    private static func removeObjectPlaceholders(from html: String) -> String {
        html
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "&#65532;", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "&#xfffc;", with: "", options: .caseInsensitive)
    }

    private static func fallbackSanitize(_ html: String) -> String {
        var output = html
        output = output.replacingOccurrences(
            of: #"(?is)<(picture|figure|object|embed|video|audio|canvas|iframe|svg|noscript|template|script|style)\b[^>]*>.*?</\1>"#,
            with: "",
            options: .regularExpression
        )
        output = output.replacingOccurrences(
            of: #"(?is)<(img|source|meta|link)\b[^>]*>"#,
            with: "",
            options: .regularExpression
        )
        return removeObjectPlaceholders(from: output).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
