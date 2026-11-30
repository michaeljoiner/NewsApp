import SwiftUI

// MARK: - Provider catalog

/// One row of the Add Account picker. Providers are the user-facing services;
/// several share an `AccountKind` (the Google Reader compatible family maps
/// to `.greader`, distinguished by server URL). Inoreader is reserved in the
/// data model but not offered here yet.
enum AccountProvider: String, CaseIterable, Identifiable {
    case feedbin
    case bazqux
    case theOldReader
    case newsblur
    case freshrss

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .feedbin: return "Feedbin"
        case .bazqux: return "BazQux"
        case .theOldReader: return "The Old Reader"
        case .newsblur: return "NewsBlur"
        case .freshrss: return "FreshRSS"
        }
    }

    var kind: AccountKind {
        switch self {
        case .feedbin: return .feedbin
        case .bazqux, .theOldReader, .freshrss: return .greader
        case .newsblur: return .newsblur
        }
    }

    /// Grouping in the picker sheet: hosted services vs. your own server.
    var isSelfHosted: Bool { self == .freshrss }

    /// Hosted GReader-family services have a fixed endpoint; FreshRSS asks
    /// for the user's server.
    var fixedServerURL: URL? {
        switch self {
        case .bazqux: return URL(string: "https://bazqux.com")
        case .theOldReader: return URL(string: "https://theoldreader.com")
        default: return nil
        }
    }

    var asksForServerURL: Bool { self == .freshrss }

    var usernameLabel: String {
        switch self {
        case .feedbin: return "Email"
        case .theOldReader: return "Email"
        case .bazqux, .newsblur, .freshrss: return "Username"
        }
    }

    var secretLabel: String {
        self == .freshrss ? "API Password" : "Password"
    }

    var iconSystemName: String {
        isSelfHosted ? "server.rack" : "cloud"
    }

    /// One quiet line under the picker row, so people know what the name is
    /// before they tap it.
    var blurb: String {
        switch self {
        case .feedbin, .bazqux, .theOldReader: return "Hosted feed sync service"
        case .newsblur: return "Hosted feed sync service, open source"
        case .freshrss: return "Feed sync from your own server"
        }
    }

    /// Extra guidance under the credential fields where a service needs it.
    var credentialFootnote: String? {
        switch self {
        case .freshrss:
            return "Use the API password from your FreshRSS profile, not the login password. API access must be enabled on the server."
        default:
            return nil
        }
    }

    /// Direct recovery destination for providers that expose a stable
    /// account-access page. Shown in account details even before an error so
    /// a billing problem never sends the user back through password entry.
    var accessManagementLink: (label: String, url: URL)? {
        switch self {
        case .feedbin:
            return (
                "Manage Feedbin Subscription…",
                URL(string: "https://feedbin.com/settings/billing")!
            )
        default:
            return nil
        }
    }

    /// The provider a stored account was created from — needed when a sheet
    /// (credential update) starts from an Account rather than a picker row.
    /// GReader accounts resolve by host; an unrecognized host is self-hosted.
    /// This is the one place UI code sniffs a GReader host (contains-based,
    /// looser than the engine's dialect detection, which governs sync).
    static func matching(_ account: Account) -> AccountProvider? {
        switch account.kind {
        case .local, .inoreader: return nil
        case .feedbin: return .feedbin
        case .newsblur: return .newsblur
        case .greader:
            let host = account.serverURL?.host?.lowercased() ?? ""
            if host.contains("bazqux") { return .bazqux }
            if host.contains("theoldreader") { return .theOldReader }
            return .freshrss
        }
    }

    /// Sidebar identity: one glyph and a muted tint per service so accounts
    /// scan apart at a glance — hue to scan by, not a rainbow. Local and
    /// Inoreader have no provider row, so `Account` supplies their identity.
    var sidebarGlyph: String {
        switch self {
        case .feedbin: return "f.circle.fill"
        case .bazqux: return "b.circle.fill"
        case .theOldReader: return "o.circle.fill"
        case .newsblur: return "n.circle.fill"
        case .freshrss: return "leaf.circle.fill"
        }
    }

    var sidebarTint: Color {
        switch self {
        case .feedbin: return .indigo
        case .bazqux: return .orange
        case .theOldReader: return .brown
        case .newsblur: return .teal
        case .freshrss: return .green
        }
    }
    static func normalizedServerURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate), let host = url.host, !host.isEmpty,
              url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else { return nil }
        return url
    }

    static func validationMessage(for error: Error, provider: AccountProvider) -> String {
        if let engineError = error as? SyncEngineError {
            switch engineError {
            case .authenticationRequired:
                return "Sign-in failed. Check your \(provider.usernameLabel.lowercased()) and \(provider.secretLabel.lowercased())."
            case .serviceAccessRequired:
                return engineError.localizedDescription
            case .rateLimited:
                return "\(provider.displayName) is asking us to slow down. Try again in a few minutes."
            case .invalidResponse:
                return provider.asksForServerURL
                    ? "The server gave an unexpected response. Check the server URL and that API access is enabled."
                    : "\(provider.displayName) gave an unexpected response. Try again later."
            case .engineUnavailable:
                return "\(provider.displayName) sync isn't available in this version."
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "You appear to be offline. Check your connection and try again."
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut, .secureConnectionFailed:
                return provider.asksForServerURL
                    ? "Can't reach the server. Check the server URL."
                    : "Can't reach \(provider.displayName). Try again in a moment."
            default:
                return "The connection failed. Try again."
            }
        }
        return error.localizedDescription
    }
}
