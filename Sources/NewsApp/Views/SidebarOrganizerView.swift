import AppKit
import SwiftUI

// MARK: - Manage Sources > Library
//
// A bookmark-manager style tree of everything the sidebar shows: Topics, then
// folders (inside their account once service accounts exist) with their
// feeds. Drag anything to reorder it; drop a feed on a folder to move it
// there. Double-click edits; right-click has the rest (enable, move, delete).
//
// This is a plain AppKit NSOutlineView rather than drag-and-drop inside the
// sidebar's SwiftUI List: custom onDrag/onDrop rows there wedged AppKit's
// drag session after each drop. The rules and persistence are shared with
// the sidebar through `SidebarDropPlan` / `SidebarReorder.apply`.

/// Screenshot-stage hook (SCREENSHOT_STAGE=1 only): the open organizer, so
/// scripts can replay drops through the same rules a real drag uses.
@MainActor
protocol OrganizerStageDriver: AnyObject {
    func stage(_ command: String) -> String
}

@MainActor
enum OrganizerStage {
    static weak var driver: OrganizerStageDriver?
}

/// What the tree asks its host to present (the host owns the sheets).
struct OrganizerActions {
    var editFeed: (Feed) -> Void
    var editFolder: (String) -> Void
    var editTopic: (Topic) -> Void
}

