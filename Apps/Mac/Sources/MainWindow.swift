import AppKit

/// The main window: the notifications, or signing in.
final class MainWindow: NSWindowController, NSWindowDelegate {
    enum Kind { case signIn, signedOut, verify, list }

    private let model = MGNotifyModel.shared
    let list = NotificationsScreen()
    private let holder = NSViewController()
    private(set) var kind: Kind?
    private(set) var screen: NSViewController?
    private var watch: Watch?

    convenience init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 640), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        self.init(window: w)
        w.title = "MG Notify"
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        w.delegate = self
        holder.view = NSView(frame: NSRect(x: 0, y: 0, width: 620, height: 640))
        w.contentViewController = holder
        w.contentMinSize = NSSize(width: 460, height: 400)
        w.center()
        w.setFrameAutosaveName("main")
        watch = Watch { [unowned self] in update() }
    }

    private func update() {
        let now: Kind = model.remoteSignOutNotice ? .signedOut : !model.isAuthenticated ? .signIn : model.emailVerificationRequired ? .verify : .list
        window?.subtitle = now == .list ? model.accountName : ""
        guard now != kind else { return }
        kind = now
        let new: NSViewController = switch now {
        case .list: list
        case .signIn: SignInScreen()
        case .verify: VerifyScreen()
        case .signedOut: SignedOutScreen()
        }
        screen?.view.removeFromSuperview()
        screen?.removeFromParent()
        screen = new
        holder.addChild(new)
        new.view.fill(holder.view)
        window?.recalculateKeyViewLoop()
        focus()
    }

    /// The keyboard where it's needed.
    func focus() {
        if let s = screen as? FormScreen { window?.makeFirstResponder(s.first) } else { list.takeFocus() }
    }

    func windowDidBecomeKey(_ n: Notification) {
        if kind == .list { model.scheduleMarkSeen(syncBadge: true) }
    }

    func windowDidResignKey(_ n: Notification) { model.cancelMarkSeen() }
}

/// The notifications, newest first.
final class NotificationsScreen: TableController, NSSearchFieldDelegate {
    private let model = MGNotifyModel.shared
    private let accounts = NSPopUpButton(frame: .zero, pullsDown: false)
    private let count = NSTextField(labelWithString: "")
    let search = NSSearchField()
    private let problem = label("")
    private lazy var fix = ActButton("Open System Settings") { [unowned self] in model.openNotificationSettings() }
    private lazy var problemRow = NSStackView(.horizontal, [problem, fix])
    private var unread = 0
    private var accountKey: [String] = []

    override var several: Bool { true }
    override var emptyWords: String {
        !search.stringValue.isEmpty ? "No matching notifications." : model.isBusy ? "Loading…" : "No notifications yet."
    }

    private lazy var bar: [NSView] = {
        accounts.setAccessibilityLabel("Account")
        search.placeholderString = "Search"
        search.setAccessibilityLabel("Search notifications")
        search.delegate = self
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        count.textColor = .secondaryLabelColor
        let row = NSStackView(.horizontal, [accounts, count, search])
        row.distribution = .fill
        accounts.setContentHuggingPriority(.required, for: .horizontal)
        accounts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.setContentHuggingPriority(.required, for: .horizontal)
        return [problemRow, row]
    }()
    override var top: [NSView] { bar }

    override func viewDidLoad() {
        title = "Notifications"
        super.viewDidLoad()
        table.setAccessibilityLabel("Notifications")
        bar[1].widthAnchor.constraint(equalTo: view.widthAnchor, constant: -24).isActive = true
    }

    override func make() -> [Row] {
        let q = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.notifications.filter { n in
            q.isEmpty || [n.title, n.message, n.formattedDate].contains { $0.localizedCaseInsensitiveContains(q) }
        }.map(row)
    }

    private func row(_ n: AccountNotification) -> Row {
        let id = n.notification_id, isNew = model.newNotificationIDs.contains(id)
        var r = Row(id, open: { NotificationWindow.open(n) }) {
            let marks = [n.priorityName, isNew ? "New" : nil].compactMap { $0 }
            let text = n.isEmailNotification ? NSAttributedString(string: "Email") : n.parsedMessage.attributedText
            return Row.Content(
                look: Look(title: n.displayTitle, detail: marks.joined(separator: ", "), date: n.formattedDate, rich: text),
                spoken: ([n.displayTitle] + marks + [n.isEmailNotification ? "Email" : n.accessibilityMessage, n.formattedDate]).filter { !$0.isEmpty }.joined(separator: ", ")
            )
        }
        r.delete = { [unowned self] in delete([id]) }
        r.acts = { [unowned self] in
            [Act("Open", "doc.text") { NotificationWindow.open(n) }]
                + Self.links(n).map { l in Act("Open Link: \(l.displayText)", "link") { NSWorkspace.shared.open(l.url) } }
                + [Act("Copy", "doc.on.doc") { Self.copy([n]) }, Act("Copy as Plain Text", "doc.plaintext") { Self.copy([n], plain: true) },
                   Act("Delete", "trash") { [unowned self] in delete([id]) }]
        }
        return r
    }

