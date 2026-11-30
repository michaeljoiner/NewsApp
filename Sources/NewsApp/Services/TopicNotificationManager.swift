#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import CloudKit
import CryptoKit
import Foundation
import UserNotifications

/// Shared local delivery and announcement history for both platforms.
/// CloudKit alerts reconcile against this same journal.
@MainActor
final class TopicNotificationManager: NSObject, ObservableObject {
    static let shared = TopicNotificationManager()

    weak var feedStore: FeedStore?
    let ledger: NotificationLedger
    private let authorizationOverride: (() async -> Bool)?
    private let enqueueOverride: ((UNNotificationRequest) async throws -> Void)?

    init(ledger: NotificationLedger = NotificationLedger(),
         authorization: (() async -> Bool)? = nil,
         enqueue: ((UNNotificationRequest) async throws -> Void)? = nil) {
        self.ledger = ledger
        self.authorizationOverride = authorization
        self.enqueueOverride = enqueue
        super.init()
    }

    /// Current system authorization, refreshed on demand (editor open, app
    /// re-activation after a trip to System Settings, toggle changes) so the
    /// UI can react when permission changes outside the app.
    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    var isAuthorized: Bool {
        authorizationStatus == .authorized || authorizationStatus == .provisional
    }

    private let logger = AppLogger.shared

    /// UNUserNotificationCenter traps when the process isn't a real app
    /// bundle (e.g. a bare `swift run` binary), so every entry point checks
    /// this first and quietly does nothing outside a .app.
    private var isSupported: Bool {
        enqueueOverride != nil || Bundle.main.bundleIdentifier != nil
    }

    /// Install self as the notification-center delegate so banners show while
    /// the app is frontmost and clicks route back to us. Called once at launch.
    func activate() {
        guard isSupported else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    /// Re-read the system authorization state without prompting.
    func refreshAuthorizationStatus() async {
        if let authorizationOverride {
            authorizationStatus = await authorizationOverride() ? .authorized : .denied
            return
        }
        guard isSupported else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        logger.log("Notification settings authorization=\(settings.authorizationStatus.rawValue) alert=\(settings.alertSetting.rawValue) sound=\(settings.soundSetting.rawValue) alertStyle=\(settings.alertStyle.rawValue)")
        authorizationStatus = settings.authorizationStatus
    }

    /// Ask for permission if it hasn't been decided yet. Returns whether
    /// notifications are allowed; also updates `authorizationStatus`.
    @discardableResult
    func ensureAuthorization() async -> Bool {
        guard isSupported else { return false }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        var status = settings.authorizationStatus
        if status == .notDetermined {
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                logger.log("Notification authorization requested granted=\(granted)")
            } catch {
                logger.error("Notification authorization request failed error=\(error.localizedDescription)")
            }
            // Re-read rather than trusting the Bool: a failed request (e.g.
            // the not-in-/Applications denial) reports the true final state.
            status = await center.notificationSettings().authorizationStatus
        } else if status != .authorized && status != .provisional {
            logger.log("Notification authorization unavailable status=\(status.rawValue)")
        }
        authorizationStatus = status
        return status == .authorized || status == .provisional
    }

