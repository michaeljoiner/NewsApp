import XCTest
@testable import NewsApp

final class SidebarRailMetricsTests: XCTestCase {
    /// The divider stops as low as 150pt; a wider layout there cuts off the
    /// unread counts at the divider.
    func testFullSidebarMatchesItsColumn() {
        for width: CGFloat in [150, 180, 200, 420] {
            XCTAssertEqual(SidebarRailMetrics.fullSidebarWidth(column: width), width)
        }
    }

    func testHiddenSidebarIsNotSqueezedIntoTheRail() {
        XCTAssertEqual(SidebarRailMetrics.fullSidebarWidth(column: SidebarRailMetrics.railWidth), 200)
    }
}
