import AppKit

/// What a row shows.
struct Look: Hashable {
    var title = ""
    /// After the title ("New").
    var detail = ""
    var date = ""
    var text = NSAttributedString()
    var bold = true

    init(title: String, detail: String = "", date: String = "", text: String = "", bold: Bool = true) {
        self.init(title: title, detail: detail, date: date, rich: NSAttributedString(string: text), bold: bold)
    }

    init(title: String, detail: String = "", date: String = "", rich: NSAttributedString, bold: Bool = true) {
        self.title = title
        self.detail = detail
        self.date = date
        self.bold = bold
        let t = NSMutableAttributedString(attributedString: rich)
        t.addAttribute(.font, value: NSFont.systemFont(ofSize: 13), range: NSRange(location: 0, length: t.length))
        t.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: t.length)) { c, r, _ in
            if c == nil { t.addAttribute(.foregroundColor, value: NSColor.labelColor, range: r) }
        }
        text = t
    }
}

/// A row in a table: what it shows, what VoiceOver says, what it does.
struct Row {
    struct Content: Hashable { var look: Look; var spoken: String }
    var id: String
    /// Worked out only for rows on screen.
    var content: @MainActor () -> Content
    /// Return, a double-click, or VoiceOver's press.
    var open: (@MainActor () -> Void)?
    /// The context menu, and VoiceOver's actions.
    var acts: @MainActor () -> [Act] = { [] }
    /// Notification > Delete.
    var delete: (@MainActor () -> Void)?

    init(_ id: String, open: (@MainActor () -> Void)? = nil, _ content: @escaping @MainActor () -> Content) {
        self.id = id
        self.open = open
        self.content = content
    }

    /// A plain one: what it shows is what's said.
    init(_ id: String, _ look: Look, open: (@MainActor () -> Void)? = nil) {
        let words = [look.title, look.detail, look.text.string, look.date].filter { !$0.isEmpty }.joined(separator: ", ")
        self.init(id, open: open) { Content(look: look, spoken: words) }
    }
}

/// A standard Mac table: arrow keys, Return, first letters, context menus.
/// Every other shortcut is in the menu bar.
final class RowsTable: NSTableView {
    var openRow: () -> Void = {}

    override func keyDown(with e: NSEvent) {
        let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods.isEmpty, ["\r", "\u{3}"].contains(e.charactersIgnoringModifiers) { openRow() } else { super.keyDown(with: e) }
    }

    /// Right-clicking a row selects it, as in the Finder.
    override func menu(for e: NSEvent) -> NSMenu? {
        let i = row(at: convert(e.locationInWindow, from: nil))
        if i >= 0, !selectedRowIndexes.contains(i), delegate?.tableView?(self, shouldSelectRow: i) != false {
            selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        }
        return super.menu(for: e)
    }
}

/// The row itself: VoiceOver may be on it, or on what's inside.
final class RowView: NSTableRowView {
    weak var table: TableController?
    var id = ""
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? { table?.actions(id) }
    override func accessibilityPerformPress() -> Bool { table?.open(id) ?? false }
}

/// What VoiceOver finds in a row: all its words, as one.
final class Spoken: NSView {
    var words = ""
    weak var table: TableController?
    var id = ""

    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { words }
    override func accessibilityPerformPress() -> Bool { table?.open(id) ?? false }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? { table?.actions(id) }
}

