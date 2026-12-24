import Foundation
import CloudKit
import CryptoKit
import SwiftUI
import Security
import os.log

/// Optional iCloud sync of feed subscriptions and per-article read/star state via
/// `CKSyncEngine` (macOS 14+). The existing on-disk JSON store stays the local
/// source of truth; this layer mirrors a compact subset to the user's *private*
/// CloudKit database and merges remote changes back.
///
/// Design guarantees that keep this safe to ship as an opt-in feature:
///  - Off by default. With sync disabled, no CloudKit code runs and the app
///    behaves exactly as before.
///  - When enabled but iCloud is unavailable (e.g. an ad-hoc-signed build with
///    no entitlement, or a signed-out account), it reports `.unavailable` and
///    does nothing destructive.
///  - Incoming changes only *update* read/star flags and add/update feeds; they
///    never delete locally cached articles.
@MainActor
final class CloudSyncManager: ObservableObject {
    /// The private CloudKit container. Must match the iCloud container configured
    /// in the signed build's entitlements + Apple Developer account. Set per
    /// build from `NEWSAPP_CLOUDKIT_CONTAINER` (Config/Signing.xcconfig) via the
    /// `NewsAppCloudKitContainer` Info.plist key; falls back to
    /// "iCloud." + bundle ID.
    static let containerID: String = {
        if let value = Bundle.main.object(forInfoDictionaryKey: "NewsAppCloudKitContainer") as? String,
           !value.isEmpty, !value.contains("$(") {
            return value
        }
        return "iCloud." + (Bundle.main.bundleIdentifier ?? "com.example.newsapp")
    }()
    private static let zoneName = "NewsAppSync"
    private static let stateDefaultsKey = "cloudSyncEngineState"
    /// Set once `stageAllForInitialSync` has run for the current enablement.
    /// Cleared by disable() and fullResync() so an explicit re-enable or
    /// resync stages the full library again; a routine launch never does.
    /// Internal: the +Engine account-change handler re-stages on sign-in.
    static let didStageInitialSyncKey = "cloudSyncDidStageInitialSync"

    enum Status: Equatable {
        case disabled
        case checking
        case unavailable(String)   // signed out, restricted, or not entitled
        case ready
        case syncing
        case error(String)
        case synced(Date)
    }

    @Published var status: Status = .disabled
    @Published private(set) var lastSyncDate: Date?
    @Published var alertError: String?
    var cloudAlertCoordinator: CloudAlertCoordinator?
    var cloudAlertSetupTask: Task<Void, Never>?
    var cloudAlertRetryTask: Task<Void, Never>?
    var deferredCloudAlerts: [CloudAlertIntent] = []
    var cloudAlertGeneration = 0

    /// Set once at app start so the manager can read the current feeds/articles
    /// and apply incoming changes.
    weak var feedStore: FeedStore?
    /// Memo for the send-side record index. CKSyncEngine asks for change
    /// batches repeatedly within one send cycle (~400 records apiece), and
    /// the index — every syncable feed plus a SHA-256 record name for every
    /// read/starred article — was rebuilt from scratch per batch on the main
    /// actor. Built once per cycle; cleared when a cycle starts or finishes.
    var cachedSendIndex: RecordIndex?
    /// Persisted unread+unstarred states awaiting upload (see ClearedStateRef).
    var clearedStates: [String: ClearedStateRef] = CloudSyncManager.loadClearedStates()
    /// This session's staged state record names → source identity. Memory
    /// only: after a relaunch, pending names missing here fall back to the
    /// full index build.
    var stagedStateRefs: [String: StagedStateRef] = [:]
    /// Set once at app start; sources the synced sidebar-arrangement prefs.
    weak var settings: SettingsStore?
    // nonisolated(unsafe): written once on the main actor, read only in deinit.
    nonisolated(unsafe) private var arrangementObserver: NSObjectProtocol?
    nonisolated(unsafe) private var radioChangedObserver: NSObjectProtocol?
    nonisolated(unsafe) private var radioRemovedObserver: NSObjectProtocol?