    /// Open System Settings at this app's Notifications page. macOS shows the
    /// permission prompt only once per app; after a denial, System Settings is
    /// the only place it can be re-enabled. Falls back to the general
    /// Notifications pane on older systems.
    func openNotificationSettings() {
        #if canImport(AppKit)
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let candidates = [
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)",
            "x-apple.systempreferences:com.apple.preference.notifications"
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                return
            }
        }
        #else
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    /// Banner posts in flight. Posting rides an async permission check and
    /// an XPC hop to the notification daemon; a background wake that calls
    /// setTaskCompleted while that hop is pending can be suspended before
    /// the banner is enqueued — all the work, no notification. Each post
    /// registers here and removes itself on completion.
    private var pendingPosts: [UUID: Task<Void, Never>] = [:]

    /// Await every in-flight banner post. Background wakes call this before
    /// completing their BGTask so posted banners are actually enqueued.
    func drainPendingPosts() async {
        while let task = pendingPosts.values.first {
            await task.value
        }
    }

    /// Reserve synchronously so overlapping topics/rules/feeds cannot enqueue
    /// the same story while authorization and delivery are awaiting XPC.
    func post(name: String, ownerID: UUID, isFeed: Bool = false, articles: [Article],
              feedURLs: [UUID: URL],
              onAccepted: (([Article], [String]) -> Void)? = nil) {
        guard isSupported else { return }
        var selected: [Article] = []
        var reservations: [NotificationLedger.Reservation] = []
        var primaryRefs: [String] = []
        for article in articles {
            guard let feedURL = feedURLs[article.feedID] else { continue }
            let refs = NotificationStoryIdentity.refs(feedURL: feedURL, article: article)
            guard let reservation = ledger.reserveToken(refs) else { continue }
            selected.append(article)
            reservations.append(reservation)
            primaryRefs.append(refs[0])
        }
        guard !selected.isEmpty else { return }
        let ticket = UUID()
        pendingPosts[ticket] = Task {
            defer {
                for reservation in reservations { ledger.release(reservation) }
                pendingPosts[ticket] = nil
            }
            await refreshAuthorizationStatus()
            guard isAuthorized, !Task.isCancelled else { return }
            // A push may have arrived while authorization was being read.
            let remaining = zip(selected, primaryRefs).filter { !ledger.contains($0.1, includingPending: false) }
            guard !remaining.isEmpty else { return }
            let selected = remaining.map(\.0)
            let primaryRefs = remaining.map(\.1)
            let content = UNMutableNotificationContent()
            content.title = selected.count == 1 ? name : "\(name): \(selected.count) new stories"
            content.body = selected.prefix(2).map(\.title).joined(separator: "\n")
            content.threadIdentifier = "\(isFeed ? "feed" : "topic")-\(ownerID.uuidString)"
            content.userInfo = [isFeed ? "feedID" : "topicID": ownerID.uuidString,
                                "articleID": selected[0].id.uuidString,
                                "articleRefs": primaryRefs.joined(separator: "\n")]
            let request = UNNotificationRequest(identifier: NotificationStoryIdentity.requestID(refs: primaryRefs), content: content, trigger: nil)
            do {
                if let enqueueOverride { try await enqueueOverride(request) }
                else { try await UNUserNotificationCenter.current().add(request) }
                for reservation in reservations { ledger.commit(reservation, owner: ownerID) }
                onAccepted?(selected, primaryRefs)
                logger.log("Posted notification name=\(name) count=\(selected.count)")
            } catch {
                logger.error("Notification failed error=\(error.localizedDescription)")
            }
        }
    }

    /// Called only after the atomic cloud transaction proves this installation
    /// owns the event. The durable outbox controls ambiguous enqueue recovery.
    func postOwnedCloudAlert(_ intent: CloudAlertIntent, stories: [CloudAlertStory]) async throws {
        guard isSupported, !Task.isCancelled else { throw CloudAlertDeliveryError.notAttempted }
        await refreshAuthorizationStatus()
        guard isAuthorized, !Task.isCancelled else { throw CloudAlertDeliveryError.notAttempted }
        let fresh = stories.filter { !ledger.contains($0.ref, includingPending: false) }
        guard !fresh.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = fresh.count == 1 ? intent.ownerName : "\(intent.ownerName): \(fresh.count) new stories"
        content.body = fresh.prefix(2).map(\.title).joined(separator: "\n")
        content.threadIdentifier = "\(intent.isFeed ? "feed" : "topic")-\(intent.ownerID.uuidString)"
        content.userInfo = [intent.isFeed ? "feedID" : "topicID": intent.ownerID.uuidString,
                            "articleRefs": fresh.map(\.ref).joined(separator: "\n")]
        let request = UNNotificationRequest(identifier: NotificationStoryIdentity.requestID(refs: fresh.map(\.ref)), content: content, trigger: nil)
        do {
            if let enqueueOverride { try await enqueueOverride(request) }
            else { try await UNUserNotificationCenter.current().add(request) }
        } catch {
            logger.error("Cloud-owned local enqueue outcome uncertain: \(error.localizedDescription)")
            throw CloudAlertDeliveryError.ambiguous
        }
    }

}

