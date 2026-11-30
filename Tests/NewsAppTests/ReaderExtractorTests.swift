import XCTest
@testable import NewsApp

final class ReaderExtractorTests: XCTestCase {
    func testExtractSanitizesAllParagraphsInSingleDocumentPass() throws {
        let html = """
        <html>
          <head>
            <meta property="og:title" content="Example Story">
            <meta property="og:image" content="/hero.jpg">
          </head>
          <body>
            <article>
              <p>First <strong>important</strong> paragraph.<img src="tracking.gif" width="1" height="1"></p>
              <p aria-hidden="true">Hidden controls</p>
              <p>Second paragraph with <a href="/more">a link</a>.</p>
              <figure><img src="ad.jpg"></figure>
            </article>
          </body>
        </html>
        """

        let baseURL = try XCTUnwrap(URL(string: "https://example.com/story"))
        let result = try ReaderExtractor().extract(from: html, baseURL: baseURL)

        XCTAssertEqual(result.title, "Example Story")
        XCTAssertEqual(result.leadImageURL?.absoluteString, "https://example.com/hero.jpg")
        XCTAssertTrue(result.text.contains("First important paragraph."))
        XCTAssertTrue(result.text.contains("Second paragraph with a link."))
        XCTAssertFalse(result.text.contains("Hidden controls"))
        XCTAssertTrue(result.contentHTML?.contains("<strong>important</strong>") == true)
        XCTAssertTrue(result.contentHTML?.contains("<a href=\"/more\">a link</a>") == true)
        // Tracking pixels go; real figures stay (the reader document renders
        // them), so only the pixel is asserted absent.
        XCTAssertFalse(result.contentHTML?.contains("tracking.gif") == true)
    }

    func testOGImageDeclaredViaNameAttributeIsPickedUp() throws {
        // The widespread authoring mistake: og: tags declared with name=
        // instead of property=. Both the lightweight og:image lookup and the
        // full extraction must tolerate it.
        let html = """
        <html>
          <head>
            <meta name="og:title" content="Misauthored Story">
            <meta name="og:image" content="/images/lead.jpg">
          </head>
          <body>
            <article><p>Body text that is long enough to keep.</p></article>
          </body>
        </html>
        """

        let baseURL = try XCTUnwrap(URL(string: "https://example.com/story"))

        let imageURL = ReaderExtractor.extractOGImage(from: html, baseURL: baseURL)
        XCTAssertEqual(imageURL?.absoluteString, "https://example.com/images/lead.jpg")

        let result = try ReaderExtractor().extract(from: html, baseURL: baseURL)
        XCTAssertEqual(result.title, "Misauthored Story")
        XCTAssertEqual(result.leadImageURL?.absoluteString, "https://example.com/images/lead.jpg")
    }

    // KNOWN BUG 1: PBS NewsHour repeats the author link (a hyphenated +
    // unhyphenated anchor pair with identical text) and follows it with a
    // "Leave your feedback" button. Both are chrome, not story text.
    func testDropsDuplicatedBylineRunAndLeaveYourFeedback() throws {
        let html = """
        <html><head><meta property="og:title" content="Data center inflation"></head>
        <body><article>
          <section class="post__byline post__byline--side">
            <p class="post__byline-name">
              <a class="post__byline-name-unhyphenated" href="/author/x"><span>Christopher Rugaber, Associated Press</span></a>
              <a class="post__byline-name-hyphenated" href="/author/x">Christopher Rugaber, Associated Press</a>
            </p>
          </section>
          <button class="comments__btn comments__btn-feedback"><a href="/contact"><div><p>Leave your feedback</p></div></a></button>
          <p>WASHINGTON (AP) — American consumers are being hit with another high-cost headache.</p>
          <p>The gusher of investment in data centers has made memory chips more expensive.</p>
        </article></body></html>
        """
        let result = try ReaderExtractor().extract(from: html, baseURL: URL(string: "https://www.pbs.org/story"))
        XCTAssertTrue(result.text.contains("American consumers are being hit"))
        XCTAssertFalse(result.text.contains("Christopher Rugaber"))
        XCTAssertFalse(result.text.localizedCaseInsensitiveContains("Leave your feedback"))
    }

