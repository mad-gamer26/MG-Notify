import AppKit
import Combine
import UniformTypeIdentifiers

/// MG Notify > Settings: a standard Mac settings window.
final class SettingsWindow: NSTabViewController {
    enum Tab: Int, CaseIterable {
        case general, notifications, sounds, accounts, devices, keys
        var title: String { ["General", "Notifications", "Sounds", "Accounts", "Devices", "API Keys"][rawValue] }
        var symbol: String { ["gearshape", "bell", "speaker.wave.2", "person.2", "laptopcomputer.and.iphone", "key"][rawValue] }
        func pane() -> Pane {
            switch self {
            case .general: GeneralPane()
            case .notifications: NotificationsPane()
            case .sounds: SoundsPane()
            case .accounts: AccountsPane()
            case .devices: DevicesPane()
            case .keys: KeysPane()
            }
        }
    }

    private(set) static var window: NSWindow?

    @discardableResult
    static func show(_ t: Tab? = nil) -> SettingsWindow {
        if window == nil {
            let c = SettingsWindow()
            c.tabStyle = .toolbar
            for t in Tab.allCases {
                let p = t.pane()
                p.title = t.title
                let i = NSTabViewItem(viewController: p)
                i.label = t.title
                i.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: t.title)
                c.addTabViewItem(i)
            }
            let w = NSWindow(contentViewController: c)
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.toolbarStyle = .preference
            w.isReleasedWhenClosed = false
            w.center()
            w.setFrameAutosaveName("settings")
            window = w
        }
        let c = window!.contentViewController as! SettingsWindow
        if let t { c.selectedTabViewItemIndex = t.rawValue }
        #if DEBUG
        if MacTest.on { return c }
        #endif
        Dock.front()
        window!.makeKeyAndOrderFront(nil)
        return c
    }

    func pane(_ t: Tab) -> Pane { tabViewItems[t.rawValue].viewController as! Pane }

    override func tabView(_ t: NSTabView, didSelect i: NSTabViewItem?) {
        super.tabView(t, didSelect: i)
        fit()
    }

    override func viewWillAppear() { super.viewWillAppear(); fit() }

    /// The window is as tall as the pane.
    private func fit() {
        guard let w = view.window, let v = tabViewItems[selectedTabViewItemIndex].viewController?.view else { return }
        w.title = tabViewItems[selectedTabViewItemIndex].label
        v.layoutSubtreeIfNeeded()
        let new = w.frameRect(forContentRect: NSRect(origin: .zero, size: v.fittingSize)).size
        w.setFrame(NSRect(x: w.frame.minX, y: w.frame.maxY - new.height, width: new.width, height: new.height), display: true, animate: w.isVisible)
    }
}

/// One pane: labelled controls in a column.
class Pane: NSViewController {
    let model = MGNotifyModel.shared
    let grid = NSGridView()
    let all = NSStackView(.vertical, [], spacing: 14)
    private var watch: Watch?

    override func loadView() {
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        let v = NSView()
        all.fill(v, 20)
        v.widthAnchor.constraint(equalToConstant: 620).isActive = true
        view = v
        build()
        watch = Watch { [weak self] in self?.update() }
    }

    func build() {}
    func update() {}

    override func viewWillAppear() {
        super.viewWillAppear()
        update()
    }

    @discardableResult
    func row(_ name: String, _ v: NSView) -> NSGridRow {
        if grid.superview == nil { wide(grid) }
        let l = NSTextField(labelWithString: name.isEmpty ? "" : name + ":")
        l.setAccessibilityElement(false)
        l.cell?.setAccessibilityElement(false)
        let r = grid.addRow(with: [l, v])
        grid.column(at: 0).xPlacement = .trailing
        return r
    }

    /// What a setting above it means.
    func note(_ l: NSTextField) {
        l.widthAnchor.constraint(equalToConstant: 420).isActive = true
        row("", l)
    }

    func small(_ t: String = "") -> NSTextField { label(t, .systemFont(ofSize: 11), dim: true) }

    func wide(_ v: NSView) {
        all.addArrangedSubview(v)
        if !(v is NSStackView), v !== grid { v.widthAnchor.constraint(equalTo: all.widthAnchor).isActive = true }
    }
}

final class GeneralPane: Pane {
    private(set) lazy var login = ActButton.check("Open at login", false) { MacApp.shared.opensAtLogin = $0 }

