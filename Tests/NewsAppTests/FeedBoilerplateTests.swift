import XCTest
@testable import NewsApp

/// Every input here is the shape of real junk observed in subscribed feeds —
/// truncation markers, self-promotion footers, CTA blocks, aggregator stubs.
final class FeedBoilerplateTests: XCTestCase {

    // MARK: - Trailing junk in summaries

    func testStripsTrailingContinueReading() {
        let summary = "The court struck down a lower court ruling that limited spending. Continue reading..."
        XCTAssertEqual(
            FeedBoilerplate.cleanSummaryText(summary),
            "The court struck down a lower court ruling that limited spending."
        )
    }

    func testReplacesExcerptMarkerWithEllipsis() {
        let summary = "The team finished the week with 24 gold medals and 64 total [...]"
        XCTAssertEqual(
            FeedBoilerplate.cleanSummaryText(summary),
            "The team finished the week with 24 gold medals and 64 total…"
        )
    }

    func testStripsReadMoreStackedWithExcerptMarker() {
        let summary = "The data shows that moms often take on more of the load. Read more […]"
        XCTAssertEqual(
            FeedBoilerplate.cleanSummaryText(summary),
            "The data shows that moms often take on more of the load."
        )
    }

    func testStripsReadMoreOfThisStoryFooter() {
        let summary = "From the second group, 10 are operated by Emirates, the agency said. \n \n Read more of this story at Slashdot."
        XCTAssertEqual(
            FeedBoilerplate.cleanSummaryText(summary),
            "From the second group, 10 are operated by Emirates, the agency said."
        )
    }

    func testStripsThePostAppearedFirstOnFooter() {
        let summary = "Three consistent topics are being raised when considering AI solutions... \n The post Achieving success with AI appeared first on The Official Microsoft Blog ."
        XCTAssertEqual(
            FeedBoilerplate.cleanSummaryText(summary),
            "Three consistent topics are being raised when considering AI solutions..."
        )
    }

    func testAggregatorStubSummaryBecomesNil() {
        let summary = "Article URL: https://example.com/story \n Comments URL: https://news.example.com/item?id=1 \n Points: 23 \n # Comments: 2"
        XCTAssertNil(FeedBoilerplate.cleanSummaryText(summary))
    }

    func testStripsAggregatorFooterFromSelfPostSummary() {
        let summary = "Happy to answer questions and take criticism. \n \n Comments URL: https://news.example.com/item?id=1 \n Points: 11 \n # Comments: 0"
        XCTAssertEqual(
            FeedBoilerplate.cleanSummaryText(summary),
            "Happy to answer questions and take criticism."
        )
    }

    func testRecognizesFollowAndSubscribeFooters() {
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Follow Fox News Digital’s sports coverage on X , and subscribe to the Fox News Sports Huddle newsletter ."))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("For more sports betting information and plays, follow David on X/Twitter: @futureprez2024"))
        XCTAssertFalse(FeedBoilerplate.isBoilerplateBlock("For more than 20 years, scientists have followed the colony's migration."))
        XCTAssertFalse(FeedBoilerplate.isBoilerplateBlock("Follow-up questions focused on the timeline of the deal."))
    }

    func testCleanSummaryStripsHTMLFirst() {
        let raw = "<p>A plain <b>summary</b> with markup.</p> <p>Continue reading...</p>"
        XCTAssertEqual(FeedBoilerplate.cleanSummary(raw), "A plain summary with markup.")
    }

    func testCleanSummaryDecodesDoubleEncodedEntities() {
        // Same double-decode pass titles get via cleanInlineText: the common
        // &amp;#8217; shape must come out as a real apostrophe.
        let raw = "<p>It&amp;#8217;s the publisher&amp;#8217;s fault.</p>"
        XCTAssertEqual(FeedBoilerplate.cleanSummary(raw), "It’s the publisher’s fault.")
    }

    // MARK: - Text that must survive untouched

    func testMidSentencePhrasesAreNotStripped() {
        // "submitted by" and "comments" appear in real prose; only the exact
        // junk shapes may be cut.
        let branches = "Gambling reform was among the top issues in motions submitted by branches to the conference."
        XCTAssertEqual(FeedBoilerplate.cleanSummaryText(branches), branches)

        let nato = "From Spain trade to Greenland threats: key points from the NATO comments"
        XCTAssertEqual(FeedBoilerplate.cleanSummaryText(nato), nato)
    }

    func testCleanBodyTextPassesThrough() {
        let text = "A complete sentence about the news. Another one with more detail."
        XCTAssertEqual(FeedBoilerplate.strippingTrailingJunk(from: text), text)
    }

    // MARK: - Block-level boilerplate

