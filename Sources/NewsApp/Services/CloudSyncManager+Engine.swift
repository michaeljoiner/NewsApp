import Foundation
import CloudKit

// MARK: - CKSyncEngine integration

extension CloudSyncManager: CKSyncEngineDelegate {

    // MARK: Sending

    /// Build the next batch of records to upload. CKSyncEngine hands us the
    /// pending record IDs; we materialize a CKRecord for each from the current
    /// local model (so we always send the latest values), starting from the last
    /// known server record when we have one (preserves the change tag).
    nonisolated func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        // Include every pending change: the batch builder turns .saveRecord into
        // an upload (via the provider) and .deleteRecord into a deletion. Filtering
        // to saves only would silently drop feed deletions.
        let pending = syncEngine.state.pendingRecordZoneChanges
        guard !pending.isEmpty else { return nil }

        let index = await currentSendIndex(pending: pending)

        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { [weak self] recordID in
            guard let self else { return nil }
            return await self.materialize(recordID: recordID, index: index)
        }
    }

    private func currentSendIndex(pending: [CKSyncEngine.PendingRecordZoneChange]) -> RecordIndex {
        if let cachedSendIndex { return cachedSendIndex }
        let names = pending.compactMap { change -> String? in
            if case .saveRecord(let id) = change { return id.recordName }
            return nil
        }
        // Common case: every pending state record was staged this session,
        // so the index covers just those — no SHA-256 per read/starred
        // article in the library on the main actor. Anything unknown (e.g.
        // staged before a relaunch) takes the full build.
        let index = buildPendingRecordIndex(recordNames: names) ?? buildRecordIndex()
        cachedSendIndex = index
        return index
    }

    // MARK: Receiving

    nonisolated func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let event):
            // The serialization carries the change token, which advances past
            // records already applied to the in-memory model. Persisting it
            // before those changes (debounced ~750ms) reach disk meant an
            // app kill in between lost them for good: the token says they
            // were delivered, so the cloud never re-sends them. Flush first;
            // on a failed flush keep the previous token (the engine still
            // holds the current one in memory and emits another update later).
            await self.persistStateAfterFlush(event.stateSerialization)

        case .accountChange(let event):
            await self.handleAccountChange(event)

        case .fetchedRecordZoneChanges(let event):
            await self.applyFetched(modifications: event.modifications, deletions: event.deletions,
                                    syncEngine: syncEngine)

        case .sentRecordZoneChanges(let event):
            await self.handleSentChanges(event, syncEngine: syncEngine)

        case .didFetchChanges:
            // All fetched record changes have been applied; flush any article
            // states that arrived before their feed, and mark the sync fresh.
            await self.markSynced(applyPending: true)

        case .didSendChanges:
            await MainActor.run { self.cachedSendIndex = nil }
            await self.markSynced(applyPending: false)

        case .willSendChanges:
            // A new send cycle materializes from the current local model,
            // never from a previous cycle's memo.
            await MainActor.run { self.cachedSendIndex = nil }

        case .willFetchChanges,
             .fetchedDatabaseChanges, .sentDatabaseChanges,
             .willFetchRecordZoneChanges, .didFetchRecordZoneChanges:
            break

        @unknown default:
            break
        }
    }

    private func persistStateAfterFlush(_ serialization: CKSyncEngine.State.Serialization) async {
        if let feedStore, !(await feedStore.flushPendingPersistenceAsync()) {
            fileLog.error("Cloud sync state not persisted: library flush failed")
            return
        }
        persist(state: serialization)
    }

    // MARK: - Apply incoming

    private func applyFetched(modifications: [CKDatabase.RecordZoneChange.Modification],
                              deletions: [CKDatabase.RecordZoneChange.Deletion],
                              syncEngine: CKSyncEngine) {
        guard let feedStore else {
            // This drop is unrecoverable: the engine's change token advances
            // regardless, so these records will never be delivered again.
            // Must never fire — the app wires feedStore before enabling.
            fileLog.error("Cloud sync DROPPED \(modifications.count) fetched records: feedStore not wired")
            return
        }
        var counts: [String: Int] = [:]
        for modification in modifications {
            counts[modification.record.recordType, default: 0] += 1
        }
        fileLog.log("Cloud sync fetched mods=\(modifications.count) \(counts.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")) deletions=\(deletions.count)")
        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }

        // Record names this device holds staged-but-unsent saves for. Those
        // records keep their local values: applying the fetched copy first
        // would fold remote values into the local model, and the staged save
        // — materialized from local state — would then upload the clobbered
        // result (an offline star died exactly this way).
        let pendingSaves = Set(syncEngine.state.pendingRecordZoneChanges.compactMap { change -> String? in
            if case .saveRecord(let id) = change { return id.recordName }
            return nil
        })

        // Article states batch into one apply below: a first sync delivers
        // thousands of them, and per-record application cost one publish and
        // one sorted-cache invalidation each. Collecting also means states
        // whose Feed record rides the same fetch bind directly instead of
        // taking the pending-state detour.
        var articleStateChanges: [FeedStore.RemoteArticleStateChange] = []
        // Feeds batch the same way: applying them one record at a time cost
        // one @Published `feeds` write (plus its didSet dictionary rebuilds
        // and a persist) per record — a 63-feed fetch measured over a second
        // of main-thread hangs on device.
        var feedChanges: [FeedStore.RemoteFeedChange] = []
        for modification in modifications {
            let record = modification.record
            // Alert records are immutable transport receipts; the sync engine
            // never materializes them. Avoid retaining the entire claim history
            // in the library's server-record cache on every device.
            if record.recordType == CKCloudAlertDatabase.claimRecordType ||
                record.recordType == CKCloudAlertDatabase.eventRecordType { continue }
            // Cache before any skip: the pending save then materializes onto
            // the fetched server record and lands without a conflict retry.
            cacheServerRecord(record)
            if pendingSaves.contains(record.recordID.recordName) {
                // Local wins (see pendingSaves above). Topics and rules get
                // a union first so ones added on the other device survive
                // this device's pending upload.
                if record.recordID.recordName == Self.topicsRecordName,
                   let json = record["payload"] as? String,
                   let remote = try? JSONDecoder().decode([Topic].self, from: Data(json.utf8)) {
                    feedStore.mergeRemoteTopicAdditions(remote)
                }
                if record.recordID.recordName == Self.filterRulesRecordName,
                   let json = record["payload"] as? String,
                   let remote = try? JSONDecoder().decode([FilterRule].self, from: Data(json.utf8)) {
                    feedStore.mergeRemoteFilterRuleAdditions(remote)
                }
                if record.recordID.recordName == Self.feedOptionsRecordName,
                   let json = record["payload"] as? String,
                   let remote = try? JSONDecoder().decode([String: FeedStore.FeedOptions].self, from: Data(json.utf8)) {
                    feedStore.mergeRemoteFeedOptionAdditions(remote)
                }
                continue
            }
            switch record.recordType {
            case "Feed":
                if let change = remoteFeedChange(from: record) {
                    feedChanges.append(change)
                }
            case "ArticleState":
                if let change = articleStateChange(from: record) {
                    articleStateChanges.append(change)
                }
            case "Preference":
                applyPreferenceRecord(record)
            case "RadioStation":
                if let json = record["payload"] as? String,
                   let station = try? JSONDecoder().decode(RadioStation.self, from: Data(json.utf8)) {
                    RadioStore.shared.applyRemoteUserStation(station)
                }
            default:
                break
            }
        }
        feedStore.applyRemoteFeeds(feedChanges)
        if let settings { resolvePendingFeedOrderURLs(in: settings) }
        feedStore.applyRemoteArticleStates(articleStateChanges)

        for deletion in deletions where deletion.recordType == "RadioStation" {
            // Same live-derivation rule as feed deletions: match the hash
            // against current stations, never a cache.
            if let station = RadioStore.shared.userStations.first(where: {
                recordName(streamURL: $0.streamURL) == deletion.recordID.recordName
            }) {
                RadioStore.shared.applyRemoteUserStationRemoval(streamURL: station.streamURL)
            }
            serverRecords[deletion.recordID] = nil
        }

        for deletion in deletions where deletion.recordType == "Feed" {
            // We only act on feed deletions; article-state deletions just mean the
            // article reverted to default (unread/unstarred), which is harmless to
            // leave as-is locally.
            //
            // A deletion event carries only the record ID, but the recordName is
            // a stable hash of the feed URL, so match against the live feed list.
            // This must NOT rely on a cache built while fetching feed records:
            // the engine's persisted change token means unchanged records are
            // never re-fetched after a relaunch, so such a cache starts empty
            // and deletions would be silently dropped, permanently orphaning
            // the feed on this device.
            if let feed = feedStore.feeds.first(where: {
                recordName(feedURL: $0.feedURL) == deletion.recordID.recordName
            }) {
                feedStore.removeRemoteFeed(feedURL: feed.feedURL)
            }
            serverRecords[deletion.recordID] = nil
        }
    }

    private func remoteFeedChange(from record: CKRecord) -> FeedStore.RemoteFeedChange? {
        guard let urlString = record["feedURL"] as? String, let url = URL(string: urlString) else { return nil }
        let sourceKindRaw = record["sourceKind"] as? String
        // `gdeltConfig` predates a generic source-config field in the
        // production schema. Source kinds are mutually exclusive, so it is a
        // safe tagged-union slot for GDELT queries and website recipes.
        let legacySourceConfigJSON = record["gdeltConfig"] as? String
        return FeedStore.RemoteFeedChange(
            feedURL: url,
            name: record["name"] as? String,
            categories: record["categories"] as? [String] ?? [],
            isEnabled: (record["isEnabled"] as? Int ?? 1) == 1,
            siteURL: (record["siteURL"] as? String).flatMap(URL.init(string:)),
            iconURL: (record["iconURL"] as? String).flatMap(URL.init(string:)),
            country: record["country"] as? String,
            sourceKindRaw: sourceKindRaw,
            gdeltConfigJSON: sourceKindRaw == FeedSourceKind.gdelt.rawValue ? legacySourceConfigJSON : nil,
            polymarketConfigJSON: record["polymarketConfig"] as? String,
            scrapedConfigJSON: sourceKindRaw == FeedSourceKind.scraped.rawValue ? legacySourceConfigJSON : nil
        )
    }

    private func articleStateChange(from record: CKRecord) -> FeedStore.RemoteArticleStateChange? {
        guard let urlString = record["feedURL"] as? String, let url = URL(string: urlString),
              let ref = record["articleRef"] as? String else { return nil }
        var snapshot: FeedStore.RemoteArticleSnapshot?
        if let title = record["title"] as? String, !title.isEmpty {
            snapshot = FeedStore.RemoteArticleSnapshot(
                title: title,
                summary: record["summary"] as? String,
                contentText: record["contentText"] as? String,
                link: (record["link"] as? String).flatMap(URL.init(string:)),
                author: record["author"] as? String,
                publishedAt: record["publishedAt"] as? Date,
                imageURL: (record["articleImageURL"] as? String).flatMap(URL.init(string:))
            )
        }
        return FeedStore.RemoteArticleStateChange(
            feedURL: url,
            articleRef: ref,
            isRead: (record["isRead"] as? Int ?? 0) == 1,
            isStarred: (record["isStarred"] as? Int ?? 0) == 1,
            snapshot: snapshot
        )
    }

    /// Preference records (sidebar arrangement, topics): last writer wins,
    /// wholesale.
    func applyPreferenceRecord(_ record: CKRecord) {
        switch record.recordID.recordName {
        case Self.sidebarPrefsRecordName:
            guard let settings else { return }
            if let order = record["categoryOrder"] as? String, order != settings.customCategoryOrderJSON {
                settings.customCategoryOrderJSON = order
            }
            if let order = record["sidebarItemOrder"] as? String, order != settings.customSidebarItemOrderJSON {
                settings.customSidebarItemOrderJSON = order
            }
            if let order = record["categoryOrderByAccount"] as? String, order != settings.customCategoryOrderByAccountJSON {
                settings.customCategoryOrderByAccountJSON = order
            }
            if let order = record["feedOrder"] as? String {
                applyPortableFeedOrder(order, to: settings)
            }
            if let order = record["accountOrder"] as? String, order != settings.customAccountOrderJSON {
                settings.customAccountOrderJSON = order
            }
            if let mode = record["sidebarSortMode"] as? String,
               let parsed = SidebarSortMode(rawValue: mode), parsed != settings.sidebarSortMode {
                settings.applyRemoteSidebarSortMode(parsed)
            }
        case Self.topicsRecordName:
            guard let feedStore,
                  let json = record["payload"] as? String,
                  let remote = try? JSONDecoder().decode([Topic].self, from: Data(json.utf8)) else { return }
            feedStore.applyRemoteTopics(remote)
        case Self.filterRulesRecordName:
            guard let feedStore,
                  let json = record["payload"] as? String,
                  let remote = try? JSONDecoder().decode([FilterRule].self, from: Data(json.utf8)) else { return }
            feedStore.applyRemoteFilterRules(remote)
        case Self.feedOptionsRecordName:
            guard let feedStore,
                  let json = record["payload"] as? String,
                  let remote = try? JSONDecoder().decode([String: FeedStore.FeedOptions].self, from: Data(json.utf8)) else { return }
            feedStore.applyRemoteFeedOptions(remote)
        default:
            break
        }
    }

    // MARK: - Feed order portability
    //
    // Local storage keys feed order by Feed.id, a UUID each device mints for
    // itself (feed records are keyed by URL and don't carry it). On the wire
    // the order is therefore expressed in feed URLs. Only the local account's
    // keys sync: service-account UUIDs and their feeds are device-local.

    private var localFeedOrderKeyPrefix: String { Account.localAccountID.uuidString + "\u{1}" }

    /// Local `customFeedOrderByCategory` -> JSON with feed URLs in place of ids.
    func portableFeedOrderJSON(_ map: [String: [String]]) -> String {
        let urlByID: [String: String] = Dictionary(
            (feedStore?.feeds ?? []).filter { $0.accountID == nil }.map { ($0.id.uuidString, $0.feedURL.absoluteString) },
            uniquingKeysWith: { first, _ in first })
        var out: [String: [String]] = [:]
        for (key, ids) in map where key.hasPrefix(localFeedOrderKeyPrefix) {
            out[key] = ids.map { urlByID[$0] ?? $0 }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(out), let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    /// Maps URL entries to local feed ids. Legacy UUID entries pass through,
    /// and entries matching no local feed yet are kept verbatim so they can
    /// resolve once the feed record arrives.
    private func localizedFeedOrder(_ ids: [String]) -> [String] {
        let feeds = (feedStore?.feeds ?? []).filter { $0.accountID == nil }
        let idByURL = Dictionary(feeds.map { ($0.feedURL.absoluteString, $0.id.uuidString) }, uniquingKeysWith: { first, _ in first })
        return ids.map { idByURL[$0] ?? $0 }
    }

    func applyPortableFeedOrder(_ json: String, to settings: SettingsStore) {
        guard let remote = try? JSONDecoder().decode([String: [String]].self, from: Data(json.utf8)) else { return }
        // Device-local service-account entries stay as they are; the remote
        // set replaces the local account's entries wholesale.
        var merged = settings.customFeedOrderByCategory.filter { !$0.key.hasPrefix(localFeedOrderKeyPrefix) }
        for (key, ids) in remote where key.hasPrefix(localFeedOrderKeyPrefix) {
            merged[key] = localizedFeedOrder(ids)
        }
        settings.applyRemoteFeedOrder(merged)
    }

    /// Feed records apply after the prefs record in a fetch batch, so URL
    /// entries that couldn't resolve earlier get another pass here.
    func resolvePendingFeedOrderURLs(in settings: SettingsStore) {
        let current = settings.customFeedOrderByCategory
        var updated = current
        for (key, ids) in current where key.hasPrefix(localFeedOrderKeyPrefix) && ids.contains(where: { $0.contains("://") }) {
            updated[key] = localizedFeedOrder(ids)
        }
        if updated != current { settings.applyRemoteFeedOrder(updated) }
    }

    // MARK: - Sent / conflicts

    private func handleSentChanges(_ event: CKSyncEngine.Event.SentRecordZoneChanges, syncEngine: CKSyncEngine) {
        if !event.savedRecords.isEmpty || !event.failedRecordSaves.isEmpty {
            fileLog.log("Cloud sync sent saved=\(event.savedRecords.count) failed=\(event.failedRecordSaves.count)")
        }
        for saved in event.savedRecords {
            cacheServerRecord(saved)
        }
        // A cleared state that landed no longer needs its persisted identity.
        // Only when the saved values really are 0/0: a state re-read locally
        // after this batch materialized re-registered itself on staging.
        pruneClearedStates(savedRecordNames: event.savedRecords.lazy.filter {
            $0.recordType == "ArticleState" &&
                ($0["isRead"] as? Int ?? 0) == 0 && ($0["isStarred"] as? Int ?? 0) == 0
        }.map(\.recordID.recordName))
        // Staging-time identities are only needed until the save lands; a
        // re-stage after this point falls back to the full index build.
        for saved in event.savedRecords where saved.recordType == "ArticleState" {
            stagedStateRefs[saved.recordID.recordName] = nil
        }
        var retry: [CKSyncEngine.PendingRecordZoneChange] = []
        for failed in event.failedRecordSaves {
            logger.error("record save failed name=\(failed.record.recordID.recordName, privacy: .public) type=\(failed.record.recordType, privacy: .public) code=\(failed.error.code.rawValue, privacy: .public) desc=\(failed.error.localizedDescription, privacy: .public)")
            fileLog.error("Cloud sync record save failed type=\(failed.record.recordType) code=\(failed.error.code.rawValue) desc=\(failed.error.localizedDescription)")
            switch failed.error.code {
            case .serverRecordChanged:
                // Last-writer-wins: keep the server's metadata, re-stage so the
                // next batch rebuilds from current local values on top of it.
                if let server = failed.error.serverRecord {
                    cacheServerRecord(server)
                    // Preference payloads are whole-set JSON: re-sending the
                    // local set verbatim would erase whatever the other
                    // device added. Fold the server's additions in first.
                    mergeConflictingPreference(server)
                }
                retry.append(.saveRecord(failed.record.recordID))
            case .zoneNotFound, .userDeletedZone:
                // The zone vanished server-side (user deleted the app's
                // iCloud data): recreate it — and re-stage the WHOLE library,
                // not just the record that happened to fail. Recreating with
                // only the failed record would leave the cloud a near-empty
                // shell that future devices would join from.
                serverRecords.removeAll()
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                UserDefaults.standard.removeObject(forKey: CloudSyncManager.didStageInitialSyncKey)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.stageAllForInitialSync()
                    UserDefaults.standard.set(true, forKey: CloudSyncManager.didStageInitialSyncKey)
                }
            default:
                // Not retried: surface it so the cycle can't report "Synced"
                // over dropped records (see droppedSaveFailure). Recovery
                // after the underlying cause is fixed is a full resync.
                droppedSaveFailure = "\(failed.record.recordType) upload failed: \(failed.error.localizedDescription)"
            }
        }
        if !retry.isEmpty {
            syncEngine.state.add(pendingRecordZoneChanges: retry)
        }
    }

    /// Union a conflicting server Preference payload into the local model
    /// before the retry re-materializes it. Local values of shared keys win
    /// (this device's pending edit is the newer intent). ArticleState
    /// conflicts stay last-writer-wins: the record carries no per-field
    /// change times, so a field-level merge can't tell which side changed.
    func mergeConflictingPreference(_ server: CKRecord) {
        guard let feedStore, server.recordType == "Preference",
              let json = server["payload"] as? String else { return }
        let data = Data(json.utf8)
        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }
        switch server.recordID.recordName {
        case Self.topicsRecordName:
            if let remote = try? JSONDecoder().decode([Topic].self, from: data) {
                feedStore.mergeRemoteTopicAdditions(remote)
            }
        case Self.filterRulesRecordName:
            if let remote = try? JSONDecoder().decode([FilterRule].self, from: data) {
                feedStore.mergeRemoteFilterRuleAdditions(remote)
            }
        case Self.feedOptionsRecordName:
            if let remote = try? JSONDecoder().decode([String: FeedStore.FeedOptions].self, from: data) {
                feedStore.mergeRemoteFeedOptionAdditions(remote)
            }
        default:
            break
        }
    }

    private func handleAccountChange(_ event: CKSyncEngine.Event.AccountChange) {
        switch event.changeType {
        case .signOut, .switchAccounts:
            serverRecords.removeAll()
            status = .unavailable("iCloud account changed. Re-enable sync to continue.")
            engineDidDetachAfterAccountChange()
        case .signIn:
            // Re-stage local state so it uploads to the newly signed-in account.
            // The engine (automaticallySync) performs the actual fetch/send — we
            // must not call fetch/sendChanges from within a delegate callback.
            // Flag-gated like enable(): this event can fire on engine start
            // for an account that never changed, and unconditional staging
            // here re-uploaded the whole roster (67 conflict-failed saves)
            // every launch. A genuinely new account arrives through
            // signOut/switchAccounts first, which detaches the engine; the
            // user re-enables, and disable() cleared the flag.
            fileLog.log("Cloud sync account change: signIn")
            if !UserDefaults.standard.bool(forKey: Self.didStageInitialSyncKey) {
                stageAllForInitialSync()
                UserDefaults.standard.set(true, forKey: Self.didStageInitialSyncKey)
            }
        @unknown default:
            break
        }
    }

    // MARK: - Materialize records to send

    func materialize(recordID: CKRecord.ID, index: RecordIndex) async -> CKRecord? {
        let base = serverRecords[recordID]
        // Retire any legacy fire-and-forget saves recovered from CKSyncEngine
        // state. V2 alerts exclusively use the atomic claims/event transaction.
        if recordID.recordName.hasPrefix("alert_") { return nil }

        if recordID.recordName.hasPrefix("radio_") {
            guard let station = RadioStore.shared.userStations.first(where: {
                recordName(streamURL: $0.streamURL) == recordID.recordName
            }) else { return nil }
            let record = base ?? CKRecord(recordType: "RadioStation", recordID: recordID)
            // Whole-station JSON payload: the model is small, Codable, and
            // versioned by the app; field-per-property buys nothing here.
            guard let payload = try? JSONEncoder().encode(station),
                  let json = String(data: payload, encoding: .utf8) else { return nil }
            record["payload"] = json as CKRecordValue
            record["streamURL"] = station.streamURL.absoluteString as CKRecordValue
            record["updatedAt"] = Date() as CKRecordValue
            return record
        }
        if recordID.recordName == Self.sidebarPrefsRecordName {
            guard let settings else { return nil }
            let record = base ?? CKRecord(recordType: "Preference", recordID: recordID)
            record["categoryOrder"] = settings.customCategoryOrderJSON as CKRecordValue
            record["sidebarItemOrder"] = settings.customSidebarItemOrderJSON as CKRecordValue
            record["categoryOrderByAccount"] = settings.customCategoryOrderByAccountJSON as CKRecordValue
            record["feedOrder"] = portableFeedOrderJSON(settings.customFeedOrderByCategory) as CKRecordValue
            record["accountOrder"] = settings.customAccountOrderJSON as CKRecordValue
            record["sidebarSortMode"] = settings.sidebarSortMode.rawValue as CKRecordValue
            record["updatedAt"] = Date() as CKRecordValue
            return record
        }
        if recordID.recordName == Self.topicsRecordName {
            guard let feedStore,
                  let payload = try? JSONEncoder().encode(feedStore.topics),
                  let json = String(data: payload, encoding: .utf8) else { return nil }
            let record = base ?? CKRecord(recordType: "Preference", recordID: recordID)
            record["payload"] = json as CKRecordValue
            record["updatedAt"] = Date() as CKRecordValue
            return record
        }
        if recordID.recordName == Self.filterRulesRecordName {
            guard let feedStore,
                  let payload = try? JSONEncoder().encode(feedStore.filterRules),
                  let json = String(data: payload, encoding: .utf8) else { return nil }
            let record = base ?? CKRecord(recordType: "Preference", recordID: recordID)
            record["payload"] = json as CKRecordValue
            record["updatedAt"] = Date() as CKRecordValue
            return record
        }
        if recordID.recordName == Self.feedOptionsRecordName {
            guard let feedStore,
                  let payload = try? JSONEncoder().encode(feedStore.feedOptionsByURL),
                  let json = String(data: payload, encoding: .utf8) else { return nil }
            let record = base ?? CKRecord(recordType: "Preference", recordID: recordID)
            record["payload"] = json as CKRecordValue
            record["updatedAt"] = Date() as CKRecordValue
            return record
        }
        if let feed = index.feeds[recordID.recordName] {
            let record = base ?? CKRecord(recordType: "Feed", recordID: recordID)
            record["feedURL"] = feed.feedURL.absoluteString as CKRecordValue
            record["name"] = feed.name as CKRecordValue
            record["categories"] = feed.categories as CKRecordValue
            record["isEnabled"] = (feed.isEnabled ? 1 : 0) as CKRecordValue
            record["siteURL"] = feed.siteURL?.absoluteString as CKRecordValue?
            record["iconURL"] = feed.iconURL?.absoluteString as CKRecordValue?
            record["country"] = feed.country as CKRecordValue?
            record["sourceKind"] = feed.sourceKind.rawValue as CKRecordValue
            // Query-driven sources are nothing without their configs — a
            // config-less GDELT/Polymarket feed errors on every refresh. The
            // receive side skips these kinds when the field is absent (old
            // uploader), so the pair round-trips or doesn't arrive at all.
            if feed.sourceKind == .gdelt || feed.sourceKind == .scraped {
                record["gdeltConfig"] = nil
            }
            if let config = feed.gdeltConfig,
               let data = try? JSONEncoder().encode(config),
               let json = String(data: data, encoding: .utf8) {
                record["gdeltConfig"] = json as CKRecordValue
            }
            // Feed source kinds are exclusive. Reuse the already-deployed
            // legacy source-config field for the scraped recipe so this works
            // in Production without waiting on a CloudKit schema rollout.
            if let config = feed.scrapedConfig,
               let data = try? JSONEncoder().encode(config),
               let json = String(data: data, encoding: .utf8) {
                record["gdeltConfig"] = json as CKRecordValue
            }
            if let config = feed.polymarketConfig,
               let data = try? JSONEncoder().encode(config),
               let json = String(data: data, encoding: .utf8) {
                record["polymarketConfig"] = json as CKRecordValue
            }
            record["updatedAt"] = Date() as CKRecordValue
            return record
        }
        // Fallback covers a state staged after this cycle's index was memoized.
        if let state = index.states[recordID.recordName]
            ?? (recordID.recordName.hasPrefix("state_")
                ? resolveStagedState(recordName: recordID.recordName,
                                     syncableFeedURLs: Set(index.feeds.values.map(\.feedURL)))
                : nil) {
            let record = base ?? CKRecord(recordType: "ArticleState", recordID: recordID)
            record["feedURL"] = state.feedURL.absoluteString as CKRecordValue
            record["articleRef"] = state.ref as CKRecordValue
            record["isRead"] = (state.isRead ? 1 : 0) as CKRecordValue
            record["isStarred"] = (state.isStarred ? 1 : 0) as CKRecordValue
            // Starred articles carry a content snapshot so a bookmark can
            // materialize on another device even after the article has aged
            // out of the feed. Non-starred states stay lean. The story text
            // lives in the content store now, so fetch it for the snapshot —
            // the wire format (a "contentText" field) is unchanged.
            if state.isStarred, let article = state.article {
                let bodyText = article.hasContentText
                    ? await feedStore?.articleContent(for: article.id)?.contentText
                    : nil
                record["title"] = article.title as CKRecordValue
                record["summary"] = article.summary.map { String($0.prefix(2_000)) } as CKRecordValue?
                // A nil bodyText only ever means "no body available on this
                // device": hasContentText is false when this device never
                // stored one, and the content store degrades to nil on a
                // missing/corrupt file. It never means the snapshot should
                // be removed. Writing nil here would null the field on the
                // cached server record and delete a snapshot another device
                // uploaded — so only assign when there is actual text, and
                // otherwise leave whatever the base server record carries.
                if let bodyText {
                    record["contentText"] = String(bodyText.prefix(40_000)) as CKRecordValue
                }
                record["link"] = article.link?.absoluteString as CKRecordValue?
                record["author"] = article.author as CKRecordValue?
                record["publishedAt"] = article.publishedAt as CKRecordValue?
                record["articleImageURL"] = article.imageURL?.absoluteString as CKRecordValue?
            }
            record["updatedAt"] = Date() as CKRecordValue
            return record
        }
        if recordID.recordName.hasPrefix("state_"), let base {
            // The index carries only read-or-starred articles, so an article
            // marked back to unread (and unstarred) vanishes from it and its
            // staged save would be dropped — the server would keep isRead=1
            // and revert the mark-unread on every other device. Clear the
            // flags on the cached server record instead. Snapshot fields on
            // the base are left as-is; an unstarred state simply ignores
            // them on receive.
            base["isRead"] = 0 as CKRecordValue
            base["isStarred"] = 0 as CKRecordValue
            base["updatedAt"] = Date() as CKRecordValue
            return base
        }
        return nil
    }

    /// Maps record names back to the local data they represent. Rebuilt per batch
    /// because record names are one-way hashes of (feedURL) / (feedURL+articleRef).
    struct RecordIndex {
        var feeds: [String: Feed] = [:]
        var states: [String: ArticleStateRef] = [:]
    }

    struct ArticleStateRef {
        let feedURL: URL
        let ref: String
        let isRead: Bool
        let isStarred: Bool
        /// Full local article, used to embed a snapshot for starred states.
        let article: Article?
    }

    private func buildRecordIndex() -> RecordIndex {
        var index = RecordIndex()
        guard let feedStore else { return index }
        // Local feeds only: even a stale staged change for a service-account
        // record can't materialize into an upload if the index never carries
        // it (one owner per record, see cloudSyncableFeeds).
        let syncableFeeds = CloudSyncManager.cloudSyncableFeeds(feedStore.feeds)
        let feedsByID = Dictionary(uniqueKeysWithValues: syncableFeeds.map { ($0.id, $0) })
        for feed in syncableFeeds {
            index.feeds[recordName(feedURL: feed.feedURL)] = feed
        }
        for article in feedStore.readOrStarredArticlesForSync() {
            guard let feed = feedsByID[article.feedID] else { continue }
            let ref = article.externalID.isEmpty ? (article.link?.absoluteString ?? "") : article.externalID
            guard !ref.isEmpty else { continue }
            index.states[recordName(feedURL: feed.feedURL, articleRef: ref)] =
                ArticleStateRef(feedURL: feed.feedURL, ref: ref, isRead: article.isRead,
                                isStarred: article.isStarred, article: article)
        }
        addClearedStates(to: &index, syncableFeedURLs: Set(syncableFeeds.map(\.feedURL)))
        return index
    }

    /// Unread+unstarred states awaiting upload. A read-or-starred entry for
    /// the same record (re-read since) always wins.
    private func addClearedStates(to index: inout RecordIndex, syncableFeedURLs: Set<URL>) {
        for (name, cleared) in clearedStates where index.states[name] == nil {
            guard syncableFeedURLs.contains(cleared.feedURL) else { continue }
            index.states[name] = ArticleStateRef(feedURL: cleared.feedURL, ref: cleared.ref,
                                                 isRead: false, isStarred: false, article: nil)
        }
    }

    /// Index covering only `recordNames`, or nil when any pending state
    /// record can't be resolved from this session's staging memo or the
    /// cleared map (the caller then builds the full index).
    func buildPendingRecordIndex(recordNames: [String]) -> RecordIndex? {
        guard let feedStore else { return nil }
        var index = RecordIndex()
        let syncableFeeds = CloudSyncManager.cloudSyncableFeeds(feedStore.feeds)
        for feed in syncableFeeds {
            index.feeds[recordName(feedURL: feed.feedURL)] = feed
        }
        let syncableFeedURLs = Set(syncableFeeds.map(\.feedURL))
        for name in recordNames where name.hasPrefix("state_") {
            guard let state = resolveStagedState(recordName: name, syncableFeedURLs: syncableFeedURLs) else {
                return nil
            }
            index.states[name] = state
        }
        return index
    }

    /// Current local value of a state record staged this session (or
    /// persisted as cleared), without scanning the library.
    func resolveStagedState(recordName name: String, syncableFeedURLs: Set<URL>) -> ArticleStateRef? {
        guard let feedStore else { return nil }
        if let staged = stagedStateRefs[name] {
            guard syncableFeedURLs.contains(staged.feedURL),
                  let article = feedStore.article(for: staged.articleID) else { return nil }
            let ref = article.externalID.isEmpty ? (article.link?.absoluteString ?? "") : article.externalID
            // The article's identity must still hash to this record.
            guard ref == staged.ref else { return nil }
            return ArticleStateRef(feedURL: staged.feedURL, ref: staged.ref, isRead: article.isRead,
                                   isStarred: article.isStarred, article: article)
        }
        if let cleared = clearedStates[name], syncableFeedURLs.contains(cleared.feedURL) {
            return ArticleStateRef(feedURL: cleared.feedURL, ref: cleared.ref,
                                   isRead: false, isStarred: false, article: nil)
        }
        return nil
    }
}
