import Foundation

// MARK: - Wire types
//
// This file is the seam Phase 1 implements. A conforming engine (one per API
// family) translates its service's wire format into the three value types
// below; everything downstream — merge, dedupe, topics, notifications,
// persistence — is already wired and needs no per-engine work.

/// One subscription as the service reports it. `fetchSubscriptions` returns a
/// full snapshot; the sync pass diffs it against local feeds with the same
/// `accountID` (add/remove/rename to match, folders → categories).
struct ServiceSubscription: Equatable, Sendable {
    /// The service's identifier for the subscription (its feed id or stream
    /// id). Becomes `Feed.serviceFeedID` and is the diff key.
    var serviceFeedID: String
    var title: String
    var feedURL: URL
    var siteURL: URL?
    /// Service folders/tags, mapped to NewsApp categories scoped to the
    /// account's sidebar section.
    var folders: [String]
    var iconURL: URL?

    init(
        serviceFeedID: String,
        title: String,
        feedURL: URL,
        siteURL: URL? = nil,
        folders: [String] = [],
        iconURL: URL? = nil
    ) {
        self.serviceFeedID = serviceFeedID
        self.title = title
        self.feedURL = feedURL
        self.siteURL = siteURL
        self.folders = folders
        self.iconURL = iconURL
    }
}

/// One entry (story) as the service reports it.
///
/// Contract with the merge path: `feedEntry` maps this into the same
/// `FeedEntry` the RSS parser produces, and the sync pass feeds those through
/// `FeedStore.mergeEntries(entries:existing:feed:)` unchanged. That is the
/// whole integration — dedupe keys on `externalID` (what the item itself
/// said), topics evaluation and notifications fire on merge exactly as they
/// do for a direct fetch, and the resulting `Article` carries
/// `serviceEntryID` so read/star pushes can address the service's own id.
/// Engines must fill `externalID` with the item-level identity (guid/link)
/// and keep `serviceEntryID` as the service's id; when a service exposes no
/// item guid, fall back to the link, then to the service id.
struct ServiceEntry: Sendable {
    /// The service's entry id (numeric or long-form). Required — state
    /// pushes are addressed by it.
    var serviceEntryID: String
    /// Which subscription the entry belongs to (matches
    /// `ServiceSubscription.serviceFeedID` / `Feed.serviceFeedID`).
    var serviceFeedID: String
    /// Item-level identity as published (guid, falling back to link/service
    /// id). Dedupe and merge key on this, same as RSS.
    var externalID: String
    var title: String
    var link: String?
    var summary: String?
    var contentHTML: String?
    var author: String?
    var publishedAt: Date?
    var imageURL: String?
    /// Read/star state the service reported alongside the entry, when its
    /// API includes it in the stream (initial import applies these; the
    /// reconcile step covers everything else).
    var isRead: Bool?
    var isStarred: Bool?

    init(
        serviceEntryID: String,
        serviceFeedID: String,
        externalID: String,
        title: String,
        link: String? = nil,
        summary: String? = nil,
        contentHTML: String? = nil,
        author: String? = nil,
        publishedAt: Date? = nil,
        imageURL: String? = nil,
        isRead: Bool? = nil,
        isStarred: Bool? = nil
    ) {
        self.serviceEntryID = serviceEntryID
        self.serviceFeedID = serviceFeedID
        self.externalID = externalID
        self.title = title
        self.link = link
        self.summary = summary
        self.contentHTML = contentHTML
        self.author = author
        self.publishedAt = publishedAt
        self.imageURL = imageURL
        self.isRead = isRead
        self.isStarred = isStarred
    }

    /// The merge-path representation. `FeedStore.mergeEntries` consumes this
    /// exactly like a parsed RSS item.
    var feedEntry: FeedEntry {
        FeedEntry(
            externalID: externalID,
            title: title,
            link: link,
            summary: summary,
            contentHTML: contentHTML,
            author: author,
            publishedAt: publishedAt,
            imageURL: imageURL,
            serviceEntryID: serviceEntryID
        )
    }
}

/// Opaque incremental-sync position. Each engine encodes whatever its API
/// pages by (a timestamp, a continuation token, per-feed marks) into the
/// payload; nothing outside the engine interprets it.
struct SyncCursor: Codable, Equatable, Sendable {
    /// Engine-defined serialized state.
    var payload: String

    init(payload: String) {
        self.payload = payload
    }

    /// Convenience for engines whose cursor state is itself Codable.
    init?(encoding value: some Encodable) {
        guard let data = try? JSONEncoder().encode(value),
              let string = String(data: data, encoding: .utf8) else { return nil }
        self.payload = string
    }

