import XCTest
@testable import NewsApp

/// Pins the gating rule automatic refreshes use to honor a publisher's RSS
/// <ttl>: hold a feed back only while a real, sane TTL hasn't elapsed since
/// the feed last produced content. Pure function, so every clamp and edge is
/// checked offline against a fixed "now".
final class FeedTTLPacingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)
    private let cadenceMinutes = 15

    private func makeFeed(ttlMinutes: Int?, lastUpdatedMinutesAgo: Double?) -> Feed {
        Feed(
            name: "Example",
            feedURL: URL(string: "https://example.com/feed.xml")!,
            ttlMinutes: ttlMinutes,
            lastUpdated: lastUpdatedMinutesAgo.map { now.addingTimeInterval(-$0 * 60) }
        )
    }

    func testFeedWithoutTTLIsNeverSkipped() {
        let feed = makeFeed(ttlMinutes: nil, lastUpdatedMinutesAgo: 1)
        XCTAssertFalse(FeedStore.shouldSkipForTTL(feed, cadenceMinutes: cadenceMinutes, now: now))
    }

    func testFeedThatNeverProducedContentIsNeverSkipped() {
        // No lastUpdated means no baseline to pace from — holding the feed
        // would only delay its first articles.
        let feed = makeFeed(ttlMinutes: 120, lastUpdatedMinutesAgo: nil)
        XCTAssertFalse(FeedStore.shouldSkipForTTL(feed, cadenceMinutes: cadenceMinutes, now: now))
    }

    func testFeedInsideItsTTLWindowIsSkipped() {
        let feed = makeFeed(ttlMinutes: 60, lastUpdatedMinutesAgo: 30)
        XCTAssertTrue(FeedStore.shouldSkipForTTL(feed, cadenceMinutes: cadenceMinutes, now: now))
    }

    func testFeedPastItsTTLWindowIsNotSkipped() {
        let feed = makeFeed(ttlMinutes: 60, lastUpdatedMinutesAgo: 61)
        XCTAssertFalse(FeedStore.shouldSkipForTTL(feed, cadenceMinutes: cadenceMinutes, now: now))
    }

    func testTTLAtOrBelowRefreshCadenceIsIgnored() {
        // The timer already spaces automatic fetches this far apart, so a
        // shorter/equal TTL could never actually delay one — gate off.
        let atCadence = makeFeed(ttlMinutes: cadenceMinutes, lastUpdatedMinutesAgo: 1)
        XCTAssertFalse(FeedStore.shouldSkipForTTL(atCadence, cadenceMinutes: cadenceMinutes, now: now))

        let belowCadence = makeFeed(ttlMinutes: 5, lastUpdatedMinutesAgo: 1)
        XCTAssertFalse(FeedStore.shouldSkipForTTL(belowCadence, cadenceMinutes: cadenceMinutes, now: now))
    }

    func testBogusHugeTTLIsCappedAtOneDay() {
        // A feed declaring a week-long TTL still gets fetched daily.
        let weekLongTTL = 7 * 24 * 60
        let pastCap = makeFeed(ttlMinutes: weekLongTTL, lastUpdatedMinutesAgo: 25 * 60)
        XCTAssertFalse(FeedStore.shouldSkipForTTL(pastCap, cadenceMinutes: cadenceMinutes, now: now))

        let insideCap = makeFeed(ttlMinutes: weekLongTTL, lastUpdatedMinutesAgo: 23 * 60)
        XCTAssertTrue(FeedStore.shouldSkipForTTL(insideCap, cadenceMinutes: cadenceMinutes, now: now))
    }
}