/// A row: its title and date, and what it says under them.
final class RowCell: NSTableCellView {
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let words = label("", .systemFont(ofSize: 13))
    let spoken = Spoken()
    private(set) var shown: Row.Content?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for l in [name, detail, date] { l.lineBreakMode = .byTruncatingTail }
        detail.textColor = .controlAccentColor
        detail.font = .boldSystemFont(ofSize: 11)
        date.textColor = .secondaryLabelColor
        date.font = .systemFont(ofSize: 11)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for l in [detail, date] { l.setContentCompressionResistancePriority(.required, for: .horizontal) }
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let top = NSStackView(.horizontal, [name, detail, space, date], spacing: 6)
        top.distribution = .fill
        let all = NSStackView(.vertical, [top, words], spacing: 3)
        top.widthAnchor.constraint(equalTo: all.widthAnchor).isActive = true
        words.widthAnchor.constraint(equalTo: all.widthAnchor).isActive = true
        all.translatesAutoresizingMaskIntoConstraints = false
        addSubview(all)
        let bottom = all.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        bottom.priority = .init(999)
        NSLayoutConstraint.activate([
            all.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), all.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            all.topAnchor.constraint(equalTo: topAnchor, constant: 8), bottom,
        ])
        for v in [name, detail, date, words] {
            v.setAccessibilityElement(false)
            v.cell?.setAccessibilityElement(false)
        }
        spoken.fill(self)
        // Only its words, as one.
        setAccessibilityChildren([spoken])
    }

    required init?(coder: NSCoder) { nil }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? { spoken.accessibilityCustomActions() }
    override func accessibilityPerformPress() -> Bool { spoken.accessibilityPerformPress() }

    /// False: it showed that already.
    @discardableResult
    func show(_ r: Row, in t: TableController, again: Bool = true) -> Bool {
        let c = r.content()
        spoken.id = r.id
        spoken.table = t
        guard again || c != shown else { return false }
        shown = c
        let l = c.look
        name.stringValue = l.title
        name.font = l.bold ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: 13)
        detail.stringValue = l.detail
        detail.isHidden = l.detail.isEmpty
        date.stringValue = l.date
        date.isHidden = l.date.isEmpty
        words.attributedStringValue = l.text
        words.isHidden = l.text.length == 0
        spoken.words = c.spoken
        return true
    }
}

/// Every list: notifications, accounts, sounds, devices, keys.
class TableController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSMenuItemValidation {
    let table = RowsTable()
    private let scroll = NSScrollView()
    private let empty = label("", .systemFont(ofSize: 15), dim: true)
    private(set) var rows: [Row] = []
    private(set) var watch: Watch?

    // What a screen says about itself.
    /// The rows now (run again when anything it reads changes).
    func make() -> [Row] { [] }
    var emptyWords: String { "" }
    /// The selected row changed.
    func selected(_ r: Row?) {}
    /// Above and below the table.
    var top: [NSView] { [] }
    var bottom: [NSView] { [] }
    /// Several at once.
    var several: Bool { false }

