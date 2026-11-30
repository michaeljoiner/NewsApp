import XCTest
@testable import NewsApp

/// Covers the offline queue's coalescing rules, its persistence, and the
/// backoff / attempt-cap / 401-pause state machine. All time comes from an
/// injected clock — nothing here sleeps.
@MainActor
final class SyncOperationQueueTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private func makePersistence() -> PersistenceStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppSyncQueueTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        return PersistenceStore(baseURL: directory)
    }

    private func makeQueue(clock: TestClock = TestClock(), persistence: PersistenceStore? = nil)
    -> (queue: SyncOperationQueue, persistence: PersistenceStore) {
        let store = persistence ?? makePersistence()
        return (SyncOperationQueue(persistence: store) { clock.now }, store)
    }

    private func makeAccount() -> Account {
        Account(kind: .feedbin, label: "Feedbin (test)")
    }

    // MARK: - Coalescing

    func testConsecutiveSameKindOpsMergeIntoOneBatch() {
        let (queue, _) = makeQueue()
        let accountID = UUID()

        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: accountID)
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["b", "c"], accountID: accountID)
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: accountID) // duplicate id

        let ops = queue.operations(for: accountID)
        XCTAssertEqual(ops.count, 1)
        XCTAssertEqual(ops[0].kind, .markRead)
        XCTAssertEqual(Set(ops[0].serviceEntryIDs), ["a", "b", "c"])
        XCTAssertEqual(ops[0].serviceEntryIDs.count, 3, "Batched ids must not duplicate")
    }

    func testMarkReadThenMarkUnreadCollapsesToNothing() {
        let (queue, _) = makeQueue()
        let accountID = UUID()

        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: accountID)
        queue.enqueueStateChange(.markUnread, serviceEntryIDs: ["a"], accountID: accountID)

        XCTAssertTrue(queue.isEmpty, "Opposite ops for the same entry must cancel out")
    }

    func testOppositeOpCancelsOnlySharedEntries() {
        let (queue, _) = makeQueue()
        let accountID = UUID()

        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a", "b"], accountID: accountID)
        queue.enqueueStateChange(.markUnread, serviceEntryIDs: ["b", "c"], accountID: accountID)

        let ops = queue.operations(for: accountID)
        XCTAssertEqual(ops.count, 2)
        let reads = ops.first { $0.kind == .markRead }
        let unreads = ops.first { $0.kind == .markUnread }
        XCTAssertEqual(reads?.serviceEntryIDs, ["a"], "b cancelled out of the read batch")
        XCTAssertEqual(unreads?.serviceEntryIDs, ["c"], "b never re-enqueued")
    }

    func testStarPairsCollapseIndependentlyOfReadOps() {
        let (queue, _) = makeQueue()
        let accountID = UUID()

        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: accountID)
        queue.enqueueStateChange(.star, serviceEntryIDs: ["a"], accountID: accountID)
        queue.enqueueStateChange(.unstar, serviceEntryIDs: ["a"], accountID: accountID)

        let ops = queue.operations(for: accountID)
        XCTAssertEqual(ops.map(\.kind), [.markRead], "Star/unstar cancel; the read push is unrelated and stays")
    }

    func testAccountsCoalesceIndependently() {
        let (queue, _) = makeQueue()
        let first = UUID()
        let second = UUID()

        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: first)
        queue.enqueueStateChange(.markUnread, serviceEntryIDs: ["a"], accountID: second)

        XCTAssertEqual(queue.operations(for: first).map(\.kind), [.markRead])
        XCTAssertEqual(queue.operations(for: second).map(\.kind), [.markUnread])
    }

    func testSubscriptionOpsNeverCoalesce() {
        let (queue, _) = makeQueue()
        let accountID = UUID()

        queue.enqueue(.rename, payload: ["feedID": "feed/1", "name": "First"], accountID: accountID)
        queue.enqueue(.rename, payload: ["feedID": "feed/1", "name": "Second"], accountID: accountID)

        XCTAssertEqual(queue.operations(for: accountID).count, 2, "Order matters for subscription ops")
    }

    // MARK: - Persistence

    func testQueuePersistsAcrossRelaunch() {
        let persistence = makePersistence()
        let (queue, _) = makeQueue(persistence: persistence)
        let accountID = UUID()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a", "b"], accountID: accountID)
        queue.enqueue(.unsubscribe, payload: ["feedID": "feed/9"], accountID: accountID)

        // A second queue over the same directory is "the next launch".
        let (reloaded, _) = makeQueue(persistence: persistence)
        let ops = reloaded.operations(for: accountID)
        XCTAssertEqual(ops.count, 2)
        XCTAssertEqual(ops[0].kind, .markRead)
        XCTAssertEqual(Set(ops[0].serviceEntryIDs), ["a", "b"])
        XCTAssertEqual(ops[1].kind, .unsubscribe)
        XCTAssertEqual(ops[1].payload["feedID"], "feed/9")
    }

    func testDrainedQueuePersistsAsEmpty() async {
        let persistence = makePersistence()
        let (queue, _) = makeQueue(persistence: persistence)
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = MockSyncEngine()
        let outcome = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome, .pushed(1))

        let (reloaded, _) = makeQueue(persistence: persistence)
        XCTAssertTrue(reloaded.isEmpty)
    }

    // MARK: - Replay + backoff

    func testReplayPushesBatchAndClearsQueue() async {
        let (queue, _) = makeQueue()
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a", "b"], accountID: account.id)
        queue.enqueueStateChange(.star, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = MockSyncEngine()
        let outcome = await queue.replay(for: account, using: engine)

        XCTAssertEqual(outcome, .pushed(2))
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(engine.appliedBatches.count, 1)
        XCTAssertEqual(engine.appliedBatches[0].count, 2)
    }

    func testBackoffDelayDoublesFromThirtySecondsAndCaps() {
        XCTAssertEqual(SyncOperationQueue.backoffDelay(afterFailures: 0), 0)
        XCTAssertEqual(SyncOperationQueue.backoffDelay(afterFailures: 1), 30)
        XCTAssertEqual(SyncOperationQueue.backoffDelay(afterFailures: 2), 60)
        XCTAssertEqual(SyncOperationQueue.backoffDelay(afterFailures: 3), 120)
        XCTAssertEqual(SyncOperationQueue.backoffDelay(afterFailures: 7), 1920)
        XCTAssertEqual(SyncOperationQueue.backoffDelay(afterFailures: 8), 1920, "Doubling stops at the exponent cap")
        XCTAssertEqual(SyncOperationQueue.backoffDelay(afterFailures: 100), 1920)
    }

    func testFailedReplayDefersUntilBackoffElapses() async {
        let clock = TestClock()
        let (queue, _) = makeQueue(clock: clock)
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = MockSyncEngine()
        engine.applyError = URLError(.notConnectedToInternet)

        guard case .failed = await queue.replay(for: account, using: engine) else {
            return XCTFail("First replay should report the failure")
        }
        XCTAssertEqual(queue.operations(for: account.id).first?.attempts, 1)

        // Within the 30s backoff window nothing is attempted.
        engine.applyError = nil
        clock.advance(by: 10)
        let outcome1 = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome1, .deferred)
        XCTAssertTrue(engine.appliedBatches.isEmpty)

        // Past the window the push goes through.
        clock.advance(by: 25)
        let outcome2 = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome2, .pushed(1))
        XCTAssertTrue(queue.isEmpty)
    }

    func testAttemptCapPausesInsteadOfDropping() async {
        let clock = TestClock()
        let (queue, _) = makeQueue(clock: clock)
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = MockSyncEngine()
        engine.applyError = URLError(.timedOut)

        var lastOutcome: SyncOperationQueue.ReplayOutcome = .nothingToDo
        for _ in 0..<SyncOperationQueue.maxAttempts {
            lastOutcome = await queue.replay(for: account, using: engine)
            clock.advance(by: 4000) // beyond any backoff
        }
        XCTAssertEqual(lastOutcome, .paused(.attemptCapReached))
        XCTAssertEqual(queue.pauseReason(for: account.id), .attemptCapReached)
        XCTAssertFalse(queue.isEmpty, "Capped ops surface an error; they are not dropped")

        // While paused, replays defer even past backoff.
        clock.advance(by: 4000)
        let outcome3 = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome3, .deferred)

        // Resume re-arms the ops (attempts reset) and the next replay pushes.
        engine.applyError = nil
        queue.resume(accountID: account.id)
        XCTAssertNil(queue.pauseReason(for: account.id))
        XCTAssertEqual(queue.operations(for: account.id).first?.attempts, 0)
        let outcome4 = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome4, .pushed(1))
    }

    func testAuthFailurePausesQueueImmediately() async {
        let (queue, _) = makeQueue()
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = MockSyncEngine()
        engine.applyError = SyncEngineError.authenticationRequired

        let outcome = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome, .paused(.authenticationRequired))
        XCTAssertEqual(queue.pauseReason(for: account.id), .authenticationRequired)
        XCTAssertEqual(queue.operations(for: account.id).first?.attempts, 0,
                       "A 401 is not a retryable attempt; recovery is re-authentication")
        // Ops keep accumulating while paused, and nothing pushes.
        queue.enqueueStateChange(.star, serviceEntryIDs: ["b"], accountID: account.id)
        engine.applyError = nil
        let outcome5 = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome5, .deferred)
        XCTAssertEqual(queue.operations(for: account.id).count, 2)
    }

    func testServiceAccessFailurePausesQueueWithoutBurningAttempts() async {
        let (queue, _) = makeQueue()
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let issue = SyncEngineError.serviceAccessRequired(
            service: "Feedbin", reason: .accountInactive
        )
        let pause = SyncOperationQueue.PauseReason.serviceAccessRequired(
            service: "Feedbin", reason: .accountInactive
        )
        let engine = MockSyncEngine()
        engine.applyError = issue

        let outcome = await queue.replay(for: account, using: engine)

        XCTAssertEqual(outcome, .paused(pause))
        XCTAssertEqual(queue.pauseReason(for: account.id), pause)
        XCTAssertEqual(queue.operations(for: account.id).first?.attempts, 0,
                       "Billing/account access is not a retryable operation failure")

        engine.applyError = nil
        let deferred = await queue.replay(for: account, using: engine)
        XCTAssertEqual(deferred, .deferred)
        queue.resume(accountID: account.id)
        let recovered = await queue.replay(for: account, using: engine)
        XCTAssertEqual(recovered, .pushed(1))
    }

    // Deliberate contract change (PRD §6.7): rate limiting is a pause, not
    // a failure — replay reports .rateLimited so the sync pass can show the
    // paused status, and the ops' attempt counts stay untouched.
    func testRateLimitHonorsServerProvidedRetryDate() async {
        let clock = TestClock()
        let (queue, _) = makeQueue(clock: clock)
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = MockSyncEngine()
        let until = clock.now.addingTimeInterval(600)
        engine.applyError = SyncEngineError.rateLimited(until: until)

        let outcome = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome, .rateLimited(until: until))
        XCTAssertEqual(queue.operations(for: account.id).first?.attempts, 0,
                       "Throttling must not walk operations toward the attempt cap")

        engine.applyError = nil
        clock.advance(by: 300)
        let outcome6 = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome6, .deferred,
                       "Still inside the server's reset window")
        clock.advance(by: 301)
        let outcome7 = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome7, .pushed(1))
    }

    func testRateLimitWithoutDateDefersOneBackoffStepWithoutBurningAttempts() async {
        let clock = TestClock()
        let (queue, _) = makeQueue(clock: clock)
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = MockSyncEngine()
        engine.applyError = SyncEngineError.rateLimited(until: nil)

        let outcome = await queue.replay(for: account, using: engine)
        XCTAssertEqual(outcome, .rateLimited(until: nil))
        XCTAssertEqual(queue.operations(for: account.id).first?.attempts, 0)

        // No server date: one backoff step (30s), then the push goes out.
        engine.applyError = nil
        clock.advance(by: 10)
        let inWindow = await queue.replay(for: account, using: engine)
        XCTAssertEqual(inWindow, .deferred)
        clock.advance(by: 25)
        let pastWindow = await queue.replay(for: account, using: engine)
        XCTAssertEqual(pastWindow, .pushed(1))
    }

    // MARK: - Enqueues interleaving with an in-flight replay

    /// `SyncEngine` whose `apply` suspends until the test releases it, so
    /// enqueues can land while replay's batch is "on the wire".
    private final class GatedSyncEngine: SyncEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var _appliedBatches: [[SyncOperation]] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var entryWaiter: CheckedContinuation<Void, Never>?
        private var applyIsSuspended = false

        var appliedBatches: [[SyncOperation]] {
            lock.lock(); defer { lock.unlock() }
            return _appliedBatches
        }

        /// Suspends the test until `apply` has parked at its gate.
        func waitUntilApplyIsSuspended() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if applyIsSuspended {
                    lock.unlock()
                    continuation.resume()
                } else {
                    entryWaiter = continuation
                    lock.unlock()
                }
            }
        }

        func releaseApply() {
            lock.lock()
            let gate = self.gate
            self.gate = nil
            applyIsSuspended = false
            lock.unlock()
            gate?.resume()
        }

        // Synchronous recording helper: NSLock can't be taken directly
        // inside async functions (same pattern as MockSyncEngine).
        private func recordBatch(_ operations: [SyncOperation]) {
            lock.lock()
            defer { lock.unlock() }
            _appliedBatches.append(operations)
        }

        private func park(_ continuation: CheckedContinuation<Void, Never>) {
            lock.lock()
            gate = continuation
            applyIsSuspended = true
            let waiter = entryWaiter
            entryWaiter = nil
            lock.unlock()
            waiter?.resume()
        }

        func apply(_ operations: [SyncOperation], account: Account) async throws {
            recordBatch(operations)
            await withCheckedContinuation { park($0) }
        }

        func authenticate(account: Account) async throws {}
        func fetchSubscriptions(account: Account) async throws -> [ServiceSubscription] { [] }
        func fetchEntries(account: Account, cursor: SyncCursor?) async throws -> (entries: [ServiceEntry], cursor: SyncCursor) {
            ([], SyncCursor(payload: ""))
        }
        func fetchUnreadIDs(account: Account) async throws -> Set<String> { [] }
        func fetchStarredIDs(account: Account) async throws -> Set<String> { [] }
        func subscribe(url: URL, account: Account) async throws -> ServiceSubscription {
            ServiceSubscription(serviceFeedID: "feed/x", title: "Feed", feedURL: url)
        }
        func unsubscribe(feedID: String, account: Account) async throws {}
        func rename(feedID: String, to name: String, account: Account) async throws {}
        func setFolders(feedID: String, folders: [String], account: Account) async throws {}
    }

    func testSameKindEnqueueDuringInFlightReplaySurvivesTheBatchRemoval() async {
        let (queue, _) = makeQueue()
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = GatedSyncEngine()
        let replay = Task { await queue.replay(for: account, using: engine) }
        await engine.waitUntilApplyIsSuspended()

        // Lands while the op carrying "a" is on the wire: it must not merge
        // into that op, or the batch removal below deletes it unsent.
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["b"], accountID: account.id)
        engine.releaseApply()
        let outcome = await replay.value

        XCTAssertEqual(outcome, .pushed(1))
        XCTAssertEqual(engine.appliedBatches.first?.first?.serviceEntryIDs, ["a"],
                       "The in-flight batch carries only what was queued before the await")
        let ops = queue.operations(for: account.id)
        XCTAssertEqual(ops.map(\.serviceEntryIDs), [["b"]],
                       "The id enqueued mid-flight stays queued for the next pass")

        // The next replay delivers it.
        let second = Task { await queue.replay(for: account, using: engine) }
        await engine.waitUntilApplyIsSuspended()
        engine.releaseApply()
        let secondOutcome = await second.value
        XCTAssertEqual(secondOutcome, .pushed(1))
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(engine.appliedBatches.last?.first?.serviceEntryIDs, ["b"])
    }

    func testOppositeKindEnqueueDuringInFlightReplayPushesCompensatingOp() async {
        let (queue, _) = makeQueue()
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = GatedSyncEngine()
        let replay = Task { await queue.replay(for: account, using: engine) }
        await engine.waitUntilApplyIsSuspended()

        // The batch copy already carried the markRead to the server, so the
        // flip-back must travel as its own push — cancelling against the
        // in-flight op would lose it and the next reconcile would revert.
        queue.enqueueStateChange(.markUnread, serviceEntryIDs: ["a"], accountID: account.id)
        engine.releaseApply()
        let outcome = await replay.value

        XCTAssertEqual(outcome, .pushed(1))
        XCTAssertEqual(engine.appliedBatches.first?.first?.serviceEntryIDs, ["a"],
                       "The in-flight op reaches the server intact")
        let ops = queue.operations(for: account.id)
        XCTAssertEqual(ops.map(\.kind), [.markUnread])
        XCTAssertEqual(ops.first?.serviceEntryIDs, ["a"],
                       "A compensating op for the flipped entry stays queued")
    }

    func testReplayDefersWhileTheAccountsBatchIsInFlight() async {
        let (queue, _) = makeQueue()
        let account = makeAccount()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: account.id)

        let engine = GatedSyncEngine()
        let first = Task { await queue.replay(for: account, using: engine) }
        await engine.waitUntilApplyIsSuspended()

        let reentrant = await queue.replay(for: account, using: engine)
        XCTAssertEqual(reentrant, .deferred, "The same ops must not ride two pushes")

        engine.releaseApply()
        let outcome = await first.value
        XCTAssertEqual(outcome, .pushed(1))
        XCTAssertEqual(engine.appliedBatches.count, 1)
        XCTAssertTrue(queue.isEmpty)
    }

    func testRemoveOperationsDropsAccountState() {
        let (queue, _) = makeQueue()
        let accountID = UUID()
        queue.enqueueStateChange(.markRead, serviceEntryIDs: ["a"], accountID: accountID)
        queue.removeOperations(for: accountID)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.pauseReason(for: accountID))
    }
}