    func decoded<T: Decodable>(_ type: T.Type) -> T? {
        try? JSONDecoder().decode(type, from: Data(payload.utf8))
    }
}

/// One queued state push, persisted in sync_queue.json so a force-quit loses
/// nothing (PRD §6.4). State ops batch entry ids; subscription ops carry
/// their arguments in `payload`.
struct SyncOperation: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case markRead
        case markUnread
        case star
        case unstar
        case subscribe
        case unsubscribe
        case rename
        case setFolders
    }

    var id: UUID
    var accountID: UUID
    var kind: Kind
    /// Batched for state ops (every supported API accepts batched ids).
    var serviceEntryIDs: [String]
    /// urls, names, folder lists for subscription ops. Keys:
    /// "url", "feedID" (serviceFeedID), "name", "folders" (JSON array).
    var payload: [String: String]
    var createdAt: Date
    var attempts: Int

    init(
        id: UUID = UUID(),
        accountID: UUID,
        kind: Kind,
        serviceEntryIDs: [String] = [],
        payload: [String: String] = [:],
        createdAt: Date = Date(),
        attempts: Int = 0
    ) {
        self.id = id
        self.accountID = accountID
        self.kind = kind
        self.serviceEntryIDs = serviceEntryIDs
        self.payload = payload
        self.createdAt = createdAt
        self.attempts = attempts
    }

    /// Whether this is a batched read/star state push (the coalescable kinds).
    var isStateOperation: Bool {
        switch kind {
        case .markRead, .markUnread, .star, .unstar: return true
        case .subscribe, .unsubscribe, .rename, .setFolders: return false
        }
    }

    /// The kind that undoes this one; enqueuing an op for an entry cancels
    /// the entry out of a pending opposite op instead of pushing both.
    var oppositeKind: Kind? {
        switch kind {
        case .markRead: return .markUnread
        case .markUnread: return .markRead
        case .star: return .unstar
        case .unstar: return .star
        case .subscribe, .unsubscribe, .rename, .setFolders: return nil
        }
    }
}

// MARK: - Subscription-op payload accessors
//
// The payload keys are a persistence detail of the queue's Codable format;
// engines read them through these typed accessors so the key names and
// decoding live in one place. Each returns nil on a missing or malformed
// value — replay silently skips such an op rather than failing the batch,
// the queue's long-standing behavior.
extension SyncOperation {
    /// The feed URL a subscribe op targets ("url").
    var subscribeURL: URL? {
        payload["url"].flatMap(URL.init(string:))
    }

    /// The serviceFeedID an unsubscribe/rename/setFolders op targets
    /// ("feedID").
    var payloadFeedID: String? {
        payload["feedID"]
    }

    /// The new title a rename op carries ("name").
    var renameName: String? {
        payload["name"]
    }

    /// The folder list a setFolders op carries ("folders", a JSON-encoded
    /// string array).
    var folderList: [String]? {
        guard let json = payload["folders"] else { return nil }
        return try? JSONDecoder().decode([String].self, from: Data(json.utf8))
    }
}

// MARK: - Errors

/// Failures engines surface to the sync pass and the operation queue. The
/// queue keys its pause behavior off these: `.authenticationRequired` (a
/// 401) and `.serviceAccessRequired` pause behind the appropriate user
/// action, `.rateLimited` defers without burning attempts, and anything else
/// counts as a retryable attempt under exponential backoff.
enum SyncEngineError: Error, Equatable {
    /// Why a service accepted the sign-in but still refused account access.
    /// Kept structured so engines can preserve provider-specific signals
    /// (BazQux exposes exact trial/subscription headers) while every UI
    /// surface shares the same actionable wording.
    enum AccessReason: Equatable {
        case accessDenied
        case accountInactive
        case trialExpired
        case subscriptionExpired
    }

    /// Credentials rejected (HTTP 401 or the service's equivalent). Recovery
    /// is re-authentication, not retry.
    case authenticationRequired
    /// Credentials were accepted, but the account or plan cannot use sync.
    /// Recovery happens on the service (billing/account settings), not by
    /// repeatedly asking the user for the same password.
    case serviceAccessRequired(service: String, reason: AccessReason)
    /// The service asked us to back off; retry after the given date when the
    /// response exposed one.
    case rateLimited(until: Date?)
    /// The service replied but with something the engine couldn't use.
    case invalidResponse(String)
    /// No engine is registered for the account's kind (Phase 0 state, or a
    /// kind newer than this build).
    case engineUnavailable
}

