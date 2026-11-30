import XCTest
import WebKit
@testable import NewsApp

@MainActor
final class ReaderLayoutIntegrationTests: XCTestCase {
    func testNativeHeaderDocumentsKeepTopInsetAcrossContentShapes() async throws {
        let theme = ReaderDocumentTheme(
            paper: "#202020", ink: "#eeeeee", headline: "white", secondary: "#aaaaaa",
            accent: "#3399ff", link: "#3399ff", hairline: "#444444", codeBackground: "#333333",
            stripe: "#292929", isDark: true, fontFamily: "Georgia, serif", fontFaces: "",
            bodyFontSize: 20, lineHeight: 1.5, horizontalPadding: 24, maxWidth: 720
        )
        let cases: [(String, ReaderDocumentHeader, String)] = [
            ("body", ReaderDocumentHeader(title: ""), "#body > p"),
            ("standfirst", ReaderDocumentHeader(title: "", standfirst: "A summary above the story."), ".standfirst"),
            ("hero", ReaderDocumentHeader(title: "", heroURL: URL(string: "https://example.invalid/photo.jpg")), ".hero")
        ]
        for width in [390.0, 1100.0] {
            for (name, header, selector) in cases {
                let configuration = WKWebViewConfiguration()
                configuration.defaultWebpagePreferences.allowsContentJavaScript = false
                let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 600), configuration: configuration)
                defer { webView.stopLoading() }
                let body = ReaderDocumentBody(html: "<p>The first paragraph needs room below the reader controls.</p><p>Further reporting continues here.</p>", status: .none)
                webView.loadHTMLString(ReaderDocument.page(header: header, body: body, theme: theme), baseURL: nil)
                let deadline = Date().addingTimeInterval(10)
                var top: Double?
                while Date() < deadline {
                    top = try? await webView.evaluateJavaScript("document.querySelector('\(selector)')?.getBoundingClientRect().top") as? Double
                    if top != nil { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertEqual(try XCTUnwrap(top), 24, accuracy: 0.5, "\(name) at width \(width)")
                let overflows = try await webView.evaluateJavaScript("document.documentElement.scrollWidth > window.innerWidth") as? Bool
                XCTAssertEqual(overflows, false, "\(name) should fit at width \(width)")
            }
        }
    }
}
