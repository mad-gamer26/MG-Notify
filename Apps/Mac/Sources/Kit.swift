import AppKit
import Combine

/// Where Copy puts things (tests have their own).
var clipboard = NSPasteboard.general

/// Runs something now, and again whenever the model changes.
final class Watch {
    private let body: () -> Void
    private var sink: AnyCancellable?
    private var due = false

    init(_ body: @escaping () -> Void) {
        self.body = body
        body()
        // (Said before each change: run once they're all made.)
        sink = MGNotifyModel.shared.objectWillChange.sink { [weak self] _ in self?.soon() }
    }

    private func soon() {
        guard !due else { return }
        due = true
        DispatchQueue.main.async { [weak self] in
            self?.due = false
            self?.body()
        }
    }

    /// Now (what it reads may be new).
    func again() { body() }
}

/// One thing that can be done: a menu item, and a VoiceOver action.
struct Act {
    var title: String
    var symbol: String?
    var checked = false
    var run: @MainActor () -> Void

    init(_ title: String, _ symbol: String? = nil, checked: Bool = false, _ run: @escaping @MainActor () -> Void) {
        self.title = title
        self.symbol = symbol
        self.checked = checked
        self.run = run
    }

    static var line: Act { Act("-") {} }
    var isLine: Bool { title == "-" }
}

final class ActItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(_ a: Act, key: String = "", modifiers: NSEvent.ModifierFlags = .command) {
        run = a.run
        super.init(title: a.title, action: #selector(go), keyEquivalent: key)
        keyEquivalentModifierMask = modifiers
        target = self
        state = a.checked ? .on : .off
        if let s = a.symbol { image = NSImage(systemSymbolName: s, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError("not from a nib") }
    @objc private func go() {
        let run = run
        MainActor.assumeIsolated { run() }
    }
}

extension NSMenu {
    func fill(_ acts: [Act]) {
        removeAllItems()
        for a in acts { addItem(a.isLine ? .separator() : ActItem(a)) }
    }

    convenience init(_ acts: [Act]) {
        self.init()
        autoenablesItems = false
        fill(acts)
    }
}

/// A button that does something.
final class ActButton: NSButton {
    var run: @MainActor () -> Void = {}

    convenience init(_ title: String, _ run: @escaping @MainActor () -> Void) {
        // (AppKit's ready-made buttons aren't always this class.)
        self.init(frame: .zero)
        setButtonType(.momentaryPushIn)
        bezelStyle = .push
        self.title = title
        self.run = run
        target = self
        action = #selector(go)
    }

    static func check(_ title: String, _ on: Bool, _ change: @escaping @MainActor (Bool) -> Void) -> ActButton {
        let b = ActButton(title) {}
        b.setButtonType(.switch)
        b.imagePosition = .imageLeading
        b.state = on ? .on : .off
        b.run = { [unowned b] in change(b.state == .on) }
        return b
    }

    var isOn: Bool { state == .on }
    @objc private func go() { run() }
}

/// One of a few, always showing.
final class Segments: NSSegmentedControl {
    private var changed: @MainActor (Int) -> Void = { _ in }

    convenience init(_ label: String, _ titles: [String], _ at: Int = 0, _ changed: @escaping @MainActor (Int) -> Void) {
        self.init(frame: .zero)
        segmentCount = titles.count
        trackingMode = .selectOne
        for (i, t) in titles.enumerated() { setLabel(t, forSegment: i) }
        setAccessibilityLabel(label)
        selectedSegment = at
        self.changed = changed
        target = self
        action = #selector(pick)
    }

    @objc private func pick() { changed(selectedSegment) }
}

/// A field that says when it changes, and when Return is pressed.
final class Field: NSTextField, NSTextFieldDelegate {
    var changed: @MainActor (String) -> Void = { _ in }
    var returned: (@MainActor () -> Void)?

    convenience init(_ label: String, _ text: String = "", width: CGFloat = 260, _ changed: @escaping @MainActor (String) -> Void = { _ in }) {
        self.init(frame: .zero)
        stringValue = text
        cell?.isScrollable = true
        cell?.wraps = false
        setAccessibilityLabel(label)
        placeholderString = nil
        delegate = self
        self.changed = changed
        widthAnchor.constraint(greaterThanOrEqualToConstant: width).isActive = true
    }

    func controlTextDidChange(_ n: Notification) { changed(stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        guard s == #selector(insertNewline(_:)), let returned else { return false }
        returned()
        return true
    }
}

@MainActor func label(_ s: String, _ font: NSFont? = nil, dim: Bool = false) -> NSTextField {
    let l = NSTextField(wrappingLabelWithString: s)
    l.isSelectable = false
    if let font { l.font = font }
    if dim { l.textColor = .secondaryLabelColor }
    l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return l
}

extension NSStackView {
    convenience init(_ o: NSUserInterfaceLayoutOrientation, _ views: [NSView], spacing: CGFloat = 8) {
        self.init(views: views)
        orientation = o
        self.spacing = spacing
        alignment = o == .vertical ? .leading : .centerY
    }
}

extension NSView {
    /// Fills another view.
    func fill(_ parent: NSView, _ m: CGFloat = 0) {
        translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: m), trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -m),
            topAnchor.constraint(equalTo: parent.topAnchor, constant: m), bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -m),
        ])
    }
}

/// Asks first. True: go ahead.
@MainActor func ask(_ title: String, _ more: String = "", _ button: String, in w: NSWindow?) async -> Bool {
    await choose(title, more, [button], in: w) == 0
}

