import SwiftUI
import AppKit
import CoreLocation

struct WelcomeView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    @StateObject private var locationManager = LocationManager()
    @State private var step: Step = .welcome
    @State private var feedURL = ""
    @State private var isAddingFeed = false
    @State private var feedError: String?
    @State private var addedFeeds: [String] = []
    @State private var citySearchText = ""
    /// Set once the user taps a preset in the Typography list; from then on
    /// theme taps no longer carry their look's typography along.
    @State private var userPickedTypography = false
    @State private var starterPackLoaded = false

    enum Step: String, CaseIterable {
        case welcome
        case appearance
        case feeds
        case weather
        case notifications
        case sync
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 32) {
                switch step {
                case .welcome:
                    welcomeStep
                case .appearance:
                    appearanceStep
                case .feeds:
                    feedsStep
                case .weather:
                    weatherStep
                case .notifications:
                    notificationsStep
                case .sync:
                    syncStep
                }
            }
            .frame(maxWidth: 520)
            .padding(40)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(settings.themeWash ?? Color(nsColor: .windowBackgroundColor))
        // UI test harness (SCREENSHOT_STAGE=1 only): jump to a step by index or name.
        .onReceive(StageHarness.viewCommands) { command in
            guard command.hasPrefix("onboardingStep:") else { return }
            let arg = String(command.dropFirst("onboardingStep:".count))
            if let index = Int(arg), Step.allCases.indices.contains(index) {
                step = Step.allCases[index]
            } else if let named = Step(rawValue: arg) {
                step = named
            }
        }
    }

    // MARK: - Welcome

    private var welcomeStep: some View {
        VStack(spacing: 24) {
            onboardingLogoView(size: 96)

            Text("Welcome to News App")
                .font(.system(size: 28, weight: .bold, design: .serif))

            Text("A fast, native RSS reader for macOS.\nLet's get you set up.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button("Get Started") {
                withAnimation { step = .appearance }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    // MARK: - Appearance

    private var appearanceStep: some View {
        VStack(spacing: 20) {
            Image(systemName: "textformat.size")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)

            VStack(spacing: 8) {
                Text("Choose Your Look")
                    .font(.system(size: 24, weight: .bold, design: .serif))

                Text("Pick a theme and typography preset. You can change these later in Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // Theme picker — each swatch previews the theme's real colors.
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                spacing: 12
            ) {
                ForEach(AppearanceMode.allCases) { mode in
                    ThemeSwatch(mode: mode, isSelected: settings.appearanceMode == mode) {
                        withAnimation(.easeOut(duration: 0.15)) {
                            // A theme that belongs to a look brings that look's
                            // typography (Terminal gets its terminal face) until
                            // the user picks a preset themselves.
                            if !userPickedTypography,
                               let look = StyleLook.allCases.first(where: { $0.mode == mode }) {
                                settings.applyLook(look)
                            } else {
                                settings.appearanceMode = mode
                                // A theme with no look of its own (System,
                                // Lavender, Forest) shouldn't keep the face a
                                // previously tapped look brought along.
                                if !userPickedTypography {
                                    settings.applyPreset(.editorial)
                                }
                            }
                        }
                    }
                }
            }

            Divider().padding(.vertical, 4)

            // Typography presets - scrollable grid
            Text("Typography")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(TypographyPreset.allCases) { preset in
                            Button {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    userPickedTypography = true
                                    settings.applyPreset(preset)
                                }
                            } label: {
                                OnboardingPresetRow(preset: preset, isSelected: settings.typographyPreset == preset, scale: settings.typeScale)
                            }
                            .buttonStyle(.plain)
                            .id(preset)
                        }
                    }
                    .padding(.trailing, 2)
                    .padding(.bottom, 16)
                }
                .frame(maxHeight: 300)
                // Soft fade at the bottom edge so a card cut by the viewport
                // reads as "more below" instead of a hard clip.
                .mask(
                    VStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 20)
                    }
                )
                // A look can change the preset from the theme row above, which
                // may be far down the list; keep the selected card visible.
                .onChange(of: settings.typographyPreset) { _, preset in
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(preset, anchor: .center)
                    }
                }
            }

            // Type scale
            VStack(spacing: 4) {
                HStack {
                    Text("Size")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text("\(String(format: "%.0f%%", settings.typeScale * 100))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settings.typeScale, in: 0.75...2.0, step: 0.05)
            }

            HStack {
                Spacer()
                Button("Next") {
                    withAnimation { step = .feeds }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Feeds

    private var feedsStep: some View {
        VStack(spacing: 20) {
            onboardingLogoView(size: 56)

            VStack(spacing: 8) {
                Text("Add Your Feeds")
                    .font(.system(size: 24, weight: .bold, design: .serif))

                Text("Paste any website or feed URL, import from another reader, or start with a curated starter pack.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // Add by URL
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    TextField("e.g. nytimes.com or a feed URL", text: $feedURL)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addFeed() }

                    Button("Add") { addFeed() }
                        .buttonStyle(.borderedProminent)
                        .disabled(feedURL.isEmpty || isAddingFeed)

                    if isAddingFeed {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if let error = feedError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if !addedFeeds.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(addedFeeds, id: \.self) { name in
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                            Text(name)
                                .font(.caption)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.08)))
            }

            Divider().padding(.vertical, 4)

            // Quick actions
            HStack(spacing: 16) {
                Button {
                    importOPML()
                } label: {
                    Label("Import OPML", systemImage: "doc.badge.plus")
                }

                Button {
                    loadStarterPack()
                } label: {
                    Label("Load Starter Pack", systemImage: "star.fill")
                }
                .disabled(starterPackLoaded)
            }
            .buttonStyle(.bordered)

            Text("The starter pack includes nearly 50 feeds from major news outlets across world news, tech, business, science, and more.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)

            Spacer().frame(height: 4)

            HStack {
                Button("Skip") {
                    withAnimation { step = .weather }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                Button("Next") {
                    withAnimation { step = .weather }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Weather

    private var weatherStep: some View {
        VStack(spacing: 20) {
            Image(systemName: "cloud.sun.fill")
                .font(.system(size: 40))
                .foregroundStyle(.orange, .blue)

            VStack(spacing: 8) {
                Text("Set Your Location")
                    .font(.system(size: 24, weight: .bold, design: .serif))

                Text("Optional. Shows local weather in the toolbar and newspaper view.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // Location method
            Picker("", selection: locationMethodBinding) {
                Text("Enter City").tag(false)
                Text("Use My Location").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if settings.useLocationServices {
                // Auto-detect location
                if locationManager.isAuthorized {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Location Access Granted")
                                .font(.body)
                            if !settings.weatherCity.isEmpty {
                                Text(settings.weatherDisplayName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Detecting...")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.08)))
                    .onAppear {
                        // Access was granted earlier, so choosing this segment
                        // shows no prompt and no Continue button; fetch the fix
                        // here or "Detecting..." never resolves.
                        if settings.weatherCity.isEmpty {
                            locationManager.requestLocation()
                        }
                    }
                } else if locationManager.authorizationStatus == .denied {
                    HStack(spacing: 12) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.red)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Location Access Denied")
                            Button("Open System Settings") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.08)))
                } else {
                    Button {
                        locationManager.requestPermission()
                    } label: {
                        Label("Continue", systemImage: "location.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                // Manual city entry
                HStack(spacing: 8) {
                    TextField("Search for a city...", text: $citySearchText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { searchCity() }

                    Button("Search") { searchCity() }
                        .buttonStyle(.borderedProminent)
                        .disabled(citySearchText.isEmpty)

                    if locationManager.isSearching {
                        ProgressView().controlSize(.small)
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
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 8).fill((settings.themeAccent ?? .blue).opacity(0.08)))
                }
            }

            Divider()
                .padding(.top, 4)

            // Temperature unit picker — pre-selected based on the user's locale.
            VStack(alignment: .leading, spacing: 6) {
                Text("Temperature units")
                    .font(.system(size: 13, weight: .semibold))
                Picker("Temperature units", selection: $settings.weatherUnits) {
                    ForEach(WeatherUnits.allCases) { unit in
                        Text(unit.displayName).tag(unit)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("You can change this later in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer().frame(height: 8)

            HStack {
                Button("Back") {
                    withAnimation { step = .feeds }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                Button("Next") {
                    settings.weatherEnabled = hasSavedWeatherLocation
                    withAnimation { step = .notifications }
                }
                .buttonStyle(.borderedProminent)
            }
        }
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
            // Only to finish a half-completed setup (granted but no city
            // resolved yet) — an unconditional fix pings location every time
            // this step appears.
            if locationManager.isAuthorized && settings.weatherCity.isEmpty {
                locationManager.requestLocation()
            }
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func onboardingLogoView(size: CGFloat) -> some View {
        if let image = onboardingLogoImage {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        }
    }

    private var onboardingLogoImage: NSImage? {
        if let namedImage = NSImage(named: NSImage.Name("WelcomeLogo")) {
            return namedImage
        }
        if let url = Bundle.module.url(forResource: "WelcomeLogo", withExtension: "png"),
           let bundledImage = NSImage(contentsOf: url) {
            return bundledImage
        }
        return NSApplication.shared.applicationIconImage
    }

    private var locationMethodBinding: Binding<Bool> {
        Binding(
            get: { settings.useLocationServices },
            set: { newValue in
                // Selecting the segment must never raise the system prompt;
                // that waits for the explicit "Continue" button.
                settings.useLocationServices = newValue
            }
        )
    }

    // MARK: - Notifications

    /// Optional notification opt-in. Neutral by design for App Review: states
    /// what notifications are used for, offers an equal-weight "Not Now", and
    /// notes it can be changed in System Settings at any time.
    private var notificationsStep: some View {
        VStack(spacing: 20) {
            Image(systemName: "bell.badge")
                .font(.system(size: 40))
                .foregroundStyle(settings.themeAccent ?? .blue)

            VStack(spacing: 8) {
                Text("Story Notifications")
                    .font(.system(size: 24, weight: .bold, design: .serif))

                Text("Optional. Topics let you follow a subject by keywords across all your feeds. With notifications on, the app can post an alert when a refresh finds new matching stories while it's open. You can change this anytime in System Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            HStack {
                Button("Back") {
                    withAnimation { step = .weather }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                Button("Not Now") {
                    advanceFromNotifications()
                }
                .buttonStyle(.bordered)

                // Neutral advancement, not a call to action. App Review has
                // flagged imperative "Turn On Notifications"-style buttons as
                // pressuring people toward a grant they may not want; the HIG
                // asks for wording that doesn't make people feel pressured.
                // The system prompt this leads to is where the real choice is
                // made, and "Not Now" beside it declines without even asking.
                Button("Continue") {
                    Task {
                        await TopicNotificationManager.shared.ensureAuthorization()
                        advanceFromNotifications()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func advanceFromNotifications() {
        if CloudSyncManager.isCloudKitEntitled {
            withAnimation { step = .sync }
        } else {
            settings.hasCompletedOnboarding = true
        }
    }

    // MARK: - Sync

    private var syncStep: some View {
        VStack(spacing: 20) {
            Image(systemName: "icloud")
                .font(.system(size: 40))
                .foregroundStyle(settings.themeAccent ?? .blue)

            VStack(spacing: 8) {
                Text("Sync Across Your Devices")
                    .font(.system(size: 24, weight: .bold, design: .serif))

                Text("Optional. Keep your feeds and read & bookmarked articles in sync over iCloud, private to your account. You can change this anytime in Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Toggle(isOn: $settings.cloudSyncEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use iCloud Sync")
                        .font(.body)
                    Text("Stored in your private iCloud database.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))

            HStack {
                Button("Back") {
                    withAnimation { step = .notifications }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                Button("Finish Setup") {
                    settings.hasCompletedOnboarding = true
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var hasSavedWeatherLocation: Bool {
        settings.hasWeatherLocation
    }

    private func loadStarterPack() {
        let added = feedStore.loadStarterPack()
        addedFeeds.append("\(added) starter feeds loaded")
        starterPackLoaded = true
    }

    private func addFeed() {
        let input = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        isAddingFeed = true
        feedError = nil

        Task {
            let result = await feedStore.addFeed(from: input)
            isAddingFeed = false
            switch result {
            case .success(let feed):
                addedFeeds.append(feed.name)
                feedURL = ""
            case .failure:
                feedError = "Couldn't find a feed at that URL. Try pasting a direct feed URL."
            }
        }
    }

    private func importOPML() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.xml, .data]
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false

        if panel.runModal() == .OK, let url = panel.url {
            let count = feedStore.importOPML(from: url)
            if count > 0 {
                addedFeeds.append("\(count) feeds imported from OPML")
            } else {
                feedError = "No new feeds found in that OPML file."
            }
        }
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
}

// MARK: - Onboarding Preset Row

private struct OnboardingPresetRow: View {
    let preset: TypographyPreset
    let isSelected: Bool
    var scale: Double = 1.0

    // Mirror the Size slider directly so the preview keeps scaling across the
    // full 75–200% range; the headline auto-shrinks and body truncates so the
    // card stays tidy at the extremes.
    private var s: Double { scale }

    var body: some View {
        let spec = OnboardingPresetSpec(preset)
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(preset.label.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                Text("Global Markets Climb on Tech Earnings")
                    .font(SettingsStore.previewFont(family: spec.titleFamily, size: spec.titleSize * s, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                Text("BUSINESS · 4 MIN READ")
                    .font(SettingsStore.previewFont(family: spec.metaFamily, size: spec.metaSize * s))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text("Major indices advanced Friday as strong results from chipmakers lifted sentiment across sectors.")
                    .font(SettingsStore.previewFont(family: spec.bodyFamily, size: spec.bodySize * s))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
            }

            Spacer(minLength: 0)

            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 16))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.35))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isSelected ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.07),
                        lineWidth: isSelected ? 1.5 : 1)
        )
        // No size animation: animating font size makes reflowing body text
        // ghost/overlap as words jump between lines.
    }
}

/// The fonts and sizes a preset actually applies, mirrored from
/// `SettingsStore.applyPreset` so each onboarding card reads as a true preview:
/// the headline/meta in the preset's list font, the body in its reader font.
private struct OnboardingPresetSpec {
    let titleFamily: ReaderFontFamily
    let titleSize: Double
    let metaFamily: ReaderFontFamily
    let metaSize: Double
    let bodyFamily: ReaderFontFamily
    let bodySize: Double

    // Headlines run clearly larger than body (~1.4–1.7×) so the hierarchy holds
    // at every Size-slider setting — at 200% the headline should still dominate,
    // not match the body. Magazine gets the biggest display headline; the dense
    // wire styles (Drudge, Wire Service) stay tighter.
    init(_ preset: TypographyPreset) {
        switch preset {
        case .editorial:
            titleFamily = .sans;     titleSize = 18; metaFamily = .sans;     metaSize = 10; bodyFamily = .classic;  bodySize = 12
        case .newsprint:
            titleFamily = .charter;  titleSize = 19; metaFamily = .charter;  metaSize = 10; bodyFamily = .charter;  bodySize = 12
        case .drudgeReport:
            titleFamily = .mono;     titleSize = 15; metaFamily = .mono;     metaSize = 9;  bodyFamily = .georgia;  bodySize = 11
        case .magazine:
            titleFamily = .display;  titleSize = 22; metaFamily = .display;  metaSize = 10; bodyFamily = .display;  bodySize = 13
        case .paperback:
            titleFamily = .palatino; titleSize = 18; metaFamily = .palatino; metaSize = 10; bodyFamily = .palatino; bodySize = 12
        case .wireService:
            titleFamily = .avenir;   titleSize = 15; metaFamily = .avenir;   metaSize = 9;  bodyFamily = .avenir;   bodySize = 11
        case .focus:
            titleFamily = .sans;     titleSize = 16; metaFamily = .sans;     metaSize = 9;  bodyFamily = .sans;     bodySize = 11
        case .softRound:
            titleFamily = .rounded;  titleSize = 18; metaFamily = .rounded;  metaSize = 10; bodyFamily = .rounded;  bodySize = 12
        case .novel:
            titleFamily = .iowan;    titleSize = 18; metaFamily = .iowan;    metaSize = 10; bodyFamily = .iowan;    bodySize = 12
        case .ticker:
            titleFamily = .terminal; titleSize = 15; metaFamily = .terminal; metaSize = 9;  bodyFamily = .terminal; bodySize = 11
        }
    }
}

// MARK: - Theme Swatch

/// A compact card that previews a theme's real colors — a miniature "page"
/// rendered in the theme's wash, foreground, and accent so each option reads
/// at a glance instead of a flat black/white/gray square.
private struct ThemeSwatch: View {
    let mode: AppearanceMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                preview
                Text(mode.label)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private var preview: some View {
        page
            .frame(height: 58)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.12),
                        lineWidth: isSelected ? 2 : 1
                    )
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
            .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
    }

    @ViewBuilder
    private var page: some View {
        if mode == .system {
            // System adapts to macOS, so split the swatch dark/light diagonally.
            mockPage(
                background: LinearGradient(
                    stops: [
                        .init(color: Color(white: 0.12), location: 0.5),
                        .init(color: Color(white: 0.97), location: 0.5)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                foreground: .gray,
                accent: mode.swatchAccent
            )
        } else {
            mockPage(
                background: mode.swatchBackground,
                foreground: mode.swatchForeground,
                accent: mode.swatchAccent
            )
        }
    }

    private func mockPage<Background: ShapeStyle>(
        background: Background,
        foreground: Color,
        accent: Color
    ) -> some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(background)

            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(foreground.opacity(0.9)).frame(width: 40, height: 5)   // headline
                Capsule().fill(accent).frame(width: 22, height: 5)                    // accent tag
                Capsule().fill(foreground.opacity(0.3)).frame(height: 3)
                    .frame(maxWidth: .infinity, alignment: .leading)                  // body line
                Capsule().fill(foreground.opacity(0.3)).frame(width: 30, height: 3)   // short line
            }
            .padding(9)
        }
    }
}

// Shared with the Settings theme swatch grid (SettingsView).
extension AppearanceMode {
    /// Background wash drawn behind the swatch's mock page.
    var swatchBackground: Color {
        switch self {
        case .system: return Color(white: 0.12)
        case .dark:   return Color(white: 0.11)
        case .light:  return Color(white: 0.98)
        default:      return washColor ?? Color(white: 0.5)
        }
    }

    /// Text/line color that reads against the swatch background.
    var swatchForeground: Color {
        switch self {
        case .dark, .midnight, .ocean, .forest: return .white
        case .terminal:              return Color(red: 1.00, green: 0.72, blue: 0.30)
        case .system:                return .gray
        default:                     return Color(white: 0.15)
        }
    }

    /// Accent used for the little highlighted tag; falls back to system blue.
    var swatchAccent: Color { accentColor ?? .accentColor }
}
