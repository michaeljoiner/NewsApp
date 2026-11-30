import Foundation

/// Feedbin REST v2 (PRD §8 Phase 1a): HTTP Basic auth, JSON everywhere.
///
/// Identity mapping, because Feedbin splits what the GReader family fuses:
/// - `ServiceSubscription.serviceFeedID` / `ServiceEntry.serviceFeedID` is
///   the **feed id** (`feed_id`), not the subscription id — entries and
///   taggings are keyed by feed id, and those run on every sync pass. The
///   subscription id only matters for unsubscribe/rename, which resolve it
///   from the feed id on demand (management ops are rare; one extra GET).
/// - `ServiceEntry.serviceEntryID` is the entry id as a decimal string, the
///   same value the unread/starred id sets and state pushes use.
/// - `externalID` falls back to the entry's `url` (Feedbin does not expose
///   the item's original guid), then to the entry id, per the merge contract.
struct FeedbinEngine: SyncEngine {
    static let baseURL = URL(string: "https://api.feedbin.com/v2")!
    /// Documented ceiling for unread/starred state changes per request.
    static let stateBatchLimit = 1000
    static let entriesPerPage = 100
    private static var accountInactiveError: SyncEngineError {
        .serviceAccessRequired(service: "Feedbin", reason: .accountInactive)
    }
    /// Pages fetched per `fetchEntries` call. Bounds the initial import to
    /// the newest ~500 entries (PRD §6.3: the service keeps the archive, we
    /// match the local retention philosophy) and caps a pathological
    /// incremental backlog the same way.
    static let maxPagesPerPull = 5

    private let credentialStore: any AccountCredentialStoring
    private let transport: any SyncHTTPTransport

    init(
        credentialStore: any AccountCredentialStoring,
        transport: any SyncHTTPTransport = URLSessionSyncTransport()
    ) {
        self.credentialStore = credentialStore
        self.transport = transport
    }

    // MARK: - SyncEngine

    func authenticate(account: Account) async throws {
        _ = try await send(request("authentication.json", account: account))
        // Feedbin intentionally lets suspended users pass the credential-only
        // endpoint. Probe one protected, one-row endpoint as well so an
        // expired trial is reported in the credential sheet instead of the
        // form closing successfully and the next sync claiming the password
        // is wrong.
        _ = try await send(request(
            "entries.json",
            query: [URLQueryItem(name: "per_page", value: "1")],
            account: account
        ))
    }

    func fetchSubscriptions(account: Account) async throws -> [ServiceSubscription] {
        let subscriptions = try await decode(
            [Subscription].self,
            from: send(request("subscriptions.json", account: account))
        )
        let taggings = try await decode(
            [Tagging].self,
            from: send(request("taggings.json", account: account))
        )
        var foldersByFeedID: [Int: [String]] = [:]
        for tagging in taggings {
            foldersByFeedID[tagging.feedID, default: []].append(tagging.name)
        }
        return try subscriptions.map { subscription in
            guard let feedURL = URL(string: subscription.feedURL), feedURL.host != nil else {
                throw SyncEngineError.invalidResponse(
                    "Subscription \(subscription.feedID) carried no usable feed URL"
                )
            }
            return ServiceSubscription(
                serviceFeedID: String(subscription.feedID),
                title: subscription.title ?? "",
                feedURL: feedURL,
                siteURL: subscription.siteURL.flatMap(URL.init(string:)),
                folders: foldersByFeedID[subscription.feedID] ?? []
            )
        }
    }

    func fetchEntries(account: Account, cursor: SyncCursor?) async throws -> (entries: [ServiceEntry], cursor: SyncCursor) {
        let state = cursor?.decoded(CursorState.self) ?? CursorState()
        // Feedbin timestamps carry fractional seconds ("…T15:33:38.449047Z");
        // FeedDateParser covers both the fractional and plain ISO 8601
        // spellings. Built per call rather than shared: its formatters aren't
        // Sendable, and entry counts per pull are bounded anyway.
        let dates = FeedDateParser()
        var collected: [ServiceEntry] = []
        // Track the newest created_at as (parsed, raw): comparison needs the
        // date, but the cursor stores the service's own string so no
        // sub-second precision is lost re-formatting (Feedbin's `since`
        // filters on created_at with microsecond precision).
        var newest: (date: Date, raw: String)? = state.since.flatMap { raw in
            dates.parse(raw).map { ($0, raw) }
        }
        for page in 1...Self.maxPagesPerPull {
            var query = [
                URLQueryItem(name: "per_page", value: String(Self.entriesPerPage)),
                URLQueryItem(name: "page", value: String(page)),
                // Extended mode carries the image metadata the cards use.
                URLQueryItem(name: "mode", value: "extended")
            ]
            if let since = state.since {
                query.append(URLQueryItem(name: "since", value: since))
            }
            let entries = try await decode(
                [Entry].self,
                from: send(request("entries.json", query: query, account: account))
            )
            for entry in entries {
                collected.append(serviceEntry(from: entry, dates: dates))
                if let raw = entry.createdAt, let date = dates.parse(raw),
                   date > (newest?.date ?? .distantPast) {
                    newest = (date, raw)
                }
            }
            if entries.count < Self.entriesPerPage { break }
        }
        let next = CursorState(since: newest?.raw ?? state.since)
        return (collected, SyncCursor(encoding: next) ?? SyncCursor(payload: ""))
    }

