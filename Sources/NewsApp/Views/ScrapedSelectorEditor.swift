import SwiftUI

/// Form section of `EditFeedSheet` shown only for scraped (synthetic) feeds:
/// how articles are currently lifted off the page, plus an editor for
/// user-supplied CSS selectors. Custom selectors are the escape hatch for
/// pages auto-detection reads wrong, so the section leads with the current
/// strategy and keeps the editing surface behind an explicit affordance.
struct ScrapedSelectorSection: View {
    @EnvironmentObject private var feedStore: FeedStore
    let feed: Feed

    @State private var isEditing = false
    @State private var articleSelector = ""
    @State private var titleSelector = ""
    @State private var linkSelector = ""
    @State private var dateSelector = ""
    @State private var isTesting = false
    @State private var testTask: Task<Void, Never>?
    @State private var testOutcome: TestOutcome?
    @State private var isApplying = false

    private enum TestOutcome {
        case matched(count: Int, titles: [String])
        case noMatches
        case failed(String)
    }

    /// Read live from the store, not the `feed` snapshot: saving or
    /// reverting rewrites the config (and a revert lets the next fetch
    /// re-detect), and the mode line should follow.
    private var currentConfig: ScrapedFeedConfig? {
        feedStore.feeds.first(where: { $0.id == feed.id })?.scrapedConfig
    }

    var body: some View {
        Section("Article Extraction") {
            LabeledContent("Mode") {
                Text(modeLabel)
                    .foregroundStyle(.secondary)
            }
            // On the row, not the Section: a modified Section stops being
            // recognized as a form section and loses the grouped styling.
            .onDisappear {
                testTask?.cancel()
            }

            if isEditing {
                editorFields
            } else {
                storedSelectorRows
                Button("Edit Selectors") {
                    beginEditing()
                }
                .disabled(isApplying)
            }

            if currentConfig?.mode == .custom || isEditing {
                Button("Use Automatic Detection") {
                    revertToAutomatic()
                }
                .disabled(isApplying)
            }
        }
    }

    // MARK: - Read-only summary

    private var modeLabel: String {
        switch currentConfig?.mode {
        case .schemaOrg:
            return "Structured data (auto-detected)"
        case .semanticHTML:
            return "Markup pattern (auto-detected)"
        case .linkedHeadlines:
            return "Headline links (auto-detected)"
        case .custom:
            return "Custom selectors"
        case nil:
            return "Automatic (detects on next refresh)"
        }
    }

    @ViewBuilder
    private var storedSelectorRows: some View {
        if let config = currentConfig {
            selectorRow("Article container", config.articleSelector)
            selectorRow("Title", config.titleSelector)
            selectorRow("Link", config.linkSelector)
            selectorRow("Date", config.dateSelector)
        }
    }

    @ViewBuilder
    private func selectorRow(_ label: String, _ selector: String?) -> some View {
        if let selector, !selector.isEmpty {
            LabeledContent(label) {
                Text(selector)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // MARK: - Editor

    @ViewBuilder
    private var editorFields: some View {
        TextField("Article container", text: $articleSelector, prompt: Text("e.g. div.story"))
            .textFieldStyle(.roundedBorder)
        TextField("Title", text: $titleSelector, prompt: Text("optional, e.g. h2"))
            .textFieldStyle(.roundedBorder)
        TextField("Link", text: $linkSelector, prompt: Text("optional, e.g. a"))
            .textFieldStyle(.roundedBorder)
        TextField("Date", text: $dateSelector, prompt: Text("optional, e.g. time"))
            .textFieldStyle(.roundedBorder)
        Text("CSS selectors, matched inside each article container. Leave the optional fields blank to use the container's own heading and first link.")
            .font(.caption)
            .foregroundStyle(.secondary)

        HStack {
            Button {
                runTest()
            } label: {
                HStack {
                    if isTesting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(isTesting ? "Testing..." : "Test")
                }
            }
            .disabled(!hasContainerSelector || isTesting || isApplying)

            Button("Save Selectors") {
                applyCustomSelectors()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!hasContainerSelector || isApplying)

            Button("Cancel") {
                cancelEditing()
            }
            .disabled(isApplying)
        }

        if let outcome = testOutcome {
            testOutcomeView(outcome)
        }
    }

    @ViewBuilder
    private func testOutcomeView(_ outcome: TestOutcome) -> some View {
        switch outcome {
        case .matched(let count, let titles):
            VStack(alignment: .leading, spacing: 2) {
                Text(count == 1 ? "Matched 1 article" : "Matched \(count) articles")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                ForEach(titles, id: \.self) { title in
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        case .noMatches:
            Text("No articles matched these selectors.")
                .font(.caption)
                .foregroundStyle(.red)
        case .failed(let message):
            Text("Test failed: \(message)")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    // MARK: - Actions

    private var hasContainerSelector: Bool {
        !articleSelector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func beginEditing() {
        let config = currentConfig
        articleSelector = config?.articleSelector ?? ""
        titleSelector = config?.titleSelector ?? ""
        linkSelector = config?.linkSelector ?? ""
        dateSelector = config?.dateSelector ?? ""
        testOutcome = nil
        isEditing = true
    }

    private func cancelEditing() {
        testTask?.cancel()
        isTesting = false
        testOutcome = nil
        isEditing = false
    }

    /// A draft is always saved/tested as `.custom` with `autoDetected` off:
    /// user-authored selectors must never be second-guessed by the scraper's
    /// stale-selector re-detection.
    private func draftConfig() -> ScrapedFeedConfig {
        func trimmedOrNil(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return ScrapedFeedConfig(
            mode: .custom,
            articleSelector: trimmedOrNil(articleSelector),
            titleSelector: trimmedOrNil(titleSelector),
            linkSelector: trimmedOrNil(linkSelector),
            dateSelector: trimmedOrNil(dateSelector),
            autoDetected: false
        )
    }

    private func runTest() {
        testTask?.cancel()
        isTesting = true
        testOutcome = nil
        let draft = draftConfig()
        let siteURL = feed.feedURL
        testTask = Task {
            do {
                let result = try await feedStore.testScrapedConfig(draft, siteURL: siteURL)
                guard !Task.isCancelled else { return }
                testOutcome = result.matchedCount == 0
                    ? .noMatches
                    : .matched(count: result.matchedCount, titles: result.sampleTitles)
            } catch {
                // A cancelled fetch (sheet closed, test re-run) is not a
                // failure worth reporting; anything else is.
                guard !Task.isCancelled else { return }
                testOutcome = .failed(error.localizedDescription)
            }
            isTesting = false
        }
    }

    private func applyCustomSelectors() {
        testTask?.cancel()
        isTesting = false
        isApplying = true
        let config = draftConfig()
        Task {
            await feedStore.updateScrapedConfig(config, forFeedID: feed.id)
            isApplying = false
            isEditing = false
            testOutcome = nil
        }
    }

    private func revertToAutomatic() {
        testTask?.cancel()
        isTesting = false
        isApplying = true
        Task {
            await feedStore.updateScrapedConfig(nil, forFeedID: feed.id)
            isApplying = false
            isEditing = false
            testOutcome = nil
        }
    }
}
