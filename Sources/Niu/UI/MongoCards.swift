import SwiftUI
import AppKit

/// The documents of a result as cards (the Cards view), on an `NSOutlineView` drawn as documents rather than as a
/// table. Each document is a card in the manner of the system's settings: a rounded panel a shade off the ground,
/// without an outline, its top-level fields parted by hairlines (`DocCardRowView` draws each row's piece of it).
///
/// A card is closed or open. Closed, it shows its header and its first fields (`previewFields`), each on one line;
/// open, every field, everything inside them, and every text whole, wrapped (`DocumentCardsController.setOpen`).
/// The header has the chevron that opens it, the document's number and `_id`, the pinned fields as labels (`chip`),
/// and at the right how many fields it has and when it was made (read from an ObjectId `_id`); while the pointer is
/// over the card, the buttons to open, edit and copy it are there instead.
///
/// A field's row reads as a form: the key, then the value at the same place for every field of its parent
/// (`keyColumn`), in its type's colour. Values are written for reading (`TableSettings.mongoCardsRaw` off): a date
/// in the user's format with how long ago it was, an ObjectId as its digits, a boolean with a dot, a string without
/// quotes, a web address as a link. Raw values (the bar's button) writes them as the shell does. An object or array
/// shows its kind and count, and a preview only while closed. The text can be selected (drag); a double click
/// edits, as in the tree.
///
/// Rows are made on the main thread as they are needed, as in the tree (`DocumentTree`), with which it shares the
/// nodes (`DocNode`), the menu and the marks of staged edits.
struct DocumentCards: NSViewRepresentable {
    let docs: [BSONDocument]
    let version: Int
    var marks = MongoMarks()
    /// Dotted paths shown on the document rows.
    var pins: [String] = []
    /// Smaller text and tighter rows (the setting; passed so a change draws the tree again).
    var compact = false
    /// Values as the shell writes them (the setting; passed so a change draws the cards again).
    var raw = false
    var onEditDocument: ((Int) -> Void)? = nil
    var onEditValue: ((DocNode) -> Void)? = nil
    var onDuplicate: ((Int) -> Void)? = nil
    var onDelete: ((Int) -> Void)? = nil
    var onFilterBy: ((DocNode) -> Void)? = nil
    var onPaste: (() -> Void)? = nil
    /// Pins the field, or unpins it (its dotted path).
    var onTogglePin: ((String) -> Void)? = nil
    /// Stages the removal of the field.
    var onRemoveField: ((DocNode) -> Void)? = nil
    /// Takes back a staged deletion of the document.
    var onRestore: ((Int) -> Void)? = nil
    /// The model reaches the outline through it (to reveal a changed value).
    var actions: DocumentTreeActions? = nil

    func makeCoordinator() -> DocumentCardsController { DocumentCardsController() }

    func makeNSView(context: Context) -> NSScrollView {
        MainStallWatch.section("cards: make view") {
            let c = context.coordinator
            c.tree = self
            actions?.controller = c
            c.foldState = actions?.foldState
            c.show(docs, version: version, marks: marks, pins: pins)
            return c.scroll
        }
    }

    func updateNSView(_ v: NSScrollView, context: Context) {
        // Kept but not shown (DocViewStack): hidden, and it gives up the keyboard focus it had.
        let hide = context.environment.docViewHidden
        if v.isHidden != hide {
            if hide, let w = v.window, let r = w.firstResponder as? NSView, r.isDescendant(of: v) { w.makeFirstResponder(nil) }
            v.isHidden = hide
        }
        // Hidden, it is not updated at all (a new page while another view is shown costs nothing here); shown
        // again, the environment change brings an update with what is current.
        if hide { return }
        MainStallWatch.section("cards: update view") {
            let c = context.coordinator
            c.tree = self
            actions?.controller = c
            c.foldState = actions?.foldState
            c.show(docs, version: version, marks: marks, pins: pins)
        }
    }
}

/// The outline view behind `DocumentCards`, usable on its own (the self-tests drive it without SwiftUI).
@MainActor
final class DocumentCardsController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, DocumentFolding {
    /// One row: a node and, once it has been expanded, its child rows.
    final class Item: NSObject {
        let node: DocNode
        var loaded: [Item]?
        weak var parent: Item?
        /// Where the values of its children start, and what it was measured with (fonts, how many of them show).
        var keyColumn: (revision: String, width: CGFloat)?
        /// The row's height once measured (a wrapped text), and what it was measured with (fonts and width).
        var height: (key: String, value: CGFloat)?
        /// How deep it is: 0 a document, 1 its fields.
        var depth: Int { var d = 0, i = self; while let p = i.parent { d += 1; i = p }; return d }
        init(_ node: DocNode) { self.node = node }
        func kids() -> [Item] {
            if let loaded { return loaded }
            let made = DocNode.children(of: node).map(Item.init)
            for k in made { k.parent = self }
            loaded = made
            return made
        }
        /// The document's row this row belongs to.
        var root: Item { var i = self; while let p = i.parent { i = p }; return i }
    }

    var tree: DocumentCards?
    let outline = DocumentCardsOutlineView()
    let scroll = NSScrollView()
    private(set) var roots: [Item] = []
    private(set) var docs: [BSONDocument] = []
    private(set) var version: Int?
    private(set) var marks = MongoMarks()
    private(set) var pins: [String] = []
    private var fontRevision = ""
    private var compact = false
    private var raw = false
    /// The documents shown open (their rows' ids): the rest show their first fields only.
    private(set) var openDocs: Set<String> = []
    /// While many rows open or close at once: what each one would do alone is done once at the end.
    private var bulk = false
    /// Measures a wrapped text as the rows' labels draw it.
    private let sizer: NSTextFieldCell = {
        let c = NSTextFieldCell(textCell: "")
        c.wraps = true
        c.isScrollable = false
        return c
    }()
    /// The fields a closed card shows: all of the document's own (what is inside them stays closed).
    static let previewFields = Int.max
    /// The document the pointer is over (its buttons show).
    private(set) var hoveredDoc: Int?

