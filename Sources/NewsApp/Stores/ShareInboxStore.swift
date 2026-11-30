import Foundation
import Combine

@MainActor
final class ShareInboxStore: ObservableObject {
    struct Item: Identifiable {
        let file: URL
        let action: PendingShareAction?
        let failure: String?
        var id: String { file.lastPathComponent }
        var title: String { action?.title ?? action?.url.host ?? "Shared link" }
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var isProcessing = false
    @Published var errorMessage: String?
    /// Successful actions leave the queue immediately, so name their final
    /// destination before the now-empty Shared Links screen can look like a loss.
    @Published var completionMessage: String?
    private let container: URL?

    init(container: URL? = AppGroupStorage.containerURL) { self.container = container }

    func reload() {
        guard let container else { return }
        let queue = ShareActionQueue(container: container)
        do {
            items = try queue.pendingFiles().map { file in
                Item(file: file, action: try? queue.read(file), failure: queue.failure(for: file))
            }.sorted { ($0.action?.queuedAt ?? .distantPast) < ($1.action?.queuedAt ?? .distantPast) }
        } catch { errorMessage = "Shared links couldn't be loaded. \(error.localizedDescription)" }
    }

    func process(store: FeedStore, retry item: Item? = nil) async {
        guard !isProcessing, let container else { return }
        isProcessing = true
        defer { isProcessing = false; reload() }
        reload()
        let pending = item.map { [$0] } ?? items.filter { $0.failure == nil }
        guard !pending.isEmpty else { return }
        let queue = ShareActionQueue(container: container)
        var savedCount = 0
        var subscriptionCount = 0
        await store.loadArticlesIfNeeded()
        for entry in pending {
            guard !Task.isCancelled else { return }
            do {
                let action = try queue.read(entry.file)
                guard let scheme = action.url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      action.url.host?.isEmpty == false else { throw URLError(.badURL) }
                switch action.kind {
                case .save:
                    store.saveLink(action.url, title: action.title)
                    savedCount += 1
                case .subscribe:
                    _ = try await store.addFeed(from: action.url.absoluteString, category: nil).get()
                    subscriptionCount += 1
                }
                guard await store.flushPendingPersistenceAsync() else { throw LibraryPersistenceError.writeFailed }
                try queue.acknowledge(entry.file)
            } catch {
                queue.recordFailure(error.localizedDescription, for: entry.file)
                errorMessage = "A shared link couldn't be added. Open Shared Links in Settings to retry or discard it. \(error.localizedDescription)"
            }
        }
        if errorMessage == nil {
            if savedCount > 0, subscriptionCount > 0 {
                completionMessage = "Saved links are in Bookmarks. New subscriptions are in Feeds."
            } else if savedCount > 0 {
                completionMessage = savedCount == 1
                    ? "Link saved to Bookmarks."
                    : "\(savedCount) links saved to Bookmarks."
            } else if subscriptionCount > 0 {
                completionMessage = subscriptionCount == 1
                    ? "Subscription added to Feeds."
                    : "\(subscriptionCount) subscriptions added to Feeds."
            }
        }
    }

    func discard(_ item: Item) {
        guard let container, !isProcessing else { return }
        do {
            try ShareActionQueue(container: container).acknowledge(item.file)
            reload()
        } catch { errorMessage = error.localizedDescription }
    }
}
