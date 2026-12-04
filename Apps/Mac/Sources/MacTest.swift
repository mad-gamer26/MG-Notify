#if DEBUG
import AppKit

/// Calls what the windows, keys and menus call, against a throwaway server,
/// and says what happened (test.sh). Nothing is shown, spoken or played.
enum MacTest {
    nonisolated static let on = ProcessInfo.processInfo.environment["MG_NOTIFY_TEST"] != nil
    static var said: [String] = []
    private static let env = ProcessInfo.processInfo.environment
    private static let model = MGNotifyModel.shared

    private static func out(_ s: String) { print("TEST " + s); fflush(stdout) }
    private static func check(_ name: String, _ ok: Bool, _ more: String = "") { out((ok ? "ok   " : "FAIL ") + name + (more.isEmpty ? "" : " (\(more))")) }

    static func start(_ begin: @escaping () -> Void) -> Bool {
        guard on else { return false }
        NSApp.setActivationPolicy(.prohibited)
        // VoiceOver never finds it.
        NSApp.setAccessibilityChildren([])
        NSApp.setAccessibilityWindows([])
        NSApp.setAccessibilityFocusedWindow(nil)
        NSApp.setAccessibilityMainWindow(nil)
        // Only whether Apple gives this build a push address (as signed, not test.sh's copy).
        if env["MG_NOTIFY_TEST"] == "push" {
            Platform.registerForPushes()
            Task {
                let ok = await until { !model.deviceToken.isEmpty }
                check("Apple gives it a push address", ok, Platform.pushEnvironment())
                exit(0)
            }
            return true
        }
        // (Its own clipboard.)
        clipboard = NSPasteboard(name: .init("MGNotifyTest"))
        Task {
            begin()
            do { try await all() } catch { out("FAIL stopped: \(error)") }
            out("done")
            exit(0)
        }
        return true
    }

    private static func until(_ ok: () -> Bool) async -> Bool {
        for _ in 0..<50 { if ok() { return true }; try? await Task.sleep(for: .milliseconds(200)) }
        return ok()
    }

