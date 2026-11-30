import SwiftUI
import AppKit

/// Makes trackpad scrolling work reliably in a SwiftUI `ScrollView` by applying
/// precise scroll deltas directly to the underlying clip view.
///
/// On some hardware (MacBook Neo) NSScrollView's wheel machinery applies zero
/// points of precise trackpad deltas when the hosted SwiftUI content relayouts
/// frequently — the symptom is "scrollbar drag and keyboard work, trackpad
/// barely moves." Direct clip positioning (the same path the scrollbar and
/// keyboard use) is unaffected, so this intercepts precise wheel events over
/// the scroll view and applies them 1:1 itself. Mouse wheels (non-precise
/// deltas) keep the system path, which works everywhere.
///
/// Usage: place `TrackpadScrollFix()` as a `.background` of the ScrollView's
/// content, so `enclosingScrollView` resolves to the right scroll view.
struct TrackpadScrollFix: NSViewRepresentable {
    func makeNSView(context: Context) -> FixView { FixView() }
    func updateNSView(_ nsView: FixView, context: Context) {}

    final class FixView: NSView {
        private var monitor: Any?
        /// Wheel deltas accumulated since the last apply. Applied once per
        /// run-loop pass rather than per event: a heavy view (the grouped
        /// Settings form on a slow machine) can take longer to re-layout than
        /// the interval between trackpad events, and applying per event lets
        /// a backlog build up — the visible symptom is "nothing happens for a
        /// second, then it scrolls all at once."
        private var pendingDelta: CGFloat = 0
        private weak var pendingTarget: NSScrollView?
        private var applyScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeMonitor()
            } else if monitor == nil {
                installMonitor()
            }
        }

        private func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func installMonitor() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.handle(event) else { return event }
                return nil
            }
        }

        /// Returns true if the event was consumed (applied directly).
        ///
        /// Deliberately not limited to `enclosingScrollView`: grouped Forms and
        /// other SwiftUI containers nest their own AppKit scroll views in ways
        /// that are private and version-dependent, so instead this hit-tests
        /// whatever is under the cursor in this view's window and drives that
        /// view's nearest enclosing scroll view. Multiple FixViews in one
        /// window compute the identical result, so only one ever consumes.
        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window,
                  abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            else { return false }

            guard let hit = window.contentView?.hitTest(event.locationInWindow) else { return false }

            // Nearest enclosing scroll view under the cursor — but if it has
            // no vertical range (a grouped Form embeds a full-height inner
            // list scroll view that never scrolls itself), climb to the
            // ancestor that actually can scroll. Without the climb, events
            // over form rows fall back to the broken system path while events
            // over the margins work — the symptom is intermittent, laggy
            // trackpad scrolling on exactly the heavy Settings tabs.
            var candidate = (hit as? NSScrollView) ?? hit.enclosingScrollView
            var scrollable: NSScrollView?
            while let sv = candidate {
                if let doc = sv.documentView,
                   doc.frame.height - sv.contentView.bounds.height > 0 {
                    scrollable = sv
                    break
                }
                candidate = sv.enclosingScrollView
            }
            guard let scrollView = scrollable, scrollView.documentView != nil else { return false }

            // Precise (trackpad) deltas are already in points. Mouse-wheel
            // deltas are in lines; translate at the same rate as the reader
            // (readerPointsPerWheelLine) so a wheel notch covers real ground
            // instead of AppKit's sluggish ~19pt default line scroll.
            let delta = event.hasPreciseScrollingDeltas
                ? event.scrollingDeltaY
                : event.scrollingDeltaY * readerPointsPerWheelLine
            guard delta != 0 else { return false }

            if pendingTarget !== scrollView {
                flushPending()
                pendingTarget = scrollView
            }
            pendingDelta += delta
            if !applyScheduled {
                applyScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.applyScheduled = false
                    self.flushPending()
                }
            }
            // Consume even when clamped at an edge so the broken system path
            // can't double-apply a partial scroll.
            return true
        }

        private func flushPending() {
            defer { pendingDelta = 0 }
            guard let scrollView = pendingTarget,
                  let documentView = scrollView.documentView,
                  pendingDelta != 0 else { return }
            let clip = scrollView.contentView
            // Respect content insets: a scroll view that extends under the
            // toolbar rests at a NEGATIVE origin (-insets.top). Clamping to 0
            // made it impossible to scroll back to the true top — the banner
            // stayed tucked under the toolbar.
            let insets = scrollView.contentInsets
            let minY = -insets.top
            let maxY = max(minY, documentView.frame.height - clip.bounds.height + insets.bottom)
            let newY = min(max(clip.bounds.origin.y - pendingDelta, minY), maxY)
            guard newY != clip.bounds.origin.y else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: newY))
            scrollView.reflectScrolledClipView(clip)
        }
    }
}

/// Forces every NSScrollView in the host window to overlay-style scrollers
/// (hidden until actively scrolling) when the system "Show scroll bars"
/// setting is Automatic and a mouse is connected. An explicit "Always" is
/// left alone.
///
/// This is a backstop. The primary fix is `OverlayScrollerPolicy`, which makes
/// AppKit choose overlay from the start; correcting after the fact is visible
/// as flicker, so nothing here may be relied on for timing.
struct OverlayScrollersEnforcer: NSViewRepresentable {
    func makeNSView(context: Context) -> EnforcerView { EnforcerView() }
    func updateNSView(_ nsView: EnforcerView, context: Context) {}

    final class EnforcerView: NSView {
        private var timer: Timer?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            timer?.invalidate()
            timer = nil
            guard let window else { return }
            applyToWindow()
            // Cheap backstop only: OverlayScrollerPolicy already keeps AppKit
            // from ever choosing legacy scrollers, so this normally finds nothing.
            let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyToWindow() }
            }
            // .common so the sweep still runs during scroll/drag tracking.
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        private func applyToWindow() {
            // Respect an explicit system "Show scroll bars: Always" choice;
            // only the Automatic/When-scrolling cases are coerced to overlay.
            guard !Self.userWantsAlwaysVisibleScrollers,
                  let root = window?.contentView else { return }
            applyOverlayStyle(in: root)
        }

        private static var userWantsAlwaysVisibleScrollers: Bool {
            UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleShowScrollBars"] as? String == "Always"
        }

        private func applyOverlayStyle(in view: NSView) {
            if let scrollView = view as? NSScrollView, scrollView.scrollerStyle != .overlay {
                scrollView.scrollerStyle = .overlay
            }
            for subview in view.subviews {
                applyOverlayStyle(in: subview)
            }
        }
    }
}
