import Combine
import Foundation

/// Small, device-local preference profile. It stores decaying aggregates,
/// not a reading-history log, and never leaves the device.
struct ReadingPreferenceProfile: Codable, Equatable, Sendable {
    struct Features: Codable, Equatable, Sendable {
        var source: String
        var categories: [String]
        var terms: [String]
    }

    var sourceWeights: [String: Double] = [:]
    var categoryWeights: [String: Double] = [:]
    var termWeights: [String: Double] = [:]
    var updatedAt: Date = Date()

    static let halfLife: TimeInterval = 90 * 24 * 60 * 60

    mutating func decay(to date: Date) {
        let elapsed = max(0, date.timeIntervalSince(updatedAt))
        guard elapsed > 0 else { return }
        let factor = pow(0.5, elapsed / Self.halfLife)
        sourceWeights = sourceWeights.compactMapValues { Self.decayed($0, factor: factor) }
        categoryWeights = categoryWeights.compactMapValues { Self.decayed($0, factor: factor) }
        termWeights = termWeights.compactMapValues { Self.decayed($0, factor: factor) }
        updatedAt = date
    }

    mutating func add(_ amount: Double, features: Features) {
        sourceWeights[features.source] = capped(sourceWeights[features.source, default: 0] + amount, limit: 12)
        for category in features.categories {
            categoryWeights[category] = capped(categoryWeights[category, default: 0] + amount * 0.65, limit: 10)
        }
        for term in features.terms {
            termWeights[term] = capped(termWeights[term, default: 0] + amount * 0.18, limit: 4)
        }
        prune(&sourceWeights, keeping: 200)
        prune(&categoryWeights, keeping: 100)
        prune(&termWeights, keeping: 1_000)
    }

    func affinity(for features: Features) -> Double {
        let source = sourceWeights[features.source, default: 0]
        let category = features.categories.map { categoryWeights[$0, default: 0] }.max() ?? 0
        let terms = features.terms.prefix(6).reduce(0) { $0 + termWeights[$1, default: 0] }
        return min(30, max(-30, source * 2.2 + category + terms))
    }

    private static func decayed(_ value: Double, factor: Double) -> Double? {
        let result = value * factor
        return abs(result) < 0.01 ? nil : result
    }

    private func capped(_ value: Double, limit: Double) -> Double {
        min(limit, max(-limit, value))
    }

    private func prune(_ values: inout [String: Double], keeping limit: Int) {
        guard values.count > limit else { return }
        let keep = Set(values.sorted { abs($0.value) > abs($1.value) }.prefix(limit).map(\.key))
        values = values.filter { keep.contains($0.key) }
    }
}

@MainActor
final class ReadingEngagementStore: ObservableObject {
    static let shared = ReadingEngagementStore()
    static let enabledKey = "personalizedTodayEnabled"

    private static let profileKey = "readingPreferenceProfile.v1"
    private let defaults: UserDefaults
    private(set) var snapshot: ReadingPreferenceProfile
    @Published private(set) var revision = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.profileKey),
           let decoded = try? JSONDecoder().decode(ReadingPreferenceProfile.self, from: data) {
            snapshot = decoded
        } else {
            snapshot = ReadingPreferenceProfile()
        }
    }

    var isEnabled: Bool {
        defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    /// Call with foreground-visible reading seconds. Tiny peeks are ignored;
    /// one session cannot contribute more than five minutes.
    func recordRead(article: Article, feed: Feed?, activeSeconds: TimeInterval, at date: Date = Date()) {
        guard isEnabled, activeSeconds >= 5 else { return }
        snapshot.decay(to: date)
        let seconds = min(300, activeSeconds)
        let signal = min(2, log1p(seconds / 20))
        snapshot.add(signal, features: Self.features(article: article, feed: feed))
        persist()
        revision += 1
    }

    func reset() {
        snapshot = ReadingPreferenceProfile()
        defaults.removeObject(forKey: Self.profileKey)
        revision += 1
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.profileKey)
        }
    }

    nonisolated static func features(article: Article, feed: Feed?) -> ReadingPreferenceProfile.Features {
        let source = feed?.feedURL.host?.lowercased()
            ?? feed?.feedURL.absoluteString.lowercased()
            ?? article.link?.host?.lowercased()
            ?? article.feedID.uuidString
        let categories = (feed?.categories ?? []).map { $0.lowercased() }
        let terms = headlineTerms(article.title)
        return .init(source: source, categories: categories, terms: terms)
    }

    private nonisolated static func headlineTerms(_ title: String) -> [String] {
        let stop: Set<String> = ["about", "after", "again", "from", "have", "into", "more", "that", "their", "this", "what", "when", "where", "which", "with", "your"]
        let folded = title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let words = folded.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        var seen: Set<String> = []
        return words.filter { $0.count >= 4 && !stop.contains($0) && seen.insert($0).inserted }.prefix(10).map { $0 }
    }
}