    static func links(_ n: AccountNotification) -> [NotificationLink] { n.isEmailNotification ? [] : n.messageLinks }

    override func menuActs(_ r: [Row]) -> [Act] {
        guard r.count > 1 else { return super.menuActs(r) }
        return [Act("Copy", "doc.on.doc") { [unowned self] in copy(nil) }, Act("Copy as Plain Text", "doc.plaintext") { [unowned self] in copyPlain(nil) },
                Act("Delete \(r.count) Notifications", "trash") { [unowned self] in deleteSelected(nil) }]
    }

    override func update() {
        super.update()
        showAccounts()
        let n = model.notifications.count
        count.stringValue = n == 1 ? "1 notification" : "\(n) notifications"
        let was = problem.stringValue
        problem.stringValue = !model.hasInternetConnection ? "There's no internet connection."
            : model.accountVerificationFailed ? "MG Notify can't reach the server. It will keep trying."
            : model.isNotificationPermissionDenied ? "Notifications are turned off for MG Notify, so you'll only hear about new ones while it's in front." : ""
        problemRow.isHidden = problem.stringValue.isEmpty
        fix.isHidden = !model.hasInternetConnection || model.accountVerificationFailed || !model.isNotificationPermissionDenied
        if problem.stringValue != was, !problem.stringValue.isEmpty, Platform.isActive { Platform.announce(problem.stringValue, queued: true) }

        // What's unread and on screen counts as seen.
        let now = model.notifications.filter { !$0.seen }.count
        if now != unread, now > 0, view.window?.isKeyWindow == true { model.scheduleMarkSeen() }
        unread = now
    }

    private func showAccounts() {
        let all = model.savedAccounts
        let names = all.map { a in
            // (Two can have the same name.)
            all.filter { $0.name == a.name }.count > 1 ? "\(a.name) (\(a.email))" : a.name
        }
        // (The menu is left alone while nothing in it changes.)
        let key = all.map(\.sessionToken) + names
        if accounts.numberOfItems == 0 || key != accountKey {
            accountKey = key
            let menu = NSMenu(zip(all, names).map { a, name in
                Act(name) { [unowned self] in if !model.isActiveAccount(a) { Task { await model.switchToAccount(a) } } }
            } + [.line, Act("Add Account…") { MacApp.shared.addAccount(nil) }])
            accounts.menu = menu
        }
        if let i = all.firstIndex(where: model.isActiveAccount) { accounts.selectItem(at: i) }
    }

    func controlTextDidChange(_ n: Notification) {
        changed()
        // Said once typing stops.
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(sayFound), object: nil)
        perform(#selector(sayFound), with: nil, afterDelay: 0.8)
    }

    @objc private func sayFound() {
        if !search.stringValue.isEmpty { Platform.announce(rows.isEmpty ? "No matching notifications" : rows.count == 1 ? "1 notification found" : "\(rows.count) notifications found") }
    }

    /// Return or Down in the search field goes to what it found.
    func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        guard [#selector(insertNewline(_:)), #selector(moveDown(_:))].contains(s), !rows.isEmpty else { return false }
        takeFocus()
        return true
    }

    // MARK: Commands

    private var chosen: [AccountNotification] {
        let ids = Set(selectedIds)
        return model.notifications.filter { ids.contains($0.notification_id) }
    }

    override var canDelete: Bool { !acting.isEmpty }
    override func deleteSelected(_ sender: Any?) { delete(selectedIds) }

    func delete(_ ids: [String]) {
        Task {
            for id in ids { await model.deleteNotification(notificationID: id) }
            // (The model says nothing when it can't.)
            if model.notifications.contains(where: { ids.contains($0.notification_id) }) {
                await say("Couldn't delete", "Check your internet connection and try again.", in: view.window)
            } else {
                for id in ids { NotificationWindow.close(id) }
            }
        }
    }

    func deleteAll() {
        Task {
            guard await ask("Delete all your notifications?", "They're deleted from all your devices.", "Delete All", in: view.window) else { return }
            await model.clearNotifications()
            if !model.notifications.isEmpty { await say("Couldn't delete", "Check your internet connection and try again.", in: view.window) }
        }
    }

    override func copy(_ sender: Any?) { Self.copy(chosen) }
    @objc func copyPlain(_ sender: Any?) { Self.copy(chosen, plain: true) }

