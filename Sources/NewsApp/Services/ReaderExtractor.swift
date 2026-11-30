import Foundation
import SwiftSoup

struct ReaderContent: Sendable {
    var title: String
    var byline: String?
    var text: String
    var leadImageURL: URL?
    var contentHTML: String?
}

/// Tier-1 page extraction: the statically fetched article page, parsed with
/// SwiftSoup, reduced to the story.
///
/// Picks the content container the way Readability does — paragraph text
/// mass scored up the ancestor chain, discounted by link density — and then
/// keeps that container's *structure*: headings, lists, tables, block
/// quotes, figures with captions, code. The reader document renders that
/// markup directly, so a story extracted here looks like the page's own
/// formatting rather than a run of plain paragraphs. `text` is derived from
/// the same markup, so the two payloads always agree.
final class ReaderExtractor: @unchecked Sendable {
    /// Lightweight extraction of just the og:image URL without full content parsing.
    static func extractOGImage(from html: String, baseURL: URL?) -> URL? {
        let content = SwiftSoupSafety.withParsedDocument(html, headOnly: true) { document in
            OpenGraphExtractor.metaContent("og:image", in: document)
        }
        guard let content = content ?? nil, !content.isEmpty else { return nil }
        return URL(string: content, relativeTo: baseURL)?.absoluteURL
    }