    static let ground = Palette.dynamic(0xFFFFFF, 0x1C1C1E)
    static let cardFill = Palette.dynamic(0xF4F4F5, 0x29292C)

    static var editedColor: NSColor { ValueColors.pendingFill }
    static var deletedColor: NSColor { ValueColors.deletedFill }

    override init() {
        super.init()
        let col = NSTableColumn(identifier: .init("field"))
        col.width = 600
        col.minWidth = 200
        col.maxWidth = 100_000
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.usesAlternatingRowBackgroundColors = false
        outline.backgroundColor = .clear
        outline.style = .plain
        outline.intercellSpacing = .zero
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.sizeLastColumnToFit()
        outline.allowsMultipleSelection = false
        outline.autosaveExpandedItems = false
        outline.indentationPerLevel = 14
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(primaryAction(_:))
        outline.controller = self
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Self.ground
        applyFont()
        // The one column is as wide as what shows: the cards end at the view's edge, with their buttons in sight.
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fitColumn), name: NSView.frameDidChangeNotification, object: scroll.contentView)
    }

    /// Also asked for by the outline itself whenever it lays out (`DocumentCardsOutlineView.tile`): the cards are
    /// never wider than what shows, whoever changed the width.
    @objc func fitColumn() {
        guard let col = outline.tableColumns.first else { return }
        let w = scroll.contentView.bounds.width
        guard w > 0, abs(col.width - w) > 0.5 else { return }
        col.minWidth = min(200, w)
        col.width = w
        // Wrapped texts take other heights at another width.
        if !openDocs.isEmpty, outline.numberOfRows > 0 {
            outline.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<outline.numberOfRows))
        }
    }

    /// A scalar as a row writes it: a string in quotes, a 64-bit integer as its digits, anything else as the shell does.
    static func text(_ v: BSON, max: Int = 300) -> String {
        switch v {
        case .string(let t): return "\"" + (t.count > max ? String(t.prefix(max)) + "…" : t).replacingOccurrences(of: "\n", with: "↵") + "\""
        case .int64(let i): return String(i)
        default: return MongoJSON.shortValue(v, max: max)
        }
    }

    /// Shows result `version`. The same version again changes nothing (expanded rows and the selection stay); a new one
    /// keeps expanded the rows whose ids are still there (ids come from `_id`). New marks or pins redraw the rows.
    /// Where the bar's fold button reads whether some document is open (`DocumentTreeActions.foldState`).
    weak var foldState: FoldState? { didSet { noteFold() } }
    private func noteFold() { foldState?.set(!openDocs.isEmpty) }

    func show(_ docs: [BSONDocument], version: Int, marks: MongoMarks = MongoMarks(), pins: [String] = []) {
        defer { noteFold() }
        fitColumn()
        let fontChanged = revision != fontRevision
        if fontChanged { applyFont() }
        let pinsChanged = pins != self.pins
        if pinsChanged { self.pins = pins }
        guard version != self.version || docs.count != self.docs.count else {
            if fontChanged || pinsChanged || marks != self.marks { self.marks = marks; outline.reloadData() }
            return
        }
        self.marks = marks
        let expanded = expandedIDs()
        let selected = selectedNode?.id
        self.docs = docs
        self.version = version
        roots = DocNode.roots(docs, version: version).map(Item.init)
        openDocs.formIntersection(roots.map(\.node.id))
        bulk = true
        outline.reloadData()
        // A document's row is always open in the outline: closed, its card shows its first fields.
        for r in roots { outline.expandItem(r) }
        restore(expanded, in: roots)
        bulk = false
        placeAll()
        if let selected, let row = rowIndex(of: selected) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            outline.deselectAll(nil)
        }
    }

    /// What the rows' look depends on: the fonts, compact and raw values.
    private var revision: String {
        CodeFont.model.tableRevision + "|" + CodeFont.model.codeRevision + "|\(TablePrefs.value.mongoTreeCompact)|\(TablePrefs.value.mongoCardsRaw)"
    }

    private func applyFont() {
        fontRevision = revision
        compact = TablePrefs.value.mongoTreeCompact
        raw = TablePrefs.value.mongoCardsRaw
        lineHeight = ceil(GridMetrics.lineHeight(font()))
        rowPadding = compact ? 6 : 11
        outline.rowHeight = lineHeight + rowPadding
        outline.cardGap = compact ? 8 : 14
        outline.indentationPerLevel = compact ? 13 : 18
        charWidth = max(1, ("0" as NSString).size(withAttributes: [.font: font()]).width)
        outline.enumerateAvailableRowViews { v, _ in v.needsDisplay = true }
    }

    private(set) var lineHeight: CGFloat = 16
    private var rowPadding: CGFloat = 8
    private var charWidth: CGFloat = 7

    func isOpen(_ root: Item) -> Bool { openDocs.contains(root.node.id) }

    /// The child rows of `item` that show: all of them, or the first few of a closed document.
    private func shown(_ item: Item) -> ArraySlice<Item> {
        let kids = item.kids()
        return item.parent == nil && !isOpen(item) ? kids.prefix(Self.previewFields) : kids[...]
    }

    /// The rows' font: the Code font, a point and a half smaller when compact.
    private func font(_ weight: NSFont.Weight = .regular) -> NSFont { CodeFont.ns(.code, compact ? -1.5 : 0, weight: weight) }

    /// Where the values of the children of `parent` start: past its longest key (up to a limit, so one long key does
    /// not push every value away).
    private func keyColumn(_ parent: Item) -> CGFloat {
        let kids = shown(parent)
        let revision = fontRevision + "|\(kids.count)"
        if let k = parent.keyColumn, k.revision == revision { return k.width }
        let f = font(.medium)
        var w: CGFloat = 0
        for k in kids.prefix(400) { w = max(w, ceil((k.node.key as NSString).size(withAttributes: [.font: f]).width)) }
        let width = min(w, compact ? 220 : 260) + (compact ? 14 : 18)
        parent.keyColumn = (revision, width)
        return width
    }

    // MARK: values for reading

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Localization.locale
        f.dateStyle = .medium
        f.timeStyle = .medium
        return f
    }()

    private static let agoFormat: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Localization.locale
        f.unitsStyle = .short
        f.dateTimeStyle = .named   // "now", "yesterday"
        return f
    }()

    /// A date for reading: in the user's format and time zone, and how long ago (or in how long) it is.
    static func dateText(_ ms: Int64, now: Date = Date()) -> (text: String, ago: String) {
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        return (dateFormat.string(from: d), agoFormat.localizedString(for: d, relativeTo: now))
    }

    /// When an ObjectId was made (its first four bytes: seconds since 1970).
    static func made(_ id: ObjectId) -> Date? {
        guard id.bytes.count == 12 else { return nil }
        let t = id.bytes.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return Date(timeIntervalSince1970: Double(t))
    }

    /// A web address a string is, whole: http or https, no spaces.
    static func link(_ t: String) -> URL? {
        guard t.count < 2000, t.hasPrefix("http://") || t.hasPrefix("https://"), !t.contains(where: \.isWhitespace),
              let u = URL(string: t), u.host?.isEmpty == false else { return nil }
        return u
    }

    /// A scalar written for reading: (text, what follows it dimmed, a dot's colour before it).
    static func readable(_ v: BSON, max: Int = 300) -> (text: String, note: String, dot: NSColor?) {
        switch v {
        case .string(let t): return (t.isEmpty ? "\"\"" : (t.count > max ? String(t.prefix(max)) + "…" : t).replacingOccurrences(of: "\n", with: " ↵ "), "", nil)
        case .objectId(let id): return (id.bytes.map { String(format: "%02x", $0) }.joined(), "", nil)
        case .datetime(let ms): let d = dateText(ms); return (d.text, d.ago, nil)
        case .bool(let b): return (b ? "true" : "false", "", b ? .systemGreen : .tertiaryLabelColor)
        case .int64(let i): return (String(i), "", nil)
        default: return (MongoJSON.shortValue(v, max: max), "", nil)
        }
    }

    /// A pinned field as a label on the card's header: its path dimmed and its value, on a rounded ground.
    private func chip(_ key: String, _ value: String, _ color: NSColor, fill: NSColor) -> NSAttributedString {
        let f = font(), small = CodeFont.ns(.code, compact ? -2.5 : -1)
        let text = NSMutableAttributedString(string: key + " ", attributes: [.font: small, .foregroundColor: NSColor.secondaryLabelColor])
        text.append(NSAttributedString(string: value, attributes: [.font: small, .foregroundColor: color]))
        let size = text.size()
        let h = lineHeight, w = ceil(size.width) + 14
        let image = NSImage(size: NSSize(width: w, height: h), flipped: false) { r in
            fill.setFill()
            NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).fill()
            text.draw(at: NSPoint(x: 7, y: (h - size.height) / 2))
            return true
        }
        let a = NSTextAttachment()
        a.image = image
        a.bounds = NSRect(x: 0, y: f.descender, width: w, height: h)
        let out = NSMutableAttributedString(string: "  ", attributes: [.font: f])
        out.append(NSAttributedString(attachment: a))
        return out
    }

    /// The most of a text a row writes (the editor has it all).
    static let maxText = 50_000

    /// The width of a row's text: the cell's (`DocumentCardsOutlineView.cellFrame`) less the label's margins.
    private func textWidth(_ item: Item) -> CGFloat {
        let col = outline.tableColumns.first?.width ?? 600
        return max(80, outline.cellFrame(depth: item.depth, width: col).width - CardCell.textMargins)
    }

    /// A row's height: one line, but for a text of an open document that takes more (its own lines, or wrapped).
    private func height(_ item: Item) -> CGFloat {
        let n = item.node, one = lineHeight + rowPadding
        if n.steps.isEmpty { return one + outline.cardGap }
        guard case .string(let t) = n.value, isOpen(item.root) else { return one }
        let w = textWidth(item)
        let column = item.parent.map(keyColumn) ?? 120
        // Plainly shorter than the line: not measured.
        if !t.contains(where: \.isNewline), column + CGFloat(t.utf16.count + 2) * charWidth * 1.05 < w { return one }
        let key = fontRevision + "|\(Int(w))|\(Int(column))"
        if let h = item.height, h.key == key { return h.value }
        sizer.attributedStringValue = content(item, open: false).text
        let h = max(lineHeight, ceil(sizer.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 1_000_000)).height)) + rowPadding
        item.height = (key, h)
        return h
    }

    /// Opens a document's card (every field, everything inside them) or closes it (its first fields).
    func setOpen(_ root: Item, _ open: Bool) {
        guard root.parent == nil, isOpen(root) != open else { return }
        bulk = true
        if open { openDocs.insert(root.node.id) } else {
            for k in root.kids() { outline.collapseItem(k, collapseChildren: true) }
            openDocs.remove(root.node.id)
        }
        root.keyColumn = nil
        outline.reloadItem(root, reloadChildren: true)
        if open { outline.expandItem(root, expandChildren: true) } else { outline.expandItem(root) }
        bulk = false
        placeAll()
        noteFold()
    }

    /// The pointer is over `row` (-1: over none): its document's buttons show.
    func hover(row: Int) {
        let doc = node(atRow: row)?.docIndex
        guard doc != hoveredDoc else { return }
        let old = hoveredDoc
        hoveredDoc = doc
        for d in [old, doc] {
            guard let d, roots.indices.contains(d) else { continue }
            let r = outline.row(forItem: roots[d])
            if r >= 0, let cell = outline.view(atColumn: 0, row: r, makeIfNecessary: false) as? CardCell { cell.setHover(d == doc) }
        }
    }

    private func expandedIDs() -> Set<String> {
        var out = Set<String>()
        func walk(_ items: [Item]) {
            for i in items where outline.isItemExpanded(i) {
                out.insert(i.node.id)
                walk(i.loaded ?? [])
            }
        }
        walk(roots)
        return out
    }

    private func restore(_ ids: Set<String>, in items: [Item]) {
        guard !ids.isEmpty else { return }
        for i in items where ids.contains(i.node.id) {
            outline.expandItem(i)
            restore(ids, in: i.kids())
        }
    }

    private func rowIndex(of id: String) -> Int? {
        for r in 0..<outline.numberOfRows {
            if let i = outline.item(atRow: r) as? Item, i.node.id == id { return r }
        }
        return nil
    }

    var selectedNode: DocNode? { (outline.item(atRow: outline.selectedRow) as? Item)?.node }

    /// The node of a row (for checks and for the menu).
    func node(atRow r: Int) -> DocNode? { (outline.item(atRow: r) as? Item)?.node }

    /// Opens every document and everything inside it.
    func expandAll() { setAll(open: true) }

    /// Closes every document: each shows its first fields.
    func collapseAll() { setAll(open: false) }

    private func setAll(open: Bool) {
        bulk = true
        openDocs = open ? Set(roots.map(\.node.id)) : []
        for r in roots { r.keyColumn = nil }
        outline.reloadData()
        for r in roots {
            if open { outline.expandItem(r, expandChildren: true) } else { outline.expandItem(r) }
        }
        bulk = false
        placeAll()
        noteFold()
    }

    /// See `DocumentTreeActions.reveal`.
    func reveal(doc: Int, steps: [MongoStep]) -> Bool {
        guard roots.indices.contains(doc) else { return false }
        var item = roots[doc]
        // A field past the first ones shows only in an open card.
        if let first = steps.first, !shown(item).contains(where: { $0.node.steps == [first] }), !isOpen(item) {
            bulk = true
            openDocs.insert(item.node.id)
            item.keyColumn = nil
            outline.reloadItem(item, reloadChildren: true)
            outline.expandItem(item)
            bulk = false
            placeAll()
            noteFold()
        }
        for n in 0..<steps.count {
            outline.expandItem(item)
            let want = Array(steps.prefix(n + 1))
            guard let next = item.kids().first(where: { $0.node.steps == want }) else { break }
            item = next
        }
        let row = outline.row(forItem: item)
        guard row >= 0 else { return false }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.scrollRowToVisible(row)
        outline.window?.makeFirstResponder(outline)
        return true
    }

    /// Whether row `n` shows something staged: its value is changed (or inside one that is).
    func isMarked(_ n: DocNode) -> Bool { !n.steps.isEmpty && marks.isChanged(n.docIndex, n.steps) }

    // MARK: data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let i = item as? Item else { return roots.count }
        return shown(i).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let i = item as? Item else { return roots[index] }
        return i.kids()[index]   // the first ones are the ones a closed card shows
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        // An empty object or array has nothing to open.
        switch (item as? Item)?.node.value {
        case .document(let d)?: return !d.isEmpty
        case .array(let a)?: return !a.isEmpty
        default: return false
        }
    }

    // MARK: delegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { DocCardRowView() }

    /// A document's row is taller by the gap that separates its card from the one above; a text of an open card
    /// takes the lines it needs.
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let i = item as? Item else { return outline.rowHeight }
        return height(i)
    }

    /// A document's row never closes in the outline: its card is closed or open (`setOpen`).
    func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool { (item as? Item)?.parent != nil }

    func outlineView(_ outlineView: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) { place(rowView, row) }

    /// Tells a row's view where it is in its document's card: the first row, the last one, or in between.
    private func place(_ view: NSTableRowView, _ row: Int) {
        guard let v = view as? DocCardRowView, row >= 0, row < outline.numberOfRows else { return }
        let top = outline.level(forRow: row) == 0
        let bottom = row + 1 >= outline.numberOfRows || outline.level(forRow: row + 1) == 0
        let deleted = node(atRow: row).map { marks.deleted.contains($0.docIndex) } ?? false
        let line = false
        let radius: CGFloat = compact ? 8 : 11
        if v.top != top || v.bottom != bottom || v.gap != outline.cardGap || v.deleted != deleted || v.line != line || v.radius != radius {
            v.top = top; v.bottom = bottom; v.gap = outline.cardGap; v.deleted = deleted; v.line = line
            v.radius = radius
            v.needsDisplay = true
        }
    }

    /// After rows came or went: the cards' ends may be on other rows.
    private func placeAll() {
        outline.enumerateAvailableRowViews { v, r in self.place(v, r) }
        // Their text says whether they are open (an object's preview shows only while it is closed): written
        // again a turn later, once for however many rows opened or closed.
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshPending = false
                if let r = Range(self.outline.rows(in: self.outline.visibleRect)), !r.isEmpty {
                    self.outline.reloadData(forRowIndexes: IndexSet(integersIn: r), columnIndexes: IndexSet(integer: 0))
                }
            }
        }
    }
    private var refreshPending = false

    /// ⌥-click on a triangle: everything under the row opens or closes with it. Done here from the click's own event
    /// (`NSApp.currentEvent`), so it holds whatever AppKit does with the option key itself.
    private var cascading = false

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !bulk else { return }
        placeAll()
        guard !cascading, NSApp.currentEvent?.modifierFlags.contains(.option) == true,
              let item = notification.userInfo?["NSObject"] as? Item else { return }
        cascading = true
        outline.expandItem(item, expandChildren: true)
        cascading = false
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !bulk else { return }
        placeAll()
        guard !cascading, NSApp.currentEvent?.modifierFlags.contains(.option) == true,
              let item = notification.userInfo?["NSObject"] as? Item else { return }
        cascading = true
        outline.collapseItem(item, collapseChildren: true)
        cascading = false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let col = tableColumn, let item = item as? Item else { return nil }
        let id = col.identifier
        let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? CardCell) ?? {
            let c = CardCell()
            c.identifier = id
            c.build(controller: self)
            return c
        }()
        let n = item.node, isRoot = n.steps.isEmpty
        let c = content(item, open: outlineView.isItemExpanded(item))
        cell.label.toolTip = c.tip
        cell.label.attributedStringValue = c.text
        cell.sideTip = c.sideTip
        cell.show(doc: isRoot ? n.docIndex : nil, open: isRoot && isOpen(item), side: c.side,
                  hover: isRoot && hoveredDoc == n.docIndex,
                  sideFont: .systemFont(ofSize: compact ? 9.5 : 11), inset: rowPadding / 2, mark: c.mark)
        return cell
    }

    /// What a row says: its text, its tooltip, what its right end says (a document's row) and that one's tooltip,
    /// and the fill of a staged change. `open`: the row is open in the outline (an object's preview is left out).
    private func content(_ item: Item, open: Bool) -> (text: NSAttributedString, tip: String?, side: String, sideTip: String?, mark: NSColor?) {
        let n = item.node
        let deleted = marks.deleted.contains(n.docIndex)
        var background: NSColor? = nil
        var tip: String? = nil, sideTip: String? = nil
        let regular = font(), medium = font(.medium)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let s = NSMutableAttributedString()
        func add(_ text: String, _ color: NSColor, _ f: NSFont, _ style: NSParagraphStyle? = nil) {
            s.append(NSAttributedString(string: text, attributes: [.font: f, .foregroundColor: color, .paragraphStyle: style ?? para]))
        }
        func color(_ v: BSON) -> NSColor {
            if v.isContainer { return .secondaryLabelColor }
            if case .null = v { return .tertiaryLabelColor }
            return JSONColors.color(bsonKind(v))
        }
        /// A scalar: as the shell writes it (raw), or for reading.
        func write(_ v: BSON, max: Int, _ style: NSParagraphStyle? = nil) {
            if raw { add(Self.text(v, max: max), color(v), regular, style); return }
            let r = Self.readable(v, max: max)
            if let dot = r.dot { add("● ", dot, .systemFont(ofSize: regular.pointSize * 0.7), style) }
            add(r.text, color(v), regular, style)
            if !r.note.isEmpty { add("   " + r.note, .tertiaryLabelColor, regular, style) }
        }
        var side = ""
        if n.steps.isEmpty {
            // The card's header: its number, its _id, the pinned fields as labels.
            let doc = docs.indices.contains(n.docIndex) ? docs[n.docIndex] : nil
            add("\(n.docIndex + 1)", .tertiaryLabelColor, medium)
            if let id = doc?["_id"] {
                add("   ", .labelColor, regular)
                add(raw ? Self.text(id, max: 80) : Self.readable(id, max: 80).text, .labelColor, medium)
                if case .objectId(let oid) = id, let made = Self.made(oid) {
                    side = Self.agoFormat.localizedString(for: made, relativeTo: Date())
                    sideTip = Self.dateFormat.string(from: made)
                }
            }
            // Closed with fields that do not show: how many it has.
            if let count = doc?.count, count > Self.previewFields, !isOpen(item) {
                side = String(format: L("%d fields"), count) + (side.isEmpty ? "" : "  ·  " + side)
            }
            for p in pins {
                let steps = p.split(separator: ".", omittingEmptySubsequences: false).map { MongoStep.key(String($0)) }
                guard let doc, let v = MongoDrill.value(in: doc, steps) else { continue }
                let text = v.isContainer ? MongoTablePreview.text(v, max: 60) : (raw ? Self.text(v, max: 60) : Self.readable(v, max: 60).text)
                let staged = !deleted && marks.touches(n.docIndex, steps)
                s.append(chip(p, text, color(v), fill: staged ? Self.editedColor : NSColor.labelColor.withAlphaComponent(0.07)))
            }
        } else {
            // key, then the value where every value of this parent starts. In an open card a text is whole: it wraps
            // under where it starts, and its own lines are lines of the row.
            let whole = isOpen(item.root)
            let column = item.parent.map(keyColumn) ?? 120
            let row = NSMutableParagraphStyle()
            row.lineBreakMode = whole ? .byWordWrapping : .byTruncatingTail
            row.tabStops = [NSTextTab(textAlignment: .left, location: column)]
            row.defaultTabInterval = column
            row.headIndent = column
            let under = NSMutableParagraphStyle()
            under.lineBreakMode = row.lineBreakMode
            under.firstLineHeadIndent = column
            under.headIndent = column
            let isID = n.steps.first == .key("_id") && n.steps.count == 1
            add(n.key, isID || n.isElement ? .tertiaryLabelColor : .secondaryLabelColor, medium, row)
            add("\t", .labelColor, regular, row)
            switch n.value {
            case .document, .array:
                add(n.typeLabel, .secondaryLabelColor, regular, row)
                if !open { add("   " + n.summary, .tertiaryLabelColor, regular, row) }
            case .string(let full) where whole && full.contains(where: \.isNewline):
                let text = full.count > Self.maxText ? String(full.prefix(Self.maxText)) + "…" : full
                let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                let quote = raw ? "\"" : ""
                add(quote + String(lines[0]), JSONColors.string, regular, row)
                for line in lines.dropFirst() { add("\n" + String(line), JSONColors.string, regular, under) }
                if !quote.isEmpty { add(quote, JSONColors.string, regular, under) }
            case .string(let text):
                if !raw, let url = Self.link(text) {
                    s.append(NSAttributedString(string: text, attributes: [.font: regular, .link: url, .paragraphStyle: row]))
                } else {
                    write(n.value, max: whole ? Self.maxText : 300, row)
                }
                if !whole, text.count > 80 { tip = TooltipText.make(text) }
            case .datetime:
                write(n.value, max: 300, row)
                if !raw { tip = MongoJSON.shortValue(n.value, max: 80) }
            default:
                write(n.value, max: 300, row)
            }
            if !deleted, isMarked(n) { background = Self.editedColor }
        }
        // A row whose value is not changed itself but holds a change further down: a dot at its end.
        if !deleted, !isMarked(n), marks.holdsChange(n.docIndex, n.steps) {
            s.append(NSAttributedString(string: "  ●", attributes: [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: NSColor.systemOrange]))
            if tip == nil { tip = L("Changes not saved yet inside this value") }
        }
        return (s, tip, side, sideTip, background)
    }

    /// The document buttons of a card.
    @objc func copyDocument(_ sender: NSButton) {
        guard docs.indices.contains(sender.tag) else { return }
        copyToPasteboard(MongoEJSON.pretty(docs[sender.tag]))
    }

    /// Stages the document's deletion, or takes it back.
    @objc func deleteDocument(_ sender: NSButton) {
        guard docs.indices.contains(sender.tag) else { return }
        if marks.deleted.contains(sender.tag) { tree?.onRestore?(sender.tag) } else { tree?.onDelete?(sender.tag) }
    }

    @objc func editDocument(_ sender: NSButton) {
        guard docs.indices.contains(sender.tag), !marks.deleted.contains(sender.tag) else { return }
        tree?.onEditDocument?(sender.tag)
    }

    /// Opens the document's card, or closes it when it is open.
    @objc func toggleDocument(_ sender: NSButton) {
        guard roots.indices.contains(sender.tag) else { return }
        let item = roots[sender.tag]
        setOpen(item, !isOpen(item))
    }

    /// The row a view of a cell is in, selected (a click on its text does not reach the outline).
    func select(rowOf view: NSView) -> Int {
        let row = outline.row(for: view)
        if row >= 0, outline.selectedRow != row { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return row
    }

    // MARK: actions

    /// Double-click or Return: a plain field opens its value editor, anything else the whole document.
    @objc func primaryAction(_ sender: Any?) {
        let row = sender is NSOutlineView && outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        open(row: row)
    }

    func open(row: Int) {
        guard let n = node(atRow: row), let tree else { return }
        if !n.steps.isEmpty, !n.value.isContainer, n.steps.first != .key("_id"), let f = tree.onEditValue { f(n) }
        else { tree.onEditDocument?(n.docIndex) }
    }

    func paste() { tree?.onPaste?() }

    func copySelection() {
        guard let n = selectedNode, n.steps.isEmpty ? docs.indices.contains(n.docIndex) : true else { return }
        copyToPasteboard(n.steps.isEmpty ? MongoEJSON.pretty(docs[n.docIndex]) : copyText(of: n.value))
    }

    /// The dotted path a field row can be pinned as: fields of documents all the way (no array element on the way).
    static func pinPath(_ n: DocNode) -> String? {
        guard !n.steps.isEmpty, n.steps.allSatisfy({ if case .key = $0 { return true }; return false }) else { return nil }
        return n.steps.dotted
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: @escaping () -> Void) {
            let i = NSMenuItem(title: title, action: #selector(MenuAction.run), keyEquivalent: "")
            let a = MenuAction(action)
            i.target = a
            i.representedObject = a
            menu.addItem(i)
        }
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        guard let n = node(atRow: row), let tree, docs.indices.contains(n.docIndex) else { return }
        let doc = docs[n.docIndex]
        let deleted = marks.deleted.contains(n.docIndex)
        let isID = n.steps.first == .key("_id")
        // What the items act on is found again when one is chosen, by the document's _id: the page may have been read
        // again while the menu was open, and the document at this place may be another one.
        let at = MongoCollectionModel.locator(doc, at: n.docIndex) { [weak self] in self?.docs ?? [] }
        func now(_ f: @escaping (Int) -> Void) -> () -> Void { { if let i = at() { f(i) } } }
        func now(_ f: @escaping (DocNode) -> Void) -> () -> Void {
            { if let i = at() { f(DocNode(id: n.id, docIndex: i, steps: n.steps, key: n.key, value: n.value)) } }
        }
        if !deleted {
            if let f = tree.onEditDocument { add(L("Edit Document…"), now(f)) }
            if !n.steps.isEmpty, !isID, let f = tree.onEditValue { add(L("Edit Value…"), now(f)) }
            if !n.steps.isEmpty, !isID, !n.isElement, let f = tree.onRemoveField { add(L("Remove Field"), now(f)) }
        }
        if !n.steps.isEmpty, !n.value.isContainer, let f = tree.onFilterBy { add(L("Filter by This Value")) { f(n) } }
        if case .string(let t) = n.value, !n.steps.isEmpty, let url = Self.link(t) { add(L("Open Link")) { NSWorkspace.shared.open(url) } }
        if let p = Self.pinPath(n), let f = tree.onTogglePin {
            add(pins.contains(p) ? String(format: L("Unpin %@"), p) : String(format: L("Pin %@ to the Document Rows"), p)) { f(p) }
        }
        // On a document's row: its pins, to take off without opening it.
        if n.steps.isEmpty, let f = tree.onTogglePin {
            for p in pins { add(String(format: L("Unpin %@"), p)) { f(p) } }
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        add(L("Copy Document")) { copyToPasteboard(MongoEJSON.pretty(doc)) }
        // The tree selects one row at a time: the _id of the document the clicked row is in.
        if let id = doc["_id"] { add(MongoIDText.title(1)) { copyToPasteboard(MongoIDText.text(id)) } }
        if !n.steps.isEmpty {
            let v = n.value, p = n.steps.dotted
            add(L("Copy Value")) { copyToPasteboard(copyText(of: v)) }
            add(L("Copy Field Path")) { copyToPasteboard(p) }
        }
        if let f = tree.onDuplicate { menu.addItem(.separator()); add(L("Duplicate Document"), now(f)) }
        if deleted, let f = tree.onRestore { add(L("Discard Deletion"), now(f)) }
        else if let f = tree.onDelete { add(L("Delete Document"), now(f)) }
        menu.addItem(.separator())
        add(L("Expand All")) { [weak self] in self?.expandAll() }
        add(L("Collapse All")) { [weak self] in self?.collapseAll() }
    }

    /// Target of a menu item (kept alive by the item's `representedObject`).
    final class MenuAction: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func run() { action() }
    }
}