    private func setting(_ t: String, _ key: String) -> ActButton {
        .check(t, UserDefaults.standard.bool(forKey: key)) { UserDefaults.standard.set($0, forKey: key) }
    }

    override func build() {
        row("MG Notify", login)
        row("", setting("Start with the Dock icon hidden", Dock.startKey))
        row("", setting("Hide the Dock icon when all windows are closed", Dock.closedKey))
        note(small("MG Notify stays in the menu bar. Open it from there, or open the app again, to bring its window and Dock icon back."))
    }

    override func update() { login.state = MacApp.shared.opensAtLogin ? .on : .off }
}

final class NotificationsPane: Pane {
    private let allowed = label("")
    private let about = small2()
    private(set) lazy var critical = ActButton.check("Critical alerts", false) { [unowned self] on in Task { await model.setCriticalAlerts(on); update() } }
    private lazy var volume = NSSlider(value: model.criticalVolume * 100, minValue: 10, maxValue: 100, target: self, action: #selector(volumeChanged))
    private var volumeRow: NSGridRow!
    private lazy var test = ActButton("Send a Test Critical Alert") { [unowned self] in Task { await model.sendTest(priority: 2) } }

    private static func small2() -> NSTextField { label("", .systemFont(ofSize: 11), dim: true) }

    override func build() {
        row("Notifications", allowed)
        row("", ActButton("Open System Settings") { [unowned self] in model.openNotificationSettings() })
        row("Priority", critical)
        volume.isContinuous = false
        volume.numberOfTickMarks = 10
        volume.allowsTickMarkValuesOnly = true
        volume.setAccessibilityLabel("Critical alert volume")
        volume.widthAnchor.constraint(equalToConstant: 220).isActive = true
        volumeRow = row("Volume", volume)
        note(about)
        row("Test", test)
        row("", ActButton("Send a Test Time-Sensitive Notification") { [unowned self] in Task { await model.sendTest(priority: 1) } })
        note(small("Sends a test to every device on this account."))
        Task { await model.checkCriticalStillAllowed() }
    }

    @objc private func volumeChanged() {
        let v = (volume.doubleValue / 10).rounded() / 10
        guard v != model.criticalVolume else { return }
        model.criticalVolume = v
        Task { await model.saveCriticalVolume() }
    }

    override func update() {
        allowed.stringValue = model.isNotificationPermissionDenied ? "Turned off in System Settings" : model.permissionStatus
        critical.state = model.criticalAlerts ? .on : .off
        volumeRow.isHidden = !model.criticalAlerts
        test.isEnabled = model.criticalAlerts && model.isAuthenticated
        volume.setAccessibilityValueDescription("\(Int((model.criticalVolume * 100).rounded()))%")
        let what = "Notifications sent with priority 2 (critical) play their sound even when your Mac is muted or in a Focus, at this volume. When this is off, they arrive as time-sensitive notifications."
        about.stringValue = switch model.criticalAlertSetting {
        case .notSupported where !model.criticalAlerts: what + " Critical alerts aren't available in this version of MG Notify yet."
        case .disabled where !model.criticalAlerts: what + " They're turned off for MG Notify in System Settings, under Notifications."
        default: what
        }
    }
}

final class SoundsPane: Pane {
    private(set) lazy var list = SmallTable("Notification sound", empty: "") { [unowned self] in model.soundOptions().map(row) }
    private lazy var use = ActButton("Use This Sound") { [unowned self] in if let i = chosen { use(i) } }
    private lazy var play = ActButton("Play") { [unowned self] in if let i = chosen { play(i) } }
    private lazy var delete = ActButton("Delete") { [unowned self] in if let i = chosen { remove(i) } }
    private lazy var deleteAll = ActButton("Delete All…") { [unowned self] in
        Task {
            if await ask("Delete all the sounds you added?", "", "Delete All", in: view.window) { model.deleteAllImportedSounds() }
        }
    }
    private var chosen: String? { list.selectedIds.first }

    override func build() {
        list.chose = { [unowned self] _ in buttons() }
        list.dropped = { [unowned self] u in Task { await add(u) } }
        wide(label("The sound this Mac plays for new notifications:"))
        wide(list.boxed(260))
        wide(NSStackView(.horizontal, [use, play, ActButton("Add…") { [unowned self] in pick() }, delete, deleteAll]))
        wide(small("Sounds you add must be 30 seconds or less. You can also drop them on the list."))
    }