    deinit {
        if let obs = arrangementObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = radioChangedObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = radioRemovedObserver { NotificationCenter.default.removeObserver(obs) }
    }

    /// Fixed record name for the single sidebar-preferences record
    /// (category order, custom sidebar order, sort mode). Last writer wins.
    static let sidebarPrefsRecordName = "prefs_sidebar_v1"

    var sidebarPrefsRecordID: CKRecord.ID {
        CKRecord.ID(recordName: Self.sidebarPrefsRecordName, zoneID: zoneID)
    }

    /// Fixed record name for the single topics record (every saved topic as one
    /// JSON payload, like the sidebar prefs). Topics are few and tiny, so
    /// last-writer-wins on the whole set matches the other preference records.
    static let topicsRecordName = "prefs_topics_v1"

    var topicsRecordID: CKRecord.ID {
        CKRecord.ID(recordName: Self.topicsRecordName, zoneID: zoneID)
    }

    /// Fixed record name for the single filter-rules record — the topics
    /// pattern verbatim (one JSON payload, last writer wins, additions
    /// unioned when a fetch races a pending local save).
    static let filterRulesRecordName = "prefs_rules_v1"

    var filterRulesRecordID: CKRecord.ID {
        CKRecord.ID(recordName: Self.filterRulesRecordName, zoneID: zoneID)
    }

    /// Fixed record name for per-feed options (keyed by feed URL). Small
    /// map, last writer wins wholesale.
    static let feedOptionsRecordName = "prefs_feedoptions_v1"

    var feedOptionsRecordID: CKRecord.ID {
        CKRecord.ID(recordName: Self.feedOptionsRecordName, zoneID: zoneID)
    }

    func radioStationRecordID(streamURL: URL) -> CKRecord.ID {
        CKRecord.ID(recordName: stableID(streamURL.absoluteString, prefix: "radio_"), zoneID: zoneID)
    }

    let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.newsapp", category: "CloudSync")
    /// File log shared with FeedStore: CloudKit's own subsystem logging is
    /// os_log-only and effectively invisible on a deployed phone, which made
    /// the first cross-device sync failure undiagnosable. Key lifecycle
    /// events land in newsapp.log on both platforms.
    let fileLog = AppLogger.shared
    private lazy var container = CKContainer(identifier: Self.containerID)
    private var engine: CKSyncEngine?
    var canStartCloudAlerts: Bool { engine != nil }
    /// True while applying remote changes, so the FeedStore mutation hooks don't
    /// echo those changes straight back to the cloud.
    var isApplyingRemoteChanges = false
    /// True once a fetch cycle has completed since the current engine
    /// attach; gates arrangement staging (see sidebarArrangementChanged).
    var hasCompletedFetchThisAttach = false
    /// An arrangement change arrived before the first fetch; replay the
    /// stage when it completes.
    var pendingArrangementStage = false
    /// Set when a send cycle dropped record saves it will not retry (schema
    /// missing, permission failure, …). Without this, `markSynced` reported
    /// "Synced" after a cycle in which every record failed — which is how a
    /// never-deployed production schema went unnoticed from launch until the
    /// first second device tried to sync.
    var droppedSaveFailure: String?

    /// True while a manual `syncNow()` is in flight. Overlapping triggers (scene
    /// activation + the Settings "Sync Now" button) must not call
    /// fetchChanges()/sendChanges() concurrently, which trips a CloudKit
    /// precondition.
    private var isSyncing = false
    /// Last known server records (with change tags), used as the base when
    /// re-uploading so last-writer-wins conflicts resolve cleanly.
    var serverRecords: [CKRecord.ID: CKRecord] = [:]

    /// Guards enable() against overlapping invocations (see comment there).
    private var isEnabling = false

