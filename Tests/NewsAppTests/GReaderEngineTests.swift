import XCTest
@testable import NewsApp

/// GReaderEngine protocol-level coverage, all offline: ClientLogin and the
/// transparent once-only re-auth, per-host endpoint resolution, the item id
/// dual-form normalization, stream paging with the continuation cursor,
/// unread/starred id sets, batched edit-tag pushes, subscription management
/// shapes, dialect quirks (The Old Reader's tokenless writes, single
/// folder, request pacing, and two-step entry pull), and error mapping.
/// Plus integration-style passes through FeedStore.syncServiceAccount
/// against FreshRSS-shaped and Old Reader-shaped transcripts.
@MainActor
final class GReaderEngineTests: XCTestCase {
    // MARK: - Endpoint scheme policy

    func testEndpointsAllowPlainHTTPOnlyForPrivateHosts() throws {
        func account(_ server: String) -> Account {
            Account(kind: .greader, label: "T", serverURL: URL(string: server), username: "u")
        }
        // Local servers may use plain HTTP: self-hosted FreshRSS on a LAN.
        XCTAssertNoThrow(try GReaderEngine.endpoints(for: account("http://localhost:8085")))
        XCTAssertNoThrow(try GReaderEngine.endpoints(for: account("http://192.168.1.20")))
        XCTAssertNoThrow(try GReaderEngine.endpoints(for: account("http://freshrss.local")))
        XCTAssertNoThrow(try GReaderEngine.endpoints(for: account("http://172.20.0.5")))
        // Routable hosts stay HTTPS-only; credentials ride on every request.
        XCTAssertThrowsError(try GReaderEngine.endpoints(for: account("http://example.com")))
        XCTAssertThrowsError(try GReaderEngine.endpoints(for: account("http://172.15.0.5")))
        XCTAssertNoThrow(try GReaderEngine.endpoints(for: account("https://example.com")))
    }

    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private struct Context {
        let engine: GReaderEngine
        let transport: MockSyncTransport
        let credentials: InMemoryAccountCredentialStore
        let account: Account
    }

    /// Records the pauses the engine requested instead of sleeping, so the
    /// Old Reader pacing is assertable without wall-clock time.
    private final class PauseRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _pauses: [UInt64] = []

        var pauses: [UInt64] {
            lock.lock(); defer { lock.unlock() }
            return _pauses
        }

