import CloudKit
import Foundation
import Security

extension CloudSyncManager {
    static let alertSubscriptionID = "topic-alerts-v2"
    /// CloudKit permits at most three `desiredKeys` in a subscription push.
    /// These cover receiver bookkeeping directly: `ownerID` applies to both
    /// topic and feed events, refs preserve cross-device dedupe, and source
    /// preserves origin-echo withdrawal. Tap routing fetches the event record
    /// when it needs its topicID or feedURL.
    static let alertNotificationDesiredKeys: Set<String> = ["ownerID", "articleRefs", "sourceInstallationID"]

    #if DEBUG
    struct DebugCloudAlertLaunch: Equatable, Sendable {
        let refs: String
        let title: String?
        let feedName: String?
    }

    /// `UserDefaults`' argument domain is not consistently populated by
    /// physical-device launch tools. Parse the process vector directly so the
    /// acceptance hook behaves identically on Mac and iOS.
    static func debugCloudAlertLaunch(arguments: [String] = ProcessInfo.processInfo.arguments) -> DebugCloudAlertLaunch? {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag) else { return nil }
            let valueIndex = arguments.index(after: index)
            guard valueIndex < arguments.endIndex else { return nil }
            return arguments[valueIndex]
        }
        guard let refs = value(after: "-emitCloudAlertRefs")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !refs.isEmpty else { return nil }
        return DebugCloudAlertLaunch(refs: refs,
                                     title: value(after: "-emitCloudAlertTitle"),
                                     feedName: value(after: "-emitCloudAlertFeedName"))
    }
    #endif

    #if DEBUG && os(macOS)
    /// Seeds the per-user V2 query subscription in CloudKit Development so it
    /// can be promoted through the CloudKit Console. This deliberately never
    /// runs against Production and does not start the sync engine or stage
    /// application records.
    func bootstrapCloudAlertSubscriptionForDevelopment() async {
        let task = SecTaskCreateFromSelf(nil)
        let environment = task.flatMap {
            SecTaskCopyValueForEntitlement($0,
                "com.apple.developer.icloud-container-environment" as CFString, nil) as? String
        }
        guard environment == "Development" else {
            fileLog.error("DEBUG CloudKit alert bootstrap refused: signed container environment is \(environment ?? "missing"), not Development")
            return
        }
        guard Self.isCloudKitEntitled else {
            fileLog.error("DEBUG CloudKit alert bootstrap refused: build has no CloudKit entitlement")
            return
        }
        do {
            let container = CKContainer(identifier: Self.containerID)
            _ = try await container.userRecordID()
            let database = container.privateCloudDatabase
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
            try await Self.installAlertSubscription(in: database, zoneID: zoneID)
            fileLog.log("DEBUG CloudKit alert Development subscription bootstrap succeeded id=\(Self.alertSubscriptionID)")
        } catch {
            fileLog.error("DEBUG CloudKit alert Development subscription bootstrap failed: \(error.localizedDescription)")
        }
    }
    #endif

    var requiresCloudAlertCoordination: Bool {
        settings?.cloudSyncEnabled ?? (status != .disabled)
    }

    static var alertInstallationID: String {
        let key = "cloudAlertInstallationID_v2"
        if let value = UserDefaults.standard.string(forKey: key) { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    func enqueueCloudAlert(ownerID: UUID, name: String, isFeed: Bool, stories: [CloudAlertStory]) {
        guard requiresCloudAlertCoordination, canStartCloudAlerts, !stories.isEmpty else { return }
        deferredCloudAlerts.removeAll { $0.expiresAt <= Date() }
        var seen = Set(deferredCloudAlerts.flatMap { $0.stories.map(\.ref) })
        let unique = stories.filter { seen.insert($0.ref).inserted }
        let now = Date()
        for start in stride(from: 0, to: unique.count, by: CloudAlertArbiter.maximumStories) {
            let intent = CloudAlertIntent(id: UUID(), sourceInstallationID: Self.alertInstallationID,
                ownerID: ownerID, ownerName: name, isFeed: isFeed,
                stories: Array(unique[start..<min(start + CloudAlertArbiter.maximumStories, unique.count)]),
                createdAt: now, expiresAt: now.addingTimeInterval(2 * 60 * 60))
            if let cloudAlertCoordinator { cloudAlertCoordinator.enqueue(intent) }
            else { deferredCloudAlerts.append(intent) }
        }
        startCloudAlertCoordination()
    }

    func startCloudAlertCoordination() {
        guard requiresCloudAlertCoordination, canStartCloudAlerts, Self.isCloudKitEntitled else { return }
        if let cloudAlertCoordinator { cloudAlertCoordinator.resume(); return }
        guard cloudAlertSetupTask == nil else { return }
        let generation = cloudAlertGeneration
        cloudAlertSetupTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.cloudAlertGeneration { self.cloudAlertSetupTask = nil }
            }
            do {
                let container = CKContainer(identifier: Self.containerID)
                let account = try await container.userRecordID()
                try Task.checkCancellation()
                guard generation == self.cloudAlertGeneration else { return }
                let database = container.privateCloudDatabase
                _ = try await database.save(CKRecordZone(zoneID: self.zoneID))
                try Task.checkCancellation()
                guard generation == self.cloudAlertGeneration else { return }
                try await Self.installAlertSubscription(in: database, zoneID: self.zoneID)
                guard !Task.isCancelled, generation == self.cloudAlertGeneration,
                      self.requiresCloudAlertCoordination else { return }
                // Partition pending intents by iCloud account and environment;
                // switching accounts must never send the previous user's queue.
                #if os(macOS)
                let task = SecTaskCreateFromSelf(nil)
                let environment = task.flatMap { SecTaskCopyValueForEntitlement($0, "com.apple.developer.icloud-container-environment" as CFString, nil) as? String } ?? "Development"
                #else
                let environment = Bundle.main.object(forInfoDictionaryKey: "NewsAppCloudEnvironment") as? String ?? "Production"
                #endif
                let scope = NotificationStoryIdentity.hash(account.recordName + "|" + environment)
                let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                let outbox = CloudAlertOutbox(directory: support.appendingPathComponent("NewsApp/CloudAlertsV2/" + scope, isDirectory: true))
                let manager = TopicNotificationManager.shared
                let coordinator = CloudAlertCoordinator(outbox: outbox,
                    transport: CloudAlertArbiter(database: CKCloudAlertDatabase(database: database, zoneID: self.zoneID)),
                    notify: { intent, stories in try await manager.postOwnedCloudAlert(intent, stories: stories) },
                    record: { owner, refs in manager.recordAnnounced(topicID: owner, refs: refs) },
                    onError: { [weak self] error in
                        guard let self, generation == self.cloudAlertGeneration else { return }
                        self.cloudAlertFailed(error)
                    },
                    onIdle: { [weak self] in
                        guard let self, generation == self.cloudAlertGeneration else { return }
                        self.alertError = nil
                    })
                self.cloudAlertCoordinator = coordinator
                self.alertError = nil
                for intent in self.deferredCloudAlerts { coordinator.enqueue(intent) }
                self.deferredCloudAlerts.removeAll()
                coordinator.resume()
                self.scheduleCloudAlertRetry()
                self.feedStore?.checkTopicNotifications()
                self.fileLog.log("Atomic cloud alerts ready; legacy subscription retired")
            } catch {
                guard !Task.isCancelled, generation == self.cloudAlertGeneration else { return }
                self.cloudAlertFailed(error)
            }
        }
    }

    private func cloudAlertFailed(_ error: Error) {
        if error as? CloudAlertDeliveryError == .notAttempted {
            alertError = "Allow notifications in System Settings to receive alerts on this device."
        } else {
            alertError = "Notifications are waiting for iCloud. Try Sync Now."
        }
        fileLog.error("Cloud alert coordination pending: \(error.localizedDescription)")
        scheduleCloudAlertRetry()
    }

    private func scheduleCloudAlertRetry() {
        guard cloudAlertRetryTask == nil, requiresCloudAlertCoordination else { return }
        let generation = cloudAlertGeneration
        cloudAlertRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, generation == self.cloudAlertGeneration else { return }
            self.cloudAlertRetryTask = nil
            self.startCloudAlertCoordination()
            // Keeps queued explicit-denial/failure attempts retryable while
            // running; normal scene/sync/background refreshes also resume it.
            self.scheduleCloudAlertRetry()
        }
    }

    func stopCloudAlertCoordination() {
        cloudAlertGeneration += 1
        cloudAlertSetupTask?.cancel()
        cloudAlertSetupTask = nil
        cloudAlertRetryTask?.cancel()
        cloudAlertRetryTask = nil
        cloudAlertCoordinator?.stop()
        cloudAlertCoordinator = nil
        deferredCloudAlerts.removeAll()
        alertError = nil
    }

    /// Do not trust a device-local migration flag: subscriptions live in the
    /// user's cloud account. Verify removal on each coordinator attachment.
    static func installAlertSubscription(in database: CKDatabase, zoneID: CKRecordZone.ID) async throws {
        let existing = try await database.allSubscriptions()
        try Task.checkCancellation()
        // Verify the server on every attachment, but do not rewrite a valid
        // shared subscription just because another device or process starts.
        if areAlertSubscriptionsCurrent(existing, zoneID: zoneID) { return }
        let legacy = existing.compactMap { subscription -> String? in
            guard let query = subscription as? CKQuerySubscription else { return nil }
            let obsolete = query.recordType == "TopicAlert" ||
                (query.recordType == CKCloudAlertDatabase.eventRecordType && query.subscriptionID != alertSubscriptionID)
            return obsolete ? query.subscriptionID : nil
        }
        let subscription = CKQuerySubscription(recordType: CKCloudAlertDatabase.eventRecordType,
            predicate: NSPredicate(value: true), subscriptionID: alertSubscriptionID,
            options: [.firesOnRecordCreation])
        subscription.zoneID = zoneID
        let info = CKSubscription.NotificationInfo()
        info.titleLocalizationKey = "TOPIC_ALERT_TITLE"
        info.titleLocalizationArgs = ["topicName"]
        info.alertLocalizationKey = "TOPIC_ALERT_BODY"
        info.alertLocalizationArgs = ["headline"]
        info.soundName = "default"
        info.shouldSendContentAvailable = true
        info.desiredKeys = Array(alertNotificationDesiredKeys).sorted()
        subscription.notificationInfo = info
        let result = try await database.modifySubscriptions(saving: [subscription], deleting: legacy)
        // Surface the actual CloudKit failure rather than obscuring it as an
        // incomplete response, so account/schema problems remain actionable.
        for result in result.saveResults.values { _ = try result.get() }
        for result in result.deleteResults.values { _ = try result.get() }
        guard Set(result.saveResults.keys) == [alertSubscriptionID],
              Set(result.deleteResults.keys) == Set(legacy),
              case .success? = result.saveResults[alertSubscriptionID] else {
            throw CloudAlertTransportError.invalidServerResponse("V2 notification subscription was not saved")
        }
        for id in legacy {
            guard case .success? = result.deleteResults[id] else {
                throw CloudAlertTransportError.invalidServerResponse("Legacy notification subscription was not removed")
            }
        }
        let verified = try await database.allSubscriptions()
        guard areAlertSubscriptionsCurrent(verified, zoneID: zoneID) else {
            throw CloudAlertTransportError.invalidServerResponse("Notification subscription migration is incomplete")
        }
    }

    static func areAlertSubscriptionsCurrent(_ subscriptions: [CKSubscription], zoneID: CKRecordZone.ID) -> Bool {
        let alertQueries = subscriptions.compactMap { $0 as? CKQuerySubscription }.filter {
            $0.recordType == "TopicAlert" || $0.recordType == CKCloudAlertDatabase.eventRecordType
        }
        return alertQueries.count == 1 && alertQueries.first.map {
            isValidAlertSubscription($0, zoneID: zoneID)
        } == true
    }

    static func isValidAlertSubscription(_ subscription: CKQuerySubscription, zoneID: CKRecordZone.ID) -> Bool {
        guard subscription.subscriptionID == alertSubscriptionID,
              subscription.recordType == CKCloudAlertDatabase.eventRecordType,
              subscription.zoneID == zoneID,
              subscription.querySubscriptionOptions == [.firesOnRecordCreation],
              subscription.predicate == NSPredicate(value: true),
              let info = subscription.notificationInfo else { return false }
        return info.titleLocalizationKey == "TOPIC_ALERT_TITLE" &&
            info.titleLocalizationArgs == ["topicName"] &&
            info.alertLocalizationKey == "TOPIC_ALERT_BODY" &&
            info.alertLocalizationArgs == ["headline"] &&
            info.soundName == "default" && info.shouldSendContentAvailable &&
            Set(info.desiredKeys ?? []) == alertNotificationDesiredKeys
    }

    func drainCloudAlerts() async {
        await cloudAlertSetupTask?.value
        await cloudAlertCoordinator?.drain()
    }
}
