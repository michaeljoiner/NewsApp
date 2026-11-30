import XCTest
@testable import NewsApp

/// Account roster CRUD + persistence, the implicit local account's
/// guarantees, status bookkeeping (PRD §6.7), and the credential-store
/// abstraction. Keychain access is never exercised — tests run against the
/// in-memory conformance.
@MainActor
final class AccountsStoreTests: XCTestCase {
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
            .appendingPathComponent("NewsAppAccountsStoreTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        return PersistenceStore(baseURL: directory)
    }

    private func makeStore(
        persistence: PersistenceStore? = nil,
        credentials: any AccountCredentialStoring = InMemoryAccountCredentialStore()
    ) -> AccountsStore {
        AccountsStore(persistence: persistence ?? makePersistence(), credentialStore: credentials)
    }

    // MARK: - Local account

    func testLocalAccountIsAlwaysPresentFirstAndNeverPersisted() {
        let persistence = makePersistence()
        let store = makeStore(persistence: persistence)

        XCTAssertEqual(store.allAccounts.first?.id, Account.localAccountID)
        XCTAssertEqual(store.allAccounts.first?.kind, .local)
        XCTAssertFalse(store.hasServiceAccounts)
        // Nothing was written for the synthesized local account.
        XCTAssertNil(persistence.loadAccounts())

        store.addAccount(kind: .feedbin, label: "Feedbin (test)")
        let persisted = persistence.loadAccounts() ?? []
        XCTAssertEqual(persisted.count, 1)
        XCTAssertFalse(persisted.contains { $0.id == Account.localAccountID })
    }

    func testLocalAccountIsNotRemovable() {
        let store = makeStore()
        XCTAssertNil(store.removeAccount(id: Account.localAccountID))
        XCTAssertEqual(store.allAccounts.first?.id, Account.localAccountID)
    }

    func testAccountLookupTreatsNilAndLocalConstantAsLocal() {
        let store = makeStore()
        XCTAssertEqual(store.account(for: nil)?.kind, .local)
        XCTAssertEqual(store.account(for: Account.localAccountID)?.kind, .local)
        XCTAssertNil(store.account(for: UUID()))
    }

    // MARK: - CRUD + persistence

    func testAddRenameRemoveRoundTripsThroughDisk() {
        let persistence = makePersistence()
        let store = makeStore(persistence: persistence)
        let added = store.addAccount(
            kind: .greader,
            label: "FreshRSS (rss.example.com)",
            serverURL: URL(string: "https://rss.example.com"),
            username: "mike"
        )
        store.renameAccount(id: added.id, label: "Home FreshRSS")

        // "Relaunch": a fresh store over the same directory.
        let reloaded = makeStore(persistence: persistence)
        XCTAssertEqual(reloaded.accounts.count, 1)
        let restored = reloaded.accounts[0]
        XCTAssertEqual(restored.id, added.id)
        XCTAssertEqual(restored.kind, .greader)
        XCTAssertEqual(restored.label, "Home FreshRSS")
        XCTAssertEqual(restored.serverURL?.absoluteString, "https://rss.example.com")
        XCTAssertEqual(restored.username, "mike")
        XCTAssertTrue(restored.isEnabled)

        reloaded.removeAccount(id: added.id)
        let secondReload = makeStore(persistence: persistence)
        XCTAssertTrue(secondReload.accounts.isEmpty)
    }

    func testRemoveAccountDeletesCredentialQueueAndCursor() throws {
        let persistence = makePersistence()
        let credentials = InMemoryAccountCredentialStore()
        let store = makeStore(persistence: persistence, credentials: credentials)
        let account = store.addAccount(kind: .feedbin, label: "Feedbin (test)")

        try credentials.save(AccountCredential(password: "secret"), for: account.id)
        store.operationQueue.enqueueStateChange(.markRead, serviceEntryIDs: ["e1"], accountID: account.id)
        store.saveCursor(SyncCursor(payload: "pos-1"), for: account.id)

        store.removeAccount(id: account.id)

        XCTAssertNil(try credentials.credential(for: account.id))
        XCTAssertTrue(store.operationQueue.isEmpty)
        XCTAssertNil(store.cursor(for: account.id))
        XCTAssertNil(persistence.loadSyncQueue(), "Empty queue removes its file")
    }

    // MARK: - Status (PRD §6.7)

    func testMarkSyncedStampsDateAndClearsPreviousError() {
        let store = makeStore()
        let account = store.addAccount(kind: .newsblur, label: "NewsBlur (test)")

        store.markSyncError("Sign in again", for: account.id)
        XCTAssertEqual(store.status(for: account.id), .error("Sign in again"))
        XCTAssertEqual(store.account(for: account.id)?.lastSyncError, "Sign in again")

        let syncDate = Date()
        store.markSynced(account.id, at: syncDate)
        XCTAssertEqual(store.status(for: account.id), .synced(syncDate))
        XCTAssertNil(store.account(for: account.id)?.lastSyncError)
        XCTAssertEqual(store.account(for: account.id)?.lastSyncedAt, syncDate)
    }

    func testStatusDefaultsToIdle() {
        let store = makeStore()
        XCTAssertEqual(store.status(for: UUID()), .idle)
    }

    // MARK: - Cursors

    func testCursorPersistsPerAccount() {
        let persistence = makePersistence()
        let store = makeStore(persistence: persistence)
        let account = store.addAccount(kind: .feedbin, label: "Feedbin (test)")
        store.saveCursor(SyncCursor(payload: "page-7"), for: account.id)

        let reloaded = makeStore(persistence: persistence)
        XCTAssertEqual(reloaded.cursor(for: account.id)?.payload, "page-7")
    }

    func testSyncCursorEncodesArbitraryCodableState() throws {
        struct EngineCursor: Codable, Equatable {
            var continuation: String
            var newestSeen: Int
        }
        let original = EngineCursor(continuation: "abc123", newestSeen: 42)
        let cursor = try XCTUnwrap(SyncCursor(encoding: original))
        XCTAssertEqual(cursor.decoded(EngineCursor.self), original)
    }
}