    override func validateMenuItem(_ i: NSMenuItem) -> Bool { i.action == #selector(copyPlain(_:)) ? !acting.isEmpty : super.validateMenuItem(i) }

    static func copy(_ n: [AccountNotification], plain: Bool = false) {
        let p = clipboard
        p.clearContents()
        if !plain { p.setString(n.map(\.richHTMLForCopy).joined(separator: "\n"), forType: .html) }
        p.setString(n.map(\.plainTextForCopy).joined(separator: "\n\n"), forType: .string)
    }
}

/// Signing in, and the like: a column in the middle.
class FormScreen: NSViewController {
    let model = MGNotifyModel.shared
    let column = NSStackView(.vertical, [], spacing: 12)
    private var watch: Watch?
    private let result = label("")
    /// Where the keyboard starts.
    var first: NSView? { nil }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 620, height: 640))
        column.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(column)
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: v.centerXAnchor), column.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            column.widthAnchor.constraint(equalToConstant: 380),
        ])
        view = v
        build()
        column.addArrangedSubview(result)
        watch = Watch { [weak self] in self?.update() }
    }

    func build() {}

    func update() {
        let t = !model.hasInternetConnection ? "There's no internet connection."
            : model.authErrorMessage.isEmpty ? model.verificationMessage : model.authErrorMessage
        result.isHidden = t.isEmpty
        guard t != result.stringValue else { return }
        result.stringValue = t
        if !t.isEmpty { Platform.announce(t) }
    }
}

final class SignInScreen: FormScreen {
    private let heading = label("", .boldSystemFont(ofSize: 22))
    private lazy var mode = Segments("What to do", AuthScreenMode.allCases.map(\.rawValue)) { [unowned self] i in
        model.authErrorMessage = ""
        model.verificationMessage = ""
        model.authScreenMode = AuthScreenMode.allCases[i]
    }
    private(set) lazy var email = Field("Email", model.email, width: 380) { [unowned self] in model.email = $0 }
    private(set) lazy var password = Secret("Password", width: 380) { [unowned self] in model.password = $0 }
    private let emailName = label("Email"), passwordName = label("Password")
    private let hint = label("Your password must be at least 8 characters.", .systemFont(ofSize: 11), dim: true)
    private(set) lazy var go = ActButton("Sign In") { [unowned self] in
        Task {
            switch model.authScreenMode {
            case .signIn: await model.login()
            case .createAccount: await model.registerAccount()
            case .forgotPassword: await model.requestPasswordReset()
            }
        }
    }
    private(set) lazy var cancel = ActButton("Cancel") { [unowned self] in Task { await model.cancelAddingAccount() } }

    override var first: NSView? { email }

    override func build() {
        go.keyEquivalent = "\r"
        cancel.keyEquivalent = "\u{1b}"
        // (The fields say these themselves.)
        for l in [emailName, passwordName] { l.setAccessibilityElement(false); l.cell?.setAccessibilityElement(false) }
        for v in [heading, mode, emailName, email, passwordName, password, hint, NSStackView(.horizontal, [go, cancel])] { column.addArrangedSubview(v) }
    }

    override func update() {
        super.update()
        let m = model.authScreenMode
        heading.stringValue = model.isAddingAccount ? "Add Account" : "Welcome to MG Notify"
        mode.selectedSegment = AuthScreenMode.allCases.firstIndex(of: m) ?? 0
        if email.stringValue != model.email { email.stringValue = model.email }
        if password.text != model.password { password.text = model.password }
        password.isHidden = m == .forgotPassword
        passwordName.isHidden = m == .forgotPassword
        hint.isHidden = m != .createAccount
        go.title = m == .forgotPassword ? "Send Reset Email" : m.rawValue
        go.isEnabled = !model.isBusy && !model.email.trimmingCharacters(in: .whitespaces).isEmpty && (m == .forgotPassword || !model.password.isEmpty)
        cancel.isHidden = !model.isAddingAccount
    }
}

final class VerifyScreen: FormScreen {
    private let words = label("")
    private lazy var again = ActButton("Resend Verification Email") { [unowned self] in Task { await model.resendVerificationEmail() } }
    override var first: NSView? { again }

    override func build() {
        for v in [label("Verify your email", .boldSystemFont(ofSize: 22)), words,
                  NSStackView(.horizontal, [again, ActButton("Sign Out") { [unowned self] in Task { await model.logout() } }])] { column.addArrangedSubview(v) }
    }

    override func update() {
        super.update()
        words.stringValue = "You need to verify your email to use MG Notify. Check the inbox for \(model.email) and follow the link in it."
        again.isEnabled = !model.isBusy
    }
}

final class SignedOutScreen: FormScreen {
    private(set) lazy var ok = ActButton("OK") { [unowned self] in model.forgetLocalAccountData() }
    override var first: NSView? { ok }

    override func build() {
        ok.keyEquivalent = "\r"
        for v in [label("You have been signed out.", .boldSystemFont(ofSize: 22)), label("Please sign in again."), ok] { column.addArrangedSubview(v) }
    }
}
