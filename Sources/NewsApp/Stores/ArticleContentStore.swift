import Foundation

/// One article's body payloads. These used to live inline on `Article`, which
/// kept the whole corpus's HTML decoded in memory for sessions that never read
/// it, and meant opening one story rewrote its feed's multi-megabyte metadata
/// shard. Now they live in `ArticleContentStore`; the model keeps only
/// has-flags.
struct ArticleContent: Codable, Sendable, Equatable {
    /// Body HTML shipped inline by the feed itself.
    var contentHTML: String?
    /// Plain story text produced by reader extraction (or by stripping
    /// `contentHTML`).
    var contentText: String?
    /// Cleaned reader-mode HTML produced by extraction.
    var readerHTML: String?

    init(contentHTML: String? = nil, contentText: String? = nil, readerHTML: String? = nil) {
        self.contentHTML = contentHTML
        self.contentText = contentText
        self.readerHTML = readerHTML
    }

    var isEmpty: Bool {
        contentHTML == nil && contentText == nil && readerHTML == nil
    }

    var estimatedByteCount: Int {
        (contentHTML?.utf8.count ?? 0) + (contentText?.utf8.count ?? 0) + (readerHTML?.utf8.count ?? 0)
    }

    /// Overlay `newer`'s non-nil fields on top of self. Payloads only ever
    /// accumulate (feed HTML at merge time, extracted text later), so a save
    /// that carries one field must not blank the others.
    func merging(_ newer: ArticleContent) -> ArticleContent {
        ArticleContent(
            contentHTML: newer.contentHTML ?? contentHTML,
            contentText: newer.contentText ?? contentText,
            readerHTML: newer.readerHTML ?? readerHTML
        )
    }
}

