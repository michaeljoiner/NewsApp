import CryptoKit
import Foundation
import SwiftUI

@MainActor
final class RadioStore: ObservableObject {
    static let shared = RadioStore()

    @Published var stations: [RadioStation] = []
    @Published var favorites: Set<UUID> = []
    /// Stations the user has added via the in-app form. The app ships no
    /// station list of its own: every station is a stream URL the user chose.
    @Published private(set) var userStations: [RadioStation] = []

    private let favoritesKey = "radioFavorites"
    private let userStationsKey = "userRadioStations"

    private init() {
        loadStations()
        loadUserStations()
        loadFavorites()
        // Favorites saved against the old bundled stations point at nothing now.
        let live = Set(userStations.map(\.id))
        if !favorites.isSubset(of: live) {
            favorites.formIntersection(live)
            saveFavorites()
        }
    }

    var groupedByCategory: [RadioCategory: [RadioStation]] {
        Dictionary(grouping: stations.filter { $0.streamType != .aggregator },
                   by: { $0.category })
    }

    var sortedCategories: [RadioCategory] {
        groupedByCategory.keys.sorted { $0.displayName < $1.displayName }
    }

    var favoriteStations: [RadioStation] {
        stations.filter { favorites.contains($0.id) }
    }

    /// Every station the user has added (the app bundles none).
    var allStations: [RadioStation] {
        stations.filter { $0.streamType != .aggregator }
    }

    private static let distanceFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    func formattedDistance(for station: RadioStation, fromLat lat: Double, lon: Double) -> String? {
        guard station.hasValidCoordinates, lat != 0 || lon != 0 else { return nil }
        let km = station.distance(fromLat: lat, lon: lon)
        if km < 1000 {
            return "\(Int(km)) km"
        } else {
            return (Self.distanceFormatter.string(from: NSNumber(value: km)) ?? "\(Int(km))") + " km"
        }
    }

    // MARK: - Cloud sync (user stations)

    /// Upsert a station synced from another device, matching on stream URL
    /// (station UUIDs differ across devices). Does not post change
    /// notifications, so applied remote changes don't echo back to the cloud.
    func applyRemoteUserStation(_ station: RadioStation) {
        var incoming = station
        incoming.isUserAdded = true
        if let index = userStations.firstIndex(where: { $0.streamURL == station.streamURL }) {
            // Keep the local UUID; favorites reference it.
            incoming = RadioStation(
                id: userStations[index].id, name: station.name, category: station.category,
                genre: station.genre, location: station.location, country: station.country,
                latitude: station.latitude, longitude: station.longitude,
                streamURL: station.streamURL, website: station.website,
                streamType: station.streamType, bitrate: station.bitrate, codec: station.codec,
                description: station.description, notes: station.notes, isUserAdded: true
            )
            guard userStations[index] != incoming else { return }
            userStations[index] = incoming
        } else {
            userStations.append(incoming)
        }
        saveUserStations()
        rebuildStations()
    }

    /// Remove a station deleted on another device, matched by stream URL.
    func applyRemoteUserStationRemoval(streamURL: URL) {
        guard let index = userStations.firstIndex(where: { $0.streamURL == streamURL }) else { return }
        let station = userStations[index]
        userStations.remove(at: index)
        favorites.remove(station.id)
        saveFavorites()
        saveUserStations()
        rebuildStations()
    }

    // MARK: - Favorites

    func toggleFavorite(_ station: RadioStation) {
        if favorites.contains(station.id) {
            favorites.remove(station.id)
        } else {
            favorites.insert(station.id)
        }
        saveFavorites()
    }

    func isFavorite(_ station: RadioStation) -> Bool {
        favorites.contains(station.id)
    }

    // MARK: - Data Loading

    /// The app bundles no stations; `stations` is just the user's own list.
    /// Kept as an entry point for callers that want it populated.
    func loadStations() {
        stations = userStations
    }

    private func loadFavorites() {
        if let data = UserDefaults.standard.data(forKey: favoritesKey),
           let ids = try? JSONDecoder().decode(Set<UUID>.self, from: data) {
            favorites = ids
        }
    }

    private func saveFavorites() {
        if let data = try? JSONEncoder().encode(favorites) {
            UserDefaults.standard.set(data, forKey: favoritesKey)
        }
    }

    // MARK: - User-added stations

    /// Add a new user station. Returns the created station so callers can
    /// immediately navigate to it / play it if they want.
    @discardableResult
    func addUserStation(
        name: String,
        streamURL: URL,
        category: RadioCategory,
        website: URL? = nil,
        description: String = ""
    ) -> RadioStation {
        let station = RadioStation(
            id: UUID(),
            name: name,
            category: category,
            genre: category.displayName,
            location: "",
            country: "",
            latitude: 0,
            longitude: 0,
            streamURL: streamURL,
            website: website,
            streamType: .liveStream,
            bitrate: 128,
            codec: "",
            description: description,
            notes: nil,
            isUserAdded: true
        )
        userStations.append(station)
        saveUserStations()
        rebuildStations()
        NotificationCenter.default.post(name: .userRadioStationChanged, object: station)
        return station
    }

    /// Update an existing user station in place. No-op for bundled stations.
    func updateUserStation(_ station: RadioStation) {
        guard let index = userStations.firstIndex(where: { $0.id == station.id }) else { return }
        let previous = userStations[index]
        var updated = station
        updated.isUserAdded = true  // enforce — defends against external edits
        userStations[index] = updated
        saveUserStations()
        rebuildStations()
        // Cloud record identity is keyed by streamURL, so a URL edit is a
        // new record; without the paired removal the old record survives
        // and the station duplicates on every other device.
        if previous.streamURL != updated.streamURL {
            NotificationCenter.default.post(name: .userRadioStationRemoved, object: previous)
        }
        NotificationCenter.default.post(name: .userRadioStationChanged, object: updated)
        // If the edited station is the one loaded, restart playback from the
        // new URL — the row's play/pause toggle would otherwise keep
        // resuming the old, possibly dead, stream item.
        if RadioPlayer.shared.currentStation?.id == updated.id {
            RadioPlayer.shared.play(updated)
        }
    }

    /// Remove a user station and tidy up references (favorites, current playback).
    func removeUserStation(_ station: RadioStation) {
        guard let index = userStations.firstIndex(where: { $0.id == station.id }) else { return }
        userStations.remove(at: index)
        NotificationCenter.default.post(name: .userRadioStationRemoved, object: station)
        if favorites.contains(station.id) {
            favorites.remove(station.id)
            saveFavorites()
        }
        saveUserStations()
        rebuildStations()
    }

    private func rebuildStations() {
        stations = userStations
    }

    private func loadUserStations() {
        guard let data = UserDefaults.standard.data(forKey: userStationsKey),
              let decoded = try? JSONDecoder().decode([RadioStation].self, from: data) else {
            return
        }
        // Force the flag on for everything we load from this key — defensive in
        // case earlier data didn't include it.
        userStations = decoded.map { station in
            var copy = station
            copy.isUserAdded = true
            return copy
        }
        rebuildStations()
    }

    private func saveUserStations() {
        if let data = try? JSONEncoder().encode(userStations) {
            UserDefaults.standard.set(data, forKey: userStationsKey)
        }
    }
}
