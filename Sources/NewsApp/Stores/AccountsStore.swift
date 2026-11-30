import Foundation
import SwiftUI

/// Sync-service accounts: the roster, their per-session sync status, their
/// engine registry, their secrets (via the Keychain-backed credential
/// store), and the offline operation queue.
///
/// Split from `FeedStore` for the same publish-isolation reason as
/// `UIStateStore`: account state changes rarely (add/remove account, a sync
/// pass finishing), and the panes that render article data have no reason to
/// re-render for it. Only the sidebar's account sections and the Accounts
/// management tab observe this store. Ownership mirrors the other split
/// stores: `FeedStore` creates and strongly owns the instance and drives
/// sync flows through it; this store never references `FeedStore` back.
@MainActor
final class AccountsStore: ObservableObject {
    /// Per-account sync state for the Accounts tab's status dot and the
    /// sidebar's warning glyph. Mirrors `CloudSyncManager.Status` (PRD §6.7)
    /// minus the lifecycle cases that only make sense for an opt-in engine.
    enum SyncStatus: Equatable {
        case idle
        case syncing
        /// No engine for this account's kind (not shipped yet), or the
        /// account is disabled. Informational, not a failure.
        case unavailable(String)
        /// The service asked us to slow down (PRD §6.7). Informational, not
        /// an error: sync resumes by itself on the first refresh pass after
        /// the window (immediately next pass when the service gave no date).
        case paused(until: Date?)
        case error(String)
        case synced(Date)
    }

    /// Service accounts only. The implicit local account (`Account.local`)
    /// is synthesized, never persisted, and never removable.
    @Published private(set) var accounts: [Account] = []
    @Published var persistenceError: String?
    private var persistedAccounts: [Account] = []
    @Published private(set) var statusByAccount: [UUID: SyncStatus] = [:]

    /// AccountKind → engine. Phase 1 registers `FeedbinEngine` /
    /// `GReaderEngine` here during app startup; empty means every service
    /// kind shows as coming soon.
    let engineRegistry = SyncEngineRegistry()
    let credentialStore: any AccountCredentialStoring
    let operationQueue: SyncOperationQueue

    private let persistence: PersistenceStore
    private var cursors: [UUID: SyncCursor] = [:]
    /// Open rate-limit windows, session-scoped like `statusByAccount`: after
    /// a relaunch the next pass simply tries again and rediscovers any
    /// throttle. nil-dated pauses don't register here — they retry on the
    /// very next pass.
    private var syncDeferredUntil: [UUID: Date] = [:]
    private let logger = AppLogger.shared