struct SidebarOrganizerView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var accountsStore: AccountsStore
    /// Filters feeds (name, URL, folder) and topics; drag is off while set.
    let searchText: String
    let actions: OrganizerActions

    var body: some View {
        let roots = self.roots
        if roots.isEmpty {
            ContentUnavailableView(
                query.isEmpty ? "No Feeds Yet" : "No Matches",
                systemImage: query.isEmpty ? "dot.radiowaves.up.forward" : "magnifyingglass",
                description: Text(query.isEmpty ? "Add a source to get started." : "Try a different search.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            SidebarOrganizerOutline(
                roots: roots,
                isSearching: !query.isEmpty,
                settings: settings,
                feedStore: feedStore,
                handlers: OrganizerOutlineHandlers(
                    drop: apply,
                    edit: edit,
                    toggleFeed: { feedStore.toggleFeedEnabled($0) },
                    deleteFeed: { feedStore.deleteFeed(id: $0.id) },
                    deleteFolder: { feedStore.deleteCategory($0) },
                    deleteTopic: { feedStore.deleteTopic(id: $0.id) },
                    moveTargets: moveTargets
                )
            )
        }
    }

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func apply(_ plan: SidebarDropPlan, setsPosition: Bool) {
        // Positions are only shown in Custom sort; a plain folder change
        // (feed dropped on a folder) keeps whatever sort the user picked.
        if setsPosition, settings.sidebarSortMode != .custom {
            settings.sidebarSortMode = .custom
        }
        SidebarReorder.apply(plan, feedStore: feedStore, settings: settings, accountsStore: accountsStore)
    }

    private func edit(_ node: OrganizerNode) {
        switch node.kind {
        case .feed: if let feed = node.feed { actions.editFeed(feed) }
        case .folder: actions.editFolder(node.value)
        case .topic: if let topic = node.topic { actions.editTopic(topic) }
        case .account, .group: break
        }
    }

    /// Folders a feed can move to: the others in its own account.
    private func moveTargets(_ node: OrganizerNode) -> [String] {
        guard node.kind == .feed, let folder = node.folder else { return [] }
        let grouped: [String: [Feed]] = accountsStore.hasServiceAccounts
            ? UUID(uuidString: node.accountID).map { feedStore.feedsByCategory(forAccount: $0) } ?? [:]
            : feedStore.feedsByCategory()
        var names = Set(grouped.keys)
        if !accountsStore.hasServiceAccounts { names.formUnion(feedStore.allCategories()) }
        return names.filter { $0 != folder }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: Tree (the sidebar's Custom order, without its unread filter)

    private func matches(_ feed: Feed, folder: String) -> Bool {
        query.isEmpty
            || feed.name.localizedCaseInsensitiveContains(query)
            || feed.feedURL.absoluteString.localizedCaseInsensitiveContains(query)
            || folder.localizedCaseInsensitiveContains(query)
    }

    private var roots: [OrganizerNode] {
        var result: [OrganizerNode] = []
        let topics = feedStore.topics.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        if !topics.isEmpty {
            let group = OrganizerNode(key: "topics", kind: .group, title: "Topics", value: "topics")
            group.children = topics.map { topic in
                OrganizerNode(key: "topic|\(topic.id.uuidString)", kind: .topic, title: topic.name,
                              value: topic.id.uuidString, topic: topic)
            }
            result.append(group)
        }
        if accountsStore.hasServiceAccounts {
            let accounts = CategorySorting.applyCustomIDOrder(
                order: settings.customAccountOrder, to: accountsStore.allAccounts
            ) { $0.id.uuidString }
            for account in accounts {
                let accountID = account.id.uuidString
                let grouped = feedStore.feedsByCategory(forAccount: account.id)
                let names = CategorySorting.applyCustom(
                    order: settings.categoryOrder(forAccount: accountID), to: Array(grouped.keys)
                )
                let node = OrganizerNode(key: "acct|\(accountID)", kind: .account, title: account.sidebarDisplayName,
                                         value: accountID, accountID: accountID)
                node.children = names.compactMap { folderNode($0, feeds: grouped[$0] ?? [], accountID: accountID) }
                if query.isEmpty || !node.children.isEmpty { result.append(node) }
            }
        } else {
            let grouped = feedStore.feedsByCategory()
            // Empty folders (made in the folder editor) still show, so they
            // can be filled by dragging feeds onto them.
            let names = Array(Set(grouped.keys).union(feedStore.allCategories()))
            let defaults = CategorySorting.applyCustom(order: settings.customCategoryOrder, to: names)
                .map { SidebarCustomOrderItem.category($0) }
            let ordered = CategorySorting.applyCustomSidebarOrder(order: settings.customSidebarItemOrder, to: defaults)
                .compactMap { $0.kind == .category && names.contains($0.value) ? $0.value : nil }
            let accountID = Account.localAccountID.uuidString
            result += ordered.compactMap { folderNode($0, feeds: grouped[$0] ?? [], accountID: accountID) }
        }
        return result
    }

    private func folderNode(_ name: String, feeds: [Feed], accountID: String) -> OrganizerNode? {
        let node = OrganizerNode(key: "cat|\(accountID)|\(name)", kind: .folder, title: name,
                                 value: name, accountID: accountID)
        let ordered = CategorySorting.applyCustomIDOrder(
            order: settings.feedOrder(accountID: accountID, category: name),
            to: feeds.sorted { $0.name < $1.name }
        ) { $0.id.uuidString }
        node.children = ordered.filter { matches($0, folder: name) }.map { feed in
            OrganizerNode(key: "feed|\(accountID)|\(name)|\(feed.id.uuidString)", kind: .feed, title: feed.name,
                          value: feed.id.uuidString, accountID: accountID, folder: name, feed: feed)
        }
        if !query.isEmpty, node.children.isEmpty, !name.localizedCaseInsensitiveContains(query) { return nil }
        return node
    }
}

final class OrganizerNode: NSObject {
    enum Kind { case group, topic, account, folder, feed }

    let key: String
    let kind: Kind
    let title: String
    /// Topic id, account id, folder name or feed id, depending on `kind`.
    let value: String
    let accountID: String
    /// Enclosing folder (feeds only).
    let folder: String?
    let feed: Feed?
    let topic: Topic?
    var children: [OrganizerNode] = []
    weak var parent: OrganizerNode?

    init(key: String, kind: Kind, title: String, value: String, accountID: String = "",
         folder: String? = nil, feed: Feed? = nil, topic: Topic? = nil) {
        self.key = key
        self.kind = kind
        self.title = title
        self.value = value
        self.accountID = accountID
        self.folder = folder
        self.feed = feed
        self.topic = topic
    }

    /// What the row draws; the tree only reloads when some row's changes.
    var signature: String {
        "\(key)\u{1}\(title)\u{1}\(feed?.isEnabled ?? true)\u{1}\(children.count)"
    }
}

struct OrganizerOutlineHandlers {
    /// The plan to apply, and whether it sets a position (needs Custom sort).
    var drop: (SidebarDropPlan, Bool) -> Void
    var edit: (OrganizerNode) -> Void
    var toggleFeed: (Feed) -> Void
    var deleteFeed: (Feed) -> Void
    var deleteFolder: (String) -> Void
    var deleteTopic: (Topic) -> Void
    var moveTargets: (OrganizerNode) -> [String]
}

private struct SidebarOrganizerOutline: NSViewRepresentable {
    let roots: [OrganizerNode]
    let isSearching: Bool
    let settings: SettingsStore
    let feedStore: FeedStore
    let handlers: OrganizerOutlineHandlers

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = NSOutlineView()
        outline.headerView = nil
        outline.style = .inset
        outline.rowHeight = 30
        outline.indentationPerLevel = 18
        outline.allowsMultipleSelection = false
        outline.usesAlternatingRowBackgroundColors = false
        outline.backgroundColor = .clear
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.registerForDraggedTypes([.newsAppOrganizerNode])
        let column = NSTableColumn(identifier: .newsAppOrganizerColumn)
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.doubleAction = #selector(Coordinator.doubleClicked(_:))
        let menu = NSMenu()
        menu.delegate = context.coordinator
        outline.menu = menu
        context.coordinator.outline = outline
        if StageHarness.enabled { OrganizerStage.driver = context.coordinator }

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = outline
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.settings = settings
        coordinator.feedStore = feedStore
        coordinator.handlers = handlers
        coordinator.isSearching = isSearching
        coordinator.setRoots(roots)
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate,
        OrganizerStageDriver {
        weak var outline: NSOutlineView?
        var settings: SettingsStore?
        var feedStore: FeedStore?
        var handlers: OrganizerOutlineHandlers?
        var isSearching = false
        private var roots: [OrganizerNode] = []
        private var nodesByKey: [String: OrganizerNode] = [:]
        private var signature: [String]?
        /// Keys the user collapsed; everything else opens, so the tree starts
        /// fully expanded like a bookmark manager.
        private var collapsedKeys: Set<String> = []
        private var isRestoringExpansion = false

        func setRoots(_ newRoots: [OrganizerNode]) {
            var newSignature: [String] = []
            func walk(_ nodes: [OrganizerNode]) {
                for node in nodes {
                    newSignature.append(node.signature)
                    walk(node.children)
                }
            }
            walk(newRoots)
            // The stores publish often (unread counts during a refresh); only
            // reload when a row would actually change, so scrolling, selection
            // and an in-flight drag are left alone otherwise.
            guard newSignature != signature else { return }
            signature = newSignature
            roots = newRoots
            nodesByKey = [:]
            func index(_ nodes: [OrganizerNode], parent: OrganizerNode?) {
                for node in nodes {
                    node.parent = parent
                    nodesByKey[node.key] = node
                    index(node.children, parent: node)
                }
            }
            index(roots, parent: nil)
            guard let outline else { return }
            let selectedKey = (outline.item(atRow: outline.selectedRow) as? OrganizerNode)?.key
            // reloadData collapses everything for a moment, which clamps the
            // scroll offset to the top; put it back once the tree reopens.
            let clipView = outline.enclosingScrollView?.contentView
            let scrollOrigin = clipView?.bounds.origin
            outline.reloadData()
            isRestoringExpansion = true
            func expand(_ nodes: [OrganizerNode]) {
                for node in nodes where !node.children.isEmpty
                    && (isSearching || !collapsedKeys.contains(node.key)) {
                    outline.expandItem(node)
                    expand(node.children)
                }
            }
            expand(roots)
            isRestoringExpansion = false
            if let clipView, let scrollOrigin {
                clipView.scroll(to: scrollOrigin)
                outline.enclosingScrollView?.reflectScrolledClipView(clipView)
            }
            if let selectedKey, let node = nodesByKey[selectedKey] {
                let row = outline.row(forItem: node)
                if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            }
        }

        private func children(of item: Any?) -> [OrganizerNode] {
            (item as? OrganizerNode)?.children ?? roots
        }

        // MARK: Data source

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            children(of: item).count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            children(of: item)[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            !((item as? OrganizerNode)?.children.isEmpty ?? true)
        }

        // MARK: Delegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? OrganizerNode, let settings, let feedStore else { return nil }
            let cell = outlineView.makeView(withIdentifier: .newsAppOrganizerCell, owner: self) as? OrganizerCell
                ?? OrganizerCell()
            cell.identifier = .newsAppOrganizerCell
            let toggle = handlers?.toggleFeed
            cell.show(OrganizerRow(node: node, onToggle: { toggle?($0) }), settings: settings, feedStore: feedStore)
            return cell
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            (item as? OrganizerNode)?.kind != .group
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard !isRestoringExpansion, !isSearching,
                  let node = notification.userInfo?["NSObject"] as? OrganizerNode else { return }
            collapsedKeys.insert(node.key)
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !isRestoringExpansion, !isSearching,
                  let node = notification.userInfo?["NSObject"] as? OrganizerNode else { return }
            collapsedKeys.remove(node.key)
        }

        @objc func doubleClicked(_ sender: NSOutlineView) {
            guard let node = sender.item(atRow: sender.clickedRow) as? OrganizerNode else { return }
            if node.kind == .group || node.kind == .account {
                if sender.isItemExpanded(node) { sender.collapseItem(node) } else { sender.expandItem(node) }
                return
            }
            handlers?.edit(node)
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let outline, let handlers,
                  let node = outline.item(atRow: outline.clickedRow) as? OrganizerNode else { return }
            switch node.kind {
            case .feed:
                guard let feed = node.feed else { return }
                menu.addItem(item("Edit Feed…", "pencil") { handlers.edit(node) })
                menu.addItem(item(feed.isEnabled ? "Disable Feed" : "Enable Feed",
                                  feed.isEnabled ? "pause.circle" : "play.circle") { handlers.toggleFeed(feed) })
                let targets = handlers.moveTargets(node)
                if !targets.isEmpty, let from = node.folder {
                    let move = NSMenuItem(title: "Move to Folder", action: nil, keyEquivalent: "")
                    move.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                    let submenu = NSMenu()
                    let custom = settings?.sidebarSortMode == .custom
                    for target in targets {
                        submenu.addItem(item(target, nil) {
                            handlers.drop(.moveFeed(id: node.value, accountID: node.accountID, from: from,
                                                    to: target, before: nil, positioned: custom), false)
                        })
                    }
                    move.submenu = submenu
                    menu.addItem(move)
                }
                menu.addItem(.separator())
                menu.addItem(item("Delete Feed", "trash") { handlers.deleteFeed(feed) })
            case .folder:
                menu.addItem(item("Edit Folder…", "pencil") { handlers.edit(node) })
                if node.value != "Other" {
                    menu.addItem(.separator())
                    menu.addItem(item("Delete Folder", "trash") { handlers.deleteFolder(node.value) })
                }
            case .topic:
                guard let topic = node.topic else { return }
                menu.addItem(item("Edit Topic…", "pencil") { handlers.edit(node) })
                menu.addItem(.separator())
                menu.addItem(item("Delete Topic", "trash") { handlers.deleteTopic(topic) })
            case .account, .group:
                break
            }
        }

        private func item(_ title: String, _ symbol: String?, action: @escaping () -> Void) -> NSMenuItem {
            let menuItem = OrganizerMenuItem(title: title, action: #selector(OrganizerMenuItem.fire), keyEquivalent: "")
            menuItem.target = menuItem
            menuItem.handler = action
            if let symbol { menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            return menuItem
        }

        // MARK: Drag and drop

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            // A filtered tree hides siblings, so positions wouldn't mean much.
            guard !isSearching, let node = item as? OrganizerNode, node.kind != .group else { return nil }
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(node.key, forType: .newsAppOrganizerNode)
            return pasteboardItem
        }

        private func draggedNode(_ info: NSDraggingInfo) -> OrganizerNode? {
            info.draggingPasteboard.string(forType: .newsAppOrganizerNode).flatMap { nodesByKey[$0] }
        }

        /// Where a drop lands: the container whose children are reordered
        /// (nil = the root list) and the insertion index, or `onFolder` for a
        /// feed dropped onto a folder row.
        private struct Target {
            var container: OrganizerNode?
            var index: Int
            var onFolder: OrganizerNode?
        }

        /// Maps AppKit's proposal to a drop the rules allow, retargeting
        /// near-misses (onto a sibling row, into a sibling's children) to the
        /// matching insertion point. Nil means the drop isn't allowed.
        private func target(for dragged: OrganizerNode, item: Any?, index: Int) -> Target? {
            let proposed = item as? OrganizerNode
            switch dragged.kind {
            case .feed:
                guard let proposed, proposed.accountID == dragged.accountID else { return nil }
                switch proposed.kind {
                case .folder:
                    if index == NSOutlineViewDropOnItemIndex {
                        // Onto its own folder: nothing to change.
                        return proposed.value == dragged.folder ? nil : Target(index: 0, onFolder: proposed)
                    }
                    return Target(container: proposed, index: index)
                case .feed:
                    // Onto another feed: insert above it.
                    guard let folder = proposed.parent,
                          let position = folder.children.firstIndex(of: proposed) else { return nil }
                    return Target(container: folder, index: position)
                default:
                    return nil
                }
            case .folder, .account, .topic:
                let container = dragged.parent
                let siblings = children(of: container)
                let firstSlot = siblings.firstIndex { $0.kind == dragged.kind } ?? 0
                func slot(_ value: Int) -> Int { min(max(value, firstSlot), siblings.count) }
                if proposed === container, index != NSOutlineViewDropOnItemIndex {
                    return Target(container: container, index: slot(index))
                }
                // Onto a sibling: above it. Into a sibling's children: below it.
                var node = proposed
                while let current = node {
                    if current.parent === container, current.kind == dragged.kind,
                       let position = siblings.firstIndex(of: current) {
                        let below = current !== proposed
                        return Target(container: container, index: slot(position + (below ? 1 : 0)))
                    }
                    node = current.parent
                }
                return nil
            case .group:
                return nil
            }
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            validateDrop info: NSDraggingInfo,
            proposedItem item: Any?,
            proposedChildIndex index: Int
        ) -> NSDragOperation {
            guard let dragged = draggedNode(info),
                  let target = target(for: dragged, item: item, index: index) else { return [] }
            if let folder = target.onFolder {
                outlineView.setDropItem(folder, dropChildIndex: NSOutlineViewDropOnItemIndex)
            } else {
                outlineView.setDropItem(target.container, dropChildIndex: target.index)
            }
            return .move
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            acceptDrop info: NSDraggingInfo,
            item: Any?,
            childIndex index: Int
        ) -> Bool {
            guard let dragged = draggedNode(info),
                  let target = target(for: dragged, item: item, index: index),
                  let result = plan(for: dragged, target: target) else { return false }
            // Rebuild the tree after AppKit has finished the drop.
            let drop = handlers?.drop
            DispatchQueue.main.async { drop?(result.0, result.1) }
            return true
        }

        // MARK: Stage

        /// `rows\t<file>` dumps the visible rows; `drop\t<key>\t<item key|->\t<index>`
        /// replays validateDrop + acceptDrop (index -1 = onto the item);
        /// `scroll\t<y>` scrolls; `snapshot\t<file>` renders the window.
        func stage(_ command: String) -> String {
            let parts = command.components(separatedBy: "\t")
            guard let outline else { return "error: no outline" }
            let dir = NSHomeDirectory() + "/tmp"
            switch parts.first {
            case "rows":
                var rows: [[String: Any]] = []
                for row in 0..<outline.numberOfRows {
                    guard let node = outline.item(atRow: row) as? OrganizerNode else { continue }
                    rows.append(["key": node.key, "level": outline.level(forRow: row),
                                 "expanded": outline.isItemExpanded(node),
                                 "enabled": node.feed?.isEnabled ?? true])
                }
                let clip = outline.enclosingScrollView?.contentView
                let state: [String: Any] = [
                    "rows": rows, "scrollY": clip?.bounds.origin.y ?? 0,
                    "visibleHeight": clip?.bounds.height ?? 0, "selectedRow": outline.selectedRow,
                ]
                let path = dir + "/" + (parts.count > 1 ? parts[1] : "rows") + ".json"
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                if let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                }
                return "ok"
            case "drop":
                guard parts.count == 4, let dragged = nodesByKey[parts[1]], let index = Int(parts[3]) else {
                    return "error: usage"
                }
                let item: OrganizerNode? = parts[2] == "-" ? nil : nodesByKey[parts[2]]
                if parts[2] != "-", item == nil { return "error: no item" }
                let proposedIndex = index < 0 ? NSOutlineViewDropOnItemIndex : index
                guard !isSearching, dragged.kind != .group,
                      let target = target(for: dragged, item: item, index: proposedIndex) else { return "rejected" }
                let shown = target.onFolder.map { "on \($0.key)" }
                    ?? "into \(target.container?.key ?? "-") at \(target.index)"
                guard let result = plan(for: dragged, target: target) else { return "noop \(shown)" }
                let drop = handlers?.drop
                DispatchQueue.main.async { drop?(result.0, result.1) }
                return "ok \(shown) => \(result.0)"
            case "scroll":
                guard parts.count == 2, let y = Double(parts[1]), let clip = outline.enclosingScrollView?.contentView
                else { return "error: usage" }
                clip.scroll(to: NSPoint(x: 0, y: y))
                outline.enclosingScrollView?.reflectScrolledClipView(clip)
                return "ok"
            case "snapshot":
                guard parts.count == 2, let root = outline.window?.contentView,
                      let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return "error: usage" }
                root.cacheDisplay(in: root.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir + "/" + parts[1] + ".png"))
                return "ok"
            default:
                return "error: unknown"
            }
        }

        private func plan(for dragged: OrganizerNode, target: Target) -> (SidebarDropPlan, Bool)? {
            if let folder = target.onFolder, let from = dragged.folder {
                let custom = settings?.sidebarSortMode == .custom
                return (.moveFeed(id: dragged.value, accountID: dragged.accountID, from: from, to: folder.value,
                                  before: nil, positioned: custom), false)
            }
            let siblings = children(of: target.container)
            let before = target.index < siblings.count ? siblings[target.index].value : nil
            if before == dragged.value { return nil }
            switch dragged.kind {
            case .feed:
                guard let from = dragged.folder, let to = target.container?.value else { return nil }
                return (.moveFeed(id: dragged.value, accountID: dragged.accountID, from: from, to: to,
                                  before: before, positioned: true), true)
            case .folder:
                return (.moveFolder(name: dragged.value, accountID: dragged.accountID, before: before), true)
            case .topic:
                return (.moveTopic(id: dragged.value, before: before), true)
            case .account:
                return (.moveAccount(id: dragged.value, before: before), true)
            case .group:
                return nil
            }
        }
    }
}

