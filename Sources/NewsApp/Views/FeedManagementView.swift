import SwiftUI
import UniformTypeIdentifiers

struct FeedManagementView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @Binding var isPresented: Bool
    @State private var selectedTab: ManagementTab =
        StageHarness.pendingManagerTab.flatMap(ManagementTab.init(stage:)) ?? .addSource
    @State private var editingCategory: CategoryEditTarget?

    private enum ManagementTab: String, CaseIterable {
        case addSource = "Add"
        case library = "Library"
        case rules = "Rules"
        case accounts = "Accounts"

        /// UI test harness lookup: "addSource" / "Add" / "library", any case.
        /// The tabs Library replaced (Feeds, Organize, Categories, Topics)
        /// open it.
        init?(stage name: String) {
            let key = name.replacingOccurrences(of: " ", with: "").lowercased()
            switch key {
            case "addsource", "add": self = .addSource
            case "library", "feeds", "organize", "categories", "topics": self = .library
            case "rules": self = .rules
            case "accounts": self = .accounts
            default: return nil
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Manage Sources")
                    .font(.title2.bold())
                Spacer()
                // Esc also closes; Return is left to the forms' own fields.
                Button("Done") {
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 16)

            // Tab Picker
            Picker("", selection: $selectedTab) {
                ForEach(ManagementTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)

            Divider()

            // Content
            Group {
                switch selectedTab {
                case .addSource:
                    AddSourceView()
                case .library:
                    LibraryView(editingCategory: $editingCategory)
                case .rules:
                    RulesManagementView()
                case .accounts:
                    AccountsManagementView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: 680, height: 600)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(item: $editingCategory) { target in
            CategoryEditorView(target: target)
        }
        .onAppear { StageHarness.pendingManagerTab = nil }
        .onReceive(StageHarness.viewCommands) { command in
            if command.hasPrefix("managerTab:"),
               let tab = ManagementTab(stage: String(command.dropFirst("managerTab:".count))) {
                selectedTab = tab
            }
        }
    }
}

// MARK: - Help Popover

/// A small "?" that opens a short how-it-works explainer, like a web app's
/// help tip. Each tab header in Manage Sources carries one.
struct ManagerHelpButton: View {
    let title: String
    let items: [(symbol: String, heading: String, body: String)]
    @State private var isShown = false

    var body: some View {
        Button {
            isShown.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("How \(title) Works")
        .popover(isPresented: $isShown, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: item.symbol)
                            .foregroundStyle(.tint)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.heading).font(.subheadline.weight(.semibold))
                            Text(item.body)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(16)
            .frame(width: 340, alignment: .leading)
        }
    }
}

// MARK: - Source Type Enum

private enum SourceType: String, CaseIterable {
    case rss = "RSS / Website"
    case gdelt = "GDELT News"
    case polymarket = "Polymarket"
}

// MARK: - Add Source View

private struct AddSourceView: View {
    @State private var sourceType: SourceType = .rss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                sourceTypeSelector
                Divider()
                sourceForm
                Spacer(minLength: 20)
            }
            .padding(24)
            // Direct trackpad scrolling (see TrackpadScrollFix): without it,
            // precise deltas get swallowed on some hardware while the SwiftUI
            // form relayouts — same sluggishness the Settings tabs had.
            .background(TrackpadScrollFix())
        }
        .scrollIndicators(.automatic)
    }

    private var sourceTypeSelector: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Source Type")
                .font(.headline)

            HStack(spacing: 12) {
                ForEach(SourceType.allCases, id: \.self) { type in
                    SourceTypeButton(
                        type: type,
                        isSelected: sourceType == type,
                        action: { sourceType = type }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var sourceForm: some View {
        switch sourceType {
        case .rss:
            RSSSourceForm()
        case .gdelt:
            GDELTSourceForm()
        case .polymarket:
            PolymarketSourceForm()
        }
    }
}

private struct SourceTypeButton: View {
    let type: SourceType
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 24))
                Text(type.rawValue)
                    .font(.caption.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(isSelected ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08))
            .foregroundStyle(isSelected ? Color.accentColor : .primary)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
    }

    private var iconName: String {
        switch type {
        case .rss: return "dot.radiowaves.up.forward"
        case .gdelt: return "globe"
        case .polymarket: return "chart.pie"
        }
    }
}

