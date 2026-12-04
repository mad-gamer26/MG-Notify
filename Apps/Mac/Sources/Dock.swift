import AppKit

/// The Dock icon, for anyone who wants MG Notify in the background (Settings >
/// General). The menu bar item is always there.
@MainActor enum Dock {
    static let closedKey = "hideDockWhenClosed", startKey = "startWithDockHidden"
    static func on(_ key: String) -> Bool { UserDefaults.standard.bool(forKey: key) }

    /// (Tests look at what it would do.)
    static var set: (NSApplication.ActivationPolicy) -> Void = { NSApp.setActivationPolicy($0) }
    static var shown = true

    /// To the front, with the icon back: before any window opens.
    static func front() {
        if !shown { shown = true; set(.regular) }
        #if DEBUG
        if MacTest.on { return }
        #endif
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate()
    }

    static func hide() {
        guard shown else { return }
        shown = false
        #if DEBUG
        if MacTest.on { return set(.accessory) }
        #endif
        // Gives the keyboard and VoiceOver back to the app before.
        NSApp.hide(nil)
        set(.accessory)
    }

    /// A window closed (it's still there when it says so).
    static func closed() {
        DispatchQueue.main.async {
            guard on(closedKey), !NSApp.isHidden, !NSApp.windows.contains(where: { $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }) else { return }
            hide()
        }
    }
}
