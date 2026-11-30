import SwiftUI

// MARK: - Rules Management

/// Management list for filter rules — mirrors TopicsManagementView's layout:
/// header with count and add button, rows that edit on click, inline enable
/// switch, delete. Lives in the Manage Sources window's Rules tab.
struct RulesManagementView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @State private var ruleSheet: RuleSheetMode?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(feedStore.filterRules.count == 1 ? "1 Rule" : "\(feedStore.filterRules.count) Rules")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ManagerHelpButton(title: "Rules", items: [
                    ("text.magnifyingglass", "Match keywords",
                     "A rule looks for any of its keywords in each story, in headlines only or in the full text. A keyword with spaces matches as a whole phrase."),
                    ("bolt", "Then act",
                     "Hide removes matching stories from every list (bookmarks are kept). Muffle shrinks them to one quiet line. Mark as Read, Bookmark and Notify act on stories as they arrive."),
                    ("scope", "Choose where",
                     "Apply a rule everywhere, to one folder, or to a single feed."),
                    ("clock.arrow.circlepath", "Past stories",
                     "Hide and Muffle also apply to stories you already have. Mark as Read and Bookmark only touch new ones."),
                    ("switch.2", "Turn off anytime",
                     "Use a rule's switch to pause it without deleting it."),
                ])
                Spacer()
                Button {
                    ruleSheet = .create
                } label: {
                    Label("New Rule", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)

            Divider()

            if feedStore.filterRules.isEmpty {
                ContentUnavailableView(
                    "No Rules",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("Automatically hide, muffle, mark read, bookmark, or get notified about stories matching keywords.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(feedStore.filterRules) { rule in
                        RuleManagementRow(
                            rule: rule,
                            onEdit: { ruleSheet = .edit(rule) },
                            onDelete: { feedStore.deleteFilterRule(id: rule.id) },
                            onToggleEnabled: { isOn in
                                var updated = rule
                                updated.isEnabled = isOn
                                feedStore.updateFilterRule(updated)
                            }
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { ruleSheet = .edit(rule) }
                        .contextMenu {
                            Button("Edit") { ruleSheet = .edit(rule) }
                            Divider()
                            Button("Delete", role: .destructive) {
                                feedStore.deleteFilterRule(id: rule.id)
                            }
                        }
                    }
                .listRowInsets(EdgeInsets(top: 4, leading: 24, bottom: 4, trailing: 24))
                .managerRowSeparators()
                }
                .listStyle(.plain)
            .scrollContentBackground(.hidden)
            }
        }
        .sheet(item: $ruleSheet) { mode in
            FilterRuleEditorView(
                rule: mode.rule,
                isPresented: Binding(
                    get: { ruleSheet != nil },
                    set: { if !$0 { ruleSheet = nil } }
                )
            )
            .environmentObject(feedStore)
        }
        .onReceive(StageHarness.viewCommands) { command in
            if command == "newRule" { ruleSheet = .create }
        }
    }
}

private enum RuleSheetMode: Identifiable {
    case create
    case edit(FilterRule)

    var id: String {
        switch self {
        case .create: return "create"
        case .edit(let rule): return rule.id.uuidString
        }
    }

    var rule: FilterRule? {
        switch self {
        case .create: return nil
        case .edit(let rule): return rule
        }
    }
}

