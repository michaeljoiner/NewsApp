import XCTest
@testable import NewsApp

final class StringHTMLTests: XCTestCase {

    // MARK: - decodingHTMLEntities

    func testDecodesCommonNamedEntities() {
        XCTAssertEqual("Fish &amp; Chips".decodingHTMLEntities(), "Fish & Chips")
        XCTAssertEqual("&lt;b&gt;bold&lt;/b&gt;".decodingHTMLEntities(), "<b>bold</b>")
        XCTAssertEqual("&ldquo;Quote&rdquo;&hellip;".decodingHTMLEntities(), "\u{201C}Quote\u{201D}…")
        XCTAssertEqual("caf&eacute;".decodingHTMLEntities(), "café")
    }

    func testDecodesNumericEntities() {
        XCTAssertEqual("&#123;".decodingHTMLEntities(), "{")
        XCTAssertEqual("&#x7B;".decodingHTMLEntities(), "{")
        XCTAssertEqual("&#X7b;".decodingHTMLEntities(), "{")
        XCTAssertEqual("A&#8212;B".decodingHTMLEntities(), "A—B")
        // Astral plane (max valid scalar territory)
        XCTAssertEqual("&#x1F600;".decodingHTMLEntities(), "😀")
    }

    func testLeavesUnknownAndMalformedReferencesIntact() {
        XCTAssertEqual("&unknown;".decodingHTMLEntities(), "&unknown;")
        XCTAssertEqual("AT&T".decodingHTMLEntities(), "AT&T")
        XCTAssertEqual("a & b".decodingHTMLEntities(), "a & b")
        XCTAssertEqual("&#;".decodingHTMLEntities(), "&#;")
        XCTAssertEqual("&#xZZ;".decodingHTMLEntities(), "&#xZZ;")
        // Invalid scalar (surrogate) stays as text
        XCTAssertEqual("&#xD800;".decodingHTMLEntities(), "&#xD800;")
        // Unterminated reference at end of string
        XCTAssertEqual("ends with &amp".decodingHTMLEntities(), "ends with &amp")
    }

    func testDecodesAdjacentAndRepeatedEntities() {
        XCTAssertEqual("&amp;&amp;&amp;".decodingHTMLEntities(), "&&&")
        XCTAssertEqual("&lt;&#65;&gt;".decodingHTMLEntities(), "<A>")
    }

    func testDoubleEncodedDecodesOneLevel() {
        // "&amp;lt;" is the entity for the literal text "&lt;" — a single
        // decode pass must not collapse it all the way to "<".
        XCTAssertEqual("&amp;lt;".decodingHTMLEntities(), "&lt;")
    }

    func testStringWithoutAmpersandIsUntouched() {
        let plain = "No entities here, just text."
        XCTAssertEqual(plain.decodingHTMLEntities(), plain)
    }

    // MARK: - sanitizingProblematicCharacters

    func testRemovesReplacementAndPlaceholderCharacters() {
        XCTAssertEqual("a\u{FFFD}b".sanitizingProblematicCharacters(), "ab")
        XCTAssertEqual("a\u{FFFC}b".sanitizingProblematicCharacters(), "ab")
        XCTAssertEqual("a\u{25CA}b".sanitizingProblematicCharacters(), "ab")
        // Private use area
        XCTAssertEqual("a\u{E000}b".sanitizingProblematicCharacters(), "ab")
        // Specials block
        XCTAssertEqual("a\u{FFF9}b".sanitizingProblematicCharacters(), "ab")
    }

    func testCollapsesSpaceRuns() {
        XCTAssertEqual("a  b".sanitizingProblematicCharacters(), "a b")
        XCTAssertEqual("a     b".sanitizingProblematicCharacters(), "a b")
        // A removed character between spaces must not leave a double space
        XCTAssertEqual("a \u{FFFD} b".sanitizingProblematicCharacters(), "a b")
    }

    func testPreservesNormalUnicode() {
        let text = "Héllo wörld — ünïcode ✓ 中文 🎉"
        XCTAssertEqual(text.sanitizingProblematicCharacters(), text)
    }

    // MARK: - strippingHTML round trip

    func testStrippingHTMLCombinesAllPasses() {
        let html = "<p>Fish &amp; Chips&nbsp;&mdash;&nbsp;the   best</p>"
        XCTAssertEqual(html.strippingHTML(), "Fish & Chips — the best")
    }
}