    func fetchUnreadIDs(account: Account) async throws -> Set<String> {
        let ids = try await decode([Int].self, from: send(request("unread_entries.json", account: account)))
        return Set(ids.map(String.init))
    }

    func fetchStarredIDs(account: Account) async throws -> Set<String> {
        let ids = try await decode([Int].self, from: send(request("starred_entries.json", account: account)))
        return Set(ids.map(String.init))
    }

    func apply(_ operations: [SyncOperation], account: Account) async throws {
        for operation in operations {
            switch operation.kind {
            case .markRead:
                // Feedbin models read state as membership in the unread set,
                // so marking read *deletes* from unread_entries.
                try await pushState(operation.serviceEntryIDs, path: "unread_entries.json",
                                    method: "DELETE", key: "unread_entries", account: account)
            case .markUnread:
                try await pushState(operation.serviceEntryIDs, path: "unread_entries.json",
                                    method: "POST", key: "unread_entries", account: account)
            case .star:
                try await pushState(operation.serviceEntryIDs, path: "starred_entries.json",
                                    method: "POST", key: "starred_entries", account: account)
            case .unstar:
                try await pushState(operation.serviceEntryIDs, path: "starred_entries.json",
                                    method: "DELETE", key: "starred_entries", account: account)
            case .subscribe:
                if let url = operation.subscribeURL {
                    _ = try await subscribe(url: url, account: account)
                }
            case .unsubscribe:
                if let feedID = operation.payloadFeedID {
                    try await unsubscribe(feedID: feedID, account: account)
                }
            case .rename:
                if let feedID = operation.payloadFeedID, let name = operation.renameName {
                    try await rename(feedID: feedID, to: name, account: account)
                }
            case .setFolders:
                if let feedID = operation.payloadFeedID, let folders = operation.folderList {
                    try await setFolders(feedID: feedID, folders: folders, account: account)
                }
            }
        }
    }

    func subscribe(url: URL, account: Account) async throws -> ServiceSubscription {
        try await subscribe(feedURL: url.absoluteString, account: account, resolvingChoices: true)
    }

    func unsubscribe(feedID: String, account: Account) async throws {
        // Already gone on the service (a replayed op after a web-side
        // unsubscribe) is success, not failure.
        guard let subscription = try await subscription(forFeedID: feedID, account: account) else { return }
        _ = try await send(request("subscriptions/\(subscription.id).json", method: "DELETE", account: account))
    }

    func rename(feedID: String, to name: String, account: Account) async throws {
        guard let subscription = try await subscription(forFeedID: feedID, account: account) else {
            throw SyncEngineError.invalidResponse("No Feedbin subscription for feed \(feedID)")
        }
        let body = try JSONSerialization.data(withJSONObject: ["title": name])
        _ = try await send(request("subscriptions/\(subscription.id).json", method: "PATCH",
                                   body: body, account: account))
    }

    func setFolders(feedID: String, folders: [String], account: Account) async throws {
        guard let numericFeedID = Int(feedID) else {
            throw SyncEngineError.invalidResponse("Malformed Feedbin feed id \(feedID)")
        }
        let target = Set(Feed.normalizeCategories(folders))
        let taggings = try await decode(
            [Tagging].self,
            from: send(request("taggings.json", account: account))
        )
        let mine = taggings.filter { $0.feedID == numericFeedID }
        let current = Set(mine.map(\.name))
        for name in target.subtracting(current).sorted() {
            let body = try JSONSerialization.data(withJSONObject: ["feed_id": numericFeedID, "name": name])
            _ = try await send(request("taggings.json", method: "POST", body: body, account: account))
        }
        for tagging in mine where !target.contains(tagging.name) {
            _ = try await send(request("taggings/\(tagging.id).json", method: "DELETE", account: account))
        }
    }

    // MARK: - Subscribe plumbing

