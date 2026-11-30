import Testing
import Foundation
@testable import NewsApp

struct SwiftSoupSafetyTests {
    /// Regression test for a SIGBUS crash: SwiftSoup's recursive node deinit
    /// overflowed the 512 KB stack of a cooperative-pool thread when a page
    /// with thousands of nested tags was released after og:image extraction.
    @Test func deeplyNestedHTMLDoesNotOverflowStack() async {
        let depth = 8_000
        var html = "<html><head><meta property=\"og:image\" content=\"https://example.com/i.png\"></head><body>"
        html += String(repeating: "<div>", count: depth)
        html += "hello"
        html += String(repeating: "</div>", count: depth)
        html += "</body></html>"
        let input = html

        // Run off the main thread so we exercise the small-stack path.
        let url = await Task.detached(priority: .userInitiated) {
            ReaderExtractor.extractOGImage(from: input, baseURL: nil)
        }.value
        #expect(url?.absoluteString == "https://example.com/i.png")
    }

    @Test func extractStillWorksOnNestedHTML() async throws {
        var html = "<html><head><title>T</title></head><body><article>"
        html += String(repeating: "<div>", count: 5_000)
        html += "<p>Body text here.</p>"
        html += String(repeating: "</div>", count: 5_000)
        html += "</article></body></html>"
        let input = html

        let content = try await Task.detached(priority: .userInitiated) {
            try ReaderExtractor().extract(from: input, baseURL: nil)
        }.value
        #expect(content.text.contains("Body text here."))
    }
}