// MARK: - RSS Source Form

private struct RSSSourceForm: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var accountsStore: AccountsStore
    @State private var urlInput = ""
    @State private var category = ""
    @State private var selectedAccountID: UUID = Account.localAccountID
    @State private var isAdding = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add RSS Feed")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                Text("Feed or Website URL")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("https://example.com/feed.xml", text: $urlInput)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Add to")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if accountsStore.hasServiceAccounts {
                    Picker("Add to", selection: $selectedAccountID) {
                        ForEach(accountsStore.allAccounts) { account in
                            Text(account.label).tag(account.id)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .padding(.leading, -6) // popup bezel inset, so text aligns with the fields
                } else {
                    // Only the local account exists: nothing to choose (PRD 5.1),
                    // so show the destination as plain text, not a dead control.
                    Text(accountsStore.allAccounts.first?.label ?? "On My Mac")
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Category (optional)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("e.g. Tech, News, Sports", text: $category)
                        .textFieldStyle(.roundedBorder)
                    if !existingCategories.isEmpty {
                        Menu {
                            ForEach(existingCategories, id: \.self) { cat in
                                Button(cat) { category = cat }
                            }
                        } label: {
                            Text("Pick")
                        }
                        .menuStyle(.button)
                        .buttonStyle(.bordered)
                        .foregroundStyle(.primary)
                        .fixedSize()
                    }
                }
            }

            HStack {
                Button {
                    addFeed()
                } label: {
                    HStack {
                        if isAdding {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isAdding ? "Adding..." : "Add Feed")
                    }
                    .frame(minWidth: 100)
                }
                .buttonStyle(.borderedProminent)
                .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAdding)

                if let status = statusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(statusIsError ? .red : .green)
                }
            }
        }
    }

    private var existingCategories: [String] {
        feedStore.allCategories()
    }

    private func addFeed() {
        isAdding = true
        statusMessage = nil
        Task {
            // A service target subscribes on the service; local (the
            // default) keeps the existing direct-fetch path.
            let result = await feedStore.addFeed(
                from: urlInput.trimmingCharacters(in: .whitespacesAndNewlines),
                category: category.isEmpty ? nil : category,
                accountID: selectedAccountID == Account.localAccountID ? nil : selectedAccountID
            )
            switch result {
            case .success(let feed):
                statusMessage = "Added: \(feed.name)"
                statusIsError = false
                urlInput = ""
            case .failure(let error):
                // Service subscribe failures carry a human sentence
                // (SyncEngineError is LocalizedError); anything else keeps
                // the generic line rather than an NSError bridge string.
                statusMessage = (error as? SyncEngineError)?.errorDescription ?? "Could not add feed"
                statusIsError = true
            }
            isAdding = false
        }
    }
}

// MARK: - GDELT Source Form

private struct GDELTSourceForm: View {
    @EnvironmentObject private var feedStore: FeedStore
    @State private var query = ""
    @State private var topicIndex = 0
    @State private var languageIndex = 0
    @State private var timeWindowIndex = 2
    @State private var country = ""
    @State private var domain = ""
    @State private var displayName = ""
    @State private var category = ""
    @State private var isAdding = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var showAdvanced = false

    private var topicOptions: [GDELTTopic?] { [nil] + GDELTTopic.allCases.map { Optional($0) } }
    private let languageOptions = GDELTLanguage.allCases
    private let timeWindowOptions = GDELTTimeWindow.allCases

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add GDELT News Source")
                .font(.headline)

