import XCTest
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

@MainActor
final class FutureDateAndDuplicateReadTests: XCTestCase {
    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FutureDateTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    // MARK: - Date parsing

    func testStandardTimeLabelOnEasternWallClockIsReadAsRegionalTime() {
        // ESPN stamps "EST" on Eastern local time all year. In October that
        // wall clock is EDT (UTC-4), so 01:33 "EST" is 05:33 UTC.
        let parsed = FeedDateParser().parse("Sat, 3 Oct 2026 01:33:36 EST")
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let expected = cal.date(from: DateComponents(year: 2026, month: 10, day: 3, hour: 5, minute: 33, second: 36))
        XCTAssertEqual(parsed, expected)
        // Winter: EST really is UTC-5.
        let winter = FeedDateParser().parse("Mon, 5 Jan 2026 10:00:00 EST")
        XCTAssertEqual(winter, cal.date(from: DateComponents(year: 2026, month: 1, day: 5, hour: 15)))
    }

    func testExplicitOffsetsAndDaylightLabelsKeepTheirMeaning() {
        let parser = FeedDateParser()
        let gmt = parser.parse("Sat, 3 Oct 2026 05:33:36 GMT")
        XCTAssertEqual(parser.parse("Sat, 3 Oct 2026 01:33:36 EDT"), gmt)
        XCTAssertEqual(parser.parse("Sat, 3 Oct 2026 01:33:36 -0400"), gmt)
    }

    func testBritishSummerTimeLabelParses() {
        let parser = FeedDateParser()
        XCTAssertEqual(parser.parse("Sat, 03 Oct 2026 06:40:00 BST"), parser.parse("Sat, 03 Oct 2026 05:40:00 GMT"))
    }

    // MARK: - Clamp

    func testClampOnlyAffectsDatesBeyondTolerance() {
        let now = Date()
        XCTAssertNil(Article.clampedPublishDate(nil, now: now))
        let past = now.addingTimeInterval(-3600)
        XCTAssertEqual(Article.clampedPublishDate(past, now: now), past)
        let slightlyAhead = now.addingTimeInterval(60)
        XCTAssertEqual(Article.clampedPublishDate(slightlyAhead, now: now), slightlyAhead)
        XCTAssertEqual(Article.clampedPublishDate(now.addingTimeInterval(37 * 60), now: now), now)
    }

    // MARK: - Formatter

    func testRelativeFormatterNeverSaysIn() {
        let now = Date()
        for style in [RelativeDateTimeFormatter.UnitsStyle.full, .short, .abbreviated, .spellOut] {
            let formatter = StoryRelativeDateFormatter()
            formatter.unitsStyle = style
            for offset in [5.0, 60.0, 37.0 * 60, 3.0 * 3600, 2.0 * 86400] as [TimeInterval] {
                let text = formatter.localizedString(for: now.addingTimeInterval(offset), relativeTo: now)
                XCTAssertFalse(text.lowercased().hasPrefix("in "), "\(style.rawValue) future \(offset): \(text)")
                XCTAssertFalse(text.contains("in "), text)
            }
        }
        let abbreviated = StoryRelativeDateFormatter()
        abbreviated.unitsStyle = .abbreviated
        XCTAssertEqual(abbreviated.localizedString(for: now.addingTimeInterval(37 * 60), relativeTo: now), "now")
        XCTAssertEqual(StoryRelativeDateFormatter().localizedString(for: now.addingTimeInterval(37 * 60), relativeTo: now), "just now")
        // Past dates are stock output.
        let past = now.addingTimeInterval(-12 * 60)
        XCTAssertEqual(abbreviated.localizedString(for: past, relativeTo: now),
                       { let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated; return f.localizedString(for: past, relativeTo: now) }())
    }

    // MARK: - Mark all read with hidden duplicates

    func testMarkAllReadClearsHiddenDuplicateCopies() async throws {
        let store = makeStore()
        let previous = UserDefaults.standard.object(forKey: "hideDuplicateStories")
        UserDefaults.standard.set(true, forKey: "hideDuplicateStories")
        addTeardownBlock {
            if let previous { UserDefaults.standard.set(previous, forKey: "hideDuplicateStories") }
            else { UserDefaults.standard.removeObject(forKey: "hideDuplicateStories") }
        }

        let feedA = Feed(name: "Wire A", feedURL: URL(string: "https://a.example.com/rss")!)
        let feedB = Feed(name: "Wire B", feedURL: URL(string: "https://b.example.com/rss")!)
        store.feeds = [feedA, feedB]
        let headline = "Breaking: markets tumble on surprise rate decision"
        let first = Article(feedID: feedA.id, externalID: "a1", title: headline,
                            publishedAt: Date().addingTimeInterval(-600))
        let copy = Article(feedID: feedB.id, externalID: "b1", title: headline,
                           publishedAt: Date().addingTimeInterval(-60))
        store.articlesByFeed = [feedA.id: [first], feedB.id: [copy]]
        store.scheduleDuplicateScan()
        let deadline = Date().addingTimeInterval(10)
        while !store.duplicateArticleIDs.contains(copy.id), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(store.duplicateArticleIDs.contains(copy.id))
        XCTAssertFalse(store.articles(for: .list(FeedStore.allFeedsID)).contains { $0.id == copy.id })

        // The confirmation count and the Unread badge match the deduped list
        // (one story); marking still flips the hidden copy too.
        XCTAssertEqual(store.markAllAsReadCount(for: .list(FeedStore.allFeedsID)), 1)
        store.rebuildUnreadCountCache()
        XCTAssertEqual(store.listBadgeCount(for: FeedStore.unreadID, mode: .unread), 1)
        let changed = store.markAllAsRead(for: .list(FeedStore.allFeedsID))
        XCTAssertEqual(changed, [first.id, copy.id])
        XCTAssertEqual(store.feedBadgeCount(for: feedA.id, mode: .unread), 0)
        XCTAssertEqual(store.feedBadgeCount(for: feedB.id, mode: .unread), 0)
        XCTAssertEqual(store.badgeCount(for: .list(FeedStore.unreadID), mode: .unread), 0)

        // Undo restores both captured records.
        XCTAssertEqual(store.restoreArticlesToUnread(changed), changed)
    }
}
