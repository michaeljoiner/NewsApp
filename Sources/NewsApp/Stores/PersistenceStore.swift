import Foundation

struct CacheStorageUsage: Equatable {
    var articleBytes: Int64
    var networkCacheBytes: Int64

    static let empty = CacheStorageUsage(articleBytes: 0, networkCacheBytes: 0)

    var totalBytes: Int64 {
        articleBytes + networkCacheBytes
    }
}

/// Persisted topic-match results so a fresh launch can show topic contents
/// immediately instead of blanking while the full keyword scan reruns.
/// `fingerprint` ties the snapshot to the exact topics (keywords + scope)
/// that produced it; any mismatch discards the file.
struct TopicMatchSnapshot: Codable {
    var fingerprint: String
    var evaluatedArticleIDs: [UUID]
    var matchesByTopic: [UUID: [UUID]]
}

/// What a full article load produced: the slim models, plus any body payloads
/// that pre-offload archives still carried inline. The caller owns moving
/// those payloads into the content store and re-persisting slim shards.
struct ArticleLoadResult: Sendable {
    var articles: [Article]
    var legacyContent: [UUID: ArticleContent]
    /// True when a shard (or an existing monolith) was present but failed to
    /// read or decode. Destructive maintenance keyed off "what loaded is the
    /// whole corpus" — the content orphan sweep above all — must skip that
    /// launch: the missing articles still exist, we just couldn't read them.
    var hadLoadFailures: Bool
}

struct PersistenceStore: Sendable {
    private let metadataWrites = PendingMetadataWrites()
    private let directoryURL: URL
    private let feedsURL: URL
    private let articlesURL: URL
    private let articlesDirectoryURL: URL
    /// ArticleContentStore's directory. Owned by the store; known here only so
    /// the storage readout counts offloaded bodies as article cache.
    private let contentDirectoryURL: URL
    private let listsURL: URL
    private let topicsURL: URL
    private let topicMatchesURL: URL
    private let accountsURL: URL
    private let syncQueueURL: URL
    private let syncCursorsURL: URL
    private let pendingRemoteStatesURL: URL
    private let prunedReadRefsURL: URL
    private let filterRulesURL: URL
    private let feedOptionsURL: URL
    private let ruleActionLedgerURL: URL

    init(baseURL: URL? = nil) {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        directoryURL = baseURL ?? applicationSupport.appendingPathComponent("NewsApp", isDirectory: true)
        feedsURL = directoryURL.appendingPathComponent("feeds.json")
        articlesURL = directoryURL.appendingPathComponent("articles.json")
        articlesDirectoryURL = directoryURL.appendingPathComponent("articles", isDirectory: true)
        contentDirectoryURL = directoryURL.appendingPathComponent("content", isDirectory: true)
        listsURL = directoryURL.appendingPathComponent("lists.json")
        topicsURL = directoryURL.appendingPathComponent("topics.json")
        topicMatchesURL = directoryURL.appendingPathComponent("topic_matches.json")
        accountsURL = directoryURL.appendingPathComponent("accounts.json")
        syncQueueURL = directoryURL.appendingPathComponent("sync_queue.json")
        syncCursorsURL = directoryURL.appendingPathComponent("sync_cursors.json")
        pendingRemoteStatesURL = directoryURL.appendingPathComponent("pending_remote_states.json")
        prunedReadRefsURL = directoryURL.appendingPathComponent("pruned_read_refs.json")
        filterRulesURL = directoryURL.appendingPathComponent("filter_rules.json")
        feedOptionsURL = directoryURL.appendingPathComponent("feed_options.json")
        ruleActionLedgerURL = directoryURL.appendingPathComponent("rule_action_ledger.json")
        createDirectoryIfNeeded()
    }

    func onMetadataWriteFailure(_ handler: @escaping @Sendable () -> Void) {
        metadataWrites.setFailureHandler(handler)
    }

    func retryMetadataWrites() -> Bool { metadataWrites.retry() }

    func loadFilterRules() -> [FilterRule]? {
        guard let data = try? Data(contentsOf: filterRulesURL) else { return nil }
        return try? JSONDecoder().decode([FilterRule].self, from: data)
    }

