import Foundation
import SwiftUI

/// Refresh progress on its own store, split out of `UIStateStore` for the
/// same reason that store was split out of `FeedStore`: `@EnvironmentObject`
/// invalidates on ANY `objectWillChange`, and while the refresh counters
/// shared a store with article selection, every ~500ms progress tick
/// re-rendered the panes that observe selection (article list, reader,
/// cards, TV). Only the toolbar's refresh chip declares this store; anything
/// that needs `isRefreshing` outside a render pass reads it through
/// `FeedStore.refreshProgress` without subscribing.
///
/// Ownership mirrors `UIStateStore`: `FeedStore` creates and strongly owns
/// the instance and drives the lifecycle below from its refresh flows. This
/// store never references `FeedStore` back, so the reference is one-way.
@MainActor
final class RefreshProgressStore: ObservableObject {
    /// Ticked ~2×/sec by FeedStore's batched flush while a multi-feed
    /// refresh runs. Setters are funneled through the methods below so views
    /// can't perturb refresh state.
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var refreshTotalCount: Int = 0
    @Published private(set) var refreshCompletedCount: Int = 0

    func refreshDidStart() {
        isRefreshing = true
    }

    /// Set once per refresh, after the fetchable-feed set is known.
    func setRefreshProgress(total: Int, completed: Int) {
        refreshTotalCount = total
        refreshCompletedCount = completed
    }

    /// Guarded so ticks where no feed finished don't publish at all.
    func updateRefreshCompleted(_ completed: Int) {
        guard refreshCompletedCount != completed else { return }
        refreshCompletedCount = completed
    }

    func refreshDidEnd() {
        isRefreshing = false
        refreshTotalCount = 0
        refreshCompletedCount = 0
    }
}
