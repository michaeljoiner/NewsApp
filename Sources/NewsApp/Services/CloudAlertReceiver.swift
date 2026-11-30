import CloudKit
import UserNotifications

/// V2 presentation is arbitrated before CloudKit creates the visible event.
/// Receipt bookkeeping is idempotent and never interprets a foreign ownership
/// claim as proof that a user has already seen the remote notification.
@MainActor
enum CloudAlertReceiver {
    static func receive(recordID: CKRecord.ID, topicID: String?, articleRefs: String?,
                        sourceInstallationID: String? = nil) async -> Bool {
        AppLogger.shared.log("Cloud alert receiver stage=entered")
        let manager = TopicNotificationManager.shared
        let receipt = "cloud-receipt-" + recordID.recordName
        guard let ticket = manager.ledger.reserveToken([receipt]) else {
            AppLogger.shared.log("Cloud alert receiver stage=duplicate")
            return true
        }
        defer { manager.ledger.release(ticket) }
        do {
            var topic = topicID
            var refsValue = articleRefs
            var source = sourceInstallationID
            let isV2 = recordID.recordName.hasPrefix("alert_v2_")
            if topic == nil || refsValue == nil {
                AppLogger.shared.log("Cloud alert receiver stage=fetch")
                let record = try await CKContainer(identifier: CloudSyncManager.containerID).privateCloudDatabase.record(for: recordID)
                guard record.recordType == "TopicAlert" || record.recordType == CKCloudAlertDatabase.eventRecordType else {
                    AppLogger.shared.error("Cloud alert receiver stage=unsupported-record")
                    return false
                }
                topic = (record["topicID"] as? String) ?? (record["ownerID"] as? String)
                refsValue = record["articleRefs"] as? String
                source = record["sourceInstallationID"] as? String
            }
            guard let topic, let id = UUID(uuidString: topic) else {
                AppLogger.shared.error("Cloud alert receiver stage=invalid-owner")
                return false
            }
            let refs = (refsValue ?? "").split(separator: "\n").map(String.init)
            let alreadyAnnounced = manager.allAnnounced(refs: refs)
            #if DEBUG
            AppLogger.shared.log("DEBUG cloud alert receipt record=\(recordID.recordName) source=\(source ?? "none") refs=\(refs.joined(separator: ",")) alreadyAnnounced=\(alreadyAnnounced)")
            #endif
            // Record before the first notification-center suspension. Recording
            // refs never releases another caller's token-owned reservations.
            manager.recordAnnounced(topicID: id, refs: refs)
            manager.ledger.commit(ticket, owner: id)
            // Legacy arrivals retain compatibility. V2 foreign claims merely
            // suppress a competing local alert; they must not erase the one
            // correctly delivered remote alert. An unexpected origin echo can
            // be withdrawn as a defense, never used as primary arbitration.
            let withdrewOriginEcho = alreadyAnnounced && (!isV2 || source == CloudSyncManager.alertInstallationID)
            if withdrewOriginEcho {
                let center = UNUserNotificationCenter.current()
                let delivered = await center.deliveredNotifications()
                let identifiers = delivered.filter {
                    let query = CKNotification(fromRemoteNotificationDictionary: $0.request.content.userInfo) as? CKQueryNotification
                    return query?.recordID == recordID
                }.map(\.request.identifier)
                center.removeDeliveredNotifications(withIdentifiers: identifiers)
            }
            AppLogger.shared.log("Cloud alert receiver stage=success withdrewOriginEcho=\(withdrewOriginEcho)")
            return true
        } catch {
            let error = error as NSError
            AppLogger.shared.error("Cloud alert receiver stage=failure domain=\(error.domain) code=\(error.code)")
            return false
        }
    }
}
