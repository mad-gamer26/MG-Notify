import AppKit
import Combine
import ServiceManagement
import UserNotifications

@main enum MGNotifyMac {
    static func main() {
        // Stops on an error in AppKit, which would go on half-broken.
        UserDefaults.standard.register(defaults: ["NSApplicationCrashOnExceptions": true])
        let app = NSApplication.shared
        app.delegate = MacApp.shared
        app.mainMenu = MacApp.shared.menuBar()
        // Before it runs, so the icon is barely seen.
        if Dock.on(Dock.startKey) { Dock.shown = false; app.setActivationPolicy(.accessory) }
        app.run()
    }
}

/// The Mac app: its windows, menus, menu bar item and pushes.
final class MacApp: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
    static let shared = MacApp()
    private(set) var main: MainWindow!
    private var status: NSStatusItem?
    private let statusMenu = NSMenu(), accountMenu = NSMenu(), notificationMenu = NSMenu()
    private var linkItem: NSMenuItem!
    private var sinks: Set<AnyCancellable> = []
    private var watch: Watch?
    private var account = ""
    /// A clicked notification, shown once it's in the list.
    private var toShow: String?
    private var model: MGNotifyModel { .shared }

    func applicationDidFinishLaunching(_ n: Notification) {
        #if DEBUG
        if MacTest.start({ self.begin() }) { return }
        #endif
        UNUserNotificationCenter.current().delegate = self
        begin()
        // In the background, unless there's signing in to do.
        if Dock.shown || !model.isAuthenticated { front() } else { NSApp.hide(nil) }
        let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        i.button?.image = NSImage(systemSymbolName: "bell", accessibilityDescription: "MG Notify")
        statusMenu.delegate = self
        statusMenu.autoenablesItems = false
        i.menu = statusMenu
        status = i
    }

    private func begin() {
        main = MainWindow()
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Dock.closed() } }
        account = model.accountID
        watch = Watch { [unowned self] in
            if account != model.accountID { account = model.accountID; NotificationWindow.closeAll() }
            showTapped()
        }
        model.$notificationsRefreshToken.dropFirst().receive(on: DispatchQueue.main).sink { [unowned self] _ in Task { await model.fetchNotifications() } }.store(in: &sinks)
        model.$hasInternetConnection.removeDuplicates().dropFirst().receive(on: DispatchQueue.main).sink { [unowned self] on in
            if on { Task { await model.refreshServerAndSession() } } else { model.stopLiveUpdates() }
        }.store(in: &sinks)
        // It's open all day: the server coming back is noticed by itself.
        Timer.publish(every: 30, on: .main, in: .common).autoconnect().sink { [unowned self] _ in
            if model.accountVerificationFailed, model.hasInternetConnection { Task { await model.refreshServerAndSession() } }
        }.store(in: &sinks)
        Task { await model.performLaunchChecksIfNeeded() }
    }

    /// Closing the window leaves it in the menu bar, still notifying.
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    func applicationSupportsSecureRestorableState(_ a: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows v: Bool) -> Bool {
        if !Dock.shown || main.window?.isVisible != true { front() }
        return true
    }

    func applicationDidBecomeActive(_ n: Notification) { model.refreshPermissionStatus() }
    /// Next time, only what's new by then is marked so.
    func applicationDidResignActive(_ n: Notification) { model.forgetNewMarkers() }

    func front() {
        #if DEBUG
        if MacTest.on { return }
        #endif
        Dock.front()
        main.showWindow(nil)
    }

    // MARK: Pushes

    func application(_ a: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken t: Data) {
        model.updateDeviceToken(t.map { String(format: "%02x", $0) }.joined())
    }

    func application(_ a: NSApplication, didFailToRegisterForRemoteNotificationsWithError e: Error) {
        NSLog("MG Notify can't get pushes: %@", e.localizedDescription)
        model.updateRegistrationError(e)
    }

    func application(_ a: NSApplication, didReceiveRemoteNotification info: [String: Any]) {
        Task { _ = await model.receiveNotification(userInfo: info) }
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        let info = n.request.content.userInfo
        let asItIs = !NSApp.isActive || model.isPendingTest(title: n.request.content.title)
        // In front: said, with its sound, instead of a banner.
        if !asItIs { model.announcePush(userInfo: info) }
        _ = await model.receiveNotification(userInfo: info)
        if asItIs { return [.banner, .list, .sound, .badge] }
        return n.request.content.interruptionLevel == .critical ? [.badge, .sound] : [.badge]
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        await clicked(r.notification.request.content.userInfo)
    }

    /// A notification was clicked.
    func clicked(_ info: [AnyHashable: Any]) async {
        front()
        toShow = (info["mg_notify"] as? [String: Any])?["notification_id"] as? String
        _ = await model.receiveNotification(userInfo: info, openedByUser: true)
        showTapped()
    }

    /// The clicked notification, selected; an email, opened.
    private func showTapped() {
        if let id = toShow, main.list.rows.contains(where: { $0.id == id }) {
            toShow = nil
            main.list.go(to: id)
        }
        if let id = model.emailNotificationToOpen, let n = model.notifications.first(where: { $0.notification_id == id }) {
            model.emailNotificationToOpen = nil
            NotificationWindow.open(n)
        }
    }

    // MARK: Commands

    @objc func settings(_ sender: Any?) { SettingsWindow.show() }
    @objc func openMain(_ sender: Any?) { front() }
    @objc func addAccount(_ sender: Any?) { front(); model.startAddingAccount() }
    @objc func refresh(_ sender: Any?) {
        Task {
            await model.refreshServerAndSession()
            let n = model.notifications.count
            Platform.announce(model.accountVerificationFailed ? "MG Notify can't reach the server" : n == 1 ? "1 notification" : "\(n) notifications")
        }
    }
    @objc func find(_ sender: Any?) { front(); main.window?.makeFirstResponder(main.list.search) }
    @objc func openSelected(_ sender: Any?) { main.list.openSelected() }
    @objc func deleteAll(_ sender: Any?) { front(); main.list.deleteAll() }
    @objc func switchAccount(_ i: NSMenuItem) {
        if let t = i.representedObject as? String, let a = model.savedAccounts.first(where: { $0.sessionToken == t }), !model.isActiveAccount(a) { Task { await model.switchToAccount(a) } }
    }
    @objc func website(_ i: NSMenuItem) { if let u = (i.representedObject as? String).flatMap({ URL(string: $0) }) { NSWorkspace.shared.open(u) } }
    @objc func about(_ sender: Any?) { Dock.front(); NSApp.orderFrontStandardAboutPanel(sender) }

    /// The notifications are in front.
    private var listing: Bool {
        guard main?.kind == .list else { return false }
        #if DEBUG
        if MacTest.on { return true }
        #endif
        return NSApp.keyWindow === main.window
    }

    /// (System Settings can change it too.)
    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set { if newValue { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() } }
    }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        switch i.action {
        case #selector(refresh(_:)), #selector(find(_:)): main?.kind == .list
        case #selector(openSelected(_:)): listing && main.list.acting.count == 1
        case #selector(deleteAll(_:)): main?.kind == .list && !model.notifications.isEmpty
        case #selector(addAccount(_:)): model.isAuthenticated
        default: true
        }
    }

    // MARK: Menus

    func menuBar() -> NSMenu {
        let bar = NSMenu()
        @discardableResult func menu(_ title: String, in m: NSMenu = NSMenu(), _ items: [NSMenuItem]) -> NSMenu {
            m.title = title
            items.forEach(m.addItem)
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            i.submenu = m
            bar.addItem(i)
            return m
        }
        func item(_ t: String, _ a: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, _ o: Any? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = self
            i.representedObject = o
            return i
        }
        func std(_ t: String, _ a: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = item(t, Selector((a)), key, mods)
            i.target = nil
            return i
        }
        let line = { NSMenuItem.separator() }

        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu()
        NSApp.servicesMenu = services.submenu
        menu("MG Notify", [
            item("About MG Notify", #selector(about(_:))), line(), item("Settings…", #selector(settings(_:)), ","), line(), services, line(),
            std("Hide MG Notify", "hide:", "h"), std("Hide Others", "hideOtherApplications:", "h", [.command, .option]), std("Show All", "unhideAllApplications:"), line(),
            std("Quit MG Notify", "terminate:", "q"),
        ])
        menu("File", [std("Close", "performClose:", "w")])
        menu("Edit", [
            std("Undo", "undo:", "z"), std("Redo", "redo:", "z", [.command, .shift]), line(), std("Cut", "cut:", "x"), std("Copy", "copy:", "c"),
            std("Copy as Plain Text", "copyPlain:", "c", [.command, .shift]), std("Paste", "paste:", "v"), std("Select All", "selectAll:", "a"), line(),
            item("Find…", #selector(find(_:)), "f"),
        ])
        menu("View", [item("Refresh", #selector(refresh(_:)), "r"), line(), std("Enter Full Screen", "toggleFullScreen:", "f", [.command, .control])])
        linkItem = item("Open Link", #selector(website(_:)), "l")
        notificationMenu.delegate = self
        menu("Notification", in: notificationMenu, [
            item("Open", #selector(openSelected(_:)), "o"), linkItem, line(),
            std("Delete", "deleteSelected:", "\u{8}"), item("Delete All…", #selector(deleteAll(_:)), "\u{8}", [.command, .shift]),
        ])
        accountMenu.delegate = self
        menu("Account", in: accountMenu, [])
        NSApp.windowsMenu = menu("Window", [
            std("Minimize", "performMiniaturize:", "m"), std("Zoom", "performZoom:"), line(), item("MG Notify", #selector(openMain(_:)), "0"), line(), std("Bring All to Front", "arrangeInFront:"),
        ])
        NSApp.helpMenu = menu("Help", [
            item("MG Notify Documentation", #selector(website(_:)), "", .command, "https://notify.mad-gamer.com/docs.html"),
            item("MG Notify Website", #selector(website(_:)), "", .command, "https://notify.mad-gamer.com"),
            item("Email the Developer", #selector(website(_:)), "", .command, "mailto:mattdovi@icloud.com"),
        ])
        return bar
    }

    /// The links of what's selected, or of the notification window in front.
    private var links: [NotificationLink] {
        if let w = NSApp.keyWindow?.windowController as? NotificationWindow { return NotificationsScreen.links(w.shown) }
        guard listing, let id = main.list.selectedIds.first, main.list.selectedIds.count == 1,
              let n = model.notifications.first(where: { $0.notification_id == id }) else { return [] }
        return NotificationsScreen.links(n)
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        if m === notificationMenu {
            // One link opens; several are a menu.
            let l = links
            linkItem.submenu = nil
            linkItem.keyEquivalent = l.count > 1 ? "" : "l"
            linkItem.action = l.isEmpty ? nil : #selector(website(_:))
            linkItem.representedObject = l.first?.url.absoluteString
            if l.count > 1 {
                let s = NSMenu()
                for (n, link) in l.enumerated() {
                    let i = NSMenuItem(title: link.displayText, action: #selector(website(_:)), keyEquivalent: n == 0 ? "l" : "")
                    i.target = self
                    i.representedObject = link.url.absoluteString
                    s.addItem(i)
                }
                linkItem.submenu = s
            }
        }
        if m === accountMenu {
            m.removeAllItems()
            for (n, a) in model.savedAccounts.enumerated() {
                let i = NSMenuItem(title: a.name, action: #selector(switchAccount(_:)), keyEquivalent: n < 9 ? "\(n + 1)" : "")
                i.target = self
                i.representedObject = a.sessionToken
                i.state = model.isActiveAccount(a) ? .on : .off
                m.addItem(i)
            }
            m.addItem(.separator())
            let add = NSMenuItem(title: "Add Account…", action: #selector(addAccount(_:)), keyEquivalent: "")
            add.target = self
            m.addItem(add)
            m.addItem(ActItem(Act("Account Settings…") { SettingsWindow.show(.accounts) }))
        }
        if m === statusMenu {
            m.fill([
                Act("Open MG Notify") { [unowned self] in front() }, Act("Settings…") { SettingsWindow.show() },
                Act("Open at Login", checked: opensAtLogin) { [unowned self] in opensAtLogin.toggle() }, .line,
                Act("Quit MG Notify") { NSApp.terminate(nil) },
            ])
        }
    }
}
