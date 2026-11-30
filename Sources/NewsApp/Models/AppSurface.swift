import Foundation

/// The app's three surfaces, in pill order. One library, three lenses.
enum AppSurface: String, CaseIterable, Identifiable {
    case today
    case feeds
    case search

    var id: String { rawValue }

    var label: String {
        switch self {
        case .today: return "Today"
        case .feeds: return "Feeds"
        case .search: return "Search"
        }
    }

    var symbol: String {
        switch self {
        case .today: return "sun.max"
        case .feeds: return "square.stack"
        case .search: return "magnifyingglass"
        }
    }
}

