import Foundation
import SwiftUI

/// Open-Meteo current conditions, shared by every surface that shows
/// weather (Mac toolbar, TV lower third, iOS Today masthead).
@MainActor
final class SharedWeatherService: ObservableObject {
    static let shared = SharedWeatherService()

    @Published var current: WeatherData?
    @Published var isLoading = false

    private var lastFetch: Date?
    private let cacheMinutes: TimeInterval = 30

    private struct Configuration: Equatable, Sendable {
        let city: String
        let latitude: Double
        let longitude: Double
        let units: WeatherUnits
    }
    private var configuration: Configuration?
    private var generation = 0
    private var fetchTask: Task<Void, Never>?
    private let session: URLSession
    private let fetch: @Sendable (URL) async throws -> (Data, URLResponse)
    private let now: () -> Date

    struct WeatherData {
        let temperature: Int
        let feelsLike: Int
        let humidity: Int
        let windSpeed: Int
        let high: Int
        let low: Int
        let weatherCode: Int
        let isDay: Bool
        let city: String
        let updatedAt: Date
        /// Units this data was fetched in — drives display symbols (°F vs °C, mph vs km/h).
        let units: WeatherUnits

        var icon: String {
            switch weatherCode {
            case 0: return isDay ? "sun.max.fill" : "moon.stars.fill"
            case 1, 2: return isDay ? "cloud.sun.fill" : "cloud.moon.fill"
            case 3: return "cloud.fill"
            case 45, 48: return "cloud.fog.fill"
            case 51, 53, 55, 56, 57: return "cloud.drizzle.fill"
            case 61, 63, 65, 66, 67: return "cloud.rain.fill"
            case 71, 73, 75, 77: return "cloud.snow.fill"
            case 80, 81, 82: return "cloud.heavyrain.fill"
            case 85, 86: return "cloud.snow.fill"
            case 95, 96, 99: return "cloud.bolt.rain.fill"
            default: return "cloud.fill"
            }
        }

        var iconColor: Color {
            switch weatherCode {
            case 0: return isDay ? .yellow : .indigo
            case 1, 2: return isDay ? .orange : .purple
            case 61...67, 80...82: return .blue
            case 71...77, 85, 86: return .cyan
            case 95, 96, 99: return .purple
            default: return .gray
            }
        }

        var description: String {
            switch weatherCode {
            case 0: return "Clear sky"
            case 1: return "Mainly clear"
            case 2: return "Partly cloudy"
            case 3: return "Overcast"
            case 45, 48: return "Foggy"
            case 51, 53, 55: return "Drizzle"
            case 56, 57: return "Freezing drizzle"
            case 61, 63, 65: return "Rain"
            case 66, 67: return "Freezing rain"
            case 71, 73, 75: return "Snow"
            case 77: return "Snow grains"
            case 80, 81, 82: return "Rain showers"
            case 85, 86: return "Snow showers"
            case 95: return "Thunderstorm"
            case 96, 99: return "Thunderstorm with hail"
            default: return "Unknown"
            }
        }
    }

    init(session: URLSession = .shared,
         fetch: (@Sendable (URL) async throws -> (Data, URLResponse))? = nil,
         now: @escaping () -> Date = Date.init) {
        self.session = session
        self.fetch = fetch ?? { try await session.data(from: $0) }
        self.now = now
    }

    func configure(city: String, lat: Double, lon: Double, units: WeatherUnits) {
        let next = Configuration(city: city, latitude: WeatherLocation.coarse(lat), longitude: WeatherLocation.coarse(lon), units: units)
        guard next != configuration else { return }
        cancel()
        configuration = next
    }

    /// Cancelling invalidates late responses too, including transports that
    /// finish despite cancellation. Revoked location consent uses this path.
    func cancel() {
        generation += 1
        fetchTask?.cancel()
        fetchTask = nil
        isLoading = false
        lastFetch = nil
        current = nil
    }

    func forceRefresh() {
        cancel()
        fetchIfNeeded()
    }

    func fetchIfNeeded() {
        guard let configuration,
              WeatherLocation.isValid(latitude: configuration.latitude, longitude: configuration.longitude),
              !isLoading else { return }
        if let lastFetch, now().timeIntervalSince(lastFetch) < cacheMinutes * 60 { return }
        isLoading = true
        let generation = self.generation
        fetchTask = Task {
            defer {
                if generation == self.generation {
                    self.isLoading = false
                    self.fetchTask = nil
                }
            }
            do {
                let url = Self.forecastURL(configuration)
                let (data, response) = try await fetch(url)
                guard !Task.isCancelled, generation == self.generation,
                      let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
                      let weather = Self.decode(data, city: configuration.city, units: configuration.units, now: now()) else { return }
                current = weather
                lastFetch = now()
            } catch { /* A weather outage leaves the reader usable. */ }
        }
    }

    func waitForRefresh() async { await fetchTask?.value }

    private static func forecastURL(_ configuration: Configuration) -> URL {
        var url = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        url.queryItems = [
            URLQueryItem(name: "latitude", value: String(configuration.latitude)),
            URLQueryItem(name: "longitude", value: String(configuration.longitude)),
            URLQueryItem(name: "current_weather", value: "true"),
            URLQueryItem(name: "temperature_unit", value: configuration.units.openMeteoTemperatureParameter),
            URLQueryItem(name: "windspeed_unit", value: configuration.units.openMeteoWindspeedParameter),
            URLQueryItem(name: "daily", value: "temperature_2m_max,temperature_2m_min"),
            URLQueryItem(name: "hourly", value: "relativehumidity_2m,apparent_temperature"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "forecast_days", value: "1"),
        ]
        return url.url!
    }

    static func decode(_ data: Data, city: String, units: WeatherUnits, now: Date) -> WeatherData? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let conditions = json["current_weather"] as? [String: Any],
              let temperature = rounded(conditions["temperature"]),
              let code = conditions["weathercode"] as? Int,
              let isDay = conditions["is_day"] as? Int,
              let wind = rounded(conditions["windspeed"]) else { return nil }
        let daily = json["daily"] as? [String: Any]
        let high = rounded((daily?["temperature_2m_max"] as? [Double])?.first) ?? temperature
        let low = rounded((daily?["temperature_2m_min"] as? [Double])?.first) ?? temperature
        let hourly = json["hourly"] as? [String: Any]
        let times = hourly?["time"] as? [String] ?? []
        // Open-Meteo timestamps belong to the forecast location. The device's
        // current hour can be on another continent and select the wrong row.
        let weatherHour = (conditions["time"] as? String).map { String($0.prefix(13)) }
        let index = weatherHour.flatMap { hour in times.firstIndex { $0.hasPrefix(hour) } }
        func hourlyValue(_ key: String) -> Int? {
            guard let index, let values = hourly?[key] as? [Double], values.indices.contains(index) else { return nil }
            return rounded(values[index])
        }
        return WeatherData(
            temperature: temperature, feelsLike: hourlyValue("apparent_temperature") ?? temperature,
            humidity: hourlyValue("relativehumidity_2m") ?? 50, windSpeed: wind,
            high: high, low: low, weatherCode: code, isDay: isDay == 1,
            city: city, updatedAt: now, units: units
        )
    }

    private static func rounded(_ value: Any?) -> Int? {
        guard let value = value as? Double, value.isFinite else { return nil }
        return Int(exactly: value.rounded())
    }
}
