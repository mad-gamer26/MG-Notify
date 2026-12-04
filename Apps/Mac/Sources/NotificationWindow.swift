import AppKit
import WebKit

/// One notification in a window of its own: an email as it was sent, or the
/// message, with its links.
final class NotificationWindow: NSWindowController, NSWindowDelegate, WKNavigationDelegate {
    private(set) static var all: [NotificationWindow] = []
    let shown: AccountNotification
    private(set) var body: NSView!

    static func open(_ n: AccountNotification) {
        let w = all.first { $0.shown.notification_id == n.notification_id } ?? NotificationWindow(n)
        if n.isEmailNotification { MGNotifyModel.shared.markEmailSeen(n.notification_id) }
        #if DEBUG
        if MacTest.on { return }
        #endif
        Dock.front()
        w.showWindow(nil)
        w.window?.makeFirstResponder(w.body)
    }

    static func close(_ id: String) { all.first { $0.shown.notification_id == id }?.close() }

    /// Another account, or signed out.
    static func closeAll() { for w in all { w.close() } }

    private init(_ n: AccountNotification) {
        shown = n
        let size = NSSize(width: 640, height: n.isEmailNotification ? 640 : 320)
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init(window: w)
        Self.all.append(self)
        w.title = n.isEmailNotification ? n.emailSubject : n.displayTitle
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        w.delegate = self

        var facts = n.isEmailNotification
            ? [("From", n.emailSenderName), ("Address", n.emailSenderAddress.isEmpty ? "Unknown" : n.emailSenderAddress), ("Subject", n.emailSubject)]
            : [("Title", n.displayTitle)]
        facts.append(("Date", n.formattedDate))
        if let p = n.priorityName { facts.append(("Priority", p)) }
        let grid = NSGridView()
        grid.rowSpacing = 4
        grid.columnSpacing = 8
        for (name, value) in facts {
            let l = NSTextField(labelWithString: name + ":")
            l.textColor = .secondaryLabelColor
            l.setAccessibilityElement(false)
            l.cell?.setAccessibilityElement(false)
            let v = label(value)
            v.isSelectable = true
            v.setAccessibilityLabel(name)
            grid.addRow(with: [l, v])
        }
        grid.column(at: 0).xPlacement = .trailing
        body = n.isEmailNotification ? email() : message()
        let content = body.enclosingScrollView ?? body!
        content.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.setContentHuggingPriority(.required, for: .vertical)
        let v = NSView(frame: NSRect(origin: .zero, size: size))
        v.addSubview(grid)
        v.addSubview(content)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: v.topAnchor, constant: 12), grid.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 10), content.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: v.leadingAnchor), content.trailingAnchor.constraint(equalTo: v.trailingAnchor),
        ])
        w.contentView = v
        w.contentMinSize = NSSize(width: 360, height: 220)
        w.center()
        w.recalculateKeyViewLoop()
    }

    required init?(coder: NSCoder) { nil }

    private func email() -> NSView {
        let c = WKWebViewConfiguration()
        // Emails have no business running anything.
        c.defaultWebpagePreferences.allowsContentJavaScript = false
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self
        w.setAccessibilityLabel("Email")
        w.loadHTMLString(shown.emailDocument, baseURL: nil)
        return w
    }

    private func message() -> NSView {
        let s = NSTextView.scrollableTextView(), t = s.documentView as! NSTextView
        t.isEditable = false
        t.textContainerInset = NSSize(width: 10, height: 10)
        t.setAccessibilityLabel("Message")
        t.textStorage?.setAttributedString(Look(title: "", rich: shown.parsedMessage.attributedText).text)
        return t
    }

    /// Links open in the browser.
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard a.navigationType == .linkActivated, let u = a.request.url else { return decisionHandler(.allow) }
        NSWorkspace.shared.open(u)
        decisionHandler(.cancel)
    }

    func windowWillClose(_ n: Notification) { Self.all.removeAll { $0 === self } }

    /// Escape closes it, as Quick Look does.
    override func cancelOperation(_ sender: Any?) { close() }

    @objc func deleteSelected(_ sender: Any?) { MacApp.shared.main.list.delete([shown.notification_id]) }
}
