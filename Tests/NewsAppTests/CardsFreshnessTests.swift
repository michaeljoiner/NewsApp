import XCTest
@testable import NewsApp

final class CardsFreshnessTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }

    private func article(_ title: String, published: Date?, added: Date) -> Article {
        Article(feedID: UUID(), externalID: title, title: title, publishedAt: published, addedAt: added)
    }

    func testKeepsTodayAndYesterdayOnly() {
        // 2026-10-10 09:00 local
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 10, hour: 9))!
        let yesterdayEarly = calendar.date(from: DateComponents(year: 2026, month: 10, day: 9, hour: 0, minute: 5))!
        let twoDaysAgoLate = calendar.date(from: DateComponents(year: 2026, month: 10, day: 8, hour: 23, minute: 55))!
        let raw = [
            article("today", published: now.addingTimeInterval(-3600), added: now),
            article("yesterday", published: yesterdayEarly, added: now),
            article("old", published: twoDaysAgoLate, added: now),
            article("month", published: now.addingTimeInterval(-30 * 86_400), added: now),
        ]
        let fresh = MasonryCardsView.freshArticles(raw, now: now, calendar: calendar)
        XCTAssertEqual(fresh.map(\.title), ["today", "yesterday"])
    }

    func testUndatedStoriesUseWhenTheyArrived() {
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 10, hour: 9))!
        let raw = [
            article("new", published: nil, added: now),
            article("stale", published: nil, added: now.addingTimeInterval(-10 * 86_400)),
        ]
        XCTAssertEqual(MasonryCardsView.freshArticles(raw, now: now, calendar: calendar).map(\.title), ["new"])
    }

    func testFallsBackWhenNothingIsRecent() {
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 10, hour: 9))!
        let raw = [article("week", published: now.addingTimeInterval(-7 * 86_400), added: now)]
        XCTAssertEqual(MasonryCardsView.freshArticles(raw, now: now, calendar: calendar).map(\.title), ["week"])
    }
}