            Text("GDELT monitors news from around the world in real-time.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Topic")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Picker("Topic", selection: $topicIndex) {
                        Text("Any Topic").tag(0)
                        ForEach(1..<topicOptions.count, id: \.self) { i in
                            if let topic = topicOptions[i] {
                                Text(topic.label).tag(i)
                            }
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Time Window")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Picker("Time", selection: $timeWindowIndex) {
                        ForEach(0..<timeWindowOptions.count, id: \.self) { i in
                            Text(timeWindowOptions[i].label).tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Keyword Search (optional)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("e.g. climate change, election", text: $query)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showAdvanced.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                        Text("Advanced Options")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showAdvanced {
                    VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Language")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Picker("Language", selection: $languageIndex) {
                                ForEach(0..<languageOptions.count, id: \.self) { i in
                                    Text(languageOptions[i].label).tag(i)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 140)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Country Code")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            TextField("e.g. US, GB", text: $country)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 100)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Domain Filter")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField("e.g. nytimes.com", text: $domain)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Display Name")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField("Custom name for this source", text: $displayName)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Category")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField("e.g. GDELT, World News", text: $category)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .padding(.top, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }

            HStack {
                Button {
                    addGDELT()
                } label: {
                    HStack {
                        if isAdding {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isAdding ? "Adding..." : "Add GDELT Source")
                    }
                    .frame(minWidth: 140)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isAdding)

                if let status = statusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(statusIsError ? .red : .green)
                }
            }
        }
    }

    private func addGDELT() {
        isAdding = true
        statusMessage = nil
        let config = GDELTSourceConfig(
            query: query,
            topic: topicOptions[topicIndex],
            language: languageOptions[languageIndex],
            country: country.isEmpty ? nil : country.uppercased(),
            timeWindow: timeWindowOptions[timeWindowIndex],
            domain: domain.isEmpty ? nil : domain,
            maxRecords: 100
        )
        let result = feedStore.addGDELTSource(
            name: displayName.isEmpty ? nil : displayName,
            config: config,
            category: category.isEmpty ? "GDELT" : category
        )
        switch result {
        case .success(let feed):
            statusMessage = "Added: \(feed.name)"
            statusIsError = false
            query = ""
            displayName = ""
            topicIndex = 0
        case .failure:
            statusMessage = "Could not add source"
            statusIsError = true
        }
        isAdding = false
    }
}

// MARK: - Polymarket Source Form

private struct PolymarketSourceForm: View {
    @EnvironmentObject private var feedStore: FeedStore
    @State private var categoryIndex = 0
    @State private var sortIndex = 0
    @State private var displayName = ""
    @State private var category = ""
    @State private var isAdding = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    private let categoryOptions = PolymarketCategory.allCases
    private let sortOptions = PolymarketSort.allCases

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Prediction Market Data")
                .font(.headline)

            Text("Follow public probability and volume data from Polymarket.")
                .font(.caption)
                .foregroundStyle(.secondary)

            // Legal disclaimer
            Text("For informational purposes only. NewsApp does not support trading, wagering, account creation, or transactions.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(8)
                .background(Color.yellow.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 6))

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Market Category")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Picker("Category", selection: $categoryIndex) {
                        ForEach(0..<categoryOptions.count, id: \.self) { i in
                            Text(categoryOptions[i].label).tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Sort By")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Picker("Sort", selection: $sortIndex) {
                        ForEach(0..<sortOptions.count, id: \.self) { i in
                            Text(sortOptions[i].label).tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
            }

            Text("Market Category filters Polymarket's public market tags. Sidebar Group below only controls where this source appears in NewsApp.")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                Text("Display Name (optional)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("Custom name for this source", text: $displayName)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Sidebar Group (optional)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("e.g. Predictions", text: $category)
                    .textFieldStyle(.roundedBorder)
                Text("Freeform folder label in NewsApp. Leave blank to use Predictions.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            // Preview of what will be added
            GroupBox {
                HStack(spacing: 12) {
                    Image(systemName: "chart.pie")
                        .font(.title2)
                        .foregroundStyle(.purple)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(previewName)
                            .font(.subheadline.weight(.medium))
                        Text("Public probability and volume data")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }

            HStack {
                Button {
                    addPolymarket()
                } label: {
                    HStack {
                        if isAdding {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isAdding ? "Adding..." : "Add Market Data Source")
                    }
                    .frame(minWidth: 160)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isAdding)

                if let status = statusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(statusIsError ? .red : .green)
                }
            }
        }
    }

    private var previewName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return "Polymarket: \(categoryOptions[categoryIndex].label) (\(sortOptions[sortIndex].label))"
    }