        func record(_ nanoseconds: UInt64) {
            lock.lock(); defer { lock.unlock() }
            _pauses.append(nanoseconds)
        }
    }

    private func makeContext(
        serverURL: String = "https://rss.example.com",
        username: String = "alice",
        password: String? = "apipass",
        token: String? = nil,
        pauseRecorder: PauseRecorder? = nil
    ) -> Context {
        let transport = MockSyncTransport()
        let credentials = InMemoryAccountCredentialStore()
        let account = Account(
            kind: .greader, label: "GReader (test)",
            serverURL: URL(string: serverURL), username: username
        )
        if password != nil || token != nil {
            try? credentials.save(AccountCredential(password: password, apiToken: token), for: account.id)
        }
        let engine: GReaderEngine
        if let pauseRecorder {
            engine = GReaderEngine(credentialStore: credentials, transport: transport) { nanoseconds in
                pauseRecorder.record(nanoseconds)
            }
        } else {
            engine = GReaderEngine(credentialStore: credentials, transport: transport)
        }
        return Context(
            engine: engine,
            transport: transport,
            credentials: credentials,
            account: account
        )
    }

    private static let loginBody = "SID=alice/1\nLSID=alice/1\nAuth=alice/8e6845e08945"
    private static let emptySubscriptionsJSON = #"{"subscriptions": []}"#

    // MARK: - Auth

    func testRejectsPlainHTTPServerBeforeSendingCredentials() async {
        let context = makeContext(serverURL: "http://rss.example.com")

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("Plain HTTP must be rejected")
        } catch let error as SyncEngineError {
            guard case .invalidResponse(let detail) = error else {
                return XCTFail("Expected invalid response, got \(error)")
            }
            XCTAssertTrue(detail.contains("HTTPS"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(context.transport.requests.isEmpty, "Credentials must never reach an HTTP request")
    }

    func testClientLoginPostsFormAndStoresToken() async throws {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(200, body: Self.loginBody, for: $0) }

        try await context.engine.authenticate(account: context.account)

        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString,
                       "https://rss.example.com/api/greader.php/accounts/ClientLogin",
                       "FreshRSS mounts the API under /api/greader.php")
        XCTAssertEqual(request.httpMethod, "POST")
        let pairs = MockSyncTransport.formPairs(of: request)
        XCTAssertTrue(pairs.contains { $0 == ("Email", "alice") })
        XCTAssertTrue(pairs.contains { $0 == ("Passwd", "apipass") })
        // The Old Reader requires these; the other dialects ignore them.
        XCTAssertTrue(pairs.contains { $0 == ("accountType", "HOSTED_OR_GOOGLE") })
        XCTAssertTrue(pairs.contains { $0 == ("service", "reader") })
        let credential = try context.credentials.credential(for: context.account.id)
        XCTAssertEqual(credential?.apiToken, "alice/8e6845e08945", "Auth token cached for reuse")
        XCTAssertEqual(credential?.password, "apipass", "Password kept for future re-auth")
    }

    func testAuthenticateBadCredentialsThrows() async {
        let context = makeContext()
        context.transport.responder = {
            MockSyncTransport.response(403, body: "Error=BadAuthentication", for: $0)
        }

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("BadAuthentication must throw")
        } catch {
            XCTAssertEqual(error as? SyncEngineError, .authenticationRequired)
        }
    }

    func testBazQuxExpiredTrialHeaderIsNotReportedAsBadCredentials() async {
        let context = makeContext(serverURL: "https://bazqux.com")
        context.transport.responder = {
            MockSyncTransport.response(
                403,
                body: "Error=BadAuthentication",
                headers: ["X-BQ-LoginErrorReason": "FreeTrialExpired"],
                for: $0
            )
        }

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("An expired BazQux trial must throw")
        } catch {
            XCTAssertEqual(
                error as? SyncEngineError,
                .serviceAccessRequired(service: "BazQux", reason: .trialExpired)
            )
        }
    }

    func testBazQuxExpiredSubscriptionHeaderIsNotReportedAsBadCredentials() async {
        let context = makeContext(serverURL: "https://bazqux.com")
        context.transport.responder = {
            MockSyncTransport.response(
                403,
                body: "Error=BadAuthentication",
                headers: ["X-BQ-LoginErrorReason": "YearSubscriptionExpired"],
                for: $0
            )
        }

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("An expired BazQux subscription must throw")
        } catch {
            XCTAssertEqual(
                error as? SyncEngineError,
                .serviceAccessRequired(service: "BazQux", reason: .subscriptionExpired)
            )
        }
    }

    func testStoredTokenRidesTheGoogleLoginHeaderWithoutRelogin() async throws {
        let context = makeContext(token: "alice/stored")
        context.transport.responder = {
            MockSyncTransport.response(200, body: Self.emptySubscriptionsJSON, for: $0)
        }

        _ = try await context.engine.fetchSubscriptions(account: context.account)

        XCTAssertEqual(context.transport.requests.count, 1, "No ClientLogin round-trip with a live token")
        XCTAssertEqual(context.transport.requests.first?.value(forHTTPHeaderField: "Authorization"),
                       "GoogleLogin auth=alice/stored")
    }

    func testEndpointResolutionPerHost() async throws {
        let cases: [(server: String, expected: String)] = [
            ("https://rss.example.com", "https://rss.example.com/api/greader.php/reader/api/0/subscription/list"),
            ("https://rss.example.com/api/greader.php", "https://rss.example.com/api/greader.php/reader/api/0/subscription/list"),
            ("https://bazqux.com", "https://bazqux.com/reader/api/0/subscription/list"),
            ("https://theoldreader.com", "https://theoldreader.com/reader/api/0/subscription/list")
        ]
        for (server, expected) in cases {
            let context = makeContext(serverURL: server, token: "alice/tok")
            context.transport.responder = {
                MockSyncTransport.response(200, body: Self.emptySubscriptionsJSON, for: $0)
            }
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            let url = try XCTUnwrap(context.transport.requests.first?.url)
            XCTAssertEqual(url.absoluteString.components(separatedBy: "?").first, expected)
        }
    }

    func testTransparentReauthOn401ThenSuccess() async throws {
        let context = makeContext(token: "alice/expired")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/accounts/ClientLogin") {
                return MockSyncTransport.response(200, body: "Auth=alice/fresh", for: request)
            }
            if request.value(forHTTPHeaderField: "Authorization") == "GoogleLogin auth=alice/fresh" {
                return MockSyncTransport.response(200, body: Self.emptySubscriptionsJSON, for: request)
            }
            return MockSyncTransport.response(401, for: request)
        }

        let subscriptions = try await context.engine.fetchSubscriptions(account: context.account)

        XCTAssertEqual(subscriptions, [])
        let paths = context.transport.requests.map { $0.url?.path ?? "" }
        XCTAssertEqual(paths.filter { $0.hasSuffix("/accounts/ClientLogin") }.count, 1,
                       "Exactly one transparent re-login (BazQux's ~14-day expiry)")
        XCTAssertEqual(context.transport.requests.count, 3, "request → 401 → login → retried request")
        XCTAssertEqual(try context.credentials.credential(for: context.account.id)?.apiToken,
                       "alice/fresh", "Re-minted token replaces the stale one")
    }

    func testMalformedSubscriptionURLFailsTheWholeSnapshot() async {
        let context = makeContext(token: "alice/live")
        context.transport.responder = {
            MockSyncTransport.response(
                200,
                body: #"{"subscriptions":[{"id":"feed/invalid","title":"Broken"}]}"#,
                for: $0
            )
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

    func testReauthRejectedLoginSurfacesAuthenticationRequired() async {
        let context = makeContext(token: "alice/expired")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/accounts/ClientLogin") {
                return MockSyncTransport.response(403, body: "Error=BadAuthentication", for: request)
            }
            return MockSyncTransport.response(401, for: request)
        }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("Rejected re-login must throw")
        } catch {
            XCTAssertEqual(error as? SyncEngineError, .authenticationRequired)
        }
    }

    func testSecond401AfterSuccessfulReauthSurfacesAuthenticationRequired() async {
        let context = makeContext(token: "alice/expired")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/accounts/ClientLogin") {
                return MockSyncTransport.response(200, body: "Auth=alice/fresh", for: request)
            }
            return MockSyncTransport.response(401, for: request)
        }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("Persistent 401 must throw")
        } catch {
            XCTAssertEqual(error as? SyncEngineError, .authenticationRequired)
        }
        let logins = context.transport.requests.filter { ($0.url?.path ?? "").hasSuffix("/accounts/ClientLogin") }
        XCTAssertEqual(logins.count, 1, "Re-auth is attempted once, not in a loop")
    }

    func testSecond403AfterSuccessfulReauthSurfacesAccessDenied() async {
        let context = makeContext(token: "alice/expired")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/accounts/ClientLogin") {
                return MockSyncTransport.response(200, body: "Auth=alice/fresh", for: request)
            }
            return MockSyncTransport.response(403, for: request)
        }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("A persistent 403 after successful login must throw")
        } catch {
            XCTAssertEqual(
                error as? SyncEngineError,
                .serviceAccessRequired(service: "FreshRSS", reason: .accessDenied)
            )
        }
    }

    // MARK: - Subscriptions + folders

    func testFetchSubscriptionsParsesCategoriesAsFolders() async throws {
        let context = makeContext(token: "alice/tok")
        let listJSON = """
        {"subscriptions": [
          {"id": "feed/12", "title": "Ars",
           "categories": [{"id": "user/-/label/News", "label": "News"},
                          {"id": "user/-/label/Longform"}],
           "url": "https://arstechnica.com/feed/", "htmlUrl": "https://arstechnica.com/",
           "iconUrl": "//rss.example.com/favicons/12.ico"},
          {"id": "feed/https://example.com/feed.xml", "title": "Example", "categories": [],
           "htmlUrl": "https://example.com/"}
        ]}
        """
        context.transport.responder = { MockSyncTransport.response(200, body: listJSON, for: $0) }

        let subscriptions = try await context.engine.fetchSubscriptions(account: context.account)

        XCTAssertEqual(subscriptions.count, 2)
        let ars = try XCTUnwrap(subscriptions.first { $0.serviceFeedID == "feed/12" })
        XCTAssertEqual(ars.title, "Ars")
        XCTAssertEqual(ars.feedURL.absoluteString, "https://arstechnica.com/feed/")
        XCTAssertEqual(ars.siteURL?.absoluteString, "https://arstechnica.com/")
        XCTAssertEqual(ars.folders, ["News", "Longform"], "Label wins; falls back to the id's last component")
        XCTAssertEqual(ars.iconURL?.absoluteString, "https://rss.example.com/favicons/12.ico",
                       "Protocol-relative icon URL made absolute")
        let example = try XCTUnwrap(subscriptions.first { $0.serviceFeedID == "feed/https://example.com/feed.xml" })
        XCTAssertEqual(example.feedURL.absoluteString, "https://example.com/feed.xml",
                       "URL-shaped stream id backfills a missing url field")
    }

    // MARK: - Item id normalization

    func testCanonicalItemIDNormalizesBothForms() {
        let prefix = "tag:google.com,2005:reader/item/"
        // BazQux README's documented pair: unsigned decimal short form.
        XCTAssertEqual(GReaderEngine.canonicalItemID("150177826473082"), prefix + "000088960000047a")
        // Google's original signed decimal short form.
        XCTAssertEqual(GReaderEngine.canonicalItemID("-355401917359550817"), prefix + "fb115bd6d34a8e9f")
        // Long form passes through (case-folded).
        XCTAssertEqual(GReaderEngine.canonicalItemID(prefix + "000088960000047a"), prefix + "000088960000047a")
        XCTAssertEqual(GReaderEngine.canonicalItemID(prefix + "FB115BD6D34A8E9F"), prefix + "fb115bd6d34a8e9f")
        // Unpadded hex long form pads to the 64-bit width.
        XCTAssertEqual(GReaderEngine.canonicalItemID(prefix + "12c"), prefix + "000000000000012c")
        // A small FreshRSS decimal id and its long form agree.
        XCTAssertEqual(GReaderEngine.canonicalItemID("300"), prefix + "000000000000012c")
        // The Old Reader's 24-hex ObjectIds, short and long form.
        XCTAssertEqual(GReaderEngine.canonicalItemID("50d0cf846d24dc744d000341"), prefix + "50d0cf846d24dc744d000341")
        XCTAssertEqual(GReaderEngine.canonicalItemID(prefix + "50d0cf846d24dc744d000341"), prefix + "50d0cf846d24dc744d000341")
        // An all-digit long-form hex suffix must NOT be reinterpreted as decimal.
        XCTAssertEqual(GReaderEngine.canonicalItemID(prefix + "0000889600000470"), prefix + "0000889600000470")
    }

    // MARK: - Entries

    func testFetchEntriesMapsItemsToServiceEntries() async throws {
        let context = makeContext(token: "alice/tok")
        let streamJSON = """
        {"items": [
          {"id": "tag:google.com,2005:reader/item/000088960000047a",
           "title": "Big Story",
           "published": 1782900000,
           "crawlTimeMsec": "1782900123000",
           "canonical": [{"href": "https://arstechnica.com/big-story"}],
           "alternate": [{"href": "https://arstechnica.com/big-story-alt"}],
           "summary": {"content": "A summary"},
           "content": {"content": "<p>Full body</p>"},
           "author": "Jane Writer",
           "origin": {"streamId": "feed/12", "title": "Ars"},
           "categories": ["user/1000/state/com.google/reading-list",
                          "user/1000/state/com.google/read",
                          "user/1000/state/com.google/starred",
                          "user/1000/label/News"],
           "enclosure": [{"href": "https://cdn.example.com/lead.jpg", "type": "image/jpeg"}]},
          {"id": "tag:google.com,2005:reader/item/000088960000047b",
           "origin": {"streamId": "feed/12"},
           "categories": ["user/1000/state/com.google/reading-list"]},
          {"id": "tag:google.com,2005:reader/item/00000000000000ff"}
        ]}
        """
        context.transport.responder = { MockSyncTransport.response(200, body: streamJSON, for: $0) }

        let (entries, _) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        XCTAssertEqual(entries.count, 2, "An item without an origin can't be attributed and is dropped")
        let full = try XCTUnwrap(entries.first { $0.serviceEntryID.hasSuffix("047a") })
        XCTAssertEqual(full.serviceEntryID, "tag:google.com,2005:reader/item/000088960000047a")
        XCTAssertEqual(full.serviceFeedID, "feed/12")
        XCTAssertEqual(full.externalID, "https://arstechnica.com/big-story",
                       "Identity falls back to the canonical link (no guid on the wire)")
        XCTAssertEqual(full.title, "Big Story")
        XCTAssertEqual(full.summary, "A summary")
        XCTAssertEqual(full.contentHTML, "<p>Full body</p>")
        XCTAssertEqual(full.author, "Jane Writer")
        XCTAssertEqual(full.publishedAt, Date(timeIntervalSince1970: 1_782_900_000))
        XCTAssertEqual(full.imageURL, "https://cdn.example.com/lead.jpg")
        XCTAssertEqual(full.isRead, true)
        XCTAssertEqual(full.isStarred, true)
        let sparse = try XCTUnwrap(entries.first { $0.serviceEntryID.hasSuffix("047b") })
        XCTAssertEqual(sparse.externalID, sparse.serviceEntryID,
                       "No link: identity falls back to the canonical id")
        XCTAssertEqual(sparse.isRead, false)
        XCTAssertEqual(sparse.isStarred, false)
        // Request shape: the reading-list stream, JSON, page size.
        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertTrue((request.url?.path ?? "")
            .hasSuffix("/reader/api/0/stream/contents/user/-/state/com.google/reading-list"))
        XCTAssertEqual(MockSyncTransport.queryValue("n", of: request), "100")
        XCTAssertEqual(MockSyncTransport.queryValue("output", of: request), "json")
        XCTAssertNil(MockSyncTransport.queryValue("c", of: request))
    }

    // nonisolated: responders run on the engine's task, not the main actor.
    private nonisolated func streamItem(hex: String, msec: Int64) -> String {
        """
        {"id": "tag:google.com,2005:reader/item/\(hex)",
         "title": "Item \(hex)", "crawlTimeMsec": "\(msec)",
         "published": \(msec / 1000),
         "alternate": [{"href": "https://example.com/\(hex)"}],
         "origin": {"streamId": "feed/12"},
         "categories": []}
        """
    }

    func testFetchEntriesFollowsContinuationAndStopsAtKnownItems() async throws {
        let context = makeContext(token: "alice/tok")
        let pageOne = """
        {"items": [\(streamItem(hex: "000000000000000a", msec: 2000)),
                   \(streamItem(hex: "0000000000000009", msec: 1900))],
         "continuation": "c1"}
        """
        let pageTwo = """
        {"items": [\(streamItem(hex: "0000000000000008", msec: 1800))]}
        """
        context.transport.responder = { request in
            if MockSyncTransport.queryValue("c", of: request) == "c1" {
                return MockSyncTransport.response(200, body: pageTwo, for: request)
            }
            return MockSyncTransport.response(200, body: pageOne, for: request)
        }

        let (entries, cursor) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        XCTAssertEqual(entries.count, 3, "Continuation page collected in the same pull")
        XCTAssertEqual(context.transport.requests.count, 2)
        XCTAssertEqual(MockSyncTransport.queryValue("c", of: context.transport.requests[1]), "c1")

        // Cursor round-trips through its Codable state...
        let revived = try JSONDecoder().decode(SyncCursor.self, from: JSONEncoder().encode(cursor))
        XCTAssertEqual(revived, cursor)

        // ...and the next incremental pull overlaps the high-water mark, then
        // stops below it. The merge layer deduplicates the replayed boundary.
        let pageThree = """
        {"items": [\(streamItem(hex: "000000000000000b", msec: 2100)),
                   \(streamItem(hex: "000000000000000a", msec: 2000)),
                   \(streamItem(hex: "0000000000000009", msec: 1900))],
         "continuation": "c9"}
        """
        context.transport.responder = { MockSyncTransport.response(200, body: pageThree, for: $0) }
        let (fresh, next) = try await context.engine.fetchEntries(account: context.account, cursor: revived)

        XCTAssertEqual(fresh.map(\.serviceEntryID), [
            "tag:google.com,2005:reader/item/000000000000000b",
            "tag:google.com,2005:reader/item/000000000000000a"
        ])
        XCTAssertEqual(context.transport.requests.count, 3, "Known items end the scan without another page")
        XCTAssertNil(MockSyncTransport.queryValue("c", of: context.transport.requests[2]),
                     "An incremental pull starts from the top of the stream")
        XCTAssertTrue(next.payload.contains("2100"), "High-water mark advanced to the newest item")
    }

    func testInitialBackfillPersistsAndResumesContinuation() async throws {
        let context = makeContext(token: "alice/tok")
        var counter = 0
        context.transport.responder = { request in
            counter += 1
            let msec = Int64(10_000 - counter * 100)
            let body = """
            {"items": [\(self.streamItem(hex: String(format: "%016x", counter), msec: msec))],
             "continuation": "c\(counter)"}
            """
            return MockSyncTransport.response(200, body: body, for: request)
        }

        // Every page advertises a continuation, so the first call runs to its
        // page cap and parks the continuation in the cursor.
        let (first, cursor) = try await context.engine.fetchEntries(account: context.account, cursor: nil)
        XCTAssertEqual(first.count, GReaderEngine.maxPagesPerPull)
        XCTAssertTrue(cursor.payload.contains("c\(GReaderEngine.maxPagesPerPull)"),
                      "Backfill still in progress: continuation survives in the cursor")

        // The next call resumes the walk mid-archive (older items than the
        // high-water mark must still be collected — this is backfill, not an
        // incremental scan).
        let requestsBefore = context.transport.requests.count
        let (second, _) = try await context.engine.fetchEntries(account: context.account, cursor: cursor)
        XCTAssertEqual(MockSyncTransport.queryValue("c", of: context.transport.requests[requestsBefore]),
                       "c\(GReaderEngine.maxPagesPerPull)")
        XCTAssertEqual(second.count, GReaderEngine.maxPagesPerPull,
                       "Older archive pages collected despite the newer high-water mark")
    }

    // MARK: - The Old Reader pacing

    /// Path-aware responder for the Old Reader's two-step entry pull: ids
    /// pages keyed by continuation, and a contents POST that echoes items
    /// for whatever ids the request carried.
    private nonisolated func twoStepResponder(
        idsPages: [String?: String],
        msecByHex: [String: Int64]
    ) -> MockSyncTransport.Responder {
        { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/stream/items/ids") {
                let continuation = MockSyncTransport.queryValue("c", of: request)
                let body = idsPages[continuation] ?? #"{"itemRefs": []}"#
                return MockSyncTransport.response(200, body: body, for: request)
            }
            if path.hasSuffix("/stream/items/contents") {
                let items = MockSyncTransport.formValues("i", of: request).compactMap { id -> String? in
                    let hex = String(id.split(separator: "/").last ?? "")
                    guard let msec = msecByHex[hex] else { return nil }
                    return self.streamItem(hex: hex, msec: msec)
                }
                return MockSyncTransport.response(
                    200, body: "{\"items\": [\(items.joined(separator: ","))]}", for: request
                )
            }
            return MockSyncTransport.response(404, for: request)
        }
    }

    // Live testing: their server 429'd the initial sync's request burst
    // (their docs publish no limits), so the dialect spaces successive
    // paged requests — engine-internal, first request never delayed.
    func testOldReaderSpacesBackfillPagesAndIDPages() async throws {
        let recorder = PauseRecorder()
        let context = makeContext(serverURL: "https://theoldreader.com",
                                  token: "alice/tok", pauseRecorder: recorder)
        context.transport.responder = twoStepResponder(
            idsPages: [
                nil: #"{"itemRefs": [{"id": "50d0cf846d24dc744d00000a"}], "continuation": "c1"}"#,
                "c1": #"{"itemRefs": [{"id": "50d0cf846d24dc744d000009"}]}"#
            ],
            msecByHex: ["50d0cf846d24dc744d00000a": 2000, "50d0cf846d24dc744d000009": 1900]
        )

        _ = try await context.engine.fetchEntries(account: context.account, cursor: nil)
        XCTAssertEqual(recorder.pauses.count, 3,
                       "ids p1 (free) → contents (pause) → ids p2 (pause) → contents (pause)")
        XCTAssertTrue(recorder.pauses.allSatisfy { $0 == 1_000_000_000 })

        context.transport.responder = { request in
            if MockSyncTransport.queryValue("c", of: request) == "c9" {
                return MockSyncTransport.response(200, body: #"{"itemRefs": []}"#, for: request)
            }
            return MockSyncTransport.response(
                200, body: #"{"itemRefs": [{"id": "300"}], "continuation": "c9"}"#, for: request
            )
        }
        _ = try await context.engine.fetchUnreadIDs(account: context.account)
        XCTAssertEqual(recorder.pauses.count, 5,
                       "Id fetches pause before every page, the first included — they follow the stream walk directly")
    }

    func testOldReaderSpacesEditTagChunks() async throws {
        let recorder = PauseRecorder()
        let context = makeContext(serverURL: "https://theoldreader.com",
                                  token: "alice/tok", pauseRecorder: recorder)
        context.transport.responder = { MockSyncTransport.response(200, body: "OK", for: $0) }
        let ids = (1...600).map(String.init)

        try await context.engine.apply(
            [SyncOperation(accountID: context.account.id, kind: .markRead, serviceEntryIDs: ids)],
            account: context.account
        )

        XCTAssertEqual(context.transport.requests(pathEndingIn: "/edit-tag").count, 3)
        XCTAssertEqual(recorder.pauses.count, 2, "Three chunks: pauses between, not before")
    }

    func testOtherDialectsDoNotPace() async throws {
        let recorder = PauseRecorder()
        let context = makeContext(token: "alice/tok", pauseRecorder: recorder)
        let pageOne = """
        {"items": [\(streamItem(hex: "000000000000000a", msec: 2000))],
         "continuation": "c1"}
        """
        let pageTwo = """
        {"items": [\(streamItem(hex: "0000000000000009", msec: 1900))]}
        """
        context.transport.responder = { request in
            if MockSyncTransport.queryValue("c", of: request) == "c1" {
                return MockSyncTransport.response(200, body: pageTwo, for: request)
            }
            return MockSyncTransport.response(200, body: pageOne, for: request)
        }

        _ = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        XCTAssertTrue(recorder.pauses.isEmpty, "FreshRSS/BazQux backfills stay unpaced")
    }

    // MARK: - The Old Reader two-step entries

    // Live 404 on stream/contents for the reading-list state stream; their
    // docs pair stream/items/ids with a POST to stream/items/contents, so
    // the dialect pulls entries in two steps. The other dialects keep the
    // single-call stream (covered by the tests above).
    func testOldReaderFetchEntriesPagesIDsThenPostsContents() async throws {
        // Recorder stubs out the dialect's real 1s pacing sleeps.
        let context = makeContext(serverURL: "https://theoldreader.com",
                                  token: "alice/tok", pauseRecorder: PauseRecorder())
        let hexA = "50d0cf846d24dc744d000341"
        let hexB = "50d0cf846d24dc744d000342"
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/stream/items/ids") {
                return MockSyncTransport.response(
                    200, body: #"{"itemRefs": [{"id": "\#(hexA)"}, {"id": "\#(hexB)"}]}"#, for: request
                )
            }
            if path.hasSuffix("/stream/items/contents") {
                return MockSyncTransport.response(200, body: """
                {"items": [
                  {"id": "tag:google.com,2005:reader/item/\(hexA)",
                   "title": "Big Story", "published": 1782900000,
                   "crawlTimeMsec": "1782900000000",
                   "canonical": [{"href": "https://blog.example.com/big-story"}],
                   "summary": {"content": "<p>Full body</p>"},
                   "author": "Jane Writer",
                   "origin": {"streamId": "feed/00157a17b192950b65be3791"},
                   "categories": ["user/-/state/com.google/reading-list",
                                  "user/-/state/com.google/read",
                                  "user/-/state/com.google/starred"]},
                  {"id": "tag:google.com,2005:reader/item/\(hexB)",
                   "title": "Second", "published": 1782890000,
                   "crawlTimeMsec": "1782890000000",
                   "canonical": [{"href": "https://blog.example.com/second"}],
                   "origin": {"streamId": "feed/00157a17b192950b65be3791"},
                   "categories": ["user/-/state/com.google/reading-list"]}
                ]}
                """, for: request)
            }
            return MockSyncTransport.response(404, for: request)
        }

        let (entries, cursor) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        // Step 1 request shape: the reading-list ids page.
        let idsRequest = try XCTUnwrap(context.transport.requests(pathEndingIn: "/stream/items/ids").first)
        XCTAssertEqual(MockSyncTransport.queryValue("s", of: idsRequest),
                       "user/-/state/com.google/reading-list")
        XCTAssertEqual(MockSyncTransport.queryValue("n", of: idsRequest), "100")
        XCTAssertEqual(MockSyncTransport.queryValue("output", of: idsRequest), "json")
        XCTAssertNil(MockSyncTransport.queryValue("xt", of: idsRequest),
                     "The entry pull wants the full reading list, unlike the unread reconcile")
        XCTAssertNil(MockSyncTransport.queryValue("c", of: idsRequest))

        // Step 2 request shape: POST, long-form ids (their documented
        // requirement) — the short ObjectId refs canonicalize on the way.
        let contentsRequest = try XCTUnwrap(
            context.transport.requests(pathEndingIn: "/stream/items/contents").first
        )
        XCTAssertEqual(contentsRequest.httpMethod, "POST")
        XCTAssertEqual(MockSyncTransport.formValues("i", of: contentsRequest), [
            "tag:google.com,2005:reader/item/\(hexA)",
            "tag:google.com,2005:reader/item/\(hexB)"
        ])
        XCTAssertEqual(MockSyncTransport.formValues("output", of: contentsRequest), ["json"])

        // Mapping matches the single-call dialects' ServiceEntry semantics.
        XCTAssertEqual(entries.count, 2)
        let full = try XCTUnwrap(entries.first { $0.serviceEntryID.hasSuffix(hexA) })
        XCTAssertEqual(full.serviceEntryID, "tag:google.com,2005:reader/item/\(hexA)")
        XCTAssertEqual(full.serviceFeedID, "feed/00157a17b192950b65be3791")
        XCTAssertEqual(full.externalID, "https://blog.example.com/big-story")
        XCTAssertEqual(full.title, "Big Story")
        XCTAssertEqual(full.author, "Jane Writer")
        XCTAssertEqual(full.publishedAt, Date(timeIntervalSince1970: 1_782_900_000))
        XCTAssertEqual(full.isRead, true)
        XCTAssertEqual(full.isStarred, true)

        // Cursor: Codable round-trip with the high-water mark advanced.
        let revived = try JSONDecoder().decode(SyncCursor.self, from: JSONEncoder().encode(cursor))
        XCTAssertEqual(revived, cursor)
        XCTAssertTrue(cursor.payload.contains("1782900000000"))
    }

    func testOldReaderBackfillResumesIDsContinuation() async throws {
        // Recorder stubs out the dialect's real 1s pacing sleeps.
        let context = makeContext(serverURL: "https://theoldreader.com",
                                  token: "alice/tok", pauseRecorder: PauseRecorder())
        var counter = 0
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/stream/items/ids") {
                counter += 1
                let hex = String(format: "%024x", counter)
                return MockSyncTransport.response(
                    200,
                    body: #"{"itemRefs": [{"id": "\#(hex)"}], "continuation": "c\#(counter)"}"#,
                    for: request
                )
            }
            if path.hasSuffix("/stream/items/contents") {
                let id = MockSyncTransport.formValues("i", of: request).first ?? ""
                let hex = String(id.split(separator: "/").last ?? "")
                let msec = Int64(10_000 - counter * 100)
                return MockSyncTransport.response(
                    200, body: "{\"items\": [\(self.streamItem(hex: hex, msec: msec))]}", for: request
                )
            }
            return MockSyncTransport.response(404, for: request)
        }

        // Every ids page advertises a continuation, so the first call runs
        // to its page cap and parks the continuation in the cursor.
        let (first, cursor) = try await context.engine.fetchEntries(account: context.account, cursor: nil)
        XCTAssertEqual(first.count, GReaderEngine.maxPagesPerPull)
        XCTAssertTrue(cursor.payload.contains("c\(GReaderEngine.maxPagesPerPull)"),
                      "Backfill still in progress: the ids continuation survives in the cursor")

        // The next call resumes the ids walk mid-archive (older items than
        // the high-water mark still collected — backfill, not incremental).
        let idsBefore = context.transport.requests(pathEndingIn: "/stream/items/ids").count
        let (second, _) = try await context.engine.fetchEntries(account: context.account, cursor: cursor)
        let idsRequests = context.transport.requests(pathEndingIn: "/stream/items/ids")
        XCTAssertEqual(MockSyncTransport.queryValue("c", of: idsRequests[idsBefore]),
                       "c\(GReaderEngine.maxPagesPerPull)")
        XCTAssertEqual(second.count, GReaderEngine.maxPagesPerPull,
                       "Older archive pages collected despite the newer high-water mark")
    }

    func testOldReaderIncrementalStopsAtKnownTimestamp() async throws {
        // Recorder stubs out the dialect's real 1s pacing sleeps.
        let context = makeContext(serverURL: "https://theoldreader.com",
                                  token: "alice/tok", pauseRecorder: PauseRecorder())
        context.transport.responder = twoStepResponder(
            idsPages: [
                nil: """
                {"itemRefs": [{"id": "50d0cf846d24dc744d00000b"},
                              {"id": "50d0cf846d24dc744d00000a"},
                              {"id": "50d0cf846d24dc744d000009"}],
                 "continuation": "c9"}
                """
            ],
            msecByHex: [
                "50d0cf846d24dc744d00000b": 2100,
                "50d0cf846d24dc744d00000a": 2000,
                "50d0cf846d24dc744d000009": 1900
            ]
        )
        // A finished backfill: high-water mark only, no parked continuation.
        let cursor = SyncCursor(payload: #"{"newestSeenMsec": 2000}"#)

        let (entries, next) = try await context.engine.fetchEntries(account: context.account, cursor: cursor)

        XCTAssertEqual(entries.map(\.serviceEntryID), [
            "tag:google.com,2005:reader/item/50d0cf846d24dc744d00000b",
            "tag:google.com,2005:reader/item/50d0cf846d24dc744d00000a"
        ], "The equality boundary is replayed so same-timestamp new items cannot be missed")
        XCTAssertEqual(context.transport.requests(pathEndingIn: "/stream/items/ids").count, 1,
                       "Known items end the walk without another ids page")
        XCTAssertTrue(next.payload.contains("2100"), "High-water mark advanced to the newest item")
        XCTAssertFalse(next.payload.contains("c9"), "No backfill continuation on incremental pulls")
    }

    // MARK: - Reconcile id sets

    func testFetchUnreadIDsExcludesReadAndCanonicalizesShortForms() async throws {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = { request in
            if MockSyncTransport.queryValue("c", of: request) == "c9" {
                return MockSyncTransport.response(
                    200, body: #"{"itemRefs": [{"id": "-355401917359550817"}]}"#, for: request
                )
            }
            return MockSyncTransport.response(
                200,
                body: #"{"itemRefs": [{"id": "150177826473082"}, {"id": 123}], "continuation": "c9"}"#,
                for: request
            )
        }

        let unread = try await context.engine.fetchUnreadIDs(account: context.account)

        XCTAssertEqual(unread, [
            "tag:google.com,2005:reader/item/000088960000047a",
            "tag:google.com,2005:reader/item/000000000000007b",
            "tag:google.com,2005:reader/item/fb115bd6d34a8e9f"
        ], "Short decimal ids (string or number) normalize to the long form")
        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertTrue((request.url?.path ?? "").hasSuffix("/reader/api/0/stream/items/ids"))
        XCTAssertEqual(MockSyncTransport.queryValue("s", of: request), "user/-/state/com.google/reading-list")
        XCTAssertEqual(MockSyncTransport.queryValue("xt", of: request), "user/-/state/com.google/read")
        XCTAssertEqual(MockSyncTransport.queryValue("n", of: request), "1000")
        XCTAssertEqual(MockSyncTransport.queryValue("c", of: context.transport.requests[1]), "c9")
    }

    func testFetchUnreadIDsCollectsEveryPageBelowTheCap() async throws {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = { request in
            switch MockSyncTransport.queryValue("c", of: request) {
            case nil:
                return MockSyncTransport.response(
                    200, body: #"{"itemRefs": [{"id": "1"}], "continuation": "c1"}"#, for: request
                )
            case "c1":
                return MockSyncTransport.response(
                    200, body: #"{"itemRefs": [{"id": "2"}], "continuation": "c2"}"#, for: request
                )
            default:
                return MockSyncTransport.response(200, body: #"{"itemRefs": [{"id": "3"}]}"#, for: request)
            }
        }

        let unread = try await context.engine.fetchUnreadIDs(account: context.account)

        XCTAssertEqual(unread, [
            "tag:google.com,2005:reader/item/0000000000000001",
            "tag:google.com,2005:reader/item/0000000000000002",
            "tag:google.com,2005:reader/item/0000000000000003"
        ], "Every continuation page contributes to the combined set")
        XCTAssertEqual(context.transport.requests.count, 3)
    }

    // FeedStore treats the returned set as complete and mass-marks whatever
    // is absent as read, so a list still paginating at the cap must fail
    // the fetch (a retryable pass) rather than return a truncated set.
    func testFetchUnreadIDsThrowsWhenThePageCapCannotDrainTheList() async {
        let context = makeContext(token: "alice/tok")
        var counter = 0
        context.transport.responder = { request in
            counter += 1
            return MockSyncTransport.response(
                200,
                body: #"{"itemRefs": [{"id": "\#(counter)"}], "continuation": "c\#(counter)"}"#,
                for: request
            )
        }

        do {
            _ = try await context.engine.fetchUnreadIDs(account: context.account)
            XCTFail("An id list longer than the page cap must throw, not truncate")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
        XCTAssertEqual(context.transport.requests.count, GReaderEngine.maxIDPages)
    }

    func testFetchStarredIDsThrowsWhenThePageCapCannotDrainTheList() async {
        let context = makeContext(token: "alice/tok")
        var counter = 0
        context.transport.responder = { request in
            counter += 1
            return MockSyncTransport.response(
                200,
                body: #"{"itemRefs": [{"id": "\#(counter)"}], "continuation": "c\#(counter)"}"#,
                for: request
            )
        }

        do {
            _ = try await context.engine.fetchStarredIDs(account: context.account)
            XCTFail("An id list longer than the page cap must throw, not truncate")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
    }

    func testFetchStarredIDsUsesStarredStream() async throws {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = {
            MockSyncTransport.response(200, body: #"{"itemRefs": [{"id": "300"}]}"#, for: $0)
        }

        let starred = try await context.engine.fetchStarredIDs(account: context.account)

        XCTAssertEqual(starred, ["tag:google.com,2005:reader/item/000000000000012c"])
        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertEqual(MockSyncTransport.queryValue("s", of: request), "user/-/state/com.google/starred")
        XCTAssertNil(MockSyncTransport.queryValue("xt", of: request))
    }

    // MARK: - State pushes

    func testApplyChunksEditTagWithSharedWriteToken() async throws {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/reader/api/0/token") {
                return MockSyncTransport.response(200, body: "WriteToken123", for: request)
            }
            return MockSyncTransport.response(200, body: "OK", for: request)
        }
        // Decimal short-form ids in the queue must still push canonical.
        let starIDs = (1...600).map(String.init)
        let operations = [
            SyncOperation(accountID: context.account.id, kind: .star, serviceEntryIDs: starIDs),
            SyncOperation(accountID: context.account.id, kind: .markUnread,
                          serviceEntryIDs: ["tag:google.com,2005:reader/item/00000000000000ff"])
        ]

        try await context.engine.apply(operations, account: context.account)

        let tokenFetches = context.transport.requests(pathEndingIn: "/reader/api/0/token")
        XCTAssertEqual(tokenFetches.count, 1, "One short-lived token covers the whole batch")
        let editTags = context.transport.requests(pathEndingIn: "/edit-tag")
        XCTAssertEqual(editTags.count, 4, "600 star ids chunk at 250 (3 posts) + 1 unread post")
        for request in editTags {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(MockSyncTransport.formValues("T", of: request), ["WriteToken123"])
        }
        let starPosts = editTags.filter {
            MockSyncTransport.formValues("a", of: $0) == ["user/-/state/com.google/starred"]
        }
        XCTAssertEqual(starPosts.map { MockSyncTransport.formValues("i", of: $0).count }, [250, 250, 100])
        let pushedIDs = starPosts.flatMap { MockSyncTransport.formValues("i", of: $0) }
        XCTAssertEqual(pushedIDs.count, 600)
        XCTAssertTrue(pushedIDs.allSatisfy { $0.hasPrefix("tag:google.com,2005:reader/item/") },
                      "Pushed ids are normalized to the canonical long form")
        XCTAssertTrue(pushedIDs.contains("tag:google.com,2005:reader/item/000000000000012c"))
        let unreadPost = try XCTUnwrap(editTags.first {
            MockSyncTransport.formValues("r", of: $0) == ["user/-/state/com.google/read"]
        })
        XCTAssertEqual(MockSyncTransport.formValues("i", of: unreadPost),
                       ["tag:google.com,2005:reader/item/00000000000000ff"])
    }

    func testOldReaderApplySkipsTheWriteToken() async throws {
        let context = makeContext(serverURL: "https://theoldreader.com", token: "alice/tok")
        context.transport.responder = { MockSyncTransport.response(200, body: "OK", for: $0) }
        let operation = SyncOperation(accountID: context.account.id, kind: .markRead, serviceEntryIDs: ["300"])

        try await context.engine.apply([operation], account: context.account)

        XCTAssertTrue(context.transport.requests(pathEndingIn: "/reader/api/0/token").isEmpty,
                      "The Old Reader has no token flow; skip the round-trip")
        let editTag = try XCTUnwrap(context.transport.requests(pathEndingIn: "/edit-tag").first)
        XCTAssertEqual(MockSyncTransport.formValues("a", of: editTag), ["user/-/state/com.google/read"])
        XCTAssertTrue(MockSyncTransport.formValues("T", of: editTag).isEmpty)
    }

    func testMissingTokenEndpointDegradesToTokenlessPost() async throws {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/reader/api/0/token") {
                return MockSyncTransport.response(404, for: request)
            }
            return MockSyncTransport.response(200, body: "OK", for: request)
        }
        let operation = SyncOperation(accountID: context.account.id, kind: .markRead, serviceEntryIDs: ["300"])

        try await context.engine.apply([operation], account: context.account)

        let editTag = try XCTUnwrap(context.transport.requests(pathEndingIn: "/edit-tag").first)
        XCTAssertTrue(MockSyncTransport.formValues("T", of: editTag).isEmpty,
                      "A dialect without /token still gets its POST")
    }

    // MARK: - Subscription management

    func testSubscribeQuickaddsThenResolvesFromTheList() async throws {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/reader/api/0/token") {
                return MockSyncTransport.response(200, body: "WriteToken123", for: request)
            }
            if path.hasSuffix("/subscription/quickadd") {
                return MockSyncTransport.response(
                    200, body: #"{"query": "feed", "numResults": 1, "streamId": "feed/99"}"#, for: request
                )
            }
            if path.hasSuffix("/subscription/list") {
                return MockSyncTransport.response(200, body: """
                {"subscriptions": [{"id": "feed/99", "title": "New Feed",
                  "categories": [], "url": "https://new.example.com/feed.xml",
                  "htmlUrl": "https://new.example.com/"}]}
                """, for: request)
            }
            return MockSyncTransport.response(404, for: request)
        }

        let subscription = try await context.engine.subscribe(
            url: URL(string: "https://new.example.com/feed.xml")!, account: context.account
        )

        let quickadd = try XCTUnwrap(context.transport.requests(pathEndingIn: "/subscription/quickadd").first)
        XCTAssertEqual(quickadd.httpMethod, "POST")
        XCTAssertEqual(MockSyncTransport.formValues("quickadd", of: quickadd),
                       ["https://new.example.com/feed.xml"])
        XCTAssertEqual(subscription.serviceFeedID, "feed/99")
        XCTAssertEqual(subscription.title, "New Feed", "The list is authoritative for metadata")
        XCTAssertEqual(subscription.feedURL.absoluteString, "https://new.example.com/feed.xml")
    }

    func testSubscribeNoResultsThrowsInvalidResponse() async {
        let context = makeContext(serverURL: "https://theoldreader.com", token: "alice/tok")
        context.transport.responder = {
            MockSyncTransport.response(200, body: #"{"query": "x", "numResults": 0}"#, for: $0)
        }

        do {
            _ = try await context.engine.subscribe(url: URL(string: "https://nofeed.example.com/")!,
                                                   account: context.account)
            XCTFail("numResults 0 must throw")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
    }

    func testUnsubscribeAndRenameRequestShapes() async throws {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/reader/api/0/token") {
                return MockSyncTransport.response(200, body: "WriteToken123", for: request)
            }
            return MockSyncTransport.response(200, body: "OK", for: request)
        }

        try await context.engine.unsubscribe(feedID: "feed/12", account: context.account)
        try await context.engine.rename(feedID: "feed/12", to: "Better Name", account: context.account)

        let edits = context.transport.requests(pathEndingIn: "/subscription/edit")
        XCTAssertEqual(edits.count, 2)
        XCTAssertEqual(MockSyncTransport.formValues("ac", of: edits[0]), ["unsubscribe"])
        XCTAssertEqual(MockSyncTransport.formValues("s", of: edits[0]), ["feed/12"])
        XCTAssertEqual(MockSyncTransport.formValues("T", of: edits[0]), ["WriteToken123"])
        XCTAssertEqual(MockSyncTransport.formValues("ac", of: edits[1]), ["edit"])
        XCTAssertEqual(MockSyncTransport.formValues("t", of: edits[1]), ["Better Name"])
    }

    private static let folderListJSON = """
    {"subscriptions": [{"id": "feed/12", "title": "Ars",
      "categories": [{"id": "user/-/label/News", "label": "News"}],
      "url": "https://arstechnica.com/feed/", "htmlUrl": "https://arstechnica.com/"}]}
    """

    func testSetFoldersDiffsMembershipWithSeparateEdits() async throws {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/subscription/list") {
                return MockSyncTransport.response(200, body: Self.folderListJSON, for: request)
            }
            if path.hasSuffix("/reader/api/0/token") {
                return MockSyncTransport.response(200, body: "WriteToken123", for: request)
            }
            return MockSyncTransport.response(200, body: "OK", for: request)
        }

        try await context.engine.setFolders(feedID: "feed/12", folders: ["Tech", "Longform"],
                                            account: context.account)

        let edits = context.transport.requests(pathEndingIn: "/subscription/edit")
        XCTAssertEqual(edits.count, 3, "Two additions and one removal, one edit each")
        XCTAssertEqual(edits.compactMap { MockSyncTransport.formValues("a", of: $0).first },
                       ["user/-/label/Tech", "user/-/label/Longform"])
        XCTAssertEqual(edits.compactMap { MockSyncTransport.formValues("r", of: $0).first },
                       ["user/-/label/News"])
        XCTAssertTrue(edits.allSatisfy { MockSyncTransport.formValues("s", of: $0) == ["feed/12"] })
    }

    func testOldReaderSingleFolderCapabilityAndMoveDegradation() async throws {
        let context = makeContext(serverURL: "https://theoldreader.com", token: "alice/tok")
        XCTAssertEqual(context.engine.folderEditCapability(for: context.account), .singleFolder)
        XCTAssertEqual(makeContext().engine.folderEditCapability(for: makeContext().account),
                       .multipleFolders)

        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/subscription/list") {
                return MockSyncTransport.response(200, body: Self.folderListJSON, for: request)
            }
            return MockSyncTransport.response(200, body: "OK", for: request)
        }

        try await context.engine.setFolders(feedID: "feed/12", folders: ["Tech", "Extra"],
                                            account: context.account)

        let edits = context.transport.requests(pathEndingIn: "/subscription/edit")
        XCTAssertEqual(edits.count, 1, "Single-folder dialect: one move call, extra folders dropped")
        XCTAssertEqual(MockSyncTransport.formValues("a", of: edits[0]), ["user/-/label/Tech"])
        XCTAssertEqual(MockSyncTransport.formValues("r", of: edits[0]), ["user/-/label/News"])
    }

    // MARK: - Error mapping

    func testRateLimitedResponseMapsRetryAfter() async {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = {
            MockSyncTransport.response(429, headers: ["Retry-After": "300"], for: $0)
        }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("429 must throw")
        } catch {
            guard case .rateLimited(let until) = error as? SyncEngineError else {
                return XCTFail("Expected rateLimited, got \(error)")
            }
            XCTAssertEqual(until?.timeIntervalSinceNow ?? 0, 300, accuracy: 10)
        }
    }

    func testMalformedJSONThrowsInvalidResponseNotACrash() async {
        let context = makeContext(token: "alice/tok")
        context.transport.responder = { MockSyncTransport.response(200, body: "Auth required?", for: $0) }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("Malformed body must throw")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
    }

    func testAccountWithoutServerURLThrowsInvalidResponse() async {
        let transport = MockSyncTransport()
        let engine = GReaderEngine(credentialStore: InMemoryAccountCredentialStore(), transport: transport)
        let account = Account(kind: .greader, label: "Broken", username: "alice")

        do {
            _ = try await engine.fetchSubscriptions(account: account)
            XCTFail("A greader account without a server URL is unusable")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: - Integration through FeedStore

    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GReaderEngineTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    /// The full sync pass against the real engine and a FreshRSS-shaped
    /// transcript, starting from a password-only credential: ClientLogin
    /// happens implicitly, the queued push rides edit-tag before the pull,
    /// entries land as Articles, and the reconcile step aligns read/star
    /// through short-form ids — proving both id forms agree end to end.
    func testFixtureBackedSyncPassLandsServiceArticles() async throws {
        let store = makeStore()
        let account = store.accountsStore.addAccount(
            kind: .greader, label: "FreshRSS (test)",
            serverURL: URL(string: "https://rss.example.com"), username: "alice"
        )
        try store.accountsStore.credentialStore.save(AccountCredential(password: "apipass"), for: account.id)
        let itemA = "tag:google.com,2005:reader/item/000088960000047a" // short form 150177826473082
        let itemB = "tag:google.com,2005:reader/item/000000000000007b" // short form 123
        let transport = MockSyncTransport()
        transport.responder = { request in
            let path = request.url?.path ?? ""
            switch true {
            case path.hasSuffix("/accounts/ClientLogin"):
                return MockSyncTransport.response(200, body: Self.loginBody, for: request)
            case path.hasSuffix("/reader/api/0/token"):
                return MockSyncTransport.response(200, body: "WriteToken123", for: request)
            case path.hasSuffix("/edit-tag"):
                return MockSyncTransport.response(200, body: "OK", for: request)
            case path.hasSuffix("/subscription/list"):
                return MockSyncTransport.response(200, body: """
                {"subscriptions": [{"id": "feed/12", "title": "Service Feed",
                  "categories": [{"id": "user/-/label/News", "label": "News"}],
                  "url": "https://service.example.com/rss.xml",
                  "htmlUrl": "https://service.example.com/"}]}
                """, for: request)
            case path.contains("/stream/contents/"):
                return MockSyncTransport.response(200, body: """
                {"items": [
                  {"id": "\(itemA)", "title": "First Story", "published": 1782900000,
                   "crawlTimeMsec": "1782900000000",
                   "alternate": [{"href": "https://service.example.com/1"}],
                   "content": {"content": "<p>One</p>"},
                   "origin": {"streamId": "feed/12"}, "categories": []},
                  {"id": "\(itemB)", "title": "Second Story", "published": 1782903600,
                   "crawlTimeMsec": "1782903600000",
                   "alternate": [{"href": "https://service.example.com/2"}],
                   "content": {"content": "<p>Two</p>"},
                   "origin": {"streamId": "feed/12"}, "categories": []}
                ]}
                """, for: request)
            case path.hasSuffix("/stream/items/ids")
                && MockSyncTransport.queryValue("xt", of: request) != nil:
                // Unread: item A only, reported in short decimal form.
                return MockSyncTransport.response(200, body: #"{"itemRefs": [{"id": "150177826473082"}]}"#, for: request)
            case path.hasSuffix("/stream/items/ids"):
                // Starred: item B, also short form.
                return MockSyncTransport.response(200, body: #"{"itemRefs": [{"id": "123"}]}"#, for: request)
            default:
                return MockSyncTransport.response(404, for: request)
            }
        }
        store.accountsStore.engineRegistry.register(
            GReaderEngine(credentialStore: store.accountsStore.credentialStore, transport: transport),
            for: .greader
        )
        store.accountsStore.operationQueue.enqueueStateChange(
            .markRead, serviceEntryIDs: ["tag:google.com,2005:reader/item/00000000000000ff"],
            accountID: account.id
        )

        await store.syncServiceAccount(account)

        // ClientLogin happened exactly once, implicitly, from the password.
        XCTAssertEqual(transport.requests(pathEndingIn: "/accounts/ClientLogin").count, 1)
        // The queued push went out through edit-tag before the pull.
        let editTag = try XCTUnwrap(transport.requests(pathEndingIn: "/edit-tag").first)
        XCTAssertEqual(MockSyncTransport.formValues("i", of: editTag),
                       ["tag:google.com,2005:reader/item/00000000000000ff"])
        XCTAssertEqual(MockSyncTransport.formValues("a", of: editTag), ["user/-/state/com.google/read"])
        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty)

        // Subscription materialized with folder → category.
        let feed = try XCTUnwrap(store.feeds.first { $0.accountID == account.id })
        XCTAssertEqual(feed.serviceFeedID, "feed/12")
        XCTAssertEqual(feed.categories, ["News"])

        // Entries landed as Articles; the short-form id sets reconciled
        // against the long-form entry ids.
        let articles = store.articlesByFeed[feed.id] ?? []
        XCTAssertEqual(articles.count, 2)
        let byEntryID = Dictionary(uniqueKeysWithValues: articles.compactMap { article in
            article.serviceEntryID.map { ($0, article) }
        })
        XCTAssertEqual(byEntryID[itemA]?.isRead, false, "In the unread set (short form) → unread")
        XCTAssertEqual(byEntryID[itemB]?.isRead, true, "Absent from the unread set → read")
        XCTAssertEqual(byEntryID[itemB]?.isStarred, true, "In the starred set (short form) → starred")
        XCTAssertEqual(byEntryID[itemA]?.externalID, "https://service.example.com/1")
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 1)

        // Cursor carries the high-water mark; status stamped.
        let cursor = try XCTUnwrap(store.accountsStore.cursor(for: account.id))
        XCTAssertTrue(cursor.payload.contains("1782903600000"))
        guard case .synced = store.accountsStore.status(for: account.id) else {
            return XCTFail("Completed pass must report synced")
        }
    }

    /// The same full sync pass against an Old Reader-shaped transcript: no
    /// write-token round-trip, ObjectId item ids, and — the live 404 fix —
    /// entries pulled through stream/items/ids + stream/items/contents with
    /// stream/contents never touched.
    func testOldReaderFixtureBackedSyncPassUsesTwoStepEntries() async throws {
        let store = makeStore()
        let account = store.accountsStore.addAccount(
            kind: .greader, label: "The Old Reader (test)",
            serverURL: URL(string: "https://theoldreader.com"), username: "alice@example.com"
        )
        try store.accountsStore.credentialStore.save(AccountCredential(password: "secret"), for: account.id)
        let hexA = "50d0cf846d24dc744d000341"
        let hexB = "50d0cf846d24dc744d000342"
        let itemA = "tag:google.com,2005:reader/item/\(hexA)"
        let itemB = "tag:google.com,2005:reader/item/\(hexB)"
        let transport = MockSyncTransport()
        transport.responder = { request in
            let path = request.url?.path ?? ""
            switch true {
            case path.hasSuffix("/accounts/ClientLogin"):
                return MockSyncTransport.response(200, body: Self.loginBody, for: request)
            case path.hasSuffix("/edit-tag"):
                return MockSyncTransport.response(200, body: "OK", for: request)
            case path.hasSuffix("/subscription/list"):
                return MockSyncTransport.response(200, body: """
                {"subscriptions": [{"id": "feed/00157a17b192950b65be3791", "title": "Service Feed",
                  "categories": [{"id": "user/-/label/News", "label": "News"}],
                  "url": "https://service.example.com/rss.xml",
                  "htmlUrl": "https://service.example.com/"}]}
                """, for: request)
            case path.hasSuffix("/stream/items/ids")
                && MockSyncTransport.queryValue("xt", of: request) != nil:
                // Unread reconcile: item A only, short ObjectId form.
                return MockSyncTransport.response(200, body: #"{"itemRefs": [{"id": "\#(hexA)"}]}"#, for: request)
            case path.hasSuffix("/stream/items/ids")
                && MockSyncTransport.queryValue("s", of: request) == "user/-/state/com.google/starred":
                // Starred reconcile: item B.
                return MockSyncTransport.response(200, body: #"{"itemRefs": [{"id": "\#(hexB)"}]}"#, for: request)
            case path.hasSuffix("/stream/items/ids"):
                // The entry pull's reading-list page (no xt, n=100).
                return MockSyncTransport.response(
                    200, body: #"{"itemRefs": [{"id": "\#(hexB)"}, {"id": "\#(hexA)"}]}"#, for: request
                )
            case path.hasSuffix("/stream/items/contents"):
                return MockSyncTransport.response(200, body: """
                {"items": [
                  {"id": "\(itemB)", "title": "Second Story", "published": 1782903600,
                   "crawlTimeMsec": "1782903600000",
                   "canonical": [{"href": "https://service.example.com/2"}],
                   "summary": {"content": "<p>Two</p>"},
                   "origin": {"streamId": "feed/00157a17b192950b65be3791"}, "categories": []},
                  {"id": "\(itemA)", "title": "First Story", "published": 1782900000,
                   "crawlTimeMsec": "1782900000000",
                   "canonical": [{"href": "https://service.example.com/1"}],
                   "summary": {"content": "<p>One</p>"},
                   "origin": {"streamId": "feed/00157a17b192950b65be3791"}, "categories": []}
                ]}
                """, for: request)
            default:
                return MockSyncTransport.response(404, for: request)
            }
        }
        store.accountsStore.engineRegistry.register(
            // No-op pace: the transcript asserts request order, not timing.
            GReaderEngine(credentialStore: store.accountsStore.credentialStore,
                          transport: transport) { _ in },
            for: .greader
        )
        store.accountsStore.operationQueue.enqueueStateChange(
            .markRead, serviceEntryIDs: [hexA], accountID: account.id
        )

        await store.syncServiceAccount(account)

        // The dialect's quirks held: one implicit ClientLogin, no write
        // token, and — the 404 fix — no stream/contents request at all.
        XCTAssertEqual(transport.requests(pathEndingIn: "/accounts/ClientLogin").count, 1)
        XCTAssertTrue(transport.requests(pathEndingIn: "/reader/api/0/token").isEmpty)
        XCTAssertTrue(transport.requests.allSatisfy { !($0.url?.path ?? "").contains("/stream/contents/") },
                      "The Old Reader serves no stream/contents for the reading list")

        // The queued push (short ObjectId form) went out canonical, first.
        let editTag = try XCTUnwrap(transport.requests(pathEndingIn: "/edit-tag").first)
        XCTAssertEqual(MockSyncTransport.formValues("i", of: editTag), [itemA])
        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty)

        // Two-step pull: contents POSTed the canonicalized ids page.
        let contents = try XCTUnwrap(transport.requests(pathEndingIn: "/stream/items/contents").first)
        XCTAssertEqual(contents.httpMethod, "POST")
        XCTAssertEqual(MockSyncTransport.formValues("i", of: contents), [itemB, itemA])

        // Entries landed as Articles; reconcile aligned read/star.
        let feed = try XCTUnwrap(store.feeds.first { $0.accountID == account.id })
        XCTAssertEqual(feed.categories, ["News"])
        let articles = store.articlesByFeed[feed.id] ?? []
        XCTAssertEqual(articles.count, 2)
        let byEntryID = Dictionary(uniqueKeysWithValues: articles.compactMap { article in
            article.serviceEntryID.map { ($0, article) }
        })
        XCTAssertEqual(byEntryID[itemA]?.isRead, false, "In the unread set → unread")
        XCTAssertEqual(byEntryID[itemB]?.isRead, true, "Absent from the unread set → read")
        XCTAssertEqual(byEntryID[itemB]?.isStarred, true, "In the starred set → starred")
        XCTAssertEqual(byEntryID[itemA]?.externalID, "https://service.example.com/1")
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 1)

        // Cursor carries the high-water mark; status stamped.
        let cursor = try XCTUnwrap(store.accountsStore.cursor(for: account.id))
        XCTAssertTrue(cursor.payload.contains("1782903600000"))
        guard case .synced = store.accountsStore.status(for: account.id) else {
            return XCTFail("Completed pass must report synced")
        }
    }
}
