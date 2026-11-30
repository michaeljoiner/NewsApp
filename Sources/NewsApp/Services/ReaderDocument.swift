import Foundation
import SwiftSoup

// MARK: - Theme

/// Everything the reader stylesheet needs to paint a story in the active
/// Look: colors as CSS color strings, the body face as a CSS font stack,
/// and the metrics the user controls. Platform code builds one of these
/// from `SettingsStore`; the document builder is platform-neutral.
struct ReaderDocumentTheme: Equatable, Sendable {
    var paper: String
    var ink: String
    var headline: String
    var secondary: String
    var accent: String
    /// Link color: the accent, lifted toward white on dark paper so a deep
    /// accent (oxblood) stays legible against it.
    var link: String
    var hairline: String
    var codeBackground: String
    var stripe: String
    var isDark: Bool
    /// CSS `font-family` stack for body copy and headings.
    var fontFamily: String
    /// `@font-face` rules for bundled faces, or empty. URLs in here are
    /// resolved against the page's base URL (the resource bundle root).
    var fontFaces: String
    /// Body size in CSS pixels (already scaled by the type scale and the
    /// platform's Dynamic Type factor).
    var bodyFontSize: Double
    /// Unitless line-height multiplier.
    var lineHeight: Double
    /// Extra letter spacing in em for faces that want it (0 for most).
    var letterSpacing: Double = 0
    /// Horizontal page padding in CSS pixels.
    var horizontalPadding: Double = 20
    /// Maximum measure for the text column.
    var maxWidth: Double = 680
    /// Space from the native reader boundary to the document header. Hosts
    /// may tighten this when their scroll view already supplies chrome-safe
    /// content insets.
    var topPadding: Double = 24
    /// Header spacing before the source identity row.
    var sourceTopMargin: Double = 12

    /// The `@font-face` rules for the bundled Bergoom (Terminal) face, as
    /// URLs relative to `Bundle.module.bundleURL` — the base URL every
    /// reader web view loads its document with.
    static let bergoomFontFaces: String = """
    @font-face { font-family: "Bergoom"; font-weight: 400; src: url("Fonts/Bergoom-Regular.otf") format("opentype"); }
    @font-face { font-family: "Bergoom"; font-weight: 600; src: url("Fonts/Bergoom-Semibold.otf") format("opentype"); }
    @font-face { font-family: "Bergoom"; font-weight: 700; src: url("Fonts/Bergoom-Bold.otf") format("opentype"); }
    """
}

extension ReaderFontFamily {
    /// The CSS stack for each selectable family. System designs map to the
    /// WebKit generic families (`ui-serif` is New York, `ui-rounded` is SF
    /// Rounded, `ui-monospace` is SF Mono); named faces fall back along
    /// the same design axis.
    var cssFontFamily: String {
        switch self {
        case .sans: return "-apple-system, system-ui, \"SF Pro Text\", \"Helvetica Neue\", Helvetica, Arial, sans-serif"
        case .serif: return "ui-serif, \"New York\", Georgia, \"Times New Roman\", serif"
        case .rounded: return "ui-rounded, \"SF Pro Rounded\", -apple-system, system-ui, sans-serif"
        case .mono: return "ui-monospace, \"SF Mono\", Menlo, Consolas, monospace"
        case .classic: return "\"New York\", ui-serif, Georgia, serif"
        case .display: return "\"SF Pro Display\", -apple-system, system-ui, sans-serif"
        case .georgia: return "Georgia, ui-serif, \"Times New Roman\", serif"
        case .iowan: return "\"Iowan Old Style\", ui-serif, Georgia, serif"
        case .baskerville: return "Baskerville, \"Libre Baskerville\", ui-serif, Georgia, serif"
        case .palatino: return "Palatino, \"Palatino Linotype\", \"Book Antiqua\", ui-serif, serif"
        case .charter: return "Charter, ui-serif, Georgia, serif"
        case .avenir: return "\"Avenir Next\", Avenir, -apple-system, system-ui, sans-serif"
        case .seravek: return "Seravek, -apple-system, system-ui, sans-serif"
        case .terminal: return "\"Bergoom\", ui-monospace, \"SF Mono\", Menlo, monospace"
        }
    }
}

// MARK: - Header

struct ReaderDocumentHeader: Equatable, Sendable {
    var kicker: String?
    var title: String
    var byline: String?
    var heroURL: URL?
    /// Optional dek under the hero (the Mac reader shows the feed summary
    /// when it differs from the story's opening).
    var standfirst: String?
    /// Small source identity beside the kicker. Hosts may omit it; the
    /// document falls back to the same text-only header as before.
    var sourceIconURL: URL?
    /// Shows the compact offline-status affordance beside existing metadata.
    /// Off by default so platforms that do not surface this status keep their
    /// current header unchanged.
    var isAvailableOffline: Bool

    init(kicker: String? = nil, title: String, byline: String? = nil, heroURL: URL? = nil,
         standfirst: String? = nil, sourceIconURL: URL? = nil, isAvailableOffline: Bool = false) {
        self.kicker = kicker
        self.title = title
        self.byline = byline
        self.heroURL = heroURL
        self.standfirst = standfirst
        self.sourceIconURL = sourceIconURL
        self.isAvailableOffline = isAvailableOffline
    }
}

/// The body area's state. `html` is already-sanitized markup produced by
/// `ReaderDocument.sanitizedBody`; `status` is the small mono-caps line
/// shown under the text while the pipeline is still escalating.
struct ReaderDocumentBody: Equatable, Sendable {
    var html: String
    var status: ReaderDocumentStatus

    static let empty = ReaderDocumentBody(html: "", status: .none)
}

enum ReaderDocumentStatus: Equatable, Sendable {
    case none
    /// Nothing to show yet; a spinner and the label.
    case fetching
    /// Text is on screen; a thin teaser is being upgraded in place.
    case upgrading
    /// The pipeline ended without readable text. Never leave a terminal
    /// failure looking like active network work.
    case unavailable
    /// Full extraction ended thin (paywall, bot wall), so the feed-provided
    /// excerpt remains on screen. Terminal; offers the publisher page.
    case excerpt
    /// No connection; the excerpt stays, with Try Again.
    case offline
    /// The site didn't answer. Offers Try Again and the publisher page.
    case unreachable

    /// Active network work: the header rule animates.
    var isLoading: Bool { self == .fetching || self == .upgrading }
}

// MARK: - Document

