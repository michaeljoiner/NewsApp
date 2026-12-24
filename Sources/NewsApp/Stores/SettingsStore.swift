import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
import Combine

/// Temperature + wind units for the weather widgets.
enum WeatherUnits: String, CaseIterable, Identifiable, Codable {
    case fahrenheit
    case celsius

    var id: String { rawValue }

    /// Sensible initial value for the onboarding picker. Derived from the user's locale
    /// (US uses Fahrenheit; everyone else uses Celsius). The user can override in the
    /// onboarding step or later in Settings.
    static var systemDefault: WeatherUnits {
        Locale.current.measurementSystem == .us ? .fahrenheit : .celsius
    }

    var temperatureSymbol: String {
        switch self {
        case .fahrenheit: return "°F"
        case .celsius: return "°C"
        }
    }

    /// Short suffix for display in the toolbar (no extra space — e.g. "72°").
    var temperatureSuffixShort: String { "°" }

    var windSpeedLabel: String {
        switch self {
        case .fahrenheit: return "mph"
        case .celsius: return "km/h"
        }
    }

    /// Open-Meteo's URL query value for `temperature_unit`.
    var openMeteoTemperatureParameter: String {
        switch self {
        case .fahrenheit: return "fahrenheit"
        case .celsius: return "celsius"
        }
    }

    /// Open-Meteo's URL query value for `windspeed_unit`.
    var openMeteoWindspeedParameter: String {
        switch self {
        case .fahrenheit: return "mph"
        case .celsius: return "kmh"
        }
    }

    var displayName: String {
        switch self {
        case .fahrenheit: return "Fahrenheit"
        case .celsius: return "Celsius"
        }
    }
}

/// Sort order for categories and the feeds inside them in the sidebar.
enum SidebarSortMode: String, CaseIterable, Identifiable, Codable {
    case alphabetical
    case byUnreadCount
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .alphabetical: return "Alphabetical"
        case .byUnreadCount: return "Unread Count"
        case .custom: return "Custom Order"
        }
    }
}

enum SidebarCustomOrderItemKind: String, Codable {
    case list
    case category
}

struct SidebarCustomOrderItem: Codable, Hashable, Identifiable {
    var kind: SidebarCustomOrderItemKind
    var value: String

    var id: String { "\(kind.rawValue):\(value)" }

    static func list(_ id: UUID) -> SidebarCustomOrderItem {
        SidebarCustomOrderItem(kind: .list, value: id.uuidString)
    }

    static func category(_ name: String) -> SidebarCustomOrderItem {
        SidebarCustomOrderItem(kind: .category, value: name)
    }
}

enum BadgeCountMode: String, CaseIterable, Identifiable, Codable {
    case unread
    case newSinceSession
    case newSinceRefresh

    var id: String { rawValue }
    var label: String {
        switch self {
        case .unread: return "Unread"
        case .newSinceSession: return "New This Session"
        case .newSinceRefresh: return "New Since Refresh"
        }
    }

    var shortLabel: String {
        switch self {
        case .unread: return "unread"
        case .newSinceSession: return "new"
        case .newSinceRefresh: return "new"
        }
    }

    var description: String {
        switch self {
        case .unread: return "Total articles you haven't read"
        case .newSinceSession: return "Articles added since the app launched"
        case .newSinceRefresh: return "Articles added since the last refresh"
        }
    }
}

#if canImport(AppKit)
private final class WeakSettingsBox: @unchecked Sendable {
    weak var value: SettingsStore?
    init(_ value: SettingsStore) { self.value = value }
}
#endif

