import XCTest
@testable import NewsApp

/// NewsBlurEngine protocol-level coverage, all offline: session login and
/// the transparent once-only re-login (including the 200-with-
/// authenticated:false quirk), subscriptions with the nested folder
/// structure, story → entry mapping keyed by story hash, river paging with
/// the resumable backfill cursor, unread/starred hash sets, state pushes
/// (batched mark-read, single-hash everything else), subscription
/// management shapes, and error mapping. Plus one integration-style pass
/// through FeedStore.syncServiceAccount against a full transcript.
@MainActor
final class NewsBlurEngineTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private struct Context {
        let engine: NewsBlurEngine
        let transport: MockSyncTransport
        let credentials: InMemoryAccountCredentialStore
        let account: Account
    }

    private func makeContext(
        username: String = "alice",
        password: String? = "secret",
        session: String? = nil
    ) -> Context {
        let transport = MockSyncTransport()
        let credentials = InMemoryAccountCredentialStore()
        let account = Account(kind: .newsblur, label: "NewsBlur (test)", username: username)
        if password != nil || session != nil {
            try? credentials.save(AccountCredential(password: password, apiToken: session), for: account.id)
        }
        return Context(
            engine: NewsBlurEngine(credentialStore: credentials, transport: transport),
            transport: transport,
            credentials: credentials,
            account: account
        )
    }

    // nonisolated: responders run on the engine's task, not the main actor.
    private nonisolated static let loginOKBody = #"{"authenticated": true, "code": 1}"#
    private nonisolated static let loginCookie = "newsblur_sessionid=abc123session; expires=Wed, 05-Aug-2026 00:00:00 GMT; Max-Age=1209600; Path=/"
    private nonisolated static let emptyFeedsJSON = #"{"feeds": {}, "folders": [], "authenticated": true}"#

    private nonisolated static func loginResponse(for request: URLRequest) -> (Data, HTTPURLResponse) {
        MockSyncTransport.response(200, body: loginOKBody, headers: ["Set-Cookie": loginCookie], for: request)
    }

    // MARK: - Auth

    func testLoginPostsCredentialsAndStoresSessionCookie() async throws {
        let context = makeContext()
        context.transport.responder = { Self.loginResponse(for: $0) }

        try await context.engine.authenticate(account: context.account)

        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://www.newsblur.com/api/login")
        XCTAssertEqual(request.httpMethod, "POST")
        let pairs = MockSyncTransport.formPairs(of: request)
        XCTAssertTrue(pairs.contains { $0 == ("username", "alice") })
        XCTAssertTrue(pairs.contains { $0 == ("password", "secret") })
        let credential = try context.credentials.credential(for: context.account.id)
        XCTAssertEqual(credential?.apiToken, "abc123session", "Session id cached for reuse")
        XCTAssertEqual(credential?.password, "secret", "Password kept for future re-login")
    }

    func testLoginRejectionArrivesAsHTTP200WithAuthenticatedFalse() async {
        let context = makeContext()
        // NewsBlur's quirk: bad credentials are 200 + a JSON errors payload.
        context.transport.responder = {
            MockSyncTransport.response(
                200, body: #"{"authenticated": false, "errors": {"username": ["Bad password"]}}"#, for: $0
            )
        }

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("authenticated:false must throw")
        } catch {
            XCTAssertEqual(error as? SyncEngineError, .authenticationRequired)
        }
    }

    func testLoginForbiddenIsAccessPolicyNotBadCredentials() async {
        let context = makeContext()
        context.transport.responder = { MockSyncTransport.response(403, for: $0) }

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("A NewsBlur access-policy rejection must throw")
        } catch {
            XCTAssertEqual(
                error as? SyncEngineError,
                .serviceAccessRequired(service: "NewsBlur", reason: .accessDenied)
            )
        }
    }

    func testStoredSessionRidesTheCookieHeaderWithoutRelogin() async throws {
        let context = makeContext(session: "livesession")
        context.transport.responder = {
            MockSyncTransport.response(200, body: Self.emptyFeedsJSON, for: $0)
        }

        _ = try await context.engine.fetchSubscriptions(account: context.account)

        XCTAssertEqual(context.transport.requests.count, 1, "No login round-trip with a live session")
        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "newsblur_sessionid=livesession")
        XCTAssertFalse(request.httpShouldHandleCookies,
                       "The engine owns the cookie; URLSession's jar must not override it")
    }

    func testEmptyAccountSerializesFeedsAsArrayAndStillDecodes() async throws {
        // Observed live: an account with no subscriptions returns
        // `"feeds": []` (empty array) where a populated account returns a
        // dictionary. Both spellings must decode.
        let context = makeContext(session: "livesession")
        context.transport.responder = {
            MockSyncTransport.response(
                200,
                body: #"{"feeds": [], "folders": [], "authenticated": true}"#,
                for: $0
            )
        }

        let subscriptions = try await context.engine.fetchSubscriptions(account: context.account)

        XCTAssertEqual(subscriptions, [])
    }

    func testNoUnreadsSerializesHashDictAsArrayAndStillDecodes() async throws {
        // The same empty-collection quirk applies to the per-feed unread
        // hash dictionary.
        let context = makeContext(session: "livesession")
        context.transport.responder = {
            MockSyncTransport.response(
                200,
                body: #"{"unread_feed_story_hashes": [], "authenticated": true}"#,
                for: $0
            )
        }

        let unread = try await context.engine.fetchUnreadIDs(account: context.account)

        XCTAssertEqual(unread, [])
    }

    func testTransparentReloginOn403ThenSuccess() async throws {
        let context = makeContext(session: "expired")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/api/login") {
                return MockSyncTransport.response(
                    200, body: Self.loginOKBody,
                    headers: ["Set-Cookie": "newsblur_sessionid=fresh456; Path=/"], for: request
                )
            }
            if request.value(forHTTPHeaderField: "Cookie") == "newsblur_sessionid=fresh456" {
                return MockSyncTransport.response(200, body: Self.emptyFeedsJSON, for: request)
            }
            return MockSyncTransport.response(403, for: request)
        }

        let subscriptions = try await context.engine.fetchSubscriptions(account: context.account)

        XCTAssertEqual(subscriptions, [])
        let logins = context.transport.requests.filter { ($0.url?.path ?? "").hasSuffix("/api/login") }
        XCTAssertEqual(logins.count, 1, "Exactly one transparent re-login")
        XCTAssertEqual(context.transport.requests.count, 3, "request → 403 → login → retried request")
        XCTAssertEqual(try context.credentials.credential(for: context.account.id)?.apiToken, "fresh456")
    }

    func testExpiredSessionReportedAs200AuthenticatedFalseAlsoRelogs() async throws {
        let context = makeContext(session: "expired")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/api/login") {
                return Self.loginResponse(for: request)
            }
            if request.value(forHTTPHeaderField: "Cookie") == "newsblur_sessionid=abc123session" {
                return MockSyncTransport.response(200, body: Self.emptyFeedsJSON, for: request)
            }
            // Dead sessions often come back 200 with authenticated:false.
            return MockSyncTransport.response(200, body: #"{"authenticated": false}"#, for: request)
        }

        _ = try await context.engine.fetchSubscriptions(account: context.account)

        let logins = context.transport.requests.filter { ($0.url?.path ?? "").hasSuffix("/api/login") }
        XCTAssertEqual(logins.count, 1, "The body-level rejection triggers the same re-login")
    }

    func testPersistentForbiddenAfterReloginSurfacesAccessDenied() async {
        let context = makeContext(session: "expired")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/api/login") {
                return Self.loginResponse(for: request)
            }
            return MockSyncTransport.response(403, for: request)
        }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("Persistent 403 must throw")
        } catch {
            XCTAssertEqual(
                error as? SyncEngineError,
                .serviceAccessRequired(service: "NewsBlur", reason: .accessDenied)
            )
        }
        let logins = context.transport.requests.filter { ($0.url?.path ?? "").hasSuffix("/api/login") }
        XCTAssertEqual(logins.count, 1, "Re-login is attempted once, not in a loop")
    }

    // MARK: - Subscriptions + folders

    private static let feedsJSON = """
    {"feeds": {
       "12": {"id": 12, "feed_title": "Ars", "feed_address": "https://arstechnica.com/feed/",
              "feed_link": "https://arstechnica.com/", "favicon_url": "https://newsblur.com/rss_feeds/icon/12"},
       "34": {"id": 34, "feed_title": "Example", "feed_address": "https://example.com/feed.xml",
              "feed_link": "https://example.com/"},
       "56": {"id": 56, "feed_title": "Deep Blog", "feed_address": "https://deep.example.com/rss",
              "feed_link": "https://deep.example.com/"}
     },
     "folders": [12, {"Tech": [34, {"Deep": [56]}]}],
     "authenticated": true}
    """

    func testFetchSubscriptionsParsesFeedsAndNestedFolders() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = { MockSyncTransport.response(200, body: Self.feedsJSON, for: $0) }

        let subscriptions = try await context.engine.fetchSubscriptions(account: context.account)

        XCTAssertEqual(subscriptions.count, 3)
        let ars = try XCTUnwrap(subscriptions.first { $0.serviceFeedID == "12" })
        XCTAssertEqual(ars.title, "Ars")
        XCTAssertEqual(ars.feedURL.absoluteString, "https://arstechnica.com/feed/")
        XCTAssertEqual(ars.siteURL?.absoluteString, "https://arstechnica.com/")
        XCTAssertEqual(ars.folders, [], "Top-level feeds live in no folder")
        XCTAssertEqual(ars.iconURL?.absoluteString, "https://newsblur.com/rss_feeds/icon/12")
        let example = try XCTUnwrap(subscriptions.first { $0.serviceFeedID == "34" })
        XCTAssertEqual(example.folders, ["Tech"])
        let deep = try XCTUnwrap(subscriptions.first { $0.serviceFeedID == "56" })
        XCTAssertEqual(deep.folders, ["Deep"], "Nested feeds map to their innermost folder")

        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertTrue((request.url?.path ?? "").hasSuffix("/reader/feeds"))
        XCTAssertEqual(MockSyncTransport.queryValue("include_favicons", of: request), "false")
        XCTAssertEqual(MockSyncTransport.queryValue("update_counts", of: request), "false")
    }

    func testMalformedSubscriptionURLFailsTheWholeSnapshot() async {
        let context = makeContext(session: "live")
        context.transport.responder = {
            MockSyncTransport.response(
                200,
                body: #"{"feeds":{"12":{"id":12,"feed_title":"Broken","feed_address":"not a URL"}},"folders":[],"authenticated":true}"#,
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

    // MARK: - Entries

    // nonisolated: responders run on the engine's task, not the main actor.
    private nonisolated func storyJSON(
        hash: String,
        feedID: Int = 12,
        timestamp: Int64,
        guid: String? = nil,
        permalink: String? = nil,
        readStatus: Int? = nil,
        starred: Bool? = nil
    ) -> String {
        var fields = [
            "\"story_hash\": \"\(hash)\"",
            "\"story_feed_id\": \(feedID)",
            "\"story_title\": \"Story \(hash)\"",
            "\"story_content\": \"<p>Body \(hash)</p>\"",
            "\"story_authors\": \"Jane Writer\"",
            "\"story_timestamp\": \"\(timestamp)\"",
            "\"image_urls\": [\"https://cdn.example.com/\(hash).jpg\"]"
        ]
        if let guid { fields.append("\"id\": \"\(guid)\"") }
        if let permalink { fields.append("\"story_permalink\": \"\(permalink)\"") }
        if let readStatus { fields.append("\"read_status\": \(readStatus)") }
        if let starred { fields.append("\"starred\": \(starred)") }
        return "{\(fields.joined(separator: ", "))}"
    }

    func testFetchEntriesMapsStoriesWithStoryHashIdentity() async throws {
        let context = makeContext(session: "live")
        let stories = [
            storyJSON(hash: "12:aaa111", timestamp: 1_782_900_000,
                      guid: "https://arstechnica.com/?p=99",
                      permalink: "https://arstechnica.com/big-story",
                      readStatus: 1, starred: true),
            storyJSON(hash: "12:bbb222", timestamp: 1_782_890_000)
        ]
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/reader/feeds") {
                return MockSyncTransport.response(200, body: Self.feedsJSON, for: request)
            }
            if path.hasSuffix("/reader/river_stories") {
                if MockSyncTransport.queryValue("page", of: request) == "1" {
                    return MockSyncTransport.response(
                        200, body: "{\"stories\": [\(stories.joined(separator: ","))], \"authenticated\": true}",
                        for: request
                    )
                }
                return MockSyncTransport.response(200, body: #"{"stories": [], "authenticated": true}"#, for: request)
            }
            return MockSyncTransport.response(404, for: request)
        }

        let (entries, _) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        XCTAssertEqual(entries.count, 2)
        let full = try XCTUnwrap(entries.first { $0.serviceEntryID == "12:aaa111" })
        XCTAssertEqual(full.serviceFeedID, "12")
        XCTAssertEqual(full.externalID, "https://arstechnica.com/?p=99",
                       "The story's own id (original guid) is the merge identity")
        XCTAssertEqual(full.link, "https://arstechnica.com/big-story")
        XCTAssertEqual(full.contentHTML, "<p>Body 12:aaa111</p>")
        XCTAssertEqual(full.author, "Jane Writer")
        XCTAssertEqual(full.publishedAt, Date(timeIntervalSince1970: 1_782_900_000))
        XCTAssertEqual(full.imageURL, "https://cdn.example.com/12:aaa111.jpg")
        XCTAssertEqual(full.isRead, true)
        XCTAssertEqual(full.isStarred, true)
        let sparse = try XCTUnwrap(entries.first { $0.serviceEntryID == "12:bbb222" })
        XCTAssertEqual(sparse.externalID, "12:bbb222",
                       "No guid or permalink: identity falls back to the hash")

        // Request shape: the river across the account's feeds, full stream.
        let river = try XCTUnwrap(context.transport.requests.first {
            ($0.url?.path ?? "").hasSuffix("/reader/river_stories")
        })
        XCTAssertEqual(MockSyncTransport.queryValue("read_filter", of: river), "all")
        XCTAssertEqual(MockSyncTransport.queryValue("include_hidden", of: river), "true")
        XCTAssertEqual(MockSyncTransport.queryValue("order", of: river), "newest")
        let feedIDs = URLComponents(url: river.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.filter { $0.name == "feeds" }.compactMap(\.value) ?? []
        XCTAssertEqual(Set(feedIDs), ["12", "34", "56"])
    }

    func testFetchEntriesWithNoSubscriptionsSkipsTheRiver() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = { MockSyncTransport.response(200, body: Self.emptyFeedsJSON, for: $0) }

        let (entries, _) = try await context.engine.fetchEntries(account: context.account, cursor: nil)

        XCTAssertEqual(entries.count, 0)
        XCTAssertTrue(context.transport.requests.allSatisfy {
            !($0.url?.path ?? "").hasSuffix("/reader/river_stories")
        })
    }

    func testInitialBackfillParksPageInCursorAndResumes() async throws {
        let context = makeContext(session: "live")
        // Every page advertises one story, newest first across pages.
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/reader/feeds") {
                return MockSyncTransport.response(200, body: Self.feedsJSON, for: request)
            }
            let page = Int(MockSyncTransport.queryValue("page", of: request) ?? "1") ?? 1
            let story = self.storyJSON(hash: "12:page\(page)", timestamp: Int64(10_000 - page * 100))
            return MockSyncTransport.response(
                200, body: "{\"stories\": [\(story)], \"authenticated\": true}", for: request
            )
        }

        // First call runs to its page cap and parks the next page.
        let (first, cursor) = try await context.engine.fetchEntries(account: context.account, cursor: nil)
        XCTAssertEqual(first.count, NewsBlurEngine.maxPagesPerPull)

        // Cursor round-trips through its Codable state.
        let revived = try JSONDecoder().decode(SyncCursor.self, from: JSONEncoder().encode(cursor))
        XCTAssertEqual(revived, cursor)

        // The next call resumes the walk mid-archive (older stories than the
        // high-water mark still collected — backfill, not incremental).
        let riverRequestsBefore = context.transport.requests.filter {
            ($0.url?.path ?? "").hasSuffix("/reader/river_stories")
        }.count
        let (second, _) = try await context.engine.fetchEntries(account: context.account, cursor: revived)
        let riverRequests = context.transport.requests.filter {
            ($0.url?.path ?? "").hasSuffix("/reader/river_stories")
        }
        XCTAssertEqual(
            MockSyncTransport.queryValue("page", of: riverRequests[riverRequestsBefore]),
            String(NewsBlurEngine.maxPagesPerPull + 1),
            "Backfill resumes from the parked page"
        )
        XCTAssertEqual(second.count, NewsBlurEngine.maxPagesPerPull,
                       "Older archive pages collected despite the newer high-water mark")
    }

    func testIncrementalPullStopsAtKnownTimestamp() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/reader/feeds") {
                return MockSyncTransport.response(200, body: Self.feedsJSON, for: request)
            }
            let stories = [
                self.storyJSON(hash: "12:new", timestamp: 2100),
                self.storyJSON(hash: "12:seen", timestamp: 2000),
                self.storyJSON(hash: "12:older", timestamp: 1900)
            ]
            return MockSyncTransport.response(
                200, body: "{\"stories\": [\(stories.joined(separator: ","))], \"authenticated\": true}",
                for: request
            )
        }
        // A finished backfill: high-water mark only, no parked page.
        let cursor = SyncCursor(payload: #"{"newestSeenTimestamp": 2000}"#)

        let (entries, next) = try await context.engine.fetchEntries(account: context.account, cursor: cursor)

        XCTAssertEqual(entries.map(\.serviceEntryID), ["12:new", "12:seen"],
                       "The equality boundary is replayed so same-second new stories cannot be missed")
        let riverRequests = context.transport.requests.filter {
            ($0.url?.path ?? "").hasSuffix("/reader/river_stories")
        }
        XCTAssertEqual(riverRequests.count, 1, "The known story ends the walk on page one")
        XCTAssertTrue(next.payload.contains("2100"), "High-water mark advanced")
        XCTAssertFalse(next.payload.contains("nextPage"), "No backfill continuation on incremental pulls")
    }

    // MARK: - Unread / starred hash sets

    func testFetchUnreadIDsFlattensPerFeedHashes() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = {
            MockSyncTransport.response(200, body: """
            {"unread_feed_story_hashes": {"12": ["12:aaa111", "12:bbb222"], "34": ["34:ccc333"]},
             "authenticated": true}
            """, for: $0)
        }

        let unread = try await context.engine.fetchUnreadIDs(account: context.account)

        XCTAssertEqual(unread, ["12:aaa111", "12:bbb222", "34:ccc333"])
        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertTrue((request.url?.path ?? "").hasSuffix("/reader/unread_story_hashes"))
    }

    func testFetchStarredIDsUsesStarredHashes() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = {
            MockSyncTransport.response(
                200, body: #"{"starred_story_hashes": ["12:aaa111"], "authenticated": true}"#, for: $0
            )
        }

        let starred = try await context.engine.fetchStarredIDs(account: context.account)

        XCTAssertEqual(starred, ["12:aaa111"])
        let request = try XCTUnwrap(context.transport.requests.first)
        XCTAssertTrue((request.url?.path ?? "").hasSuffix("/reader/starred_story_hashes"))
    }

    // MARK: - State pushes

    func testApplyChunksMarkReadAndLoopsSingleHashEndpoints() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = {
            MockSyncTransport.response(200, body: #"{"result": "ok", "authenticated": true}"#, for: $0)
        }
        let readHashes = (1...250).map { "12:read\($0)" }
        let operations = [
            SyncOperation(accountID: context.account.id, kind: .markRead, serviceEntryIDs: readHashes),
            SyncOperation(accountID: context.account.id, kind: .markUnread,
                          serviceEntryIDs: ["12:u1", "12:u2"]),
            SyncOperation(accountID: context.account.id, kind: .star, serviceEntryIDs: ["12:s1"]),
            SyncOperation(accountID: context.account.id, kind: .unstar, serviceEntryIDs: ["12:x1"])
        ]

        try await context.engine.apply(operations, account: context.account)

        // Mark-read is the one batched endpoint: 250 hashes → 100+100+50.
        let readPosts = context.transport.requests(pathEndingIn: "/reader/mark_story_hashes_as_read")
        XCTAssertEqual(readPosts.map { MockSyncTransport.formValues("story_hash", of: $0).count },
                       [100, 100, 50])
        XCTAssertTrue(readPosts.allSatisfy { $0.httpMethod == "POST" })
        let pushed = readPosts.flatMap { MockSyncTransport.formValues("story_hash", of: $0) }
        XCTAssertEqual(pushed, readHashes, "Order preserved through chunking")

        // The single-hash endpoints get one POST per story.
        let unreadPosts = context.transport.requests(pathEndingIn: "/reader/mark_story_hash_as_unread")
        XCTAssertEqual(unreadPosts.map { MockSyncTransport.formValues("story_hash", of: $0) },
                       [["12:u1"], ["12:u2"]])
        let starPosts = context.transport.requests(pathEndingIn: "/reader/mark_story_hash_as_starred")
        XCTAssertEqual(starPosts.map { MockSyncTransport.formValues("story_hash", of: $0) }, [["12:s1"]])
        let unstarPosts = context.transport.requests(pathEndingIn: "/reader/mark_story_hash_as_unstarred")
        XCTAssertEqual(unstarPosts.map { MockSyncTransport.formValues("story_hash", of: $0) }, [["12:x1"]])
    }

    // MARK: - Subscription management

    func testSubscribePostsAddURLAndMapsTheReturnedFeed() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/reader/add_url") {
                return MockSyncTransport.response(200, body: """
                {"code": 1, "authenticated": true,
                 "feed": {"id": 99, "feed_title": "New Feed",
                          "feed_address": "https://new.example.com/feed.xml",
                          "feed_link": "https://new.example.com/"}}
                """, for: request)
            }
            return MockSyncTransport.response(404, for: request)
        }

        let subscription = try await context.engine.subscribe(
            url: URL(string: "https://new.example.com/feed.xml")!, account: context.account
        )

        let request = try XCTUnwrap(context.transport.requests(pathEndingIn: "/reader/add_url").first)
        XCTAssertEqual(MockSyncTransport.formValues("url", of: request),
                       ["https://new.example.com/feed.xml"])
        XCTAssertEqual(subscription.serviceFeedID, "99")
        XCTAssertEqual(subscription.title, "New Feed")
        XCTAssertEqual(subscription.feedURL.absoluteString, "https://new.example.com/feed.xml")
        XCTAssertEqual(subscription.siteURL?.absoluteString, "https://new.example.com/")
    }

    func testSubscribeFailureCodeThrowsInvalidResponse() async {
        let context = makeContext(session: "live")
        context.transport.responder = {
            MockSyncTransport.response(
                200, body: #"{"code": -1, "message": "Bad URL", "authenticated": true}"#, for: $0
            )
        }

        do {
            _ = try await context.engine.subscribe(url: URL(string: "https://nofeed.example.com/")!,
                                                   account: context.account)
            XCTFail("A feed-less add_url must throw")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
    }

    func testUnsubscribeRenameAndMoveRequestShapes() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/reader/feeds") {
                return MockSyncTransport.response(200, body: Self.feedsJSON, for: request)
            }
            return MockSyncTransport.response(200, body: #"{"result": "ok", "authenticated": true}"#, for: request)
        }

        try await context.engine.unsubscribe(feedID: "12", account: context.account)
        try await context.engine.rename(feedID: "12", to: "Better Name", account: context.account)
        // Feed 34 currently sits in "Tech"; move it to "News".
        try await context.engine.setFolders(feedID: "34", folders: ["News"], account: context.account)

        let deletePost = try XCTUnwrap(context.transport.requests(pathEndingIn: "/reader/delete_feed").first)
        XCTAssertEqual(MockSyncTransport.formValues("feed_id", of: deletePost), ["12"])

        let renamePost = try XCTUnwrap(context.transport.requests(pathEndingIn: "/reader/rename_feed").first)
        XCTAssertEqual(MockSyncTransport.formValues("feed_id", of: renamePost), ["12"])
        XCTAssertEqual(MockSyncTransport.formValues("feed_title", of: renamePost), ["Better Name"])

        let movePost = try XCTUnwrap(context.transport.requests(pathEndingIn: "/reader/move_feed_to_folder").first)
        XCTAssertEqual(MockSyncTransport.formValues("feed_id", of: movePost), ["34"])
        XCTAssertEqual(MockSyncTransport.formValues("in_folder", of: movePost), ["Tech"])
        XCTAssertEqual(MockSyncTransport.formValues("to_folder", of: movePost), ["News"])
    }

    func testMoveToTheCurrentFolderIsANoOp() async throws {
        let context = makeContext(session: "live")
        context.transport.responder = { request in
            if (request.url?.path ?? "").hasSuffix("/reader/feeds") {
                return MockSyncTransport.response(200, body: Self.feedsJSON, for: request)
            }
            return MockSyncTransport.response(200, body: #"{"result": "ok", "authenticated": true}"#, for: request)
        }

        try await context.engine.setFolders(feedID: "34", folders: ["Tech"], account: context.account)

        XCTAssertTrue(context.transport.requests(pathEndingIn: "/reader/move_feed_to_folder").isEmpty)
    }

    func testSingleFolderCapability() {
        let context = makeContext()
        XCTAssertEqual(context.engine.folderEditCapability(for: context.account), .singleFolder)
    }

    // MARK: - Error mapping

    func testRateLimitedResponseMapsRetryAfter() async {
        let context = makeContext(session: "live")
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
        let context = makeContext(session: "live")
        context.transport.responder = { MockSyncTransport.response(200, body: "<html>maintenance</html>", for: $0) }

        do {
            _ = try await context.engine.fetchSubscriptions(account: context.account)
            XCTFail("Malformed body must throw")
        } catch {
            guard case .invalidResponse = error as? SyncEngineError else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
    }

    func testMissingCredentialSurfacesAuthenticationRequired() async {
        let context = makeContext(password: nil)

        do {
            try await context.engine.authenticate(account: context.account)
            XCTFail("No stored password must throw")
        } catch {
            XCTAssertEqual(error as? SyncEngineError, .authenticationRequired)
        }
        XCTAssertTrue(context.transport.requests.isEmpty)
    }

    // MARK: - Integration through FeedStore

    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsBlurEngineTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    /// The full sync pass against the real engine and a NewsBlur-shaped
    /// transcript, starting from a password-only credential: the session
    /// login happens implicitly, the queued push rides
    /// mark_story_hashes_as_read before the pull, river stories land as
    /// Articles keyed by story hash, and the hash sets reconcile read/star.
    func testFixtureBackedSyncPassLandsServiceArticles() async throws {
        let store = makeStore()
        let account = store.accountsStore.addAccount(
            kind: .newsblur, label: "NewsBlur (test)", username: "alice"
        )
        try store.accountsStore.credentialStore.save(AccountCredential(password: "secret"), for: account.id)
        let transport = MockSyncTransport()
        transport.responder = { request in
            let path = request.url?.path ?? ""
            switch true {
            case path.hasSuffix("/api/login"):
                return Self.loginResponse(for: request)
            case path.hasSuffix("/reader/mark_story_hashes_as_read"):
                return MockSyncTransport.response(200, body: #"{"result": "ok", "authenticated": true}"#, for: request)
            case path.hasSuffix("/reader/feeds"):
                return MockSyncTransport.response(200, body: """
                {"feeds": {"12": {"id": 12, "feed_title": "Service Feed",
                                  "feed_address": "https://service.example.com/rss.xml",
                                  "feed_link": "https://service.example.com/"}},
                 "folders": [{"News": [12]}],
                 "authenticated": true}
                """, for: request)
            case path.hasSuffix("/reader/river_stories"):
                if MockSyncTransport.queryValue("page", of: request) == "1" {
                    let stories = [
                        self.storyJSON(hash: "12:aaa111", timestamp: 1_782_900_000,
                                       permalink: "https://service.example.com/1"),
                        self.storyJSON(hash: "12:bbb222", timestamp: 1_782_903_600,
                                       permalink: "https://service.example.com/2")
                    ]
                    return MockSyncTransport.response(
                        200, body: "{\"stories\": [\(stories.joined(separator: ","))], \"authenticated\": true}",
                        for: request
                    )
                }
                return MockSyncTransport.response(200, body: #"{"stories": [], "authenticated": true}"#, for: request)
            case path.hasSuffix("/reader/unread_story_hashes"):
                return MockSyncTransport.response(
                    200, body: #"{"unread_feed_story_hashes": {"12": ["12:aaa111"]}, "authenticated": true}"#,
                    for: request
                )
            case path.hasSuffix("/reader/starred_story_hashes"):
                return MockSyncTransport.response(
                    200, body: #"{"starred_story_hashes": ["12:bbb222"], "authenticated": true}"#, for: request
                )
            default:
                return MockSyncTransport.response(404, for: request)
            }
        }
        store.accountsStore.engineRegistry.register(
            NewsBlurEngine(credentialStore: store.accountsStore.credentialStore, transport: transport),
            for: .newsblur
        )
        store.accountsStore.operationQueue.enqueueStateChange(
            .markRead, serviceEntryIDs: ["12:queued9"], accountID: account.id
        )

        await store.syncServiceAccount(account)

        // Session login happened exactly once, implicitly, from the password.
        XCTAssertEqual(transport.requests.filter { ($0.url?.path ?? "").hasSuffix("/api/login") }.count, 1)
        // The queued push went out through the batched read endpoint before
        // the pull.
        let readPush = try XCTUnwrap(transport.requests(pathEndingIn: "/reader/mark_story_hashes_as_read").first)
        XCTAssertEqual(MockSyncTransport.formValues("story_hash", of: readPush), ["12:queued9"])
        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty)

        // Subscription materialized with folder → category.
        let feed = try XCTUnwrap(store.feeds.first { $0.accountID == account.id })
        XCTAssertEqual(feed.serviceFeedID, "12")
        XCTAssertEqual(feed.categories, ["News"])

        // Stories landed as Articles; the hash sets reconciled read/star.
        let articles = store.articlesByFeed[feed.id] ?? []
        XCTAssertEqual(articles.count, 2)
        let byHash = Dictionary(uniqueKeysWithValues: articles.compactMap { article in
            article.serviceEntryID.map { ($0, article) }
        })
        XCTAssertEqual(byHash["12:aaa111"]?.isRead, false, "In the unread hash set → unread")
        XCTAssertEqual(byHash["12:bbb222"]?.isRead, true, "Absent from the unread set → read")
        XCTAssertEqual(byHash["12:bbb222"]?.isStarred, true, "In the starred hash set → starred")
        XCTAssertEqual(byHash["12:aaa111"]?.externalID, "https://service.example.com/1")
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 1)

        // Cursor carries the high-water mark; status stamped.
        let cursor = try XCTUnwrap(store.accountsStore.cursor(for: account.id))
        XCTAssertTrue(cursor.payload.contains("1782903600"))
        guard case .synced = store.accountsStore.status(for: account.id) else {
            return XCTFail("Completed pass must report synced")
        }
    }
}
