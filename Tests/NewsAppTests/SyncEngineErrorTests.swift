import XCTest
@testable import NewsApp

/// SyncEngineError's user-facing surface: every case must render a human
/// sentence through the standard `localizedDescription` path (the owner saw
/// the NSError bridge string — "The operation couldn't be completed.
/// (NewsApp.SyncEngineError error 1.)" — reach the account row).
final class SyncEngineErrorTests: XCTestCase {
    func testEveryCaseRendersHumanTextThroughLocalizedDescription() {
        XCTAssertEqual(SyncEngineError.authenticationRequired.localizedDescription,
                       "Sign in again to continue syncing.")
        XCTAssertEqual(
            SyncEngineError.serviceAccessRequired(
                service: "Feedbin", reason: .accountInactive
            ).localizedDescription,
            "Feedbin accepted your sign-in, but the account is inactive. Check your subscription or billing to continue syncing."
        )
        XCTAssertEqual(
            SyncEngineError.serviceAccessRequired(
                service: "BazQux", reason: .trialExpired
            ).localizedDescription,
            "BazQux accepted your sign-in, but the trial has expired. Subscribe to continue syncing."
        )
        XCTAssertEqual(
            SyncEngineError.serviceAccessRequired(
                service: "BazQux", reason: .subscriptionExpired
            ).localizedDescription,
            "BazQux accepted your sign-in, but the subscription has expired. Renew it to continue syncing."
        )
        XCTAssertEqual(SyncEngineError.invalidResponse("HTTP 500").localizedDescription,
                       "The service returned an unexpected response.")
        XCTAssertEqual(SyncEngineError.engineUnavailable.localizedDescription,
                       "Sync for this account type isn't available yet.")
        XCTAssertEqual(SyncEngineError.rateLimited(until: nil).localizedDescription,
                       "Paused, retrying later")

        // The bridge string never leaks for any case.
        let all: [SyncEngineError] = [
            .authenticationRequired,
            .serviceAccessRequired(service: "Service", reason: .accessDenied),
            .serviceAccessRequired(service: "Service", reason: .accountInactive),
            .serviceAccessRequired(service: "Service", reason: .trialExpired),
            .serviceAccessRequired(service: "Service", reason: .subscriptionExpired),
            .rateLimited(until: Date()),
            .rateLimited(until: nil),
            .invalidResponse("detail"),
            .engineUnavailable
        ]
        for error in all {
            XCTAssertFalse(error.localizedDescription.contains("operation couldn't be completed"),
                           "\(error) must not fall back to the NSError bridge")
            XCTAssertFalse(error.localizedDescription.contains("SyncEngineError"))
        }
    }

    func testPausedPhrasingSharedByStatusAndError() {
        let until = Date(timeIntervalSince1970: 1_782_900_000)
        let expected = "Paused until \(until.formatted(date: .omitted, time: .shortened))"
        XCTAssertEqual(SyncEngineError.pausedDescription(until: until), expected)
        XCTAssertEqual(SyncEngineError.rateLimited(until: until).localizedDescription, expected,
                       "The account row and the error text use one phrasing")
        XCTAssertEqual(SyncEngineError.pausedDescription(until: nil), "Paused, retrying later")
    }
}