final class SettingsStore: ObservableObject {
    init() {
        Self.migrateLegacyTypographyPreset()
        Self.migrateTerminalFont()
        syncAppKitTheme()
        #if canImport(AppKit)
        let box = WeakSettingsBox(self)
        systemObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            // The global default lags the notification slightly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                box.value?.refreshSystemIsDark()
            }
        }
        #endif
    }

    #if canImport(AppKit)
    private var systemObserver: NSObjectProtocol?
    deinit {
        if let systemObserver { DistributedNotificationCenter.default().removeObserver(systemObserver) }
    }

    /// OS dark-mode state read from the global default (not NSApp's
    /// effectiveAppearance, which reflects our own forced override).
    @Published private(set) var systemIsDark: Bool =
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"

    fileprivate func refreshSystemIsDark() {
        let dark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        if dark != systemIsDark { systemIsDark = dark }
    }
    #else
    var systemIsDark: Bool { false }
    #endif

    /// Always concrete. `.preferredColorScheme(nil)` leaves SwiftUI's last
    /// explicit scheme applied (Settings stayed light after returning to
    /// System), so System resolves to the live OS appearance instead.
    var resolvedColorScheme: ColorScheme {
        colorScheme ?? (systemIsDark ? .dark : .light)
    }

    /// The Terminal appearance used to force the bundled terminal face,
    /// ignoring the Reader/List font pickers. Now that font family is
    /// authoritative (and Terminal is a selectable family), decoupling them
    /// would suddenly render existing Terminal users' readers in whatever
    /// family was stored-but-ignored. One-time: if they're on Terminal, pin
    /// their fonts to the Terminal family so the look is unchanged — and now
    /// the pickers actually work if they want something else.
    private static func migrateTerminalFont() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "terminalFontMigrated") else { return }
        defaults.set(true, forKey: "terminalFontMigrated")
        guard defaults.string(forKey: "appearanceMode") == AppearanceMode.terminal.rawValue else { return }
        defaults.set(ReaderFontFamily.terminal.rawValue, forKey: "readerFontFamily")
        defaults.set(ReaderFontFamily.terminal.rawValue, forKey: "listFontFamily")
    }

    /// 1.2 stored different TypographyPreset raw values. Without this, an
    /// existing user's stored string fails to decode and @AppStorage silently
    /// falls back to the default, so the Settings grid shows the wrong preset
    /// selected. Map each old value to its closest new preset once.
    private static func migrateLegacyTypographyPreset() {
        let defaults = UserDefaults.standard
        guard let stored = defaults.string(forKey: "typographyPreset"),
              TypographyPreset(rawValue: stored) == nil else { return }
        let legacyMap: [String: TypographyPreset] = [
            "nightReader": .editorial,
            "newspaperClassic": .newsprint,
            "drudgeCondensed": .drudgeReport,
            "minimalUtility": .focus,
            "metroWire": .wireService,
            "monoLedger": .drudgeReport,
            "quietSerif": .paperback,
            "roundDeck": .softRound,
            "compactPro": .focus
        ]
        if let migrated = legacyMap[stored] {
            defaults.set(migrated.rawValue, forKey: "typographyPreset")
        }
    }

    @AppStorage("appearanceMode") var appearanceMode: AppearanceMode = .dark
    @AppStorage("readerFontFamily") var readerFontFamily: ReaderFontFamily = .serif
    @AppStorage("readerFontSize") var readerFontSize: Double = 18
    @AppStorage("readerLineSpacing") var readerLineSpacing: Double = 6
    @AppStorage("readerMaxWidth") var readerMaxWidth: Double = 720
    @AppStorage("typeScale") var typeScale: Double = 1.0
    @AppStorage("listDensity") var listDensity: ListDensity = .comfortable
    @AppStorage("defaultReaderMode") var defaultReaderMode: ReaderDisplayMode = .reader
    @AppStorage("articleListStyle") var articleListStyle: ArticleListStyle = .standard
    @AppStorage("listFontFamily") var listFontFamily: ReaderFontFamily = .sans
    @AppStorage("typographyPreset") var typographyPreset: TypographyPreset = .editorial
    @AppStorage("feedTitleSize") var feedTitleSize: Double = 13
    @AppStorage("feedSubtitleSize") var feedSubtitleSize: Double = 11
    @AppStorage("articleTitleSize") var articleTitleSize: Double = 14
    @AppStorage("articleSummarySize") var articleSummarySize: Double = 12
    @AppStorage("articleMetaSize") var articleMetaSize: Double = 11
    @AppStorage("markReadOnOpen") var markReadOnOpen: Bool = true
    /// Mark stories read as their rows scroll off the top of a list — the
    /// triage-reader idiom. Off by default; deliberate readers hate it.
    @AppStorage("markReadOnScroll") var markReadOnScroll: Bool = false
    @AppStorage("readerCleanupEnabled") var readerCleanupEnabled: Bool = true
    @AppStorage("automaticFullArticles") var automaticFullArticles: Bool = true
    @AppStorage("personalizedTodayEnabled") var personalizedTodayEnabled: Bool = true
    @AppStorage("autoRefreshEnabled") var autoRefreshEnabled: Bool = true
    @AppStorage("refreshIntervalMinutes") var refreshIntervalMinutes: Int = 30
    @AppStorage("blockAdsEnabled") var blockAdsEnabled: Bool = true
    @AppStorage("cacheImagesEnabled") var cacheImagesEnabled: Bool = true
    @AppStorage("preferMobileSite") var preferMobileSite: Bool = false

    // Liquid Glass
    @AppStorage("liquidGlassEnabled") var liquidGlassEnabled: Bool = true
    /// 0 = fully transparent glass, 1 = solid panes. Applied as the opacity of
    /// the window-background wash drawn over the behind-window blur.
    @AppStorage("liquidGlassOpacity") var liquidGlassOpacity: Double = 0.55

    // Weather & Location
    @AppStorage("weatherEnabled") var weatherEnabled: Bool = false
    @AppStorage("weatherCity") var weatherCity: String = ""
    @AppStorage("weatherLatitude") var weatherLatitude: Double = 0
    @AppStorage("weatherLongitude") var weatherLongitude: Double = 0
    @AppStorage("weatherLocationSelected") var weatherLocationSelected: Bool = false
    /// Reverse-geocoded city for a Use My Location choice, and the rounded
    /// coordinates it was resolved for (see `WeatherPlaceResolver`).
    @AppStorage("weatherPlaceName") var weatherPlaceName: String = ""
    @AppStorage("weatherPlaceKey") var weatherPlaceKey: String = ""

    /// City text for UI: the resolved name for located users, else `weatherCity`.
    var weatherDisplayName: String {
        let key = WeatherLocation.placeKey(latitude: weatherLatitude, longitude: weatherLongitude)
        return WeatherLocation.displayName(
            city: weatherCity,
            placeName: weatherPlaceKey == key ? weatherPlaceName : "")
    }

    var hasWeatherLocation: Bool {
        (weatherLocationSelected || weatherLatitude != 0 || weatherLongitude != 0)
            && WeatherLocation.isValid(latitude: weatherLatitude, longitude: weatherLongitude)
    }
    @AppStorage("useLocationServices") var useLocationServices: Bool = false
    @AppStorage("weatherUnits") var weatherUnits: WeatherUnits = WeatherUnits.systemDefault

    // TV View Settings
    @AppStorage("tvStoryDuration") var tvStoryDuration: Int = 20
    @AppStorage("tvShowProgress") var tvShowProgress: Bool = true
    @AppStorage("tvKenBurnsEnabled") var tvKenBurnsEnabled: Bool = true
    @AppStorage("tvAutoplay") var tvAutoplay: Bool = true
    @AppStorage("tvShowQRCode") var tvShowQRCode: Bool = true

    // Radio Settings
    @AppStorage("radioEnabled") var radioEnabled: Bool = true
    @AppStorage("radioVolume") var radioVolume: Double = 0.8
    @AppStorage("radioShowMiniPlayer") var radioShowMiniPlayer: Bool = true

    // Data Retention Settings
    @AppStorage("articleRetentionDays") var articleRetentionDays: Int = 30

    // Badge Count Settings
    @AppStorage("badgeCountMode") var badgeCountMode: BadgeCountMode = .unread

    // Sidebar controls
    @AppStorage("sidebarFilterUnreadOnly") var sidebarFilterUnreadOnly: Bool = false
    @AppStorage("sidebarSortMode") private var sidebarSortModeStorage: SidebarSortMode = .alphabetical
    /// Computed over the storage so a sort-mode change stages the sidebar
    /// prefs record like every other arrangement edit — a raw @AppStorage
    /// here meant switching modes alone never synced to other devices.
    var sidebarSortMode: SidebarSortMode {
        get { sidebarSortModeStorage }
        set {
            guard newValue != sidebarSortModeStorage else { return }
            sidebarSortModeStorage = newValue
            NotificationCenter.default.post(name: .sidebarArrangementChanged, object: nil)
        }
    }
    /// Applies a sort mode that arrived from iCloud. Skips the arrangement
    /// notification on purpose: the sync manager's observer is delivered
    /// asynchronously (queue: .main), after `isApplyingRemoteChanges` has
    /// already cleared, so a posting setter would echo the remote value
    /// straight back as a fresh upload.
    func applyRemoteSidebarSortMode(_ mode: SidebarSortMode) {
        guard mode != sidebarSortModeStorage else { return }
        sidebarSortModeStorage = mode
    }

    /// JSON-encoded array of category names that are currently collapsed in the sidebar.
    /// Stored via `@AppStorage` as a String so `Set<String>` can persist across launches;
    /// access through `collapsedCategories` rather than this raw property.
    @AppStorage("collapsedCategoriesJSON") var collapsedCategoriesJSON: String = "[]"
    /// JSON-encoded array of account UUID strings whose sidebar sections are
    /// collapsed. Same storage pattern as `collapsedCategoriesJSON`; access
    /// through `collapsedAccountIDs`. Only meaningful once service accounts
    /// exist (sections don't render otherwise).
    @AppStorage("collapsedAccountIDsJSON") var collapsedAccountIDsJSON: String = "[]"
    /// Whether the sidebar's Topics section is collapsed — lets a long topics
    /// list fold away for a cleaner sidebar, like the account and category
    /// sections.
    @AppStorage("topicsSectionCollapsed") var topicsSectionCollapsed: Bool = false
    /// JSON-encoded array of category names in the user's preferred order. Used when
    /// `sidebarSortMode == .custom`. Survives changes to the sort mode so switching
    /// back to Custom restores the last-saved order.
    @AppStorage("customCategoryOrderJSON") var customCategoryOrderJSON: String = "[]"
    /// JSON-encoded flat order for reorderable sidebar rows in Custom Order mode.
    /// Smart lists stay fixed; user lists and feed categories share this order.
    @AppStorage("customSidebarItemOrderJSON") var customSidebarItemOrderJSON: String = "[]"
    /// JSON-encoded `[accountID: [category]]` map for Custom Order mode once
    /// account sections render. An account without an entry falls back to the
    /// global `customCategoryOrder`, so existing arrangements survive adding
    /// a service account until the user reorders that section.
    @AppStorage("customCategoryOrderByAccountJSON") var customCategoryOrderByAccountJSON: String = "{}"
    /// JSON-encoded `["accountID\u{1}category": [feedID]]` map: the user's
    /// feed order inside one category of one account (feeds can sit in several
    /// categories, so the order is per pair). Missing entry = alphabetical.
    @AppStorage("customFeedOrderJSON") var customFeedOrderJSON: String = "{}"
    /// JSON-encoded account-section order (account UUID strings, local
    /// included). Accounts not listed keep their default position.
    @AppStorage("customAccountOrderJSON") var customAccountOrderJSON: String = "[]"

    // Decode caches for the JSON-backed sidebar settings. The getters below run
    // several times per sidebar render, and a JSONDecoder round-trip per access
    // adds up. Keyed by the raw JSON string so any writer — the setters here or
    // an external one like cloud sync replacing the @AppStorage value — is
    // picked up by a cheap string compare.
    private var collapsedCategoriesCache: (json: String, value: Set<String>)?
    private var collapsedAccountIDsCache: (json: String, value: Set<String>)?
    private var customCategoryOrderCache: (json: String, value: [String])?
    private var customSidebarItemOrderCache: (json: String, value: [SidebarCustomOrderItem])?
    private var customCategoryOrderByAccountCache: (json: String, value: [String: [String]])?
    private var customFeedOrderCache: (json: String, value: [String: [String]])?
    private var customAccountOrderCache: (json: String, value: [String])?

    /// User-collapsed category names. Backed by `collapsedCategoriesJSON` so changes
    /// persist and trigger SwiftUI re-renders through `@AppStorage` observation.
    var collapsedCategories: Set<String> {
        get {
            let json = collapsedCategoriesJSON
            if let cached = collapsedCategoriesCache, cached.json == json {
                return cached.value
            }
            guard let data = json.data(using: .utf8),
                  let array = try? JSONDecoder().decode([String].self, from: data) else {
                return []
            }
            let value = Set(array)
            collapsedCategoriesCache = (json, value)
            return value
        }
        set {
            let sorted = Array(newValue).sorted()
            if let data = try? JSONEncoder().encode(sorted),
               let json = String(data: data, encoding: .utf8) {
                collapsedCategoriesJSON = json
                collapsedCategoriesCache = (json, newValue)
            }
        }
    }

    /// Ordered list of category names for `.custom` sort. Categories not in the list
    /// fall through to alphabetical (so newly-added categories don't disappear).
    var customCategoryOrder: [String] {
        get {
            let json = customCategoryOrderJSON
            if let cached = customCategoryOrderCache, cached.json == json {
                return cached.value
            }
            guard let data = json.data(using: .utf8),
                  let array = try? JSONDecoder().decode([String].self, from: data) else {
                return []
            }
            customCategoryOrderCache = (json, array)
            return array
        }
        set {
            if let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8), json != customCategoryOrderJSON {
                customCategoryOrderJSON = json
                customCategoryOrderCache = (json, newValue)
                NotificationCenter.default.post(name: .sidebarArrangementChanged, object: nil)
            }
        }
    }

    var customSidebarItemOrder: [SidebarCustomOrderItem] {
        get {
            let json = customSidebarItemOrderJSON
            if let cached = customSidebarItemOrderCache, cached.json == json {
                return cached.value
            }
            guard let data = json.data(using: .utf8),
                  let array = try? JSONDecoder().decode([SidebarCustomOrderItem].self, from: data) else {
                return []
            }
            customSidebarItemOrderCache = (json, array)
            return array
        }
        set {
            if let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8) {
                if json != customSidebarItemOrderJSON {
                    customSidebarItemOrderJSON = json
                    customSidebarItemOrderCache = (json, newValue)
                    NotificationCenter.default.post(name: .sidebarArrangementChanged, object: nil)
                }
            }
        }
    }

    /// Per-account category order for `.custom` sort, keyed by account UUID
    /// string. Only consulted when account sections render; see
    /// `categoryOrder(forAccount:)` for the global-order fallback.
    var customCategoryOrderByAccount: [String: [String]] {
        get {
            let json = customCategoryOrderByAccountJSON
            if let cached = customCategoryOrderByAccountCache, cached.json == json {
                return cached.value
            }
            guard let data = json.data(using: .utf8),
                  let map = try? JSONDecoder().decode([String: [String]].self, from: data) else {
                return [:]
            }
            customCategoryOrderByAccountCache = (json, map)
            return map
        }
        set {
            // Sorted keys keep the JSON stable for the equality check below —
            // dictionary encoding order is otherwise nondeterministic.
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            if let data = try? encoder.encode(newValue),
               let json = String(data: data, encoding: .utf8), json != customCategoryOrderByAccountJSON {
                customCategoryOrderByAccountJSON = json
                customCategoryOrderByAccountCache = (json, newValue)
                NotificationCenter.default.post(name: .sidebarArrangementChanged, object: nil)
            }
        }
    }

    /// The category order to apply inside one account's sidebar section. An
    /// account the user hasn't reordered yet inherits the global order, which
    /// is exactly what every account shared before per-account ordering.
    func categoryOrder(forAccount accountID: String) -> [String] {
        customCategoryOrderByAccount[accountID] ?? customCategoryOrder
    }

    func setCategoryOrder(_ order: [String], forAccount accountID: String) {
        var map = customCategoryOrderByAccount
        map[accountID] = order
        customCategoryOrderByAccount = map
    }

    /// Per-(account, category) feed order for `.custom` sort. Feed IDs listed
    /// come first; feeds not listed fall through to alphabetical, so new
    /// subscriptions don't vanish from a hand-ordered category.
    var customFeedOrderByCategory: [String: [String]] {
        get {
            let json = customFeedOrderJSON
            if let cached = customFeedOrderCache, cached.json == json {
                return cached.value
            }
            guard let data = json.data(using: .utf8),
                  let map = try? JSONDecoder().decode([String: [String]].self, from: data) else {
                return [:]
            }
            customFeedOrderCache = (json, map)
            return map
        }
        set {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            if let data = try? encoder.encode(newValue),
               let json = String(data: data, encoding: .utf8), json != customFeedOrderJSON {
                customFeedOrderJSON = json
                customFeedOrderCache = (json, newValue)
                NotificationCenter.default.post(name: .sidebarArrangementChanged, object: nil)
            }
        }
    }

    /// Installs a feed order that arrived from iCloud. Skips the arrangement
    /// notification on purpose (same reason as `applyRemoteSidebarSortMode`).
    func applyRemoteFeedOrder(_ map: [String: [String]]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(map),
              let json = String(data: data, encoding: .utf8), json != customFeedOrderJSON else { return }
        customFeedOrderJSON = json
        customFeedOrderCache = (json, map)
    }

    /// Key for one category inside one account section. Local feeds use
    /// `Account.localAccountID`, so the scheme is uniform with or without
    /// service accounts.
    static func feedOrderKey(accountID: String, category: String) -> String {
        "\(accountID)\u{1}\(category)"
    }

    func feedOrder(accountID: String, category: String) -> [String] {
        customFeedOrderByCategory[Self.feedOrderKey(accountID: accountID, category: category)] ?? []
    }

    func setFeedOrder(_ order: [String], accountID: String, category: String) {
        var map = customFeedOrderByCategory
        map[Self.feedOrderKey(accountID: accountID, category: category)] = order
        customFeedOrderByCategory = map
    }

    /// Order of the account sections themselves (UUID strings). Applied over
    /// the store's default (local first, then service accounts by creation).
    var customAccountOrder: [String] {
        get {
            let json = customAccountOrderJSON
            if let cached = customAccountOrderCache, cached.json == json {
                return cached.value
            }
            guard let data = json.data(using: .utf8),
                  let array = try? JSONDecoder().decode([String].self, from: data) else {
                return []
            }
            customAccountOrderCache = (json, array)
            return array
        }
        set {
            if let data = try? JSONEncoder().encode(newValue),
               let json = String(data: data, encoding: .utf8), json != customAccountOrderJSON {
                customAccountOrderJSON = json
                customAccountOrderCache = (json, newValue)
                NotificationCenter.default.post(name: .sidebarArrangementChanged, object: nil)
            }
        }
    }

    /// Collapsed account sections, as UUID strings. Mirrors
    /// `collapsedCategories` (accounts collapse like categories, PRD §5.2).
    var collapsedAccountIDs: Set<String> {
        get {
            let json = collapsedAccountIDsJSON
            if let cached = collapsedAccountIDsCache, cached.json == json {
                return cached.value
            }
            guard let data = json.data(using: .utf8),
                  let array = try? JSONDecoder().decode([String].self, from: data) else {
                return []
            }
            let value = Set(array)
            collapsedAccountIDsCache = (json, value)
            return value
        }
        set {
            let sorted = Array(newValue).sorted()
            if let data = try? JSONEncoder().encode(sorted),
               let json = String(data: data, encoding: .utf8) {
                collapsedAccountIDsJSON = json
                collapsedAccountIDsCache = (json, newValue)
            }
        }
    }

    func toggleAccountCollapsed(_ accountID: UUID) {
        var current = collapsedAccountIDs
        if current.contains(accountID.uuidString) {
            current.remove(accountID.uuidString)
        } else {
            current.insert(accountID.uuidString)
        }
        collapsedAccountIDs = current
    }

    func toggleCategoryCollapsed(_ category: String) {
        var current = collapsedCategories
        if current.contains(category) {
            current.remove(category)
        } else {
            current.insert(category)
        }
        collapsedCategories = current
    }

    func collapseAllCategories(_ categories: [String]) {
        collapsedCategories = Set(categories)
    }

    func expandAllCategories() {
        collapsedCategories = []
    }

    /// Collapse every foldable section in the sidebar at once — categories,
    /// account sections, and Topics — so the expand/collapse chip acts on the
    /// whole nav, not just categories.
    func collapseAllSections(categories: [String], accountIDs: [String], hasTopics: Bool) {
        collapsedCategories = Set(categories)
        collapsedAccountIDs = Set(accountIDs)
        // Topics stays collapsible when empty (its header and "New Topic…"
        // row fold away too), so Collapse All must not depend on hasTopics.
        topicsSectionCollapsed = true
    }

    func expandAllSections() {
        collapsedCategories = []
        collapsedAccountIDs = []
        topicsSectionCollapsed = false
    }


    // Onboarding
    @AppStorage("hasCompletedOnboarding") var hasCompletedOnboarding: Bool = false

    // iCloud sync (opt-in, off by default)
    @AppStorage("cloudSyncEnabled") var cloudSyncEnabled: Bool = false

    // TV View typography helper
    func tvFont(size: Double, weight: Font.Weight = .regular) -> Font {
        // Use display font for TV view - clean and readable on screen
        return .system(size: scaled(size), weight: weight, design: .default)
    }

    func tvHeadlineFont(size: Double) -> Font {
        // Use reader font family for headlines to respect user preference
        return readerFont(size: size, weight: .bold)
    }

    var colorScheme: ColorScheme? {
        appearanceMode.baseColorScheme
    }

    /// App-wide accent for the current appearance mode (nil = system accent).
    var themeAccent: Color? {
        appearanceMode.accentColor
    }

    /// Colored pane wash for the current appearance mode (nil = standard
    /// window background).
    var themeWash: Color? {
        appearanceMode.washColor
    }

    /// Headline/text tint for modes that recolor content text (terminal's
    /// amber-on-black); nil = standard label colors.
    var themeHeadline: Color? {
        appearanceMode.headlineColor
    }

    // MARK: - AppKit / WebKit theme bridge
    //
    // NSWindow, NSTableView, and WKWebView code runs outside SwiftUI's
    // environment and can't see `.tint`, so mirror the active theme colors into
    // statics they can read. Synced at init and from the app root on change.
    /// Whether any sidebar arrangement differs from the defaults. The cloud
    /// sync layer stages the arrangement record on initial sync only when
    /// this is true, so a fresh device can't clobber an established one.
    var hasCustomSidebarArrangement: Bool {
        customCategoryOrderJSON != "[]"
            || customSidebarItemOrderJSON != "[]"
            || customCategoryOrderByAccountJSON != "{}"
            || customFeedOrderJSON != "{}"
            || customAccountOrderJSON != "[]"
            || sidebarSortMode != .alphabetical
    }

    #if canImport(AppKit)
    nonisolated(unsafe) static var appKitAccent: NSColor?
    nonisolated(unsafe) static var appKitWash: NSColor?

    func syncAppKitTheme() {
        SettingsStore.appKitAccent = appearanceMode.accentColor.map { NSColor($0) }
        SettingsStore.appKitWash = appearanceMode.washColor.map { NSColor($0) }
        applyAppKitAppearance()
    }

    /// `.preferredColorScheme(nil)` never clears an NSAppearance SwiftUI set
    /// earlier on a window, so returning to System stayed stuck on the old
    /// forced look. Own the appearance at the AppKit level: nil for System
    /// (follows the OS live), explicit for forced modes, on the app and on
    /// every existing window (main, Settings, sheets).
    func applyAppKitAppearance() {
        Self.applyAppKitAppearanceNow(appearanceMode)
        // SwiftUI re-applies its own scheme after the state change lands;
        // reassert once it has settled.
        let mode = appearanceMode
        DispatchQueue.main.async { Self.applyAppKitAppearanceNow(mode) }
    }

    nonisolated static func applyAppKitAppearanceNow(_ mode: AppearanceMode) {
        let target: NSAppearance?
        switch mode.baseColorScheme {
        case .none: target = nil
        case .some(.dark): target = NSAppearance(named: .darkAqua)
        case .some(.light): target = NSAppearance(named: .aqua)
        @unknown default: target = nil
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.appearance = target
            for window in app.windows { window.appearance = target }
        }
    }
    #else
    /// UIKit builds have no out-of-environment AppKit/WebKit consumers yet;
    /// keeps call sites compiling until the web tiers land on iOS.
    func syncAppKitTheme() {}
    #endif

    /// The bundled terminal face at the closest of its discrete weights, used
    /// for both list and reader text while the terminal mode is active.
    static func terminalFont(size: Double, weight: Font.Weight = .regular) -> Font {
        switch weight {
        case .bold, .heavy, .black:
            return .custom("Bergoom-Bold", size: size)
        case .medium, .semibold:
            return .custom("Bergoom-Semibold", size: size)
        default:
            return .custom("Bergoom-Regular", size: size)
        }
    }

    // Font family is authoritative — the appearance/theme no longer forces
    // it. Terminal is now a selectable family (see `.terminal`), so the
    // Reader Font picker always wins.
    var readerFont: Font {
        readerFontFamily.font(size: scaled(readerFontSize))
    }

    func readerFont(size: Double, weight: Font.Weight = .regular) -> Font {
        readerFontFamily.font(size: scaled(size), weight: weight)
    }

    func listFont(size: Double, weight: Font.Weight = .regular) -> Font {
        listFontFamily.font(size: scaled(size), weight: weight)
    }

    func scaled(_ value: Double) -> Double {
        max(0.75, min(3.5, typeScale)) * value
    }
}

