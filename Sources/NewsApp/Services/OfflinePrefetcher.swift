import Foundation
import Network
import SwiftSoup

/// Downloads story text (and hero images) ahead of reading, so the library
/// works without a connection. Runs after each completed refresh pass and
/// from the iOS processing task: recent unread stories from offline-enabled
/// feeds get their extraction persisted into the content store and their
/// hero image warmed into the URL cache.
///
/// The whole pass — not each request — is gated on the network: when
/// "Download over cellular" is off and the current path is expensive
/// (cellular or a personal hotspot), the pass simply doesn't run. That is
/// an honest contract; per-request cellular flags can't reach the shared
/// extraction pipeline anyway.
@MainActor
final class OfflinePrefetcher {
    static let shared = OfflinePrefetcher()

    weak var feedStore: FeedStore?

    /// Concurrent extractions. Matches the prewarm pool's restraint — the
    /// point is downloading quietly, not saturating the network.
    private static let concurrency = 2

    static let enabledKey = "offlineDownloadEnabled"
    static let imagesKey = "offlineDownloadImages"
    static let cellularKey = "offlineUseCellular"
    static let storyLimitKey = "offlineStoryLimit"

    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }

    var downloadsImages: Bool {
        get { UserDefaults.standard.object(forKey: Self.imagesKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.imagesKey) }
    }

    var allowsCellular: Bool {
        get { UserDefaults.standard.object(forKey: Self.cellularKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: Self.cellularKey) }
    }

    var storyLimit: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: Self.storyLimitKey)
            return [50, 150, 300].contains(stored) ? stored : 150
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.storyLimitKey) }
    }

    private var running = false
    /// The in-flight pass, so a background task can wait for it inside its
    /// own budget instead of being suspended mid-download.
    private var currentPass: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var currentPathIsExpensive = false
    private let logger = AppLogger.shared

    private init() {}

    /// Start watching the network path. Called once at launch by whichever
    /// app root wires the store.
    func activate() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive
            Task { @MainActor [weak self] in
                self?.currentPathIsExpensive = expensive
            }
        }
        monitor.start(queue: DispatchQueue(label: "newsapp.offline.pathmonitor"))
        self.monitor = monitor
    }

    /// Run one prefetch pass if policy allows. Safe to call often — a pass
    /// already in flight, a disabled toggle, or a cellular gate all no-op.
    func kickoff(reason: String) {
        guard isEnabled, !running, let store = feedStore else { return }
        if currentPathIsExpensive && !allowsCellular {
            logger.log("Offline prefetch skipped (\(reason)): expensive path, cellular off")
            return
        }

        // Plan on the main actor from live state; work happens off it.
        let offlineFeedIDs = Set(
            store.feeds
                .filter { $0.isEnabled && store.feedOptions(for: $0).offlineEnabled }
                .map(\.id)
        )
        guard !offlineFeedIDs.isEmpty else { return }
        let muted = store.mutedArticleIDs
        let candidates = Array(
            store.sortedArticles(for: .list(FeedStore.unreadID))
                .lazy
                .filter { offlineFeedIDs.contains($0.feedID) && !muted.contains($0.id) }
                .prefix(storyLimit)
        )
        let candidateIDs = candidates.map(\.id)
        guard !candidateIDs.isEmpty else { return }

        running = true
        logger.log("Offline prefetch start (\(reason)) stories=\(candidateIDs.count)")
        currentPass = Task { [weak self, weak store] in
            defer { Task { @MainActor [weak self] in self?.running = false } }
            // Story text first — it is what makes offline reading work at
            // all. ensureContent persists extraction into the content store.
            await withTaskGroup(of: Void.self) { group in
                var iterator = candidateIDs.makeIterator()
                var started = 0
                while started < Self.concurrency, let id = iterator.next() {
                    started += 1
                    group.addTask(priority: .utility) { [weak store] in
                        await store?.ensureFullContent(for: id, hydrationPriority: .background)
                    }
                }
                while await group.next() != nil {
                    if Task.isCancelled { break }
                    if let id = iterator.next() {
                        group.addTask(priority: .utility) { [weak store] in
                            await store?.ensureFullContent(for: id, hydrationPriority: .background)
                        }
                    }
                }
            }
            // Resolve images *after* extraction: that is when og:image and
            // the cleaned reader body become known. Before, artless feed
            // entries produced an empty image plan even though extraction
            // discovered a full hero seconds later.
            if self?.downloadsImages == true, let store {
                var imageURLs = Set<URL>()
                var markup: [(String, URL?)] = []
                for id in candidateIDs {
                    if let article = store.article(for: id) {
                        if let imageURL = article.imageURL { imageURLs.insert(imageURL) }
                        if let content = await store.articleContent(for: id) {
                            if let html = content.readerHTML ?? content.contentHTML {
                                markup.append((html, article.link))
                            }
                        }
                    }
                }
                let embedded = await Task.detached(priority: .utility) {
                    markup.flatMap { Self.imageURLs(in: $0.0, baseURL: $0.1) }
                }.value
                imageURLs.formUnion(embedded)
                self?.logger.log("Offline image plan count=\(imageURLs.count)")
                await Self.cacheImages(Array(imageURLs))
            }
            await MainActor.run { [weak self] in
                self?.logger.log("Offline prefetch done")
            }
        }
    }

    /// Wait for the in-flight pass, up to a budget. The background
    /// processing task calls this so downloads finish inside its grant
    /// instead of dying with the suspension.
    ///
    /// Polls the running flag instead of racing the pass Task against a
    /// sleep in a task group: a group's scope waits for ALL of its children,
    /// and a child stuck in `await pass.value` ignores `cancelAll()`
    /// (awaiting an unstructured Task's value never returns early on
    /// cancellation) — so the sleep "winning" changed nothing and the budget
    /// silently ran to the full pass length, which is how a refresh wake
    /// ends: expired, reported failed, and deprioritized by the scheduler.
    func awaitCurrentPass(upTo seconds: TimeInterval) async {
        let deadline = Date(timeIntervalSinceNow: max(0, seconds))
        while running, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Bytes the image caches currently hold on disk, for the settings readout.
    nonisolated static var imageCacheBytes: Int {
        URLCache.shared.currentDiskUsage + OfflineImageStore.diskUsage
    }

    nonisolated private static func imageURLs(in html: String, baseURL: URL?) -> [URL] {
        SwiftSoupSafety.withParsedDocument("<body>\(html)</body>") { document in
            guard let body = document.body() else { return [] }
            var result: [URL] = []
            for image in try body.select("img").array() {
                let raw = ["src", "data-src", "data-lazy-src"]
                    .compactMap { try? image.attr($0) }
                    .first { !$0.isEmpty }
                if let raw, let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
                   url.scheme == "http" || url.scheme == "https" {
                    result.append(url)
                }
            }
            return result
        } ?? []
    }

    nonisolated private static func cacheImages(_ urls: [URL]) async {
        await withTaskGroup(of: Void.self) { group in
            var iterator = urls.makeIterator()
            var started = 0
            while started < 4, let url = iterator.next() {
                started += 1
                group.addTask(priority: .utility) { await cacheImage(url) }
            }
            while await group.next() != nil {
                if Task.isCancelled { break }
                if let url = iterator.next() {
                    group.addTask(priority: .utility) { await cacheImage(url) }
                }
            }
        }
    }

    nonisolated private static func cacheImage(_ url: URL) async {
        _ = await OfflineImageStore.cache(url)
    }
}