/// Builds the reader page: a self-contained HTML document with the reader
/// stylesheet, the story header, and a sanitized body. This is the same
/// shape Safari Reader uses (Reader is a WebKit page with a stylesheet),
/// which is why tables, lists, links, emphasis, figures, and code render
/// exactly as the author formatted them instead of being flattened to
/// paragraphs of plain text.
///
/// Security: body markup is untrusted feed/page content. It's reduced to a
/// strict element/attribute whitelist (no scripts, frames, forms, styles,
/// event handlers, or non-http(s) URLs) before it's ever placed in a page,
/// and the hosting web views additionally run with content JavaScript off.
enum ReaderDocument {
    /// The full page for a first load.
    static func page(header: ReaderDocumentHeader, body: ReaderDocumentBody, theme: ReaderDocumentTheme) -> String {
        """
        <!DOCTYPE html>
        <html lang="en"\(body.status.isLoading ? " data-loading=\"1\"" : "")>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover">
        <meta name="referrer" content="no-referrer-when-downgrade">
        <style>\(stylesheet(theme))</style>
        </head>
        <body>
        <article class="reader">
        \(headerHTML(header))
        <div id="summary-slot"></div>
        <div id="status-top">\(topStatusHTML(body.status))</div>
        <div id="body">\(body.html)</div>
        <div id="status">\(statusHTML(body.status))</div>
        </article>
        </body>
        </html>
        """
    }

    /// A page with header only, for the instant paint while content loads.
    static func blankPage(theme: ReaderDocumentTheme) -> String {
        page(header: ReaderDocumentHeader(kicker: nil, title: "", byline: nil, heroURL: nil),
             body: .empty, theme: theme)
    }

    static func headerHTML(_ header: ReaderDocumentHeader) -> String {
        var parts: [String] = ["<header>"]
        let kicker = header.kicker?.isEmpty == false ? header.kicker : nil
        let sourceIcon = header.sourceIconURL.flatMap { isHTTPURL($0) ? $0 : nil }
        let hasSource = kicker != nil || sourceIcon != nil
        let byline = header.byline?.isEmpty == false ? header.byline : nil
        let offlineControl = header.isAvailableOffline ? offlineStatusHTML : ""
        if hasSource {
            parts.append("<div class=\"source\">")
            if let sourceIcon {
                let src = escapeAttribute(sourceIcon.absoluteString)
                parts.append("<img src=\"\(src)\" alt=\"\" decoding=\"async\" onerror=\"this.remove()\">")
            }
            if let kicker {
                parts.append("<p class=\"kicker\">\(escape(kicker))</p>")
            }
            if header.isAvailableOffline && byline == nil {
                parts.append(offlineControl)
            }
            parts.append("</div>")
        }
        if !header.title.isEmpty {
            if header.isAvailableOffline && byline == nil && !hasSource {
                parts.append("<div class=\"title-row\"><h1>\(escape(header.title))</h1>\(offlineControl)</div>")
            } else {
                parts.append("<h1>\(escape(header.title))</h1>")
            }
        }
        if let byline {
            if header.isAvailableOffline {
                parts.append("<div class=\"byline-row\"><p class=\"byline\">\(escape(byline))</p>\(offlineControl)</div>")
            } else {
                parts.append("<p class=\"byline\">\(escape(byline))</p>")
            }
        }
        if !header.title.isEmpty || kicker != nil || sourceIcon != nil || header.byline != nil {
            parts.append("<hr class=\"rule\">")
        }
        if let hero = header.heroURL, isHTTPURL(hero) {
            // The hero links to itself so hosts can offer an image preview
            // (the Mac lightbox); hosts that don't want that ignore image
            // URLs in their link handler.
            let src = escapeAttribute(hero.absoluteString)
            parts.append("<figure class=\"hero\"><a href=\"\(src)\" class=\"hero-link\"><img src=\"\(src)\" alt=\"\" decoding=\"async\"></a></figure>")
        }
        if let standfirst = header.standfirst, !standfirst.isEmpty {
            parts.append("<p class=\"standfirst\">\(escape(standfirst))</p>")
        }
        parts.append("</header>")
        return parts.joined(separator: "\n")
    }

    private static let offlineStatusHTML = """
    <a class="offline-status" href="newsapp-reader://offline-status" aria-label="Available offline" title="Available offline">
      <svg viewBox="0 0 20 20" aria-hidden="true" focusable="false">
        <circle class="badge" cx="10" cy="10" r="8.25"/>
        <path class="arrow" d="M10 5.5v7m0 0L7.25 9.75M10 12.5l2.75-2.75"/>
      </svg>
    </a>
    """

    /// Hosts handle these in their link policy.
    static let retryURL = "newsapp-reader://retry"
    static let openOriginalURL = "newsapp-reader://open-original"

    /// The line above the text while a teaser is being upgraded: says what's
    /// on screen and what's coming, where the reader is already looking.
    /// It used to sit under the body, off screen once a teaser ran past one
    /// screen.
    static func topStatusHTML(_ status: ReaderDocumentStatus) -> String {
        guard status == .upgrading else { return "" }
        return "<div class=\"status upgrading\"><span class=\"label\">Excerpt · Loading full story</span></div>"
    }

    static func statusHTML(_ status: ReaderDocumentStatus) -> String {
        let retry = "<a class=\"status-action\" href=\"\(retryURL)\">Try Again</a>"
        let original = "<a class=\"status-action\" href=\"\(openOriginalURL)\">Open Original</a>"
        switch status {
        case .none, .upgrading:
            return ""
        case .fetching:
            return "<div class=\"status fetching\" aria-label=\"Loading story\"><span class=\"skeleton\"></span><span class=\"skeleton\"></span><span class=\"skeleton\"></span><span class=\"skeleton short\"></span></div>"
        case .unavailable:
            return "<div class=\"status terminal\"><span class=\"label\">Reader view isn’t available for this story</span><span class=\"actions\">\(retry)\(original)</span></div>"
        case .excerpt:
            return "<div class=\"status terminal\"><span class=\"label\">Excerpt only · The site didn’t share the full story</span><span class=\"actions\">\(original)\(retry)</span></div>"
        case .offline:
            return "<div class=\"status terminal\"><span class=\"label\">Offline · Showing the excerpt</span><span class=\"actions\">\(retry)</span></div>"
        case .unreachable:
            return "<div class=\"status terminal\"><span class=\"label\">Couldn’t reach the site · Showing the excerpt</span><span class=\"actions\">\(retry)\(original)</span></div>"
        }
    }

