import XCTest
@testable import NewsApp

/// Account-scoped category selection: the same category name ("Other"
/// almost always) exists in several account sections at once, so a
/// name-only `.category` selection highlighted every same-named header
/// simultaneously and made keyboard navigation's firstIndex-based stepping
/// loop back to the first duplicate.
@MainActor
final class SidebarSelectionScopingTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories = []
        super.tearDown()
    }

    private func makeStore() -> FeedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SidebarSelectionScopingTests-\(UUID().uuidString)", isDirectory: true)
        tempDirectories.append(directory)
        let persistence = PersistenceStore(baseURL: directory)
        return FeedStore(
            persistence: persistence,
            contentStore: ArticleContentStore(directory: directory.appendingPathComponent("content", isDirectory: true)),
            accounts: AccountsStore(persistence: persistence, credentialStore: InMemoryAccountCredentialStore())
        )
    }

    private func makeFeed(named name: String, account: Account) -> Feed {
        Feed(
            name: name,
            feedURL: URL(string: "https://service.example.com/\(UUID().uuidString).xml")!,
            accountID: account.id,
            serviceFeedID: "feed/\(name)"
        )
    }

    /// Two accounts, both with an uncategorized feed (grouped under "Other"):
    /// the keyboard-navigation item list must keep the two "Other" headers
    /// distinct, or arrowing through the second one jumps back to the first.
    func testSameCategoryNameInTwoAccountsYieldsDistinctSidebarItems() {
        let store = makeStore()
        let first = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
        let second = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (other)")
        store.feeds = [makeFeed(named: "One", account: first), makeFeed(named: "Two", account: second)]

        let items = store.orderedSidebarItems(
            settings: SettingsStore(),
            radioEnabled: false,
            hasRadioFavorites: false,
            hasUserStations: false
        )

        XCTAssertTrue(items.contains(.category("Other", accountID: first.id)))
        XCTAssertTrue(items.contains(.category("Other", accountID: second.id)))
        XCTAssertEqual(items.count, Set(items).count,
                       "Sidebar items must be unique — keyboard navigation steps by firstIndex(of:)")
    }

    /// A collapsed account hides its contents but keeps its header row in the
    /// keyboard walk — otherwise the whole section is unreachable by arrow keys.
    func testCollapsedAccountKeepsHeaderButHidesContents() {
        let store = makeStore()
        let account = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
        store.feeds = [makeFeed(named: "One", account: account)]
        let settings = SettingsStore()
        settings.collapsedAccountIDs = []
        defer { settings.collapsedAccountIDs = [] }

        let expanded = store.orderedSidebarItems(
            settings: settings, radioEnabled: false, hasRadioFavorites: false, hasUserStations: false
        )
        XCTAssertTrue(expanded.contains(.account(account.id)))
        XCTAssertTrue(expanded.contains(.category("Other", accountID: account.id)))

        settings.collapsedAccountIDs = [account.id.uuidString]
        let collapsed = store.orderedSidebarItems(
            settings: settings, radioEnabled: false, hasRadioFavorites: false, hasUserStations: false
        )
        XCTAssertTrue(collapsed.contains(.account(account.id)),
                      "Collapsed account header must stay reachable by keyboard")
        XCTAssertFalse(collapsed.contains(.category("Other", accountID: account.id)),
                       "Collapsed account contents are not visible, so not navigable")
    }

    /// Selecting an account header shows that account's whole library and
    /// nothing from other accounts.
    func testAccountSelectionAggregatesOnlyThatAccountsArticles() {
        let store = makeStore()
        let first = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
        let second = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (other)")
        let feedInFirst = makeFeed(named: "One", account: first)
        let feedInSecond = makeFeed(named: "Two", account: second)
        store.feeds = [feedInFirst, feedInSecond]
        store.articlesByFeed = [
            feedInFirst.id: [Article(feedID: feedInFirst.id, externalID: "a-1", title: "From first")],
            feedInSecond.id: [Article(feedID: feedInSecond.id, externalID: "a-2", title: "From second")],
        ]

        XCTAssertEqual(store.articles(for: .account(first.id)).map(\.title), ["From first"])
        XCTAssertEqual(store.articles(for: .account(second.id)).map(\.title), ["From second"])
    }

    /// Selecting a category inside one account's section shows only that
    /// account's feeds; the nil-account selection keeps the single-account
    /// sidebar's aggregate behavior.
    func testCategorySelectionScopedToAccountFiltersArticles() {
        let store = makeStore()
        let first = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (test)")
        let second = store.accountsStore.addAccount(kind: .feedbin, label: "Feedbin (other)")
        let feedInFirst = makeFeed(named: "One", account: first)
        let feedInSecond = makeFeed(named: "Two", account: second)
        store.feeds = [feedInFirst, feedInSecond]
        store.articlesByFeed = [
            feedInFirst.id: [Article(feedID: feedInFirst.id, externalID: "a-1", title: "From first")],
            feedInSecond.id: [Article(feedID: feedInSecond.id, externalID: "a-2", title: "From second")],
        ]

        let scoped = store.articles(for: .category("Other", accountID: first.id))
        XCTAssertEqual(scoped.map(\.title), ["From first"])

        let aggregate = store.articles(for: .category("Other", accountID: nil))
        XCTAssertEqual(Set(aggregate.map(\.title)), ["From first", "From second"])
    }
}
