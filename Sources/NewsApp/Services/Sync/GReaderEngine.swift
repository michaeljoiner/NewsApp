import Foundation

/// Google Reader compatible family (PRD §8 Phase 1b): one engine covers
/// FreshRSS (self-hosted URL), BazQux, and The Old Reader; the account's
/// `serverURL` picks the host and every per-host deviation lives in
/// `Dialect` (PRD §9: keep dialect drift in one place).
///
/// Identity mapping:
/// - `serviceFeedID` is the subscription's stream id **verbatim** — the
///   dialects disagree on its shape (`feed/https://…` on BazQux,
///   `feed/123` on FreshRSS, `feed/<hex>` on The Old Reader) but every
///   endpoint round-trips it opaquely, so the engine never parses it.
/// - `serviceEntryID` is the **canonical long form**
///   `tag:google.com,2005:reader/item/<hex>`: it's what stream contents
///   already report, `stream/items/ids` short-form decimal ids are converted
///   up to it, and pushed `edit-tag` ids are normalized through the same
///   function — so entry ids, unread/starred sets, and operation ids always
///   compare equal (see `canonicalItemID`).
/// - `externalID` falls back to the item's canonical/alternate link, then to
///   the canonical id (the GReader wire format has no original item guid).
struct GReaderEngine: SyncEngine {
    /// Ids per edit-tag POST. Undocumented across the dialects; kept well
    /// under BazQux's 1000-item contents cap so no host chokes on a
    /// mark-all-read burst.
    static let editTagBatchLimit = 250
    static let entriesPerPage = 100
    /// Pages per `fetchEntries` call — bounds one pull at ~500 entries.
    static let maxPagesPerPull = 5
    /// Total page budget for the initial archive backfill, resumed across
    /// calls via the cursor's continuation (PRD §6.3: bounded initial pull;
    /// the service keeps the archive).
    static let initialBackfillPageBudget = 10
    /// Pages of `stream/items/ids` per reconcile fetch (1000 ids each).
    /// The cap is a runaway guard, not a truncation point: FeedStore treats
    /// the returned set as complete and marks everything absent as read, so
    /// an id list that still has a continuation at the cap must fail the
    /// fetch instead of returning a partial set.
    static let maxIDPages = 100
    static let idsPerPage = 1000
    /// The Old Reader's documented ceiling for ids per
    /// `stream/items/contents` POST.
    static let itemContentsBatchLimit = 1000

    private let credentialStore: any AccountCredentialStoring
    private let transport: any SyncHTTPTransport
    /// Injected pause so the inter-request pacing below is assertable in
    /// tests without wall-clock sleeps.
    private let pace: @Sendable (UInt64) async -> Void

    init(
        credentialStore: any AccountCredentialStoring,
        transport: any SyncHTTPTransport = URLSessionSyncTransport(),
        pace: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) {
        self.credentialStore = credentialStore
        self.transport = transport
        self.pace = pace
    }

    // MARK: - Dialects

    /// Every host-specific quirk, in one switchable place.
    enum Dialect: Sendable, Equatable {
        case freshRSS
        case bazqux
        case theOldReader

        static func detect(host: String) -> Dialect {
            let lowered = host.lowercased()
            if lowered == "bazqux.com" || lowered.hasSuffix(".bazqux.com") { return .bazqux }
            if lowered == "theoldreader.com" || lowered.hasSuffix(".theoldreader.com") { return .theOldReader }
            return .freshRSS
        }

        /// FreshRSS requires the short-lived `/token` on mutations and BazQux
        /// documents sending it as future-proofing; The Old Reader has no
        /// token flow at all, so skip the extra round-trip there.
        var sendsWriteToken: Bool { self != .theOldReader }

        var serviceName: String {
            switch self {
            case .freshRSS: return "FreshRSS"
            case .bazqux: return "BazQux"
            case .theOldReader: return "The Old Reader"
            }
        }

        /// The Old Reader models folders as a single location per feed
        /// (PRD §5.3): `setFolders` degrades to moving into the first folder
        /// and the capability surface below lets the UI hide multi-folder
        /// edits.
        var singleFolderOnly: Bool { self == .theOldReader }

        /// Pause between successive same-endpoint requests inside one engine
        /// call (backfill pages, id-set pages, edit-tag chunks). The Old
        /// Reader throttled live testing's initial burst and their docs
        /// publish no limits or page-size guidance, so treat their server
        /// gently; the other dialects show no such sensitivity and stay
        /// unpaced.
        var interRequestPauseNanoseconds: UInt64 {
            self == .theOldReader ? 1_000_000_000 : 0
        }

        /// The Old Reader serves no `stream/contents` for the reading-list
        /// state stream (live 404; their docs pair `stream/items/ids` with
        /// a POST to `stream/items/contents` instead), so its entries come
        /// in two steps. The other dialects keep the single-call stream.
        var usesTwoStepEntryFetch: Bool { self == .theOldReader }
    }

