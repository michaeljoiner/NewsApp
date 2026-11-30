import XCTest
@testable import NewsApp

/// Codable tolerance for the account-related model additions: files written
/// before accounts existed keep decoding (that decode default IS the
/// migration, PRD §7), and the new fields survive a round trip.
final class AccountModelCodableTests: XCTestCase {
    // MARK: - Feed

    func testCurrentFormatFeedDecodesAsLocalAccount() throws {
        // Shape of a feeds.json entry written by the release before accounts
        // existed. accountID nil = the local account; no migration file runs.
        let preAccountsJSON = """
        [{
          "id": "11111111-2222-3333-4444-555555555555",
          "name": "Example",
          "feedURL": "https://example.com/rss.xml",
          "categories": ["News"],
          "sourceKind": "rss",
          "isEnabled": true,
          "failureCount": 0
        }]
        """

        let feeds = try JSONDecoder().decode([Feed].self, from: Data(preAccountsJSON.utf8))
        let feed = try XCTUnwrap(feeds.first)
        XCTAssertNil(feed.accountID)
        XCTAssertNil(feed.serviceFeedID)
        XCTAssertEqual(feed.name, "Example")
    }

    func testFeedAccountFieldsRoundTrip() throws {
        let accountID = UUID()
        let feed = Feed(
            name: "Service Feed",
            feedURL: URL(string: "https://example.com/rss.xml")!,
            accountID: accountID,
            serviceFeedID: "feed/https://example.com/rss.xml"
        )
        let data = try JSONEncoder().encode([feed])
        let decoded = try XCTUnwrap(JSONDecoder().decode([Feed].self, from: data).first)
        XCTAssertEqual(decoded.accountID, accountID)
        XCTAssertEqual(decoded.serviceFeedID, "feed/https://example.com/rss.xml")
    }

    func testLocalFeedEncodesWithoutAccountKeys() throws {
        // encodeIfPresent keeps the on-disk shape of local feeds identical to
        // the pre-accounts format.
        let feed = Feed(name: "Local", feedURL: URL(string: "https://example.com/rss.xml")!)
        let data = try JSONEncoder().encode(feed)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["accountID"])
        XCTAssertNil(object["serviceFeedID"])
    }

    // MARK: - Article

    func testCurrentFormatArticleDecodesWithNilServiceEntryID() throws {
        let preAccountsJSON = """
        [{
          "id": "11111111-2222-3333-4444-555555555555",
          "feedID": "99999999-8888-7777-6666-555555555555",
          "externalID": "guid-1",
          "title": "Hello",
          "isRead": false,
          "isStarred": false,
          "addedAt": 700000000
        }]
        """
        let articles = try JSONDecoder().decode([Article].self, from: Data(preAccountsJSON.utf8))
        let article = try XCTUnwrap(articles.first)
        XCTAssertNil(article.serviceEntryID)
        XCTAssertEqual(article.externalID, "guid-1")
    }

    func testArticleServiceEntryIDRoundTrips() throws {
        let article = Article(
            feedID: UUID(),
            externalID: "guid-1",
            serviceEntryID: "12345",
            title: "Hello"
        )
        let data = try JSONEncoder().encode([article])
        let decoded = try XCTUnwrap(JSONDecoder().decode([Article].self, from: data).first)
        XCTAssertEqual(decoded.serviceEntryID, "12345")
        XCTAssertEqual(decoded.externalID, "guid-1")
    }

    func testLegacyArticleShardStillDecodesThroughStoredRecord() throws {
        // Old-format record with an inline payload plus no serviceEntryID —
        // both tolerances stack.
        let legacyJSON = """
        [{
          "id": "11111111-2222-3333-4444-555555555555",
          "feedID": "99999999-8888-7777-6666-555555555555",
          "externalID": "guid-1",
          "title": "Hello",
          "contentHTML": "<p>Body</p>",
          "isRead": true,
          "isStarred": false,
          "addedAt": 700000000
        }]
        """
        let records = try JSONDecoder().decode([StoredArticleRecord].self, from: Data(legacyJSON.utf8))
        let record = try XCTUnwrap(records.first)
        XCTAssertNil(record.article.serviceEntryID)
        XCTAssertEqual(record.legacyContent?.contentHTML, "<p>Body</p>")
    }

    // MARK: - Account

    func testAccountTolerantDecodeAppliesDefaults() throws {
        // Minimal blob: isEnabled and the optional fields absent.
        let json = """
        [{
          "id": "11111111-2222-3333-4444-555555555555",
          "kind": "feedbin",
          "label": "Feedbin (mike)"
        }]
        """
        let accounts = try JSONDecoder().decode([Account].self, from: Data(json.utf8))
        let account = try XCTUnwrap(accounts.first)
        XCTAssertTrue(account.isEnabled)
        XCTAssertNil(account.serverURL)
        XCTAssertNil(account.lastSyncedAt)
        XCTAssertNil(account.lastSyncError)
    }

    func testAccountRoundTripsAllFields() throws {
        let account = Account(
            kind: .greader,
            label: "FreshRSS (rss.example.com)",
            serverURL: URL(string: "https://rss.example.com"),
            username: "mike",
            isEnabled: false,
            lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastSyncError: "Sign in again"
        )
        let data = try JSONEncoder().encode([account])
        let decoded = try XCTUnwrap(JSONDecoder().decode([Account].self, from: data).first)
        XCTAssertEqual(decoded, account)
    }

    func testReservedKindStaysDecodable() throws {
        // Inoreader is reserved (not offered in the UI yet); an accounts.json
        // carrying it must still load.
        let json = """
        [{"id": "11111111-2222-3333-4444-555555555555", "kind": "inoreader", "label": "Inoreader (mike)"}]
        """
        let accounts = try JSONDecoder().decode([Account].self, from: Data(json.utf8))
        XCTAssertEqual(accounts.first?.kind, .inoreader)
    }
}
