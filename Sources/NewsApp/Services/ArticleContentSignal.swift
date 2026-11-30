import Combine
import Foundation

/// Fires when an article's stored payload (text or reader markup) changes.
///
/// The open reader listens so each escalation tier's result paints the
/// moment it lands, instead of after the whole pipeline returns. Kept off
/// `FeedStore`'s own publisher on purpose: a store publish re-diffs every
/// kept-alive surface, while this reaches only the readers subscribed to
/// it.
@MainActor
final class ArticleContentSignal {
    static let shared = ArticleContentSignal()

    let changed = PassthroughSubject<UUID, Never>()

    func contentDidChange(_ articleID: UUID) {
        changed.send(articleID)
    }
}

/// Why the full-story pipeline ended without a full story.
enum FullExtractionOutcome: Equatable, Sendable {
    /// The device was offline; retry when the connection returns.
    case offline
    /// The site couldn't be reached or timed out.
    case unreachable
    /// The page loaded but held only a teaser (paywall, bot wall).
    case summaryOnly
}
