import XCTest
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

final class ReaderMetadataCleanupTests: XCTestCase {
    func testInlineMetadataDoesNotTurnProseIntoAnAuthorOrDateRow() {
        for html in [
            "<p class='candidate'>The candidate announced a new plan</p>",
            "<p>We interviewed <a rel='author' href='/people/morgan'>Morgan Lee</a> about the results</p>",
            "<p>On <time datetime='2026-09-09'>September 9</time> the committee reached an agreement</p>"
        ] {
            let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://example.org/story"), heroURL: nil)
            XCTAssertFalse(result.isEmpty, html)
            for phrase in ["The candidate", "We interviewed", "the committee"] where html.contains(phrase) {
                XCTAssertTrue(result.contains(phrase), result)
            }
        }
    }

    func testCaptionsAndHeadingsEndTheMetadataPreamble() {
        for boundary in [
            "<h2>Morgan Lee</h2>",
            "<figure><img src='/photo.jpg'><figcaption>A meaningful caption</figcaption></figure>",
            "<blockquote>A quotation from the interview</blockquote>"
        ] {
            let html = boundary + "<p itemprop='author'>Morgan Lee</p><p>The article continues here.</p>"
            let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://example.org/story"), heroURL: nil, byline: "Morgan Lee")
            XCTAssertTrue(result.contains("<p>Morgan Lee</p>"), result)
        }
    }

    func testMetadataCleanupWorksAfterRemovingTheRepeatedHeadline() throws {
        let title = "A scientific discovery changes the field"
        let html = "<html><head><meta name='author' content='Morgan Lee'></head><body><article><h1>\(title)</h1><ul><li>Morgan Lee</li></ul><p>Researchers have published detailed measurements and described the experiments that led them to this important result. Their work builds on many years of independent research.</p></article></body></html>"
        let extracted = try ReaderExtractor().extract(from: html, baseURL: URL(string: "https://example.org/story"))
        XCTAssertFalse(extracted.contentHTML?.contains("Morgan Lee") == true, extracted.contentHTML ?? "")
        XCTAssertEqual(extracted.byline, "Morgan Lee")
    }

    func testRemovesLeadingSemanticMetadataAndItsKickerAcrossGenericMarkup() throws {
        let html = """
        <article>
          <p>In Brief</p>
          <div class="article-byline"><span itemprop="author">Morgan Lee</span></div>
          <time datetime="2026-09-09T12:00:00Z">September 9, 2026</time>
          <p>The company said its new service will be available worldwide this month.</p>
        </article>
        """
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://news.example/story"), heroURL: nil)
        XCTAssertFalse(result.contains("In Brief"), result)
        XCTAssertFalse(result.contains("Morgan Lee"), result)
        XCTAssertFalse(result.contains("September 9, 2026"), result)
        XCTAssertTrue(result.contains("available worldwide"), result)
    }

    func testUsesKnownBylineToRemoveOnlyMatchingLeadingUnmarkedList() {
        let html = "<ul><li>Wire Desk</li></ul><p>The investigation found records that had not previously been public.</p><ul><li>Alice Walker</li><li>Bob Stone</li></ul>"
        let withContext = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://news.example/story"), heroURL: nil, byline: "Wire Desk")
        XCTAssertFalse(withContext.contains("Wire Desk"), withContext)
        XCTAssertTrue(withContext.contains("Alice Walker"), withContext)

        let withoutContext = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://news.example/story"), heroURL: nil)
        XCTAssertTrue(withoutContext.contains("Wire Desk"), withoutContext)
    }