extension SettingsStore {
    static func previewFont(family: ReaderFontFamily, size: Double, weight: Font.Weight = .regular) -> Font {
        family.font(size: size, weight: weight)
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable, Codable {
    // Declaration order is display order in the theme grid: system first,
    // then the light modes, then the dark modes.
    case system
    case light
    case sepia
    case linen
    case rose
    case lavender
    case dark
    case midnight
    case ocean
    case forest
    case terminal

    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "System"
        case .dark: return "Dark"
        case .light: return "Light"
        case .sepia: return "Sepia"
        case .linen: return "Linen"
        case .rose: return "Rosé"
        case .lavender: return "Lavender"
        case .midnight: return "Midnight"
        case .ocean: return "Ocean"
        case .forest: return "Forest"
        case .terminal: return "Terminal"
        }
    }

    /// The base light/dark scheme each mode builds on. Color modes pick the
    /// scheme whose system colors best complement their wash.
    var baseColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark, .midnight, .ocean, .forest, .terminal: return .dark
        case .light, .sepia, .linen, .rose, .lavender: return .light
        }
    }

    /// Accent applied app-wide for the color modes; nil keeps the system accent.
    var accentColor: Color? {
        switch self {
        case .system, .dark, .light: return nil
        case .sepia: return Color(red: 0.58, green: 0.40, blue: 0.18)
        // Masthead red against warm paper.
        case .linen: return Color(red: 0.69, green: 0.17, blue: 0.14)
        case .rose: return Color(red: 0.82, green: 0.27, blue: 0.45)
        case .lavender: return Color(red: 0.48, green: 0.36, blue: 0.84)
        case .midnight: return Color(red: 0.56, green: 0.64, blue: 1.00)
        case .ocean: return Color(red: 0.30, green: 0.68, blue: 0.95)
        case .forest: return Color(red: 0.34, green: 0.76, blue: 0.48)
        case .terminal: return Color(red: 1.00, green: 0.62, blue: 0.10)
        }
    }

    /// Window/pane wash drawn in place of the plain window background so the
    /// whole app picks up the mode's color, not just controls.
    var washColor: Color? {
        switch self {
        case .system, .dark, .light: return nil
        case .sepia: return Color(red: 0.96, green: 0.92, blue: 0.84)
        case .linen: return Color(red: 0.97, green: 0.95, blue: 0.90)
        case .rose: return Color(red: 0.99, green: 0.93, blue: 0.95)
        case .lavender: return Color(red: 0.95, green: 0.93, blue: 0.99)
        case .midnight: return Color(red: 0.09, green: 0.10, blue: 0.17)
        case .ocean: return Color(red: 0.07, green: 0.14, blue: 0.24)
        case .forest: return Color(red: 0.06, green: 0.15, blue: 0.11)
        // A really dark grey rather than pure black, so the pure-black column
        // dividers stay discernible against the panes at full glass opacity.
        case .terminal: return Color(red: 0.10, green: 0.10, blue: 0.11)
        }
    }

    /// Content text tint for modes that recolor copy itself, not just chrome.
    /// Terminal uses the classic amber-on-black phosphor look; every other
    /// mode keeps standard label colors.
    var headlineColor: Color? {
        switch self {
        case .terminal: return Color(red: 1.00, green: 0.71, blue: 0.16)
        default: return nil
        }
    }
}