    override func update() { buttons() }

    private func buttons() {
        use.isEnabled = chosen != nil && chosen != model.selectedSound
        play.isEnabled = chosen != nil && chosen != "__none__"
        delete.isEnabled = chosen.map(model.importedSounds.contains) ?? false
        deleteAll.isEnabled = !model.importedSounds.isEmpty
    }

    private func row(_ o: SoundOption) -> Row {
        let added = model.importedSounds.contains(o.id)
        var r = Row(o.id, Look(title: o.title, detail: o.id == model.selectedSound ? "In use" : "", bold: false), open: { [unowned self] in use(o.id) })
        if added { r.delete = { [unowned self] in remove(o.id) } }
        r.acts = { [unowned self] in
            [Act("Use This Sound", "checkmark") { [unowned self] in use(o.id) }]
                + (o.id == "__none__" ? [] : [Act("Play", "play") { [unowned self] in play(o.id) }])
                + (added ? [Act("Delete", "trash") { [unowned self] in remove(o.id) }] : [])
        }
        return r
    }

    func use(_ id: String) {
        guard id != model.selectedSound else { return }
        model.selectedSound = id
        Platform.announce("In use")
        Task { await model.saveSelectedSound() }
    }

    private func play(_ id: String) { model.play(sound: id) }
    private func remove(_ id: String) { model.deleteImportedSound(named: id) }

    private func pick() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.audio]
        p.allowsMultipleSelection = true
        p.prompt = "Add"
        guard let w = view.window else { return }
        p.beginSheetModal(for: w) { [weak self] r in
            if r == .OK { Task { await self?.add(p.urls) } }
        }
    }

    func add(_ urls: [URL]) async {
        var problems: [String] = [], last: String?
        for u in urls {
            do { last = try await SoundLibrary.importSound(from: u) } catch { problems.append("\(u.lastPathComponent): \(error.localizedDescription)") }
        }
        model.reloadImportedSounds()
        list.changed()
        if let last { list.go(to: last) }
        if !problems.isEmpty { await say(urls.count == 1 ? "That sound wasn't added" : "Some sounds weren't added", problems.joined(separator: "\n"), in: view.window) }
    }
}

final class AccountsPane: Pane {
    private(set) lazy var list = SmallTable("Accounts", empty: "No accounts") { [unowned self] in model.savedAccounts.map(row) }
    private lazy var use = ActButton("Use This Account") { [unowned self] in if let a = chosen { use(a) } }
    private lazy var out = ActButton("Sign Out…") { [unowned self] in if let a = chosen { signOut(a) } }
    private let whose = label("")
    private var buttonsForIt: [ActButton] = []
    private var chosen: SavedAccount? { list.selectedIds.first.flatMap { t in model.savedAccounts.first { $0.sessionToken == t } } }

    override func build() {
        list.chose = { [unowned self] _ in buttons() }
        wide(list.boxed(160))
        wide(NSStackView(.horizontal, [ActButton("Add Account…") { MacApp.shared.addAccount(nil) }, use, out]))
        wide(small("This Mac gets notifications for every account you're signed in to."))
        wide(whose)
        buttonsForIt = [
            ActButton("Display Name…") { [unowned self] in displayName() }, ActButton("Change Email…") { [unowned self] in email() },
            ActButton("Change Password…") { [unowned self] in password() }, ActButton("Delete Account…") { [unowned self] in deleteAccount() },
        ]
        wide(NSStackView(.horizontal, buttonsForIt))
    }

    override func update() { buttons() }

    private func buttons() {
        use.isEnabled = chosen.map { !model.isActiveAccount($0) } ?? false
        out.isEnabled = chosen != nil
        whose.stringValue = model.isAuthenticated ? "Account in use: \(model.accountName)" : ""
        for b in buttonsForIt { b.isEnabled = model.isAuthenticated && (!model.emailVerificationRequired || b.title.hasPrefix("Change Email")) }
    }

    private func row(_ a: SavedAccount) -> Row {
        let on = model.isActiveAccount(a)
        var r = Row(a.sessionToken, Look(title: a.name, detail: on ? "In use" : "", text: a.displayName.isEmpty ? "" : a.email), open: { [unowned self] in use(a) })
        r.delete = { [unowned self] in signOut(a) }
        r.acts = { [unowned self] in
            (on ? [] : [Act("Use This Account", "checkmark") { [unowned self] in use(a) }])
                + [Act("Sign Out…", "rectangle.portrait.and.arrow.right") { [unowned self] in signOut(a) }]
        }
        return r
    }

