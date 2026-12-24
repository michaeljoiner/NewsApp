import SwiftUI
import AppKit
import WebKit

/// Layout choices the View menu (and the 1/2/3 keys) switch between.
enum MainLayoutMode: String {
    case columns, cards, tv
}

/// Actions the Article menu sends to the main window.
enum ArticleMenuAction: String {
    case next, previous, toggleBookmark, toggleRead, openInBrowser
}

extension Notification.Name {
    /// userInfo["mode"]: a `MainLayoutMode` raw value.
    static let setMainLayout = Notification.Name("newsapp.setMainLayout")
    /// userInfo["action"]: an `ArticleMenuAction` raw value.
    static let articleMenuAction = Notification.Name("newsapp.articleMenuAction")
}

struct NewsCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Let AppKit code (the Dock reopen handler) bring the main window back.
        let _ = MainWindow.registerOpener { [openWindow] in openWindow(id: MainWindow.sceneID) }

        CommandGroup(replacing: .appInfo) {
            Button("About News App") { AppLinks.showAboutPanel() }
        }

        CommandGroup(after: .newItem) {
            Button("Add Feed\u{2026}") {
                NotificationCenter.default.post(name: .openFeedManager, object: nil)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }

        CommandGroup(after: .sidebar) {
            Button("Toggle Sidebar") {
                NotificationCenter.default.post(name: .toggleSidebar, object: nil)
            }
            .keyboardShortcut("s", modifiers: [.command, .control])

            Divider()

            layoutButton("Columns", mode: .columns, key: "1")
            layoutButton("Cards", mode: .cards, key: "2")
            layoutButton("TV", mode: .tv, key: "3")

            Divider()

            Button("Refresh All") {
                NotificationCenter.default.post(name: .refreshAllFeeds, object: nil)
            }
            .keyboardShortcut("r", modifiers: [.command])

            Button("Mark All as Read") {
                NotificationCenter.default.post(name: .markAllAsRead, object: nil)
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
        }

        CommandMenu("Article") {
            articleButton("Next Article", action: .next, key: "j")
            articleButton("Previous Article", action: .previous, key: "k")
            Divider()
            articleButton("Bookmark", action: .toggleBookmark, key: "s")
            articleButton("Mark as Read or Unread", action: .toggleRead, key: "u")
            Divider()
            articleButton("Open in Browser", action: .openInBrowser, key: "o")
        }

        CommandGroup(after: .textFormatting) {
            // ⌘= (without Shift) also works; PlainKeyShortcutGuard maps it,
            // since a menu item carries only one key equivalent.
            Button("Increase Font Size") {
                NotificationCenter.default.post(name: .increaseFontSize, object: nil)
            }
            .keyboardShortcut("+", modifiers: [.command])

            Button("Decrease Font Size") {
                NotificationCenter.default.post(name: .decreaseFontSize, object: nil)
            }
            .keyboardShortcut("-", modifiers: [.command])
        }

        CommandGroup(replacing: .help) {
            Button("Privacy Policy") { AppLinks.openBundledDocument("PRIVACY", ext: "md") }
            Button("Terms of Service") { AppLinks.openBundledDocument("TERMS", ext: "md") }
            Button("License") { AppLinks.openBundledDocument("LICENSE", ext: nil) }
            Divider()
            Button("Show Log File") { AppLinks.revealLog() }
        }
    }

    private func layoutButton(_ title: String, mode: MainLayoutMode, key: KeyEquivalent) -> some View {
        Button(title) {
            NotificationCenter.default.post(name: .setMainLayout, object: nil, userInfo: ["mode": mode.rawValue])
        }
        .keyboardShortcut(key, modifiers: [])
    }

    private func articleButton(_ title: String, action: ArticleMenuAction, key: KeyEquivalent) -> some View {
        Button(title) {
            NotificationCenter.default.post(name: .articleMenuAction, object: nil, userInfo: ["action": action.rawValue])
        }
        .keyboardShortcut(key, modifiers: [])
    }
}

/// About panel and Help menu destinations (formerly Settings > About).
@MainActor
enum AppLinks {
    static func showAboutPanel() {
        let body = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        body.append(NSAttributedString(
            string: "An open-source RSS reader and news aggregator for macOS.\nWeather data by Open-Meteo.com.",
            attributes: attributes))
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: body,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "\u{00A9} 2024-2026 Hudley Holdings LLC. All rights reserved.",
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    static func openBundledDocument(_ name: String, ext: String?) {
        if let url = Bundle.module.url(forResource: name, withExtension: ext) {
            NSWorkspace.shared.open(url)
        }
    }

    static func revealLog() {
        NSWorkspace.shared.activateFileViewerSelecting([AppLogger.shared.logFileURL])
    }
}

/// Keeps the single-key menu shortcuts (j, k, s, u, o, 1, 2, 3) from eating
/// typed characters. AppKit offers every key-down to the main menu's key
/// equivalents before the first responder sees it, so without this, typing
/// "sports" in the search field would bookmark a story instead. While a text
/// field or a web page has focus, those keys go straight to the focused view.
/// Also maps ⌘= to Increase Font Size.
@MainActor
enum PlainKeyShortcutGuard {
    private static var monitor: Any?
    private static let plainKeys: Set<String> = ["j", "k", "s", "u", "o", "1", "2", "3"]

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if modifiers == [.command], key == "=" {
                NotificationCenter.default.post(name: .increaseFontSize, object: nil)
                return nil
            }
            guard modifiers.isEmpty, plainKeys.contains(key),
                  let window = event.window,
                  let responder = window.firstResponder,
                  responderTakesTyping(responder) else { return event }
            window.sendEvent(event)
            return nil
        }
    }

    /// Text inputs and web views (whose pages may have their own fields and
    /// shortcuts). The reader document's web view is our own markup with no
    /// inputs, so with it focused the app's keys still apply.
    static func responderTakesTyping(_ responder: NSResponder) -> Bool {
        if responder is NSTextView || responder is NSTextField { return true }
        var view = responder as? NSView
        while let current = view {
            if current is ReaderKeyboardScrollTarget { return false }
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }
}
