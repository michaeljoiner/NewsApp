import Foundation
import SwiftUI

/// Hot, narrow-interest UI state, split out of `FeedStore` so its publishes
/// don't re-render every pane. `@EnvironmentObject` invalidates on ANY
/// `objectWillChange` of the observed object, so while article selection and
/// live search lived on the same `ObservableObject` as the article corpus,
/// every click re-rendered the sidebar — the most expensive pane at large
/// feed counts — along with panes that actually cared. Only views that read
/// one of these properties declare this store; the sidebar deliberately does
/// not. Refresh progress lives on `RefreshProgressStore` for the same
/// reason: its ~500ms ticks must not invalidate the selection observers
/// gathered here.
///
/// `selectedSidebarItem` stays on `FeedStore` on purpose: every pane
/// (including the sidebar) legitimately re-renders when it changes, and
/// moving it here would force the sidebar to observe this store — re-coupling
/// it to exactly the high-frequency publishes this split removes.
///
/// Ownership: `FeedStore` creates and strongly owns the instance (`uiState`)
/// and writes to it from navigation/refresh flows. This store never
/// references `FeedStore` back, so the strong reference is one-way — no
/// retain cycle, and no optionality for call sites to defend against.
@MainActor
final class UIStateStore: ObservableObject {
    /// The article shown in the reader pane. Changes on every click and
    /// arrow-key step — the single most frequent user-driven publish.
    @Published var selectedArticleID: UUID?

    /// The committed search query (already debounced by the toolbar field).
    /// Read by the article and radio lists; never by the sidebar.
    @Published var searchText: String = ""

    /// Bumped by `clearSearch()` so the toolbar field also drops a draft that
    /// was never committed, which a `searchText` change can't tell it about.
    @Published private(set) var searchClearSeq = 0
    private var pendingSearch: Task<Void, Never>?

    /// Commits `query` after a pause in typing, replacing any query still
    /// waiting. Each commit re-filters the whole article set.
    func scheduleSearch(_ query: String, after delay: Duration = .milliseconds(250)) {
        pendingSearch?.cancel()
        pendingSearch = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.pendingSearch = nil
            self.searchText = query
        }
    }

    /// Clears the query, including one still waiting to be committed.
    func clearSearch() {
        guard pendingSearch != nil || !searchText.isEmpty else { return }
        pendingSearch?.cancel()
        pendingSearch = nil
        searchText = ""
        searchClearSeq += 1
    }

    /// A keyboard-driven request to keep the selection (and one neighbor in
    /// the travel direction) on screen. Only keyboard navigation publishes
    /// this; a mouse click already targets a visible row, so clicks
    /// deliberately leave it untouched and never auto-scroll. The list scrolls
    /// the minimum amount to reveal `revealID` — no anchor — so a row that's
    /// already visible doesn't get yanked to an edge (an anchored scroll
    /// jerked the selection from the bottom to the top when stepping up).
    /// `seq` makes two identical requests distinct so the list's `.onChange`
    /// still fires (e.g. holding the arrow at the last row).
    struct ArticleNavScroll: Equatable {
        /// The row to bring into view — the neighbor beyond the selection when
        /// one exists, else the selection itself at the edge.
        let revealID: UUID
        let seq: Int
    }
    @Published var articleNavScroll: ArticleNavScroll?
    private var navScrollSeq = 0

    func requestArticleNavScroll(revealID: UUID) {
        navScrollSeq += 1
        articleNavScroll = ArticleNavScroll(revealID: revealID, seq: navScrollSeq)
    }
}
