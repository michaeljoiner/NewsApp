import XCTest
@testable import NewsApp

final class ReadingEngagementStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func feed(_ host: String, category: String = "News") -> Feed {
        Feed(name: host, feedURL: URL(string: "https://\(host)/feed")!, categories: [category])
    }

    private func article(_ feed: Feed, title: String, hoursOld: Double,
                         read: Bool = false) -> Article {
        Article(feedID: feed.id, externalID: UUID().uuidString, title: title,
                publishedAt: now.addingTimeInterval(-hoursOld * 3600), isRead: read)
    }

    func testRecencyAndUnreadRemainDominantOverAffinity() {
        let liked = feed("liked.example")
        let fresh = feed("fresh.example")
        var profile = ReadingPreferenceProfile(updatedAt: now)
        profile.sourceWeights["liked.example"] = 10_000
        let oldLiked = article(liked, title: "Old favorite source", hoursOld: 96, read: true)
        let freshUnread = article(fresh, title: "Fresh report", hoursOld: 1)

        let ranked = PersonalizedArticleRanker(profile: profile, now: now).rank(
            [oldLiked, freshUnread], feedsByID: [liked.id: liked, fresh.id: fresh]
        )

        XCTAssertEqual(ranked.first?.id, freshUnread.id)
    }

    func testDiversityPreventsOneSourceOwningTheOpeningSlots() {
        let first = feed("one.example")
        let second = feed("two.example")
        let a = article(first, title: "First", hoursOld: 1)
        let b = article(first, title: "Second", hoursOld: 1.1)
        let c = article(second, title: "Another source", hoursOld: 1.2)

        let ranked = PersonalizedArticleRanker(
            profile: ReadingPreferenceProfile(updatedAt: now), now: now
        ).rank([a, b, c], feedsByID: [first.id: first, second.id: second])

        XCTAssertEqual(Array(ranked.prefix(2).map(\.feedID)), [first.id, second.id])
    }

    func testMeaningfulDwellCanLiftAnOtherwiseCloseSource() {
        let liked = feed("liked.example")
        let other = feed("other.example")
        var profile = ReadingPreferenceProfile(updatedAt: now)
        profile.add(2, features: ReadingEngagementStore.features(
            article: article(liked, title: "Earlier interest", hoursOld: 2), feed: liked
        ))
        let likedStory = article(liked, title: "Related follow up", hoursOld: 1.1)
        let otherStory = article(other, title: "Other report", hoursOld: 1)

        let ranked = PersonalizedArticleRanker(profile: profile, now: now).rank(
            [otherStory, likedStory], feedsByID: [liked.id: liked, other.id: other]
        )
        XCTAssertEqual(ranked.first?.id, likedStory.id)
    }

    func testCurrentBookmarkAffinityDisappearsWhenArticleIsUnstarred() {
        let liked = feed("liked.example")
        let other = feed("other.example")
        var bookmark = article(liked, title: "Saved", hoursOld: 10, read: true)
        bookmark.isStarred = true
        let likedCandidate = article(liked, title: "Follow up", hoursOld: 1.1)
        let otherCandidate = article(other, title: "Other", hoursOld: 1)
        let ranker = PersonalizedArticleRanker(profile: .init(updatedAt: now), now: now)
        let feeds = [liked.id: liked, other.id: other]
        XCTAssertEqual(ranker.rank([otherCandidate, likedCandidate, bookmark], feedsByID: feeds).first?.id,
                       likedCandidate.id)
        bookmark.isStarred = false
        XCTAssertEqual(ranker.rank([otherCandidate, likedCandidate, bookmark], feedsByID: feeds).first?.id,
                       otherCandidate.id)
    }

    func testPreferenceWeightsDecayByHalfOverNinetyDays() {
        var profile = ReadingPreferenceProfile(
            sourceWeights: ["source": 8], updatedAt: now
        )
        profile.decay(to: now.addingTimeInterval(ReadingPreferenceProfile.halfLife))
        XCTAssertEqual(profile.sourceWeights["source", default: 0], 4, accuracy: 0.0001)
    }

    func testProfilePrunesAndCapsLearnedFeatures() {
        var profile = ReadingPreferenceProfile(updatedAt: now)
        for index in 0..<250 {
            let features = ReadingPreferenceProfile.Features(
                source: "source-\(index)", categories: ["category-\(index)"], terms: ["term-\(index)"]
            )
            profile.add(100, features: features)
        }
        XCTAssertEqual(profile.sourceWeights.count, 200)
        XCTAssertEqual(profile.categoryWeights.count, 100)
        XCTAssertTrue(profile.sourceWeights.values.allSatisfy { abs($0) <= 12 })
    }

    @MainActor
    func testDisabledPersonalizationDoesNotLearn() {
        let suite = "ReadingEngagementStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: ReadingEngagementStore.enabledKey)
        let store = ReadingEngagementStore(defaults: defaults)
        let source = feed("private.example")
        store.recordRead(
            article: article(source, title: "Private session", hoursOld: 1),
            feed: source,
            activeSeconds: 120,
            at: now
        )
        XCTAssertTrue(store.snapshot.sourceWeights.isEmpty)
        XCTAssertEqual(store.revision, 0)
    }

    @MainActor
    func testQuickPeekDoesNotLearnAndResetSurvivesReload() {
        let suite = "ReadingEngagementStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = feed("private.example")
        let story = article(source, title: "Private session", hoursOld: 1)
        let store = ReadingEngagementStore(defaults: defaults)
        store.recordRead(article: story, feed: source, activeSeconds: 4, at: now)
        XCTAssertTrue(store.snapshot.sourceWeights.isEmpty)
        store.recordRead(article: story, feed: source, activeSeconds: 60, at: now)
        XCTAssertFalse(store.snapshot.sourceWeights.isEmpty)
        store.reset()
        XCTAssertTrue(ReadingEngagementStore(defaults: defaults).snapshot.sourceWeights.isEmpty)
    }
}