    var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
    }

    // MARK: - Lifecycle

    /// Turn sync on. Verifies the iCloud account first; only spins up the engine
    /// when an account is actually available.
    func enable() async {
        // Re-entrancy guard: the app-level `.task` that calls resumeIfEnabled can
        // re-run on scene identity changes, and `accountStatus()` below is a
        // suspension point — two overlapping calls would both pass the engine-nil
        // check and stage the full initial sync twice.
        guard !isEnabling, engine == nil else { return }
        isEnabling = true
        let generation = cloudAlertGeneration
        defer { isEnabling = false }
        status = .checking
        // CRITICAL: `CKContainer(identifier:)` traps (not throws) when the app
        // isn't entitled for the container — e.g. an ad-hoc/unsigned build. Verify
        // the entitlement is present before ever touching CloudKit.
        guard Self.isCloudKitEntitled else {
            status = .unavailable("iCloud sync needs a signed build with the iCloud capability enabled.")
            fileLog.error("Cloud sync enable failed: build not entitled")
            return
        }
        do {
            let accountStatus = try await container.accountStatus()
            guard accountStatus == .available else {
                status = .unavailable(Self.message(for: accountStatus))
                fileLog.error("Cloud sync enable failed: account status=\(accountStatus.rawValue)")
                return
            }
        } catch {
            // Most common in an unsigned/unentitled build: report, don't crash.
            status = .unavailable("iCloud isn't available in this build. Sign in to iCloud and use a signed build.")
            fileLog.error("Cloud sync enable failed: accountStatus error=\(error.localizedDescription)")
            return
        }
        guard !Task.isCancelled, generation == cloudAlertGeneration else { return }
        fileLog.log("Cloud sync engine starting hasSavedState=\(loadState() != nil)")
        // Established devices (saved engine state) stage arrangements
        // immediately — their local edit is the newest intent and the
        // pending-save skip protects it from the next fetch. Only a fresh
        // enablement defers until the cloud's arrangement has arrived once.
        hasCompletedFetchThisAttach = loadState() != nil
        pendingArrangementStage = false
        startEngine()
        // Ensure the custom record zone exists before any records target it.
        engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        // Initial staging runs ONCE per enable, not once per launch. It used
        // to run at every engine start: ~67 records staged, all conflicting
        // server-side ("record to insert already exists"), all merged and
        // re-saved — which advanced their server change tags, so the next
        // fetch re-delivered the whole roster as modifications. Every cold
        // launch paid a full upload+download of the library plus the
        // main-actor record materialization and re-apply. Incremental
        // changes flow through their own staging paths; the engine's
        // persisted state carries anything staged-but-unsent across
        // relaunches.
        if !UserDefaults.standard.bool(forKey: Self.didStageInitialSyncKey) {
            stageAllForInitialSync()
            UserDefaults.standard.set(true, forKey: Self.didStageInitialSyncKey)
        }
        startCloudAlertCoordination()
        sweepOwnTopicAlerts()
        status = .ready
        // Deliberately no manual fetchChanges()/sendChanges() here. With
        // automaticallySync the engine uploads the staged changes and performs the
        // first fetch on its own. Calling those methods during setup (or from a
        // delegate callback) trips a CloudKit precondition and crashes on first
        // enable. Sync status is driven by the engine's lifecycle events; see
        // handleEvent / markSynced.
    }

    /// Reflect a completed engine sync cycle (fetch or send) in the UI. Called
    /// from the CKSyncEngine did-fetch / did-send events in the +Engine
    /// extension. Lives here so it can update `lastSyncDate` (private setter).
    func markSynced(applyPending: Bool) {
        if applyPending {
            feedStore?.applyPendingRemoteStates()
            // First completed fetch since the engine attached: arrangement
            // staging is safe now, and one may have been deferred (see
            // sidebarArrangementChanged).
            hasCompletedFetchThisAttach = true
            if pendingArrangementStage {
                pendingArrangementStage = false
                sidebarArrangementChanged()
            }
        }
        lastSyncDate = Date()
        // A completed cycle clears any earlier error: launch-time sends can
        // transiently fail (the manual sync racing the automatic
        // one) and preserving the error made it stick on screen until the
        // user hit Sync Now, even though sync had already recovered. A real,
        // persisting problem re-surfaces on the next failed cycle.
        // Exception: a cycle that dropped saves is a failure, not a sync —
        // report it instead. Re-armed by the next failing cycle.
        if let dropped = droppedSaveFailure {
            droppedSaveFailure = nil
            status = .error(dropped)
        } else {
            status = .synced(Date())
        }
    }

    /// One owner per record (PRD §6.5): CloudKit syncs the local account's
    /// feeds and article state only. Service-account records are excluded
    /// from every push path — their sync channel is the service itself, and
    /// mirroring them here would create two writers for the same state.
    /// Every staging/materializing site funnels through this filter.
    ///
    /// Synthetic website feeds are local-account feeds too. Their extraction
    /// recipe travels with the Feed record, so subscriptions and article
    /// state follow the user just like RSS sources.
    static func cloudSyncableFeeds(_ feeds: [Feed]) -> [Feed] {
        feeds.filter { $0.accountID == nil }
    }

    /// Stage the full local state (all feeds + every read/starred article) so the
    /// first sync after enabling uploads everything. The engine only actually
    /// sends what the server doesn't already have.
    func stageAllForInitialSync() {
        guard let engine, let store = feedStore else { return }
        var changes: [CKSyncEngine.PendingRecordZoneChange] = Self.cloudSyncableFeeds(store.feeds).map {
            .saveRecord(feedRecordID(for: $0))
        }
        for article in store.readOrStarredArticlesForSync() {
            if let id = articleStateRecordID(for: article) { changes.append(.saveRecord(id)) }
        }
        // Only stage the arrangement record when this device actually has a
        // custom arrangement: a fresh device staging its defaults would race
        // an empty layout over an established one via last-writer-wins
        // (same rule as topics below).
        if let settings, settings.hasCustomSidebarArrangement {
            changes.append(.saveRecord(sidebarPrefsRecordID))
        }
        // Only stage topics when there are some: a freshly-enabled second
        // device with no topics must not race an empty set over the first
        // device's topics via last-writer-wins.
        if !store.topics.isEmpty {
            changes.append(.saveRecord(topicsRecordID))
        }
        // Same empty-set rule for rules and per-feed options.
        if !store.filterRules.isEmpty {
            changes.append(.saveRecord(filterRulesRecordID))
        }
        if !store.feedOptionsByURL.isEmpty {
            changes.append(.saveRecord(feedOptionsRecordID))
        }
        for station in RadioStore.shared.userStations {
            changes.append(.saveRecord(radioStationRecordID(streamURL: station.streamURL)))
        }
        if !changes.isEmpty {
            fileLog.log("Cloud sync staged initial count=\(changes.count)")
            engine.state.add(pendingRecordZoneChanges: changes)
        }
    }

    // MARK: - Topic alert push (PRD §3.2)

    #if DEBUG
    /// Physical-device acceptance hook. It is compiled out of shipping builds
    /// and still uses the normal coordinator, CloudKit transaction, and local
    /// notification path. Supply a unique, non-production ref for every run:
    /// `-emitCloudAlertRefs launch-v2-...[,launch-v2-...]`.
    func publishDebugTopicAlert(refsArgument: String, title: String?, feedName: String? = nil) {
        let refs = refsArgument.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard !refs.isEmpty, Set(refs).count == refs.count else {
            fileLog.error("DEBUG cloud alert trigger rejected: refs must be non-empty and unique")
            return
        }
        let owner: (id: UUID, name: String, isFeed: Bool, feedURL: String)
        if let feedName {
            guard let feedStore else {
                fileLog.error("DEBUG cloud alert feed trigger rejected: library is unavailable")
                return
            }
            let matches = feedStore.feeds.filter { $0.name == feedName }
            guard matches.count == 1, let feed = matches.first else {
                let reason = matches.isEmpty ? "no exact matching feed" : "ambiguous exact feed matches=\(matches.count)"
                fileLog.error("DEBUG cloud alert feed trigger rejected: \(reason)")
                return
            }
            owner = (feed.id, feed.name, true, feed.feedURL.absoluteString)
        } else {
            owner = (UUID(), "Push Test", false, "")
        }
        let operationID = UUID()
        let headline = (title ?? "Coordinated notification test")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stories = refs.map { ref in
            CloudAlertStory(ref: ref, aliases: [ref],
                            title: headline.isEmpty ? "Coordinated notification test" : headline,
                            articleID: nil, feedURL: owner.feedURL)
        }
        let now = Date()
        let intent = CloudAlertIntent(id: operationID, sourceInstallationID: Self.alertInstallationID,
            ownerID: owner.id, ownerName: owner.name, isFeed: owner.isFeed, stories: stories,
            createdAt: now, expiresAt: now.addingTimeInterval(2 * 60 * 60))
        fileLog.log("DEBUG cloud alert enqueue operation=\(operationID.uuidString) source=\(intent.sourceInstallationID) refs=\(refs.joined(separator: ","))")
        if let cloudAlertCoordinator { cloudAlertCoordinator.enqueue(intent) }
        else { deferredCloudAlerts.append(intent) }
        startCloudAlertCoordination()
    }
    #endif

    /// Stage deletions for own alerts past retention. Called from enable().
    /// The ledger is written by CKCloudAlertDatabase after each successful
    /// atomic claim/event save (see OwnedAlertRecordLedger).
    func sweepOwnTopicAlerts() {
        guard let engine else { return }
        let expired = OwnedAlertRecordLedger.takeExpired()
        guard !expired.isEmpty else { return }
        fileLog.log("Cloud alert sweep deleting own records count=\(expired.count)")
        engine.state.add(pendingRecordZoneChanges: expired.map {
            .deleteRecord(CKRecord.ID(recordName: $0, zoneID: zoneID))
        })
    }

    /// Stage the topics record. Called by FeedStore whenever a topic is added,
    /// edited, or removed.
    func topicsChanged() {
        guard let engine, !isApplyingRemoteChanges else { return }
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(topicsRecordID)])
    }

    /// Stage the filter-rules record. Called by FeedStore on any rule change.
    func filterRulesChanged() {
        guard let engine, !isApplyingRemoteChanges else { return }
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(filterRulesRecordID)])
    }

    /// Stage the per-feed options record.
    func feedOptionsChanged() {
        guard let engine, !isApplyingRemoteChanges else { return }
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(feedOptionsRecordID)])
    }

    /// Stage the sidebar-arrangement prefs record. Called via the
    /// .sidebarArrangementChanged notification posted by SettingsStore.
    ///
    /// Deferred until the first fetch cycle has completed: on a fresh
    /// enablement, an arrangement tweak made before the cloud prefs arrive
    /// would stage — and upload — this device's defaults over the arrangement
    /// the user built on their other device. The pending flag replays the
    /// stage as soon as the first fetch lands.
    func sidebarArrangementChanged() {
        guard let engine, !isApplyingRemoteChanges else { return }
        guard hasCompletedFetchThisAttach else {
            pendingArrangementStage = true
            return
        }
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(sidebarPrefsRecordID)])
    }

    func observeSidebarArrangement() {
        guard arrangementObserver == nil else { return }
        arrangementObserver = NotificationCenter.default.addObserver(
            forName: .sidebarArrangementChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sidebarArrangementChanged() }
        }
        radioChangedObserver = NotificationCenter.default.addObserver(
            forName: .userRadioStationChanged, object: nil, queue: .main
        ) { [weak self] note in
            let station = note.object as? RadioStation
            MainActor.assumeIsolated {
                guard let self, let station, let engine = self.engine, !self.isApplyingRemoteChanges else { return }
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(self.radioStationRecordID(streamURL: station.streamURL))])
            }
        }
        radioRemovedObserver = NotificationCenter.default.addObserver(
            forName: .userRadioStationRemoved, object: nil, queue: .main
        ) { [weak self] note in
            let station = note.object as? RadioStation
            MainActor.assumeIsolated {
                guard let self, let station, let engine = self.engine, !self.isApplyingRemoteChanges else { return }
                engine.state.add(pendingRecordZoneChanges: [.deleteRecord(self.radioStationRecordID(streamURL: station.streamURL))])
            }
        }
    }

    /// True until the sync engine has ever persisted state on this device —
    /// the only window in which the iOS starter-pack purge is safe. After a
    /// disable/re-enable cycle the old change token survives, so a purge
    /// would empty the library with no re-download to refill it.
    var hasNeverSynced: Bool {
        UserDefaults.standard.data(forKey: Self.stateDefaultsKey) == nil
    }

    /// Stop syncing. Leaves the data in iCloud intact (so re-enabling restores
    /// it); just tears down the local engine.
    func disable() {
        stopCloudAlertCoordination()
        engine = nil
        status = .disabled
        // Re-enabling is a fresh enablement: stage the full library again.
        UserDefaults.standard.removeObject(forKey: Self.didStageInitialSyncKey)
    }

    /// Restore the engine on launch if the user previously had sync on.
    func resumeIfEnabled(_ enabled: Bool) async {
        guard enabled else { stopCloudAlertCoordination(); status = .disabled; return }
        await enable()
    }

    private func startEngine() {
        guard engine == nil else { return }
        var configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: loadState(),
            delegate: self
        )
        configuration.automaticallySync = true
        engine = CKSyncEngine(configuration)
    }

    // MARK: - Triggers

    func syncNow() async {
        startCloudAlertCoordination()
        cloudAlertCoordinator?.resume()
        // Only one manual sync at a time; overlapping calls (scene activation and
        // the Settings "Sync Now" button) must not hit fetch/sendChanges together.
        // Also a no-op while the engine isn't running or still verifying the
        // account (.checking). `.ready` deliberately does NOT block anymore:
        // on iOS the engine's automatic first cycle can be deferred long
        // enough that a just-enabled device sat empty with a dead Sync Now
        // button. The launch-race send error this guard once suppressed is
        // transient and already cleared by the next completed cycle (see
        // markSynced).
        guard let engine, !isSyncing else { return }
        if case .checking = status { return }
        isSyncing = true
        defer { isSyncing = false }
        status = .syncing
        do {
            try await engine.fetchChanges()
            feedStore?.applyPendingRemoteStates()
            try await engine.sendChanges()
            lastSyncDate = Date()
            status = .synced(Date())
            fileLog.log("Cloud sync manual cycle ok feeds=\(feedStore?.feeds.count ?? -1)")
        } catch {
            logger.error("sync failed: \(error.localizedDescription)")
            fileLog.error("Cloud sync manual cycle failed: \(error.localizedDescription)")
            status = .error(error.localizedDescription)
        }
    }

    /// Throw away the engine's persisted change tokens and pull the zone from
    /// scratch. The escape hatch for a device whose token advanced past
    /// records it failed to apply — without this, those records never arrive
    /// again and the device sits permanently out of step.
    func fullResync() async {
        fileLog.log("Cloud sync full resync requested")
        engine = nil
        UserDefaults.standard.removeObject(forKey: Self.stateDefaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.didStageInitialSyncKey)
        serverRecords.removeAll()
        status = .disabled
        await enable()
        await syncNow()
    }

    // MARK: - Local change hooks (called by FeedStore)

    /// Stage the given feeds for upload. Callers must pass only the feeds that
    /// actually changed: `materialize()` stamps a fresh `updatedAt` on every
    /// record it builds, so a staged feed is always a real upload. Staging the
    /// whole library on a one-feed edit re-uploads every feed record — at large
    /// feed counts that's thousands of CKRecord saves per toggle, burning the
    /// CloudKit request quota for nothing.
    func feedsChanged(_ changedFeeds: [Feed]) {
        guard let engine, !isApplyingRemoteChanges else { return }
        // Service-account feeds never stage (one owner per record, see
        // cloudSyncableFeeds).
        let changes = Self.cloudSyncableFeeds(changedFeeds)
            .map { CKSyncEngine.PendingRecordZoneChange.saveRecord(feedRecordID(for: $0)) }
        guard !changes.isEmpty else { return }
        engine.state.add(pendingRecordZoneChanges: changes)
    }

    func feedRemoved(feedURL: URL) {
        guard let engine, !isApplyingRemoteChanges else { return }
        engine.state.add(pendingRecordZoneChanges: [.deleteRecord(feedStateRecordID(forFeedURL: feedURL))])
    }

    /// Stage a single article's read/star state.
    func articleStateChanged(_ article: Article) {
        articleStatesChanged([article])
    }

    /// Stage many at once (e.g. Mark All as Read).
    func articleStatesChanged(_ articles: [Article]) {
        guard let engine, !isApplyingRemoteChanges else { return }
        var changes: [CKSyncEngine.PendingRecordZoneChange] = []
        var clearedChanged = false
        for article in articles {
            guard let staged = stagedStateRef(for: article) else { continue }
            stagedStateRefs[staged.recordName] = staged.ref
            // An unread+unstarred article drops out of the read-or-starred
            // send index; remember its identity on disk so the staged save
            // can still materialize after a relaunch (see buildRecordIndex).
            if !article.isRead && !article.isStarred {
                clearedStates[staged.recordName] = ClearedStateRef(feedURL: staged.ref.feedURL, ref: staged.ref.ref)
                clearedChanged = true
            } else if clearedStates.removeValue(forKey: staged.recordName) != nil {
                clearedChanged = true
            }
            changes.append(.saveRecord(CKRecord.ID(recordName: staged.recordName, zoneID: zoneID)))
        }
        if clearedChanged { saveClearedStates() }
        guard !changes.isEmpty else { return }
        engine.state.add(pendingRecordZoneChanges: changes)
    }

    // MARK: - Cleared (unread + unstarred) article states

    /// Identity of an article state record whose latest local value is
    /// unread and unstarred. Such states vanish from the read-or-starred send
    /// index, and after a relaunch the in-memory server-record cache is empty,
    /// so without this map their staged saves were silently dropped and the
    /// mark-unread never reached iCloud. Persisted; pruned once the save lands.
    struct ClearedStateRef: Codable, Equatable {
        let feedURL: URL
        let ref: String
    }

    /// Where a state record name came from, remembered at staging time so a
    /// send cycle can materialize just the pending records instead of hashing
    /// every read/starred article in the library (see currentSendIndex).
    struct StagedStateRef: Equatable {
        let feedURL: URL
        let ref: String
        let articleID: UUID
    }

    static let clearedStatesDefaultsKey = "cloudSyncClearedArticleStates"

    static func loadClearedStates(defaults: UserDefaults = .standard) -> [String: ClearedStateRef] {
        guard let data = defaults.data(forKey: clearedStatesDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: ClearedStateRef].self, from: data) else { return [:] }
        return decoded
    }

    func saveClearedStates() {
        if clearedStates.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.clearedStatesDefaultsKey)
        } else if let data = try? JSONEncoder().encode(clearedStates) {
            UserDefaults.standard.set(data, forKey: Self.clearedStatesDefaultsKey)
        }
    }

    /// Drop cleared entries whose save CloudKit confirmed.
    func pruneClearedStates(savedRecordNames: some Sequence<String>) {
        var changed = false
        for name in savedRecordNames {
            if clearedStates.removeValue(forKey: name) != nil { changed = true }
        }
        if changed { saveClearedStates() }
    }

    private func stagedStateRef(for article: Article) -> (recordName: String, ref: StagedStateRef)? {
        guard let feed = feedStore?.feed(withID: article.feedID),
              feed.accountID == nil else { return nil }
        let ref = article.externalID.isEmpty ? (article.link?.absoluteString ?? "") : article.externalID
        guard !ref.isEmpty else { return nil }
        return (recordName(feedURL: feed.feedURL, articleRef: ref),
                StagedStateRef(feedURL: feed.feedURL, ref: ref, articleID: article.id))
    }

    // MARK: - State serialization

    private func loadState() -> CKSyncEngine.State.Serialization? {
        guard let data = UserDefaults.standard.data(forKey: Self.stateDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    func persist(state: CKSyncEngine.State.Serialization) {
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.stateDefaultsKey)
        }
    }

    func cacheServerRecord(_ record: CKRecord) {
        serverRecords[record.recordID] = record
    }

    /// Tear down the engine after an iCloud account change; the user re-enables to
    /// reattach to the new account.
    func engineDidDetachAfterAccountChange() {
        stopCloudAlertCoordination()
        engine = nil
        UserDefaults.standard.removeObject(forKey: Self.stateDefaultsKey)
        // The new account's private database has none of this library;
        // without clearing the staging flag the next enable() skips
        // stageAllForInitialSync and the cloud stays empty while the UI
        // says "Synced".
        UserDefaults.standard.removeObject(forKey: Self.didStageInitialSyncKey)
    }

    func recordName(feedURL: URL) -> String {
        stableID(feedURL.absoluteString, prefix: "feed_")
    }

    func recordName(streamURL: URL) -> String {
        stableID(streamURL.absoluteString, prefix: "radio_")
    }

    func recordName(feedURL: URL, articleRef: String) -> String {
        stableID("\(feedURL.absoluteString)\u{1}\(articleRef)", prefix: "state_")
    }

    // MARK: - Helpers

    /// Whether this build actually carries the iCloud container entitlement.
    /// Creating a `CKContainer` without it crashes, so this gate must pass first.
    /// Ad-hoc/unsigned builds return false and sync stays unavailable.
    #if os(macOS)
    static let isCloudKitEntitled: Bool = {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil),
              let identifiers = value as? [String] else {
            return false
        }
        return identifiers.contains(containerID)
    }()
    #else
    /// SecTask entitlement reads don't exist on iOS; the build declares its
    /// CloudKit entitlement through a compile flag that project.yml sets
    /// alongside the entitlements file, so the two can't drift apart
    /// silently within that spec.
    #if CLOUDKIT_ENTITLED
    static let isCloudKitEntitled = true
    #else
    static let isCloudKitEntitled = false
    #endif
    #endif

    private static func message(for status: CKAccountStatus) -> String {
        switch status {
        case .available: return ""
        case .noAccount: return "Sign in to iCloud in System Settings to enable sync."
        case .restricted: return "iCloud is restricted on this device."
        case .couldNotDetermine: return "Couldn't reach iCloud. Try again later."
        case .temporarilyUnavailable: return "iCloud is temporarily unavailable."
        @unknown default: return "iCloud isn't available."
        }
    }

    private func stableID(_ source: String, prefix: String) -> String {
        let digest = SHA256.hash(data: Data(source.utf8))
        return prefix + HexEncoding.string(digest)
    }

    private func feedRecordID(for feed: Feed) -> CKRecord.ID {
        CKRecord.ID(recordName: stableID(feed.feedURL.absoluteString, prefix: "feed_"), zoneID: zoneID)
    }

    private func feedStateRecordID(forFeedURL url: URL) -> CKRecord.ID {
        CKRecord.ID(recordName: stableID(url.absoluteString, prefix: "feed_"), zoneID: zoneID)
    }

    /// Device-independent identity for an article's state: its feed URL plus the
    /// feed-provided externalID (falling back to the link).
    private func articleStateKeySource(feedURL: URL, article: Article) -> String? {
        let ref = article.externalID.isEmpty ? (article.link?.absoluteString ?? "") : article.externalID
        guard !ref.isEmpty else { return nil }
        return "\(feedURL.absoluteString)\u{1}\(ref)"
    }

    private func articleStateRecordID(for article: Article) -> CKRecord.ID? {
        guard let feed = feedStore?.feed(withID: article.feedID),
              // A service-backed article's read/star state belongs to its
              // service (one owner per record); returning nil here keeps
              // every staging caller — single change, batch, initial sync —
              // from ever minting a CloudKit record for it.
              feed.accountID == nil,
              let source = articleStateKeySource(feedURL: feed.feedURL, article: article) else { return nil }
        return CKRecord.ID(recordName: stableID(source, prefix: "state_"), zoneID: zoneID)
    }
}