    /// JavaScript that swaps the body and status in place (no reload) when
    /// the pipeline upgrades a teaser while the reader is open. The first
    /// block on screen is found again in the new body and held at the same
    /// offset, so a reader mid-teaser keeps their place, and the body fades
    /// in rather than snapping.
    static func updateScript(body: ReaderDocumentBody) -> String {
        let bodyJSON = jsonString(body.html)
        let statusJSON = jsonString(statusHTML(body.status))
        let topJSON = jsonString(topStatusHTML(body.status))
        let loading = body.status.isLoading ? "true" : "false"
        return """
        (function(){
          var root = document.documentElement;
          if (\(loading)) { root.setAttribute('data-loading', '1'); } else { root.removeAttribute('data-loading'); }
          var b = document.getElementById('body');
          var html = \(bodyJSON);
          if (b && b.innerHTML !== html) {
            var key = null, offset = 0;
            var norm = function(t){ return (t || '').replace(/\\s+/g, ' ').trim().slice(0, 60); };
            if (b.getBoundingClientRect().top < 0) {
              for (var i = 0; i < b.children.length; i++) {
                var r = b.children[i].getBoundingClientRect();
                if (r.bottom > 0) { key = norm(b.children[i].textContent); offset = r.top; break; }
              }
            }
            var hadText = b.textContent.trim().length > 0;
            b.innerHTML = html;
            if (key && key.length >= 12) {
              for (var j = 0; j < b.children.length; j++) {
                if (norm(b.children[j].textContent) === key) {
                  window.scrollBy(0, b.children[j].getBoundingClientRect().top - offset);
                  break;
                }
              }
            }
            var still = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
            if (hadText && !still && b.animate) {
              b.animate([{ opacity: 0.25 }, { opacity: 1 }], { duration: 260, easing: 'ease-out' });
            }
          }
          var t = document.getElementById('status-top'); if (t) { t.innerHTML = \(topJSON); }
          var s = document.getElementById('status'); if (s) { s.innerHTML = \(statusJSON); }
        })();
        """
    }

    /// JavaScript that replaces the header in place (title repair, a hero
    /// that arrived with extraction) without reloading the page.
    static func updateHeaderScript(header: ReaderDocumentHeader) -> String {
        let html = jsonString(headerHTML(header))
        return """
        (function(){
          var h = document.querySelector('article.reader > header');
          if (h) { h.outerHTML = \(html); }
        })();
        """
    }

    /// JavaScript that restyles a loaded page for a theme change without a
    /// reload (keeps the scroll position).
    static func restyleScript(theme: ReaderDocumentTheme) -> String {
        let css = jsonString(stylesheet(theme))
        return """
        (function(){
          var el = document.querySelector('style'); if (el) { el.textContent = \(css); }
        })();
        """
    }

    // MARK: Body construction

    /// Paragraph markup from plain text (feed summaries, legacy extracted
    /// text), for stories with no HTML payload at all.
    static func body(fromPlainText text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let paragraphs = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let blocks = paragraphs.isEmpty
            ? normalized.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            : paragraphs
        return blocks.map { paragraph in
            // Single newlines inside a paragraph are line breaks.
            let lines = paragraph.components(separatedBy: "\n").map { escape($0) }
            return "<p>\(lines.joined(separator: "<br>"))</p>"
        }.joined(separator: "\n")
    }

    /// Reduces story markup to the reader's whitelist, resolves URLs against
    /// the article link, repairs lazy-loaded images, drops the header's
    /// hero when the body repeats it, wraps tables for horizontal
    /// scrolling, and removes the empty blocks extraction leaves behind.
    ///
    /// Runs SwiftSoup, so callers should stay off the main thread for long
    /// stories; the parse happens on the large-stack worker either way.
    static func sanitizedBody(from html: String, baseURL: URL?, heroURL: URL?, title: String? = nil, byline: String? = nil) -> String {
        let prepared = html
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .replacingOccurrences(of: "&#65532;", with: "", options: .caseInsensitive)
        let result = SwiftSoupSafety.withParsedBodyFragment(prepared) { document -> String in
            try clean(document, baseURL: baseURL, heroURL: heroURL, title: title, byline: byline)
        }
        return (result ?? nil) ?? ""
    }

    private static let removeSelector = """
    script, style, noscript, template, iframe, frame, object, embed, applet, form, input, button, dialog, \
    select, textarea, label, svg, canvas, video, audio, source, track, link, meta, base, nav, footer, \
    [hidden], [aria-hidden=true], [role=navigation], [role=banner], [role=contentinfo], \
    [role=complementary], [role=dialog]
    """

    private static let blockTags: Set<String> = [
        "p", "div", "section", "article", "blockquote", "li", "figure", "figcaption", "h1", "h2", "h3",
        "h4", "h5", "h6", "pre", "td", "th", "dd", "dt", "aside", "header"
    ]