    // KNOWN BUG 2: reading-time / date chrome leaks in as orphaned body lines —
    // a bare date, a lone number, and "min read" on separate lines.
    func testDropsReadingTimeAndDateFragments() throws {
        let html = """
        <html><head><meta property="og:title" content="Ancient DNA"></head>
        <body><article>
          <p>July 14, 2026</p>
          <p>3</p>
          <p>min read</p>
          <p>Researchers extracted DNA from a 50,000-year-old tooth, a new study reports.</p>
          <p>The finding suggests DNA preservation is possible for tens of thousands of years.</p>
        </article></body></html>
        """
        let result = try ReaderExtractor().extract(from: html, baseURL: URL(string: "https://www.livescience.com/story"))
        XCTAssertTrue(result.text.contains("Researchers extracted DNA"))
        XCTAssertFalse(result.text.contains("July 14, 2026"))
        XCTAssertFalse(result.text.localizedCaseInsensitiveContains("min read"))
        // The lone "3" that labeled the reading time must not survive either.
        XCTAssertFalse(result.text.split(separator: "\n").contains("3"))
    }

    func testDropsStructuralJunkContainers() throws {
        // Author-bio card, newsletter box, related-links list, native-ad slot,
        // and share rail are all removed by selector before paragraph pickup.
        let html = """
        <html><head><meta property="og:title" content="Story"></head>
        <body><article>
          <div class="post__share-rail"><p>Share</p><p>Save</p></div>
          <p>The regulator signaled it is likely to intervene in the takeover.</p>
          <div class="wp-block-tc23-author-card"><p>Reporter, Venture</p><p>Jane Doe is a venture capital reporter at ExampleTech covering startups and funding.</p></div>
          <aside class="newsletter-signup"><p>Get our best stories delivered straight to your inbox.</p></aside>
          <section class="related-posts"><p>Another headline you might like</p></section>
          <div class="native-ad-slot"><p>This is the title for the native ad</p></div>
        </article></body></html>
        """
        let result = try ReaderExtractor().extract(from: html, baseURL: URL(string: "https://example.com/story"))
        XCTAssertTrue(result.text.contains("likely to intervene"))
        XCTAssertFalse(result.text.contains("venture capital reporter"))
        XCTAssertFalse(result.text.localizedCaseInsensitiveContains("delivered straight to your inbox"))
        XCTAssertFalse(result.text.localizedCaseInsensitiveContains("Another headline"))
        XCTAssertFalse(result.text.localizedCaseInsensitiveContains("native ad"))
        XCTAssertFalse(result.text.contains("Share"))
    }

    func testCollapsesConsecutiveDuplicateParagraphs() throws {
        // The Verge repeats the dek verbatim as the story's opening line.
        let html = """
        <html><head><meta property="og:title" content="Rival app stores"></head>
        <body><article>
          <p>Get ready for rival app stores inside of Google Play.</p>
          <p>Get ready for rival app stores inside of Google Play.</p>
          <p>Epic Games and Google have jointly withdrawn their settlement attempt.</p>
        </article></body></html>
        """
        let result = try ReaderExtractor().extract(from: html, baseURL: URL(string: "https://www.theverge.com/story"))
        let occurrences = result.text.components(separatedBy: "Get ready for rival app stores").count - 1
        XCTAssertEqual(occurrences, 1)
        XCTAssertTrue(result.text.contains("Epic Games and Google"))
    }

    func testTitleFallbackSkipsMastheadHeadingWithoutOGTitle() throws {
        let html = """
        <html>
          <head>
            <title>Daily Bugle - News</title>
          </head>
          <body>
            <header><h1>Daily Bugle</h1></header>
            <article>
              <h1>Mayor Announces New Bridge</h1>
              <p>Construction begins next spring.</p>
            </article>
          </body>
        </html>
        """

        let baseURL = try XCTUnwrap(URL(string: "https://example.com/story"))
        let result = try ReaderExtractor().extract(from: html, baseURL: baseURL)

        XCTAssertEqual(result.title, "Mayor Announces New Bridge")
        XCTAssertTrue(result.text.contains("Construction begins next spring."))
    }
}