/// Return opens the selected row like a double-click; ⌘C copies its value (the document on a document row); ⌘V pastes
/// documents. A right-click selects the row under the pointer first.
final class DocumentCardsOutlineView: NSOutlineView {
    weak var controller: DocumentCardsController?

    /// The disclosure triangles of object and array rows, in the primary text colour (the system's own grey read as
    /// faint on our grey rows). A ⌥-click on one opens or closes everything under it (NSOutlineView's own behaviour).
    static var disclosureTint: NSColor { .labelColor }

    /// The space above each document's card (`DocumentCardsController.applyFont`).
    var cardGap: CGFloat = 8
    /// What the cards leave free at the sides, and the text's inset inside them.
    static let cardInset: CGFloat = 8, cardPadding: CGFloat = 8

    /// The room at the left of a row's text for its triangle (a document's row has its own chevron there).
    static let slot: CGFloat = 16

    /// Where a row's cell is, across: the card's edge and padding at both sides; a document's fields start at its
    /// header's text, what is inside them a step further in each level.
    func cellFrame(depth: Int, width: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let side = Self.cardInset + Self.cardPadding
        let x = side + CGFloat(max(0, depth - 1)) * indentationPerLevel + (depth == 0 ? 0 : Self.slot)
        return (x, max(0, width - x - side))
    }