extension TopicNotificationManager: UNUserNotificationCenterDelegate {
    /// Foreground presentation is a platform question. On the Mac the app
    /// sits open all day and banners while frontmost ARE the feature. On
    /// iPhone the user is actively looking at the app — fresh matches are a
    /// tap away in the topic list, and a burst of banners on launch reads
    /// as spam — so nothing presents while the app is frontmost there;
    /// background-refresh and pushed alerts still display normally.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        let cloudNotification = CKNotification(fromRemoteNotificationDictionary: notification.request.content.userInfo)
        AppLogger.shared.log("Notification willPresent remote=\(cloudNotification != nil) cloudType=\(cloudNotification?.notificationType.rawValue ?? -1) query=\(cloudNotification is CKQueryNotification)")
        #if canImport(AppKit)
        let options: UNNotificationPresentationOptions = [.banner, .list]
        #else
        let options: UNNotificationPresentationOptions = []
        #endif
        Task { @MainActor in completionHandler(options) }
    }

    /// Clicking a notification brings the app forward and selects the topic.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        var input = NotificationTapInput(topicID: userInfo["topicID"] as? String,
                                         feedID: userInfo["feedID"] as? String,
                                         feedURL: nil, ownerID: nil,
                                         recordName: nil, zoneName: nil, zoneOwnerName: nil)
        if input.topicID == nil, let query = CKNotification(fromRemoteNotificationDictionary: userInfo) as? CKQueryNotification {
            let fields = query.recordFields
            input.topicID = fields?["topicID"] as? String
            input.feedID = fields?["feedID"] as? String
            input.feedURL = fields?["feedURL"] as? String
            input.ownerID = fields?["ownerID"] as? String
            input.recordName = query.recordID?.recordName
            input.zoneName = query.recordID?.zoneID.zoneName
            input.zoneOwnerName = query.recordID?.zoneID.ownerName
        }
        Task { @MainActor [weak self] in
            // Never keep UIKit's response transaction open for a CloudKit
            // fetch. It must return promptly on the main actor; routing can
            // finish after the system has acknowledged the tap.
            completionHandler()
            guard let self else {
                return
            }
            await self.routeNotificationTap(input)
        }
    }

    private func routeNotificationTap(_ input: NotificationTapInput) async {
        var input = input
        var didFetchRecord = false
        // V2 reserves its three desired-key slots for dedupe. Fetching its
        // event tells us whether the shared ownerID is a feed or a topic.
        if input.topicID == nil, input.feedID == nil, input.feedURL == nil,
           CloudSyncManager.isCloudKitEntitled,
           let recordName = input.recordName, let zoneName = input.zoneName,
           let zoneOwnerName = input.zoneOwnerName {
            let recordID = CKRecord.ID(recordName: recordName,
                zoneID: CKRecordZone.ID(zoneName: zoneName, ownerName: zoneOwnerName))
            let record = try? await CKContainer(identifier: CloudSyncManager.containerID).privateCloudDatabase.record(for: recordID)
            didFetchRecord = record != nil
            input.topicID = record?["topicID"] as? String
            input.feedID = record?["feedID"] as? String
            input.feedURL = record?["feedURL"] as? String
            if input.feedID == nil, (record?["ownerKind"] as? String) == "feed" {
                input.feedID = input.ownerID
            } else if input.topicID == nil, (record?["ownerKind"] as? String) == "topic" {
                input.topicID = input.ownerID
            }
        }
        let route: URL?
        if let feedURLString = input.feedURL {
            var components = URLComponents()
            components.scheme = "newsapp"
            components.host = "feed-url"
            components.queryItems = [URLQueryItem(name: "url", value: feedURLString)]
            route = components.url
        } else if let topic = input.topicID, let id = UUID(uuidString: topic) {
            route = URL(string: "newsapp://topic/\(id.uuidString)")
        } else if let feed = input.feedID, let id = UUID(uuidString: feed) {
            route = URL(string: "newsapp://feed/\(id.uuidString)")
        } else { route = nil }
        #if DEBUG
        logger.log("DEBUG notification tap route feedURL=\(input.feedURL != nil) feedID=\(input.feedID != nil) topicID=\(input.topicID != nil) fetched=\(didFetchRecord) resolved=\(route != nil)")
        #endif
        #if canImport(AppKit)
        NSApp.activate(ignoringOtherApps: true)
        #endif
        if let route { DeepLinkRouter.shared.pendingURL = route }
    }
}

private struct NotificationTapInput: Sendable {
    var topicID: String?
    var feedID: String?
    var feedURL: String?
    var ownerID: String?
    var recordName: String?
    var zoneName: String?
    var zoneOwnerName: String?
}

// MARK: - Cross-device announcement registry

/// Local and remote alerts use the same durable journal. Canonical story
/// URLs dedupe feed copies; legacy feed/item refs remain compatible with
/// previously received pushes. System-displayed background pushes can only
/// be reconciled after delivery; this is not an exactly-once APNs guarantee.
extension TopicNotificationManager {
    /// The sync layer's article identity, computable with sync off: stories
    /// still dedupe across a later sync enable.
    nonisolated static func announcementRef(feedURL: URL, article: Article) -> String? {
        let external = article.externalID.isEmpty ? (article.link?.absoluteString ?? "") : article.externalID
        guard !external.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data("\(feedURL.absoluteString)\u{1}\(external)".utf8))
        return HexEncoding.string(digest)
    }

    func isAnnounced(ref: String) -> Bool { ledger.contains(ref) }

    func allAnnounced(refs: [String]) -> Bool {
        !refs.isEmpty && refs.allSatisfy { ledger.contains($0, includingPending: false) }
    }

    func recordAnnounced(topicID: UUID, refs: [String]) {
        ledger.record(refs, owner: topicID)
    }
}