    func testRecognizesBoilerplateBlocks() {
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("The post Carbon Captured appeared first on ProPublica."))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Read full article"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Comments"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("FOLLOW US ON X"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("CLICK HERE TO GET THE APP"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Sign up for my FREE Report"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Want more of the best of late night? Sign up for the Top Stories newsletter."))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Copyright 2026 Example.com. All rights reserved."))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Read more of this story at Slashdot."))
    }

    func testRealSentencesAreNotBoilerplateBlocks() {
        XCTAssertFalse(FeedBoilerplate.isBoilerplateBlock("The post office announced new hours for the holiday season."))
        XCTAssertFalse(FeedBoilerplate.isBoilerplateBlock("Millions sign up for the new service every month, the company said."))
        XCTAssertFalse(FeedBoilerplate.isBoilerplateBlock("He described the comments as unhelpful."))
    }

    // MARK: - Junk shapes catalogued across the real feed mix

    func testRecognizesCorpusJunkBlocks() {
        // Recirculation / feedback / affiliate / donation / comment-gate lines.
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("READ MORE: Energy, water use and pollution of AI rival most countries"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Leave your feedback"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Get the world’s most fascinating discoveries delivered straight to your inbox."))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("When you purchase through links in our articles, we may earn a small commission."))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Support trusted journalism and civil dialogue."))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("You must confirm your public display name before commenting"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Topics"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("This is the title for the native ad"))
    }

    func testRecognizesAllCapsPromoInserts() {
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("GET FOX BUSINESS ON THE GO BY CLICKING HERE"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("IBM SENDS 'SHOCKWAVE' THROUGH TECH INDUSTRY WITH AI WARNING"))
        // Real prose that merely starts with an all-caps dateline survives.
        XCTAssertFalse(FeedBoilerplate.isBoilerplateBlock("WASHINGTON (AP) — American consumers are being hit with a headache."))
    }

    func testRecognizesPhotoCreditCaptions() {
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("Texas AG Ken Paxton announced the investigation. (Reuters)"))
        XCTAssertTrue(FeedBoilerplate.isBoilerplateBlock("LinkedIn's office in San Francisco. (Jonathan Raa/NurPhoto via Getty Images)"))
        // A sentence that merely mentions Getty without a trailing credit stays.
        XCTAssertFalse(FeedBoilerplate.isBoilerplateBlock("The Getty museum reopened to the public on Tuesday afternoon."))
    }

    func testRecognizesReadingTimeAndDateLines() {
        XCTAssertTrue(FeedBoilerplate.isReadingTimeLine("3 min read"))
        XCTAssertTrue(FeedBoilerplate.isReadingTimeLine("min read"))
        XCTAssertFalse(FeedBoilerplate.isReadingTimeLine("It was a good read, minus a few flaws."))
        XCTAssertTrue(FeedBoilerplate.isBareDateLine("July 14, 2026"))
        XCTAssertTrue(FeedBoilerplate.isBareDateLine("14 July 2026"))
        XCTAssertFalse(FeedBoilerplate.isBareDateLine("On July 14, 2026 the court issued its ruling."))
    }

    func testRecognizesStaffAuthorBioBoxes() {
        XCTAssertTrue(FeedBoilerplate.isAuthorBioBlock("Kristina Killgrove is a staff writer at Live Science with a focus on archaeology and paleoanthropology news."))
        XCTAssertTrue(FeedBoilerplate.isAuthorBioBlock("Marina Temkin is a venture capital and startups reporter at TechCrunch."))
        // Not a bio: a plain narrative sentence about a person.
        XCTAssertFalse(FeedBoilerplate.isAuthorBioBlock("Barack Obama is the former president who spoke at the rally on Tuesday."))
    }

    // MARK: - Placeholder values and bylines

    func testPlaceholderSummariesBecomeEmpty() {
        for raw in ["null", " NULL ", "undefined", "None", "n/a", "(null)"] {
            XCTAssertNil(FeedBoilerplate.cleanSummary(raw), raw)
            XCTAssertNil(FeedBoilerplate.cleanSummaryText(raw), raw)
        }
        XCTAssertEqual(FeedBoilerplate.cleanSummary("Null results in the trial"), "Null results in the trial")
    }

    func testParserDropsCDATANullDescription() throws {
        let xml = """
        <?xml version="1.0"?><rss version="2.0"><channel><title>T</title>
        <item><title>Game recap</title><link>https://example.com/a</link>
        <description><![CDATA[null]]></description></item></channel></rss>
        """
        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)
        XCTAssertNil(FeedBoilerplate.cleanSummary(result.entries[0].summary))
        XCTAssertNil(result.entries[0].contentHTML)
    }

    func testAuthorDisplayNames() {
        XCTAssertEqual(FeedBoilerplate.cleanAuthor("staff@engadget.com (Jackson Chen)"), "Jackson Chen")
        XCTAssertEqual(FeedBoilerplate.cleanAuthor("Jackson Chen <staff@engadget.com>"), "Jackson Chen")
        XCTAssertNil(FeedBoilerplate.cleanAuthor("jane@x.com"))
        XCTAssertNil(FeedBoilerplate.cleanAuthor("null"))
        XCTAssertNil(FeedBoilerplate.cleanAuthor("  "))
        XCTAssertEqual(FeedBoilerplate.cleanAuthor("Jane Doe"), "Jane Doe")
    }

    func testWhitespaceRunsCollapse() throws {
        XCTAssertEqual(FeedXMLParserDelegate.cleanInlineText(" The dawn of the age of the  exoskeleton\u{00A0} "),
                       "The dawn of the age of the exoskeleton")
        XCTAssertEqual(FeedBoilerplate.cleanSummaryText("One  two\n\nthree\u{00A0}four"), "One two three four")
        let xml = """
        <?xml version="1.0"?><rss version="2.0"><channel><title>T</title>
        <item><title>The dawn of the age of the  exoskeleton</title><link>https://example.com/a</link></item></channel></rss>
        """
        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)
        XCTAssertEqual(result.entries[0].title, "The dawn of the age of the exoskeleton")
    }
}