    func use(_ a: SavedAccount) { if !model.isActiveAccount(a) { Task { await model.switchToAccount(a) } } }

    func signOut(_ a: SavedAccount) {
        Task {
            if await ask("Sign out of \(a.email)?", "This Mac will stop getting its notifications.", "Sign Out", in: view.window) { await model.signOutSavedAccount(a) }
        }
    }

    // MARK: The account in use

    func displayName() {
        let s = Sheet("Display Name", "Shown instead of your email in the account menu and in announcements. Leave it empty to use your email.")
        let f = Field("Display name", model.displayName)
        s.row("Display name", f)
        s.show(in: view.window) { [unowned self] in
            await attempt("Your display name wasn't saved", in: s.window) { try await model.setDisplayName(String(f.stringValue.prefix(60))) }
        }
    }

    func email() {
        let s = Sheet("Change Email", "You'll need to verify the new address before you can use MG Notify again.")
        let f = Field("New email") { _ in s.check() }, p = Secret("Current password") { _ in s.check() }
        s.row("New email", f)
        s.row("Current password", p)
        s.ready = { !f.stringValue.trimmingCharacters(in: .whitespaces).isEmpty && !p.text.isEmpty }
        s.show(in: view.window, "Change Email") { [unowned self] in
            await attempt("Your email wasn't changed", in: s.window) { try await model.changeAccountEmail(to: f.stringValue, password: p.text) }
        }
    }

    func password() {
        let s = Sheet("Change Password", "This signs you out, and you sign in again with the new password.")
        let old = Secret("Current password") { _ in s.check() }, new = Secret("New password") { _ in s.check() }
        s.row("Current password", old)
        s.row("New password", new)
        s.ready = { !old.text.isEmpty && !new.text.isEmpty }
        s.show(in: view.window, "Change Password") { [unowned self] in
            await attempt("Your password wasn't changed", in: s.window) { try await model.changeAccountPassword(currentPassword: old.text, newPassword: new.text) }
        }
    }

    func deleteAccount() {
        let s = Sheet("Delete Account", "This deletes \(model.email), its notifications and its API keys for good. It can't be undone.")
        let p = Secret("Password") { _ in s.check() }
        s.row("Password", p)
        s.ready = { !p.text.isEmpty }
        s.show(in: view.window, "Delete Account") { [unowned self] in
            await attempt("Your account wasn't deleted", in: s.window) { try await model.deleteAccount(password: p.text) }
        }
    }
}

/// A list that comes from the server: loaded when shown, and when it changes.
class ServerPane: Pane {
    private var sink: AnyCancellable?
    private var account = ""
    var refreshed: Published<UUID>.Publisher { model.$devicesRefreshToken }
    func load() async throws {}
    func clear() {}

    override func build() {
        sink = refreshed.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in Task { await self?.reload() } }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        Task { await reload() }
    }

    override func update() {
        guard account != model.accountID else { return }
        account = model.accountID
        clear()
        Task { await reload() }
    }

    /// (A list that can't load now loads when it's next shown.)
    func reload() async {
        guard model.isAuthenticated, !model.emailVerificationRequired else { return }
        try? await load()
    }
}

final class DevicesPane: ServerPane {
    private(set) var devices: [AccountDevice] = []
    private(set) lazy var list = SmallTable("Other devices", empty: "No other devices.") { [unowned self] in devices.map(row) }
    private lazy var out = ActButton("Sign Out") { [unowned self] in if let i = list.selectedIds.first { signOut(i) } }
    private lazy var others = ActButton("Sign Out All Other Devices…") { [unowned self] in signOutOthers() }

    override func build() {
        super.build()
        list.chose = { [unowned self] _ in buttons() }
        wide(label("Your other devices signed in to this account:"))
        wide(list.boxed(260))
        wide(NSStackView(.horizontal, [out, others]))
        buttons()
    }

    private func buttons() {
        out.isEnabled = !list.selectedIds.isEmpty
        others.isEnabled = !devices.isEmpty
    }

    override func load() async throws {
        devices = try await model.loadAccountDevices().filter { $0.device_id != model.deviceID }
        list.changed()
        buttons()
    }

    override func clear() { devices = []; list.changed(); buttons() }