enum ReaderFontFamily: String, CaseIterable, Identifiable, Codable {
    // System designs first, then installed serifs, installed sans, and the
    // bundled terminal face last — the order the font pickers list them in.
    case sans
    case serif
    case rounded
    case mono
    case classic
    case georgia
    case iowan
    case baskerville
    case palatino
    case charter
    case display
    case avenir
    case seravek
    /// The bundled financial-terminal face. Selectable like any other family
    /// so the Terminal appearance's font is a starting default the reader/list
    /// pickers can still override — not a hard lock.
    case terminal

    var id: String { rawValue }
    var label: String {
        switch self {
        case .serif: return "Serif"
        case .sans: return "System"
        case .rounded: return "Rounded"
        case .mono: return "Mono"
        case .classic: return "New York"
        case .display: return "SF Display"
        case .georgia: return "Georgia"
        case .iowan: return "Iowan"
        case .baskerville: return "Baskerville"
        case .avenir: return "Avenir"
        case .seravek: return "Seravek"
        case .palatino: return "Palatino"
        case .charter: return "Charter"
        case .terminal: return "Terminal"
        }
    }

    /// System font design for the built-in families; nil for named faces.
    var systemDesign: Font.Design? {
        switch self {
        case .sans: return .default
        case .serif: return .serif
        case .rounded: return .rounded
        case .mono: return .monospaced
        default: return nil
        }
    }

