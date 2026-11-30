import XCTest
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

@MainActor
final class NotificationLedgerOwnershipTests: XCTestCase {
    private func makeLedger() -> NotificationLedger {
        let name = "NotificationLedgerOwnershipTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return NotificationLedger(defaults: defaults)
    }

    func testStaleReservationCannotReleaseCurrentOwner() throws {
        let ledger = makeLedger()
        let stale = try XCTUnwrap(ledger.reserveToken(["story"]))
        ledger.release(stale)
        let current = try XCTUnwrap(ledger.reserveToken(["story"]))

        ledger.release(stale)

        XCTAssertTrue(ledger.contains("story"))
        XCTAssertNil(ledger.reserveToken(["story"]))
        ledger.release(current)
        XCTAssertFalse(ledger.contains("story"))
    }

    func testStaleReservationCannotCommitCurrentOwnerRefs() throws {
        let ledger = makeLedger()
        let stale = try XCTUnwrap(ledger.reserveToken(["story"]))
        ledger.release(stale)
        let current = try XCTUnwrap(ledger.reserveToken(["story"]))

        ledger.commit(stale, owner: UUID())

        XCTAssertTrue(ledger.contains("story"))
        ledger.release(current)
        XCTAssertFalse(ledger.contains("story"))
    }

    func testRecordDoesNotReleasePendingReservation() throws {
        let ledger = makeLedger()
        let reservation = try XCTUnwrap(ledger.reserveToken(["pending"]))

        ledger.record(["remote"], owner: UUID())

        XCTAssertTrue(ledger.contains("pending"))
        XCTAssertTrue(ledger.contains("remote", includingPending: false))
        ledger.release(reservation)
        XCTAssertFalse(ledger.contains("pending"))
    }

    func testTokenCommitRecordsAndReleasesAtomically() throws {
        let ledger = makeLedger()
        let reservation = try XCTUnwrap(ledger.reserveToken(["a", "b"]))

        ledger.commit(reservation, owner: UUID())

        XCTAssertTrue(ledger.contains("a", includingPending: false))
        XCTAssertTrue(ledger.contains("b", includingPending: false))
        XCTAssertNil(ledger.reserveToken(["a"]))
    }
}
