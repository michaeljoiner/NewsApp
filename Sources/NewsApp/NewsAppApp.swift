import CloudKit
import SwiftUI
import AppKit
import UserNotifications

@main
struct NewsAppApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Before any scroll view exists: AppKit must never pick legacy
        // (always-visible) scrollers, or the gutters flicker during launch.
        OverlayScrollerPolicy.install()
        let store = FeedStore()
        _feedStore = StateObject(wrappedValue: store)
        LibraryIntentContext.feedStore = store
        // Earlier builds wrote AppleShowScrollBars=WhenScrolling into the app
        // domain on every launch, which silently overrode the user's
        // system-wide "Show scroll bars: Always" choice. Clear that stale
        // value so the global preference applies again; OverlayScrollerPolicy
        // handles the mouse-connected Automatic case.
        UserDefaults.standard.removeObject(forKey: "AppleShowScrollBars")

        // A newsreader's repeat traffic — favicons, card and lead images,
        // article-page probes — blows straight past the default URLCache, so
        // repeat visits were re-downloading images daily. Everything rides
        // URLSession.shared; one shared cache sized for an image working set
        // turns most of that into disk hits.
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024
        )

        // Bundled fonts must be registered before the first view renders so
        // theme font lookups resolve on the first pass.
        AppFontRegistrar.registerBundledFonts()
    }

    @StateObject private var feedStore: FeedStore
    @StateObject private var settings = SettingsStore()
    @StateObject private var shareInbox = ShareInboxStore()
    @StateObject private var deepLinkRouter = DeepLinkRouter.shared
    @StateObject private var cloudSync = CloudSyncManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        // One main window. A WindowGroup let File > New Window open duplicate
        // library windows, each re-running launch registration in its .task
        // and each receiving every menu command's broadcast notification.
        Window("News", id: MainWindow.sceneID) {
            Group {
                if settings.hasCompletedOnboarding {
                    MainSplitView()
                        .background(WindowAccessor())
                } else {
                    WelcomeView()
                }
            }
            .environmentObject(feedStore)
            // Hot UI state (selection, search), refresh progress, and
            // sync-service accounts ride their own stores so only the panes
            // that read them subscribe; FeedStore owns all three instances.
            .environmentObject(feedStore.uiState)
            .environmentObject(feedStore.refreshProgress)
            .environmentObject(feedStore.accountsStore)
            .environmentObject(settings)
            .environmentObject(cloudSync)
            .environmentObject(shareInbox)
            .environmentObject(deepLinkRouter)
            .safeAreaInset(edge: .top, spacing: 0) {
                PersistenceFailureBanner().environmentObject(feedStore)
            }
            .onOpenURL { deepLinkRouter.pendingURL = $0 }
            .alert("Shared Link Needs Attention", isPresented: Binding(
                get: { shareInbox.errorMessage != nil }, set: { if !$0 { shareInbox.errorMessage = nil } }
            )) { Button("OK") { shareInbox.errorMessage = nil } } message: {
                Text(shareInbox.errorMessage ?? "")
            }
            .alert("Shared Link Added", isPresented: Binding(
                get: { shareInbox.completionMessage != nil },
                set: { if !$0 { shareInbox.completionMessage = nil } }
            )) { Button("OK") { shareInbox.completionMessage = nil } } message: {
                Text(shareInbox.completionMessage ?? "")
            }
            .tint(settings.themeAccent)
            // Also set the legacy accent so views that read `Color.accentColor`
            // (selection highlights, badges) follow the color modes too.
            // nil leaves the system accent untouched for System/Dark/Light.
            .accentColor(settings.themeAccent)
            .preferredColorScheme(settings.resolvedColorScheme)
            // Keep the AppKit/WebKit color bridge current so window chrome,
            // sidebar drag indicators, and web content follow the theme.
            .onChange(of: settings.appearanceMode) { _, _ in
                settings.syncAppKitTheme()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                // Sheets and Settings windows pick up the app-level appearance.
                settings.applyAppKitAppearance()
            }
            .task {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-bootstrapCloudAlertSubscription"),
                   UserDefaults.standard.bool(forKey: "bootstrapCloudAlertSubscription") {
                    await cloudSync.bootstrapCloudAlertSubscriptionForDevelopment()
                    return
                }
                #endif
                // Settings allows 30% glass at minimum; older builds allowed
                // 1%, which made the panes unreadable over a busy desktop.
                if settings.liquidGlassOpacity < 0.3 { settings.liquidGlassOpacity = 0.3 }

                // UI test harness (SCREENSHOT_STAGE=1 only; no-op otherwise).
                StageHarness.shared.install(feedStore: feedStore, settings: settings)

                // Phase 1 sync engines. Registered before anything can sync
                // (service sync runs after the local refresh pool or from
                // explicit UI actions) so the Add Account picker lights up
                // Feedbin and the Google Reader family from first render.
                feedStore.accountsStore.registerShippedEngines()

                // Topic notifications: install the delegate early so banners
                // present in the foreground and clicks route to the topic.
                TopicNotificationManager.shared.feedStore = feedStore
                TopicNotificationManager.shared.activate()

                // Offline prefetch: download fresh stories after each
                // refresh pass so the library reads without a connection.
                OfflinePrefetcher.shared.feedStore = feedStore
                OfflinePrefetcher.shared.activate()

                feedStore.loadIfNeeded()
                await feedStore.loadArticlesIfNeeded()
                await shareInbox.process(store: feedStore)
                Task { await WidgetSnapshotWriter.write(store: feedStore) }

                // Wire the optional iCloud sync and resume it if it was on.
                feedStore.cloudSync = cloudSync
                cloudSync.feedStore = feedStore
                cloudSync.settings = settings
                cloudSync.observeSidebarArrangement()
                await cloudSync.resumeIfEnabled(settings.cloudSyncEnabled)
                // Diagnostic hook (`--args -fullResync 1`): drop the saved
                // change tokens, refetch the zone from scratch, and re-stage
                // the full local state for upload.
                if settings.cloudSyncEnabled, ProcessInfo.processInfo.arguments.contains("-fullResync"), UserDefaults.standard.bool(forKey: "fullResync") {
                    await cloudSync.fullResync()
                }
                #if DEBUG
                if settings.cloudSyncEnabled,
                    let trigger = CloudSyncManager.debugCloudAlertLaunch() {
                    AppLogger.shared.log("DEBUG cloud alert launch trigger refs=\(trigger.refs)")
                    cloudSync.publishDebugTopicAlert(refsArgument: trigger.refs, title: trigger.title,
                                                     feedName: trigger.feedName)
                    await cloudSync.drainCloudAlerts()
                }
                #endif
            }
            .onChange(of: feedStore.uiState.selectedArticleID) { _, id in
                if let id { UserDefaults.standard.set(id.uuidString, forKey: WidgetSnapshotWriter.lastOpenedArticleKey) }
            }
            .onChange(of: settings.hasCompletedOnboarding) { _, completed in
                if completed { Task { await feedStore.refreshAllInBackground() } }
            }
            .onChange(of: settings.weatherEnabled) { _, enabled in
                if !enabled { SharedWeatherService.shared.cancel() }
            }
            .onChange(of: settings.cloudSyncEnabled) { _, enabled in
                Task {
                    if enabled { await cloudSync.enable() } else { cloudSync.disable() }
                }
            }
            .modifier(AccountPersistenceErrorPresenter(accounts: feedStore.accountsStore))
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task {
                        await shareInbox.process(store: feedStore)
                        if settings.cloudSyncEnabled { await cloudSync.syncNow() }
                    }
                } else {
                    Task {
                        await feedStore.flushPendingPersistenceAsync()
                        await WidgetSnapshotWriter.write(store: feedStore)
                    }
                }
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1320, height: 860)
        // Declare the hidden title at the scene level. SwiftUI re-asserts the
        // window's title configuration whenever wide state changes rebuild the
        // scene; without this it restores the *visible* default for a frame
        // (app name flashes in the titlebar, toolbar items shove right) before
        // WindowAccessor's reactive re-hide lands. Declared hidden, those
        // reasserts are hidden -> hidden and paint nothing.
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            NewsCommands()
        }

        Settings {
            SettingsView()
                .modifier(AccountPersistenceErrorPresenter(accounts: feedStore.accountsStore))
                .environmentObject(feedStore)
                .environmentObject(feedStore.uiState)
                .environmentObject(feedStore.refreshProgress)
                .environmentObject(feedStore.accountsStore)
                .environmentObject(settings)
                .environmentObject(cloudSync)
                .environmentObject(shareInbox)
                .tint(settings.themeAccent)
                .accentColor(settings.themeAccent)
        }
    }
}

