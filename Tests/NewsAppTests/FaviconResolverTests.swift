import XCTest
@testable import NewsApp

final class FaviconResolverTests: XCTestCase {
    private static let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
    private static let icoBytes = Data([0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x10, 0x10])

    /// Deterministic in-memory transport: URL string → (status, content type,
    /// body). Unlisted URLs behave like network failures.
    private struct StubResponse {
        var status: Int = 200
        var contentType: String? = "image/png"
        var body: Data = FaviconResolverTests.pngBytes
    }

    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [String] = []
        func record(_ url: String) {
            lock.lock(); defer { lock.unlock() }
            urls.append(url)
        }
        var requested: [String] {
            lock.lock(); defer { lock.unlock() }
            return urls
        }
    }

    private func makeResolver(_ responses: [String: StubResponse], log: RequestLog? = nil) -> FaviconResolver {
        FaviconResolver(dataLoader: { url in
            log?.record(url.absoluteString)
            guard let stub = responses[url.absoluteString] else { return nil }
            var headers: [String: String] = [:]
            if let contentType = stub.contentType { headers["Content-Type"] = contentType }
            let response = HTTPURLResponse(
                url: url,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            return (stub.body, response)
        })
    }

    private let site = URL(string: "https://example.com")!

    func testFeedDeclaredIconWinsWhenValid() async {
        let resolver = makeResolver([
            "https://example.com/feed-icon.png": StubResponse()
        ])
        let resolved = await resolver.resolveIconURL(
            feedIconURL: URL(string: "https://example.com/feed-icon.png"),
            siteURL: site
        )
        XCTAssertEqual(resolved?.absoluteString, "https://example.com/feed-icon.png")
    }

    func testDeadFeedIconFallsThroughToHTMLDeclaredIcon() async {
        let html = """
        <html><head>
          <link rel="apple-touch-icon" sizes="180x180" href="/touch-icon.png">
          <link rel="icon" sizes="32x32" href="/small-icon.png">
        </head><body></body></html>
        """
        let resolver = makeResolver([
            "https://example.com/feed-icon.png": StubResponse(status: 404),
            "https://example.com": StubResponse(contentType: "text/html", body: Data(html.utf8)),
            "https://example.com/touch-icon.png": StubResponse()
        ])
        let resolved = await resolver.resolveIconURL(
            feedIconURL: URL(string: "https://example.com/feed-icon.png"),
            siteURL: site
        )
        XCTAssertEqual(resolved?.absoluteString, "https://example.com/touch-icon.png")
    }

    func testFallsThroughToRootFaviconWhenHTMLHasNoIcons() async {
        let html = "<html><head><title>No icons here</title></head><body></body></html>"
        let resolver = makeResolver([
            "https://example.com": StubResponse(contentType: "text/html", body: Data(html.utf8)),
            "https://example.com/favicon.ico": StubResponse(contentType: "image/x-icon", body: Self.icoBytes)
        ])
        let resolved = await resolver.resolveIconURL(feedIconURL: nil, siteURL: site)
        XCTAssertEqual(resolved?.absoluteString, "https://example.com/favicon.ico")
    }

    func testFallsBackToFaviconServiceWhenEverythingFails() async {
        let resolver = makeResolver([:])
        let resolved = await resolver.resolveIconURL(feedIconURL: nil, siteURL: site)
        XCTAssertEqual(resolved, FaviconService.url(for: "example.com"))
    }

    func testReturnsNilWithNothingToWorkFrom() async {
        let resolver = makeResolver([:])
        let resolved = await resolver.resolveIconURL(feedIconURL: nil, siteURL: nil)
        XCTAssertNil(resolved)
    }

    func testHTMLErrorPageServedAs200IsNotAcceptedAsIcon() async {
        // Soft 404: the icon URL answers 200 with an HTML body.
        let notFoundPage = Data("<html><body>Not found</body></html>".utf8)
        let resolver = makeResolver([
            "https://example.com/feed-icon.png": StubResponse(contentType: "text/html", body: notFoundPage)
        ])
        let resolved = await resolver.resolveIconURL(
            feedIconURL: URL(string: "https://example.com/feed-icon.png"),
            siteURL: site
        )
        XCTAssertEqual(resolved, FaviconService.url(for: "example.com"))
    }

    func testOversizedIconIsRejected() async {
        let huge = Data(count: FaviconResolver.maxIconBytes + 1)
        let resolver = makeResolver([
            "https://example.com/feed-icon.png": StubResponse(body: huge)
        ])
        let resolved = await resolver.resolveIconURL(
            feedIconURL: URL(string: "https://example.com/feed-icon.png"),
            siteURL: site
        )
        XCTAssertEqual(resolved, FaviconService.url(for: "example.com"))
    }

    func testCascadeStopsAtFirstUsableCandidate() async {
        let log = RequestLog()
        let resolver = makeResolver([
            "https://example.com/feed-icon.png": StubResponse()
        ], log: log)
        _ = await resolver.resolveIconURL(
            feedIconURL: URL(string: "https://example.com/feed-icon.png"),
            siteURL: site
        )
        XCTAssertEqual(log.requested, ["https://example.com/feed-icon.png"])
    }

    func testIconLinkCandidateOrderingPrefersTouchIconsThenSize() {
        let html = """
        <html><head>
          <link rel="icon" sizes="16x16" href="/icon-16.png">
          <link rel="icon" sizes="32x32" href="/icon-32.png">
          <link rel="apple-touch-icon" href="/touch-default.png">
          <link rel="apple-touch-icon" sizes="180x180" href="/touch-180.png">
          <link rel="mask-icon" href="/mask.svg" color="#000">
          <link rel="stylesheet" href="/style.css">
        </head></html>
        """
        let candidates = FaviconResolver.iconLinkCandidates(inHTML: html, baseURL: site)
            .map(\.absoluteString)
        XCTAssertEqual(candidates, [
            "https://example.com/touch-180.png",
            "https://example.com/touch-default.png",
            "https://example.com/icon-32.png",
            "https://example.com/icon-16.png"
        ])
    }

    func testIconLinkCandidatesResolveRelativeHrefs() {
        let html = "<html><head><link rel=\"icon\" href=\"assets/icon.png\"></head></html>"
        let candidates = FaviconResolver.iconLinkCandidates(
            inHTML: html,
            baseURL: URL(string: "https://example.com/blog/index.html")!
        )
        XCTAssertEqual(candidates.map(\.absoluteString), ["https://example.com/blog/assets/icon.png"])
    }

    func testLooksLikeImageAcceptsMagicBytesDespiteGenericContentType() {
        XCTAssertTrue(FaviconResolver.looksLikeImage(data: Self.icoBytes, contentType: "application/octet-stream"))
        XCTAssertTrue(FaviconResolver.looksLikeImage(data: Self.pngBytes, contentType: nil))
        XCTAssertTrue(FaviconResolver.looksLikeImage(
            data: Data("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".utf8),
            contentType: nil
        ))
        XCTAssertFalse(FaviconResolver.looksLikeImage(data: Data("<html></html>".utf8), contentType: nil))
        XCTAssertFalse(FaviconResolver.looksLikeImage(data: Data(), contentType: nil))
    }
}