    func testRemovesESPNStyleOpeningAuthorProfileWithAvatarAndLongBioList() {
        let html = """
        <article>
          <div class="article-meta"><div class="byline-wrap"><ul class="authors byline-authors"><li class="single-author mugshot-shown">
            <div class="author-img"><img width="40" height="40" src="https://cdn.example/authors/jorge.jpg" alt=""></div>
            <div class="author has-bio">Jorge Castillo<span class="timestamp">Sep 9, 2026, 04:24 PM ET</span></div>
            <div class="author-overlay"><ul>Jorge Castillo covers baseball and has reported from New York for more than a decade.</ul></div>
          </li></ul></div></div>
          <p>NEW YORK -- The Yankees opened their homestand with a late rally.</p>
          <ul><li>The bullpen protected the lead in the ninth inning.</li></ul>
        </article>
        """

        let result = ReaderDocument.sanitizedBody(
            from: html,
            baseURL: URL(string: "https://news.example/story"),
            heroURL: nil,
            byline: "Jorge Castillo"
        )

        XCTAssertFalse(result.contains("covers baseball"), result)
        XCTAssertFalse(result.contains("authors/jorge.jpg"), result)
        XCTAssertTrue(result.contains("NEW YORK -- The Yankees"), result)
        XCTAssertTrue(result.contains("bullpen protected"), result)
    }

    func testRemovesSanitizedAuthorCardWhenReadabilityHasStrippedTheAuthorNameAndClasses() {
        // This is the structural shape retained by the cached ESPN readerHTML:
        // Readability removes the author node/classes but leaves its 40px
        // portrait and the nested biography list ahead of the dateline.
        let html = """
        <div id="readability-page-1" class="page"><div><div>
          <ul><li><p><img src="https://cdn.example/mug.png" alt="" width="40" height="40"></p>
            <div><ul>ESPN baseball reporter. Covered the Washington Wizards from 2014 to 2016 and the Washington Nationals from 2016 to 2018 for The Washington Post before covering Major League Baseball.</ul></div>
          </li></ul>
        </div>
        <p>NEW YORK -- The Yankees opened their homestand with a late rally.</p>
        <p>The bullpen protected the lead in the ninth inning.</p></div></div>
        """

        let result = ReaderDocument.sanitizedBody(
            from: html,
            baseURL: URL(string: "https://news.example/story"),
            heroURL: nil
        )

        XCTAssertFalse(result.contains("ESPN baseball reporter"), result)
        XCTAssertFalse(result.contains("mug.png"), result)
        XCTAssertTrue(result.contains("NEW YORK -- The Yankees"), result)
        XCTAssertTrue(result.contains("bullpen protected"), result)
    }

    func testRemovesAuthorCardThatFollowsACaptionedLeadVideo() throws {
        // Real shape from the cached ESPN readerHTML: the captioned lead
        // video ends the leading scan, and the author card comes after it.
        let html = """
        <div id="readability-page-1" class="page"><div class="iframe-video article-figure video"><div class="img-wrap"><picture><source srcset="https://cdn.example/v.jpg"></picture></div><figcaption><div class="caption-wrapper"><p><span class="headline">Ohtani returns from IL (0:28)</span></p></div></figcaption></div>
        <div class="article-body"><div class="article-meta"><ul class="authors byline-authors"><li class="single-author mugshot-shown"><p><img src="https://cdn.example/gonzalez.png" alt="" width="40" height="40"></p><div class="author-overlay"><ul>ESPN baseball reporter. Covered the L.A. Rams for ESPN from 2016 to 2018 and the L.A. Angels for MLB.com from 2012 to 2016.</ul></div></li></ul></div>
        <p>LOS ANGELES -- Dodgers' two-way star Shohei Ohtani called the past few days very productive and believes his swing is in a better place heading in.</p>
        <p>He singled in his first at-bat back from the injured list on Wednesday night.</p></div></div>
        """
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://www.espn.com/mlb/story"), heroURL: nil, title: "Ohtani", byline: nil)
        XCTAssertFalse(result.contains("baseball reporter"), result)
        XCTAssertFalse(result.contains("gonzalez.png"), result)
        XCTAssertTrue(result.contains("LOS ANGELES -- Dodgers"), result)
        XCTAssertTrue(result.contains("singled in his first"), result)
    }

