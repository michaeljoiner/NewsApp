import Foundation
import os

final class AppLogger: @unchecked Sendable {
    static let shared = AppLogger()

    private let logger = Logger(subsystem: "NewsApp", category: "app")
    private let queue = DispatchQueue(label: "NewsAppLogger")
    private let logURL: URL
    private let dateFormatter: ISO8601DateFormatter

    // Queue-confined: only ever touched inside `queue`. The handle stays open
    // across messages — a full refresh logs 1k+ lines, and open/seek/close per
    // line was measurable I/O overhead.
    private var handle: FileHandle?
    private var bytesWritten: UInt64 = 0
    private static let maxLogBytes: UInt64 = 5 * 1024 * 1024
    private static let urlRegex = try? NSRegularExpression(pattern: "url=https?://[^\\s]+")

    private init() {
        let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        let logsDirectory = libraryURL.appendingPathComponent("Logs/NewsApp", isDirectory: true)
        if !FileManager.default.fileExists(atPath: logsDirectory.path) {
            try? FileManager.default.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        }
        logURL = logsDirectory.appendingPathComponent("newsapp.log")
        dateFormatter = ISO8601DateFormatter()
    }

    var logFileURL: URL {
        logURL
    }

    func log(_ message: String) {
        // Sanitization (a regex pass) and file I/O both happen on the logging
        // queue so hot paths — one log line per feed per refresh — pay only an
        // async enqueue on the calling thread.
        let timestamp = Date()
        queue.async {
            let sanitized = Self.sanitizeMessage(message)
            self.logger.info("\(sanitized, privacy: .public)")
            self.write("\(self.dateFormatter.string(from: timestamp)) \(sanitized)\n")
        }
    }

    func error(_ message: String) {
        let timestamp = Date()
        queue.async {
            let sanitized = Self.sanitizeMessage(message)
            self.logger.error("\(sanitized, privacy: .public)")
            self.write("\(self.dateFormatter.string(from: timestamp)) ERROR: \(sanitized)\n")
        }
    }

    /// Sanitize log messages to remove potentially sensitive URL details
    private static func sanitizeMessage(_ message: String) -> String {
        // Remove full URLs, keeping just the domain for debugging
        var result = message
        // Match url=https://... patterns and truncate
        if let regex = urlRegex,
           let match = regex.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)),
           let range = Range(match.range, in: result) {
            let url = String(result[range])
            if let urlObj = URL(string: String(url.dropFirst(4))), let host = urlObj.host {
                result.replaceSubrange(range, with: "url=\(host)/...")
            }
        }
        return result
    }

    func begin(_ name: String) -> AppLogTimer {
        AppLogTimer(name: name, logger: self)
    }

    // MARK: - Queue-confined file I/O

    private func write(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        if handle == nil { openHandle() }
        if bytesWritten + UInt64(data.count) > Self.maxLogBytes { rotate() }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            bytesWritten += UInt64(data.count)
        } catch {
            // Disk full or the file vanished from under us — drop the handle
            // and let the next message reopen.
            try? handle.close()
            self.handle = nil
        }
    }

    private func openHandle() {
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        guard let opened = try? FileHandle(forWritingTo: logURL) else { return }
        bytesWritten = (try? opened.seekToEnd()) ?? 0
        handle = opened
    }

    /// Keeps the log bounded: the current file moves to `newsapp.log.1`
    /// (replacing the previous rotation) and a fresh file starts. Pre-rotation
    /// logs grew without limit into the multi-MB range.
    private func rotate() {
        try? handle?.close()
        handle = nil
        let rotatedURL = logURL.deletingLastPathComponent().appendingPathComponent("newsapp.log.1")
        try? FileManager.default.removeItem(at: rotatedURL)
        try? FileManager.default.moveItem(at: logURL, to: rotatedURL)
        bytesWritten = 0
        openHandle()
    }
}

struct AppLogTimer {
    let name: String
    private let start: DispatchTime
    private let logger: AppLogger

    init(name: String, logger: AppLogger) {
        self.name = name
        self.logger = logger
        self.start = DispatchTime.now()
    }

    func end() {
        let elapsed = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
        let ms = Double(elapsed) / 1_000_000
        logger.log("PERF \(name) \(String(format: "%.1f", ms))ms")
    }
}