    /// Installed family name for the named faces; nil for the system designs
    /// and the bundled terminal face.
    var installedFamilyName: String? {
        switch self {
        case .sans, .serif, .rounded, .mono, .terminal: return nil
        case .classic: return "New York"
        case .display: return "SF Pro Display"
        case .georgia: return "Georgia"
        case .iowan: return "Iowan Old Style"
        case .baskerville: return "Baskerville"
        case .avenir: return "Avenir Next"
        case .seravek: return "Seravek"
        case .palatino: return "Palatino"
        case .charter: return "Charter"
        }
    }

    /// The one place a family becomes a `Font` — reader text, list text, and
    /// settings previews all route through here.
    func font(size: Double, weight: Font.Weight = .regular) -> Font {
        if self == .terminal { return SettingsStore.terminalFont(size: size, weight: weight) }
        if let design = systemDesign { return .system(size: size, weight: weight, design: design) }
        return .custom(installedFamilyName ?? "Helvetica", size: size).weight(weight)
    }
}

enum ListDensity: String, CaseIterable, Identifiable, Codable {
    case comfortable
    case compact

    var id: String { rawValue }
    var label: String {
        switch self {
        case .comfortable: return "Comfortable"
        case .compact: return "Compact"
        }
    }

    var rowSpacing: CGFloat {
        switch self {
        case .comfortable: return 12
        case .compact: return 6
        }
    }