    /// Straight to the server, as another device or a script would.
    @discardableResult
    private static func call(_ method: String, _ path: String, _ body: [String: Any]? = nil, token: String = "") async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: Platform.server + path)!)
        r.httpMethod = method
        if let body { r.httpBody = try JSONSerialization.data(withJSONObject: body); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if !token.isEmpty { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return try JSONSerialization.jsonObject(with: await URLSession.shared.data(for: r).0) as? [String: Any] ?? [:]
    }

    private static func send(_ title: String, _ message: String, priority: Int = 0) async throws {
        try await call("POST", "/notify", ["key": env["MG_KEY"]!, "title": title, "msg": message, "priority": priority])
    }

    private static func press(_ t: NSTableView, _ key: String, _ code: UInt16) {
        guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: t.window?.windowNumber ?? 0, context: nil,
                                       characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { return }
        t.keyDown(with: e)
    }

    /// A shortcut, through the menu bar.
    private static func command(_ code: UInt16, _ mods: NSEvent.ModifierFlags = .command) -> Bool {
        guard let c = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) else { return false }
        c.flags = CGEventFlags(rawValue: UInt64(mods.rawValue))
        return NSEvent(cgEvent: c).map { NSApp.mainMenu!.performKeyEquivalent(with: $0) } ?? false
    }

    private static func shot(_ v: NSView, _ name: String) {
        v.layoutSubtreeIfNeeded()
        guard let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: r)
        let d = FileManager.default.temporaryDirectory.appending(path: "shots")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try? r.representation(using: .png, properties: [:])?.write(to: d.appending(path: name + ".png"))
    }

    /// Presses a sheet's button.
    private static func finish() async {
        guard let s = Sheet.open.last else { return out("FAIL no sheet") }
        s.ok.run()
        _ = await until { !Sheet.open.contains { $0 === s } }
    }

    private static func fields(_ v: NSView) -> [NSTextField] { v.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? fields($0) } }

    /// Types in a sheet's fields (and shown passwords' twins are left alone).
    private static func type(_ texts: String...) {
        let f = fields(Sheet.open.last!.grid).filter { $0.isEditable && !$0.isHidden }
        for (f, t) in zip(f, texts) {
            f.stringValue = t
            f.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: f))
        }
    }

    /// Everything that can have the keyboard says what it is.
    private static func unnamed(_ v: NSView) -> [String] {
        if v.isHidden { return [] }
        var bad: [String] = []
        if let t = v as? NSTextField, t.isEditable, (t.accessibilityLabel() ?? "").isEmpty { bad.append("field") }
        if let b = v as? NSPopUpButton, (b.accessibilityLabel() ?? "").isEmpty { bad.append("pop-up") }
        if let s = v as? NSSlider, (s.accessibilityLabel() ?? "").isEmpty { bad.append("slider") }
        if let t = v as? NSTableView, (t.accessibilityLabel() ?? "").isEmpty { bad.append("table") }
        if let b = v as? NSButton, !(b is NSPopUpButton), b.title.isEmpty, (b.accessibilityLabel() ?? "").isEmpty { bad.append("button") }
        return bad + v.subviews.flatMap(unnamed)
    }

    private static func all() async throws {
        let app = MacApp.shared, w = app.main!, email = env["MG_EMAIL"]!, pass = env["MG_PASSWORD"]!
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)

        // Signing in
        check("starts by signing in", await until { w.kind == .signIn && !model.isVerifyingStoredSession })
        let s = w.screen as! SignInScreen
        shot(s.view, "sign-in")
        check("its controls have names", unnamed(s.view).isEmpty, "\(unnamed(s.view))")
        model.email = email
        model.password = "wrong password"
        _ = await until { s.go.isEnabled }
        s.go.run()
        check("a wrong password says so", await until { !model.authErrorMessage.isEmpty && said.contains(model.authErrorMessage) }, model.authErrorMessage)
        model.authScreenMode = .forgotPassword
        _ = await until { s.go.title == "Send Reset Email" }
        s.go.run()
        check("a reset email can be sent", await until { model.verificationMessage.contains("on the way") }, model.authErrorMessage)
        model.authScreenMode = .signIn
        model.password = pass
        _ = await until { s.go.isEnabled && s.go.title == "Sign In" }
        s.go.run()
        check("signing in shows the notifications", await until { w.kind == .list })
        let list = w.list
        check("the keyboard is in the list", w.window?.firstResponder === list.table)
        check("an email is there", await until { list.rows.count == 1 }, "\(list.rows.count)")

        // This Mac, for pushes
        model.updateDeviceToken(String(repeating: "ab", count: 32))
        var mine: AccountDevice?
        for _ in 0..<20 where mine == nil { mine = try await model.loadAccountDevices().first { $0.device_id == model.deviceID }; try await Task.sleep(for: .milliseconds(200)) }
        check("this Mac is registered for pushes", mine?.platform == "macos", mine.map { "\($0.device_name), \($0.platform)" } ?? "no")

        // Arriving
        said = []
        for i in 1...4 { try await send("Alpha \(i)", "Message \(i)") }
        try await send("Backup", "See [the log](https://example.com/log) or https://example.com/two", priority: 1)
        check("new ones arrive by themselves", await until { list.rows.count == 6 }, "\(list.rows.count)")
        check("they're announced", said.contains { $0.hasPrefix("Time-sensitive notification: Backup") }, said.last ?? "nothing")
        let top = list.rows[0].content()
        check("the row says it all", top.spoken.hasPrefix("Backup, Time-Sensitive, New, See Link: the log or Link: https"), top.spoken)
        shot(w.window!.contentView!, "list")
        check("the list's controls have names", unnamed(list.view).isEmpty, "\(unnamed(list.view))")
        model.scheduleMarkSeen()
        check("they count as seen once looked at", await until { model.notifications.filter { !$0.isEmailNotification }.allSatisfy(\.seen) })

        // The keyboard
        list.table.selectRowIndexes([0], byExtendingSelection: false)
        press(list.table, down, 125)
        check("down arrow moves down", list.table.selectedRow == 1)
        press(list.table, "b", 11)
        check("B goes to Backup", await until { list.table.selectedRow == 0 }, "\(list.table.selectedRow)")
        try await Task.sleep(for: .seconds(1))
        press(list.table, "\u{7f}", 51)
        press(list.table, " ", 49)
        try await Task.sleep(for: .milliseconds(500))
        check("Space and Delete alone do nothing", list.rows.count == 6 && NotificationWindow.all.isEmpty)
        check("its links are in its menu", list.acting[0].acts().filter { $0.title.hasPrefix("Open Link") }.count == 2)
        check("VoiceOver's actions are the menu's", list.actions(list.rows[0].id).map(\.name) == list.acting[0].acts().map(\.title))
        press(list.table, "\r", 36)
        check("Return opens it", NotificationWindow.all.first?.shown.title == "Backup")
        if let n = NotificationWindow.all.first {
            shot(n.window!.contentView!, "notification")
            n.cancelOperation(nil)
            check("Escape closes it", NotificationWindow.all.isEmpty)
        }
        list.copy(nil)
        check("Copy has plain and rich text", clipboard.string(forType: .string)?.hasPrefix("Backup\nSee") == true && clipboard.string(forType: .html)?.contains("<a href=\"https://example.com/log\"") == true)

        // An email, as if its notification was clicked
        let mail = model.notifications.first { $0.isEmailNotification }!
        await app.clicked(["mg_notify": ["notification_id": mail.notification_id, "account_id": model.accountID, "email": true]])
        check("clicking an email's notification opens it", await until { NotificationWindow.all.first?.shown.notification_id == mail.notification_id })
        check("…and selects it", list.selectedIds == [mail.notification_id])
        if let n = NotificationWindow.all.first { try await Task.sleep(for: .seconds(1)); shot(n.window!.contentView!, "email") }
        check("an opened email is seen", model.notifications.first { $0.isEmailNotification }?.seen == true)
        NotificationWindow.closeAll()

        // Searching, deleting
        list.search.stringValue = "alpha"
        list.changed()
        check("searching finds them", list.rows.count == 4, "\(list.rows.count)")
        list.search.stringValue = ""
        list.changed()
        list.table.selectRowIndexes([1], byExtendingSelection: false)
        let next = list.rows[2].id
        list.deleteSelected(nil)
        check("Delete deletes one", await until { list.rows.count == 5 })
        check("…and goes to the next", list.selectedIds == [next])
        list.table.selectRowIndexes([1, 2], byExtendingSelection: false)
        list.deleteSelected(nil)
        check("Delete deletes several", await until { list.rows.count == 3 }, "\(list.rows.count)")
        check("Command-R refreshes", command(15))

        // Settings
        let settings = SettingsWindow.show()
        for t in SettingsWindow.Tab.allCases {
            let v = settings.pane(t).view
            for _ in 0..<3 { v.layoutSubtreeIfNeeded(); v.frame.size = v.fittingSize }
            shot(v, "settings-\(t)")
            check("Settings > \(t.title): its controls have names", unnamed(v).isEmpty, "\(unnamed(v))")
        }
        let sounds = settings.pane(.sounds) as! SoundsPane
        let files = ["short.aiff", "short.m4a", "long.aiff"].compactMap { Bundle.main.resourceURL?.appending(path: $0) }
        said = []
        await sounds.add(files)
        check("sounds are added, converted if need be", Set(model.importedSounds) == ["short.aiff", "short.caf"], "\(model.importedSounds)")
        check("one that's too long is refused", said.last?.contains("Longer than 30 seconds") == true, said.last ?? "nothing said")
        sounds.use("short.caf")
        try await Task.sleep(for: .seconds(1))
        check("a sound is chosen", sounds.list.rows.first { $0.id == "short.caf" }?.content().look.detail == "In use" && UserDefaults.standard.string(forKey: "selectedSound") == "short.caf")
        sounds.list.rows.first { $0.id == "short.caf" }?.delete?()
        check("deleting it goes back to the default", model.selectedSound == "default" && model.importedSounds == ["short.aiff"])
        model.deleteAllImportedSounds()

        let keys = settings.pane(.keys) as! KeysPane
        await keys.reload()
        let before = keys.keys.count
        keys.create()
        type("From the Mac")
        await finish()
        check("an API key is made", keys.keys.contains { $0.label == "From the Mac" } && keys.keys.count == before + 1)
        if let k = keys.keys.first(where: { $0.label == "From the Mac" }) {
            keys.copy(k)
            check("…copied", clipboard.string(forType: .string) == k.api_key)
            keys.delete(k)
            check("…deleted", await until { keys.keys.count == before })
        }

        let session = try await call("POST", "/auth/login", ["email": email, "password": pass])
        let other = (session["session"] as? [String: Any])?["session_token"] as? String ?? ""
        try await call("POST", "/devices/register", ["device_id": "other", "device_name": "Test phone", "platform": "ios", "apns_token": "cd", "apns_environment": "sandbox", "notification_sound": "default"], token: other)
        let devices = settings.pane(.devices) as! DevicesPane
        check("another device shows up by itself", await until { devices.devices.map(\.device_name) == ["Test phone"] }, "\(devices.devices.map(\.device_name))")
        devices.signOut("other")
        check("…and is signed out", await until { devices.devices.isEmpty })

        let accounts = settings.pane(.accounts) as! AccountsPane
        accounts.displayName()
        type("Work")
        await finish()
        check("a display name is saved", model.accountName == "Work" && w.window?.subtitle == "Work", model.accountName)
        said = []
        accounts.password()
        type("not it", "another password")
        Sheet.open.last?.ok.run()
        check("a wrong password changes nothing, and says so", await until { said.last?.hasPrefix("Your password wasn't changed") == true }, said.last ?? "nothing")
        Sheet.open.last?.close()
        check("…still signed in", w.kind == .list)

        // Two accounts
        app.addAccount(nil)
        check("Add Account asks to sign in", await until { w.kind == .signIn && model.isAddingAccount })
        (w.screen as? SignInScreen)?.cancel.run()
        check("Cancel goes back", await until { w.kind == .list && model.accountName == "Work" })
        app.addAccount(nil)
        _ = await until { w.kind == .signIn }
        model.email = env["MG_EMAIL2"]!
        model.password = pass
        (w.screen as? SignInScreen)?.go.run()
        check("a second account signs in", await until { w.kind == .list && model.savedAccounts.count == 2 })
        _ = await until { model.notifications.isEmpty && !model.isBusy }
        said = []
        try await send("For the other", "Hello")
        check("the other account's are announced with its name", await until { said.contains { $0.hasPrefix("New notification in Work: For the other") } }, said.last ?? "nothing")
        let menu = NSApp.mainMenu!.item(withTitle: "Account")!.submenu!
        app.menuNeedsUpdate(menu)
        check("the Account menu has both", menu.items.prefix(2).map(\.title) == ["Work", env["MG_EMAIL2"]!], "\(menu.items.map(\.title))")
        check("Command-1 goes to the first", command(18))
        check("…with its notifications", await until { model.accountName == "Work" && list.rows.first?.content().look.title == "For the other" })
        accounts.signOut(model.savedAccounts[1])
        check("the second signs out", await until { model.savedAccounts.count == 1 && model.accountName == "Work" })

        // Deleting all, and being signed out from elsewhere
        list.deleteAll()
        check("Delete All deletes them all", await until { list.rows.isEmpty })
        try await call("POST", "/devices/\(model.deviceID)/sign-out", token: (try await call("POST", "/auth/login", ["email": email, "password": pass])["session"] as? [String: Any])?["session_token"] as? String ?? "")
        check("signed out from another device, it says so", await until { w.kind == .signedOut })
        (w.screen as? SignedOutScreen)?.ok.run()
        check("OK goes to signing in", await until { w.kind == .signIn })

        // The Dock
        var policy: [NSApplication.ActivationPolicy] = []
        Dock.set = { policy.append($0) }
        Dock.hide()
        Dock.front()
        check("the Dock icon hides and comes back", policy == [.accessory, .regular])
    }
}
#endif
