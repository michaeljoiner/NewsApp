import Foundation

enum CloudAlertDeliveryError: Error, Equatable {
    /// Authorization or validation failed before calling the system enqueue API.
    case notAttempted
    /// The enqueue call failed with an outcome that cannot safely be replayed.
    case ambiguous
}

struct CloudAlertEnvelope: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case queued, presenting }
    var intent: CloudAlertIntent
    var phase: Phase = .queued
    var localStories: [CloudAlertStory] = []
}

/// One atomic file per operation. Payload and operation identity survive a
/// crash between server commit and local presentation. A corrupt file is an
/// error, never an empty outbox that silently permits another operation.
actor CloudAlertOutbox {
    let directory: URL
    init(directory: URL) { self.directory = directory }

    func load() throws -> [CloudAlertEnvelope] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try files.filter { $0.pathExtension == "json" }.map {
            try JSONDecoder().decode(CloudAlertEnvelope.self, from: Data(contentsOf: $0))
        }.sorted { $0.intent.createdAt < $1.intent.createdAt }
    }

    func save(_ envelope: CloudAlertEnvelope) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(envelope).write(to: file(envelope.intent.id), options: .atomic)
    }

    func remove(_ id: UUID) throws {
        let url = file(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
}

/// Coordinates cloud ownership and source-device presentation. No local
/// fallback is permitted after a cloud-mode candidate has entered this queue.
@MainActor
final class CloudAlertCoordinator {
    typealias Notify = (CloudAlertIntent, [CloudAlertStory]) async throws -> Void
    private let outbox: CloudAlertOutbox
    private let transport: any CloudAlertTransport
    private let notify: Notify
    private let record: (UUID, [String]) -> Void
    private let now: () -> Date
    private let onError: (Error) -> Void
    private let onIdle: () -> Void
    private var pending: [UUID: CloudAlertEnvelope] = [:]
    private var completed: Set<UUID> = []
    private var task: Task<Void, Never>?
    private var loaded = false
    private(set) var isStopped = false

    init(outbox: CloudAlertOutbox, transport: any CloudAlertTransport,
         now: @escaping () -> Date = Date.init,
         notify: @escaping Notify,
         record: @escaping (UUID, [String]) -> Void,
         onError: @escaping (Error) -> Void = { _ in },
         onIdle: @escaping () -> Void = {}) {
        self.outbox = outbox
        self.transport = transport
        self.now = now
        self.notify = notify
        self.record = record
        self.onError = onError
        self.onIdle = onIdle
    }

    /// Claims new candidates synchronously in memory; the run persists each
    /// envelope before the first network call. Calls during a running pass
    /// get picked up by its loop, preserving topic/rule/feed priority.
    func enqueue(_ intent: CloudAlertIntent) {
        guard !isStopped, pending[intent.id] == nil, !completed.contains(intent.id) else { return }
        let reserved = Set(pending.values.flatMap { $0.intent.stories.map(\.ref) })
        let fresh = intent.stories.filter { !reserved.contains($0.ref) }
        guard !fresh.isEmpty else { return }
        let selected = CloudAlertIntent(id: intent.id, sourceInstallationID: intent.sourceInstallationID,
            ownerID: intent.ownerID, ownerName: intent.ownerName, isFeed: intent.isFeed,
            stories: fresh, createdAt: intent.createdAt, expiresAt: intent.expiresAt)
        pending[intent.id] = CloudAlertEnvelope(intent: selected)
        resume()
    }

    func resume() {
        guard !isStopped, task == nil else { return }
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.task = nil }
            await self.run()
        }
    }

    func stop() { isStopped = true; task?.cancel() }

    func drain() async {
        while let current = task { await current.value }
    }

    private func run() async {
        do {
            if !loaded {
                let saved = try await outbox.load()
                // A recovered operation must keep its original UUID. New
                // refreshes may have queued overlapping candidates meanwhile;
                // arbitration will exclude the recovered operation's claims.
                for envelope in saved { pending[envelope.intent.id] = envelope }
                loaded = true
            }
            var attempted: Set<UUID> = []
            while !isStopped, !Task.isCancelled,
                  let original = pending.values.filter({ !attempted.contains($0.intent.id) })
                    .min(by: { $0.intent.createdAt < $1.intent.createdAt }) {
                let id = original.intent.id
                attempted.insert(id)
                do {
                    var envelope = original
                    if envelope.phase == .presenting {
                        // The process died during an enqueue attempt. UN add
                        // and our disk journal cannot commit atomically. Do
                        // not replay an ambiguous attempt: it may have been
                        // displayed and dismissed while the app was absent.
                        record(envelope.intent.ownerID, envelope.localStories.flatMap(\.aliases))
                        try await finish(id)
                        continue
                    }
                    guard envelope.intent.expiresAt > now() else {
                        try await finish(id)
                        continue
                    }
                    try await outbox.save(envelope)
                    let result = try await transport.resolve(envelope.intent)
                    guard !isStopped, !Task.isCancelled else { return }
                    #if DEBUG
                    AppLogger.shared.log("DEBUG cloud alert resolved operation=\(id.uuidString) source=\(envelope.intent.sourceInstallationID) owned=\(result.ownedStories.count) foreign=\(result.foreignRefs.count)")
                    #endif
                    record(envelope.intent.ownerID, Array(result.foreignRefs))
                    if result.ownedStories.isEmpty {
                        try await finish(id)
                        continue
                    }
                    envelope.localStories = result.ownedStories
                    envelope.phase = .presenting
                    try await outbox.save(envelope)
                    pending[id] = envelope
                    guard !isStopped, !Task.isCancelled else { return }
                    do {
                        try await notify(envelope.intent, result.ownedStories)
                        #if DEBUG
                        AppLogger.shared.log("DEBUG cloud alert local delivery accepted operation=\(id.uuidString) refs=\(result.ownedStories.map(\.ref).joined(separator: ","))")
                        #endif
                    } catch {
                        if let delivery = error as? CloudAlertDeliveryError, delivery == .notAttempted {
                            envelope.phase = .queued
                            envelope.localStories = []
                            try await outbox.save(envelope)
                            pending[id] = envelope
                        }
                        // An arbitrary enqueue error may have reached the
                        // daemon. Preserve the durable presenting state;
                        // recovery deliberately never repeats that attempt.
                        throw error
                    }
                    record(envelope.intent.ownerID, result.ownedStories.flatMap(\.aliases))
                    try await finish(id)
                } catch { onError(error) }
            }
            if pending.isEmpty, !isStopped, !Task.isCancelled { onIdle() }
        } catch { onError(error) }
    }

    private func finish(_ id: UUID) async throws {
        try await outbox.remove(id)
        pending[id] = nil
        completed.insert(id)
    }
}