private struct RuleManagementRow: View {
    let rule: FilterRule
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onToggleEnabled: (Bool) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: rule.action.systemImage)
                .foregroundStyle(rule.isEnabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(rule.displayName)
                        .font(.headline)
                        .foregroundStyle(rule.isEnabled ? .primary : .secondary)
                    if !rule.isEnabled {
                        Text("Off")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                            .foregroundStyle(.secondary)
                    }
                }
                Text("\(rule.action.label) · \(rule.keywords.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { onToggleEnabled($0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .help(rule.isEnabled ? "Rule is on" : "Rule is off")
            Button("Edit", action: onEdit)
                .buttonStyle(.bordered)
            Button {
                onDelete()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.bordered)
            .help("Delete rule — your feeds and articles are not affected")
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Rule Editor

/// Create/edit sheet for a FilterRule — follows TopicEditorView's layout:
/// header with Cancel/Save, grouped form, keyword chips, live match preview.
struct FilterRuleEditorView: View {
    @EnvironmentObject private var feedStore: FeedStore
    /// nil when creating a new rule.
    let rule: FilterRule?
    @Binding var isPresented: Bool

    @State private var name: String
    /// Committed keyword chips.
    @State private var keywords: [String]
    /// Text being typed for the next chip; committed on Return or comma.
    @State private var keywordInput = ""
    @State private var matchScope: Topic.MatchScope
    @State private var action: FilterRule.Action
    @State private var scopeKind: ScopeKind
    @State private var scopeCategory: String
    @State private var scopeFeedURL: String
    @State private var isEnabled: Bool
    /// Live system permission state, mirrored from the topic editor so the
    /// notify action's hint updates when the user returns from System Settings.
    @ObservedObject private var notifier = TopicNotificationManager.shared
    @State private var showDeleteConfirmation = false
    /// nil until the first debounced preview computes.
    @State private var previewCount: Int?
    /// Session snapshot of stored story texts for body-scoped previews.
    @State private var storedBodyTexts: [UUID: String]?

    private enum ScopeKind: String, CaseIterable, Identifiable {
        case everywhere
        case category
        case feed

        var id: String { rawValue }

        var label: String {
            switch self {
            case .everywhere: return "Everywhere"
            case .category: return "One Category"
            case .feed: return "One Source"
            }
        }
    }

    init(rule: FilterRule?, isPresented: Binding<Bool>) {
        self.rule = rule
        self._isPresented = isPresented
        self._name = State(initialValue: rule?.name ?? "")
        self._keywords = State(initialValue: rule?.keywords ?? [])
        self._matchScope = State(initialValue: rule?.matchScope ?? .headline)
        self._action = State(initialValue: rule?.action ?? .mute)
        self._isEnabled = State(initialValue: rule?.isEnabled ?? true)
        switch rule?.scope {
        case .category(let category):
            self._scopeKind = State(initialValue: .category)
            self._scopeCategory = State(initialValue: category)
            self._scopeFeedURL = State(initialValue: "")
        case .feed(let feedURL):
            self._scopeKind = State(initialValue: .feed)
            self._scopeCategory = State(initialValue: "")
            self._scopeFeedURL = State(initialValue: feedURL)
        default:
            self._scopeKind = State(initialValue: .everywhere)
            self._scopeCategory = State(initialValue: "")
            self._scopeFeedURL = State(initialValue: "")
        }
    }

    /// Chips plus whatever is still sitting uncommitted in the input field.
    private var parsedKeywords: [String] {
        var result = keywords
        for pending in Topic.parseKeywords(keywordInput)
        where !result.contains(where: { $0.caseInsensitiveCompare(pending) == .orderedSame }) {
            result.append(pending)
        }
        return result
    }

    private var sortedFeeds: [Feed] {
        feedStore.feeds.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var resolvedScope: FilterRule.Scope {
        switch scopeKind {
        case .everywhere:
            return .everywhere
        case .category:
            return .category(scopeCategory)
        case .feed:
            return .feed(feedURL: scopeFeedURL)
        }
    }

    /// A category/feed scope with nothing picked yet can't be saved.
    private var scopeIsComplete: Bool {
        switch scopeKind {
        case .everywhere: return true
        case .category: return !scopeCategory.isEmpty
        case .feed: return !scopeFeedURL.isEmpty
        }
    }

    /// Draft rule reflecting the current form state, used for the live match
    /// preview (via its matcher topic) and for saving.
    private var draft: FilterRule {
        var updated = rule ?? FilterRule(name: "", keywords: [])
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.keywords = parsedKeywords
        updated.matchScope = matchScope
        updated.action = action
        updated.scope = resolvedScope
        updated.isEnabled = isEnabled
        return updated
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(rule == nil ? "New Rule" : "Edit Rule")
                    .font(.headline)
                Spacer()
                Button("Cancel") {
                    isPresented = false
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)

                Button("Save") {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .disabled(parsedKeywords.isEmpty || !scopeIsComplete)
            }
            .padding()

            Divider()

            Form {
                Section("Keywords") {
                    KeywordChipsField(keywords: $keywords, input: $keywordInput)
                    HStack {
                        Text("Return or comma adds a keyword; multi-word keywords match as phrases.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !parsedKeywords.isEmpty, let previewCount {
                            Text("\(previewCount.formatted(.number)) matching now")
                                .font(.caption)
                                .foregroundStyle(previewCount == 0 ? .secondary : .primary)
                                .monospacedDigit()
                                .help("Stories in your library matching these keywords")
                        }
                    }
                }

                Section("Action") {
                    Picker("When a story matches", selection: $action) {
                        ForEach(FilterRule.Action.allCases) { action in
                            Label(action.label, systemImage: action.systemImage)
                                .tag(action)
                        }
                    }
                    Text(action.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if action == .notify {
                        if notifier.authorizationStatus == .denied {
                            HStack {
                                Text("Notifications for NewsApp are turned off in System Settings.")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button("Open Settings") {
                                    notifier.openNotificationSettings()
                                }
                                .controlSize(.small)
                            }
                        } else if notifier.isAuthorized {
                            Label("Notifications are on.", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    }
                }

                Section {
                    Picker("Match against", selection: $matchScope) {
                        ForEach(Topic.MatchScope.allCases) { scope in
                            Text(scope.label).tag(scope)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Applies to", selection: $scopeKind) {
                        ForEach(ScopeKind.allCases) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }

                    if scopeKind == .category {
                        Picker("Category", selection: $scopeCategory) {
                            if scopeCategory.isEmpty {
                                Text("Choose…").tag("")
                            }
                            ForEach(feedStore.allCategories(), id: \.self) { category in
                                Text(category).tag(category)
                            }
                        }
                    } else if scopeKind == .feed {
                        Picker("Source", selection: $scopeFeedURL) {
                            if scopeFeedURL.isEmpty {
                                Text("Choose…").tag("")
                            }
                            ForEach(sortedFeeds) { feed in
                                Text(feed.name).tag(feed.feedURL.absoluteString)
                            }
                        }
                    }

                    HStack(alignment: .center) {
                        Text("Name")
                        LeadingTextField(text: $name, placeholder: draft.displayName)
                            .frame(maxWidth: .infinity)
                    }
                    .help("Optional. Left blank, the action and first keyword are used.")

                    Toggle("Enabled", isOn: $isEnabled)
                }

                if rule != nil {
                    Section {
                        Button(role: .destructive) {
                            showDeleteConfirmation = true
                        } label: {
                            HStack {
                                Image(systemName: "trash")
                                Text("Delete Rule")
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 560, height: rule == nil ? 520 : 580)
        // Notify needs system permission: ask the moment the user picks it,
        // and revert to the previous action if permission is denied.
        .onChange(of: action) { oldValue, newValue in
            guard newValue == .notify else { return }
            Task {
                let granted = await notifier.ensureAuthorization()
                if !granted {
                    action = oldValue
                }
            }
        }
        .task { await notifier.refreshAuthorizationStatus() }
        // Coming back from System Settings re-activates the app; re-check so
        // the hint under the action picker updates without reopening the sheet.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await notifier.refreshAuthorizationStatus() }
        }
        // Debounced live preview, identical to the topic editor's: recomputes
        // 400ms after the last edit via the rule's matcher topic.
        .task(id: "\(parsedKeywords.joined(separator: ","))\u{1}\(matchScope.rawValue)") {
            guard !parsedKeywords.isEmpty else {
                previewCount = nil
                return
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            if matchScope == .headlineAndBody, storedBodyTexts == nil {
                storedBodyTexts = await feedStore.topicPreviewBodyTexts()
                guard !Task.isCancelled else { return }
            }
            let count = await feedStore.matchCount(for: draft.matcherTopic, bodyTexts: storedBodyTexts)
            guard !Task.isCancelled else { return }
            previewCount = count
        }
        .confirmationDialog("Delete Rule?", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let rule {
                    feedStore.deleteFilterRule(id: rule.id)
                }
                isPresented = false
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete \"\(rule?.displayName ?? "")\"? Your feeds and articles are not affected.")
        }
    }

    private func save() {
        let saved = draft
        if rule == nil {
            feedStore.addFilterRule(saved)
        } else {
            feedStore.updateFilterRule(saved)
        }
        isPresented = false
    }
}
