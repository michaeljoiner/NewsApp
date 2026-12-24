import Foundation
import SwiftUI
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

@MainActor
final class FeedStore: ObservableObject {
    static let allFeedsID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let favoritesID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    static let unreadID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    @Published var feeds: [Feed] = [] {
        didSet {
            feedInfoByID = Dictionary(uniqueKeysWithValues: feeds.map {
                ($0.id, (name: $0.name, category: $0.primaryCategory))
            })
            feedByID = Dictionary(uniqueKeysWithValues: feeds.map { ($0.id, $0) })
            // Service-backed feeds only; a miss here is the fast path that
            // keeps read/star writes on local feeds free of any queue work.
            serviceAccountIDByFeed = feeds.reduce(into: [:]) {
                if let accountID = $1.accountID { $0[$1.id] = accountID }
            }
            feedsByCategoryCache = nil
            feedsByCategoryByAccountCache = [:]
            allCategoriesCache = nil
            unreadCountByCategoryCache = nil
            sidebarSortedFeedsCache = [:]
        }
    }
    /// Saved keyword searches shown in the sidebar's Topics section.
    @Published private(set) var topics: [Topic] = []
    /// Triage rules: keyword matches that mute, muffle, mark read, star, or
    /// notify. They share the topics' matching pipeline (see `matcherTopics`).
    @Published private(set) var filterRules: [FilterRule] = []
    /// Per-feed options keyed by feed URL string — the identity that
    /// survives sync. Absent key means all defaults.
    @Published private(set) var feedOptionsByURL: [String: FeedOptions] = [:]
    /// Bumped whenever the mute/muffle sets change, so list views that pass
    /// plain values into UIKit engines know to re-evaluate.
    @Published private(set) var ruleEffectsVersion = 0

    struct FeedOptions: Codable, Hashable, Sendable {
        /// Open this feed's stories in the web view instead of the reader.
        var openInWebView: Bool = false
        /// Banner new arrivals from this feed (local notification, one
        /// grouped banner per refresh pass).
        var notifyNewStories: Bool = false
        /// Whether the offline prefetcher downloads this feed's stories.
        var offlineEnabled: Bool = true
    }
    @Published var articlesByFeed: [UUID: [Article]] = [:] {
        didSet {
            if let mutation = pendingPointMutation {
                applyPointMutationToCaches(mutation)
                pendingPointMutation = nil
            } else if let flushed = pendingBulkContentFlush {
                pendingBulkContentFlush = nil
                applyBulkContentFlushToCaches(flushed)
            } else if preservePatchedArticleIndex {
                // The writer already patched the value/location indexes for
                // exactly the feeds it replaced (see patchArticleIndex), so
                // only the sorted lists rebuild. Without this, every refresh
                // flush dirtied the whole index and the next `article(for:)`
                // — a row's prewarm hook, the reader's body during the zoom
                // push — paid a full O(corpus) rebuild on the main thread
                // (measured 9–51ms on device, landing right at story-open).
                preservePatchedArticleIndex = false
                invalidateSortedArticlesCache()
            } else {
                invalidateArticleCache()
            }
        }
    }
    /// Publishes only on a real change. The sidebar List re-asserts its
    /// selection binding while AppKit syncs the table inside a view update;
    /// a plain @Published fires objectWillChange for those same-value writes
    /// ("Publishing changes from within view updates", 146 faults at launch
    /// plus onboarding).
    var selectedSidebarItem: SidebarSelection? {
        get { selectedSidebarItemStorage }
        set {
            let oldValue = selectedSidebarItemStorage
            guard oldValue != newValue else { return }
            objectWillChange.send()
            selectedSidebarItemStorage = newValue
            updateUnreadSnapshot(forSelectionChangeFrom: oldValue, to: newValue)
        }
    }
    private var selectedSidebarItemStorage: SidebarSelection? = .list(FeedStore.allFeedsID)
    /// IDs captured the moment the user entered the Unread smart list. Articles in this set
    /// stay visible in the Unread view even after being marked read, so keyboard navigation
    /// doesn't rug-pull. Cleared when the user navigates away.
    @Published private(set) var unreadSnapshotIDs: Set<UUID> = []

    /// Article selection and live search live on their own small store so
    /// their publishes don't invalidate every pane observing the data model
    /// (see UIStateStore for the full rationale). FeedStore owns the
    /// instance one-way — the UI store never references back, so there's no
    /// cycle — and reads/writes it directly from navigation flows without
    /// re-coupling the two objects' publishes.
    let uiState: UIStateStore

    /// Refresh progress rides a third store, observed only by the toolbar's
    /// progress chip: its ~500ms ticks must not re-render the panes that
    /// observe `uiState` for selection (see RefreshProgressStore). Same
    /// one-way ownership as `uiState`; non-render reads of `isRefreshing`
    /// go through this reference without subscribing.
    let refreshProgress: RefreshProgressStore

    /// Sync-service accounts (roster, statuses, engine registry, offline
    /// operation queue) on their own store — published rarely, observed only
    /// by the sidebar's account sections and the Accounts management tab
    /// (see AccountsStore). Same one-way ownership as `uiState`.
    let accountsStore: AccountsStore

    /// feedID → owning service account, mirrored from `feeds`. Read on every
    /// markRead/toggleStar; the dictionary miss for local feeds is what keeps
    /// the sync queue completely out of the common path.
    private var serviceAccountIDByFeed: [UUID: UUID] = [:]

    /// Optional iCloud sync. Off unless the user enables it; nil-safe everywhere.
    weak var cloudSync: CloudSyncManager?
    /// Remote read/star states that arrived before their article was cached
    /// locally, keyed by "feedURL\u{1}articleRef"; applied as articles load.
    private var pendingRemoteStates: [String: PendingRemoteState] = [:]
    /// What pending_remote_states.json holds (as last written or loaded);
    /// writes are skipped when the buffer matches it.
    private var lastPersistedPendingRemoteStates: [String: PendingRemoteState] = [:]
    /// In-flight service-account sync per account (see syncServiceAccount).
    private var serviceSyncTasks: [UUID: Task<Void, Never>] = [:]
    /// Refs (externalID and link) of read articles removed by retention
    /// pruning, per feed, with prune dates for expiry. Consulted on merge so
    /// a slow feed re-serving a months-old story re-adds it as read instead
    /// of resurrecting it unread and diverging from other devices.
    private var prunedReadRefsByFeed: [UUID: [String: Date]] = [:]

    /// Time when the app session started (for "new since session" badge mode)
    let sessionStartTime: Date = Date()
    /// Time of the last refresh (for "new since refresh" badge mode)
    @Published var lastRefreshTime: Date = Date()

    private let notificationManager: TopicNotificationManager
    private let persistence: PersistenceStore
    /// Disk-backed home of article bodies (feed HTML, extracted text, reader
    /// HTML). The model only carries has-flags; everything that needs the text
    /// goes through `articleContent(for:)`.
    let contentStore: ArticleContentStore
    /// Payloads produced this session (feed-inline HTML from a merge,
    /// extraction results, synced bookmark snapshots) waiting for their
    /// coalesced write into the content store, plus deletions for pruned
    /// articles. `articleContent(for:)` overlays this buffer so a payload is
    /// readable the moment it's staged, before its file lands.
    private var pendingContentSaves: [UUID: ArticleContent] = [:]
    private var pendingContentDeletes: Set<UUID> = []
    private var pendingContentFlushTask: Task<Void, Never>?
    private static let contentFlushDebounceMs: UInt64 = 500
    private let fetcher = FeedFetcher()
    private let discovery = FeedDiscovery()
    private let scraper = WebsiteScraper()
    private let faviconResolver = FaviconResolver()
    /// Feeds whose icon resolution already ran this session. The resolver's
    /// service fallback always yields something, so retrying never improves
    /// the result — it would just re-fetch the same candidates.
    private var iconResolutionAttemptedFeedIDs: Set<UUID> = []
    private let extractor = ReaderExtractor()
    private let documentLoader = ArticleDocumentLoader.shared
    private let automaticFullArticles: () -> Bool
    /// All ReaderView instances for an article await the same work. This matters
    /// for cards/TV overlays, where the preserved three-pane reader can coexist
    /// with the visible modal reader.
    private var contentLoadTasks: [UUID: Task<Void, Never>] = [:]
    /// Articles whose pages were already probed for an og:image this session —
    /// hit or miss. Session-scoped on purpose: a page that had no og:image
    /// today won't grow one mid-session, and probing means downloading the
    /// full article page. Internal read access so tests can observe it.
    private(set) var imageDiscoveryProbedIDs: Set<UUID> = []
    /// Articles whose content extraction failed or produced empty text this
    /// session. Prewarming (hover, visible cards) skips them so cursor sweeps
    /// don't re-download known-bad pages; the explicit-open path
    /// (`ensureContent`) intentionally bypasses this and retries once per
    /// open. Internal read access so tests can observe it.
    private(set) var contentLoadFailedIDs: Set<UUID> = []
    /// Legacy saved links can already have extracted bodies while retaining
    /// the share fallback title (host/full URL). Probe those pages at most
    /// once per session to recover the extracted headline on first open.
    private var savedLinkTitleRepairAttemptedIDs: Set<UUID> = []
    private let opmlService = OPMLService()
    private let gdeltService = GDELTService()
    private let polymarketService = PolymarketService()
    private let logger = AppLogger.shared
    private var autoRefreshTask: Task<Void, Never>?
    /// The automatic-refresh cadence, mirrored from settings by
    /// `configureAutoRefresh`. TTL pacing compares against it; the 5-minute
    /// floor matches both the setting's minimum and the launch refresh's
    /// staleness threshold.
    private var autoRefreshIntervalMinutes = 5
    private var hasLoaded = false
    private(set) var hasLoadedArticles = false
    private var articleLoadWaiters: [CheckedContinuation<Void, Never>] = []
    private var sortedArticlesCache: [SidebarSelection: [Article]] = [:]
    /// Last successfully built list per selection, kept when the fresh cache
    /// is invalidated. While a detached rebuild runs, renders serve this copy
    /// instead of re-sorting the corpus on the main actor — the previous
    /// design re-sorted All Feeds inline on every refresh flush, which is
    /// where scroll jank during refresh came from at large libraries.
    private var staleSortedArticlesCache: [SidebarSelection: [Article]] = [:]
    /// Selections whose sorted list is currently being rebuilt off-main.
    /// Guards against piling up duplicate rebuilds for the same selection.
    private var sortedRebuildInFlight: Set<SidebarSelection> = []
    /// Bumped whenever the sorted lists' inputs change (corpus swap, point
    /// mutation, feed filter/category change). A detached rebuild that
    /// finishes against an older generation is discarded and rescheduled, so
    /// a result computed from superseded data can never overwrite fresher
    /// state.
    private var sortedRebuildGeneration = 0
    /// Bumped when a selection's sorted list lands for the *first* time this
    /// session (no stale copy existed, so earlier reads returned []). Views
    /// that copy `sortedArticles` into their own state (newspaper cards)
    /// observe this to re-pull; plain body readers just re-render via
    /// `objectWillChange`.
    @Published private(set) var sortedListsPrimedVersion = 0
    /// At or below this many articles the sort+dedupe runs inline — small
    /// libraries keep fully synchronous behavior. Above it, ~a dozen or more
    /// milliseconds of main-thread work per invalidation, so the rebuild goes
    /// detached and the stale list is served meanwhile.
    #if os(iOS)
    /// Phone cores get a fraction of the desktop budget and ProMotion halves
    /// the frame window to ~8ms: a few thousand articles sorted inline is a
    /// visible hitch mid-scroll (each 500ms refresh flush re-triggered it).
    /// Above a few hundred, hand off to the detached rebuild and keep serving
    /// the stale list for the ~100ms it takes to land.
    private static let inlineSortLimit = 600
    #else
    private static let inlineSortLimit = 5_000
    #endif
    /// Memoized cross-feed dedupe key per article. Computing a key allocates
    /// a lowercased URL string; at large corpora that allocation per article
    /// per rebuild was a third of the rebuild cost. Entries carry the inputs
    /// that produced them (link, or title when there is no link) and are
    /// revalidated on use, so a merge that rewrites either never serves a
    /// stale key.
    private struct DedupeKeyEntry: Sendable {
        let link: URL?
        let title: String
        let key: String
    }
    private var dedupeKeyMemo: [UUID: DedupeKeyEntry] = [:]
    private var feedInfoByID: [UUID: (name: String, category: String?)] = [:]
    /// Full-value O(1) feed lookup, maintained alongside `feedInfoByID`.
    /// Callers that used `feeds.first(where:)` per article (sync staging,
    /// per-row icon resolution) were paying a linear scan of every feed each
    /// time.
    private var feedByID: [UUID: Feed] = [:]
    /// Memoized `feedsByCategory()` result. The sidebar derives half a dozen
    /// values from this dictionary on every render, and it only changes when
    /// `feeds` does — so it's rebuilt once per feeds mutation, not per access.
    private var feedsByCategoryCache: [String: [Feed]]?
    private var allCategoriesCache: [String]?
    /// Per-account variant of the memo above, only populated once service
    /// accounts exist (the single-account sidebar never asks for it).
    private var feedsByCategoryByAccountCache: [UUID?: [String: [Feed]]] = [:]
    /// Memoized per-category unread totals, derived from `unreadCountByFeed`.
    /// Category badges used to go through `sortedArticles(for:)` — a full
    /// build of the category's deduped display list per badge per render.
    /// Cleared whenever `feeds` or `unreadCountByFeed` change; rebuilt in one
    /// O(feeds) pass on the next badge read.
    private var unreadCountByCategoryCache: [String: Int]?
    private struct SidebarFeedsKey: Hashable {
        let accountID: UUID?
        let mode: SidebarSortMode
    }
    /// Memoized `sidebarSortedFeeds(accountID:mode:)` results. The ICU name
    /// collation is expensive enough to matter when the iOS sidebar body
    /// re-evaluates on every store publish. Name-ordered entries survive
    /// until `feeds` changes; unread-ordered entries also drop when a count
    /// moves.
    private var sidebarSortedFeedsCache: [SidebarFeedsKey: [Feed]] = [:]
    /// Number of bookmarked articles across the whole library, maintained
    /// incrementally so the Bookmarks sidebar row doesn't flatMap the corpus
    /// on every render. Recounted wholesale only when the corpus is replaced
    /// (launch load, cache clear).
    @Published private(set) var starredCount: Int = 0
    /// Matched article IDs per topic. Built lazily and extended incrementally:
    /// only articles absent from `topicEvaluatedArticleIDs` get keyword-scanned,
    /// so matching runs once per article rather than per render or per refresh.
    /// Read-state changes never touch this — membership depends only on text.
    private var topicMatchIDs: [UUID: Set<UUID>] = [:]
    /// Article IDs already evaluated against the current set of topics.
    /// Cleared whenever a topic is added, edited, or removed.
    private var topicEvaluatedArticleIDs: Set<UUID> = []
    /// Stories published longer ago than this never trigger a topic notification,
    /// no matter when they arrive. Rotating feeds (Yahoo Finance's "top stories"
    /// window, aggregator re-serves after the per-feed cap evicts) hand us
    /// day-old articles as first-time fetches; without a publication-age gate,
    /// each one banners as breaking news.
    private static let maxNotifiablePublishedAge: TimeInterval = 2 * 60 * 60
    /// Guards the single in-flight background topic scan; bumped generation
    /// invalidates a scan whose topics changed underneath it.
    private var topicScanInFlight = false
    private var topicScanGeneration = 0
    /// Topics whose keywords/scope changed (or that are brand new) and need a
    /// full rescan. Scoped per topic so editing one topic never blanks the
    /// others' contents.
    private var dirtyTopicIDs: Set<UUID> = []
    /// Debounced disk write of the topic match cache.
    private var pendingTopicMatchSaveTask: Task<Void, Never>?
    /// Stories hidden everywhere (except Bookmarks) by enabled mute rules.
    private(set) var mutedArticleIDs: Set<UUID> = []
    /// Stories collapsed to a stub row by enabled muffle rules.
    private(set) var muffledArticleIDs: Set<UUID> = []
    /// Unread muted stories per feed, so the O(1) sidebar badge memos can
    /// subtract what the lists hide. Rebuilt with the mute set; a muted
    /// story's read-state changing between rebuilds leaves the badge off by
    /// one until the next refresh pass — the same approximation trade the
    /// category badges already make for cross-feed duplicates.
    private var mutedUnreadByFeed: [UUID: Int] = [:]
    /// Articles each markRead/star rule already acted on, so a user's undo
    /// isn't overwritten on the next scan. Persisted.
    private var ruleActionLedger: [UUID: Set<UUID>] = [:]
    private var pendingRuleLedgerSaveTask: Task<Void, Never>?
    /// Redundant copies of a story carried by several feeds: every member of
    /// a same-headline group except the earliest-published one. Aggregate
    /// lists hide these when `hideDuplicateStories` is on; a feed's own list
    /// always shows its copy.
    private(set) var duplicateArticleIDs: Set<UUID> = []
    private var duplicateScanInFlight = false
    private var duplicateScanGeneration = 0

    /// Topics plus enabled filter rules lowered into matcher form. Rules
    /// ride the entire topic matching pipeline — inline scan, parallel
    /// background scan, persisted match cache — keyed by their own IDs.
    var matcherTopics: [Topic] {
        guard !filterRules.isEmpty else { return topics }
        return topics + filterRules.filter(\.isEnabled).map(\.matcherTopic)
    }

    /// Deterministic identity of the current matching inputs (topics AND
    /// rules). The persisted match cache is only restored when this matches,
    /// so stale results from edited topics or rules never survive a relaunch.
    private var topicsFingerprint: String {
        matcherTopics
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { "\($0.id.uuidString)|\($0.matchScope.rawValue)|\($0.keywords.joined(separator: ","))" }
            .joined(separator: "\u{1}")
    }
    private var articleIndex: [UUID: Article] = [:]
    private var articleLocationIndex: [UUID: (feedID: UUID, index: Int)] = [:]
    private var isArticleIndexDirty = true
    private struct PointMutation {
        let article: Article
        let feedID: UUID
        let index: Int
        let indexWasCurrent: Bool
        let invalidatedSelections: Set<SidebarSelection>
    }
    private var pendingPointMutation: PointMutation?
    /// One-shot flag consumed by `articlesByFeed`'s didSet: the writer
    /// already patched `articleIndex`/`articleLocationIndex` for the feeds it
    /// replaced, so the didSet must not mark the index dirty.
    private var preservePatchedArticleIndex = false
    /// A coalesced content-mutation flush in flight through the didSet — the
    /// flushed articles' cached copies are patched in place, one publish for
    /// the whole batch.
    private var pendingBulkContentFlush: [Article]?
    /// Content-flag mutations (extraction results, media fallbacks) staged
    /// for a coalesced model commit. Each prewarm completion used to write
    /// `articlesByFeed` directly — one objectWillChange per completion, and
    /// the device log showed completions clustering at 1–3/second while
    /// browsing, each re-diffing every kept-alive surface. `article(for:)`
    /// overlays this buffer, so flags read fresh the moment they're staged.
    private var pendingContentMutations: [UUID: PendingContentMutation] = [:]
    private var contentMutationFlushTask: Task<Void, Never>?
    private static let contentMutationFlushDelayMs: UInt64 = 400
    private struct PendingContentMutation {
        var article: Article
        /// The extracted text that produced this mutation, kept for the
        /// topic re-evaluation that runs at flush time.
        var bodyText: String?
    }
    private let persistenceQueue = DispatchQueue(label: "NewsApp.Persistence", qos: .utility)
    /// In-flight debounced article persistence task. Coalesces frequent mutations
    /// (mark-read, refresh, etc.) into a single disk write per ~750ms.
    private var pendingArticlePersistTask: Task<Void, Never>?
    private var pendingArticlePersistFeedIDs: Set<UUID> = []
    private var needsFullArticlePersist = false
    private var pendingFeedPersistTask: Task<Void, Never>?
    private var feedsNeedPersistence = false
    private var persistenceGeneration = 0
    private var checkpointSequence = 0
    private var completedCheckpointSequence = 0
    private var persistenceRetryTask: Task<Void, Never>?
    /// Consecutive failed checkpoints; drives the retry backoff.
    private var persistenceRetryAttempt = 0
    @Published private(set) var persistenceError: String?
    private static let articlePersistDebounceMs: UInt64 = 750
    // nonisolated(unsafe): set once on the main actor, read only in deinit.
    nonisolated(unsafe) private var willTerminateObserver: NSObjectProtocol?

