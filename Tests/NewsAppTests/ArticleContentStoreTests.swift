import XCTest
@testable import NewsApp

/// Covers the offloaded article-body store: per-article JSON files under an
/// injected temp directory, merge-on-save semantics, tolerance for corrupt
/// files, deletion/orphan hygiene, and cache-cost sanity. All offline.
final class ArticleContentStoreTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsAppContentStoreTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        return directory
    }

    private func fileURL(in directory: URL, for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    func testRoundTripAndMergeOnSave() async throws {
        let directory = makeDirectory()
        let store = ArticleContentStore(directory: directory)
        let id = UUID()

        // First save: feed-inline HTML only (the refresh producer's shape).
        await store.save(ArticleContent(contentHTML: "<p>inline</p>"), for: id)
        // Second save: extraction results only. Merge must keep the HTML.
        await store.save(ArticleContent(contentText: "story text", readerHTML: "<p>reader</p>"), for: id)

        let loadedOptional = await store.content(for: id)
        let loaded = try XCTUnwrap(loadedOptional)
        XCTAssertEqual(loaded.contentHTML, "<p>inline</p>")
        XCTAssertEqual(loaded.contentText, "story text")
        XCTAssertEqual(loaded.readerHTML, "<p>reader</p>")

        // And the same result from a cold store (no warm cache).
        let coldStore = ArticleContentStore(directory: directory)
        let reloadedOptional = await coldStore.content(for: id)
        let reloaded = try XCTUnwrap(reloadedOptional)
        XCTAssertEqual(reloaded, loaded)
    }

    func testMissingAndCorruptFilesReturnNil() async throws {
        let directory = makeDirectory()
        let store = ArticleContentStore(directory: directory)

        // Never saved: nil, no crash.
        let missing = await store.content(for: UUID())
        XCTAssertNil(missing)

        // A truncated/garbage file must degrade to "no content", so the
        // reader falls back to re-extraction instead of failing.
        let corruptID = UUID()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: fileURL(in: directory, for: corruptID))
        let corrupt = await store.content(for: corruptID)
        XCTAssertNil(corrupt)
    }

    func testContentTextsDecodesOnlyBodies() async throws {
        let directory = makeDirectory()
        let store = ArticleContentStore(directory: directory)
        let withText = UUID()
        let withoutText = UUID()
        let corrupt = UUID()
        await store.save(ArticleContent(contentHTML: "<p>x</p>", contentText: "keyword body"), for: withText)
        await store.save(ArticleContent(contentHTML: "<p>html only</p>"), for: withoutText)
        // A damaged file must silently drop out of the scan result, exactly
        // like a missing one — never crash, never surface a partial decode.
        try Data("{not json".utf8).write(to: fileURL(in: directory, for: corrupt))

        let texts = await store.contentTexts(for: [withText, withoutText, corrupt, UUID()])
        XCTAssertEqual(texts, [withText: "keyword body"])

        // Same answer from a cold store, where every id is a cache miss and
        // the reads happen off the actor.
        let coldStore = ArticleContentStore(directory: directory)
        let coldTexts = await coldStore.contentTexts(for: [withText, withoutText, corrupt, UUID()])
        XCTAssertEqual(coldTexts, [withText: "keyword body"])
    }

    func testContentTextsLargeBatchReturnsCompleteResults() async throws {
        // A scan-sized batch (hundreds of cache-miss files read concurrently
        // off the actor) must return every present text, correctly paired to
        // its id, with absent and corrupt entries simply omitted.
        let directory = makeDirectory()
        let writerStore = ArticleContentStore(directory: directory)
        var expected: [UUID: String] = [:]
        var batch: [UUID: ArticleContent] = [:]
        for index in 0..<500 {
            let id = UUID()
            let text = "story body \(index)"
            expected[id] = text
            batch[id] = ArticleContent(contentText: text)
        }
        await writerStore.saveBatch(batch)

        var queried = Set(expected.keys)
        // Missing and corrupt ids mixed in: they must not appear in the result
        // and must not disturb their neighbors.
        for _ in 0..<10 { queried.insert(UUID()) }
        for _ in 0..<10 {
            let corrupt = UUID()
            try Data("{not json".utf8).write(to: fileURL(in: directory, for: corrupt))
            queried.insert(corrupt)
        }

        // A fresh store so every read is a cache miss and goes to disk.
        let store = ArticleContentStore(directory: directory)
        let texts = await store.contentTexts(for: queried)
        XCTAssertEqual(texts, expected)
    }

    func testDeleteRemovesFileAndDeleteAllClearsDirectory() async throws {
        let directory = makeDirectory()
        let store = ArticleContentStore(directory: directory)
        let first = UUID()
        let second = UUID()
        await store.save(ArticleContent(contentText: "one"), for: first)
        await store.save(ArticleContent(contentText: "two"), for: second)

        await store.delete([first])
        let deleted = await store.content(for: first)
        XCTAssertNil(deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL(in: directory, for: first).path))
        let survivor = await store.content(for: second)
        XCTAssertEqual(survivor?.contentText, "two")

        await store.deleteAll()
        let afterClear = await store.content(for: second)
        XCTAssertNil(afterClear)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testSweepOrphansKeepsLiveAndRecentFiles() async throws {
        let directory = makeDirectory()
        let store = ArticleContentStore(directory: directory)
        let live = UUID()
        let orphan = UUID()
        let recentOrphan = UUID()
        await store.save(ArticleContent(contentText: "live"), for: live)
        await store.save(ArticleContent(contentText: "orphan"), for: orphan)
        await store.save(ArticleContent(contentText: "recent"), for: recentOrphan)
        // A non-UUID file in the directory must never be touched.
        let strayURL = directory.appendingPathComponent("notes.json")
        try Data("{}".utf8).write(to: strayURL)

        // Age the deletable orphan past the safety window.
        let oldDate = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes(
            [.modificationDate: oldDate], ofItemAtPath: fileURL(in: directory, for: orphan).path
        )

        let removed = await store.sweepOrphans(keeping: [live], minimumFileAge: 3600)

        XCTAssertEqual(removed, 1)
        let keptLive = await store.content(for: live)
        XCTAssertEqual(keptLive?.contentText, "live")
        // Too young to sweep: a payload written for a story that arrived after
        // the caller snapshotted its live set must survive.
        let keptRecent = await store.content(for: recentOrphan)
        XCTAssertEqual(keptRecent?.contentText, "recent")
        let sweptOrphan = await store.content(for: orphan)
        XCTAssertNil(sweptOrphan)
        XCTAssertTrue(FileManager.default.fileExists(atPath: strayURL.path))
    }

    func testTinyCacheLimitStillServesCorrectContentFromDisk() async throws {
        // Cost-based eviction sanity: with a cache far smaller than the data,
        // every read must still come back correct (from disk on cache miss).
        let directory = makeDirectory()
        let store = ArticleContentStore(directory: directory, cacheCostLimit: 1024)
        var ids: [UUID: String] = [:]
        for index in 0..<8 {
            let id = UUID()
            let text = String(repeating: "chunk\(index) ", count: 200)
            ids[id] = text
            await store.save(ArticleContent(contentText: text), for: id)
        }
        for (id, expected) in ids {
            let loaded = await store.content(for: id)
            XCTAssertEqual(loaded?.contentText, expected)
        }
    }

    func testPersistImmediatelyWritesAndDeletesSynchronously() async throws {
        // The termination flush bypasses the actor; its files must decode the
        // same way and merge over what's already stored.
        let directory = makeDirectory()
        let store = ArticleContentStore(directory: directory)
        let merged = UUID()
        let doomed = UUID()
        await store.save(ArticleContent(contentHTML: "<p>kept</p>"), for: merged)
        await store.save(ArticleContent(contentText: "gone"), for: doomed)

        store.persistImmediately(
            saves: [merged: ArticleContent(contentText: "quit text")],
            deletes: [doomed]
        )

        let coldStore = ArticleContentStore(directory: directory)
        let survivorOptional = await coldStore.content(for: merged)
        let survivor = try XCTUnwrap(survivorOptional)
        XCTAssertEqual(survivor.contentHTML, "<p>kept</p>")
        XCTAssertEqual(survivor.contentText, "quit text")
        let deleted = await coldStore.content(for: doomed)
        XCTAssertNil(deleted)
    }
}
