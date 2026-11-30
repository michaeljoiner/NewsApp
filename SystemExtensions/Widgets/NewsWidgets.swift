import AppIntents
import SwiftUI
import WidgetKit

@main
struct NewsWidgetsBundle: WidgetBundle {
    var body: some Widget {
        TodayHeadlinesWidget()
        UnreadCountWidget()
        ContinueReadingWidget()
        #if os(iOS)
        OpenTodayControl()
        #endif
    }
}

// MARK: - Timeline plumbing (one snapshot entry, refreshed by the app)

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        completion(SnapshotEntry(date: Date(), snapshot: context.isPreview ? .placeholder : (WidgetSnapshot.load() ?? .empty)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let entry = SnapshotEntry(date: Date(), snapshot: WidgetSnapshot.load() ?? .empty)
        // The app rewrites the snapshot (and reloads timelines) on every
        // backgrounding and refresh; the hourly policy is just a backstop.
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(3600))))
    }
}

// MARK: - Today headlines

struct TodayHeadlinesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TodayHeadlines", provider: SnapshotProvider()) { entry in
            TodayHeadlinesView(snapshot: entry.snapshot)
                .containerBackground(for: .widget) { WidgetPaper() }
        }
        .configurationDisplayName("Front Page")
        .description("The top of your Today page.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct TodayHeadlinesView: View {
    let snapshot: WidgetSnapshot
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme

    private var accent: Color { scheme == .dark ? WidgetInk.oxbloodDark : WidgetInk.oxblood }

    private var visible: [WidgetSnapshot.Headline] {
        switch family {
        case .systemLarge: return Array(snapshot.headlines.prefix(5))
        case .systemMedium: return Array(snapshot.headlines.prefix(2))
        default: return Array(snapshot.headlines.prefix(1))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                WidgetMetaCaps(text: "Today", color: accent)
                Spacer()
                if snapshot.unreadCount > 0 {
                    WidgetMetaCaps(text: "\(snapshot.unreadCount) unread")
                }
            }
            Rectangle().fill(.primary.opacity(0.7)).frame(height: 1.5)
            if visible.isEmpty {
                Spacer()
                Text("No stories yet — open the app to refresh.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, headline in
                    if index > 0 { Divider() }
                    Link(destination: URL(string: "newsapp://article/\(headline.id.uuidString)")!) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(headline.title)
                                .font(.system(size: family == .systemSmall ? 14 : 13, weight: .semibold, design: .serif))
                                .lineLimit(family == .systemSmall ? 4 : 2)
                                .foregroundStyle(.primary)
                            if let feedName = headline.feedName {
                                WidgetMetaCaps(text: feedName)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .widgetURL(family == .systemSmall && visible.first != nil
            ? URL(string: "newsapp://article/\(visible[0].id.uuidString)")
            : URL(string: "newsapp://surface/today"))
    }
}

// MARK: - Unread count

struct UnreadCountWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "UnreadCount", provider: SnapshotProvider()) { entry in
            UnreadCountView(snapshot: entry.snapshot)
                .containerBackground(for: .widget) { WidgetPaper() }
        }
        .configurationDisplayName("Unread")
        .description("How many stories are waiting.")
        #if os(iOS)
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular])
        #else
        .supportedFamilies([.systemSmall])
        #endif
    }
}

struct UnreadCountView: View {
    let snapshot: WidgetSnapshot
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme

    private var accent: Color { scheme == .dark ? WidgetInk.oxbloodDark : WidgetInk.oxblood }

    var body: some View {
        Group {
            switch family {
            #if os(iOS)
            case .accessoryCircular:
                VStack(spacing: 0) {
                    Text("\(snapshot.unreadCount)")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .minimumScaleFactor(0.5)
                    Text("unread")
                        .font(.system(size: 9))
                }
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(snapshot.unreadCount) unread")
                        .font(.headline)
                    if let top = snapshot.headlines.first {
                        Text(top.title)
                            .font(.caption)
                            .lineLimit(2)
                    }
                }
            #endif
            default:
                VStack(alignment: .leading, spacing: 4) {
                    WidgetMetaCaps(text: "Unread", color: accent)
                    Spacer()
                    Text("\(snapshot.unreadCount)")
                        .font(.system(size: 44, weight: .bold, design: .serif))
                        .minimumScaleFactor(0.5)
                        .foregroundStyle(.primary)
                    Text(snapshot.unreadCount == 1 ? "story waiting" : "stories waiting")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .widgetURL(URL(string: "newsapp://surface/feeds"))
    }
}

// MARK: - Continue reading

struct ContinueReadingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ContinueReading", provider: SnapshotProvider()) { entry in
            ContinueReadingView(snapshot: entry.snapshot)
                .containerBackground(for: .widget) { WidgetPaper() }
        }
        .configurationDisplayName("Continue Reading")
        .description("Jump back into the last story you opened.")
        #if os(iOS)
        .supportedFamilies([.systemSmall, .accessoryRectangular])
        #else
        .supportedFamilies([.systemSmall])
        #endif
    }
}

struct ContinueReadingView: View {
    let snapshot: WidgetSnapshot
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme

    private var accent: Color { scheme == .dark ? WidgetInk.oxbloodDark : WidgetInk.oxblood }

    private var compact: Bool {
        #if os(iOS)
        family == .accessoryRectangular
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            if let article = snapshot.continueReading {
                VStack(alignment: .leading, spacing: 4) {
                    WidgetMetaCaps(text: "Continue Reading", color: accent)
                    Text(article.title)
                        .font(.system(size: compact ? 13 : 14, weight: .semibold, design: .serif))
                        .lineLimit(compact ? 2 : 4)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                    if let feedName = article.feedName {
                        WidgetMetaCaps(text: feedName)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .widgetURL(URL(string: "newsapp://article/\(article.id.uuidString)"))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    WidgetMetaCaps(text: "Continue Reading", color: accent)
                    Spacer()
                    Text("Open a story and it waits here.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .widgetURL(URL(string: "newsapp://surface/today"))
            }
        }
    }
}

 #if os(iOS)
// MARK: - Control Center

/// Self-contained open intent: Control Center runs it in the extension
/// process, so it can't share the app target's intent types.
struct OpenTodayControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Front Page"
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "newsapp://surface/today")!))
    }
}

struct OpenTodayControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "OpenToday") {
            ControlWidgetButton(action: OpenTodayControlIntent()) {
                Label("Front Page", systemImage: "newspaper")
            }
        }
        .displayName("Front Page")
        .description("Open the Today page.")
    }
}

#endif