    private func addPolymarket() {
        isAdding = true
        statusMessage = nil
        let config = PolymarketSourceConfig(
            category: categoryOptions[categoryIndex],
            sort: sortOptions[sortIndex],
            maxRecords: 50,
            showResolved: false
        )
        let result = feedStore.addPolymarketSource(
            name: displayName.isEmpty ? nil : displayName,
            config: config,
            category: category.isEmpty ? "Predictions" : category
        )
        switch result {
        case .success(let feed):
            statusMessage = "Added: \(feed.name)"
            statusIsError = false
            displayName = ""
            categoryIndex = 0
            sortIndex = 0
        case .failure:
            statusMessage = "Could not add source"
            statusIsError = true
        }
        isAdding = false
    }
}

// MARK: - Library

/// Identifies the category being edited. `originalName == nil` means a new one.
struct CategoryEditTarget: Identifiable {
    let id: String
    let originalName: String?
}

/// Feeds, folders and topics in one place: the sidebar's tree, searchable,
/// with drag to reorder or refile and double-click / right-click to edit.
/// Folder editing goes through the host's category editor sheet.
private struct LibraryView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    @Binding var editingCategory: CategoryEditTarget?
    @State private var searchText = ""
    @State private var showImporter = false
    @State private var showExporter = false
    @State private var importMessage: String?
    /// Same non-nil `.sheet(item:)` pattern as the sidebar's editors.
    @State private var feedToEdit: Feed?
    @State private var topicSheet: TopicSheetMode?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search feeds, folders and topics", text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear Search")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.secondary.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 7))

                Button {
                    editingCategory = CategoryEditTarget(id: "__new__", originalName: nil)
                } label: {
                    Label("Folder", systemImage: "folder.badge.plus")
                }
                .help("New Folder")

                Button {
                    topicSheet = .create
                } label: {
                    Label("Topic", systemImage: "plus.magnifyingglass")
                }
                .help("New Topic: follow a subject by keywords across all your feeds")

                Menu {
                    Button("Import OPML…") { showImporter = true }
                    Button("Export OPML…") { showExporter = true }
                } label: {
                    Image(systemName: "square.and.arrow.up.on.square")
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Import or Export Feeds (OPML)")

                ManagerHelpButton(title: "Library", items: [
                    ("list.bullet.indent", "Everything in one place",
                     "Your topics, folders and feeds, in the same order as the sidebar. Search filters by feed name, web address or folder."),
                    ("hand.draw", "Drag to organize",
                     "Drag feeds, folders or topics to reorder them. Drop a feed onto a folder to move it there. Reordering switches the sidebar to Custom sort so your order shows."),
                    ("cursorarrow.click.2", "Edit and more",
                     "Double-click anything to edit it. Right-click a feed to disable it, move it to another folder or delete it."),
                    ("switch.2", "Pause a feed",
                     "Flip a feed's switch off to stop refreshing it without losing it. Paused feeds are dimmed."),
                    ("square.and.arrow.up.on.square", "Import and export",
                     "Bring feeds in from another reader, or back them up, with an OPML file."),
                ])
            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Text(importMessage ?? (searchText.isEmpty
                ? "Drag to reorder, or onto a folder to move a feed. Double-click to edit; right-click for more."
                : "Clear the search to drag and reorder."))
                .font(.caption)
                .foregroundStyle(importMessage == nil ? Color.secondary : Color.green)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.bottom, 8)

            Divider()

            SidebarOrganizerView(
                searchText: searchText,
                actions: OrganizerActions(
                    editFeed: { feedToEdit = $0 },
                    editFolder: { editingCategory = CategoryEditTarget(id: $0, originalName: $0) },
                    editTopic: { topicSheet = .edit($0) }
                )
            )
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [UTType.xml, UTType(filenameExtension: "opml")].compactMap { $0 }) { result in
            if case let .success(url) = result {
                let added = feedStore.importOPML(from: url)
                importMessage = added == 1 ? "Imported 1 feed." : "Imported \(added) feeds."
            }
        }
        .fileExporter(isPresented: $showExporter, document: OPMLDocument(feeds: feedStore.feeds), contentType: .xml, defaultFilename: "NewsAppFeeds.opml") { _ in }
        .sheet(item: $feedToEdit) { feed in
            EditFeedSheet(feed: feed, isPresented: Binding(
                get: { feedToEdit != nil },
                set: { if !$0 { feedToEdit = nil } }
            ))
        }
        .sheet(item: $topicSheet) { mode in
            TopicEditorView(
                topic: mode.topic,
                isPresented: Binding(
                    get: { topicSheet != nil },
                    set: { if !$0 { topicSheet = nil } }
                )
            )
            .environmentObject(feedStore)
            .environmentObject(settings)
        }
    }
}

