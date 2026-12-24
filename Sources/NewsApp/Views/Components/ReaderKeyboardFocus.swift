import AppKit
import WebKit

/// Marks an AppKit view that shows the reader's story and handles its own
/// scrolling keys (arrows, space, page up/down, home/end) as first responder:
/// the plain-text reader's scroll view and the reader document's web view.
/// Neither has text inputs, so the key monitor and the single-key menu
/// shortcuts keep working while one of them has focus.
@MainActor
protocol ReaderKeyboardScrollTarget: NSView {}

/// Moves real AppKit keyboard focus between the article list and the reader.
///
/// The columns track a logical `PaneFocusModel.pane`, but the window's first
/// responder used to stay on the article list's table after moving right, so
/// the reader never received key events of its own. Entering the reader now
/// makes the reader view first responder; leaving it hands focus back to
/// whatever held it before, normally the article list.
@MainActor
enum ReaderKeyboardFocus {
    /// The responder that had focus before the reader took it.
    private static weak var previousResponder: NSResponder?

    /// The reader view (or a view inside it) that scrolls with keys itself.
    static func isReaderScrollTarget(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current is ReaderKeyboardScrollTarget { return true }
            view = current.superview
        }
        return false
    }

    /// Ask the visible reader to take first responder.
    static func focusReader(in window: NSWindow?) {
        if let window, !isReaderScrollTarget(window.firstResponder) {
            previousResponder = window.firstResponder
        }
        NotificationCenter.default.post(name: .focusReaderPane, object: window)
    }

    /// Give focus back to the responder that held it before the reader.
    static func releaseReader(in window: NSWindow?) {
        guard let window, isReaderScrollTarget(window.firstResponder) else { return }
        var target: NSResponder?
        if let previous = previousResponder as? NSView,
           previous.window === window, !previous.isHiddenOrHasHiddenAncestor {
            target = previous
        }
        window.makeFirstResponder(target)
        previousResponder = nil
    }

    /// Make `view` first responder when a focus request names its window and
    /// the view is on screen there.
    static func takeFocus(_ view: NSView, requestedFor window: NSWindow?) {
        guard let viewWindow = view.window,
              window == nil || window === viewWindow,
              !view.isHiddenOrHasHiddenAncestor,
              view.visibleRect.height > 0 else { return }
        if let current = viewWindow.firstResponder as? NSView,
           current === view || current.isDescendant(of: view) {
            return
        }
        viewWindow.makeFirstResponder(view)
    }
}

/// How far one `.scrollReader` request moves the story.
enum ReaderScrollUnit {
    case line, page, document

    init(userInfo: [AnyHashable: Any]?) {
        switch userInfo?["unit"] as? String {
        case "page": self = .page
        case "document": self = .document
        default: self = .line
        }
    }

    /// Points to move for a viewport of `viewportHeight`.
    func distance(viewportHeight: CGFloat) -> CGFloat {
        switch self {
        case .line: return 80
        // Most of a screen, keeping a line of overlap for context.
        case .page: return max(viewportHeight * 0.9, 40)
        case .document: return .greatestFiniteMagnitude / 4
        }
    }

    /// The same distance as a JavaScript expression for a web page.
    func javaScriptDistance(direction: Int) -> String {
        switch self {
        case .line: return "\(direction * 80)"
        case .page: return "\(direction) * window.innerHeight * 0.9"
        case .document: return "\(direction) * document.documentElement.scrollHeight"
        }
    }
}
