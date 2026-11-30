import Foundation

enum WeatherLocation {
    static func isValid(latitude: Double, longitude: Double) -> Bool {
        latitude.isFinite && longitude.isFinite
            && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    static func coarse(_ coordinate: Double) -> Double {
        (coordinate * 100).rounded() / 100
    }

    /// Stored in `weatherCity` while the saved coordinates came from Core
    /// Location and no city name has been resolved for them yet.
    static let currentLocationMarker = "Current location"
    static let unresolvedDisplayName = "Current Location"

    /// What to show for the saved weather location. A located user sees the
    /// reverse-geocoded city once it exists; typed cities pass through.
    static func displayName(city: String, placeName: String) -> String {
        guard city == currentLocationMarker else { return city }
        let name = placeName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? unresolvedDisplayName : name
    }

    /// Identifies the rounded coordinates a place name was resolved for.
    static func placeKey(latitude: Double, longitude: Double) -> String {
        String(format: "%.2f,%.2f", coarse(latitude), coarse(longitude))
    }
}
