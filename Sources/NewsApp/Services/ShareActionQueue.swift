import CryptoKit
import Foundation

/// Compiled into both targets so the extension and app use the same contract.
struct PendingShareAction: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case save
        case subscribe
    }

    var kind: Kind
    var url: URL
    var title: String?
    var queuedAt: Date
}

/// Each action owns an atomic file. App acknowledgements cannot overwrite a
/// concurrent extension write, and interrupted actions remain available to retry.
struct ShareActionQueue: Sendable {
    let container: URL

    private var directory: URL { container.appendingPathComponent("share_actions", isDirectory: true) }

    func enqueue(_ action: PendingShareAction) throws {
        try write(action, name: UUID().uuidString)
    }

    func pendingFiles() throws -> [URL] {
        try migrateLegacyQueue()
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func read(_ file: URL) throws -> PendingShareAction {
        try JSONDecoder().decode(PendingShareAction.self, from: Data(contentsOf: file))
    }

    func acknowledge(_ file: URL) throws {
        try FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: failureURL(file))
    }

    func failure(for file: URL) -> String? {
        try? String(contentsOf: failureURL(file), encoding: .utf8)
    }

    func recordFailure(_ message: String, for file: URL) {
        try? message.write(to: failureURL(file), atomically: true, encoding: .utf8)
    }

    private func failureURL(_ file: URL) -> URL {
        file.deletingPathExtension().appendingPathExtension("failure")
    }

    private func write(_ action: PendingShareAction, name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(action).write(
            to: directory.appendingPathComponent(name).appendingPathExtension("json"), options: .atomic
        )
    }

    private func migrateLegacyQueue() throws {
        let legacy = container.appendingPathComponent("pending_share_actions.json")
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        let data = try Data(contentsOf: legacy)
        let actions = try JSONDecoder().decode([PendingShareAction].self, from: data)
        // Stable names make migration repeatable if the process exits mid-write.
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        for (index, action) in actions.enumerated() {
            try write(action, name: "legacy-\(digest)-\(index)")
        }
        try FileManager.default.removeItem(at: legacy)
    }
}