    private static func clean(_ document: Document, baseURL: URL?, heroURL: URL?, title: String?, byline: String?) throws -> String {
        guard let body = document.body() else { return "" }

        // The header draws the headline; an in-body repeat near the top
        // (feeds and Readability both tend to keep the h1) goes.
        if let title {
            let titleKey = normalizedKey(title)
            if titleKey.count > 12 {
                var checked = 0
                for element in try body.select("h1, h2, h3, h4").array() {
                    guard element.parent() != nil else { continue }
                    let key = normalizedKey(try element.text())
                    guard !key.isEmpty, key.count <= titleKey.count + 60 else { continue }
                    checked += 1
                    if checked > 10 { break }
                    if key == titleKey {
                        try element.remove()
                        break
                    }
                }
            }
        }
        if let baseURL {
            try document.setBaseUri(baseURL.absoluteString)
            for node in try body.select("*").array() {
                try node.setBaseUri(baseURL.absoluteString)
            }
        }
        try ReaderMediaRepair.repair(in: body)
        try body.select(removeSelector).remove()
        // Page furniture named by its markup (bylines, share rails, promo
        // units, players, screen-reader labels), then the leading heading
        // when it is a variant of the headline the header already draws.
        try ReaderJunkFilter.removeHintedChrome(in: body)
        if let title { try removeLeadingHeadlineVariant(in: body, title: title) }

        // Cached and Readability HTML needs the same pre-date structural
        // cleanup as static extraction.
        try ReaderMetadataCleanup.removeLeadingMetadata(in: body, byline: byline)
        try ReaderMetadataCleanup.removeEarlyAuthorCards(in: body, byline: byline)

        // <picture>: keep the <img>, drop the <source> candidates.
        for picture in try body.select("picture").array() {
            if let img = try picture.select("img").first() {
                try picture.replaceWith(img)
            } else {
                try picture.remove()
            }
        }

        // Lazy-loading repair and URL resolution for images.
        let heroKey = heroURL.map(ReaderMediaRepair.identityKey)
        let heroFileKey = heroURL.flatMap(ReaderJunkFilter.imageFileKey(for:))
        var bodyImageKeys: Set<String> = []
        var heroDuplicates: [Element] = []
        for img in try body.select("img").array() {
            var src = img.hasAttr("src") ? (try img.attr("src")) : ""
            if src.isEmpty || src.hasPrefix("data:") || src.contains("blank.gif") || src.contains("placeholder") {
                for candidate in ["data-src", "data-lazy-src", "data-original", "data-url", "data-hi-res-src", "data-native-src"] {
                    let value = try img.attr(candidate)
                    if !value.isEmpty, !value.hasPrefix("data:") { src = value; break }
                }
                if src.isEmpty || src.hasPrefix("data:") {
                    let srcset = try img.attr("srcset").isEmpty ? (try img.attr("data-srcset")) : (try img.attr("srcset"))
                    if let first = largestSrcsetCandidate(srcset) { src = first }
                }
            }
            let resolved = resolve(src, against: baseURL)
            guard let resolved, isHTTPURL(resolved), !isTrackingImage(resolved, element: img) else {
                try img.remove()
                continue
            }
            let identityKey = ReaderMediaRepair.identityKey(for: resolved)
            if identityKey == heroKey || (heroFileKey != nil && ReaderJunkFilter.imageFileKey(for: resolved) == heroFileKey) {
                // The header already shows the hero: drop the duplicate with
                // its caption and credit wrapper.
                heroDuplicates.append(img)
                continue
            }
            if bodyImageKeys.contains(identityKey) {
                // Repeated responsive copies within the body.
                try img.remove()
                continue
            }
            bodyImageKeys.insert(identityKey)
            try img.attr("src", resolved.absoluteString)
            try img.attr("loading", "lazy")
            try img.attr("decoding", "async")
            // Keep real pixel dimensions so WebKit reserves the aspect ratio
            // before the image arrives; percentages and junk are dropped.
            for dimension in ["width", "height"] {
                let value = try img.attr(dimension)
                if Int(value) == nil { try img.removeAttr(dimension) }
            }
        }

        for img in heroDuplicates where img.parent() != nil {
            try ReaderJunkFilter.heroBlock(containing: img, root: body).remove()
        }

        // Prefix publisher IDs so footnotes cannot collide with reader chrome.
        var anchorsByID: [String: String] = [:]
        for element in try body.select("[id], a[name]").array() {
            let original = try element.hasAttr("id") ? element.attr("id") : element.attr("name")
            guard !original.isEmpty else { continue }
            if anchorsByID[original] == nil {
                let safeID = "reader-anchor-\(anchorsByID.count)"
                anchorsByID[original] = safeID
                try element.attr("id", safeID)
            } else {
                try element.removeAttr("id")
            }
        }

        // Links: absolute http(s) only; anything else is unwrapped. CTA
        // anchors ("Continue reading…", "Read more") go entirely.
        for anchor in try body.select("a").array() {
            let href = try anchor.attr("href")
            if FeedBoilerplate.isCTALinkText(try anchor.text().trimmingCharacters(in: .whitespacesAndNewlines)) {
                try anchor.remove()
                continue
            }
            if href.hasPrefix("#"), let safeID = anchorsByID[String(href.dropFirst()).removingPercentEncoding ?? String(href.dropFirst())] {
                try anchor.attr("href", "#" + safeID)
            } else if let resolved = resolve(href, against: baseURL), isHTTPURL(resolved) {
                try anchor.attr("href", resolved.absoluteString)
            } else {
                try anchor.unwrap()
            }
        }

        // Figures that lost their media, credits inside captions, fully
        // linked same-site rails, and site footers.
        try ReaderJunkFilter.repairFigures(in: body)
        try ReaderJunkFilter.removeRecirculation(in: body, baseURL: baseURL)
        try ReaderJunkFilter.removeLegalFooters(in: body)
        try removeInlineLabels(in: body)

        // Publisher boilerplate at the block level — "The post … appeared
        // first on …" footers, newsletter plugs, reading-time chrome,
        // timestamps, byline rows, promo sentences, rail labels, and staff
        // bios at the story's edges. Judged on leaf blocks only, never on a
        // wrapper's combined text.
        try removeJunkLeaves(in: body, title: title)
        try chopTrailingRail(in: body, baseURL: baseURL)

        try ReaderJunkFilter.cleanStrayCharacters(in: body)

        // The reader draws its own headline; in-body h1s become h2s.
        for h1 in try body.select("h1").array() {
            try h1.tagName("h2")
        }

        // Reduce to the whitelist. Unlisted elements are unwrapped (their
        // text survives); unlisted attributes — style, class, id, on* —
        // are dropped.
        let whitelist = try readerWhitelist()
        let cleaned = try Cleaner(headWhitelist: nil, bodyWhitelist: whitelist).clean(document)
        guard let cleanBody = cleaned.body() else { return "" }

        // Empty blocks left by removed media, three passes so parents that
        // empty out get swept too.
        for _ in 0..<3 {
            var removed = false
            for element in try cleanBody.select("p, div, section, article, blockquote, li, figure, figcaption, h2, h3, h4, h5, h6, ul, ol, table, span, em, strong, b, i, a").array() {
                guard element.parent() != nil else { continue }
                let hasMedia = try !element.select("img").isEmpty()
                if hasMedia || element.hasAttr("id") { continue }
                let text = try element.text().trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty && element.tagName() != "br" {
                    if inlineTags.contains(element.tagName()) {
                        // `Liverpool<b> </b>and`: keep the space it carried.
                        try ReaderJunkFilter.removePreservingSpace(element)
                    } else {
                        try element.remove()
                    }
                    removed = true
                }
            }
            if !removed { break }
        }

        // An aside left holding only its heading ("Further Reading" whose
        // links were rails) says nothing.
        for aside in try cleanBody.select("aside").array() where aside.parent() != nil {
            let headings = try aside.select("h1, h2, h3, h4, h5, h6").array()
            guard headings.count == 1, try aside.select("img").isEmpty() else { continue }
            if ReaderJunkFilter.squish(try aside.text()) == ReaderJunkFilter.squish(try headings[0].text()) {
                try aside.remove()
            }
        }

        // Wrap tables so a wide one scrolls sideways inside the column
        // instead of widening the page.
        for table in try cleanBody.select("table").array() {
            let wrapper = try Element(Tag.valueOf("div"), "")
            try wrapper.addClass("table-wrap")
            try table.replaceWith(wrapper)
            try wrapper.appendChild(table)
        }

        // A lone image wrapped in <p> renders better as a figure.
        for paragraph in try cleanBody.select("p").array() {
            let children = paragraph.children()
            guard children.count == 1, children[0].tagName() == "img",
                  try paragraph.text().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            try paragraph.tagName("figure")
        }

        _ = cleaned.outputSettings().prettyPrint(pretty: false)
        return try cleanBody.html()
    }

