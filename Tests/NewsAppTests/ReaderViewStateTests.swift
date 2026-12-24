#if os(macOS)
import XCTest
@testable import NewsApp

/// The value types behind the reader's per-story view state. Switching
/// stories races with async work started for the previous one.
final class ReaderViewStateTests: XCTestCase {
    private let first = UUID()
    private let second = UUID()

    // MARK: - Document markup

    func testMarkupIsOnlyServedToItsOwnStory() {
        var slot = ReaderDocumentSlot()
        slot.finish(slot.begin(), articleID: first, html: "<p>first</p>")
        XCTAssertEqual(slot.html(for: first), "<p>first</p>")
        XCTAssertEqual(slot.html(for: second), "")
    }

    func testLateMarkupFromThePreviousStoryIsDropped() {
        var slot = ReaderDocumentSlot()
        let stale = slot.begin()
        let current = slot.begin()
        slot.finish(current, articleID: second, html: "<p>second</p>")
        slot.finish(stale, articleID: first, html: "<p>first</p>")
        XCTAssertEqual(slot.html(for: second), "<p>second</p>")
        XCTAssertEqual(slot.html(for: first), "")
    }

    func testClearingAbandonsARunningRequest() {
        var slot = ReaderDocumentSlot()
        let stale = slot.begin()
        slot.clear()
        slot.finish(stale, articleID: first, html: "<p>first</p>")
        XCTAssertEqual(slot.html(for: first), "")
    }

    func testUpgradingAStoryKeepsItsMarkupUntilTheNewOneLands() {
        var slot = ReaderDocumentSlot()
        slot.finish(slot.begin(), articleID: first, html: "teaser")
        let upgrade = slot.begin()
        XCTAssertEqual(slot.html(for: first), "teaser")
        slot.finish(upgrade, articleID: first, html: "full")
        XCTAssertEqual(slot.html(for: first), "full")
    }

    func testFallbackTextChangeRebuildsTheDocument() {
        var article = Article(feedID: UUID(), externalID: "a", title: "Story")
        article.summary = "Old summary"
        let html = "<script>x</script>"
        let summaryOnly = ReaderDocumentTaskID(article: article, content: nil, html: html)
        article.summary = "New summary"
        XCTAssertNotEqual(summaryOnly, ReaderDocumentTaskID(article: article, content: nil, html: html))

        var content = ArticleContent()
        content.contentText = "Old text"
        let before = ReaderDocumentTaskID(article: article, content: content, html: html)
        XCTAssertEqual(before, ReaderDocumentTaskID(article: article, content: content, html: html))
        content.contentText = "New text"
        XCTAssertNotEqual(before, ReaderDocumentTaskID(article: article, content: content, html: html))
    }

    // MARK: - Dwell

    func testMovingBetweenReadableStoriesTimesBoth() {
        var dwell = ReaderDwellTimer()
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertNil(dwell.update(articleID: first, eligible: true, now: start))
        XCTAssertEqual(dwell.update(articleID: second, eligible: true, now: start.addingTimeInterval(10)),
                       .init(articleID: first, seconds: 10))
        XCTAssertEqual(dwell.stop(now: start.addingTimeInterval(17)),
                       .init(articleID: second, seconds: 7))
        XCTAssertNil(dwell.stop(now: start.addingTimeInterval(20)))
    }

    func testRepeatedUpdatesKeepTheOriginalStart() {
        var dwell = ReaderDwellTimer()
        let start = Date(timeIntervalSince1970: 1_000)
        _ = dwell.update(articleID: first, eligible: true, now: start)
        XCTAssertNil(dwell.update(articleID: first, eligible: true, now: start.addingTimeInterval(4)))
        XCTAssertEqual(dwell.update(articleID: first, eligible: false, now: start.addingTimeInterval(9)),
                       .init(articleID: first, seconds: 9))
        XCTAssertNil(dwell.update(articleID: second, eligible: false, now: start.addingTimeInterval(12)))
    }

    // MARK: - Full-story pipeline

    func testACancelledRunCannotEndTheNextStorysRun() {
        var pipeline = ReaderPipelineRun()
        let cancelled = pipeline.begin(running: true)
        let current = pipeline.begin(running: true)
        pipeline.end(cancelled, outcome: .offline)
        XCTAssertTrue(pipeline.isRunning)
        XCTAssertNil(pipeline.outcome)
        pipeline.end(current, outcome: .summaryOnly)
        XCTAssertFalse(pipeline.isRunning)
        XCTAssertEqual(pipeline.outcome, .summaryOnly)
        pipeline.begin(running: false)
        XCTAssertNil(pipeline.outcome)
    }

    // MARK: - Derived text caches

    func testSameLengthEditInvalidatesDerivedText() {
        let article = Article(feedID: UUID(), externalID: "a", title: "Score")
        var content = ArticleContent()
        content.contentText = "Final score 2-1"
        let before = DerivedContentKey(article: article, content: content)
        XCTAssertEqual(before, DerivedContentKey(article: article, content: content))
        content.contentText = "Final score 3-1"
        XCTAssertNotEqual(before, DerivedContentKey(article: article, content: content))
    }

    func testReadingTimeFollowsTheText() {
        let cache = ReadingTimeCache()
        let long = Array(repeating: "word", count: 1_000).joined(separator: " ")
        XCTAssertEqual(cache.minutes(for: long), 5)
        XCTAssertEqual(cache.minutes(for: long), 5)
        XCTAssertEqual(cache.minutes(for: "one two"), 1)
        XCTAssertNil(cache.minutes(for: " \n "))
        XCTAssertNil(cache.minutes(for: ""))
    }
}
#endif