/// A menu item that runs a closure; it is its own target.
private final class OrganizerMenuItem: NSMenuItem {
    var handler: (() -> Void)?
    @objc func fire() { handler?() }
}

private struct OrganizerRow: View {
    let node: OrganizerNode
    let onToggle: (Feed) -> Void

    var body: some View {
        let enabled = node.feed?.isEnabled ?? true
        HStack(spacing: 8) {
            icon
                .frame(width: 20, height: 20)
                .opacity(enabled ? 1 : 0.4)
            Text(node.title)
                .font(.system(size: 13, weight: node.kind == .feed || node.kind == .topic ? .regular : .semibold))
                .foregroundStyle(enabled ? Color.primary : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if node.kind == .folder || node.kind == .account {
                Text(node.children.count == 1 ? "1 item" : "\(node.children.count) items")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let feed = node.feed {
                Text(feed.sourceKind.rawValue.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                Toggle("", isOn: Binding(get: { feed.isEnabled }, set: { _ in onToggle(feed) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .help(feed.isEnabled ? "Disable Feed" : "Enable Feed")
            }
        }
        .padding(.trailing, 6)
        .environment(\.sidebarIconScale, 0.7)
    }

    @ViewBuilder
    private var icon: some View {
        switch node.kind {
        case .feed:
            if let feed = node.feed {
                FeedIconView(iconURL: feed.iconURL, siteURL: feed.siteURL ?? feed.feedURL, fallbackText: feed.name)
            }
        case .topic:
            if let topic = node.topic { TopicIconView(topic: topic) }
        case .folder:
            Image(systemName: "folder").foregroundStyle(.secondary)
        case .account:
            Image(systemName: "tray.2").foregroundStyle(.secondary)
        case .group:
            Image(systemName: "text.magnifyingglass").foregroundStyle(.secondary)
        }
    }
}

private final class OrganizerCell: NSTableCellView {
    private var host: NSHostingView<AnyView>?

    func show(_ row: OrganizerRow, settings: SettingsStore, feedStore: FeedStore) {
        let view = AnyView(row.environmentObject(settings).environmentObject(feedStore))
        if let host {
            host.rootView = view
            return
        }
        let host = NSHostingView(rootView: view)
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            host.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            host.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        self.host = host
    }
}

private extension NSPasteboard.PasteboardType {
    static let newsAppOrganizerNode = NSPasteboard.PasteboardType("com.example.newsapp.organizer-node")
}

private extension NSUserInterfaceItemIdentifier {
    static let newsAppOrganizerColumn = NSUserInterfaceItemIdentifier("newsAppOrganizerColumn")
    static let newsAppOrganizerCell = NSUserInterfaceItemIdentifier("newsAppOrganizerCell")
}