    /// A document's row starts below the gap.
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var r = super.frameOfCell(atColumn: column, row: row)
        let lvl = level(forRow: row)
        if lvl == 0 { r.origin.y += cardGap; r.size.height -= cardGap }
        let f = cellFrame(depth: lvl, width: tableColumns.first?.width ?? bounds.width)
        r.origin.x = f.x
        r.size.width = f.width
        return r
    }

    /// The one column follows the width of what shows (`DocumentCardsController.fitColumn`).
    override func tile() {
        controller?.fitColumn()
        super.tile()
    }

    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        controller?.hover(row: row(at: convert(event.locationInWindow, from: nil)))
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        controller?.hover(row: -1)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// The rows' text can be selected at the first click (a table lets a text field in only on a selected row).
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        responder is CardLabel || responder is NSButton || super.validateProposedFirstResponder(responder, for: event)
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        let lvl = level(forRow: row)
        // A document's row has its own chevron (it opens the card, it never closes the row).
        guard lvl > 0 else { return .zero }
        var r = super.frameOfOutlineCell(atRow: row)
        guard r.width > 0 else { return r }
        // Beside the row's first line of text (a text's row can have many).
        r.origin.y = rect(ofRow: row).minY + (rowHeight - r.height) / 2
        r.origin.x = cellFrame(depth: lvl, width: 0).x - Self.slot + (Self.slot - r.width) / 2
        return r
    }

    override func makeView(withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        let v = super.makeView(withIdentifier: identifier, owner: owner)
        if identifier == NSOutlineView.disclosureButtonIdentifier, let b = v as? NSButton {
            b.contentTintColor = Self.disclosureTint
        }
        return v
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if (event.keyCode == 36 || event.keyCode == 76) && mods.isEmpty && selectedRow >= 0 {
            controller?.primaryAction(nil)
            return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { controller?.copySelection() }
    @objc func paste(_ sender: Any?) { controller?.paste() }

    override func menu(for event: NSEvent) -> NSMenu? {
        let r = row(at: convert(event.locationInWindow, from: nil))
        if r >= 0, !selectedRowIndexes.contains(r) { selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false) }
        return super.menu(for: event)
    }
}