    private static let inlineTags: Set<String> = [
        "span", "em", "strong", "b", "i", "a", "small", "u", "font", "time", "mark", "sup", "sub", "abbr",
        "cite", "q", "s", "del", "ins", "label"
    ]

    /// Inline labels only screen readers or widgets needed: caption toggles,
    /// "Image caption," prefixes, "(opens in new tab)".
    private static let inlineJunkLabels: Set<String> = [
        "hide caption", "toggle caption", "show caption", "enlarge this image", "enlarge image",
        "image caption,", "figure caption,", "media caption,", "video caption,", "image source,", "caption,",
        ", external", "(opens in new tab)", "opens in new tab", "(opens in a new tab)", "opens in a new window",
        "(opens in a new window)", "(external link)", "advertisement"
    ]

    private static func removeInlineLabels(in body: Element) throws {
        for element in try body.select("span, b, strong, em, i, small, a, label, font, u").array() {
            guard element.parent() != nil else { continue }
            let text = ReaderJunkFilter.squish(try element.text()).lowercased()
            guard !text.isEmpty, text.count <= 40, inlineJunkLabels.contains(text) else { continue }
            try ReaderJunkFilter.removePreservingSpace(element)
        }
    }

    /// The first block of the body, when it is a heading that restates the
    /// headline with small edits ("O'Neill left 'baffled' by refereeing in
    /// late win" under "... in late NI win in Georgia").
    private static func removeLeadingHeadlineVariant(in body: Element, title: String) throws {
        let titleWords = headlineWords(title)
        guard titleWords.count >= 3 else { return }
        var checked = 0
        for element in try body.select("h1, h2, h3, p, figure, img, li, blockquote, table, pre").array() {
            guard element.parent() != nil else { continue }
            let text = ReaderJunkFilter.squish(try element.text())
            if ["figure", "img"].contains(element.tagName()) { continue }
            if text.isEmpty { continue }
            checked += 1
            guard checked <= 2, element.tagName().hasPrefix("h") else { return }
            let words = headlineWords(text)
            guard words.count >= 3 else { continue }
            let shared = words.intersection(titleWords).count
            if Double(shared) >= Double(words.count) * 0.8 || Double(shared) >= Double(titleWords.count) * 0.8 {
                try element.remove()
                return
            }
        }
    }

    private static func headlineWords(_ text: String) -> Set<String> {
        Set(normalizedKey(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 1 })
    }

    /// The leaf sweep: every childless block judged on its own text.
    private static func removeJunkLeaves(in body: Element, title: String?) throws {
        let candidates = [body] + (try body.select("article, main, p, div, section, aside, blockquote, li, h2, h3, h4, h5, h6, address, dd, dt, details, summary").array())
        // Promo links wherever they sit ("Prefer the Guardian on Google"
        // beside a dateline, "skip past newsletter promotion").
        for anchor in try body.select("a").array() where anchor.parent() != nil {
            let anchorText = ReaderJunkFilter.squish(try anchor.text())
            guard ReaderJunkFilter.isPromoLine(anchorText) || ReaderJunkFilter.isRailLabel(anchorText)
                    || (anchorText.count < 40 && anchorText.lowercased().hasPrefix("skip to")),
                  let parent = anchor.parent() else { continue }
            // Only where the link stands alone; inside a sentence the whole
            // block is judged instead, so no fragment is left dangling.
            let parentText = ReaderJunkFilter.squish(try parent.text())
            if parent.children().contains(where: { blockTags.contains($0.tagName()) }) || parentText == anchorText {
                try anchor.remove()
            }
        }
        var leaves: [(Element, String)] = []
        for element in candidates {
            guard element.parent() != nil else { continue }
            if element.children().contains(where: { blockTags.contains($0.tagName()) }) {
                // Mixed containers: inline runs sitting between block
                // children ("<b>By</b> Zed A. Shaw<p>…") are judged as lines.
                try removeJunkInlineRuns(in: element)
                continue
            }
            if element.tagName() == "figcaption" || isInsideCaption(element) { continue }
            if ["body", "article", "main"].contains(element.tagName()) { continue }
            // Captions set as paragraphs keep their words but lose the
            // trailing credit ("… (Photo by Dan Kitwood/Getty Images)").
            var raw = try element.text()
            if ReaderJunkFilter.mayEndWithCredit(raw), try ReaderJunkFilter.stripTrailingCredit(in: element) {
                raw = try element.text()
            }
            let text = ReaderJunkFilter.squish(raw)
            guard !text.isEmpty else { continue }
            leaves.append((element, text))
        }
        // The opening block: a kicker label, or the headline set as a plain
        // paragraph (the reader draws its own).
        if let (first, firstText) = leaves.first, !first.tagName().hasPrefix("h") || first.tagName() == "h6", first.tagName() != "li",
           try !isInDocumentAnchor(first) {
            let nextText = leaves.count > 1 ? leaves[1].1 : nil
            if ReaderJunkFilter.isLeadingKicker(firstText, nextText: nextText) {
                try first.remove()
                leaves.removeFirst()
            }
        }
        if let title, let (first, firstText) = leaves.first, normalizedKey(firstText) == normalizedKey(title) {
            try first.remove()
            leaves.removeFirst()
        }
        // A closing label whose link or list is gone ("Learn more about the
        // Artemis Accords at:"), or a lone section label left at the very end
        // ("Podcasts", "Most Read").
        if let (last, lastText) = leaves.last, leaves.count > 3, try last.select("img").isEmpty(),
           try !isInDocumentAnchor(last) {
            let words = lastText.split(separator: " ")
            let hasLink = try !last.select("a").isEmpty()
            let danglingColon = lastText.hasSuffix(":") && lastText.count <= 90 && !hasLink
            let bareLabel = last.tagName() != "li" && lastText.count <= 25 && words.count <= 3
                && !lastText.contains(where: { ".!?,;:\"“”)".contains($0) }) && words.first?.first?.isUppercase == true
            if danglingColon || bareLabel {
                try last.remove()
                leaves.removeLast()
            }
        }
        let totalLength = max(1, leaves.reduce(0) { $0 + $1.1.count })
        // A dated timeline ("March 3, 2026" / event / "April 9, 2026" /
        // event …) keeps its bare dates; timestamps with clock times or
        // publish labels are chrome wherever they sit.
        var timelineDates: Set<ObjectIdentifier> = []
        let bareDates = leaves.indices.filter {
            FeedBoilerplate.isBareDateLine(leaves[$0].1) && !ReaderJunkFilter.isClockOrLabeledTimestamp(leaves[$0].1)
        }
        let interleaved = bareDates.filter { $0 + 1 < leaves.count && !ReaderJunkFilter.isTimestampLine(leaves[$0 + 1].1) }
        if bareDates.count >= 3, interleaved.count >= 2 {
            for index in bareDates { timelineDates.insert(ObjectIdentifier(leaves[index].0)) }
        }
        var offset = 0
        var dropNextName = false
        var previousLeaf: Element?
        for (element, text) in leaves {
            let position = Double(offset) / Double(totalLength)
            offset += text.count
            guard element.parent() != nil else { continue }
            // "By" in one block, the names in the next.
            if dropNextName {
                dropNextName = false
                if ReaderJunkFilter.looksLikeNameList(text) { try element.remove(); continue }
            }
            if ReaderJunkFilter.isBylineLabel(text) {
                try element.remove()
                dropNextName = true
                continue
            }
            let isHeading = element.tagName().hasPrefix("h")
            if timelineDates.contains(ObjectIdentifier(element)) { previousLeaf = element; continue }
            var junk = FeedBoilerplate.isJunkBlock(text) || FeedBoilerplate.isBoilerplateBlock(text)
                || ReaderExtractor.isLabelChrome(text) || ReaderExtractor.isCredit(text)
                || ReaderJunkFilter.isJunkLine(text)
                || (text.count <= 140 && ReaderJunkFilter.isCreditLine(text))
            // Timestamps: chrome, except in a dated timeline or as headings.
            if !junk, !isHeading, ReaderJunkFilter.isTimestampLine(text) { junk = true }
            // Staff bios live at the story's edges.
            var isBio = false
            if !junk, position <= 0.15 || position >= 0.5, text.count >= 30, text.count <= 900,
               text.count < totalLength / 2,
               ReaderExtractor.isStaffBioText(text, strict: position < 0.5 || (position < 0.7 && text.count > 160)) {
                junk = true
                isBio = true
            }
            if junk {
                try element.remove()
                // A bio's name line sits just above it ("Virginia Glaze").
                if isBio, let previous = previousLeaf, previous.parent() != nil,
                   ReaderJunkFilter.looksLikeNameList(try previous.text()) {
                    try previous.remove()
                }
            }
            previousLeaf = element
        }
    }

