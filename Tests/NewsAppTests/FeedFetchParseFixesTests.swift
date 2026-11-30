import XCTest
@testable import NewsApp

/// Malformed-feed recovery, parse fast paths, date shapes, and the refresh
/// merge/backoff policies.
final class FeedFetchParseFixesTests: XCTestCase {
    private let base = URL(string: "https://example.com/feed.xml")!

    private func parse(_ xml: String) throws -> FeedParseResult {
        try FeedParser().parse(data: Data(xml.utf8), url: base)
    }

    private func rss(_ items: String, prolog: String = "<?xml version=\"1.0\"?>") -> String {
        "\(prolog)<rss version=\"2.0\"><channel><title>Feed</title>\(items)</channel></rss>"
    }

    // MARK: - B1 malformed-feed recovery

    func testBareAmpersandIsRepaired() throws {
        let result = try parse(rss("""
        <item><title>Tom & Jerry</title><link>https://x.com/1?a=1&b=2</link></item>
        <item><title>ok</title><link>https://x.com/2</link></item>
        """))
        XCTAssertEqual(result.entries.map(\.title), ["Tom & Jerry", "ok"])
        XCTAssertEqual(result.entries.first?.link, "https://x.com/1?a=1&b=2")
    }

    func testHTMLNamedEntitiesAreRepaired() throws {
        let result = try parse(rss("<item><title>a&nbsp;b &mdash; it&rsquo;s</title><link>https://x.com/1</link></item>"))
        XCTAssertEqual(result.entries.count, 1)
        let title = try XCTUnwrap(result.entries.first?.title)
        XCTAssertTrue(title.contains("\u{2014}"), title)
        XCTAssertTrue(title.contains("it\u{2019}s"), title)
        XCTAssertFalse(title.contains("&"), title)
    }

    func testLeadingWhitespaceBeforePrologIsRepaired() throws {
        let result = try parse("\n\n  " + rss("<item><title>t</title><link>https://x.com/1</link></item>"))
        XCTAssertEqual(result.entries.map(\.title), ["t"])
        XCTAssertEqual(result.title, "Feed")
    }

    func testTruncatedBodyReturnsCompletedEntries() throws {
        let xml = "<?xml version=\"1.0\"?><rss><channel><title>A</title><item><title>t</title><link>https://x.com/1</link></item><item><title>t2"
        let result = try parse(xml)
        XCTAssertEqual(result.entries.map(\.title), ["t"])
    }

    func testForbiddenControlCharacterIsDropped() throws {
        let result = try parse(rss("<item><title>bad\u{0B}char</title><link>https://x.com/1</link></item>"))
        XCTAssertEqual(result.entries.map(\.title), ["badchar"])
    }

    func testUndeclaredLatin1IsTranscoded() throws {
        var data = Data("<?xml version=\"1.0\"?><rss><channel><title>A</title><item><title>caf".utf8)
        data.append(0xE9)
        data.append(Data("</title><link>https://x.com/1</link></item></channel></rss>".utf8))
        let result = try FeedParser().parse(data: data, url: base)
        XCTAssertEqual(result.entries.map(\.title), ["café"])
    }

    func testHTTPCharsetIsUsedForUndeclaredPayload() throws {
        // 0x80 is the euro sign in Windows-1252 but undefined in Latin-1.
        var data = Data("<rss><channel><title>A</title><item><title>".utf8)
        data.append(0x80)
        data.append(Data("5</title><link>https://x.com/1</link></item></channel></rss>".utf8))
        let result = try FeedParser().parse(data: data, url: base, textEncodingName: "windows-1252")
        XCTAssertEqual(result.entries.first?.title, "€5")
    }

    func testRepairLeavesCDATAAmpersandsAlone() throws {
        let repaired = try XCTUnwrap(FeedXMLRepair.repaired(Data("<a>x & y<![CDATA[ a & b &nbsp; ]]></a>".utf8)))
        XCTAssertEqual(String(decoding: repaired, as: UTF8.self), "<a>x &amp; y<![CDATA[ a & b &nbsp; ]]></a>")
    }

    func testRepairIsNilForWellFormedInput() {
        XCTAssertNil(FeedXMLRepair.repaired(Data("<a>x &amp; &#8217; &#x2014;</a>".utf8)))
    }

    func testNonFeedXMLStillThrows() {
        XCTAssertThrowsError(try parse("<?xml version=\"1.0\"?><html><body>nope</body></html>"))
    }

