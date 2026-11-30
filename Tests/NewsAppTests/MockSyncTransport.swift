import Foundation
@testable import NewsApp

/// Scriptable `SyncHTTPTransport`: every engine test runs offline against a
/// per-test responder closure (the fixture transcript) while the transport
/// records each outgoing request so tests can assert exact request shapes —
/// endpoint, method, headers, and body. Same locking rationale as
/// `MockSyncEngine`: the protocol is Sendable, test access is serial.
final class MockSyncTransport: SyncHTTPTransport, @unchecked Sendable {
    typealias Responder = (URLRequest) throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private var _responder: Responder = { request in
        MockSyncTransport.response(404, for: request)
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    var responder: Responder {
        get { lock.lock(); defer { lock.unlock() }; return _responder }
        set { lock.lock(); defer { lock.unlock() }; _responder = newValue }
    }

    func requests(pathEndingIn suffix: String) -> [URLRequest] {
        requests.filter { ($0.url?.path ?? "").hasSuffix(suffix) }
    }

    // Synchronous recording helper: NSLock can't be taken directly inside
    // async functions (same pattern as MockSyncEngine).
    private func recordAndRespond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        lock.lock()
        _requests.append(request)
        let responder = _responder
        lock.unlock()
        return try responder(request)
    }

    func send(_ request: URLRequest) async throws -> (data: Data, response: HTTPURLResponse) {
        try recordAndRespond(request)
    }

    // MARK: - Response building

    static func response(
        _ status: Int,
        body: String = "",
        headers: [String: String] = [:],
        for request: URLRequest
    ) -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://invalid.example")!
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        return (Data(body.utf8), response)
    }

    // MARK: - Request inspection

    static func queryValue(_ name: String, of request: URLRequest) -> String? {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return components.queryItems?.first { $0.name == name }?.value
    }

    /// Decoded application/x-www-form-urlencoded body pairs, order preserved
    /// (the GReader dialects repeat keys).
    static func formPairs(of request: URLRequest) -> [(name: String, value: String)] {
        guard let body = request.httpBody, let string = String(data: body, encoding: .utf8) else { return [] }
        return string.split(separator: "&").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let name = parts[0].removingPercentEncoding,
                  let value = parts[1].removingPercentEncoding else { return nil }
            return (name, value)
        }
    }

    static func formValues(_ name: String, of request: URLRequest) -> [String] {
        formPairs(of: request).filter { $0.name == name }.map(\.value)
    }

    static func jsonBody(of request: URLRequest) -> [String: Any]? {
        guard let body = request.httpBody else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

private extension Substring {
    var removingPercentEncoding: String? {
        String(self).removingPercentEncoding
    }
}
