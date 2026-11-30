import Foundation
import WebKit

let urlsFile = CommandLine.arguments[1]
let outDir = CommandLine.arguments[2]
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let readability = try! String(contentsOf: repoRoot.appendingPathComponent("Sources/NewsApp/Resources/Readability.js"), encoding: .utf8)
let cleanup = try! String(contentsOfFile: CommandLine.arguments[3], encoding: .utf8)
let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

struct Row { let feed: String; let url: String }
let rows: [Row] = try! String(contentsOfFile: urlsFile, encoding: .utf8)
    .split(separator: "\n").compactMap { line in
        let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        return Row(feed: parts[0], url: parts[1])
    }

@MainActor
final class Navigator: NSObject, WKNavigationDelegate {
    var finished = false
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { finished = true }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { finished = true }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { finished = true }
}

func fetchHTML(_ url: URL) async -> String? {
    var request = URLRequest(url: url, timeoutInterval: 12)
    request.setValue(ua, forHTTPHeaderField: "User-Agent")
    request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          let http = response as? HTTPURLResponse, http.statusCode < 400 else { return nil }
    return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
}

@MainActor
func processAll() async {
    for (index, row) in rows.enumerated() {
        guard let url = URL(string: row.url) else { continue }
        let outPath = outDir + "/\(index).json"
        if FileManager.default.fileExists(atPath: outPath) { continue }
        var record: [String: Any] = ["feed": row.feed, "url": row.url]
        if let html = await fetchHTML(url) {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1080, height: 1920), configuration: config)
            webView.customUserAgent = ua
            let nav = Navigator()
            webView.navigationDelegate = nav
            webView.loadHTMLString(html, baseURL: url)
            let deadline = Date().addingTimeInterval(5)
            while !nav.finished, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(120))
            }
            try? await Task.sleep(for: .milliseconds(400))
            if let raw = try? await webView.callAsyncJavaScript(readability + "\n" + cleanup, contentWorld: .defaultClient),
               let dict = raw as? [String: Any] {
                record["content"] = dict["content"] as? String ?? ""
                record["textContent"] = dict["textContent"] as? String ?? ""
                record["title"] = dict["title"] as? String ?? ""
            } else {
                record["error"] = "no-article"
            }
            webView.stopLoading()
            webView.navigationDelegate = nil
        } else {
            record["error"] = "fetch-failed"
        }
        let data = try! JSONSerialization.data(withJSONObject: record)
        try? data.write(to: URL(fileURLWithPath: outPath))
        print("[\(index + 1)/\(rows.count)] \(row.feed)")
    }
    exit(0)
}

Task { @MainActor in await processAll() }
RunLoop.main.run()