/// Identity of the single main window scene, plus a way to reopen it from
/// AppKit code (the Dock reopen handler) where SwiftUI's openWindow isn't in
/// scope. NewsCommands captures the environment action at launch.
@MainActor
enum MainWindow {
    static let sceneID = "main"
    static let frameAutosaveName = "NewsMainWindow"
    private(set) static var open: (() -> Void)?

    static func registerOpener(_ opener: @escaping () -> Void) {
        open = opener
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Clicking the Dock icon with the main window closed brings it back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            MainActor.assumeIsolated { MainWindow.open?() }
        }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { PlainKeyShortcutGuard.install() }
        if CloudSyncManager.isCloudKitEntitled {
            AppLogger.shared.log("DEBUG Mac APNs registration requested")
            NSApp.registerForRemoteNotifications()
            Task {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                AppLogger.shared.log("Mac notification settings authorization=\(settings.authorizationStatus.rawValue) alert=\(settings.alertSetting.rawValue) sound=\(settings.soundSetting.rawValue) alertStyle=\(settings.alertStyle.rawValue)")
            }
        }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppLogger.shared.log("DEBUG Mac APNs registration succeeded tokenBytes=\(deviceToken.count)")
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AppLogger.shared.error("DEBUG Mac APNs registration failed: \(error.localizedDescription)")
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        AppLogger.shared.log("DEBUG Mac remote notification callback received")
        guard CloudSyncManager.isCloudKitEntitled else { return }
        let cloudNotification = CKNotification(fromRemoteNotificationDictionary: userInfo)
        let note = cloudNotification as? CKQueryNotification
        AppLogger.shared.log("Mac remote notification parsed cloud=\(cloudNotification != nil) cloudType=\(cloudNotification?.notificationType.rawValue ?? -1) query=\(note != nil) recordPresent=\(note?.recordID != nil)")
        guard let note, let recordID = note.recordID else {
            return
        }
        let topicID = (note.recordFields?["topicID"] as? String) ?? (note.recordFields?["ownerID"] as? String)
        let refs = note.recordFields?["articleRefs"] as? String
        let source = note.recordFields?["sourceInstallationID"] as? String
        Task { @MainActor in
            _ = await CloudAlertReceiver.receive(recordID: recordID, topicID: topicID, articleRefs: refs, sourceInstallationID: source)
        }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationShouldSaveApplicationState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool {
        false
    }
}

