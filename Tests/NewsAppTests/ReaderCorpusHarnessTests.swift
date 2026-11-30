import XCTest
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

/// Offline regression harness for the reading pipeline, run against a corpus
/// of real article pages cached on disk. Skipped unless `READER_CORPUS_DIR`
/// is set, so it never touches the network or slows the normal suite.
///
/// Page mode (`READER_CORPUS_DIR` holds `manifest.jsonl` + `html/<id>.html`):
/// every page runs through the production tiers — `ReaderExtractor` and the
/// static Readability pass with its cleanup script — and each tier's markup
/// through `ReaderDocument.sanitizedBody`, exactly as the reader renders it.
///
/// Stored mode (`READER_STORED_MANIFEST`, one JSON object per line with
/// `id`, `path`, `title`, `author`, `imageURL`, `link`): already-extracted
/// payloads from an app container re-rendered through `sanitizedBody`.
///
/// Results land in `READER_CORPUS_OUT/<id>.json`; see scripts/ for the lint.
final class ReaderCorpusHarnessTests: XCTestCase {
    private struct Entry: Decodable {
        let id: String
        let url: String?
        let link: String?
        let path: String?
        let title: String?
        let author: String?
        let imageURL: String?
    }

    private func entries(at path: String) throws -> [Entry] {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
    }

    private func write(_ record: [String: Any], id: String, to outDir: String) throws {
        let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        try data.write(to: URL(fileURLWithPath: outDir).appendingPathComponent("\(id).json"))
    }

    private func rendered(_ html: String?, entry: Entry, base: URL?) -> [String: Any] {
        guard let html, !html.isEmpty else { return [:] }
        let hero = entry.imageURL.flatMap(URL.init(string:))
        let body = ReaderDocument.sanitizedBody(from: html, baseURL: base, heroURL: hero, title: entry.title, byline: entry.author)
        return ["final": body, "finalText": HTMLText.paragraphText(fromHTML: body)]
    }

    @MainActor
    func testCorpusPages() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["READER_CORPUS_DIR"], let outDir = env["READER_CORPUS_OUT"] else {
            throw XCTSkip("Set READER_CORPUS_DIR and READER_CORPUS_OUT to run the corpus harness")
        }
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let only = env["READER_CORPUS_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        let skipReadability = env["READER_CORPUS_NO_RB"] != nil
        for entry in try entries(at: dir + "/manifest.jsonl") {
            if let only, !only.contains(entry.id) { continue }
            let htmlPath = dir + "/html/\(entry.id).html"
            guard let data = FileManager.default.contents(atPath: htmlPath), data.count > 512,
                  let urlString = entry.url, let url = URL(string: urlString) else { continue }
            let html = HTMLDocumentDecoder.decode(data, declaredEncoding: nil)
            var record: [String: Any] = ["id": entry.id, "url": urlString, "title": entry.title ?? ""]
            let start = Date()
            if let tier1 = try? ReaderExtractor().extract(from: html, baseURL: url) {
                record["extractms"] = Int(Date().timeIntervalSince(start) * 1000)
                var t1: [String: Any] = ["text": tier1.text, "html": tier1.contentHTML ?? "", "title": tier1.title]
                t1.merge(rendered(tier1.contentHTML, entry: entry, base: url)) { $1 }
                record["t1"] = t1
            }
            record["t1ms"] = Int(Date().timeIntervalSince(start) * 1000)
            if !skipReadability {
                let rbStart = Date()
                let result = await HydratedPageLoader.shared.extractArticleDetailed(html: html, baseURL: url, timeout: 15)
                if let article = result.article {
                    var rb: [String: Any] = ["text": ReaderCleaner.clean(article.paragraphText), "html": article.contentHTML]
                    rb.merge(rendered(article.contentHTML, entry: entry, base: url)) { $1 }
                    record["rb"] = rb
                }
                record["rbms"] = Int(Date().timeIntervalSince(rbStart) * 1000)
            }
            // Live hydrated pass (network): opt-in, for pages whose static
            // HTML differs from what the web engine renders.
            if env["READER_CORPUS_LIVE"] != nil {
                let result = await HydratedPageLoader.shared.extractArticleDetailed(url: url, timeout: 20)
                if let article = result.article {
                    var live: [String: Any] = ["text": ReaderCleaner.clean(article.paragraphText), "html": article.contentHTML]
                    live.merge(rendered(article.contentHTML, entry: entry, base: url)) { $1 }
                    record["live"] = live
                }
            }
            try write(record, id: entry.id, to: outDir)
        }
    }

    func testCorpusStoredPayloads() throws {
        let env = ProcessInfo.processInfo.environment
        guard let manifest = env["READER_STORED_MANIFEST"], let outDir = env["READER_CORPUS_OUT"] else {
            throw XCTSkip("Set READER_STORED_MANIFEST and READER_CORPUS_OUT to run the stored-payload audit")
        }
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        for entry in try entries(at: manifest) {
            guard let path = entry.path, let data = FileManager.default.contents(atPath: path),
                  let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let base = entry.link.flatMap(URL.init(string:))
            var record: [String: Any] = ["id": entry.id, "url": entry.link ?? "", "title": entry.title ?? ""]
            let source = (payload["readerHTML"] as? String) ?? (payload["contentHTML"] as? String)
            record["source"] = payload["readerHTML"] != nil ? "readerHTML" : "contentHTML"
            var stored = rendered(source, entry: entry, base: base)
            stored["rawText"] = source.map { HTMLText.paragraphText(fromHTML: $0) } ?? ""
            record["stored"] = stored
            try write(record, id: entry.id, to: outDir)
        }
    }
}
