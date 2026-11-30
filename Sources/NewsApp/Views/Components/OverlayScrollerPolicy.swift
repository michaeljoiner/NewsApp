import AppKit
import ObjectiveC
import os

/// Makes AppKit choose overlay scrollers (hidden until actively scrolling)
/// from the start, instead of correcting legacy scrollers after the fact.
///
/// With a mouse attached, `NSScroller.preferredScrollerStyle` is `.legacy`,
/// and AppKit stamps that style onto every scroll view SwiftUI creates or
/// retiles. During launch that happens constantly (feeds load, lists
/// update), so a window-level sweep that flipped the style back a moment
/// later made the gutters visibly flicker on and off. Swizzling the class
/// getter plus the per-view setter means a legacy style is never applied, so
/// there is nothing to flip back.
///
/// An explicit system "Show scroll bars: Always" choice is left alone.
enum OverlayScrollerPolicy {
    nonisolated(unsafe) private static var installed = false

    // The swizzled getter/setter run on every scroll view retile, from any
    // thread, so the preference read is cached briefly instead of hitting
    // CFPreferences each call. The short expiry plus invalidation on AppKit's
    // style-change notification keeps a runtime switch to "Always" honored.
    nonisolated(unsafe) private static var cachedAlways = false
    nonisolated(unsafe) private static var cachedAt: CFAbsoluteTime = 0
    nonisolated(unsafe) private static var cacheLock = os_unfair_lock()
    private static let cacheLifetime: CFAbsoluteTime = 0.5

    private static func readAlwaysVisiblePreference() -> Bool {
        let value = CFPreferencesCopyValue(
            "AppleShowScrollBars" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? String
        return value == "Always"
    }

    /// True when the user's global "Show scroll bars" setting is "Always".
    /// Safe to call from any thread.
    static var userWantsAlwaysVisibleScrollers: Bool {
        let now = CFAbsoluteTimeGetCurrent()
        os_unfair_lock_lock(&cacheLock)
        if now - cachedAt < cacheLifetime, cachedAt != 0 {
            let cached = cachedAlways
            os_unfair_lock_unlock(&cacheLock)
            return cached
        }
        os_unfair_lock_unlock(&cacheLock)
        let fresh = readAlwaysVisiblePreference()
        os_unfair_lock_lock(&cacheLock)
        cachedAlways = fresh
        cachedAt = now
        os_unfair_lock_unlock(&cacheLock)
        return fresh
    }

    private static func invalidateCache() {
        os_unfair_lock_lock(&cacheLock)
        cachedAt = 0
        os_unfair_lock_unlock(&cacheLock)
    }

    /// Idempotent; call as early as possible, before any scroll view exists.
    static func install() {
        guard !installed else { return }
        installed = true

        NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil, queue: nil
        ) { _ in invalidateCache() }

        // +[NSScroller preferredScrollerStyle]
        if let method = class_getClassMethod(NSScroller.self, #selector(getter: NSScroller.preferredScrollerStyle)) {
            let original = method_getImplementation(method)
            typealias Getter = @convention(c) (AnyObject, Selector) -> Int
            let originalFn = unsafeBitCast(original, to: Getter.self)
            let block: @convention(block) (AnyObject) -> Int = { object in
                if userWantsAlwaysVisibleScrollers {
                    return originalFn(object, #selector(getter: NSScroller.preferredScrollerStyle))
                }
                return NSScroller.Style.overlay.rawValue
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }

        // -[NSScrollView setScrollerStyle:] — AppKit pushes the style onto
        // scroll views directly in some paths; coerce those too.
        if let method = class_getInstanceMethod(NSScrollView.self, #selector(setter: NSScrollView.scrollerStyle)) {
            let original = method_getImplementation(method)
            typealias Setter = @convention(c) (AnyObject, Selector, Int) -> Void
            let originalFn = unsafeBitCast(original, to: Setter.self)
            let block: @convention(block) (AnyObject, Int) -> Void = { object, style in
                let coerced = userWantsAlwaysVisibleScrollers ? style : NSScroller.Style.overlay.rawValue
                originalFn(object, #selector(setter: NSScrollView.scrollerStyle), coerced)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }
}