    // MARK: - P1 markup prefilter

    func testAbsoluteOnlyMarkupSkipsRewrite() {
        let html = "<p>Hi <a href=\"https://example.com/x\">x</a><img src='https://cdn.example.com/i.jpg' srcset=\"https://a.com/1.jpg 1x, https://a.com/2.jpg 2x\"><a href=\"#top\">t</a><a href=\"mailto:a@b.c\">m</a></p><b>unclosed"
        XCTAssertFalse(FeedMarkup.containsRelativeURLAttribute(html))
        XCTAssertEqual(FeedMarkup.resolvingURLs(in: html, baseURL: base), html)
    }

    func testRelativeMarkupStillResolves() {
        let html = "<p><a href=\"/story\">s</a><img data-src=\"img/a.jpg\"><img src=\"//cdn.example.com/b.jpg\"></p>"
        XCTAssertTrue(FeedMarkup.containsRelativeURLAttribute(html))
        let resolved = FeedMarkup.resolvingURLs(in: html, baseURL: base)
        XCTAssertTrue(resolved.contains("href=\"https://example.com/story\""), resolved)
        XCTAssertTrue(resolved.contains("data-src=\"https://example.com/img/a.jpg\""), resolved)
        XCTAssertTrue(resolved.contains("src=\"https://cdn.example.com/b.jpg\""), resolved)
    }

    func testRelativeSrcsetAndUppercaseAttributesAreDetected() {
        XCTAssertTrue(FeedMarkup.containsRelativeURLAttribute("<img srcset=\"https://a.com/1.jpg 1x, /2.jpg 2x\">"))
        XCTAssertTrue(FeedMarkup.containsRelativeURLAttribute("<A HREF=story.html>x</A>"))
    }

    func testContentEncodedWinsOverDescriptionAndIsResolved() throws {
        let result = try parse(rss("""
        <item xmlns:content="http://purl.org/rss/1.0/modules/content/"><title>t</title><link>https://x.com/1</link>
        <description><![CDATA[<p>short <a href="/d">d</a></p>]]></description>
        <content:encoded><![CDATA[<p>full <a href="/c">c</a></p>]]></content:encoded></item>
        """))
        let html = try XCTUnwrap(result.entries.first?.contentHTML)
        XCTAssertTrue(html.contains("https://example.com/c"), html)
        XCTAssertFalse(html.contains("short"), html)
        XCTAssertEqual(result.entries.first?.summary, "<p>short <a href=\"/d\">d</a></p>")
    }

    func testDescriptionOnlyBodyIsResolved() throws {
        let result = try parse(rss("<item><title>t</title><link>https://x.com/1</link><description><![CDATA[<img src=\"/i.jpg\">]]></description></item>"))
        XCTAssertTrue(result.entries.first?.contentHTML?.contains("https://example.com/i.jpg") ?? false)
    }

    // MARK: - P5 entry cap

    private func datedItems(_ count: Int, ascending: Bool) -> String {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return (0..<count).map { i in
            let offset = ascending ? Double(i) : Double(count - i)
            let date = formatter.string(from: start.addingTimeInterval(offset * 3600))
            return "<item><title>t\(i)</title><guid>g\(i)</guid><pubDate>\(date)</pubDate></item>"
        }.joined()
    }

    func testNewestFirstFeedStopsAtEntryCap() throws {
        let result = try parse(rss(datedItems(620, ascending: false)))
        XCTAssertEqual(result.entries.count, FeedParser.maxEntries)
        XCTAssertEqual(result.entries.first?.externalID, "g0")
    }

    func testOldestFirstFeedParsesToTheEnd() throws {
        let result = try parse(rss(datedItems(620, ascending: true)))
        XCTAssertEqual(result.entries.count, 620)
    }

    // MARK: - P9 dates