    var summaryLines: Int {
        switch self {
        case .comfortable: return 2
        case .compact: return 1
        }
    }
}

enum ReaderDisplayMode: String, CaseIterable, Identifiable, Codable {
    case reader
    case web

    var id: String { rawValue }
    var label: String {
        switch self {
        case .reader: return "Reader"
        case .web: return "Preview"
        }
    }
}

enum ArticleListStyle: String, CaseIterable, Identifiable, Codable {
    case standard
    case newspaper

    var id: String { rawValue }
    var label: String {
        switch self {
        case .standard: return "Standard"
        case .newspaper: return "Newspaper"
        }
    }
}

enum TypographyPreset: String, CaseIterable, Identifiable, Codable {
    // Declaration order is display order in the preset picker: the serif
    // reading styles first, then the dense wire styles, then the sans styles.
    // `drudgeReport` keeps its stored raw value; it surfaces as "Bulletin".
    case editorial
    case newsprint
    case magazine
    case paperback
    case novel
    case wireService
    case drudgeReport
    case ticker
    case focus
    case softRound

    var id: String { rawValue }
    var label: String {
        switch self {
        case .editorial: return "Editorial"
        case .newsprint: return "Newsprint"
        case .drudgeReport: return "Bulletin"
        case .magazine: return "Magazine"
        case .paperback: return "Paperback"
        case .novel: return "Novel"
        case .wireService: return "Wire Service"
        case .ticker: return "Ticker"
        case .focus: return "Focus"
        case .softRound: return "Soft Round"
        }
    }