/// Every place these errors render (account rows, the detail sheet,
/// credential forms, persisted lastSyncError) reads `errorDescription`;
/// without this conformance the NSError bridge string ("The operation
/// couldn't be completed…") reached the UI.
extension SyncEngineError: LocalizedError {
    /// The paused phrasing PRD §6.7 specifies for rate limiting. Shared by
    /// the account status mapping and `errorDescription` so the row, the
    /// detail sheet, and any logged description all agree.
    static func pausedDescription(until: Date?) -> String {
        if let until {
            return "Paused until \(until.formatted(date: .omitted, time: .shortened))"
        }
        return "Paused, retrying later"
    }

    var errorDescription: String? {
        switch self {
        case .authenticationRequired:
            return "Sign in again to continue syncing."
        case .serviceAccessRequired(let service, let reason):
            switch reason {
            case .accessDenied:
                return "\(service) accepted your sign-in but denied sync access. Check your account or service settings."
            case .accountInactive:
                return "\(service) accepted your sign-in, but the account is inactive. Check your subscription or billing to continue syncing."
            case .trialExpired:
                return "\(service) accepted your sign-in, but the trial has expired. Subscribe to continue syncing."
            case .subscriptionExpired:
                return "\(service) accepted your sign-in, but the subscription has expired. Renew it to continue syncing."
            }
        case .rateLimited(let until):
            return Self.pausedDescription(until: until)
        case .invalidResponse:
            // The associated detail (HTTP status, parse context) is for
            // logs; users get one clear sentence.
            return "The service returned an unexpected response."
        case .engineUnavailable:
            return "Sync for this account type isn't available yet."
        }
    }
}

// MARK: - Engine protocol

/// One conforming engine per API family (PRD §6.2). Engines are stateless
/// value-style clients: every call receives the `Account` (identity, server
/// URL, username) and reads its secrets from the Keychain via
/// AccountCredentialStore; long-lived state (cursors, queued ops) lives
/// outside the engine.
protocol SyncEngine: Sendable {
    // Validate credentials / mint tokens. Called on add and on 401 recovery.
    func authenticate(account: Account) async throws

    // Pull the subscription list + folders. Returns full snapshot.
    func fetchSubscriptions(account: Account) async throws -> [ServiceSubscription]

    // Pull entries newer than the cursor (per-feed or global stream,
    // whatever the API prefers). Returns entries + next cursor.
    func fetchEntries(account: Account, cursor: SyncCursor?) async throws -> (entries: [ServiceEntry], cursor: SyncCursor)

    // Full id sets for reconciliation.
    func fetchUnreadIDs(account: Account) async throws -> Set<String>
    func fetchStarredIDs(account: Account) async throws -> Set<String>

    // State pushes, batched.
    func apply(_ operations: [SyncOperation], account: Account) async throws

    // Subscription management.
    func subscribe(url: URL, account: Account) async throws -> ServiceSubscription
    func unsubscribe(feedID: String, account: Account) async throws
    func rename(feedID: String, to name: String, account: Account) async throws
    func setFolders(feedID: String, folders: [String], account: Account) async throws
}

// MARK: - Capabilities

/// How much folder editing a service can express (PRD §5.3: where an API
/// can't represent an edit, the UI hides it rather than failing). The Old
/// Reader models folders as a single location per feed; everything else
/// composes memberships freely.
enum FolderEditCapability: Sendable, Equatable {
    case multipleFolders
    case singleFolder
}

/// Optional per-account capability surface. Engines whose services have no
/// restrictions simply don't conform — callers treat a non-conforming engine
/// as fully capable.
protocol FolderCapabilityReporting {
    func folderEditCapability(for account: Account) -> FolderEditCapability
}

// MARK: - Registry

/// AccountKind → engine lookup. Phase 1 registers `FeedbinEngine` and
/// `GReaderEngine` here (in AccountsStore's registry setup); until a kind has
/// an engine, its accounts no-op with an "unavailable" status and its
/// credential form shows a coming-soon state.
@MainActor
final class SyncEngineRegistry {
    private var engines: [AccountKind: any SyncEngine] = [:]

    func register(_ engine: any SyncEngine, for kind: AccountKind) {
        engines[kind] = engine
    }

    func engine(for kind: AccountKind) -> (any SyncEngine)? {
        engines[kind]
    }

    /// Kinds a user can add an account for right now. Drives the Add Account
    /// picker's enabled/coming-soon split.
    var registeredKinds: Set<AccountKind> {
        Set(engines.keys)
    }
}