    /// Footnote machinery: a block that is a link target (it carries an id
    /// after anchor rewriting) or holds an in-page `#` link is document
    /// structure, never a kicker or a dangling label.
    private static func isInDocumentAnchor(_ element: Element) throws -> Bool {
        if element.hasAttr("id") { return true }
        if try !element.select("[id]").isEmpty() { return true }
        return try !element.select("a[href^=#]").isEmpty()
    }

    private static func removeJunkInlineRuns(in element: Element) throws {
        var run: [Node] = []
        func flush() throws {
            defer { run.removeAll() }
            guard !run.isEmpty else { return }
            var text = ""
            for node in run {
                if let textNode = node as? TextNode { text += textNode.getWholeText() }
                else if let inline = node as? Element { text += " " + (try inline.text()) + " " }
            }
            let squished = ReaderJunkFilter.squish(text)
            guard !squished.isEmpty, squished.count <= 300 else { return }
            if ReaderJunkFilter.isJunkLine(squished) || ReaderJunkFilter.isTimestampLine(squished)
                || FeedBoilerplate.isBoilerplateBlock(squished) {
                for node in run { try node.remove() }
            }
        }
        for node in element.getChildNodes() {
            if let child = node as? Element, blockTags.contains(child.tagName()) || child.tagName() == "br" {
                try flush()
            } else {
                run.append(node)
            }
        }
        try flush()
    }

    private static func isInsideCaption(_ element: Element) -> Bool {
        var node = element.parent()
        var hops = 0
        while let current = node, hops < 8 {
            if current.tagName() == "figcaption" { return true }
            node = current.parent()
            hops += 1
        }
        return false
    }