    override func loadView() {
        let c = NSTableColumn(identifier: .init("row"))
        c.resizingMask = .autoresizingMask
        table.addTableColumn(c)
        table.headerView = nil
        table.style = .inset
        table.gridStyleMask = .solidHorizontalGridLineMask
        table.rowSizeStyle = .custom
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = several
        table.allowsEmptySelection = true
        table.dataSource = self
        table.delegate = self
        table.usesAutomaticRowHeights = true
        table.rowHeight = 40
        table.target = self
        table.doubleAction = #selector(openSelected)
        let m = NSMenu()
        m.delegate = self
        m.autoenablesItems = false
        table.menu = m
        table.openRow = { [unowned self] in openSelected() }
        table.setAccessibilityLabel(title ?? "")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        scroll.setContentHuggingPriority(.init(1), for: .horizontal)

        // (Once: a screen makes them when asked.)
        let top = top, bottom = bottom
        let all = NSStackView(.vertical, top + [scroll] + bottom, spacing: 8)
        all.alignment = .centerX
        all.edgeInsets = NSEdgeInsets(top: top.isEmpty ? 0 : 10, left: 0, bottom: bottom.isEmpty ? 0 : 10, right: 0)
        scroll.widthAnchor.constraint(equalTo: all.widthAnchor).isActive = true
        for v in top + bottom { v.widthAnchor.constraint(lessThanOrEqualTo: all.widthAnchor, constant: -24).isActive = true }
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 600))
        all.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(all)
        let g = v.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            all.leadingAnchor.constraint(equalTo: g.leadingAnchor), all.trailingAnchor.constraint(equalTo: g.trailingAnchor),
            all.topAnchor.constraint(equalTo: g.topAnchor), all.bottomAnchor.constraint(equalTo: g.bottomAnchor),
        ])
        empty.alignment = .center
        empty.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: v.widthAnchor, constant: -60),
        ])
        view = v
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        watch = Watch { [weak self] in self?.update() }
    }

    /// What's shown changed (when it isn't the model that says so).
    func changed() { watch?.again() }

    func update() {
        let new = make()
        let first = rows.isEmpty
        apply(new)
        if first, table.selectedRow < 0, view.window?.firstResponder === table { takeFocus() }
        empty.stringValue = new.isEmpty ? emptyWords : ""
        empty.isHidden = empty.stringValue.isEmpty
    }

    /// Puts in what's new and takes out what's gone, leaving the selection and
    /// the place on the screen alone.
    private func apply(_ new: [Row]) {
        let was = rows.map(\.id), now = new.map(\.id)
        let gone = table.selectedRowIndexes.last.map { $0 - table.numberOfSelectedRows + 1 } ?? -1
        rows = new
        guard was != now else { return redraw() }
        let d = now.difference(from: was)
        if was.isEmpty || d.count > 150 {
            let at = selectedIds
            table.reloadData()
            select(at)
            return
        }
        // Where the top row on screen is, to put it back there.
        let there = Set(now), on = table.rows(in: table.visibleRect)
        let anchor = (on.location ..< on.location + on.length).first { was.indices.contains($0) && there.contains(was[$0]) }
        let offset = anchor.map { table.rect(ofRow: $0).minY - table.visibleRect.minY }
        // (At the top, what's new shows.)
        let atTop = scroll.contentView.bounds.minY <= 1
        table.beginUpdates()
        for c in d {
            switch c {
            case .remove(let i, _, _): table.removeRows(at: IndexSet(integer: i), withAnimation: [])
            case .insert(let i, _, _): table.insertRows(at: IndexSet(integer: i), withAnimation: [])
            }
        }
        table.endUpdates()
        redraw()
        // Deleted: on to the one after it, as in Mail.
        if gone >= 0, table.selectedRow < 0, !rows.isEmpty { table.selectRowIndexes(IndexSet(integer: min(gone, rows.count - 1)), byExtendingSelection: false) }
        if !atTop, let anchor, let offset, let i = now.firstIndex(of: was[anchor]) {
            let y = table.rect(ofRow: i).minY - offset
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, y)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    /// Rows whose words changed.
    private func redraw() {
        var other = IndexSet()
        table.enumerateAvailableRowViews { v, i in
            guard rows.indices.contains(i), let cell = v.view(atColumn: 0) as? RowCell else { return }
            (v as? RowView)?.id = rows[i].id
            if cell.show(rows[i], in: self, again: false) { other.insert(i) }
        }
        if !other.isEmpty { table.noteHeightOfRows(withIndexesChanged: other) }
    }

    // MARK: Selecting

    var selectedIds: [String] { table.selectedRowIndexes.filter { rows.indices.contains($0) }.map { rows[$0].id } }
    /// The rows a command acts on.
    var acting: [Row] { table.selectedRowIndexes.filter { rows.indices.contains($0) }.map { rows[$0] } }

    func select(_ ids: [String]) {
        let want = Set(ids)
        let at = IndexSet(rows.indices.filter { want.contains(rows[$0].id) })
        if !at.isEmpty { table.selectRowIndexes(at, byExtendingSelection: false) }
    }

    /// Goes to a row: selected, in view, with the keyboard there.
    func go(to id: String) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        table.scrollRowToVisible(i)
        view.window?.makeFirstResponder(table)
    }

    /// The keyboard in the table, on a row.
    func takeFocus() {
        view.window?.makeFirstResponder(table)
        if table.selectedRow < 0, let i = rows.indices.first {
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        }
    }

    @objc func openSelected() { if acting.count == 1 { acting.first?.open?() } }

    func open(_ id: String) -> Bool {
        guard let o = rows.first(where: { $0.id == id })?.open else { return false }
        o()
        return true
    }

    func actions(_ id: String) -> [NSAccessibilityCustomAction] {
        (rows.first { $0.id == id }?.acts() ?? []).filter { !$0.isLine }.map { a in
            NSAccessibilityCustomAction(name: a.title) { a.run(); return true }
        }
    }

    @objc func deleteSelected(_ sender: Any?) { if acting.count == 1 { acting.first?.delete?() } }
    var canDelete: Bool { acting.count == 1 && acting[0].delete != nil }

    /// (In a text field, Command-Delete is the field's.)
    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        switch i.action {
        case #selector(deleteSelected(_:)): view.window?.firstResponder === table && canDelete
        case #selector(copy(_:)): !acting.isEmpty
        default: true
        }
    }

    /// Edit > Copy: the words.
    @objc func copy(_ sender: Any?) {
        clipboard.clearContents()
        clipboard.setString(acting.map { r in let c = r.content(); return c.spoken }.joined(separator: "\n"), forType: .string)
    }

    /// The context menu.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === table.menu else { return }
        menu.fill(menuActs(acting))
    }

    func menuActs(_ r: [Row]) -> [Act] { r.count == 1 ? r[0].acts() : [] }

    // MARK: The table

    func numberOfRows(in t: NSTableView) -> Int { rows.count }

    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let cell = t.makeView(withIdentifier: .init("cell"), owner: nil) as? RowCell ?? {
            let c = RowCell()
            c.identifier = .init("cell")
            return c
        }()
        cell.show(r, in: self)
        return cell
    }

    func tableView(_ t: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let v = RowView()
        v.table = self
        v.id = rows[row].id
        return v
    }

    /// Typing a name goes there, as in the Finder.
    func tableView(_ t: NSTableView, typeSelectStringFor c: NSTableColumn?, row: Int) -> String? {
        let r = rows[row]
        let c = r.content()
        return c.look.title
    }

    func tableViewSelectionDidChange(_ n: Notification) {
        selected(table.numberOfSelectedRows == 1 && rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil)
    }
}

