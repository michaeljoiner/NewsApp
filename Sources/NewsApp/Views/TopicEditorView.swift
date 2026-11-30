import SwiftUI

/// Create/edit sheet for a Topic — a saved keyword search across all feeds.
/// Follows EditFeedSheet's layout: header with Cancel/Save, grouped form.
struct TopicEditorView: View {
    @EnvironmentObject private var feedStore: FeedStore
    /// nil when creating a new topic.
    let topic: Topic?
    @Binding var isPresented: Bool

    @State private var name: String
    /// Committed keyword chips.
    @State private var keywords: [String]
    /// Text being typed for the next chip; committed on Return or comma.
    @State private var keywordInput = ""
    @State private var matchScope: Topic.MatchScope
    @State private var notificationsEnabled: Bool
    /// Live system permission state, so the hint under the toggle updates
    /// when the user grants/revokes access in System Settings and returns.
    @ObservedObject private var notifier = TopicNotificationManager.shared
    @State private var showDeleteConfirmation = false
    /// nil until the first debounced preview computes.
    @State private var previewCount: Int?
    /// Session snapshot of stored story texts for body-scoped previews;
    /// fetched on first need, reused by every debounced recompute.
    @State private var storedBodyTexts: [UUID: String]?

    init(topic: Topic?, isPresented: Binding<Bool>) {
        self.topic = topic
        self._isPresented = isPresented
        self._name = State(initialValue: topic?.name ?? "")
        self._keywords = State(initialValue: topic?.keywords ?? [])
        self._matchScope = State(initialValue: topic?.matchScope ?? .headlineAndBody)
        self._notificationsEnabled = State(initialValue: topic?.notificationsEnabled ?? false)
    }

    /// Chips plus whatever is still sitting uncommitted in the input field,
    /// so closing the sheet mid-typing doesn't drop the last keyword.
    private var parsedKeywords: [String] {
        var result = keywords
        for pending in Topic.parseKeywords(keywordInput)
        where !result.contains(where: { $0.caseInsensitiveCompare(pending) == .orderedSame }) {
            result.append(pending)
        }
        return result
    }

