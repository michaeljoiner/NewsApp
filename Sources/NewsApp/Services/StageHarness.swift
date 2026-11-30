#if os(macOS)
import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    /// Local re-broadcast of a stage command (object: the command string) for
    /// the views that own the state a command touches. Never posted unless
    /// the process was launched with SCREENSHOT_STAGE=1.
    static let stageViewCommand = Notification.Name("com.example.newsapp.stage.view")
}

/// Hands-free UI test harness. Inert unless the process was launched with
/// `SCREENSHOT_STAGE=1`, which shipping builds never are.
///
/// A script posts a `DistributedNotificationCenter` notification named
/// `com.example.newsapp.stage.<bundle id>` (scoped so parallel test
/// copies only hear their own commands) whose object is the command string
/// (optionally prefixed `@<tag> ` to name its ack file). Commands that need
/// only the stores or AppKit run here; the rest are re-broadcast locally on
/// `.stageViewCommand` for the views that own the state (see
/// `MainSplitView.handleStageCommand`). Every command is acknowledged by
/// writing `Data/tmp/ack-<seq or tag>.txt` and `ack-latest.txt`.
@MainActor
final class StageHarness {
    static let shared = StageHarness()
    static let enabled = ProcessInfo.processInfo.environment["SCREENSHOT_STAGE"] == "1"
    static let commandName = Notification.Name(
        "com.example.newsapp.stage.\(Bundle.main.bundleIdentifier ?? "unknown")"
    )

    /// Settings tab / manager tab requested before their view exists; the
    /// view consumes it on appear.
    static var pendingSettingsTab: String?
    static var pendingManagerTab: String?
    /// Detail line a view-side handler wants in the ack (e.g. a reorder outcome).
    static var result: String?

    /// Commands arriving for views, as plain strings.
    static var viewCommands: AnyPublisher<String, Never> {
        NotificationCenter.default.publisher(for: .stageViewCommand)
            .compactMap { $0.object as? String }
            .eraseToAnyPublisher()
    }

    private weak var feedStore: FeedStore?
    private weak var settings: SettingsStore?
    private var observer: NSObjectProtocol?
    private var seq = 0

    private var tmpDir: String { NSHomeDirectory() + "/tmp" }