    deinit {
        if let obs = willTerminateObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - Refresh batching
    //
    // During a multi-feed refresh, each completed fetch used to mutate `articlesByFeed`
    // directly. With 1k feeds that produced hundreds of @Published invalidations per
    // second and made the sidebar chop while scrolling. Now per-feed merges are
    // collected in this buffer and flushed in a single tick every ~200ms, with a final
    // flush after the task group completes.
    // Internal (not private) so tests can stage a mid-refresh buffer and
    // verify bulk mutations aren't reverted by the flush.
    var refreshArticleBuffer: [UUID: [Article]] = [:]

    /// True when this session's article load couldn't read every shard. A
    /// shard that failed to read isn't represented in memory, so any
    /// full-corpus checkpoint this session must skip stale-shard pruning —
    /// deleting the "missing" file would destroy the only copy of that
    /// feed's articles. Internal so tests can exercise the gate.
    var hadShardLoadFailures = false
    private var refreshFeedBuffer: [UUID: FeedFetchPatch] = [:]

    /// Fetch-derived feed changes buffered during a refresh pass. Stored as a
    /// patch rather than a whole Feed copy: the flush applies it onto the feed
    /// as it exists *then*, so a rename, category edit, or enable toggle made
    /// during the up-to-500ms buffer window survives instead of being
    /// silently reverted by a stale snapshot.
    struct FeedFetchPatch {
        var lastAttemptAt: Date?
        var lastUpdated: Date?
        var lastFetchedAt: Date?
        var etag: String?
        var lastModified: String?
        var iconURL: URL?
        var feedDescription: String?
        var language: String?
        var ttlMinutes: Int?
        var scrapedConfig: ScrapedFeedConfig?
        var contentHash: String?
        var resetFailureCount = false
        var failureCountIncrement = 0
        /// Set with a failure mark: the HTTP status of that failure (nil for
        /// network/parse errors). Drives the permanent-failure backoff.
        var recordsFailureStatus = false
        var failureStatus: Int?

        func applied(to feed: Feed) -> Feed {
            var updated = feed
            if let lastAttemptAt { updated.lastAttemptAt = lastAttemptAt }
            if let lastUpdated { updated.lastUpdated = lastUpdated }
            if let lastFetchedAt { updated.lastFetchedAt = lastFetchedAt }
            if let etag { updated.etag = etag }
            if let lastModified { updated.lastModified = lastModified }
            if let iconURL { updated.iconURL = iconURL }
            if let feedDescription { updated.feedDescription = feedDescription }
            if let language { updated.language = language }
            if let ttlMinutes { updated.ttlMinutes = ttlMinutes }
            if let scrapedConfig { updated.scrapedConfig = scrapedConfig }
            if let contentHash { updated.contentHash = contentHash }
            if resetFailureCount {
                updated.failureCount = 0
                updated.lastFailureStatus = nil
            }
            updated.failureCount += failureCountIncrement
            if recordsFailureStatus { updated.lastFailureStatus = failureStatus }
            return updated
        }
    }
    private var refreshPersistFeedIDs: Set<UUID> = []
    private var refreshFlushTask: Task<Void, Never>?
    /// 500ms cadence balances perceived progress against sidebar invalidation cost.
    /// Tighter intervals smoothed the count animation but invalidated the sidebar too
    /// often during big refreshes and made scrolling feel jittery.
    #if os(iOS)
    /// Every flush invalidates the sorted caches and re-diffs whatever List
    /// is on screen; at 500ms that ran twice a second under the user's thumb
    /// for the whole refresh. The phone doesn't need live tallies that fast.
    /// 2.5s (from 1.5s): each content-changing flush costs a visible-surface
    /// re-layout and CA commit measured in the hundreds of milliseconds on
    /// device, so fewer flush windows per pass is the single cheapest lever
    /// on launch-refresh smoothness.
    private static let refreshFlushIntervalMs: UInt64 = 2_500
    #else
    private static let refreshFlushIntervalMs: UInt64 = 500
    #endif

    /// Mirror of the for-await loop's completion counter, updated cheaply (no @Published
    /// invalidation). The periodic flush copies this into the progress store's
    /// `refreshCompletedCount`, so the toolbar chip sees one batched update per tick.
    private var inFlightCompletedCount: Int = 0

    // Polymarket sort cache: [feedID: [sort: articles]]
    private var polymarketSortCache: [UUID: [PolymarketSort: [Article]]] = [:]
    /// The in-flight fast refresh per Polymarket feed. A new sort or refresh
    /// cancels the previous one so a slow, superseded response can't land
    /// over the sort the user picked last.
    private var polymarketRefreshTasks: [UUID: Task<Void, Never>] = [:]
    @Published var polymarketLoadingFeedID: UUID?

    /// O(1) cache of unread counts per feed, kept in sync with `articlesByFeed`.
    /// Sidebar badge math used to iterate every feed's article list on every render —
    /// with 1k feeds that scaled poorly. Now: update incrementally at every mutation.
    @Published private(set) var unreadCountByFeed: [UUID: Int] = [:] {
        didSet {
            unreadCountByCategoryCache = nil
            sidebarSortedFeedsCache = sidebarSortedFeedsCache.filter { $0.key.mode != .byUnreadCount }
        }
    }

    /// The persistence and content stores are injectable so tests can point
    /// disk writes at a temporary directory instead of the live Application
    /// Support container. The UI and refresh-progress stores default to
    /// fresh instances; the app injects `feedStore.uiState` and
    /// `feedStore.refreshProgress` into the environment alongside the store.
    init(persistence: PersistenceStore = PersistenceStore(),
         contentStore: ArticleContentStore = ArticleContentStore(),
         uiState: UIStateStore = UIStateStore(),
         refreshProgress: RefreshProgressStore = RefreshProgressStore(),
         accounts: AccountsStore? = nil,
         notificationManager: TopicNotificationManager = .shared,
         automaticFullArticles: @escaping () -> Bool = {
             UserDefaults.standard.object(forKey: "automaticFullArticles") as? Bool ?? true
         }) {
        self.automaticFullArticles = automaticFullArticles
        self.notificationManager = notificationManager
        self.persistence = persistence
        self.contentStore = contentStore
        self.uiState = uiState
        self.refreshProgress = refreshProgress
        // Defaults to sharing this store's persistence so accounts.json and
        // sync_queue.json land next to feeds.json (and in tests, in the same
        // temp directory).
        self.accountsStore = accounts ?? AccountsStore(persistence: persistence)
        persistence.onMetadataWriteFailure { [weak self] in
            Task { @MainActor [weak self] in self?.recordPersistenceFailure() }
        }
    }

    /// Background actions must await the corpus, not merely start its decode.
    func loadArticlesIfNeeded() async {
        loadIfNeeded(backgroundRefresh: false)
        guard !hasLoadedArticles else { return }
        await withCheckedContinuation { articleLoadWaiters.append($0) }
    }

    /// - Parameter backgroundRefresh: When `false`, the delayed background
    ///   refresh at the end of the launch load is skipped. The iOS app root
    ///   drives its own launch `refreshAll` and passing `true` there raced
    ///   two full passes against each other (whichever started first won and
    ///   the other silently no-opped, with different concurrency and
    ///   bookkeeping). The Mac app keeps the default.
    func loadIfNeeded(backgroundRefresh: Bool = true) {
        guard !hasLoaded else { return }
        hasLoaded = true
        let timer = logger.begin("loadIfNeeded")
        logger.log("App launch: loading feeds and cache")

        // Load feeds first (fast, required for UI)
        if let savedFeeds = persistence.loadFeeds() {
            feeds = savedFeeds
            logger.log("Loaded feeds from disk count=\(feeds.count)")
        } else {
            feeds = []
            logger.log("First launch: no feeds")
        }

        // Categories are now the single custom grouping; fold any legacy custom
        // lists into categories once so existing users keep their organization.
        migrateCustomListsIntoCategories()

        topics = persistence.loadTopics() ?? []
        if !topics.isEmpty {
            logger.log("Loaded topics from disk count=\(topics.count)")
        }
        filterRules = persistence.loadFilterRules() ?? []
        feedOptionsByURL = persistence.loadFeedOptions() ?? [:]
        ruleActionLedger = persistence.loadRuleActionLedger() ?? [:]
        if !filterRules.isEmpty {
            logger.log("Loaded filter rules from disk count=\(filterRules.count)")
        }

        ensureSelectionValid()
        registerTerminationFlush()
        timer.end()

        // Decode the potentially large article corpus away from the main actor.
        // Feeds/sidebar render immediately; cached stories publish in one update
        // as soon as decoding completes, before background refresh begins.
        let persistence = self.persistence
        let contentStore = self.contentStore
        Task(priority: .utility) {
            let loadedResult = await Task.detached(priority: .userInitiated) { () -> (byFeed: [UUID: [Article]], count: Int, legacyContent: [UUID: ArticleContent], hadLoadFailures: Bool) in
                let loaded = await persistence.loadArticles()
                // Summaries stored before boilerplate cleanup existed keep
                // their junk on disk; re-clean on the way in so the whole
                // corpus renders clean without a migration pass.
                let articles = (loaded?.articles ?? []).map { article -> Article in
                    var article = article
                    let collapsedTitle = article.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    if !collapsedTitle.isEmpty { article.title = collapsedTitle }
                    if let summary = article.summary {
                        article.summary = FeedBoilerplate.cleanSummaryText(summary)
                    }
                    if let author = article.author {
                        article.author = FeedBoilerplate.cleanAuthor(author)
                    }
                    return article
                }
                return (Dictionary(grouping: articles, by: \Article.feedID), articles.count,
                        loaded?.legacyContent ?? [:], loaded?.hadLoadFailures ?? false)
            }.value
            // One-time content migration: payloads found inline in old-format
            // shards move into the content store BEFORE the articles go live —
            // once the model is visible any debounced persist rewrites shards
            // without payloads, so the files must already exist. Interruptions
            // are safe to re-run: each article's file write is idempotent, and
            // the fat shard survives until the full checkpoint below lands.
            var legacyContentSaved = true
            if !loadedResult.legacyContent.isEmpty {
                legacyContentSaved = await contentStore.saveBatch(loadedResult.legacyContent)
                if !legacyContentSaved {
                    self.stageContentSaves(loadedResult.legacyContent)
                    self.schedulePersistArticles()
                }
                self.logger.log("Migrated inline article content to content store count=\(loadedResult.legacyContent.count)")
            }
            self.hadShardLoadFailures = loadedResult.hadLoadFailures
            if loadedResult.count > 0 {
                var loaded = loadedResult.byFeed
                // Preserve any data a manual action managed to fetch while disk
                // loading was in flight; current session values win by stable ID.
                for (feedID, current) in self.articlesByFeed where !current.isEmpty {
                    var byID = Dictionary(uniqueKeysWithValues: (loaded[feedID] ?? []).map { ($0.id, $0) })
                    for article in current { byID[article.id] = article }
                    loaded[feedID] = Array(byID.values).sorted {
                        ($0.publishedAt ?? $0.addedAt) > ($1.publishedAt ?? $1.addedAt)
                    }
                }
                // Same protection for merges still sitting in the refresh
                // buffer: they were computed against the pre-load corpus, and
                // the flush commits them wholesale — unreconciled, they would
                // overwrite the feed's disk history (read/star state, aged-out
                // stories) and persist the loss.
                self.reconcileRefreshBuffer(withLoadedCorpus: loaded)
                self.articlesByFeed = loaded
                self.sweepDuplicateArticles()
                // Restore states that were fetched but unbound when a past
                // session ended; in-memory entries (newer) win on collision.
                if let stored = self.persistence.loadPendingRemoteStates(), !stored.isEmpty {
                    self.pendingRemoteStates.merge(stored) { current, _ in current }
                    self.lastPersistedPendingRemoteStates = stored
                }
                if let pruned = self.persistence.loadPrunedReadRefs() {
                    self.prunedReadRefsByFeed = pruned
                }
                self.applyPendingRemoteStates()
                self.logger.log("Loaded cached articles count=\(loadedResult.count)")
            }

            await self.restoreTopicMatchCache()
            self.invalidateArticleCache()
            self.rebuildUnreadCountCache()
            // Duplicate index over the loaded corpus, off-main; until it
            // lands, aggregate lists simply show every copy.
            self.scheduleDuplicateScan()
            // Warm the display lists the first surface will ask for, off the
            // main actor, before any view's cold read has to choose between
            // an inline sort and a blank beat waiting for a detached rebuild.
            self.primeSortedLists()
            self.hasLoadedArticles = true
            let waiters = self.articleLoadWaiters
            self.articleLoadWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            // The iOS landing list can enter Unread during the hidden
            // pre-build, before this corpus landed — its snapshot captured
            // empty and the keep-read-rows-visible behavior silently
            // degraded to live filtering. Backfill it now.
            if self.selectedSidebarItem == .list(FeedStore.unreadID), self.unreadSnapshotIDs.isEmpty {
                self.captureUnreadSnapshot()
            }

            // One-time migrations happen after first paint and off-main: the
            // legacy articles.json monolith becomes per-feed shards, and any
            // shard that still carried inline payloads (moved to the content
            // store above) is rewritten slim by the same full checkpoint.
            if legacyContentSaved && (persistence.hasLegacyArticleStore || !loadedResult.legacyContent.isEmpty) {
                let snapshot = self.allArticles()
                let prune = !loadedResult.hadLoadFailures
                self.persistenceQueue.async {
                    persistence.saveArticles(snapshot, pruneStaleShards: prune)
                }
            }

            // Orphan sweep, once the launch dust settles: content files whose
            // article no longer exists (a crash between an article removal and
            // its content delete) go away. The age guard inside the sweep
            // protects payloads written for stories arriving right now.
            // Skipped entirely when any shard failed to load: those articles
            // still exist even though they aren't in memory, and sweeping
            // against a partial corpus would permanently delete their bodies.
            if loadedResult.hadLoadFailures {
                self.logger.log("Skipping content orphan sweep: article shard load failures")
            } else {
                Task(priority: .utility) { [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard let self else { return }
                    let live = Set(self.allArticles().lazy.map(\.id))
                    let removed = await contentStore.sweepOrphans(keeping: live)
                    if removed > 0 {
                        self.logger.log("Content orphan sweep removed=\(removed)")
                    }
                }
            }
            // Offline reader images: age + size eviction, once per launch,
            // utility priority (re-downloadable, so load failures don't matter).
            OfflineImageStore.scheduleLaunchSweep()

            try? await Task.sleep(nanoseconds: 500_000_000)
            let retentionDays = UserDefaults.standard.integer(forKey: "articleRetentionDays")
            self.cleanupOldArticles(retentionDays: retentionDays > 0 ? retentionDays : 30)
            if backgroundRefresh {
                await refreshAllInBackground()
            }
        }
    }

    /// The refresh pass currently in flight, whichever entry point started
    /// it. A refresh request that lands while one is running awaits this
    /// instead of silently returning — before, a pull-to-refresh during an
    /// auto/background pass snapped the spinner away with nothing visibly
    /// happening, which read as the app ignoring the gesture.
    private var activeRefreshTask: Task<Void, Never>?

    /// Background refresh - less aggressive, doesn't block UI. Internal so
    /// the iOS app root can use it as the launch pass: stale-gated (feeds
    /// fetched in the last 5 minutes are skipped) and 6-way concurrent,
    /// where the full `refreshAll` pool at launch put 24 fetches, per-flush
    /// invalidations, and the topic scan under the first Feeds-tab open.
    func refreshAllInBackground() async {
        if let existing = activeRefreshTask {
            await existing.value
            return
        }
        guard !refreshProgress.isRefreshing else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performBackgroundRefresh()
        }
        activeRefreshTask = task
        defer { activeRefreshTask = nil }
        await task.value
    }

    private func performBackgroundRefresh() async {
        guard !refreshProgress.isRefreshing else { return }

        // Only refresh feeds that are stale (haven't been updated in last 5 minutes)
        let staleThreshold: TimeInterval = 5 * 60
        let now = Date()

        var ttlSkippedCount = 0
        let staleFeeds = feeds.filter { feed in
            // Service-backed feeds never direct-fetch: their service is the
            // sync channel, and the engine pass after the worker pool covers
            // them (PRD §6.3).
            guard feed.accountID == nil else { return false }
            guard feed.isEnabled && canAttemptFetch(feed) else { return false }
            if Self.shouldSkipForTTL(feed, cadenceMinutes: autoRefreshIntervalMinutes, now: now) {
                ttlSkippedCount += 1
                return false
            }
            guard let lastFetch = feed.lastFetchedAt else { return true }
            return now.timeIntervalSince(lastFetch) > staleThreshold
        }
        if ttlSkippedCount > 0 {
            logger.log("Background refresh skipped \(ttlSkippedCount) feeds within TTL")
        }

        guard !staleFeeds.isEmpty else {
            logger.log("Background refresh skipped - all feeds fresh")
            // Service accounts still get their sync pass — freshness of the
            // local pool says nothing about them.
            await syncServiceAccounts()
            checkTopicNotifications()
            return
        }

        refreshProgress.refreshDidStart()
        beginRefreshBatching(totalCount: staleFeeds.count)
        logger.log("Background refresh start stale=\(staleFeeds.count)")

        // Parallel fetch with controlled concurrency
        await withTaskGroup(of: Void.self) { group in
            let maxConcurrent = 6
            var iterator = staleFeeds.makeIterator()
            var active = 0

            func startNext() -> Bool {
                guard let feed = iterator.next() else { return false }
                active += 1
                group.addTask { [self] in
                    _ = await self.fetchSingleFeed(feed: feed)
                    await MainActor.run { self.inFlightCompletedCount += 1 }
                }
                return true
            }

            for _ in 0..<min(maxConcurrent, staleFeeds.count) {
                _ = startNext()
            }

            for await _ in group {
                active -= 1
                _ = startNext()
            }
        }

        endRefreshBatching()
        persistFeeds(feeds)
        let changedFeedIDs = refreshPersistFeedIDs
        refreshPersistFeedIDs.removeAll(keepingCapacity: true)
        schedulePersistArticles(feedIDs: changedFeedIDs)
        // Service accounts sync inside the same pass, after the local pool,
        // so their merged entries are in the store before the notification
        // check below.
        await syncServiceAccounts()
        refreshProgress.refreshDidEnd()
        checkTopicNotifications()
        logger.log("Background refresh complete")
    }

    func configureAutoRefresh(enabled: Bool, intervalMinutes: Int) {
        autoRefreshTask?.cancel()
        autoRefreshIntervalMinutes = max(5, intervalMinutes)
        guard enabled else { return }

        let interval = UInt64(autoRefreshIntervalMinutes * 60)
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                // A cancelled sleep throws; `try?` used to swallow that and
                // run one more full refresh after the timer was reconfigured.
                do {
                    try await Task.sleep(nanoseconds: interval * 1_000_000_000)
                } catch {
                    break
                }
                guard !Task.isCancelled, let self else { break }
                await self.refreshAll(respectTTL: true)
            }
        }
    }

    // MARK: - Publisher TTL pacing

    /// TTLs declared longer than this are treated as bogus and capped, so a
    /// feed that ships <ttl>525600</ttl> can't freeze itself out of automatic
    /// refresh for a year.
    nonisolated static let maxHonoredTTLMinutes = 24 * 60

    /// Whether an automatic refresh should leave this feed alone because the
    /// publisher's declared refresh interval (RSS <ttl>) hasn't elapsed since
    /// the feed last produced content. Publishers declare a TTL to ask for
    /// less traffic; honoring it costs nothing when it's longer than our own
    /// cadence. TTLs at or below the cadence are ignored — the timer already
    /// spaces fetches that far apart, so gating on them would be a no-op that
    /// only adds a code path. A feed that has never produced content
    /// (`lastUpdated == nil`) is never held back: there is nothing to pace
    /// yet, and holding it would delay its first articles.
    nonisolated static func shouldSkipForTTL(
        _ feed: Feed,
        cadenceMinutes: Int,
        now: Date = Date()
    ) -> Bool {
        guard let ttlMinutes = feed.ttlMinutes, let lastUpdated = feed.lastUpdated else { return false }
        guard ttlMinutes > cadenceMinutes else { return false }
        let effectiveMinutes = min(ttlMinutes, maxHonoredTTLMinutes)
        return now.timeIntervalSince(lastUpdated) < TimeInterval(effectiveMinutes * 60)
    }

    /// Refresh every fetchable feed.
    ///
    /// - Parameter force: When `true`, feeds with no stored articles fetch
    ///   unconditionally (no `etag` / `lastModified` / content-hash skip), so
    ///   a feed emptied by retention can't stay stuck on 304s. Feeds that
    ///   have articles keep their conditional GET. The validators are
    ///   dropped only for the request, never persisted. This is the path for
    ///   user-initiated refresh (R key, toolbar button).
    /// - Parameter respectTTL: When `true`, feeds whose publisher-declared
    ///   <ttl> hasn't elapsed since they last produced content are skipped
    ///   (see `shouldSkipForTTL`). Only the automatic-refresh timer passes
    ///   `true`; user-initiated refreshes always check every feed.
    /// Wind down an in-flight `refreshAll` pass early. Cancellation drains
    /// the fetch pool (in-flight requests throw, queued feeds start
    /// pre-cancelled), then the pass runs its normal tail: buffered merges
    /// flush, persists schedule, and progress ends — so everything fetched
    /// before the cutoff is kept. The iOS background-refresh time budget
    /// calls this; a pass that beats the budget never notices.
    func cancelActiveRefresh() {
        activeRefreshTask?.cancel()
    }

    func refreshAll(force: Bool = false, respectTTL: Bool = false) async {
        if let existing = activeRefreshTask {
            await existing.value
            return
        }
        guard !refreshProgress.isRefreshing else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefreshAll(force: force, respectTTL: respectTTL)
        }
        activeRefreshTask = task
        defer { activeRefreshTask = nil }
        await task.value
    }

    private func performRefreshAll(force: Bool, respectTTL: Bool) async {
        guard !refreshProgress.isRefreshing else { return }
        refreshProgress.refreshDidStart()
        let timer = logger.begin("refreshAll")
        logger.log("Refresh start feeds=\(feeds.count) force=\(force)")

        // Get feeds that can be fetched, prioritizing selected feed
        let selectedFeedID: UUID? = {
            if case .feed(let id) = selectedSidebarItem { return id }
            return nil
        }()

        let now = Date()
        var ttlSkippedCount = 0
        let prioritized = feeds.filter { feed in
            // Service-backed feeds refresh through their account's engine
            // sync after the pool, never by fetching their URL directly
            // (PRD §6.3).
            guard feed.accountID == nil else { return false }
            guard feed.isEnabled && canAttemptFetch(feed) else { return false }
            if respectTTL, Self.shouldSkipForTTL(feed, cadenceMinutes: autoRefreshIntervalMinutes, now: now) {
                ttlSkippedCount += 1
                return false
            }
            return true
        }.sorted { a, b in
            // Prioritize selected feed
            if a.id == selectedFeedID { return true }
            if b.id == selectedFeedID { return false }
            // Then by last fetch time (older first)
            let aTime = a.lastFetchedAt ?? .distantPast
            let bTime = b.lastFetchedAt ?? .distantPast
            return aTime < bTime
        }
        // Round-robin by host so no single host (e.g. Reddit's 800 subreddit feeds)
        // monopolizes the first concurrent slots. Selected feed stays at the front.
        var fetchableFeeds = interleaveByHost(prioritized, pinningFront: selectedFeedID)
        if force {
            // Make the request unconditional only for feeds with no articles.
            // Those are the ones that need it: a feed whose list retention
            // wiped stays empty forever while the server keeps replying 304
            // against the surviving etag. Every other feed keeps its
            // conditional GET. The validators are dropped on the copy handed
            // to the fetch, not persisted; a successful fetch stores the
            // response's fresh ones.
            var unconditional = 0
            for index in fetchableFeeds.indices where currentArticles(for: fetchableFeeds[index].id).isEmpty {
                fetchableFeeds[index].etag = nil
                fetchableFeeds[index].lastModified = nil
                fetchableFeeds[index].contentHash = nil
                unconditional += 1
            }
            logger.log("Refresh force unconditional=\(unconditional)")
        }
        if ttlSkippedCount > 0 {
            logger.log("Refresh skipped \(ttlSkippedCount) feeds within TTL")
        }

        let totalFeeds = fetchableFeeds.count
        var completedFeeds = 0

        // Begin batched UI updates — fetchSingleFeed will write to the buffer instead
        // of `articlesByFeed` directly so that sidebar invalidations stay throttled.
        beginRefreshBatching(totalCount: totalFeeds)

        // Parallel fetch with controlled concurrency. 24 keeps the worker pool full
        // when slow / rate-limited hosts (Reddit, large news sites) stall some slots,
        // while staying well below URLSession's per-host limit (6) so we don't pile
        // extra pressure on any single host.
        await withTaskGroup(of: FeedFetchResult?.self) { group in
            let maxConcurrent = 24
            var feedIterator = fetchableFeeds.makeIterator()
            var activeTasks = 0

            // Helper to start a fetch task
            func startNextFetch() -> Bool {
                guard let feed = feedIterator.next() else { return false }
                activeTasks += 1
                group.addTask { [self] in
                    await self.fetchSingleFeed(feed: feed)
                }
                return true
            }

            // Start initial batch
            for _ in 0..<min(maxConcurrent, totalFeeds) {
                _ = startNextFetch()
            }

            // Process results and start new tasks as others complete. Counter is
            // incremented locally and mirrored to inFlightCompletedCount; the periodic
            // flush task copies it into the @Published `refreshCompletedCount` so views
            // see one update per tick instead of one per feed.
            for await _ in group {
                activeTasks -= 1
                completedFeeds += 1
                inFlightCompletedCount = completedFeeds

                // Start next task if available
                _ = startNextFetch()
            }
        }

        // End batching: cancel the periodic task and apply the final flush so any
        // buffered updates from the last few seconds land before we mark "done".
        endRefreshBatching()

        // Final persist (debounced — coalesces with any in-flight mark-read writes)
        persistFeeds(feeds)
        let changedFeedIDs = refreshPersistFeedIDs
        refreshPersistFeedIDs.removeAll(keepingCapacity: true)
        schedulePersistArticles(feedIDs: changedFeedIDs)

        // Each enabled service account runs its engine sync as part of the
        // same refresh pass — the local account's worker pool above is
        // untouched, and sync-merged entries land before the topic
        // notification check below fires.
        await syncServiceAccounts()

        refreshProgress.refreshDidEnd()
        lastRefreshTime = Date()
        extendUnreadSnapshotForRefresh()
        checkTopicNotifications()
        timer.end()
        logger.log("Refresh finished count=\(completedFeeds)")
    }

    // MARK: - Refresh batching helpers

    private func beginRefreshBatching(totalCount: Int) {
        refreshArticleBuffer = [:]
        refreshFeedBuffer = [:]
        refreshPersistFeedIDs.removeAll(keepingCapacity: true)
        inFlightCompletedCount = 0
        refreshProgress.setRefreshProgress(total: totalCount, completed: 0)
        refreshFlushTask?.cancel()
        refreshFlushTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: FeedStore.refreshFlushIntervalMs * 1_000_000)
                guard !Task.isCancelled, let self else { return }
                // Held during scroll gestures and UI transitions; the gate's
                // release handler flushes the backlog.
                if !self.backgroundWorkHeld {
                    self.flushRefreshBatch()
                }
            }
        }
    }

    private func endRefreshBatching() {
        refreshFlushTask?.cancel()
        refreshFlushTask = nil
        flushRefreshBatch()
    }

    /// Apply all pending per-feed merges in a single tick. The previous version
    /// subscripted `articlesByFeed[id] = …` and called `refreshUnreadCount(for:)` in a
    /// loop — each of those is a @Published dictionary write that fires
    /// `objectWillChange`, so a 150-feed batch produced 300 sidebar invalidations.
    /// Now we build the new dictionaries locally and assign each one exactly once,
    /// so a flush is two invalidations regardless of batch size.
    func flushRefreshBatch() {
        let hadWork = !refreshFeedBuffer.isEmpty || !refreshArticleBuffer.isEmpty
        let timer = hadWork ? logger.begin("flushRefreshBatch") : nil
        if !refreshFeedBuffer.isEmpty {
            var newFeeds = feeds
            var recipeChanges: [Feed] = []
            let indexByID = Dictionary(uniqueKeysWithValues: newFeeds.indices.map { (newFeeds[$0].id, $0) })
            for (feedID, patch) in refreshFeedBuffer {
                if let index = indexByID[feedID] {
                    let previousRecipe = newFeeds[index].scrapedConfig
                    newFeeds[index] = patch.applied(to: newFeeds[index])
                    if newFeeds[index].scrapedConfig != previousRecipe {
                        recipeChanges.append(newFeeds[index])
                    }
                }
            }
            feeds = newFeeds
            refreshFeedBuffer.removeAll(keepingCapacity: true)
            cloudSync?.feedsChanged(recipeChanges)
        }
        if !refreshArticleBuffer.isEmpty {
            refreshPersistFeedIDs.formUnion(refreshArticleBuffer.keys)
            patchArticleIndex(replacing: refreshArticleBuffer)
            var newArticles = articlesByFeed
            var newCounts = unreadCountByFeed
            for (feedID, articles) in refreshArticleBuffer {
                newArticles[feedID] = articles
                newCounts[feedID] = articles.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
            }
            articlesByFeed = newArticles
            unreadCountByFeed = newCounts
            refreshArticleBuffer.removeAll(keepingCapacity: true)
            // Freshly merged articles may be the ones held remote read/star
            // states have been waiting for (first sync on a joining device:
            // states land before articles). Bind them now, not at next
            // launch — the cloud won't re-deliver them.
            applyPendingRemoteStates()
        }
        refreshProgress.updateRefreshCompleted(inFlightCompletedCount)
        timer?.end()
    }

    /// Remove stored duplicate copies of the same story (same externalID or
    /// link within one feed) left behind by the overlapping-refresh bug that
    /// re-appended a concurrent merge's insert. Keeps the copy that carries
    /// state — read/starred beats untouched, then the earliest addedAt.
    private func sweepDuplicateArticles() {
        // Collect every feed's cleaned list first and publish once at the
        // end — the per-feed `articlesByFeed[feedID] =` writes fired two
        // objectWillChange bursts and a full sorted-cache invalidation per
        // feed with dupes, in a tight loop on the main actor at launch.
        var cleanedByFeed: [UUID: [Article]] = [:]
        var allRemoveIDs: [UUID] = []
        for (feedID, list) in articlesByFeed {
            var keeperByKey: [String: Int] = [:]
            var removeIDs = Set<UUID>()
            for (index, article) in list.enumerated() {
                let key = article.externalID.isEmpty ? (article.link?.absoluteString ?? article.id.uuidString) : article.externalID
                guard let keeperIndex = keeperByKey[key] else {
                    keeperByKey[key] = index
                    continue
                }
                let keeper = list[keeperIndex]
                func rank(_ a: Article) -> (Int, TimeInterval) {
                    ((a.isStarred ? 2 : 0) + (a.isRead ? 1 : 0), -a.addedAt.timeIntervalSinceReferenceDate)
                }
                if rank(article) > rank(keeper) {
                    removeIDs.insert(keeper.id)
                    keeperByKey[key] = index
                } else {
                    removeIDs.insert(article.id)
                }
            }
            guard !removeIDs.isEmpty else { continue }
            cleanedByFeed[feedID] = list.filter { !removeIDs.contains($0.id) }
            allRemoveIDs.append(contentsOf: removeIDs)
        }
        guard !cleanedByFeed.isEmpty else { return }
        var updated = articlesByFeed
        for (feedID, list) in cleanedByFeed { updated[feedID] = list }
        articlesByFeed = updated
        stageContentDeletes(allRemoveIDs)
        refreshUnreadCounts(for: cleanedByFeed.keys)
        schedulePersistArticles(feedIDs: Set(cleanedByFeed.keys))
        invalidateArticleCache()
        logger.log("Duplicate sweep removed=\(allRemoveIDs.count)")
    }

    /// Helper that returns the merged articles for a feed, peeking at the in-flight
    /// refresh buffer first so consecutive fetches of the same feed don't lose data.
    private func currentArticles(for feedID: UUID) -> [Article] {
        refreshArticleBuffer[feedID] ?? articlesByFeed[feedID] ?? []
    }

    /// Commit a merge outside the batched-refresh path: publish the list,
    /// refresh the badge, and stage the entry payloads / cap evictions for
    /// the content store.
    private func applyMergeResult(_ merged: MergeResult, for feedID: UUID) {
        patchArticleIndex(replacing: [feedID: merged.articles])
        articlesByFeed[feedID] = merged.articles
        // A concurrent full refresh may still hold this feed in its buffer;
        // this merge is strictly newer (it merged against the buffer), so
        // replace the buffered copy or the next flush reverts it.
        if refreshArticleBuffer[feedID] != nil {
            refreshArticleBuffer[feedID] = merged.articles
        }
        refreshUnreadCount(for: feedID)
        stageContentSaves(merged.newContent)
        stageContentDeletes(merged.prunedArticleIDs)
    }

    /// Fold main-actor changes that landed while a detached merge ran (from
    /// `baseline`) into its result, so committing it can't revert them.
    private func reconcilingDetachedMerge(_ result: MergeResult, baseline: [Article], feedID: UUID) -> MergeResult {
        var merged = result
        let current = currentArticles(for: feedID)
        merged.articles = Self.preservingPointMutations(
            baseline: baseline,
            current: current,
            merged: merged.articles
        )
        // Articles inserted since the baseline snapshot (an iCloud bookmark
        // materializing while the detached merge ran) are in neither the
        // baseline nor the merged list; committing the list wholesale would
        // drop them and orphan their starredCount increment.
        //
        // Match by identity key, not just UUID: when two refreshes of this
        // feed overlap, each detached merge mints its own Article (fresh
        // UUID) for the same new entry — re-appending the other refresh's
        // copy here stored every story twice.
        let baselineIDs = Set(baseline.lazy.map(\.id))
        let mergedIDs = Set(merged.articles.lazy.map(\.id))
        var mergedKeys = Set<String>()
        for article in merged.articles {
            mergedKeys.insert(article.externalID)
            if let link = article.link?.absoluteString { mergedKeys.insert(link) }
        }
        let inserted = current.filter { article in
            guard !baselineIDs.contains(article.id), !mergedIDs.contains(article.id) else { return false }
            if mergedKeys.contains(article.externalID) { return false }
            if let link = article.link?.absoluteString, mergedKeys.contains(link) { return false }
            return true
        }
        if !inserted.isEmpty {
            merged.articles.append(contentsOf: inserted)
            merged.articles.sort { ($0.publishedAt ?? $0.addedAt) > ($1.publishedAt ?? $1.addedAt) }
        }
        return merged
    }

    /// Fetch a single feed and update state immediately (progressive loading)
    private func fetchSingleFeed(feed: Feed) async -> FeedFetchResult? {
        do {
            let result = try await fetchUpdate(for: feed)

            let mergedArticles: (result: MergeResult, baseline: [Article])?
            if let entries = result.entries {
                let existing = currentArticles(for: feed.id)
                let pruned = prunedReadRefs(for: feed.id)
                let merged = await Task.detached(priority: .utility) {
                    Self.mergeEntries(entries: entries, existing: existing, feed: feed,
                                      prunedReadRefs: pruned)
                }.value
                // Nothing new, changed, or evicted: skip the buffer write,
                // the persist mark, and the lastUpdated bump. Fetch metadata
                // (etag, hash, lastFetchedAt) is still recorded below.
                mergedArticles = merged.isUnchanged ? nil : (merged, existing)
            } else {
                mergedArticles = nil
            }

            // Update state on main actor. During a full refresh, the merged article
            // list goes into `refreshArticleBuffer` and is committed in batched ticks
            // by the periodic flush task — that keeps the sidebar from invalidating
            // on every single per-feed completion.
            await MainActor.run {
                if feeds.contains(where: { $0.id == feed.id }) {
                    // Buffered as a patch, not a Feed copy — see FeedFetchPatch.
                    var patch = FeedFetchPatch()
                    patch.lastAttemptAt = Date()
                    if let pair = mergedArticles {
                        let merged = reconcilingDetachedMerge(pair.result, baseline: pair.baseline, feedID: feed.id)
                        refreshArticleBuffer[feed.id] = merged.articles
                        stageContentSaves(merged.newContent)
                        stageContentDeletes(merged.prunedArticleIDs)
                        patch.lastUpdated = Date()
                    }
                    patch.etag = result.etag
                    patch.lastModified = result.lastModified
                    patch.lastFetchedAt = Date()
                    patch.resetFailureCount = true
                    patch.iconURL = result.iconURL
                    patch.feedDescription = result.feedDescription
                    patch.language = result.language
                    patch.ttlMinutes = result.ttlMinutes
                    patch.scrapedConfig = result.scrapedConfig
                    patch.contentHash = result.contentHash
                    refreshFeedBuffer[feed.id] = patch
                }
            }
            logger.log("Feed ok name=\(feed.name)")
            return nil
        } catch {
            // A cancelled pass (background-refresh time budget, app teardown)
            // says nothing about the feed's health; recording it as a failure
            // would walk every queued feed toward fetch backoff.
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return nil
            }
            await MainActor.run {
                if feeds.contains(where: { $0.id == feed.id }) {
                    // Accumulate onto any pending patch so an earlier success
                    // in the same window isn't overwritten by the failure mark.
                    var patch = refreshFeedBuffer[feed.id] ?? FeedFetchPatch()
                    patch.lastAttemptAt = Date()
                    patch.failureCountIncrement += 1
                    patch.recordsFailureStatus = true
                    patch.failureStatus = (error as? FeedHTTPError)?.statusCode
                    refreshFeedBuffer[feed.id] = patch
                }
            }
            logger.error("Feed error name=\(feed.name) error=\(error.localizedDescription)")
            return nil
        }
    }

    private struct FeedUpdateResult {
        var entries: [FeedEntry]?
        var etag: String?
        var lastModified: String?
        var iconURL: URL?
        var feedDescription: String?
        var language: String?
        var ttlMinutes: Int?
        var scrapedConfig: ScrapedFeedConfig?
        /// RSS conditional-GET detail, carried only for the log line.
        var httpStatus: Int?
        var notModified = false
        /// RSS body hash to store for the next fetch's unchanged-body skip.
        var contentHash: String?
    }

    /// One fetch switch for every source kind, shared by the pooled refresh
    /// (fetchSingleFeed) and the single-feed refresh — a new kind, or a
    /// per-kind behavior change, lands in exactly one place.
    private func fetchUpdate(for feed: Feed) async throws -> FeedUpdateResult {
        switch feed.sourceKind {
        case .rss:
            return try await fetchRSSFeed(feed: feed)
        case .gdelt:
            return try await fetchGDELTFeed(feed: feed)
        case .polymarket:
            return try await fetchPolymarketFeed(feed: feed)
        case .scraped:
            return try await fetchScrapedFeed(feed: feed)
        case .savedLinks:
            // Nothing to fetch — saved links are appended locally and their
            // content arrives through the extraction pipeline.
            return FeedUpdateResult(notModified: true)
        }
    }

    private func fetchRSSFeed(feed: Feed) async throws -> FeedUpdateResult {
        // The unchanged-body skip only applies while the feed has articles:
        // an emptied list (retention) must re-merge even a byte-identical body.
        let previousHash = currentArticles(for: feed.id).isEmpty ? nil : feed.contentHash
        let result = try await fetcher.fetchFeed(
            from: feed.feedURL,
            etag: feed.etag,
            lastModified: feed.lastModified,
            previousContentHash: previousHash
        )
        let parsed = result.parseResult
        return FeedUpdateResult(
            entries: parsed?.entries,
            etag: result.etag,
            lastModified: result.lastModified,
            iconURL: Self.feedIconURL(from: parsed?.iconURL, feedURL: feed.feedURL),
            feedDescription: parsed?.description,
            language: parsed?.language,
            ttlMinutes: parsed?.ttlMinutes,
            httpStatus: result.httpStatus,
            notModified: result.notModified,
            contentHash: result.contentHash
        )
    }

    private func fetchScrapedFeed(feed: Feed) async throws -> FeedUpdateResult {
        let result = try await scraper.refresh(config: feed.scrapedConfig, siteURL: feed.feedURL)
        return FeedUpdateResult(entries: result.entries, scrapedConfig: result.updatedConfig)
    }

    /// The feed's declared icon as a usable absolute URL, or nil. Some feeds
    /// declare relative icon paths, and a few declare non-HTTP schemes that
    /// AsyncImage can't load.
    nonisolated private static func feedIconURL(from raw: String?, feedURL: URL) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw, relativeTo: feedURL)?.absoluteURL,
              url.scheme == "http" || url.scheme == "https" else { return nil }
        return url
    }

    private func fetchGDELTFeed(feed: Feed) async throws -> FeedUpdateResult {
        guard let config = feed.gdeltConfig else {
            throw GDELTServiceError.invalidQuery
        }
        let entries = try await gdeltService.fetchEntries(config: config)
        return FeedUpdateResult(entries: entries)
    }

    private func fetchPolymarketFeed(feed: Feed) async throws -> FeedUpdateResult {
        guard let config = feed.polymarketConfig else {
            throw PolymarketServiceError.invalidConfig
        }
        let entries = try await polymarketService.fetchEntries(config: config)
        return FeedUpdateResult(entries: entries)
    }

    /// - Parameter bypassThrottle: Skips the attempt-spacing/backoff gate.
    ///   Used when the user just changed how the feed fetches (e.g. saved new
    ///   extraction selectors): a refresh that silently no-ops because the
    ///   last attempt was seconds ago would make the save look broken.
    func refresh(feedID: UUID, bypassThrottle: Bool = false) async {
        guard let index = feeds.firstIndex(where: { $0.id == feedID }) else { return }
        if let accountID = feeds[index].accountID {
            // A service-backed feed has no direct-fetch path — refreshing it
            // means syncing its whole account (PRD §6.3).
            if let account = accountsStore.account(for: accountID), !account.isLocal {
                await syncServiceAccount(account)
                checkTopicNotifications()
            }
            return
        }
        do {
            if !bypassThrottle, !canAttemptFetch(feeds[index]) { return }
            feeds[index].lastAttemptAt = Date()
            let result = try await fetchUpdate(for: feeds[index])
            // Re-resolve after the await: the feed can be edited, moved, or
            // deleted while the fetch was in flight, and the stale index
            // would then write the result onto the wrong feed.
            // Merge off the main actor, like the pooled refresh: a 500-entry
            // merge (title cleanup, sort, cap) was a visible main-thread
            // stall on single-feed refresh. Merge against the refresh buffer
            // when a full refresh holds a newer list for this feed — merging
            // the published list would race the buffered merge and
            // drop/duplicate stories.
            var mergedPair: (result: MergeResult, baseline: [Article])?
            if let entries = result.entries,
               let mergeFeed = feeds.first(where: { $0.id == feedID }) {
                let existing = currentArticles(for: feedID)
                let pruned = prunedReadRefs(for: feedID)
                let merged = await Task.detached(priority: .userInitiated) {
                    Self.mergeEntries(entries: entries, existing: existing, feed: mergeFeed,
                                      prunedReadRefs: pruned)
                }.value
                if !merged.isUnchanged { mergedPair = (merged, existing) }
            }
            // Re-resolve after the awaits: the feed can be edited, moved, or
            // deleted while the fetch was in flight, and the stale index
            // would then write the result onto the wrong feed.
            guard let index = feeds.firstIndex(where: { $0.id == feedID }) else { return }
            // Build the updated feed locally and assign once: `feeds` is
            // @Published, and each subscript write fired its own
            // objectWillChange (eight per refresh).
            var updated = feeds[index]
            let previousScrapedConfig = updated.scrapedConfig
            if let pair = mergedPair {
                applyMergeResult(reconcilingDetachedMerge(pair.result, baseline: pair.baseline, feedID: feedID),
                                 for: feedID)
                updated.lastUpdated = Date()
            }
            updated.etag = result.etag ?? updated.etag
            updated.lastModified = result.lastModified ?? updated.lastModified
            updated.contentHash = result.contentHash ?? updated.contentHash
            if let iconURL = result.iconURL { updated.iconURL = iconURL }
            if let description = result.feedDescription { updated.feedDescription = description }
            if let language = result.language { updated.language = language }
            if let ttl = result.ttlMinutes { updated.ttlMinutes = ttl }
            if let config = result.scrapedConfig { updated.scrapedConfig = config }
            updated.lastFetchedAt = Date()
            updated.failureCount = 0
            updated.lastFailureStatus = nil
            feeds[index] = updated
            if let status = result.httpStatus {
                logger.log("Feed refresh ok name=\(updated.name) status=\(status) notModified=\(result.notModified)")
            } else {
                logger.log("Feed refresh ok name=\(updated.name) kind=\(updated.sourceKind.rawValue) count=\(result.entries?.count ?? 0)")
            }
            if updated.scrapedConfig != previousScrapedConfig {
                cloudSync?.feedsChanged([updated])
            }
        } catch {
            guard let index = feeds.firstIndex(where: { $0.id == feedID }) else { return }
            var updated = feeds[index]
            updated.failureCount += 1
            updated.lastFailureStatus = (error as? FeedHTTPError)?.statusCode
            feeds[index] = updated
            logger.error("Feed refresh error name=\(updated.name) error=\(error.localizedDescription)")
        }
        persistFeeds(feeds)
        schedulePersistArticles(feedIDs: [feedID])
        checkTopicNotifications()
    }

    func addFeed(from input: String) async -> Result<Feed, Error> {
        await addFeed(from: input, category: nil)
    }

    func addFeed(from input: String, category: String?) async -> Result<Feed, Error> {
        do {
            let discoveryResult = try await discovery.discover(from: input)
            // Sites with no feed at all can still be followed when discovery
            // found an extractable article listing on the page itself.
            if discoveryResult.feeds.isEmpty, let scrapedCandidate = discoveryResult.scrapedCandidate {
                return addScrapedFeed(scrapedCandidate, category: category)
            }
            let candidate = try await resolveBestFeed(from: discoveryResult.feeds)
            let normalizedCategory = normalizedCategory(category)
            if let index = feeds.firstIndex(where: { $0.feedURL == candidate.url }) {
                if let normalizedCategory, !feeds[index].categories.contains(normalizedCategory) {
                    feeds[index].categories.append(normalizedCategory)
                }
                let existing = feeds[index]
                persistFeeds(feeds)
                logger.log("Feed add skipped existing=\(existing.feedURL.absoluteString)")
                return .success(existing)
            }
            let feed = Feed(
                name: candidate.title,
                feedURL: candidate.url,
                siteURL: discoveryResult.siteURL,
                categories: normalizedCategory.map { [$0] } ?? []
            )
            feeds.append(feed)
            persistFeeds(feeds)
            invalidateSortedArticlesCache()
            cloudSync?.feedsChanged([feed])
            await refresh(feedID: feed.id)
            // If the feed's own XML declared an icon, the refresh above stored
            // it; otherwise cascade through the site's declared icons.
            resolveIconIfNeeded(for: feed.id)
            logger.log("Feed added url=\(candidate.url.absoluteString)")
            return .success(feed)
        } catch {
            logger.error("Feed add error input=\(input) error=\(error.localizedDescription)")
            return .failure(error)
        }
    }

    /// Create a synthetic feed from discovery's scrape detection. The
    /// detection already carries the first batch of articles, so the feed
    /// appears populated immediately without re-fetching the page.
    private func addScrapedFeed(_ candidate: ScrapedSiteCandidate, category: String?) -> Result<Feed, Error> {
        let normalizedCategory = normalizedCategory(category)
        if let index = feeds.firstIndex(where: { $0.feedURL == candidate.siteURL }) {
            if let normalizedCategory, !feeds[index].categories.contains(normalizedCategory) {
                feeds[index].categories.append(normalizedCategory)
            }
            let existing = feeds[index]
            persistFeeds(feeds)
            logger.log("Scraped feed add skipped existing=\(existing.feedURL.absoluteString)")
            return .success(existing)
        }
        let feed = Feed(
            name: candidate.title,
            feedURL: candidate.siteURL,
            siteURL: candidate.siteURL,
            categories: normalizedCategory.map { [$0] } ?? [],
            sourceKind: .scraped,
            scrapedConfig: candidate.config,
            feedDescription: candidate.description,
            lastUpdated: Date(),
            lastFetchedAt: Date()
        )
        feeds.append(feed)
        let merged = Self.mergeEntries(entries: candidate.articles.map(\.feedEntry), existing: [], feed: feed)
        applyMergeResult(merged, for: feed.id)
        persistFeeds(feeds)
        schedulePersistArticles(feedIDs: [feed.id])
        cloudSync?.feedsChanged([feed])
        resolveIconIfNeeded(for: feed.id)
        logger.log("Scraped feed added url=\(candidate.siteURL.absoluteString) count=\(merged.articles.count)")
        return .success(feed)
    }

    /// Channel-level metadata from a fresh parse. Values only overwrite when
    /// the feed actually declared them, so a feed that drops its <ttl> one
    /// week keeps the last known value.
    /// Fill in an icon for a feed whose XML didn't declare one, cascading
    /// through the site's declared icons off the main actor. At most one
    /// attempt per feed per session — see `iconResolutionAttemptedFeedIDs`.
    private func resolveIconIfNeeded(for feedID: UUID) {
        guard let feed = feeds.first(where: { $0.id == feedID }),
              feed.iconURL == nil,
              !iconResolutionAttemptedFeedIDs.contains(feedID) else { return }
        iconResolutionAttemptedFeedIDs.insert(feedID)
        let resolver = faviconResolver
        let siteURL = feed.siteURL ?? feed.feedURL
        Task.detached(priority: .utility) { [weak self] in
            guard let icon = await resolver.resolveIconURL(feedIconURL: nil, siteURL: siteURL) else { return }
            await self?.applyResolvedIcon(icon, to: feedID)
        }
    }

    private func applyResolvedIcon(_ icon: URL, to feedID: UUID) {
        guard let index = feeds.firstIndex(where: { $0.id == feedID }),
              feeds[index].iconURL == nil else { return }
        feeds[index].iconURL = icon
        persistFeeds(feeds)
    }

    func addGDELTSource(name: String?, config: GDELTSourceConfig, category: String?) -> Result<Feed, Error> {
        do {
            guard let query = gdeltService.buildQuery(config: config), !query.isEmpty else {
                throw GDELTServiceError.invalidQuery
            }
            let displayName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = displayName?.isEmpty == false ? displayName! : "GDELT: \(query)"
            let normalizedCategory = normalizedCategory(category)
            if let index = feeds.firstIndex(where: { $0.sourceKind == .gdelt && $0.gdeltConfig == config }) {
                if let normalizedCategory, !feeds[index].categories.contains(normalizedCategory) {
                    feeds[index].categories.append(normalizedCategory)
                }
                let existing = feeds[index]
                persistFeeds(feeds)
                logger.log("GDELT add skipped existing=\(existing.name)")
                return .success(existing)
            }
            let url = gdeltService.sourceURL(config: config) ?? URL(string: "https://api.gdeltproject.org/api/v2/doc/doc")!
            let feed = Feed(
                name: resolvedName,
                feedURL: url,
                siteURL: nil,
                categories: normalizedCategory.map { [$0] } ?? [],
                country: config.country?.uppercased(),
                sourceKind: .gdelt,
                gdeltConfig: config
            )
            feeds.append(feed)
            persistFeeds(feeds)
            invalidateSortedArticlesCache()
            cloudSync?.feedsChanged([feed])
            logger.log("GDELT source added name=\(resolvedName)")
            return .success(feed)
        } catch {
            logger.error("GDELT source add error name=\(name ?? "") error=\(error.localizedDescription)")
            return .failure(error)
        }
    }

    func addPolymarketSource(name: String?, config: PolymarketSourceConfig, category: String?) -> Result<Feed, Error> {
        let displayName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCategory = normalizedCategory(category)
        let resolvedName = displayName?.isEmpty == false ? displayName! : "Polymarket: \(config.category.label) (\(config.sort.label))"

        if let index = feeds.firstIndex(where: { $0.sourceKind == .polymarket && $0.polymarketConfig == config }) {
            if let normalizedCategory, !feeds[index].categories.contains(normalizedCategory) {
                feeds[index].categories.append(normalizedCategory)
            }
            let existing = feeds[index]
            persistFeeds(feeds)
            logger.log("Polymarket add skipped existing=\(existing.name)")
            return .success(existing)
        }

        let url = polymarketService.sourceURL(config: config) ?? URL(string: "https://polymarket.com")!
        let feed = Feed(
            name: resolvedName,
            feedURL: url,
            siteURL: URL(string: "https://polymarket.com"),
            categories: normalizedCategory.map { [$0] } ?? [],
            sourceKind: .polymarket,
            polymarketConfig: config,
            iconURL: URL(string: "https://polymarket.com/favicon.ico")
        )
        feeds.append(feed)
        persistFeeds(feeds)
        invalidateSortedArticlesCache()
        cloudSync?.feedsChanged([feed])
        logger.log("Polymarket source added name=\(resolvedName)")
        return .success(feed)
    }

    func updatePolymarketSort(feedID: UUID, sort: PolymarketSort) {
        guard let index = feeds.firstIndex(where: { $0.id == feedID }),
              var config = feeds[index].polymarketConfig else { return }

        let oldSort = config.sort
        guard oldSort != sort else { return }

        // Cache current articles before switching
        if let currentArticles = articlesByFeed[feedID], !currentArticles.isEmpty {
            if polymarketSortCache[feedID] == nil {
                polymarketSortCache[feedID] = [:]
            }
            polymarketSortCache[feedID]?[oldSort] = currentArticles
        }

        // Update config synchronously
        config.sort = sort
        feeds[index].polymarketConfig = config

        // Check cache FIRST and update UI immediately
        if let cachedArticles = polymarketSortCache[feedID]?[sort], !cachedArticles.isEmpty {
            articlesByFeed[feedID] = cachedArticles
            logger.log("Polymarket cache hit sort=\(sort.rawValue) count=\(cachedArticles.count)")
        }

        // Persist and fetch in background (don't block UI)
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            await MainActor.run {
                self.persistFeeds(self.feeds)
            }
        }

        // Fetch fresh data in background, cancelling any superseded refresh
        polymarketRefreshTasks[feedID]?.cancel()
        polymarketRefreshTasks[feedID] = Task(priority: .userInitiated) { [weak self] in
            await self?.refreshPolymarketFast(feedID: feedID, sort: sort)
        }
    }

    /// Fast Polymarket refresh - minimal overhead
    private func refreshPolymarketFast(feedID: UUID, sort: PolymarketSort) async {
        guard let index = feeds.firstIndex(where: { $0.id == feedID }),
              let config = feeds[index].polymarketConfig else { return }

        // Show loading only if no cached data
        let hasCachedData = polymarketSortCache[feedID]?[sort]?.isEmpty == false
        if !hasCachedData {
            polymarketLoadingFeedID = feedID
        }

        do {
            let entries = try await polymarketService.fetchEntries(config: config)
            // Re-resolve after the await: the feed may have been deleted or
            // moved, and the pre-await index would then be stale.
            guard !Task.isCancelled else { return }
            guard let currentIndex = feeds.firstIndex(where: { $0.id == feedID }) else {
                if polymarketLoadingFeedID == feedID { polymarketLoadingFeedID = nil }
                return
            }
            let existing = articlesByFeed[feedID] ?? []
            let merged = Self.mergeEntries(entries: entries, existing: existing, feed: feeds[currentIndex],
                                           prunedReadRefs: prunedReadRefs(for: feedID))

            // Always cache; only show it if this sort is still the active one.
            if polymarketSortCache[feedID] == nil {
                polymarketSortCache[feedID] = [:]
            }
            polymarketSortCache[feedID]?[sort] = merged.articles
            if feeds[currentIndex].polymarketConfig?.sort == sort {
                applyMergeResult(merged, for: feedID)
                schedulePersistArticles(feedIDs: [feedID])
            }
        } catch {
            if !Task.isCancelled {
                logger.error("Polymarket refresh failed: \(error)")
            }
        }

        if !Task.isCancelled && polymarketLoadingFeedID == feedID {
            polymarketLoadingFeedID = nil
        }
    }

    /// Quick refresh for Polymarket - used by refresh button
    func refreshPolymarketQuick(feedID: UUID) {
        guard let index = feeds.firstIndex(where: { $0.id == feedID }),
              let config = feeds[index].polymarketConfig else { return }

        polymarketLoadingFeedID = feedID
        polymarketRefreshTasks[feedID]?.cancel()
        polymarketRefreshTasks[feedID] = Task(priority: .userInitiated) { [weak self] in
            await self?.refreshPolymarketFast(feedID: feedID, sort: config.sort)
        }
    }

    func polymarketFeed(for feedID: UUID) -> Feed? {
        feeds.first { $0.id == feedID && $0.sourceKind == .polymarket }
    }

    func removeFeeds(at offsets: IndexSet) {
        let validOffsets = IndexSet(offsets.filter { feeds.indices.contains($0) })
        guard !validOffsets.isEmpty else { return }
        let removedFeeds = validOffsets.map { feeds[$0] }
        let ids = removedFeeds.map(\.id)
        for feed in removedFeeds {
            enqueueUnsubscribeIfServiceFeed(feed)
            // Same rule as deleteFeed: only local feeds have CloudKit records.
            if feed.accountID == nil {
                cloudSync?.feedRemoved(feedURL: feed.feedURL)
            }
        }
        feeds.remove(atOffsets: validOffsets)
        ids.forEach { purgeArticles(forFeedID: $0) }
        persistFeeds(feeds)
        schedulePersistArticles(feedIDs: Set(ids))
        if let selection = selectedSidebarItem, case .feed(let selectedID) = selection, ids.contains(selectedID) {
            selectedSidebarItem = .list(FeedStore.allFeedsID)
        }
        logger.log("Feeds removed count=\(removedFeeds.count)")
    }

    func toggleFeedEnabled(_ feed: Feed) {
        guard let index = feeds.firstIndex(of: feed) else { return }
        feeds[index].isEnabled.toggle()
        // The sorted-article cache is keyed by selection, not by enabled
        // state, so invalidate it to re-apply the disabled-feed filter. On
        // small libraries the corrected list builds inline on the next
        // render; large ones serve the previous list for one publish while
        // the rebuild runs off-main.
        invalidateSortedArticlesCache()
        persistFeeds(feeds)
        cloudSync?.feedsChanged([feeds[index]])
        logger.log("Feed toggled name=\(feeds[index].name) enabled=\(feeds[index].isEnabled)")
    }

    func updateFeed(_ feed: Feed) {
        guard let index = feeds.firstIndex(where: { $0.id == feed.id }) else { return }
        let previous = feeds[index]
        feeds[index] = feed
        // Service feeds: the edit is local-first, but the service owns the
        // roster — queue the matching push or the next subscription snapshot
        // reverts the change.
        if feed.accountID != nil {
            if feed.name != previous.name { enqueueServiceRenameIfServiceFeed(feed) }
            if feed.categories != previous.categories { enqueueServiceSetFoldersIfServiceFeed(feed) }
        }
        // Editing a feed can flip its enabled state; the invalidation below
        // re-applies the filtered view (inline for small libraries, one
        // publish later for large ones).
        persistFeeds(feeds)
        invalidateSortedArticlesCache()
        cloudSync?.feedsChanged([feed])
        logger.log("Feed updated name=\(feed.name)")
    }

    // MARK: - Scraped feed selector editing

    /// Dry-run a draft extraction config for the selector editor. Thin
    /// pass-through to the scraper so the view layer never holds its own
    /// network stack; the scraper's loader keeps its timeouts and size cap,
    /// and being nonisolated-async it fetches and parses off the main actor.
    func testScrapedConfig(_ config: ScrapedFeedConfig, siteURL: URL) async throws -> WebsiteScraper.SelectorTestResult {
        try await scraper.testExtraction(config: config, siteURL: siteURL)
    }

    /// Apply a user-authored extraction config to a scraped feed — or `nil`
    /// to hand the feed back to auto-detection, which the next fetch runs
    /// because the scraper re-detects whenever it's given no config. Then
    /// re-fetch immediately (bypassing the attempt throttle) so the result
    /// of the new selectors is visible right away.
    func updateScrapedConfig(_ config: ScrapedFeedConfig?, forFeedID id: UUID) async {
        guard let index = feeds.firstIndex(where: { $0.id == id }),
              feeds[index].sourceKind == .scraped else { return }
        feeds[index].scrapedConfig = config
        persistFeeds(feeds)
        cloudSync?.feedsChanged([feeds[index]])
        logger.log("Scraped config updated name=\(feeds[index].name) mode=\(config?.mode.rawValue ?? "auto")")
        await refresh(feedID: id, bypassThrottle: true)
    }

    func deleteFeed(id: UUID) {
        guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
        let name = feeds[index].name
        enqueueUnsubscribeIfServiceFeed(feeds[index])
        if feeds[index].accountID == nil {
            // Service feeds never had a CloudKit record (one owner per
            // record); only local deletions echo to iCloud.
            cloudSync?.feedRemoved(feedURL: feeds[index].feedURL)
        }
        feeds.remove(at: index)
        purgeArticles(forFeedID: id)
        persistFeeds(feeds)
        schedulePersistArticles(feedIDs: [id])
        invalidateArticleCache()
        if case .feed(let selectedID) = selectedSidebarItem, selectedID == id {
            selectedSidebarItem = .list(FeedStore.allFeedsID)
        }
        logger.log("Feed deleted name=\(name)")
    }

    /// Shared bookkeeping for dropping a feed's articles from the corpus:
    /// the starred counter, staged content-file deletions, the per-feed list
    /// and badge entries, and the dedupe memo rows (which otherwise leak
    /// until the retention sweep). Every feed-removal path funnels here so
    /// the next cleanup step can't be forgotten at one of five call sites.
    private func purgeArticles(forFeedID id: UUID) {
        if let removed = articlesByFeed[id] {
            starredCount -= removed.lazy.filter(\.isStarred).count
            stageContentDeletes(removed.lazy.map(\.id))
            for article in removed { dedupeKeyMemo[article.id] = nil }
        }
        articlesByFeed.removeValue(forKey: id)
        unreadCountByFeed[id] = nil
        // Cancelling the refresh makes it exit before its own cleanup, so
        // the loading flag for this feed is cleared here instead.
        polymarketRefreshTasks.removeValue(forKey: id)?.cancel()
        polymarketSortCache.removeValue(forKey: id)
        if polymarketLoadingFeedID == id { polymarketLoadingFeedID = nil }
    }

    /// Deleting a service feed unsubscribes on the service (PRD §5.3); the
    /// op queues so an offline delete still lands on the next sync pass.
    private func enqueueUnsubscribeIfServiceFeed(_ feed: Feed) {
        guard let accountID = feed.accountID, let serviceFeedID = feed.serviceFeedID else { return }
        accountsStore.operationQueue.enqueue(
            .unsubscribe,
            payload: ["feedID": serviceFeedID],
            accountID: accountID
        )
    }

    /// Push a title edit on a service-account feed to its service. The
    /// service owns the subscription roster: without the queued op, the next
    /// snapshot applied by applyServiceSubscriptions reverts the local edit.
    private func enqueueServiceRenameIfServiceFeed(_ feed: Feed) {
        guard let accountID = feed.accountID, let serviceFeedID = feed.serviceFeedID else { return }
        accountsStore.operationQueue.enqueue(
            .rename,
            payload: ["feedID": serviceFeedID, "name": feed.name],
            accountID: accountID
        )
    }

    /// Same contract as the rename push, for the feed's category set.
    private func enqueueServiceSetFoldersIfServiceFeed(_ feed: Feed) {
        guard let accountID = feed.accountID, let serviceFeedID = feed.serviceFeedID else { return }
        guard let data = try? JSONEncoder().encode(feed.categories),
              let json = String(data: data, encoding: .utf8) else { return }
        accountsStore.operationQueue.enqueue(
            .setFolders,
            payload: ["feedID": serviceFeedID, "folders": json],
            accountID: accountID
        )
    }

    /// Queue folder pushes for every service feed in a bulk category edit.
    private func enqueueServiceSetFolders(forChangedIndices indices: [Int]) {
        for i in indices where feeds[i].accountID != nil {
            enqueueServiceSetFoldersIfServiceFeed(feeds[i])
        }
    }

    /// Memoized until `feeds` changes, like `feedsByCategory()`: the ICU
    /// collation sort is expensive and both the Today front page and the
    /// sidebar call this from render paths, multiple times per body.
    func allCategories() -> [String] {
        if let cached = allCategoriesCache { return cached }
        var seen = Set<String>()
        for feed in feeds { for category in feed.categories { seen.insert(category) } }
        let sorted = seen.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        allCategoriesCache = sorted
        return sorted
    }

    /// Feeds grouped by category. A feed appears under each of its categories;
    /// feeds with no categories fall under "Other". Memoized until `feeds`
    /// changes — see `feedsByCategoryCache`.
    func feedsByCategory() -> [String: [Feed]] {
        if let cached = feedsByCategoryCache { return cached }
        var result: [String: [Feed]] = [:]
        for feed in feeds {
            let cats = feed.categories.isEmpty ? ["Other"] : feed.categories
            for category in cats { result[category, default: []].append(feed) }
        }
        feedsByCategoryCache = result
        return result
    }

    /// `feedsByCategory()` scoped to one account's sidebar section
    /// (`Account.localAccountID` = the local feeds). Only consulted once
    /// service accounts exist — the single-account sidebar keeps reading the
    /// unscoped memo, so its render path is unchanged.
    func feedsByCategory(forAccount accountID: UUID) -> [String: [Feed]] {
        let key: UUID? = accountID == Account.localAccountID ? nil : accountID
        if let cached = feedsByCategoryByAccountCache[key] { return cached }
        var result: [String: [Feed]] = [:]
        for feed in feeds where feed.accountID == key {
            let cats = feed.categories.isEmpty ? ["Other"] : feed.categories
            for category in cats { result[category, default: []].append(feed) }
        }
        feedsByCategoryByAccountCache[key] = result
        return result
    }

    /// One sidebar section's feeds (nil = the local account) in display
    /// order, memoized — see `sidebarSortedFeedsCache`. `.byUnreadCount`
    /// orders by the per-feed cache; every other mode is name order (the
    /// iOS sidebar has no custom ordering). Unread-only filtering and
    /// search stay with the caller: they're cheap, and search text is
    /// view-local state.
    func sidebarSortedFeeds(accountID: UUID?, mode: SidebarSortMode) -> [Feed] {
        let key = SidebarFeedsKey(accountID: accountID, mode: mode)
        if let cached = sidebarSortedFeedsCache[key] { return cached }
        let section = feeds.filter { $0.accountID == accountID }
        let sorted: [Feed]
        switch mode {
        case .byUnreadCount:
            sorted = section.sorted {
                let left = unreadCountByFeed[$0.id] ?? 0
                let right = unreadCountByFeed[$1.id] ?? 0
                if left != right { return left > right }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        default:
            sorted = section.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }
        sidebarSortedFeedsCache[key] = sorted
        return sorted
    }

    /// Sum of unread across an account's feeds, for its section header badge.
    func accountUnreadCount(for accountID: UUID) -> Int {
        let key: UUID? = accountID == Account.localAccountID ? nil : accountID
        return feeds.reduce(0) { partial, feed in
            guard feed.accountID == key, feed.isEnabled else { return partial }
            return partial + (unreadCountByFeed[feed.id] ?? 0)
        }
    }

    /// Feed count per account for the Accounts management rows.
    func feedCount(forAccount accountID: UUID) -> Int {
        let key: UUID? = accountID == Account.localAccountID ? nil : accountID
        return feeds.lazy.filter { $0.accountID == key }.count
    }

    // MARK: - Category management

    /// Number of feeds in a category. "Other" counts uncategorized feeds.
    func feedCount(inCategory name: String) -> Int {
        if name == "Other" { return feeds.filter { $0.categories.isEmpty }.count }
        return feeds.filter { $0.categories.contains(name) }.count
    }

    /// Rename a category across every feed that uses it. Renaming onto an
    /// existing name merges the two. Renaming "Other" names the uncategorized feeds.
    func renameCategory(_ old: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != old, trimmed != "Other" else { return }
        var changedIndices: [Int] = []
        for i in feeds.indices {
            if old == "Other" {
                if feeds[i].categories.isEmpty {
                    feeds[i].categories = [trimmed]
                    changedIndices.append(i)
                }
            } else if feeds[i].categories.contains(old) {
                feeds[i].categories = Feed.normalizeCategories(
                    feeds[i].categories.map { $0 == old ? trimmed : $0 }
                )
                changedIndices.append(i)
            }
        }
        guard !changedIndices.isEmpty else { return }
        enqueueServiceSetFolders(forChangedIndices: changedIndices)
        invalidateSortedArticlesCache()
        persistFeeds(feeds)
        cloudSync?.feedsChanged(changedIndices.map { feeds[$0] })
    }

    /// Remove a category from every feed that carries it. Feeds left with no
    /// categories fall into "Other".
    func deleteCategory(_ name: String) {
        guard name != "Other" else { return }
        var changedIndices: [Int] = []
        for i in feeds.indices where feeds[i].categories.contains(name) {
            feeds[i].categories.removeAll { $0 == name }
            changedIndices.append(i)
        }
        guard !changedIndices.isEmpty else { return }
        enqueueServiceSetFolders(forChangedIndices: changedIndices)
        invalidateSortedArticlesCache()
        persistFeeds(feeds)
        cloudSync?.feedsChanged(changedIndices.map { feeds[$0] })
    }

    /// Add a category to a set of feeds (a feed can belong to several).
    func addCategory(_ name: String, toFeeds ids: Set<UUID>) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "Other", !ids.isEmpty else { return }
        var changedIndices: [Int] = []
        for i in feeds.indices where ids.contains(feeds[i].id) && !feeds[i].categories.contains(trimmed) {
            feeds[i].categories.append(trimmed)
            changedIndices.append(i)
        }
        guard !changedIndices.isEmpty else { return }
        enqueueServiceSetFolders(forChangedIndices: changedIndices)
        invalidateSortedArticlesCache()
        persistFeeds(feeds)
        cloudSync?.feedsChanged(changedIndices.map { feeds[$0] })
    }

    /// Remove a category from a set of feeds.
    func removeCategory(_ name: String, fromFeeds ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        var changedIndices: [Int] = []
        for i in feeds.indices where ids.contains(feeds[i].id) && feeds[i].categories.contains(name) {
            feeds[i].categories.removeAll { $0 == name }
            changedIndices.append(i)
        }
        guard !changedIndices.isEmpty else { return }
        enqueueServiceSetFolders(forChangedIndices: changedIndices)
        invalidateSortedArticlesCache()
        persistFeeds(feeds)
        cloudSync?.feedsChanged(changedIndices.map { feeds[$0] })
    }

    /// Replace the full category set on a feed (used by the Edit Feed sheet).
    func setCategories(_ categories: [String], forFeed id: UUID) {
        guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
        let previous = feeds[index].categories
        feeds[index].categories = Feed.normalizeCategories(categories)
        if feeds[index].categories != previous {
            enqueueServiceSetFoldersIfServiceFeed(feeds[index])
        }
        invalidateSortedArticlesCache()
        persistFeeds(feeds)
        cloudSync?.feedsChanged([feeds[index]])
    }

    /// Mark-reads queued while a scroll or transition hold is active.
    private var heldMarkReads: [(articleID: UUID, isRead: Bool)] = []

    /// Mark read, but never mid-transition: the reader's mark-on-open used
    /// to publish while a pop was animating — the re-rendered source row
    /// invalidated the dismissal's shrink target (the story visibly floated
    /// to the screen origin) and the re-diff ate the first frames of the
    /// user's next scroll. Held mutations commit in the hold's catch-up,
    /// typically well under a second later.
    func markReadWhenQuiet(_ article: Article, isRead: Bool = true) {
        if backgroundWorkHeld {
            heldMarkReads.append((article.id, isRead))
            return
        }
        markRead(article, isRead: isRead)
    }

    /// Commit mark-reads that were deferred past a transition or scroll.
    /// Re-resolves each article so a merge that landed mid-hold can't be
    /// clobbered by a stale copy.
    private func drainHeldMarkReads() {
        guard !heldMarkReads.isEmpty else { return }
        let held = heldMarkReads
        heldMarkReads.removeAll()
        for entry in held {
            guard let article = article(for: entry.articleID) else { continue }
            markRead(article, isRead: entry.isRead)
        }
    }

    func markRead(_ article: Article, isRead: Bool = true) {
        guard var list = articlesByFeed[article.feedID],
              let index = list.firstIndex(where: { $0.id == article.id }) else { return }
        let wasRead = list[index].isRead
        guard wasRead != isRead else { return }
        list[index].isRead = isRead
        commitPointMutation(list[index], in: list, at: index)
        adjustUnreadCount(for: article.feedID, delta: isRead ? -1 : 1)
        schedulePersistArticles(feedIDs: [article.feedID])
        cloudSync?.articleStateChanged(list[index])
        // Local-first: the UI state above is already final; the service push
        // (service-backed feeds only) is queued after the fact.
        enqueueServiceStateChange(isRead ? .markRead : .markUnread, articles: [list[index]])
        if isRead {
            clearUnreadSnapshotIfAllRead()
        }
    }

    func toggleStar(_ article: Article) {
        guard var list = articlesByFeed[article.feedID],
              let index = list.firstIndex(where: { $0.id == article.id }) else { return }
        list[index].isStarred.toggle()
        starredCount += list[index].isStarred ? 1 : -1
        commitPointMutation(
            list[index],
            in: list,
            at: index,
            invalidating: [.list(FeedStore.favoritesID)]
        )
        schedulePersistArticles(feedIDs: [article.feedID])
        cloudSync?.articleStateChanged(list[index])
        enqueueServiceStateChange(list[index].isStarred ? .star : .unstar, articles: [list[index]])
    }

    /// Queue a read/star push for whichever of these articles belong to a
    /// service account, batched per account (mark-all-read fans out here,
    /// PRD §5.3). Exits on the first check for the overwhelmingly common
    /// all-local case — no allocation, no queue work.
    private func enqueueServiceStateChange(_ kind: SyncOperation.Kind, articles: [Article]) {
        guard !serviceAccountIDByFeed.isEmpty else { return }
        var idsByAccount: [UUID: [String]] = [:]
        for article in articles {
            // Articles that predate the service linkage (no serviceEntryID)
            // can't be addressed on the service; reconciliation will align
            // them once the service re-serves the entry.
            guard let accountID = serviceAccountIDByFeed[article.feedID],
                  let entryID = article.serviceEntryID else { continue }
            idsByAccount[accountID, default: []].append(entryID)
        }
        for (accountID, entryIDs) in idsByAccount {
            accountsStore.operationQueue.enqueueStateChange(kind, serviceEntryIDs: entryIDs, accountID: accountID)
        }
    }

    // MARK: - Cloud sync support

    /// Articles the user has read or starred (the only article state we sync).
    func readOrStarredArticlesForSync() -> [Article] {
        articlesByFeed.values.flatMap { $0 }.filter { $0.isRead || $0.isStarred }
    }

    /// One CloudKit Feed record's worth of subscription state, for the
    /// batched apply below.
    struct RemoteFeedChange {
        let feedURL: URL
        let name: String?
        let categories: [String]
        let isEnabled: Bool
        let siteURL: URL?
        let iconURL: URL?
        let country: String?
        let sourceKindRaw: String?
        var gdeltConfigJSON: String?
        var polymarketConfigJSON: String?
        var scrapedConfigJSON: String?
    }

    /// Apply a feed subscription change pulled from iCloud. Matched by feedURL so
    /// the same feed on two devices stays one feed despite differing local UUIDs.
    /// Only local feeds match: a service account may carry the same URL, but its
    /// copy is owned by the service, not by CloudKit (one owner per record).
    func applyRemoteFeed(feedURL: URL, name: String?, categories: [String], isEnabled: Bool,
                         siteURL: URL?, iconURL: URL?, country: String?, sourceKindRaw: String?) {
        applyRemoteFeeds([RemoteFeedChange(
            feedURL: feedURL, name: name, categories: categories, isEnabled: isEnabled,
            siteURL: siteURL, iconURL: iconURL, country: country, sourceKindRaw: sourceKindRaw
        )])
    }

    /// Batch form of `applyRemoteFeed`, committed in one `feeds` write. A
    /// fetch that re-serves the whole roster (first sync, post-conflict
    /// change-tag churn) used to fire one publish — with the didSet's
    /// dictionary rebuilds — plus a cache invalidation and persist per
    /// record: over a second of main-thread hangs at 63 feeds on device.
    /// Records that change nothing now publish nothing at all.
    func applyRemoteFeeds(_ changes: [RemoteFeedChange]) {
        guard !changes.isEmpty else { return }
        var newFeeds = feeds
        var indexByURL: [URL: Int] = [:]
        for (index, feed) in newFeeds.enumerated() where feed.accountID == nil {
            indexByURL[feed.feedURL] = index
        }
        var changed = false
        var newFeedIDs: [UUID] = []
        for change in changes {
            let kind = change.sourceKindRaw.flatMap(FeedSourceKind.init(rawValue:)) ?? .rss
            let scrapedConfig = change.scrapedConfigJSON
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode(ScrapedFeedConfig.self, from: $0) }
            if let index = indexByURL[change.feedURL] {
                var updated = newFeeds[index]
                if let name = change.name, !name.isEmpty { updated.name = name }
                updated.categories = Feed.normalizeCategories(change.categories)
                updated.isEnabled = change.isEnabled
                if let siteURL = change.siteURL { updated.siteURL = siteURL }
                if let iconURL = change.iconURL { updated.iconURL = iconURL }
                if let country = change.country { updated.country = country }
                if change.sourceKindRaw != nil {
                    updated.sourceKind = kind
                    if kind == .scraped, let scrapedConfig {
                        updated.scrapedConfig = scrapedConfig
                    }
                }
                if updated != newFeeds[index] {
                    newFeeds[index] = updated
                    changed = true
                }
            } else {
                // Query-driven sources need their configs to fetch at all; a
                // record from a build that didn't upload them would arrive
                // permanently broken (and deleting the dud would delete the
                // working feed everywhere). Skip until the origin re-syncs.
                let gdeltConfig = change.gdeltConfigJSON
                    .flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONDecoder().decode(GDELTSourceConfig.self, from: $0) }
                let polymarketConfig = change.polymarketConfigJSON
                    .flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONDecoder().decode(PolymarketSourceConfig.self, from: $0) }
                if kind == .gdelt, gdeltConfig == nil { continue }
                if kind == .polymarket, polymarketConfig == nil { continue }
                // Ignore config-less records from a short-lived older build;
                // their origin will now re-upload the complete recipe.
                if kind == .scraped, scrapedConfig == nil { continue }
                let feed = Feed(name: change.name?.isEmpty == false ? change.name! : (change.feedURL.host ?? "Feed"),
                                feedURL: change.feedURL, siteURL: change.siteURL,
                                categories: change.categories, country: change.country,
                                sourceKind: kind,
                                gdeltConfig: gdeltConfig,
                                polymarketConfig: polymarketConfig,
                                scrapedConfig: scrapedConfig,
                                iconURL: change.iconURL,
                                isEnabled: change.isEnabled)
                newFeeds.append(feed)
                indexByURL[change.feedURL] = newFeeds.count - 1
                newFeedIDs.append(feed.id)
                changed = true
            }
        }
        guard changed else { return }
        feeds = newFeeds
        invalidateSortedArticlesCache()
        persistFeeds(feeds)
        for newID in newFeedIDs {
            Task { await refresh(feedID: newID) }
        }
    }

    /// Remove a feed deleted on another device. Service feeds never match:
    /// their lifecycle belongs to the service's subscription list.
    func removeRemoteFeed(feedURL: URL) {
        guard let index = feeds.firstIndex(where: { $0.accountID == nil && $0.feedURL == feedURL }) else { return }
        let id = feeds[index].id
        feeds.remove(at: index)
        purgeArticles(forFeedID: id)
        invalidateSortedArticlesCache()
        persistFeeds(feeds)
        // No feedsChanged() here: this runs while applying remote changes (the
        // sync manager's isApplyingRemoteChanges guard would drop it anyway),
        // and echoing a remote deletion back to the cloud is never wanted.
    }

    /// A bookmarked article's content, embedded in its synced state record so
    /// the bookmark can materialize on a device whose feed no longer serves
    /// the article.
    struct RemoteArticleSnapshot: Codable, Equatable, Sendable {
        let title: String
        let summary: String?
        let contentText: String?
        let link: URL?
        let author: String?
        let publishedAt: Date?
        let imageURL: URL?
    }

    /// Codable because the buffer persists to disk: CloudKit's change token
    /// advances the moment these states are fetched, so an app kill before
    /// their articles arrive would otherwise lose them forever — the
    /// records are never re-delivered.
    struct PendingRemoteState: Codable, Equatable, Sendable {
        let isRead: Bool
        let isStarred: Bool
        let snapshot: RemoteArticleSnapshot?
        /// When the state first arrived. Optional (decodeIfPresent) for
        /// files written before expiry existed; those are stamped on load.
        var receivedAt: Date?
    }

    /// Held remote states older than this are dropped: their article never
    /// arrived (feed gone, story aged out), and the buffer otherwise grows
    /// and is re-applied on every refresh flush forever.
    static let pendingRemoteStateMaxAge: TimeInterval = 120 * 24 * 60 * 60

    /// One record's worth of remote read/star state, for the batched apply.
    struct RemoteArticleStateChange {
        let feedURL: URL
        let articleRef: String
        let isRead: Bool
        let isStarred: Bool
        let snapshot: RemoteArticleSnapshot?
        /// Original arrival time when replaying a held state, so re-pending
        /// it doesn't reset its expiry clock.
        var receivedAt: Date? = nil
    }

    /// Apply a read/star state pulled from iCloud. Mutates directly so it does not
    /// echo back to the cloud. Unmatched states are held until the article loads —
    /// except starred states carrying a snapshot, which materialize immediately.
    func applyRemoteArticleState(feedURL: URL, articleRef: String, isRead: Bool, isStarred: Bool,
                                 snapshot: RemoteArticleSnapshot? = nil) {
        applyRemoteArticleStates([RemoteArticleStateChange(
            feedURL: feedURL, articleRef: articleRef,
            isRead: isRead, isStarred: isStarred, snapshot: snapshot
        )])
    }

    /// Batch form of `applyRemoteArticleState`, committed in one publish.
    /// A first sync on a fresh device delivers thousands of ArticleState
    /// records in one fetch; applying them one at a time fired an
    /// `articlesByFeed` write — objectWillChange plus a full sorted-cache
    /// invalidation — per record.
    func applyRemoteArticleStates(_ changes: [RemoteArticleStateChange]) {
        guard !changes.isEmpty else { return }
        // Local feeds only, like applyRemoteFeed: a service-backed article's
        // state channel is its service, not CloudKit.
        var localFeedByURL: [URL: Feed] = [:]
        for feed in feeds where feed.accountID == nil {
            localFeedByURL[feed.feedURL] = feed
        }

        // Working copies accumulate every change to a feed's list before the
        // single commit below.
        var updatedLists: [UUID: [Article]] = [:]
        // externalID/link → first index carrying it, built once per touched
        // feed; matches `firstIndex(where:)`'s earliest-match order.
        var refIndexByFeed: [UUID: [String: Int]] = [:]
        var changedArticles: [Article] = []
        var unreadDeltas: [UUID: Int] = [:]
        var starDelta = 0
        var materializations: [(feed: Feed, change: RemoteArticleStateChange)] = []

        for change in changes {
            guard let feed = localFeedByURL[change.feedURL] else {
                // Feed hasn't synced in yet; hold the state until it does.
                pendRemoteState(change)
                continue
            }
            var list = updatedLists[feed.id] ?? articlesByFeed[feed.id] ?? []
            let refIndex: [String: Int]
            if let cached = refIndexByFeed[feed.id] {
                refIndex = cached
            } else {
                var built: [String: Int] = [:]
                built.reserveCapacity(list.count * 2)
                for (index, article) in list.enumerated() {
                    if built[article.externalID] == nil { built[article.externalID] = index }
                    if let link = article.link?.absoluteString, built[link] == nil { built[link] = index }
                }
                refIndexByFeed[feed.id] = built
                refIndex = built
            }
            guard let idx = refIndex[change.articleRef] else {
                // No local copy of the article. A starred state carrying a snapshot
                // materializes the bookmark right away (the article may have aged
                // out of the feed and would otherwise never arrive); anything else
                // waits for a refresh to deliver the article.
                if change.isStarred, change.snapshot != nil {
                    materializations.append((feed, change))
                } else {
                    pendRemoteState(change)
                }
                continue
            }
            guard list[idx].isRead != change.isRead || list[idx].isStarred != change.isStarred else { continue }
            if list[idx].isRead != change.isRead { unreadDeltas[feed.id, default: 0] += change.isRead ? -1 : 1 }
            if list[idx].isStarred != change.isStarred { starDelta += change.isStarred ? 1 : -1 }
            list[idx].isRead = change.isRead
            list[idx].isStarred = change.isStarred
            changedArticles.append(list[idx])
            updatedLists[feed.id] = list
        }

        if !updatedLists.isEmpty {
            var all = articlesByFeed
            for (feedID, list) in updatedLists { all[feedID] = list }
            patchArticleIndex(replacing: updatedLists)
            articlesByFeed = all
            // CloudKit's change token advances once this lands, so a buffered
            // refresh merge reverting it would lose the remote state forever.
            patchRefreshBuffer(with: changedArticles)
            patchStagedContentMutations(with: changedArticles)
            if !unreadDeltas.isEmpty {
                var counts = unreadCountByFeed
                for (feedID, delta) in unreadDeltas where delta != 0 {
                    counts[feedID] = max(0, (counts[feedID] ?? 0) + delta)
                }
                unreadCountByFeed = counts
            }
            if starDelta != 0 { starredCount += starDelta }
            schedulePersistArticles(feedIDs: Set(updatedLists.keys))
        }
        // After the bulk commit, so each materialization appends to the
        // already-updated lists rather than a stale copy.
        for entry in materializations {
            guard let snapshot = entry.change.snapshot else { continue }
            materializeRemoteBookmark(feed: entry.feed, articleRef: entry.change.articleRef,
                                      isRead: entry.change.isRead, snapshot: snapshot)
        }
        persistPendingRemoteStatesIfChanged()
    }

    /// Write the held-state buffer only when it differs from the last copy
    /// written, off the main actor on the serial persistence queue (so a
    /// later checkpoint flush, and with it the CloudKit token persist,
    /// is ordered after it). The refresh flush replays this buffer on every
    /// tick; unconditional main-thread JSON rewrites were pure overhead.
    private func persistPendingRemoteStatesIfChanged() {
        guard pendingRemoteStates != lastPersistedPendingRemoteStates else { return }
        let snapshot = pendingRemoteStates
        lastPersistedPendingRemoteStates = snapshot
        let persistence = self.persistence
        persistenceQueue.async {
            persistence.savePendingRemoteStates(snapshot)
        }
    }

    /// Drops held states past `pendingRemoteStateMaxAge`; entries without an
    /// arrival time (pre-expiry files) are stamped now.
    private func expirePendingRemoteStates(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.pendingRemoteStateMaxAge)
        for (key, state) in pendingRemoteStates {
            guard let receivedAt = state.receivedAt else {
                pendingRemoteStates[key]?.receivedAt = now
                continue
            }
            if receivedAt < cutoff { pendingRemoteStates[key] = nil }
        }
    }

    /// The refs the merge should treat as "was read here before pruning".
    func prunedReadRefs(for feedID: UUID) -> Set<String> {
        guard let ledger = prunedReadRefsByFeed[feedID], !ledger.isEmpty else { return [] }
        return Set(ledger.keys)
    }

    /// Drops ledger entries older than 120 days — a feed still serving a
    /// four-month-old story at that point is a permanent archive, and
    /// resurrect-as-unread stops mattering once the retention pass would
    /// remove it again immediately anyway.
    private func expireAndPersistPrunedReadRefs() {
        let cutoff = Calendar.current.date(byAdding: .day, value: -120, to: Date()) ?? Date()
        for (feedID, ledger) in prunedReadRefsByFeed {
            let kept = ledger.filter { $0.value > cutoff }
            prunedReadRefsByFeed[feedID] = kept.isEmpty ? nil : kept
        }
        persistence.savePrunedReadRefs(prunedReadRefsByFeed)
    }

    private func pendRemoteState(_ change: RemoteArticleStateChange) {
        let pendKey = "\(change.feedURL.absoluteString)\u{1}\(change.articleRef)"
        pendingRemoteStates[pendKey] = PendingRemoteState(
            isRead: change.isRead, isStarred: change.isStarred, snapshot: change.snapshot,
            receivedAt: change.receivedAt ?? Date()
        )
    }

    /// Insert a bookmarked article from its synced snapshot. The merge pass
    /// matches on externalID/link, so if the feed later re-serves the article
    /// the snapshot copy is updated in place rather than duplicated.
    private func materializeRemoteBookmark(feed: Feed, articleRef: String, isRead: Bool,
                                           snapshot: RemoteArticleSnapshot) {
        var list = articlesByFeed[feed.id] ?? []
        let snapshotText = snapshot.contentText.flatMap { $0.isEmpty ? nil : $0 }
        let article = Article(
            feedID: feed.id,
            externalID: articleRef,
            title: snapshot.title,
            summary: snapshot.summary,
            hasContentText: snapshotText != nil,
            link: snapshot.link,
            author: snapshot.author,
            publishedAt: snapshot.publishedAt,
            imageURL: snapshot.imageURL,
            isRead: isRead,
            isStarred: true
        )
        // Stage the synced body before the article is published, so the flag
        // never points at a payload the store can't serve.
        if let snapshotText {
            stageContentSaves([article.id: ArticleContent(contentText: snapshotText)])
        }
        list.append(article)
        articlesByFeed[feed.id] = list
        // A pending refresh flush replaces this feed's list wholesale from the
        // buffer; without this append the bookmark would vanish at the next
        // tick (and starredCount would stay incremented for a ghost).
        if var buffered = refreshArticleBuffer[feed.id] {
            buffered.append(article)
            refreshArticleBuffer[feed.id] = buffered
        }
        refreshUnreadCount(for: feed.id)
        starredCount += 1
        invalidateArticleCache()
        schedulePersistArticles(feedIDs: [feed.id])
        logger.log("Materialized remote bookmark title=\(snapshot.title)")
    }

    /// Apply read/star states that arrived before their articles were cached.
    /// One batch call: entries that still can't bind re-pend inside it.
    func applyPendingRemoteStates() {
        guard !pendingRemoteStates.isEmpty else { return }
        expirePendingRemoteStates()
        let pending = pendingRemoteStates
        pendingRemoteStates.removeAll()
        var changes: [RemoteArticleStateChange] = []
        changes.reserveCapacity(pending.count)
        for (key, state) in pending {
            let parts = key.split(separator: "\u{1}", maxSplits: 1).map(String.init)
            guard parts.count == 2, let url = URL(string: parts[0]) else { continue }
            changes.append(RemoteArticleStateChange(feedURL: url, articleRef: parts[1],
                                                    isRead: state.isRead, isStarred: state.isStarred,
                                                    snapshot: state.snapshot,
                                                    receivedAt: state.receivedAt))
        }
        applyRemoteArticleStates(changes)
        // applyRemoteArticleStates saves after re-pending what still can't
        // bind; this covers the malformed-key and all-expired paths.
        persistPendingRemoteStatesIfChanged()
    }

    // MARK: - Service account sync (PRD §6.3)

    /// One engine sync per enabled service account, run inside every refresh
    /// pass after the local account's direct fetches. Sequential on purpose:
    /// account counts are single digits, and serializing keeps each
    /// account's push-before-pull ordering trivially correct.
    private func syncServiceAccounts() async {
        guard accountsStore.hasServiceAccounts else { return }
        for account in accountsStore.accounts where account.isEnabled {
            await syncServiceAccount(account)
        }
    }

    /// Full incremental sync for one account: drain the operation queue
    /// (push before pull, so reconciliation can't overwrite our own queued
    /// changes), diff subscriptions, merge new entries through the shared
    /// merge path, reconcile read/star, advance the cursor.
    ///
    /// With no engine registered for the account's kind (Phase 0, or a kind
    /// from a newer build) the account no-ops with an "unavailable" status.
    ///
    /// Concurrent calls for one account (a refresh pass racing Sync Now)
    /// join the in-flight pass instead of starting a second one: two passes
    /// replaying the same queue and advancing the same cursor interleave at
    /// every await.
    func syncServiceAccount(_ account: Account) async {
        if accountsStore.offlineStaging { return }
        if let inFlight = serviceSyncTasks[account.id] {
            await inFlight.value
            return
        }
        // Assigned before the task can run (both on the main actor), and
        // cleared by the task itself so a call arriving after completion
        // starts a fresh pass rather than joining a finished one.
        let task = Task { @MainActor [weak self] in
            await self?.performServiceAccountSync(account)
            self?.serviceSyncTasks[account.id] = nil
        }
        serviceSyncTasks[account.id] = task
        await task.value
    }

    private func performServiceAccountSync(_ account: Account) async {
        guard let engine = accountsStore.engineRegistry.engine(for: account.kind) else {
            accountsStore.setStatus(
                .unavailable("Sync for this account type isn't available yet."),
                for: account.id
            )
            return
        }
        // A rate-limit window from an earlier pass still open: stay paused
        // and let a later refresh pass retry once the window ends — no user
        // action needed (PRD §6.7).
        guard !accountsStore.isSyncDeferred(for: account.id) else { return }
        accountsStore.setStatus(.syncing, for: account.id)
        do {
            let replay = await accountsStore.operationQueue.replay(for: account, using: engine)
            if case .paused(let reason) = replay {
                applyQueuePause(reason, for: account)
                return
            }
            if case .rateLimited(let until) = replay {
                // The push was throttled; the pull would be too. Pause the
                // whole account until the window ends.
                accountsStore.markSyncPaused(until: until, for: account.id)
                return
            }
            // A failed or backoff-deferred push still lets the pull run (fresh
            // entries beat stale ones), but the pass must not end in a green
            // "Synced": the user's read/star changes are still sitting in the
            // queue, and a synced badge would hide that until backoff expires.
            let pushFailure: String?
            switch replay {
            case .failed(let message):
                pushFailure = "Some changes couldn't be pushed: \(message)"
            case .deferred:
                pushFailure = "Queued changes are waiting to retry."
            default:
                pushFailure = nil
            }

            let subscriptions = try await engine.fetchSubscriptions(account: account)
            applyServiceSubscriptions(subscriptions, for: account)

            let pull = try await engine.fetchEntries(account: account, cursor: accountsStore.cursor(for: account.id))
            await mergeServiceEntries(pull.entries, for: account)

            // Independent requests to the same host; overlapping them takes
            // ~40% off the tail of every account sync.
            async let unreadFetch = engine.fetchUnreadIDs(account: account)
            async let starredFetch = engine.fetchStarredIDs(account: account)
            let (unreadIDs, starredIDs) = try await (unreadFetch, starredFetch)
            await reconcileServiceState(unreadIDs: unreadIDs, starredIDs: starredIDs, for: account)

            // The merged entries sit in the debounced checkpoint; a cursor
            // saved ahead of them would, after a kill, skip those entries
            // forever. Only advance once they're on disk.
            guard await flushPendingPersistenceAsync() else {
                accountsStore.markSyncError("Changes couldn't be saved. News App will retry.", for: account.id)
                logger.error("Account sync cursor not advanced: library flush failed kind=\(account.kind.rawValue)")
                return
            }
            accountsStore.saveCursor(pull.cursor, for: account.id)
            if let pushFailure {
                accountsStore.setStatus(.error(pushFailure), for: account.id)
                logger.log("Account sync pulled with pending push failure kind=\(account.kind.rawValue) entries=\(pull.entries.count)")
            } else {
                accountsStore.markSynced(account.id)
                logger.log("Account sync ok kind=\(account.kind.rawValue) entries=\(pull.entries.count)")
            }
        } catch let error as SyncEngineError {
            switch error {
            case .rateLimited(let until):
                // Rate limiting is a pause, not a failure (PRD §6.7): the
                // account row shows "Paused until…" and the first refresh
                // pass after the window syncs again by itself.
                accountsStore.markSyncPaused(until: until, for: account.id)
                logger.log("Account sync paused (rate limited) kind=\(account.kind.rawValue)")
            case .invalidResponse(let detail):
                // The UI stays generic; the log keeps the engine's diagnostic
                // (endpoint + response prefix) — it's the only trail we have
                // when a service returns something unparseable.
                accountsStore.markSyncError(error.localizedDescription, for: account.id)
                logger.error("Account sync error kind=\(account.kind.rawValue) error=\(error.localizedDescription) detail=\(detail)")
            default:
                accountsStore.markSyncError(error.localizedDescription, for: account.id)
                logger.error("Account sync error kind=\(account.kind.rawValue) error=\(error.localizedDescription)")
            }
        } catch {
            accountsStore.markSyncError(error.localizedDescription, for: account.id)
            logger.error("Account sync error kind=\(account.kind.rawValue) error=\(error.localizedDescription)")
        }
    }

    /// Manual "Sync Now" from the Accounts UI. Runs the same pass as a
    /// refresh cycle, plus the notification hook the refresh path provides.
    func syncAccountNow(_ accountID: UUID) async {
        guard let account = accountsStore.account(for: accountID), !account.isLocal else { return }
        // A user-initiated sync re-arms a paused queue and overrides an open
        // rate-limit window (fresh credentials or an explicit retry are
        // exactly the recovery actions the pauses wait for).
        accountsStore.clearSyncDeferral(for: account.id)
        accountsStore.operationQueue.resume(accountID: account.id)
        await syncServiceAccount(account)
        checkTopicNotifications()
    }

    private func applyQueuePause(_ reason: SyncOperationQueue.PauseReason, for account: Account) {
        switch reason {
        case .authenticationRequired:
            accountsStore.markSyncError(
                SyncEngineError.authenticationRequired.localizedDescription, for: account.id
            )
        case .serviceAccessRequired(let service, let reason):
            accountsStore.markSyncError(
                SyncEngineError.serviceAccessRequired(service: service, reason: reason).localizedDescription,
                for: account.id
            )
        case .attemptCapReached:
            accountsStore.markSyncError("Some changes couldn't be synced. Use Sync Now to retry.", for: account.id)
        }
    }

    /// Make this account's local feeds match the service's subscription
    /// snapshot: add missing feeds, drop unsubscribed ones (their articles
    /// and bodies go too), adopt renames and folder changes.
    func applyServiceSubscriptions(_ subscriptions: [ServiceSubscription], for account: Account) {
        let byServiceID = Dictionary(subscriptions.map { ($0.serviceFeedID, $0) },
                                     uniquingKeysWith: { first, _ in first })
        // Local edits whose push is still queued (rename/folder ops enqueued
        // but not yet replayed, or replayed into a failed batch) must win over
        // the snapshot — otherwise the pull that follows a failed push
        // reverts the user's edit until the retry lands.
        let pendingOps = accountsStore.operationQueue.operations.filter { $0.accountID == account.id }
        let pendingRenames = Set(pendingOps.lazy.filter { $0.kind == .rename }.compactMap { $0.payload["feedID"] })
        let pendingFolderEdits = Set(pendingOps.lazy.filter { $0.kind == .setFolders }.compactMap { $0.payload["feedID"] })
        var newFeeds: [Feed] = []
        newFeeds.reserveCapacity(feeds.count + subscriptions.count)
        var removedFeedIDs: [UUID] = []
        var seenServiceIDs = Set<String>()
        var changed = false

        for feed in feeds {
            guard feed.accountID == account.id else {
                newFeeds.append(feed)
                continue
            }
            guard let serviceFeedID = feed.serviceFeedID,
                  let subscription = byServiceID[serviceFeedID] else {
                // Unsubscribed on the service (or never linked): the service
                // owns the roster, so the local copy goes.
                removedFeedIDs.append(feed.id)
                changed = true
                continue
            }
            seenServiceIDs.insert(serviceFeedID)
            var updated = feed
            if !subscription.title.isEmpty, !pendingRenames.contains(serviceFeedID) {
                updated.name = subscription.title
            }
            updated.feedURL = subscription.feedURL
            if let siteURL = subscription.siteURL { updated.siteURL = siteURL }
            if !pendingFolderEdits.contains(serviceFeedID) {
                updated.categories = Feed.normalizeCategories(subscription.folders)
            }
            if let iconURL = subscription.iconURL { updated.iconURL = iconURL }
            if updated != feed { changed = true }
            newFeeds.append(updated)
        }

        for subscription in subscriptions where !seenServiceIDs.contains(subscription.serviceFeedID) {
            newFeeds.append(Feed(
                name: subscription.title.isEmpty ? (subscription.feedURL.host ?? "Feed") : subscription.title,
                feedURL: subscription.feedURL,
                siteURL: subscription.siteURL,
                categories: subscription.folders,
                iconURL: subscription.iconURL,
                accountID: account.id,
                serviceFeedID: subscription.serviceFeedID
            ))
            changed = true
        }

        guard changed else { return }
        feeds = newFeeds
        for feedID in removedFeedIDs {
            purgeArticles(forFeedID: feedID)
        }
        if case .feed(let selectedID) = selectedSidebarItem, removedFeedIDs.contains(selectedID) {
            selectedSidebarItem = .list(FeedStore.allFeedsID)
        }
        persistFeeds(feeds)
        if !removedFeedIDs.isEmpty {
            schedulePersistArticles(feedIDs: Set(removedFeedIDs))
        }
        invalidateArticleCache()
        // No cloudSync call anywhere in this path: service feeds are excluded
        // from CloudKit (one owner per record, PRD §6.5).
    }

    /// Entries per main-actor application slice of a service merge. Small
    /// enough that one slice's application (a dictionary write, a badge
    /// recount, content staging) is a blink; the heavy per-entry work runs
    /// detached regardless. Internal and mutable so tests can prove the
    /// batching contract at any size.
    var serviceMergeBatchSize = 100

    /// How many main-actor application slices `mergeServiceEntries` has
    /// committed, cumulative. This is the test seam for the no-monolithic-
    /// pass contract: a 500-entry import at the default batch size must
    /// count 5 applications, not 1.
    private(set) var serviceMergeApplications = 0

    /// Route pulled entries into the per-feed merge. This is deliberately the
    /// same `mergeEntries` call a direct fetch makes — dedupe (`externalID`),
    /// topic evaluation, and notification eligibility behave identically for
    /// service-backed stories (`ServiceEntry.feedEntry` documents the
    /// contract). Stream-reported read/star state is applied to the merged
    /// list afterwards, so freshly imported articles don't all arrive unread.
    ///
    /// Concurrency shape mirrors the RSS refresh path: the per-entry work
    /// (HTML entity decoding, summary stripping, Article construction,
    /// sorting) runs in `Task.detached` slices, and the main actor only
    /// commits each slice's result, yielding in between. The first version
    /// ran the whole 500-entry initial import as one main-actor pass and
    /// beachballed the app for seconds.
    func mergeServiceEntries(_ entries: [ServiceEntry], for account: Account) async {
        guard !entries.isEmpty else { return }
        let feedByServiceID = Dictionary(
            feeds.lazy.filter { $0.accountID == account.id }.compactMap { feed in
                feed.serviceFeedID.map { ($0, feed) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        var changedFeedIDs = Set<UUID>()
        // Entries with queued, unpushed local read/star changes keep their
        // local state (same rule as reconcileServiceState); edits made during
        // a slice's detached hop are preserved by preservingPointMutations.
        let queuedEntryIDs = queuedStateEntryIDs(for: account.id)
        for (serviceFeedID, feedEntries) in Dictionary(grouping: entries, by: \.serviceFeedID) {
            // Entries for a subscription we don't have locally (race with a
            // just-removed feed) are dropped; the next subscriptions diff is
            // authoritative.
            guard let feed = feedByServiceID[serviceFeedID] else { continue }
            // Slice-by-slice within the feed: each slice merges into the
            // previous slice's committed output, so the result matches a
            // single merge while no single main-actor pass exceeds the
            // batch size.
            for slice in SyncHTTP.chunk(feedEntries, size: max(1, serviceMergeBatchSize)) {
                let existing = articlesByFeed[feed.id] ?? []
                var merged = await Task.detached(priority: .utility) {
                    var result = Self.mergeEntries(
                        entries: slice.map(\.feedEntry),
                        existing: existing,
                        feed: feed
                    )
                    Self.applyServiceEntryStates(slice, to: &result.articles,
                                                 excluding: queuedEntryIDs)
                    return result
                }.value
                let current = articlesByFeed[feed.id] ?? []
                merged.articles = Self.preservingPointMutations(
                    baseline: existing,
                    current: current,
                    merged: merged.articles
                )
                starredCount += merged.articles.lazy.filter(\.isStarred).count
                    - current.lazy.filter(\.isStarred).count
                applyMergeResult(merged, for: feed.id)
                serviceMergeApplications += 1
                changedFeedIDs.insert(feed.id)
                // Let queued user work (scrolls, clicks) run between slices.
                await Task.yield()
            }
        }
        guard !changedFeedIDs.isEmpty else { return }
        schedulePersistArticles(feedIDs: changedFeedIDs)
        // No invalidation here: each slice's applyMergeResult patched the
        // article index and the didSet already dropped the sorted lists.
    }

    /// Apply the read/star flags a service included with its entries.
    /// nonisolated: runs inside the detached merge slice, off the main actor.
    nonisolated static func applyServiceEntryStates(_ entries: [ServiceEntry], to articles: inout [Article],
                                                    excluding queuedEntryIDs: Set<String> = []) {
        var stateByEntryID: [String: (isRead: Bool?, isStarred: Bool?)] = [:]
        for entry in entries where (entry.isRead != nil || entry.isStarred != nil)
            && !queuedEntryIDs.contains(entry.serviceEntryID) {
            stateByEntryID[entry.serviceEntryID] = (entry.isRead, entry.isStarred)
        }
        guard !stateByEntryID.isEmpty else { return }
        for index in articles.indices {
            guard let serviceEntryID = articles[index].serviceEntryID,
                  let state = stateByEntryID[serviceEntryID] else { continue }
            if let isRead = state.isRead { articles[index].isRead = isRead }
            if let isStarred = state.isStarred { articles[index].isStarred = isStarred }
        }
    }

    /// Set local read/star state to the service's full id sets for this
    /// account's articles — excluding entries with queued, not-yet-pushed
    /// local changes, whose local state is newer than what the service just
    /// reported (PRD §6.3 step 4).
    ///
    /// The membership math (thousands of set lookups on an initial import)
    /// runs detached over a snapshot; the main actor applies the resulting
    /// per-article flags in one short pass. Entries the user queued while
    /// the detached scan ran are re-excluded at application time, so the
    /// queued-changes-win rule holds across the hop.
    func reconcileServiceState(unreadIDs: Set<String>, starredIDs: Set<String>, for account: Account) async {
        let accountFeedIDs = Set(feeds.lazy.filter { $0.accountID == account.id }.map(\.id))
        guard !accountFeedIDs.isEmpty else { return }
        let queuedEntryIDs = queuedStateEntryIDs(for: account.id)
        let snapshot = articlesByFeed.filter { accountFeedIDs.contains($0.key) }

        let desired = await Task.detached(priority: .utility) {
            Self.reconcileChanges(
                in: snapshot,
                unreadIDs: unreadIDs,
                starredIDs: starredIDs,
                queuedEntryIDs: queuedEntryIDs
            )
        }.value
        guard !desired.isEmpty else { return }

        let queuedNow = queuedStateEntryIDs(for: account.id)
        var newArticles = articlesByFeed
        var changedFeedIDs = Set<UUID>()
        var starredDelta = 0
        for feedID in accountFeedIDs {
            guard var list = newArticles[feedID] else { continue }
            var listChanged = false
            for index in list.indices {
                guard let entryID = list[index].serviceEntryID,
                      let state = desired[entryID],
                      !queuedNow.contains(entryID) else { continue }
                if list[index].isRead != state.isRead {
                    list[index].isRead = state.isRead
                    listChanged = true
                }
                if list[index].isStarred != state.isStarred {
                    starredDelta += state.isStarred ? 1 : -1
                    list[index].isStarred = state.isStarred
                    listChanged = true
                }
            }
            if listChanged {
                newArticles[feedID] = list
                changedFeedIDs.insert(feedID)
            }
        }
        guard !changedFeedIDs.isEmpty else { return }
        // Only read/star values changed — positions and membership are
        // untouched — so the article index is patched rather than dropped
        // (the didSet's preserve branch still invalidates the sorted lists).
        patchArticleIndex(replacing: Dictionary(uniqueKeysWithValues: changedFeedIDs.map {
            ($0, newArticles[$0] ?? [])
        }))
        articlesByFeed = newArticles
        refreshUnreadCounts(for: changedFeedIDs)
        starredCount += starredDelta
        schedulePersistArticles(feedIDs: changedFeedIDs)
    }

    /// Entry ids with queued, not-yet-pushed local state changes — local
    /// state wins for these until the push lands.
    private func queuedStateEntryIDs(for accountID: UUID) -> Set<String> {
        Set(
            accountsStore.operationQueue.operations(for: accountID)
                .lazy.filter(\.isStateOperation)
                .flatMap(\.serviceEntryIDs)
        )
    }

    /// The reconcile set math, pure over a snapshot: which service entries
    /// need their read/star flags changed to match the service's id sets.
    nonisolated private static func reconcileChanges(
        in articlesByFeed: [UUID: [Article]],
        unreadIDs: Set<String>,
        starredIDs: Set<String>,
        queuedEntryIDs: Set<String>
    ) -> [String: (isRead: Bool, isStarred: Bool)] {
        var changes: [String: (isRead: Bool, isStarred: Bool)] = [:]
        for list in articlesByFeed.values {
            for article in list {
                guard let entryID = article.serviceEntryID,
                      !queuedEntryIDs.contains(entryID) else { continue }
                let wantRead = !unreadIDs.contains(entryID)
                let wantStarred = starredIDs.contains(entryID)
                if article.isRead != wantRead || article.isStarred != wantStarred {
                    changes[entryID] = (wantRead, wantStarred)
                }
            }
        }
        return changes
    }

    /// Remove a service account together with its local data (feeds,
    /// articles, offloaded bodies, queued pushes, credential). The service
    /// itself is never touched — its archive remains intact and re-adding
    /// the account restores everything.
    func removeAccount(id: UUID) {
        guard accountsStore.removeAccount(id: id) != nil else { return }
        let removedFeedIDs = feeds.filter { $0.accountID == id }.map(\.id)
        guard !removedFeedIDs.isEmpty else { return }
        feeds.removeAll { $0.accountID == id }
        for feedID in removedFeedIDs {
            purgeArticles(forFeedID: feedID)
        }
        if case .feed(let selectedID) = selectedSidebarItem, removedFeedIDs.contains(selectedID) {
            selectedSidebarItem = .list(FeedStore.allFeedsID)
        }
        persistFeeds(feeds)
        schedulePersistArticles(feedIDs: Set(removedFeedIDs))
        invalidateArticleCache()
        logger.log("Account removed feeds=\(removedFeedIDs.count)")
    }

    /// Add an RSS URL to a service account: subscribe on the service, then
    /// materialize the returned subscription locally (PRD §5.1). nil / local
    /// falls through to the existing direct-fetch add.
    func addFeed(from input: String, category: String?, accountID: UUID?) async -> Result<Feed, Error> {
        guard let accountID, accountID != Account.localAccountID else {
            return await addFeed(from: input, category: category)
        }
        guard let account = accountsStore.account(for: accountID), !account.isLocal else {
            return .failure(SyncEngineError.invalidResponse("Unknown account"))
        }
        guard let engine = accountsStore.engineRegistry.engine(for: account.kind) else {
            return .failure(SyncEngineError.engineUnavailable)
        }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme != nil else {
            return .failure(URLError(.badURL))
        }
        do {
            let subscription = try await engine.subscribe(url: url, account: account)
            if let existing = feeds.first(where: {
                $0.accountID == account.id && $0.serviceFeedID == subscription.serviceFeedID
            }) {
                return .success(existing)
            }
            var categories = subscription.folders
            if let category { categories.append(category) }
            let feed = Feed(
                name: subscription.title.isEmpty ? (url.host ?? trimmed) : subscription.title,
                feedURL: subscription.feedURL,
                siteURL: subscription.siteURL,
                categories: categories,
                iconURL: subscription.iconURL,
                accountID: account.id,
                serviceFeedID: subscription.serviceFeedID
            )
            feeds.append(feed)
            persistFeeds(feeds)
            invalidateSortedArticlesCache()
            // No cloudSync?.feedsChanged here: the service owns this feed.
            logger.log("Service feed added kind=\(account.kind.rawValue)")
            return .success(feed)
        } catch {
            logger.error("Service subscribe error kind=\(account.kind.rawValue) error=\(error.localizedDescription)")
            return .failure(error)
        }
    }

    // MARK: - Lists → Categories migration

    private static let didMergeListsFlag = "didMergeListsIntoCategories"

    /// Custom lists were folded into categories so the app has a single custom
    /// grouping concept. Runs once: each list becomes a category (first list wins
    /// for a feed in several lists; feeds already categorized and in no list keep
    /// their category). lists.json is backed up before being cleared.
    private func migrateCustomListsIntoCategories() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.didMergeListsFlag) else { return }
        defer { defaults.set(true, forKey: Self.didMergeListsFlag) }

        guard let savedLists = persistence.loadLists(), !savedLists.isEmpty else { return }
        persistence.backupListsFile()

        let indexByID = Dictionary(feeds.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var listNameByID: [String: String] = [:]
        for list in savedLists {
            let name = list.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            listNameByID[list.id.uuidString] = name
            // Additive: a feed keeps its existing categories and gains this list's
            // name, so nothing is moved out of its topic and feeds in several
            // lists end up in several categories.
            for feedID in list.feedIDs {
                guard let idx = indexByID[feedID] else { continue }
                if !feeds[idx].categories.contains(name) {
                    feeds[idx].categories.append(name)
                }
            }
        }

        persistFeeds(feeds)
        persistence.saveLists([])
        migrateSidebarStateFromLists(listNameByID: listNameByID)
        logger.log("Merged \(savedLists.count) custom lists into categories")
    }

    /// Carry collapse state and custom sidebar order from the removed list IDs to
    /// their new category names.
    private func migrateSidebarStateFromLists(listNameByID: [String: String]) {
        let defaults = UserDefaults.standard

        // Collapsed lists → collapsed categories.
        if let json = defaults.string(forKey: "collapsedListIDsJSON"),
           let data = json.data(using: .utf8),
           let listIDs = try? JSONDecoder().decode([String].self, from: data) {
            var collapsed = Set<String>()
            if let catJSON = defaults.string(forKey: "collapsedCategoriesJSON"),
               let catData = catJSON.data(using: .utf8),
               let existing = try? JSONDecoder().decode([String].self, from: catData) {
                collapsed = Set(existing)
            }
            for id in listIDs { if let name = listNameByID[id] { collapsed.insert(name) } }
            if let encoded = try? JSONEncoder().encode(Array(collapsed).sorted()),
               let str = String(data: encoded, encoding: .utf8) {
                defaults.set(str, forKey: "collapsedCategoriesJSON")
            }
            defaults.removeObject(forKey: "collapsedListIDsJSON")
        }

        // Custom sidebar order: rewrite custom-list entries to their category,
        // and drop any list entries that no longer resolve.
        if let json = defaults.string(forKey: "customSidebarItemOrderJSON"),
           let data = json.data(using: .utf8),
           var items = try? JSONDecoder().decode([SidebarCustomOrderItem].self, from: data) {
            items = items.map { item in
                if item.kind == .list, let name = listNameByID[item.value] {
                    return .category(name)
                }
                return item
            }
            items.removeAll { $0.kind == .list }
            if let encoded = try? JSONEncoder().encode(items),
               let str = String(data: encoded, encoding: .utf8) {
                defaults.set(str, forKey: "customSidebarItemOrderJSON")
            }
        }
    }

    func clearCache() async {
        pendingArticlePersistTask?.cancel()
        pendingArticlePersistTask = nil
        contentMutationFlushTask?.cancel()
        contentMutationFlushTask = nil
        pendingContentMutations.removeAll()
        heldMarkReads.removeAll()
        // Drop staged content and every stored body along with the articles.
        pendingContentFlushTask?.cancel()
        pendingContentFlushTask = nil
        pendingContentSaves.removeAll()
        pendingContentDeletes.removeAll()
        let contentStore = self.contentStore
        Task(priority: .utility) {
            await contentStore.deleteAll()
        }
        refreshArticleBuffer.removeAll()
        sortedArticlesCache.removeAll()
        // A cleared cache must blank immediately — dropping the stale lists
        // (instead of the usual keep-as-fallback invalidation) prevents
        // deleted articles from being served while anything rebuilds. The
        // generation bump discards any in-flight rebuild of the old corpus.
        staleSortedArticlesCache.removeAll()
        sortedRebuildGeneration += 1
        dedupeKeyMemo.removeAll()
        imageDiscoveryProbedIDs.removeAll()
        contentLoadFailedIDs.removeAll()
        articleIndex.removeAll()
        isArticleIndexDirty = true
        polymarketSortCache.removeAll()
        // Every article is gone; drop topic matches with them. The bumped
        // generation discards any scan still running over the old corpus.
        topicScanGeneration += 1
        topicMatchIDs.removeAll()
        topicEvaluatedArticleIDs.removeAll()
        unreadSnapshotIDs = []
        uiState.selectedArticleID = nil
        articlesByFeed = [:]
        unreadCountByFeed = [:]
        starredCount = 0
        // Service engines only pull entries newer than their cursor; wiping
        // articles while keeping cursors left service accounts permanently
        // empty except for post-clear arrivals.
        accountsStore.resetCursors()
        // The content store keeps one file per article — deleting the tree
        // inline (`persistenceQueue.sync`) beachballed for seconds on large
        // libraries. Await it off the main thread instead.
        let persistence = self.persistence
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            persistenceQueue.async {
                persistence.resetCache()
                continuation.resume()
            }
        }
        URLCache.shared.removeAllCachedResponses()
        OfflineImageStore.removeAll()
        PolymarketService.clearCache()
        logger.log("Cache cleared")
    }

    func cacheStorageUsage() async -> CacheStorageUsage {
        // Sizing walks every per-article content file; done inline via
        // `persistenceQueue.sync` it hung the main thread (and queued behind
        // in-flight checkpoints) at large libraries.
        let persistence = self.persistence
        let articleBytes = await withCheckedContinuation { (continuation: CheckedContinuation<Int64, Never>) in
            persistenceQueue.async {
                continuation.resume(returning: persistence.articleCacheSizeBytes())
            }
        }
        let sharedCacheBytes = Int64(URLCache.shared.currentDiskUsage + OfflineImageStore.diskUsage)
        let polymarketCacheBytes = Int64(PolymarketService.cacheDiskUsage)
        return CacheStorageUsage(
            articleBytes: articleBytes,
            networkCacheBytes: sharedCacheBytes + polymarketCacheBytes
        )
    }

    /// How many unread stories the selection's list shows, for the
    /// confirmation. Hidden duplicate copies are not counted (they match the
    /// list and the sidebar badge) but `markAllAsRead(for:)` still clears them.
    func markAllAsReadCount(for selection: SidebarSelection?) -> Int {
        articles(for: selection).reduce(0) { $0 + ($1.isRead ? 0 : 1) }
    }

    /// Mark all articles as read for a specific selection. The returned IDs
    /// are exactly the records this call changed, so a caller can offer a
    /// scoped undo without disturbing articles that were already read.
    @discardableResult
    func markAllAsRead(for selection: SidebarSelection?) -> Set<UUID> {
        let unreadIDs = Set(articles(for: selection, hidingDuplicates: false).lazy.filter { !$0.isRead }.map(\.id))
        let changed = setReadState(true, forArticleIDs: unreadIDs)
        clearUnreadSnapshotIfAllRead()
        if !changed.isEmpty { logger.log("Marked all read count=\(changed.count)") }
        return Set(changed.map(\.id))
    }

    /// Restore only records captured by a prior mark-all operation. Each ID
    /// is resolved against the live corpus, preserving metadata delivered by
    /// a refresh while the undo banner was visible and ignoring new arrivals.
    @discardableResult
    func restoreArticlesToUnread(_ articleIDs: Set<UUID>) -> Set<UUID> {
        let changed = setReadState(false, forArticleIDs: articleIDs)
        if selectedSidebarItem == .list(FeedStore.unreadID) {
            unreadSnapshotIDs.formUnion(changed.map(\.id))
        }
        if !changed.isEmpty { logger.log("Restored unread count=\(changed.count)") }
        return Set(changed.map(\.id))
    }

    /// Apply a read-state change as one published mutation, one persistence
    /// checkpoint, and one batched push per sync account. This keeps bulk undo
    /// responsive even for a large All Articles selection.
    private func setReadState(_ isRead: Bool, forArticleIDs articleIDs: Set<UUID>) -> [Article] {
        guard !articleIDs.isEmpty else { return [] }
        var newArticles = articlesByFeed
        var changed: [Article] = []
        var affectedFeeds = Set<UUID>()

        for (feedID, current) in articlesByFeed {
            var list = current
            var listChanged = false
            for index in list.indices
            where articleIDs.contains(list[index].id) && list[index].isRead != isRead {
                list[index].isRead = isRead
                changed.append(list[index])
                listChanged = true
            }
            if listChanged {
                newArticles[feedID] = list
                affectedFeeds.insert(feedID)
            }
        }

        guard !changed.isEmpty else { return [] }
        // Value-only mutation (isRead flips): patch the index in place
        // instead of dirtying it and making the next article lookup rebuild
        // the entire corpus on the main actor.
        patchArticleIndex(replacing: Dictionary(uniqueKeysWithValues: affectedFeeds.map {
            ($0, newArticles[$0] ?? [])
        }))
        articlesByFeed = newArticles
        patchRefreshBuffer(with: changed)
        patchStagedContentMutations(with: changed)
        refreshUnreadCounts(for: affectedFeeds)
        schedulePersistArticles(feedIDs: affectedFeeds)
        cloudSync?.articleStatesChanged(changed)
        enqueueServiceStateChange(isRead ? .markRead : .markUnread, articles: changed)
        return changed
    }

    /// Number of most-recent articles to keep per feed regardless of the
    /// retention cutoff. Stops feeds with infrequent publishing from going
    /// completely empty when their items age past the retention window.
    nonisolated private static let retentionFloorPerFeed = 10

    /// Clean up old articles based on retention period.
    ///
    /// Always preserved:
    /// - Starred (bookmarked) articles.
    /// - Unread articles of service-backed feeds: the service still counts
    ///   them outstanding, and the next reconcile pull would resurrect a
    ///   pruned one — a churn loop (PRD §6.6). Read and unstarred prunes
    ///   freely; the service archive is the source of truth.
    /// - The `retentionFloorPerFeed` most-recent articles per feed (so a feed
    ///   that publishes once a quarter still shows its latest post under a
    ///   30-day retention setting).
    func cleanupOldArticles(retentionDays: Int) {
        guard retentionDays > 0 else { return }
        // The per-feed sort + filter is O(corpus log corpus). It used to run on
        // the main actor right as the user starts interacting after launch, so
        // now the scan runs detached over a value snapshot; only the removals
        // come back to the main actor. Removal is by article ID against the
        // *current* lists, so stories that arrive while the scan runs are never
        // clobbered by the stale snapshot.
        let snapshot = articlesByFeed
        let serviceFeedIDs = Set(feeds.lazy.filter { $0.accountID != nil }.map(\.id))
        Task.detached(priority: .utility) { [weak self] in
            let removedIDsByFeed = Self.expiredArticleIDs(
                in: snapshot,
                retentionDays: retentionDays,
                serviceFeedIDs: serviceFeedIDs
            )
            guard !removedIDsByFeed.isEmpty else { return }
            await MainActor.run { [weak self] in
                self?.applyRetentionCleanup(removedIDsByFeed, retentionDays: retentionDays)
            }
        }
    }

    /// IDs that fall outside the retention window, per feed. Pure function of
    /// its inputs so it can run off the main actor. `serviceFeedIDs` marks
    /// feeds whose unread articles are exempt (see `cleanupOldArticles`).
    nonisolated private static func expiredArticleIDs(
        in articlesByFeed: [UUID: [Article]],
        retentionDays: Int,
        serviceFeedIDs: Set<UUID> = []
    ) -> [UUID: Set<UUID>] {
        let cutoffDate = Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date()) ?? Date()
        var removedIDsByFeed: [UUID: Set<UUID>] = [:]
        for (feedID, articles) in articlesByFeed {
            let serviceBacked = serviceFeedIDs.contains(feedID)
            // Sort newest → oldest so the "keep latest N" floor is deterministic.
            let sorted = articles.sorted { a, b in
                (a.publishedAt ?? a.addedAt) > (b.publishedAt ?? b.addedAt)
            }
            let floorCutoffIndex = min(Self.retentionFloorPerFeed, sorted.count)
            var removed: Set<UUID> = []
            for (idx, article) in sorted.enumerated() {
                if article.isStarred { continue }
                // Synced-but-unread stays: pruning it would churn against the
                // service's unread set on every reconcile.
                if serviceBacked && !article.isRead { continue }
                // Top-N most recent always survive, even if they're older than
                // the retention cutoff.
                if idx < floorCutoffIndex { continue }
                let articleDate = article.publishedAt ?? article.addedAt
                if articleDate <= cutoffDate { removed.insert(article.id) }
            }
            if !removed.isEmpty { removedIDsByFeed[feedID] = removed }
        }
        return removedIDsByFeed
    }

    private func applyRetentionCleanup(_ removedIDsByFeed: [UUID: Set<UUID>], retentionDays: Int) {
        var totalRemoved = 0
        // Batch: build the filtered dictionary locally and assign once, instead
        // of one @Published write + unread recount per feed (runs at every
        // launch; at 1000 feeds the per-feed version is 2000 invalidations).
        var newArticles = articlesByFeed
        var prunedFeedIDs: [UUID] = []
        var prunedArticleIDs: [UUID] = []
        var prunedIDsByFeed: [UUID: Set<UUID>] = [:]
        let serviceFeedIDs = Set(feeds.lazy.filter { $0.accountID != nil }.map(\.id))
        for (feedID, removedIDs) in removedIDsByFeed {
            guard let current = newArticles[feedID] else { continue }
            // Re-check the starred bit (and, for service feeds, the unread
            // exemption) at apply time: a story bookmarked or marked unread
            // while the background scan ran must survive.
            let serviceBacked = serviceFeedIDs.contains(feedID)
            let filtered = current.filter {
                !(removedIDs.contains($0.id) && !$0.isStarred && !(serviceBacked && !$0.isRead))
            }
            let removed = current.count - filtered.count
            if removed > 0 {
                let surviving = Set(filtered.lazy.map(\.id))
                let pruned = Set(current.lazy.map(\.id).filter { !surviving.contains($0) })
                prunedArticleIDs.append(contentsOf: pruned)
                prunedIDsByFeed[feedID] = pruned
                newArticles[feedID] = filtered
                prunedFeedIDs.append(feedID)
                totalRemoved += removed
                // Remember the read ones so the merge re-adds them as read
                // if the feed still serves them (see prunedReadRefsByFeed).
                let now = Date()
                var ledger = prunedReadRefsByFeed[feedID] ?? [:]
                for article in current where pruned.contains(article.id) && article.isRead {
                    ledger[article.externalID] = now
                    if let link = article.link?.absoluteString { ledger[link] = now }
                }
                if !ledger.isEmpty { prunedReadRefsByFeed[feedID] = ledger }
            }
        }
        expireAndPersistPrunedReadRefs()

        if totalRemoved > 0 {
            // Pruned stories take their offloaded bodies with them.
            stageContentDeletes(prunedArticleIDs)
            patchArticleIndex(replacing: Dictionary(uniqueKeysWithValues: prunedFeedIDs.map {
                ($0, newArticles[$0] ?? [])
            }))
            articlesByFeed = newArticles
            removeFromRefreshBuffer(prunedIDsByFeed)
            refreshUnreadCounts(for: prunedFeedIDs)
            // The dedupe memo is keyed by article ID; drop entries for pruned
            // articles so the session-long memo doesn't accumulate dead IDs.
            for removedIDs in removedIDsByFeed.values {
                for id in removedIDs { dedupeKeyMemo[id] = nil }
            }
            schedulePersistArticles(feedIDs: Set(prunedFeedIDs))
            logger.log("Cleanup removed old articles count=\(totalRemoved) cutoff=\(retentionDays) days floor=\(Self.retentionFloorPerFeed)")
        }
    }

    func importOPML(from url: URL) -> Int {
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard let data = try? Data(contentsOf: url) else { return 0 }
        let imported = opmlService.parse(data: data)
        guard !imported.isEmpty else { return 0 }

        // Build the new feed array in a local before assigning back, so SwiftUI sees
        // a single @Published change instead of one per import row. At thousands of
        // feeds this turns a wave of re-renders into one.
        let existing = Set(feeds.map { $0.feedURL.absoluteString })
        var newFeeds: [Feed] = []
        newFeeds.reserveCapacity(imported.count)
        for feed in imported where !existing.contains(feed.xmlURL.absoluteString) {
            newFeeds.append(Feed(name: feed.title, feedURL: feed.xmlURL, siteURL: feed.htmlURL))
        }
        guard !newFeeds.isEmpty else {
            logger.log("OPML import added=0 (all duplicates)")
            return 0
        }
        feeds = feeds + newFeeds
        persistFeeds(feeds)
        invalidateSortedArticlesCache()
        logger.log("OPML import added=\(newFeeds.count)")
        return newFeeds.count
    }

    func exportOPML(to url: URL) -> Bool {
        let data = opmlService.export(feeds: feeds)
        do {
            try data.write(to: url, options: [.atomic])
            logger.log("OPML export url=\(url.absoluteString)")
            return true
        } catch {
            logger.error("OPML export error url=\(url.absoluteString)")
            return false
        }
    }

    func article(for id: UUID?) -> Article? {
        guard let id = id else { return nil }
        // Staged content mutations overlay the committed model, so callers
        // (prewarm guards, the open reader, ensureContent's short-circuit)
        // see flags the moment they're staged even though the corpus write
        // waits for the coalesced flush tick.
        if let staged = pendingContentMutations[id] { return staged.article }
        if isArticleIndexDirty {
            rebuildArticleIndex()
        }
        return articleIndex[id]
    }

    /// Feeds the user has disabled. Their already-fetched articles stay in the
    /// store (so re-enabling restores them) but are hidden from the aggregate
    /// reading views and counts.
    private var disabledFeedIDs: Set<UUID> {
        Set(feeds.lazy.filter { !$0.isEnabled }.map { $0.id })
    }

    /// Drop articles from disabled feeds. Applied to aggregate selections
    /// (All Feeds, Unread, categories, custom lists); direct feed selection and
    /// Bookmarks intentionally keep a disabled feed's stale articles visible.
    func excludingDisabled(_ articles: [Article]) -> [Article] {
        let disabled = disabledFeedIDs
        guard !disabled.isEmpty else { return articles }
        return articles.filter { !disabled.contains($0.feedID) }
    }

    /// Aggregate visibility on top of `excludingDisabled`: muted stories out
    /// everywhere, redundant duplicate copies out when the toggle is on.
    /// Bookmarks and single-feed views make their own calls in the switch
    /// below — explicit saves always show, and a feed's own list shows its
    /// copy of a story even when an aggregate list deduped it away.
    private func visibleAggregate(_ articles: [Article], hidingDuplicates: Bool? = nil) -> [Article] {
        var result = excludingDisabled(articles)
        if !mutedArticleIDs.isEmpty {
            result = result.filter { !mutedArticleIDs.contains($0.id) }
        }
        if hidingDuplicates ?? hideDuplicateStories, !duplicateArticleIDs.isEmpty {
            result = result.filter { !duplicateArticleIDs.contains($0.id) }
        }
        return result
    }

    func articles(for selection: SidebarSelection?) -> [Article] {
        articles(for: selection, hidingDuplicates: hideDuplicateStories)
    }

    /// Selection contents with duplicate-hiding chosen explicitly. Mark All as
    /// Read passes false so redundant copies hidden from an aggregate list are
    /// cleared with the rest of the scope, instead of lingering as unread
    /// badges on the feeds that carry them.
    private func articles(for selection: SidebarSelection?, hidingDuplicates: Bool) -> [Article] {
        guard let selection = selection else { return visibleAggregate(allArticles(), hidingDuplicates: hidingDuplicates) }
        switch selection {
        case .list(let id):
            let base = articlesForList(id)
            // Bookmarks are explicit saves; keep them even from disabled
            // feeds — and even when muted (starring outranks a rule).
            return id == FeedStore.favoritesID ? base : visibleAggregate(base, hidingDuplicates: hidingDuplicates)
        case .feed(let id):
            // Directly selecting a feed shows its stale articles even if
            // disabled, and its own copy of deduped stories. Muted stories
            // stay hidden — a mute means "never show me this" everywhere.
            let base = articlesByFeed[id] ?? []
            guard !mutedArticleIDs.isEmpty else { return base }
            return base.filter { !mutedArticleIDs.contains($0.id) }
        case .category(let name, let accountID):
            return visibleAggregate(articlesForCategory(name, accountID: accountID), hidingDuplicates: hidingDuplicates)
        case .account(let id):
            // The account's whole library — an "All Feeds" scoped to one
            // section, so landing on the header shows something meaningful.
            let key: UUID? = id == Account.localAccountID ? nil : id
            let feedIDs = Set(feeds.filter { $0.accountID == key }.map(\.id))
            return visibleAggregate(articlesByFeed
                .filter { feedIDs.contains($0.key) }
                .flatMap { $0.value }, hidingDuplicates: hidingDuplicates)
        case .topic(let id):
            return visibleAggregate(articlesForTopic(id), hidingDuplicates: hidingDuplicates)
        case .radioBrowse, .radioStation, .radioCategory, .radioFavorites, .radioUserStations:
            return []
        }
    }

    func sortedArticles(for selection: SidebarSelection?) -> [Article] {
        let key = selection ?? .list(FeedStore.allFeedsID)
        if let cached = sortedArticlesCache[key] {
            return cached
        }
        // A rebuild for this selection is already running; keep serving the
        // last published list (or nothing on a cold start) until it lands.
        if sortedRebuildInFlight.contains(key) {
            return staleSortedArticlesCache[key] ?? []
        }
        let base = articles(for: selection)
        if base.count <= Self.inlineSortLimit {
            let built = Self.buildSortedArticles(base, for: key, dedupeMemo: &dedupeKeyMemo)
            sortedArticlesCache[key] = built
            staleSortedArticlesCache[key] = built
            return built
        }
        // Large corpus: sort+dedupe off the main actor, publish once when
        // done. First-ever request for a selection has no stale list and
        // returns [] — the finished rebuild announces itself via
        // `sortedListsPrimedVersion` so every consumer refills.
        scheduleSortedRebuild(for: key, base: base)
        return staleSortedArticlesCache[key] ?? []
    }

    /// iOS: supplies the Feeds tab's landing selection so `primeSortedLists`
    /// warms it alongside the defaults — a pinned category or last-visited
    /// feed used to cold-build during the landing push and flash empty.
    /// Set before `loadIfNeeded`; called once the corpus has landed, so
    /// topic/category tokens resolve. Nil on platforms without a landing.
    var landingSelectionProvider: (@MainActor (FeedStore) -> SidebarSelection?)?

    /// Kick off detached builds for the lists every surface reads first
    /// (All Feeds, the Unread badge/list, and the Feeds tab's landing
    /// selection), so their first render serves a warm cache instead of
    /// paying the sort inline or showing empty rows.
    private func primeSortedLists() {
        var selections: [SidebarSelection] = [.list(FeedStore.allFeedsID), .list(FeedStore.unreadID)]
        if let landing = landingSelectionProvider?(self), !selections.contains(landing) {
            selections.append(landing)
        }
        for selection in selections {
            guard sortedArticlesCache[selection] == nil,
                  !sortedRebuildInFlight.contains(selection) else { continue }
            scheduleSortedRebuild(for: selection, base: articles(for: selection))
        }
    }

    private func scheduleSortedRebuild(for key: SidebarSelection, base: [Article]) {
        sortedRebuildInFlight.insert(key)
        let generation = sortedRebuildGeneration
        let memoSnapshot = dedupeKeyMemo
        Task.detached(priority: .userInitiated) { [weak self] in
            var memo = memoSnapshot
            let built = Self.buildSortedArticles(base, for: key, dedupeMemo: &memo)
            let updatedMemo = memo
            await MainActor.run { [weak self] in
                self?.finishSortedRebuild(for: key, generation: generation, built: built, memo: updatedMemo)
            }
        }
    }

    private func finishSortedRebuild(
        for key: SidebarSelection,
        generation: Int,
        built: [Article],
        memo: [UUID: DedupeKeyEntry]
    ) {
        sortedRebuildInFlight.remove(key)
        // Adopt the extended memo even when the list itself is stale — entries
        // are revalidated on use, so they can't poison a future build. Keeping
        // whichever dictionary is larger avoids an O(n) merge on the main
        // actor; a concurrent rebuild's smaller delta just gets recomputed.
        if memo.count > dedupeKeyMemo.count {
            dedupeKeyMemo = memo
        }
        guard generation == sortedRebuildGeneration else {
            // The corpus, a point mutation, or a filter changed while the sort
            // ran. Never publish a list computed from superseded inputs —
            // rebuild against current data instead (still needed if nothing
            // repopulated the fresh cache meanwhile).
            if sortedArticlesCache[key] == nil {
                scheduleSortedRebuild(for: key, base: articles(for: key))
            }
            return
        }
        let hadStale = staleSortedArticlesCache[key] != nil
        sortedArticlesCache[key] = built
        staleSortedArticlesCache[key] = built
        if hadStale {
            objectWillChange.send()
        } else {
            // @Published mutation fires objectWillChange itself, and lets
            // views that snapshot the list (cards/TV) know to re-pull after
            // their cold read returned [].
            sortedListsPrimedVersion += 1
        }
    }

    /// Sort + cross-feed dedupe for one selection. Pure function of its
    /// inputs so rebuilds can run detached off the main actor.
    nonisolated private static func buildSortedArticles(
        _ base: [Article],
        for key: SidebarSelection,
        dedupeMemo: inout [UUID: DedupeKeyEntry]
    ) -> [Article] {
        if case .feed = key {
            // Per-feed lists keep the merge order (already newest-first) and
            // are never cross-feed deduped.
            return base
        }
        // Sort by published date (newest first). Articles without publishedAt
        // go to the bottom. Date ties break deterministically by id so the
        // cross-feed dedupe below always keeps the same copy of a story.
        let ordered = base.sorted { a, b in
            switch (a.publishedAt, b.publishedAt) {
            case let (aDate?, bDate?):
                if aDate != bDate { return aDate > bDate }
                return a.id.uuidString > b.id.uuidString
            case (_?, nil):
                return true  // a has date, b doesn't -> a comes first
            case (nil, _?):
                return false // b has date, a doesn't -> b comes first
            case (nil, nil):
                return a.addedAt > b.addedAt // Both missing: fallback to addedAt
            }
        }
        // Aggregate views (All Feeds, Unread, categories, topics) pull from
        // many feeds, so the same story can appear once per feed that
        // carries it. Show a single copy; per-feed views keep their own.
        return dedupedAcrossFeeds(ordered, memo: &dedupeMemo)
    }

    /// Memo-backed variant for main-actor callers (topic notifications,
    /// inline builds).
    private func dedupedAcrossFeeds(_ articles: [Article]) -> [Article] {
        Self.dedupedAcrossFeeds(articles, memo: &dedupeKeyMemo)
    }

    /// Collapse cross-feed copies of the same story, keeping the first
    /// occurrence in the given (newest-first) order. Identity is the canonical
    /// link URL, falling back to the title when a link is missing.
    nonisolated private static func dedupedAcrossFeeds(
        _ articles: [Article],
        memo: inout [UUID: DedupeKeyEntry]
    ) -> [Article] {
        guard articles.count > 1 else { return articles }
        var seen = Set<String>()
        seen.reserveCapacity(articles.count)
        var result: [Article] = []
        result.reserveCapacity(articles.count)
        for article in articles where seen.insert(dedupeKey(for: article, memo: &memo)).inserted {
            result.append(article)
        }
        return result
    }

    /// The article's dedupe key, served from the memo when the identity
    /// inputs are unchanged. The comparisons are cheap (same-storage strings
    /// hit the pointer-equality fast path); recomputing lowercases and
    /// allocates.
    nonisolated private static func dedupeKey(
        for article: Article,
        memo: inout [UUID: DedupeKeyEntry]
    ) -> String {
        if let entry = memo[article.id],
           entry.link == article.link,
           entry.link != nil || entry.title == article.title {
            return entry.key
        }
        let key = crossFeedDedupeKey(for: article)
        memo[article.id] = DedupeKeyEntry(link: article.link, title: article.title, key: key)
        return key
    }

    nonisolated static func crossFeedDedupeKey(for article: Article) -> String {
        guard let link = article.link else { return article.title.lowercased() }
        // Normalize just enough to match the same URL delivered by two feeds:
        // case, fragments, and trailing slashes. Queries are kept — for some
        // sites (e.g. video platforms) the query IS the article identity.
        var normalized = link.absoluteString.lowercased()
        if let fragmentIndex = normalized.firstIndex(of: "#") {
            normalized = String(normalized[..<fragmentIndex])
        }
        while normalized.hasSuffix("/") { normalized.removeLast() }
        return normalized
    }

    /// Feeds in a category, optionally scoped to one account's sidebar
    /// section (nil = every account, the single-account sidebar's grouping).
    /// Local feeds carry a nil accountID, so `Account.localAccountID`
    /// normalizes to nil the same way `feedsByCategory(forAccount:)` does.
    func articlesForCategory(_ category: String, accountID: UUID? = nil) -> [Article] {
        var candidates = feeds
        if let accountID {
            let key: UUID? = accountID == Account.localAccountID ? nil : accountID
            candidates = candidates.filter { $0.accountID == key }
        }
        let feedIDs: Set<UUID>
        if category == "Other" {
            feedIDs = Set(candidates.filter { $0.categories.isEmpty }.map { $0.id })
        } else {
            feedIDs = Set(candidates.filter { $0.categories.contains(category) }.map { $0.id })
        }
        return articlesByFeed
            .filter { feedIDs.contains($0.key) }
            .flatMap { $0.value }
    }

    /// Served from the memoized per-category totals, not the sorted display
    /// list. Sums `unreadCountByFeed` over the category's enabled feeds, so
    /// a story duplicated across two feeds of one category counts twice —
    /// the same trade the Mac sidebar's category badges already make.
    func categoryUnreadCount(for category: String) -> Int {
        unreadCountsByCategory()[category] ?? 0
    }

    /// Rebuild-on-miss accessor for `unreadCountByCategoryCache`. Mirrors the
    /// selection semantics of `.category(name, accountID: nil)`: every
    /// account's feeds, disabled feeds excluded, uncategorized feeds under
    /// "Other".
    private func unreadCountsByCategory() -> [String: Int] {
        if let cached = unreadCountByCategoryCache { return cached }
        var counts: [String: Int] = [:]
        for feed in feeds where feed.isEnabled {
            guard var unread = unreadCountByFeed[feed.id], unread > 0 else { continue }
            // Muted stories are hidden from the lists; the badges follow.
            unread = max(0, unread - (mutedUnreadByFeed[feed.id] ?? 0))
            guard unread > 0 else { continue }
            let cats = feed.categories.isEmpty ? ["Other"] : feed.categories
            for category in cats { counts[category, default: 0] += unread }
        }
        unreadCountByCategoryCache = counts
        return counts
    }

    // MARK: - Badge Count Methods

    /// Get the badge count for a selection based on the specified mode.
    /// Reads the deduped, cached display list so badges agree with what the
    /// article list actually shows.
    func badgeCount(for selection: SidebarSelection?, mode: BadgeCountMode) -> Int {
        let articlesForSelection = sortedArticles(for: selection)
        // Counted in place: `filter {}.count` copied every matching Article
        // (up to the whole corpus) into a throwaway array, and sidebar rows
        // and the toolbar call this on every render.
        switch mode {
        case .unread:
            return articlesForSelection.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
        case .newSinceSession:
            let start = sessionStartTime
            return articlesForSelection.reduce(0) { $0 + (!$1.isRead && $1.addedAt > start ? 1 : 0) }
        case .newSinceRefresh:
            let refreshed = lastRefreshTime
            return articlesForSelection.reduce(0) { $0 + (!$1.isRead && $1.addedAt > refreshed ? 1 : 0) }
        }
    }

    /// Get the badge count for a feed based on the specified mode. Hot path —
    /// called once per visible sidebar row on every render. `.unread` mode is
    /// served from `unreadCountByFeed` in O(1); the time-windowed modes still
    /// scan the feed's article list (uncommon and small in practice).
    func feedBadgeCount(for feedID: UUID, mode: BadgeCountMode) -> Int {
        if mode == .unread {
            return max(0, (unreadCountByFeed[feedID] ?? 0) - (mutedUnreadByFeed[feedID] ?? 0))
        }
        let feedArticles = articlesByFeed[feedID] ?? []
        switch mode {
        case .unread:
            return feedArticles.filter { !$0.isRead }.count
        case .newSinceSession:
            return feedArticles.filter { !$0.isRead && $0.addedAt > sessionStartTime }.count
        case .newSinceRefresh:
            return feedArticles.filter { !$0.isRead && $0.addedAt > lastRefreshTime }.count
        }
    }

    /// Get the badge count for a category based on the specified mode.
    /// `.unread` is served from the per-category memo; the time-windowed
    /// modes still read the display list.
    func categoryBadgeCount(for category: String, mode: BadgeCountMode) -> Int {
        if mode == .unread { return categoryUnreadCount(for: category) }
        return badgeCount(for: .category(category, accountID: nil), mode: mode)
    }

    /// Get the badge count for a list based on the specified mode.
    ///
    /// Smart lists have fixed badge semantics so they convey distinct information at a glance:
    ///   - All Feeds  → total article count (library size)
    ///   - Unread     → live unread count (independent of the snapshot used for the view)
    ///   - Bookmarks  → handled by the row directly via `showBookmarkCount`
    ///   - Custom lists → respect the user's `BadgeCountMode`
    func listBadgeCount(for listID: UUID, mode: BadgeCountMode) -> Int {
        if listID == FeedStore.allFeedsID {
            return sortedArticles(for: .list(FeedStore.allFeedsID)).count
        }
        if listID == FeedStore.unreadID {
            // Live unread (the Unread view itself is snapshot-based, so its
            // badge is computed live), summed from the per-feed cache. This
            // used to filter the deduped All Feeds display list — a full
            // corpus dedupe+sort on the main thread whenever the cache was
            // cold, on every sidebar render. Like the category badges, a
            // story served by two feeds now counts once per feed.
            let enabledIDs = Set(feeds.lazy.filter(\.isEnabled).map(\.id))
            let total = enabledIDs.reduce(0) { $0 + (unreadCountByFeed[$1] ?? 0) }
            // Hidden duplicate copies stay out of the badge, as they do the
            // list, so it agrees with the All Feeds count.
            guard hideDuplicateStories, !duplicateArticleIDs.isEmpty else { return total }
            let hiddenUnread = duplicateArticleIDs.reduce(0) { count, id in
                guard let article = self.article(for: id), !article.isRead,
                      enabledIDs.contains(article.feedID) else { return count }
                return count + 1
            }
            return max(0, total - hiddenUnread)
        }
        return badgeCount(for: .list(listID), mode: mode)
    }

    func favoritesArticles() -> [Article] {
        allArticles().filter { $0.isStarred }
    }

    func listName(for id: UUID) -> String? {
        if id == FeedStore.allFeedsID {
            return "All Feeds"
        }
        if id == FeedStore.favoritesID {
            return "Bookmarks"
        }
        if id == FeedStore.unreadID {
            return "Unread"
        }
        return nil
    }

    func listUnreadCount(for id: UUID) -> Int {
        sortedArticles(for: .list(id)).filter { !$0.isRead }.count
    }

    func feedName(for id: UUID) -> String? {
        feedInfoByID[id]?.name
    }

    /// O(1) full-feed lookup; replaces `feeds.first(where:)` scans.
    func feed(withID id: UUID) -> Feed? {
        feedByID[id]
    }

    func feedCategory(for id: UUID) -> String? {
        feedInfoByID[id]?.category
    }

    /// Copy-on-write metadata snapshot for detached cards grouping. Returning the
    /// existing dictionary is O(1) until either side mutates it.
    func feedInfoSnapshot() -> [UUID: (name: String, category: String?)] {
        feedInfoByID
    }

    // MARK: - Topics

    func topic(for id: UUID) -> Topic? {
        topics.first { $0.id == id }
    }

    func topicName(for id: UUID) -> String? {
        topic(for: id)?.name
    }

    func addTopic(_ topic: Topic) {
        topics.append(topic)
        persistence.saveTopics(topics)
        cloudSync?.topicsChanged()
        // Only the new topic needs scanning; existing topics keep their results.
        // Topic edits never touch the corpus, so the article index survives;
        // only the sorted lists (topic membership) drop.
        topicScanGeneration += 1
        dirtyTopicIDs.insert(topic.id)
        invalidateSortedArticlesCache()
        evaluateTopicMatchesIfNeeded()
        logger.log("Added topic name=\(topic.name)")
    }

    /// Reorders a topic within the sidebar's Topics section. Array order is
    /// the display order everywhere topics render, so no rescan is needed —
    /// membership and match results are untouched.
    func moveTopic(id: UUID, toIndex: Int) {
        guard let source = topics.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(toIndex, 0), topics.count - 1)
        guard source != target else { return }
        let topic = topics.remove(at: source)
        topics.insert(topic, at: target)
        persistence.saveTopics(topics)
        cloudSync?.topicsChanged()
        logger.log("Moved topic name=\(topic.name) to index=\(target)")
    }

    func updateTopic(_ topic: Topic) {
        guard let index = topics.firstIndex(where: { $0.id == topic.id }) else { return }
        let previous = topics[index]
        topics[index] = topic
        persistence.saveTopics(topics)
        cloudSync?.topicsChanged()
        // Only keyword/scope edits change membership; renames and notification
        // toggles shouldn't trigger a rescan. When they do change, only this
        // topic rescans — the others keep their contents on screen.
        if previous.keywords != topic.keywords || previous.matchScope != topic.matchScope {
            topicScanGeneration += 1
            topicMatchIDs[topic.id] = nil
            dirtyTopicIDs.insert(topic.id)
            invalidateSortedArticlesCache()
            evaluateTopicMatchesIfNeeded()
        }
        logger.log("Updated topic name=\(topic.name)")
    }

    func deleteTopic(id: UUID) {
        guard topics.contains(where: { $0.id == id }) else { return }
        topics.removeAll { $0.id == id }
        persistence.saveTopics(topics)
        cloudSync?.topicsChanged()
        topicScanGeneration += 1
        topicMatchIDs[id] = nil
        dirtyTopicIDs.remove(id)
        invalidateSortedArticlesCache()
        persistTopicMatches()
        if selectedSidebarItem == .topic(id) {
            selectedSidebarItem = .list(FeedStore.allFeedsID)
        }
        logger.log("Deleted topic")
    }

    /// Replace the topic set with the synced one (last writer wins, like the
    /// sidebar prefs). Rescans only topics that are new or whose matching
    /// inputs changed; untouched topics keep their cached results.
    func applyRemoteTopics(_ remote: [Topic]) {
        guard remote != topics else { return }
        let previousByID = Dictionary(uniqueKeysWithValues: topics.map { ($0.id, $0) })
        let remoteIDs = Set(remote.map(\.id))

        for topic in topics where !remoteIDs.contains(topic.id) {
            topicMatchIDs[topic.id] = nil
            dirtyTopicIDs.remove(topic.id)
            if selectedSidebarItem == .topic(topic.id) {
                selectedSidebarItem = .list(FeedStore.allFeedsID)
            }
        }
        for topic in remote {
            if let previous = previousByID[topic.id] {
                if previous.keywords != topic.keywords || previous.matchScope != topic.matchScope {
                    topicMatchIDs[topic.id] = nil
                    dirtyTopicIDs.insert(topic.id)
                }
            } else {
                dirtyTopicIDs.insert(topic.id)
            }
        }

        topics = remote
        persistence.saveTopics(topics)
        topicScanGeneration += 1
        invalidateSortedArticlesCache()
        evaluateTopicMatchesIfNeeded()
        logger.log("Applied remote topics count=\(remote.count)")
    }

    /// Union pass used when a fetched topics record loses to a pending
    /// local save: topics that exist remotely but not locally are appended
    /// so the upload that follows carries both devices' additions. Local
    /// versions of shared ids win — the pending save exists precisely
    /// because this device just edited them.
    func mergeRemoteTopicAdditions(_ remote: [Topic]) {
        let localIDs = Set(topics.map(\.id))
        let additions = remote.filter { !localIDs.contains($0.id) }
        guard !additions.isEmpty else { return }
        for topic in additions { dirtyTopicIDs.insert(topic.id) }
        topics.append(contentsOf: additions)
        persistence.saveTopics(topics)
        topicScanGeneration += 1
        invalidateSortedArticlesCache()
        evaluateTopicMatchesIfNeeded()
        logger.log("Merged remote topic additions count=\(additions.count)")
    }

    // MARK: - Filter rules (triage)

    func filterRule(for id: UUID) -> FilterRule? {
        filterRules.first { $0.id == id }
    }

    func addFilterRule(_ rule: FilterRule) {
        filterRules.append(rule)
        persistence.saveFilterRules(filterRules)
        cloudSync?.filterRulesChanged()
        // Same shape as addTopic: only the new rule's matcher scans.
        topicScanGeneration += 1
        dirtyTopicIDs.insert(rule.id)
        invalidateSortedArticlesCache()
        evaluateTopicMatchesIfNeeded()
        logger.log("Added filter rule action=\(rule.action.rawValue)")
    }

    func updateFilterRule(_ rule: FilterRule) {
        guard let index = filterRules.firstIndex(where: { $0.id == rule.id }) else { return }
        let previous = filterRules[index]
        filterRules[index] = rule
        persistence.saveFilterRules(filterRules)
        cloudSync?.filterRulesChanged()
        // Keyword/scope-of-matching edits rescan this rule only. Enabling a
        // previously-disabled rule also rescans: its matcher was absent from
        // the pipeline, so the cache holds nothing for it.
        if previous.keywords != rule.keywords || previous.matchScope != rule.matchScope
            || (!previous.isEnabled && rule.isEnabled) {
            topicScanGeneration += 1
            topicMatchIDs[rule.id] = nil
            dirtyTopicIDs.insert(rule.id)
            invalidateSortedArticlesCache()
            evaluateTopicMatchesIfNeeded()
        }
        // Action/scope/disable changes recompute effects from cached matches.
        rebuildRuleEffects()
        logger.log("Updated filter rule action=\(rule.action.rawValue)")
    }

    func deleteFilterRule(id: UUID) {
        guard filterRules.contains(where: { $0.id == id }) else { return }
        filterRules.removeAll { $0.id == id }
        persistence.saveFilterRules(filterRules)
        cloudSync?.filterRulesChanged()
        topicScanGeneration += 1
        topicMatchIDs[id] = nil
        dirtyTopicIDs.remove(id)
        ruleActionLedger[id] = nil
        persistRuleActionLedger()
        invalidateSortedArticlesCache()
        persistTopicMatches()
        rebuildRuleEffects()
        logger.log("Deleted filter rule")
    }

    /// Replace the rule set with the synced one (last writer wins, same as
    /// topics). Rescans only rules that are new or whose matching inputs
    /// changed.
    func applyRemoteFilterRules(_ remote: [FilterRule]) {
        guard remote != filterRules else { return }
        let previousByID = Dictionary(uniqueKeysWithValues: filterRules.map { ($0.id, $0) })
        let remoteIDs = Set(remote.map(\.id))

        for rule in filterRules where !remoteIDs.contains(rule.id) {
            topicMatchIDs[rule.id] = nil
            dirtyTopicIDs.remove(rule.id)
            ruleActionLedger[rule.id] = nil
        }
        for rule in remote where rule.isEnabled {
            if let previous = previousByID[rule.id] {
                if previous.keywords != rule.keywords || previous.matchScope != rule.matchScope
                    || !previous.isEnabled {
                    topicMatchIDs[rule.id] = nil
                    dirtyTopicIDs.insert(rule.id)
                }
            } else {
                dirtyTopicIDs.insert(rule.id)
            }
        }

        filterRules = remote
        persistence.saveFilterRules(filterRules)
        persistRuleActionLedger()
        topicScanGeneration += 1
        invalidateSortedArticlesCache()
        evaluateTopicMatchesIfNeeded()
        rebuildRuleEffects()
        logger.log("Applied remote filter rules count=\(remote.count)")
    }

    /// Union pass when a fetched rules record loses to a pending local save
    /// — mirror of `mergeRemoteTopicAdditions`.
    func mergeRemoteFilterRuleAdditions(_ remote: [FilterRule]) {
        let localIDs = Set(filterRules.map(\.id))
        let additions = remote.filter { !localIDs.contains($0.id) }
        guard !additions.isEmpty else { return }
        for rule in additions where rule.isEnabled { dirtyTopicIDs.insert(rule.id) }
        filterRules.append(contentsOf: additions)
        persistence.saveFilterRules(filterRules)
        topicScanGeneration += 1
        invalidateSortedArticlesCache()
        evaluateTopicMatchesIfNeeded()
        logger.log("Merged remote filter rule additions count=\(additions.count)")
    }

    func isMuffled(_ articleID: UUID) -> Bool {
        muffledArticleIDs.contains(articleID)
    }

    /// The name of the first enabled muffle rule matching an article — the
    /// stub row's "muffled by" label.
    func muffleRuleName(for articleID: UUID) -> String? {
        for rule in filterRules where rule.isEnabled && rule.action == .muffle {
            if topicMatchIDs[rule.id]?.contains(articleID) == true { return rule.displayName }
        }
        return nil
    }

    /// Feed IDs a rule's scope covers; nil means everywhere.
    private func scopeFeedIDs(_ scope: FilterRule.Scope) -> Set<UUID>? {
        switch scope {
        case .everywhere:
            return nil
        case .category(let name):
            return Set((feedsByCategory()[name] ?? []).map(\.id))
        case .feed(let url):
            return Set(feeds.lazy.filter { $0.feedURL.absoluteString == url }.map(\.id))
        }
    }

    /// Recompute the mute/muffle sets from the cached match results and run
    /// any pending markRead/star actions. Called whenever match results or
    /// the rules themselves change; cheap when nothing did.
    func rebuildRuleEffects() {
        var muted: Set<UUID> = []
        var muffled: Set<UUID> = []
        var ledgerChanged = false
        for rule in filterRules where rule.isEnabled {
            guard let matches = topicMatchIDs[rule.id], !matches.isEmpty else { continue }
            let scoped: Set<UUID>
            if let feedIDs = scopeFeedIDs(rule.scope) {
                scoped = matches.filter { id in
                    guard let article = article(for: id) else { return false }
                    return feedIDs.contains(article.feedID)
                }
            } else {
                scoped = matches
            }
            switch rule.action {
            case .mute:
                muted.formUnion(scoped)
            case .muffle:
                muffled.formUnion(scoped)
            case .markRead, .star:
                var ledger = ruleActionLedger[rule.id] ?? []
                let fresh = scoped.subtracting(ledger)
                guard !fresh.isEmpty else { break }
                for id in fresh {
                    ledger.insert(id)
                    guard let article = article(for: id),
                          article.addedAt >= rule.createdAt else { continue }
                    if rule.action == .markRead {
                        if !article.isRead { markRead(article, isRead: true) }
                    } else if !article.isStarred {
                        toggleStar(article)
                    }
                }
                ruleActionLedger[rule.id] = ledger
                ledgerChanged = true
            case .notify:
                // Rides the topic notification pipeline via matcherTopic.
                break
            }
        }
        if ledgerChanged { persistRuleActionLedger() }
        if muted != mutedArticleIDs || muffled != muffledArticleIDs {
            mutedArticleIDs = muted
            muffledArticleIDs = muffled
            var mutedUnread: [UUID: Int] = [:]
            for id in muted {
                guard let article = article(for: id), !article.isRead else { continue }
                mutedUnread[article.feedID, default: 0] += 1
            }
            mutedUnreadByFeed = mutedUnread
            unreadCountByCategoryCache = nil
            invalidateSortedArticlesCache()
            ruleEffectsVersion += 1
        }
    }

    /// Debounced ledger write, pruned to rules that still exist so deleted
    /// rules don't accrete dead entries forever.
    private func persistRuleActionLedger() {
        pendingRuleLedgerSaveTask?.cancel()
        pendingRuleLedgerSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            let ruleIDs = Set(self.filterRules.map(\.id))
            self.ruleActionLedger = self.ruleActionLedger.filter { ruleIDs.contains($0.key) }
            self.persistence.saveRuleActionLedger(self.ruleActionLedger)
            self.pendingRuleLedgerSaveTask = nil
        }
    }

    // MARK: - Per-feed options

    func feedOptions(for feed: Feed) -> FeedOptions {
        feedOptionsByURL[feed.feedURL.absoluteString] ?? FeedOptions()
    }

    func setFeedOptions(_ options: FeedOptions, for feed: Feed) {
        let key = feed.feedURL.absoluteString
        let normalized: FeedOptions? = options == FeedOptions() ? nil : options
        guard feedOptionsByURL[key] != normalized else { return }
        feedOptionsByURL[key] = normalized
        persistence.saveFeedOptions(feedOptionsByURL)
        cloudSync?.feedOptionsChanged()
    }

    /// Last-writer-wins wholesale, like the other preference payloads.
    func applyRemoteFeedOptions(_ remote: [String: FeedOptions]) {
        guard remote != feedOptionsByURL else { return }
        feedOptionsByURL = remote
        persistence.saveFeedOptions(feedOptionsByURL)
        logger.log("Applied remote feed options count=\(remote.count)")
    }

    /// Union pass for a feed-options record that raced a pending local save
    /// (fetch or serverRecordChanged): feeds configured only on the other
    /// device are added; local values for shared keys win, like topics.
    func mergeRemoteFeedOptionAdditions(_ remote: [String: FeedOptions]) {
        let additions = remote.filter { feedOptionsByURL[$0.key] == nil }
        guard !additions.isEmpty else { return }
        feedOptionsByURL.merge(additions) { current, _ in current }
        persistence.saveFeedOptions(feedOptionsByURL)
        logger.log("Merged remote feed option additions count=\(additions.count)")
    }

    /// Banner new arrivals for feeds with `notifyNewStories`, one grouped
    /// banner per feed per refresh pass. Freshness rules match the topic
    /// pipeline; muted stories never banner. Rides the same announcement
    /// registry as topics and rules — a story a topic just bannered (or
    /// another device already pushed) never gets a second banner from its
    /// feed, and a feed banner recorded here suppresses the topic pushes
    /// other devices publish for the same stories.
    private func checkFeedStoryNotifications() {
        let notifyFeeds = feeds.filter { $0.isEnabled && feedOptions(for: $0).notifyNewStories }
        guard !notifyFeeds.isEmpty else { return }
        let publishedCutoff = Date().addingTimeInterval(-Self.maxNotifiablePublishedAge)
        for feed in notifyFeeds {
            let fresh = (articlesByFeed[feed.id] ?? []).filter { article in
                article.addedAt > sessionStartTime
                    && (article.publishedAt ?? article.addedAt) > publishedCutoff
                    && !article.isRead
                    && !mutedArticleIDs.contains(article.id)

            }
            guard !fresh.isEmpty else { continue }
            let newestFirst = fresh.sorted {
                ($0.publishedAt ?? $0.addedAt) > ($1.publishedAt ?? $1.addedAt)
            }
            deliverAlert(name: feed.name, ownerID: feed.id, isFeed: true,
                articles: newestFirst, feedURLs: [feed.id: feed.feedURL])
        }
    }

    // MARK: - Saved links

    /// The Saved Links pseudo-feed's stable identity across devices (feeds
    /// sync keyed by feedURL).
    static let savedLinksFeedURL = URL(string: "newsapp-internal://saved-links")!

    var savedLinksFeed: Feed? {
        feeds.first { $0.sourceKind == .savedLinks }
    }

    /// Find or create the Saved Links feed. Created lazily on first save so
    /// users who never save a link never see the row; syncs like any feed.
    @discardableResult
    func ensureSavedLinksFeed() -> Feed {
        if let existing = savedLinksFeed { return existing }
        let feed = Feed(
            name: "Saved Links",
            feedURL: Self.savedLinksFeedURL,
            sourceKind: .savedLinks
        )
        feeds.append(feed)
        persistFeeds(feeds)
        invalidateSortedArticlesCache()
        cloudSync?.feedsChanged([feed])
        logger.log("Created Saved Links feed")
        return feed
    }

    /// Save a link from the share extension, a Shortcut, or a deep link.
    /// The article is starred so it rides the starred-snapshot sync (it
    /// materializes on the user's other devices, story text included) and
    /// shows in Bookmarks — a saved link IS a bookmark. Extraction starts
    /// immediately so it reads (and works offline) right away.
    func saveLink(_ url: URL, title: String? = nil) {
        let feed = ensureSavedLinksFeed()
        let existing = articlesByFeed[feed.id] ?? []
        if let already = existing.first(where: { $0.link == url }) {
            // Saving twice re-stars rather than duplicating.
            if !already.isStarred { toggleStar(already) }
            return
        }
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        var article = Article(
            feedID: feed.id,
            externalID: url.absoluteString,
            title: (cleanTitle?.isEmpty == false ? cleanTitle! : (url.host ?? url.absoluteString)),
            link: url,
            publishedAt: Date()
        )
        article.addedAt = Date()
        var list = existing
        list.insert(article, at: 0)
        articlesByFeed[feed.id] = list
        schedulePersistArticles(feedIDs: [feed.id])
        invalidateSortedArticlesCache()
        toggleStar(article)
        logger.log("Saved link host=\(url.host ?? "-")")
        Task { [weak self] in
            await self?.ensureContent(for: article.id)
        }
    }

    // MARK: - Duplicate stories

    /// Aggregate lists hide redundant copies of a story carried by several
    /// feeds when this is on. Device-local by design: it changes what THIS
    /// device shows, not what the library contains.
    var hideDuplicateStories: Bool {
        get { UserDefaults.standard.object(forKey: "hideDuplicateStories") as? Bool ?? true }
        set {
            guard newValue != hideDuplicateStories else { return }
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: "hideDuplicateStories")
            invalidateSortedArticlesCache()
            ruleEffectsVersion += 1
        }
    }

    /// Rebuild the duplicate index off-main: group by folded headline,
    /// keep the earliest-published copy of each group, mark the rest —
    /// but only copies from OTHER feeds (a feed re-serving its own story
    /// is the merge's problem, not dedupe's).
    func scheduleDuplicateScan() {
        guard !duplicateScanInFlight else { return }
        duplicateScanInFlight = true
        let generation = duplicateScanGeneration
        struct Slim: Sendable {
            let id: UUID
            let feedID: UUID
            let title: String
            let date: Date
        }
        let slim = allArticles().map {
            Slim(id: $0.id, feedID: $0.feedID, title: $0.title, date: $0.publishedAt ?? $0.addedAt)
        }
        Task.detached(priority: .utility) { [weak self] in
            var groups: [String: [Slim]] = [:]
            for article in slim {
                let key = Topic.folded(article.title)
                // Short headlines ("Quick Links", "Open Thread") recur
                // legitimately; only substantial ones dedupe.
                guard key.count >= 24 else { continue }
                groups[key, default: []].append(article)
            }
            var duplicates: Set<UUID> = []
            for (_, members) in groups where members.count > 1 {
                let sorted = members.sorted { $0.date < $1.date }
                guard let canonical = sorted.first else { continue }
                for member in sorted.dropFirst() where member.feedID != canonical.feedID {
                    duplicates.insert(member.id)
                }
            }
            let result = duplicates
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.duplicateScanInFlight = false
                guard generation == self.duplicateScanGeneration else {
                    self.scheduleDuplicateScan()
                    return
                }
                guard result != self.duplicateArticleIDs else { return }
                self.duplicateArticleIDs = result
                if self.hideDuplicateStories {
                    self.invalidateSortedArticlesCache()
                    self.ruleEffectsVersion += 1
                }
            }
        }
    }

    func articlesForTopic(_ id: UUID) -> [Article] {
        evaluateTopicMatchesIfNeeded()
        guard let ids = topicMatchIDs[id], !ids.isEmpty else { return [] }
        return allArticles().filter { ids.contains($0.id) }
    }

    /// Count of matching articles for a draft topic that isn't saved yet.
    /// Used by the editor's live preview. The scan runs on a background task
    /// over a snapshot — a 25k-article body scan on the main thread froze
    /// typing in the keywords field.
    func matchCount(for draft: Topic, bodyTexts: [UUID: String]? = nil) async -> Int {
        let articles = excludingDisabled(allArticles())
        // Body-scoped drafts need the stored story texts; headline-only ones
        // skip the fetch entirely. The editor passes a session snapshot so
        // its debounced recomputes don't re-read every stored body from disk
        // on each pause in typing.
        var texts: [UUID: String] = [:]
        if draft.matchScope == .headlineAndBody {
            if let bodyTexts {
                texts = bodyTexts
            } else {
                texts = await topicPreviewBodyTexts()
            }
        }
        let resolved = texts
        return await Task.detached(priority: .userInitiated) {
            articles.reduce(0) { draft.matches($1, body: resolved[$1.id]) ? $0 + 1 : $0 }
        }.value
    }

    /// Stored body texts for the topic editor's live preview, fetched once
    /// per sheet session — the corpus can't change while the user types.
    func topicPreviewBodyTexts() async -> [UUID: String] {
        let articles = excludingDisabled(allArticles())
        let ids = Set(articles.lazy.filter(\.hasContentText).map(\.id))
        var texts: [UUID: String] = ids.isEmpty ? [:] : await contentStore.contentTexts(for: ids)
        texts.merge(pendingContentSaves.compactMapValues(\.contentText)) { _, pending in pending }
        return texts
    }

    /// Keyword-scan whatever is out of date: articles not yet evaluated
    /// against the topics (new arrivals from refresh, OPML import, etc.) and
    /// topics marked dirty by an edit (rescanned over the whole library,
    /// without touching other topics' results). Small workloads run inline;
    /// large ones move to a parallel background scan, during which unaffected
    /// topics keep showing their current contents.
    private func evaluateTopicMatchesIfNeeded() {
        let matchers = matcherTopics
        guard !matchers.isEmpty else { return }

        let all = allArticles()
        var pendingArticles: [Article] = []
        for article in all where !topicEvaluatedArticleIDs.contains(article.id) {
            pendingArticles.append(article)
        }
        let dirtyTopics = matchers.filter { dirtyTopicIDs.contains($0.id) }
        guard !pendingArticles.isEmpty || !dirtyTopics.isEmpty else { return }

        let smallPending = pendingArticles.count <= Self.inlineTopicScanLimit
        let smallDirty = dirtyTopics.isEmpty || all.count <= Self.inlineTopicScanLimit
        // Story bodies live in the content store, so any evaluation whose
        // result could depend on stored text has to go through the async scan
        // (which fetches the bodies off-main). Inline handles only what it can
        // match with identical results from resident fields.
        let bodyScoped = matchers.contains { $0.matchScope == .headlineAndBody }
        let needsStoredBodies = bodyScoped
            && (pendingArticles.contains(where: \.hasContentText)
                || (!dirtyTopics.isEmpty && all.contains(where: \.hasContentText)))
        guard smallPending && smallDirty && !needsStoredBodies else {
            scheduleBackgroundTopicScan(pending: pendingArticles, dirtyTopics: dirtyTopics, library: all)
            return
        }

        let timer = logger.begin("evaluateTopicMatches")
        for article in pendingArticles {
            topicEvaluatedArticleIDs.insert(article.id)
            for topic in matchers where topic.matches(article, body: nil) {
                topicMatchIDs[topic.id, default: []].insert(article.id)
            }
        }
        for topic in dirtyTopics {
            var ids: Set<UUID> = []
            for article in all where topic.matches(article, body: nil) {
                ids.insert(article.id)
            }
            topicMatchIDs[topic.id] = ids
            dirtyTopicIDs.remove(topic.id)
        }
        timer.end()
        persistTopicMatches()
        rebuildRuleEffects()
    }

    /// Above this many article×topic scans, matching moves off the main
    /// thread. The old limit of 500 assumed tens of milliseconds inline;
    /// on device the ICU-backed whole-word matcher measured a 26ms median
    /// with a tail past two seconds (PERF evaluateTopicMatches), landing at
    /// the end of every refresh pass. 50 keeps the single-article cases
    /// (tests, one new story) synchronous and sends real batches to the
    /// existing parallel background scan.
    private static let inlineTopicScanLimit = 50

    private func scheduleBackgroundTopicScan(pending: [Article], dirtyTopics: [Topic], library: [Article]) {
        guard !topicScanInFlight else { return }
        topicScanInFlight = true
        let generation = topicScanGeneration
        let topicsSnapshot = matcherTopics
        let contentStore = self.contentStore
        // Payloads staged but not yet written must be visible to the scan too.
        let pendingBufferTexts = pendingContentSaves.compactMapValues(\.contentText)
        let timer = logger.begin("topicBackgroundScan")
        Task { [weak self] in
            // Stored story texts, fetched once for both scans — only when a
            // body-scoped topic can actually use them. Reads bypass the
            // content store's cache so a library-wide rescan doesn't evict
            // the reader's working set.
            var bodyTexts: [UUID: String] = [:]
            if topicsSnapshot.contains(where: { $0.matchScope == .headlineAndBody }) {
                // The library-wide fetch (one file read per stored body) is
                // only warranted when a dirty body-scoped topic must rescan
                // the whole corpus. The common per-refresh case — new
                // arrivals, no dirty topics — needs just the arrivals' texts;
                // the dirty scan over an empty topic list consumes nothing.
                let dirtyNeedsLibrary = dirtyTopics.contains { $0.matchScope == .headlineAndBody }
                var ids: Set<UUID> = dirtyNeedsLibrary
                    ? Set(library.lazy.filter(\.hasContentText).map(\.id))
                    : []
                for article in pending where article.hasContentText { ids.insert(article.id) }
                if !ids.isEmpty {
                    bodyTexts = await contentStore.contentTexts(for: ids)
                }
                bodyTexts.merge(pendingBufferTexts) { _, staged in staged }
            }
            let texts = bodyTexts
            // New arrivals check against every topic; dirty topics recheck the
            // whole library. Both fan out across cores.
            async let pendingResult = Self.parallelMatch(articles: pending, topics: topicsSnapshot, bodyTexts: texts)
            async let dirtyResult = Self.parallelMatch(articles: library, topics: dirtyTopics, bodyTexts: texts)
            let pendingMatches = await pendingResult
            let dirtyMatches = await dirtyResult

            guard let self else { return }
            self.topicScanInFlight = false
            // A topic was added/edited/removed mid-scan; these results are
            // stale. Re-kick evaluation against the current topics.
            guard generation == self.topicScanGeneration else {
                self.evaluateTopicMatchesIfNeeded()
                return
            }
            for (topicID, ids) in pendingMatches {
                self.topicMatchIDs[topicID, default: []].formUnion(ids)
            }
            self.topicEvaluatedArticleIDs.formUnion(pending.lazy.map { $0.id })
            // Dirty results replace wholesale (computed over the full library,
            // which includes the pending articles).
            for topic in dirtyTopics {
                self.topicMatchIDs[topic.id] = dirtyMatches[topic.id] ?? []
                self.dirtyTopicIDs.remove(topic.id)
            }
            timer.end()
            // Topic rows/badges/lists rendered mid-scan cached partial results.
            self.invalidateSortedArticlesCache()
            self.objectWillChange.send()
            self.rebuildRuleEffects()
            self.checkTopicNotifications()
            self.persistTopicMatches(afterMilliseconds: 0)
        }
    }

    /// Chunked keyword matching across CPU cores; pure function of its inputs.
    /// `bodyTexts` carries the stored story texts (keyed by article ID) for
    /// body-scoped matching, pre-fetched by the caller.
    private nonisolated static func parallelMatch(articles: [Article], topics: [Topic], bodyTexts: [UUID: String]) async -> [UUID: Set<UUID>] {
        guard !articles.isEmpty, !topics.isEmpty else { return [:] }
        let chunkCount = min(8, max(1, ProcessInfo.processInfo.activeProcessorCount - 1))
        let chunkSize = max(1, (articles.count + chunkCount - 1) / chunkCount)
        return await withTaskGroup(of: [UUID: Set<UUID>].self) { group in
            var start = 0
            while start < articles.count {
                let chunk = Array(articles[start..<min(start + chunkSize, articles.count)])
                group.addTask(priority: .userInitiated) {
                    var result: [UUID: Set<UUID>] = [:]
                    for article in chunk {
                        let body = bodyTexts[article.id]
                        for topic in topics where topic.matches(article, body: body) {
                            result[topic.id, default: []].insert(article.id)
                        }
                    }
                    return result
                }
                start += chunkSize
            }
            var merged: [UUID: Set<UUID>] = [:]
            for await partial in group {
                for (topicID, ids) in partial {
                    merged[topicID, default: []].formUnion(ids)
                }
            }
            return merged
        }
    }

    /// Restore the persisted match cache when it matches the current topics
    /// exactly; otherwise every topic starts dirty and rescans in background.
    /// The snapshot file grows with the library (a megabyte-plus at large
    /// corpora), so the read+decode runs detached and only the decoded sets
    /// are applied on the main actor.
    private func restoreTopicMatchCache() async {
        let matchers = matcherTopics
        guard !matchers.isEmpty else { return }
        let persistence = self.persistence
        let snapshot = await Task.detached(priority: .userInitiated) {
            persistence.loadTopicMatches()
        }.value
        if let snapshot, snapshot.fingerprint == topicsFingerprint {
            topicEvaluatedArticleIDs = Set(snapshot.evaluatedArticleIDs)
            let matcherIDs = Set(matchers.lazy.map { $0.id })
            for (topicID, ids) in snapshot.matchesByTopic where matcherIDs.contains(topicID) {
                topicMatchIDs[topicID] = Set(ids)
            }
            logger.log("Restored topic match cache evaluated=\(topicEvaluatedArticleIDs.count)")
            rebuildRuleEffects()
        } else {
            dirtyTopicIDs = Set(matchers.lazy.map { $0.id })
        }
    }

    /// Write the match cache to disk, debounced and pruned to live articles.
    private func persistTopicMatches(afterMilliseconds delay: UInt64 = 1_000) {
        pendingTopicMatchSaveTask?.cancel()
        pendingTopicMatchSaveTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay * 1_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            // Value snapshots of the inputs: the live-ID set and intersections
            // are O(corpus), so they run on the persistence queue. Enqueuing
            // here keeps writes in the order they were taken.
            let fingerprint = self.topicsFingerprint
            let evaluated = self.topicEvaluatedArticleIDs
            let matches = self.topicMatchIDs
            let articles = self.articlesByFeed
            let persistence = self.persistence
            self.persistenceQueue.async {
                persistence.saveTopicMatches(Self.prunedTopicMatches(
                    fingerprint: fingerprint, evaluated: evaluated,
                    matches: matches, articlesByFeed: articles
                ))
            }
        }
    }

    /// The persisted form of the match cache, without IDs of articles that no
    /// longer exist.
    nonisolated static func prunedTopicMatches(
        fingerprint: String,
        evaluated: Set<UUID>,
        matches: [UUID: Set<UUID>],
        articlesByFeed: [UUID: [Article]]
    ) -> TopicMatchSnapshot {
        var live = Set<UUID>(minimumCapacity: articlesByFeed.values.reduce(0) { $0 + $1.count })
        for articles in articlesByFeed.values {
            for article in articles { live.insert(article.id) }
        }
        return TopicMatchSnapshot(
            fingerprint: fingerprint,
            evaluatedArticleIDs: Array(evaluated.intersection(live)),
            matchesByTopic: matches.mapValues { Array($0.intersection(live)) }
        )
    }

    /// Post notifications for notify-enabled topics whose match set gained
    /// articles added this session that haven't been offered yet. Called once
    /// per completed refresh pass, so a whole refresh produces at most one
    /// grouped notification per topic.
    func checkTopicNotifications() {
        // Post-refresh bookkeeping rides along: this runs exactly once per
        // completed refresh pass, which is when new duplicates can appear,
        // per-feed banners are due, and fresh stories are worth downloading
        // for offline.
        scheduleDuplicateScan()
        // Feed banners run after the topic/rule loop (defer covers every
        // exit path, matcher-less included): a story matching both a
        // notified topic and a notify-enabled feed surfaces as the topic
        // banner — the richer destination — and the feed pass sees it
        // already claimed.
        evaluateTopicMatchesIfNeeded()
        guard !topicScanInFlight else { return }
        defer { checkFeedStoryNotifications() }
        OfflinePrefetcher.shared.kickoff(reason: "refresh")
        // Notify rules banner exactly like notify-enabled topics — same
        // freshness gates, same grouped banner, same CloudKit push to the
        // user's other devices.
        let notificationMatchers: [(topic: Topic, scopedFeedIDs: Set<UUID>?)] =
            topics.filter { $0.notificationsEnabled }.map { ($0, nil) }
            + filterRules.filter { $0.isEnabled && $0.action == .notify }.map {
                ($0.matcherTopic, scopeFeedIDs($0.scope))
            }
        guard !notificationMatchers.isEmpty else { return }

        // Shared across the topic loop: the feed-URL map was rebuilt from
        // every feed once per topic, and the corpus was re-filtered whole per
        // topic even though match sets are tiny. Walk the match IDs through
        // the article index instead.
        let publishedCutoff = Date().addingTimeInterval(-Self.maxNotifiablePublishedAge)
        let feedURLByID = Dictionary(uniqueKeysWithValues: feeds.filter(\.isEnabled).map { ($0.id, $0.feedURL) })
        for matcher in notificationMatchers {
            let topic = matcher.topic
            guard let allMatchIDs = topicMatchIDs[topic.id], !allMatchIDs.isEmpty else {
                logger.log("Topic notification check name=\(topic.name) matches=0")
                continue
            }
            let matchIDs: Set<UUID>
            if let scopedFeedIDs = matcher.scopedFeedIDs {
                matchIDs = Set(allMatchIDs.lazy.filter { id in
                    guard let article = self.article(for: id) else { return false }
                    return scopedFeedIDs.contains(article.feedID)
                })
            } else {
                matchIDs = allMatchIDs
            }
            guard !matchIDs.isEmpty else {
                logger.log("Topic notification check name=\(topic.name) matches=0 in scope")
                continue
            }
            // "New" = arrived while this app session was running (cached
            // articles reloaded at launch keep their original addedAt, so a
            // relaunch doesn't replay old stories) AND recently published —
            // arrival time alone lets a stale story a rotating feed just
            // re-served banner as breaking news. Feeds that omit publishedAt
            // fall back to arrival time, which the first check already bounds.
            // Already-read stories are skipped — no point announcing what the
            // user has seen.
            let fresh = matchIDs.compactMap { article(for: $0) }.filter { article in
                article.addedAt > sessionStartTime
                    && (article.publishedAt ?? article.addedAt) > publishedCutoff
                    && !article.isRead
                    // A muted story never banners, whatever else matches it.
                    && !mutedArticleIDs.contains(article.id)
                    && feedURLByID[article.feedID] != nil
            }
            logger.log("Topic notification check name=\(topic.name) matches=\(matchIDs.count) fresh=\(fresh.count)")
            guard !fresh.isEmpty else { continue }
            let newestFirst = fresh.sorted {
                ($0.publishedAt ?? $0.addedAt) > ($1.publishedAt ?? $1.addedAt)
            }
            deliverAlert(name: topic.name, ownerID: topic.id,
                articles: newestFirst, feedURLs: feedURLByID)
        }
    }

    /// Every matcher enters the same arbiter, including per-feed alerts.
    /// Choosing cloud mode is based on user intent, not current reachability:
    /// an outage must never switch to a competing local presentation path.
    private func deliverAlert(name: String, ownerID: UUID, isFeed: Bool = false,
                              articles: [Article], feedURLs: [UUID: URL]) {
        if let cloudSync, cloudSync.requiresCloudAlertCoordination {
            let stories = articles.compactMap { article -> CloudAlertStory? in
                guard let url = feedURLs[article.feedID] else { return nil }
                let aliases = NotificationStoryIdentity.refs(feedURL: url, article: article)
                guard let ref = aliases.first, !aliases.contains(where: { notificationManager.isAnnounced(ref: $0) }) else { return nil }
                return CloudAlertStory(ref: ref, aliases: aliases, title: article.title,
                    articleID: article.id, feedURL: url.absoluteString)
            }
            cloudSync.enqueueCloudAlert(ownerID: ownerID, name: name, isFeed: isFeed, stories: stories)
        } else {
            notificationManager.post(name: name, ownerID: ownerID, isFeed: isFeed,
                articles: articles, feedURLs: feedURLs)
        }
    }

    /// Re-match one article whose text just changed — reader text arriving
    /// after the initial fetch can flip a body match either way. The caller
    /// passes the text it just produced, since bodies live in the content
    /// store rather than on the model.
    private func reevaluateTopicMatches(for article: Article, bodyText: String?) {
        guard topicEvaluatedArticleIDs.contains(article.id) else { return }
        for topic in matcherTopics {
            if topic.matches(article, body: bodyText) {
                topicMatchIDs[topic.id, default: []].insert(article.id)
            } else {
                topicMatchIDs[topic.id]?.remove(article.id)
            }
        }
        rebuildRuleEffects()
    }

    // MARK: - Keyboard Navigation Helpers

    /// Returns a flat ordered list of sidebar items matching the visual sidebar order
    /// The exact, top-to-bottom list of selectable sidebar rows — the same order,
    /// filtering, and collapse behavior that `FeedListView` renders. Keyboard
    /// navigation walks this so arrows move row-by-row down what's actually on
    /// screen instead of a separate hardcoded alphabetical order. Feeds inside a
    /// collapsed category/list are intentionally omitted (they aren't visible).
    func orderedSidebarItems(settings: SettingsStore, radioEnabled: Bool, hasRadioFavorites: Bool, hasUserStations: Bool) -> [SidebarSelection] {
        var items: [SidebarSelection] = []

        // Smart lists — always visible, fixed order.
        items.append(.list(FeedStore.allFeedsID))
        items.append(.list(FeedStore.unreadID))
        items.append(.list(FeedStore.favoritesID))

        // Topics — pinned keyword searches. The rows disappear while the
        // Topics header is collapsed, so keyboard navigation must skip them.
        if !settings.topicsSectionCollapsed {
            for topic in topics {
                items.append(.topic(topic.id))
            }
        }

        let filterUnread = settings.sidebarFilterUnreadOnly

        // Walk one grouped-feeds dictionary in the exact order the sidebar
        // renders it. Runs once against the global grouping when only the
        // local account exists, or once per account section otherwise —
        // `accountID` is non-nil only in the latter case, where custom sort
        // uses that account's own arrangement.
        func appendSections(grouped: [String: [Feed]], accountID: UUID? = nil) {
            func categoryUnread(_ category: String) -> Int {
                // Same rule as the sidebar's folder badge: disabled feeds
                // don't count, so a folder the filter hides isn't navigable.
                (grouped[category] ?? []).reduce(0) { $1.isEnabled ? $0 + feedBadgeCount(for: $1.id, mode: .unread) : $0 }
            }
            let visibleCategories: [String] = grouped.keys.filter { category in
                if !filterUnread { return true }
                return categoryUnread(category) > 0
            }

            // Mirror FeedListView.visibleFeeds(in:).
            func visibleFeeds(inCategory category: String) -> [Feed] {
                var fs = grouped[category] ?? []
                if filterUnread { fs = fs.filter { feedBadgeCount(for: $0.id, mode: .unread) > 0 } }
                switch settings.sidebarSortMode {
                case .byUnreadCount:
                    return fs.sorted { a, b in
                        let ac = feedBadgeCount(for: a.id, mode: .unread)
                        let bc = feedBadgeCount(for: b.id, mode: .unread)
                        if ac != bc { return ac > bc }
                        return a.name < b.name
                    }
                case .alphabetical:
                    return fs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                case .custom:
                    let acct = (accountID ?? Account.localAccountID).uuidString
                    return CategorySorting.applyCustomIDOrder(
                        order: settings.feedOrder(accountID: acct, category: category),
                        to: fs.sorted { $0.name < $1.name }
                    ) { $0.id.uuidString }
                }
            }

            // A category header is selectable; its feeds follow only when expanded.
            // Scoped by account so the same name in several sections stays
            // distinct — duplicate values would break firstIndex-based stepping.
            func appendCategory(_ category: String) {
                items.append(.category(category, accountID: accountID))
                if !settings.collapsedCategories.contains(category) {
                    for feed in visibleFeeds(inCategory: category) { items.append(.feed(feed.id)) }
                }
            }

            switch settings.sidebarSortMode {
            case .custom:
                if let accountID {
                    let ordered = CategorySorting.applyCustom(
                        order: settings.categoryOrder(forAccount: accountID.uuidString),
                        to: visibleCategories
                    )
                    for category in ordered { appendCategory(category) }
                } else {
                    let defaultItems = CategorySorting.applyCustom(order: settings.customCategoryOrder, to: visibleCategories)
                        .map { SidebarCustomOrderItem.category($0) }
                    let ordered = CategorySorting.applyCustomSidebarOrder(
                        order: settings.customSidebarItemOrder,
                        to: defaultItems
                    )
                    for item in ordered where item.kind == .category && visibleCategories.contains(item.value) {
                        appendCategory(item.value)
                    }
                }
            case .alphabetical:
                for category in visibleCategories.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                    appendCategory(category)
                }
            case .byUnreadCount:
                let sortedCats = visibleCategories.sorted { c1, c2 in
                    let a = categoryUnread(c1)
                    let b = categoryUnread(c2)
                    if a != b { return a > b }
                    return c1 < c2
                }
                for category in sortedCats { appendCategory(category) }
            }
        }

        if accountsStore.hasServiceAccounts {
            // Account sections (local first, then service accounts), matching
            // FeedListView's account-sectioned layout. The header row itself
            // is navigable — a collapsed account would otherwise be skipped
            // wholesale, unreachable by keyboard; its contents follow only
            // when expanded, mirroring how collapsed categories behave.
            let orderedAccounts = CategorySorting.applyCustomIDOrder(
                order: settings.customAccountOrder,
                to: accountsStore.allAccounts
            ) { $0.id.uuidString }
            for account in orderedAccounts {
                items.append(.account(account.id))
                if !settings.collapsedAccountIDs.contains(account.id.uuidString) {
                    appendSections(grouped: feedsByCategory(forAccount: account.id), accountID: account.id)
                }
            }
        } else {
            appendSections(grouped: feedsByCategory())
        }

        // Radio section — mirrors the rows FeedListView shows when each is non-empty.
        if radioEnabled {
            items.append(.radioBrowse)
            if hasRadioFavorites { items.append(.radioFavorites) }
            if hasUserStations { items.append(.radioUserStations) }
        }

        return items
    }

    /// Navigate to prev/next sidebar item, stepping through the exact visible rows.
    func navigateSidebar(direction: Int, settings: SettingsStore, radioEnabled: Bool, hasRadioFavorites: Bool, hasUserStations: Bool) {
        let items = orderedSidebarItems(
            settings: settings,
            radioEnabled: radioEnabled,
            hasRadioFavorites: hasRadioFavorites,
            hasUserStations: hasUserStations
        )
        guard !items.isEmpty else { return }
        // If the current selection isn't in the visible list (e.g. a feed whose
        // category was just collapsed), fall back to a sensible anchor so the next
        // press still moves predictably: top when going down, bottom when going up.
        let currentIndex = items.firstIndex(of: selectedSidebarItem ?? .list(FeedStore.allFeedsID))
            ?? (direction > 0 ? -1 : items.count)
        let newIndex = max(0, min(items.count - 1, currentIndex + direction))
        selectedSidebarItem = items[newIndex]
        uiState.selectedArticleID = nil
    }

    /// Navigate to prev/next article in current list
    func navigateArticle(direction: Int) {
        let articles = filteredSortedArticles()
        guard !articles.isEmpty else { return }
        let newIndex: Int
        if let currentID = uiState.selectedArticleID,
           let currentIndex = articles.firstIndex(where: { $0.id == currentID }) {
            newIndex = max(0, min(articles.count - 1, currentIndex + direction))
        } else {
            // No selection: pick first or last depending on direction.
            newIndex = direction > 0 ? 0 : articles.count - 1
        }
        uiState.selectedArticleID = articles[newIndex].id

        // Keep the story the user is heading toward on screen: reveal the
        // neighbor one step past the new selection (or the selection itself at
        // the list edge) so the highlighted row is never clipped and there's
        // always a next story in view. The list reveals it with a minimal
        // scroll, so this is a no-op when the neighbor is already visible.
        // Keyboard-only — the request rides a dedicated signal the list
        // scrolls on, which a mouse click never posts.
        let step = direction >= 0 ? 1 : -1
        let neighborIndex = newIndex + step
        let revealIndex = (neighborIndex >= 0 && neighborIndex < articles.count) ? neighborIndex : newIndex
        uiState.requestArticleNavScroll(revealID: articles[revealIndex].id)
    }

    /// Articles filtered by search text, matching what ContentListView shows
    func filteredSortedArticles() -> [Article] {
        let base = sortedArticles(for: selectedSidebarItem)
        if uiState.searchText.isEmpty { return base }
        let query = uiState.searchText.lowercased()
        return base.filter {
            $0.title.lowercased().contains(query)
            || ($0.summary?.lowercased().contains(query) ?? false)
            || ($0.author?.lowercased().contains(query) ?? false)
        }
    }

    /// Open current article's link in the default browser
    func openCurrentArticleInBrowser() {
        guard let article = article(for: uiState.selectedArticleID),
              let url = article.link else { return }
        #if canImport(AppKit)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    /// Toggle star on the currently selected article
    func toggleStarCurrentArticle() {
        guard let article = article(for: uiState.selectedArticleID) else { return }
        toggleStar(article)
    }

    /// Toggle read/unread on the currently selected article
    func toggleReadCurrentArticle() {
        guard let article = article(for: uiState.selectedArticleID) else { return }
        markRead(article, isRead: !article.isRead)
    }

    func allArticles() -> [Article] {
        articlesByFeed.values.flatMap { $0 }
    }

    /// Content below this length is worth trying to expand. Length alone
    /// cannot distinguish a teaser from a complete brief, so exhausting
    /// extraction does not discard an otherwise readable short story.
    /// PRD §2.5c.
    static let thinContentThreshold = 1200
    private var fullExtractionAttempted: Set<UUID> = []
    /// One pipeline run per article, shared by every caller. The offline
    /// prefetcher and the open reader used to race: the reader found the
    /// article "in flight", returned at once, and sat on the teaser until the
    /// background pass finished (without ever re-reading it).
    private var fullExtractionJobs: [UUID: FullExtractionJob] = [:]
    /// Why the last pipeline run for an article ended short, for the reader's
    /// terminal state. Cleared by a successful run or an explicit retry.
    private(set) var fullExtractionOutcomes: [UUID: FullExtractionOutcome] = [:]

    @MainActor
    private final class FullExtractionJob {
        let priority: HydratedPageLoader.LoadPriority
        var task: Task<Void, Never>?
        var waiters = 0

        init(priority: HydratedPageLoader.LoadPriority) {
            self.priority = priority
        }

        var isCancelled: Bool { task?.isCancelled ?? false }

        /// The last interested caller backing out cancels the work; anyone
        /// still waiting keeps it alive.
        func leave(cancelled: Bool) {
            waiters -= 1
            if cancelled, waiters <= 0 { task?.cancel() }
        }
    }

    private func join(_ job: FullExtractionJob) async {
        job.waiters += 1
        let task = job.task
        await withTaskCancellationHandler {
            await task?.value
        } onCancel: {
            Task { @MainActor in job.leave(cancelled: true) }
        }
        if !Task.isCancelled { job.leave(cancelled: false) }
    }

    func fullExtractionOutcome(for articleID: UUID) -> FullExtractionOutcome? {
        fullExtractionOutcomes[articleID]
    }

    /// "Try again" from the reader: forget the session memo and the
    /// persisted exhausted mark so the next `ensureFullContent` runs every
    /// tier at interactive priority.
    func resetFullExtraction(for articleID: UUID) {
        fullExtractionAttempted.remove(articleID)
        fullExtractionOutcomes[articleID] = nil
        _ = article(for: articleID)
        guard let location = articleLocationIndex[articleID],
              var list = articlesByFeed[location.feedID],
              list.indices.contains(location.index),
              list[location.index].fullExtractionExhausted == true else { return }
        list[location.index].fullExtractionExhausted = false
        list[location.index].forceWebView = false
        commitPointMutation(list[location.index], in: list, at: location.index)
        schedulePersistArticles(feedIDs: [location.feedID])
    }

    private static func isOfflineError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    /// The open reader's escalation path. `ensureContent` treats any stored
    /// text as final — including a feed's one-paragraph inline teaser, which
    /// is exactly what most partial feeds ship. This runs the remaining
    /// tiers for thin results: fetch and extract the article page even
    /// though inline content exists, and when the static page is thin too
    /// (JavaScript-rendered sites), load it in the offscreen web engine and
    /// extract from the hydrated DOM.
    func ensureFullContent(
        for articleID: UUID,
        hydrationPriority: HydratedPageLoader.LoadPriority = .interactive
    ) async {
        guard let candidate = article(for: articleID), allowsPageExtraction(for: candidate) else {
            await ensureContent(for: articleID)
            return
        }
        // Check the persisted terminal state before even repeating the quick
        // static fetch. This makes known paywalls/bot walls switch to their
        // publisher page immediately on a later open.
        if let known = article(for: articleID), known.fullExtractionExhausted == true {
            let text = (await articleContent(for: articleID))?.contentText ?? ""
            if text.count < 80 { enablePublisherFallback(for: known) }
            return
        }
        await ensureContent(for: articleID)
        guard !Task.isCancelled else { return }
        guard let article = article(for: articleID),
              let link = article.link,
              article.youTubeVideoID == nil,
              !article.isRedditArticle,
              !article.isPolymarketArticle,
              !isLikelyMediaURL(link) else { return }
        let current = (await articleContent(for: articleID))?.contentText ?? ""
        guard current.count < Self.thinContentThreshold else { return }
        // `fullExtractionExhausted` is the persisted twin of the session memo
        // below: a pass that completed against a reachable page and still
        // came back thin (paywall, teaser-only page) marks the article so a
        // cold launch doesn't re-run both tiers on every open.
        if article.fullExtractionExhausted == true {
            if current.count < 80 { enablePublisherFallback(for: article) }
            return
        }
        guard !fullExtractionAttempted.contains(articleID) else { return }
        if let running = fullExtractionJobs[articleID], !running.isCancelled {
            if running.priority == .background, hydrationPriority == .interactive {
                // The user opened a story the prefetcher is working on:
                // restart it at interactive priority rather than wait
                // behind background scheduling.
                running.task?.cancel()
            } else {
                await join(running)
                return
            }
        }
        let job = FullExtractionJob(priority: hydrationPriority)
        job.task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performFullExtraction(
                articleID: articleID, article: article, link: link,
                current: current, hydrationPriority: hydrationPriority
            )
            if self.fullExtractionJobs[articleID] === job {
                self.fullExtractionJobs[articleID] = nil
            }
        }
        fullExtractionJobs[articleID] = job
        await join(job)
    }

    private func performFullExtraction(
        articleID: UUID,
        article: Article,
        link: URL,
        current: String,
        hydrationPriority: HydratedPageLoader.LoadPriority
    ) async {
        // The attempted memo is only written after the pipeline actually ran
        // to completion. It used to be set up front, so backing out of the
        // reader (SwiftUI cancels the awaiting `.task`) mid-escalation left
        // the article marked attempted with nothing extracted — reopening
        // returned the same teaser for the rest of the session.
        var reachedPage = false
        // A failed static download is not itself a completed tier, but the
        // hydrated pass can still be the first reachable page. When static
        // extraction does run, its explicit result replaces this default.
        var staticPassCompleted = true
        var completedPass = false
        defer {
            if completedPass, reachedPage, !Task.isCancelled { fullExtractionAttempted.insert(articleID) }
        }
        fullExtractionOutcomes[articleID] = nil

        // Tier 2, Readability edition: parse the statically fetched page
        // with the same family of algorithm Safari Reader uses. The inline
        // teaser blocked the normal extraction path; this ignores it.
        var bestCount = current.count
        // Proof the site was reachable this pass. Only then may a thin
        // result earn the persistent exhausted memo — an offline pass must
        // stay retryable on the next launch.
        var document: FetchedDocument?
        do {
            document = try await documentLoader.document(for: link)
        } catch {
            if Self.isOfflineError(error) {
                // No network: the hydrated pass would only spin up WebKit to
                // fail the same way. Stay retryable.
                if !Task.isCancelled { fullExtractionOutcomes[articleID] = .offline }
                logger.log("Full extraction skipped offline url=\(link.absoluteString)")
                return
            }
        }
        if let document {
            reachedPage = true
            guard !Task.isCancelled else { return }
            if document.mimeType.map(isLikelyHTML(mimeType:)) ?? true {
                let staticResult = await HydratedPageLoader.shared.extractArticleDetailed(
                    html: document.text,
                    baseURL: document.responseURL ?? link,
                    priority: hydrationPriority
                )
                staticPassCompleted = staticResult.status == .completed
                if let parsed = staticResult.article {
                    // The regex-heavy cleanup runs over the full body text;
                    // keep it off the main actor like the tier-1 path already does.
                    let text = await Task.detached(priority: .userInitiated) {
                        ReaderCleaner.clean(parsed.paragraphText)
                    }.value
                    if text.count > bestCount {
                        bestCount = text.count
                        updateArticle(articleID: articleID, contentText: text,
                                      imageURL: article.imageURL,
                                      readerHTML: parsed.contentHTML, forceWebView: false)
                        logger.log("Readability static ok url=\(link.absoluteString) chars=\(text.count)")
                    }
                }
            }
        }
        guard !Task.isCancelled else { return }
        if bestCount >= Self.thinContentThreshold {
            completedPass = staticPassCompleted
            return
        }

        // Tier 2.5: the full Safari Reader equivalent — live hydrated load,
        // scripts run, then Readability on what actually rendered.
        let hydratedResult = await HydratedPageLoader.shared.extractArticleDetailed(
            url: link,
            priority: hydrationPriority
        )
        completedPass = staticPassCompleted && hydratedResult.status == .completed
        guard let parsed = hydratedResult.article else {
            logger.log("Readability hydrated failed url=\(link.absoluteString) status=\(hydratedResult.status) staticCompleted=\(staticPassCompleted) best=\(bestCount)")
            guard !Task.isCancelled else { return }
            if completedPass, reachedPage {
                markFullExtractionExhausted(articleID, needsPublisher: bestCount < 80)
                fullExtractionOutcomes[articleID] = .summaryOnly
            } else if hydratedResult.status != .cancelled {
                fullExtractionOutcomes[articleID] = reachedPage ? .summaryOnly : .unreachable
            }
            return
        }
        let text = await Task.detached(priority: .userInitiated) {
            ReaderCleaner.clean(parsed.paragraphText)
        }.value
        guard !Task.isCancelled else { return }
        if text.count > bestCount {
            bestCount = text.count
            updateArticle(articleID: articleID, contentText: text,
                          imageURL: article.imageURL,
                          readerHTML: parsed.contentHTML, forceWebView: false)
            logger.log("Readability hydrated ok url=\(link.absoluteString) chars=\(text.count)")
        }
        // A hydrated parse landing at all proves reachability.
        reachedPage = true
        if completedPass, bestCount < Self.thinContentThreshold, !Task.isCancelled {
            markFullExtractionExhausted(articleID, needsPublisher: bestCount < 80)
            fullExtractionOutcomes[articleID] = .summaryOnly
        }
    }

    /// Persisted counterpart of the `fullExtractionAttempted` session memo.
    /// Set only after both escalation tiers completed against a reachable
    /// page and the story is still thin, so reopening a paywalled article on
    /// a later launch skips the static fetch and the offscreen WKWebView
    /// load entirely.
    private func markFullExtractionExhausted(_ articleID: UUID, needsPublisher: Bool) {
        _ = article(for: articleID)
        guard let location = articleLocationIndex[articleID],
              var list = articlesByFeed[location.feedID],
              list.indices.contains(location.index),
              list[location.index].fullExtractionExhausted != true
                || list[location.index].forceWebView != needsPublisher else { return }
        list[location.index].fullExtractionExhausted = true
        list[location.index].forceWebView = needsPublisher
        commitPointMutation(list[location.index], in: list, at: location.index)
        schedulePersistArticles(feedIDs: [location.feedID])
        logger.log("Full extraction exhausted article=\(articleID.uuidString)")
    }

    private func enablePublisherFallback(for article: Article) {
        guard article.forceWebView != true else { return }
        updateArticle(
            articleID: article.id,
            contentText: nil,
            imageURL: article.imageURL,
            readerHTML: nil,
            forceWebView: true
        )
        logger.log("Reader using publisher fallback url=\(article.link?.absoluteString ?? "missing")")
    }

    /// Explicitly saved links still fetch their page; ordinary feeds can remain feed-only.
    private func allowsPageExtraction(for article: Article) -> Bool {
        automaticFullArticles()
            || feed(withID: article.feedID)?.sourceKind == .savedLinks
    }

    func ensureContent(for articleID: UUID) async {
        guard let article = article(for: articleID) else { return }
        if article.hasContentText {
            // The flag is only trustworthy if the store can actually serve
            // the payload. A kill between the article-shard flush and the
            // content flush (or a corrupt file) leaves flag-true with no
            // file behind it; without this repair the reader dead-ends on
            // the feed summary forever, since nothing else re-extracts.
            if (await articleContent(for: articleID))?.contentText?.isEmpty == false {
                if isSavedLinkPlaceholderTitle(article),
                   savedLinkTitleRepairAttemptedIDs.insert(articleID).inserted {
                    await repairCachedSavedLinkTitle(for: article)
                }
                return
            }
            clearContentTextFlag(for: articleID)
            guard self.article(for: articleID) != nil else { return }
        }
        await startContentLoad(for: articleID).value
    }

    /// Single registration point for a content load. Coalesces onto any
    /// in-flight task for the same article and removes its own
    /// `contentLoadTasks` entry on completion, so no caller can strand an
    /// entry that would block future loads. The article is re-fetched at run
    /// time: a load that raced with an extraction that already landed text
    /// becomes a no-op instead of a duplicate download.
    @discardableResult
    private func startContentLoad(for articleID: UUID, priority: TaskPriority? = nil) -> Task<Void, Never> {
        if let existing = contentLoadTasks[articleID] { return existing }
        // Prewarm loads parse at utility so their SwiftSoup work rides the
        // efficiency cores: at userInitiated, two or three concurrent parses
        // between swipe gestures starved the main thread — the watchdog tied
        // a ~600ms hang to every extraction burst mid-scroll. The explicit
        // reader-open path keeps userInitiated (the user is waiting on it).
        let parsePriority: TaskPriority = priority == .utility ? .utility : .userInitiated
        let task = Task(priority: priority) { [weak self] in
            guard let self else { return }
            defer { self.contentLoadTasks[articleID] = nil }
            guard let article = self.article(for: articleID), !article.hasContentText else { return }
            await self.loadContent(for: article, parsePriority: parsePriority)
        }
        contentLoadTasks[articleID] = task
        return task
    }

    /// Repair path for a persisted `hasContentText` whose payload the content
    /// store can no longer serve: drop the flag so extraction runs again.
    private func clearContentTextFlag(for articleID: UUID) {
        _ = article(for: articleID)
        guard let location = articleLocationIndex[articleID],
              var list = articlesByFeed[location.feedID],
              list.indices.contains(location.index) else { return }
        list[location.index].hasContentText = false
        commitPointMutation(list[location.index], in: list, at: location.index)
        schedulePersistArticles(feedIDs: [location.feedID])
        logger.log("Cleared unreadable content flag article=\(articleID.uuidString)")
    }

    /// Starts the same coalesced path at utility priority without making a view
    /// wait. Used by visible cards and hover prewarming. Articles that already
    /// failed extraction this session are skipped — retrying them from a hover
    /// re-downloads the same page for the same empty result.
    ///
    /// Prewarms are queued behind a small concurrency gate rather than started
    /// directly: list rows fire this from `onAppear`, and a flick through a
    /// long list used to launch one full page download + SwiftSoup parse per
    /// row with no cap — saturating the cooperative pool (each parse blocks a
    /// pool thread on the large-stack worker) and starving the extraction the
    /// user actually tapped for. The queue drains newest-first so the rows
    /// currently on screen win over ones long since scrolled past.
    func prewarmContent(for articleID: UUID) {
        guard article(for: articleID)?.hasContentText == false,
              !contentLoadFailedIDs.contains(articleID),
              contentLoadTasks[articleID] == nil,
              !prewarmInFlight.contains(articleID) else { return }
        prewarmQueue.removeAll { $0 == articleID }
        prewarmQueue.append(articleID)
        // A scroll session can outrun the drain by hundreds of rows; anything
        // that far off screen is stale intent, not demand.
        if prewarmQueue.count > Self.maxQueuedPrewarms {
            prewarmQueue.removeFirst(prewarmQueue.count - Self.maxQueuedPrewarms)
        }
        drainPrewarmQueue()
    }

    /// Touch-down warm-up for a row the user is about to open: starts the
    /// article page download while the push animation runs, so the reader's
    /// full-story pass finds it in the document cache. Only for stories
    /// whose stored text is a teaser; a network fetch, no parse.
    func warmArticlePage(for articleID: UUID) {
        guard let article = article(for: articleID),
              article.fullExtractionExhausted != true,
              article.forceWebView != true,
              !fullExtractionAttempted.contains(articleID),
              article.youTubeVideoID == nil,
              !article.isRedditArticle,
              !article.isPolymarketArticle,
              let link = article.link,
              allowsPageExtraction(for: article) else { return }
        let loader = documentLoader
        Task(priority: .userInitiated) {
            _ = try? await loader.document(for: link, priority: .userInitiated)
        }
    }

    /// Withdraws a queued prewarm when its row scrolls off screen. In-flight
    /// loads are left to finish — the network cost is already sunk and the
    /// result is still worth caching.
    func cancelPrewarm(for articleID: UUID) {
        prewarmQueue.removeAll { $0 == articleID }
    }

    /// Two, not three: prewarm parses contend with the main thread for
    /// P-cores, and the watchdog tied ~600ms scroll-time hangs to every
    /// extraction burst between swipe gestures.
    private static let maxConcurrentPrewarms = 2
    private static let maxQueuedPrewarms = 48
    private var prewarmQueue: [UUID] = []
    private var prewarmInFlight: Set<UUID> = []

    /// True while a finger is on a scrolling list (or it's still
    /// decelerating). The iOS lists drive this from `onScrollPhaseChange`;
    /// macOS never sets it. While active, two publish sources hold so the
    /// main thread belongs to the scroll: the periodic refresh flush (each
    /// one invalidates the sorted caches and re-diffs the on-screen List)
    /// and new prewarm starts (each completion commits a point mutation,
    /// and the downloads+parses contend for the phone's few cores). Both
    /// catch up the moment the scroll settles.
    private(set) var scrollInteractionActive = false
    /// Timed variant of the same gate, for moments the scroll phase can't
    /// see: navigation push/pop transitions, tab crossfades. Always
    /// self-releasing, so a missed event can never wedge the pipeline.
    private var uiHoldActive = false
    private var uiHoldReleaseTask: Task<Void, Never>?

    private var backgroundWorkHeld: Bool { scrollInteractionActive || uiHoldActive }

    func setScrollInteractionActive(_ active: Bool) {
        guard scrollInteractionActive != active else { return }
        scrollInteractionActive = active
        if !backgroundWorkHeld { catchUpHeldBackgroundWork() }
    }

    /// Hold flushes and prewarm starts through a UI transition, then catch
    /// up. Re-entrant: a new hold extends the release.
    func holdBackgroundWork(forMilliseconds ms: Int = 700) {
        uiHoldActive = true
        uiHoldReleaseTask?.cancel()
        uiHoldReleaseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            self.uiHoldActive = false
            if !self.backgroundWorkHeld { self.catchUpHeldBackgroundWork() }
        }
    }

    private func catchUpHeldBackgroundWork() {
        if !refreshArticleBuffer.isEmpty || !refreshFeedBuffer.isEmpty {
            flushRefreshBatch()
        }
        flushContentMutations()
        drainHeldMarkReads()
        drainPrewarmQueue()
    }

    private func drainPrewarmQueue() {
        while !backgroundWorkHeld,
              prewarmInFlight.count < Self.maxConcurrentPrewarms, !prewarmQueue.isEmpty {
            let next = prewarmQueue.removeLast()
            guard article(for: next)?.hasContentText == false,
                  !contentLoadFailedIDs.contains(next),
                  contentLoadTasks[next] == nil else { continue }
            prewarmInFlight.insert(next)
            let load = startContentLoad(for: next, priority: .utility)
            Task { [weak self] in
                await load.value
                guard let self else { return }
                self.prewarmInFlight.remove(next)
                self.drainPrewarmQueue()
            }
        }
    }

    private func loadContent(for article: Article, parsePriority: TaskPriority = .userInitiated) async {
        let articleID = article.id
        if article.hasContentHTML,
           let html = (await articleContent(for: articleID))?.contentHTML, !html.isEmpty {
            // Feed-inline body: strip it to text without touching the network.
            // A flag with no readable file behind it (corrupt/missing) falls
            // through to page extraction below instead of dead-ending.
            let cleaned = await Task.detached(priority: parsePriority) {
                ReaderCleaner.clean(html.strippingHTML())
            }.value
            // Some feeds ship contentHTML that strips to nothing (pure markup,
            // tracking pixels). `updateArticle` won't store an empty string, so
            // without the memo every prewarm re-runs the same cleanup for the
            // same empty result.
            recordContentLoadOutcome(for: articleID, producedText: !cleaned.isEmpty)
            updateArticle(articleID: articleID, contentText: cleaned, imageURL: article.imageURL)
            return
        }
        guard allowsPageExtraction(for: article) else { return }
        guard let link = article.link else {
            // Nothing to fetch and nothing inline: no retry can ever succeed.
            contentLoadFailedIDs.insert(articleID)
            return
        }

        // Skip reader extraction for known media/image URLs. contentText stays
        // nil for these forever, so memoize to keep prewarm from re-running
        // the check (and re-creating a task) on every hover.
        if isLikelyMediaURL(link) {
            contentLoadFailedIDs.insert(articleID)
            updateArticle(articleID: articleID, contentText: nil, imageURL: article.imageURL, readerHTML: nil, forceWebView: true)
            logger.log("Reader extraction skipped media url=\(link.absoluteString)")
            return
        }

        do {
            let document = try await documentLoader.document(for: link)
            if let mimeType = document.mimeType, !isLikelyHTML(mimeType: mimeType) {
                contentLoadFailedIDs.insert(articleID)
                updateArticle(articleID: articleID, contentText: nil, imageURL: article.imageURL, readerHTML: nil, forceWebView: true)
                logger.log("Reader extraction skipped non-html url=\(link.absoluteString) mime=\(mimeType)")
                return
            }
            let extractor = self.extractor
            let readerContent = try await Task.detached(priority: parsePriority) {
                try extractor.extract(from: document.text, baseURL: document.responseURL ?? link)
            }.value
            recordContentLoadOutcome(for: articleID, producedText: !readerContent.text.isEmpty)
            // Keep the feed's own hero when it has one: swapping to the
            // extracted og:image mid-read re-downloaded a second image and
            // reflowed the open reader under the user's thumb. Extraction
            // still fills the slot for articles that arrived artless.
            updateArticle(articleID: articleID, contentText: readerContent.text, imageURL: article.imageURL ?? readerContent.leadImageURL, readerHTML: readerContent.contentHTML, forceWebView: false)
            repairDisplayTitle(articleID: articleID, extractedTitle: readerContent.title)
            logger.log("Reader extraction ok url=\(link.absoluteString)")
        } catch {
            // Cancelled loads aren't failures — the page was never evaluated,
            // so don't burn the article's retry on them.
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            if !cancelled {
                contentLoadFailedIDs.insert(articleID)
            }
            logger.error("Reader extraction error url=\(link.absoluteString)")
            return
        }
    }

    /// Update the failure memo after an extraction attempt: an empty result
    /// blocks future prewarms, a real one clears any earlier failure (an
    /// explicit open can succeed where a prewarm failed, e.g. after a
    /// transient network error).
    private func recordContentLoadOutcome(for articleID: UUID, producedText: Bool) {
        if producedText {
            contentLoadFailedIDs.remove(articleID)
        } else {
            contentLoadFailedIDs.insert(articleID)
        }
    }

    func updateArticle(articleID: UUID, contentText: String?, imageURL: URL?, readerHTML: String? = nil, forceWebView: Bool? = nil) {
        // Coalesced commit: the flag flip is staged (and immediately visible
        // through `article(for:)`'s overlay), payloads go to the content
        // store in the same turn, but the corpus write — and its
        // objectWillChange, which re-diffs every kept-alive surface — lands
        // on the flush tick. Prewarm completions cluster at 1–3/second while
        // browsing; committing each one individually was a steady stream of
        // whole-app re-renders under the user's thumb.
        guard let current = article(for: articleID) else { return }
        var updated = current
        var stagedContent = ArticleContent()
        if let contentText = contentText, !contentText.isEmpty {
            updated.hasContentText = true
            stagedContent.contentText = contentText
        }
        if let imageURL = imageURL {
            updated.imageURL = imageURL
        }
        if let readerHTML = readerHTML, !readerHTML.isEmpty {
            updated.hasReaderHTML = true
            stagedContent.readerHTML = readerHTML
        }
        if let forceWebView = forceWebView {
            updated.forceWebView = forceWebView
        }
        if !stagedContent.isEmpty {
            stageContentSaves([articleID: stagedContent])
            ArticleContentSignal.shared.contentDidChange(articleID)
        }
        // The callers that pass nil text are the no-body paths (media,
        // non-HTML pages), where the article never had stored text either.
        // Keep any earlier staged text for the flush-time topic re-scan.
        let bodyText = contentText ?? pendingContentMutations[articleID]?.bodyText
        pendingContentMutations[articleID] = PendingContentMutation(article: updated, bodyText: bodyText)
        scheduleContentMutationFlush()
    }

    private func scheduleContentMutationFlush() {
        guard contentMutationFlushTask == nil else { return }
        contentMutationFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: FeedStore.contentMutationFlushDelayMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            self.contentMutationFlushTask = nil
            // Held through scrolls and transitions like the refresh flush;
            // the gate's catch-up handler flushes the backlog.
            if !self.backgroundWorkHeld {
                self.flushContentMutations()
            }
        }
    }

    /// Commit every staged content mutation in one corpus write — one
    /// publish for the batch, cached lists patched in place, article index
    /// kept clean. Only the content-owned fields are applied onto the
    /// *current* list values, so a mark-read or star that landed between
    /// staging and flush always wins.
    func flushContentMutations() {
        guard !pendingContentMutations.isEmpty else { return }
        let staged = pendingContentMutations
        pendingContentMutations.removeAll()
        var newLists: [UUID: [Article]] = [:]
        var flushed: [Article] = []
        var bodyTexts: [UUID: String] = [:]
        for (feedID, entries) in Dictionary(grouping: staged, by: { $0.value.article.feedID }) {
            var list = articlesByFeed[feedID] ?? []
            var changed = false
            for entry in entries {
                // Articles pruned or purged since staging just drop out.
                guard let index = list.firstIndex(where: { $0.id == entry.key }) else { continue }
                Self.applyContentPointFields(from: entry.value.article, to: &list[index])
                flushed.append(list[index])
                if let text = entry.value.bodyText { bodyTexts[entry.key] = text }
                changed = true
            }
            if changed { newLists[feedID] = list }
        }
        guard !flushed.isEmpty else { return }
        var all = articlesByFeed
        for (feedID, list) in newLists { all[feedID] = list }
        pendingBulkContentFlush = flushed
        articlesByFeed = all
        // A pending refresh flush replaces lists wholesale from its buffer;
        // without this patch the next tick would revert the flags.
        patchRefreshBuffer(with: flushed)
        scheduleTopicRematch(for: flushed, bodyTexts: bodyTexts)
        schedulePersistArticles(feedIDs: Set(newLists.keys))
    }

    /// Re-match flushed articles against the topics off the main actor.
    /// Running `reevaluateTopicMatches` inline at flush time put keyword
    /// scans over full story bodies on the main thread — measured as ~600ms
    /// hangs per flush on device (a short keyword like "AI" occurs inside
    /// thousands of ordinary words, and each occurrence cost a search probe).
    private func scheduleTopicRematch(for articles: [Article], bodyTexts: [UUID: String]) {
        guard !matcherTopics.isEmpty else { return }
        // Same gate as reevaluateTopicMatches: only articles the scan
        // already evaluated get point updates; new arrivals go through the
        // pending-evaluation path.
        let evaluated = articles.filter { topicEvaluatedArticleIDs.contains($0.id) }
        guard !evaluated.isEmpty else { return }
        let topicsSnapshot = matcherTopics
        let generation = topicScanGeneration
        Task.detached(priority: .utility) { [weak self] in
            var matchedByTopic: [UUID: Set<UUID>] = [:]
            var unmatchedByTopic: [UUID: Set<UUID>] = [:]
            for article in evaluated {
                let body = bodyTexts[article.id]
                for topic in topicsSnapshot {
                    if topic.matches(article, body: body) {
                        matchedByTopic[topic.id, default: []].insert(article.id)
                    } else {
                        unmatchedByTopic[topic.id, default: []].insert(article.id)
                    }
                }
            }
            await MainActor.run { [weak self] in
                // Topics edited mid-flight: discard — the dirty-topic rescan
                // recomputes membership wholesale.
                guard let self, generation == self.topicScanGeneration else { return }
                for (topicID, ids) in matchedByTopic {
                    self.topicMatchIDs[topicID, default: []].formUnion(ids)
                }
                for (topicID, ids) in unmatchedByTopic {
                    self.topicMatchIDs[topicID]?.subtract(ids)
                }
                self.rebuildRuleEffects()
            }
        }
    }

    /// Point mutations that commit while a content mutation is staged must
    /// show through the `article(for:)` overlay immediately (the reader's
    /// star button reads it). Content-owned fields stay as staged.
    private func patchStagedContentMutations(with articles: [Article]) {
        guard !pendingContentMutations.isEmpty else { return }
        for article in articles {
            guard var staged = pendingContentMutations[article.id] else { continue }
            Self.applyNonContentPointFields(from: article, to: &staged.article)
            pendingContentMutations[article.id] = staged
        }
    }

    /// Some feeds publish pre-truncated titles (ESPN caps them with a
    /// trailing ellipsis at the source). Once the reader extractor has the
    /// article page's real headline, adopt it — but only when the stored
    /// title is visibly the stub of the extracted one, so a page's unrelated
    /// <title> chrome can never replace a legitimate feed headline.
    private func repairDisplayTitle(articleID: UUID, extractedTitle: String?) {
        guard let extracted = extractedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !extracted.isEmpty else { return }
        guard let article = article(for: articleID) else { return }
        let title = article.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let feedIsSavedLinks = feeds.first(where: { $0.id == article.feedID })?.sourceKind == .savedLinks
        guard let replacement = Self.replacementTitle(
            current: title, link: article.link, isSavedLink: feedIsSavedLinks, extracted: extracted
        ) else { return }
        guard let location = articleLocationIndex[articleID],
              var list = articlesByFeed[location.feedID],
              list.indices.contains(location.index) else { return }
        list[location.index].title = replacement
        commitPointMutation(list[location.index], in: list, at: location.index)
        invalidateArticleCache()
        schedulePersistArticles(feedIDs: [location.feedID])
        logger.log("Repaired article title article=\(articleID.uuidString)")
    }

    /// Pure policy seam for title repair. Saved-link placeholders are exact
    /// matches only, so a title supplied by the sharing app remains authoritative.
    nonisolated static func replacementTitle(current: String, link: URL?, isSavedLink: Bool,
                                              extracted: String) -> String? {
        let title = current.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = extracted.trimmingCharacters(in: .whitespacesAndNewlines).decodingHTMLEntities()
        guard !candidate.isEmpty, candidate != title else { return nil }
        if isSavedLink, let link,
           title == link.host || title == link.absoluteString {
            return candidate
        }
        guard let marker = ["...", "…"].first(where: { title.hasSuffix($0) }) else { return nil }
        let stub = String(title.dropLast(marker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard stub.count >= 12,
              candidate.count > stub.count,
              candidate.lowercased().hasPrefix(stub.lowercased()) else { return nil }
        return candidate
    }

    private func isSavedLinkPlaceholderTitle(_ article: Article) -> Bool {
        guard feeds.first(where: { $0.id == article.feedID })?.sourceKind == .savedLinks,
              let link = article.link else { return false }
        let title = article.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title == link.host || title == link.absoluteString
    }

    /// Older saved links may already have a body, so the normal extraction
    /// fast path would never revisit their placeholder title. Fetch once on
    /// explicit open and reuse the same extractor headline policy.
    private func repairCachedSavedLinkTitle(for article: Article) async {
        guard let link = article.link else { return }
        do {
            let document = try await documentLoader.document(for: link)
            let extractor = self.extractor
            let readerContent = try await Task.detached(priority: .userInitiated) {
                try extractor.extract(from: document.text, baseURL: document.responseURL ?? link)
            }.value
            repairDisplayTitle(articleID: article.id, extractedTitle: readerContent.title)
        } catch {
            logger.error("Saved link title repair failed url=\(link.absoluteString)")
        }
    }

    /// One probe's outcome: the discovered image (if any) and whether the page
    /// was genuinely evaluated. Cancelled fetches don't count as attempts, so
    /// a selection change mid-probe doesn't burn the article's only try.
    private struct ImageProbeResult: Sendable {
        let articleID: UUID
        let imageURL: URL?
        let attempted: Bool
    }

    /// Discover og:image for articles that are missing images.
    /// Fetches article pages concurrently (up to 6 at a time) and updates the model.
    /// Returns the number of articles whose imageURL was newly populated, so callers
    /// can decide whether a re-render (e.g. a snapshot rebuild) is worthwhile.
    @discardableResult
    func discoverImages(for articles: [Article], limit: Int = 30) async -> Int {
        let missing = articles.filter {
            $0.imageURL == nil && $0.link != nil && !isLikelyMediaURL($0.link!)
                && !imageDiscoveryProbedIDs.contains($0.id)
        }
        guard !missing.isEmpty else { return 0 }

        var discovered: [UUID: URL] = [:]
        var probed: Set<UUID> = []
        await withTaskGroup(of: ImageProbeResult.self) { group in
            func record(_ result: ImageProbeResult) {
                if result.attempted { probed.insert(result.articleID) }
                if let url = result.imageURL { discovered[result.articleID] = url }
            }
            var launched = 0
            for article in missing.prefix(limit) {
                guard let link = article.link else { continue }
                launched += 1
                if launched > 6 {
                    // Wait for one to finish before launching more
                    if let result = await group.next() {
                        record(result)
                    }
                }
                group.addTask { [weak self] in
                    guard let self else {
                        return ImageProbeResult(articleID: article.id, imageURL: nil, attempted: false)
                    }
                    do {
                        let doc = try await self.documentLoader.document(for: link, priority: .utility)
                        let imageURL = ReaderExtractor.extractOGImage(from: doc.text, baseURL: link)
                        return ImageProbeResult(articleID: article.id, imageURL: imageURL, attempted: true)
                    } catch is CancellationError {
                        return ImageProbeResult(articleID: article.id, imageURL: nil, attempted: false)
                    } catch let error as URLError where error.code == .cancelled {
                        return ImageProbeResult(articleID: article.id, imageURL: nil, attempted: false)
                    } catch {
                        return ImageProbeResult(articleID: article.id, imageURL: nil, attempted: true)
                    }
                }
            }
            for await result in group {
                record(result)
            }
        }
        // Every completed probe — hit or miss — is final for this session: a
        // page with no og:image won't grow one, so without this memo every
        // newspaper open / selection change / refresh completion re-downloaded
        // the same imageless pages forever.
        imageDiscoveryProbedIDs.formUnion(probed)
        guard !discovered.isEmpty else { return 0 }
        let urls = discovered
        await MainActor.run { applyDiscoveredImages(urls) }
        return urls.count
    }

    /// Apply a batch of discovered image URLs in a single pass over the model,
    /// publishing one change and scheduling one persist instead of N.
    private func applyDiscoveredImages(_ urls: [UUID: URL]) {
        var remaining = urls
        var changedFeedIDs = Set<UUID>()
        var updatedArticles = articlesByFeed
        for (feedID, list) in articlesByFeed {
            guard !remaining.isEmpty else { break }
            var newList = list
            var changed = false
            for index in newList.indices {
                if let url = remaining.removeValue(forKey: newList[index].id) {
                    newList[index].imageURL = url
                    changed = true
                }
            }
            if changed {
                updatedArticles[feedID] = newList
                changedFeedIDs.insert(feedID)
            }
        }
        // One publish (and one cache invalidation) for the whole batch.
        if !changedFeedIDs.isEmpty {
            articlesByFeed = updatedArticles
            schedulePersistArticles(feedIDs: changedFeedIDs)
        }
    }

    /// What merging fetched entries into a feed's list produced. Body payloads
    /// never sit on the model, so entry HTML comes back separately for the
    /// caller to stage into the content store — batched with the rest of its
    /// refresh tick, not one file write per article.
    struct MergeResult: Sendable {
        var articles: [Article]
        /// Inline payloads from entries that created or filled an article.
        var newContent: [UUID: ArticleContent]
        /// Articles the per-feed cap evicted; their content files go too.
        var prunedArticleIDs: [UUID]
        /// True when the merge produced exactly the input list with nothing
        /// to stage or evict: the refresh can skip committing it.
        var isUnchanged = false
    }

    /// Per-feed article cap applied by `mergeEntries` (starred exempt).
    nonisolated static let maxArticlesPerFeed = FeedParser.maxEntries

    /// Titles from the RSS/Atom/JSON parser are already entity-decoded (and
    /// Atom `type="text"` titles are deliberately left literal). Decoding
    /// again in the merge turned a literal "&amp;" into "&". Other producers
    /// (service engines, GDELT, Polymarket, scrapers) hand over raw titles.
    nonisolated static func mergeTitle(for entry: FeedEntry, feed: Feed) -> String {
        let alreadyClean = feed.sourceKind == .rss && feed.accountID == nil && entry.serviceEntryID == nil
        let title = alreadyClean ? entry.title : entry.title.decodingHTMLEntities()
        return title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whether `link` can identify a single story. A feed pointing every item
    /// at its homepage (or a bare host) would otherwise collapse all of them
    /// into one article under link-based dedupe.
    nonisolated static func isStoryLink(_ link: String, feed: Feed) -> Bool {
        guard let url = URL(string: link), let host = url.host?.lowercased() else { return false }
        let path = url.path
        if (path.isEmpty || path == "/") && url.query == nil { return false }
        if let site = feed.siteURL, site.host?.lowercased() == host {
            let sitePath = site.path.hasSuffix("/") ? String(site.path.dropLast()) : site.path
            let linkPath = path.hasSuffix("/") ? String(path.dropLast()) : path
            if sitePath == linkPath, url.query == nil { return false }
        }
        return true
    }

    // Internal (not private) so the dedupe behavior scraped feeds rely on is
    // directly testable.
    nonisolated static func mergeEntries(entries: [FeedEntry], existing: [Article], feed: Feed,
                                         prunedReadRefs: Set<String> = []) -> MergeResult {
        var list = existing
        var prunedArticleIDs: [UUID] = []
        if feed.sourceKind == .scraped, feed.scrapedConfig?.mode == .linkedHeadlines {
            let invalid = list.filter {
                !$0.isStarred && !LinkedHeadlineExtractor.isPlausibleArticle(
                    title: $0.title, link: $0.link, baseURL: feed.feedURL
                )
            }
            let invalidIDs = Set(invalid.map(\.id))
            if !invalidIDs.isEmpty {
                list.removeAll { invalidIDs.contains($0.id) }
                prunedArticleIDs.append(contentsOf: invalidIDs)
            }
        }
        var newContent: [UUID: ArticleContent] = [:]
        var lookup: [String: Int] = [:]
        for (index, article) in list.enumerated() {
            lookup[article.externalID] = index
            if let link = article.link?.absoluteString {
                lookup[link] = index
            }
        }

        // Links that appear on exactly one incoming entry; only those may
        // stand in for a guid that stopped matching.
        var linkCounts: [String: Int] = [:]
        for entry in entries {
            if let link = entry.link { linkCounts[link, default: 0] += 1 }
        }

        let ingestNow = Date()
        for entry in entries {
            let key = entry.externalID
            // Guid first. When it misses (a publisher re-minted guids, or
            // switched guid schemes), fall back to the link, guarded so a
            // shared homepage link can't merge distinct stories.
            let matchedIndex = lookup[key] ?? entry.link.flatMap { link in
                linkCounts[link] == 1 && isStoryLink(link, feed: feed) ? lookup[link] : nil
            }
            if let index = matchedIndex {
                var existing = list[index]
                let parsedTitle = mergeTitle(for: entry, feed: feed)
                // Keep a title the reader repaired from the article page
                // (repairDisplayTitle): the feed keeps serving the truncated
                // stub, and adopting it back would undo the repair on every
                // refresh.
                let isRepairedStub = replacementTitle(
                    current: parsedTitle, link: existing.link, isSavedLink: false, extracted: existing.title
                ) != nil
                if !parsedTitle.isEmpty, parsedTitle != "Untitled", existing.title != parsedTitle, !isRepairedStub {
                    existing.title = parsedTitle
                }
                if existing.summary == nil { existing.summary = FeedBoilerplate.cleanSummary(entry.summary) }
                if !existing.hasContentHTML, let html = entry.contentHTML, !html.isEmpty {
                    existing.hasContentHTML = true
                    newContent[existing.id] = ArticleContent(contentHTML: html)
                }
                if existing.sourceData == nil { existing.sourceData = entry.sourceData }
                if existing.author == nil { existing.author = FeedBoilerplate.cleanAuthor(entry.author) }
                if existing.publishedAt == nil {
                    existing.publishedAt = Article.clampedPublishDate(entry.publishedAt, now: ingestNow)
                } else if let stored = existing.publishedAt,
                          stored.timeIntervalSince(ingestNow) > Article.futureDateTolerance {
                    // Repair a future date stored before ingest clamping
                    // existed. Falls back to the first-seen time, so the
                    // value is stable and never re-clamped on later refreshes.
                    existing.publishedAt = min(existing.addedAt, ingestNow)
                }
                if existing.link == nil, let link = entry.link { existing.link = URL(string: link) }
                if existing.imageURL == nil, let image = entry.imageURL { existing.imageURL = URL(string: image) }
                // A service re-serving an article we first saw locally (or
                // from an older save) attaches its entry id so state pushes
                // can address it.
                if existing.serviceEntryID == nil { existing.serviceEntryID = entry.serviceEntryID }
                list[index] = existing
            } else {
                // A ref in the pruned-read ledger means this device already
                // read the story and retention removed it; the feed is just
                // re-serving an old item. Insert it read so it can't
                // resurrect as unread and diverge from other devices.
                let wasPrunedAsRead = prunedReadRefs.contains(entry.externalID)
                    || entry.link.map { prunedReadRefs.contains($0) } ?? false
                var article = Article(
                    feedID: feed.id,
                    externalID: entry.externalID,
                    serviceEntryID: entry.serviceEntryID,
                    title: mergeTitle(for: entry, feed: feed),
                    summary: FeedBoilerplate.cleanSummary(entry.summary),
                    sourceData: entry.sourceData,
                    link: entry.link.flatMap { URL(string: $0) },
                    author: FeedBoilerplate.cleanAuthor(entry.author),
                    publishedAt: Article.clampedPublishDate(entry.publishedAt, now: ingestNow),
                    imageURL: entry.imageURL.flatMap { URL(string: $0) },
                    isRead: wasPrunedAsRead
                )
                if let html = entry.contentHTML, !html.isEmpty {
                    article.hasContentHTML = true
                    newContent[article.id] = ArticleContent(contentHTML: html)
                }
                list.append(article)
                lookup[entry.externalID] = list.count - 1
            }
        }

        list.sort { ($0.publishedAt ?? $0.addedAt) > ($1.publishedAt ?? $1.addedAt) }
        // Cap per feed, but always keep starred ones
        let cap = maxArticlesPerFeed
        if list.count > cap {
            let before = list
            let starred = list.filter { $0.isStarred }
            if starred.count >= cap {
                list = starred
            } else {
                let unstarredLimit = cap - starred.count
                let unstarred = list.filter { !$0.isStarred }.prefix(unstarredLimit)
                list = starred + unstarred
            }
            list.sort { ($0.publishedAt ?? $0.addedAt) > ($1.publishedAt ?? $1.addedAt) }
            let surviving = Set(list.lazy.map(\.id))
            prunedArticleIDs.append(contentsOf: before.compactMap { surviving.contains($0.id) ? nil : $0.id })
            // Don't bother writing payloads for entries the cap evicted in the
            // same pass.
            for id in prunedArticleIDs { newContent.removeValue(forKey: id) }
        }
        let isUnchanged = newContent.isEmpty && prunedArticleIDs.isEmpty && list == existing
        return MergeResult(articles: list, newContent: newContent, prunedArticleIDs: prunedArticleIDs,
                           isUnchanged: isUnchanged)
    }

    /// Preserve point mutations that landed while a detached merge was
    /// working from `baseline`. Only fields changed by point-update paths are
    /// overlaid, so service-provided state still applies when the user did not
    /// touch that article during the await.
    nonisolated static func preservingPointMutations(
        baseline: [Article],
        current: [Article],
        merged: [Article]
    ) -> [Article] {
        let baselineByID = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0) })
        let currentByID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        var result = merged
        for index in result.indices {
            guard let before = baselineByID[result[index].id],
                  let live = currentByID[result[index].id] else { continue }
            Self.applyPointFields(from: live, to: &result[index], changedFrom: before)
        }
        return result
    }

    /// The single list of fields the app point-mutates on a live article
    /// (read/star toggles, extraction flags, lead image, web fallback).
    /// Both consumers derive from it: the merge overlay copies a field only
    /// when it changed against the baseline (`changedFrom`), the refresh
    /// buffer patch copies all of them. A new point-mutable field added
    /// here reaches both paths; added to only one it would silently drop
    /// mutations mid-refresh.
    nonisolated static func applyPointFields(from source: Article, to target: inout Article, changedFrom baseline: Article? = nil) {
        applyContentPointFields(from: source, to: &target, changedFrom: baseline)
        applyNonContentPointFields(from: source, to: &target, changedFrom: baseline)
    }

    /// The fields the coalesced content-mutation path (`updateArticle`)
    /// owns. Its flush applies exactly these onto the live list value, so a
    /// read/star toggle that landed between staging and flush is never
    /// reverted by a stale snapshot.
    nonisolated static func applyContentPointFields(from source: Article, to target: inout Article, changedFrom baseline: Article? = nil) {
        applyPointField(\.hasContentText, from: source, to: &target, changedFrom: baseline)
        applyPointField(\.hasReaderHTML, from: source, to: &target, changedFrom: baseline)
        applyPointField(\.imageURL, from: source, to: &target, changedFrom: baseline)
        applyPointField(\.forceWebView, from: source, to: &target, changedFrom: baseline)
    }

    /// Every other point-mutable field — committed immediately by their
    /// paths (read/star toggles, extraction-exhausted memos, title repair).
    nonisolated static func applyNonContentPointFields(from source: Article, to target: inout Article, changedFrom baseline: Article? = nil) {
        applyPointField(\.isRead, from: source, to: &target, changedFrom: baseline)
        applyPointField(\.isStarred, from: source, to: &target, changedFrom: baseline)
        applyPointField(\.hasContentHTML, from: source, to: &target, changedFrom: baseline)
        applyPointField(\.fullExtractionExhausted, from: source, to: &target, changedFrom: baseline)
        // Title is point-mutated by repairDisplayTitle: the extractor's full
        // headline must survive a merge that re-serves the feed's stub.
        applyPointField(\.title, from: source, to: &target, changedFrom: baseline)
    }

    private nonisolated static func applyPointField<V: Equatable>(
        _ keyPath: WritableKeyPath<Article, V>,
        from source: Article,
        to target: inout Article,
        changedFrom baseline: Article?
    ) {
        if let baseline, baseline[keyPath: keyPath] == source[keyPath: keyPath] { return }
        target[keyPath: keyPath] = source[keyPath: keyPath]
    }

    private func resolveBestFeed(from feeds: [DiscoveredFeed]) async throws -> DiscoveredFeed {
        for candidate in feeds {
            do {
                _ = try await fetcher.fetchFeed(from: candidate.url, etag: nil, lastModified: nil)
                return candidate
            } catch {
                continue
            }
        }
        throw FeedDiscoveryError.noUsableSource
    }

    /// Reorder a prioritized feed list so consecutive entries come from different
    /// hosts whenever possible. With ~800 Reddit feeds in a 1k-feed corpus, the
    /// natural order would have them clumped together and burn through Reddit's
    /// rate limit immediately while non-Reddit hosts wait. Round-robin guarantees
    /// each host gets a turn before any host is sampled twice.
    private func interleaveByHost(
        _ feeds: [Feed],
        pinningFront pinnedID: UUID?
    ) -> [Feed] {
        var pinned: Feed?
        var byHost: [String: [Feed]] = [:]
        var hostOrder: [String] = []  // preserves the input priority of each host
        for entry in feeds {
            if entry.id == pinnedID {
                pinned = entry
                continue
            }
            let host = entry.feedURL.host?.lowercased() ?? ""
            if byHost[host] == nil {
                hostOrder.append(host)
            }
            byHost[host, default: []].append(entry)
        }

        var interleaved: [Feed] = []
        if let pinned { interleaved.append(pinned) }
        var rounds = 0
        let maxRoundsPossible = byHost.values.map(\.count).max() ?? 0
        while rounds < maxRoundsPossible {
            for host in hostOrder {
                if let bucket = byHost[host], rounds < bucket.count {
                    interleaved.append(bucket[rounds])
                }
            }
            rounds += 1
        }
        return interleaved
    }

    private func canAttemptFetch(_ feed: Feed) -> Bool {
        let now = Date()
        if let lastAttemptAt = feed.lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < 45 {
            return false
        }
        guard feed.failureCount > 0 else { return true }
        guard let lastAttemptAt = feed.lastAttemptAt else { return true }
        let backoffSeconds = Self.fetchBackoffSeconds(failureCount: feed.failureCount,
                                                      lastFailureStatus: feed.lastFailureStatus)
        return now.timeIntervalSince(lastAttemptAt) >= backoffSeconds
    }

    /// Retry spacing after consecutive failures. Transient errors double
    /// from 60s up to an hour (the old exponent cap of 6 stopped at 32
    /// minutes, so the documented 1-hour ceiling was never reached). A feed
    /// answering 404/410 is gone or moved: it starts at 6 hours and doubles
    /// to a day, instead of being re-requested every half hour forever.
    nonisolated static func fetchBackoffSeconds(failureCount: Int, lastFailureStatus: Int?) -> TimeInterval {
        guard failureCount > 0 else { return 0 }
        if lastFailureStatus == 404 || lastFailureStatus == 410 {
            let hours = 6.0 * pow(2.0, Double(min(failureCount - 1, 2)))
            return min(24 * 3600, hours * 3600)
        }
        return min(3600.0, 30.0 * pow(2.0, Double(min(failureCount, 7))))
    }

    /// Adds the bundled starter pack (skipping feeds already subscribed) and
    /// persists. Returns how many feeds were new. Shared by the onboarding
    /// "Load Starter Pack" button and the UI test harness.
    @discardableResult
    func loadStarterPack() -> Int {
        let existing = Set(feeds.map { $0.feedURL.absoluteString })
        let newFeeds = loadSeedFeeds().filter { !existing.contains($0.feedURL.absoluteString) }
        feeds.append(contentsOf: newFeeds)
        persistFeeds(feeds)
        return newFeeds.count
    }

    func loadSeedFeeds() -> [Feed] {
        guard let url = Bundle.module.url(forResource: "feeds_seed", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let seedFeeds = try? JSONDecoder().decode([SeedFeed].self, from: data) else {
            return []
        }

        return seedFeeds.compactMap { seed in
            guard let feedURL = URL(string: seed.feed_url) else { return nil }
            return Feed(
                name: seed.name,
                feedURL: feedURL,
                siteURL: URL(string: seed.site),
                categories: seed.category.map { [$0] } ?? [],
                country: seed.country
            )
        }
    }


    private func isLikelyHTML(mimeType: String) -> Bool {
        let lower = mimeType.lowercased()
        if lower.contains("html") { return true }
        if lower.hasPrefix("text/") { return true }
        if lower.contains("xml") { return true }
        return false
    }

    private func isLikelyMediaURL(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        let host = url.host?.lowercased() ?? ""

        // Common image extensions
        let imageExtensions = [".jpg", ".jpeg", ".png", ".gif", ".webp", ".avif", ".svg", ".bmp", ".ico"]
        for ext in imageExtensions {
            if path.hasSuffix(ext) { return true }
        }

        // Common video extensions
        let videoExtensions = [".mp4", ".webm", ".mov", ".avi", ".mkv", ".m4v"]
        for ext in videoExtensions {
            if path.hasSuffix(ext) { return true }
        }

        // Reddit media domains
        let mediaHosts = ["i.redd.it", "v.redd.it", "preview.redd.it", "i.imgur.com", "imgur.com/a/", "gfycat.com", "redgifs.com", "streamable.com"]
        for mediaHost in mediaHosts {
            if host.contains(mediaHost) || url.absoluteString.contains(mediaHost) { return true }
        }

        // Reddit media redirect URL
        if host == "www.reddit.com" && path == "/media" { return true }

        return false
    }

    private func normalizedCategory(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func articlesForList(_ id: UUID) -> [Article] {
        if id == FeedStore.allFeedsID {
            return allArticles()
        }
        if id == FeedStore.favoritesID {
            return favoritesArticles()
        }
        if id == FeedStore.unreadID {
            // An empty snapshot means Unread was entered before the corpus
            // finished loading (cold launch straight into the list) or was
            // never captured: serve live unread instead of a blank list.
            // The snapshot takes over on the next capture or refresh extend.
            if unreadSnapshotIDs.isEmpty {
                return allArticles().filter { !$0.isRead }
            }
            return allArticles().filter { unreadSnapshotIDs.contains($0.id) }
        }
        // Custom lists were merged into categories; only smart lists use `.list`.
        return []
    }

    // MARK: - Unread snapshot lifecycle

    /// Capture the set of currently-unread article IDs. Used when entering the Unread smart list
    /// so subsequent `isRead = true` mutations don't immediately remove rows from the visible list.
    private func captureUnreadSnapshot() {
        unreadSnapshotIDs = Set(allArticles().compactMap { $0.isRead ? nil : $0.id })
    }

    private func updateUnreadSnapshot(forSelectionChangeFrom previous: SidebarSelection?, to next: SidebarSelection?) {
        let wasUnread = previous == .list(FeedStore.unreadID)
        let isUnread = next == .list(FeedStore.unreadID)
        if !wasUnread && isUnread {
            // Re-entering Unread: rebuild the snapshot from what's *currently* unread so
            // stories read on the last visit drop out immediately.
            captureUnreadSnapshot()
            // Only Unread's membership changed — every other selection's
            // cached list is still exact, so this key alone drops (the old
            // full invalidation forced every list to rebuild right as the
            // push animation ran). The generation bump discards any
            // in-flight rebuild computed against the old snapshot; other
            // selections keep their fresh caches and never notice.
            sortedArticlesCache.removeValue(forKey: .list(FeedStore.unreadID))
            sortedRebuildGeneration += 1
            // The old stale fallback would resurrect stories read on the
            // last visit — but serving nothing painted a blank list for the
            // length of a detached rebuild on every entry into Unread (the
            // iOS Feeds tab lands here by default, so this was the tab's
            // visible "loading" beat). Seed the fallback by filtering the
            // warm All Feeds list down to the fresh snapshot: same order,
            // same dedupe, one array pass. The exact rebuild replaces it a
            // publish later, and in practice they're identical.
            if let all = sortedArticlesCache[.list(FeedStore.allFeedsID)] ?? staleSortedArticlesCache[.list(FeedStore.allFeedsID)] {
                staleSortedArticlesCache[.list(FeedStore.unreadID)] =
                    all.filter { unreadSnapshotIDs.contains($0.id) }
            } else {
                staleSortedArticlesCache.removeValue(forKey: .list(FeedStore.unreadID))
            }
        } else if wasUnread && !isUnread {
            unreadSnapshotIDs = []
        }
    }

    /// If currently in the Unread view, fold any newly-unread articles into the snapshot so
    /// refresh results appear inline without rebuilding the existing entries.
    private func extendUnreadSnapshotForRefresh() {
        guard selectedSidebarItem == .list(FeedStore.unreadID) else { return }
        var updated = unreadSnapshotIDs
        for article in allArticles() where !article.isRead {
            updated.insert(article.id)
        }
        if updated != unreadSnapshotIDs {
            unreadSnapshotIDs = updated
        }
    }

    /// If we're in the Unread view and every article in the snapshot has been read, clear
    /// the snapshot so the article list collapses to the "All caught up" empty state
    /// instead of a ghost list of already-read items.
    private func clearUnreadSnapshotIfAllRead() {
        guard selectedSidebarItem == .list(FeedStore.unreadID) else { return }
        guard !unreadSnapshotIDs.isEmpty else { return }
        let snapshotIDs = unreadSnapshotIDs
        for articles in articlesByFeed.values {
            for article in articles where snapshotIDs.contains(article.id) && !article.isRead {
                return
            }
        }
        unreadSnapshotIDs = []
    }

    // MARK: - Debounced article persistence

    /// Schedule a coalesced article write. Point mutations record their feed IDs,
    /// so opening/marking one story rewrites one <=500-row shard. Callers that
    /// replace broad portions of the corpus omit IDs and request a full checkpoint.
    // MARK: - Content store staging

    /// An article's offloaded body payloads: session-pending values first (a
    /// payload staged for write is visible immediately), then the store.
    func articleContent(for id: UUID) async -> ArticleContent? {
        if pendingContentDeletes.contains(id) { return nil }
        let stored = await contentStore.content(for: id)
        // Re-read both buffers after the suspension: a payload staged while
        // the disk read ran must win, and a delete staged meanwhile means
        // the article is gone — its content must not be served.
        if pendingContentDeletes.contains(id) { return nil }
        guard let pending = pendingContentSaves[id] else { return stored }
        return stored?.merging(pending) ?? pending
    }

    /// Queue payloads for a coalesced content-store write. Refresh merges and
    /// reader extraction both land here, so the hot paths never issue one file
    /// write per article.
    private func stageContentSaves(_ items: [UUID: ArticleContent]) {
        guard !items.isEmpty else { return }
        persistenceGeneration += 1
        for (id, content) in items where !content.isEmpty {
            pendingContentDeletes.remove(id)
            pendingContentSaves[id] = pendingContentSaves[id]?.merging(content) ?? content
        }
        scheduleContentFlush()
    }

    private func stageContentDeletes(_ ids: some Sequence<UUID>) {
        var staged = false
        for id in ids {
            pendingContentSaves[id] = nil
            pendingContentDeletes.insert(id)
            staged = true
        }
        if staged {
            persistenceGeneration += 1
            scheduleContentFlush()
        }
    }

    /// Unlike the article-persist debounce this doesn't reset on every call —
    /// a steady stream of staged payloads (big refresh) still flushes once per
    /// interval instead of starving until the stream ends.
    private func scheduleContentFlush() {
        guard pendingContentFlushTask == nil else { return }
        pendingContentFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: FeedStore.contentFlushDebounceMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.flushContentBuffer()
        }
    }

    private func flushContentBuffer() async {
        await flushPendingPersistenceAsync()
    }

    func schedulePersistArticles(feedIDs: Set<UUID>? = nil) {
        if let feedIDs, feedIDs.isEmpty { return }
        persistenceGeneration += 1
        if let feedIDs, !needsFullArticlePersist {
            pendingArticlePersistFeedIDs.formUnion(feedIDs)
        } else if feedIDs == nil {
            needsFullArticlePersist = true
            pendingArticlePersistFeedIDs.removeAll(keepingCapacity: true)
        }
        // Trailing debounce with a ceiling: a prefetch pass or refresh
        // schedules a write every few hundred ms for tens of seconds, and a
        // pure restart-on-every-call debounce kept pushing the write out the
        // whole time (a kill mid-burst lost every extraction since the burst
        // began). Past the ceiling, the pending write is left to fire.
        let now = Date()
        if let since = pendingArticlePersistSince,
           now.timeIntervalSince(since) > FeedStore.articlePersistMaxDelay,
           pendingArticlePersistTask != nil {
            return
        }
        if pendingArticlePersistSince == nil { pendingArticlePersistSince = now }
        pendingArticlePersistTask?.cancel()
        pendingArticlePersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: FeedStore.articlePersistDebounceMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingArticlePersistSince = nil
            self.pendingArticlePersistTask = nil
            self.persistArticlesNow()
        }
    }

    private static let articlePersistMaxDelay: TimeInterval = 5
    private var pendingArticlePersistSince: Date?

    /// Observe `NSApplication.willTerminateNotification` so an in-flight debounce
    /// always flushes before the process exits. The notification is delivered on the
    /// main queue (we request it explicitly) so we can call the @MainActor flush
    /// synchronously via `MainActor.assumeIsolated`.
    private func registerTerminationFlush() {
        guard willTerminateObserver == nil else { return }
        #if canImport(AppKit)
        let terminationNotification = NSApplication.willTerminateNotification
        #else
        let terminationNotification = UIApplication.willTerminateNotification
        #endif
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: terminationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.flushPendingPersistence()
            }
        }
    }

    /// Returns success only after the checkpoint reaches disk. Pending values
    /// remain readable and dirty until a successful write of their generation.
    @discardableResult
    func flushPendingPersistence() -> Bool {
        let checkpoint = prepareCheckpoint()
        let succeeded = persistenceQueue.sync {
            Self.write(checkpoint, persistence: persistence, contentStore: contentStore)
        }
        finishCheckpoint(checkpoint, succeeded: succeeded)
        return succeeded
    }

    @discardableResult
    func flushPendingPersistenceAsync() async -> Bool {
        let checkpoint = prepareCheckpoint()
        let persistence = self.persistence
        let contentStore = self.contentStore
        // Enqueue from the main actor before yielding: overlapping flushes
        // preserve snapshot order, including a subsequent termination flush.
        let succeeded = await withCheckedContinuation { continuation in
            persistenceQueue.async {
                continuation.resume(returning: Self.write(
                    checkpoint, persistence: persistence, contentStore: contentStore
                ))
            }
        }
        finishCheckpoint(checkpoint, succeeded: succeeded)
        return succeeded
    }

    private func persistArticlesNow() {
        Task { await flushPendingPersistenceAsync() }
    }

    private struct PersistenceCheckpoint: Sendable {
        let generation: Int
        let sequence: Int
        let articles: ArticlePersistBatch
        let feeds: [Feed]?
        let contentSaves: [UUID: ArticleContent]
        let contentDeletes: Set<UUID>
    }

    private struct ArticlePersistBatch: Sendable {
        let fullCorpus: [Article]?
        let dirtyShards: [UUID: [Article]]
        var pruneStaleShards = true
    }

    private func prepareCheckpoint() -> PersistenceCheckpoint {
        if pendingRuleLedgerSaveTask != nil {
            pendingRuleLedgerSaveTask?.cancel()
            pendingRuleLedgerSaveTask = nil
            let ruleIDs = Set(filterRules.map(\.id))
            ruleActionLedger = ruleActionLedger.filter { ruleIDs.contains($0.key) }
            persistence.saveRuleActionLedger(ruleActionLedger)
        }
        drainHeldMarkReads()
        contentMutationFlushTask?.cancel()
        contentMutationFlushTask = nil
        flushContentMutations()
        pendingArticlePersistTask?.cancel()
        pendingArticlePersistTask = nil
        pendingContentFlushTask?.cancel()
        pendingContentFlushTask = nil
        pendingFeedPersistTask?.cancel()
        pendingFeedPersistTask = nil
        persistenceRetryTask?.cancel()
        persistenceRetryTask = nil
        checkpointSequence += 1
        return PersistenceCheckpoint(
            generation: persistenceGeneration, sequence: checkpointSequence,
            articles: ArticlePersistBatch(
                fullCorpus: needsFullArticlePersist ? allArticles() : nil,
                dirtyShards: needsFullArticlePersist ? [:] : Dictionary(uniqueKeysWithValues:
                    pendingArticlePersistFeedIDs.map { ($0, articlesByFeed[$0] ?? []) }),
                pruneStaleShards: !hadShardLoadFailures
            ),
            feeds: feedsNeedPersistence ? feeds : nil,
            contentSaves: pendingContentSaves, contentDeletes: pendingContentDeletes
        )
    }

    private func finishCheckpoint(_ checkpoint: PersistenceCheckpoint, succeeded: Bool) {
        guard checkpoint.sequence > completedCheckpointSequence else { return }
        completedCheckpointSequence = checkpoint.sequence
        if succeeded {
            if checkpoint.generation == persistenceGeneration {
                needsFullArticlePersist = false
                pendingArticlePersistFeedIDs.removeAll(keepingCapacity: true)
                feedsNeedPersistence = false
                pendingContentSaves.removeAll(keepingCapacity: true)
                pendingContentDeletes.removeAll(keepingCapacity: true)
            }
            if persistenceError != nil { persistenceError = nil }
            persistenceRetryAttempt = 0
        } else {
            // Keep the latest in-memory values dirty; never put an older
            // failed snapshot back over edits made during the write. The
            // dirty sets (shards, feeds flag, bodies) are only ever cleared
            // by a successful checkpoint, so everything the failed one
            // carried is still marked; escalating to a full-library rewrite
            // only added a whole-corpus encode to every retry.
            recordPersistenceFailure()
        }
    }

    /// Retry delay after `attempt` consecutive failed checkpoints: 5s, 10s,
    /// 20s, … capped at 5 minutes. A persistent failure (full disk) used to
    /// retry every 5s forever.
    nonisolated static func persistenceRetryDelay(attempt: Int) -> TimeInterval {
        min(300, 5 * pow(2, Double(max(0, min(attempt, 16)))))
    }

    private func recordPersistenceFailure() {
        persistenceError = "Changes couldn't be saved. Check available storage. News App will retry."
        let delay = Self.persistenceRetryDelay(attempt: persistenceRetryAttempt)
        persistenceRetryAttempt += 1
        logger.error("Library checkpoint failed; retaining pending changes, retry in \(Int(delay))s")
        persistenceRetryTask?.cancel()
        persistenceRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.flushPendingPersistenceAsync()
        }
    }

    private nonisolated static func write(
        _ checkpoint: PersistenceCheckpoint, persistence: PersistenceStore, contentStore: ArticleContentStore
    ) -> Bool {
        let bodiesSaved = contentStore.persistImmediately(
            saves: checkpoint.contentSaves, deletes: checkpoint.contentDeletes
        )
        // Body flags cannot be checkpointed before the bodies they promise.
        let articlesSaved = bodiesSaved && write(checkpoint.articles, to: persistence)
        let feedsSaved = checkpoint.feeds.map { persistence.saveFeeds($0) } ?? true
        let metadataSaved = persistence.retryMetadataWrites()
        return bodiesSaved && articlesSaved && feedsSaved && metadataSaved
    }

    @discardableResult
    private nonisolated static func write(_ batch: ArticlePersistBatch, to persistence: PersistenceStore) -> Bool {
        if let articles = batch.fullCorpus {
            return persistence.saveArticles(articles, pruneStaleShards: batch.pruneStaleShards)
        }
        var succeeded = true
        for (feedID, articles) in batch.dirtyShards {
            if !persistence.saveArticles(articles, for: feedID) { succeeded = false }
        }
        return succeeded
    }

    // MARK: - Unread count cache

    /// Rebuild the per-feed unread count cache from scratch. O(total articles); only
    /// called at app launch.
    func rebuildUnreadCountCache() {
        var counts: [UUID: Int] = [:]
        counts.reserveCapacity(articlesByFeed.count)
        for (feedID, articles) in articlesByFeed {
            counts[feedID] = articles.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
        }
        unreadCountByFeed = counts
        rebuildStarredCount()
    }

    /// Full recount of the maintained bookmark counter. O(total articles) —
    /// only for corpus replacement (launch load); everything else adjusts
    /// `starredCount` incrementally. Internal so tests can seed the counter
    /// after assigning `articlesByFeed` directly.
    func rebuildStarredCount() {
        starredCount = articlesByFeed.values.reduce(0) { total, articles in
            total + articles.lazy.filter(\.isStarred).count
        }
    }

    /// Recompute and store the unread count for one feed. Call after replacing the
    /// feed's article list (refresh, merge, cleanup).
    private func refreshUnreadCount(for feedID: UUID) {
        unreadCountByFeed[feedID] = (articlesByFeed[feedID] ?? []).reduce(0) {
            $0 + ($1.isRead ? 0 : 1)
        }
    }

    /// Recount several feeds with one write to the @Published dictionary
    /// (one objectWillChange and one cache invalidation, not one per feed).
    private func refreshUnreadCounts<S: Sequence>(for feedIDs: S) where S.Element == UUID {
        var counts = unreadCountByFeed
        for feedID in feedIDs {
            counts[feedID] = (articlesByFeed[feedID] ?? []).reduce(0) { $0 + ($1.isRead ? 0 : 1) }
        }
        unreadCountByFeed = counts
    }

    /// Adjust the cached count by ±1 for individual mark-read toggles.
    private func adjustUnreadCount(for feedID: UUID, delta: Int) {
        let current = unreadCountByFeed[feedID] ?? 0
        unreadCountByFeed[feedID] = max(0, current + delta)
    }

    /// Debounced like `schedulePersistArticles`: every call re-encodes and
    /// atomically rewrites the whole feed corpus, so bursts of feed mutations
    /// (refresh completions, OPML import, category edits) coalesce into one
    /// write. The termination flush covers an in-flight debounce on quit.
    func persistFeeds(_ feeds: [Feed]) {
        feedsNeedPersistence = true
        persistenceGeneration += 1
        pendingFeedPersistTask?.cancel()
        pendingFeedPersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: FeedStore.articlePersistDebounceMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.flushPendingPersistenceAsync()
        }
    }

    private func invalidateArticleCache() {
        invalidateSortedArticlesCache()
        isArticleIndexDirty = true
    }

    /// Drop the fresh sorted lists but keep the last built copies as stale
    /// fallbacks, and invalidate any in-flight rebuild result. Used both for
    /// corpus changes and for membership-only changes (feed enable/disable,
    /// category edits) — in every case the next render serves the previous
    /// list and the corrected one lands one publish later.
    private func invalidateSortedArticlesCache() {
        for (key, value) in sortedArticlesCache {
            staleSortedArticlesCache[key] = value
        }
        sortedArticlesCache.removeAll(keepingCapacity: true)
        sortedRebuildGeneration += 1
    }

    /// Update the value/location indexes for feeds whose lists are about to
    /// be replaced wholesale, so the corpus write that follows can keep the
    /// index clean instead of scheduling a full O(corpus) rebuild on the
    /// next main-thread `article(for:)`. Must run BEFORE the `articlesByFeed`
    /// assignment (it reads the old lists to evict their entries), and the
    /// caller's assignment must follow in the same main-actor turn so the
    /// one-shot preserve flag pairs with exactly that didSet. No-op while
    /// the index is already dirty — the pending rebuild covers everything.
    private func patchArticleIndex(replacing newLists: [UUID: [Article]]) {
        guard !isArticleIndexDirty else { return }
        for (feedID, newList) in newLists {
            for article in articlesByFeed[feedID] ?? [] {
                articleIndex[article.id] = nil
                articleLocationIndex[article.id] = nil
            }
            for (index, article) in newList.enumerated() {
                articleIndex[article.id] = article
                articleLocationIndex[article.id] = (feedID, index)
            }
        }
        preservePatchedArticleIndex = true
    }

    private func rebuildArticleIndex() {
        let timer = logger.begin("rebuildArticleIndex")
        var values: [UUID: Article] = [:]
        var locations: [UUID: (feedID: UUID, index: Int)] = [:]
        let totalCount = articlesByFeed.values.reduce(0) { $0 + $1.count }
        values.reserveCapacity(totalCount)
        locations.reserveCapacity(totalCount)
        for (feedID, articles) in articlesByFeed {
            for (index, article) in articles.enumerated() {
                values[article.id] = article
                locations[article.id] = (feedID, index)
            }
        }
        articleIndex = values
        articleLocationIndex = locations
        isArticleIndexDirty = false
        timer.end()
    }

    /// Commit a single-article replacement without throwing away the full article
    /// index or every sorted selection. Value-type Article copies in existing cached
    /// arrays are patched in place; only selections whose membership can change are
    /// removed.
    private func commitPointMutation(
        _ article: Article,
        in list: [Article],
        at index: Int,
        invalidating selections: Set<SidebarSelection> = []
    ) {
        patchStagedContentMutations(with: [article])
        pendingPointMutation = PointMutation(
            article: article,
            feedID: article.feedID,
            index: index,
            indexWasCurrent: !isArticleIndexDirty,
            invalidatedSelections: selections
        )
        if var buffered = refreshArticleBuffer[article.feedID],
           let bufferedIndex = buffered.firstIndex(where: { $0.id == article.id }) {
            Self.applyPointFields(from: article, to: &buffered[bufferedIndex])
            refreshArticleBuffer[article.feedID] = buffered
        }
        articlesByFeed[article.feedID] = list
    }

    /// Patch buffered refresh merges with state that changed after their
    /// snapshot. The flush replaces feed lists wholesale from the buffer, so
    /// any mutation that skips the buffer is silently reverted on the next
    /// tick — and remote state whose CloudKit change token has already
    /// advanced is lost for good. `commitPointMutation` patches inline for
    /// single articles; every bulk mutation path must come through here.
    private func patchRefreshBuffer(with changed: [Article]) {
        guard !refreshArticleBuffer.isEmpty, !changed.isEmpty else { return }
        for (feedID, changedArticles) in Dictionary(grouping: changed, by: \.feedID) {
            guard var buffered = refreshArticleBuffer[feedID] else { continue }
            let indexByID = Dictionary(uniqueKeysWithValues: buffered.indices.map { (buffered[$0].id, $0) })
            var touched = false
            for article in changedArticles {
                guard let index = indexByID[article.id] else { continue }
                Self.applyPointFields(from: article, to: &buffered[index])
                touched = true
            }
            if touched { refreshArticleBuffer[feedID] = buffered }
        }
    }

    /// Fold a freshly loaded disk corpus into buffered refresh merges that
    /// were computed before the corpus existed (a manual refresh racing the
    /// launch decode). Two repairs per buffered feed:
    /// - Disk-only stories (absent from the merge by UUID and identity key)
    ///   are appended, so the flush can't erase history the merge never saw.
    /// - Stories the merge re-fetched fresh (same identity key, new UUID,
    ///   default state) inherit the disk copy's read/star — the one part of
    ///   the disk record the user can't get back.
    // Internal (not private) so tests can exercise the launch-race repair directly.
    func reconcileRefreshBuffer(withLoadedCorpus loaded: [UUID: [Article]]) {
        guard !refreshArticleBuffer.isEmpty else { return }
        for (feedID, buffered) in refreshArticleBuffer {
            let corpus = loaded[feedID] ?? []
            guard !corpus.isEmpty else { continue }
            var merged = buffered
            let bufferedIDs = Set(merged.lazy.map(\.id))
            var diskByKey: [String: Article] = [:]
            for article in corpus where !bufferedIDs.contains(article.id) {
                diskByKey[article.externalID] = article
                if let link = article.link?.absoluteString { diskByKey[link] = article }
            }
            var matchedDiskIDs = Set<UUID>()
            for index in merged.indices {
                let diskCopy = diskByKey[merged[index].externalID]
                    ?? merged[index].link.flatMap { diskByKey[$0.absoluteString] }
                guard let diskCopy else { continue }
                matchedDiskIDs.insert(diskCopy.id)
                if diskCopy.isRead { merged[index].isRead = true }
                if diskCopy.isStarred { merged[index].isStarred = true }
            }
            let missing = corpus.filter {
                !bufferedIDs.contains($0.id) && !matchedDiskIDs.contains($0.id)
            }
            guard !missing.isEmpty || !matchedDiskIDs.isEmpty else { continue }
            merged.append(contentsOf: missing)
            merged.sort { ($0.publishedAt ?? $0.addedAt) > ($1.publishedAt ?? $1.addedAt) }
            refreshArticleBuffer[feedID] = merged
        }
    }

    /// Drop pruned articles from buffered refresh merges so the next flush
    /// doesn't resurrect what retention just removed.
    private func removeFromRefreshBuffer(_ removedIDsByFeed: [UUID: Set<UUID>]) {
        guard !refreshArticleBuffer.isEmpty else { return }
        for (feedID, removedIDs) in removedIDsByFeed {
            guard var buffered = refreshArticleBuffer[feedID] else { continue }
            let before = buffered.count
            buffered.removeAll { removedIDs.contains($0.id) }
            if buffered.count != before { refreshArticleBuffer[feedID] = buffered }
        }
    }

    /// Cache upkeep for a coalesced content-mutation flush: the same in-place
    /// patching `applyPointMutationToCaches` does per article, but one publish
    /// covers the whole batch. Content flags never reorder a list, so the
    /// value/location indexes stay clean — only topic membership (which
    /// arriving text can change) drops its fresh lists.
    private func applyBulkContentFlushToCaches(_ flushed: [Article]) {
        for topic in topics {
            sortedArticlesCache[.topic(topic.id)] = nil
        }
        for article in flushed {
            for key in Array(sortedArticlesCache.keys) {
                guard let index = sortedArticlesCache[key]?.firstIndex(where: { $0.id == article.id }) else { continue }
                sortedArticlesCache[key]?[index] = article
            }
            for key in Array(staleSortedArticlesCache.keys) {
                guard let index = staleSortedArticlesCache[key]?.firstIndex(where: { $0.id == article.id }) else { continue }
                staleSortedArticlesCache[key]?[index] = article
            }
            if !isArticleIndexDirty {
                // Same position, fresher value; the location entry survives.
                articleIndex[article.id] = article
            }
        }
        // An in-flight rebuild snapshotted the corpus before this flush; its
        // result must never be published over the patched state.
        if !sortedRebuildInFlight.isEmpty {
            sortedRebuildGeneration += 1
        }
    }

    private func applyPointMutationToCaches(_ mutation: PointMutation) {
        for selection in mutation.invalidatedSelections {
            sortedArticlesCache[selection] = nil
        }
        // Patch through the dictionary's `_modify` accessor so the array
        // buffer mutates in place. The old `guard var cached = …` shape held
        // a second reference during the write, forcing a full copy-on-write
        // clone of every cached selection per single-article mutation —
        // thousands of Article retains apiece, on the main actor, once per
        // completed content prewarm.
        for key in Array(sortedArticlesCache.keys) where !mutation.invalidatedSelections.contains(key) {
            guard let index = sortedArticlesCache[key]?.firstIndex(where: { $0.id == mutation.article.id }) else { continue }
            sortedArticlesCache[key]?[index] = mutation.article
        }
        // Patch the stale fallbacks too — including invalidated selections'.
        // They may be served while a rebuild is in flight and must reflect
        // read/star value changes immediately; membership corrections land
        // with the rebuild.
        for key in Array(staleSortedArticlesCache.keys) {
            guard let index = staleSortedArticlesCache[key]?.firstIndex(where: { $0.id == mutation.article.id }) else { continue }
            staleSortedArticlesCache[key]?[index] = mutation.article
        }
        // An in-flight rebuild snapshotted the corpus before this mutation;
        // its result must never be published over the patched state.
        if !sortedRebuildInFlight.isEmpty {
            sortedRebuildGeneration += 1
        }
        if mutation.indexWasCurrent {
            articleIndex[mutation.article.id] = mutation.article
            articleLocationIndex[mutation.article.id] = (mutation.feedID, mutation.index)
            isArticleIndexDirty = false
        } else {
            isArticleIndexDirty = true
        }
    }

    private func ensureSelectionValid() {
        guard let selection = selectedSidebarItem else {
            selectedSidebarItem = .list(FeedStore.allFeedsID)
            return
        }
        switch selection {
        case .feed(let id):
            if !feeds.contains(where: { $0.id == id }) {
                selectedSidebarItem = .list(FeedStore.allFeedsID)
            }
        case .list(let id):
            // Only the three smart lists use `.list` now.
            if id != FeedStore.allFeedsID,
               id != FeedStore.favoritesID,
               id != FeedStore.unreadID {
                selectedSidebarItem = .list(FeedStore.allFeedsID)
            }
        case .category(let name, let accountID):
            var candidates = feeds
            if let accountID {
                let key: UUID? = accountID == Account.localAccountID ? nil : accountID
                candidates = candidates.filter { $0.accountID == key }
            }
            let exists = (name == "Other")
                ? candidates.contains(where: { $0.categories.isEmpty })
                : candidates.contains(where: { $0.categories.contains(name) })
            if !exists {
                selectedSidebarItem = .list(FeedStore.allFeedsID)
            }
        case .account(let id):
            if accountsStore.account(for: id) == nil {
                selectedSidebarItem = .list(FeedStore.allFeedsID)
            }
        case .topic(let id):
            if !topics.contains(where: { $0.id == id }) {
                selectedSidebarItem = .list(FeedStore.allFeedsID)
            }
        case .radioBrowse, .radioStation, .radioCategory, .radioFavorites, .radioUserStations:
            // Media selections are validated by their own stores
            break
        }
    }
}

private struct SeedFeed: Codable {
    let name: String
    let category: String?
    let country: String?
    let site: String
    let feed_url: String
}
