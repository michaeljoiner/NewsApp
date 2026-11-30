import Foundation
import CryptoKit

struct FeedFetchResult {
    var parseResult: FeedParseResult?
    var httpStatus: Int
    var etag: String?
    var lastModified: String?
    var notModified: Bool
    /// SHA-256 of the response body. When it matches the caller's stored
    /// hash the body is byte-identical to the last one parsed, so parsing is
    /// skipped and the result reports `notModified` — covers servers that
    /// never send ETag/Last-Modified or ignore conditional requests.
    var contentHash: String? = nil
}

/// A non-2xx feed response. Carries the status so refresh backoff can treat
/// a gone feed (404/410) differently from a transient server error.
struct FeedHTTPError: Error, LocalizedError {
    let statusCode: Int
    var isPermanent: Bool { statusCode == 404 || statusCode == 410 }
    var errorDescription: String? { "HTTP \(statusCode)" }
}

final class FeedFetcher: @unchecked Sendable {
    private let parser = FeedParser()

    /// Bodies beyond this are truncated before parsing; the parser's
    /// malformed-feed recovery keeps every entry that closed before the cut.
    static let maxBodyBytes = 10 * 1024 * 1024

    /// Dedicated session so a stalled host can't hold a refresh slot
    /// indefinitely: `timeoutIntervalForRequest` only bounds the gap between
    /// packets, and a trickling server never trips it. The resource timeout
    /// caps the whole transfer. Shares URLCache.shared with the default
    /// configuration so protocol caching still applies.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.urlCache = URLCache.shared
        return URLSession(configuration: configuration)
    }()

    static let userAgent: String = {
        #if os(iOS)
        let platform = "iOS"
        #else
        let platform = "macOS"
        #endif
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return "NewsApp/\(version) (\(platform); RSS Reader)"
    }()

    func fetchFeed(from url: URL, etag: String?, lastModified: String?, previousContentHash: String? = nil) async throws -> FeedFetchResult {
        var request = URLRequest(url: url)
        // Conditional GET is handled manually via the ETag/Last-Modified
        // headers below. `.reloadRevalidatingCacheData` is documented by
        // Apple as unimplemented and degraded toward ignoring the cache
        // entirely, defeating URLCache for the feeds that do send
        // cache-control headers.
        request.cachePolicy = .useProtocolCachePolicy
        request.timeoutInterval = 20
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/rss+xml, application/atom+xml, application/feed+json, text/xml, application/xml;q=0.9, application/json;q=0.8, */*;q=0.5", forHTTPHeaderField: "Accept")
        if let etag = etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        let (fullData, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        let status = http.statusCode
        let responseETag = http.value(forHTTPHeaderField: "ETag")
        let responseLastModified = http.value(forHTTPHeaderField: "Last-Modified")
        if status == 304 {
            return FeedFetchResult(parseResult: nil, httpStatus: status, etag: responseETag,
                                   lastModified: responseLastModified, notModified: true,
                                   contentHash: previousContentHash)
        }

        guard (200...299).contains(status) else {
            throw FeedHTTPError(statusCode: status)
        }

        let data = fullData.count > Self.maxBodyBytes ? fullData.prefix(Self.maxBodyBytes) : fullData
        let hash = Self.contentHash(of: data)
        if let previousContentHash, previousContentHash == hash {
            return FeedFetchResult(parseResult: nil, httpStatus: status, etag: responseETag,
                                   lastModified: responseLastModified, notModified: true,
                                   contentHash: hash)
        }

        let parsed = try parser.parse(data: data, url: url, textEncodingName: http.textEncodingName)
        return FeedFetchResult(parseResult: parsed, httpStatus: status, etag: responseETag,
                               lastModified: responseLastModified, notModified: false,
                               contentHash: hash)
    }

    static func contentHash(of data: Data) -> String {
        HexEncoding.string(SHA256.hash(data: data))
    }
}