/// Pure scorer shared by every presentation surface. Recency and unread state
/// remain dominant; learned affinity is capped and diversity is a rerank.
struct PersonalizedArticleRanker: Sendable {
    let profile: ReadingPreferenceProfile
    let now: Date

    init(profile: ReadingPreferenceProfile, now: Date = Date()) {
        var current = profile
        current.decay(to: now)
        self.profile = current
        self.now = now
    }

    func rank(_ articles: [Article], feedsByID: [UUID: Feed]) -> [Article] {
        // Diversity only needs to shape the visible front of the result. A
        // bounded window avoids an O(n²) walk over a large feed archive.
        struct Candidate {
            let article: Article
            let features: ReadingPreferenceProfile.Features
            let baseScore: Double
            let originalIndex: Int
        }
        var bookmarkedSources: [String: Int] = [:]
        var bookmarkedCategories: [String: Int] = [:]
        for article in articles where article.isStarred {
            let features = ReadingEngagementStore.features(article: article, feed: feedsByID[article.feedID])
            bookmarkedSources[features.source, default: 0] += 1
            for category in features.categories { bookmarkedCategories[category, default: 0] += 1 }
        }
        let candidateCount = min(1_000, articles.count)
        var scored = articles.prefix(candidateCount).enumerated().map { index, article in
            let features = ReadingEngagementStore.features(article: article, feed: feedsByID[article.feedID])
            let ageHours = max(0, now.timeIntervalSince(article.publishedAt ?? article.addedAt) / 3600)
            let recency = 240 * exp(-ageHours / 30)
            let unread = article.isRead ? 0.0 : 70.0
            let affinity = profile.affinity(for: features)
            let bookmarkAffinity = min(15, Double(bookmarkedSources[features.source, default: 0]) * 5)
                + min(6, Double(features.categories.map { bookmarkedCategories[$0, default: 0] }.max() ?? 0) * 2)
            let exploration = profile.sourceWeights[features.source] == nil
                && bookmarkedSources[features.source] == nil ? 2.0 : 0.0
            return Candidate(article: article, features: features,
                             baseScore: recency + unread + affinity + bookmarkAffinity + exploration,
                             originalIndex: index)
        }
        scored.sort {
            if $0.baseScore != $1.baseScore { return $0.baseScore > $1.baseScore }
            return $0.originalIndex < $1.originalIndex
        }
        let windowCount = min(80, scored.count)
        var remaining = Array(scored.prefix(windowCount))
        var output: [Article] = []
        var sourceUses: [String: Int] = [:]
        while !remaining.isEmpty {
            let bestIndex = remaining.indices.max { left, right in
                let lhs = remaining[left].baseScore - Double(sourceUses[remaining[left].features.source, default: 0]) * 34
                let rhs = remaining[right].baseScore - Double(sourceUses[remaining[right].features.source, default: 0]) * 34
                if lhs != rhs { return lhs < rhs }
                return remaining[left].originalIndex > remaining[right].originalIndex
            }!
            let picked = remaining.remove(at: bestIndex)
            output.append(picked.article)
            sourceUses[picked.features.source, default: 0] += 1
        }
        output.append(contentsOf: scored.dropFirst(windowCount).map(\.article))
        output.append(contentsOf: articles.dropFirst(candidateCount))
        return output
    }
}
