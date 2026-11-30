import Foundation

// MARK: - Transport seam

/// The single HTTP boundary the sync engines call through. Injected so every
/// engine test runs against fixture transcripts instead of the network — the
/// engines' request-building and response-parsing logic is what needs
/// coverage, not URLSession.
protocol SyncHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (data: Data, response: HTTPURLResponse)
}

/// Production transport: URLSession.shared (so service traffic shares the
/// app-wide cache configured at startup) with the same 20s timeout the feed
/// fetcher uses, plus a payload ceiling — a misbehaving server must not be
/// able to balloon a sync pass into hundreds of megabytes.
struct URLSessionSyncTransport: SyncHTTPTransport {
    var timeout: TimeInterval = 20

    /// Generous for JSON APIs (a 100-entry page with full HTML content runs
    /// low single-digit megabytes) while still bounding a runaway response.
    static let maxResponseBytes = 10 * 1024 * 1024

    func send(_ request: URLRequest) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = request
        request.timeoutInterval = timeout
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue("NewsApp/1.0 (macOS; RSS Reader)", forHTTPHeaderField: "User-Agent")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard data.count <= Self.maxResponseBytes else {
            throw SyncEngineError.invalidResponse("Response exceeded \(Self.maxResponseBytes) bytes")
        }
        return (data, http)
    }
}

// MARK: - Shared request/response plumbing

/// Helpers both engines share. Free functions on an enum namespace rather
/// than protocol extensions: the engines differ in auth and error mapping,
/// so only the mechanical pieces are common.
enum SyncHTTP {
    /// A 429's Retry-After, when the service provided one in seconds form.
    /// The HTTP-date form is rare enough that callers fall back to the
    /// queue's own exponential backoff (`rateLimited(until: nil)`).
    static func retryAfterDate(from response: HTTPURLResponse, now: Date = Date()) -> Date? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)),
              seconds >= 0 else { return nil }
        return now.addingTimeInterval(seconds)
    }

    /// application/x-www-form-urlencoded body. Order-preserving because the
    /// GReader dialects take repeated keys (`i=…&i=…`).
    static func formEncoded(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = pairs.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    /// JSON decoding with the engines' shared error mapping: any decode
    /// failure becomes `.invalidResponse`. The coding path names the exact
    /// field that surprised us — response shapes vary in the wild, and
    /// "shape was wrong" without the path is undebuggable from a user's log.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data, service: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let decodingError {
            let detail = String(describing: decodingError).prefix(300)
            throw SyncEngineError.invalidResponse(
                "Unexpected \(service) response shape decoding \(T.self): \(detail)"
            )
        }
    }

    /// Split a batch into service-sized requests (every supported API caps
    /// how many ids one call accepts).
    static func chunk<T>(_ values: [T], size: Int) -> [[T]] {
        guard size > 0, !values.isEmpty else { return values.isEmpty ? [] : [values] }
        return stride(from: 0, to: values.count, by: size).map {
            Array(values[$0..<min($0 + size, values.count)])
        }
    }
}
