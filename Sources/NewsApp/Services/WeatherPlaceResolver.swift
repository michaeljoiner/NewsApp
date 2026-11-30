import CoreLocation
import Foundation

/// Turns the saved (rounded) weather coordinates into a city name with
/// on-device-initiated reverse geocoding. Only Use My Location choices are
/// resolved, and only once per coordinate pair, so a failure never loops.
@MainActor
enum WeatherPlaceResolver {
    private static var inFlightKey: String?
    private static var failedKey: String?
    private static let geocoder = CLGeocoder()

    /// Safe to call often. No-ops unless the saved location is a located one
    /// whose name is missing or stale. Needs no location permission.
    static func resolveIfNeeded(settings: SettingsStore) {
        guard settings.weatherCity == WeatherLocation.currentLocationMarker,
              WeatherLocation.isValid(latitude: settings.weatherLatitude, longitude: settings.weatherLongitude),
              settings.weatherLatitude != 0 || settings.weatherLongitude != 0
        else { return }
        let lat = WeatherLocation.coarse(settings.weatherLatitude)
        let lon = WeatherLocation.coarse(settings.weatherLongitude)
        let key = WeatherLocation.placeKey(latitude: lat, longitude: lon)
        guard settings.weatherPlaceKey != key || settings.weatherPlaceName.isEmpty,
              inFlightKey != key, failedKey != key else { return }

        inFlightKey = key
        geocoder.cancelGeocode()
        let location = CLLocation(latitude: lat, longitude: lon)
        Task { @MainActor in
            let placemarks = try? await geocoder.reverseGeocodeLocation(location)
            let name = placemarks?.first.flatMap { $0.locality ?? $0.subAdministrativeArea ?? $0.administrativeArea }
            if inFlightKey == key { inFlightKey = nil }
            guard let name, !name.isEmpty else { failedKey = key; return }
            // Drop the result if the user moved on while it was in flight.
            guard settings.weatherCity == WeatherLocation.currentLocationMarker,
                  WeatherLocation.placeKey(latitude: settings.weatherLatitude, longitude: settings.weatherLongitude) == key
            else { return }
            settings.weatherPlaceName = name
            settings.weatherPlaceKey = key
        }
    }
}