    var tagline: String {
        switch self {
        case .editorial: return "New York serif reader, clean sans lists"
        case .newsprint: return "Charter throughout, broadsheet columns"
        case .drudgeReport: return "Mono wire headlines, dense columns"
        case .magazine: return "Large display type, generous spacing"
        case .paperback: return "Warm Palatino, book-like measure"
        case .novel: return "Iowan Old Style, easy book pages"
        case .wireService: return "Avenir, brisk and information-dense"
        case .ticker: return "Terminal face, packed data columns"
        case .focus: return "Quiet system sans, distraction-free"
        case .softRound: return "Rounded faces, relaxed rhythm"
        }
    }

    /// Typeface the preset gives the article reader.
    var readerFamily: ReaderFontFamily {
        switch self {
        case .editorial: return .classic
        case .newsprint: return .charter
        case .drudgeReport: return .georgia
        case .magazine: return .display
        case .paperback: return .palatino
        case .novel: return .iowan
        case .wireService: return .avenir
        case .ticker: return .terminal
        case .focus: return .sans
        case .softRound: return .rounded
        }
    }

    /// Typeface the preset gives article lists and the sidebar.
    var listFamily: ReaderFontFamily {
        switch self {
        case .editorial: return .sans
        case .newsprint: return .charter
        case .drudgeReport: return .mono
        case .magazine: return .display
        case .paperback: return .palatino
        case .novel: return .iowan
        case .wireService: return .avenir
        case .ticker: return .terminal
        case .focus: return .sans
        case .softRound: return .rounded
        }
    }
}

/// A one-tap style: a color theme and a typography preset curated to work
/// together. Applying a look is exactly equivalent to picking its theme under
/// Color Theme and its preset under Typography, so everything below the Looks
/// grid keeps working as fine-tuning — deviate and the look simply reads as
/// unselected.
enum StyleLook: String, CaseIterable, Identifiable {
    case classic
    case broadsheet
    case bookClub
    case glossy
    case afterDark
    case midnight
    case nightWire
    case ticker

    var id: String { rawValue }

    var label: String {
        switch self {
        case .classic: return "Classic"
        case .broadsheet: return "Broadsheet"
        case .bookClub: return "Book Club"
        case .glossy: return "Glossy"
        case .afterDark: return "After Dark"
        case .midnight: return "Midnight"
        case .nightWire: return "Night Wire"
        case .ticker: return "Ticker"
        }
    }

    var blurb: String {
        switch self {
        case .classic: return "Bright and timeless: serif reading over clean lists"
        case .broadsheet: return "The morning paper: Charter on warm newsprint"
        case .bookClub: return "Sepia pages set in Iowan, like a good paperback"
        case .glossy: return "Big display type with a blush magazine tint"
        case .afterDark: return "Editorial serif on a true dark canvas"
        case .midnight: return "Quiet system sans on deep indigo"
        case .nightWire: return "Dense wire copy in cool ocean blue"
        case .ticker: return "Amber terminal phosphor, packed columns"
        }
    }

    var mode: AppearanceMode {
        switch self {
        case .classic: return .light
        case .broadsheet: return .linen
        case .bookClub: return .sepia
        case .glossy: return .rose
        case .afterDark: return .dark
        case .midnight: return .midnight
        case .nightWire: return .ocean
        case .ticker: return .terminal
        }
    }

