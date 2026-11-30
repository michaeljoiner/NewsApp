import Foundation
import Security

/// The secrets for one sync-service account, as one Codable blob. Which
/// fields are set depends on the service: Basic-auth services use
/// username+password, ClientLogin services cache their token alongside the
/// password, OAuth services carry token pairs. Stored only in the Keychain —
/// never in `Account`, accounts.json, logs, or CloudKit records.
struct AccountCredential: Codable, Equatable, Sendable {
    var password: String?
    var apiToken: String?
    var oauthAccessToken: String?
    var oauthRefreshToken: String?
    var oauthExpiresAt: Date?

    init(
        password: String? = nil,
        apiToken: String? = nil,
        oauthAccessToken: String? = nil,
        oauthRefreshToken: String? = nil,
        oauthExpiresAt: Date? = nil
    ) {
        self.password = password
        self.apiToken = apiToken
        self.oauthAccessToken = oauthAccessToken
        self.oauthRefreshToken = oauthRefreshToken
        self.oauthExpiresAt = oauthExpiresAt
    }
}

enum AccountCredentialStoreError: Error, Equatable {
    case keychain(OSStatus)
    case encoding
}

/// Storage abstraction for account secrets. The app uses the Keychain
/// conformance; tests use the in-memory one — unit tests must not touch the
/// login keychain (unsigned test runners can trigger authorization prompts
/// and would leave residue in the user's keychain).
protocol AccountCredentialStoring: Sendable {
    func save(_ credential: AccountCredential, for accountID: UUID) throws
    func credential(for accountID: UUID) throws -> AccountCredential?
    func delete(for accountID: UUID) throws
}

/// Generic-password Keychain items under one service name, with the account
/// UUID as the account attribute, so removing an account can delete exactly
/// its secret and nothing else.
struct AccountCredentialStore: AccountCredentialStoring {
    /// Scoped by bundle identifier so staging/test builds running under a
    /// different bundle id (com.example.newsapp.shots and friends)
    /// query their own — empty — service instead of tripping the login
    /// keychain's ACL password prompt on the real app's items. For the
    /// shipping bundle id this resolves to exactly the historical string,
    /// so existing users' saved logins stay where they are.
    static let service = (Bundle.main.bundleIdentifier ?? "com.example.newsapp") + ".accounts"

    func save(_ credential: AccountCredential, for accountID: UUID) throws {
        guard let data = try? JSONEncoder().encode(credential) else {
            throw AccountCredentialStoreError.encoding
        }
        var query = baseQuery(for: accountID)
        // Update-then-add: SecItemAdd fails with duplicate-item for an
        // existing entry, and delete+add would drop the item's metadata.
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw AccountCredentialStoreError.keychain(updateStatus)
        }
        query[kSecValueData as String] = data
        // Readable whenever the user is logged in, but never leaves this
        // machine — service credentials shouldn't ride device backups or
        // iCloud Keychain (a second Mac re-prompts instead; PRD §6.5).
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw AccountCredentialStoreError.keychain(addStatus)
        }
    }

    func credential(for accountID: UUID) throws -> AccountCredential? {
        var query = baseQuery(for: accountID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw AccountCredentialStoreError.keychain(status)
        }
        return try? JSONDecoder().decode(AccountCredential.self, from: data)
    }

    func delete(for accountID: UUID) throws {
        let status = SecItemDelete(baseQuery(for: accountID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AccountCredentialStoreError.keychain(status)
        }
    }

    private func baseQuery(for accountID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: accountID.uuidString
        ]
    }
}

/// Test/fallback conformance: a lock-guarded dictionary with the same
/// semantics as the Keychain store (save overwrites, delete is idempotent).
final class InMemoryAccountCredentialStore: AccountCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: AccountCredential] = [:]

    func save(_ credential: AccountCredential, for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[accountID] = credential
    }

    func credential(for accountID: UUID) throws -> AccountCredential? {
        lock.lock()
        defer { lock.unlock() }
        return storage[accountID]
    }

    func delete(for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[accountID] = nil
    }
}
