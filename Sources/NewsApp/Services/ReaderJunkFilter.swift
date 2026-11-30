import Foundation
import SwiftSoup

/// Structural and phrase rules that strip non-story furniture from reader
/// markup. Shared by the static extractor (`ReaderExtractor`) and the final
/// sanitizer every rendered body passes through (`ReaderDocument`), so the
/// Readability tiers, feed-inline HTML and cached payloads get the same
/// treatment.
///
/// Rules key on structure and phrasing, never on a publisher's host:
///
/// - attribute hints: class/id/data-*/aria-label tokens that name page
///   furniture (bylines, share rails, newsletter units, recirculation, ads,
///   video players, screen-reader-only labels, caption toggles), bounded by
///   size so a mislabeled story wrapper can never go;
/// - figures: media-less figures (the caption of a stripped video) go, and
///   captions lose photo credits and toggle labels but keep their words;
/// - recirculation: fully linked lists and "More news: <headline>" lines
///   that point back into the same site;
/// - leaf lines: timestamps, byline rows, role-only lines, promo/consent
///   sentences, dangling rail labels.
///
/// Built for per-article cost: one attribute sweep, one leaf sweep, and
/// precompiled anchored regexes with bounded repetition.
enum ReaderJunkFilter {

    // MARK: - Attribute hints

    enum Hint {
        /// Screen-reader-only text and caption toggles: never visible prose.
        case invisible
        /// Short metadata: bylines, timestamps, kickers, credits.
        case meta
        /// Widgets that may be large but never carry the story: share rails,
        /// newsletter/promo units, recirculation, ads, consent, comments.
        case widget
        /// Embedded players, whose leftover text is a title and a duration.
        case player
    }

    private static let hintAttributes = [
        "class", "id", "data-testid", "data-component", "data-block", "data-module",
        "data-behavior", "data-type", "data-role", "aria-label", "data-qa"
    ]

    private static let invisibleTokens: Set<String> = [
        "visuallyhidden", "sronly", "screenreader", "screenreaderonly", "screenreadertext", "offscreen",
        "hidecaption", "togglecaption", "showcaption", "captiontoggle", "a11ytext", "assistive"
    ]
    private static let invisiblePairs: Set<String> = [
        "visually hidden", "sr only", "screen reader", "hide caption", "toggle caption", "show caption",
        "caption toggle", "reader text", "assistive text", "hidden visually", "u hidden", "a11y text"
    ]
    private static let metaTokens: Set<String> = [
        "byline", "bylines", "contributor", "contributors", "authorbio", "authorbox", "authorinfo",
        "authorcard", "authorname", "writtenby", "timestamp", "timestamps", "pubdate", "publishdate",
        "readtime", "readingtime", "eyebrow", "kicker", "overline", "credit", "credits", "imagecredit",
        "photocredit", "copyright"
    ]
    private static let metaPairs: Set<String> = [
        "author bio", "author box", "author info", "author card", "author name", "author details",
        "author meta", "author avatar", "about author", "author profile", "article author", "post author",
        "entry author", "author wrapper", "author block", "author list", "authors list", "publish date",
        "published date", "post date", "article date", "entry date", "date published", "date modified",
        "last updated", "read time", "reading time", "posted on", "article byline", "story byline",
        "image credit", "photo credit", "media credit"
    ]
    private static let widgetTokens: Set<String> = [
        "share", "sharing", "sharebar", "sharetools", "sharethis", "addthis", "newsletter", "newsletters",
        "signup", "subscribe", "subscription", "promo", "promos", "promotion",
        "promotional", "upsell", "related", "recirc", "recirculation", "recommended", "recommendations",
        "outbrain", "taboola", "mostread", "mostpopular", "morestories", "readmore", "alsoread",
        "editorspicks", "upnext", "ad", "ads", "advert", "adverts", "advertisement", "advertising",
        "adslot", "adunit", "adcontainer", "adwrapper", "dfp", "gpt", "sponsor", "sponsored", "dianomi",
        "nativead", "adsbygoogle", "cookie", "cookies", "consent", "gdpr", "onetrust", "otsdk", "ccpa",
        "comments", "commentcount", "disqus", "breadcrumb", "breadcrumbs", "popup", "modal", "toolbar",
        "donate", "donation", "button", "btn", "tooltip", "popover", "pagination", "pager", "prevnext", "sociallinks", "socialshare", "socialicons", "followus", "trending"
    ]
    private static let widgetPairs: Set<String> = [
        "social share", "social links", "social icons", "social buttons", "social follow", "social media",
        "follow us", "sign up", "call to action", "more stories", "most read", "most popular", "read more",
        "also read", "read next", "editors picks", "up next", "more from", "you may like", "more news",
        "ad slot", "ad unit", "ad container", "ad wrap", "ad wrapper", "native ad", "article tools",
        "story tools", "share tools", "related content", "related links", "inline related", "tag list",
        "article tags", "post tags", "story tags", "topic list", "article footer", "post footer",
        "entry footer", "story footer", "print only", "share bar", "next prev", "prev next", "previous next",
        "next previous", "post navigation", "article navigation"
    ]
    private static let playerTokens: Set<String> = [
        "jwplayer", "brightcove", "vjs", "videojs", "mediaplayer", "videoplayer", "player", "video",
        "videos", "audioplayer", "podcast", "podcasts", "embedvideo", "inlinevideo"
    ]
    /// Tokens that mean "this is the content itself": never remove a block
    /// that also carries one of these, whatever else its class says.
    private static let protectTokens: Set<String> = [
        "caption", "figcaption", "body", "content", "story", "text", "prose", "paragraph", "article",
        "entry", "main", "post", "richtext", "price", "holder", "shareholder", "shareholders", "footnote",
        "footnotes", "table", "chart", "quote", "blockquote", "tweet", "embed", "code"
    ]