    func testKeepsIllustratedListAfterLeadCaptionedFigure() {
        let html = """
        <div><figure><img src="https://cdn.example/lead.jpg"><figcaption>Lead photo caption</figcaption></figure>
        <ul><li><p><img src="https://cdn.example/icon.png" width="40" height="40"> Tip one: stretch before the run.</p></li><li>Tip two: hydrate.</li></ul>
        <p>The body of the article follows here with enough words to count as real prose for the early-card scan to stop on.</p></div>
        """
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://news.example/story"), heroURL: nil)
        XCTAssertTrue(result.contains("Tip one"), result)
        XCTAssertTrue(result.contains("Tip two"), result)
    }

    func testDoesNotRemoveARealNestedIllustratedListWithLeadText() {
        let html = """
        <article>
          <ul><li><p><img src="https://cdn.example/field.jpg" width="40" height="40"> A coach's tactical note.</p>
            <ul><li>The bullpen protected the lead in the ninth inning.</li></ul>
          </li></ul>
          <p>NEW YORK -- The Yankees opened their homestand with a late rally.</p>
        </article>
        """
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://news.example/story"), heroURL: nil)
        XCTAssertTrue(result.contains("coach's tactical note"), result)
        XCTAssertTrue(result.contains("bullpen protected"), result)
        XCTAssertTrue(result.contains("NEW YORK -- The Yankees"), result)
    }

    func testDoesNotRemovePortraitOnlyNestedListWithoutBiographyLanguage() {
        let html = """
        <article><ul><li><p><img src="https://cdn.example/recipe-icon.png" width="40" height="40"></p>
          <div><ul>Ingredients: three tomatoes, basil, and olive oil.</ul></div>
        </li></ul><p>The sauce should simmer for twenty minutes.</p></article>
        """
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://news.example/story"), heroURL: nil)
        XCTAssertTrue(result.contains("Ingredients: three tomatoes"), result)
        XCTAssertTrue(result.contains("simmer for twenty minutes"), result)
    }

    func testDoesNotRemoveARealOpeningListThatMentionsTheBylineWithoutProfileStructure() {
        let html = """
        <article>
          <ul><li>Jorge Castillo said the bullpen needs more time to settle.</li></ul>
          <p>NEW YORK -- The Yankees opened their homestand with a late rally.</p>
        </article>
        """
        let result = ReaderDocument.sanitizedBody(
            from: html,
            baseURL: URL(string: "https://news.example/story"),
            heroURL: nil,
            byline: "Jorge Castillo"
        )
        XCTAssertTrue(result.contains("bullpen needs more time"), result)
        XCTAssertTrue(result.contains("NEW YORK -- The Yankees"), result)
    }

    func testDoesNotRemoveAnOpeningArticleImageAndListThatMentionsTheByline() {
        let html = """
        <article>
          <img width="1200" height="800" src="https://cdn.example/game.jpg" alt="Ballpark">
          <ul><li>Jorge Castillo said the bullpen needs more time to settle.</li></ul>
          <p>NEW YORK -- The Yankees opened their homestand with a late rally.</p>
        </article>
        """
        let result = ReaderDocument.sanitizedBody(
            from: html,
            baseURL: URL(string: "https://news.example/story"),
            heroURL: nil,
            byline: "Jorge Castillo"
        )
        XCTAssertTrue(result.contains("bullpen needs more time"), result)
        XCTAssertTrue(result.contains("NEW YORK -- The Yankees"), result)
    }

    func testPreservesHeadingsPostedProseCaptionsAndFootnotes() {
        let html = """
        <h2>In Brief</h2>
        <p>Posted: a detailed account of the hearing follows.</p>
        <figure><img src="https://images.example/photo.jpg"><figcaption>September 9, 2026: workers prepare the launch site.</figcaption></figure>
        <p>The hearing continued into the afternoon.</p>
        <ol><li>September 9, 2026: archival source.</li></ol>
        """
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://news.example/story"), heroURL: nil)
        XCTAssertTrue(result.contains("In Brief"), result)
        XCTAssertTrue(result.contains("Posted: a detailed account"), result)
        XCTAssertTrue(result.contains("workers prepare the launch site"), result)
        XCTAssertTrue(result.contains("archival source"), result)
    }
}