/// A row's text: it can be selected by dragging; a click selects its row, a double click opens it (as on the row
/// itself), and the context menu is the row's.
final class CardLabel: NSTextField, NSTextViewDelegate {
    weak var controller: DocumentCardsController?
    override func mouseDown(with event: NSEvent) {
        let row = controller?.select(rowOf: self) ?? -1
        if event.clickCount == 2, row >= 0 { controller?.open(row: row); return }
        super.mouseDown(with: event)
    }

    private var rowMenu: NSMenu? {
        guard let c = controller else { return nil }
        _ = c.select(rowOf: self)
        guard let menu = c.outline.menu else { return nil }
        c.menuNeedsUpdate(menu)
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? { rowMenu ?? super.menu(for: event) }

    /// While some of the text is selected (the field editor is in): the row's menu, with Copy for the selection first.
    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        guard let m = rowMenu else { return menu }
        if view.selectedRange().length > 0 {
            let copy = NSMenuItem(title: L("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "")
            copy.target = view
            m.insertItem(copy, at: 0)
            m.insertItem(.separator(), at: 1)
        }
        return m
    }
}

/// A row of the cards: its text. A document's row also has, at the left, the chevron that opens or closes its card
/// and, at the right, what its end says (how many fields, when it was made) or, while the pointer is over its card,
/// the buttons to open, edit and copy it.
final class CardCell: NSTableCellView {
    let label = CardLabel(labelWithString: "")
    private let type = NSTextField(labelWithString: "")
    private let buttons = NSStackView()
    private var chevron: NSButton?, copyButton: NSButton?, editButton: NSButton?, foldButton: NSButton?, deleteButton: NSButton?
    private var top: NSLayoutConstraint?, leading: NSLayoutConstraint?
    private var isDoc = false, isOpen = false
    var sideTip: String? { didSet { type.toolTip = sideTip } }

    /// What the label leaves free at its sides in a field's row (the row's text is this much narrower than its cell).
    static let textMargins: CGFloat = 14

    func setHover(_ on: Bool) {
        // An open card keeps its buttons in sight.
        buttons.isHidden = !(isDoc && (on || isOpen))
        type.isHidden = !isDoc
    }

    func build(controller: DocumentCardsController) {
        wantsLayer = true
        label.controller = controller
        label.isSelectable = true
        label.allowsEditingTextAttributes = true
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        label.cell?.truncatesLastVisibleLine = true
        label.maximumNumberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(label)
        textField = label
        type.alignment = .right
        type.textColor = .tertiaryLabelColor
        type.translatesAutoresizingMaskIntoConstraints = false
        type.setContentHuggingPriority(.required, for: .horizontal)
        type.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(type)
        func button(_ symbol: String, _ title: String, _ tip: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, target: controller, action: action)
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            b.isBordered = false
            b.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            b.imageHugsTitle = true
            b.contentTintColor = .secondaryLabelColor
            b.font = .systemFont(ofSize: 11, weight: .medium)
            b.toolTip = tip
            b.setAccessibilityLabel(tip)
            b.symbolConfiguration = .init(pointSize: 10.5, weight: .medium)
            return b
        }
        let f = button("chevron.down", L("Open"), L("Open or Close All of This Document"), #selector(DocumentCardsController.toggleDocument(_:)))
        let e = button("pencil", L("Edit"), L("Edit Document…"), #selector(DocumentCardsController.editDocument(_:)))
        let c = button("doc.on.doc", L("Copy"), L("Copy Document"), #selector(DocumentCardsController.copyDocument(_:)))
        let v = button("chevron.right", "", L("Open or Close All of This Document"), #selector(DocumentCardsController.toggleDocument(_:)))
        v.symbolConfiguration = .init(pointSize: 9.5, weight: .semibold)
        v.contentTintColor = .labelColor
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v)
        let d = button("trash", L("Delete"), L("Delete Document"), #selector(DocumentCardsController.deleteDocument(_:)))
        chevron = v; copyButton = c; editButton = e; foldButton = f; deleteButton = d
        buttons.orientation = .horizontal
        buttons.spacing = 16
        buttons.setViews([f, e, c, d], in: .center)
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(buttons)
        let top = label.topAnchor.constraint(equalTo: topAnchor, constant: 4)
        let leading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        self.top = top
        self.leading = leading
        NSLayoutConstraint.activate([
            top, leading,
            // The row's height is the text's (`DocumentCardsController.height`): the label takes it all.
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(Self.textMargins - 2)).withPriority(.defaultHigh),
            label.trailingAnchor.constraint(lessThanOrEqualTo: type.leadingAnchor, constant: -10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -10).withPriority(.defaultHigh),
            type.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            type.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
            // In the middle of the header.
            buttons.centerXAnchor.constraint(equalTo: centerXAnchor),
            buttons.centerYAnchor.constraint(equalTo: type.centerYAnchor),
            v.leadingAnchor.constraint(equalTo: leadingAnchor),
            v.widthAnchor.constraint(equalToConstant: DocumentCardsOutlineView.slot),
            v.centerYAnchor.constraint(equalTo: type.centerYAnchor),
        ])
    }

    /// `doc`: the document's index on a document's row, nil on a field's. `open`: its card is open. `side`: what
    /// the right end says.
    func show(doc: Int?, open: Bool, side text: String, hover: Bool, sideFont: NSFont, inset: CGFloat, mark: NSColor?) {
        top?.constant = inset
        isDoc = doc != nil
        isOpen = open
        // A field's row has nothing at its ends: its text is as wide as its height was measured for.
        type.stringValue = isDoc ? (text.isEmpty ? " " : text) : ""
        type.font = sideFont
        leading?.constant = isDoc ? DocumentCardsOutlineView.slot + 2 : 2
        chevron?.isHidden = !isDoc
        chevron?.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        foldButton?.title = open ? L("Close") : L("Open")
        foldButton?.image = NSImage(systemSymbolName: open ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        setHover(hover)
        for b in [chevron, copyButton, editButton, foldButton, deleteButton] { b?.tag = doc ?? -1 }
        layer?.backgroundColor = mark?.cgColor
        layer?.cornerRadius = mark == nil ? 0 : 4
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}

/// A row of the cards as a piece of its document's card: the card is one rounded panel behind all the rows of a
/// document, drawn row by row (the first rounds its top, below the gap; the last rounds its bottom), with a hairline
/// under the rows that end one of the document's own fields. The selection and a staged deletion fill the row's
/// piece of the card. Each row draws once and keeps it (a layer), so scrolling draws nothing again.
final class DocCardRowView: NeutralRowView {
    var top = false
    var bottom = false
    var gap: CGFloat = 8
    var deleted = false
    var line = false
    var radius: CGFloat = 8

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layerContentsRedrawPolicy = .duringViewResize
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { false }

    /// The card's piece is drawn for the row's size: at another size it is drawn again (a kept picture would be
    /// stretched, and the card would run past the view's edge).
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    /// The row's piece of the card. A side that is not an end of the card runs past the row's bounds (and is clipped),
    /// so only the ends are rounded.
    private var piece: NSBezierPath {
        var r = bounds.insetBy(dx: DocumentCardsOutlineView.cardInset, dy: 0)
        let over = radius + 2
        // The gap is above a document's row; "above" is the low y of a flipped view.
        let up = isFlipped
        var low = r.minY, high = r.maxY
        if top { if up { low += gap } else { high -= gap } } else { if up { low -= over } else { high += over } }
        if !bottom { if up { high += over } else { low -= over } }
        r.origin.y = low
        r.size.height = max(0, high - low)
        return NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        let fill = DocumentCardsController.cardFill
        (deleted ? ValueColors.deletedFill.blended(withFraction: 0.5, of: fill) ?? fill : fill).setFill()
        piece.fill()
        guard line else { return }
        let side = DocumentCardsOutlineView.cardInset + DocumentCardsOutlineView.cardPadding + DocumentCardsOutlineView.slot
        let px = 1 / max(1, window?.backingScaleFactor ?? 2)
        NSColor.separatorColor.setFill()
        NSRect(x: side, y: isFlipped ? bounds.maxY - px : bounds.minY, width: max(0, bounds.width - side - DocumentCardsOutlineView.cardInset - DocumentCardsOutlineView.cardPadding), height: px).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// The selected row: a light wash of the accent colour inside the card, and a bar of it at the card's left edge.
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        NSGraphicsContext.saveGraphicsState()
        piece.addClip()
        NSColor.controlAccentColor.withAlphaComponent(0.11).setFill()
        bounds.fill()
        NSColor.controlAccentColor.setFill()
        var bar = bounds
        bar.origin.x += DocumentCardsOutlineView.cardInset
        bar.size.width = 3
        bar.fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}
