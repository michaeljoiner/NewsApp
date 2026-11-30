import CryptoKit
import Foundation
import ImageIO
import SwiftSoup
import UniformTypeIdentifiers
import WebKit

/// Durable image bytes for offline reader documents. URLSession's cache and
/// WKWebView's cache are separate, so warming URLCache alone cannot make body
/// images appear in an offline WebKit document.
enum OfflineImageStore {
    static let scheme = "newsapp-offline-image"
    private static let maximumImageBytes = 15 * 1024 * 1024

    private static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NewsApp", isDirectory: true)
            .appendingPathComponent("offline-images", isDirectory: true)
    }

    private static func key(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func fileURL(forRemoteURL url: URL) -> URL {
        directoryURL.appendingPathComponent(key(for: url), isDirectory: false)
    }

    static func cachedURL(for remoteURL: URL) -> URL? {
        let key = key(for: remoteURL)
        guard FileManager.default.fileExists(atPath: directoryURL.appendingPathComponent(key).path) else { return nil }
        return URL(string: "\(scheme)://asset/\(key)")
    }

    static func fileURL(forCachedURL url: URL) -> URL? {
        guard url.scheme == scheme, url.host == "asset" else { return nil }
        let key = url.lastPathComponent
        guard key.count == 64, key.allSatisfy({ $0.isHexDigit }) else { return nil }
        return directoryURL.appendingPathComponent(key, isDirectory: false)
    }

    static func cache(_ url: URL) async -> Bool {
        if cachedURL(for: url) != nil { return true }
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !data.isEmpty, data.count <= maximumImageBytes,
              response.mimeType?.hasPrefix("image/") == true || CGImageSourceCreateWithData(data as CFData, nil) != nil
        else { return false }
        let destination = fileURL(forRemoteURL: url)
        return await Task.detached(priority: .utility) {
            do {
                var directory = destination.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
                // Re-downloadable bytes must not ride device backups (App
                // Store data-storage guideline 2.5.1). The flag lives on
                // the directory; setting it every pass is a cheap stat.
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? directory.setResourceValues(values)
                try data.write(to: destination, options: [.atomic])
                return true
            } catch {
                return false
            }
        }.value
    }

    static var diskUsage: Int {
        guard let enumerator = FileManager.default.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return enumerator.compactMap { element in
            guard let url = element as? URL else { return nil }
            return try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        }.reduce(0, +)
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    // MARK: - Eviction

    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    static let maximumTotalBytes = 500 * 1024 * 1024
    private static let sweepLock = NSLock()
    nonisolated(unsafe) private static var didScheduleLaunchSweep = false

    /// Once per process, shortly after launch and at utility priority:
    /// the prefetcher only ever adds files, so without this the directory
    /// grew without bound. Missing files are harmless — the rewrite passes
    /// only swap in images that still exist, so an evicted one falls back
    /// to its remote URL.
    static func scheduleLaunchSweep(delaySeconds: UInt64 = 45) {
        sweepLock.lock()
        let shouldRun = !didScheduleLaunchSweep
        didScheduleLaunchSweep = true
        sweepLock.unlock()
        guard shouldRun, NSClassFromString("XCTestCase") == nil else { return }
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            let removed = OfflineImageStore.sweep(directory: OfflineImageStore.directoryURL)
            if removed > 0 { AppLogger.shared.log("Offline image sweep removed=\(removed)") }
        }
    }

    /// Deletes files unused for `maxAge` (last access or write, whichever is
    /// later), then least-recently-used files until the total fits
    /// `maxBytes`. Returns the number removed.
    @discardableResult
    static func sweep(directory: URL, now: Date = Date(),
                      maxAge: TimeInterval = maximumAge, maxBytes: Int = maximumTotalBytes) -> Int {
        let keys: [URLResourceKey] = [.contentAccessDateKey, .contentModificationDateKey,
                                      .totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return 0 }
        var entries: [(url: URL, lastUse: Date, size: Int)] = []
        entries.reserveCapacity(files.count)
        for url in files {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let lastUse = [values.contentAccessDate, values.contentModificationDate]
                .compactMap { $0 }.max() ?? .distantPast
            entries.append((url, lastUse, values.totalFileAllocatedSize ?? values.fileSize ?? 0))
        }
        var removed = 0
        var total = 0
        var kept: [(url: URL, lastUse: Date, size: Int)] = []
        let cutoff = now.addingTimeInterval(-maxAge)
        for entry in entries {
            if entry.lastUse < cutoff, (try? FileManager.default.removeItem(at: entry.url)) != nil {
                removed += 1
            } else {
                kept.append(entry)
                total += entry.size
            }
        }
        guard total > maxBytes else { return removed }
        for entry in kept.sorted(by: { $0.lastUse < $1.lastUse }) {
            guard total > maxBytes else { break }
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                removed += 1
                total -= entry.size
            }
        }
        return removed
    }

    /// Swap only image resources, never anchor destinations, so tapping a
    /// cached hero still opens the original publisher URL.
    static func rewritingImageSources(in markup: String) -> String {
        SwiftSoupSafety.withParsedDocument("<body>\(markup)</body>") { document in
            guard let body = document.body() else { return markup }
            for image in try body.select("img[src]").array() {
                let source = try image.attr("src")
                guard let remote = URL(string: source),
                      remote.scheme == "http" || remote.scheme == "https",
                      let cached = cachedURL(for: remote) else { continue }
                try image.attr("src", cached.absoluteString)
                try image.removeAttr("srcset")
            }
            return try body.html()
        } ?? markup
    }

    /// The reader's initial load is a complete HTML document. Preserve its
    /// head, CSS, and scripts while replacing any already-downloaded images.
    static func rewritingImageSources(inDocument html: String) -> String {
        SwiftSoupSafety.withParsedDocument(html) { document in
            for image in try document.select("img[src]").array() {
                let source = try image.attr("src")
                guard let remote = URL(string: source),
                      remote.scheme == "http" || remote.scheme == "https",
                      let cached = cachedURL(for: remote) else { continue }
                try image.attr("src", cached.absoluteString)
                try image.removeAttr("srcset")
            }
            return try document.outerHtml()
        } ?? html
    }

    static func mimeType(for data: Data) -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String) else { return "application/octet-stream" }
        return type.preferredMIMEType ?? "application/octet-stream"
    }
}

/// Serves durable image files to the reader's otherwise-network-free HTML.
final class OfflineImageSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let fileURL = OfflineImageStore.fileURL(forCachedURL: url),
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = URLResponse(
            url: url,
            mimeType: OfflineImageStore.mimeType(for: data),
            expectedContentLength: data.count,
            textEncodingName: nil
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
