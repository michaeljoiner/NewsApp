import Foundation

/// Offline-safe queue of state pushes to sync services (PRD §6.4). Local
/// writes (read/star, subscription edits) enqueue here and replay on each
/// sync pass; the queue survives force-quit via sync_queue.json.
///
/// Time is injected (`now`) so coalescing, backoff, and attempt-cap
/// transitions are deterministic under test — nothing in here sleeps or
/// schedules timers; the sync pass decides when to call `replay`.
@MainActor
final class SyncOperationQueue {
    /// Why an account's replay is stopped. Enqueueing continues either way —
    /// pausing loses nothing, it just stops pushing until the user acts.
    enum PauseReason: Equatable {
        /// The service rejected our credentials (401). Recovery is
        /// re-authentication, not retry.
        case authenticationRequired
        /// Sign-in succeeded, but the service account or plan denied sync.
        /// Keep queued changes intact and stop retrying until the user fixes
        /// the account on the service and explicitly retries.
        case serviceAccessRequired(service: String, reason: SyncEngineError.AccessReason)
        /// An operation hit the attempt cap. Surfaced as an account error
        /// instead of silently dropping the changes.
        case attemptCapReached
    }

    /// What one replay call did, so the sync pass can update account status.
    enum ReplayOutcome: Equatable {
        case nothingToDo
        /// Backoff hasn't elapsed (or the account is paused); try next pass.
        case deferred
        case pushed(Int)
        case failed(String)
        /// The service throttled the push (PRD §6.7). Not a failure: the ops
        /// stay queued with their attempt counts untouched and replay defers
        /// to the window's end; the sync pass shows the paused status.
        case rateLimited(until: Date?)
        case paused(PauseReason)
    }

    /// Session-scoped replay health per account. Not persisted: after a
    /// relaunch the first replay simply retries and rediscovers any failure.
    private struct AccountReplayState {
        var failureCount: Int = 0
        var nextAttemptAt: Date?
        var pauseReason: PauseReason?
    }

    /// Beyond this many failed pushes an operation stops retrying and the
    /// account surfaces an error (the ops stay queued; `resume` re-arms them).
    static let maxAttempts = 10

    private(set) var operations: [SyncOperation] = []
    private var replayStates: [UUID: AccountReplayState] = [:]
    /// Ops currently inside an `engine.apply` call. The batch replay sends
    /// is a value copy, so by the time an enqueue interleaves during the
    /// network await the server may already have seen these ops: enqueueing
    /// must treat them as sent — never merge new ids into them (replay's
    /// batch removal would drop the ids unsent) and never cancel against
    /// them (the compensating change must travel as its own push).
    private var inFlightOpIDs: Set<UUID> = []
    private let persistence: PersistenceStore
    private let now: () -> Date

    init(persistence: PersistenceStore, now: @escaping () -> Date = Date.init) {
        self.persistence = persistence
        self.now = now
        operations = persistence.loadSyncQueue() ?? []
    }

    var isEmpty: Bool { operations.isEmpty }

    func operations(for accountID: UUID) -> [SyncOperation] {
        operations.filter { $0.accountID == accountID }
    }

    func pauseReason(for accountID: UUID) -> PauseReason? {
        replayStates[accountID]?.pauseReason
    }

