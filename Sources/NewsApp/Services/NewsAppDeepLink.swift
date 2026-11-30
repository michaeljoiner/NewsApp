import Foundation
import SwiftUI

/// The `newsapp://` URL grammar — the one route widgets, App Intents,
/// Control Center, and the share extension all funnel through:
///
///   newsapp://surface/today|feeds|search      switch tabs
///   newsapp://article/<uuid>                  open a story in the reader
///   newsapp://topic/<uuid>                    open a topic's list
///   newsapp://save?url=<escaped>&title=<t>    save a link
enum NewsAppDeepLink {
    case surface(AppSurface)
    case article(UUID)
    case topic(UUID)
    case feed(UUID)
    case feedURL(URL)
    case save(URL, title: String?)

    init?(url: URL) {
        guard url.scheme == "newsapp" else { return nil }
        let host = url.host ?? ""
        let path = url.pathComponents.filter { $0 != "/" }
        switch host {
        case "surface":
            guard let raw = path.first, let surface = AppSurface(rawValue: raw) else { return nil }
            self = .surface(surface)
        case "article":
            guard let raw = path.first, let id = UUID(uuidString: raw) else { return nil }
            self = .article(id)
        case "feed-url":
            guard let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value,
                  let feedURL = URL(string: raw), ["http", "https"].contains(feedURL.scheme?.lowercased() ?? ""), feedURL.host != nil else { return nil }
            self = .feedURL(feedURL)
        case "feed":
            guard let raw = path.first, let id = UUID(uuidString: raw) else { return nil }
            self = .feed(id)
        case "topic":
            guard let raw = path.first, let id = UUID(uuidString: raw) else { return nil }
            self = .topic(id)
        case "save":
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            guard let target = components?.queryItems?.first(where: { $0.name == "url" })?.value,
                  let targetURL = URL(string: target),
                  (targetURL.scheme == "https" || targetURL.scheme == "http"), targetURL.host?.isEmpty == false else { return nil }
            let title = components?.queryItems?.first(where: { $0.name == "title" })?.value
            self = .save(targetURL, title: title)
        default:
            return nil
        }
    }
}

/// Retain routes through onboarding, disk loading, and lazy tab creation.
/// One-shot notifications could arrive before the destination was listening.
@MainActor
final class DeepLinkRouter: ObservableObject {
    static let shared = DeepLinkRouter()
    @Published var pendingURL: URL?
    @Published var articleID: UUID?
    @Published var topicID: UUID?
    @Published var feedID: UUID?
    @Published var feedURLString: String?
}

