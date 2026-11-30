import SwiftUI
import AppKit
import CoreLocation

struct SettingsView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var cloudSync: CloudSyncManager
    @EnvironmentObject private var shareInbox: ShareInboxStore
    @StateObject private var locationManager = LocationManager()
    @ObservedObject private var notifier = TopicNotificationManager.shared
    @State private var citySearchText = ""
    @State private var cacheUsage: CacheStorageUsage = .empty
    @State private var isClearingCache = false
    @State private var showingClearCacheAlert = false
    // Offline prefetch preferences share OfflinePrefetcher's UserDefaults keys
    // (and defaults), so the service and this pane always agree.
    @AppStorage(OfflinePrefetcher.enabledKey) private var offlineDownloadEnabled = true
    @AppStorage(OfflinePrefetcher.imagesKey) private var offlineDownloadImages = true

    private enum Tab: String {
        case general, appearance, reading, notifications, media
    }

    @State private var selectedTab: Tab =
        StageHarness.pendingSettingsTab.flatMap { Tab(rawValue: $0.lowercased()) } ?? .general

    var body: some View {
        TabView(selection: $selectedTab) {
            settingsTab("General", systemImage: "gearshape", tab: .general) { generalTab }
            settingsTab("Appearance", systemImage: "paintbrush", tab: .appearance) { appearanceTab }
            settingsTab("Reading", systemImage: "doc.plaintext", tab: .reading) { readingTab }
            settingsTab("Notifications", systemImage: "bell.badge", tab: .notifications) { notificationsTab }
            settingsTab("Media", systemImage: "play.tv", tab: .media) { mediaTab }
        }
        // UI test harness (SCREENSHOT_STAGE=1 only): pick a tab without a click.
        .onReceive(StageHarness.viewCommands) { command in
            if command.hasPrefix("settingsTab:"),
               let tab = Tab(rawValue: command.dropFirst("settingsTab:".count).lowercased()) {
                selectedTab = tab
            }
        }
        .background(SettingsWindowChromeAccessor())
        // Keep every scroll view in this window on overlay scrollers
        // (hidden until scrolling), even with a mouse connected.
        .background(OverlayScrollersEnforcer())
        .frame(minWidth: 620, idealWidth: 680, maxWidth: 800)
        .frame(minHeight: 560, idealHeight: 640, maxHeight: 900)
        .preferredColorScheme(settings.resolvedColorScheme)
        .onAppear {
            refreshCacheUsage()
            shareInbox.reload()
        }
        .task { await notifier.refreshAuthorizationStatus() }
        // Coming back from System Settings re-activates the app; re-check so
        // the permission row reflects a grant made there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await notifier.refreshAuthorizationStatus() }
        }
        .alert("Clear Cached Feed Items?", isPresented: $showingClearCacheAlert) {
            Button("Clear Cache", role: .destructive) {
                clearCachedFeedData()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes saved article items and cached images/network responses. Feeds, categories, lists, settings, and radio stations are kept. Articles and unread counts return as feeds refresh.")
        }
    }

    private func settingsTab<Content: View>(_ title: String, systemImage: String, tab: Tab, @ViewBuilder content: () -> Content) -> some View {
        // The grouped Form scrolls itself; wrapping it in another ScrollView
        // gave it two nested scroll views to fight over trackpad deltas.
        Form {
            content()
        }
        .formStyle(.grouped)
        // Drives whichever scroll view is under the cursor directly; see
        // TrackpadScrollFix for the hardware this works around.
        .background(TrackpadScrollFix())
        .scrollIndicators(.automatic)
        .tabItem { Label(title, systemImage: systemImage) }
        .tag(tab)
    }

    // MARK: - Notifications

    @ViewBuilder
    private var notificationsTab: some View {
        Section("Permission") {
            LabeledContent("System permission") {
                switch notifier.authorizationStatus {
                case .authorized, .provisional:
                    Label("On", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .denied:
                    Label("Off", systemImage: "bell.slash")
                        .foregroundStyle(.orange)
                default:
                    Text("Not requested yet")
                        .foregroundStyle(.secondary)
                }
            }
            if notifier.authorizationStatus == .denied {
                HStack {
                    Text("Turn on notifications for NewsApp in System Settings to receive topic alerts.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Open System Settings…") {
                        notifier.openNotificationSettings()
                    }
                }
            } else if notifier.authorizationStatus == .notDetermined {
                // Neutral, non-pressuring wording per App Review guidance,
                // consistent with onboarding: the button just proceeds to the
                // system prompt, where people actually decide.
                Button("Continue") {
                    Task { await notifier.ensureAuthorization() }
                }
            } else {
                // Authorized/provisional: the deep link lets people manage or
                // turn notifications off — the OS owns that switch, so we send
                // them straight to NewsApp's row in System Settings.
                HStack {
                    Text("Manage or turn these off anytime in System Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open System Settings…") {
                        notifier.openNotificationSettings()
                    }
                }
            }
            Text(settings.cloudSyncEnabled
                 ? "While the app is open, a refresh that finds new stories matching a topic with notifications on posts an alert. With iCloud sync enabled, eligible alerts are coordinated across your devices through your private iCloud database."
                 : "While the app is open, a refresh that finds new stories matching a topic with notifications on posts an alert. With iCloud sync off, alerts stay on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("Topics") {
            if feedStore.topics.isEmpty {
                Text("No topics yet. Create one from the sidebar's Topics section to follow a subject by keywords across all your feeds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(feedStore.topics) { topic in
                    Toggle(isOn: topicNotificationBinding(for: topic.id)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(topic.name)
                            Text(topic.keywords.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private func topicNotificationBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { feedStore.topic(for: id)?.notificationsEnabled ?? false },
            set: { enabled in
                guard var updated = feedStore.topic(for: id) else { return }
                updated.notificationsEnabled = enabled
                feedStore.updateTopic(updated)
                if enabled {
                    Task { await TopicNotificationManager.shared.ensureAuthorization() }
                }
            }
        )
    }

    // MARK: - iCloud Sync

    @ViewBuilder
    private var syncSections: some View {
        Section("iCloud Sync") {
            Toggle("Sync with iCloud", isOn: $settings.cloudSyncEnabled)
            Text("Keeps your feeds, categories, and read and bookmarked state the same on every Mac and device signed in to your iCloud account. Synced data lives in your private iCloud database, which the developer can't see. Turning sync off leaves the copy on this Mac untouched.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Image(systemName: syncStatusIcon)
                    .foregroundStyle(syncStatusColor)
                Text(syncStatusText)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            if let alertError = cloudSync.alertError, settings.cloudSyncEnabled {
                Text(alertError).font(.caption).foregroundStyle(.secondary)
            }
            if settings.cloudSyncEnabled {
                Button("Sync Now") {
                    Task { await cloudSync.syncNow() }
                }
                .disabled(!syncCanRun)
            }
        }
    }

    private var syncStatusText: String {
        switch cloudSync.status {
        case .disabled: return "Off"
        case .checking: return "Checking iCloud…"
        case .unavailable(let reason): return reason
        case .ready: return "Ready"
        case .syncing: return "Syncing…"
        case .error(let message): return "Error: \(message)"
        case .synced(let date): return "Last synced \(date.formatted(.relative(presentation: .named)))"
        }
    }

    private var syncStatusIcon: String {
        switch cloudSync.status {
        case .disabled: return "icloud.slash"
        case .checking, .syncing: return "arrow.triangle.2.circlepath"
        case .unavailable: return "exclamationmark.icloud"
        case .ready, .synced: return "checkmark.icloud"
        case .error: return "xmark.icloud"
        }
    }

    private var syncStatusColor: Color {
        switch cloudSync.status {
        case .error, .unavailable: return .orange
        case .ready, .synced: return .green
        default: return .secondary
        }
    }

    private var syncCanRun: Bool {
        switch cloudSync.status {
        case .ready, .synced, .error: return true
        default: return false
        }
    }

    // MARK: - General

    @ViewBuilder
    private var generalTab: some View {
        Section("Refreshing") {
            Toggle("Refresh Feeds Automatically", isOn: $settings.autoRefreshEnabled)
            Picker("Refresh Every", selection: $settings.refreshIntervalMinutes) {
                Text("15 minutes").tag(15)
                Text("30 minutes").tag(30)
                Text("60 minutes").tag(60)
            }
            .disabled(!settings.autoRefreshEnabled)
        }

        Section("Articles") {
            Picker("Keep Articles For", selection: $settings.articleRetentionDays) {
                Text("1 week").tag(7)
                Text("2 weeks").tag(14)
                Text("1 month").tag(30)
                Text("3 months").tag(90)
                Text("6 months").tag(180)
                Text("1 year").tag(365)
            }
            Text("Older articles are removed automatically. Bookmarked articles are never deleted.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Badge Count Shows", selection: $settings.badgeCountMode) {
                ForEach(BadgeCountMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            Text(settings.badgeCountMode.description)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("Storage") {
            Toggle("Cache Images", isOn: $settings.cacheImagesEnabled)
            cacheStorageRow
        }

        // Only offer sync when the build carries the iCloud entitlement, so
        // unentitled builds don't show a dead toggle.
        if CloudSyncManager.isCloudKitEntitled {
            syncSections
        }

        weatherSection

        // Links sent from the Share menu that still need attention. Nothing
        // to show most of the time, so the section appears only when needed.
        if !shareInbox.items.isEmpty {
            ShareInboxSection()
        }
    }

    // MARK: - Appearance

    @ViewBuilder
    private var appearanceTab: some View {
        // Looks: the one-tap path. Each card pairs a color theme with a
        // typography preset and previews both — real wash, accent, and fonts.
        Section("Looks") {
            VStack(alignment: .leading, spacing: 8) {
                LookGrid(settings: settings)
                Text("A look sets the color theme and typography together. Everything below fine-tunes it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        // Color theme on its own, so color can change without touching type.
        Section("Color Theme") {
            ThemeSwatchGrid(selection: $settings.appearanceMode)
        }

        // Typography: the preset menu is the compact entry point (Looks above
        // covers the visual browsing); the controls below fine-tune it.
        Section("Typography") {
            // Apply the preset at the moment of choice rather than via an
            // onChange on this window, which only ran while Settings was open
            // and re-applied the preset after a Look had already set it.
            Picker("Preset", selection: Binding(
                get: { settings.typographyPreset },
                set: { settings.applyPreset($0) }
            )) {
                ForEach(TypographyPreset.allCases) { preset in
                    TypographyPresetRow(preset: preset)
                        .tag(preset)
                }
            }
            Picker("Reader Font", selection: $settings.readerFontFamily) {
                ForEach(ReaderFontFamily.allCases) { family in
                    FontFamilyRow(family: family, sample: "Article text Aa Bb Cc")
                        .tag(family)
                }
            }
            Picker("List Font", selection: $settings.listFontFamily) {
                ForEach(ReaderFontFamily.allCases) { family in
                    FontFamilyRow(family: family, sample: "Headlines Aa Bb Cc")
                        .tag(family)
                }
            }
            labeledSlider(
                "Type Scale",
                value: $settings.typeScale,
                in: 0.75...3.5,
                step: 0.05,
                display: "\(String(format: "%.2f", settings.typeScale))×"
            )
            labeledSlider(
                "Line Spacing",
                value: $settings.readerLineSpacing,
                in: 2...12,
                step: 1,
                display: "\(Int(settings.readerLineSpacing)) px"
            )
        }

        // Article list layout — short, mutually-exclusive choices read best as
        // segmented controls right in the open.
        Section("Article List") {
            Picker("Style", selection: $settings.articleListStyle) {
                ForEach(ArticleListStyle.allCases) { style in
                    Text(style.label).tag(style)
                }
            }
            .pickerStyle(.segmented)
            Picker("Density", selection: $settings.listDensity) {
                ForEach(ListDensity.allCases) { density in
                    Text(density.label).tag(density)
                }
            }
            .pickerStyle(.segmented)
        }

        Section("Liquid Glass") {
            Toggle("Liquid Glass", isOn: $settings.liquidGlassEnabled)
            if settings.liquidGlassEnabled {
                labeledSlider(
                    "Glass Opacity",
                    value: $settings.liquidGlassOpacity,
                    // Below about 30% the panes stop being readable over a
                    // busy desktop.
                    in: 0.3...1,
                    display: "\(Int((settings.liquidGlassOpacity * 100).rounded()))%"
                )
                Text("Lower values let more of the desktop show through the window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Reading

    /// `hideDuplicateStories` is UserDefaults-backed on the store (not
    /// published), so the toggle nudges objectWillChange itself to re-render.
    private var hideDuplicatesBinding: Binding<Bool> {
        Binding(
            get: { feedStore.hideDuplicateStories },
            set: { newValue in
                feedStore.objectWillChange.send()
                feedStore.hideDuplicateStories = newValue
            }
        )
    }

    @ViewBuilder
    private var readingTab: some View {
        Section("Reader") {
            Picker("Default View", selection: $settings.defaultReaderMode) {
                ForEach(ReaderDisplayMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            Toggle("Mark Read on Open", isOn: $settings.markReadOnOpen)
            Toggle("Trim Reader Boilerplate", isOn: $settings.readerCleanupEnabled)
            Toggle("Automatically Load Full Articles", isOn: $settings.automaticFullArticles)
            Text("Fetch full stories when a feed provides only a summary. Turning this off keeps feed content and already downloaded articles. Links you explicitly save still download.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Hide Duplicate Stories", isOn: hideDuplicatesBinding)
            Text("Duplicates are the same headline carried by several feeds; aggregate lists keep the earliest copy.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("Personalized Stories") {
            Toggle("Personalize Story Recommendations", isOn: $settings.personalizedTodayEnabled)
            Text("Today and the front page learn from reading time and saves on this device, while keeping fresh stories and source variety. Turn off to stop learning and use the usual order.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Reset Learning") { ReadingEngagementStore.shared.reset() }
        }

        Section("Offline") {
            Toggle("Download Stories for Offline", isOn: $offlineDownloadEnabled)
            Toggle("Include Images", isOn: $offlineDownloadImages)
                .disabled(!offlineDownloadEnabled)
            HStack {
                Text("Stories from feeds marked for offline are saved for reading without a connection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Download Now") {
                    OfflinePrefetcher.shared.kickoff(reason: "manual")
                }
                .disabled(!offlineDownloadEnabled)
            }
        }

        Section("Preview Pages") {
            Toggle("Block Ads in Preview", isOn: $settings.blockAdsEnabled)
            Toggle("Prefer Mobile Site", isOn: $settings.preferMobileSite)
            Text("Preview pages use private storage, so no cookies or site data persist after you close them. Use Open in Browser for the full publisher page.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Weather

    @ViewBuilder
    private var weatherSection: some View {
        Section("Weather") {
                Toggle("Show Weather", isOn: $settings.weatherEnabled)
                // Open-Meteo data is CC-BY 4.0 — visible attribution is a
                // license requirement, not decoration.
                Text("Shows local weather in the Cards and TV views. Weather data by Open-Meteo.com.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settings.weatherEnabled {
                    Picker("Temperature", selection: $settings.weatherUnits) {
                        ForEach(WeatherUnits.allCases) { unit in
                            Text(unit.displayName).tag(unit)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.vertical, 4)
                }

                if settings.weatherEnabled {
                    // Location method picker
                    Picker("Location Source", selection: useLocationBinding) {
                        Text("Enter City Manually").tag(false)
                        Text("Use My Location").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.vertical, 4)

                    if settings.useLocationServices {
                        // Location services status
                        HStack(spacing: 12) {
                            if locationManager.isAuthorized {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Location Access Granted")
                                        .font(.body)
                                    if !settings.weatherCity.isEmpty {
                                        Text("Using: \(settings.weatherDisplayName)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Button("Update Location") {
                                            locationManager.requestLocation()
                                        }
                                        .buttonStyle(.link)
                                        .font(.caption)
                                    } else {
                                        Text("Detecting location...")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            } else if locationManager.authorizationStatus == .denied {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.red)
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Location Access Denied")
                                        .font(.body)
                                    Button("Open System Settings") {
                                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                }
                            } else {
                                Image(systemName: "location.circle")
                                    .foregroundStyle(settings.themeAccent ?? .blue)
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Detect your city to show local weather.")
                                        .font(.body)
                                    Button("Continue") {
                                        locationManager.requestPermission()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                        .onChange(of: locationManager.currentLocation) { _, newLocation in
                            if let location = newLocation {
                                settings.weatherLatitude = WeatherLocation.coarse(location.coordinate.latitude)
                                settings.weatherLongitude = WeatherLocation.coarse(location.coordinate.longitude)
                                settings.weatherLocationSelected = true
                                settings.weatherCity = WeatherLocation.currentLocationMarker
                                WeatherPlaceResolver.resolveIfNeeded(settings: settings)
                                settings.weatherEnabled = true
                            }
                        }
                        .onAppear {
                            // Only to finish a half-completed setup (granted
                            // but no city resolved yet). An unconditional fix
                            // here pinged location on every visit, and macOS
                            // periodically answers repeated use with its own
                            // unprompted re-consent dialog.
                            if locationManager.isAuthorized && settings.weatherCity.isEmpty {
                                locationManager.requestLocation()
                            }
                        }
                    } else {
                        // Manual city entry
                        HStack(spacing: 12) {
                            TextField("Search for a city...", text: $citySearchText)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { searchCity() }

                            Button("Search") { searchCity() }
                                .buttonStyle(.borderedProminent)
                                .disabled(citySearchText.isEmpty)

                            if locationManager.isSearching {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }

                        if !settings.weatherCity.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "mappin.circle.fill")
                                    .foregroundStyle(settings.themeAccent ?? .blue)
                                Text(settings.weatherDisplayName)
                                Spacer()
                                Button("Remove") {
                                    settings.weatherCity = ""
                                    settings.weatherLocationSelected = false
                                    settings.weatherLatitude = 0
                                    settings.weatherLongitude = 0
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.red)
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 8).fill((settings.themeAccent ?? .blue).opacity(0.1)))
                        }
                    }
                }
            }

    }

    // MARK: - Media

    @ViewBuilder
    private var mediaTab: some View {
        Section("Radio") {
            Toggle("Enable Radio", isOn: $settings.radioEnabled)
            Text("Stream news/talk radio stations from around the world.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if settings.radioEnabled {
                labeledSlider(
                    "Default Volume",
                    value: $settings.radioVolume,
                    in: 0...1,
                    step: 0.1,
                    display: "\(Int(settings.radioVolume * 100))%"
                )
                Toggle("Show Mini Player", isOn: $settings.radioShowMiniPlayer)
            }
        }

        Section("TV View") {
            labeledSlider(
                "Story Duration",
                value: Binding(
                    get: { Double(settings.tvStoryDuration) },
                    set: { settings.tvStoryDuration = Int($0) }
                ),
                in: 10...60,
                step: 5,
                display: "\(settings.tvStoryDuration) sec"
            )
            Toggle("Show Progress Bar", isOn: $settings.tvShowProgress)
            Toggle("Ken Burns Effect", isOn: $settings.tvKenBurnsEnabled)
            Toggle("Show QR Code", isOn: $settings.tvShowQRCode)
            Toggle("Autoplay", isOn: $settings.tvAutoplay)
        }
    }

    // MARK: - Shared rows

    private func labeledSlider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double? = nil, display: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(display)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let step {
                Slider(value: value, in: range, step: step)
            } else {
                Slider(value: value, in: range)
            }
        }
    }

    private var cacheStorageRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cached Feed Items & Images")
                    Text(cacheStorageDetailText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Text(formattedByteCount(cacheUsage.totalBytes))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Button(isClearingCache ? "Clearing..." : "Clear Cache...", role: .destructive) {
                    showingClearCacheAlert = true
                }
                .disabled(isClearingCache || !hasCachedFeedData)
            }
        }
        .padding(.vertical, 2)
    }

    private var hasCachedFeedData: Bool {
        cacheUsage.totalBytes > 0 || !feedStore.allArticles().isEmpty
    }

    private var cacheStorageDetailText: String {
        let itemCount = feedStore.allArticles().count
        let itemWord = itemCount == 1 ? "item" : "items"
        return "\(itemCount.formatted()) saved feed \(itemWord) • Articles \(formattedByteCount(cacheUsage.articleBytes)), images/network \(formattedByteCount(cacheUsage.networkCacheBytes))"
    }

    private var useLocationBinding: Binding<Bool> {
        Binding(
            get: { settings.useLocationServices },
            set: { newValue in
                // Selecting the segment must never raise the system prompt;
                // that waits for the explicit "Continue" button.
                settings.useLocationServices = newValue
            }
        )
    }

    private func searchCity() {
        guard !citySearchText.isEmpty else { return }
        locationManager.searchCity(citySearchText) { result in
            if let (name, lat, lon) = result {
                settings.weatherCity = name
                settings.weatherLocationSelected = true
                settings.weatherLatitude = lat
                settings.weatherLongitude = lon
                settings.weatherEnabled = true
                citySearchText = ""
            }
        }
    }

    private func refreshCacheUsage() {
        Task {
            cacheUsage = await feedStore.cacheStorageUsage()
        }
    }

    private func clearCachedFeedData() {
        isClearingCache = true
        Task {
            await feedStore.clearCache()
            ImagePrefetcher.shared.clearCache()
            cacheUsage = await feedStore.cacheStorageUsage()
            isClearingCache = false
        }
    }

    private func formattedByteCount(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 bytes" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }
}

private struct SettingsWindowChromeAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> SettingsWindowChromeView {
        SettingsWindowChromeView()
    }

    func updateNSView(_ nsView: SettingsWindowChromeView, context: Context) {
        nsView.applyConfiguration()
    }

    final class SettingsWindowChromeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyConfiguration()
        }

        func applyConfiguration() {
            guard let window else { return }
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.styleMask.remove([.miniaturizable, .resizable])
        }
    }
}

/// Tappable grid of theme presets. Each card renders its sample text in the
/// Visual theme picker: one swatch per color mode showing its background and
/// accent, so the whole look is chosen at a glance instead of read from a
/// nine-item dropdown.
private struct ThemeSwatchGrid: View {
    @Binding var selection: AppearanceMode

    private let columns = [GridItem(.adaptive(minimum: 88, maximum: 130), spacing: 10)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(AppearanceMode.allCases) { mode in
                Button {
                    selection = mode
                } label: {
                    VStack(spacing: 5) {
                        ZStack(alignment: .bottomTrailing) {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(mode.swatchBackground)
                                .frame(height: 40)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(Color.primary.opacity(0.12))
                                )
                            Circle()
                                .fill(mode.swatchAccent)
                                .frame(width: 12, height: 12)
                                .padding(6)
                        }
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(selection == mode ? Color.accentColor : .clear, lineWidth: 2)
                        )
                        Text(mode.label)
                            .font(.caption)
                            .foregroundStyle(selection == mode ? .primary : .secondary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .help(mode.label)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Grid of one-tap looks: each card pairs a color theme with a typography
/// preset and previews both at once — a miniature front page in the look's
/// real wash, accent, and fonts.
private struct LookGrid: View {
    @ObservedObject var settings: SettingsStore

    private let columns = [GridItem(.adaptive(minimum: 132, maximum: 200), spacing: 10)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(StyleLook.allCases) { look in
                LookCard(look: look, isSelected: settings.isLookActive(look)) {
                    settings.applyLook(look)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct LookCard: View {
    let look: StyleLook
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        let fonts = PresetPreview(preset: look.typography)
        let mode = look.mode
        Button(action: onSelect) {
            VStack(spacing: 5) {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(mode.swatchBackground)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("The Daily")
                            .font(fonts.headlineFont)
                            .foregroundStyle(mode.swatchForeground)
                            .lineLimit(1)
                        Text("Markets climb on earnings")
                            .font(fonts.bodyFont)
                            .foregroundStyle(mode.swatchForeground.opacity(0.55))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Capsule()
                            .fill(mode.swatchAccent)
                            .frame(width: 26, height: 4)
                    }
                    .padding(10)
                }
                .frame(height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.12),
                                      lineWidth: isSelected ? 2 : 1)
                )
                .overlay(alignment: .topTrailing) {
                    if isSelected {
                        ZStack {
                            Circle().fill(Color.accentColor)
                            Image(systemName: "checkmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 16, height: 16)
                        .padding(5)
                    }
                }
                Text(look.label)
                    .font(.caption)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .help(look.blurb)
    }
}

/// Menu row for the typography preset picker: name in the preset's own
/// headline face with the tagline underneath, trailing-aligned so the
/// collapsed picker sits flush against the control's right edge.
private struct TypographyPresetRow: View {
    let preset: TypographyPreset

    var body: some View {
        let preview = PresetPreview(preset: preset)
        VStack(alignment: .trailing, spacing: 2) {
            Text(preset.label)
                .font(preview.headlineFont)
            Text(preset.tagline)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct PresetPreview {
    let headlineFont: Font
    let bodyFont: Font
    let tagline: String

    init(preset: TypographyPreset) {
        tagline = preset.tagline
        switch preset {
        case .editorial:
            headlineFont = .system(size: 14, weight: .semibold, design: .default)
            bodyFont = .custom("New York", size: 12)
        case .newsprint:
            headlineFont = .custom("Charter-Bold", size: 15)
            bodyFont = .custom("Charter", size: 12)
        case .drudgeReport:
            headlineFont = .system(size: 13, weight: .semibold, design: .monospaced)
            bodyFont = .custom("Georgia", size: 12)
        case .magazine:
            headlineFont = .custom("SF Pro Display", size: 16)
            bodyFont = .custom("SF Pro Display", size: 12)
        case .paperback:
            headlineFont = .custom("Palatino", size: 15)
            bodyFont = .custom("Palatino", size: 12)
        case .wireService:
            headlineFont = .custom("Avenir Next", size: 14)
            bodyFont = .custom("Avenir Next", size: 12)
        case .focus:
            headlineFont = .system(size: 13, weight: .semibold, design: .default)
            bodyFont = .system(size: 11, weight: .regular, design: .default)
        case .softRound:
            headlineFont = .system(size: 14, weight: .semibold, design: .rounded)
            bodyFont = .system(size: 12, weight: .regular, design: .rounded)
        case .novel:
            headlineFont = .custom("Iowan Old Style", size: 15)
            bodyFont = .custom("Iowan Old Style", size: 12)
        case .ticker:
            headlineFont = SettingsStore.terminalFont(size: 13, weight: .semibold)
            bodyFont = SettingsStore.terminalFont(size: 11)
        }
    }
}

private struct FontFamilyRow: View {
    let family: ReaderFontFamily
    let sample: String

    var body: some View {
        // Trailing-aligned: the collapsed Picker shows this row pushed against
        // the control's right edge, where a leading alignment leaves the short
        // font name floating with a ragged gap after it.
        VStack(alignment: .trailing, spacing: 2) {
            Text(family.label)
                .font(.headline)
            Text(sample)
                .font(SettingsStore.previewFont(family: family, size: 12))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Location Manager

@MainActor
final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var currentLocation: CLLocation?
    @Published var isSearching = false

    var isAuthorized: Bool {
        #if os(macOS)
        return authorizationStatus == .authorized || authorizationStatus == .authorizedAlways
        #else
        return authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
        #endif
    }

    override init() {
        super.init()
        manager.delegate = self
        authorizationStatus = manager.authorizationStatus
    }

    /// Whether an explicit permission request is waiting on the system
    /// dialog, so the grant can be followed by the location fix the user
    /// asked for. The authorization callback also fires on plain init
    /// (delegate assignment) — fetching there meant every Settings open
    /// pinged location, which macOS eventually answers with an unprompted
    /// re-consent dialog.
    private var fetchOnAuthorization = false

    // Deliberately NOT gated on CLLocationManager.locationServicesEnabled():
    // that call does a synchronous XPC round-trip (Apple warns against it on
    // the main thread) and, in a sandboxed app that has never been authorized,
    // can report false — which made the "Continue" button silently do nothing.
    // Requesting directly is Apple's recommended pattern; if services really
    // are off system-wide, authorization resolves to .denied and the UI shows
    // the Open System Settings path.
    func requestPermission() {
        // Already granted: the system dialog won't show (and the callback
        // won't fire), so fetch the fix the user just asked for directly.
        if isAuthorized {
            manager.requestLocation()
            return
        }
        fetchOnAuthorization = true
        manager.requestWhenInUseAuthorization()
    }

    func requestLocation() {
        manager.requestLocation()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.authorizationStatus = status
            if self.isAuthorized && self.fetchOnAuthorization {
                self.fetchOnAuthorization = false
                self.manager.requestLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            self.currentLocation = locations.first
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        AppLogger.shared.log("Location error: \(error)")
    }

    // Geocode city name using Open-Meteo's geocoding API (free, no key)
    func searchCity(_ query: String, completion: @escaping @MainActor ((String, Double, Double)?) -> Void) {
        isSearching = true

        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        components.queryItems = [URLQueryItem(name: "name", value: query), URLQueryItem(name: "count", value: "1"),
                                URLQueryItem(name: "language", value: "en"), URLQueryItem(name: "format", value: "json")]
        guard let url = components.url else {
            Task { @MainActor in
                self.isSearching = false
                completion(nil)
            }
            return
        }

        URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
            Task { @MainActor in
                self?.isSearching = false

                guard let data = data, error == nil else {
                    completion(nil)
                    return
                }

                do {
                    if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let results = json["results"] as? [[String: Any]],
                       let first = results.first,
                       let name = first["name"] as? String,
                       let lat = first["latitude"] as? Double,
                       let lon = first["longitude"] as? Double {
                        // Include country/admin for disambiguation
                        let admin = first["admin1"] as? String
                        let country = first["country"] as? String
                        var fullName = name
                        if let admin = admin { fullName += ", \(admin)" }
                        if let country = country { fullName += ", \(country)" }
                        completion((fullName, lat, lon))
                    } else {
                        completion(nil)
                    }
                } catch {
                    completion(nil)
                }
            }
        }.resume()
    }
}
