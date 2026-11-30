import XCTest
@testable import NewsApp

final class SchemaOrgExtractorTests: XCTestCase {
    private let base = URL(string: "https://example.com")!

    private func html(wrapping jsonBlocks: String...) -> String {
        let scripts = jsonBlocks
            .map { "<script type=\"application/ld+json\">\($0)</script>" }
            .joined(separator: "\n")
        return "<html><head>\(scripts)</head><body></body></html>"
    }

    func testExtractsSingleNewsArticle() {
        let page = html(wrapping: """
        {
          "@context": "https://schema.org",
          "@type": "NewsArticle",
          "headline": "Senate Passes the Example Act",
          "url": "https://example.com/senate-example-act",
          "datePublished": "2026-05-11T15:45:12Z",
          "description": "Lawmakers voted on Monday.",
          "author": {"@type": "Person", "name": "Jane Doe"},
          "image": {"@type": "ImageObject", "url": "https://example.com/vote.jpg"}
        }
        """)

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.count, 1)
        XCTAssertEqual(articles.first?.title, "Senate Passes the Example Act")
        XCTAssertEqual(articles.first?.link.absoluteString, "https://example.com/senate-example-act")
        XCTAssertEqual(articles.first?.author, "Jane Doe")
        XCTAssertEqual(articles.first?.summary, "Lawmakers voted on Monday.")
        XCTAssertEqual(articles.first?.imageURL?.absoluteString, "https://example.com/vote.jpg")
        XCTAssertNotNil(articles.first?.publishedAt)
    }

    func testExtractsTopLevelArrayOfArticles() {
        let page = html(wrapping: """
        [
          {"@type": "BlogPosting", "headline": "First Post Today", "url": "/posts/1"},
          {"@type": "Article", "headline": "Second Post Today", "url": "/posts/2"}
        ]
        """)

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.map(\.title), ["First Post Today", "Second Post Today"])
        XCTAssertEqual(articles.map(\.link.absoluteString), [
            "https://example.com/posts/1",
            "https://example.com/posts/2"
        ])
    }

    func testExtractsArticlesFromGraphEnvelope() {
        let page = html(wrapping: """
        {
          "@context": "https://schema.org",
          "@graph": [
            {"@type": "Organization", "name": "Example News"},
            {"@type": "NewsArticle", "headline": "Graph Story One", "url": "https://example.com/g1"},
            {"@type": "NewsArticle", "headline": "Graph Story Two", "url": "https://example.com/g2"}
          ]
        }
        """)

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.map(\.title), ["Graph Story One", "Graph Story Two"])
    }

    func testExtractsItemListWithDirectAndNestedItems() {
        let page = html(wrapping: """
        {
          "@type": "ItemList",
          "itemListElement": [
            {"@type": "ListItem", "position": 1, "url": "https://example.com/l1", "name": "Listed Story One"},
            {"@type": "ListItem", "position": 2,
             "item": {"@type": "NewsArticle", "headline": "Listed Story Two", "url": "https://example.com/l2"}}
          ]
        }
        """)

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.map(\.title), ["Listed Story One", "Listed Story Two"])
    }

    func testExtractsCollectionPageMainEntityItemList() {
        let page = html(wrapping: """
        {
          "@type": "CollectionPage",
          "name": "Latest News",
          "mainEntity": {
            "@type": "ItemList",
            "itemListElement": [
              {"@type": "ListItem", "url": "/c1", "name": "Collection Story One"},
              {"@type": "ListItem", "url": "/c2", "name": "Collection Story Two"}
            ]
          }
        }
        """)

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.count, 2)
        XCTAssertEqual(articles.first?.link.absoluteString, "https://example.com/c1")
    }

    func testTypeArrayAndAuthorArrayAreHandled() {
        let page = html(wrapping: """
        {
          "@type": ["NewsArticle", "Article"],
          "headline": "Multi Type Story",
          "mainEntityOfPage": {"@type": "WebPage", "@id": "https://example.com/multi"},
          "author": [{"@type": "Person", "name": "First Author"}, {"@type": "Person", "name": "Second"}]
        }
        """)

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.count, 1)
        XCTAssertEqual(articles.first?.link.absoluteString, "https://example.com/multi")
        XCTAssertEqual(articles.first?.author, "First Author")
    }

    func testMalformedBlocksAreSkippedWithoutLosingValidOnes() {
        let page = html(
            wrapping: "{not json at all",
            "{\"@type\": \"NewsArticle\", \"headline\": \"Valid Story\", \"url\": \"https://example.com/ok\"}"
        )

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.map(\.title), ["Valid Story"])
    }

    func testDeduplicatesByURLAcrossBlocks() {
        let page = html(
            wrapping: "{\"@type\": \"NewsArticle\", \"headline\": \"Same Story\", \"url\": \"https://example.com/dup\"}",
            "{\"@type\": \"Article\", \"headline\": \"Same Story Again\", \"url\": \"https://example.com/dup\"}"
        )

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.count, 1)
    }

    func testIgnoresObjectsWithoutUsableURLOrTitle() {
        let page = html(wrapping: """
        [
          {"@type": "NewsArticle", "headline": "No URL Story"},
          {"@type": "NewsArticle", "url": "https://example.com/no-title"},
          {"@type": "NewsArticle", "headline": "Complete", "url": "https://example.com/full"}
        ]
        """)

        let articles = SchemaOrgExtractor.articles(inHTML: page, baseURL: base)
        XCTAssertEqual(articles.map(\.title), ["Complete"])
    }

    func testNonArticleTypesYieldNothing() {
        let page = html(wrapping: """
        {"@type": "Product", "name": "Widget", "url": "https://example.com/widget"}
        """)
        XCTAssertTrue(SchemaOrgExtractor.articles(inHTML: page, baseURL: base).isEmpty)
    }
}
