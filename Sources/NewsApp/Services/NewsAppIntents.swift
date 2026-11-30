import AppIntents
import Foundation

/// The App Intents core: one small set of intents that powers Siri,
/// Shortcuts, Spotlight, widget taps, and the Control Center control.
/// Navigation intents funnel through the `newsapp://` deep-link grammar;
/// data intents reach the live store through the same wiring the
/// background tasks use (stores are built in App.init, so a background
/// intent invocation finds them ready).

@MainActor
private func liveFeedStore() async -> FeedStore? {
    guard let store = LibraryIntentContext.feedStore else { return nil }
    // Background invocation can land before any scene evaluated; the
    // cached library must be resident before touching feeds/articles.
    await store.loadArticlesIfNeeded()
    return store
}

// MARK: - Open a surface

enum SurfaceAppEnum: String, AppEnum {
    case today
    case feeds
    case search

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Page")
    static let caseDisplayRepresentations: [SurfaceAppEnum: DisplayRepresentation] = [
        .today: "Today",
        .feeds: "Feeds",
        .search: "Search",
    ]
}

@available(macOS 15.0, *)
struct OpenSurfaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Page"
    static let description = IntentDescription("Opens the Today front page, the Feeds tab, or Search.")
    static let openAppWhenRun = true

    @Parameter(title: "Page", default: .today)
    var surface: SurfaceAppEnum

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "newsapp://surface/\(surface.rawValue)")!))
    }
}

// MARK: - Open a topic

struct TopicAppEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Topic")
    static let defaultQuery = TopicAppEntityQuery()

    var id: UUID
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

struct TopicAppEntityQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [TopicAppEntity] {
        guard let store = await liveFeedStore() else { return [] }
        return store.topics
            .filter { identifiers.contains($0.id) }
            .map { TopicAppEntity(id: $0.id, name: $0.name) }
    }

    @MainActor
    func suggestedEntities() async throws -> [TopicAppEntity] {
        guard let store = await liveFeedStore() else { return [] }
        return store.topics.map { TopicAppEntity(id: $0.id, name: $0.name) }
    }
}

@available(macOS 15.0, *)
struct OpenTopicIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Topic"
    static let description = IntentDescription("Opens one of your saved topics.")
    static let openAppWhenRun = true

    @Parameter(title: "Topic")
    var topic: TopicAppEntity

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "newsapp://topic/\(topic.id.uuidString)")!))
    }
}

// MARK: - Save a link

struct SaveLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Link"
    static let description = IntentDescription("Saves a link to Bookmarks. It syncs to your other devices and downloads for offline reading.")

    @Parameter(title: "URL")
    var url: URL

    @Parameter(title: "Title")
    var title: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard (url.scheme == "https" || url.scheme == "http"), url.host?.isEmpty == false else {
            return .result(dialog: "Only web links can be saved.")
        }
        guard let store = await liveFeedStore() else {
            return .result(dialog: "News App isn't ready yet — open it once and try again.")
        }
        store.saveLink(url, title: title)
        guard await store.flushPendingPersistenceAsync() else { throw LibraryPersistenceError.writeFailed }
        await WidgetSnapshotWriter.write(store: store)
        return .result(dialog: "Saved.")
    }
}

// MARK: - Mark everything read

struct MarkAllReadIntent: AppIntent {
    static let title: LocalizedStringResource = "Mark All as Read"
    static let description = IntentDescription("Marks every unread story read.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let store = await liveFeedStore() else {
            return .result(dialog: "News App isn't ready yet — open it once and try again.")
        }
        let count = store.listBadgeCount(for: FeedStore.unreadID, mode: .unread)
        store.markAllAsRead(for: .list(FeedStore.unreadID))
        guard await store.flushPendingPersistenceAsync() else { throw LibraryPersistenceError.writeFailed }
        await WidgetSnapshotWriter.write(store: store)
        return .result(dialog: count == 0 ? "Nothing unread." : "Marked \(count) stories read.")
    }
}

// MARK: - Radio

struct PlayRadioIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Radio"
    static let description = IntentDescription("Starts the radio: your first favorite station, or the first station you added.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let radioStore = RadioStore.shared
        if radioStore.stations.isEmpty { radioStore.loadStations() }
        let station = radioStore.favoriteStations.first
            ?? radioStore.stations.first { $0.category != .aggregator }
        guard let station else {
            return .result(dialog: "No stations available.")
        }
        RadioPlayer.shared.play(station)
        return .result(dialog: "Playing \(station.name).")
    }
}

// MARK: - App Shortcuts (Siri phrases, Spotlight)

@available(macOS 15.0, *)
struct NewsAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenSurfaceIntent(),
            phrases: [
                "Open my front page in \(.applicationName)",
                "Show me \(.applicationName)",
            ],
            shortTitle: "Open Page",
            systemImageName: "newspaper"
        )
        AppShortcut(
            intent: SaveLinkIntent(),
            phrases: ["Save a link to \(.applicationName)"],
            shortTitle: "Save Link",
            systemImageName: "bookmark"
        )
        AppShortcut(
            intent: MarkAllReadIntent(),
            phrases: ["Mark everything read in \(.applicationName)"],
            shortTitle: "Mark All Read",
            systemImageName: "checkmark.circle"
        )
        AppShortcut(
            intent: PlayRadioIntent(),
            phrases: ["Play the radio in \(.applicationName)"],
            shortTitle: "Play Radio",
            systemImageName: "dot.radiowaves.left.and.right"
        )
    }
}

@MainActor
enum LibraryIntentContext {
    static weak var feedStore: FeedStore?
}