    private func row(_ d: AccountDevice) -> Row {
        let kind = ["ios": "iPhone or iPad", "macos": "Mac", "android": "Android", "web": "Browser"][d.platform.lowercased()] ?? d.platform
        var r = Row(d.device_id, Look(title: d.device_name, date: d.formattedLastSeen, text: [kind, d.last_ip_address].filter { !$0.isEmpty }.joined(separator: ", ")))
        r.delete = { [unowned self] in signOut(d.device_id) }
        r.acts = { [unowned self] in [Act("Sign Out", "rectangle.portrait.and.arrow.right") { [unowned self] in signOut(d.device_id) }] }
        return r
    }

    func signOut(_ id: String) {
        Task {
            await attempt("That device wasn't signed out", in: view.window) { try await model.signOutManagedDevice(deviceID: id) }
            await reload()
        }
    }

    func signOutOthers() {
        Task {
            guard await ask("Sign out all your other devices?", "", "Sign Out", in: view.window) else { return }
            await attempt("Your other devices weren't signed out", in: view.window) { try await model.signOutOtherManagedDevices() }
            await reload()
        }
    }
}

final class KeysPane: ServerPane {
    private(set) var keys: [ManagedAPIKey] = []
    private(set) lazy var list = SmallTable("API keys", empty: "No API keys yet.") { [unowned self] in keys.map(row) }
    private lazy var copyIt = ActButton("Copy") { [unowned self] in if let k = chosen { copy(k) } }
    private lazy var deleteIt = ActButton("Delete…") { [unowned self] in if let k = chosen { delete(k) } }
    private lazy var all_ = ActButton("Delete All…") { [unowned self] in deleteAll() }
    private var chosen: ManagedAPIKey? { list.selectedIds.first.flatMap { i in keys.first { $0.key_id == i } } }
    override var refreshed: Published<UUID>.Publisher { model.$apiKeysRefreshToken }

    override func build() {
        super.build()
        list.chose = { [unowned self] _ in buttons() }
        wide(label("Scripts and servers use these to send you notifications:"))
        wide(list.boxed(260))
        wide(NSStackView(.horizontal, [ActButton("Create…") { [unowned self] in create() }, copyIt, deleteIt, all_]))
        buttons()
    }

    private func buttons() {
        copyIt.isEnabled = chosen != nil
        deleteIt.isEnabled = chosen != nil
        all_.isEnabled = !keys.isEmpty
    }

    override func load() async throws {
        keys = try await model.loadAPIKeys()
        list.changed()
        buttons()
    }

    override func clear() { keys = []; list.changed(); buttons() }

    private func row(_ k: ManagedAPIKey) -> Row {
        var r = Row(k.key_id, Look(title: k.label, text: k.api_key), open: { [unowned self] in copy(k) })
        r.delete = { [unowned self] in delete(k) }
        r.acts = { [unowned self] in [Act("Copy", "doc.on.doc") { [unowned self] in copy(k) }, Act("Delete…", "trash") { [unowned self] in delete(k) }] }
        return r
    }

    func copy(_ k: ManagedAPIKey) {
        clipboard.clearContents()
        clipboard.setString(k.api_key, forType: .string)
        Platform.announce("Copied")
    }

    func create() {
        let s = Sheet("Create API Key")
        let f = Field("Label", "Default")
        s.row("Label", f)
        s.show(in: view.window, "Create") { [unowned self] in
            let name = f.stringValue.trimmingCharacters(in: .whitespaces)
            var new: ManagedAPIKey?
            let ok = await attempt("The key wasn't created", in: s.window) { new = try await model.createManagedAPIKey(label: name.isEmpty ? "Default" : name) }
            await reload()
            if let new { list.go(to: new.key_id) }
            return ok
        }
    }

    /// (Asked first: whatever uses it stops working.)
    func delete(_ k: ManagedAPIKey) {
        Task {
            guard await ask("Delete the API key \(k.label)?", "Anything that uses it can't send you notifications any more.", "Delete", in: view.window) else { return }
            await attempt("The key wasn't deleted", in: view.window) { try await model.deleteManagedAPIKey(keyID: k.key_id) }
            await reload()
        }
    }

    func deleteAll() {
        Task {
            guard await ask("Delete all your API keys?", "Anything that uses them can't send you notifications any more.", "Delete All", in: view.window) else { return }
            await attempt("Your keys weren't deleted", in: view.window) { try await model.deleteAllManagedAPIKeys() }
            await reload()
        }
    }
}