    /// Lowercased tokens of an element's hint attributes. camelCase splits
    /// ("ContributorContainer" → contributor, container) only when every
    /// piece is a real word, so generated hashes ("rUGLEG") stay whole.
    static func hintTokens(of element: Element) -> [String] {
        guard let attributes = element.getAttributes(), attributes.size() > 0 else { return [] }
        var tokens: [String] = []
        let isHeading = element.tagName().count == 2 && element.tagName().hasPrefix("h")
        for name in hintAttributes {
            let value = attributes.get(key: name)
            guard !value.isEmpty else { continue }
            // Heading anchors and slug ids ("h-trump-love-me-ad-when-was-it")
            // are the text, not a role.
            if name == "id", isHeading || value.split(whereSeparator: { $0 == "-" || $0 == "_" }).count > 3 { continue }
            for segment in value.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }) {
                var pieces: [String] = []
                var current = ""
                var previousWasLower = false
                for character in segment {
                    if character.isUppercase, previousWasLower, !current.isEmpty {
                        pieces.append(current)
                        current = ""
                    }
                    current.append(character)
                    previousWasLower = character.isLowercase
                }
                if !current.isEmpty { pieces.append(current) }
                if pieces.count > 1, pieces.allSatisfy({ $0.count >= 3 && $0.allSatisfy(\.isLetter) }) {
                    tokens.append(contentsOf: pieces.map { $0.lowercased() })
                } else {
                    tokens.append(segment.lowercased())
                }
            }
        }
        return tokens
    }

    static func hint(for element: Element) -> Hint? {
        let tokens = hintTokens(of: element)
        guard !tokens.isEmpty else { return nil }
        var pairs: Set<String> = []
        var joined: Set<String> = []
        for index in tokens.indices.dropLast() {
            pairs.insert(tokens[index] + " " + tokens[index + 1])
            joined.insert(tokens[index] + tokens[index + 1])
        }
        let singles = Set(tokens)
        if !singles.isDisjoint(with: invisibleTokens) || !pairs.isDisjoint(with: invisiblePairs)
            || !joined.isDisjoint(with: invisibleTokens) { return .invisible }
        // A specific two-word hint ("post-author", "entry-footer") is
        // decisive; a lone word next to a content word ("article-body
        // share-enabled") is not.
        // Author bio boxes run longer than a byline; size them as widgets.
        let authorish = singles.contains("author") || singles.contains("authors")
        if singles.contains("authorbio") || joined.contains("authorbio")
            || (authorish && !singles.isDisjoint(with: ["bio", "bios", "about", "profile", "details", "card", "box"])) { return .widget }
        if !pairs.isDisjoint(with: metaPairs) { return .meta }
        if !pairs.isDisjoint(with: widgetPairs) { return .widget }
        if !singles.isDisjoint(with: protectTokens) { return nil }
        if !singles.isDisjoint(with: metaTokens) || !joined.isDisjoint(with: metaTokens)
            || singles == ["author"] || singles == ["authors"] { return .meta }
        if !singles.isDisjoint(with: widgetTokens) || !joined.isDisjoint(with: widgetTokens) { return .widget }
        if !singles.isDisjoint(with: playerTokens) { return .player }
        return nil
    }

    /// Removes hint-marked furniture under `root`. Size-bounded per hint so
    /// a story wrapper that happens to carry "share-enabled" never goes.
    static func removeHintedChrome(in root: Element) throws {
        let rootLength = max(1, try root.text().count)
        // Depth-first in document order, never descending into code, tables,
        // quotes or math: their markup is content (syntax-highlighter spans
        // named "comment", stat tables with "player" cells).
        var elements: [Element] = []
        var stack: [Element] = Array(root.children().reversed())
        while let element = stack.popLast() {
            if protectedContainers.contains(element.tagName()) { continue }
            elements.append(element)
            stack.append(contentsOf: element.children().reversed())
        }
        for element in elements {
            guard element.parent() != nil else { continue }
            let tag = element.tagName()
            if ["html", "body", "main", "img", "picture", "source", "br", "hr", "td", "th", "tr", "tbody", "thead", "li"].contains(tag) { continue }
            guard let hint = hint(for: element) else { continue }
            let text = try element.text()
            let length = text.count
            // A paragraph of prose is the story whatever its class says
            // (metered-paywall markup tags real paragraphs "paywall").
            if hint != .invisible, tag == "p", length >= 120,
               text.contains(where: { ".!?".contains($0) }) { continue }
            switch hint {
            case .invisible:
                guard length < 400 else { continue }
            case .meta:
                guard length <= 220, length < rootLength / 2, try element.select("p").count <= 2,
                      try element.select("li").count < 2 else { continue }
                // Kickers and bylines are labels; two sentences are a dek.
                if length > 80, text.components(separatedBy: ". ").count > 2 { continue }
            case .player:
                guard length <= 600, length < rootLength / 2, try !hasProse(element, minimum: 220, count: 2) else { continue }
            case .widget:
                guard length <= max(320, rootLength * 35 / 100),
                      length < rootLength * 3 / 4 || length < 320 else { continue }
                if try hasProse(element, minimum: 260, count: 3), length > 600 { continue }
            }
            try element.remove()
        }
    }

    private static let protectedContainers: Set<String> = ["pre", "code", "table", "blockquote", "math"]

    private static func hasProse(_ element: Element, minimum: Int, count: Int = 1) throws -> Bool {
        var found = 0
        for paragraph in try element.select("p").array() where try paragraph.text().count >= minimum {
            found += 1
            if found >= count { return true }
        }
        return false
    }

    // MARK: - Figures and captions

    private static let mediaSelector = "img, picture, svg, video, audio, iframe, object, embed, canvas, table, pre, code, math, blockquote, ol, ul"

    /// Figures whose media was stripped (a video player, an embed) keep only
    /// a caption describing something the reader can't show. Captions that
    /// remain lose their photo credits and "hide caption" toggles.
    static func repairFigures(in root: Element) throws {
        for figure in try root.select("figure").array() {
            guard figure.parent() != nil else { continue }
            if try figure.select(mediaSelector).isEmpty() {
                // Text outside the caption is content (a pull quote set as a
                // figure); keep those.
                let captionText = try figure.select("figcaption").array().map { squish(try $0.text()) }.joined(separator: " ")
                let total = try figure.text().count
                guard total - captionText.count < 20 else { continue }
                // "Figure 1. …" and long explanatory captions describe a
                // chart or image the page draws with script; they stand on
                // their own. Short ones label a stripped player.
                let numbered = captionText.range(of: #"^(?:fig(?:ure)?\.?|table|chart|exhibit|graph|map|diagram|plate)\s*\d"#, options: [.regularExpression, .caseInsensitive]) != nil
                let playerHinted = ([figure] + figure.parents().array().prefix(3)).contains { hint(for: $0) == .player }
                if numbered || (captionText.count >= 160 && !playerHinted) { continue }
                try figure.remove()
                continue
            }
        }
        for caption in try root.select("figcaption").array() {
            guard caption.parent() != nil else { continue }
            // A poster frame captioned with a clip title and running time
            // ("Why Wyshynski expects … (1:27)") is a player, not a photo.
            let captionText = squish(try caption.text())
            if captionText.count <= 160, captionText.range(of: #"\(\d{1,2}:\d{2}(?::\d{2})?\)$"#, options: .regularExpression) != nil,
               let figure = caption.parent(), figure.tagName() == "figure" {
                try figure.remove()
                continue
            }
            try cleanCaption(caption)
        }
    }

    /// Strips credits, toggle labels and screen-reader prefixes from a
    /// caption, keeping its descriptive text. Removes it when nothing else
    /// is left.
    static func cleanCaption(_ caption: Element) throws {
        for child in try caption.select("*").array() where child !== caption && child.parent() != nil {
            let text = squish(try child.text())
            if text.isEmpty { continue }
            let tokens = Set(hintTokens(of: child))
            let creditHinted = !tokens.isDisjoint(with: ["credit", "credits", "copyright", "photographer", "source"])
                && tokens.isDisjoint(with: ["caption", "figcaption"])
            // Unhinted children only go as a trailing credit line, never a
            // link inside the caption's sentence ("From <a>NASA</a>.").
            let trailing = try isTrailingChild(child, of: caption)
            if (creditHinted && text.count < 160) || isCaptionLabel(text)
                || (trailing && !["a", "em", "i"].contains(child.tagName()) && text.count < 90 && isCreditLine(text)) {
                try child.remove()
            }
        }
        // Trailing credit in the caption's own text: "... in 2013. Photograph:
        // Jane Doe/Reuters", "... (Getty Images)", "<em>…</em>Credit: X".
        try stripTrailingCredit(in: caption, relaxed: true)
        let remaining = squish(try caption.text())
        if remaining.isEmpty || isCreditLine(remaining, relaxed: true) || isCaptionLabel(remaining) {
            try caption.remove()
        }
    }

    /// Whether nothing but whitespace follows `child` inside `container`.
    private static func isTrailingChild(_ child: Element, of container: Element) throws -> Bool {
        var node: Node? = child
        while let current = node, current !== container {
            var sibling = current.nextSibling()
            while let next = sibling {
                if let textNode = next as? TextNode {
                    if !textNode.text().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
                } else if let element = next as? Element, !squish(try element.text()).isEmpty {
                    return false
                }
                sibling = next.nextSibling()
            }
            node = current.parent()
        }
        return true
    }

    private static let captionLabels: Set<String> = [
        "hide caption", "toggle caption", "show caption", "caption", "enlarge this image", "enlarge image",
        "expand image", "image caption,", "figure caption,", "media caption,", "video caption,", "image source,",
        "image caption", "figure caption", "media caption", "image source", "caption,", "photo:", "image:",
        "credit:", "photograph:", "open image in new tab", "view image", "click to enlarge", "tap to enlarge",
        "zoom", "fullscreen", "close"
    ]

    static func isCaptionLabel(_ text: String) -> Bool {
        captionLabels.contains(squish(text).lowercased())
    }

    private static let creditPrefix = try! NSRegularExpression(
        pattern: #"^(?:\(|\[)?(?:(?:photo(?:graph)?s?|image|picture|illustration|video|photo illustration|courtesy|credits?|photo credits?|image credits?|images?|pictures?|artwork|graphic)\s*(?:by|:|credits?\s*:)|courtesy of\b|courtesy\s+(?=\p{Lu})|text credit:|(?:lead|cover|header|top|hero|feature|featured) (?:image|photo|picture)s?\s*(?:by|:)|photo cred:|©|\(c\)\s|copyright\b|image source,|image caption,)"#,
        options: [.caseInsensitive])
    /// Photo agencies and the words credits are made of.
    private static let agencyWords = try! NSRegularExpression(
        pattern: #"\b(?:getty(?: images)?|reuters|associated press|ap photo|ap|afp|epa(?:-efe)?|efe|shutterstock|istock(?:photo)?|alamy|nurphoto|sopa images|sipa|anadolu|pa media|pa wire|pa images|pa|imagn(?: images)?|usa today(?: sports)?|zuma(?: press| wire)?|wireimage|filmmagic|invision|bloomberg|redux|polaris|eyevine|rex|hulton archive|corbis|magnum|contributor|handout|pool|file photo|stringer|images|photos|photography|pictures|wikimedia commons|unsplash|pexels|nasa|esa|jpl-caltech)\b"#,
        options: [.caseInsensitive])

    /// A whole line that is only a photo credit: "Photo: Jane Doe/Reuters",
    /// "Hiroyuki Ito/Getty Images/Hulton Archive", "(Imagn Images)".
    static func isCreditLine(_ text: String, relaxed: Bool = false) -> Bool {
        var t = squish(text)
        guard !t.isEmpty, t.count <= 140 else { return false }
        let range = NSRange(t.startIndex..., in: t)
        if let match = creditPrefix.firstMatch(in: t, range: range), let prefixEnd = Range(match.range, in: t)?.upperBound {
            // "Credit: Jane Doe/Reuters" — a name list, not "Image: compare
            // the authenticated capture against the photo…".
            let rest = t[prefixEnd...].trimmingCharacters(in: .whitespaces)
            let words = rest.split(separator: " ")
            let lowercaseWords = words.filter { ($0.first?.isLowercase ?? false) && !["and", "via", "for", "of", "the", "by", "de", "van", "von", "courtesy", "with", "from"].contains($0.lowercased()) }.count
            return t.count <= 120 && words.count <= 12 && lowercaseWords * 3 <= max(1, words.count)
        }
        if t.hasPrefix("("), t.hasSuffix(")") || t.hasSuffix(")."), t.count <= 90 {
            t = String(t.dropFirst().prefix(while: { $0 != ")" }))
        }
        guard !t.isEmpty else { return false }
        // Prose has sentences; credits are names, slashes and agencies.
        if t.range(of: #"[.!?]\s+\p{Lu}?\p{Ll}"#, options: .regularExpression) != nil, t.split(separator: " ").count > 6 { return false }
        // "Pooneh Ghana; Sacha Lecca; Vee Sanders": a photographer list.
        let semicolonNames = t.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if semicolonNames.count >= 2, t.count <= 120, semicolonNames.allSatisfy({ (2...4).contains($0.split(separator: " ").count) && isNameLike($0) }) { return true }
        // "Jane Doe/Reuters", "Jane Doe for Getty Images", "X via AP": name
        // segments (capitalized words) joined to an agency.
        let segments = t.components(separatedBy: CharacterSet(charactersIn: "/|")).flatMap { $0.components(separatedBy: " via ") }
            .flatMap { $0.components(separatedBy: " for ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let hasAgency = segments.contains { matches(agencyWords, $0) }
        if segments.count >= 2, hasAgency, segments.allSatisfy({ $0.count <= 50 && isNameLike($0) }) { return true }
        // Inside a caption, "Photographer/Outlet" needs no known agency:
        // "Christopher Lawrence/Crave", "Paramount/Courtesy Everett Collection".
        if relaxed, t.contains("/"), segments.count >= 2, segments.count <= 4,
           segments.allSatisfy({ $0.count <= 45 && isNameLike($0) }) { return true }
        // A bare agency: "Getty Images", "Reuters", "NASA".
        let words = t.split(separator: " ")
        if words.count <= 4, hasAgency, !t.contains(where: \.isNumber), words.allSatisfy({ $0.first?.isUppercase == true }) { return true }
        return false
    }

    private static let nameJoiners: Set<String> = ["and", "&", "of", "the", "de", "van", "von", "for", "via", "da", "del", "la", "le", "images", "photos", "from"]

    /// Capitalized words (names, agencies), not a phrase of lowercase prose.
    private static func isNameLike(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "–" || $0 == "," })
        guard !words.isEmpty, words.count <= 7 else { return false }
        return words.allSatisfy { word in
            guard let first = word.first else { return true }
            if "‘’'\"“”".contains(first) { return false }
            return first.isUppercase || first.isNumber || !first.isLetter || nameJoiners.contains(word.lowercased())
                || word.dropFirst().contains(where: \.isUppercase)
        }
    }

    /// The caption text without a trailing credit, or nil when there is no
    /// credit to strip: "… in 2013. Hiroyuki Ito/Getty Images", "… Credit:
    /// Microsoft", "… (Photo by Jane Doe/AFP)".
    static func strippingTrailingCredit(_ text: String, relaxed: Bool = false) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return nil }
        var cuts: [String.Index] = []
        // Labeled credits anywhere after the first few words.
        for label in ["Credit:", "Credits:", "Photograph:", "Photo:", "Photos:", "Image:", "Images:", "Illustration:",
                      "Photo by", "Photograph by", "Image credit", "Photo credit", "(Photo", "(Image", "(Credit", "Picture:"] {
            if let range = trimmed.range(of: label, options: [.backwards]) { cuts.append(range.lowerBound) }
        }
        // After the last sentence end, and before a closing parenthetical.
        if let range = trimmed.range(of: #"[.!?”"’)]\s+(?=\S[^.!?]*$)"#, options: .regularExpression) {
            cuts.append(range.upperBound)
        }
        if trimmed.hasSuffix(")"), let open = trimmed.lastIndex(of: "(") { cuts.append(open) }
        // A slash credit glued on without punctuation: "Ed Sheeran Paras
        // Griffin/Getty Images" — the photographer's name is most often two
        // words, then one, then three.
        var slashCuts: [String.Index] = []
        if let slash = trimmed.lastIndex(of: "/"), trimmed.distance(from: slash, to: trimmed.endIndex) < 80 {
            var index = slash
            var spaces = 0
            var byWords: [String.Index] = []
            while index > trimmed.startIndex, spaces < 3 {
                index = trimmed.index(before: index)
                if trimmed[index] == " " {
                    spaces += 1
                    byWords.append(trimmed.index(after: index))
                }
            }
            for preferred in [1, 0, 2] where preferred < byWords.count { slashCuts.append(byWords[preferred]) }
        }
        for cut in cuts.sorted(by: >) + slashCuts where cut > trimmed.startIndex {
            let tail = String(trimmed[cut...])
            // A closing parenthetical of names ("(John Arthur Brown for
            // ACPC)") reads as a credit wherever it sits.
            guard isCreditLine(tail, relaxed: relaxed || (tail.hasPrefix("(") && tail.hasSuffix(")"))) else { continue }
            let head = String(trimmed[..<cut]).trimmingCharacters(in: .whitespaces)
            // What's left is only the label ("Photograph:"): all credit.
            guard head.count >= 3, !isCaptionLabel(head), !matches(creditPrefix, head + " X") || head.count > 30 else { return "" }
            // Keep the caption's leading whitespace so it stays separated
            // from any preceding inline element.
            let leading = text.prefix(while: { $0.isWhitespace })
            return String(leading) + head
        }
        // Nothing but a credit ("Hiroyuki Ito/Getty Images").
        if isCreditLine(trimmed, relaxed: relaxed) { return "" }
        return nil
    }

    private static let creditMarker = try! NSRegularExpression(
        pattern: #"(?:getty|reuters|ap photo|associated press|\bafp\b|\bepa\b|shutterstock|istock|alamy|nurphoto|sopa images|anadolu|pa media|pa wire|imagn|usa today|zuma|wireimage|invision|photograph:|photo:|photos:|credit:|credits:|image:|images:|photo by|photograph by|courtesy|via ap\b|/ap\b)"#,
        options: [.caseInsensitive])

    /// Cheap pre-check before `stripTrailingCredit`: a credit word near the end.
    static func mayEndWithCredit(_ text: String) -> Bool {
        text.count <= 700 && matches(creditMarker, String(text.suffix(160)))
    }

    /// Strips a trailing photo credit from any caption-like block's last
    /// text: "… in 2013. Hiroyuki Ito/Getty Images", "… (Photo by Dan
    /// Kitwood/Getty Images)". Returns true when something was removed.
    @discardableResult
    static func stripTrailingCredit(in element: Element, relaxed: Bool = false) throws -> Bool {
        let full = try element.text()
        let tail = String(full.suffix(160))
        guard full.count <= 700, matches(creditMarker, tail) || (relaxed && tail.contains("/")) else { return false }
        // The last non-empty text node, depth-first from the end.
        var stack: [Node] = [element]
        var last: TextNode?
        var visited = 0
        while let node = stack.popLast(), visited < 400 {
            visited += 1
            if let text = node as? TextNode {
                if !text.text().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { last = text; break }
                continue
            }
            if let el = node as? Element, ["pre", "code", "script", "style"].contains(el.tagName()) { continue }
            for child in node.getChildNodes() { stack.append(child) }
        }
        guard let last else { return false }
        let raw = last.getWholeText()
        guard let stripped = strippingTrailingCredit(raw, relaxed: relaxed), stripped != raw else { return false }
        // Never empty a block that had more to say than the credit.
        let remaining = squish(full).count - squish(raw).count + squish(stripped).count
        guard remaining > 0 || isCreditLine(full, relaxed: relaxed) else { return false }
        last.text(stripped)
        return true
    }

    // MARK: - Hero duplicates

    /// The image already drawn as the reader's hero repeats at the top of
    /// many bodies with its caption and credit. Climbs from the duplicate
    /// image through wrappers whose other children are only caption/credit
    /// furniture, and returns the outermost such wrapper.
    static func heroBlock(containing image: Element, root: Element) throws -> Element {
        var node: Element = image
        var hops = 0
        while let parent = node.parent(), parent !== root, hops < 6 {
            if ["article", "main", "body", "section"].contains(parent.tagName()) { break }
            var onlyCaptions = true
            for sibling in parent.children() where sibling !== node {
                if try isCaptionFurniture(sibling) { continue }
                onlyCaptions = false
                break
            }
            guard onlyCaptions else { break }
            node = parent
            hops += 1
        }
        if node === image, let figure = image.parent(), figure.tagName() == "figure" { return figure }
        return node
    }

    private static func isCaptionFurniture(_ element: Element) throws -> Bool {
        let tag = element.tagName()
        let text = squish(try element.text())
        if text.isEmpty, try element.select("img").isEmpty() { return true }
        if tag == "figcaption" { return true }
        let tokens = Set(hintTokens(of: element))
        if !tokens.isDisjoint(with: ["caption", "figcaption", "credit", "credits", "copyright"]), text.count < 500 {
            return true
        }
        return text.count < 140 && (isCreditLine(text) || isCaptionLabel(text))
    }

    private static let renditionSuffix = try! NSRegularExpression(
        pattern: #"(?:[-_](?:\d{2,5}x\d{2,5}|s\d{2,5}(?:-c\d{1,3})?|w\d{2,5}|h\d{2,5}|scaled|large|medium|small|thumb|thumbnail|full|crop(?:ped)?|\d{2,4}w)|@\dx)+$"#,
        options: [.caseInsensitive])

    /// Filename identity for CDN renditions that encode the size in the path
    /// (`/ace/standard/240/…/uuid.jpg` vs `/news/1024/…/uuid.jpg.webp`,
    /// `photo-1024x683.jpg` vs `photo.jpg`). Nil for generic names that
    /// can't identify one picture.
    static func imageFileKey(for url: URL) -> String? {
        let identity = URL(string: ReaderMediaRepair.identityKey(for: url)) ?? url
        var name = identity.lastPathComponent.lowercased()
        for _ in 0..<2 {
            let ext = (name as NSString).pathExtension
            guard ["jpg", "jpeg", "png", "webp", "gif", "avif", "heic"].contains(ext) else { break }
            name = (name as NSString).deletingPathExtension
        }
        let range = NSRange(name.startIndex..., in: name)
        name = renditionSuffix.stringByReplacingMatches(in: name, range: range, withTemplate: "")
        guard name.count >= 12, name.contains(where: \.isNumber) || name.count >= 20 else { return nil }
        guard !["image", "photo", "default", "placeholder", "thumbnail", "hero"].contains(where: { name == $0 }) else { return nil }
        return (identity.host?.lowercased() ?? "") + "|" + name
    }

    // MARK: - Recirculation

    /// Same site: registrable domains match (www./m./amp. ignored).
    static func isSameSite(_ url: URL?, as base: URL?) -> Bool {
        guard let host = url?.host?.lowercased(), let baseHost = base?.host?.lowercased() else { return false }
        return registrable(host) == registrable(baseHost)
    }

    private static func registrable(_ host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let secondLevel = labels[labels.count - 2]
        let take = (labels.last!.count == 2 && ["co", "com", "org", "net", "ac", "gov", "edu", "ne", "or"].contains(String(secondLevel))) ? 3 : 2
        return labels.suffix(take).joined(separator: ".")
    }

    private static let recircLabels = try! NSRegularExpression(
        pattern: #"^(?:more news|more|next|previous|prev|read more|read also|also read|also see|see also|related|related story|related stories|related articles?|related coverage|related content|recommended|recommended reading|must read|don['’]?t miss|read next|up next|next up|watch|watch now|listen|latest|trending|popular|more from [\w .&'’-]{1,30}|more on (?:this|that)(?: story)?|explore more|previously|earlier|also|in case you missed it|icymi|more coverage|further reading|dive deeper)\s*[:»›>|–—-]?\s*$"#,
        options: [.caseInsensitive])

    /// Lists whose every item is a single same-site link are recirculation
    /// rails ("Finally! Fury vs AJ venue and date confirmed", "Editor's
    /// Picks"); lines that are a label plus a same-site headline link
    /// ("More news: …") are the inline version. Lists of anchors within the
    /// page (tables of contents) and outbound resource lists stay.
    static func removeRecirculation(in root: Element, baseURL: URL?) throws {
        let rootLength = max(1, try root.text().count)
        for list in try root.select("ul, ol").array() {
            guard list.parent() != nil else { continue }
            let items = list.children().array().filter { $0.tagName() == "li" }
            guard !items.isEmpty else { continue }
            var allRecirc = true
            var listLength = 0
            for item in items {
                let text = squish(try item.text())
                listLength += text.count
                guard !text.isEmpty else { continue }
                let anchors = try item.select("a[href]").array()
                guard !anchors.isEmpty else { allRecirc = false; break }
                var linked = 0
                for anchor in anchors {
                    let href = try anchor.attr("href")
                    if href.hasPrefix("#") { allRecirc = false; break }
                    let resolved = URL(string: href, relativeTo: baseURL)?.absoluteURL
                    guard isSameSite(resolved, as: baseURL) else { allRecirc = false; break }
                    linked += squish(try anchor.text()).count
                }
                if !allRecirc { break }
                if Double(linked) < Double(text.count) * 0.85 { allRecirc = false; break }
            }
            guard allRecirc else { continue }
            // Footnotes and reference lists link back into the site too.
            let listTokens = Set(([list] + list.parents().array().prefix(3)).flatMap { hintTokens(of: $0) })
            if !listTokens.isDisjoint(with: ["footnote", "footnotes", "references", "reference", "citations", "sources", "notes", "endnotes", "bibliography", "toc"]) { continue }
            // Rails list headlines; READMEs and docs list short page names.
            let wordCounts = try items.map { squish(try $0.text()).split(separator: " ").count }
            let headlineLike = wordCounts.filter { $0 >= 4 }.count
            guard headlineLike * 5 >= items.count * 3 else { continue }
            // A list that is most of the page is the page (an index post).
            if listLength > rootLength * 2 / 5, items.count >= 3 { continue }
            if items.count >= 2 {
                try removeWithDanglingLabel(list)
            } else if listLength < 200, try isNearTop(list, of: root) {
                // A lone promoted link above the story ("Reader Q&A: …").
                try removeWithDanglingLabel(list)
            }
        }
        for block in try root.select("p, div, li, h3, h4, h5, h6").array() {
            guard block.parent() != nil, !block.children().contains(where: { blockLevel.contains($0.tagName()) }) else { continue }
            let text = squish(try block.text())
            guard !text.isEmpty, text.count <= 240 else { continue }
            let anchors = try block.select("a[href]").array()
            guard !anchors.isEmpty else { continue }
            var linked = 0
            var sameSite = true
            for anchor in anchors {
                let href = try anchor.attr("href")
                let resolved = URL(string: href, relativeTo: baseURL)?.absoluteURL
                if href.hasPrefix("#") || !isSameSite(resolved, as: baseURL) { sameSite = false; break }
                linked += squish(try anchor.text()).count
            }
            guard sameSite, linked > 0 else { continue }
            let isHeadingBlock = block.tagName().hasPrefix("h")
            let isLastChild = try block.nextElementSibling() == nil
            if anchors.count == 1, text.count == linked, try isSectionLink(anchors[0], text: text, baseURL: baseURL),
               !isHeadingBlock || isLastChild {
                // A section/tag slug ("Politics", "Drinks") left behind by a
                // recirculation card.
                try block.remove()
                continue
            }
            let unlinked = text.count - linked
            if unlinked <= 2, text.count <= 200, block.tagName() != "li" {
                // A paragraph that is one bare same-site link: a teaser.
                if anchors.count == 1, text.split(separator: " ").count >= 3 { try block.remove() }
                continue
            }
            // "More news: <headline>", "READ MORE | <headline>".
            guard let firstAnchor = anchors.first else { continue }
            let prefix = try prefixText(of: block, before: firstAnchor)
            if !prefix.isEmpty, prefix.count <= 40, Double(linked) >= Double(text.count - prefix.count) * 0.8,
               matches(recircLabels, prefix) {
                try block.remove()
            }
        }
    }

    private static let sectionPathWords: Set<String> = [
        "category", "categories", "tag", "tags", "topic", "topics", "section", "sections", "hub", "subject", "subjects"
    ]

    /// A short link to a section or tag page rather than an article:
    /// `/sections/politics/`, `/tag/ai`, or a path whose last segment is
    /// the link text itself (`/culture/drinks` "Drinks").
    private static func isSectionLink(_ anchor: Element, text: String, baseURL: URL?) throws -> Bool {
        let words = text.split(separator: " ")
        guard (1...3).contains(words.count), text.count <= 30 else { return false }
        guard let url = URL(string: try anchor.attr("href"), relativeTo: baseURL)?.absoluteURL else { return false }
        let segments = url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() }
        guard !segments.isEmpty, segments.count <= 3 else { return false }
        if segments.contains(where: sectionPathWords.contains) { return true }
        let slug = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "-")
        return segments.last == slug
    }

    /// Whether an element starts within the first quarter of `root`'s text.
    private static func isNearTop(_ element: Element, of root: Element) throws -> Bool {
        let full = squish(try root.text())
        let probe = String(squish(try element.text()).prefix(40))
        guard !probe.isEmpty, let range = full.range(of: probe) else { return false }
        return full.distance(from: full.startIndex, to: range.lowerBound) * 4 < max(1, full.count)
    }

    private static let blockLevel: Set<String> = [
        "p", "div", "section", "article", "blockquote", "li", "figure", "figcaption", "h1", "h2", "h3", "h4",
        "h5", "h6", "pre", "td", "th", "dd", "dt", "ul", "ol", "table", "aside", "header", "main", "tr", "dl"
    ]

    private static func prefixText(of block: Element, before anchor: Element) throws -> String {
        let full = squish(try block.text())
        let anchorText = squish(try anchor.text())
        guard let range = full.range(of: anchorText) else { return "" }
        return String(full[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
    }

    /// Removes an element and a heading/label immediately before it that
    /// only introduced it ("Editor's Picks", "More to read").
    static func removeWithDanglingLabel(_ element: Element) throws {
        if let previous = try element.previousElementSibling() {
            let text = squish(try previous.text())
            let isLabel = previous.tagName().hasPrefix("h") || ["p", "div", "span", "strong", "b"].contains(previous.tagName())
            if isLabel, text.count <= 50, try previous.select("img").isEmpty(),
               !text.contains(where: { ".!?:".contains($0) }),
               previous.tagName().hasPrefix("h") || isRailLabel(text) {
                try previous.remove()
            }
        }
        try element.remove()
    }

    // MARK: - Legal footers

    private static let legalPhrases = [
        "terms of use", "terms of service", "privacy policy", "cookie policy", "contact us", "about us",
        "your privacy choices", "do not sell", "accessibility", "advertise with us", "careers", "sitemap",
        "site map", "interest-based ads", "cookie settings", "manage cookies", "work for", "corrections",
        "subscription terms", "ad choices", "adchoices", "newsletters", "help center"
    ]

    /// Site footers that slipped into the content root: link lists naming
    /// terms/privacy/contact pages.
    static func removeLegalFooters(in root: Element) throws {
        for list in try root.select("ul, ol, p, div").array() {
            guard list.parent() != nil else { continue }
            let text = squish(try list.text()).lowercased()
            guard !text.isEmpty, text.count <= 900 else { continue }
            let hits = legalPhrases.filter { text.contains($0) }.count
            guard hits >= 3 else { continue }
            let anchors = try list.select("a").array()
            let linked = try anchors.reduce(0) { $0 + squish(try $1.text()).count }
            if anchors.count >= 3, Double(linked) >= Double(text.count) * 0.5 {
                try list.remove()
            }
        }
    }

    // MARK: - Leaf lines

    private static let weekdayWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun"
    ]
    private static let monthWords: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec"
    ]
    private static let timestampFiller: Set<String> = [
        "published", "updated", "last", "first", "modified", "posted", "on", "at", "am", "pm", "a", "m", "p",
        "edt", "est", "pdt", "pst", "cdt", "cst", "mdt", "mst", "utc", "gmt", "bst", "cet", "cest", "et", "pt",
        "ct", "ist", "aest", "aedt", "uk", "hkt", "sgt", "jst", "ago", "hour", "hours", "minute", "minutes",
        "min", "mins", "day", "days", "week", "weeks", "yesterday", "today", "read", "reading", "time",
        "st", "nd", "rd", "th", "and", "date", "created", "originally", "of", "words", "word", "blog", "back", "home",
        "link", "this", "post", "permalink"
    ]

    /// A line made only of publication-time furniture: "Fri 25 Sep 2026
    /// 15.34 EDT", "First published on …", "Friday 25 September 2026 23:04,
    /// UK", "Updated: 25 September, 2026", "3 hours ago".
    static func isTimestampLine(_ text: String) -> Bool {
        let t = squish(text).lowercased()
        guard !t.isEmpty, t.count <= 110, t.contains(where: \.isNumber) else { return false }
        let words = t.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard !words.isEmpty else { return false }
        var sawCalendar = false
        for word in words {
            let w = String(word)
            if w.allSatisfy(\.isNumber) { continue }
            // "10:04am" splits into "10" and "04am".
            if w.hasSuffix("am") || w.hasSuffix("pm"), w.dropLast(2).allSatisfy(\.isNumber), w.count > 2 { continue }
            if weekdayWords.contains(w) || monthWords.contains(w) { sawCalendar = true; continue }
            if w.count > 2, w.dropLast(2).allSatisfy(\.isNumber), ["st", "nd", "rd", "th"].contains(String(w.suffix(2))) { continue }
            if timestampFiller.contains(w) { continue }
            return false
        }
        let hasClock = t.range(of: #"(?<![$£€¥\d.,])\b(?:[01]?\d|2[0-3])[:.][0-5]\d\b(?![.,]\d)"#, options: .regularExpression) != nil
        let isoDate = t.range(of: #"\b\d{4}-\d{2}-\d{2}\b|\b\d{1,2}[./]\d{1,2}[./]\d{2,4}\b"#, options: .regularExpression) != nil
        let labeled = ["published", "updated", "posted", "modified", "ago"].contains(where: t.contains)
        return sawCalendar || hasClock || isoDate || labeled
    }

    /// "Robert Pearlman – Sep 24, 2026 5:40 pm |", "Barbara Moens, Financial
    /// Times – Sep 25, 2026 9:45 am": a name row glued to a timestamp.
    static func isNameAndTimestampRow(_ text: String) -> Bool {
        let t = squish(text)
        guard t.count <= 120, t.contains(where: \.isNumber) else { return false }
        let parts = t.replacingOccurrences(of: " / ", with: "|").components(separatedBy: CharacterSet(charactersIn: "–—|·•"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count >= 2 else { return false }
        var sawTimestamp = false
        for part in parts {
            if isTimestampLine(part) {
                // The row needs a real date, not just a number that could
                // be a price ("— $69.96").
                let lower = part.lowercased()
                let words = lower.split(whereSeparator: { !$0.isLetter })
                if words.contains(where: { monthWords.contains(String($0)) || weekdayWords.contains(String($0)) })
                    || lower.contains("ago") || lower.contains("am") || lower.contains("pm") { sawTimestamp = true }
                continue
            }
            if part.lowercased().hasSuffix("read") || part.lowercased().hasSuffix("reading time") { continue }
            if part.lowercased().hasPrefix("updated") || part.lowercased().hasPrefix("published") {
                if isTimestampLine(part) { sawTimestamp = true }
                continue
            }
            let lowerPart = part.lowercased()
            if lowerPart.hasSuffix(" min") || lowerPart.hasSuffix(" mins") || lowerPart.hasSuffix("minutes") || lowerPart.hasSuffix("words") { continue }
            let name = part.hasPrefix("By ") || part.hasPrefix("by ") ? String(part.dropFirst(3)) : part
            let words = name.split(whereSeparator: { $0 == " " || $0 == "," })
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "()[]@")) }.filter { !$0.isEmpty }
            guard (1...12).contains(words.count), words.allSatisfy({ w in
                guard let first = w.first else { return true }
                return first.isUppercase || ["and", "&", "of", "the"].contains(w.lowercased())
            }) else { return false }
        }
        return sawTimestamp
    }

    /// A timestamp carrying a clock time or a publish/update label — chrome
    /// even inside a timeline.
    static func isClockOrLabeledTimestamp(_ text: String) -> Bool {
        let t = squish(text).lowercased()
        if ["published", "updated", "posted", "modified", "ago"].contains(where: t.contains) { return true }
        return t.range(of: #"(?<![$£€¥\d.,])\b(?:[01]?\d|2[0-3])[:.][0-5]\d\b(?![.,]\d)"#, options: .regularExpression) != nil
    }

    private static let bylinePrefix = try! NSRegularExpression(
        pattern: #"^(?:by|written by|words by|story by|reporting by|report by|posted by|published by|text by|interview by)(?:\s+|(?=[A-Z]))"#,
        options: [.caseInsensitive])
    private static let bylineJoiners: Set<String> = [
        "and", "&", "with", "in", "from", "for", "at", "of", "the", "reporting", "staff", "writer", "reporter",
        "correspondent", "editor", "contributor", "news", "senior", "chief", "on", "|", "·", "-", "–", "—",
        "and", "de", "da", "van", "von", "der", "la", "le", "bin", "al", "min", "read", "reading", "time",
        "updated", "published", "via", "team", "edited", "by", "photographs", "illustrations", "on"
    ]

    /// "By Jane Doe", "ByVirma Simonette RiveraReporting fromManila and
    /// Kelly Ng", "By DHH on August 21, 2026", "Written by Jane Doe and John
    /// Roe | Aug 19th, 2026": a byline row, not prose.
    static func isBylineLine(_ text: String) -> Bool {
        let t = squish(text)
        guard t.count >= 4, t.count <= 110 else { return false }
        let range = NSRange(t.startIndex..., in: t)
        guard let match = bylinePrefix.firstMatch(in: t, range: range), let prefixRange = Range(match.range, in: t) else { return false }
        let prefix = t[prefixRange]
        let rest = String(t[prefixRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard let first = rest.first, first.isUppercase else { return false }
        if !prefix.contains(" ") {
            // Glued ("ByVirma"): only the title-case "By" followed by a
            // capitalized word, so "BYOC" and "Byte" never qualify.
            guard prefix == "By" || prefix == "by", rest.dropFirst().first?.isLowercase == true else { return false }
        }
        // Sentence punctuation mid-line means prose ("By registering this…").
        if rest.range(of: #"[.!?]\s+[a-z]"#, options: .regularExpression) != nil { return false }
        if rest.hasSuffix("?") || rest.hasSuffix("!") { return false }
        // Glued spans ("RiveraReporting fromManila") read as separate words.
        var spaced = ""
        var previous: Character = " "
        for character in rest {
            if character.isUppercase, previous.isLowercase { spaced.append(" ") }
            spaced.append(character)
            previous = character
        }
        let words = spaced.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "|" || $0 == "·" })
        guard !words.isEmpty, words.count <= 16 else { return false }
        let firstWord = words[0].lowercased()
        // "By The Associated Press" is a byline; "By the numbers" is not.
        let theOutlet = firstWord == "the" && words[0].first?.isUppercase == true && words.count > 1 && words[1].first?.isUppercase == true
        if weekdayWords.contains(firstWord) || monthWords.contains(firstWord) || (!theOutlet && ["the"].contains(firstWord)) || ["a", "an", "this", "that", "then", "now", "far", "contrast", "comparison", "default", "design", "definition", "law", "night", "day", "noon", "midnight", "all", "most", "some", "using", "adding", "making", "taking"].contains(firstWord) { return false }
        var lowercaseWords = 0
        for word in words {
            let w = String(word)
            guard let c = w.first else { continue }
            if c.isUppercase || c.isNumber || !c.isLetter { continue }
            if bylineJoiners.contains(w.lowercased()) || monthWords.contains(w.lowercased()) { continue }
            lowercaseWords += 1
        }
        return lowercaseWords == 0
    }

    private static let roleOnly = try! NSRegularExpression(
        pattern: #"^(?:(?:staff|senior|chief|contributing|special|guest|freelance|deputy|associate|executive|managing|features?|news|sports?|political|politics|science|tech(?:nology)?|business|entertainment|culture|foreign|national|breaking news|assistant|digital|investigative|health|climate|economics|white house|washington|legal|global|world)\s+){0,3}(?:writer|reporter|editor|correspondent|columnist|contributor|producer|photographer|journalist|critic|writers|reporters|editors)$"#,
        options: [.caseInsensitive])

    static func isRoleOnlyLine(_ text: String) -> Bool {
        let t = squish(text)
        guard t.count <= 50 else { return false }
        return matches(roleOnly, t)
    }

    /// A bare byline label whose name sits in the next block ("By" /
    /// "Jane Doe & John Roe").
    static func isBylineLabel(_ text: String) -> Bool {
        ["by", "by:", "written by", "written by:", "words by", "story by", "reporting by", "authors", "author", "author:", "authors:"].contains(squish(text).lowercased())
    }

    /// Two to six capitalized words (with "&"/"and" joiners): a name list.
    static func looksLikeNameList(_ text: String) -> Bool {
        let t = squish(text).trimmingCharacters(in: CharacterSet(charactersIn: "&,; "))
        guard !t.isEmpty, t.count <= 80, !t.contains(where: { ".!?:".contains($0) && $0 != "." }) else { return false }
        let words = t.split(separator: " ")
        guard (1...10).contains(words.count) else { return false }
        return words.allSatisfy { w in
            guard let first = w.first else { return true }
            return first.isUppercase || ["and", "&", "with"].contains(w.lowercased()) || (w.count <= 3 && w.hasSuffix("."))
        } && words.count >= 2
    }

    /// A section kicker set as the story's first block: "BOOK REVIEW",
    /// "cyber-crime", "Deck the Stage". Case-uniform labels always; short
    /// title-case puns only when a short dek follows.
    static func isLeadingKicker(_ text: String, nextText: String?) -> Bool {
        let t = squish(text)
        guard !t.isEmpty, t.count <= 30, !t.contains(where: { ".!?:;,\"“”".contains($0) }) else { return false }
        let words = t.split(separator: " ")
        guard words.count <= 4 else { return false }
        let letters = t.filter(\.isLetter)
        guard letters.count >= 3 else { return false }
        if letters == letters.uppercased() || letters == letters.lowercased() { return words.count <= 3 }
        guard let next = nextText.map(squish), next.count >= 40, next.count <= 260 else { return false }
        return words.allSatisfy { $0.first?.isUppercase == true || ["the", "a", "of", "in", "on", "to", "and", "for"].contains($0.lowercased()) }
    }

    /// Standalone recirculation/section labels whose rail was removed:
    /// "You May Also Like", "More to Read", "Most Read in California".
    private static let railLabel = try! NSRegularExpression(
        pattern: #"^(?:you (?:may|might) (?:also )?like|more to (?:read|explore|watch)|most (?:read|viewed|popular|shared|watched)(?: [\w .&'’-]{1,30})?|related(?: (?:articles?|stories|posts|coverage|content|topics|reading|links|videos?))?|recommended(?: (?:for you|stories|articles|reading|videos?))?|editor['’]?s['’]? picks|top stories|trending(?: now| stories)?|latest (?:news|stories|videos?)|more (?:news|stories|videos?|headlines)|read next|up next|what to read next|don['’]?t miss|in other news|explore more(?: on (?:these|this) topics?)?|more from [\w .&'’-]{1,40}|more in [\w .&'’-]{1,30}|popular on [\w .&'’-]{1,30}|more on this story|popular (?:now|stories|articles)|keep reading|continue reading|recommended videos?|sponsored (?:content|stories|links)|around the web|from our partners|paid (?:content|partner content|post)|promoted (?:content|stories|links)|topics|tags|filed (?:in|under):?|more to discover|next article|previous article|read this next|about the authors?|meet the authors?|more by this author|more by(?: [\w .'’-]{1,40})?|competing interests|subjects|partner content|advertorial|sponsored|featured videos?|latest posts?|view all posts by [\w .'’-]{1,40}|all posts|see all topics)\s*:?$"#,
        options: [.caseInsensitive])

    static func isRailLabel(_ text: String) -> Bool {
        let t = squish(text)
        guard t.count <= 50 else { return false }
        return matches(railLabel, t)
    }

    /// Promotional and consent sentences, video-player notices, social
    /// embed placeholders, sign-up confirmations, publisher self-promotion.
    private static let promoLine = try! NSRegularExpression(
        pattern: #"^(?:please use chrome browser for a more accessible video player|this (?:tweet|post|video|content|embed) is (?:currently )?unavailable\b.*|(?:prefer|add) (?:the )?[\w .'’&-]{2,40} on google\b.*|set us as (?:a )?preferred(?: source)?\b.*|see more from [\w .'’&-]{2,40} in google search\b.*|skip past newsletter promotion|after newsletter promotion|thanks? (?:you )?for (?:signing up|subscribing)!?.*|be the first to know!?|by (?:continuing|signing up|subscribing|clicking|submitting|registering|entering)\b.{0,60}\b(?:you (?:agree|acknowledge|confirm|consent)|agree to)\b.*|(?:sign up|subscribe|register) (?:to|for) (?:our|the|my|this)?\s?[\w .'’&-]{0,50}(?:newsletter|briefing|digest|bulletin|alerts?|updates|report|emails?)\b.{0,80}|get (?:the|our) [\w .'’&-]{0,40}(?:newsletter|briefing|alerts?|app)\b.{0,80}|download (?:the|our) [\w .'’&-]{0,30}app\b.*|follow [\w .'’&-]{1,40} on (?:x|twitter|facebook|instagram|threads|bluesky|tiktok|youtube|google news|linkedin)\b.*|contact [\w .'’&-]{2,40} editors? (?:on|for|about) this story\b.*|for more (?:about|on) [^.]{3,90}?,? (?:visit|head over to|check out|go to|follow|see) [\w .'’&-]{2,50}\.?|story continues below(?: advertisement)?|article continues below(?: advertisement)?|continue reading below|scroll to continue(?: (?:with content|reading))?|advertisement\s*-?\s*scroll to continue|sponsor message|support (?:our|independent|trusted|quality) journalism\b.*|(?:become|join) (?:a|our) (?:member|subscriber|supporter|patron)s?\b.{0,80}|already (?:a subscriber|have an account)\??.{0,60}|this (?:site|page) is protected by recaptcha\b.*|embedded content|skip (?:twitter|instagram|youtube|facebook|tiktok|bluesky|threads) (?:post|content|video)(?: \d+)?|allow (?:twitter|instagram|youtube|facebook|tiktok) content\??|(?:twitter|instagram|youtube|facebook|tiktok) (?:post|content)(?: \d+)?|content is not available|view (?:this post|more) on (?:instagram|x|twitter|tiktok|facebook|youtube)|npr does not offer or accept money for coverage or interviews\b.*|get editor[- ]selected deals texted right to your phone!?|listen (?:and|&) subscribe:.*|listen to (?:this|the) (?:article|story)\b.{0,40}|(?:\d+ )?min(?:ute)?s? listen|your privacy choices|this (?:article|story|post|piece|essay|interview) (?:originally appeared|first appeared|was (?:originally |first )?(?:published|posted)) (?:in|on|at|by)\b.{0,200}|this (?:article|story|post) is from [^.]{1,80}newsletter\b.*|sign up\b.{0,140}\b(?:by email|email|inbox|newsletter|updates|alerts)\b.{0,80}|subscribe(?: for free| now| today| here)?:?|filed (?:in|under)\s*[:—–-]\s*.{1,80}|your browser does not support (?:the )?(?:video|audio|iframe|html5|embedded)\b.*|(?:log in|sign in|subscribe|register) (?:now )?to (?:keep|continue) reading\b.*|learn more about [\w .'’&-]{1,40} or log in\b.*|this is (?:today['’]?s|this week['’]?s|the latest) edition of [^.]{1,60}newsletter\b.*|(?:manage )?cookie settings|sign in to your [\w .'’&-]{1,30} account|our security systems have detected\b.*|you are not authorized to access this content\b.*|save your (?:seat|spot)\b.{0,60}|(?:email|e-mail|twitter|x|bluesky|mastodon|instagram|facebook|linkedin|threads|tiktok)\s*:\s*@?[\w.@()\-]{2,60}(?:\s*\(at\)\s*[\w.]+)?\.?|if you (?:enjoyed|liked|found|appreciated) this (?:post|article|piece|story|essay)\b.{0,200}|[«‹←]\s?.{1,80}|.{1,80}\s?[»›→]|(?:«\s*)?(?:previous|next) (?:post|article|story|entry):.{0,160}|add to (?:cart|bag|basket)|signing up is free!?|(?:by )?(?:signing up|sign up|subscribing|subscribe)\b.{0,80}\bread the rest\b.{0,160}|this (?:article|story|piece) (?:is|was) republished from\b.{0,200}|originally published (?:in|on|at|by)\b.{0,160}|this post was (?:created|published|updated|written) on\b.{0,80}|©.{0,80}all rights reserved\.?|(?:design|theme|template) (?:by|:)\s*[\w .]{2,30}|was this (?:helpful|page helpful|article helpful)\??|skip (?:next|previous) section\b.*|thanks for reading!?|prices listed reflect\b.{0,200}|check out our daily deals\b.{0,300}|.{0,160}\bsign up here to receive\b.{0,200}|all (?:items|content|materials) on this (?:website|site) (?:are|is) (?:the )?copyright\b.*|(?:blog )?comments powered by(?: disqus)?\b.{0,40}|this (?:newsletter|episode|podcast|post|article|edition) is (?:brought to you|sponsored|supported|presented) by\b.{0,300}|translation created by artificial intelligence\b.{0,40}|read ?time:?\s*\d+\s*min(?:ute)?s?(?: read)?|home\s*[/›>»|]\s*.{1,80}|\d+ points?,? \d+ comments?(?: on hacker news)?|reply (?:via|by email)\b.{0,80}|add us(?: on google| as a (?:preferred )?source)?|this entry was posted in\b.{0,200}|buy (?:it )?now(?: on| at)?:?|set [\w .'’&-]{2,40} as (?:a )?preferred source\b.*|(?:become|upgrade to) a paid (?:member|subscriber)\b.*|free members get access\b.*|our site['’]s security protections triggered a block\b.*|if you would like to inquire about permission to access our content\b.*|cloudflare ray id:?\s*\w+|you don['’]t have permission to access (?:the page|this resource)\b.*|what is this page\?.{0,300}|(?:please )?(?:enable|turn on) (?:javascript|cookies)(?: and cookies)?(?: to continue| in your browser)?\.?|checking (?:if the site connection is secure|your browser)\b.*|verify (?:you are|you['’]re) (?:a )?human\b.*|access denied\.?|request unsuccessful\. incapsula\b.*|\(?\d{4}年\d{1,2}月\d{1,2}日[^)]{0,20}\)?|(?:if you['’]re enjoying this article|when you subscribe|subscriptions keep this|great [\w ]{1,30} journalism requires|on supporting [\w ]{1,30} journalism|by purchasing a subscription|consider supporting (?:our|us|independent)|please consider (?:subscribing|supporting|donating)|we['’]re looking to host the most interesting)\b.{0,500}|scroll down for the next article|the authors? declares? no competing interests\.?|doi:\s*https?://\S+|\(notes?: \d+\)|[\w-]{2,40} (?:liked|reblogged) this(?: from [\w-]{2,40})?|see more [\w .'’&-]{2,50} when you search on google\b.*|.{0,60}\badd us as a preferred source\b.*|a free press is a cornerstone of a healthy democracy\b.*|[^.]{0,80}\b(?:in|on) the (?:video )?player (?:above|below)\.?|[^.]{0,80}\bin the video (?:above|below)\.?|.{0,120}wherever you (?:get|listen to) (?:your )?podcasts\.?|.{0,200}\b(?:receives|received) (?:financial )?support (?:from|through)\b.{0,200}\bsolely responsible for (?:all )?(?:this )?content\.?|(?:©|\(c\)|copyright)\s*(?:\d{4}|[\w.,'’& -]{2,60}\d{4})\b.{0,200}|listen\s*[·•|-]?\s*\d{1,2}:\d{2}(?:\s*\d{1,2}:\d{2})?|[\w .'’&-]{1,30} newsletters?|(?:want [^?]{3,80}\? )?subscribe (?:to|now|today|here)\b.{0,200}|(?:listen|subscribe|follow)(?: and subscribe| here| now)?: (?:apple|spotify|youtube|google|overcast|pocket casts|amazon|wherever)\b.{0,120}|join [\d,.+k ]+(?:readers|subscribers|members|people)\b.{0,200}|keep reading with a (?:free )?account\.?|tags?\s*:\s*[^.]{1,120}|gambling problem\? call\b.*|if you or someone you know has a gambling problem\b.*)$"#,
        options: [.caseInsensitive])

    static func isPromoLine(_ text: String) -> Bool {
        let t = squish(text)
        guard !t.isEmpty, t.count <= 600 else { return false }
        return matches(promoLine, t)
    }

    private static let consentPhrases = [
        "sale or sharing of your personal information", "share or sale of personal information", "opt out of the sale",
        "strictly necessary cookies", "these cookies", "your privacy choices", "global privacy control",
        "cookie preferences", "iab tcf", "vendor list", "manage consent", "we use cookies", "targeting cookies",
        "performance cookies", "functional cookies", "advertising cookies", "do not sell or share", "cookie policy",
        "personal information for targeted advertising", "consent preferences"
    ]

    /// Consent-manager and CCPA preference text that landed in the body.
    /// Journalism about privacy rarely stacks two of these phrases.
    static func isConsentBlock(_ text: String) -> Bool {
        guard text.count < 2500 else { return false }
        let lower = text.lowercased()
        let hits = consentPhrases.filter { lower.contains($0) }.count
        return hits >= 2 || (hits == 1 && text.count < 300)
    }

    /// Affiliate/commerce disclosures: "If you purchase … through a link on
    /// our website, Variety may receive an affiliate commission."
    static func isAffiliateDisclosure(_ text: String) -> Bool {
        guard text.count <= 450 else { return false }
        let lower = text.lowercased()
        guard lower.contains("commission") || lower.contains("affiliate") else { return false }
        return (lower.contains("earn") || lower.contains("receive") || lower.contains("paid"))
            && (lower.contains("link") || lower.contains("purchase") || lower.contains("buy"))
    }

    /// A press-contact card: names, a phone number and an email address.
    static func isContactCard(_ text: String) -> Bool {
        guard text.count <= 260, text.contains("@") else { return false }
        let hasEmail = text.range(of: #"[\w.+-]+@[\w-]+\.[\w.]+"#, options: .regularExpression) != nil
        let hasPhone = text.range(of: #"\d{3}[-. )]\d{3}[-. ]\d{4}"#, options: .regularExpression) != nil
        return hasEmail && hasPhone
    }

    private static let languageNames: Set<String> = [
        "english", "français", "deutsch", "italiano", "español", "português", "中文", "日本語", "한국어", "русский",
        "العربية", "nederlands", "polski", "türkçe", "svenska", "dansk", "norsk", "suomi", "ελληνικά", "עברית",
        "हिन्दी", "bahasa", "tiếng", "việt", "català", "čeština", "magyar", "română", "українська", "简体中文", "繁體中文"
    ]

    /// A language switcher: "English Français Deutsch Italiano 中文".
    static func isLanguageSwitcher(_ text: String) -> Bool {
        let words = squish(text).lowercased().split(whereSeparator: { $0 == " " || $0 == "|" || $0 == "/" || $0 == "·" })
        guard words.count >= 3, words.count <= 20 else { return false }
        return words.filter { languageNames.contains(String($0)) }.count * 4 >= words.count * 3
    }

    /// Error pages and bot walls judged on a page's whole text (never on a
    /// single block, where the phrase may be quoted in a story).
    static func isErrorPageText(_ text: String) -> Bool {
        let lower = squish(text).lowercased()
        guard lower.count < 600 else { return false }
        if isBlockPageLine(lower) { return true }
        // Generic error wording only when the page is barely more than it.
        guard lower.count < 260 else { return false }
        return ["the requested url does not exist", "404 - page not found", "404 page not found",
            "page not found", "anubis could not load", "making sure you're not a bot", "making sure you’re not a bot",
            "please upgrade your browser", "your browser is not supported", "please enable js and disable any ad blocker"].contains(where: lower.contains)
    }

    /// A whole block that is a bot wall or block page.
    static func isBlockPageLine(_ text: String) -> Bool {
        let lower = squish(text).lowercased()
        return ["security protections triggered a block", "cloudflare ray id", "you don't have permission to access",
                "you don’t have permission to access", "the website you are visiting is protected",
                "inquire about permission to access our content", "checking your browser before accessing",
                "verify you are human", "enable javascript and cookies to continue", "anubis could not load its javascript",
                "set up anubis to protect", "please enable js and disable any ad blocker"].contains(where: lower.contains)
    }

    /// Everything the leaf sweep drops on text alone.
    static func isJunkLine(_ text: String) -> Bool {
        let t = squish(text)
        guard !t.isEmpty else { return false }
        // Paragraph-length text can only be a promo, consent, disclosure or
        // contact block; the label/byline/credit shapes are all short.
        let length = t.count
        if length > 140 {
            return isPromoLine(t) || isConsentBlock(t) || isAffiliateDisclosure(t) || isContactCard(t)
                || (length < 400 && isBlockPageLine(t))
        }
        return isPromoLine(t) || isRailLabel(t) || isBylineLine(t) || isRoleOnlyLine(t)
            || isCaptionLabel(t) || isLoneSymbol(t) || isConsentBlock(t) || isNameAndTimestampRow(t)
            || isContactCard(t) || (t.count < 400 && isBlockPageLine(t)) || isAffiliateDisclosure(t) || isLanguageSwitcher(t)
    }

    /// Separator debris: "|", "•", "—", "»", and conjunction orphans ("or")
    /// left when the links around them were removed.
    static func isLoneSymbol(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["or", "and", "()", "[]", "( )"].contains(t.lowercased()) { return true }
        // Decorative emoji on their own line: "✍️", "📰", "🗨️".
        if t.count <= 3, !t.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }),
           t.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || $0.properties.isEmoji && $0.value > 0x2000 }) { return true }
        guard !t.isEmpty, t.count <= 3 else { return false }
        return t.allSatisfy { "|•·—–-»«›‹>*~+=_/\\:;,.…#".contains($0) }
    }

    // MARK: - Stray characters

    /// Invisible and broken characters in text nodes: zero-width spaces,
    /// word joiners, BOMs, replacement/object characters, and entity
    /// literals that were escaped twice ("&amp;nbsp;" shows as "&nbsp;").
    /// Zero-width (non-)joiners stay where they join letters of scripts that
    /// need them and inside emoji sequences.
    static func cleanStrayCharacters(in root: Element) throws {
        var stack: [Node] = [root]
        while let node = stack.popLast() {
            if let element = node as? Element, ["pre", "code", "script", "style", "textarea"].contains(element.tagName()) { continue }
            if let text = node as? TextNode {
                let raw = text.getWholeText()
                if let cleaned = cleanedText(raw) { text.text(cleaned) }
                continue
            }
            stack.append(contentsOf: node.getChildNodes())
        }
    }

    private static let entityLiteral = try! NSRegularExpression(
        pattern: #"&(?:nbsp|amp|quot|apos|lt|gt|ndash|mdash|rsquo|lsquo|rdquo|ldquo|hellip|#\d{2,6}|#x[0-9a-fA-F]{2,5});"#)

    static func cleanedText(_ raw: String) -> String? {
        var needsWork = false
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0xFFFD, 0xFFFC, 0x00AD, 0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F: needsWork = true
            case 0x26: needsWork = true
            default: continue
            }
            if needsWork { break }
        }
        guard needsWork else { return nil }
        var output = String.UnicodeScalarView()
        let scalars = Array(raw.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            switch scalar.value {
            case 0x200B, 0x2060, 0xFEFF, 0xFFFD, 0xFFFC, 0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F:
                continue
            case 0x200C, 0x200D:
                // Keep between two non-ASCII letters/symbols (Persian, Indic,
                // emoji ZWJ sequences); drop next to ASCII or spaces.
                let before = index > 0 ? scalars[index - 1] : nil
                let after = index + 1 < scalars.count ? scalars[index + 1] : nil
                if let before, let after, !before.isASCII, !after.isASCII { output.append(scalar) }
            default:
                output.append(scalar)
            }
        }
        var result = String(output)
        if result.contains("&"), entityLiteral.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)) != nil {
            result = result.decodingHTMLEntities()
        }
        return result == raw ? nil : result
    }

    // MARK: - Whitespace-safe removal

    /// Removes an inline element; when it carried whitespace between two
    /// words (`Liverpool<b> </b>and`), a single space is left behind so the
    /// neighbors don't glue together.
    static func removePreservingSpace(_ element: Element) throws {
        let raw = element.getChildNodes().isEmpty ? "" : ((try? element.text(trimAndNormaliseWhitespace: false)) ?? "")
        let needsSpace = !raw.isEmpty && raw.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) || $0 == "\u{A0}" }
        if needsSpace {
            try element.replaceWith(TextNode(" ", nil))
        } else {
            try element.remove()
        }
    }

    // MARK: - Helpers

    static func squish(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
