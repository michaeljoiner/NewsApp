import Foundation

/// A saved keyword search across every feed. Topics appear in the sidebar and
/// behave like smart lists: membership is computed from the article cache, so
/// read state, bookmarks, and the reader work on topic articles unchanged.
struct Topic: Identifiable, Codable, Hashable, Sendable {
    enum MatchScope: String, Codable, CaseIterable, Identifiable, Sendable {
        /// Match against the headline only.
        case headline
        /// Match against the headline, summary, and extracted story text.
        case headlineAndBody

        var id: String { rawValue }

        var label: String {
            switch self {
            case .headline: return "Headlines only"
            case .headlineAndBody: return "Headlines & story text"
            }
        }
    }

    var id: UUID
    var name: String
    /// OR semantics: an article belongs to the topic when any one keyword
    /// matches. A keyword containing spaces matches as a phrase.
    var keywords: [String]
    var matchScope: MatchScope
    /// Whether a refresh that finds new matching stories posts a notification.
    var notificationsEnabled: Bool
    var iconSystemName: String?

    init(
        id: UUID = UUID(),
        name: String,
        keywords: [String],
        matchScope: MatchScope = .headlineAndBody,
        notificationsEnabled: Bool = false,
        iconSystemName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.keywords = keywords
        self.matchScope = matchScope
        self.notificationsEnabled = notificationsEnabled
        self.iconSystemName = iconSystemName
    }

    /// Up-to-two-letter initials for icon avatars ("Los Angeles Lakers" → "LA"),
    /// so topics stay distinguishable in the icon-only sidebar rail.
    var monogram: String {
        let initials = name.split(separator: " ").prefix(2).compactMap { $0.first }
        return initials.isEmpty ? "#" : String(initials)
    }

    /// Split a comma-separated keyword entry ("Claude Code, Anthropic") into
    /// clean keywords, dropping empties and duplicates.
    static func parseKeywords(_ text: String) -> [String] {
        var seen = Set<String>()
        return text
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    // MARK: - Matching

    /// `body` is the article's extracted story text when the caller has it —
    /// bodies live in the content store, not on the model, so scan paths fetch
    /// them (or pass the text they just produced) and hand them in here.
    ///
    /// Every haystack is folded (case + diacritics) exactly once up front and
    /// the keyword scans run as plain literal searches. The previous shape
    /// passed `.caseInsensitive/.diacriticInsensitive` into every probe of
    /// the whole-word walk — which advances one character per rejected hit,
    /// so a short keyword ("AI") over a full story body re-ran an ICU
    /// option-search for every occurrence of the letter pair ("said",
    /// "again", "email"…). On device that measured as ~600ms main-thread
    /// scans; folded-once literal probes are milliseconds.
    func matches(_ article: Article, body: String?) -> Bool {
        guard !keywords.isEmpty else { return false }
        let title = Self.folded(article.title)
        var summary: String?
        var bodyText: String?
        if matchScope == .headlineAndBody {
            summary = article.summary.map(Self.folded)
            bodyText = body.map(Self.folded)
        }
        for keyword in keywords where !keyword.isEmpty {
            let needle = Self.folded(keyword)
            if Self.containsWholeWordFolded(needle, in: title) { return true }
            if let summary, Self.containsWholeWordFolded(needle, in: summary) { return true }
            if let bodyText, Self.containsWholeWordFolded(needle, in: bodyText) { return true }
        }
        return false
    }

    /// Case- and diacritic-insensitive canonical form for matching.
    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whole-word, case- and diacritic-insensitive containment. Boundary checks
    /// keep short keywords from matching inside longer words ("AI" should not
    /// match "brainstorm"). Multi-word keywords match as phrases.
    static func containsWholeWord(_ needle: String, in haystack: String) -> Bool {
        containsWholeWordFolded(folded(needle), in: folded(haystack))
    }

    /// The whole-word walk over already-folded text: literal probes only.
    static func containsWholeWordFolded(_ needle: String, in haystack: String) -> Bool {
        guard !needle.isEmpty, !haystack.isEmpty else { return false }
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            let startsAtBoundary = found.lowerBound == haystack.startIndex
                || !isWordCharacter(haystack[haystack.index(before: found.lowerBound)])
            let endsAtBoundary = found.upperBound == haystack.endIndex
                || !isWordCharacter(haystack[found.upperBound])
            if startsAtBoundary && endsAtBoundary { return true }
            guard found.upperBound < haystack.endIndex else { return false }
            searchRange = haystack.index(after: found.lowerBound)..<haystack.endIndex
        }
        return false
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }
}
