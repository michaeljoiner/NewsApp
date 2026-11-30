import XCTest
@testable import NewsApp

final class OpenGraphExtractorTests: XCTestCase {
    private let base = URL(string: "https://example.com/story")!

    func testExtractsFullArticleMetadata() throws {
        let html = """
        <html><head>
          <meta property="og:type" content="article">
          <meta property="og:title" content="Markets Rally on Example News">
          <meta property="og:description" content="Stocks rose sharply.">
          <meta property="og:url" content="https://example.com/markets-rally">
          <meta property="og:image" content="/images/rally.jpg">
          <meta property="og:site_name" content="Example News">
          <meta property="article:published_time" content="2026-05-11T15:45:12Z">
          <meta property="article:author" content="Jane Doe">
        </head><body></body></html>
        """

        let meta = try XCTUnwrap(OpenGraphExtractor.metadata(inHTML: html, baseURL: base))
        XCTAssertTrue(meta.isArticle)
        XCTAssertEqual(meta.title, "Markets Rally on Example News")
        XCTAssertEqual(meta.description, "Stocks rose sharply.")
        XCTAssertEqual(meta.url?.absoluteString, "https://example.com/markets-rally")
        XCTAssertEqual(meta.imageURL?.absoluteString, "https://example.com/images/rally.jpg")
        XCTAssertEqual(meta.siteName, "Example News")
        XCTAssertEqual(meta.author, "Jane Doe")
        XCTAssertNotNil(meta.publishedAt)

        let article = try XCTUnwrap(OpenGraphExtractor.article(inHTML: html, baseURL: base))
        XCTAssertEqual(article.title, "Markets Rally on Example News")
        XCTAssertEqual(article.link.absoluteString, "https://example.com/markets-rally")
        XCTAssertNotNil(article.publishedAt)
    }

    func testWebsiteTypeYieldsMetadataButNoArticle() throws {
        let html = """
        <html><head>
          <meta property="og:type" content="website">
          <meta property="og:title" content="Example News Homepage">
          <meta property="og:site_name" content="Example News">
        </head><body></body></html>
        """

        let meta = try XCTUnwrap(OpenGraphExtractor.metadata(inHTML: html, baseURL: base))
        XCTAssertFalse(meta.isArticle)
        XCTAssertEqual(meta.siteName, "Example News")
        XCTAssertNil(OpenGraphExtractor.article(inHTML: html, baseURL: base))
    }

    func testToleratesNameAttributeVariant() throws {
        let html = """
        <html><head>
          <meta name="og:title" content="Name Variant Title">
          <meta name="og:type" content="article">
        </head><body></body></html>
        """

        let meta = try XCTUnwrap(OpenGraphExtractor.metadata(inHTML: html, baseURL: base))
        XCTAssertEqual(meta.title, "Name Variant Title")
        XCTAssertTrue(meta.isArticle)
    }

    func testFirstDeclarationOfARepeatedTagWins() throws {
        let html = """
        <html><head>
          <meta property="og:title" content="First Title">
          <meta property="og:title" content="Second Title">
        </head><body></body></html>
        """

        let meta = try XCTUnwrap(OpenGraphExtractor.metadata(inHTML: html, baseURL: base))
        XCTAssertEqual(meta.title, "First Title")
    }

    func testNoOpenGraphTagsReturnsNil() {
        let html = "<html><head><title>Plain page</title></head><body></body></html>"
        XCTAssertNil(OpenGraphExtractor.metadata(inHTML: html, baseURL: base))
    }

    func testArticleWithoutOGURLFallsBackToPageURL() throws {
        let html = """
        <html><head>
          <meta property="og:type" content="article">
          <meta property="og:title" content="No URL Declared">
        </head><body></body></html>
        """

        let article = try XCTUnwrap(OpenGraphExtractor.article(inHTML: html, baseURL: base))
        XCTAssertEqual(article.link, base)
    }
}
