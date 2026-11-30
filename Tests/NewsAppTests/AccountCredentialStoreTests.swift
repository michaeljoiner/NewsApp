import XCTest
@testable import NewsApp

/// The credential blob's Codable shape and the storage abstraction's
/// semantics, exercised through the in-memory conformance. The Keychain
/// conformance is deliberately untested here: an unsigned test runner
/// touching the login keychain is exactly what the protocol split avoids.
final class AccountCredentialStoreTests: XCTestCase {
    func testCredentialCodableRoundTrip() throws {
        let credential = AccountCredential(
            password: "hunter2",
            apiToken: "token-1",
            oauthAccessToken: "access",
            oauthRefreshToken: "refresh",
            oauthExpiresAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let data = try JSONEncoder().encode(credential)
        let decoded = try JSONDecoder().decode(AccountCredential.self, from: data)
        XCTAssertEqual(decoded, credential)
    }

    func testCredentialDecodesWithOnlyPassword() throws {
        // The minimal blob a Basic-auth service writes.
        let json = #"{"password":"hunter2"}"#
        let decoded = try JSONDecoder().decode(AccountCredential.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.password, "hunter2")
        XCTAssertNil(decoded.apiToken)
        XCTAssertNil(decoded.oauthAccessToken)
    }

    func testInMemoryStoreSaveReadOverwriteDelete() throws {
        let store = InMemoryAccountCredentialStore()
        let accountID = UUID()

        XCTAssertNil(try store.credential(for: accountID))

        try store.save(AccountCredential(password: "first"), for: accountID)
        XCTAssertEqual(try store.credential(for: accountID)?.password, "first")

        // Save overwrites (same semantics as the Keychain update path).
        try store.save(AccountCredential(password: "second"), for: accountID)
        XCTAssertEqual(try store.credential(for: accountID)?.password, "second")

        try store.delete(for: accountID)
        XCTAssertNil(try store.credential(for: accountID))
        // Delete is idempotent, like SecItemDelete tolerating item-not-found.
        XCTAssertNoThrow(try store.delete(for: accountID))
    }

    func testStoreKeysStrictlyByAccountID() throws {
        let store = InMemoryAccountCredentialStore()
        let first = UUID()
        let second = UUID()
        try store.save(AccountCredential(password: "one"), for: first)
        try store.save(AccountCredential(apiToken: "two"), for: second)

        XCTAssertEqual(try store.credential(for: first)?.password, "one")
        XCTAssertEqual(try store.credential(for: second)?.apiToken, "two")
        try store.delete(for: first)
        XCTAssertNotNil(try store.credential(for: second))
    }
}
