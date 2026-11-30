import Foundation

/// Shared detection and removal of publisher boilerplate: the junk feeds
/// append to summaries and bodies. Concretely, the shapes seen across real
/// subscriptions:
///
/// - truncation markers: `[…]`, `[...]`, `Read more […]`, `Continue reading...`
/// - self-promotion footers: `The post <title> appeared first on <site>.`,
///   `Read more of this story at <site>.`, `This article originally appeared in …`
/// - call-to-action blocks: `Read full article`, `Comments`, `FOLLOW US ON X`,
///   `CLICK HERE TO GET THE … APP`, newsletter sign-up plugs
/// - link-aggregator stubs whose whole body is `Article URL: … Comments URL: …`
///
/// Three call sites share these rules: summary ingest (`FeedStore.mergeEntries`
/// and the launch load pass), the rendered-HTML path (`ReaderHTMLSanitizer`),
/// and the plain-text path (`ReaderCleaner`).
enum FeedBoilerplate {

    // MARK: - Summaries

    /// Full summary cleanup from raw feed HTML: strip markup, collapse
    /// whitespace, cut trailing junk. Returns nil when nothing meaningful
    /// survives (e.g. a link-aggregator stub that is only boilerplate).
    ///
    /// The strip/decode/collapse pipeline is the canonical
    /// `FeedXMLParserDelegate.cleanInlineText`, so summaries get the same
    /// treatment as titles/authors — including the second entity-decode pass
    /// for the common `&amp;#8217;` double-encoding.
    static func cleanSummary(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return dropBoilerplate(from: FeedXMLParserDelegate.cleanInlineText(raw))
    }

    /// Literal stand-ins some feed generators emit for a missing value (a
    /// CDATA `null` description, for instance). Never real prose.
    static func isPlaceholder(_ text: String) -> Bool {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["null", "undefined", "none", "n/a", "(null)"].contains(key)
    }