// MARK: - Window Accessor (persists toolbar config across view changes)

struct WindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowConfigView {
        WindowConfigView()
    }

    func updateNSView(_ nsView: WindowConfigView, context: Context) {
        nsView.applyConfiguration()
    }

    class WindowConfigView: NSView {
        nonisolated(unsafe) private var updateObserver: NSObjectProtocol?
        private var applyScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                // A fixed autosave name keeps the saved frame stable. SwiftUI's
                // own scene-derived name was reset whenever root modifiers
                // changed, so the window kept forgetting its size.
                if window.frameAutosaveName != MainWindow.frameAutosaveName {
                    window.setFrameUsingName(MainWindow.frameAutosaveName)
                    window.setFrameAutosaveName(MainWindow.frameAutosaveName)
                }
                applyConfiguration()
                startEnforcement()
            } else {
                stopEnforcement()
            }
        }

        private func startEnforcement() {
            stopEnforcement()
            guard let window = window else { return }

            // NSWindow.didUpdateNotification fires during toolbar rebuilds —
            // and at display cadence during scroll and animations. Coalesce so
            // the toolbar walk runs at most ten times a second (same pattern
            // as OverlayScrollersEnforcer.scheduleApply).
            updateObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didUpdateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    // Hide the title synchronously on every update. SwiftUI
                    // reasserts the window title during a toolbar rebuild (which
                    // any wide state change triggers), so deferring the re-hide
                    // even one debounce tick let the app name + search field
                    // flash in the titlebar. This write is cheap; only the
                    // toolbar-item walk below is worth coalescing.
                    self?.hideTitleImmediately()
                    self?.scheduleApply()
                }
            }
        }

        private func hideTitleImmediately() {
            guard let window = window else { return }
            // Write only on change: this runs on every didUpdate, and a
            // redundant property set can schedule yet another window update.
            if window.titleVisibility != .hidden {
                window.titleVisibility = .hidden
            }
            // The app draws its own header hairline in every theme (tinted to
            // exactly match the split-view dividers); the system separator on
            // top of it reads as a second, wrong-colored line.
            if window.titlebarSeparatorStyle != .none {
                window.titlebarSeparatorStyle = .none
            }
        }

        private func scheduleApply() {
            guard !applyScheduled else { return }
            applyScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.applyScheduled = false
                self.applyConfiguration()
            }
        }

        private func stopEnforcement() {
            if let obs = updateObserver {
                NotificationCenter.default.removeObserver(obs)
                updateObserver = nil
            }
        }

        func applyConfiguration() {
            guard let window = window else { return }
            hideTitleImmediately()
            // isOpaque/backgroundColor are owned by LiquidGlassWindowBackground —
            // setting them here (re-applied on every NSWindow.didUpdateNotification)
            // fought the glass host's clear window and kept it opaque.
            if let toolbar = window.toolbar {
                if !toolbar.isVisible {
                    toolbar.isVisible = true
                }
                // macOS 26 draws native Liquid Glass buttons only for
                // bordered items; earlier systems keep the flat look the
                // header has always had.
                if #unavailable(macOS 26.0) {
                    for item in toolbar.items where item.isBordered {
                        item.isBordered = false
                    }
                }
            }
        }

        deinit {
            if let obs = updateObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }
}