    @discardableResult
    func saveFilterRules(_ rules: [FilterRule]) -> Bool {
        if rules.isEmpty { return metadataWrites.write(nil, to: filterRulesURL) }
        guard let data = try? JSONEncoder().encode(rules) else { return false }
        return metadataWrites.write(data, to: filterRulesURL)
    }

    /// Per-feed options keyed by feed URL string — the identity that
    /// survives sync (feed UUIDs are per-device).
    func loadFeedOptions() -> [String: FeedStore.FeedOptions]? {
        guard let data = try? Data(contentsOf: feedOptionsURL) else { return nil }
        return try? JSONDecoder().decode([String: FeedStore.FeedOptions].self, from: data)
    }

    @discardableResult
    func saveFeedOptions(_ options: [String: FeedStore.FeedOptions]) -> Bool {
        if options.isEmpty { return metadataWrites.write(nil, to: feedOptionsURL) }
        guard let data = try? JSONEncoder().encode(options) else { return false }
        return metadataWrites.write(data, to: feedOptionsURL)
    }

    /// Articles a markRead/star rule already acted on, per rule. Persisted
    /// so a user's undo (unstar, mark unread) isn't overwritten again on
    /// the next scan of the same articles.
    func loadRuleActionLedger() -> [UUID: Set<UUID>]? {
        guard let data = try? Data(contentsOf: ruleActionLedgerURL) else { return nil }
        return try? JSONDecoder().decode([UUID: Set<UUID>].self, from: data)
    }

    @discardableResult
    func saveRuleActionLedger(_ ledger: [UUID: Set<UUID>]) -> Bool {
        if ledger.isEmpty { return metadataWrites.write(nil, to: ruleActionLedgerURL) }
        guard let data = try? JSONEncoder().encode(ledger) else { return false }
        return metadataWrites.write(data, to: ruleActionLedgerURL)
    }

    /// Remote read/star states fetched before their articles existed
    /// locally. Persisted because the CloudKit change token has already
    /// advanced past them — an app kill would drop them permanently.
    func loadPendingRemoteStates() -> [String: FeedStore.PendingRemoteState]? {
        guard let data = try? Data(contentsOf: pendingRemoteStatesURL) else { return nil }
        return try? JSONDecoder().decode([String: FeedStore.PendingRemoteState].self, from: data)
    }

    @discardableResult
    func savePendingRemoteStates(_ states: [String: FeedStore.PendingRemoteState]) -> Bool {
        if states.isEmpty { return metadataWrites.write(nil, to: pendingRemoteStatesURL) }
        guard let data = try? JSONEncoder().encode(states) else { return false }
        return metadataWrites.write(data, to: pendingRemoteStatesURL)
    }

    /// Refs of read articles removed by retention pruning, per feed. The
    /// merge consults these so a slow feed re-serving a months-old story
    /// re-adds it as read instead of resurrecting it unread (and diverging
    /// from the device that still holds the read copy).
    func loadPrunedReadRefs() -> [UUID: [String: Date]]? {
        guard let data = try? Data(contentsOf: prunedReadRefsURL) else { return nil }
        return try? JSONDecoder().decode([UUID: [String: Date]].self, from: data)
    }

    @discardableResult
    func savePrunedReadRefs(_ refs: [UUID: [String: Date]]) -> Bool {
        if refs.isEmpty { return metadataWrites.write(nil, to: prunedReadRefsURL) }
        guard let data = try? JSONEncoder().encode(refs) else { return false }
        return metadataWrites.write(data, to: prunedReadRefsURL)
    }

    func loadFeeds() -> [Feed]? {
        guard let data = try? Data(contentsOf: feedsURL) else { return nil }
        return try? JSONDecoder().decode([Feed].self, from: data)
    }

    @discardableResult
    func saveFeeds(_ feeds: [Feed]) -> Bool {
        do {
            try JSONEncoder().encode(feeds).write(to: feedsURL, options: .atomic)
            return true
        } catch { return false }
    }

