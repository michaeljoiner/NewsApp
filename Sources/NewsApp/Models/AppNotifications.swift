import Foundation

/// App-wide notification names. Shared by both platforms: the Mac menu
/// commands, key monitor, and cloud-sync observers all post/read these, and
/// the stores that observe them compile on iOS too.
extension Notification.Name {
    static let openFeedManager = Notification.Name("openFeedManager")
    /// Show/hide the left nav (feed sidebar) column.
    static let toggleSidebar = Notification.Name("toggleSidebarVisibility")
    static let refreshAllFeeds = Notification.Name("refreshAllFeeds")
    static let markAllAsRead = Notification.Name("markAllAsRead")
    static let increaseFontSize = Notification.Name("increaseFontSize")
    static let decreaseFontSize = Notification.Name("decreaseFontSize")
    /// Scroll the visible reader. userInfo: direction ±1, optional unit
    /// "page" (most of a screen) or "document" (to the top or bottom).
    static let scrollReader = Notification.Name("scrollReader")
    /// Ask the visible reader to become first responder so it handles arrows,
    /// space and page keys itself (object: the window, or nil).
    static let focusReaderPane = Notification.Name("focusReaderPane")
    /// Keyboard scrolling for the Newspaper overlay, posted by the main key
    /// monitor (userInfo: direction ±1, optional unit "page").
    static let scrollNewspaper = Notification.Name("scrollNewspaper")
    /// Ask the on-screen expanded reader (whichever container hosts it) to
    /// collapse back to its parent layout.
    static let collapseExpandedReader = Notification.Name("collapseExpandedReader")
    /// Ask the newspaper view's reader popout modal to close.
    static let closeReaderPopout = Notification.Name("closeReaderPopout")
    /// TV overlay transport, posted by the main key monitor. Notifications
    /// (not .onKeyPress) because the overlay can't be trusted to hold focus
    /// and its focusable wrapper absorbs scroll events on macOS 26.
    static let tvPlayPause = Notification.Name("tvPlayPause")
    static let tvNextStory = Notification.Name("tvNextStory")
    static let tvPreviousStory = Notification.Name("tvPreviousStory")
    /// Ask the TV view's article reader modal to close.
    static let closeTVReader = Notification.Name("closeTVReader")
    /// Custom sidebar/category ordering changed — the cloud sync layer stages
    /// the preferences record when it observes this.
    static let sidebarArrangementChanged = Notification.Name("sidebarArrangementChanged")
    /// A user radio station was added/edited (object: RadioStation).
    static let userRadioStationChanged = Notification.Name("userRadioStationChanged")
    /// A user radio station was removed (object: RadioStation).
    static let userRadioStationRemoved = Notification.Name("userRadioStationRemoved")
    static let previewReaderImage = Notification.Name("previewReaderImage")
}
