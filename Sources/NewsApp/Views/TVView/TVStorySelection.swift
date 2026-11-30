import Foundation

/// Builds the TV rundown from an already sorted (newest-first, cross-feed
/// deduped) article list. Pure functions of their inputs so the selection
/// rules are unit-testable without a FeedStore.
enum TVStorySelection {
    /// Enough stories for a long lean-back session without cycling a huge
    /// stale tail; the rundown refreshes when it wraps anyway.
    static let storyLimit = 40
    /// Below this many imaged stories the rundown admits text-only articles —
    /// a broadcast with 3 slides on loop is worse than typographic story cards.
    static let minimumImagedRundown = 8
    /// Stories older than this are dropped when there's enough fresh material.
    /// "TV news" showing last week's headlines reads as broken.
    static let freshnessWindow: TimeInterval = 48 * 3600
    /// If the fresh pool is thinner than this, fall back to the full list so
    /// slow feeds still produce a watchable rundown.
    static let minimumFreshRundown = 12

    /// Selection rules, in order:
    /// 1. Prefer stories from the freshness window (fallback: everything).
    /// 2. Prefer stories with images (fallback: admit text-only ones).
    /// 3. Interleave sources round-robin so one prolific feed can't fill the
    ///    whole rundown; feeds take turns in order of their newest story.
    static func rundown(
        from articles: [Article],
        now: Date = Date(),
        limit: Int = storyLimit
    ) -> [Article] {
        guard !articles.isEmpty else { return [] }

        let cutoff = now.addingTimeInterval(-freshnessWindow)
        let fresh = articles.filter { ($0.publishedAt ?? .distantPast) >= cutoff }
        let candidates = fresh.count >= minimumFreshRundown ? fresh : articles

        let imaged = candidates.filter { $0.imageURL != nil }
        let pool = imaged.count >= minimumImagedRundown ? imaged : candidates

        return interleavedBySource(pool, limit: limit)
    }

    /// Round-robin across feeds, preserving each feed's own (newest-first)
    /// order. Feeds are ranked by the position of their newest candidate in
    /// the input, so the lead story stays the lead story.
    private static func interleavedBySource(_ pool: [Article], limit: Int) -> [Article] {
        guard pool.count > 1 else { return Array(pool.prefix(limit)) }

        var queues: [[Article]] = []
        var feedIndex: [UUID: Int] = [:]
        for article in pool {
            if let index = feedIndex[article.feedID] {
                queues[index].append(article)
            } else {
                feedIndex[article.feedID] = queues.count
                queues.append([article])
            }
        }

        var result: [Article] = []
        result.reserveCapacity(min(pool.count, limit))
        var round = 0
        while result.count < min(pool.count, limit) {
            var tookAny = false
            for queue in queues where round < queue.count {
                result.append(queue[round])
                tookAny = true
                if result.count >= limit { return result }
            }
            if !tookAny { break }
            round += 1
        }
        return result
    }

    /// Deterministic hue for a feed's accent color. `UUID.hashValue` is
    /// seeded per launch, which made every feed's lower-third color change
    /// between sessions; FNV-1a over the raw bytes is stable forever.
    static func stableHue(for id: UUID) -> Double {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        withUnsafeBytes(of: id.uuid) { bytes in
            for byte in bytes {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        return Double(hash % 360) / 360.0
    }
}