/// Disk store for article bodies: one small JSON file per article under
/// Application Support, fronted by a byte-cost `NSCache`. Payloads cost memory
/// only while recently used, a write touches only its own file, and the
/// metadata shards stay tens of kilobytes.
///
/// File names are derived exclusively from `UUID.uuidString`, which is always
/// canonical hex-and-dashes — a hostile ID string can never become a path.
actor ArticleContentStore {
    private let directoryURL: URL
    // NSCache is documented thread-safe; opting it out of actor isolation is
    // what lets the reader's `content(for:)` read run nonisolated instead of
    // queueing behind batch writes.
    nonisolated(unsafe) private let cache = NSCache<NSString, CacheBox>()
    nonisolated private let fileLock = NSLock()

    private final class CacheBox {
        let content: ArticleContent
        init(_ content: ArticleContent) { self.content = content }
    }

    /// Injectable directory so tests write to a throwaway location instead of
    /// the live Application Support container (same seam as PersistenceStore).
    init(directory: URL? = nil, cacheCostLimit: Int = 20 * 1024 * 1024) {
        if let directory {
            directoryURL = directory
        } else {
            let applicationSupport = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first!
            directoryURL = applicationSupport
                .appendingPathComponent("NewsApp", isDirectory: true)
                .appendingPathComponent("content", isDirectory: true)
        }
        cache.totalCostLimit = cacheCostLimit
    }

    // MARK: - Reads

    /// The stored payloads for an article, or nil when nothing was ever saved
    /// or the file is unreadable/corrupt (a damaged file must degrade to
    /// "re-extract on open", never to a decode crash).
    ///
    /// Nonisolated on purpose: this is the open reader's read, and routing it
    /// through the actor made it queue behind whole `saveBatch` flushes (one
    /// read-modify-write per article) right when a refresh landed — the
    /// moment the user is most likely to open a story. NSCache is
    /// thread-safe, writes are atomic-per-file, and the miss path does its
    /// file IO on a detached task, so the read needs no isolation. A read
    /// racing a write serves the previous complete payload, which the
    /// FeedStore's pending-saves overlay corrects.
    nonisolated func content(for id: UUID) async -> ArticleContent? {
        let key = id.uuidString as NSString
        if let box = cache.object(forKey: key) {
            return box.content
        }
        return await Task.detached(priority: .userInitiated) {
            self.readAndCache(id)
        }.value
    }

    nonisolated private func readAndCache(_ id: UUID) -> ArticleContent? {
        fileLock.lock()
        defer { fileLock.unlock() }
        let key = id.uuidString as NSString
        if let box = cache.object(forKey: key) { return box.content }
        guard let content = Self.readContent(at: fileURL(for: id)) else { return nil }
        cache.setObject(CacheBox(content), forKey: key, cost: max(1, content.estimatedByteCount))
        return content
    }

    /// Story texts for a keyword scan. Decodes only `contentText` and does not
    /// populate the cache: a topic rescan reading thousands of files must not
    /// evict the reader's working set.
    ///
    /// Cache hits resolve on the actor, but the file reads for misses run in a
    /// bounded task group OFF the actor: a library-wide scan over tens of
    /// thousands of files must not hold actor isolation for seconds while the
    /// reader's `content(for:)` calls queue behind it. Reading off-actor is
    /// safe because every write site uses `.atomic`, so a concurrent read only
    /// ever observes a complete file (or none). A missing/corrupt file just
    /// omits that id from the result.
    func contentTexts(for ids: Set<UUID>) async -> [UUID: String] {
        var result: [UUID: String] = [:]
        result.reserveCapacity(ids.count)
        var misses: [(id: UUID, url: URL)] = []
        for id in ids {
            if let box = cache.object(forKey: id.uuidString as NSString) {
                if let text = box.content.contentText { result[id] = text }
                continue
            }
            misses.append((id, fileURL(for: id)))
        }
        guard !misses.isEmpty else { return result }

        let width = min(8, ProcessInfo.processInfo.processorCount)
        let decoded = await withTaskGroup(of: (UUID, String?).self) { group in
            var texts: [UUID: String] = [:]
            texts.reserveCapacity(misses.count)
            var next = 0
            while next < min(width, misses.count) {
                let miss = misses[next]
                group.addTask { (miss.id, Self.readContentText(at: miss.url)) }
                next += 1
            }
            while let (id, text) = await group.next() {
                if next < misses.count {
                    let miss = misses[next]
                    group.addTask { (miss.id, Self.readContentText(at: miss.url)) }
                    next += 1
                }
                if let text { texts[id] = text }
            }
            return texts
        }
        result.merge(decoded) { onActor, _ in onActor }
        return result
    }

    private struct ContentTextOnly: Decodable, Sendable {
        var contentText: String?
    }

    /// Read+decode just the `contentText` field, runnable off the actor (see
    /// `contentTexts(for:)`). Any read or decode failure degrades to nil.
    nonisolated private static func readContentText(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(ContentTextOnly.self, from: data))?.contentText
    }

    // MARK: - Writes

    @discardableResult
    func save(_ content: ArticleContent, for id: UUID) -> Bool {
        saveBatch([id: content])
    }

    @discardableResult
    func saveBatch(_ items: [UUID: ArticleContent]) -> Bool {
        persistImmediately(saves: items, deletes: [])
    }

    // MARK: - Deletes

    @discardableResult
    func delete(_ ids: some Sequence<UUID> & Sendable) -> Bool {
        persistImmediately(saves: [:], deletes: Set(ids))
    }

    func deleteAll() {
        fileLock.lock()
        defer { fileLock.unlock() }
        cache.removeAllObjects()
        try? FileManager.default.removeItem(at: directoryURL)
    }

    /// Remove content files whose article no longer exists (a crash between an
    /// article removal and its content delete leaves orphans behind). Only
    /// UUID-named JSON files are considered, and files younger than
    /// `minimumFileAge` are skipped so a payload written for a story that
    /// arrived after the caller snapshotted its live set can't be swept.
    @discardableResult
    func sweepOrphans(keeping liveIDs: Set<UUID>, minimumFileAge: TimeInterval = 3600) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let cutoff = Date().addingTimeInterval(-minimumFileAge)
        var removed = 0
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  !liveIDs.contains(id) else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            guard modified < cutoff else { continue }
            cache.removeObject(forKey: id.uuidString as NSString)
            if (try? FileManager.default.removeItem(at: file)) != nil {
                removed += 1
            }
        }
        return removed
    }

    // MARK: - Termination flush

    /// The same serialized write contract serves background checkpoints,
    /// actor saves, and termination. Failed writes never masquerade as cache hits.
    @discardableResult
    nonisolated func persistImmediately(saves: [UUID: ArticleContent], deletes: Set<UUID>) -> Bool {
        fileLock.lock()
        defer { fileLock.unlock() }
        if !saves.isEmpty {
            do {
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            } catch { return false }
        }
        var succeeded = true
        for (id, incoming) in saves where !incoming.isEmpty {
            let url = fileURL(for: id)
            let merged = Self.readContent(at: url)?.merging(incoming) ?? incoming
            do {
                try JSONEncoder().encode(merged).write(to: url, options: .atomic)
                cache.setObject(CacheBox(merged), forKey: id.uuidString as NSString,
                                cost: max(1, merged.estimatedByteCount))
            } catch { succeeded = false }
        }
        for id in deletes {
            if PersistenceStore.removeIfPresent(fileURL(for: id)) {
                cache.removeObject(forKey: id.uuidString as NSString)
            } else { succeeded = false }
        }
        return succeeded
    }

    // MARK: - Plumbing

    nonisolated private func fileURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent("\(id.uuidString).json")
    }

    nonisolated private static func readContent(at url: URL) -> ArticleContent? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ArticleContent.self, from: data)
    }


}
