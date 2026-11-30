import Foundation
import CoreFoundation

/// The Safari User-Agent strings every HTML fetch in the app presents.
/// Shared so a Safari version bump happens in one place; the fetch paths
/// themselves stay separate because their Accept headers, size caps, and
/// status checks differ deliberately.
enum BrowserUserAgent {
    static let desktop = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    static let mobile = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
}

struct FetchedDocument: Sendable {
    let text: String
    let mimeType: String?
    var responseURL: URL? = nil
}

/// One coalescing fetch path for article HTML. Cards image discovery and reader
/// extraction frequently ask for the same page at the same time; sharing the
/// in-flight task prevents duplicate downloads and keeps a short-lived document
/// cache so a hover/prewarm followed by a click is effectively free.
actor ArticleDocumentLoader {
    static let shared = ArticleDocumentLoader()

    /// Keep the loader's cache behavior while giving article fetches a real
    /// upper bound. `URLSession.shared` uses a very long resource timeout;
    /// its request timeout only limits periods of inactivity, so a publisher
    /// that drips bytes can otherwise hold the reader open indefinitely.
    private let session: URLSession

    private struct CachedDocument {
        let document: FetchedDocument
        let storedAt: Date
    }

    private var inFlight: [URL: Task<FetchedDocument, Error>] = [:]
    private var cache: [URL: CachedDocument] = [:]
    private var cacheOrder: [URL] = []
    private var cacheBytes = 0

    /// An article page's body doesn't change; 30 minutes covers the real
    /// pattern (prewarm → open → escalate → maybe reopen) where the old
    /// 2-minute lifetime forced a re-download between a prewarm and a
    /// later tap. The entry cap bounds memory, not freshness.
    private let cacheLifetime: TimeInterval = 30 * 60
    private let cacheLimit = 16
    /// Pages are held as Swift strings; 16 × 3 MB was a 48 MB worst case.
    private let cacheByteLimit = 12 * 1024 * 1024

    init(session: URLSession? = nil) {
        self.session = session ?? Self.makeSession()
    }

    func document(for url: URL, priority: TaskPriority = .userInitiated) async throws -> FetchedDocument {
        if let cached = cache[url], Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            touch(url)
            return cached.document
        }
        evict(url)

        if let task = inFlight[url] {
            return try await task.value
        }

        let session = self.session
        // A tap is waiting on this one: fail over to the next tier after
        // 10 s of silence rather than holding the reader for the full 20.
        let idleTimeout: TimeInterval = priority >= .userInitiated ? 10 : 20
        let task = Task.detached(priority: priority) {
            try await Self.fetch(url, session: session, timeout: idleTimeout)
        }
        inFlight[url] = task

        do {
            let document = try await task.value
            inFlight[url] = nil
            insert(document, for: url)
            return document
        } catch {
            inFlight[url] = nil
            throw error
        }
    }

    func clearCache() {
        cache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
        cacheBytes = 0
    }

    private func insert(_ document: FetchedDocument, for url: URL) {
        evict(url)
        cache[url] = CachedDocument(document: document, storedAt: Date())
        cacheBytes += document.text.utf8.count
        touch(url)
        while cacheOrder.count > 1, cacheOrder.count > cacheLimit || cacheBytes > cacheByteLimit {
            evict(cacheOrder[0])
        }
    }

    private func evict(_ url: URL) {
        if let old = cache.removeValue(forKey: url) {
            cacheBytes -= old.document.text.utf8.count
        }
        cacheOrder.removeAll { $0 == url }
    }

    private func touch(_ url: URL) {
        cacheOrder.removeAll { $0 == url }
        cacheOrder.append(url)
    }

    nonisolated private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = .shared
        configuration.requestCachePolicy = .useProtocolCachePolicy
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    nonisolated private static func fetch(_ url: URL, session: URLSession, timeout: TimeInterval) async throws -> FetchedDocument {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .useProtocolCachePolicy
        request.setValue(BrowserUserAgent.desktop, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        // Cap what becomes a Swift String: the parser truncates at
        // SwiftSoupSafety.maxParseBytes anyway, so a runaway multi-megabyte
        // page shouldn't be fully materialized (and cached) here first.
        let capped = data.count > SwiftSoupSafety.maxParseBytes
            ? data.prefix(SwiftSoupSafety.maxParseBytes)
            : data[...]
        return FetchedDocument(
            text: HTMLDocumentDecoder.decode(Data(capped), declaredEncoding: response.textEncodingName),
            mimeType: response.mimeType,
            responseURL: response.url
        )
    }
}

/// Honor publisher character sets instead of silently corrupting non-UTF8
/// pages. BOM wins; HTTP charset then early HTML metadata supply fallbacks.
enum HTMLDocumentDecoder {
    static func decode(_ data: Data, declaredEncoding: String?) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return text }
        let prefix = String(decoding: data.prefix(4096), as: UTF8.self)
        let pattern = "(?i)<meta\\s[^>]*charset\\s*=\\s*[\"']?([a-zA-Z0-9_-]+)"
        let regex = try? NSRegularExpression(pattern: pattern)
        let match = regex?.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix))
        let meta = match.flatMap { Range($0.range(at: 1), in: prefix) }.map { String(prefix[$0]) }
        for name in [declaredEncoding, meta].compactMap({ $0 }) {
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            guard cf != kCFStringEncodingInvalidId else { continue }
            let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
            if let text = String(data: data, encoding: encoding) { return text }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }
}