    func testDateShapes() {
        let parser = FeedDateParser()
        let expected = Date(timeIntervalSince1970: 1_749_528_000) // 2025-06-10T04:00:00Z
        for value in [
            "10 Jun 2025 04:00 +0000",
            "2025-06-10T04:00+00:00",
            "2025-06-10T04:00:00Z",
            "2025-06-10T04:00:00.000Z",
            "Tue, 10 Jun 2025 04:00:00 +0000",
            "Tue, 10 Jun 2025 04:00:00 GMT",
            "Tue, 10 Jun 2025 04:00 +0000",
            "10 Jun 2025 04:00:00 +0000",
            "2025-06-10 04:00:00 +0000",
            "Tue, 10 Jun 2025 00:00:00 -0400"
        ] {
            XCTAssertEqual(parser.parse(value), expected, value)
        }
        // "EST" is read as Eastern wall-clock time (DST-aware, see
        // FeedDateParser.regionalZones), so the literal -5 only holds in winter.
        XCTAssertEqual(parser.parse("Thu, 09 Jan 2025 23:00:00 EST"), Date(timeIntervalSince1970: 1_736_481_600)) // 2025-01-10T04:00:00Z
        XCTAssertEqual(parser.parse("Tue, 10 Jun 2025 00:00:00 EDT"), expected)
        XCTAssertNotNil(parser.parse("2025-06-10"))
        XCTAssertNil(parser.parse("garbage date"))
        XCTAssertNil(parser.parse(""))
    }

    // MARK: - P10 identity and JSON Feed images

    func testEntriesWithoutGuidOrLinkGetDistinctIDs() throws {
        let result = try parse(rss("""
        <item><title>Daily Briefing</title><pubDate>Tue, 10 Jun 2025 04:00:00 GMT</pubDate></item>
        <item><title>Daily Briefing</title><pubDate>Wed, 11 Jun 2025 04:00:00 GMT</pubDate></item>
        """))
        XCTAssertEqual(result.entries.count, 2)
        XCTAssertNotEqual(result.entries[0].externalID, result.entries[1].externalID)
        XCTAssertTrue(result.entries[0].externalID.hasPrefix("missing-id-"))
        // Stable across parses.
        XCTAssertEqual(try parse(rss("<item><title>Daily Briefing</title><pubDate>Tue, 10 Jun 2025 04:00:00 GMT</pubDate></item>")).entries.first?.externalID,
                       result.entries[0].externalID)
    }

    func testJSONFeedImagesResolveAgainstFeedURL() throws {
        let json = """
        {"version":"https://jsonfeed.org/version/1.1","title":"J","items":[
          {"id":"1","title":"a","image":"/img/a.jpg"},
          {"id":"2","title":"b","banner_image":"b.png"},
          {"id":"3","title":"c","image":"https://cdn.example.com/c.jpg"}]}
        """
        let result = try FeedParser().parse(data: Data(json.utf8), url: URL(string: "https://example.com/feeds/feed.json")!)
        XCTAssertEqual(result.entries.map(\.imageURL), [
            "https://example.com/img/a.jpg", "https://example.com/feeds/b.png", "https://cdn.example.com/c.jpg"
        ])
    }

    // MARK: - Merge policies (B2, B3, B4, P2)

    private let feed = Feed(name: "F", feedURL: URL(string: "https://news.example.com/rss")!,
                            siteURL: URL(string: "https://news.example.com/")!)

    func testMergeDoesNotDecodeParserTitlesAgain() {
        let entry = FeedEntry(externalID: "g1", title: "Use &amp; for ampersands", link: "https://news.example.com/a")
        let merged = FeedStore.mergeEntries(entries: [entry], existing: [], feed: feed)
        XCTAssertEqual(merged.articles.first?.title, "Use &amp; for ampersands")
    }

    func testMergeStillDecodesNonRSSTitles() {
        var gdelt = feed
        gdelt.sourceKind = .gdelt
        let entry = FeedEntry(externalID: "g1", title: "A &amp; B", link: "https://news.example.com/a")
        XCTAssertEqual(FeedStore.mergeEntries(entries: [entry], existing: [], feed: gdelt).articles.first?.title, "A & B")
    }

    func testRefreshKeepsRepairedTitle() {
        let repaired = Article(feedID: feed.id, externalID: "g1",
                               title: "Team wins the championship in overtime thriller",
                               link: URL(string: "https://news.example.com/a"))
        let entry = FeedEntry(externalID: "g1", title: "Team wins the championship in...", link: "https://news.example.com/a")
        let merged = FeedStore.mergeEntries(entries: [entry], existing: [repaired], feed: feed)
        XCTAssertEqual(merged.articles.first?.title, "Team wins the championship in overtime thriller")
        XCTAssertTrue(merged.isUnchanged)
    }