    /// A recirculation label in the story's back half ("More to Read",
    /// "Most Read in California") and everything after it, when what
    /// follows is link-heavy or short: the page's rails, not the story.
    private static func chopTrailingRail(in body: Element, baseURL: URL?) throws {
        let fullText = ReaderJunkFilter.squish(try body.text())
        guard fullText.count > 400 else { return }
        for element in try body.select("h2, h3, h4, h5, h6, p, div, span, strong, b").array() {
            guard element.parent() != nil, !element.children().contains(where: { blockTags.contains($0.tagName()) }) else { continue }
            let text = ReaderJunkFilter.squish(try element.text())
            guard !text.isEmpty, text.count <= 50 else { continue }
            // Generic reading-list labels only count when what follows links
            // back into the same site (a rail, not the author's sources).
            let softLabel = ["further reading", "see also", "read more", "more reading", "related reading"]
                .contains(text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ": ")))
            guard ReaderJunkFilter.isRailLabel(text) || softLabel else { continue }
            guard let range = fullText.range(of: text, options: .backwards) else { continue }
            let at = fullText.distance(from: fullText.startIndex, to: range.lowerBound)
            guard Double(at) / Double(fullText.count) >= 0.5 else { continue }
            // Collect what follows, up the ancestor chain.
            var following: [Element] = []
            var node: Element? = element
            while let current = node, current !== body {
                var next = try current.nextElementSibling()
                while let sibling = next {
                    following.append(sibling)
                    next = try sibling.nextElementSibling()
                }
                node = current.parent()
            }
            var tailLength = 0
            var linked = 0
            var anchorCount = 0
            var sameSite = 0
            for sibling in following {
                tailLength += try sibling.text().count
                for anchor in try sibling.select("a").array() {
                    linked += try anchor.text().count
                    anchorCount += 1
                    if ReaderJunkFilter.isSameSite(URL(string: try anchor.attr("href"), relativeTo: baseURL)?.absoluteURL, as: baseURL) { sameSite += 1 }
                }
            }
            guard tailLength < 300 || Double(linked) >= Double(tailLength) * 0.35 else { continue }
            if softLabel, !ReaderJunkFilter.isRailLabel(text), anchorCount == 0 || sameSite * 5 < anchorCount * 3 { continue }
            for sibling in following { try sibling.remove() }
            try element.remove()
            return
        }
    }

    private static func readerWhitelist() throws -> Whitelist {
        let whitelist = try Whitelist.relaxed().preserveRelativeLinks(true)
        try whitelist.addTags(
            "figure", "figcaption", "hr", "mark", "s", "del", "ins", "kbd", "samp", "var", "abbr",
            "time", "dfn", "address", "aside", "section", "article", "wbr", "bdi", "bdo", "ruby",
            "rt", "rp", "details", "summary"
        )
        try whitelist.addAttributes("img", "loading", "decoding")
        try whitelist.addAttributes("td", "colspan", "rowspan", "align")
        try whitelist.addAttributes("th", "colspan", "rowspan", "scope", "align")
        try whitelist.addAttributes("ol", "start", "reversed")
        try whitelist.addAttributes(":all", "dir", "lang", "id")
        try whitelist.addAttributes("li", "value")
        try whitelist.addAttributes("details", "open")
        try whitelist.addProtocols("a", "href", "#")
        try whitelist.addAttributes("abbr", "title")
        try whitelist.addAttributes("time", "datetime")
        try whitelist.addAttributes("bdo", "dir")
        try whitelist.addAttributes("a", "title")
        return whitelist
    }

    // MARK: Helpers

    private static func normalizedKey(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
            .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
    }

    private static func resolve(_ raw: String, against baseURL: URL?) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("//") {
            return URL(string: (baseURL?.scheme ?? "https") + ":" + trimmed)
        }
        if let baseURL, let url = URL(string: trimmed, relativeTo: baseURL) {
            return url.absoluteURL
        }
        return URL(string: trimmed)
    }

    private static func isHTTPURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    private static func isTrackingImage(_ url: URL, element: Element) -> Bool {
        if let width = Int((try? element.attr("width")) ?? ""), width <= 2 { return true }
        if let height = Int((try? element.attr("height")) ?? ""), height <= 2 { return true }
        let lower = url.absoluteString.lowercased()
        let markers = [
            "feeds.feedburner.com/~r/", "feedburner.com/~ff/", "doubleclick.net", "pixel.", "/pixel",
            "tracking", "/track/", "stat?", "stats.wordpress.com", "/beacon", "1x1.", "spacer.gif",
            "google-analytics.com", "scorecardresearch", "quantserve", "adsystem", "/impression",
            "wp.com/wp-content/plugins/jetpack", "pixel.wp.com", "emoji"
        ]
        return markers.contains { lower.contains($0) }
    }

    private static func largestSrcsetCandidate(_ srcset: String) -> String? {
        ReaderMediaRepair.largestCandidate(srcset)
    }

    static func escape(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": output.append("&amp;")
            case "<": output.append("&lt;")
            case ">": output.append("&gt;")
            case "\"": output.append("&quot;")
            default: output.append(character)
            }
        }
        return output
    }

    static func escapeAttribute(_ text: String) -> String {
        escape(text).replacingOccurrences(of: "'", with: "&#39;")
    }

    static func jsonString(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let array = String(data: data, encoding: .utf8) else { return "\"\"" }
        // Strip the array brackets; `[ "..." ]` → `"..."`.
        return String(array.dropFirst().dropLast())
    }

    // MARK: Stylesheet

    /// The reader stylesheet. Metrics follow Safari Reader's column: a
    /// capped measure, generous line height, paragraph spacing of one line,
    /// headings on a modest scale, hairline table rules with a striped
    /// body, and figures that bleed to the column edges.
    static func stylesheet(_ t: ReaderDocumentTheme) -> String {
        let mono = "ui-monospace, \"SF Mono\", Menlo, monospace"
        let size = String(format: "%.2f", t.bodyFontSize)
        let lineHeight = String(format: "%.3f", t.lineHeight)
        let pad = String(format: "%.0f", t.horizontalPadding)
        let maxWidth = String(format: "%.0f", t.maxWidth)
        let topPadding = String(format: "%.0f", t.topPadding)
        let sourceTopMargin = String(format: "%.0f", t.sourceTopMargin)
        let letterSpacing = t.letterSpacing == 0 ? "normal" : String(format: "%.3fem", t.letterSpacing)
        return """
        \(t.fontFaces)
        :root { color-scheme: \(t.isDark ? "dark" : "light"); }
        html { -webkit-text-size-adjust: 100%; background: \(t.paper); }
        body {
          margin: 0; padding: \(topPadding)px \(pad)px 40px;
          background: \(t.paper); color: \(t.ink);
          font-family: \(t.fontFamily); font-size: \(size)px; line-height: \(lineHeight);
          letter-spacing: \(letterSpacing);
          -webkit-font-smoothing: antialiased; text-rendering: optimizeLegibility;
          overflow-wrap: break-word; word-wrap: break-word;
          -webkit-hyphens: manual; hyphens: manual;
          -webkit-tap-highlight-color: transparent;
        }
        .reader { max-width: \(maxWidth)px; margin: 0 auto; }
        header { margin: 0; }
        header .kicker, header .byline, .mono-caps, .status .label, .status-action {
          font-family: \(mono); font-size: max(11px, 0.64em); font-weight: 500; letter-spacing: 0.08em;
          text-transform: uppercase; line-height: 1.5; -webkit-hyphens: none; hyphens: none;
        }
        header .source { display: flex; align-items: center; gap: 7px; margin: \(sourceTopMargin)px 0 0; min-height: 18px; }
        header .source img { width: 18px; height: 18px; object-fit: contain; border-radius: 4px; flex: 0 0 auto; }
        header .kicker { color: \(t.accent); margin: 0; }
        header .byline { color: \(t.secondary); margin: 8px 0 0; }
        header .byline-row, header .title-row { display: flex; align-items: center; gap: 4px; }
        header .byline-row .byline { min-width: 0; }
        header .title-row h1 { min-width: 0; }
        header .offline-status {
          display: inline-flex; align-items: center; justify-content: center; position: relative; flex: 0 0 24px;
          width: 24px; height: 24px; margin: -3px -4px; color: \(t.secondary);
          text-decoration: none; border-radius: 50%;
        }
        header .offline-status::before { content: ""; position: absolute; inset: -6px; }
        header .byline-row .offline-status { margin-top: 8px; }
        header .offline-status svg { width: 14px; height: 14px; }
        header .offline-status .badge { fill: currentColor; }
        header .offline-status .arrow { fill: none; stroke: \(t.paper); stroke-width: 1.45; stroke-linecap: round; stroke-linejoin: round; }
        header .offline-status:active { background: color-mix(in srgb, \(t.secondary) 12%, transparent); opacity: 0.7; }
        header h1 {
          font-family: \(t.fontFamily); font-weight: 700; font-size: 1.5em; line-height: 1.22;
          letter-spacing: -0.005em; color: \(t.headline); margin: 8px 0 0; -webkit-hyphens: none; hyphens: none;
        }
        header hr.rule { border: 0; border-top: 0.5px solid \(t.hairline); margin: 14px 0; width: 100%; height: 0; }
        /* While the story loads, the header rule becomes an indeterminate
           accent sweep: always on screen at open, gone the moment text lands. */
        html[data-loading] header hr.rule {
          border-top: 0; height: 2px; border-radius: 1px;
          background: linear-gradient(90deg, transparent 0%, \(t.accent) 50%, transparent 100%) no-repeat,
                      color-mix(in srgb, \(t.hairline) 70%, transparent);
          background-size: 40% 100%, 100% 100%;
          animation: rule-sweep 1.15s ease-in-out infinite;
          margin: 13px 0 13.5px;
        }
        @keyframes rule-sweep { from { background-position: -60% 0, 0 0; } to { background-position: 160% 0, 0 0; } }
        figure.hero { margin: 0 0 1.1em; }
        figure.hero a { display: block; }
        figure.hero img { width: 100%; height: auto; display: block; border-radius: 3px; }
        header .standfirst { color: \(t.secondary); font-size: 0.94em; font-weight: 500; margin: 0 0 1.2em; }
        #body > :first-child { margin-top: 0; }
        p { margin: 0 0 1em; }
        h2, h3, h4, h5, h6 {
          font-family: \(t.fontFamily); color: \(t.headline); line-height: 1.25; margin: 1.5em 0 0.55em;
          -webkit-hyphens: none; hyphens: none;
        }
        h2 { font-size: 1.3em; font-weight: 700; }
        h3 { font-size: 1.15em; font-weight: 700; }
        h4 { font-size: 1.05em; font-weight: 600; }
        h5, h6 { font-size: 1em; font-weight: 600; }
        h2 + p, h3 + p, h4 + p { margin-top: 0; }
        a { color: \(t.link); text-decoration: underline; text-decoration-thickness: 1px;
            text-underline-offset: 0.14em; text-decoration-color: color-mix(in srgb, \(t.link) 45%, transparent); }
        a:active { opacity: 0.6; }
        strong, b { font-weight: 700; }
        em, i, cite, dfn { font-style: italic; }
        mark { background: color-mix(in srgb, \(t.accent) 22%, transparent); color: inherit; padding: 0 0.15em; border-radius: 2px; }
        small { font-size: 0.85em; }
        sup, sub { font-size: 0.72em; line-height: 0; position: relative; vertical-align: baseline; }
        sup { top: -0.5em; } sub { bottom: -0.25em; }
        abbr[title] { text-decoration: underline dotted; }
        s, del { text-decoration: line-through; color: \(t.secondary); }
        ins { text-decoration: none; background: color-mix(in srgb, \(t.accent) 12%, transparent); }
        blockquote {
          margin: 1.2em 0; padding: 0.15em 0 0.15em 1em; border-left: 3px solid \(t.accent);
          color: \(t.ink);
        }
        blockquote p:last-child { margin-bottom: 0; }
        ul, ol { margin: 0 0 1em; padding-left: 1.5em; }
        li { margin: 0 0 0.4em; }
        li > p { margin-bottom: 0.4em; }
        li > ul, li > ol { margin-top: 0.4em; }
        ul ul { list-style-type: circle; }
        dl { margin: 0 0 1em; } dt { font-weight: 600; } dd { margin: 0 0 0.6em 1.2em; }
        hr { border: 0; border-top: 0.5px solid \(t.hairline); margin: 2em auto; width: 38%; }
        img { max-width: 100%; height: auto; border-radius: 3px; }
        figure { margin: 1.5em 0; }
        figure img { display: block; margin: 0 auto; }
        figure > a { display: block; }
        figcaption { color: \(t.secondary); margin-top: 0.6em; font-size: 0.8em; line-height: 1.45; }
        .table-wrap { overflow-x: auto; -webkit-overflow-scrolling: touch; margin: 1.4em -\(pad)px; padding: 0 \(pad)px; }
        table { border-collapse: collapse; border-spacing: 0; min-width: 100%; font-size: 0.86em; line-height: 1.45;
                -webkit-hyphens: none; hyphens: none; }
        caption { caption-side: bottom; color: \(t.secondary); text-align: left; padding: 0.6em 0 0; font-size: 0.8em; }
        th, td { padding: 0.55em 0.8em; border-bottom: 0.5px solid \(t.hairline); text-align: left; vertical-align: top; }
        th:first-child, td:first-child { padding-left: 0.2em; }
        th { font-weight: 600; color: \(t.headline); border-bottom: 1.5px solid color-mix(in srgb, \(t.ink) 55%, transparent); }
        thead th { background: \(t.stripe); }
        tbody tr:nth-child(even) td { background: \(t.stripe); }
        td[align=right], th[align=right] { text-align: right; font-variant-numeric: tabular-nums; }
        td[align=center], th[align=center] { text-align: center; }
        pre {
          background: \(t.codeBackground); padding: 0.9em 1em; border-radius: 8px; overflow-x: auto;
          font-family: \(mono); font-size: 0.82em; line-height: 1.55; margin: 1.3em 0;
          -webkit-hyphens: none; hyphens: none; white-space: pre; -webkit-overflow-scrolling: touch;
        }
        code, kbd, samp { font-family: \(mono); font-size: 0.88em; background: \(t.codeBackground); padding: 0.12em 0.35em; border-radius: 4px; -webkit-hyphens: none; hyphens: none; }
        pre code { background: none; padding: 0; font-size: inherit; }
        kbd { border: 0.5px solid \(t.hairline); }
        aside { margin: 1.2em 0; padding: 0.8em 1em; border-radius: 8px; background: \(t.stripe); font-size: 0.92em; }
        details { margin: 1em 0; } summary { font-weight: 600; cursor: pointer; }
        br + br { display: block; content: ""; margin-top: 0.8em; }
        #summary-slot:empty { display: none; }
        .status { display: flex; align-items: center; gap: 8px; color: \(t.secondary); margin: 0.6em 0 0; }
        #status-top .status { margin: 0 0 1em; }
        #status-top:empty, #status:empty { display: none; }
        .status.fetching { display: block; margin-top: 0.4em; }
        .skeleton {
          display: block; height: 0.8em; margin: 0 0 0.75em; border-radius: 4px;
          background: linear-gradient(90deg, \(t.stripe) 0%, color-mix(in srgb, \(t.secondary) 14%, \(t.stripe)) 50%, \(t.stripe) 100%);
          background-size: 200% 100%; animation: shimmer 1.4s ease-in-out infinite;
        }
        .skeleton.short { width: 62%; }
        @keyframes shimmer { from { background-position: 100% 0; } to { background-position: -100% 0; } }
        .status.terminal {
          flex-direction: column; align-items: flex-start; gap: 10px; margin-top: 1.6em;
          padding-top: 1em; border-top: 0.5px solid \(t.hairline);
        }
        .status .actions { display: flex; gap: 18px; flex-wrap: wrap; }
        .status-action { color: \(t.accent); text-decoration: none; }
        .status-action:active { opacity: 0.55; }
        @media (prefers-reduced-motion: reduce) {
          html[data-loading] header hr.rule, .skeleton { animation: none; }
        }
        ::selection { background: color-mix(in srgb, \(t.accent) 28%, transparent); }
        """
    }
}
