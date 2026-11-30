import CryptoKit
import Foundation

/// Device-local delivery journal shared by feeds, topics, rules, and cloud
/// reconciliation. Reservations suppress concurrent work; only accepted posts
/// enter durable history. An unsuccessful attempt can be retried.
@MainActor
final class NotificationLedger {
    struct Reservation: Equatable, Sendable {
        let id: UUID
        let refs: [String]
    }

    static let retention: TimeInterval = 7 * 24 * 60 * 60
    private let defaults: UserDefaults
    private let now: () -> Date
    private var history: [String: [String: Date]]
    private var pending: [String: UUID] = [:]

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        history = defaults.dictionary(forKey: "topicAnnouncedRefs") as? [String: [String: Date]] ?? [:]
    }

    func contains(_ ref: String, includingPending: Bool = true) -> Bool {
        if includingPending && pending[ref] != nil { return true }
        let cutoff = now().addingTimeInterval(-Self.retention)
        return history.values.contains { ($0[ref] ?? .distantPast) > cutoff }
    }

    func reserve(_ refs: [String]) -> Bool {
        reserveToken(refs) != nil
    }

    /// Compatibility API for callers that predate owned reservation tokens.
    func release(_ refs: [String]) {
        for ref in refs { pending[ref] = nil }
    }

    func reserveToken(_ refs: [String]) -> Reservation? {
        let refs = Array(Set(refs)).sorted()
        guard !refs.isEmpty, !refs.contains(where: { contains($0) }) else { return nil }
        let reservation = Reservation(id: UUID(), refs: refs)
        for ref in refs { pending[ref] = reservation.id }
        return reservation
    }

    /// A stale task cannot release refs subsequently reserved by another task.
    func release(_ reservation: Reservation) {
        for ref in reservation.refs where pending[ref] == reservation.id {
            pending[ref] = nil
        }
    }

    func commit(_ refs: [String], owner: UUID) {
        record(refs, owner: owner)
        release(refs)
    }

    func commit(_ reservation: Reservation, owner: UUID) {
        let ownedRefs = reservation.refs.filter { pending[$0] == reservation.id }
        guard ownedRefs.count == reservation.refs.count else { return }
        record(ownedRefs, owner: owner)
        release(reservation)
    }

    /// Records remote or otherwise already-accepted delivery without touching
    /// reservations owned by local work still in flight.
    func record(_ refs: [String], owner: UUID) {
        guard !refs.isEmpty else { return }
        let date = now()
        let cutoff = date.addingTimeInterval(-Self.retention)
        for key in Array(history.keys) {
            history[key] = history[key]?.filter { $0.value > cutoff }
            if history[key]?.isEmpty == true { history[key] = nil }
        }
        for ref in refs { history[owner.uuidString, default: [:]][ref] = date }
        defaults.set(history, forKey: "topicAnnouncedRefs")
    }
}

enum NotificationStoryIdentity {
    static func hash(_ value: String) -> String {
        HexEncoding.string(SHA256.hash(data: Data(value.utf8)))
    }

    /// Keep meaningful query parameters (e.g. ?article=123); remove only
    /// known tracking fields. No title-only identity: recurring headlines
    /// and different editions can legitimately share a title.
    static func canonicalRef(_ url: URL) -> String? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.host != nil else { return nil }
        parts.scheme = "https"
        parts.host = parts.host?.lowercased()
        if parts.port == 80 || parts.port == 443 { parts.port = nil }
        parts.fragment = nil
        let tracking: Set<String> = ["fbclid", "gclid", "dclid", "msclkid", "mc_cid", "mc_eid", "igshid"]
        parts.queryItems = parts.queryItems?.filter {
            !$0.name.lowercased().hasPrefix("utm_") && !tracking.contains($0.name.lowercased())
        }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        guard let canonical = parts.string else { return nil }
        return "story-" + hash(canonical)
    }

    static func refs(feedURL: URL, article: Article) -> [String] {
        var refs: [String] = []
        if let url = article.link, let canonical = canonicalRef(url) { refs.append(canonical) }
        if let legacy = TopicNotificationManager.announcementRef(feedURL: feedURL, article: article) { refs.append(legacy) }
        return refs
    }

    static func requestID(refs: [String]) -> String {
        "newsapp-alert-" + hash(refs.sorted().joined(separator: "\n"))
    }
}