    func install(feedStore: FeedStore, settings: SettingsStore) {
        guard Self.enabled, observer == nil else { return }
        self.feedStore = feedStore
        self.settings = settings
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.commandName, object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.object as? String else { return }
            MainActor.assumeIsolated { self?.receive(raw) }
        }
    }

    // MARK: Dispatch

    private func receive(_ raw: String) {
        seq += 1
        let id = seq
        var command = raw
        var tag = String(id)
        if raw.hasPrefix("@"), let space = raw.firstIndex(of: " ") {
            tag = String(raw[raw.index(after: raw.startIndex)..<space])
            command = String(raw[raw.index(after: space)...])
        }
        Self.result = nil
        Task { @MainActor in
            var status = "ok"
            if let outcome = await self.run(command) {
                status = outcome
            } else {
                NotificationCenter.default.post(name: .stageViewCommand, object: command)
            }
            if let detail = Self.result {
                let failed = detail.hasPrefix("error") || detail.hasPrefix("rejected")
                status = failed ? detail : status + " " + detail
            }
            self.writeAck(tag: tag, seq: id, command: command, status: status)
        }
    }

    private func writeAck(tag: String, seq: Int, command: String, status: String) {
        try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        let body = "\(seq)\t\(command)\t\(status)\n"
        try? body.write(toFile: "\(tmpDir)/ack-\(tag).txt", atomically: true, encoding: .utf8)
        try? body.write(toFile: "\(tmpDir)/ack-latest.txt", atomically: true, encoding: .utf8)
    }

    /// Runs a store-/AppKit-level command. Returns the ack status, or nil when
    /// the command belongs to a view.
    private func run(_ command: String) async -> String? {
        guard let feedStore, let settings else { return "error: harness not installed" }
        let (name, arg) = Self.split(command)

        switch name {
        case "appearance":
            guard let mode = AppearanceMode(rawValue: arg) else { return "error: unknown appearance" }
            settings.appearanceMode = mode
        case "typography":
            guard let preset = TypographyPreset(rawValue: arg) else { return "error: unknown typography" }
            settings.applyPreset(preset)
        case "look":
            guard let look = StyleLook(rawValue: arg) else { return "error: unknown look" }
            settings.applyLook(look)
        case "typeScale":
            guard let value = Double(arg) else { return "error: bad number" }
            settings.typeScale = min(max(value, 0.75), 3.5)
        case "readerFontSize":
            guard let value = Double(arg) else { return "error: bad number" }
            settings.readerFontSize = value
        case "sort":
            guard let mode = SidebarSortMode(rawValue: arg) else { return "error: unknown sort mode" }
            settings.sidebarSortMode = mode
        case "unreadOnly":
            settings.sidebarFilterUnreadOnly = (arg == "1" || arg == "true")
        case "collapseAll":
            let categories = Array(feedStore.feedsByCategory().keys)
            let accounts = feedStore.accountsStore.hasServiceAccounts
                ? feedStore.accountsStore.allAccounts.map { $0.id.uuidString } : []
            settings.collapseAllSections(categories: categories, accountIDs: accounts,
                                         hasTopics: !feedStore.topics.isEmpty)
        case "offlineAccounts":
            // Quiet staging state: skip service-account sync (no credentials
            // in a staging copy) and clear any error/sync indicator.
            let enabled = !(arg == "0" || arg == "false")
            feedStore.accountsStore.offlineStaging = enabled
            if enabled {
                for account in feedStore.accountsStore.accounts {
                    feedStore.accountsStore.setStatus(.idle, for: account.id)
                }
            }
            return "ok offline=\(enabled)"
        case "collapseSection":
            // Collapse (or with "!name" expand) one account section by name.
            let expand = arg.hasPrefix("!")
            let target = expand ? String(arg.dropFirst()) : arg
            guard let account = feedStore.accountsStore.allAccounts.first(where: { $0.sidebarDisplayName == target }) else {
                return "error: unknown account"
            }
            var current = settings.collapsedAccountIDs
            if expand { current.remove(account.id.uuidString) } else { current.insert(account.id.uuidString) }
            settings.collapsedAccountIDs = current
        case "expandAll":
            settings.expandAllSections()
        case "refresh":
            await feedStore.refreshAll(force: true)
        case "markAllReadNow":
            let changed = feedStore.markAllAsRead(for: feedStore.selectedSidebarItem)
            return "ok marked=\(changed.count)"
        case "search":
            feedStore.uiState.searchText = arg
        case "radio":
            settings.radioEnabled = true
            feedStore.selectedSidebarItem = .radioBrowse
        case "loadStarterPack":
            return "ok added=\(feedStore.loadStarterPack())"
        case "completeOnboarding":
            settings.hasCompletedOnboarding = true
        case "resetOnboarding":
            settings.hasCompletedOnboarding = false
        case "openSettings":
            Self.pendingSettingsTab = arg.isEmpty ? nil : arg
            Self.openSettingsWindow()
            if !arg.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                NotificationCenter.default.post(name: .stageViewCommand, object: "settingsTab:\(arg)")
            }
            Self.pendingSettingsTab = nil
        case "closeSettings":
            for window in NSApp.windows where Self.isSettingsWindow(window) { window.close() }
        case "windowSize":
            let parts = arg.lowercased().split(separator: "x").compactMap { Double($0) }
            guard parts.count == 2, let window = Self.mainWindow() else { return "error: usage windowSize:<w>x<h>" }
            window.setContentSize(NSSize(width: parts[0], height: parts[1]))
        case "organizer":
            guard let driver = OrganizerStage.driver else { return "error: organizer not open" }
            return driver.stage(arg)
        case "dumpState":
            let file = arg.isEmpty ? "state" : arg
            dumpState(to: "\(tmpDir)/\(file).json", feedStore: feedStore, settings: settings)
        default:
            return nil
        }
        return "ok"
    }

    private static func split(_ command: String) -> (String, String) {
        guard let colon = command.firstIndex(of: ":") else { return (command, "") }
        return (String(command[..<colon]), String(command[command.index(after: colon)...]))
    }

    // MARK: Windows

    /// Triggers the app menu's Settings item (the Settings scene's own
    /// action, which opens or fronts its window), falling back to the
    /// responder-chain selector.
    private static func openSettingsWindow() {
        if let appMenu = NSApp.mainMenu?.items.first?.submenu,
           let index = appMenu.items.firstIndex(where: { $0.keyEquivalent == "," && $0.isEnabled }) {
            appMenu.performActionForItem(at: index)
        } else {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
    }

    static func isSettingsWindow(_ window: NSWindow) -> Bool {
        window.frameAutosaveName.localizedCaseInsensitiveContains("settings")
            || window.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
            || window.title.localizedCaseInsensitiveContains("settings")
    }

    /// The library window: the largest visible, non-settings, non-sheet window.
    static func mainWindow() -> NSWindow? {
        NSApp.windows
            .filter { $0.isVisible && !$0.isSheet && !isSettingsWindow($0) && $0.contentView != nil }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    // MARK: State dump

    private func dumpState(to path: String, feedStore: FeedStore, settings: SettingsStore) {
        let accounts = feedStore.accountsStore.allAccounts
        let localID = Account.localAccountID.uuidString
        let grouped = feedStore.feedsByCategory()
        let selected = feedStore.uiState.selectedArticleID
        let articles = feedStore.articlesByFeed.values.flatMap { $0 }

        var feedOrders: [String: [String]] = [:]
        for category in grouped.keys {
            let order = settings.feedOrder(accountID: localID, category: category)
            if !order.isEmpty { feedOrders[category] = order }
        }

        var scrollers = (total: 0, legacy: 0)
        func sweep(_ view: NSView) {
            if let scroll = view as? NSScrollView {
                scrollers.total += 1
                if scroll.scrollerStyle == .legacy { scrollers.legacy += 1 }
            }
            view.subviews.forEach(sweep)
        }
        NSApp.windows.compactMap(\.contentView).forEach(sweep)

        let windows: [[String: Any]] = NSApp.windows.map { window in
            [
                "windowNumber": window.windowNumber,
                "title": window.title,
                "isSheet": window.isSheet,
                "isVisible": window.isVisible,
                "isKey": window.isKeyWindow,
                "isSettings": Self.isSettingsWindow(window),
                "frame": NSStringFromRect(window.frame),
                "attachedSheet": window.attachedSheet?.windowNumber ?? NSNull(),
            ]
        }

        let state: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "onboardingComplete": settings.hasCompletedOnboarding,
            "appearance": settings.appearanceMode.rawValue,
            "typography": settings.typographyPreset.rawValue,
            "typeScale": settings.typeScale,
            "readerFontSize": settings.readerFontSize,
            "sortMode": settings.sidebarSortMode.rawValue,
            "unreadOnly": settings.sidebarFilterUnreadOnly,
            "selection": feedStore.selectedSidebarItem.map { String(describing: $0) } ?? "nil",
            "selectedArticleID": selected?.uuidString ?? NSNull(),
            "selectedArticleTitle": articles.first { $0.id == selected }?.title ?? NSNull(),
            "searchText": feedStore.uiState.searchText,
            "counts": [
                "feeds": feedStore.feeds.count,
                "enabledFeeds": feedStore.feeds.filter(\.isEnabled).count,
                "feedsWithArticles": feedStore.articlesByFeed.values.filter { !$0.isEmpty }.count,
                "articles": articles.count,
                "unreadArticles": articles.filter { !$0.isRead }.count,
                "categories": grouped.count,
                "topics": feedStore.topics.count,
                "accounts": accounts.count,
                "visibleSidebarRows": Self.sidebarRowCount() ?? NSNull(),
                "listedArticles": feedStore.sortedArticles(for: feedStore.selectedSidebarItem).count,
            ] as [String: Any],
            "customCategoryOrder": settings.customCategoryOrder,
            "customSidebarItemOrder": settings.customSidebarItemOrder.map(\.id),
            "customAccountOrder": settings.customAccountOrder,
            "categoryOrderLocal": settings.categoryOrder(forAccount: localID),
            "feedOrders": feedOrders,
            "collapsedCategories": settings.collapsedCategories.sorted(),
            "collapsedAccountIDs": settings.collapsedAccountIDs.sorted(),
            "topicsSectionCollapsed": settings.topicsSectionCollapsed,
            "feedCategories": Dictionary(
                feedStore.feeds.map { ($0.name + "|" + $0.id.uuidString.prefix(8), $0.categories) },
                uniquingKeysWith: { first, _ in first }),
            "topicNames": feedStore.topics.map(\.name),
            "accountNames": accounts.map(\.sidebarDisplayName),
            "scrollViews": scrollers.total,
            "legacyScrollers": scrollers.legacy,
            "windows": windows,
        ]
        try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// Row count of the sidebar's backing table in the library window.
    private static func sidebarRowCount() -> Int? {
        func find(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table.numberOfColumns > 0, table.numberOfRows > 0 { return table }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        // The first table in view order is the sidebar (leftmost column).
        return mainWindow()?.contentView.flatMap(find)?.numberOfRows
    }
}

#endif
