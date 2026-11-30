import CloudKit
import CryptoKit
import Foundation

struct CloudAlertStory: Codable, Equatable, Sendable {
    let ref: String
    let aliases: [String]
    let title: String
    let articleID: UUID?
    let feedURL: String
}

struct CloudAlertIntent: Codable, Equatable, Sendable {
    let id: UUID
    let sourceInstallationID: String
    let ownerID: UUID
    let ownerName: String
    let isFeed: Bool
    let stories: [CloudAlertStory]
    let createdAt: Date
    let expiresAt: Date
}

struct CloudAlertClaim: Equatable, Sendable {
    let ref: String
    let operationID: UUID
    let sourceInstallationID: String
    let createdAt: Date
}

struct CloudAlertResolution: Equatable, Sendable {
    let ownedStories: [CloudAlertStory]
    let foreignRefs: Set<String>
}

enum CloudAlertTransportError: Error, Equatable, Sendable {
    case emptyIntent
    case tooManyStories(Int)
    case conflict
    case indeterminateWrite
    case unavailable(String)
    case invalidServerResponse(String)
    case inconsistentReplay
}

extension CloudAlertTransportError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .emptyIntent: return "The alert contains no stories."
        case .tooManyStories(let count): return "The alert contains \(count) stories; the limit is \(CloudAlertArbiter.maximumStories)."
        case .conflict: return "Another device claimed this alert first."
        case .indeterminateWrite: return "CloudKit did not confirm the alert transaction."
        case .unavailable(let message): return "CloudKit is unavailable: \(message)"
        case .invalidServerResponse(let message): return "CloudKit returned an invalid alert response: \(message)"
        case .inconsistentReplay: return "CloudKit returned an incomplete replay of an alert transaction."
        }
    }
}

protocol CloudAlertTransport: Sendable {
    func resolve(_ intent: CloudAlertIntent) async throws -> CloudAlertResolution
}

/// Minimal persistence boundary used by the pure arbiter and its deterministic tests.
protocol CloudAlertDatabase: Sendable {
    func fetchClaims(refs: [String]) async throws -> [String: CloudAlertClaim]
    func createAtomically(intent: CloudAlertIntent, stories: [CloudAlertStory]) async throws
}

/// Claims every story and creates its visible grouped event in one transaction.
/// A failed transaction owns nothing; a retry always refetches before writing.
struct CloudAlertArbiter: CloudAlertTransport, Sendable {
    static let maximumStories = 40

    let database: any CloudAlertDatabase
    let maximumAttempts: Int

    init(database: any CloudAlertDatabase, maximumAttempts: Int = 3) {
        self.database = database
        self.maximumAttempts = max(1, maximumAttempts)
    }

    func resolve(_ intent: CloudAlertIntent) async throws -> CloudAlertResolution {
        guard !intent.stories.isEmpty else { throw CloudAlertTransportError.emptyIntent }
        guard intent.stories.count <= Self.maximumStories else {
            throw CloudAlertTransportError.tooManyStories(intent.stories.count)
        }
        let uniqueRefs = Set(intent.stories.map(\.ref))
        guard uniqueRefs.count == intent.stories.count, !uniqueRefs.contains("") else {
            throw CloudAlertTransportError.invalidServerResponse("Intent contains an empty or duplicate story ref")
        }

        var lastError: Error?
        for attempt in 0..<maximumAttempts {
            try Task.checkCancellation()
            let claims: [String: CloudAlertClaim]
            do {
                claims = try await database.fetchClaims(refs: intent.stories.map(\.ref))
            } catch {
                if error is CancellationError { throw error }
                lastError = error
                if attempt + 1 == maximumAttempts { throw error }
                continue
            }
            try Task.checkCancellation()

            if claims.values.contains(where: {
                $0.operationID == intent.id && $0.sourceInstallationID != intent.sourceInstallationID
            }) {
                throw CloudAlertTransportError.invalidServerResponse("Owned claims have a different source installation")
            }

            let owned = intent.stories.filter { claims[$0.ref]?.operationID == intent.id }
            let foreign = Set(intent.stories.compactMap { story -> String? in
                guard let claim = claims[story.ref], claim.operationID != intent.id else { return nil }
                return story.ref
            })
            let unclaimed = intent.stories.filter { claims[$0.ref] == nil }

            // An atomic prior success creates every surviving claim and its event.
            // Seeing only part of this operation means the caller changed an
            // immutable intent ID or the database violated the transaction.
            if !owned.isEmpty {
                guard unclaimed.isEmpty else { throw CloudAlertTransportError.inconsistentReplay }
                return CloudAlertResolution(ownedStories: owned, foreignRefs: foreign)
            }
            guard !unclaimed.isEmpty else {
                return CloudAlertResolution(ownedStories: [], foreignRefs: foreign)
            }

            do {
                // This is the final cancellation boundary. CloudKit may commit
                // a transaction once submitted even if the caller later stops.
                try Task.checkCancellation()
                try await database.createAtomically(intent: intent, stories: unclaimed)
                return CloudAlertResolution(ownedStories: unclaimed, foreignRefs: foreign)
            } catch {
                if error is CancellationError { throw error }
                // Conflicts and unknown outcomes are both resolved by reading the
                // deterministic claim IDs again. Definite outages also remain
                // bounded and propagate; there is deliberately no local fallback.
                lastError = error
            }
        }
        throw lastError ?? CloudAlertTransportError.indeterminateWrite
    }
}