    /// Draft topic reflecting the current form state, used for the live
    /// match preview and for saving.
    private var draft: Topic {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let keywords = parsedKeywords
        var updated = topic ?? Topic(name: "", keywords: [])
        updated.name = trimmedName.isEmpty ? (keywords.first ?? "Topic") : trimmedName
        updated.keywords = keywords
        updated.matchScope = matchScope
        updated.notificationsEnabled = notificationsEnabled
        return updated
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(topic == nil ? "New Topic" : "Edit Topic")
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
                .disabled(parsedKeywords.isEmpty)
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

                Section {
                    Picker("Match against", selection: $matchScope) {
                        ForEach(Topic.MatchScope.allCases) { scope in
                            Text(scope.label).tag(scope)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(alignment: .center) {
                        Text("Name")
                        LeadingTextField(text: $name, placeholder: parsedKeywords.first ?? "Topic name")
                            .frame(maxWidth: .infinity)
                    }
                    .help("Shown in the sidebar. Left blank, the first keyword is used.")

                    Toggle("Notify me about new stories", isOn: $notificationsEnabled)
                        .help("While the app is open, a refresh that finds new matching stories posts a notification")
                    if notificationsEnabled {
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

                if topic != nil {
                    Section {
                        Button(role: .destructive) {
                            showDeleteConfirmation = true
                        } label: {
                            HStack {
                                Image(systemName: "trash")
                                Text("Delete Topic")
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        // Ask for system permission the moment the user opts in, so the
        // decision happens in context instead of at the first notification.
        .onChange(of: notificationsEnabled) { _, enabled in
            guard enabled else { return }
            Task { await notifier.ensureAuthorization() }
        }
        .task { await notifier.refreshAuthorizationStatus() }
        // Coming back from System Settings re-activates the app; re-check so
        // the hint flips to "Notifications are on" without reopening the sheet.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await notifier.refreshAuthorizationStatus() }
        }
        // Debounced live preview: recomputes 400ms after the last edit so the
        // full-library keyword scan doesn't run per keystroke.
        .task(id: "\(parsedKeywords.joined(separator: ","))\u{1}\(matchScope.rawValue)") {
            guard !parsedKeywords.isEmpty else {
                previewCount = nil
                return
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            // Stored bodies are fetched once per sheet session and reused by
            // every recompute; the corpus can't change while the user types.
            if draft.matchScope == .headlineAndBody, storedBodyTexts == nil {
                storedBodyTexts = await feedStore.topicPreviewBodyTexts()
                guard !Task.isCancelled else { return }
            }
            let count = await feedStore.matchCount(for: draft, bodyTexts: storedBodyTexts)
            guard !Task.isCancelled else { return }
            previewCount = count
        }
        .confirmationDialog("Delete Topic?", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let topic {
                    feedStore.deleteTopic(id: topic.id)
                }
                isPresented = false
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete \"\(topic?.name ?? "")\"? Your feeds and articles are not affected.")
        }
    }

    private func save() {
        let saved = draft
        if topic == nil {
            feedStore.addTopic(saved)
            // Show the new topic's matches right away.
            feedStore.selectedSidebarItem = .topic(saved.id)
        } else {
            feedStore.updateTopic(saved)
        }
        isPresented = false
    }
}

// MARK: - Keyword chips

/// Token-style keyword entry: committed keywords render as removable pills,
/// and the trailing text field commits on Return or comma. Backspace in an
/// empty field removes the last pill.
struct KeywordChipsField: View {
    @Binding var keywords: [String]
    @Binding var input: String
    /// One-shot signal consumed by ChipInputField to grab keyboard focus.
    @State private var inputFocused = false

    var body: some View {
        // The last subview (the text field) is placed inline after the chips
        // and given the remainder of the row, so typing continues right where
        // the pills end instead of dropping to a separate line.
        ChipFlowLayout(spacing: 6, trailingFieldMinWidth: 130) {
            ForEach(keywords, id: \.self) { keyword in
                KeywordChip(text: keyword) {
                    keywords.removeAll { $0 == keyword }
                }
            }
            ChipInputField(
                text: $input,
                focusRequested: $inputFocused,
                placeholder: keywords.isEmpty ? "e.g. Los Angeles Lakers" : "Add keyword",
                onCommit: commitInput,
                onDeleteEmpty: {
                    guard !keywords.isEmpty else { return }
                    keywords.removeLast()
                }
            )
            .onChange(of: input) { _, newValue in
                // A comma commits everything before it, exactly like Return.
                guard newValue.contains(",") else { return }
                let parts = newValue.split(separator: ",", omittingEmptySubsequences: false)
                for part in parts.dropLast() {
                    commit(String(part))
                }
                input = String(parts.last ?? "")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { inputFocused = true }
    }

    private func commitInput() {
        commit(input)
        input = ""
    }

    private func commit(_ raw: String) {
        let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty,
              !keywords.contains(where: { $0.caseInsensitiveCompare(keyword) == .orderedSame })
        else { return }
        keywords.append(keyword)
    }
}

/// Rounded single-line field that stays left-aligned inside a grouped Form,
/// where a SwiftUI TextField's text and prompt are right-aligned by the form's
/// value styling (same cause as ChipInputField below).
struct LeadingTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.alignment = .left
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = placeholder
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LeadingTextField
        init(_ parent: LeadingTextField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
    }
}

/// AppKit-backed inline input for the chips row. A SwiftUI TextField inside a
/// grouped Form gets right-aligned at the NSTextField level (the form's value
/// styling), which no SwiftUI alignment modifier overrides — so we own the
/// field directly: left-aligned, borderless, Return commits, Backspace on an
/// empty field removes the last chip.
private struct ChipInputField: NSViewRepresentable {
    @Binding var text: String
    /// One-shot focus request; reset after focus is taken.
    @Binding var focusRequested: Bool
    var placeholder: String
    var onCommit: () -> Void
    var onDeleteEmpty: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.alignment = .left
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
        field.placeholderString = placeholder
        if focusRequested {
            if field.window?.firstResponder != field.currentEditor() {
                field.window?.makeFirstResponder(field)
            }
            DispatchQueue.main.async { focusRequested = false }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ChipInputField

        init(_ parent: ChipInputField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onCommit()
                return true
            }
            if commandSelector == #selector(NSResponder.deleteBackward(_:)), textView.string.isEmpty {
                parent.onDeleteEmpty()
                return true
            }
            return false
        }
    }
}

private struct KeywordChip: View {
    let text: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(text)
                .font(.callout)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove \"\(text)\"")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.accentColor.opacity(0.22)))
        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1))
    }
}

/// Left-to-right wrapping layout for the chips row. Rows grow downward as
/// chips fill the available width. The LAST subview is treated as the text
/// input: it is placed inline after the final chip and stretched across the
/// remainder of that row (wrapping to a fresh row only when less than
/// `trailingFieldMinWidth` is left).
struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 6
    var trailingFieldMinWidth: CGFloat = 130

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let isField = index == subviews.count - 1
            let measured = subview.sizeThatFits(.unspecified)
            let needed = isField ? trailingFieldMinWidth : measured.width
            if x > 0, x + needed > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += needed + spacing
            rowHeight = max(rowHeight, measured.height)
        }
        return CGSize(width: proposal.width ?? x, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let isField = index == subviews.count - 1
            let measured = subview.sizeThatFits(.unspecified)
            let needed = isField ? trailingFieldMinWidth : measured.width
            if x > bounds.minX, x + needed > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            // The field gets whatever is left of its row so the caret sits
            // right after the chips and clicks anywhere on the row focus it.
            let placedWidth = isField ? max(trailingFieldMinWidth, bounds.maxX - x) : measured.width
            subview.place(
                at: CGPoint(x: x, y: y + max(0, (rowHeight - measured.height) / 2)),
                proposal: ProposedViewSize(width: placedWidth, height: measured.height)
            )
            x += placedWidth + spacing
            rowHeight = max(rowHeight, measured.height)
        }
    }
}
