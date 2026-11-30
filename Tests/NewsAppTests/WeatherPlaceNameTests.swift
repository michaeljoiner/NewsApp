import XCTest
@testable import NewsApp

final class WeatherPlaceNameTests: XCTestCase {
    func testLocatedUserSeesResolvedCity() {
        XCTAssertEqual(WeatherLocation.displayName(city: "Current location", placeName: "Portland"), "Portland")
    }

    func testUnresolvedFallsBack() {
        XCTAssertEqual(WeatherLocation.displayName(city: "Current location", placeName: ""), "Current Location")
        XCTAssertEqual(WeatherLocation.displayName(city: "Current location", placeName: "  "), "Current Location")
    }

    func testTypedCityIgnoresPlaceName() {
        XCTAssertEqual(WeatherLocation.displayName(city: "Paris, France", placeName: "Portland"), "Paris, France")
        XCTAssertEqual(WeatherLocation.displayName(city: "", placeName: "Portland"), "")
    }

    func testPlaceKeyUsesCoarseCoordinates() {
        XCTAssertEqual(WeatherLocation.placeKey(latitude: 45.5231, longitude: -122.6765), "45.52,-122.68")
    }

    func testClockHasNoSeconds() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "America/Los_Angeles")
        let d = Date(timeIntervalSince1970: 1_700_000_000 + 41)
        f.dateFormat = TVClockFormat.timePattern
        XCTAssertFalse(f.string(from: d).contains("41"))
        XCTAssertEqual(f.string(from: d).split(separator: ":").count, 2)
        XCTAssertFalse(TVClockFormat.timePattern.contains("s"))
    }
}
