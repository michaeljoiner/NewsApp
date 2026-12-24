import Foundation
import SwiftSoup

/// SwiftSoup recurses through the node tree in several places (rendering via
/// `text()`/`html()`, selector traversal, and node `deinit`). A pathologically
/// deep document (thousands of nested tags) overflows the 512 KB stack of a
/// cooperative-pool thread and crashes with SIGBUS. All SwiftSoup work
/// therefore runs on a dedicated thread with a 16 MB stack, and the tree is
/// dismantled iteratively before release so deallocation never recurses.
enum SwiftSoupSafety {
    /// HTML larger than this is truncated before parsing. og:image/meta
    /// extraction only needs the head, and articles beyond this size are
    /// almost always markup bloat.
    static let maxParseBytes = 3_000_000
    private static let largeStackBytes = 16 << 20

    static func withParsedDocument<T>(_ html: String, headOnly: Bool = false, _ body: @escaping (Document) throws -> T) -> T? {
        var input = html
        let cap = headOnly ? 400_000 : maxParseBytes
        if input.utf8.count > cap {
            // Truncate on the UTF-8 byte budget, not Characters — prefix(cap)
            // on mostly multi-byte text (CJK pages) would keep ~4x the cap.
            // Decoding the byte prefix replaces any split trailing character
            // with U+FFFD, which the parser tolerates.
            input = String(decoding: Array(input.utf8.prefix(cap)), as: UTF8.self)
        }
        let source = input
        return runOnLargeStack {
            guard let document = try? SwiftSoup.parse(source) else { return nil }
            defer { dismantle(document) }
            return try? body(document)
        }
    }

    static func withParsedBodyFragment<T>(_ html: String, _ body: @escaping (Document) throws -> T) -> T? {
        var input = html
        if input.utf8.count > maxParseBytes {
            input = String(decoding: Array(input.utf8.prefix(maxParseBytes)), as: UTF8.self)
        }
        let source = input
        return runOnLargeStack {
            guard let document = try? SwiftSoup.parseBodyFragment(source) else { return nil }
            defer { dismantle(document) }
            return try? body(document)
        }
    }

    /// Flatten ownership of the entire tree, then detach every child link so
    /// each node deallocates with no children attached.
    static func dismantle(_ document: Document) {
        var pending: [Node] = [document]
        var all: [Node] = []
        all.reserveCapacity(256)
        while let node = pending.popLast() {
            let children = node.getChildNodes()
            guard !children.isEmpty else { continue }
            all.append(contentsOf: children)
            pending.append(contentsOf: children)
            // Remove from the end so reindexChildren stays O(1) per removal.
            for child in children.reversed() {
                try? node.removeChild(child)
            }
        }
        // `all` now holds the only strong references to every descendant;
        // releasing it frees them one at a time without recursion.
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var value: T?
        var work: (() -> T?)?
    }

    /// Run `work` synchronously on a thread whose stack is large enough to
    /// absorb SwiftSoup's recursion on deep documents.
    private static func runOnLargeStack<T>(_ work: @escaping () -> T?) -> T? {
        let box = ResultBox<T>()
        box.work = work
        let semaphore = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.value = box.work?()
            semaphore.signal()
        }
        thread.stackSize = largeStackBytes
        thread.name = "SwiftSoupSafety"
        thread.start()
        semaphore.wait()
        return box.value
    }
}
