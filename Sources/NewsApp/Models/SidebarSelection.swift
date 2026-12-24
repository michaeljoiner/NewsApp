import Foundation

enum SidebarSelection: Hashable {
    case list(UUID)
    case feed(UUID)
    /// A category header. `accountID` scopes it to one account's sidebar
    /// section — the same name legitimately exists in several accounts
    /// ("Other" almost always does), and an unscoped name would select all
    /// of them at once. nil is the single-account sidebar's global grouping.
    case category(String, accountID: UUID?)
    /// An account section header: all of that account's articles, aggregated.
    /// Keyboard navigation lands here so a collapsed account is still
    /// reachable (and visibly highlighted) instead of skipped wholesale.
    case account(UUID)
    case topic(UUID)
    // Radio
    case radioBrowse
    case radioStation(UUID)
    case radioCategory(RadioCategory)
    case radioFavorites
    case radioUserStations

    /// What a sidebar selection covers for a bulk action. No selection shows
    /// All Feeds, so it acts on All Feeds.
    @MainActor static func bulkActionScope(for selection: SidebarSelection?) -> SidebarSelection {
        selection ?? .list(FeedStore.allFeedsID)
    }

    var listID: UUID? {
        if case .list(let id) = self { return id }
        return nil
    }

    var feedID: UUID? {
        if case .feed(let id) = self { return id }
        return nil
    }

    var categoryName: String? {
        if case .category(let name, _) = self { return name }
        return nil
    }

    var topicID: UUID? {
        if case .topic(let id) = self { return id }
        return nil
    }

    var radioStationID: UUID? {
        if case .radioStation(let id) = self { return id }
        return nil
    }
}