    func extract(from html: String, baseURL: URL?) throws -> ReaderContent {
        guard let result = SwiftSoupSafety.withParsedDocument(html, { document in
            try Self.extractContent(document: document, baseURL: baseURL)
        }) else {
            throw NSError(domain: "ReaderExtractor", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to parse article HTML"])
        }
        return result
    }

    // MARK: - Selectors

    /// Page chrome and non-story furniture, removed before scoring. Matched
    /// on the parsed tree (not <head>), so og/meta reads are unaffected.
    /// Structural junk-container removal (the substring class/id matches)
    /// catches bylines and staff author cards, "leave your feedback" and
    /// share/social rails, newsletter and promo boxes, "Related"/recirc
    /// link lists, affiliate disclaimers, comment threads, native-ad slots.
    private static let chromeSelector = """
    script, style, nav, footer, noscript, iframe, form, header, button, input, select, textarea, dialog, \
    [role=contentinfo], [role=navigation], [role=banner], [role=dialog], [role=complementary], \
    .advert, .ads, .ad, .subscribe, .cookie, \
    [class*=byline], [class*=author-card], [class*=author-bio], [class*=authorbio], \
    [class*=feedback], [class*=newsletter], [class*=promo], [class*=related], \
    [class*=recirc], [class*=affiliate-disclaimer], .share, .social, [class*=share-rail], [class*=share-button], [class*=share-tool], [class*=social-share], \
    [class*=loop-card], [class*=native-ad], [id*=comments], [class*=comments], \
    [class*=breadcrumb], [class*=cookie-banner], [class*=ad-slot], [class*=ad-container], \
    [class*=advertisement], [class*=skip-link], [class*=site-header], [class*=site-footer], [class*=masthead]
    """

    /// Media and metadata that never belong in the story body. Images,
    /// pictures, figures and captions are deliberately NOT here anymore:
    /// the reader document shows them.
    private static let nonContentSelector = """
    object, embed, video, audio, canvas, svg, template, meta, link, track, source, \
    [aria-hidden=true], [hidden]
    """

    private static let negativePattern = try! NSRegularExpression(
        pattern: "(?i)-ad-|hidden|^hid$| hid$| hid |^hid |banner|combx|comment|com-|contact|footer|gdpr|masthead|media|meta|outbrain|promo|related|scroll|share|shoutbox|sidebar|skyscraper|sponsor|shopping|tags|tool|widget|newsletter|subscribe|signup|sign-up|popup|modal|cookie|consent|taboola|recommend|trending|most-read|most-popular"
    )
    private static let positivePattern = try! NSRegularExpression(
        pattern: "(?i)article|body|content|entry|hentry|h-entry|main|page|pagination|post|text|blog|story"
    )
    private static let unlikelyCandidates = try! NSRegularExpression(
        pattern: "(?i)-ad-|ai2html|banner|breadcrumbs|combx|comment|community|cover-wrap|disqus|extra|footer|gdpr|header|legends|menu|related|remark|replies|rss|shoutbox|sidebar|skyscraper|social|sponsor|supplemental|ad-break|agegate|pagination|pager|popup|yom-remote"
    )
    private static let okMaybeCandidate = try! NSRegularExpression(
        pattern: "(?i)and|article|body|column|content|main|shadow"
    )

    private static let blockTags: Set<String> = [
        "p", "div", "section", "article", "blockquote", "li", "figure", "figcaption", "h1", "h2", "h3", "h4",
        "h5", "h6", "pre", "td", "th", "dd", "dt", "ul", "ol", "table", "aside", "header", "main", "tr",
        "tbody", "thead", "tfoot", "hr", "dl", "address", "details", "summary"
    ]

    // MARK: - Extraction

    private static func extractContent(document: Document, baseURL: URL?) throws -> ReaderContent {
        // Strip page chrome BEFORE picking a title: the h1 fallback below is
        // document-wide, so on og:title-less pages a masthead <header><h1>
        // (the site name) would otherwise beat the article's own headline.
        // og/meta tags live in <head>, which these selectors don't touch.
        let byline = (try? document.select("meta[name=author]").first()?.attr("content"))
            ?? (try? document.select(".byline").first()?.text())
        // Article headers contain the real headline/dek. Unwrap them before
        // removing site headers; retain the text and author metadata.
        for header in try document.select("article header, main header, article footer").array() {
            try header.unwrap()
        }
        try ReaderMediaRepair.repair(in: document)
        try document.select(chromeSelector).remove()

        // OG reads go through OpenGraphExtractor so the widespread name=og:
        // authoring mistake is tolerated here the same as in discovery.
        let title = OpenGraphExtractor.metaContent("og:title", in: document)
            ?? ((try? document.select("h1").first()?.text()) ?? nil)
            ?? ((try? document.title()) ?? nil)
            ?? "Article"



        let leadImage = OpenGraphExtractor.metaContent("og:image", in: document)
        let leadImageURL = leadImage.flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }

        // This pass strips <meta> elements, so it must stay AFTER the
        // og:title/author/og:image reads above.
        try document.select(nonContentSelector).remove()

        guard let body = document.body() else {
            return ReaderContent(title: title, byline: byline, text: "", leadImageURL: leadImageURL, contentHTML: nil)
        }

        let root = try chooseContentRoot(in: body)
        try cleanContentRoot(root, title: title, baseURL: baseURL, byline: byline)

        _ = document.outputSettings().prettyPrint(pretty: false)
        var html = try root.html().trimmingCharacters(in: .whitespacesAndNewlines)
        var text = ReaderCleaner.clean(HTMLText.paragraphText(from: root))

        // Scoring found nothing usable (pages that are one big div of text
        // nodes, or paragraph-less markup): fall back to every paragraph in
        // the likeliest container. A root that is merely small (a widget
        // outscored a script-built story) only yields to a semantic
        // <article>/<main> holding far more text — never to the whole body.
        let semanticContainer = try body.select("article").first() ?? body.select("main").first()
        if text.count >= 80, text.count < 1200, let container = semanticContainer, container !== root {
            // Keep the container's structure (headings, figures, lists)
            // and give it the same cleanup the chosen root had.
            try cleanContentRoot(container, title: title, baseURL: baseURL, byline: byline)
            let containerText = ReaderCleaner.clean(HTMLText.paragraphText(from: container))
            if containerText.count > text.count * 3 {
                text = containerText
                html = try container.html().trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else if text.count < 80 {
            let container = semanticContainer ?? body
            let paragraphs = try container.select("p").array()
            var texts: [String] = []
            var markup: [String] = []
            var previousKey: String?
            for paragraph in paragraphs {
                let paragraphText = try paragraph.text().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !paragraphText.isEmpty else { continue }
                let key = paragraphText.lowercased()
                if key == previousKey { continue }
                previousKey = key
                texts.append(paragraphText)
                markup.append("<p>\(try paragraph.html())</p>")
            }
            let fallbackText = texts.isEmpty ? ((try? container.text()) ?? "") : texts.joined(separator: "\n\n")
            let cleanedFallback = ReaderCleaner.clean(fallbackText.trimmingCharacters(in: .whitespacesAndNewlines))
            if cleanedFallback.count > max(text.count * 3, 80) || (text.count < 80 && cleanedFallback.count > text.count) {
                text = cleanedFallback
                html = markup.joined(separator: "\n")
            }
        }

        return ReaderContent(
            title: title,
            byline: byline,
            text: text,
            leadImageURL: leadImageURL,
            contentHTML: html.isEmpty ? nil : html
        )
    }

    // MARK: Candidate scoring (Readability's core, on SwiftSoup)

    private final class Candidate {
        let element: Element
        var score: Double
        /// First-seen order, so equal scores rank by document position
        /// rather than by dictionary (memory-address) order.
        let order: Int
        init(element: Element, score: Double, order: Int) {
            self.element = element
            self.score = score
            self.order = order
        }
    }

    private static func chooseContentRoot(in body: Element) throws -> Element {
        var candidates: [ObjectIdentifier: Candidate] = [:]

        // Paragraph-like text carriers. Divs whose children are inline-only
        // are treated as paragraphs too (many CMSes never emit <p>).
        let carriers = try body.select("p, td, pre, blockquote, li, h2, h3, h4, dd, figcaption, div").array()
        for element in carriers.prefix(4000) {
            if element.tagName() == "div", hasBlockChildren(element) { continue }
            let text = try element.text()
            let length = text.count
            guard length >= 25 else { continue }
            guard let parent = element.parent() else { continue }
            // Ancestors: parent (full), grandparent (half), great-grandparent (third).
            var ancestor: Element? = parent
            var level = 0
            while let current = ancestor, level < 3, current.tagName() != "body", current.tagName() != "html" {
                if unlikely(current) { break }
                let id = ObjectIdentifier(current)
                let candidate = candidates[id] ?? Candidate(element: current, score: initialScore(for: current), order: candidates.count)
                candidates[id] = candidate
                var contentScore = 1.0
                contentScore += Double(text.split(separator: ",").count - 1)
                contentScore += Double(min(length / 100, 3))
                // Headings carry less weight than body copy.
                if element.tagName().hasPrefix("h") { contentScore *= 0.5 }
                let divisor: Double = level == 0 ? 1 : (level == 1 ? 2 : Double(level) * 3)
                candidate.score += contentScore / divisor
                ancestor = current.parent()
                level += 1
            }
        }

        guard !candidates.isEmpty else { return body }

        var ranked: [Candidate] = []
        for candidate in candidates.values {
            let density = try linkDensity(candidate.element)
            candidate.score *= (1 - density)
            ranked.append(candidate)
        }
        ranked.sort { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        var top = ranked[0]

        // Readability's parent climb: if an ancestor holds most of the top
        // candidate's score and more text, the story is split across
        // siblings (multi-part bodies, ad-break wrappers) — widen to it.
        var parent = top.element.parent()
        let threshold = top.score / 3
        while let current = parent, current.tagName() != "body", current.tagName() != "html" {
            guard let parentCandidate = candidates[ObjectIdentifier(current)] else {
                parent = current.parent()
                continue
            }
            if parentCandidate.score < threshold { break }
            if parentCandidate.score > top.score {
                top = parentCandidate
                break
            }
            parent = current.parent()
        }

        // Readability's sibling pass: bodies split across sibling wrappers
        // (ad-break containers, multi-column posts) are reunited by pulling
        // in siblings that score like content, read like paragraphs, or
        // carry the story's figures. Non-qualifying siblings are dropped,
        // and the parent becomes the root.
        if let parent = top.element.parent(), parent.tagName() != "body", parent.tagName() != "html" {
            let siblingThreshold = max(10, top.score * 0.2)
            var qualifying: [Element] = []
            var rejected: [Element] = []
            for sibling in parent.children() where sibling != top.element {
                if unlikely(sibling) { rejected.append(sibling); continue }
                let text = try sibling.text()
                let density = try linkDensity(sibling)
                let score = candidates[ObjectIdentifier(sibling)]?.score ?? 0
                let hasMedia = try !sibling.select("img, figure").isEmpty()
                if score >= siblingThreshold && density < 0.5 {
                    qualifying.append(sibling)
                } else if text.count >= 80 && density < 0.25 && !hasBlockChildren(sibling) {
                    qualifying.append(sibling)
                } else if hasMedia && text.count < 300 && density < 0.5 {
                    qualifying.append(sibling)
                } else {
                    rejected.append(sibling)
                }
            }
            if !qualifying.isEmpty {
                for element in rejected { try element.remove() }
                return parent
            }
        }

        // If an <article> element wraps the winner and isn't drastically
        // larger, prefer it: it carries the headings and figures that sit
        // just outside the paragraph wrapper.
        if top.element.tagName() != "article" {
            let articles = try body.select("article").array()
            if articles.count == 1, let article = articles.first, article != top.element,
               top.element.parents().array().contains(article) {
                let articleLength = try article.text().count
                let topLength = try top.element.text().count
                let articleDensity = try linkDensity(article)
                if topLength > 0, Double(articleLength) <= Double(topLength) * 1.6 {
                    return article
                }
                // A larger <article> still wins when it reads like prose
                // (low link density): multi-column bodies split the story
                // across wrappers that never share a parent below it.
                if topLength > 0, articleDensity < 0.2, Double(articleLength) <= Double(topLength) * 4 {
                    return article
                }
            }
        }
        return top.element
    }

    private static func initialScore(for element: Element) -> Double {
        var score: Double
        switch element.tagName() {
        case "div": score = 5
        case "article", "main", "section": score = 6
        case "pre", "td", "blockquote": score = 3
        case "address", "ol", "ul", "dl", "dd", "dt", "li", "form": score = -3
        case "h1", "h2", "h3", "h4", "h5", "h6", "th": score = -5
        default: score = 0
        }
        score += classWeight(element)
        return score
    }

    private static func classWeight(_ element: Element) -> Double {
        var weight = 0.0
        let className = (try? element.className()) ?? ""
        let id = element.id()
        for value in [className, id] where !value.isEmpty {
            let range = NSRange(value.startIndex..., in: value)
            if negativePattern.firstMatch(in: value, range: range) != nil { weight -= 25 }
            if positivePattern.firstMatch(in: value, range: range) != nil { weight += 25 }
        }
        return weight
    }

    private static func unlikely(_ element: Element) -> Bool {
        let match = "\((try? element.className()) ?? "") \(element.id())"
        guard match.count > 1 else { return false }
        let range = NSRange(match.startIndex..., in: match)
        guard unlikelyCandidates.firstMatch(in: match, range: range) != nil else { return false }
        if okMaybeCandidate.firstMatch(in: match, range: range) != nil { return false }
        return element.tagName() != "body" && element.tagName() != "article" && element.tagName() != "main"
    }

    private static func hasBlockChildren(_ element: Element) -> Bool {
        element.children().contains { blockTags.contains($0.tagName()) }
    }

    private static func linkDensity(_ element: Element) throws -> Double {
        let total = try element.text().count
        guard total > 0 else { return 0 }
        var linked = 0
        for anchor in try element.select("a").array() {
            linked += try anchor.text().count
        }
        return min(1, Double(linked) / Double(total))
    }

    // MARK: Cleaning inside the chosen root

    private static func cleanContentRoot(_ root: Element, title: String, baseURL: URL?, byline: String?) throws {
        // Furniture named by its markup, stripped media's captions, and
        // same-site recirculation rails — the rules the reader sanitizer
        // applies, run here too so the stored text agrees with the page.
        try ReaderJunkFilter.removeHintedChrome(in: root)
        try ReaderJunkFilter.repairFigures(in: root)
        try ReaderJunkFilter.removeLegalFooters(in: root)
        let rootLength = max(1, try root.text().count)

        // Negative-pattern containers inside the story (share rows, promo
        // boxes, "read more" modules) — removed when they're a small part
        // of the story and look like chrome: link-heavy or short.
        for element in try root.select("div, section, ul, ol, aside, p, span").array() {
            guard element != root, element.parent() != nil else { continue }
            let weight = classWeight(element)
            guard weight < 0 else { continue }
            // Figure wrappers ("media", "image-container") carry no text;
            // they're kept for their pictures — unless they read like an
            // author/meta row (avatar thumbnails).
            if try !element.select("img").isEmpty() {
                let cls = ((try? element.className()) ?? "").lowercased()
                let isMetaRow = ["meta", "byline", "author", "avatar", "thumbnail", "profile"].contains { cls.contains($0) }
                guard isMetaRow, try element.text().count < 120 else { continue }
            }
            let length = try element.text().count
            let density = try linkDensity(element)
            if Double(length) < Double(rootLength) * 0.25 && (density > 0.33 || length < 200) {
                try element.remove()
            }
        }

        // Link farms: related-story rails and tag rows. A block that is
        // mostly link text is navigation, not prose. Lists go at a lower
        // density (Readability's threshold), and a paragraph that is
        // nothing but one link is a "read more" embed.
        for element in try root.select("ul, ol, div, section, p, li").array() {
            guard element != root, element.parent() != nil else { continue }
            if element.parents().array().contains(where: { ["ul", "ol"].contains($0.tagName()) && classWeight($0) >= 0 }) { continue }
            let text = try element.text()
            guard text.count >= 20 else { continue }
            let anchors = try element.select("a").array()
            guard !anchors.isEmpty else { continue }
            let density = try linkDensity(element)
            let tag = element.tagName()
            if tag == "ul" || tag == "ol" {
                if classWeight(element) < 0, density > 0.5, try element.select("img").isEmpty() { try element.remove() }
            } else if anchors.count >= 2 {
                if density > 0.6, text.count >= 40 { try element.remove() }
            } else if (tag == "p" || tag == "li" || tag == "div"), !hasBlockChildren(element), density >= 0.9, text.count <= 200 {
                try element.remove()
            }
        }

        // Same-site recirculation the link-farm pass left: headline lists
        // and "More news: …" lines. After it, so whole cards go first.
        try ReaderJunkFilter.removeRecirculation(in: root, baseURL: baseURL)

        // Credit/byline fragments marked up as such, including avatar
        // thumbnails inside author-meta rows.
        for element in try root.select("[class*=credit], [class*=avatar], [class*=author-image], [class*=author-photo], [class*=profile-pic]").array() {
            guard element.parent() != nil, element != root else { continue }
            let text = try element.text()
            if element.tagName() != "figcaption", !element.parents().array().contains(where: { $0.tagName() == "figcaption" }), text.count < 120 { try element.remove() }
        }

        // Static extraction and cached markup use the same structural
        // preamble cleanup before generic date/chrome stripping.

        // Tracking pixels and decorative icons.
        for img in try root.select("img").array() {
            let width = Int((try? img.attr("width")) ?? "") ?? 1000
            let height = Int((try? img.attr("height")) ?? "") ?? 1000
            let src = ((try? img.attr("src")) ?? "").lowercased()
            if width <= 2 || height <= 2 || src.hasSuffix(".svg") || src.contains("pixel") || src.contains("/track") {
                try img.remove()
            }
        }

        // In-body repeat of the headline: the reader draws its own title.
        let titleKey = normalizedKey(title)
        if titleKey.count > 12 {
            var checked = 0
            for element in try root.select("h1, h2, h3, h4, h5").array() {
                guard element.parent() != nil, !hasBlockChildren(element) else { continue }
                let key = normalizedKey(try element.text())
                guard !key.isEmpty else { continue }
                if key.count > titleKey.count + 60 { continue }
                checked += 1
                if checked > 10 { break }
                if key == titleKey {
                    try element.remove()
                    break
                }
            }
        }

        try ReaderMetadataCleanup.removeLeadingMetadata(in: root, byline: byline)
        try ReaderMetadataCleanup.removeEarlyAuthorCards(in: root, byline: byline)

        // Label chrome, credits, and staff bios at the leaf level — the
        // same scrubbing the Readability tier does in JavaScript.
        let inlineTags: Set<String> = ["span", "b", "strong", "em", "a", "time"]
        let allLeaves = try root.select("p, li, h2, h3, h4, h5, h6, figcaption, div, span, b, strong, em, a, time, address").array()
            .filter { $0 != root && $0.parent() != nil && !hasBlockChildren($0) }
        let rootText = squish(try root.text())
        let rootTextLength = rootText.count
        for element in allLeaves {
            guard element.parent() != nil, element.tagName() != "figcaption", !element.parents().array().contains(where: { $0.tagName() == "figcaption" }) else { continue }
            let text = squish(try element.text())
            guard !text.isEmpty else { continue }
            let isInline = inlineTags.contains(element.tagName())
            if isInline {
                // Inline runs only go for exact label matches ("Share",
                // "Read more"), and only when they stand alone: an "email"
                // or "newsletter" link inside a sentence would leave a
                // fragment ("subscribe via RSS or ."), so the sentence's
                // block is judged instead.
                if junkLabels.contains(text.lowercased()), let parent = element.parent(),
                   squish(try parent.text()).count <= text.count + 3
                    || parent.children().contains(where: { blockTags.contains($0.tagName()) }) {
                    try element.remove()
                }
                continue
            }
            if isLabelChrome(text) || isCredit(text) {
                try element.remove()
                continue
            }
            if text.count >= 40, text.count <= 1400, isStaffBio(text, in: rootText, rootLength: rootTextLength) {
                try element.remove()
            }
        }

        // Trailing "Related"/"More on this story" rails: chop from the
        // label onward when it sits in the story's back half.
        let rootTextForChop = squish(try root.text())
        for element in try root.select("h2, h3, h4, h5, strong, p, div, span").array() {
            guard element.parent() != nil, !hasBlockChildren(element) else { continue }
            let text = squish(try element.text())
            guard !text.isEmpty, text.count <= 45, matches(relatedLabel, text) else { continue }
            let probe = String(text.prefix(40))
            guard let range = rootTextForChop.range(of: probe) else { continue }
            let position = Double(rootTextForChop.distance(from: rootTextForChop.startIndex, to: range.lowerBound)) / Double(max(1, rootTextForChop.count))
            guard position >= 0.5 else { continue }
            // Remove the label and everything after it, then the following
            // siblings of its ancestors up to the root.
            var node: Element? = element
            var hops = 0
            while let current = node, current != root, hops <= 4 {
                while let next = try current.nextElementSibling() { try next.remove() }
                node = current.parent()
                hops += 1
            }
            try element.remove()
            break
        }

        // Junk leaf blocks anywhere (reading-time chrome, CTAs, photo
        // credits, "The post … appeared first on" footers), then the
        // leading metadata run (bylines, dates) and trailing boilerplate.
        // A bare number ("3") is only junk when it labels an adjacent
        // reading-time line, so genuine numeric prose survives.
        let leaves = try root.select("p, li, h2, h3, h4, h5, h6, figcaption, div, span, blockquote").array()
            .filter { $0 != root && !hasBlockChildren($0) }
        let leafTexts = try leaves.map { try $0.text().trimmingCharacters(in: .whitespacesAndNewlines) }
        for (index, element) in leaves.enumerated() {
            let text = leafTexts[index]
            guard !text.isEmpty else { continue }
            if FeedBoilerplate.isJunkBlock(text) || FeedBoilerplate.isBoilerplateBlock(text) {
                try element.remove()
                continue
            }
            if text.count <= 3, Int(text) != nil {
                let neighbors = [index > 0 ? leafTexts[index - 1] : nil, index + 1 < leafTexts.count ? leafTexts[index + 1] : nil]
                if neighbors.compactMap({ $0 }).contains(where: { FeedBoilerplate.isReadingTimeLine($0) }) {
                    try element.remove()
                }
            }
        }
        for anchor in try root.select("a").array() {
            let text = try anchor.text().trimmingCharacters(in: .whitespacesAndNewlines)
            if FeedBoilerplate.isCTALinkText(text) { try anchor.remove() }
        }

        // Duplicate blocks: consecutive repeats of any length (The Verge
        // repeats its dek as the opening line; captions shipped twice for
        // screen readers), and repeats of long paragraphs anywhere (pages
        // that serve hidden mobile/desktop copies of the same body).
        var previousKey: String?
        var previousElement: Element?
        var seenLong: Set<String> = []
        for element in try root.select("p, h2, h3, h4, blockquote, li, figcaption, div, span").array() {
            guard element.parent() != nil, !hasBlockChildren(element) else { continue }
            let key = squish(try element.text()).lowercased()
            guard !key.isEmpty else { continue }
            // A wrapper and its only child carry the same text; that is one
            // block, not a repeat (`<figcaption><span>caption</span>`).
            if let previousElement, element.parents().array().contains(where: { $0 === previousElement }) { continue }
            if key == previousKey || (key.count > 80 && seenLong.contains(key)) {
                try element.remove()
                continue
            }
            previousKey = key
            previousElement = element
            if key.count > 80 { seenLong.insert(key) }
        }

        // Trailing metadata: a bare name, a role line, a date line, a
        // dangling heading whose section was removed as a link farm.
        for _ in 0..<6 {
            let blocks = try root.select("p, h2, h3, h4, h5, h6, div, span, li, address, time").array()
                .filter { $0.parent() != nil && $0 != root && !hasBlockChildren($0) && !((try? $0.text().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ?? true) }
            guard let last = blocks.last else { break }
            let text = squish(try last.text())
            let isHeading = last.tagName().hasPrefix("h")
            if isHeading || ReaderCleaner.looksLikeLeadingMetadata(text) || looksLikeName(text) {
                try last.remove()
            } else {
                break
            }
        }

        // Empty blocks left behind, three passes so emptied parents go too.
        for _ in 0..<3 {
            var removed = false
            for element in try root.select("p, div, section, article, blockquote, li, ul, ol, figure, figcaption, h2, h3, h4, h5, h6, span, table, tr, a, em, strong").array() {
                guard element.parent() != nil, element != root else { continue }
                if try !element.select("img").isEmpty() { continue }
                if try element.text().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try element.remove()
                    removed = true
                }
            }
            if !removed { break }
        }
    }

    static let junkLabels: Set<String> = [
        "play", "pause", "close", "replay", "share", "copy link", "link copied", "read more", "advertisement",
        "sponsored", "watch", "video", "mute", "unmute", "fullscreen", "gallery", "expand", "collapse", "skip",
        "next", "previous", "menu", "search", "subscribe", "sign in", "sign up", "log in", "register", "follow",
        "comments", "view comments", "related articles", "related stories", "more from", "trending", "recommended",
        "top stories", "most read", "most popular", "skip to content", "print", "email", "save", "bookmark",
        "getty images", "consent", "accept", "accept all", "reject all", "manage settings", "watch live",
        "site search", "live", "breaking", "more news", "deep dive", "privacy policy", "cookie policy", "ok",
        "got it", "dismiss", "caption", "image source", "image caption", "attribution", "listen", "audio",
        "toggle caption", "hide caption", "show caption", "enlarge this image", "enlarge image", "image",
        "photo", "photos", "advertisement - continue reading below", "continue reading", "loading", "loading...",
        "explainer", "analysis", "opinion", "feature", "exclusive", "image article", "article", "news", "sport",
        "click to expand", "tap to expand", "view image", "open image in new tab", "x", "×"
    ]
    private static let junkPrefixes = [
        "skip to", "sign up for", "subscribe to", "follow us", "download the app", "listen to this article",
        "read next", "watch:", "more:", "related:", "click here", "tap here", "more from", "follow topics",
        "this article is more than", "this story has been updated", "share this article", "advertisement"
    ]
    private static let durationOnly = try! NSRegularExpression(pattern: "^\\(?\\d{1,2}:\\d{2}\\)?$")
    private static let clipLength = try! NSRegularExpression(pattern: "\\(\\d{1,2}:\\d{2}\\)\\s*$")
    private static let photoCredit = try! NSRegularExpression(
        pattern: "(?i)^(?:photo(?:graph)?s?\\s*(?:by|:)|image\\s*(?:by|:)|(?:image |photo )?credits?:|source:|illustration\\s*(?:by|:))|\\b(?:getty images|reuters|ap photo|associated press|afp|epa|bloomberg|shutterstock|usa today sports|imagn|nurphoto|zuma|alamy|invision|wireimage|filmmagic|sipa|anadolu|xinhua|pa media|pa wire|pool photo|via ap|via reuters)\\b")
    private static let agencyCredit = try! NSRegularExpression(pattern: "^[A-Z][\\w.'’ -]{1,30}\\/\\s?[A-Z][\\w.'’ -]{1,40}$")
    private static let relatedLabel = try! NSRegularExpression(
        pattern: "(?i)^(?:related(?: (?:articles|stories|posts|coverage|content|topics))?|read more|more on this story|more stories|most viewed|most read|most popular|explore more|pictures & video|pictures and video|you may also like|recommended(?: for you)?|more from [\\w .&'’-]{1,40}|trending(?: now)?|around the web|top picks|editor'?s picks|what to read next|up next|filed (?:in|under):?|further reading|see also|in other news|also read)$")
    private static let bioVerb = try! NSRegularExpression(
        pattern: "(?i)\\b(?:is (?:a|an|the) [\\w ’'.-]{0,40}?(?:writer|reporter|editor|journalist|correspondent|columnist|contributor|analyst|anchor|producer|host)|covers?\\b|has (?:covered|reported|written)\\b|reports? on\\b|writes? about\\b)")
    private static let bioTenure = try! NSRegularExpression(pattern: "\\b(?:joined [A-Z][\\w.]{1,20} in (?:19|20)\\d{2}|since (?:19|20)\\d{2}|can be (?:heard|seen)\\b|for more than \\w+ years)")
    private static let bioResidence = try! NSRegularExpression(pattern: "(?i)\\b(?:lives in|based in|resides in)\\b")
    private static let shortCredit = try! NSRegularExpression(
        pattern: "^[A-Z][\\w.'’-]+ [A-Z][\\w.'’-]+.{0,60}?\\bis (?:a|an|the) [\\w ’'.-]{0,40}?(?:writer|reporter|editor|journalist|correspondent|columnist|contributor|analyst|anchor|producer|host)\\b.*\\b(?:for|at|of) [A-Z]")

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Blocks whose entire text is UI furniture: player controls, consent
    /// buttons, section labels, clip durations.
    static func isLabelChrome(_ text: String) -> Bool {
        let lower = text.lowercased()
        if junkLabels.contains(lower) { return true }
        if matches(durationOnly, text) { return true }
        if text.count < 130, matches(clipLength, text) { return true }
        if text.count < 130, junkPrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        if text.count < 150, lower.contains("newsletter") || lower.contains("briefing"),
           ["sign up", "subscribe", "inbox", "delivered", "join", "get our", "click here"].contains(where: { lower.contains($0) }) {
            return true
        }
        if text.count < 120, lower.contains("you can now listen") || lower.contains("listen to this article") || lower.contains("listen to fox news") { return true }
        if text.count < 300, ["we use cookies", "cookie settings", "manage consent", "consent preferences", "privacy preferences", "protected by recaptcha"].contains(where: { lower.contains($0) }) {
            return true
        }
        // Comment counts.
        if text.count < 20, lower.hasSuffix("comments") || lower.hasSuffix("comment"), Int(lower.split(separator: " ").first ?? "") != nil { return true }
        return false
    }

    /// Standalone photo-agency credits and "Photographer / Agency" lines.
    static func isCredit(_ text: String) -> Bool {
        let lower = text.lowercased()
        let explicitCredit = ["photo by", "photo:", "photos by", "photograph by", "image by", "image:", "credit:", "source:"].contains { lower.hasPrefix($0) }
        let bareAgency = ["getty images", "reuters", "associated press", "ap photo", "afp", "bloomberg", "shutterstock"].contains(lower)
        if text.count < 90, explicitCredit || bareAgency { return true }
        if text.count < 60, matches(agencyCredit, text) { return true }
        if text.count < 60, text.lowercased().hasPrefix("courtesy of") { return true }
        return false
    }

    /// Staff author bios: a reporting verb plus a tenure/residence credit,
    /// sitting near the story's edges where bios live — or a one-line
    /// "<Name> is a <role> for <Outlet>." credit.
    private static func isStaffBio(_ text: String, in rootText: String, rootLength: Int) -> Bool {
        guard let first = text.first, first.isUppercase else { return false }
        // The text signals first: they are cheap, and only a bio-shaped
        // block pays for locating itself in the story (a linear search that
        // made long pages quadratic when run for every leaf).
        let twoSignal = matches(bioVerb, text) && (matches(bioTenure, text) || matches(bioResidence, text))
        let oneLine = text.count < 220 && matches(shortCredit, text)
        guard twoSignal || oneLine else { return false }
        guard text.count < rootLength / 2 else { return false }
        let probe = String(text.prefix(60))
        let position: Double
        if let range = rootText.range(of: probe) {
            position = Double(rootText.distance(from: rootText.startIndex, to: range.lowerBound)) / Double(max(1, rootLength))
        } else {
            position = 0.5
        }
        return position <= 0.15 || position >= 0.72
    }

    private static let staffRoleBio = try! NSRegularExpression(
        pattern: "^[A-Z][\\w.'’-]+(?: [A-Z][\\w.'’-]+){0,3}(?: \\([a-z/]{2,12}\\))?,? (?:is|was) (?:a|an|the|[A-Z][\\w.&]*['’]s) (?:[\\w’'.,-]+ ){0,6}?(?i:writer|reporter|editor|journalist|correspondent|columnist|contributor|analyst|anchor|producer|host|historian|critic|photographer|fellow|intern|strategist)\\b")

    private static let beatCredit = try! NSRegularExpression(
        pattern: "^[A-Z][\\w.'’-]+(?: [A-Z][\\w.'’-]+){1,3} (?:covers|reports on|writes about|is based in|reports from) [^.]{3,90}(?: for [A-Z][^.]{2,60})?\\.$")

    private static let careerBio = try! NSRegularExpression(
        pattern: "^[A-Z][\\w.'’-]+(?: [A-Z][\\w.'’-]+){1,3} (?:joined [A-Z][\\w.&’' ]{1,30}(?: as [^.]{2,80})? in (?:19|20)\\d{2}|has (?:overseen|led|edited|covered|written for|reported for|worked (?:at|for))\\b)")

    /// A staff/contributor bio judged on its text alone. `strict` (the
    /// story's opening, where a lede may well describe a journalist) wants
    /// two independent signals; the closing edge accepts the one-sentence
    /// "<Name> is a reporter on …" shape.
    static func isStaffBioText(_ text: String, strict: Bool = false) -> Bool {
        guard let first = text.first, first.isUppercase else { return false }
        if matches(bioVerb, text) && (matches(bioTenure, text) || matches(bioResidence, text)) { return true }
        if text.count < 220, matches(shortCredit, text) { return !strict }
        if !strict, text.count < 600, !text.contains("“"), !text.contains("\""), matches(staffRoleBio, text) { return true }
        // "Jason Rosenbaum covers politics for St. Louis Public Radio."
        if !strict, text.count < 180, matches(beatCredit, text) { return true }
        // "Nina Corcoran joined Pitchfork as an Associate Staff Writer in
        // 2021 …", "Alex Suskind has overseen music coverage for …".
        if !strict, text.count < 700, matches(careerBio, text) { return true }
        return false
    }

    /// Lowercased, whitespace-squished, with curly quotes straightened so
    /// an og:title and an in-body h1 compare equal.
    private static func normalizedKey(_ text: String) -> String {
        squish(text).lowercased()
            .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
    }

    /// "Hayden Field", "By Jane Doe": two to four capitalized words and no
    /// sentence punctuation — a byline fragment, not prose.
    private static func looksLikeName(_ text: String) -> Bool {
        let words = text.split(separator: " ")
        guard (2...6).contains(words.count), text.count <= 60 else { return false }
        // Initials ("M.") are fine; sentence punctuation is not.
        guard !text.contains(where: { "!?,;:—–\"“”".contains($0) }) else { return false }
        guard !words.contains(where: { $0.contains(".") && $0.count > 2 }) else { return false }
        return words.allSatisfy { $0.first?.isUppercase == true || ["by", "and", "of", "the", "for", "at", "in"].contains($0.lowercased()) }
    }

    private static func squish(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

// MARK: - HTML → paragraph text

/// Paragraph-preserving plain text from story markup, built by walking the
/// DOM: block boundaries become paragraph breaks, `<br>` a line break, and
/// inline elements contribute their text seamlessly (no stray spaces
/// around links or emphasis). Shared by the static extractor and the
/// Readability tiers.
enum HTMLText {
    private static let blockTags: Set<String> = [
        "p", "div", "section", "article", "blockquote", "li", "figure", "figcaption", "h1", "h2", "h3",
        "h4", "h5", "h6", "pre", "td", "th", "tr", "table", "thead", "tbody", "tfoot", "ul", "ol", "dl",
        "dd", "dt", "hr", "aside", "header", "footer", "main", "address", "details", "summary", "caption"
    ]
    private static let skipTags: Set<String> = ["script", "style", "noscript", "template", "svg", "head"]

    static func paragraphText(fromHTML html: String) -> String {
        let result = SwiftSoupSafety.withParsedBodyFragment(html) { document -> String in
            guard let body = document.body() else { return "" }
            return paragraphText(from: body)
        }
        return (result ?? nil) ?? html.strippingHTML()
    }

    /// Text of `root`'s subtree. Iterative (explicit stack) so a deep tree
    /// can't overflow whatever thread this runs on.
    static func paragraphText(from root: Element) -> String {
        var output = ""
        output.reserveCapacity(4096)
        enum Step { case enter(Node), exit(Node) }
        var stack: [Step] = [.enter(root)]
        var pendingBreaks = 0

        func flushBreaks() {
            guard pendingBreaks > 0, !output.isEmpty else { pendingBreaks = 0; return }
            // Trim trailing spaces before a break.
            while output.last == " " { output.removeLast() }
            output.append(pendingBreaks >= 2 ? "\n\n" : "\n")
            pendingBreaks = 0
        }

        while let step = stack.popLast() {
            switch step {
            case .enter(let node):
                if let text = node as? TextNode {
                    let raw = text.getWholeText()
                    // Collapse whitespace runs; keep a single space between words.
                    var collapsed = ""
                    var lastWasSpace = output.last == " " || output.last == "\n" || output.isEmpty
                    for scalar in raw.unicodeScalars {
                        if scalar == "\u{A0}" || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                            if !lastWasSpace { collapsed.append(" "); lastWasSpace = true }
                        } else {
                            collapsed.unicodeScalars.append(scalar)
                            lastWasSpace = false
                        }
                    }
                    if !collapsed.trimmingCharacters(in: .whitespaces).isEmpty || (!collapsed.isEmpty && pendingBreaks == 0) {
                        flushBreaks()
                        output.append(collapsed)
                    }
                } else if let element = node as? Element {
                    let tag = element.tagName()
                    if skipTags.contains(tag) { continue }
                    if tag == "br" { pendingBreaks = max(pendingBreaks, 1); continue }
                    let isBlock = blockTags.contains(tag)
                    if isBlock { pendingBreaks = 2 }
                    stack.append(.exit(node))
                    for child in node.getChildNodes().reversed() { stack.append(.enter(child)) }
                }
            case .exit(let node):
                if let element = node as? Element, blockTags.contains(element.tagName()) {
                    pendingBreaks = 2
                }
            }
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum ReaderCleaner {
    private static let patterns: [String] = [
        "save this story",
        "save the story",
        "leave your feedback",
        "sign in",
        "sign up",
        "create account",
        "subscribe",
        "newsletter",
        "listen to this",
        "watch live",
        "read more",
        "share this",
        "updated:"
    ]
    private static let metaPrefixes = [
        "by ",
        "published",
        "updated",
        "posted",
        "from ",
        "credit:"
    ]

    static func clean(_ text: String) -> String {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "readerCleanupEnabled") != nil,
           defaults.bool(forKey: "readerCleanupEnabled") == false {
            return text
        }

        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var paragraphs = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return text }

        // High-confidence junk fragments can surface anywhere in the body, not
        // just at the ends: reading-time/date chrome, recirculation and CTA
        // blocks, photo-credit captions, staff author-bio boxes.
        // A bot wall or block page is not the story, however it arrived;
        // no text beats showing it.
        if paragraphs.count <= 6, paragraphs.joined().count < 900,
           paragraphs.contains(where: ReaderJunkFilter.isBlockPageLine) || ReaderJunkFilter.isErrorPageText(paragraphs.joined(separator: " ")) {
            return ""
        }
        paragraphs = filterJunkFragments(paragraphs)
        guard !paragraphs.isEmpty else { return text }

        while let first = paragraphs.first, shouldDropParagraph(first) {
            paragraphs.removeFirst()
        }

        // Publisher junk stacks at the tail too: "The post … appeared first
        // on …" footers, CTA paragraphs, newsletter plugs.
        while let last = paragraphs.last, FeedBoilerplate.isBoilerplateBlock(last) {
            paragraphs.removeLast()
        }

        var result = paragraphs.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        // Feed bodies stripped to a single flat paragraph carry the same junk
        // glued to the end of the text rather than as a separate paragraph.
        result = FeedBoilerplate.strippingTrailingJunk(from: result)
        return result.isEmpty ? text : result
    }

    /// Whether a short block at the top of a story reads like metadata
    /// chrome (byline, date, CTA) rather than the opening sentence. Exposed
    /// so the structural extractor can drop the same blocks from markup
    /// that `clean` drops from text.
    static func looksLikeLeadingMetadata(_ text: String) -> Bool {
        if shouldDropParagraph(text) { return true }
        // A short label with no sentence punctuation ("Explainer",
        // "CYBER-CRIME", "HQ Web Team") above the first paragraph is a
        // section tag or byline fragment, not the opening line.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(separator: " ")
        if trimmed.count <= 28, words.count <= 4,
           !trimmed.contains(where: { ".!?,;:—–\"“”".contains($0) }) {
            return true
        }
        return false
    }

    /// Compiled once — this check runs per paragraph of every cleaned story.
    private static let bareNumberRegex = try! NSRegularExpression(pattern: #"^\d{1,3}$"#)

    /// Drop junk paragraphs regardless of position. A bare number ("3") is only
    /// dropped when it labels an adjacent reading-time line, so genuine numeric
    /// prose survives.
    private static func filterJunkFragments(_ paragraphs: [String]) -> [String] {
        var kept: [String] = []
        for (index, paragraph) in paragraphs.enumerated() {
            if FeedBoilerplate.isJunkBlock(paragraph) || ReaderJunkFilter.isJunkLine(paragraph) { continue }
            if bareNumberRegex.firstMatch(in: paragraph, range: NSRange(paragraph.startIndex..., in: paragraph)) != nil {
                let prev = index > 0 ? paragraphs[index - 1] : nil
                let next = index + 1 < paragraphs.count ? paragraphs[index + 1] : nil
                if [prev, next].compactMap({ $0 }).contains(where: { FeedBoilerplate.isReadingTimeLine($0) }) {
                    continue
                }
            }
            kept.append(paragraph)
        }
        return kept
    }

    private static func shouldDropParagraph(_ paragraph: String) -> Bool {
        let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count < 120 else { return false }
        let lower = trimmed.lowercased()
        if patterns.contains(where: { lower.contains($0) }) {
            return true
        }
        if metaPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        if containsDateMetadata(lower) {
            return true
        }
        return false
    }

    /// Compiled once — this runs per leading paragraph of every cleaned
    /// article, and NSRegularExpression construction dwarfs the match itself.
    private static let dateMetadataRegex = try? NSRegularExpression(
        pattern: "\\b\\w+\\s+\\d{1,2},\\s+\\d{4}\\b", options: [.caseInsensitive]
    )

    private static func containsDateMetadata(_ text: String) -> Bool {
        if let regex = dateMetadataRegex, regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
            return true
        }
        if text.contains(":") && (text.contains("am") || text.contains("pm")) {
            return true
        }
        return false
    }
}