    /// POST the feed URL; on 300 Multiple Choices take the first discovered
    /// feed and subscribe to that (one level only — a second 300 means the
    /// service can't settle on a feed and the user should paste the exact
    /// URL).
    private func subscribe(feedURL: String, account: Account, resolvingChoices: Bool) async throws -> ServiceSubscription {
        let body = try JSONSerialization.data(withJSONObject: ["feed_url": feedURL])
        let request = try request("subscriptions.json", method: "POST", body: body, account: account)
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200...299:
            let subscription = try decode(Subscription.self, from: data)
            guard let url = URL(string: subscription.feedURL) else {
                throw SyncEngineError.invalidResponse("Feedbin returned a malformed feed URL")
            }
            return ServiceSubscription(
                serviceFeedID: String(subscription.feedID),
                title: subscription.title ?? "",
                feedURL: url,
                siteURL: subscription.siteURL.flatMap(URL.init(string:))
            )
        case 300 where resolvingChoices:
            let choices = try decode([FeedChoice].self, from: data)
            guard let first = choices.first else {
                throw SyncEngineError.invalidResponse("Feedbin found no usable feed at that address")
            }
            return try await subscribe(feedURL: first.feedURL, account: account, resolvingChoices: false)
        case 401:
            throw SyncEngineError.authenticationRequired
        case 403:
            throw Self.accountInactiveError
        case 404:
            throw SyncEngineError.invalidResponse("No feed found at that address")
        case 429, 503:
            throw SyncEngineError.rateLimited(until: SyncHTTP.retryAfterDate(from: response))
        default:
            throw SyncEngineError.invalidResponse("HTTP \(response.statusCode)")
        }
    }

    private func subscription(forFeedID feedID: String, account: Account) async throws -> Subscription? {
        let subscriptions = try await decode(
            [Subscription].self,
            from: send(request("subscriptions.json", account: account))
        )
        return subscriptions.first { String($0.feedID) == feedID }
    }

    private func pushState(_ ids: [String], path: String, method: String, key: String, account: Account) async throws {
        let numeric = ids.compactMap(Int.init)
        for chunk in SyncHTTP.chunk(numeric, size: Self.stateBatchLimit) {
            let body = try JSONSerialization.data(withJSONObject: [key: chunk])
            _ = try await send(request(path, method: method, body: body, account: account))
        }
    }

    // MARK: - HTTP plumbing

    private func request(
        _ path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: Data? = nil,
        account: Account
    ) throws -> URLRequest {
        guard var components = URLComponents(string: Self.baseURL.absoluteString + "/" + path) else {
            throw SyncEngineError.invalidResponse("Malformed request path \(path)")
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw SyncEngineError.invalidResponse("Malformed request path \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(try basicAuthorization(for: account), forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func basicAuthorization(for account: Account) throws -> String {
        guard let username = account.username,
              let password = try? credentialStore.credential(for: account.id)?.password,
              !password.isEmpty else {
            throw SyncEngineError.authenticationRequired
        }
        return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200...299:
            return data
        case 401:
            throw SyncEngineError.authenticationRequired
        case 403:
            throw Self.accountInactiveError
        case 429, 503:
            // 503 (+ optional Retry-After) is the other spelling of "back
            // off" — same mapping as the other engines.
            throw SyncEngineError.rateLimited(until: SyncHTTP.retryAfterDate(from: response))
        default:
            throw SyncEngineError.invalidResponse("HTTP \(response.statusCode)")
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try SyncHTTP.decode(type, from: data, service: "Feedbin")
    }

    // MARK: - Wire types

    /// Incremental position: the newest `created_at` seen, verbatim, ready
    /// to be sent back as `since`. Nothing else — Feedbin's global entries
    /// stream is one timeline.
    private struct CursorState: Codable {
        var since: String?
    }

    private struct Subscription: Decodable {
        let id: Int
        let feedID: Int
        let title: String?
        let feedURL: String
        let siteURL: String?

        enum CodingKeys: String, CodingKey {
            case id
            case feedID = "feed_id"
            case title
            case feedURL = "feed_url"
            case siteURL = "site_url"
        }
    }

    private struct Tagging: Decodable {
        let id: Int
        let feedID: Int
        let name: String

        enum CodingKeys: String, CodingKey {
            case id
            case feedID = "feed_id"
            case name
        }
    }

    /// One choice from a 300 Multiple Choices subscribe response.
    private struct FeedChoice: Decodable {
        let feedURL: String
        let title: String?

        enum CodingKeys: String, CodingKey {
            case feedURL = "feed_url"
            case title
        }
    }

    private struct Entry: Decodable {
        let id: Int
        let feedID: Int
        let title: String?
        let url: String?
        let author: String?
        let content: String?
        let summary: String?
        let published: String?
        let createdAt: String?
        let images: Images?

        enum CodingKeys: String, CodingKey {
            case id
            case feedID = "feed_id"
            case title
            case url
            case author
            case content
            case summary
            case published
            case createdAt = "created_at"
            case images
        }

        struct Images: Decodable {
            let originalURL: String?
            let size1: Size?

            enum CodingKeys: String, CodingKey {
                case originalURL = "original_url"
                case size1 = "size_1"
            }

            struct Size: Decodable {
                let cdnURL: String?

                enum CodingKeys: String, CodingKey {
                    case cdnURL = "cdn_url"
                }
            }
        }
    }

    private func serviceEntry(from entry: Entry, dates: FeedDateParser) -> ServiceEntry {
        ServiceEntry(
            serviceEntryID: String(entry.id),
            serviceFeedID: String(entry.feedID),
            externalID: entry.url ?? String(entry.id),
            title: entry.title ?? "",
            link: entry.url,
            summary: entry.summary,
            contentHTML: entry.content,
            author: entry.author,
            publishedAt: entry.published.flatMap { dates.parse($0) },
            imageURL: entry.images?.size1?.cdnURL ?? entry.images?.originalURL
        )
    }
}
