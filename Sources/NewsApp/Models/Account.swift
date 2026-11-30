import Foundation

/// Which sync service backs an account. One case per API family: the
/// Google Reader compatible family (FreshRSS, BazQux, The Old Reader) shares
/// `.greader`, with `Account.serverURL` distinguishing the host.
enum AccountKind: String, Codable, CaseIterable, Sendable {
    case local          // implicit, always exists
    case feedbin
    case greader        // FreshRSS, BazQux, The Old Reader (serverURL distinguishes)
    case inoreader      // reserved: kept decodable, not offered in the UI yet
    case newsblur
    // case feedly      // reserved
}

/// A configured sync-service account. The service owns the subscription list
/// and read/star state for its feeds; the app pulls entries and pushes state
/// changes back through the account's `SyncEngine`.
///
/// The local library is represented by an implicit account
/// (`Account.localAccountID`) that is never persisted and never removable;
/// only service accounts live in accounts.json.
struct Account: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var kind: AccountKind
    var label: String            // "Feedbin (you@…)" / "FreshRSS (rss.example.com)"
    var serverURL: URL?          // greader family; nil for hosted services
    var username: String?
    var isEnabled: Bool
    var lastSyncedAt: Date?
    var lastSyncError: String?
    // Secrets (passwords, OAuth tokens, ClientLogin tokens) live in the
    // Keychain keyed by account id (see AccountCredentialStore), never in
    // this struct or on disk.

    init(
        id: UUID = UUID(),
        kind: AccountKind,
        label: String,
        serverURL: URL? = nil,
        username: String? = nil,
        isEnabled: Bool = true,
        lastSyncedAt: Date? = nil,
        lastSyncError: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.serverURL = serverURL
        self.username = username
        self.isEnabled = isEnabled
        self.lastSyncedAt = lastSyncedAt
        self.lastSyncError = lastSyncError
    }

    /// Fixed identity of the implicit local account. `Feed.accountID == nil`
    /// means this account; the constant exists so UI selection and grouping
    /// can treat "local" like any other account without a second code path.
    static let localAccountID = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!

    /// The always-present local library, synthesized rather than persisted.
    #if os(iOS)
    private static let localLabel = "On This Device"
    #else
    private static let localLabel = "On My Mac"
    #endif
    static let local = Account(
        id: localAccountID,
        kind: .local,
        label: localLabel
    )

    var isLocal: Bool { kind == .local }

    /// User-facing name showing just the service identity — the credential
    /// (email/host) stays in Manage Sources and hover help. Labels default
    /// to "Service (credential)", so a trailing parenthetical is stripped.
    var sidebarDisplayName: String {
        guard !isLocal else { return label }
        if let paren = label.firstIndex(of: "(") {
            let name = label[..<paren].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { return name }
        }
        return label
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case label
        case serverURL
        case username
        case isEnabled
        case lastSyncedAt
        case lastSyncError
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(AccountKind.self, forKey: .kind)
        label = try container.decode(String.self, forKey: .label)
        serverURL = try container.decodeIfPresent(URL.self, forKey: .serverURL)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        lastSyncedAt = try container.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
        lastSyncError = try container.decodeIfPresent(String.self, forKey: .lastSyncError)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(label, forKey: .label)
        try container.encodeIfPresent(serverURL, forKey: .serverURL)
        try container.encodeIfPresent(username, forKey: .username)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encodeIfPresent(lastSyncedAt, forKey: .lastSyncedAt)
        try container.encodeIfPresent(lastSyncError, forKey: .lastSyncError)
    }
}
