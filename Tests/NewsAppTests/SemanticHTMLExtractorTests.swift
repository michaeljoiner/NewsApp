import XCTest
@testable import NewsApp

final class SemanticHTMLExtractorTests: XCTestCase {
    private let base = URL(string: "https://example.com")!

    func testDetectsArticleElements() throws {
        let html = """
        <html><body>
          <article>
            <h2><a href="/posts/first-story">First Story of the Day</a></h2>
            <time datetime="2026-05-11T09:00:00Z">May 11</time>
            <p>Summary of the first story.</p>
            <img src="/images/first.jpg">
          </article>
          <article>
            <h2><a href="/posts/second-story">Second Story Arrives</a></h2>
            <time datetime="2026-05-11T10:00:00Z">May 11</time>
          </article>
          <article>
            <h2><a href="/posts/third-story">Third Story Lands Here</a></h2>
          </article>
        </body></html>
        """

        let detection = try XCTUnwrap(SemanticHTMLExtractor.detect(inHTML: html, baseURL: base))
        XCTAssertEqual(detection.articleSelector, "article")
        XCTAssertEqual(detection.articles.count, 3)

        let first = detection.articles[0]
        XCTAssertEqual(first.title, "First Story of the Day")
        XCTAssertEqual(first.link.absoluteString, "https://example.com/posts/first-story")
        XCTAssertEqual(first.summary, "Summary of the first story.")
        XCTAssertEqual(first.imageURL?.absoluteString, "https://example.com/images/first.jpg")
        XCTAssertNotNil(first.publishedAt)
        XCTAssertNil(detection.articles[2].publishedAt)
    }

    func testDetectsRepeatingClassPatternWithoutArticleTags() throws {
        let html = """
        <html><body>
          <div class="header"><h1><a href="/">Example Blog</a></h1></div>
          <div class="post">
            <h3><a href="/blog/alpha-release">Alpha Release Announcement</a></h3>
          </div>
          <div class="post">
            <h3><a href="/blog/beta-release">Beta Release Announcement</a></h3>
          </div>
          <div class="post">
            <h3><a href="/blog/final-release">Final Release Announcement</a></h3>
          </div>
        </body></html>
        """

        let detection = try XCTUnwrap(SemanticHTMLExtractor.detect(inHTML: html, baseURL: base))
        XCTAssertEqual(detection.articleSelector, "div.post")
        XCTAssertEqual(detection.articles.count, 3)
        XCTAssertEqual(detection.articles.first?.title, "Alpha Release Announcement")
    }

    func testNavigationOnlyPageIsNotDetected() {
        let html = """
        <html><body>
          <nav>
            <h4><a href="/about">About</a></h4>
            <h4><a href="/contact">Contact</a></h4>
          </nav>
          <h1>Welcome to our site</h1>
          <p>We sell widgets.</p>
        </body></html>
        """
        XCTAssertNil(SemanticHTMLExtractor.detect(inHTML: html, baseURL: base))
    }

    func testTooFewRepeatingItemsIsNotDetected() {
        let html = """
        <html><body>
          <article><h2><a href="/one">The Only Real Story</a></h2></article>
          <article><h2><a href="/two">A Second Real Story</a></h2></article>
        </body></html>
        """
        XCTAssertNil(SemanticHTMLExtractor.detect(inHTML: html, baseURL: base))
    }

    func testDuplicateLinksCollapseToOneItem() throws {
        // Card layouts link the image and the headline to the same story.
        let html = """
        <html><body>
          <article>
            <a href="/story/one"><img src="/thumb1.jpg"></a>
            <h2><a href="/story/one">Story One Headline</a></h2>
          </article>
          <article><h2><a href="/story/two">Story Two Headline</a></h2></article>
          <article><h2><a href="/story/three">Story Three Headline</a></h2></article>
          <article><h2><a href="/story/one">Story One Headline</a></h2></article>
        </body></html>
        """

        let detection = try XCTUnwrap(SemanticHTMLExtractor.detect(inHTML: html, baseURL: base))
        XCTAssertEqual(detection.articles.count, 3)
        XCTAssertEqual(
            Set(detection.articles.map(\.link.absoluteString)).count,
            detection.articles.count
        )
    }

    func testAppliesStoredSelectorWithCustomFields() {
        let html = """
        <html><body>
          <li class="entry">
            <span class="headline">Custom Selector Story</span>
            <a class="permalink" href="/entries/9">link</a>
            <span class="when">2026-05-11</span>
          </li>
        </body></html>
        """

        let articles = SemanticHTMLExtractor.articles(
            matching: "li.entry",
            titleSelector: ".headline",
            linkSelector: "a.permalink",
            dateSelector: ".when",
            inHTML: html,
            baseURL: base
        )
        XCTAssertEqual(articles.count, 1)
        XCTAssertEqual(articles.first?.title, "Custom Selector Story")
        XCTAssertEqual(articles.first?.link.absoluteString, "https://example.com/entries/9")
        XCTAssertNotNil(articles.first?.publishedAt)
    }

    func testSkipsJavascriptAndFragmentLinks() {
        let html = """
        <html><body>
          <article><h2><a href="#section">Fragment Link Headline</a></h2></article>
          <article><h2><a href="javascript:void(0)">Script Link Headline</a></h2></article>
          <article><h2><a href="/real">Real Story Headline</a></h2></article>
        </body></html>
        """

        // Only one real link survives, below the detection threshold.
        XCTAssertNil(SemanticHTMLExtractor.detect(inHTML: html, baseURL: base))
        let applied = SemanticHTMLExtractor.articles(matching: "article", inHTML: html, baseURL: base)
        XCTAssertEqual(applied.map(\.link.absoluteString), ["https://example.com/real"])
    }

    func testExternalLinksAreKeptForAggregatorPages() throws {
        // Link-blog pages point off-site; those links are the stories.
        let html = """
        <html><body>
          <div class="headline"><h3><a href="https://other.example.org/a">Outside Story Alpha</a></h3></div>
          <div class="headline"><h3><a href="https://other.example.org/b">Outside Story Beta</a></h3></div>
          <div class="headline"><h3><a href="https://other.example.org/c">Outside Story Gamma</a></h3></div>
        </body></html>
        """

        let detection = try XCTUnwrap(SemanticHTMLExtractor.detect(inHTML: html, baseURL: base))
        XCTAssertEqual(detection.articles.count, 3)
        XCTAssertEqual(detection.articles.first?.link.host, "other.example.org")
    }
}