/// Production CloudKit implementation. It uses the same custom zone as the
/// sync engine but writes new V2 record types, isolated from legacy publishers.
final class CKCloudAlertDatabase: CloudAlertDatabase, @unchecked Sendable {
    static let claimRecordType = "TopicAlertClaimV2"
    static let eventRecordType = "TopicAlertV2"
    static let zoneName = "NewsAppSync"

    private let database: CKDatabase
    private let zoneID: CKRecordZone.ID

    init(database: CKDatabase,
         zoneID: CKRecordZone.ID = CKRecordZone.ID(zoneName: CKCloudAlertDatabase.zoneName)) {
        self.database = database
        self.zoneID = zoneID
    }

    func fetchClaims(refs: [String]) async throws -> [String: CloudAlertClaim] {
        guard Set(refs).count == refs.count else {
            throw CloudAlertTransportError.invalidServerResponse("Claim fetch requested duplicate refs")
        }
        let expectedByID = Dictionary(uniqueKeysWithValues: refs.map {
            (Self.claimRecordID(ref: $0, zoneID: zoneID), $0)
        })
        let identifiers = Array(expectedByID.keys)
        let results: [CKRecord.ID: Result<CKRecord, Error>]
        do {
            results = try await database.records(for: identifiers)
        } catch {
            throw Self.map(error)
        }
        guard Set(results.keys) == Set(identifiers) else {
            throw CloudAlertTransportError.invalidServerResponse("Claim fetch returned an incomplete or unexpected result set")
        }
        var claims: [String: CloudAlertClaim] = [:]
        var sourceByOperation: [UUID: String] = [:]
        for (identifier, result) in results {
            switch result {
            case .success(let record):
                guard record.recordType == Self.claimRecordType,
                      record.recordID == identifier,
                      let expectedRef = expectedByID[identifier],
                      let ref = record["ref"] as? String,
                      ref == expectedRef,
                      Self.claimRecordID(ref: ref, zoneID: zoneID) == identifier,
                      let operation = record["operationID"] as? String,
                      let operationID = UUID(uuidString: operation),
                      let source = record["sourceInstallationID"] as? String,
                      !source.isEmpty,
                      let createdAt = record["createdAt"] as? Date,
                      claims[ref] == nil else {
                    throw CloudAlertTransportError.invalidServerResponse(identifier.recordName)
                }
                if let knownSource = sourceByOperation[operationID], knownSource != source {
                    throw CloudAlertTransportError.invalidServerResponse("Claims for one operation have different source installations")
                }
                sourceByOperation[operationID] = source
                claims[ref] = CloudAlertClaim(ref: ref, operationID: operationID,
                                               sourceInstallationID: source, createdAt: createdAt)
            case .failure(let error as CKError) where error.code == .unknownItem:
                continue
            case .failure(let error):
                throw Self.map(error)
            }
        }
        return claims
    }

