import Foundation

/// A triage rule: keywords matched the same way topics match, driving an
/// automatic action instead of a sidebar list. Rules are the "do something
/// about it" half of the keyword engine — topics collect, rules mute,
/// muffle, mark read, star, or notify.
///
/// Matching rides the entire topic pipeline (inline scan, parallel
/// background scan, persisted match cache) by lowering each rule into a
/// `Topic` value under the rule's own ID — see `FeedStore.matcherTopics`.
struct FilterRule: Identifiable, Codable, Hashable, Sendable {
    enum Action: String, Codable, CaseIterable, Identifiable, Sendable {
        /// Hide matching stories everywhere except Bookmarks.
        case mute
        /// Keep matching stories in place, collapsed to a one-line stub.
        case muffle
        /// Mark matching stories read on arrival.
        case markRead
        /// Star matching stories on arrival.
        case star
        /// Banner matching stories on arrival, like a notify-enabled topic
        /// (including the CloudKit alert push to the user's other devices).
        case notify

        var id: String { rawValue }

        var label: String {
            switch self {
            case .mute: return "Hide"
            case .muffle: return "Muffle"
            case .markRead: return "Mark as Read"
            case .star: return "Bookmark"
            case .notify: return "Notify"
            }
        }

        var detail: String {
            switch self {
            case .mute: return "Matching stories disappear from every list. Bookmarks are kept."
            case .muffle: return "Matching stories collapse to a single quiet line."
            case .markRead: return "Matching stories arrive already read."
            case .star: return "Matching stories are bookmarked as they arrive."
            case .notify: return "New matching stories post a notification on every device."
            }
        }

        var systemImage: String {
            switch self {
            case .mute: return "eye.slash"
            case .muffle: return "speaker.slash"
            case .markRead: return "checkmark.circle"
            case .star: return "bookmark"
            case .notify: return "bell"
            }
        }
    }

    /// Where the rule applies. Feeds are identified by feed URL — the only
    /// feed identity that survives sync (feed UUIDs are per-device).
    enum Scope: Codable, Hashable, Sendable {
        case everywhere
        case category(String)
        case feed(feedURL: String)

        private enum CodingKeys: String, CodingKey { case kind, value }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try container.decode(String.self, forKey: .kind)
            switch kind {
            case "category":
                self = .category(try container.decode(String.self, forKey: .value))
            case "feed":
                self = .feed(feedURL: try container.decode(String.self, forKey: .value))
            case "everywhere":
                self = .everywhere
            default:
                throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown rule scope: \(kind)")
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .everywhere:
                try container.encode("everywhere", forKey: .kind)
            case .category(let name):
                try container.encode("category", forKey: .kind)
                try container.encode(name, forKey: .value)
            case .feed(let url):
                try container.encode("feed", forKey: .kind)
                try container.encode(url, forKey: .value)
            }
        }
    }

    var id: UUID
    var name: String
    /// OR semantics, phrase-aware — identical to Topic keywords.
    var keywords: [String]
    var matchScope: Topic.MatchScope
    var action: Action
    var scope: Scope
    var isEnabled: Bool
    /// markRead/star rules act only on stories that arrive after this —
    /// creating one never rewrites history (and never storms the store with
    /// thousands of retroactive point mutations). Mute and muffle stay
    /// retroactive: hiding means hiding everything.
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        keywords: [String],
        matchScope: Topic.MatchScope = .headline,
        action: Action = .mute,
        scope: Scope = .everywhere,
        isEnabled: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.keywords = keywords
        self.matchScope = matchScope
        self.action = action
        self.scope = scope
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, keywords, matchScope, action, scope, isEnabled, createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        keywords = try container.decode([String].self, forKey: .keywords)
        matchScope = try container.decodeIfPresent(Topic.MatchScope.self, forKey: .matchScope) ?? .headline
        action = try container.decodeIfPresent(Action.self, forKey: .action) ?? .mute
        scope = try container.decodeIfPresent(Scope.self, forKey: .scope) ?? .everywhere
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
    }

    /// The rule lowered into the topic matcher's vocabulary. The rule's own
    /// UUID keys the shared match cache; `notificationsEnabled` carries the
    /// notify action into the topic notification pipeline unchanged.
    var matcherTopic: Topic {
        Topic(
            id: id,
            name: displayName,
            keywords: keywords,
            matchScope: matchScope,
            notificationsEnabled: action == .notify
        )
    }

    /// A display fallback when the user leaves the name empty.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        return keywords.first.map { "\(action.label): \($0)" } ?? action.label
    }
}
