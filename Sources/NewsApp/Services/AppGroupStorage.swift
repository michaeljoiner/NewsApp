import Foundation

enum AppGroupStorage {
    /// The shared app group, set per build from `NEWSAPP_APP_GROUP_ID` in
    /// Config/Signing.xcconfig via the `NewsAppAppGroupIdentifier` Info.plist
    /// key. Empty when the build has no team (e.g. a plain `swift build`), in
    /// which case the shared container is simply unavailable.
    static let identifier: String = {
        let value = Bundle.main.object(forInfoDictionaryKey: "NewsAppAppGroupIdentifier") as? String ?? ""
        // An unset team leaves a leading dot ("." + bundle id): treat as none.
        return value.hasPrefix(".") || value.contains("$(") ? "" : value
    }()
    static var containerURL: URL? {
        if identifier.isEmpty { return nil }
        // UI test harness processes (SCREENSHOT_STAGE=1) must never write the
        // real app's shared group container (widget snapshot, outboxes).
        if ProcessInfo.processInfo.environment["SCREENSHOT_STAGE"] == "1" { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }
    static var widgetSnapshotURL: URL? {
        containerURL?.appendingPathComponent("widget_snapshot.json")
    }
}