    func createAtomically(intent: CloudAlertIntent, stories: [CloudAlertStory]) async throws {
        guard !stories.isEmpty else { throw CloudAlertTransportError.emptyIntent }
        let claimRecords = stories.map { story -> CKRecord in
            let record = CKRecord(recordType: Self.claimRecordType,
                                  recordID: Self.claimRecordID(ref: story.ref, zoneID: zoneID))
            record["ref"] = story.ref as CKRecordValue
            record["operationID"] = intent.id.uuidString as CKRecordValue
            record["sourceInstallationID"] = intent.sourceInstallationID as CKRecordValue
            record["createdAt"] = intent.createdAt as CKRecordValue
            return record
        }
        let eventID = Self.eventRecordID(operationID: intent.id, refs: stories.map(\.ref), zoneID: zoneID)
        let event = CKRecord(recordType: Self.eventRecordType, recordID: eventID)
        event["operationID"] = intent.id.uuidString as CKRecordValue
        event["sourceInstallationID"] = intent.sourceInstallationID as CKRecordValue
        event["ownerID"] = intent.ownerID.uuidString as CKRecordValue
        event["ownerName"] = intent.ownerName as CKRecordValue
        event["ownerKind"] = (intent.isFeed ? "feed" : "topic") as CKRecordValue
        event[intent.isFeed ? "feedID" : "topicID"] = intent.ownerID.uuidString as CKRecordValue
        // Keep the localization argument used by the existing alert strings.
        event["topicName"] = intent.ownerName as CKRecordValue
        event["isFeed"] = (intent.isFeed ? 1 : 0) as CKRecordValue
        event["articleRefs"] = stories.map(\.ref).joined(separator: "\n") as CKRecordValue
        event["headline"] = (stories.count == 1 ? stories[0].title : "\(stories[0].title) (+\(stories.count - 1) more)") as CKRecordValue
        event["storyCount"] = stories.count as CKRecordValue
        event["createdAt"] = intent.createdAt as CKRecordValue
        event["expiresAt"] = intent.expiresAt as CKRecordValue
        if intent.isFeed { event["feedURL"] = stories[0].feedURL as CKRecordValue }

        let records = claimRecords + [event]
        do {
            let result = try await database.modifyRecords(saving: records, deleting: [],
                                                          savePolicy: .ifServerRecordUnchanged,
                                                          atomically: true)
            let expected = Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, $0.recordType) })
            guard Set(result.saveResults.keys) == Set(expected.keys), result.deleteResults.isEmpty else {
                throw CloudAlertTransportError.invalidServerResponse("Atomic save returned an incomplete result")
            }
            for (identifier, recordType) in expected {
                guard case .success(let saved)? = result.saveResults[identifier],
                      saved.recordID == identifier, saved.recordType == recordType else {
                    if case .failure(let error)? = result.saveResults[identifier] { throw Self.map(error) }
                    throw CloudAlertTransportError.invalidServerResponse(identifier.recordName)
                }
            }
            // This device owns these records now; the sync manager's launch
            // sweep deletes them once their retention passes.
            OwnedAlertRecordLedger.record(
                claims: claimRecords.map(\.recordID.recordName),
                event: eventID.recordName
            )
        } catch let error as CloudAlertTransportError {
            throw error
        } catch {
            throw Self.map(error)
        }
    }

    static func claimRecordID(ref: String, zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: "alert_claim_v2_" + digest(ref), zoneID: zoneID)
    }

    static func eventRecordID(operationID: UUID, refs: [String], zoneID: CKRecordZone.ID) -> CKRecord.ID {
        let identity = operationID.uuidString + "\n" + refs.sorted().joined(separator: "\n")
        return CKRecord.ID(recordName: "alert_v2_" + digest(identity), zoneID: zoneID)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func map(_ error: Error) -> CloudAlertTransportError {
        guard let cloudError = error as? CKError else { return .indeterminateWrite }
        switch cloudError.code {
        case .serverRecordChanged, .batchRequestFailed, .partialFailure:
            return .conflict
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .resultsTruncated:
            return .unavailable(cloudError.localizedDescription)
        default:
            return .indeterminateWrite
        }
    }
}

/// V2 alert records this installation created, with their creation times, so
/// the sync manager's sweep can delete them once they have served their
/// purpose. Events only need to outlive delivery (48h); claims are the
/// cross-device dedupe key and must outlive the notification ledger's
/// retention, or a late device could re-claim and re-announce a story.
enum OwnedAlertRecordLedger {
    static let defaultsKey = "ownTopicAlertRecords"
    static let eventRetention: TimeInterval = 48 * 60 * 60
    /// Matches NotificationLedger.retention (7 days); literal because the
    /// ledger is main-actor isolated and this runs on the transport.
    static let claimRetention: TimeInterval = 7 * 24 * 60 * 60
    private static let lock = NSLock()

    static func retention(forRecordName name: String) -> TimeInterval {
        name.hasPrefix("alert_claim_v2_") ? claimRetention : eventRetention
    }

    static func record(claims: [String], event: String, at date: Date = Date(),
                       defaults: UserDefaults = .standard) {
        lock.lock(); defer { lock.unlock() }
        var owned = defaults.dictionary(forKey: defaultsKey) as? [String: Date] ?? [:]
        for name in claims + [event] where owned[name] == nil { owned[name] = date }
        defaults.set(owned, forKey: defaultsKey)
    }

    /// Removes and returns the record names past their retention.
    static func takeExpired(now: Date = Date(), defaults: UserDefaults = .standard) -> [String] {
        lock.lock(); defer { lock.unlock() }
        var owned = defaults.dictionary(forKey: defaultsKey) as? [String: Date] ?? [:]
        let expired = owned.filter { now.timeIntervalSince($0.value) > retention(forRecordName: $0.key) }.map(\.key)
        guard !expired.isEmpty else { return [] }
        for name in expired { owned[name] = nil }
        defaults.set(owned, forKey: defaultsKey)
        return expired.sorted()
    }
}