// MARK: - Category Editor View

private struct CategoryEditorView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @Environment(\.dismiss) private var dismiss
    let target: CategoryEditTarget
    @State private var name: String
    @State private var selectedFeedIDs: Set<UUID> = []
    @State private var feedSearchText = ""

    init(target: CategoryEditTarget) {
        self.target = target
        // "Other" is the uncategorized bucket; start with an empty name so the
        // user must name it to pull those feeds into a real category.
        _name = State(initialValue: target.originalName == "Other" ? "" : (target.originalName ?? ""))
    }

    private var filteredFeeds: [Feed] {
        let query = feedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = feedStore.feeds.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.lowercased().contains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(target.originalName == nil ? "New Category" : "Edit Category")
                    .font(.title3.bold())
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }
            .padding()

            TextField("Category name", text: $name)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal)

            Divider()
                .padding(.top, 12)

            HStack {
                Text("Feeds in this category")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                TextField("Search feeds", text: $feedSearchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            List {
                ForEach(filteredFeeds) { feed in
                    Toggle(isOn: Binding(
                        get: { selectedFeedIDs.contains(feed.id) },
                        set: { isOn in
                            if isOn { selectedFeedIDs.insert(feed.id) }
                            else { selectedFeedIDs.remove(feed.id) }
                        }
                    )) {
                        HStack(spacing: 8) {
                            ListIconView(name: feed.name, iconSystemName: nil, iconURL: feed.iconURL)
                            Text(feed.name)
                                .lineLimit(1)
                            Spacer()
                            // Show the feed's other categories so you can see where else it lives.
                            let others = feed.categories.filter { $0 != target.originalName }
                            if !others.isEmpty {
                                Text(others.joined(separator: ", "))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
        }
        .frame(width: 520, height: 560)
        .onAppear {
            if let original = target.originalName {
                selectedFeedIDs = Set(
                    feedStore.feeds
                        .filter { original == "Other" ? $0.categories.isEmpty : $0.categories.contains(original) }
                        .map(\.id)
                )
            }
        }
    }

    private func save() {
        let finalName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalName.isEmpty else { return }
        // Rename an existing category first so its members move to the new name.
        if let original = target.originalName, original != "Other", original != finalName {
            feedStore.renameCategory(original, to: finalName)
        }
        // Multi-membership: checking a feed adds this category (keeping its
        // others), unchecking removes only this one.
        let currentMembers = Set(feedStore.feeds.filter { $0.categories.contains(finalName) }.map(\.id))
        let removed = currentMembers.subtracting(selectedFeedIDs)
        feedStore.addCategory(finalName, toFeeds: selectedFeedIDs)
        feedStore.removeCategory(finalName, fromFeeds: removed)
        dismiss()
    }
}

// MARK: - OPML Document

struct OPMLDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.xml] }

    var feeds: [Feed]

    init(feeds: [Feed]) {
        self.feeds = feeds
    }

    init(configuration: ReadConfiguration) throws {
        self.feeds = []
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let data = OPMLService().export(feeds: feeds)
        return FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - Manager list separators

extension View {
    /// Row separators inset equally on both sides (the row insets), instead
    /// of starting at the leading inset and running to the sheet's edge.
    func managerRowSeparators() -> some View {
        self
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
    }
}