    /// Display form of a byline. RSS `<author>` carries `email (Name)` or
    /// `Name <email>`; keep the name, and drop a bare email or a placeholder.
    static func cleanAuthor(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if isPlaceholder(text) { return nil }
        let email = #"[^\s@<>()]+@[^\s@<>()]+"#
        if let match = text.range(of: #"^"# + email + #"\s*\((.+)\)$"#, options: .regularExpression),
           let open = text[match].firstIndex(of: "(") {
            text = String(text[text.index(after: open)..<text.index(before: match.upperBound)])
        } else if let match = text.range(of: #"\s*<"# + email + #">\s*$"#, options: .regularExpression) {
            text.removeSubrange(match)
        } else if text.range(of: #"^"# + email + #"$"#, options: .regularExpression) != nil {
            return nil
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || isPlaceholder(text) ? nil : text
    }

    /// Same cleanup for summaries that were already stripped to plain text
    /// (the persisted corpus from before these rules existed). No HTML strip
    /// or entity decode here: the text is already plain, and re-stripping
    /// could eat literal `<` runs in real prose.
    static func cleanSummaryText(_ text: String) -> String? {
        let cleaned = text
            .sanitizingProblematicCharacters()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return dropBoilerplate(from: cleaned)
    }

    /// Shared tail of both summary paths: reject stub-only summaries and cut
    /// trailing publisher junk. Expects already-normalized single-line text.
    private static func dropBoilerplate(from cleaned: String) -> String? {
        guard !cleaned.isEmpty, !isPlaceholder(cleaned) else { return nil }

        // Link-aggregator stubs carry no prose at all — the "summary" is just
        // the outbound URL, discussion URL, and vote counts.
        let lower = cleaned.lowercased()
        if lower.hasPrefix("article url:"), lower.contains("comments url:") {
            return nil
        }

        let result = strippingTrailingJunk(from: cleaned)
        return result.isEmpty ? nil : result
    }

    // MARK: - Trailing junk

    /// Cuts publisher boilerplate off the end of a text, repeatedly, so
    /// stacked junk ("Read more […]") comes off one layer at a time. When a
    /// truncation marker (`[…]`) was removed mid-sentence, a plain ellipsis
    /// is appended so the cut doesn't read like a finished sentence.
    static func strippingTrailingJunk(from text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var sawTruncationMarker = false

        var changed = true
        while changed, !result.isEmpty {
            changed = false
            // Junk is always within the last few hundred characters; matching
            // against a suffix window keeps this O(1) for full article bodies.
            let window = String(result.suffix(600))
            let range = NSRange(window.startIndex..., in: window)
            for (index, pattern) in Self.tailPatterns.enumerated() {
                guard let match = pattern.firstMatch(in: window, range: range),
                      let matchRange = Range(match.range, in: window) else { continue }
                let cutLength = window.distance(from: matchRange.lowerBound, to: window.endIndex)
                if index == Self.truncationMarkerPatternIndex { sawTruncationMarker = true }
                result = String(result.dropLast(cutLength)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }

        if sawTruncationMarker, let last = result.unicodeScalars.last,
           CharacterSet.alphanumerics.contains(last) {
            result += "…"
        }
        return result
    }

    /// Index into `tailPatterns` of the `[…]` truncation marker, the only
    /// removal that means "this sentence was cut short" rather than "this
    /// footer was appended".
    private static let truncationMarkerPatternIndex = 0

    private static let tailPatterns: [NSRegularExpression] = {
        let patterns = [
            // WordPress excerpt marker: […] or [...]
            #"\[\s*(?:…|\.{3})\s*\]$"#,
            // "Continue reading..." — the bare form (no dots) only counts when
            // it stands alone after a finished sentence, so real prose ending
            // in the words "continue reading" survives.
            #"\bcontinue reading\s*(?:…|\.{2,4})$"#,
            #"(?<=[.!?…"”])\s*continue reading\s*$"#,
            // "Read more of this story at Slashdot."
            #"\bread more(?: of this (?:story|article))? at [\w .,'’&-]{1,60}?\.?$"#,
            // Trailing "Read more" / "Read the full story" CTA
            #"\bread (?:more|the full (?:story|article))\s*(?:…|\.{2,4}|»|›|>)$"#,
            #"(?<=[.!?…"”])\s*read (?:more|the full (?:story|article))\s*$"#,
            // "The post <title> appeared first on <site>."
            #"\bthe post .{1,300}? appeared first on .{1,120}?\.?$"#,
            // "This article originally appeared in <site>."
            #"\bthis (?:article|story|post) (?:originally appeared|was (?:originally|first) published) (?:in|on|at) .{1,120}?\.?$"#,
            // Reddit item footers
            #"\bsubmitted by\s+/?u/\S{1,60}.{0,200}$"#,
            #"\[link\]\s*\[comments\]$"#,
            // Link-aggregator footer on self-posts: "Comments URL: … Points: N # Comments: N"
            #"\bcomments url:\s*\S+\s+points:\s*\d+\s*#?\s*comments:\s*\d+$"#
        ]
        return patterns.compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive, .dotMatchesLineSeparators])
        }
    }()

    // MARK: - Block-level boilerplate

    /// Whether a paragraph-sized block of text is boilerplate on its own —
    /// used to drop whole `<p>`/`<div>` nodes from rendered bodies and
    /// trailing paragraphs from extracted text.
    static func isBoilerplateBlock(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 240 else { return false }
        let lower = trimmed.lowercased()

        if isCTALinkText(lower) { return true }
        if lower.hasPrefix("the post "), lower.contains("appeared first on") { return true }
        if lower.hasPrefix("read more of this story at") { return true }
        if lower.hasPrefix("continue reading"), trimmed.count < 60 { return true }
        if lower.hasPrefix("click here"), trimmed.count < 120 { return true }
        if lower.hasPrefix("follow us on") || lower == "follow us" { return true }
        // "Follow <outlet>'s coverage on X, and subscribe to the <outlet> newsletter."
        if lower.hasPrefix("follow "), lower.contains("subscribe to") || lower.contains("newsletter") { return true }
        // "For more …, follow <name> on X/Twitter: @handle"
        if lower.hasPrefix("for more "), lower.contains("follow"),
           ["on x", "twitter", "instagram", "facebook", "tiktok"].contains(where: lower.contains) { return true }
        // Newsletter plugs: "Sign up for my FREE CyberGuy Report",
        // "Want more of the best of late night? Sign up for …'s newsletter"
        if lower.hasPrefix("sign up for") { return true }
        if lower.hasPrefix("want more"), lower.contains("sign up for") { return true }
        if lower.hasPrefix("copyright"), lower.contains("all rights reserved") { return true }
        if lower == "advertisement" || lower == "sponsored" || lower == "sponsored content" { return true }
        if ["related articles", "related posts", "related stories", "related:", "read next", "more from this section", "topics", "most read", "trending"].contains(lower) { return true }

        // Recirculation link lines: "READ MORE: <headline>", "RELATED: …".
        if lower.hasPrefix("read more:") || lower.hasPrefix("read next:")
            || lower.hasPrefix("related:") || lower.hasPrefix("see also:")
            || lower.hasPrefix("more:") { return true }
        // Article-comment feedback CTAs.
        if lower == "leave your feedback" || lower == "leave feedback" || lower == "give feedback" { return true }
        // "Get … delivered straight to your inbox", "Sign up … to your inbox".
        if lower.contains("to your inbox") { return true }
        // Affiliate disclaimers.
        if lower.contains("commission"), lower.contains("we may earn") || lower.contains("earn an affiliate")
            || lower.contains("purchase through") { return true }
        // Donation / membership pleas.
        if lower.contains("journalism"),
           lower.contains("support trusted") || lower.contains("support our") || lower.contains("support independent") { return true }
        // Comment-gate prompts.
        if lower.contains("confirm your public display name") { return true }
        if lower.hasPrefix("please logout and then login") { return true }
        // Ad placeholder text.
        if lower.hasSuffix("the native ad") || lower == "advertisement." { return true }
        // Broadened "click here to get the app / on the go" style app plugs.
        if lower.contains("click here"), trimmed.count < 130 { return true }
        // Reading-time / bare-date metadata chrome that leaked into the body.
        if isReadingTimeLine(lower) { return true }
        if isBareDateLine(trimmed) { return true }
        if trimmed.count < 60, Self.matches(Self.minuteReadInlineRegex, lower) { return true }
        // Photo-credit captions ("… (Reuters)", "(… via Getty Images)").
        if isPhotoCreditCaption(trimmed) { return true }
        // All-caps promo / recirculation inserts ("GET FOX BUSINESS ON THE GO …").
        if isAllCapsPromoLine(trimmed) { return true }
        return false
    }

    /// Aggregate leaf-block junk check used by the rendered-HTML and plain-text
    /// paths: short boilerplate blocks plus longer staff author-bio boxes.
    static func isJunkBlock(_ text: String) -> Bool {
        isBoilerplateBlock(text) || isAuthorBioBlock(text)
    }

    // These block checks run once per paragraph of every extracted story;
    // `range(of:options:.regularExpression)` compiles its pattern per call,
    // which added up to hundreds of regex compiles per article. Compiled
    // once here instead — NSRegularExpression is immutable and thread-safe
    // (same discipline as `photoCreditRegex` below).
    private static let minuteReadInlineRegex = try! NSRegularExpression(pattern: #"\b\d+\s*min(?:ute)?s?\s+read\b"#)
    private static let minuteReadLineRegex = try! NSRegularExpression(pattern: #"^\d+\s*min(?:ute)?s?\s+read$"#)
    private static let monthDayYearRegex = try! NSRegularExpression(pattern: #"^[A-Za-z]+\.? \d{1,2},? \d{4}$"#)
    private static let dayMonthYearRegex = try! NSRegularExpression(pattern: #"^\d{1,2} [A-Za-z]+ \d{4}$"#)
    private static let bioNameRegex = try! NSRegularExpression(pattern: #"^[A-Z][\w.'’-]+ [A-Z][\w.'’-]+"#)
    private static let bioRoleRegex = try! NSRegularExpression(pattern: #"\bis (?:a|an|the) "#)
    private static let bioBeatVerbRegex = try! NSRegularExpression(pattern: #"\b(?:covers|has (?:covered|reported|written)|reports? on|writes? about)\b"#)
    private static let bioJoinedRegex = try! NSRegularExpression(pattern: #"\bjoined [a-z][\w .]{1,30} in (?:19|20)\d{2}\b"#)
    private static let bioSinceRegex = try! NSRegularExpression(pattern: #"\bsince (?:19|20)\d{2}\b"#)
    private static let bioHeardSeenRegex = try! NSRegularExpression(pattern: #"\bcan be (?:heard|seen)\b"#)
    private static let bioResidenceRegex = try! NSRegularExpression(pattern: #"\b(?:lives|based|resides) in\b"#)

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// A standalone reading-time chrome line ("3 min read", "min read").
    static func isReadingTimeLine(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t == "min read" || t == "mins read" || t == "minute read" { return true }
        return matches(minuteReadLineRegex, t)
    }

    /// A line whose entire content is a date ("July 14, 2026", "14 July 2026").
    static func isBareDateLine(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count <= 40 else { return false }
        return matches(monthDayYearRegex, t) || matches(dayMonthYearRegex, t)
    }

    private static let photoCreditRegex = try? NSRegularExpression(
        pattern: #"\([^()]*\b(?:getty images|via getty|/ ?getty|reuters|ap photo|associated press|afp|epa|nurphoto|sopa images|bloomberg|shutterstock|photo illustration|getty|istock)\b[^()]*\)\s*\.?\s*$"#,
        options: [.caseInsensitive]
    )

    /// A caption whose text ends in a photo-agency credit parenthetical.
    /// A bare source attribution ("… (Reuters $)", "(Bloomberg)") closing a
    /// news digest item is not a photo credit; the parenthetical has to name
    /// a picture ("Photo", "Getty Images", "via AP", "Jane Doe/AFP").
    private static func isPhotoCreditCaption(_ text: String) -> Bool {
        guard text.count < 240, let regex = photoCreditRegex,
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return false }
        let credit = text[range].lowercased()
        if ["photo", "getty", "images", "/", "via ", "file", "pool", "handout", "illustration"].contains(where: credit.contains) { return true }
        // "Texas AG Ken Paxton announced the investigation. (Reuters)": a
        // one-parenthetical caption; a digest item citing "(Reuters $)"
        // among other sources is not.
        return text.count <= 160 && !credit.contains("$") && text.filter({ $0 == "(" }).count == 1
    }

    /// An all-caps promo/recirculation insert of several words — the shape of
    /// "GET FOX BUSINESS ON THE GO BY CLICKING HERE" and all-caps teaser links.
    private static func isAllCapsPromoLine(_ text: String) -> Bool {
        guard text.count >= 12, text.count < 200 else { return false }
        let letters = text.filter { $0.isLetter }
        guard letters.count >= 8, letters == letters.uppercased(), letters != letters.lowercased() else { return false }
        return text.split(separator: " ").count >= 4
    }

    /// A staff author-bio box: "<Name> is a[n]/the <role> … at <outlet> …".
    /// Allowed to run longer than `isBoilerplateBlock` since bios are wordy.
    static func isAuthorBioBlock(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 40, trimmed.count < 700 else { return false }
        // Bios open with a capitalized full name either way.
        guard matches(Self.bioNameRegex, trimmed) else { return false }
        let lower = trimmed.lowercased()
        // "<Name> is a/an/the <role> … at <outlet>" shape.
        if matches(Self.bioRoleRegex, lower) {
            let roles = ["writer", "reporter", "editor", "journalist", "correspondent", "columnist", "contributor", "anchor", "staff"]
            if roles.contains(where: { lower.contains($0) }), lower.contains(" at ") {
                return true
            }
        }
        // "<Name> covers/has reported on <beat> at/for <outlet> …" staff-box
        // shapes (ESPN, wire services). A reporting verb alone is too common
        // in prose; require a second signal — tenure ("since 2010", "joined
        // ESPN in 2016"), a hosting credit, or a residence line.
        let beatVerb = matches(Self.bioBeatVerbRegex, lower)
        let tenure = matches(Self.bioJoinedRegex, lower)
            || matches(Self.bioSinceRegex, lower)
            || matches(Self.bioHeardSeenRegex, lower)
            || matches(Self.bioResidenceRegex, lower)
        return beatVerb && tenure
    }

    /// Whether a short run of text is a call-to-action label — the whole text
    /// of a link-only paragraph like "Read full article" or "Comments".
    static func isCTALinkText(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, lower.count < 90 else { return false }
        let exact: Set<String> = [
            "comments", "comment", "view comments", "read comments", "leave a comment",
            "read more", "read more…", "read more...", "read full article", "read the full article",
            "read the full story", "continue reading", "continue reading…", "continue reading...",
            "continue reading …", "share this", "share this article", "share", "save", "watch now", "listen now"
        ]
        return exact.contains(lower)
    }
}