    /// Screenshot staging only: when true, service-account sync passes are
    /// skipped entirely, so a staging copy without keychain credentials never
    /// raises sidebar warnings and never touches the local roster. Defaults on
    /// under SCREENSHOT_STAGE=1 (set SCREENSHOT_ONLINE_ACCOUNTS=1 to opt out)
    /// and is always false in a normal launch.
    var offlineStaging: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["SCREENSHOT_STAGE"] == "1" && env["SCREENSHOT_ONLINE_ACCOUNTS"] != "1"
    }()

    /// Persistence and the credential store are injectable so tests write to
    /// a temp directory and an in-memory keychain stand-in.
    init(
        persistence: PersistenceStore = PersistenceStore(),
        credentialStore: any AccountCredentialStoring = AccountCredentialStore(),
        now: @escaping () -> Date = Date.init
    ) {
        self.persistence = persistence
        self.credentialStore = credentialStore
        self.operationQueue = SyncOperationQueue(persistence: persistence, now: now)
        // Small files, loaded inline like SettingsStore's defaults — the
        // sidebar needs the account roster on first render.
        self.accounts = persistence.loadAccounts() ?? []
        self.persistedAccounts = self.accounts
        self.cursors = persistence.loadSyncCursors() ?? [:]
    }

    /// Register the engines this build ships (PRD §8): Feedbin, the Google
    /// Reader compatible family, and NewsBlur. Called from app startup rather
    /// than init so unit tests keep the engine-less registry Phase 0's
    /// coming-soon behavior is specified against; kinds without an engine
    /// (Inoreader) keep that state in the Add Account picker.
    func registerShippedEngines(transport: any SyncHTTPTransport = URLSessionSyncTransport()) {
        engineRegistry.register(
            FeedbinEngine(credentialStore: credentialStore, transport: transport),
            for: .feedbin
        )
        engineRegistry.register(
            GReaderEngine(credentialStore: credentialStore, transport: transport),
            for: .greader
        )
        engineRegistry.register(
            NewsBlurEngine(credentialStore: credentialStore, transport: transport),
            for: .newsblur
        )
    }

    // MARK: - Roster

    var localAccount: Account { Account.local }

    /// Local first, then service accounts in stored order — the sidebar's
    /// section order.
    var allAccounts: [Account] { [Account.local] + accounts }

    var hasServiceAccounts: Bool { !accounts.isEmpty }

    /// Both clients validate with the final account identity. Authentication
    /// tokens remain under that identity; no second Keychain transfer can fail
    /// after publishing an account that appears to work.
    func addAuthenticatedAccount(_ draft: Account, credential: AccountCredential) async throws -> Account {
        guard !draft.isLocal, !accounts.contains(where: { $0.id == draft.id }),
              let engine = engineRegistry.engine(for: draft.kind) else {
            throw SyncEngineError.engineUnavailable
        }
        do {
            try credentialStore.save(credential, for: draft.id)
            try await engine.authenticate(account: draft)
            try Task.checkCancellation()
            let updated = accounts + [draft]
            guard persistence.saveAccounts(updated) else { throw LibraryPersistenceError.writeFailed }
            accounts = updated
            persistedAccounts = updated
            persistenceError = nil
            return draft
        } catch {
            try? credentialStore.delete(for: draft.id)
            throw error
        }
    }

    /// Authenticate under a temporary identity so a failed attempt never
    /// overwrites the working credential used by concurrent sync passes.
    func updateCredential(for account: Account, credential: AccountCredential) async throws {
        guard accounts.contains(where: { $0.id == account.id }),
              let engine = engineRegistry.engine(for: account.kind) else {
            throw SyncEngineError.engineUnavailable
        }
        var candidate = account
        candidate.id = UUID()
        defer { try? credentialStore.delete(for: candidate.id) }
        try credentialStore.save(credential, for: candidate.id)
        try await engine.authenticate(account: candidate)
        try Task.checkCancellation()
        guard accounts.contains(where: { $0.id == account.id }),
              let authenticated = try credentialStore.credential(for: candidate.id) else {
            throw SyncEngineError.authenticationRequired
        }
        try credentialStore.save(authenticated, for: account.id)
    }

    /// Resolve an account by id; nil and the local constant both mean local.
    func account(for id: UUID?) -> Account? {
        guard let id, id != Account.localAccountID else { return Account.local }
        return accounts.first { $0.id == id }
    }

    @discardableResult
    func addAccount(kind: AccountKind, label: String, serverURL: URL? = nil, username: String? = nil) -> Account {
        let account = Account(kind: kind, label: label, serverURL: serverURL, username: username)
        accounts.append(account)
        persistAccounts()
        logger.log("Account added kind=\(kind.rawValue)")
        return account
    }

    func updateAccount(_ account: Account) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index] = account
        persistAccounts()
    }

    func renameAccount(id: UUID, label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].label = trimmed
        persistAccounts()
    }

    func setEnabled(_ enabled: Bool, forAccount id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].isEnabled = enabled
        persistAccounts()
    }

    /// Remove a service account and everything only it owned: its secret,
    /// its queued pushes, and its cursor. The caller (FeedStore) removes the
    /// account's feeds and articles; the service itself is never touched.
    /// The local account is not removable.
    @discardableResult
    func removeAccount(id: UUID) -> Account? {
        guard id != Account.localAccountID,
              let index = accounts.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = accounts[index]
        var remaining = accounts
        remaining.remove(at: index)
        guard persistence.saveAccounts(remaining) else {
            persistenceError = "The account could not be removed. Check available storage and try again."
            return nil
        }
        accounts = remaining
        persistedAccounts = remaining
        persistenceError = nil
        statusByAccount[id] = nil
        syncDeferredUntil[id] = nil
        cursors[id] = nil
        operationQueue.removeOperations(for: id)
        try? credentialStore.delete(for: id)
        persistAccounts()
        persistence.saveSyncCursors(cursors)
        logger.log("Account removed kind=\(removed.kind.rawValue)")
        return removed
    }

    // MARK: - Status (PRD §6.7)

    func status(for accountID: UUID) -> SyncStatus {
        statusByAccount[accountID] ?? .idle
    }

    func setStatus(_ status: SyncStatus, for accountID: UUID) {
        statusByAccount[accountID] = status
    }

    /// Stamp a completed sync pass: status, `lastSyncedAt`, and a cleared
    /// `lastSyncError` (a completed cycle supersedes any earlier failure,
    /// same recovery rule as CloudSyncManager.markSynced).
    func markSynced(_ accountID: UUID, at date: Date = Date()) {
        statusByAccount[accountID] = .synced(date)
        syncDeferredUntil[accountID] = nil
        guard let index = accounts.firstIndex(where: { $0.id == accountID }) else { return }
        accounts[index].lastSyncedAt = date
        accounts[index].lastSyncError = nil
        persistAccounts()
    }

    func markSyncError(_ message: String, for accountID: UUID) {
        statusByAccount[accountID] = .error(message)
        guard let index = accounts.firstIndex(where: { $0.id == accountID }) else { return }
        accounts[index].lastSyncError = message
        persistAccounts()
    }

    /// Rate limiting is a pause, not a failure (PRD §6.7): the account shows
    /// "Paused until HH:MM" and refresh passes skip it until the window
    /// closes, then sync resumes with no user action. `lastSyncError` is
    /// deliberately left clear — nothing is wrong.
    func markSyncPaused(until: Date?, for accountID: UUID) {
        statusByAccount[accountID] = .paused(until: until)
        syncDeferredUntil[accountID] = until
        guard let index = accounts.firstIndex(where: { $0.id == accountID }),
              accounts[index].lastSyncError != nil else { return }
        accounts[index].lastSyncError = nil
        persistAccounts()
    }

    /// Whether a refresh pass should skip this account because its
    /// rate-limit window is still open. Expired windows clear on the way
    /// out, so the pass that observes the expiry syncs immediately.
    func isSyncDeferred(for accountID: UUID, now: Date = Date()) -> Bool {
        guard let until = syncDeferredUntil[accountID] else { return false }
        guard now < until else {
            syncDeferredUntil[accountID] = nil
            return false
        }
        return true
    }

    /// Drop an open rate-limit window — a user-initiated Sync Now is an
    /// explicit "try again", same as the operation queue's `resume`.
    func clearSyncDeferral(for accountID: UUID) {
        syncDeferredUntil[accountID] = nil
    }

    // MARK: - Cursors

    func cursor(for accountID: UUID) -> SyncCursor? {
        cursors[accountID]
    }

    func saveCursor(_ cursor: SyncCursor, for accountID: UUID) {
        cursors[accountID] = cursor
        persistence.saveSyncCursors(cursors)
    }

    /// Forget every account's sync high-water mark. Belongs to Clear Cache:
    /// engines only pull entries newer than their cursor, so wiping articles
    /// while keeping cursors left service accounts permanently empty except
    /// for post-clear arrivals. Resetting makes the next sync re-download.
    func resetCursors() {
        guard !cursors.isEmpty else { return }
        cursors.removeAll()
        persistence.saveSyncCursors(cursors)
    }

    private func persistAccounts() {
        if persistence.saveAccounts(accounts) {
            persistedAccounts = accounts
            persistenceError = nil
        } else {
            accounts = persistedAccounts
            persistenceError = "The account change could not be saved. Check available storage and try again."
        }
    }
}
