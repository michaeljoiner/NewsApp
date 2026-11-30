import Foundation
import WidgetKit

@MainActor
enum WidgetSnapshotWriter {
    private static let queue = DispatchQueue(label: "newsapp.widget-snapshot", qos: .utility)
    static let lastOpenedArticleKey = "lastOpenedArticleID"
    /// Encoded content (generatedAt zeroed) of the last snapshot written.
    /// WidgetKit reloads count against a daily budget, and this runs after
    /// every refresh flush and read-state change; identical content skips
    /// both the write and the reload.
    private static var lastWrittenSignature: Data?

    static func signature(of snapshot: WidgetSnapshot) -> Data? {
        var normalized = snapshot
        normalized.generatedAt = Date(timeIntervalSince1970: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(normalized)
    }

    /// Compose and write the snapshot, then ask WidgetKit to re-render.
    /// Cheap: reads the store's cached sorted list, writes a few KB.
    static func write(store: FeedStore) async {
        let all = store.sortedArticles(for: .list(FeedStore.allFeedsID))
        let unreadFirst = all.lazy.filter { !$0.isRead }.prefix(8)
        let source = unreadFirst.isEmpty ? Array(all.prefix(8)) : Array(unreadFirst)
        let headlines = source.map {
            WidgetSnapshot.Headline(id: $0.id, title: $0.title, feedName: store.feedName(for: $0.feedID))
        }

        var continueReading: WidgetSnapshot.Headline?
        if let raw = UserDefaults.standard.string(forKey: lastOpenedArticleKey),
           let id = UUID(uuidString: raw),
           let article = store.article(for: id) {
            continueReading = WidgetSnapshot.Headline(
                id: article.id, title: article.title, feedName: store.feedName(for: article.feedID)
            )
        }

        let snapshot = WidgetSnapshot(
            generatedAt: Date(),
            unreadCount: store.listBadgeCount(for: FeedStore.unreadID, mode: .unread),
            headlines: headlines,
            continueReading: continueReading
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        let signature = signature(of: snapshot)
        if let signature, signature == lastWrittenSignature { return }
        // Enqueue before yielding, preserving snapshot order. Shared-container
        // authorization and atomic replacement must never block the UI thread.
        let failure: String? = await withCheckedContinuation { continuation in
            queue.async {
                guard let url = AppGroupStorage.widgetSnapshotURL else {
                    continuation.resume(returning: "Shared storage unavailable")
                    return
                }
                do {
                    try data.write(to: url, options: [.atomic])
                    WidgetCenter.shared.reloadAllTimelines()
                    continuation.resume(returning: nil)
                } catch { continuation.resume(returning: error.localizedDescription) }
            }
        }
        if let failure {
            AppLogger.shared.error("Widget snapshot write failed: \(failure)")
        } else {
            lastWrittenSignature = signature
        }
    }
}