    var typography: TypographyPreset {
        switch self {
        case .classic: return .editorial
        case .broadsheet: return .newsprint
        case .bookClub: return .novel
        case .glossy: return .magazine
        case .afterDark: return .editorial
        case .midnight: return .focus
        case .nightWire: return .wireService
        case .ticker: return .ticker
        }
    }
}

extension SettingsStore {
    /// Applies a combined look while keeping every user-controlled text size.
    /// A look may change color, font family, spacing, density, and row style,
    /// but choosing a visual preset must never make the user's text larger or
    /// smaller as a side effect.
    func applyLook(_ look: StyleLook) {
        appearanceMode = look.mode
        applyPreset(look.typography)
    }

    /// Whether a look is what's currently in effect — its theme and preset
    /// both selected. Fine-tuning the fonts below keeps this true (a look is
    /// a starting point, not a lock); only switching theme or preset moves it.
    func isLookActive(_ look: StyleLook) -> Bool {
        appearanceMode == look.mode && typographyPreset == look.typography
    }

    func applyPreset(_ preset: TypographyPreset) {
        // Presets choose typefaces, spacing, width, density, and list style.
        // Text size is one independent accessibility preference, so neither
        // selecting a preset directly nor applying a combined Look may reset
        // any of the user's stored baselines or their global scale.
        let savedReaderFontSize = readerFontSize
        let savedTypeScale = typeScale
        let savedFeedTitleSize = feedTitleSize
        let savedFeedSubtitleSize = feedSubtitleSize
        let savedArticleTitleSize = articleTitleSize
        let savedArticleSummarySize = articleSummarySize
        let savedArticleMetaSize = articleMetaSize

        typographyPreset = preset
        readerFontFamily = preset.readerFamily
        listFontFamily = preset.listFamily
        switch preset {
        case .editorial:
            readerFontSize = 19
            readerLineSpacing = 8
            readerMaxWidth = 720
            listDensity = .comfortable
            articleListStyle = .standard
            feedTitleSize = 13
            feedSubtitleSize = 11
            articleTitleSize = 16
            articleSummarySize = 13
            articleMetaSize = 11
        case .newsprint:
            readerFontSize = 18
            readerLineSpacing = 7
            readerMaxWidth = 700
            listDensity = .comfortable
            articleListStyle = .newspaper
            feedTitleSize = 13
            feedSubtitleSize = 11
            articleTitleSize = 17
            articleSummarySize = 13
            articleMetaSize = 11
        case .drudgeReport:
            readerFontSize = 18
            readerLineSpacing = 6
            readerMaxWidth = 680
            listDensity = .compact
            articleListStyle = .newspaper
            feedTitleSize = 12
            feedSubtitleSize = 10
            articleTitleSize = 14
            articleSummarySize = 11
            articleMetaSize = 10
        case .magazine:
            readerFontSize = 20
            readerLineSpacing = 9
            readerMaxWidth = 780
            listDensity = .comfortable
            articleListStyle = .standard
            feedTitleSize = 14
            feedSubtitleSize = 12
            articleTitleSize = 19
            articleSummarySize = 14
            articleMetaSize = 11
        case .paperback:
            readerFontSize = 19
            readerLineSpacing = 8
            readerMaxWidth = 740
            listDensity = .comfortable
            articleListStyle = .standard
            feedTitleSize = 13
            feedSubtitleSize = 11
            articleTitleSize = 16
            articleSummarySize = 13
            articleMetaSize = 11
        case .wireService:
            readerFontSize = 17
            readerLineSpacing = 6
            readerMaxWidth = 700
            listDensity = .compact
            articleListStyle = .standard
            feedTitleSize = 12
            feedSubtitleSize = 10
            articleTitleSize = 14
            articleSummarySize = 12
            articleMetaSize = 10
        case .focus:
            readerFontSize = 18
            readerLineSpacing = 7
            readerMaxWidth = 680
            listDensity = .comfortable
            articleListStyle = .standard
            feedTitleSize = 13
            feedSubtitleSize = 11
            articleTitleSize = 15
            articleSummarySize = 12
            articleMetaSize = 11
        case .softRound:
            readerFontSize = 18
            readerLineSpacing = 7
            readerMaxWidth = 710
            listDensity = .comfortable
            articleListStyle = .standard
            feedTitleSize = 13
            feedSubtitleSize = 11
            articleTitleSize = 16
            articleSummarySize = 12
            articleMetaSize = 11
        case .novel:
            readerFontSize = 19
            readerLineSpacing = 8
            readerMaxWidth = 700
            listDensity = .comfortable
            articleListStyle = .standard
            feedTitleSize = 13
            feedSubtitleSize = 11
            articleTitleSize = 16
            articleSummarySize = 13
            articleMetaSize = 11
        case .ticker:
            readerFontSize = 16
            readerLineSpacing = 5
            readerMaxWidth = 680
            listDensity = .compact
            articleListStyle = .newspaper
            feedTitleSize = 12
            feedSubtitleSize = 10
            articleTitleSize = 13
            articleSummarySize = 11
            articleMetaSize = 10
        }

        readerFontSize = savedReaderFontSize
        typeScale = savedTypeScale
        feedTitleSize = savedFeedTitleSize
        feedSubtitleSize = savedFeedSubtitleSize
        articleTitleSize = savedArticleTitleSize
        articleSummarySize = savedArticleSummarySize
        articleMetaSize = savedArticleMetaSize
    }
}

#if canImport(AppKit)
extension NSColor {
    /// `#RRGGBB` for injecting into web-content CSS. Nil if the color can't be
    /// expressed in sRGB.
    var cssHexString: String? {
        guard let c = usingColorSpace(.sRGB) else { return nil }
        let r = Int((c.redComponent * 255).rounded())
        let g = Int((c.greenComponent * 255).rounded())
        let b = Int((c.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
#endif