/// Which of these? (nil: Cancel.)
@MainActor func choose(_ title: String, _ more: String = "", _ buttons: [String], in w: NSWindow?) async -> Int? {
    #if DEBUG
    if MacTest.on { MacTest.said.append(title); return 0 }
    #endif
    let a = NSAlert()
    a.messageText = title
    a.informativeText = more
    for b in buttons { a.addButton(withTitle: b) }
    a.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    guard let w else {
        Dock.front()
        defer { Dock.closed() }
        let i = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return i < buttons.count ? i : nil
    }
    let i = await a.beginSheetModal(for: w).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    return buttons.indices.contains(i) ? i : nil
}

@MainActor func browse(_ u: URL) { NSWorkspace.shared.open(u) }

/// A standard sheet: labelled controls, Cancel and a button that does it.
@MainActor final class Sheet: NSObject {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
    let grid = NSGridView()
    private let stack = NSStackView(.vertical, [], spacing: 14)
    private(set) var ok: ActButton!
    private var working = false
    private var closed: (() -> Void)?
    /// The tables in it.
    var keep: [TableController] = []
    var lists: [TableController] { keep }
    /// Whether the button can be pressed.
    var ready: () -> Bool = { true } { didSet { check() } }
    private(set) static var open: [Sheet] = []

    init(_ title: String, _ note: String = "") {
        super.init()
        window.isReleasedWhenClosed = false
        window.title = title
        window.setAccessibilityLabel(title)
        let h = label(title, .boldSystemFont(ofSize: 14))
        stack.addArrangedSubview(h)
        if !note.isEmpty { stack.addArrangedSubview(label(note, dim: true)) }
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        stack.addArrangedSubview(grid)
        stack.fill(window.contentView!, 20)
        window.contentView!.widthAnchor.constraint(greaterThanOrEqualToConstant: 460).isActive = true
        window.contentView!.widthAnchor.constraint(lessThanOrEqualToConstant: 640).isActive = true
    }

    @discardableResult
    func row(_ name: String, _ control: NSView) -> NSGridRow {
        let l = NSTextField(labelWithString: name.isEmpty ? "" : name + ":")
        // The control says it itself.
        l.setAccessibilityElement(false)
        l.cell?.setAccessibilityElement(false)
        let r = grid.addRow(with: [l, control])
        grid.column(at: 0).xPlacement = .trailing
        return r
    }

    func wide(_ v: NSView) {
        stack.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    func check() { ok?.isEnabled = !working && ready() }

    /// Shows it. `act` says whether it worked (and the sheet can go).
    func show(in parent: NSWindow?, _ button: String = "Save", cancel: String? = "Cancel", closed: (() -> Void)? = nil, _ act: @escaping () async -> Bool) {
        self.closed = closed
        ok = ActButton(button) { [unowned self] in
            working = true
            check()
            Task {
                let done = await act()
                self.working = false
                self.check()
                if done { self.close() }
            }
        }
        ok.keyEquivalent = "\r"
        var buttons: [NSView] = [NSView()]
        if let cancel {
            let c = ActButton(cancel) { [unowned self] in close() }
            c.keyEquivalent = "\u{1b}"
            buttons.append(c)
        }
        buttons.append(ok)
        let row = NSStackView(.horizontal, buttons)
        row.distribution = .fill
        buttons[0].setContentHuggingPriority(.init(1), for: .horizontal)
        wide(row)
        check()
        Self.open.append(self)
        window.contentView!.layoutSubtreeIfNeeded()
        window.setContentSize(window.contentView!.fittingSize)
        window.autorecalculatesKeyViewLoop = true
        #if DEBUG
        if MacTest.on { return }
        #endif
        if let parent { parent.beginSheet(window) } else { window.center(); window.makeKeyAndOrderFront(nil) }
    }

    func close() {
        if let p = window.sheetParent { p.endSheet(window) }
        window.orderOut(nil)
        Self.open.removeAll { $0 === self }
        keep = []
        closed?()
    }
}

/// A password, which can be shown.
final class Secret: NSStackView, NSTextFieldDelegate {
    private let dots = NSSecureTextField(), plain = NSTextField()
    private var changed: (String) -> Void = { _ in }

    convenience init(_ name: String, width: CGFloat = 260, _ changed: @escaping (String) -> Void = { _ in }) {
        self.init(frame: .zero)
        self.changed = changed
        orientation = .vertical
        alignment = .leading
        spacing = 6
        for f in [dots, plain] {
            f.setAccessibilityLabel(name)
            f.cell?.isScrollable = true
            f.cell?.wraps = false
            f.delegate = self
            f.widthAnchor.constraint(equalToConstant: width).isActive = true
            addArrangedSubview(f)
        }
        plain.isHidden = true
        addArrangedSubview(ActButton.check("Show password", false) { [unowned self] on in
            let t = text
            text = t
            dots.isHidden = on
            plain.isHidden = !on
        })
    }

    func controlTextDidChange(_ n: Notification) { changed(text) }

    var text: String {
        get { plain.isHidden ? dots.stringValue : plain.stringValue }
        set { dots.stringValue = newValue; plain.stringValue = newValue }
    }
}

/// Does it, and says what went wrong. True: it worked.
@discardableResult
func attempt(_ problem: String, in w: NSWindow?, _ act: () async throws -> Void) async -> Bool {
    do {
        try await act()
        return true
    } catch is CancellationError {
        return false
    } catch {
        await say(problem, error.localizedDescription, in: w)
        return false
    }
}

/// An alert, with just OK.
func say(_ title: String, _ more: String, in w: NSWindow?) async {
    #if DEBUG
    if MacTest.on { return MacTest.said.append(title + ": " + more) }
    #endif
    let a = NSAlert()
    a.messageText = title
    a.informativeText = more
    if let w { await a.beginSheetModal(for: w) } else { a.runModal() }
}
