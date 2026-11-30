import XCTest
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

@MainActor
final class LaunchReliabilityTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testFailedCheckpointRetainsLatestEditsAndRecovers() async throws {
        let root = try directory()
        let persistence = PersistenceStore(baseURL: root)
        let feed = Feed(name: "Test", feedURL: URL(string: "https://example.com/feed")!)
        let article = Article(feedID: feed.id, externalID: "story", title: "Story")
        let store = FeedStore(persistence: persistence, contentStore: ArticleContentStore(directory: root.appendingPathComponent("content")))
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]
        store.persistFeeds(store.feeds)
        store.markRead(article)
        let shards = root.appendingPathComponent("articles")
        try? FileManager.default.removeItem(at: shards)
        try Data().write(to: shards) // Deterministic full/unwritable-disk stand-in.
        let failed = await store.flushPendingPersistenceAsync()
        XCTAssertFalse(failed)
        XCTAssertNotNil(store.persistenceError)
        store.toggleStar(try XCTUnwrap(store.article(for: article.id)))
        try FileManager.default.removeItem(at: shards)
        let recovered = await store.flushPendingPersistenceAsync()
        XCTAssertTrue(recovered)
        XCTAssertNil(store.persistenceError)
        let loaded = await persistence.loadArticles()
        XCTAssertEqual(loaded?.articles.first?.isRead, true)
        XCTAssertEqual(loaded?.articles.first?.isStarred, true)
        XCTAssertEqual(persistence.loadFeeds()?.first?.id, feed.id)
    }

    func testFailedFullCheckpointDoesNotPruneOtherShards() throws {
        let root = try directory()
        let persistence = PersistenceStore(baseURL: root)
        let old = Article(feedID: UUID(), externalID: "old", title: "Keep until commit")
        XCTAssertTrue(persistence.saveArticles([old]))
        let next = Article(feedID: UUID(), externalID: "new", title: "New")
        let blocked = root.appendingPathComponent("articles/\(next.feedID.uuidString).json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        XCTAssertFalse(persistence.saveArticles([next]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("articles/\(old.feedID.uuidString).json").path))
    }

    func testMetadataRetryKeepsLatestValueAndDeletion() throws {
        let root = try directory()
        let persistence = PersistenceStore(baseURL: root)
        let path = root.appendingPathComponent("topics.json")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        XCTAssertFalse(persistence.saveTopics([]))
        XCTAssertFalse(persistence.retryMetadataWrites())
        try FileManager.default.removeItem(at: path)
        XCTAssertTrue(persistence.retryMetadataWrites())
        XCTAssertEqual(persistence.loadTopics()?.count, 0)
        let queuePath = root.appendingPathComponent("sync_queue.json")
        try FileManager.default.createDirectory(at: queuePath, withIntermediateDirectories: true)
        try Data().write(to: queuePath.appendingPathComponent("blocked"))
        // A missing file is a successful idempotent deletion.
        try FileManager.default.removeItem(at: queuePath)
        XCTAssertTrue(persistence.saveSyncQueue([]))
    }

    func testFailedContentWriteDoesNotBecomeSuccessfulCacheHit() async throws {
        let root = try directory().appendingPathComponent("content")
        try Data().write(to: root)
        let content = ArticleContentStore(directory: root)
        let id = UUID()
        let saved = await content.save(ArticleContent(contentText: "Body"), for: id)
        XCTAssertFalse(saved)
        let cached = await content.content(for: id)
        XCTAssertNil(cached)
        try FileManager.default.removeItem(at: root)
        let retried = await content.save(ArticleContent(contentText: "Body"), for: id)
        XCTAssertTrue(retried)
    }

    func testAccountKeepsAuthenticatedIdentityAndToken() async throws {
        let credentials = InMemoryAccountCredentialStore()
        let persistence = PersistenceStore(baseURL: try directory())
        let accounts = AccountsStore(persistence: persistence, credentialStore: credentials)
        accounts.engineRegistry.register(AuthenticationEngine(credentials: credentials), for: .feedbin)
        let draft = Account(kind: .feedbin, label: "Test")
        let added = try await accounts.addAuthenticatedAccount(draft, credential: AccountCredential(password: "test"))
        XCTAssertEqual(added.id, draft.id)
        XCTAssertEqual(persistence.loadAccounts()?.first?.id, draft.id)
        XCTAssertEqual(try credentials.credential(for: draft.id)?.apiToken, "minted-token")
    }

    func testFailedAccountRemovalKeepsRosterAndCredential() async throws {
        let root = try directory()
        let credentials = InMemoryAccountCredentialStore()
        let accounts = AccountsStore(persistence: PersistenceStore(baseURL: root), credentialStore: credentials)
        accounts.engineRegistry.register(AuthenticationEngine(credentials: credentials), for: .feedbin)
        let account = try await accounts.addAuthenticatedAccount(Account(kind: .feedbin, label: "Test"), credential: AccountCredential(password: "working"))
        let roster = root.appendingPathComponent("accounts.json")
        try FileManager.default.removeItem(at: roster)
        try FileManager.default.createDirectory(at: roster, withIntermediateDirectories: true)
        XCTAssertNil(accounts.removeAccount(id: account.id))
        XCTAssertEqual(accounts.accounts.first?.id, account.id)
        XCTAssertNotNil(try credentials.credential(for: account.id))
        XCTAssertNotNil(accounts.persistenceError)
    }

    func testCredentialUpdateFailureKeepsWorkingSecret() async throws {
        let credentials = InMemoryAccountCredentialStore()
        let accounts = AccountsStore(persistence: PersistenceStore(baseURL: try directory()), credentialStore: credentials)
        accounts.engineRegistry.register(AuthenticationEngine(credentials: credentials), for: .feedbin)
        let account = try await accounts.addAuthenticatedAccount(Account(kind: .feedbin, label: "Test"), credential: AccountCredential(password: "working"))
        let previous = try credentials.credential(for: account.id)
        accounts.engineRegistry.register(AuthenticationEngine(credentials: credentials, rejects: true), for: .feedbin)
        do {
            try await accounts.updateCredential(for: account, credential: AccountCredential(password: "wrong"))
            XCTFail("Authentication should fail")
        } catch {}
        XCTAssertEqual(try credentials.credential(for: account.id), previous)
    }

    func testCredentialUpdateKeepsMintedToken() async throws {
        let credentials = InMemoryAccountCredentialStore()
        let accounts = AccountsStore(persistence: PersistenceStore(baseURL: try directory()), credentialStore: credentials)
        accounts.engineRegistry.register(AuthenticationEngine(credentials: credentials), for: .feedbin)
        let account = try await accounts.addAuthenticatedAccount(Account(kind: .feedbin, label: "Test"), credential: AccountCredential(password: "old"))
        try await accounts.updateCredential(for: account, credential: AccountCredential(password: "new"))
        XCTAssertEqual(try credentials.credential(for: account.id)?.password, "new")
        XCTAssertEqual(try credentials.credential(for: account.id)?.apiToken, "minted-token")
    }

    func testMalformedSharedLinkStaysVisibleUntilDiscarded() async throws {
        let root = try directory()
        let queue = ShareActionQueue(container: root)
        try queue.enqueue(PendingShareAction(kind: .save, url: URL(string: "file:///invalid")!, title: "Invalid", queuedAt: Date()))
        let inbox = ShareInboxStore(container: root)
        let store = FeedStore(persistence: PersistenceStore(baseURL: root.appendingPathComponent("library")), contentStore: ArticleContentStore(directory: root.appendingPathComponent("content")))
        await inbox.process(store: store)
        XCTAssertEqual(inbox.items.count, 1)
        XCTAssertNotNil(inbox.items.first?.failure)
        inbox.errorMessage = nil
        await inbox.process(store: store)
        XCTAssertNil(inbox.errorMessage, "Failed entries should not cause an alert on every foreground")
        inbox.discard(try XCTUnwrap(inbox.items.first))
        XCTAssertTrue(inbox.items.isEmpty)
    }

    func testSuccessfulSharedLinkNamesBookmarksBeforeLeavingQueue() async throws {
        let root = try directory()
        let queue = ShareActionQueue(container: root)
        try queue.enqueue(PendingShareAction(
            kind: .save,
            url: URL(string: "https://example.com/shared-story")!,
            title: "Shared story",
            queuedAt: Date()
        ))
        let inbox = ShareInboxStore(container: root)
        let store = FeedStore(
            persistence: PersistenceStore(baseURL: root.appendingPathComponent("library")),
            contentStore: ArticleContentStore(directory: root.appendingPathComponent("content"))
        )

        await inbox.process(store: store)

        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(inbox.completionMessage, "Link saved to Bookmarks.")
        XCTAssertEqual(store.savedLinksFeed?.name, "Saved Links")
        XCTAssertEqual(store.starredCount, 1)
    }

    func testFailedAccountRosterWriteRemovesDraftCredentials() async throws {
        let root = try directory()
        let credentials = InMemoryAccountCredentialStore()
        let accounts = AccountsStore(persistence: PersistenceStore(baseURL: root), credentialStore: credentials)
        accounts.engineRegistry.register(AuthenticationEngine(credentials: credentials), for: .feedbin)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("accounts.json"), withIntermediateDirectories: true)
        let draft = Account(kind: .feedbin, label: "Test")
        do {
            _ = try await accounts.addAuthenticatedAccount(draft, credential: AccountCredential(password: "test"))
            XCTFail("An unwritable roster must fail")
        } catch {}
        XCTAssertTrue(accounts.accounts.isEmpty)
        XCTAssertNil(try credentials.credential(for: draft.id))
    }

    func testAuthenticationFailureLeavesNoAccountOrCredential() async throws {
        let root = try directory()
        let credentials = InMemoryAccountCredentialStore()
        let accounts = AccountsStore(persistence: PersistenceStore(baseURL: root), credentialStore: credentials)
        accounts.engineRegistry.register(AuthenticationEngine(credentials: credentials, rejects: true), for: .feedbin)
        let draft = Account(kind: .feedbin, label: "Test")
        do {
            _ = try await accounts.addAuthenticatedAccount(draft, credential: AccountCredential(password: "wrong"))
            XCTFail("Authentication must fail")
        } catch {}
        XCTAssertTrue(accounts.accounts.isEmpty)
        XCTAssertNil(try credentials.credential(for: draft.id))
    }

    func testWeatherAcceptsZeroAxesAndInvalidatesLocationCache() async throws {
        let transport = WeatherTransport()
        let service = SharedWeatherService(fetch: { await transport.response($0) })
        service.configure(city: "Equator", lat: 0, lon: 30, units: .celsius)
        service.fetchIfNeeded()
        await service.waitForRefresh()
        XCTAssertNotNil(service.current)
        service.fetchIfNeeded()
        await service.waitForRefresh()
        var count = await transport.count
        XCTAssertEqual(count, 1)
        service.configure(city: "Meridian", lat: 51, lon: 0, units: .celsius)
        XCTAssertNil(service.current)
        service.fetchIfNeeded()
        await service.waitForRefresh()
        count = await transport.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(service.current?.city, "Meridian")
        service.configure(city: "Origin", lat: 0, lon: 0, units: .celsius)
        service.fetchIfNeeded()
        await service.waitForRefresh()
        XCTAssertNotNil(service.current)
    }

    func testWeatherUsesForecastHourAndRejectsOverflow() throws {
        let weather = SharedWeatherService.decode(WeatherTransport.data, city: "Test", units: .celsius, now: .distantPast)
        XCTAssertEqual(weather?.humidity, 82)
        XCTAssertEqual(weather?.feelsLike, 14)
        let invalid = Data(String(decoding: WeatherTransport.data, as: UTF8.self).replacingOccurrences(of: "\"temperature\":20", with: "\"temperature\":1e100").utf8)
        XCTAssertNil(SharedWeatherService.decode(invalid, city: "Test", units: .celsius, now: Date()))
    }

    func testServerValidationIsSharedAndRequiresHTTPS() {
        XCTAssertEqual(AccountProvider.normalizedServerURL("rss.example.com")?.scheme, "https")
        XCTAssertNil(AccountProvider.normalizedServerURL("http://rss.example.com"))
        XCTAssertNil(AccountProvider.normalizedServerURL("file:///private/test"))
        XCTAssertNil(AccountProvider.normalizedServerURL("https://name:secret@example.com"))
    }
}

