import XCTest
@testable import NewsApp

/// FeedStore's account integration: read/star write-path routing into the
/// operation queue (local articles must stay queue-free), the ServiceEntry →
/// mergeEntries seam, the engine sync pass, reconciliation, the service
/// retention rule, and the CloudKit exclusion filter. All offline; the mock
/// engine stands in for Phase 1's conformances.
@MainActor
final class FeedStoreAccountSyncTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppAccountSyncTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    private func makeServiceAccount(in store: FeedStore) -> Account {
        store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
    }

    private func makeServiceFeed(account: Account, name: String = "Service Feed") -> Feed {
        Feed(
            name: name,
            feedURL: URL(string: "https://service.example.com/\(UUID().uuidString).xml")!,
            accountID: account.id,
            serviceFeedID: "feed/\(name)"
        )
    }

    /// Poll on the main actor until the condition holds (same pattern as
    /// FeedStoreCacheTests — detached work hops back via MainActor.run).
    private func waitUntil(
        timeout: TimeInterval = 10,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: - Write-path routing

    func testDetachedMergePreservesOnlyPointMutationsMadeAfterItsSnapshot() {
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let baseline = Article(feedID: feed.id, externalID: "guid-1", title: "Old")
        var current = baseline
        current.isRead = true
        current.isStarred = true
        current.hasContentText = true
        current.imageURL = URL(string: "https://example.com/discovered.jpg")
        var fetched = baseline
        fetched.title = "Updated by feed"
        fetched.isRead = false

        let result = FeedStore.preservingPointMutations(
            baseline: [baseline], current: [current], merged: [fetched]
        )

        XCTAssertEqual(result.first?.title, "Updated by feed", "Fetched metadata still applies")
        XCTAssertEqual(result.first?.isRead, true)
        XCTAssertEqual(result.first?.isStarred, true)
        XCTAssertEqual(result.first?.hasContentText, true)
        XCTAssertEqual(result.first?.imageURL, current.imageURL)
    }

    func testMarkReadOnLocalArticleEnqueuesNothing() {
        let store = makeStore()
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let article = Article(feedID: feed.id, externalID: "guid-1", title: "Local Story")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]

        store.markRead(article)

        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty)
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, true)
    }

    func testMarkReadOnServiceArticleEnqueuesMarkRead() {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let feed = makeServiceFeed(account: account)
        let article = Article(feedID: feed.id, externalID: "guid-1", serviceEntryID: "e1", title: "Story")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]

        store.markRead(article)

        let ops = store.accountsStore.operationQueue.operations(for: account.id)
        XCTAssertEqual(ops.map(\.kind), [.markRead])
        XCTAssertEqual(ops.first?.serviceEntryIDs, ["e1"])
        // Local-first: the UI state changed exactly as for a local article.
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, true)
    }

    func testMarkReadThenUnreadThroughStoreLeavesQueueEmpty() {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let feed = makeServiceFeed(account: account)
        let article = Article(feedID: feed.id, externalID: "guid-1", serviceEntryID: "e1", title: "Story")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]

        store.markRead(article)
        let readCopy = store.articlesByFeed[feed.id]!.first!
        store.markRead(readCopy, isRead: false)

        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty,
                      "markRead followed by markUnread for the same entry collapses")
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, false)
    }

    func testToggleStarEnqueuesStarThenCollapsesOnUnstar() {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let feed = makeServiceFeed(account: account)
        let article = Article(feedID: feed.id, externalID: "guid-1", serviceEntryID: "e1", title: "Story")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]
        store.rebuildStarredCount()

        store.toggleStar(article)
        XCTAssertEqual(store.accountsStore.operationQueue.operations(for: account.id).map(\.kind), [.star])

        let starred = store.articlesByFeed[feed.id]!.first!
        store.toggleStar(starred)
        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty)
    }

    func testArticleWithoutServiceEntryIDIsSkippedByTheQueue() {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let feed = makeServiceFeed(account: account)
        // Predates the service linkage: no serviceEntryID to address.
        let article = Article(feedID: feed.id, externalID: "guid-1", title: "Story")
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]

        store.markRead(article)

        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty)
        XCTAssertEqual(store.articlesByFeed[feed.id]?.first?.isRead, true)
    }

    func testMarkAllAsReadFansOutBatchedPerAccount() {
        let store = makeStore()
        let firstAccount = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
        let secondAccount = store.accountsStore.addAccount(kind: .greader, label: "FreshRSS (test)")
        let localFeed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let firstFeed = makeServiceFeed(account: firstAccount, name: "First")
        let secondFeed = makeServiceFeed(account: secondAccount, name: "Second")

        store.feeds = [localFeed, firstFeed, secondFeed]
        store.articlesByFeed = [
            localFeed.id: [Article(feedID: localFeed.id, externalID: "l1", title: "Local")],
            firstFeed.id: [
                Article(feedID: firstFeed.id, externalID: "a1", serviceEntryID: "f-1", title: "A"),
                Article(feedID: firstFeed.id, externalID: "a2", serviceEntryID: "f-2", title: "B")
            ],
            secondFeed.id: [
                Article(feedID: secondFeed.id, externalID: "b1", serviceEntryID: "g-1", title: "C")
            ]
        ]

        store.markAllAsRead(for: .list(FeedStore.allFeedsID))

        let firstOps = store.accountsStore.operationQueue.operations(for: firstAccount.id)
        XCTAssertEqual(firstOps.count, 1, "Fan-out batches per account")
        XCTAssertEqual(firstOps.first?.kind, .markRead)
        XCTAssertEqual(Set(firstOps.first?.serviceEntryIDs ?? []), ["f-1", "f-2"])

        let secondOps = store.accountsStore.operationQueue.operations(for: secondAccount.id)
        XCTAssertEqual(secondOps.first?.serviceEntryIDs, ["g-1"])

        // Nothing was queued for the local feed's article.
        let allOps = store.accountsStore.operationQueue.operations
        XCTAssertEqual(allOps.count, 2)
    }

    // MARK: - ServiceEntry → merge seam

    func testServiceEntryMapsToFeedEntryPreservingBothIdentities() {
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let entry = ServiceEntry(
            serviceEntryID: "12345",
            serviceFeedID: "feed/1",
            externalID: "guid-1",
            title: "Hello",
            link: "https://example.com/1",
            summary: "Summary",
            contentHTML: "<p>Body</p>",
            author: "Jane",
            publishedAt: published,
            imageURL: "https://example.com/1.jpg"
        )
        let feedEntry = entry.feedEntry
        XCTAssertEqual(feedEntry.externalID, "guid-1", "Dedupe/merge key on the item's own identity")
        XCTAssertEqual(feedEntry.serviceEntryID, "12345", "State pushes address the service id")
        XCTAssertEqual(feedEntry.title, "Hello")
        XCTAssertEqual(feedEntry.link, "https://example.com/1")
        XCTAssertEqual(feedEntry.contentHTML, "<p>Body</p>")
        XCTAssertEqual(feedEntry.publishedAt, published)
    }

    func testMergeEntriesPropagatesServiceEntryID() {
        let feed = Feed(name: "F", feedURL: URL(string: "https://example.com/rss.xml")!)
        // Existing article from before the service linked (no service id).
        let existing = Article(feedID: feed.id, externalID: "guid-1", title: "Old Title")
        let entries = [
            FeedEntry(externalID: "guid-1", title: "Old Title", serviceEntryID: "e1"),
            FeedEntry(externalID: "guid-2", title: "Brand New", serviceEntryID: "e2")
        ]

        let merged = FeedStore.mergeEntries(entries: entries, existing: [existing], feed: feed)

        let byExternalID = Dictionary(uniqueKeysWithValues: merged.articles.map { ($0.externalID, $0) })
        XCTAssertEqual(byExternalID["guid-1"]?.serviceEntryID, "e1", "Re-served article adopts the service id")
        XCTAssertEqual(byExternalID["guid-1"]?.id, existing.id, "Same article, updated in place")
        XCTAssertEqual(byExternalID["guid-2"]?.serviceEntryID, "e2", "New article carries it from creation")
    }

    // async: mergeServiceEntries hops its per-entry work off the main actor
    // (the beachball fix); the assertions are unchanged.
    func testMergeServiceEntriesRoutesThroughSharedMergeWithStreamState() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        var feed = makeServiceFeed(account: account)
        feed.serviceFeedID = "feed/1"
        store.feeds = [feed]

        let entries = [
            ServiceEntry(serviceEntryID: "e1", serviceFeedID: "feed/1", externalID: "guid-1",
                         title: "First", isRead: true, isStarred: false),
            ServiceEntry(serviceEntryID: "e2", serviceFeedID: "feed/1", externalID: "guid-2",
                         title: "Second", isRead: false, isStarred: true),
            // Unknown subscription: dropped, never crashes the pass.
            ServiceEntry(serviceEntryID: "e9", serviceFeedID: "feed/unknown", externalID: "guid-9", title: "Orphan")
        ]
        await store.mergeServiceEntries(entries, for: account)

        let articles = store.articlesByFeed[feed.id] ?? []
        XCTAssertEqual(articles.count, 2)
        let byEntryID = Dictionary(uniqueKeysWithValues: articles.compactMap { article in
            article.serviceEntryID.map { ($0, article) }
        })
        XCTAssertEqual(byEntryID["e1"]?.isRead, true)
        XCTAssertEqual(byEntryID["e2"]?.isStarred, true)
        XCTAssertEqual(store.starredCount, 1, "Maintained bookmark counter tracks stream state")
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 1)
    }

    /// The beachball contract (owner issue: a 500-entry initial import must
    /// never run as one monolithic main-actor pass): the merge path applies
    /// in bounded slices, provable through the injectable batch size and the
    /// application counter.
    func testMergeServiceEntriesAppliesLargeImportInBoundedBatches() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        var feed = makeServiceFeed(account: account)
        feed.serviceFeedID = "feed/1"
        store.feeds = [feed]
        store.serviceMergeBatchSize = 100

        let entries = (0..<500).map { index in
            ServiceEntry(
                serviceEntryID: "e\(index)", serviceFeedID: "feed/1", externalID: "guid-\(index)",
                title: "Story &amp; Report \(index)",
                summary: "<p>Summary \(index)</p>",
                publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                isRead: index.isMultiple(of: 2),
                isStarred: index == 3
            )
        }
        await store.mergeServiceEntries(entries, for: account)

        XCTAssertEqual(store.serviceMergeApplications, 5,
                       "500 entries at batch size 100 must commit as 5 main-actor slices, not 1")
        let articles = store.articlesByFeed[feed.id] ?? []
        XCTAssertEqual(articles.count, 500, "Slice-by-slice merging loses nothing")
        // The heavy work still happened: entities decoded, HTML stripped,
        // stream state applied across slice boundaries.
        XCTAssertTrue(articles.allSatisfy { $0.title.contains("Story & Report") })
        XCTAssertTrue(articles.allSatisfy { $0.summary?.hasPrefix("Summary") == true })
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 250)
        XCTAssertEqual(store.starredCount, 1)
    }

    func testMergeServiceEntriesSmallPullIsOneApplication() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        var feed = makeServiceFeed(account: account)
        feed.serviceFeedID = "feed/1"
        store.feeds = [feed]

        await store.mergeServiceEntries([
            ServiceEntry(serviceEntryID: "e1", serviceFeedID: "feed/1", externalID: "g1", title: "One")
        ], for: account)

        XCTAssertEqual(store.serviceMergeApplications, 1,
                       "Incremental pulls below the batch size stay a single application")
    }

    // MARK: - Engine sync pass

    func testSyncServiceAccountRunsFullPassThroughEngine() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let engine = MockSyncEngine()
        store.accountsStore.engineRegistry.register(engine, for: .feedbin)

        // A queued local change: push-before-pull must deliver it.
        store.accountsStore.operationQueue.enqueueStateChange(
            .markRead, serviceEntryIDs: ["e0"], accountID: account.id
        )

        engine.subscriptions = [
            ServiceSubscription(
                serviceFeedID: "feed/1",
                title: "Service Feed",
                feedURL: URL(string: "https://service.example.com/rss.xml")!,
                folders: ["Tech"]
            )
        ]
        engine.entries = [
            ServiceEntry(serviceEntryID: "e1", serviceFeedID: "feed/1", externalID: "guid-1", title: "Story")
        ]
        engine.unreadIDs = ["e1"]
        engine.starredIDs = ["e1"]
        engine.nextCursor = SyncCursor(payload: "cursor-42")

        await store.syncServiceAccount(account)

        // Queue drained first.
        XCTAssertEqual(engine.appliedBatches.count, 1)
        XCTAssertTrue(store.accountsStore.operationQueue.isEmpty)

        // Subscription materialized as a service feed with folder → category.
        let feed = store.feeds.first { $0.accountID == account.id }
        XCTAssertEqual(feed?.serviceFeedID, "feed/1")
        XCTAssertEqual(feed?.categories, ["Tech"])

        // Entry merged through the shared path, reconciled to unread+starred.
        let article = store.articlesByFeed[feed!.id]?.first
        XCTAssertEqual(article?.serviceEntryID, "e1")
        XCTAssertEqual(article?.externalID, "guid-1")
        XCTAssertEqual(article?.isRead, false)
        XCTAssertEqual(article?.isStarred, true)

        // Cursor advanced (first pull sees nil), status stamped.
        XCTAssertEqual(engine.receivedCursors, [nil])
        XCTAssertEqual(store.accountsStore.cursor(for: account.id)?.payload, "cursor-42")
        guard case .synced = store.accountsStore.status(for: account.id) else {
            return XCTFail("Completed pass must report synced")
        }
        XCTAssertNotNil(store.accountsStore.account(for: account.id)?.lastSyncedAt)
    }

    func testSyncServiceAccountWithoutEngineNoOpsWithClearStatus() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)

        await store.syncServiceAccount(account)

        guard case .unavailable = store.accountsStore.status(for: account.id) else {
            return XCTFail("Engine-less kinds must surface an unavailable status, not an error")
        }
        XCTAssertTrue(store.feeds.isEmpty)
    }

    func testAuthFailureSurfacesSignInAgain() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let engine = MockSyncEngine()
        engine.applyError = SyncEngineError.authenticationRequired
        store.accountsStore.engineRegistry.register(engine, for: .feedbin)
        store.accountsStore.operationQueue.enqueueStateChange(
            .markRead, serviceEntryIDs: ["e1"], accountID: account.id
        )

        await store.syncServiceAccount(account)

        // Deliberate contract change: auth failures now surface the
        // SyncEngineError LocalizedError text everywhere instead of the
        // bare "Sign in again" label, so all surfaces phrase it alike.
        let expected = "Sign in again to continue syncing."
        XCTAssertEqual(store.accountsStore.status(for: account.id), .error(expected))
        XCTAssertEqual(store.accountsStore.account(for: account.id)?.lastSyncError, expected)
        XCTAssertEqual(store.accountsStore.operationQueue.pauseReason(for: account.id), .authenticationRequired)
    }

    func testServiceAccessFailureSurfacesBillingMessage() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let engine = MockSyncEngine()
        engine.applyError = SyncEngineError.serviceAccessRequired(
            service: "Feedbin", reason: .accountInactive
        )
        store.accountsStore.engineRegistry.register(engine, for: .feedbin)
        store.accountsStore.operationQueue.enqueueStateChange(
            .markRead, serviceEntryIDs: ["e1"], accountID: account.id
        )

        await store.syncServiceAccount(account)

        let expected = "Feedbin accepted your sign-in, but the account is inactive. Check your subscription or billing to continue syncing."
        XCTAssertEqual(store.accountsStore.status(for: account.id), .error(expected))
        XCTAssertEqual(store.accountsStore.account(for: account.id)?.lastSyncError, expected)
        XCTAssertEqual(
            store.accountsStore.operationQueue.pauseReason(for: account.id),
            .serviceAccessRequired(service: "Feedbin", reason: .accountInactive)
        )
    }

    // MARK: - Rate limiting is a pause, not an error (PRD §6.7)

    func testRateLimitedPullPausesAccountUntilWindowCloses() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let engine = MockSyncEngine()
        store.accountsStore.engineRegistry.register(engine, for: .feedbin)
        let until = Date().addingTimeInterval(3600)
        engine.subscriptionsError = SyncEngineError.rateLimited(until: until)

        await store.syncServiceAccount(account)

        XCTAssertEqual(store.accountsStore.status(for: account.id), .paused(until: until))
        XCTAssertNil(store.accountsStore.account(for: account.id)?.lastSyncError,
                     "A pause is informational; nothing is wrong")

        // While the window is open, refresh passes skip the account
        // entirely — no request burst against a throttling server.
        engine.subscriptionsError = nil
        await store.syncServiceAccount(account)
        XCTAssertEqual(engine.subscriptionFetchCount, 1, "Deferred pass must not touch the engine")
        XCTAssertEqual(store.accountsStore.status(for: account.id), .paused(until: until))

        // Sync Now is an explicit retry: it overrides the window.
        await store.syncAccountNow(account.id)
        XCTAssertEqual(engine.subscriptionFetchCount, 2)
        guard case .synced = store.accountsStore.status(for: account.id) else {
            return XCTFail("Manual retry past the throttle must complete the pass")
        }
    }

    func testRateLimitedPullWithoutDateRetriesOnNextPass() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let engine = MockSyncEngine()
        store.accountsStore.engineRegistry.register(engine, for: .feedbin)
        engine.subscriptionsError = SyncEngineError.rateLimited(until: nil)

        await store.syncServiceAccount(account)
        XCTAssertEqual(store.accountsStore.status(for: account.id), .paused(until: nil))

        // No reset date: the very next refresh pass tries again by itself.
        engine.subscriptionsError = nil
        await store.syncServiceAccount(account)
        XCTAssertEqual(engine.subscriptionFetchCount, 2)
        guard case .synced = store.accountsStore.status(for: account.id) else {
            return XCTFail("Recovered pass must report synced")
        }
    }

    func testRateLimitedPullResumesAutomaticallyOnceWindowPasses() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let engine = MockSyncEngine()
        store.accountsStore.engineRegistry.register(engine, for: .feedbin)
        // The service's window has already elapsed by the next refresh pass.
        engine.subscriptionsError = SyncEngineError.rateLimited(until: Date().addingTimeInterval(-1))

        await store.syncServiceAccount(account)
        guard case .paused = store.accountsStore.status(for: account.id) else {
            return XCTFail("Throttled pass must pause")
        }

        engine.subscriptionsError = nil
        await store.syncServiceAccount(account)

        XCTAssertEqual(engine.subscriptionFetchCount, 2,
                       "A pass after the window retries with no user action")
        guard case .synced = store.accountsStore.status(for: account.id) else {
            return XCTFail("Recovered pass must report synced")
        }
    }

    func testRateLimitedQueueReplayPausesWholePass() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let engine = MockSyncEngine()
        store.accountsStore.engineRegistry.register(engine, for: .feedbin)
        store.accountsStore.operationQueue.enqueueStateChange(
            .markRead, serviceEntryIDs: ["e1"], accountID: account.id
        )
        let until = Date().addingTimeInterval(600)
        engine.applyError = SyncEngineError.rateLimited(until: until)

        await store.syncServiceAccount(account)

        XCTAssertEqual(store.accountsStore.status(for: account.id), .paused(until: until))
        XCTAssertEqual(engine.subscriptionFetchCount, 0,
                       "A throttled push skips the pull too — the server said back off")
        XCTAssertFalse(store.accountsStore.operationQueue.isEmpty, "Queued ops survive the pause")
    }

    // async: the reconcile set math now runs detached (the beachball fix);
    // the queued-changes-win contract is unchanged.
    func testReconcileSkipsEntriesWithQueuedLocalChanges() async {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let feed = makeServiceFeed(account: account)
        let queuedLocal = Article(feedID: feed.id, externalID: "g1", serviceEntryID: "e1", title: "Queued", isRead: true)
        let plain = Article(feedID: feed.id, externalID: "g2", serviceEntryID: "e2", title: "Plain", isRead: true)
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [queuedLocal, plain]]
        store.rebuildStarredCount()
        // The user's markRead for e1 hasn't pushed yet.
        store.accountsStore.operationQueue.enqueueStateChange(.markRead, serviceEntryIDs: ["e1"], accountID: account.id)

        // Service still reports both unread.
        await store.reconcileServiceState(unreadIDs: ["e1", "e2"], starredIDs: [], for: account)

        let byEntryID = Dictionary(uniqueKeysWithValues: (store.articlesByFeed[feed.id] ?? []).compactMap { article in
            article.serviceEntryID.map { ($0, article) }
        })
        XCTAssertEqual(byEntryID["e1"]?.isRead, true, "Queued local change wins until it pushes")
        XCTAssertEqual(byEntryID["e2"]?.isRead, false, "Unqueued article reconciles to the service")
        XCTAssertEqual(store.unreadCountByFeed[feed.id], 1)
    }

    func testApplyServiceSubscriptionsAddsRemovesAndRenames() {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        var keptFeed = makeServiceFeed(account: account, name: "Old Name")
        keptFeed.serviceFeedID = "feed/keep"
        var goneFeed = makeServiceFeed(account: account, name: "Gone")
        goneFeed.serviceFeedID = "feed/gone"
        let localFeed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        store.feeds = [keptFeed, goneFeed, localFeed]
        store.articlesByFeed = [
            goneFeed.id: [Article(feedID: goneFeed.id, externalID: "g", title: "Orphaned")]
        ]

        store.applyServiceSubscriptions([
            ServiceSubscription(serviceFeedID: "feed/keep", title: "New Name",
                                feedURL: keptFeed.feedURL, folders: ["News"]),
            ServiceSubscription(serviceFeedID: "feed/new", title: "Fresh",
                                feedURL: URL(string: "https://service.example.com/new.xml")!)
        ], for: account)

        XCTAssertEqual(store.feeds.count, 3)
        let kept = store.feeds.first { $0.serviceFeedID == "feed/keep" }
        XCTAssertEqual(kept?.name, "New Name")
        XCTAssertEqual(kept?.categories, ["News"])
        XCTAssertNil(store.feeds.first { $0.serviceFeedID == "feed/gone" })
        XCTAssertNil(store.articlesByFeed[goneFeed.id], "Unsubscribed feed takes its articles with it")
        XCTAssertNotNil(store.feeds.first { $0.serviceFeedID == "feed/new" })
        XCTAssertNotNil(store.feeds.first { $0.id == localFeed.id }, "Local feeds are untouched")
    }

    func testRemoveAccountRemovesItsFeedsAndArticles() {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let serviceFeed = makeServiceFeed(account: account)
        let localFeed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        store.feeds = [serviceFeed, localFeed]
        store.articlesByFeed = [
            serviceFeed.id: [Article(feedID: serviceFeed.id, externalID: "s1", serviceEntryID: "e1", title: "S", isStarred: true)],
            localFeed.id: [Article(feedID: localFeed.id, externalID: "l1", title: "L")]
        ]
        store.rebuildStarredCount()

        store.removeAccount(id: account.id)

        XCTAssertEqual(store.feeds.map(\.id), [localFeed.id])
        XCTAssertNil(store.articlesByFeed[serviceFeed.id])
        XCTAssertEqual(store.starredCount, 0)
        XCTAssertFalse(store.accountsStore.hasServiceAccounts)
    }

    func testDeleteServiceFeedEnqueuesUnsubscribe() {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        var feed = makeServiceFeed(account: account)
        feed.serviceFeedID = "feed/1"
        store.feeds = [feed]

        store.deleteFeed(id: feed.id)

        let ops = store.accountsStore.operationQueue.operations(for: account.id)
        XCTAssertEqual(ops.map(\.kind), [.unsubscribe])
        XCTAssertEqual(ops.first?.payload["feedID"], "feed/1")
        XCTAssertTrue(store.feeds.isEmpty)
    }

    // MARK: - CloudKit exclusion (PRD §6.5)

    func testCloudSyncableFeedsExcludesServiceAccountFeeds() {
        let localFeed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let scrapedFeed = Feed(
            name: "Website",
            feedURL: URL(string: "https://example.com/news")!,
            sourceKind: .scraped,
            scrapedConfig: ScrapedFeedConfig(mode: .linkedHeadlines)
        )
        let serviceFeed = Feed(
            name: "Service",
            feedURL: URL(string: "https://service.example.com/rss.xml")!,
            accountID: UUID(),
            serviceFeedID: "feed/1"
        )
        let filtered = CloudSyncManager.cloudSyncableFeeds([localFeed, scrapedFeed, serviceFeed])
        XCTAssertEqual(filtered.map(\.id), [localFeed.id, scrapedFeed.id])
    }

    func testRemoteSyntheticFeedAppliesExtractionRecipe() throws {
        let store = makeStore()
        let url = URL(string: "https://example.com/news")!
        let original = Feed(
            name: "Website",
            feedURL: url,
            sourceKind: .scraped,
            scrapedConfig: ScrapedFeedConfig(mode: .schemaOrg)
        )
        store.feeds = [original]
        let recipe = ScrapedFeedConfig(
            mode: .custom,
            articleSelector: "article.story",
            titleSelector: "h2",
            linkSelector: "a",
            autoDetected: false
        )
        let json = String(data: try JSONEncoder().encode(recipe), encoding: .utf8)

        store.applyRemoteFeeds([FeedStore.RemoteFeedChange(
            feedURL: url,
            name: "Website",
            categories: ["News"],
            isEnabled: true,
            siteURL: url,
            iconURL: nil,
            country: nil,
            sourceKindRaw: FeedSourceKind.scraped.rawValue,
            gdeltConfigJSON: nil,
            polymarketConfigJSON: nil,
            scrapedConfigJSON: json
        )])

        XCTAssertEqual(store.feeds.first?.sourceKind, .scraped)
        XCTAssertEqual(store.feeds.first?.scrapedConfig, recipe)
    }

    // MARK: - Retention (PRD §6.6)

    func testRetentionNeverPrunesUnreadOrStarredServiceArticles() async throws {
        let store = makeStore()
        let account = makeServiceAccount(in: store)
        let serviceFeed = makeServiceFeed(account: account)
        let localFeed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        store.feeds = [serviceFeed, localFeed]

        // Identical layouts per feed: 10 newest unread articles (within the
        // per-feed retention floor), then beyond the floor 3 read + 2 unread,
        // all far older than the 30-day window.
        func articles(for feedID: UUID) -> [Article] {
            var list: [Article] = []
            for index in 0..<10 {
                list.append(Article(
                    feedID: feedID, externalID: "new-\(index)", serviceEntryID: "e-new-\(index)",
                    title: "Newer \(index)",
                    publishedAt: Date().addingTimeInterval(-Double(40 + index) * 86_400)
                ))
            }
            for index in 0..<3 {
                list.append(Article(
                    feedID: feedID, externalID: "read-\(index)", serviceEntryID: "e-read-\(index)",
                    title: "Old Read \(index)",
                    publishedAt: Date().addingTimeInterval(-Double(50 + index) * 86_400),
                    isRead: true
                ))
            }
            for index in 0..<2 {
                list.append(Article(
                    feedID: feedID, externalID: "unread-\(index)", serviceEntryID: "e-unread-\(index)",
                    title: "Old Unread \(index)",
                    publishedAt: Date().addingTimeInterval(-Double(53 + index) * 86_400)
                ))
            }
            return list
        }
        store.articlesByFeed = [
            serviceFeed.id: articles(for: serviceFeed.id),
            localFeed.id: articles(for: localFeed.id)
        ]

        store.cleanupOldArticles(retentionDays: 30)

        // The local feed prunes everything beyond the floor — its completion
        // signals the (single) detached scan has applied.
        try await waitUntil { store.articlesByFeed[localFeed.id]?.count == 10 }

        let serviceArticles = store.articlesByFeed[serviceFeed.id] ?? []
        XCTAssertEqual(serviceArticles.count, 12,
                       "Only the read+unstarred service articles beyond the floor prune")
        XCTAssertFalse(serviceArticles.contains { $0.isRead && $0.title.hasPrefix("Old Read") },
                       "Read service articles past retention prune freely")
        XCTAssertEqual(serviceArticles.filter { $0.title.hasPrefix("Old Unread") }.count, 2,
                       "Unread service articles never prune — reconciliation would resurrect them")
    }
}