    /// Resolved URLs for one account. FreshRSS mounts the compatible API
    /// under `/api/greader.php`; the hosted services serve it at the root.
    struct Endpoints {
        let dialect: Dialect
        /// `…/reader/api/0`
        let apiRoot: URL
        /// `…/accounts/ClientLogin`
        let loginURL: URL
    }

    /// Plain HTTP is permitted only where traffic stays on the machine or
    /// the local network: a self-hosted FreshRSS on a LAN is a first-class
    /// use case, and requiring TLS there would block it entirely. Anything
    /// routable stays HTTPS-only — credentials ride on every request.
    static func isPrivateHost(_ host: String) -> Bool {
        let lowered = host.lowercased()
        if lowered == "localhost" || lowered == "127.0.0.1" || lowered == "::1" { return true }
        if lowered.hasSuffix(".local") || lowered.hasSuffix(".lan") || lowered.hasSuffix(".home.arpa") { return true }
        if lowered.hasPrefix("10.") || lowered.hasPrefix("192.168.") { return true }
        if lowered.hasPrefix("172.") {
            let parts = lowered.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) { return true }
        }
        return false
    }

    static func endpoints(for account: Account) throws -> Endpoints {
        guard let serverURL = account.serverURL, let host = serverURL.host else {
            throw SyncEngineError.invalidResponse("The account has no server URL")
        }
        let scheme = serverURL.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && Self.isPrivateHost(host)) else {
            throw SyncEngineError.invalidResponse("The account server must use HTTPS")
        }
        let dialect = Dialect.detect(host: host)
        var base = serverURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        if dialect == .freshRSS && !base.hasSuffix("greader.php") {
            base += "/api/greader.php"
        }
        guard let apiRoot = URL(string: base + "/reader/api/0"),
              let loginURL = URL(string: base + "/accounts/ClientLogin") else {
            throw SyncEngineError.invalidResponse("Malformed server URL")
        }
        return Endpoints(dialect: dialect, apiRoot: apiRoot, loginURL: loginURL)
    }

    /// The well-known stream/state names.
    private enum Stream {
        static let readingList = "user/-/state/com.google/reading-list"
        static let read = "user/-/state/com.google/read"
        static let starred = "user/-/state/com.google/starred"
        static func label(_ folder: String) -> String { "user/-/label/\(folder)" }
    }

    // MARK: - Item id normalization

    /// Canonical form: `tag:google.com,2005:reader/item/<hex suffix>`.
    ///
    /// The family speaks two id dialects — a long form used by stream
    /// contents and a short form used by `stream/items/ids`:
    /// - FreshRSS/BazQux short form is the item's 64-bit value in decimal
    ///   (signed in the original Google encoding, unsigned on BazQux); the
    ///   hex suffix is that value zero-padded to 16 digits.
    /// - The Old Reader's ids are 24-hex-digit ObjectIds in both forms, so
    ///   its "short" form is already the hex suffix.
    /// Every id entering or leaving the engine funnels through here, which
    /// is what keeps entry ids, unread/starred sets, and pushed operation
    /// ids mutually comparable.
    static func canonicalItemID(_ raw: String) -> String {
        let prefix = "tag:google.com,2005:reader/item/"
        var suffix: Substring
        var wasLongForm = false
        if let range = raw.range(of: "/item/") {
            suffix = raw[range.upperBound...]
            wasLongForm = true
        } else {
            suffix = raw[...]
        }
        // Short decimal form → 16-digit hex of the 64-bit value. Only for
        // short-form input: a long-form suffix is hex already, and an
        // all-digit hex suffix must not be reinterpreted as decimal.
        if !wasLongForm {
            if suffix.hasPrefix("-"), let signed = Int64(suffix) {
                return prefix + String(format: "%016llx", UInt64(bitPattern: signed))
            }
            if suffix.allSatisfy(\.isNumber), let unsigned = UInt64(suffix) {
                return prefix + String(format: "%016llx", unsigned)
            }
        }
        var normalized = suffix.lowercased()
        // Hex suffixes shorter than the 64-bit width are the same value
        // unpadded; pad so both spellings compare equal. ObjectIds (24 hex
        // digits) pass through unchanged.
        if normalized.count < 16, normalized.allSatisfy(\.isHexDigit) {
            normalized = String(repeating: "0", count: 16 - normalized.count) + normalized
        }
        return prefix + normalized
    }

    // MARK: - SyncEngine

    func authenticate(account: Account) async throws {
        _ = try await login(account: account, endpoints: Self.endpoints(for: account))
    }

    func fetchSubscriptions(account: Account) async throws -> [ServiceSubscription] {
        let endpoints = try Self.endpoints(for: account)
        let data = try await send(account: account, endpoints: endpoints) { token in
            try self.getRequest("subscription/list", query: [URLQueryItem(name: "output", value: "json")],
                                endpoints: endpoints, token: token)
        }
        let list = try decode(SubscriptionList.self, from: data)
        return try list.subscriptions.map { subscription in
            guard let feedURL = feedURL(for: subscription) else {
                throw SyncEngineError.invalidResponse(
                    "Subscription \(subscription.id) carried no usable feed URL"
                )
            }
            let folders = (subscription.categories ?? []).compactMap { category in
                category.label ?? category.id.split(separator: "/").last.map(String.init)
            }
            return ServiceSubscription(
                serviceFeedID: subscription.id,
                title: subscription.title ?? "",
                feedURL: feedURL,
                siteURL: subscription.htmlUrl.flatMap(URL.init(string:)),
                folders: folders,
                iconURL: subscription.iconUrl.flatMap(Self.absoluteIconURL)
            )
        }
    }

    func fetchEntries(account: Account, cursor: SyncCursor?) async throws -> (entries: [ServiceEntry], cursor: SyncCursor) {
        let endpoints = try Self.endpoints(for: account)
        if endpoints.dialect.usesTwoStepEntryFetch {
            return try await fetchEntriesViaItemIDs(account: account, cursor: cursor, endpoints: endpoints)
        }
        let state = cursor?.decoded(CursorState.self) ?? CursorState()
        // A persisted continuation means the initial backfill is still in
        // progress: resume it and don't stop at previously seen timestamps
        // (deeper pages are older than the cursor's high-water mark by
        // construction).
        let resumingBackfill = state.continuation != nil
        var continuation = state.continuation
        var newestSeen = state.newestSeenMsec
        var collected: [ServiceEntry] = []
        var reachedKnown = false
        var pagesFetched = 0
        var droppedStaleContinuation = false

        while pagesFetched < Self.maxPagesPerPull {
            await paceIfNeeded(endpoints.dialect, isFirstRequest: pagesFetched == 0)
            var query = [
                URLQueryItem(name: "output", value: "json"),
                URLQueryItem(name: "n", value: String(Self.entriesPerPage))
            ]
            if let continuation {
                query.append(URLQueryItem(name: "c", value: continuation))
            }
            let page: StreamContents
            do {
                let data = try await send(account: account, endpoints: endpoints) { token in
                    try self.getRequest("stream/contents/\(Stream.readingList)", query: query,
                                        endpoints: endpoints, token: token)
                }
                page = try decode(StreamContents.self, from: data)
            } catch let error as SyncEngineError {
                // A stale persisted continuation (server pruned the window)
                // is recoverable: restart from the top of the stream once.
                if case .invalidResponse = error, continuation != nil, !droppedStaleContinuation {
                    droppedStaleContinuation = true
                    continuation = nil
                    continue
                }
                throw error
            }
            pagesFetched += 1
            for item in page.items {
                if !resumingBackfill || droppedStaleContinuation,
                   let known = state.newestSeenMsec,
                   let timestamp = Self.timestampMsec(of: item),
                   timestamp < known {
                    // Intentionally overlap the high-water timestamp. Several
                    // entries can share it, so equality is not proof that an
                    // item was seen; merge deduplication removes the overlap.
                    reachedKnown = true
                    break
                }
                if let entry = serviceEntry(from: item) {
                    collected.append(entry)
                }
                if let timestamp = Self.timestampMsec(of: item) {
                    newestSeen = max(newestSeen ?? 0, timestamp)
                }
            }
            continuation = page.continuation
            if reachedKnown || continuation == nil { break }
        }

        // Only the initial backfill carries its continuation forward, and
        // only while budget remains — incremental pulls that overflow the
        // page cap just advance the high-water mark (bounded pull; the
        // reconcile step still aligns state for everything we do hold).
        var nextContinuation: String?
        var remainingBudget: Int?
        let inBackfill = state.newestSeenMsec == nil || resumingBackfill
        if inBackfill && !reachedKnown, let continuation {
            let budget = (state.backfillRemaining ?? Self.initialBackfillPageBudget) - pagesFetched
            if budget > 0 {
                nextContinuation = continuation
                remainingBudget = budget
            }
        }
        let next = CursorState(
            newestSeenMsec: newestSeen,
            continuation: nextContinuation,
            backfillRemaining: remainingBudget
        )
        return (collected, SyncCursor(encoding: next) ?? SyncCursor(payload: "{}"))
    }

    /// The Old Reader's two-step entry pull: page the reading-list through
    /// `stream/items/ids` (the endpoint its unread/starred reconcile already
    /// uses successfully), then POST each page's ids — long form, their
    /// documented requirement — to `stream/items/contents`.
    ///
    /// Cursor semantics are identical to the single-call path: newest-seen
    /// high-water mark plus a bounded, resumable backfill continuation; the
    /// continuation is simply the ids endpoint's, riding the same
    /// `CursorState` fields. Timestamps for the mark come from the contents
    /// items via `timestampMsec(of:)`, exactly like the other dialects, so
    /// the known-item check runs at page granularity after each contents
    /// batch (their contents response order isn't guaranteed to match the
    /// request, so the check scans the whole batch rather than breaking
    /// mid-list).
    private func fetchEntriesViaItemIDs(
        account: Account,
        cursor: SyncCursor?,
        endpoints: Endpoints
    ) async throws -> (entries: [ServiceEntry], cursor: SyncCursor) {
        let state = cursor?.decoded(CursorState.self) ?? CursorState()
        // A persisted continuation means the initial backfill is still in
        // progress: resume it and don't stop at previously seen timestamps
        // (deeper pages are older than the cursor's high-water mark by
        // construction).
        let resumingBackfill = state.continuation != nil
        var continuation = state.continuation
        var newestSeen = state.newestSeenMsec
        var collected: [ServiceEntry] = []
        var reachedKnown = false
        var pagesFetched = 0
        var droppedStaleContinuation = false

        while pagesFetched < Self.maxPagesPerPull {
            await paceIfNeeded(endpoints.dialect, isFirstRequest: pagesFetched == 0)
            var query = [
                URLQueryItem(name: "s", value: Stream.readingList),
                URLQueryItem(name: "n", value: String(Self.entriesPerPage)),
                URLQueryItem(name: "output", value: "json")
            ]
            if let continuation {
                query.append(URLQueryItem(name: "c", value: continuation))
            }
            let page: ItemIDPage
            do {
                let data = try await send(account: account, endpoints: endpoints) { token in
                    try self.getRequest("stream/items/ids", query: query, endpoints: endpoints, token: token)
                }
                page = try decode(ItemIDPage.self, from: data)
            } catch let error as SyncEngineError {
                // A stale persisted continuation (server pruned the window)
                // is recoverable: restart from the top of the stream once.
                if case .invalidResponse = error, continuation != nil, !droppedStaleContinuation {
                    droppedStaleContinuation = true
                    continuation = nil
                    continue
                }
                throw error
            }
            pagesFetched += 1
            let ids = (page.itemRefs ?? []).map { Self.canonicalItemID($0.id) }
            // One page (100 ids) always fits their 1000-id contents cap;
            // the chunk is insurance against a future page-size bump.
            for chunk in SyncHTTP.chunk(ids, size: Self.itemContentsBatchLimit) {
                await paceIfNeeded(endpoints.dialect, isFirstRequest: false)
                let data = try await send(account: account, endpoints: endpoints) { token in
                    try self.postRequest(
                        "stream/items/contents",
                        pairs: chunk.map { ("i", $0) } + [("output", "json")],
                        endpoints: endpoints, token: token
                    )
                }
                let contents = try decode(StreamContents.self, from: data)
                for item in contents.items {
                    if !resumingBackfill || droppedStaleContinuation,
                       let known = state.newestSeenMsec,
                       let timestamp = Self.timestampMsec(of: item),
                       timestamp < known {
                        // Strictly below the mark is known. Equal timestamps
                        // are replayed because another item can share the
                        // boundary; merge deduplication removes the overlap.
                        reachedKnown = true
                        continue
                    }
                    if let entry = serviceEntry(from: item) {
                        collected.append(entry)
                    }
                    if let timestamp = Self.timestampMsec(of: item) {
                        newestSeen = max(newestSeen ?? 0, timestamp)
                    }
                }
            }
            continuation = page.continuation
            if reachedKnown || continuation == nil || ids.isEmpty { break }
        }

        // Same closing rule as the single-call path: only the initial
        // backfill carries its continuation forward, and only while budget
        // remains.
        var nextContinuation: String?
        var remainingBudget: Int?
        let inBackfill = state.newestSeenMsec == nil || resumingBackfill
        if inBackfill && !reachedKnown, let continuation {
            let budget = (state.backfillRemaining ?? Self.initialBackfillPageBudget) - pagesFetched
            if budget > 0 {
                nextContinuation = continuation
                remainingBudget = budget
            }
        }
        let next = CursorState(
            newestSeenMsec: newestSeen,
            continuation: nextContinuation,
            backfillRemaining: remainingBudget
        )
        return (collected, SyncCursor(encoding: next) ?? SyncCursor(payload: "{}"))
    }

    func fetchUnreadIDs(account: Account) async throws -> Set<String> {
        // reading-list minus the read state; deliberately no `ot` filter —
        // BazQux documents it as unreliable for unread queries.
        try await fetchIDs(stream: Stream.readingList, excluding: Stream.read, account: account)
    }

    func fetchStarredIDs(account: Account) async throws -> Set<String> {
        try await fetchIDs(stream: Stream.starred, excluding: nil, account: account)
    }

    func apply(_ operations: [SyncOperation], account: Account) async throws {
        let endpoints = try Self.endpoints(for: account)
        // One short-lived write token covers the whole batch.
        let token = try await writeToken(account: account, endpoints: endpoints)
        for operation in operations {
            switch operation.kind {
            case .markRead:
                try await editTag(add: Stream.read, remove: nil, ids: operation.serviceEntryIDs,
                                  writeToken: token, account: account, endpoints: endpoints)
            case .markUnread:
                try await editTag(add: nil, remove: Stream.read, ids: operation.serviceEntryIDs,
                                  writeToken: token, account: account, endpoints: endpoints)
            case .star:
                try await editTag(add: Stream.starred, remove: nil, ids: operation.serviceEntryIDs,
                                  writeToken: token, account: account, endpoints: endpoints)
            case .unstar:
                try await editTag(add: nil, remove: Stream.starred, ids: operation.serviceEntryIDs,
                                  writeToken: token, account: account, endpoints: endpoints)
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
        let endpoints = try Self.endpoints(for: account)
        let token = try await writeToken(account: account, endpoints: endpoints)
        var pairs = [("quickadd", url.absoluteString)]
        if let token { pairs.append(("T", token)) }
        let data = try await send(account: account, endpoints: endpoints) { auth in
            try self.postRequest("subscription/quickadd", pairs: pairs, endpoints: endpoints, token: auth)
        }
        let result = try decode(QuickAddResult.self, from: data)
        guard let streamID = result.streamId, result.numResults ?? 1 > 0 else {
            throw SyncEngineError.invalidResponse("No feed found at that address")
        }
        // quickadd's echo is minimal (FreshRSS's numeric stream id carries no
        // URL at all); the subscription list is authoritative for title/URLs.
        if let subscription = try await fetchSubscriptions(account: account)
            .first(where: { $0.serviceFeedID == streamID }) {
            return subscription
        }
        return ServiceSubscription(
            serviceFeedID: streamID,
            title: result.streamName ?? (url.host ?? "Feed"),
            feedURL: url
        )
    }

    func unsubscribe(feedID: String, account: Account) async throws {
        let endpoints = try Self.endpoints(for: account)
        try await subscriptionEdit([("ac", "unsubscribe"), ("s", feedID)],
                                   account: account, endpoints: endpoints)
    }

    func rename(feedID: String, to name: String, account: Account) async throws {
        let endpoints = try Self.endpoints(for: account)
        try await subscriptionEdit([("ac", "edit"), ("s", feedID), ("t", name)],
                                   account: account, endpoints: endpoints)
    }

    func setFolders(feedID: String, folders: [String], account: Account) async throws {
        let endpoints = try Self.endpoints(for: account)
        let normalized = Feed.normalizeCategories(folders)
        // Single-folder dialect: degrade to the first requested folder — the
        // capability surface tells the UI to offer no more than that anyway.
        let target = endpoints.dialect.singleFolderOnly ? Array(normalized.prefix(1)) : normalized
        let current = try await fetchSubscriptions(account: account)
            .first(where: { $0.serviceFeedID == feedID })?.folders ?? []
        let currentSet = Set(current)
        let targetSet = Set(target)
        let additions = target.filter { !currentSet.contains($0) }
        let removals = current.filter { !targetSet.contains($0) }
        guard !additions.isEmpty || !removals.isEmpty else { return }

        if endpoints.dialect.singleFolderOnly {
            // One move call (a=new home, r=old): their API relocates rather
            // than composes memberships.
            var pairs = [("ac", "edit"), ("s", feedID)]
            if let addition = additions.first { pairs.append(("a", Stream.label(addition))) }
            if let removal = removals.first { pairs.append(("r", Stream.label(removal))) }
            try await subscriptionEdit(pairs, account: account, endpoints: endpoints)
            return
        }
        // One edit per membership change — the safest shape across dialects
        // (repeated a=/r= support varies).
        for folder in additions {
            try await subscriptionEdit([("ac", "edit"), ("s", feedID), ("a", Stream.label(folder))],
                                       account: account, endpoints: endpoints)
        }
        for folder in removals {
            try await subscriptionEdit([("ac", "edit"), ("s", feedID), ("r", Stream.label(folder))],
                                       account: account, endpoints: endpoints)
        }
    }

    // MARK: - Reconcile id sets

    private func fetchIDs(stream: String, excluding: String?, account: Account) async throws -> Set<String> {
        let endpoints = try Self.endpoints(for: account)
        var result = Set<String>()
        var continuation: String?
        for _ in 0..<Self.maxIDPages {
            // Unlike the other loops, the first page waits too: in a sync
            // pass the id fetches land right on the heels of the stream
            // walk, and that junction was part of the burst The Old Reader
            // throttled.
            await paceIfNeeded(endpoints.dialect, isFirstRequest: false)
            var query = [
                URLQueryItem(name: "s", value: stream),
                URLQueryItem(name: "n", value: String(Self.idsPerPage)),
                URLQueryItem(name: "output", value: "json")
            ]
            if let excluding {
                query.append(URLQueryItem(name: "xt", value: excluding))
            }
            if let continuation {
                query.append(URLQueryItem(name: "c", value: continuation))
            }
            let data = try await send(account: account, endpoints: endpoints) { token in
                try self.getRequest("stream/items/ids", query: query, endpoints: endpoints, token: token)
            }
            let page = try decode(ItemIDPage.self, from: data)
            let refs = page.itemRefs ?? []
            for ref in refs {
                result.insert(Self.canonicalItemID(ref.id))
            }
            continuation = page.continuation
            if continuation == nil || refs.isEmpty { return result }
        }
        // Still paginating at the cap. A thrown pass retries later; a
        // truncated set would mass mark-read everything beyond it.
        throw SyncEngineError.invalidResponse(
            "The \(stream) id list exceeds \(Self.maxIDPages * Self.idsPerPage) items"
        )
    }

    // MARK: - Request pacing

    /// Space follow-up requests on dialects that want it; the first request
    /// of a sequence never waits.
    private func paceIfNeeded(_ dialect: Dialect, isFirstRequest: Bool) async {
        guard !isFirstRequest else { return }
        let pause = dialect.interRequestPauseNanoseconds
        if pause > 0 { await pace(pause) }
    }

    // MARK: - Mutations plumbing

    private func editTag(
        add: String?,
        remove: String?,
        ids: [String],
        writeToken: String?,
        account: Account,
        endpoints: Endpoints
    ) async throws {
        for (index, chunk) in SyncHTTP.chunk(ids, size: Self.editTagBatchLimit).enumerated() {
            await paceIfNeeded(endpoints.dialect, isFirstRequest: index == 0)
            // Re-normalizing here is free insurance that pushed ids agree
            // with whatever form a queued op was persisted with.
            var pairs: [(String, String)] = chunk.map { ("i", Self.canonicalItemID($0)) }
            if let add { pairs.append(("a", add)) }
            if let remove { pairs.append(("r", remove)) }
            if let writeToken { pairs.append(("T", writeToken)) }
            _ = try await send(account: account, endpoints: endpoints) { token in
                try self.postRequest("edit-tag", pairs: pairs, endpoints: endpoints, token: token)
            }
        }
    }

    private func subscriptionEdit(_ pairs: [(String, String)], account: Account, endpoints: Endpoints) async throws {
        var pairs = pairs
        if let token = try await writeToken(account: account, endpoints: endpoints) {
            pairs.append(("T", token))
        }
        _ = try await send(account: account, endpoints: endpoints) { token in
            try self.postRequest("subscription/edit", pairs: pairs, endpoints: endpoints, token: token)
        }
    }

    /// The short-lived `/token` for mutating calls, on dialects that use it.
    /// A missing endpoint (`invalidResponse`) degrades to tokenless POSTs —
    /// those dialects accept them — but auth and rate-limit failures still
    /// propagate.
    private func writeToken(account: Account, endpoints: Endpoints) async throws -> String? {
        guard endpoints.dialect.sendsWriteToken else { return nil }
        do {
            let data = try await send(account: account, endpoints: endpoints) { token in
                try self.getRequest("token", query: [], endpoints: endpoints, token: token)
            }
            let token = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return token.isEmpty ? nil : token
        } catch let error as SyncEngineError {
            if case .invalidResponse = error { return nil }
            throw error
        }
    }

    // MARK: - Auth plumbing

    /// ClientLogin: mint an Auth token from the stored username/password and
    /// cache it in the Keychain next to the password (`apiToken`), where the
    /// authorized-request path finds it.
    @discardableResult
    private func login(account: Account, endpoints: Endpoints) async throws -> String {
        guard let username = account.username, !username.isEmpty else {
            throw SyncEngineError.authenticationRequired
        }
        guard let credential = try? credentialStore.credential(for: account.id),
              let password = credential.password, !password.isEmpty else {
            throw SyncEngineError.authenticationRequired
        }
        var request = URLRequest(url: endpoints.loginURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // The Old Reader requires client/accountType/service; the other
        // dialects ignore the extras, so one shape serves all three.
        request.httpBody = SyncHTTP.formEncoded([
            ("client", "NewsApp"),
            ("accountType", "HOSTED_OR_GOOGLE"),
            ("service", "reader"),
            ("Email", username),
            ("Passwd", password)
        ])
        let (data, response) = try await transport.send(request)
        if let accessError = Self.bazQuxAccessError(from: response, dialect: endpoints.dialect) {
            throw accessError
        }
        switch response.statusCode {
        case 200...299:
            break
        case 401, 403:
            throw SyncEngineError.authenticationRequired
        case 429:
            throw SyncEngineError.rateLimited(until: SyncHTTP.retryAfterDate(from: response))
        default:
            throw SyncEngineError.invalidResponse("HTTP \(response.statusCode)")
        }
        guard let body = String(data: data, encoding: .utf8),
              let line = body.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("Auth=") }),
              line.count > 5 else {
            throw SyncEngineError.invalidResponse("ClientLogin response carried no Auth token")
        }
        let token = String(line.dropFirst("Auth=".count))
        var updated = credential
        updated.apiToken = token
        try? credentialStore.save(updated, for: account.id)
        return token
    }

    /// Perform an authorized request, transparently re-minting the
    /// ClientLogin token once on 401/403 (BazQux tokens expire after ~14
    /// days, PRD §4). A rejected login remains an authentication error; a
    /// fresh token followed by another 403 is an access-policy error.
    private func send(
        account: Account,
        endpoints: Endpoints,
        makeRequest: (String) throws -> URLRequest
    ) async throws -> Data {
        let token: String
        if let stored = (try? credentialStore.credential(for: account.id))?.apiToken, !stored.isEmpty {
            token = stored
        } else {
            token = try await login(account: account, endpoints: endpoints)
        }
        let request = try makeRequest(token)
        // Path only (never the query, which can carry stream ids): enough to
        // identify the failing endpoint in the log without leaking anything.
        let endpoint = request.url?.path ?? "?"
        let (data, response) = try await transport.send(request)
        switch response.statusCode {
        case 200...299:
            return data
        case 401, 403:
            let fresh = try await login(account: account, endpoints: endpoints)
            let (retryData, retryResponse) = try await transport.send(makeRequest(fresh))
            switch retryResponse.statusCode {
            case 200...299:
                return retryData
            case 401:
                throw SyncEngineError.authenticationRequired
            case 403:
                // ClientLogin just accepted the stored username/password and
                // minted a fresh token. A second 403 is therefore access
                // policy, not a reason to ask for the same password again.
                throw SyncEngineError.serviceAccessRequired(
                    service: endpoints.dialect.serviceName,
                    reason: .accessDenied
                )
            case 429, 503:
                throw SyncEngineError.rateLimited(until: SyncHTTP.retryAfterDate(from: retryResponse))
            default:
                throw SyncEngineError.invalidResponse("HTTP \(retryResponse.statusCode) from \(endpoint)")
            }
        case 429, 503:
            // 503 (+ optional Retry-After) is the other spelling of "back
            // off" — some hosted services throttle with it instead of 429.
            throw SyncEngineError.rateLimited(until: SyncHTTP.retryAfterDate(from: response))
        default:
            throw SyncEngineError.invalidResponse("HTTP \(response.statusCode) from \(endpoint)")
        }
    }

    /// BazQux documents these headers specifically so clients can separate
    /// commercial account state from bad credentials. Other GReader-family
    /// servers expose no equivalent signal and keep their existing auth
    /// recovery behavior.
    private static func bazQuxAccessError(
        from response: HTTPURLResponse,
        dialect: Dialect
    ) -> SyncEngineError? {
        guard dialect == .bazqux,
              let rawReason = response.value(forHTTPHeaderField: "X-BQ-LoginErrorReason") else {
            return nil
        }
        switch rawReason.lowercased() {
        case "freetrialexpired":
            return .serviceAccessRequired(service: dialect.serviceName, reason: .trialExpired)
        case "yearsubscriptionexpired":
            return .serviceAccessRequired(service: dialect.serviceName, reason: .subscriptionExpired)
        default:
            return nil
        }
    }

    // MARK: - Request building

    /// Stream paths contain literal slashes (`stream/contents/user/-/…`),
    /// which every dialect serves unencoded — so URLs are composed as
    /// strings rather than through appendPathComponent's escaping.
    private func getRequest(_ path: String, query: [URLQueryItem], endpoints: Endpoints, token: String) throws -> URLRequest {
        guard var components = URLComponents(string: endpoints.apiRoot.absoluteString + "/" + path) else {
            throw SyncEngineError.invalidResponse("Malformed request path \(path)")
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw SyncEngineError.invalidResponse("Malformed request path \(path)")
        }
        var request = URLRequest(url: url)
        request.setValue("GoogleLogin auth=\(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func postRequest(_ path: String, pairs: [(String, String)], endpoints: Endpoints, token: String) throws -> URLRequest {
        guard let url = URL(string: endpoints.apiRoot.absoluteString + "/" + path) else {
            throw SyncEngineError.invalidResponse("Malformed request path \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("GoogleLogin auth=\(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = SyncHTTP.formEncoded(pairs)
        return request
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try SyncHTTP.decode(type, from: data, service: "Reader API")
    }

    // MARK: - Wire types

    /// Incremental position. `newestSeenMsec` is the high-water mark for the
    /// newest-first reading-list scan; `continuation` (+ remaining page
    /// budget) survives only while the initial backfill is still walking the
    /// archive.
    private struct CursorState: Codable {
        var newestSeenMsec: Int64?
        var continuation: String?
        var backfillRemaining: Int?
    }

    private struct SubscriptionList: Decodable {
        let subscriptions: [Subscription]

        struct Subscription: Decodable {
            let id: String
            let title: String?
            let categories: [Category]?
            let url: String?
            let htmlUrl: String?
            let iconUrl: String?

            struct Category: Decodable {
                let id: String
                let label: String?
            }
        }
    }

    private struct StreamContents: Decodable {
        let items: [Item]
        let continuation: String?

        struct Item: Decodable {
            let id: String
            let title: String?
            let published: Double?
            let crawlTimeMsec: String?
            let timestampUsec: String?
            let canonical: [Link]?
            let alternate: [Link]?
            let summary: Content?
            let content: Content?
            let author: String?
            let origin: Origin?
            let categories: [String]?
            let enclosure: [Enclosure]?

            struct Link: Decodable { let href: String? }
            struct Content: Decodable { let content: String? }
            struct Origin: Decodable { let streamId: String? }
            struct Enclosure: Decodable {
                let href: String?
                let type: String?
            }
        }
    }

    private struct QuickAddResult: Decodable {
        let streamId: String?
        let streamName: String?
        let numResults: Int?
    }

    private struct ItemIDPage: Decodable {
        let itemRefs: [Ref]?
        let continuation: String?

        /// Some dialects serialize the short-form id as a JSON number.
        struct Ref: Decodable {
            let id: String

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let string = try? container.decode(String.self, forKey: .id) {
                    id = string
                } else {
                    id = String(try container.decode(Int64.self, forKey: .id))
                }
            }

            private enum CodingKeys: String, CodingKey { case id }
        }
    }

    // MARK: - Item mapping

    private func serviceEntry(from item: StreamContents.Item) -> ServiceEntry? {
        // Entries with no origin can't be attributed to a subscription and
        // would be dropped by the merge anyway.
        guard let streamID = item.origin?.streamId else { return nil }
        let canonicalID = Self.canonicalItemID(item.id)
        let link = item.canonical?.first?.href ?? item.alternate?.first?.href
        let categories = item.categories ?? []
        func hasState(_ suffix: String) -> Bool {
            categories.contains { $0.hasSuffix(suffix) }
        }
        return ServiceEntry(
            serviceEntryID: canonicalID,
            serviceFeedID: streamID,
            externalID: link ?? canonicalID,
            title: item.title ?? "",
            link: link,
            summary: item.summary?.content,
            contentHTML: item.content?.content,
            author: item.author,
            publishedAt: item.published.map { Date(timeIntervalSince1970: $0) },
            imageURL: item.enclosure?.first(where: { ($0.type ?? "").hasPrefix("image") })?.href,
            isRead: hasState("state/com.google/read"),
            isStarred: hasState("state/com.google/starred")
        )
    }

    /// Ordering key for the newest-first scan: crawl time when the dialect
    /// reports it (what the stream actually sorts by), falling back through
    /// the microsecond timestamp to the published date.
    private static func timestampMsec(of item: StreamContents.Item) -> Int64? {
        if let msec = item.crawlTimeMsec.flatMap({ Int64($0) }) { return msec }
        if let usec = item.timestampUsec.flatMap({ Int64($0) }) { return usec / 1000 }
        if let published = item.published { return Int64(published * 1000) }
        return nil
    }

    /// The Old Reader serves protocol-relative icon URLs ("//…").
    private static func absoluteIconURL(_ raw: String) -> URL? {
        URL(string: raw.hasPrefix("//") ? "https:" + raw : raw)
    }

    /// `Feed.feedURL` is required locally but the dialects disagree on where
    /// the URL lives: `url` when reported, else a `feed/https://…` stream id
    /// (BazQux), else the site URL as a last resort. A subscription with no
    /// resolvable URL at all fails the snapshot so reconciliation cannot
    /// mistake a malformed record for an unsubscribe.
    private func feedURL(for subscription: SubscriptionList.Subscription) -> URL? {
        if let url = subscription.url.flatMap(URL.init(string:)), url.host != nil {
            return url
        }
        if subscription.id.hasPrefix("feed/http"),
           let url = URL(string: String(subscription.id.dropFirst("feed/".count))), url.host != nil {
            return url
        }
        if let url = subscription.htmlUrl.flatMap(URL.init(string:)), url.host != nil {
            return url
        }
        return nil
    }
}

// MARK: - Folder capability (PRD §5.3)

extension GReaderEngine: FolderCapabilityReporting {
    func folderEditCapability(for account: Account) -> FolderEditCapability {
        guard let endpoints = try? Self.endpoints(for: account) else { return .multipleFolders }
        return endpoints.dialect.singleFolderOnly ? .singleFolder : .multipleFolders
    }
}
