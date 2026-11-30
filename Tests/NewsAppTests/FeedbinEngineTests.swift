import XCTest
@testable import NewsApp

/// FeedbinEngine protocol-level coverage, all offline against scripted
/// transcripts: auth, subscription/tagging parsing, entry mapping, paging
/// with the since-cursor, id-set fetches, batched state pushes, subscription
/// management request shapes, and error mapping. Plus one integration-style
/// pass through FeedStore.syncServiceAccount with the real engine wired to a
/// fixture transport.
@MainActor
final class FeedbinEngineTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private struct Context {
        let engine: FeedbinEngine
        let transport: MockSyncTransport
        let credentials: InMemoryAccountCredentialStore
        let account: Account
    }

    private func makeContext(password: String? = "s3cret") -> Context {
        let transport = MockSyncTransport()
        let credentials = InMemoryAccountCredentialStore()
        let account = Account(kind: .feedbin, label: "Feedbin (test)", username: "user@example.com")
        if let password {
            try? credentials.save(AccountCredential(password: password), for: account.id)
        }
        return Context(
            engine: FeedbinEngine(credentialStore: credentials, transport: transport),
            transport: transport,
            credentials: credentials,
            account: account
        )
    }

    // MARK: - Auth

    func testAuthenticateSendsBasicAuthToAuthenticationEndpoint() async throws {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(200, body: "{}", for: $0) }

        try await context.engine.authenticate(account: context.account)

        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.feedbin.com/v2/authentication.json")
        XCTAssertEqual(request.httpMethod, "GET")
        let expected = "Basic " + Data("user@example.com:s3cret".utf8).base64EncodedString()
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), expected)
        XCTAssertEqual(context.transport.requests.count, 2)
        XCTAssertEqual(
            context.transport.requests.last?.url?.absoluteString,
            "https://api.feedbin.com/v2/entries.json?per_page=1",
            "Credential validation also checks that the account may access sync data"
        )
    }

    func testAuthenticateRejectionMapsToAuthenticationRequired() async {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(401, for: $0) }

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("401 must throw")
        } catch {
            XCTAssertEqual(error as? SyncEngineError, .authenticationRequired)
        }
    }

    func testMissingCredentialFailsWithoutNetworkTraffic() async {
        let context = makeContext(password: nil)

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("No stored secret must throw")
        } catch {
            XCTAssertEqual(error as? SyncEngineError, .authenticationRequired)
        }
        XCTAssertTrue(context.transport.requests.isEmpty, "No secret, no request")
    }

    func testAuthenticateSeparatesInactiveAccountFromBadCredentials() async {
        let context = makeContext()
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/authentication.json") {
                return MockSyncTransport.response(200, for: request)
            }
            return MockSyncTransport.response(403, for: request)
        }

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("A suspended account must fail the protected access probe")
        } catch {
            XCTAssertEqual(
                error as? SyncEngineError,
                .serviceAccessRequired(service: "Feedbin", reason: .accountInactive)
            )
        }
    }

    // MARK: - Subscriptions + folders

    func testFetchSubscriptionsMergesTaggingsIntoFolders() async throws {
        let context = makeContext()
        let subscriptionsJSON = """
        [
          {"id": 525, "created_at": "2026-01-02T03:04:05.000000Z", "feed_id": 47,
           "title": "Tech Weekly", "feed_url": "https://tech.example.com/feed.xml",
           "site_url": "https://tech.example.com/"},
          {"id": 526, "created_at": "2026-01-03T03:04:05.000000Z", "feed_id": 48,
           "title": null, "feed_url": "https://plain.example.com/rss", "site_url": null}
        ]
        """
        let taggingsJSON = """
        [
          {"id": 4, "feed_id": 47, "name": "Tech"},
          {"id": 5, "feed_id": 47, "name": "Reading"},
          {"id": 6, "feed_id": 999, "name": "Elsewhere"}
        ]
        """
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/subscriptions.json") {
                return MockSyncTransport.response(200, body: subscriptionsJSON, for: request)
            }
            if path.hasSuffix("/taggings.json") {
                return MockSyncTransport.response(200, body: taggingsJSON, for: request)
            }
            return MockSyncTransport.response(404, for: request)
        }

        let subscriptions = try await context.engine.fetchSubscriptions(account: context.account)

        XCTAssertEqual(subscriptions.count, 2)
        let first = try XCTUnwrap(subscriptions.first { $0.serviceFeedID == "47" })
        XCTAssertEqual(first.title, "Tech Weekly")
        XCTAssertEqual(first.feedURL.absoluteString, "https://tech.example.com/feed.xml")
        XCTAssertEqual(first.siteURL?.absoluteString, "https://tech.example.com/")
        XCTAssertEqual(first.folders, ["Tech", "Reading"])
        let second = try XCTUnwrap(subscriptions.first { $0.serviceFeedID == "48" })
        XCTAssertEqual(second.title, "")
        XCTAssertEqual(second.folders, [])
        XCTAssertNil(second.siteURL)
    }

    func testMalformedSubscriptionURLFailsTheWholeSnapshot() async {
        let context = makeContext()
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/subscriptions.json") {
                return MockSyncTransport.response(
                    200,
                    body: #"[{"id":1,"feed_id":47,"feed_url":"not a URL"}]"#,
                    for: request
                )
            }
            return MockSyncTransport.response(200, body: "[]", for: request)
        }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("A partial snapshot must not be returned")
        } catch let error as SyncEngineError {
            guard case .invalidResponse = error else { return XCTFail("Unexpected error: \(error)") }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Entries

    func testFetchEntriesMapsEntryFieldsToServiceEntry() async throws {
        let context = makeContext()
        let entriesJSON = """
        [
          {"id": 2086, "feed_id": 47, "title": "Big News",
           "url": "https://tech.example.com/2086",
           "author": "Jane Writer",
           "content": "<p>Full body</p>", "summary": "Short take",
           "published": "2026-07-01T10:00:00.000000Z",
           "created_at": "2026-07-02T15:33:38.449047Z",
           "images": {"original_url": "https://tech.example.com/full.jpg",
                      "size_1": {"cdn_url": "https://cdn.example.com/small.jpg", "width": 542, "height": 304}}},
          {"id": 2087, "feed_id": 47, "title": null, "url": null,
           "author": null, "content": null, "summary": null,
           "published": null, "created_at": "2026-07-02T15:00:00.000000Z"}
        ]
        """
        context.transport.responder = { MockSyncTransport.response(200, body: entriesJSON, for: $0) }

        let (entries, _) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        XCTAssertEqual(entries.count, 2)
        let full = try XCTUnwrap(entries.first { $0.serviceEntryID == "2086" })
        XCTAssertEqual(full.serviceFeedID, "47")
        XCTAssertEqual(full.externalID, "https://tech.example.com/2086", "Item identity falls back to the url")
        XCTAssertEqual(full.title, "Big News")
        XCTAssertEqual(full.link, "https://tech.example.com/2086")
        XCTAssertEqual(full.summary, "Short take")
        XCTAssertEqual(full.contentHTML, "<p>Full body</p>")
        XCTAssertEqual(full.author, "Jane Writer")
        XCTAssertEqual(full.publishedAt, Date(timeIntervalSince1970: 1_782_900_000))
        XCTAssertEqual(full.imageURL, "https://cdn.example.com/small.jpg", "Prefers the sized CDN image")
        let sparse = try XCTUnwrap(entries.first { $0.serviceEntryID == "2087" })
        XCTAssertEqual(sparse.externalID, "2087", "No url: identity falls back to the service id")
        XCTAssertEqual(sparse.title, "")
        XCTAssertNil(sparse.publishedAt)
        // Request shape: page one, per_page, extended metadata, no since yet.
        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertEqual(request.url?.path, "/v2/entries.json")
        XCTAssertEqual(MockSyncTransport.queryValue("page", of: request), "1")
        XCTAssertEqual(MockSyncTransport.queryValue("per_page", of: request), "100")
        XCTAssertEqual(MockSyncTransport.queryValue("mode", of: request), "extended")
        XCTAssertNil(MockSyncTransport.queryValue("since", of: request))
    }

    /// One full page of generated entries; created_at descends with index so
    /// entry `startID` is the newest. nonisolated: responders run on the
    /// engine's (nonisolated) task, not the test's main actor.
    private nonisolated func entriesPage(startID: Int, count: Int) -> String {
        let entries = (0..<count).map { offset in
            let id = startID - offset
            let minute = 50 - (id / 60) % 50
            let second = 59 - id % 60
            return """
            {"id": \(id), "feed_id": 47, "title": "Entry \(id)", "url": "https://tech.example.com/\(id)",
             "created_at": "2026-07-02T15:\(String(format: "%02d", minute)):\(String(format: "%02d", second)).\(String(format: "%06d", id % 1_000_000))Z"}
            """
        }
        return "[\(entries.joined(separator: ","))]"
    }

    func testFetchEntriesPaginatesUntilShortPage() async throws {
        let context = makeContext()
        context.transport.responder = { request in
            let page = MockSyncTransport.queryValue("page", of: request)
            if page == "1" {
                return MockSyncTransport.response(200, body: self.entriesPage(startID: 500, count: 100), for: request)
            }
            return MockSyncTransport.response(200, body: self.entriesPage(startID: 400, count: 3), for: request)
        }

        let (entries, _) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        XCTAssertEqual(entries.count, 103, "Short page two ends the pull")
        XCTAssertEqual(
            context.transport.requests.compactMap { MockSyncTransport.queryValue("page", of: $0) },
            ["1", "2"]
        )
    }

    func testFetchEntriesInitialPullBoundedAtPageCap() async throws {
        let context = makeContext()
        context.transport.responder = { request in
            let page = Int(MockSyncTransport.queryValue("page", of: request) ?? "1") ?? 1
            return MockSyncTransport.response(
                200, body: self.entriesPage(startID: 10_000 - page * 200, count: 100), for: request
            )
        }

        let (entries, _) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        XCTAssertEqual(entries.count, 500, "Initial import is bounded, the service keeps the archive")
        XCTAssertEqual(context.transport.requests.count, FeedbinEngine.maxPagesPerPull)
    }

    func testCursorRoundTripsSinceThroughCodableState() async throws {
        let context = makeContext()
        let newest = "2026-07-02T15:33:38.449047Z"
        let firstPage = """
        [
          {"id": 10, "feed_id": 47, "title": "Older", "url": "https://x.example.com/10",
           "created_at": "2026-07-01T09:00:00.000000Z"},
          {"id": 11, "feed_id": 47, "title": "Newest", "url": "https://x.example.com/11",
           "created_at": "\(newest)"}
        ]
        """
        context.transport.responder = { MockSyncTransport.response(200, body: firstPage, for: $0) }
        let (_, cursor) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        // The cursor survives persistence exactly (it round-trips through
        // sync_cursors.json in production).
        let revived = try JSONDecoder().decode(SyncCursor.self, from: JSONEncoder().encode(cursor))
        XCTAssertEqual(revived, cursor)

        context.transport.responder = { MockSyncTransport.response(200, body: "[]", for: $0) }
        let (empty, next) = try await context.engine.fetchEntries(account: context.account, cursor: revived)

        XCTAssertTrue(empty.isEmpty)
        let request = try XCTUnwrap(context.transport.requests.last)
        XCTAssertEqual(MockSyncTransport.queryValue("since", of: request), newest,
                       "since is the newest created_at, verbatim — no precision lost")
        XCTAssertEqual(next, revived, "An empty pull keeps the cursor put")
    }

    // MARK: - Reconcile id sets

    func testFetchUnreadAndStarredIDs() async throws {
        let context = makeContext()
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/unread_entries.json") {
                return MockSyncTransport.response(200, body: "[4088, 4089, 4090]", for: request)
            }
            if path.hasSuffix("/starred_entries.json") {
                return MockSyncTransport.response(200, body: "[4090]", for: request)
            }
            return MockSyncTransport.response(404, for: request)
        }

        let unread = try await context.engine.fetchUnreadIDs(account: context.account)
        let starred = try await context.engine.fetchStarredIDs(account: context.account)

        XCTAssertEqual(unread, ["4088", "4089", "4090"])
        XCTAssertEqual(starred, ["4090"])
    }

    // MARK: - State pushes

    func testApplyMarkReadChunksAtDocumentedLimit() async throws {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(200, body: "[]", for: $0) }
        let ids = (1...1500).map(String.init)
        let operation = SyncOperation(accountID: context.account.id, kind: .markRead, serviceEntryIDs: ids)

        try await context.engine.apply([operation], account: context.account)

        let requests = context.transport.requests
        XCTAssertEqual(requests.count, 2, "1500 ids split at the documented 1000-id cap")
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "DELETE" },
                      "Feedbin marks read by deleting from the unread set")
        XCTAssertTrue(requests.allSatisfy { $0.url?.path == "/v2/unread_entries.json" })
        let firstBatch = MockSyncTransport.jsonBody(of: requests[0])?["unread_entries"] as? [Int]
        let secondBatch = MockSyncTransport.jsonBody(of: requests[1])?["unread_entries"] as? [Int]
        XCTAssertEqual(firstBatch?.count, 1000)
        XCTAssertEqual(secondBatch?.count, 500)
        XCTAssertEqual(Set(firstBatch ?? []).union(secondBatch ?? []), Set(1...1500))
    }

    func testApplyRoutesEachStateKindToItsEndpoint() async throws {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(200, body: "[]", for: $0) }
        let operations = [
            SyncOperation(accountID: context.account.id, kind: .markRead, serviceEntryIDs: ["1"]),
            SyncOperation(accountID: context.account.id, kind: .markUnread, serviceEntryIDs: ["2"]),
            SyncOperation(accountID: context.account.id, kind: .star, serviceEntryIDs: ["3"]),
            SyncOperation(accountID: context.account.id, kind: .unstar, serviceEntryIDs: ["4"])
        ]

        try await context.engine.apply(operations, account: context.account)

        let shapes = context.transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }
        XCTAssertEqual(shapes, [
            "DELETE /v2/unread_entries.json",
            "POST /v2/unread_entries.json",
            "POST /v2/starred_entries.json",
            "DELETE /v2/starred_entries.json"
        ])
        XCTAssertEqual(MockSyncTransport.jsonBody(of: context.transport.requests[2])?["starred_entries"] as? [Int], [3])
    }

    // MARK: - Subscription management

    private static let subscription525JSON = """
    {"id": 525, "created_at": "2026-01-02T03:04:05.000000Z", "feed_id": 47,
     "title": "Tech Weekly", "feed_url": "https://tech.example.com/feed.xml",
     "site_url": "https://tech.example.com/"}
    """

    func testSubscribePostsFeedURLAndMapsResult() async throws {
        let context = makeContext()
        context.transport.responder = {
            MockSyncTransport.response(201, body: Self.subscription525JSON, for: $0)
        }

        let subscription = try await context.engine.subscribe(
            url: URL(string: "https://tech.example.com/feed.xml")!, account: context.account
        )

        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v2/subscriptions.json")
        XCTAssertEqual(MockSyncTransport.jsonBody(of: request)?["feed_url"] as? String,
                       "https://tech.example.com/feed.xml")
        XCTAssertEqual(subscription.serviceFeedID, "47")
        XCTAssertEqual(subscription.title, "Tech Weekly")
    }

    func testSubscribeMultipleChoicesResolvesToFirstFeed() async throws {
        let context = makeContext()
        let choicesJSON = """
        [{"feed_url": "https://tech.example.com/feed.xml", "title": "Main"},
         {"feed_url": "https://tech.example.com/comments.xml", "title": "Comments"}]
        """
        context.transport.responder = { request in
            let posted = MockSyncTransport.jsonBody(of: request)?["feed_url"] as? String
            if posted == "https://tech.example.com/" {
                return MockSyncTransport.response(300, body: choicesJSON, for: request)
            }
            return MockSyncTransport.response(201, body: Self.subscription525JSON, for: request)
        }

        let subscription = try await context.engine.subscribe(
            url: URL(string: "https://tech.example.com/")!, account: context.account
        )

        XCTAssertEqual(context.transport.requests.count, 2)
        XCTAssertEqual(
            MockSyncTransport.jsonBody(of: context.transport.requests[1])?["feed_url"] as? String,
            "https://tech.example.com/feed.xml",
            "A 300 resolves once to the first discovered feed"
        )
        XCTAssertEqual(subscription.serviceFeedID, "47")
    }

    func testSubscribeNoFeedFoundThrowsInvalidResponse() async {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(404, for: $0) }

        do {
            _ = try await context.engine.subscribe(url: URL(string: "https://nofeed.example.com/")!,
                                                   account: context.account)
            XCTFail("404 must throw")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
    }

    func testUnsubscribeResolvesSubscriptionIDFromFeedID() async throws {
        let context = makeContext()
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/subscriptions.json") {
                return MockSyncTransport.response(200, body: "[\(Self.subscription525JSON)]", for: request)
            }
            return MockSyncTransport.response(204, for: request)
        }

        try await context.engine.unsubscribe(feedID: "47", account: context.account)

        let deletion = try XCTUnwrap(context.transport.requests.last)
        XCTAssertEqual(deletion.httpMethod, "DELETE")
        XCTAssertEqual(deletion.url?.path, "/v2/subscriptions/525.json",
                       "Deletes by subscription id, resolved from the feed id")
    }

    func testUnsubscribeUnknownFeedIsIdempotent() async throws {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(200, body: "[]", for: $0) }

        try await context.engine.unsubscribe(feedID: "47", account: context.account)

        XCTAssertEqual(context.transport.requests.count, 1, "Already gone on the service: nothing to delete")
    }

    func testRenamePatchesSubscriptionTitle() async throws {
        let context = makeContext()
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/subscriptions.json") {
                return MockSyncTransport.response(200, body: "[\(Self.subscription525JSON)]", for: request)
            }
            return MockSyncTransport.response(200, body: Self.subscription525JSON, for: request)
        }

        try await context.engine.rename(feedID: "47", to: "Renamed Weekly", account: context.account)

        let patch = try XCTUnwrap(context.transport.requests.last)
        XCTAssertEqual(patch.httpMethod, "PATCH")
        XCTAssertEqual(patch.url?.path, "/v2/subscriptions/525.json")
        XCTAssertEqual(MockSyncTransport.jsonBody(of: patch)?["title"] as? String, "Renamed Weekly")
    }

    func testSetFoldersCreatesMissingAndDeletesStaleTaggings() async throws {
        let context = makeContext()
        let taggingsJSON = """
        [{"id": 4, "feed_id": 47, "name": "Tech"},
         {"id": 5, "feed_id": 47, "name": "Old"},
         {"id": 6, "feed_id": 99, "name": "Other Feed"}]
        """
        context.transport.responder = { request in
            if request.httpMethod == "GET", (request.url?.path ?? "").hasSuffix("/taggings.json") {
                return MockSyncTransport.response(200, body: taggingsJSON, for: request)
            }
            return MockSyncTransport.response(201, body: "{}", for: request)
        }

        try await context.engine.setFolders(feedID: "47", folders: ["Tech", "News"], account: context.account)

        let mutations = context.transport.requests.filter { $0.httpMethod != "GET" }
        XCTAssertEqual(mutations.count, 2, "Kept folder untouched; one create, one delete")
        let creation = try XCTUnwrap(mutations.first { $0.httpMethod == "POST" })
        XCTAssertEqual(creation.url?.path, "/v2/taggings.json")
        XCTAssertEqual(MockSyncTransport.jsonBody(of: creation)?["name"] as? String, "News")
        XCTAssertEqual(MockSyncTransport.jsonBody(of: creation)?["feed_id"] as? Int, 47)
        let deletion = try XCTUnwrap(mutations.first { $0.httpMethod == "DELETE" })
        XCTAssertEqual(deletion.url?.path, "/v2/taggings/5.json", "Stale folder goes by tagging id")
    }

    // MARK: - Error mapping

    func testRateLimitedResponseMapsRetryAfter() async {
        let context = makeContext()
        context.transport.responder = {
            MockSyncTransport.response(429, headers: ["Retry-After": "120"], for: $0)
        }

        do {
            _ = try await context.engine.fetchUnreadIDs(account: context.account)
            XCTFail("429 must throw")
        } catch {
            guard case .rateLimited(let until) = error as? SyncEngineError else {
                return XCTFail("Expected rateLimited, got \(error)")
            }
            XCTAssertEqual(until?.timeIntervalSinceNow ?? 0, 120, accuracy: 10)
        }
    }

    func testForbiddenResponseMapsToInactiveAccount() async {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(403, for: $0) }

        do {
            _ = try await context.engine.fetchUnreadIDs(account: context.account)
            XCTFail("403 must throw")
        } catch {
            XCTAssertEqual(
                error as? SyncEngineError,
                .serviceAccessRequired(service: "Feedbin", reason: .accountInactive)
            )
        }
    }

    func testServiceUnavailableMapsToRateLimitedWithRetryAfter() async {
        let context = makeContext()
        context.transport.responder = {
            MockSyncTransport.response(503, headers: ["Retry-After": "60"], for: $0)
        }

        do {
            _ = try await context.engine.fetchUnreadIDs(account: context.account)
            XCTFail("503 must throw")
        } catch {
            guard case .rateLimited(let until) = error as? SyncEngineError else {
                return XCTFail("Expected rateLimited, got \(error)")
            }
            XCTAssertEqual(until?.timeIntervalSinceNow ?? 0, 60, accuracy: 10)
        }
    }

    func testMalformedJSONThrowsInvalidResponseNotACrash() async {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(200, body: "<html>oops</html>", for: $0) }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("Malformed body must throw")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
    }

    // MARK: - Integration through FeedStore

    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FeedbinEngineTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    /// The full sync pass against the real engine and a fixture transcript:
    /// queued push delivered before the pull, subscription materialized with
    /// its folder, entries landing as Articles with serviceEntryID set, and
    /// read/star reconciled from the service's id sets.
    func testFixtureBackedSyncPassLandsServiceArticles() async throws {
        let store = makeStore()
        let account = store.accountsStore.addAccount(
            kind: .feedbin, label: "Feedbin (test)", username: "user@example.com"
        )
        try store.accountsStore.credentialStore.save(AccountCredential(password: "pw"), for: account.id)
        let transport = MockSyncTransport()
        transport.responder = { request in
            let path = request.url?.path ?? ""
            switch true {
            case path.hasSuffix("/subscriptions.json"):
                return MockSyncTransport.response(200, body: """
                [{"id": 525, "feed_id": 101, "title": "Service Feed",
                  "feed_url": "https://service.example.com/rss.xml",
                  "site_url": "https://service.example.com/"}]
                """, for: request)
            case path.hasSuffix("/taggings.json"):
                return MockSyncTransport.response(200, body: """
                [{"id": 9, "feed_id": 101, "name": "Tech"}]
                """, for: request)
            case path.hasSuffix("/entries.json"):
                return MockSyncTransport.response(200, body: """
                [{"id": 2001, "feed_id": 101, "title": "First Story",
                  "url": "https://service.example.com/1", "content": "<p>One</p>",
                  "published": "2026-07-01T10:00:00.000000Z",
                  "created_at": "2026-07-02T10:00:00.000000Z"},
                 {"id": 2002, "feed_id": 101, "title": "Second Story",
                  "url": "https://service.example.com/2", "content": "<p>Two</p>",
                  "published": "2026-07-01T11:00:00.000000Z",
                  "created_at": "2026-07-02T11:00:00.000000Z"}]
                """, for: request)
            case path.hasSuffix("/unread_entries.json") && request.httpMethod == "GET":
                return MockSyncTransport.response(200, body: "[2001]", for: request)
            case path.hasSuffix("/unread_entries.json"):
                return MockSyncTransport.response(200, body: "[3001]", for: request)
            case path.hasSuffix("/starred_entries.json"):
                return MockSyncTransport.response(200, body: "[2002]", for: request)
            default:
                return MockSyncTransport.response(404, for: request)
            }
        }
        store.accountsStore.engineRegistry.register(
            FeedbinEngine(credentialStore: store.accountsStore.credentialStore, transport: transport),
            for: .feedbin
        )
        // A queued local change from "before" this pass: push-before-pull
        // must deliver it through the real wire format.
        store.accountsStore.operationQueue.enqueueStateChange(
            .markRead, serviceEntryIDs: ["3001"], accountID: account.id
        )

        await store.syncServiceAccount(account)

        // Push drained first, as a DELETE against the unread set.
        let push = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(push.httpMethod, "DELETE")
        XCTAssertEqual(push.url?.path, "/v2/unread_entries.json")
        XCTAssertEqual(MockSyncTransport.jsonBody(of: push)?["unread_entries"] as? [Int], [3001])
        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty)

        // Subscription materialized with folder → category.
        let feed = try XCTUnwrap(store.feeds.first { $0.accountID == account.id })
        XCTAssertEqual(feed.serviceFeedID, "101")
        XCTAssertEqual(feed.name, "Service Feed")
        XCTAssertEqual(feed.categories, ["Tech"])

        // Entries landed as Articles carrying the service entry id, then
        // reconciled against the unread/starred sets.
        let articles = store.articlesByFeed[feed.id] ?? []
        XCTAssertEqual(articles.count, 2)
        let byEntryID = Dictionary(uniqueKeysWithValues: articles.compactMap { article in
            article.serviceEntryID.map { ($0, article) }
        })
        XCTAssertEqual(byEntryID["2001"]?.isRead, false)
        XCTAssertEqual(byEntryID["2001"]?.externalID, "https://service.example.com/1")
        XCTAssertEqual(byEntryID["2002"]?.isRead, true)
        XCTAssertEqual(byEntryID["2002"]?.isStarred, true)
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 1)

        // Cursor advanced to the newest created_at, status stamped.
        let cursor = try XCTUnwrap(store.accountsStore.cursor(for: account.id))
        XCTAssertTrue(cursor.payload.contains("2026-07-02T11:00:00.000000Z"))
        guard case .synced = store.accountsStore.status(for: account.id) else {
            return XCTFail("Completed pass must report synced")
        }
    }
}