    func testRefreshStillAdoptsGenuineTitleEdits() {
        let old = Article(feedID: feed.id, externalID: "g1", title: "Old headline", link: URL(string: "https://news.example.com/a"))
        let entry = FeedEntry(externalID: "g1", title: "Corrected headline", link: "https://news.example.com/a")
        XCTAssertEqual(FeedStore.mergeEntries(entries: [entry], existing: [old], feed: feed).articles.first?.title, "Corrected headline")
    }

    func testGuidChangeFallsBackToUniqueLink() {
        let old = Article(feedID: feed.id, externalID: "old-guid", title: "Story", link: URL(string: "https://news.example.com/2025/story"))
        let entry = FeedEntry(externalID: "new-guid", title: "Story", link: "https://news.example.com/2025/story")
        let merged = FeedStore.mergeEntries(entries: [entry], existing: [old], feed: feed)
        XCTAssertEqual(merged.articles.count, 1)
        XCTAssertEqual(merged.articles.first?.id, old.id)
    }

    func testHomepageLinkNeverDedupes() {
        let old = Article(feedID: feed.id, externalID: "g1", title: "One", link: URL(string: "https://news.example.com/"))
        let entry = FeedEntry(externalID: "g2", title: "Two", link: "https://news.example.com/")
        XCTAssertEqual(FeedStore.mergeEntries(entries: [entry], existing: [old], feed: feed).articles.count, 2)
    }

    func testLinkSharedWithinBatchNeverDedupes() {
        let old = Article(feedID: feed.id, externalID: "g1", title: "One", link: URL(string: "https://news.example.com/live"))
        let entries = [
            FeedEntry(externalID: "g2", title: "Two", link: "https://news.example.com/live"),
            FeedEntry(externalID: "g3", title: "Three", link: "https://news.example.com/live")
        ]
        XCTAssertEqual(FeedStore.mergeEntries(entries: entries, existing: [old], feed: feed).articles.count, 3)
    }

    func testRemergeOfSameEntriesIsUnchanged() {
        let entries = [
            FeedEntry(externalID: "g1", title: "One", link: "https://news.example.com/1", publishedAt: Date(timeIntervalSince1970: 2)),
            FeedEntry(externalID: "g2", title: "Two", link: "https://news.example.com/2", publishedAt: Date(timeIntervalSince1970: 1))
        ]
        let first = FeedStore.mergeEntries(entries: entries, existing: [], feed: feed)
        XCTAssertFalse(first.isUnchanged)
        let second = FeedStore.mergeEntries(entries: entries, existing: first.articles, feed: feed)
        XCTAssertTrue(second.isUnchanged)
    }

    // MARK: - B6 backoff, model compatibility

    func testBackoffReachesCeilings() {
        XCTAssertEqual(FeedStore.fetchBackoffSeconds(failureCount: 1, lastFailureStatus: nil), 60)
        XCTAssertEqual(FeedStore.fetchBackoffSeconds(failureCount: 7, lastFailureStatus: 503), 3600)
        XCTAssertEqual(FeedStore.fetchBackoffSeconds(failureCount: 30, lastFailureStatus: nil), 3600)
        XCTAssertEqual(FeedStore.fetchBackoffSeconds(failureCount: 1, lastFailureStatus: 404), 6 * 3600)
        XCTAssertEqual(FeedStore.fetchBackoffSeconds(failureCount: 2, lastFailureStatus: 410), 12 * 3600)
        XCTAssertEqual(FeedStore.fetchBackoffSeconds(failureCount: 9, lastFailureStatus: 404), 24 * 3600)
    }

    func testFeedDecodesWithoutNewFieldsAndRoundTrips() throws {
        let legacy = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"F","feedURL":"https://x.com/rss"}"#
        let decoded = try JSONDecoder().decode(Feed.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.contentHash)
        XCTAssertNil(decoded.lastFailureStatus)
        var feed = decoded
        feed.contentHash = "abc"
        feed.lastFailureStatus = 404
        let again = try JSONDecoder().decode(Feed.self, from: JSONEncoder().encode(feed))
        XCTAssertEqual(again.contentHash, "abc")
        XCTAssertEqual(again.lastFailureStatus, 404)
    }

    func testUserAgentNamesPlatform() {
        #if os(iOS)
        XCTAssertTrue(FeedFetcher.userAgent.contains("(iOS;"))
        #else
        XCTAssertTrue(FeedFetcher.userAgent.contains("(macOS;"))
        #endif
    }
}
