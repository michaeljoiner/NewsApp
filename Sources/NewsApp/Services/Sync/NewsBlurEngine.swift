import Foundation

/// NewsBlur REST API (PRD §8 Phase 3): JSON everywhere, session-cookie auth.
///
/// Identity mapping, per the ServiceEntry merge contract:
/// - `serviceFeedID` is the feed id (`story_feed_id` / the key in
///   `/reader/feeds`) as a decimal string.
/// - `serviceEntryID` is the **story hash** (`"feedID:6hex"`), because every
///   state endpoint — unread/starred sets and the mark/star pushes — keys
///   stories by hash, never by anything else.
/// - `externalID` is the story's own identity: its `id` (the original item
///   guid when NewsBlur has one), falling back to the permalink, then to the
///   hash.
///
/// NewsBlur quirks, kept in here:
/// - Bad credentials and dead sessions often come back as HTTP 200 with
///   `"authenticated": false` in the body, so the body is checked alongside
///   the status code (`isSessionRejection`).
/// - Only mark-as-read documents a batched form
///   (`mark_story_hashes_as_read`); unread/star/unstar take one hash per
///   call, so those loop.
/// - Folders arrive as a nested heterogeneous array (feed ids mixed with
///   `{name: [children]}` dicts); a feed's folder is the innermost dict it
///   sits in. The move API relocates between folders rather than composing
///   memberships, so the engine reports the single-folder capability.
struct NewsBlurEngine: SyncEngine {
    static let baseURL = URL(string: "https://www.newsblur.com")!
    private static var accessDeniedError: SyncEngineError {
        .serviceAccessRequired(service: "NewsBlur", reason: .accessDenied)
    }
    /// Documented ceiling for `mark_story_hashes_as_read` per request.
    static let readHashBatchLimit = 100
    /// River pages per `fetchEntries` call. NewsBlur controls the page size
    /// server-side, so this bounds requests, not exact entry counts.
    static let maxPagesPerPull = 5
    /// Total page budget for the initial backfill, resumed across calls via
    /// the cursor (PRD §6.3: bounded initial pull; the service keeps the
    /// archive).
    static let initialBackfillPageBudget = 10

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
        _ = try await login(account: account)
    }

    func fetchSubscriptions(account: Account) async throws -> [ServiceSubscription] {
        try await subscriptions(account: account)
    }

    func fetchEntries(account: Account, cursor: SyncCursor?) async throws -> (entries: [ServiceEntry], cursor: SyncCursor) {
        // The river endpoint requires the feed ids; one /reader/feeds GET per
        // pull is the price of pulling every subscription in one stream
        // instead of paging each feed separately.
        let feedIDs = try await subscriptions(account: account).map(\.serviceFeedID)
        guard !feedIDs.isEmpty else {
            return ([], cursor ?? SyncCursor(payload: "{}"))
        }
        let state = cursor?.decoded(CursorState.self) ?? CursorState()
        // A persisted next page means the initial backfill is still walking
        // the archive: resume it and don't stop at previously seen
        // timestamps (deeper pages are older by construction).
        let resumingBackfill = state.nextPage != nil
        var page = state.nextPage ?? 1
        var newestSeen = state.newestSeenTimestamp
        var collected: [ServiceEntry] = []
        var reachedKnown = false
        var reachedEnd = false
        var pagesFetched = 0

        while pagesFetched < Self.maxPagesPerPull {
            var query = feedIDs.map { URLQueryItem(name: "feeds", value: $0) }
            query.append(contentsOf: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "order", value: "newest"),
                // Default river filter is unread-only; we want the full
                // stream (read state is applied from it and reconciled).
                URLQueryItem(name: "read_filter", value: "all"),
                // Intelligence-hidden stories included: hiding is a NewsBlur
                // view concept, not a subscription one.
                URLQueryItem(name: "include_hidden", value: "true"),
                URLQueryItem(name: "include_story_content", value: "true")
            ])
            let data = try await send(account: account) { token in
                try self.getRequest("/reader/river_stories", query: query, token: token)
            }
            let river = try decode(RiverStories.self, from: data)
            pagesFetched += 1
            if river.stories.isEmpty {
                reachedEnd = true
                break
            }
            for story in river.stories {
                if !resumingBackfill,
                   let known = state.newestSeenTimestamp,
                   let timestamp = story.timestampValue,
                   timestamp < known {
                    // Story timestamps have one-second precision. Replay the
                    // equality boundary so a newly inserted same-second story
                    // cannot be skipped; merge deduplication removes overlap.
                    reachedKnown = true
                    break
                }
                collected.append(serviceEntry(from: story))
                if let timestamp = story.timestampValue {
                    newestSeen = max(newestSeen ?? 0, timestamp)
                }
            }
            page += 1
            if reachedKnown { break }
        }

        // Only the initial backfill carries its position forward, and only
        // while budget remains — same bounded-import shape as the other
        // engines (incremental pulls just advance the high-water mark).
        var nextPage: Int?
        var remainingBudget: Int?
        let inBackfill = state.newestSeenTimestamp == nil || resumingBackfill
        if inBackfill && !reachedKnown && !reachedEnd {
            let budget = (state.backfillRemaining ?? Self.initialBackfillPageBudget) - pagesFetched
            if budget > 0 {
                nextPage = page
                remainingBudget = budget
            }
        }
        let next = CursorState(
            newestSeenTimestamp: newestSeen,
            nextPage: nextPage,
            backfillRemaining: remainingBudget
        )
        return (collected, SyncCursor(encoding: next) ?? SyncCursor(payload: "{}"))
    }

    func fetchUnreadIDs(account: Account) async throws -> Set<String> {
        let data = try await send(account: account) { token in
            try self.getRequest("/reader/unread_story_hashes", query: [], token: token)
        }
        // Hashes arrive grouped by feed id; the reconcile step only needs
        // the flat set.
        let response = try decode(UnreadHashes.self, from: data)
        return Set(response.unreadFeedStoryHashes.values.flatMap { $0 })
    }

    func fetchStarredIDs(account: Account) async throws -> Set<String> {
        let data = try await send(account: account) { token in
            try self.getRequest("/reader/starred_story_hashes", query: [], token: token)
        }
        let response = try decode(StarredHashes.self, from: data)
        return Set(response.starredStoryHashes)
    }

    func apply(_ operations: [SyncOperation], account: Account) async throws {
        for operation in operations {
            switch operation.kind {
            case .markRead:
                // The one state push NewsBlur batches: up to 100 hashes per
                // POST.
                for chunk in SyncHTTP.chunk(operation.serviceEntryIDs, size: Self.readHashBatchLimit) {
                    try await post("/reader/mark_story_hashes_as_read",
                                   pairs: chunk.map { ("story_hash", $0) }, account: account)
                }
            case .markUnread:
                // Single-hash endpoint; loop. Volumes are small (unread is a
                // per-story action, not a mark-all).
                for hash in operation.serviceEntryIDs {
                    try await post("/reader/mark_story_hash_as_unread",
                                   pairs: [("story_hash", hash)], account: account)
                }
            case .star:
                for hash in operation.serviceEntryIDs {
                    try await post("/reader/mark_story_hash_as_starred",
                                   pairs: [("story_hash", hash)], account: account)
                }
            case .unstar:
                for hash in operation.serviceEntryIDs {
                    try await post("/reader/mark_story_hash_as_unstarred",
                                   pairs: [("story_hash", hash)], account: account)
                }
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
        let data = try await send(account: account) { token in
            try self.postRequest("/reader/add_url", pairs: [("url", url.absoluteString)], token: token)
        }
        let result = try decode(AddURLResult.self, from: data)
        guard let feed = result.feed, (result.code ?? 1) >= 0 else {
            throw SyncEngineError.invalidResponse("No feed found at that address")
        }
        return ServiceSubscription(
            serviceFeedID: String(feed.id),
            title: feed.feedTitle ?? (url.host ?? "Feed"),
            feedURL: feed.feedAddress.flatMap(URL.init(string:)) ?? url,
            siteURL: feed.feedLink.flatMap(URL.init(string:))
        )
    }

    func unsubscribe(feedID: String, account: Account) async throws {
        try await post("/reader/delete_feed", pairs: [("feed_id", feedID)], account: account)
    }

    func rename(feedID: String, to name: String, account: Account) async throws {
        try await post("/reader/rename_feed",
                       pairs: [("feed_id", feedID), ("feed_title", name)], account: account)
    }

    func setFolders(feedID: String, folders: [String], account: Account) async throws {
        // NewsBlur's API moves a feed between folders (in_folder → to_folder)
        // rather than composing memberships, so this degrades to the first
        // requested folder — the capability surface below keeps the UI from
        // offering more.
        let target = Feed.normalizeCategories(folders).first ?? ""
        let current = try await subscriptions(account: account)
            .first(where: { $0.serviceFeedID == feedID })?.folders.first ?? ""
        guard target != current else { return }
        try await post("/reader/move_feed_to_folder", pairs: [
            ("feed_id", feedID),
            ("in_folder", current),
            ("to_folder", target)
        ], account: account)
    }

    // MARK: - Subscriptions plumbing

    private func subscriptions(account: Account) async throws -> [ServiceSubscription] {
        let data = try await send(account: account) { token in
            try self.getRequest("/reader/feeds", query: [
                URLQueryItem(name: "include_favicons", value: "false"),
                URLQueryItem(name: "update_counts", value: "false")
            ], token: token)
        }
        let list = try decode(FeedList.self, from: data)
        var folderByFeedID: [Int: String] = [:]
        Self.collectFolders(list.folders ?? [], parent: nil, into: &folderByFeedID)
        return try list.feeds.values.map { feed in
            guard let feedURL = self.feedURL(for: feed) else {
                throw SyncEngineError.invalidResponse(
                    "Subscription \(feed.id) carried no usable feed URL"
                )
            }
            return ServiceSubscription(
                serviceFeedID: String(feed.id),
                title: feed.feedTitle ?? "",
                feedURL: feedURL,
                siteURL: feed.feedLink.flatMap(URL.init(string:)),
                folders: folderByFeedID[feed.id].map { [$0] } ?? [],
                iconURL: feed.faviconURL.flatMap(URL.init(string:))
            )
        }
    }

    /// Walk the nested folder structure; a feed's folder is the innermost
    /// dict it sits in (top-level feeds have none).
    private static func collectFolders(_ nodes: [FolderNode], parent: String?, into result: inout [Int: String]) {
        for node in nodes {
            switch node {
            case .feed(let id):
                if let parent, !parent.isEmpty { result[id] = parent }
            case .folder(let name, let children):
                collectFolders(children, parent: name, into: &result)
            }
        }
    }

    /// `Feed.feedURL` is required locally; a subscription NewsBlur reports
    /// with no fetchable address falls back to its site link, else skips.
    private func feedURL(for feed: FeedList.Feed) -> URL? {
        if let url = feed.feedAddress.flatMap(URL.init(string:)), url.host != nil {
            return url
        }
        if let url = feed.feedLink.flatMap(URL.init(string:)), url.host != nil {
            return url
        }
        return nil
    }

    // MARK: - Auth plumbing

    /// POST /api/login and cache the `newsblur_sessionid` cookie in the
    /// Keychain next to the password (`apiToken`), where the authorized
    /// request path finds it — the same shape as GReaderEngine's ClientLogin
    /// token.
    @discardableResult
    private func login(account: Account) async throws -> String {
        guard let username = account.username, !username.isEmpty else {
            throw SyncEngineError.authenticationRequired
        }
        guard let credential = try? credentialStore.credential(for: account.id),
              let password = credential.password, !password.isEmpty else {
            throw SyncEngineError.authenticationRequired
        }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("api/login"))
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = SyncHTTP.formEncoded([
            ("username", username),
            ("password", password)
        ])
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200...299:
            break
        case 401:
            throw SyncEngineError.authenticationRequired
        case 403:
            // NewsBlur reports bad credentials as HTTP 200 with
            // `authenticated:false`; a 403 comes from an account/client
            // access policy and re-entering the password cannot fix it.
            throw Self.accessDeniedError
        case 429, 503:
            throw SyncEngineError.rateLimited(until: SyncHTTP.retryAfterDate(from: response))
        default:
            throw SyncEngineError.invalidResponse("HTTP \(response.statusCode) from /api/login")
        }
        // Bad credentials come back as 200 + {"authenticated": false}; the
        // body, not the status, is authoritative.
        guard let result = try? JSONDecoder().decode(AuthProbe.self, from: data),
              result.authenticated == true else {
            throw SyncEngineError.authenticationRequired
        }
        guard let session = Self.sessionCookie(from: response) else {
            throw SyncEngineError.invalidResponse("Login succeeded but no session cookie arrived")
        }
        var updated = credential
        updated.apiToken = session
        try? credentialStore.save(updated, for: account.id)
        return session
    }

    /// Extract the `newsblur_sessionid` value. HTTPURLResponse folds several
    /// Set-Cookie headers into one comma-joined string (and expiry dates
    /// contain commas), so scan for the name and cut at the delimiters
    /// rather than splitting the header.
    static func sessionCookie(from response: HTTPURLResponse) -> String? {
        guard let header = response.value(forHTTPHeaderField: "Set-Cookie"),
              let nameRange = header.range(of: "newsblur_sessionid=") else { return nil }
        let tail = header[nameRange.upperBound...]
        let value = tail.prefix { $0 != ";" && $0 != "," }
        return value.isEmpty ? nil : String(value)
    }

    /// Perform an authorized request, transparently re-logging-in once when
    /// the session has expired before surfacing `.authenticationRequired`.
    private func send(
        account: Account,
        makeRequest: (String) throws -> URLRequest
    ) async throws -> Data {
        let session: String
        if let stored = (try? credentialStore.credential(for: account.id))?.apiToken, !stored.isEmpty {
            session = stored
        } else {
            session = try await login(account: account)
        }
        let request = try makeRequest(session)
        // Path only — enough to name the failing endpoint in the log without
        // leaking query contents.
        let endpoint = request.url?.path ?? "?"
        let (data, response) = try await transport.send(request)
        if Self.isSessionRejection(response, data) {
            let fresh = try await login(account: account)
            let (retryData, retryResponse) = try await transport.send(makeRequest(fresh))
            if retryResponse.statusCode == 403 {
                // The fresh session proves the credentials were accepted.
                throw Self.accessDeniedError
            }
            if Self.isSessionRejection(retryResponse, retryData) {
                throw SyncEngineError.authenticationRequired
            }
            return try validated(retryData, retryResponse, endpoint: endpoint)
        }
        return try validated(data, response, endpoint: endpoint)
    }

    /// A dead session announces itself two ways: HTTP 401/403, or HTTP 200
    /// whose JSON carries `"authenticated": false`.
    private static func isSessionRejection(_ response: HTTPURLResponse, _ data: Data) -> Bool {
        if response.statusCode == 401 || response.statusCode == 403 { return true }
        guard (200...299).contains(response.statusCode),
              let probe = try? JSONDecoder().decode(AuthProbe.self, from: data) else { return false }
        return probe.authenticated == false
    }

    private func validated(_ data: Data, _ response: HTTPURLResponse, endpoint: String) throws -> Data {
        switch response.statusCode {
        case 200...299:
            return data
        case 429, 503:
            // 503 (+ optional Retry-After) is the other spelling of "back
            // off"; treat it as a pause like the other engines do.
            throw SyncEngineError.rateLimited(until: SyncHTTP.retryAfterDate(from: response))
        default:
            throw SyncEngineError.invalidResponse("HTTP \(response.statusCode) from \(endpoint)")
        }
    }

    // MARK: - Request building

    private func getRequest(_ path: String, query: [URLQueryItem], token: String) throws -> URLRequest {
        guard var components = URLComponents(string: Self.baseURL.absoluteString + path) else {
            throw SyncEngineError.invalidResponse("Malformed request path \(path)")
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw SyncEngineError.invalidResponse("Malformed request path \(path)")
        }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("newsblur_sessionid=\(token)", forHTTPHeaderField: "Cookie")
        return request
    }

    private func postRequest(_ path: String, pairs: [(String, String)], token: String) throws -> URLRequest {
        guard let url = URL(string: Self.baseURL.absoluteString + path) else {
            throw SyncEngineError.invalidResponse("Malformed request path \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("newsblur_sessionid=\(token)", forHTTPHeaderField: "Cookie")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = SyncHTTP.formEncoded(pairs)
        return request
    }

    private func post(_ path: String, pairs: [(String, String)], account: Account) async throws {
        _ = try await send(account: account) { token in
            try self.postRequest(path, pairs: pairs, token: token)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try SyncHTTP.decode(type, from: data, service: "NewsBlur")
    }

    // MARK: - Wire types

    /// Incremental position. `newestSeenTimestamp` is the high-water mark
    /// for the newest-first river scan; `nextPage` (+ remaining budget)
    /// survives only while the initial backfill is still walking the
    /// archive. Pages can shift as new stories arrive mid-backfill; the
    /// resulting overlap dedupes through `externalID` like any re-fetch.
    private struct CursorState: Codable {
        var newestSeenTimestamp: Int64?
        var nextPage: Int?
        var backfillRemaining: Int?
    }

    /// The `authenticated` flag most NewsBlur responses carry.
    private struct AuthProbe: Decodable {
        let authenticated: Bool?
    }

    private struct FeedList: Decodable {
        let feeds: [String: Feed]
        let folders: [FolderNode]?

        enum CodingKeys: String, CodingKey {
            case feeds, folders
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            do {
                feeds = try container.decode([String: Feed].self, forKey: .feeds)
            } catch DecodingError.typeMismatch {
                // An account with no subscriptions serializes `feeds` as an
                // empty array instead of an empty dictionary (observed live);
                // accept the array spelling either way.
                let array = try container.decode([Feed].self, forKey: .feeds)
                feeds = Dictionary(uniqueKeysWithValues: array.map { (String($0.id), $0) })
            }
            folders = try container.decodeIfPresent([FolderNode].self, forKey: .folders)
        }

        struct Feed: Decodable {
            let id: Int
            let feedTitle: String?
            let feedAddress: String?
            let feedLink: String?
            let faviconURL: String?

            enum CodingKeys: String, CodingKey {
                case id
                case feedTitle = "feed_title"
                case feedAddress = "feed_address"
                case feedLink = "feed_link"
                case faviconURL = "favicon_url"
            }
        }
    }

    /// One node of the heterogeneous folders array: a bare feed id, or a
    /// single-key dict of folder name → children.
    private enum FolderNode: Decodable {
        case feed(Int)
        case folder(name: String, children: [FolderNode])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let id = try? container.decode(Int.self) {
                self = .feed(id)
                return
            }
            let dict = try container.decode([String: [FolderNode]].self)
            guard let entry = dict.first else {
                self = .folder(name: "", children: [])
                return
            }
            self = .folder(name: entry.key, children: entry.value)
        }
    }

    private struct RiverStories: Decodable {
        let stories: [Story]

        struct Story: Decodable {
            let storyHash: String
            let storyFeedID: Int
            /// NewsBlur's `id` is the item's original guid where the feed
            /// published one.
            let id: String?
            let storyTitle: String?
            let storyContent: String?
            let storyPermalink: String?
            let storyAuthors: String?
            /// Unix seconds, serialized as a string.
            let storyTimestamp: String?
            let imageURLs: [String]?
            /// 0/1 when the river includes read state (read_filter=all).
            let readStatus: Int?
            let starred: Bool?

            enum CodingKeys: String, CodingKey {
                case storyHash = "story_hash"
                case storyFeedID = "story_feed_id"
                case id
                case storyTitle = "story_title"
                case storyContent = "story_content"
                case storyPermalink = "story_permalink"
                case storyAuthors = "story_authors"
                case storyTimestamp = "story_timestamp"
                case imageURLs = "image_urls"
                case readStatus = "read_status"
                case starred
            }

            var timestampValue: Int64? {
                storyTimestamp.flatMap { Int64($0) }
            }
        }
    }

    private struct UnreadHashes: Decodable {
        let unreadFeedStoryHashes: [String: [String]]

        enum CodingKeys: String, CodingKey {
            case unreadFeedStoryHashes = "unread_feed_story_hashes"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            do {
                unreadFeedStoryHashes = try container.decode([String: [String]].self, forKey: .unreadFeedStoryHashes)
            } catch DecodingError.typeMismatch {
                // Same empty-collection quirk as `feeds`: no unreads arrives
                // as [] rather than {}. A non-empty flat list (never observed,
                // but cheap to keep) lands under one synthetic key — every
                // consumer flattens the values anyway.
                let flat = try container.decode([String].self, forKey: .unreadFeedStoryHashes)
                unreadFeedStoryHashes = flat.isEmpty ? [:] : ["": flat]
            }
        }
    }

    private struct StarredHashes: Decodable {
        let starredStoryHashes: [String]

        enum CodingKeys: String, CodingKey {
            case starredStoryHashes = "starred_story_hashes"
        }
    }

    private struct AddURLResult: Decodable {
        let code: Int?
        let feed: Feed?

        struct Feed: Decodable {
            let id: Int
            let feedTitle: String?
            let feedAddress: String?
            let feedLink: String?

            enum CodingKeys: String, CodingKey {
                case id
                case feedTitle = "feed_title"
                case feedAddress = "feed_address"
                case feedLink = "feed_link"
            }
        }
    }

    // MARK: - Story mapping

    private func serviceEntry(from story: RiverStories.Story) -> ServiceEntry {
        ServiceEntry(
            serviceEntryID: story.storyHash,
            serviceFeedID: String(story.storyFeedID),
            externalID: story.id ?? story.storyPermalink ?? story.storyHash,
            title: story.storyTitle ?? "",
            link: story.storyPermalink,
            summary: nil,
            contentHTML: story.storyContent,
            author: story.storyAuthors,
            publishedAt: story.timestampValue.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            imageURL: story.imageURLs?.first,
            isRead: story.readStatus.map { $0 != 0 },
            isStarred: story.starred
        )
    }
}

// MARK: - Folder capability (PRD §5.3)

extension NewsBlurEngine: FolderCapabilityReporting {
    func folderEditCapability(for account: Account) -> FolderEditCapability {
        .singleFolder
    }
}