    /// Exponential backoff after `failures` consecutive failed replays.
    /// Same curve as feed-fetch backoff: 30s doubling to a one-hour cap.
    nonisolated static func backoffDelay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(3600.0, 30.0 * pow(2.0, Double(min(failures, 7) - 1)))
    }

    // MARK: - Enqueue + coalescing

    /// Queue a read/star push. Coalescing happens here, not at replay:
    /// - An entry pending in the *opposite* op cancels out entirely
    ///   (markRead then markUnread collapses to nothing — the server never
    ///   saw the first change, so pushing neither leaves it at the state it
    ///   already had; the reconcile pull covers any residual drift).
    /// - Remaining entries merge into the newest pending op of the same kind
    ///   for the account, so bursts (mark-all-read) travel as one batch.
    func enqueueStateChange(_ kind: SyncOperation.Kind, serviceEntryIDs: [String], accountID: UUID) {
        guard !serviceEntryIDs.isEmpty else { return }
        var remaining = Array(Set(serviceEntryIDs))

        if let opposite = SyncOperation(accountID: accountID, kind: kind).oppositeKind {
            var cancelled = Set<String>()
            // In-flight opposite ops are excluded: their batch copy is on
            // the wire, so the server sees (or saw) the original change and
            // the flip-back must be pushed, not cancelled.
            for index in operations.indices
            where operations[index].accountID == accountID && operations[index].kind == opposite
                && !inFlightOpIDs.contains(operations[index].id) {
                let pending = Set(operations[index].serviceEntryIDs)
                let overlap = pending.intersection(remaining)
                guard !overlap.isEmpty else { continue }
                operations[index].serviceEntryIDs.removeAll { overlap.contains($0) }
                cancelled.formUnion(overlap)
            }
            operations.removeAll { $0.isStateOperation && $0.serviceEntryIDs.isEmpty }
            remaining.removeAll { cancelled.contains($0) }
        }
        guard !remaining.isEmpty else {
            persist()
            return
        }

        // Never merge into an in-flight op: replay removes the whole batch
        // on success, which would delete ids the server never received.
        if let index = operations.lastIndex(where: {
            $0.accountID == accountID && $0.kind == kind && !inFlightOpIDs.contains($0.id)
        }) {
            let existing = Set(operations[index].serviceEntryIDs)
            operations[index].serviceEntryIDs.append(contentsOf: remaining.filter { !existing.contains($0) })
        } else {
            operations.append(SyncOperation(
                accountID: accountID,
                kind: kind,
                serviceEntryIDs: remaining.sorted(),
                createdAt: now()
            ))
        }
        persist()
    }

    /// Queue a subscription-management op (subscribe/unsubscribe/rename/
    /// setFolders). These never coalesce — order matters and each carries
    /// its own arguments.
    func enqueue(_ kind: SyncOperation.Kind, payload: [String: String], accountID: UUID) {
        operations.append(SyncOperation(
            accountID: accountID,
            kind: kind,
            payload: payload,
            createdAt: now()
        ))
        persist()
    }

    /// Drop everything queued for an account (account removal).
    func removeOperations(for accountID: UUID) {
        operations.removeAll { $0.accountID == accountID }
        replayStates[accountID] = nil
        persist()
    }

    /// Clear the pause/backoff state so the next replay tries immediately —
    /// wired to "Sync Now" and to saving fresh credentials.
    func resume(accountID: UUID) {
        replayStates[accountID] = nil
        // Re-arm capped operations: a resume is the user saying "try again".
        for index in operations.indices where operations[index].accountID == accountID {
            operations[index].attempts = 0
        }
        persist()
    }

    // MARK: - Replay

    /// Push the account's pending batch through its engine. Called at the
    /// start of every sync pass (push before pull, PRD §6.3) and by Sync Now.
    func replay(for account: Account, using engine: any SyncEngine) async -> ReplayOutcome {
        let accountID = account.id
        if replayStates[accountID]?.pauseReason != nil { return .deferred }
        if let next = replayStates[accountID]?.nextAttemptAt, now() < next { return .deferred }
        let batch = operations.filter { $0.accountID == accountID }
        guard !batch.isEmpty else { return .nothingToDo }
        let batchIDs = Set(batch.map(\.id))
        // A replay entering while the account's batch is still on the wire
        // must not push the same ops a second time.
        guard batchIDs.isDisjoint(with: inFlightOpIDs) else { return .deferred }
        inFlightOpIDs.formUnion(batchIDs)
        defer { inFlightOpIDs.subtract(batchIDs) }

        do {
            try await engine.apply(batch, account: account)
            // Remove exactly what was pushed; ops enqueued during the await
            // stay for the next pass.
            operations.removeAll { batchIDs.contains($0.id) }
            replayStates[accountID] = nil
            persist()
            return .pushed(batch.count)
        } catch let error as SyncEngineError {
            switch error {
            case .authenticationRequired:
                var state = replayStates[accountID] ?? AccountReplayState()
                state.pauseReason = .authenticationRequired
                replayStates[accountID] = state
                return .paused(.authenticationRequired)
            case .serviceAccessRequired(let service, let reason):
                var state = replayStates[accountID] ?? AccountReplayState()
                let pause = PauseReason.serviceAccessRequired(service: service, reason: reason)
                state.pauseReason = pause
                replayStates[accountID] = state
                return .paused(pause)
            default:
                break
            }

            return recordRetryableFailure(error, batchIDs: batchIDs, accountID: accountID)
        } catch {
            return recordRetryableFailure(error, batchIDs: batchIDs, accountID: accountID)
        }
    }

    /// Record one ordinary retryable failure. SyncEngineError cases that do
    /// not pause the queue arrive here from the typed catch above.
    private func recordRetryableFailure(
        _ error: Error,
        batchIDs: Set<UUID>,
        accountID: UUID
    ) -> ReplayOutcome {
        if case .rateLimited(let until) = error as? SyncEngineError {
            // Throttling is the service pacing us, not the operations
            // failing: attempt counts stay untouched (a throttled burst
            // must not walk ops toward the cap) and replay defers to the
            // window's end, or one backoff step when no date was given.
            var state = replayStates[accountID] ?? AccountReplayState()
            state.nextAttemptAt = until ?? now().addingTimeInterval(
                Self.backoffDelay(afterFailures: max(1, state.failureCount))
            )
            replayStates[accountID] = state
            return .rateLimited(until: until)
        }
        var capped = false
        for index in operations.indices where batchIDs.contains(operations[index].id) {
            operations[index].attempts += 1
            if operations[index].attempts >= Self.maxAttempts { capped = true }
        }
        var state = replayStates[accountID] ?? AccountReplayState()
        state.failureCount += 1
        state.nextAttemptAt = now().addingTimeInterval(
            Self.backoffDelay(afterFailures: state.failureCount)
        )
        if capped { state.pauseReason = .attemptCapReached }
        replayStates[accountID] = state
        persist()
        return capped ? .paused(.attemptCapReached) : .failed(error.localizedDescription)
    }

    /// Written immediately, not debounced: mutations are rare (service
    /// accounts only) and tiny, and the whole point of the file is that a
    /// force-quit right after a mark-read loses nothing.
    private func persist() {
        persistence.saveSyncQueue(operations)
    }
}