/// A small list in a settings pane, with a border.
final class SmallTable: TableController {
    private let words: String
    private let get: () -> [Row]
    var chose: (Row?) -> Void = { _ in }
    /// Takes files dropped on it.
    var dropped: (([URL]) -> Void)? { didSet { table.registerForDraggedTypes([.fileURL]) } }

    init(_ name: String, empty: String, _ get: @escaping () -> [Row]) {
        words = empty
        self.get = get
        super.init(nibName: nil, bundle: nil)
        title = name
    }

    required init?(coder: NSCoder) { nil }

    override var emptyWords: String { words }
    override func make() -> [Row] { get() }
    override func selected(_ r: Row?) { chose(r) }

    func boxed(_ height: CGFloat) -> NSView {
        let b = NSBox()
        b.boxType = .custom
        b.borderColor = .separatorColor
        b.contentViewMargins = .zero
        view.fill(b.contentView!)
        b.heightAnchor.constraint(equalToConstant: height).isActive = true
        return b
    }

    private func files(_ i: NSDraggingInfo) -> [URL] {
        i.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    func tableView(_ t: NSTableView, validateDrop i: NSDraggingInfo, proposedRow r: Int, proposedDropOperation o: NSTableView.DropOperation) -> NSDragOperation {
        guard dropped != nil, !files(i).isEmpty else { return [] }
        t.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(_ t: NSTableView, acceptDrop i: NSDraggingInfo, row: Int, dropOperation o: NSTableView.DropOperation) -> Bool {
        dropped?(files(i))
        return dropped != nil
    }
}
