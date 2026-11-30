import XCTest
@testable import NewsApp

final class ReaderHTMLSanitizerTests: XCTestCase {
    func testRemovesInlineMediaAndObjectPlaceholders() {
        let html = """
        <p>Lead text <img src="https://example.com/image.jpg"> continues.\u{FFFC}</p>
        <figure>
          <picture><source srcset="image.webp"><img src="image.jpg"></picture>
          <figcaption>Image caption</figcaption>
        </figure>
        <object data="movie.swf"></object>
        <p>Body text remains.</p>
        """

        let sanitized = ReaderHTMLSanitizer.sanitizeFragment(html)

        XCTAssertTrue(sanitized.contains("Lead text"))
        XCTAssertTrue(sanitized.contains("Body text remains."))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("<img"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("<picture"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("<figure"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("<object"))
        XCTAssertFalse(sanitized.contains("\u{FFFC}"))
    }

    func testStringSanitizerRemovesObjectReplacementCharacter() {
        XCTAssertEqual("before\u{FFFC}after".sanitizingProblematicCharacters(), "beforeafter")
    }

    func testRemovesTrailingReadFullArticleAndCommentsParagraphs() {
        let html = """
        <p>The regulator signaled it is likely to intervene in the takeover.</p>
        <p><a href="https://example.com/story/">Read full article</a></p>
        <p><a href="https://example.com/story/#comments">Comments</a></p>
        """

        let sanitized = ReaderHTMLSanitizer.sanitizeFragment(html)

        XCTAssertTrue(sanitized.contains("likely to intervene"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("Read full article"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("Comments"))
    }

    func testRemovesAppearedFirstOnFooterParagraph() {
        let html = """
        <p>The agency exposed records belonging to a million people.</p>
        <p>The post <a href="https://example.org/article">A Government Agency Exposed Data</a> appeared first on <a href="https://example.org">Example Site</a>.</p>
        """

        let sanitized = ReaderHTMLSanitizer.sanitizeFragment(html)

        XCTAssertTrue(sanitized.contains("exposed records"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("appeared first on"))
    }

    func testRemovesFollowUsAndNewsletterPlugs() {
        let html = """
        <p>He said the situation created a hostile work environment.</p>
        <p><a href="https://social.example/acct"><strong>FOLLOW US ON X</strong></a></p>
        <p><strong><em>Want more of the best of late night? Sign up for the <a href="https://example.com/newsletters">Top Stories newsletter</a>.</em></strong></p>
        <p>In the letter, he described his concerns in detail.</p>
        """

        let sanitized = ReaderHTMLSanitizer.sanitizeFragment(html)

        XCTAssertTrue(sanitized.contains("hostile work environment"))
        XCTAssertTrue(sanitized.contains("described his concerns"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("FOLLOW US"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("Sign up for"))
    }

    func testRemovesInlineContinueReadingAnchorButKeepsParagraphText() {
        let html = """
        <p><strong>CABIN CHAOS</strong> — Midair scare as a passenger was restrained by the crew. <a href="https://example.com/us/story">Continue reading …</a></p>
        """

        let sanitized = ReaderHTMLSanitizer.sanitizeFragment(html)

        XCTAssertTrue(sanitized.contains("Midair scare"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("Continue reading"))
    }

    func testRemovesAuthorBioAndReadingTimeAndCreditBlocks() {
        let html = """
        <p>July 14, 2026</p>
        <p>3 min read</p>
        <p>Researchers extracted DNA from a 50,000-year-old tooth, a new study reports.</p>
        <p>Kristina Killgrove is a staff writer at Live Science with a focus on archaeology and paleoanthropology news.</p>
        <p>The clinic in San Francisco. (Jonathan Raa/NurPhoto via Getty Images)</p>
        <p>GET FOX BUSINESS ON THE GO BY CLICKING HERE</p>
        """

        let sanitized = ReaderHTMLSanitizer.sanitizeFragment(html)

        XCTAssertTrue(sanitized.contains("Researchers extracted DNA"))
        XCTAssertFalse(sanitized.contains("July 14, 2026"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("min read"))
        XCTAssertFalse(sanitized.contains("staff writer at Live Science"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("Getty Images"))
        XCTAssertFalse(sanitized.localizedCaseInsensitiveContains("CLICKING HERE"))
    }

    func testKeepsRealParagraphsMentioningBoilerplateWords() {
        let html = """
        <p>The post office announced new holiday hours on Monday.</p>
        <p>Millions sign up for the new service every month, the company said.</p>
        """

        let sanitized = ReaderHTMLSanitizer.sanitizeFragment(html)

        XCTAssertTrue(sanitized.contains("post office announced"))
        XCTAssertTrue(sanitized.contains("Millions sign up"))
    }
}
