#if os(macOS)
import AppKit
import Combine
import SwiftUI
import WebKit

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
        case "key":
            return postKey(arg)
        case "capture":
            return await capture(arg)
        case "clearSelection":
            feedStore.selectedSidebarItem = nil
        case "typeSearch":
            // typeSearch:<text>[|<view command>] types into the toolbar field;
            // the view command runs before the typed query is committed.
            let parts = arg.split(separator: "|", maxSplits: 1).map(String.init)
            guard let text = parts.first, let field = Self.searchField(), let window = field.window,
                  window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
                return "error: no search field"
            }
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            try? await Task.sleep(for: .milliseconds(30))
            let committed = feedStore.uiState.searchText
            if parts.count > 1 { NotificationCenter.default.post(name: .stageViewCommand, object: parts[1]) }
            return "ok field=\(field.stringValue) committed=\(committed)"
        case "switchAudit":
            return await switchAudit(arg, feedStore: feedStore)
        case "sidebarWidth":
            // Moves the sidebar divider through the split view's delegate, so
            // the icon-rail snapping applies as it does to a drag.
            func findSplit(_ view: NSView) -> NSSplitView? {
                (view as? NSSplitView) ?? view.subviews.lazy.compactMap(findSplit).first
            }
            guard let width = Double(arg), let split = Self.mainWindow()?.contentView.flatMap(findSplit) else {
                return "error: usage sidebarWidth:<points>"
            }
            split.setPosition(width, ofDividerAt: 0)
            return "ok width=\(split.arrangedSubviews.first?.frame.width ?? -1)"
        case "scrollSettings":
            guard let window = NSApp.windows.first(where: { $0.isVisible && Self.isSettingsWindow($0) }),
                  let y = Double(arg) else { return "error: settings not open" }
            func tallest(_ view: NSView) -> [NSScrollView] {
                ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(tallest)
            }
            guard let scroll = window.contentView.map(tallest)?
                .max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else {
                return "error: nothing to scroll"
            }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            return "ok height=\(scroll.documentView?.frame.height ?? 0)"
        case "addTopic":
            // addTopic:<name>=<keyword>,<keyword>
            let halves = arg.split(separator: "=", maxSplits: 1).map(String.init)
            guard halves.count == 2 else { return "error: usage addTopic:<name>=<keywords>" }
            feedStore.addTopic(Topic(name: halves[0], keywords: halves[1].split(separator: ",").map(String.init)))
        case "addFeed":
            switch await feedStore.addFeed(from: arg, category: "Stage") {
            case .success(let feed): return "ok added=\(feed.name)"
            case .failure(let error): return "error: \(error.localizedDescription)"
            }
        case "probe":
            await probe(to: "\(tmpDir)/\(arg.isEmpty ? "probe" : arg).json", feedStore: feedStore)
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

    // MARK: Keys and captures

    /// `key:<keyCode>[,shift][,x<count>]` queues real key events for the
    /// library window, so they pass the app's key monitor and then the first
    /// responder. In-process only: needs no Accessibility permission and never
    /// reaches another app.
    private func postKey(_ arg: String) -> String {
        let parts = arg.split(separator: ",").map(String.init)
        guard let first = parts.first, let code = UInt16(first) else { return "error: usage key:<code>[,shift][,x<n>]" }
        guard let window = Self.mainWindow() else { return "error: no window" }
        let count = parts.first { $0.hasPrefix("x") }.flatMap { Int($0.dropFirst()) } ?? 1
        let characters: [UInt16: String] = [
            49: " ", 48: "\t", 36: "\r", 53: "\u{1B}",
            126: "\u{F700}", 125: "\u{F701}", 123: "\u{F702}", 124: "\u{F703}",
            115: "\u{F729}", 119: "\u{F72B}", 116: "\u{F72C}", 121: "\u{F72D}",
        ]
        guard let text = characters[code] else { return "error: unmapped key code" }
        for _ in 0..<min(max(count, 1), 100) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(
                    with: type, location: .zero,
                    modifierFlags: parts.contains("shift") ? .shift : [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil,
                    characters: text, charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
        }
        return "ok posted=\(count)"
    }

    /// `capture:<main|settings|sheet>:<name>` renders one window, web views
    /// included, to tmp/<name>.png without Screen Recording permission.
    private func capture(_ arg: String) async -> String {
        let (target, name) = Self.split(arg)
        let window: NSWindow? = switch target {
        case "main": Self.mainWindow()
        case "settings": NSApp.windows.first { $0.isVisible && Self.isSettingsWindow($0) }
        case "sheet": NSApp.windows.compactMap(\.attachedSheet).first
        default: nil
        }
        guard let root = window?.contentView, let layer = root.layer, !name.isEmpty else {
            return "error: no such window"
        }
        let scale = window?.backingScaleFactor ?? 2
        let size = root.bounds.size
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return "error: no context"
        }
        context.scaleBy(x: scale, y: scale)
        context.saveGState()
        // Hosting views draw from the top down; a bitmap context is bottom up.
        if root.isFlipped {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        layer.render(in: context)
        context.restoreGState()

        for web in Self.webViews(in: root) {
            guard let shot = try? await web.takeSnapshot(configuration: nil),
                  let image = shot.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            var frame = web.convert(web.bounds, to: root)
            if root.isFlipped { frame.origin.y = size.height - frame.maxY }
            context.draw(image, in: frame)
        }
        guard let image = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            return "error: no image"
        }
        try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        try? png.write(to: URL(fileURLWithPath: "\(tmpDir)/\(name).png"))
        return "ok"
    }

    /// The toolbar's search field; it lives outside the content view.
    private static func searchField() -> NSTextField? {
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "Search" { return field }
            return view.subviews.lazy.compactMap(find).first
        }
        return mainWindow()?.contentView?.superview.flatMap(find)
    }

    /// switchAudit:<first>-<last>[,frames] opens those stories one straight
    /// after another and records the reader document's text at several moments
    /// after each switch, to catch the previous story showing through. With
    /// `frames`, the window is captured at each moment too.
    private func switchAudit(_ arg: String, feedStore: FeedStore) async -> String {
        let options = arg.split(separator: ",")
        let bounds = (options.first ?? "").split(separator: "-").compactMap { Int($0) }
        let list = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
        guard bounds.count == 2, bounds[0] <= bounds[1], list.indices.contains(bounds[1]) else {
            return "error: usage switchAudit:<first>-<last>[,frames]"
        }
        var samples: [[String: Any]] = []
        for index in bounds[0]...bounds[1] {
            feedStore.uiState.selectedArticleID = list[index].id
            let start = ContinuousClock.now
            for moment in [15, 60, 150, 400, 1500] {
                try? await Task.sleep(until: start + .milliseconds(moment), clock: .continuous)
                var texts: [String] = []
                for web in Self.mainWindow()?.contentView.map(Self.webViews(in:)) ?? [] {
                    texts.append((try? await web.evaluateJavaScript("document.body.innerText")) as? String ?? "")
                }
                samples.append(["story": index, "title": list[index].title, "ms": moment, "texts": texts])
                if options.contains("frames") { _ = await capture("main:audit-\(index)-\(moment)") }
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: samples, options: .prettyPrinted) else {
            return "error: no data"
        }
        try? data.write(to: URL(fileURLWithPath: "\(tmpDir)/switch-audit.json"))
        return "ok samples=\(samples.count)"
    }

    /// Visible web views under `root`.
    private static func webViews(in root: NSView) -> [WKWebView] {
        guard !root.isHidden, root.alphaValue > 0 else { return [] }
        if let web = root as? WKWebView { return web.visibleRect.isEmpty ? [] : [web] }
        return root.subviews.flatMap(webViews(in:))
    }

    /// Keyboard focus, selection and every scroll position, for key tests.
    private func probe(to path: String, feedStore: FeedStore) async {
        guard let window = Self.mainWindow(), let root = window.contentView else { return }
        var scrolls: [[String: Any]] = []
        func sweep(_ view: NSView) {
            if let scroll = view as? NSScrollView, !scroll.visibleRect.isEmpty {
                var entry: [String: Any] = [
                    "class": String(describing: type(of: scroll)),
                    "frame": NSStringFromRect(scroll.convert(scroll.bounds, to: root)),
                    "y": scroll.contentView.bounds.origin.y,
                    "contentHeight": scroll.documentView?.frame.height ?? 0,
                ]
                if let table = scroll.documentView as? NSTableView {
                    entry["selectedRow"] = table.selectedRow
                    let rows = table.rows(in: table.visibleRect)
                    entry["visibleRows"] = "\(rows.location)-\(rows.location + rows.length - 1)"
                }
                scrolls.append(entry)
            }
            view.subviews.forEach(sweep)
        }
        sweep(root)
        var web: [Any] = []
        for view in Self.webViews(in: root) {
            web.append((try? await view.evaluateJavaScript("window.scrollY")) ?? NSNull())
        }
        let selected = feedStore.uiState.selectedArticleID
        let list = feedStore.sortedArticles(for: feedStore.selectedSidebarItem)
        let state: [String: Any] = [
            "firstResponder": window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
            "selection": feedStore.selectedSidebarItem.map { String(describing: $0) } ?? "nil",
            "articleIndex": list.firstIndex { $0.id == selected } ?? -1,
            "scrollViews": scrolls,
            "webScrollY": web,
            "searchText": feedStore.uiState.searchText,
            "searchField": Self.searchField()?.stringValue ?? "nil",
        ]
        try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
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