    func loadArticles() async -> ArticleLoadResult? {
        // Decoding through StoredArticleRecord reads old-format archives
        // (payloads inline) and slim ones with the same pass; inline payloads
        // come back separately so the caller can migrate them.
        var recordsByID: [UUID: StoredArticleRecord] = [:]
        var hadLoadFailures = false
        if FileManager.default.fileExists(atPath: articlesURL.path) {
            if let data = try? Data(contentsOf: articlesURL),
               let legacy = try? JSONDecoder().decode([StoredArticleRecord].self, from: data) {
                for record in legacy { recordsByID[record.article.id] = record }
            } else {
                hadLoadFailures = true
            }
        }
        let shardURLs = ((try? FileManager.default.contentsOfDirectory(
            at: articlesDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []).filter { $0.pathExtension == "json" }
        if !shardURLs.isEmpty {
            // Shards are independent files, so decode them in parallel — the
            // serial loop left cached stories waiting on one core for the whole
            // multi-megabyte corpus. Shard results still override the legacy
            // monolith by stable ID, same as the serial version. Overriding
            // replaces the whole record: a slim shard copy also drops the
            // monolith's stale inline payload, so migration can't overwrite
            // newer store content with older text.
            // nil marks a shard that exists but couldn't be read or decoded —
            // distinct from an empty shard, so corruption can't masquerade as
            // an empty feed and license destructive cleanup downstream.
            // Bounded sliding window (same shape as ArticleContentStore's
            // contentTexts): one task per shard blocked the cooperative pool
            // on `Data(contentsOf:)` for every feed at once, and holding all
            // decoded parts before folding doubled peak memory. Folding as
            // results arrive keeps only the window in flight.
            let maxConcurrent = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
            var window = shardURLs.makeIterator()
            let fold = await withTaskGroup(of: [StoredArticleRecord]?.self) { group -> (byID: [UUID: StoredArticleRecord], failures: Bool) in
                var byID: [UUID: StoredArticleRecord] = [:]
                var failures = false
                var active = 0
                func startNext() {
                    guard let url = window.next() else { return }
                    active += 1
                    group.addTask {
                        guard let data = try? Data(contentsOf: url),
                              let records = try? JSONDecoder().decode([StoredArticleRecord].self, from: data)
                        else { return nil }
                        return records
                    }
                }
                for _ in 0..<min(maxConcurrent, shardURLs.count) { startNext() }
                for await part in group {
                    active -= 1
                    if let part {
                        for record in part { byID[record.article.id] = record }
                    } else {
                        failures = true
                    }
                    startNext()
                }
                return (byID, failures)
            }
            for (id, record) in fold.byID { recordsByID[id] = record }
            if fold.failures { hadLoadFailures = true }
        }
        guard !recordsByID.isEmpty else {
            return hadLoadFailures
                ? ArticleLoadResult(articles: [], legacyContent: [:], hadLoadFailures: true)
                : nil
        }
        var articles: [Article] = []
        articles.reserveCapacity(recordsByID.count)
        var legacyContent: [UUID: ArticleContent] = [:]
        for (id, record) in recordsByID {
            articles.append(record.article)
            if let content = record.legacyContent {
                legacyContent[id] = content
            }
        }
        return ArticleLoadResult(articles: articles, legacyContent: legacyContent, hadLoadFailures: hadLoadFailures)
    }

    var hasLegacyArticleStore: Bool {
        FileManager.default.fileExists(atPath: articlesURL.path)
    }

    /// Pass `pruneStaleShards: false` when this session's load saw shard
    /// failures: a shard that couldn't be read isn't represented in the
    /// in-memory corpus, so pruning "no longer present" files would delete
    /// the only copy of its articles.
    @discardableResult
    func saveArticles(_ articles: [Article], pruneStaleShards: Bool = true) -> Bool {
        ensureArticlesDirectory()
        let grouped = Dictionary(grouping: articles, by: \Article.feedID)
        var allWritesSucceeded = true
        for (feedID, feedArticles) in grouped {
            if !saveArticles(feedArticles, for: feedID) {
                allWritesSucceeded = false
            }
        }

        // Remove shards for feeds no longer present. Per-feed files turn a
        // mark-read/content update into a <=500 article encode instead of a
        // rewrite of the complete library.
        if pruneStaleShards && allWritesSucceeded {
            let liveNames = Set(grouped.keys.map { "\($0.uuidString).json" })
            if let files = try? FileManager.default.contentsOfDirectory(
                at: articlesDirectoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for file in files where file.pathExtension == "json" && !liveNames.contains(file.lastPathComponent) {
                    if !Self.removeIfPresent(file) { allWritesSucceeded = false }
                }
            }
        }
        // A successful sharded checkpoint supersedes the legacy monolith.
        // "Successful" must mean every shard actually hit the disk: on the
        // one-time migration the monolith is the only copy of the library,
        // and deleting it after silently failed writes (full disk, sandbox
        // denial) would destroy all cached articles and their read/star
        // state. A surviving monolith just retries next checkpoint.
        if !grouped.isEmpty && allWritesSucceeded {
            allWritesSucceeded = Self.removeIfPresent(articlesURL)
        }
        return allWritesSucceeded
    }

    /// Returns false when the shard could not be encoded or written; callers
    /// checkpointing the whole library use this to keep superseded copies.
    @discardableResult
    func saveArticles(_ articles: [Article], for feedID: UUID) -> Bool {
        ensureArticlesDirectory()
        let url = articleShardURL(for: feedID)
        guard !articles.isEmpty else {
            return Self.removeIfPresent(url)
        }
        guard let data = try? JSONEncoder().encode(articles) else { return false }
        do {
            try data.write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    static func removeIfPresent(_ url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return true
        } catch { return false }
    }

    func loadLists() -> [UserList]? {
        guard let data = try? Data(contentsOf: listsURL) else { return nil }
        return try? JSONDecoder().decode([UserList].self, from: data)
    }

    @discardableResult
    func saveLists(_ lists: [UserList]) -> Bool {
        guard let data = try? JSONEncoder().encode(lists) else { return false }
        return metadataWrites.write(data, to: listsURL)
    }

    func loadTopics() -> [Topic]? {
        guard let data = try? Data(contentsOf: topicsURL) else { return nil }
        return try? JSONDecoder().decode([Topic].self, from: data)
    }

    @discardableResult
    func saveTopics(_ topics: [Topic]) -> Bool {
        guard let data = try? JSONEncoder().encode(topics) else { return false }
        return metadataWrites.write(data, to: topicsURL)
    }

    // MARK: - Sync-service accounts

    /// Service accounts only; the implicit local account is synthesized by
    /// AccountsStore, never written. Secrets never pass through here — they
    /// live in the Keychain (AccountCredentialStore).
    func loadAccounts() -> [Account]? {
        guard let data = try? Data(contentsOf: accountsURL) else { return nil }
        return try? JSONDecoder().decode([Account].self, from: data)
    }

    @discardableResult
    func saveAccounts(_ accounts: [Account]) -> Bool {
        do {
            try JSONEncoder().encode(accounts).write(to: accountsURL, options: .atomic)
            return true
        } catch { return false }
    }

    /// Queued state pushes (read/star/subscription changes) that haven't
    /// reached their service yet, so a force-quit loses nothing.
    func loadSyncQueue() -> [SyncOperation]? {
        guard let data = try? Data(contentsOf: syncQueueURL) else { return nil }
        return try? JSONDecoder().decode([SyncOperation].self, from: data)
    }

    @discardableResult
    func saveSyncQueue(_ operations: [SyncOperation]) -> Bool {
        if operations.isEmpty { return metadataWrites.write(nil, to: syncQueueURL) }
        guard let data = try? JSONEncoder().encode(operations) else { return false }
        return metadataWrites.write(data, to: syncQueueURL)
    }

    /// Per-account incremental-sync cursors, keyed by account id.
    func loadSyncCursors() -> [UUID: SyncCursor]? {
        guard let data = try? Data(contentsOf: syncCursorsURL) else { return nil }
        return try? JSONDecoder().decode([UUID: SyncCursor].self, from: data)
    }

    @discardableResult
    func saveSyncCursors(_ cursors: [UUID: SyncCursor]) -> Bool {
        guard let data = try? JSONEncoder().encode(cursors) else { return false }
        return metadataWrites.write(data, to: syncCursorsURL)
    }

    func loadTopicMatches() -> TopicMatchSnapshot? {
        guard let data = try? Data(contentsOf: topicMatchesURL) else { return nil }
        return try? JSONDecoder().decode(TopicMatchSnapshot.self, from: data)
    }

    @discardableResult
    func saveTopicMatches(_ snapshot: TopicMatchSnapshot) -> Bool {
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        return metadataWrites.write(data, to: topicMatchesURL)
    }

    /// One-time safety copy of lists.json taken before custom lists are merged
    /// into categories, so the pre-merge state stays recoverable. No-op if the
    /// file is missing or a backup already exists.
    func backupListsFile() {
        let backupURL = directoryURL.appendingPathComponent("lists_premerge_backup.json")
        guard FileManager.default.fileExists(atPath: listsURL.path),
              !FileManager.default.fileExists(atPath: backupURL.path) else { return }
        try? FileManager.default.copyItem(at: listsURL, to: backupURL)
    }

    func resetCache() {
        try? FileManager.default.removeItem(at: articlesURL)
        try? FileManager.default.removeItem(at: articlesDirectoryURL)
        // Offloaded bodies go too, synchronously, so the Settings usage
        // readout taken right after a clear reports zero. The content store's
        // own deleteAll (queued by the caller) then purges its memory cache
        // and mops up anything an in-flight write recreated.
        try? FileManager.default.removeItem(at: contentDirectoryURL)
    }

    func articleCacheSizeBytes() -> Int64 {
        var total = allocatedFileSize(at: articlesURL)
        // Offloaded bodies are article cache too — without them the Settings
        // readout would have shrunk by the offloaded bytes while the disk
        // footprint didn't.
        for directory in [articlesDirectoryURL, contentDirectoryURL] {
            if let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                total += files.reduce(0) { $0 + allocatedFileSize(at: $1) }
            }
        }
        return total
    }

    private func createDirectoryIfNeeded() {
        if !FileManager.default.fileExists(atPath: directoryURL.path) {
            try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
    }

    private func ensureArticlesDirectory() {
        if !FileManager.default.fileExists(atPath: articlesDirectoryURL.path) {
            try? FileManager.default.createDirectory(at: articlesDirectoryURL, withIntermediateDirectories: true)
        }
    }

    private func articleShardURL(for feedID: UUID) -> URL {
        articlesDirectoryURL.appendingPathComponent("\(feedID.uuidString).json")
    }

    private func allocatedFileSize(at url: URL) -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        if let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]) {
            if let total = values.totalFileAllocatedSize {
                return Int64(total)
            }
            if let file = values.fileAllocatedSize {
                return Int64(file)
            }
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? NSNumber {
            return size.int64Value
        }
        return 0
    }
}

/// Small metadata files retain their latest failed write just like article
/// checkpoints. Copies of PersistenceStore share this lock-protected journal.
private final class PendingMetadataWrites: @unchecked Sendable {
    private enum Operation { case write(Data), delete }
    private let lock = NSLock()
    private var pending: [URL: Operation] = [:]
    private var failureHandler: (@Sendable () -> Void)?

    func setFailureHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock(); defer { lock.unlock() }
        failureHandler = handler
    }

    func write(_ data: Data?, to url: URL) -> Bool {
        lock.lock()
        let operation = data.map(Operation.write) ?? .delete
        let succeeded = apply(operation, to: url)
        pending[url] = succeeded ? nil : operation
        let handler = succeeded ? nil : failureHandler
        lock.unlock()
        handler?()
        return succeeded
    }

    func retry() -> Bool {
        lock.lock(); defer { lock.unlock() }
        for (url, operation) in Array(pending) where apply(operation, to: url) { pending[url] = nil }
        return pending.isEmpty
    }

    private func apply(_ operation: Operation, to url: URL) -> Bool {
        do {
            switch operation {
            case .write(let data):
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            case .delete:
                return PersistenceStore.removeIfPresent(url)
            }
            return true
        } catch { return false }
    }
}
