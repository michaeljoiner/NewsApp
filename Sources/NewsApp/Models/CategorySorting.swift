import Foundation

// MARK: - Category Sorting

/// Helpers for applying the user-defined custom category order. Lifted to file
/// scope so MasonryCardsView (cards/newspaper layout) can share the same logic.
enum CategorySorting {
    /// Categories listed in `order` come first in their listed sequence; the rest
    /// fall through to alphabetical. Ensures newly-discovered categories don't
    /// vanish just because the user hasn't ranked them yet.
    static func applyCustom(order: [String], to categories: [String]) -> [String] {
        let orderIndex = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        return categories.sorted { a, b in
            switch (orderIndex[a], orderIndex[b]) {
            case let (lhs?, rhs?): return lhs < rhs
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a < b
            }
        }
    }

    static func applyCustomSidebarOrder(
        order: [SidebarCustomOrderItem],
        to items: [SidebarCustomOrderItem]
    ) -> [SidebarCustomOrderItem] {
        let available = Set(items)
        let saved = order.filter { available.contains($0) }
        let savedSet = Set(saved)
        return saved + items.filter { !savedSet.contains($0) }
    }

    /// Generic ID-keyed variant of `applyCustom` for feeds and accounts:
    /// items whose id appears in `order` come first in that sequence; the
    /// rest keep their incoming order (pass them pre-sorted for a fallback).
    /// Deliberately not `sorted(by:)` — Swift's sort is unstable, so unlisted
    /// items are partitioned instead to preserve their relative order.
    static func applyCustomIDOrder<T>(order: [String], to items: [T], id: (T) -> String) -> [T] {
        guard !order.isEmpty else { return items }
        let index = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        var listed: [(Int, T)] = []
        var rest: [T] = []
        for item in items {
            if let position = index[id(item)] {
                listed.append((position, item))
            } else {
                rest.append(item)
            }
        }
        return listed.sorted { $0.0 < $1.0 }.map(\.1) + rest
    }
}
