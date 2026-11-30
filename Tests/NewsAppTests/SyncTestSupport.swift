import Foundation
@testable import NewsApp

/// Configurable in-memory `SyncEngine` for queue and sync-pass tests. Lock
/// around the recording state because the protocol is Sendable; test access
/// is effectively serial (everything runs on the main actor).
final class MockSyncEngine: SyncEngine, @unchecked Sendable {
    private let lock = NSLock()

    private var _applyError: Error?
    var applyError: Error? {
        get { lock.lock(); defer { lock.unlock() }; return _applyError }
        set { lock.lock(); defer { lock.unlock() }; _applyError = newValue }
    }

    private var _appliedBatches: [[SyncOperation]] = []
    var appliedBatches: [[SyncOperation]] {
        lock.lock(); defer { lock.unlock() }
        return _appliedBatches
    }

    var subscriptions: [ServiceSubscription] = []
    var entries: [ServiceEntry] = []
    var nextCursor = SyncCursor(payload: "cursor-1")
    var unreadIDs: Set<String> = []
    var starredIDs: Set<String> = []
    var authenticateError: Error?
    var subscriptionsError: Error?

    private var _subscriptionFetchCount = 0
    var subscriptionFetchCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _subscriptionFetchCount
    }

    private var _receivedCursors: [SyncCursor?] = []
    var receivedCursors: [SyncCursor?] {
        lock.lock(); defer { lock.unlock() }
        return _receivedCursors
    }

    func authenticate(account: Account) async throws {
        if let authenticateError { throw authenticateError }
    }

    func fetchSubscriptions(account: Account) async throws -> [ServiceSubscription] {
        try recordSubscriptionFetch()
        return subscriptions
    }

    // Synchronous recording helper: NSLock can't be taken directly inside
    // async functions (same pattern as the recorders below).
    private func recordSubscriptionFetch() throws {
        lock.lock()
        _subscriptionFetchCount += 1
        let error = subscriptionsError
        lock.unlock()
        if let error { throw error }
    }

    // Synchronous recording helpers: NSLock can't be taken directly inside
    // async functions, so the async protocol methods delegate to these.
    private func recordCursor(_ cursor: SyncCursor?) {
        lock.lock()
        defer { lock.unlock() }
        _receivedCursors.append(cursor)
    }

    private func recordApply(_ operations: [SyncOperation]) throws {
        lock.lock()
        defer { lock.unlock() }
        if let error = _applyError { throw error }
        _appliedBatches.append(operations)
    }

    func fetchEntries(account: Account, cursor: SyncCursor?) async throws -> (entries: [ServiceEntry], cursor: SyncCursor) {
        recordCursor(cursor)
        return (entries, nextCursor)
    }

    func fetchUnreadIDs(account: Account) async throws -> Set<String> {
        unreadIDs
    }

    func fetchStarredIDs(account: Account) async throws -> Set<String> {
        starredIDs
    }

    func apply(_ operations: [SyncOperation], account: Account) async throws {
        try recordApply(operations)
    }

    func subscribe(url: URL, account: Account) async throws -> ServiceSubscription {
        ServiceSubscription(serviceFeedID: "feed/\(url.absoluteString)", title: url.host ?? "Feed", feedURL: url)
    }

    func unsubscribe(feedID: String, account: Account) async throws {}
    func rename(feedID: String, to name: String, account: Account) async throws {}
    func setFolders(feedID: String, folders: [String], account: Account) async throws {}
}

/// Mutable reference clock for deterministic backoff tests — the queue's
/// injected `now` closure reads this instead of the wall clock.
final class TestClock: @unchecked Sendable {
    var now: Date

    init(_ now: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.now = now
    }

    func advance(by interval: TimeInterval) {
        now = now.addingTimeInterval(interval)
    }
}