private actor WeatherTransport {
    var count = 0
    static let data = Data(#"{"current_weather":{"temperature":20,"weathercode":0,"is_day":1,"windspeed":5,"time":"2026-09-08T18:15"},"hourly":{"time":["2026-09-08T00:00","2026-09-08T18:00"],"relativehumidity_2m":[1,82],"apparent_temperature":[2,14]}}"#.utf8)
    func response(_ url: URL) -> (Data, URLResponse) {
        count += 1
        return (Self.data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private struct AuthenticationEngine: SyncEngine {
    let credentials: any AccountCredentialStoring
    var rejects = false
    func authenticate(account: Account) async throws {
        if rejects { throw SyncEngineError.authenticationRequired }
        var credential = try credentials.credential(for: account.id) ?? AccountCredential()
        credential.apiToken = "minted-token"
        try credentials.save(credential, for: account.id)
    }
    func fetchSubscriptions(account: Account) async throws -> [ServiceSubscription] { [] }
    func fetchEntries(account: Account, cursor: SyncCursor?) async throws -> (entries: [ServiceEntry], cursor: SyncCursor) { ([], SyncCursor(payload: "")) }
    func fetchUnreadIDs(account: Account) async throws -> Set<String> { [] }
    func fetchStarredIDs(account: Account) async throws -> Set<String> { [] }
    func apply(_ operations: [SyncOperation], account: Account) async throws {}
    func subscribe(url: URL, account: Account) async throws -> ServiceSubscription { throw SyncEngineError.invalidResponse("Not used") }
    func unsubscribe(feedID: String, account: Account) async throws {}
    func rename(feedID: String, to name: String, account: Account) async throws {}
    func setFolders(feedID: String, folders: [String], account: Account) async throws {}
}
