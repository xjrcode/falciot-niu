import SwiftUI
import AppKit

/// The documents of a result as cards (the Cards view), on an `NSTableView` drawn as documents rather than as a
/// table. Each document is a card in the manner of the system's settings: a rounded panel a shade off the ground,
/// without an outline (`DocCardRowView` draws each row's piece of it).
///
/// A card is closed or open. Closed, it shows its header and its fields, each on one line; open, everything inside
/// them too, and every text whole, wrapped (`DocumentCardsController.setOpen`). Where there is room and the document
/// has of both kinds, the card is in two columns: its plain fields at the left, its objects and arrays, as a tree,
/// at the right (`DocumentCardsController.rebuild`; a row of the table is a line of both, `Line`).
/// The header has the chevron that opens it, the document's number and `_id`, the pinned fields as labels (`chip`),
/// at the right when it was made (read from an ObjectId `_id`) and, in the middle, the buttons to open, edit, copy
/// and delete it: while the pointer is over the card, and always on an open one. While an open card's header is
/// scrolled away, the same buttons float at the top of the view (`updateBar`).
///
/// A field's row reads as a form: the key, then the value at the same place for every field of its parent
/// (`keyColumn`), in its type's colour. Values are written for reading (`TableSettings.mongoCardsRaw` off): a date
/// in the user's format with how long ago it was, an ObjectId as its digits, a boolean with a dot, a string without
/// quotes, a web address as a link. Raw values (the bar's button) writes them as the shell does. An object or array
/// shows its kind and count, and a preview only while closed. The text can be selected (drag); a double click
/// edits, as in the tree.
///
/// Rows are made on the main thread as they are needed; it shares the tree's nodes (`DocNode`), menu and marks of
/// staged edits (`DocumentTree`), but what is open is kept here (`expanded`), not by an outline.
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

/// Which part of a card a row's cell is in: all its width, or one of its two columns.
enum CardSide: String { case whole, left, right }

/// The table behind `DocumentCards`, usable on its own (the demo drives it without a server).
@MainActor
final class DocumentCardsController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, DocumentFolding {
    /// A node and, once asked for, its children.
    final class Item: NSObject {
        let node: DocNode
        var loaded: [Item]?
        weak var parent: Item?
        /// Where the values of its children start, by what it was measured with (fonts, the card's side).
        var keyColumns: [String: CGFloat] = [:]
        /// The row's height once measured (a wrapped text), and what it was measured with (fonts and width).
        var height: (key: String, value: CGFloat)?
        /// A document's own field: the side of the card it is on (`lines`).
        var home: CardSide = .whole
        /// A document: how its fields were parted in two columns (part of what its key columns were measured with).
        var split = ""
        /// How deep it is: 0 a document, 1 its fields.
        var depth: Int { var d = 0, i = self; while let p = i.parent { d += 1; i = p }; return d }
        init(_ node: DocNode) { self.node = node }
        /// It is inside a text read as a document (`parsed`): there is no path to it in the real document.
        var embedded = false
        private var parsedAsked = false
        private var parsedValue: (value: BSON, kind: String)?
        /// A text that reads as JSON or YAML (`EmbeddedText`): what it holds and which of the two. Read once.
        var parsed: (value: BSON, kind: String)? {
            if !parsedAsked {
                parsedAsked = true
                if case .string(let t) = node.value { parsedValue = EmbeddedText.parse(t) }
            }
            return parsedValue
        }
        /// The value as the cards show it: what a text holds when it reads as a document.
        var shape: BSON { parsed?.value ?? node.value }
        /// The node with that value (its label, its preview, its children).
        var shaped: DocNode {
            guard let p = parsed else { return node }
            return DocNode(id: node.id, docIndex: node.docIndex, steps: node.steps, key: node.key, value: p.value)
        }
        func kids() -> [Item] {
            if let loaded { return loaded }
            let made = DocNode.children(of: shaped).map(Item.init)
            let inside = embedded || parsed != nil
            for k in made { k.parent = self; k.embedded = inside }
            loaded = made
            return made
        }
        /// The real field this is, or is inside of.
        var host: Item { var i = self; while i.embedded, let p = i.parent { i = p }; return i }
        /// The document this belongs to.
        var root: Item { var i = self; while let p = i.parent { i = p }; return i }
    }

    /// What a row shows of an item: all of it, or one of the `span` rows it takes (a wrapped text in a card in two
    /// columns, where every row is one line tall so that the two columns go down side by side).
    struct Slot {
        let item: Item
        var part = 0
        var span = 1
    }

    /// One row of the table: a line of a document's card. The header has the document at the left; a line of a card
    /// in two columns has a plain field at the left and a line of the objects' tree at the right, either of which
    /// may be missing (the columns are not equally long).
    struct Line {
        let root: Item
        let left: Slot?
        let right: Slot?
        let two: Bool
        var header: Bool { left?.item === root }
    }

    var tree: DocumentCards?
    let table = DocumentCardsTableView()
    let scroll = NSScrollView()
    private(set) var roots: [Item] = []
    private(set) var rows: [Line] = []
    /// The row of each document's header.
    private(set) var headerRows: [Int] = []
    private(set) var docs: [BSONDocument] = []
    private(set) var version: Int?
    private(set) var marks = MongoMarks()
    private(set) var pins: [String] = []
    private var fontRevision = ""
    private var compact = false
    private var raw = false
    /// The documents shown open (their ids): everything inside them open, their texts whole.
    private(set) var openDocs: Set<String> = []
    /// The objects and arrays that are open, by their document's id.
    private var expanded: [String: Set<String>] = [:]
    /// The documents whose card is in two columns now.
    private var twoRoots: Set<String> = []
    /// The cards' width (the table's one column), and whether it is enough for two columns.
    private var cardsWidth: CGFloat = 600
    private var wide = false
    private(set) var selectedID: String?
    private(set) var selectedItem: Item?
    /// What the context menu is about (the row under the pointer).
    var menuItem: Item?
    /// Measures a wrapped text as the rows' labels draw it.
    private let sizer: NSTextFieldCell = {
        let c = NSTextFieldCell(textCell: "")
        c.wraps = true
        c.isScrollable = false
        return c
    }()
    /// The document the pointer is over (its buttons show).
    private(set) var hoveredDoc: Int?
    /// The row the pointer is over: it has its cell (`wantsLive`).
    private var hoveredRow: Int?
    /// Rows that kept their cell after the pointer left, for the text selected in them.
    private var stuck: Set<Int> = []
    private var rehoverPending = false
    /// An open document's buttons, kept at the top of the view while its header is scrolled away.
    private(set) var bar: ButtonPill?

    static let ground = Palette.dynamic(0xFFFFFF, 0x1C1C1E)
    static let cardFill = Palette.dynamic(0xF4F4F5, 0x29292C)

    static var editedColor: NSColor { ValueColors.pendingFill }
    static var deletedColor: NSColor { ValueColors.deletedFill }

    /// What the cards leave free at the sides, the text's inset inside them, the room at the left of a row's text
    /// for its chevron, and the space between the two columns.
    static let cardInset: CGFloat = 8, cardPadding: CGFloat = 8, slot: CGFloat = 16, columnGap: CGFloat = 28
    /// A step further in for each level inside a field.
    private var indent: CGFloat = 18
    /// The space above each document's card.
    private(set) var cardGap: CGFloat = 14
    /// The narrowest cards that part in two columns.
    private var minTwo: CGFloat { compact ? 780 : 900 }

    override init() {
        super.init()
        let col = NSTableColumn(identifier: .init("field"))
        col.width = 600
        col.minWidth = 200
        col.maxWidth = 100_000
        table.addTableColumn(col)
        table.headerView = nil
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = .clear
        table.style = .plain
        table.gridStyleMask = []
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.controller = self
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Self.ground
        applyFont()
        // The one column is as wide as what shows: the cards end at the view's edge.
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fitColumn), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        bar = ButtonPill(controller: self)
    }

    /// Where the floating buttons are, from the view's top.
    static let barTop: CGFloat = 6

    /// The floating buttons' place: in the middle, just under the view's top.
    private func placeBar() {
        guard let bar else { return }
        let size = bar.size
        let y = scroll.isFlipped ? Self.barTop : scroll.bounds.height - size.height - Self.barTop
        bar.place(NSPoint(x: floor((scroll.bounds.width - size.width) / 2), y: y))
    }

    /// Also asked for by the table itself whenever it lays out (`DocumentCardsTableView.tile`): the cards are never
    /// wider than what shows, whoever changed the width.
    @objc func fitColumn() {
        guard let col = table.tableColumns.first else { return }
        let w = scroll.contentView.bounds.width
        // The table may have fitted the column itself: what counts is the width the cards were laid out for.
        guard w > 0, abs(col.width - w) > 0.5 || abs(cardsWidth - w) > 0.5 else { return }
        col.minWidth = min(200, w)
        if abs(col.width - w) > 0.5 { col.width = w }
        cardsWidth = w
        placeBar()
        // The rows drawn for the old width: where their texts are depends on it.
        table.enumerateAvailableRowViews { v, row in
            guard let v = v as? DocCardRowView, v.cell == nil, self.rows.indices.contains(row) else { return }
            v.parts = self.parts(row)
        }
        if (w >= minTwo) != wide || (!openDocs.isEmpty && !twoRoots.isEmpty) {
            // The cards go to two columns, or back to one (every row again), or a wrapped text of an open card in
            // two columns may take other rows (that card's rows again, if so). Not from inside a layout.
            if !rebuildPending {
                rebuildPending = true
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.rebuildPending = false
                        if (self.cardsWidth >= self.minTwo) != self.wide { self.rebuild() } else { self.relayoutOpen() }
                    }
                }
            }
        }
        if (w >= minTwo) == wide { noteOpenHeights() }
    }
    private var rebuildPending = false

    /// The rows of a document, as a range of the table's.
    private func range(_ d: Int) -> Range<Int>? {
        guard headerRows.indices.contains(d) else { return nil }
        return headerRows[d]..<(d + 1 < headerRows.count ? headerRows[d + 1] : rows.count)
    }

    /// Another width: the wrapped texts of the open cards in one column take other heights (only their rows are
    /// measured again: every row of every document was, which a resize with many documents felt).
    private func noteOpenHeights() {
        guard !openDocs.isEmpty, table.numberOfRows == rows.count else { return }
        var set = IndexSet()
        for r in roots where isOpen(r) && !twoRoots.contains(r.node.id) {
            if let range = range(r.node.docIndex) { set.insert(integersIn: range) }
        }
        if !set.isEmpty { table.noteHeightOfRows(withIndexesChanged: set) }
    }

    /// Another width: an open card in two columns gets its rows again only if its texts now take other rows.
    private func relayoutOpen() {
        for r in roots where isOpen(r) && twoRoots.contains(r.node.id) {
            guard let range = range(r.node.docIndex) else { continue }
            let new = lines(r), old = rows[range]
            let same = new.count == old.count && zip(new, old).allSatisfy { a, b in
                a.left?.item === b.left?.item && a.left?.part == b.left?.part && a.left?.span == b.left?.span
                    && a.right?.item === b.right?.item && a.right?.part == b.right?.part && a.right?.span == b.right?.span
            }
            if !same { rebuild(r) }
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

    /// An object or array with something inside: it has a chevron, and in two columns it goes at the right.
    static func isBranch(_ v: BSON) -> Bool {
        switch v {
        case .document(let d): return !d.isEmpty
        case .array(let a): return !a.isEmpty
        default: return false
        }
    }

    /// An item that opens: an object or array with something inside, or (unless values are raw) a text that reads
    /// as one.
    func isBranch(_ item: Item) -> Bool { Self.isBranch(raw ? item.node.value : item.shape) }

    /// Where the bar's fold button reads whether some document is open (`DocumentTreeActions.foldState`).
    weak var foldState: FoldState? { didSet { noteFold() } }
    private func noteFold() { foldState?.set(!openDocs.isEmpty) }

    /// Shows result `version`. The same version again changes nothing (what is open and the selection stay); a new
    /// one keeps open what is still there (ids come from `_id`). New marks or pins write the rows again.
    func show(_ docs: [BSONDocument], version: Int, marks: MongoMarks = MongoMarks(), pins: [String] = []) {
        defer { noteFold() }
        fitColumn()
        let fontChanged = revision != fontRevision
        if fontChanged { applyFont() }
        let pinsChanged = pins != self.pins
        if pinsChanged { self.pins = pins }
        guard version != self.version || docs.count != self.docs.count else {
            if fontChanged || pinsChanged || marks != self.marks { self.marks = marks; rebuild() }
            return
        }
        self.marks = marks
        self.docs = docs
        self.version = version
        roots = DocNode.roots(docs, version: version).map(Item.init)
        let ids = Set(roots.map(\.node.id))
        openDocs.formIntersection(ids)
        expanded = expanded.filter { ids.contains($0.key) }
        rebuild()
        // The selected row, if it is still there.
        if let id = selectedID {
            selectedItem = rows.lazy.compactMap { [$0.left?.item, $0.right?.item].compactMap { $0 }.first { $0.node.id == id } }.first
            if selectedItem == nil { select(nil) }
        }
    }

    /// The rows again, from the documents and what is open in them.
    private func rebuild() {
        wide = cardsWidth >= minTwo
        rows.removeAll(keepingCapacity: true)
        headerRows.removeAll(keepingCapacity: true)
        twoRoots.removeAll()
        for r in roots {
            headerRows.append(rows.count)
            rows.append(contentsOf: lines(r))
        }
        hoveredRow = nil
        stuck = []
        table.reloadData()
        updateBar()
        rehover()
    }

    /// The rows of one document again (it opened or closed, or something inside it): the others stay as they are.
    private func rebuild(_ r: Item) {
        let d = r.node.docIndex
        guard roots.indices.contains(d), roots[d] === r, headerRows.count == roots.count else { rebuild(); return }
        let start = headerRows[d], end = d + 1 < headerRows.count ? headerRows[d + 1] : rows.count
        let new = lines(r)
        rows.replaceSubrange(start..<end, with: new)
        let delta = new.count - (end - start)
        if delta != 0, d + 1 < headerRows.count { for i in (d + 1)..<headerRows.count { headerRows[i] += delta } }
        table.beginUpdates()
        table.removeRows(at: IndexSet(integersIn: start..<end), withAnimation: [])
        table.insertRows(at: IndexSet(integersIn: start..<(start + new.count)), withAnimation: [])
        hoveredRow = nil
        stuck = []
        table.endUpdates()
        updateBar()
        rehover()
    }

    /// The rows of a document: its header, then its fields. Two columns when there is room: its plain fields at the
    /// left, its objects and arrays, as a tree, at the right. The last plain fields go on at the right, to make the
    /// columns alike, only when nothing there is closed (the objects show whole) or the document has no objects.
    private func lines(_ r: Item) -> [Line] {
        var out = [Line(root: r, left: Slot(item: r), right: nil, two: false)]
        let kids = r.kids()
        // A closed card nobody has opened anything in: its objects show opened out, level by level, as far as
        // they take no more rows than its plain fields beside them (there is the room for it).
        if wide, expanded[r.node.id] == nil, !isOpen(r) {
            let plain = kids.reduce(0) { $0 + (isBranch($1) ? 0 : 1) }
            func size(_ i: Item) -> Int {
                switch raw ? i.node.value : i.shape {
                case .document(let d): return d.count
                case .array(let a): return a.count
                default: return 0
                }
            }
            var level = kids.filter { isBranch($0) }
            var rows = level.count
            var out = Set<String>()
            while !level.isEmpty {
                let more = level.reduce(0) { $0 + size($1) }
                guard rows + more <= plain else { break }
                rows += more
                for i in level { out.insert(i.node.id) }
                level = level.flatMap { $0.kids().filter { isBranch($0) } }
            }
            if !out.isEmpty { expanded[r.node.id] = out }
        }
        let open = expanded[r.node.id] ?? []
        func flatten(_ items: [Item], into out: inout [Item]) {
            for i in items {
                out.append(i)
                if open.contains(i.node.id) { flatten(i.kids(), into: &out) }
            }
        }
        let branches = kids.filter { isBranch($0) }
        guard wide, kids.count > 1, branches.count < kids.count else {
            twoRoots.remove(r.node.id)
            for k in kids { k.home = .whole }
            r.split = ""
            var all: [Item] = []
            flatten(kids, into: &all)
            for i in all { out.append(Line(root: r, left: Slot(item: i), right: nil, two: false)) }
            return out
        }
        twoRoots.insert(r.node.id)
        let plain = kids.filter { !isBranch($0) }
        for k in plain { k.home = .left }
        for k in branches { k.home = .right }
        r.split = "0"
        // Every row is one line tall: a text that takes more (an open card) takes that many rows of its column, so
        // the other column goes on beside it.
        let whole = isOpen(r), one = lineHeight + rowPadding
        func slots(_ top: Item) -> [Slot] {
            var items: [Item] = []
            flatten([top], into: &items)
            guard whole else { return items.map { Slot(item: $0) } }
            var s: [Slot] = []
            for i in items {
                let span = max(1, Int(ceil((height(i) - 0.5) / one)))
                for part in 0..<span { s.append(Slot(item: i, part: part, span: span)) }
            }
            return s
        }
        var left = plain.map { (item: $0, slots: slots($0)) }, right = branches.map { (item: $0, slots: slots($0)) }
        var l = left.reduce(0) { $0 + $1.slots.count }, t = right.reduce(0) { $0 + $1.slots.count }
        var toRight: [(item: Item, slots: [Slot])] = []
        let shownWhole = right.allSatisfy { $0.slots.allSatisfy { !isBranch($0.item) || open.contains($0.item.node.id) } }
        while shownWhole, left.count > 1, let last = left.last, max(l - last.slots.count, t + last.slots.count) < max(l, t) {
            left.removeLast(); toRight.insert(last, at: 0)
            l -= last.slots.count; t += last.slots.count
        }
        if !toRight.isEmpty {
            for m in toRight { m.item.home = .right }
            r.split = "\(toRight.count)"
            right += toRight
            // On its new side a field's keys may line up elsewhere: a wrapped text is measured again there.
            if whole {
                left = left.map { ($0.item, slots($0.item)) }
                right = right.map { ($0.item, slots($0.item)) }
            }
        }
        let a = left.flatMap(\.slots), b = right.flatMap(\.slots)
        for i in 0..<max(a.count, b.count) {
            out.append(Line(root: r, left: i < a.count ? a[i] : nil, right: i < b.count ? b[i] : nil, two: true))
        }
        return out
    }

    /// What the rows' look depends on: the fonts, compact and raw values.
    private var revision: String {
        CodeFont.model.tableRevision + "|" + CodeFont.model.codeRevision + "|\(TablePrefs.value.mongoTreeCompact)|\(TablePrefs.value.mongoCardsRaw)"
    }

    private func applyFont() {
        fontRevision = revision
        compact = TablePrefs.value.mongoTreeCompact
        raw = TablePrefs.value.mongoCardsRaw
        regularFont = CodeFont.ns(.code, compact ? -1.5 : 0, weight: .regular)
        mediumFont = CodeFont.ns(.code, compact ? -1.5 : 0, weight: .medium)
        sideFont = .systemFont(ofSize: compact ? 9.5 : 11)
        lineHeight = ceil(GridMetrics.lineHeight(font()))
        rowPadding = compact ? 6 : 11
        table.rowHeight = lineHeight + rowPadding
        cardGap = compact ? 8 : 14
        indent = compact ? 13 : 18
        charWidth = max(1, ("0" as NSString).size(withAttributes: [.font: font()]).width)
        table.enumerateAvailableRowViews { v, _ in v.needsDisplay = true }
    }

    private(set) var lineHeight: CGFloat = 16
    private(set) var rowPadding: CGFloat = 8
    private var charWidth: CGFloat = 7

    func isOpen(_ root: Item) -> Bool { openDocs.contains(root.node.id) }

    /// Whether opening a document's card would show more: it has an object or array with something inside, or a
    /// text of several lines or longer than its line.
    func canOpen(_ root: Item) -> Bool {
        let room = (wide ? cardsWidth / 2 : cardsWidth) - 160
        let open = expanded[root.node.id] ?? []
        /// Something under it is still closed.
        func closed(_ i: Item) -> Bool { !open.contains(i.node.id) || i.kids().contains { isBranch($0) && closed($0) } }
        return root.kids().contains {
            if isBranch($0) { return closed($0) }
            guard case .string(let t) = $0.node.value else { return false }
            return t.contains(where: \.isNewline) || CGFloat(t.utf16.count) * charWidth * 1.05 > room
        }
    }
    func isExpanded(_ item: Item) -> Bool { expanded[item.root.node.id]?.contains(item.node.id) ?? false }

    /// The side of its card an item is in.
    func side(_ item: Item) -> CardSide {
        guard item.parent != nil, twoRoots.contains(item.root.node.id) else { return .whole }
        var top = item
        while let p = top.parent, p.parent != nil { top = p }
        return top.home
    }

    /// Where a side of the cards is, across.
    private func area(_ side: CardSide) -> (x: CGFloat, width: CGFloat) {
        let pad = Self.cardInset + Self.cardPadding
        let w = max(0, cardsWidth - 2 * pad), half = floor(w / 2)
        switch side {
        case .whole: return (pad, w)
        case .left: return (pad, max(0, half - Self.columnGap / 2))
        case .right: return (pad + half + Self.columnGap / 2, max(0, w - half - Self.columnGap / 2))
        }
    }

    /// Where an item's cell is, across: its side of the card, a step further in for each level inside a field.
    func cellFrame(_ item: Item) -> (x: CGFloat, width: CGFloat) {
        let a = area(side(item))
        let d = CGFloat(max(0, item.depth - 1)) * indent
        return (a.x + d, max(0, a.width - d))
    }

    /// The item at a point of the table: nil where a column has ended, or outside the rows.
    func item(at p: NSPoint) -> Item? {
        let r = table.row(at: p)
        guard rows.indices.contains(r) else { return nil }
        let line = rows[r]
        guard line.two else { return line.left?.item }
        return p.x < area(.right).x - Self.columnGap / 2 ? line.left?.item : line.right?.item
    }

    /// The rows' font: the Code font, a point and a half smaller when compact.
    private func font(_ weight: NSFont.Weight = .regular) -> NSFont {
        switch weight {
        case .regular: return regularFont
        case .medium: return mediumFont
        default: return CodeFont.ns(.code, compact ? -1.5 : 0, weight: weight)
        }
    }
    /// Made once for the fonts chosen (`applyFont`): every row asks for them.
    private var regularFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var mediumFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    private var sideFont = NSFont.systemFont(ofSize: 11)

    /// Where the values of the children of `parent` start: past its longest key (up to a limit, so one long key does
    /// not push every value away). A document in two columns has one for each.
    private func keyColumn(_ parent: Item, _ side: CardSide) -> CGFloat {
        let key = fontRevision + "|" + side.rawValue + "|" + parent.split
        if let w = parent.keyColumns[key] { return w }
        var kids = parent.kids()
        if parent.parent == nil, side != .whole { kids = kids.filter { $0.home == side } }
        let f = font(.medium)
        var w: CGFloat = 0
        for k in kids.prefix(400) { w = max(w, ceil((k.node.key as NSString).size(withAttributes: [.font: f]).width)) }
        let width = min(w, compact ? 220 : 260) + (compact ? 14 : 18)
        parent.keyColumns[key] = width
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
        case .bool(let b): return (b ? "true" : "false", "", b ? .systemGreen : .systemRed)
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

    /// The width of an item's text: its cell's less the chevron's room and the label's margins.
    private func textWidth(_ item: Item) -> CGFloat {
        max(80, cellFrame(item).width - Self.slot - CardCell.textMargins)
    }

    /// An item's height: one line, but for a text of an open document that takes more (its own lines, or wrapped).
    private func height(_ item: Item) -> CGFloat {
        let n = item.node, one = lineHeight + rowPadding
        guard !n.steps.isEmpty, case .string(let t) = n.value, isOpen(item.root), !isBranch(item) else { return one }
        let w = textWidth(item)
        let column = item.parent.map { keyColumn($0, side(item)) } ?? 120
        // Plainly shorter than the line: not measured.
        if !t.contains(where: \.isNewline), column + CGFloat(t.utf16.count + 2) * charWidth * 1.05 < w { return one }
        let key = fontRevision + "|\(Int(w))|\(Int(column))"
        if let h = item.height, h.key == key { return h.value }
        sizer.attributedStringValue = content(item, open: false).text
        let h = max(lineHeight, ceil(sizer.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 1_000_000)).height)) + rowPadding
        item.height = (key, h)
        return h
    }

    /// The ids of every object and array with something inside, under `item`.
    private func branches(under item: Item, into out: inout Set<String>) {
        for k in item.kids() where isBranch(k) {
            out.insert(k.node.id)
            branches(under: k, into: &out)
        }
    }

    /// Opens a document's card (everything inside its fields, its texts whole) or closes it (one line a field).
    func setOpen(_ root: Item, _ open: Bool) {
        guard root.parent == nil, isOpen(root) != open else { return }
        let id = root.node.id
        if open {
            openDocs.insert(id)
            var all = Set<String>()
            branches(under: root, into: &all)
            expanded[id] = all
        } else {
            openDocs.remove(id)
            expanded[id] = nil
        }
        rebuild(root)
        // Closed from further down (the floating buttons): its header comes into sight.
        if !open, headerRows.indices.contains(root.node.docIndex) {
            let r = table.rect(ofRow: headerRows[root.node.docIndex])
            if r.minY < table.visibleRect.minY { table.scroll(NSPoint(x: 0, y: r.minY)) }
        }
        noteFold()
    }

    /// Opens or closes an object or array; with ⌥, everything under it too.
    func toggle(_ item: Item) {
        guard item.parent != nil, isBranch(item) else { return }
        let deep = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        setExpanded(item, !isExpanded(item), deep: deep)
    }

    private func setExpanded(_ item: Item, _ on: Bool, deep: Bool = false) {
        let rid = item.root.node.id
        var set = expanded[rid] ?? []
        var under = Set<String>()
        if deep { branches(under: item, into: &under) }
        if on { set.insert(item.node.id); set.formUnion(under) } else { set.remove(item.node.id); set.subtract(under) }
        expanded[rid] = set
        rebuild(item.root)
    }

    // MARK: rows drawn and rows with a cell

    /// Whether a row has its cell (a `LineCell`, with its labels and buttons) or is drawn by its row view
    /// (`DocCardRowView.parts`). A row with views cost about five times a drawn one to bring in (its views, their
    /// layers, their layout: measured by `--cards-demo - bench`), and nearly every row is only looked at. A row has
    /// its cell while something in it can be used: the pointer is over it (its text can be selected, its chevron
    /// clicked, its tooltip and its date's card show), it is the header of an open card or of the card the pointer
    /// is over (the buttons), or some of its text is selected.
    private func wantsLive(_ row: Int) -> Bool {
        guard rows.indices.contains(row) else { return false }
        if row == hoveredRow { return true }
        let l = rows[row]
        if l.header, isOpen(l.root) || hoveredDoc == l.root.node.docIndex { return true }
        return holdsFocus(row)
    }

    /// The row's cell has the keyboard (a text selected in it).
    private func holdsFocus(_ row: Int) -> Bool {
        guard let cell = cell(row), let first = table.window?.firstResponder as? NSView else { return false }
        return first.isDescendant(of: cell)
    }

    /// The cell of a row that has one (`wantsLive`).
    func cell(_ row: Int) -> LineCell? { (table.rowView(atRow: row, makeIfNecessary: false) as? DocCardRowView)?.cell }

    /// Cells taken from rows that no longer need one, to use again.
    private var spare: [LineCell] = []

    /// Gives a row view its cell, over all of it (the table knows nothing of these cells: it asks for none), or
    /// takes it away and has the row view draw the row.
    private func setLive(_ v: DocCardRowView, row: Int, _ want: Bool) {
        guard rows.indices.contains(row) else { return }
        guard want else {
            if let cell = v.cell {
                cell.a.retire(); cell.b?.retire()
                cell.removeFromSuperview()
                v.cell = nil
                if spare.count < 40 { spare.append(cell) }
            }
            v.parts = parts(row)
            return
        }
        let cell = v.cell ?? spare.popLast() ?? {
            let c = LineCell()
            c.build(controller: self)
            return c
        }()
        if cell.superview !== v {
            cell.frame = v.bounds
            cell.autoresizingMask = [.width, .height]
            v.addSubview(cell)
            v.cell = cell
        }
        let line = rows[row]
        cell.header = line.header
        fill(cell.a, line.left?.item)
        if let right = line.right?.item { fill(cell.right(), right) } else if let b = cell.b { fill(b, nil) }
        cell.slots = (line.left, line.right)
        cell.place()
        v.parts = []
    }

    /// Gives these rows their cell, or takes it away, as `wantsLive` says now.
    private func refreshLive(_ list: [Int]) {
        for r in Set(list) where rows.indices.contains(r) {
            guard let v = table.rowView(atRow: r, makeIfNecessary: false) as? DocCardRowView else { continue }
            let want = wantsLive(r)
            if want != (v.cell != nil) { setLive(v, row: r, want) }
        }
    }

    /// What a row view draws of a row: each of its items as its cell would show it.
    private func parts(_ row: Int) -> [DocCardRowView.Part] {
        let line = rows[row]
        var out: [DocCardRowView.Part] = []
        for slot in [line.left, line.right] {
            guard let slot else { continue }
            let item = slot.item, n = item.node, isRoot = n.steps.isEmpty
            let open = isRoot ? isOpen(item) : isExpanded(item)
            let c = content(item, open: open)
            let f = cellFrame(item)
            let branch = isRoot ? canOpen(item) || open : isBranch(item)
            out.append(DocCardRowView.Part(id: n.id, x: f.x, width: f.width, header: line.header, part: slot.part, span: slot.span, text: c.text,
                                           mark: c.mark, inset: rowPadding / 2, chevron: branch ? (open, isRoot) : nil, side: isRoot ? c.side : "",
                                           sideFont: sideFont, line: lineHeight, one: lineHeight + rowPadding))
        }
        return out
    }

    /// The pointer is over `row` (-1: over none): the row has its cell, and its document's buttons show.
    func hover(row: Int) {
        let r: Int? = rows.indices.contains(row) ? row : nil
        let doc = r.map { rows[$0].root.node.docIndex }
        guard r != hoveredRow || doc != hoveredDoc else { return }
        let oldRow = hoveredRow, old = hoveredDoc
        hoveredRow = r
        hoveredDoc = doc
        var list = [oldRow, r].compactMap { $0 } + Array(stuck)
        for d in [old, doc] { if let d, headerRows.indices.contains(d) { list.append(headerRows[d]) } }
        refreshLive(list)
        stuck = Set(list.filter { $0 != hoveredRow && holdsFocus($0) })
        guard old != doc else { return }
        for d in [old, doc] {
            guard let d, headerRows.indices.contains(d) else { continue }
            cell(headerRows[d])?.a.setHover(d == doc)
        }
    }

    /// Off for the demo's pictures and timings, which must not depend on where the pointer happens to be.
    static var followsPointer = true

    /// The row under the pointer now (the rows were made again, or scrolled under it).
    private func rehover() {
        guard Self.followsPointer, let w = table.window else { return }
        let p = table.convert(w.mouseLocationOutsideOfEventStream, from: nil)
        guard table.visibleRect.contains(p) else { return }
        let r = table.row(at: p)
        // The pointer's document stays the hovered one (its buttons) until the pointer says otherwise.
        if rows.indices.contains(r), rows[r].root.node.docIndex == hoveredDoc { hover(row: r) }
    }

    /// Scrolled: the floating buttons, and the row under the pointer is another one. While it scrolls no row has
    /// the pointer's cell (rows going by are only drawn); the one it stops on gets it.
    @objc func scrolled() {
        updateBar()
        if let r = hoveredRow {
            hoveredRow = nil
            refreshLive([r])
        }
        guard !rehoverPending else { return }
        rehoverPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                self?.rehoverPending = false
                self?.rehover()
            }
        }
    }

    /// The chevron of the item at a point of the table, when the row there is drawn (no button to take the click).
    func chevronItem(at p: NSPoint) -> Item? {
        guard let item = item(at: p), cell(table.row(at: p)) == nil else { return nil }
        let isRoot = item.parent == nil
        guard isRoot ? canOpen(item) || isOpen(item) : isBranch(item) else { return nil }
        let x = cellFrame(item).x
        return p.x >= x && p.x < x + Self.slot ? item : nil
    }

    /// The buttons of the open document at the top of the view stay in sight: once its header's own would scroll
    /// above their place under the view's top, the same buttons float there (over the header's, so nothing jumps).
    @objc func updateBar() {
        guard let bar else { return }
        var doc: Int?
        let visible = table.visibleRect
        let r = table.row(at: NSPoint(x: 4, y: visible.minY + 2))
        if rows.indices.contains(r), isOpen(rows[r].root) {
            let d = rows[r].root.node.docIndex
            if headerRows.indices.contains(d) {
                let one = lineHeight + rowPadding
                let own = table.rect(ofRow: headerRows[d]).minY + cardGap + (one - bar.size.height) / 2
                if own - visible.minY <= Self.barTop { doc = d }
            }
        }
        if let doc {
            bar.buttons.set(doc: doc, open: true)
            placeBar()
            if bar.glass.superview == nil { scroll.addSubview(bar.glass) }
        } else if bar.glass.superview != nil {
            bar.glass.removeFromSuperview()
        }
    }

    var selectedNode: DocNode? { selectedItem?.node }

    /// Selects an item (nil: nothing): its cell shows it.
    func select(_ item: Item?) {
        guard item?.node.id != selectedID || item !== selectedItem else { return }
        selectedItem = item
        selectedID = item?.node.id
        table.enumerateAvailableRowViews { v, _ in
            guard let v = v as? DocCardRowView else { return }
            v.selectedID = self.selectedID
            v.cell?.showSelection(self.selectedID)
        }
    }

    /// The row an item is in.
    func row(of item: Item) -> Int? { rows.firstIndex { $0.left?.item === item || $0.right?.item === item } }

    /// The selection a row up or down, staying in its column.
    func move(_ by: Int) {
        guard let item = selectedItem, let r = row(of: item) else {
            if let first = rows.first?.left?.item { select(first); table.scrollRowToVisible(0) }
            return
        }
        let right = rows[r].right?.item === item
        var i = r + by
        while rows.indices.contains(i) {
            let l = rows[i]
            // Past the other rows of a text that takes many.
            if let next = (right && l.two ? l.right : l.left)?.item, next !== item {
                select(next)
                table.scrollRowToVisible(i)
                return
            }
            i += by
        }
    }

    /// → opens the selected object or array (a document: its card), ← closes it, or goes to what holds it.
    func arrow(open: Bool) {
        guard let item = selectedItem else { return }
        if item.parent == nil { setOpen(item, open); return }
        if isBranch(item), isExpanded(item) != open { setExpanded(item, open); return }
        if !open, let p = item.parent {
            select(p)
            if let r = row(of: p) { table.scrollRowToVisible(r) }
        }
    }

    /// Opens every document and everything inside it.
    func expandAll() { setAll(open: true) }

    /// Closes every document: each shows its fields, one line each.
    func collapseAll() { setAll(open: false) }

    private func setAll(open: Bool) {
        openDocs = open ? Set(roots.map(\.node.id)) : []
        expanded = [:]
        if open {
            for r in roots {
                var all = Set<String>()
                branches(under: r, into: &all)
                expanded[r.node.id] = all
            }
        }
        rebuild()
        noteFold()
    }

    /// See `DocumentTreeActions.reveal`.
    func reveal(doc: Int, steps: [MongoStep]) -> Bool {
        guard roots.indices.contains(doc) else { return false }
        var item = roots[doc]
        var open = expanded[item.node.id] ?? []
        for n in 0..<steps.count {
            let want = Array(steps.prefix(n + 1))
            guard let next = item.kids().first(where: { $0.node.steps == want }) else { break }
            if item.parent != nil { open.insert(item.node.id) }
            item = next
        }
        expanded[roots[doc].node.id] = open
        rebuild(roots[doc])
        guard let row = row(of: item) else { return false }
        select(item)
        table.scrollRowToVisible(row)
        table.window?.makeFirstResponder(table)
        return true
    }

    /// Whether node `n` shows something staged: its value is changed (or inside one that is).
    func isMarked(_ n: DocNode) -> Bool { !n.steps.isEmpty && marks.isChanged(n.docIndex, n.steps) }

    // MARK: data source and delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if let v = tableView.makeView(withIdentifier: DocCardRowView.reuseID, owner: self) as? DocCardRowView { return v }
        let v = DocCardRowView()
        v.identifier = DocCardRowView.reuseID
        return v
    }

    /// A document's header is taller by the gap that separates its card from the one above; a line is as tall as
    /// the taller of its two sides.
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return table.rowHeight }
        let l = rows[row]
        if l.header { return lineHeight + rowPadding + cardGap }
        if l.two { return lineHeight + rowPadding }
        return max(l.left.map { height($0.item) } ?? 0, lineHeight + rowPadding)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        guard let v = rowView as? DocCardRowView, rows.indices.contains(row) else { return }
        // Where the row is in its document's card: the first row, the last one, or in between.
        v.top = rows[row].header
        v.bottom = row + 1 >= rows.count || rows[row + 1].header
        v.gap = cardGap
        v.deleted = marks.deleted.contains(rows[row].root.node.docIndex)
        v.radius = compact ? 8 : 11
        v.selectedID = selectedID
        setLive(v, row: row, wantsLive(row))
        v.needsDisplay = true
    }

    /// A row view going back to be used again leaves its cell.
    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        guard let v = rowView as? DocCardRowView, let cell = v.cell else { return }
        cell.a.retire(); cell.b?.retire()
        cell.removeFromSuperview()
        v.cell = nil
        if spare.count < 40 { spare.append(cell) }
    }

    /// The table has no cells of its own: a row is drawn by its row view, or has a cell put over it (`setLive`).
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }

    private func fill(_ cell: CardCell, _ item: Item?) {
        cell.item = item
        cell.isHidden = item == nil
        guard let item else { return }
        let n = item.node, isRoot = n.steps.isEmpty
        let open = isRoot ? isOpen(item) : isExpanded(item)
        let c = content(item, open: open)
        cell.label.toolTip = c.tip
        // A date, or a text that is one, shows its card when the pointer rests on it (`DateHintPanel`).
        switch n.value {
        case .datetime(let ms) where !isRoot: cell.date = DateHint.Moment(ms: ms, zoned: true)
        case .string(let t) where !isRoot && !raw: cell.date = DateHint.parse(t)
        default: cell.date = nil
        }
        cell.label.attributedStringValue = c.text
        cell.sideTip = c.sideTip
        cell.show(doc: isRoot ? n.docIndex : nil, open: open, branch: isRoot ? canOpen(item) || open : isBranch(item), side: c.side,
                  hover: isRoot && hoveredDoc == n.docIndex, sideFont: sideFont,
                  inset: rowPadding / 2, mark: c.mark, selected: n.id == selectedID)
    }

    /// What a row says: its text, its tooltip, what its right end says (a document's row) and that one's tooltip,
    /// and the fill of a staged change. `open`: the object or array is open (its preview is left out).
    private func content(_ item: Item, open: Bool) -> (text: NSAttributedString, tip: String?, side: String, sideTip: String?, mark: NSColor?) {
        let n = item.node
        let deleted = marks.deleted.contains(n.docIndex)
        var background: NSColor? = nil
        var tip: String? = nil, sideTip: String? = nil
        let regular = regularFont, medium = mediumFont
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
            let column = item.parent.map { keyColumn($0, self.side(item)) } ?? 120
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
            // A text that reads as a document shows as what it holds, with its kind before.
            let read = !raw && item.parsed != nil && isBranch(item)
            let shown = read ? item.shaped : n
            if read, let kind = item.parsed?.kind { add(kind + "  ", .tertiaryLabelColor, regular, row) }
            switch shown.value {
            case .document, .array:
                add(shown.typeLabel, .secondaryLabelColor, regular, row)
                if !open { add("   " + shown.summary, .tertiaryLabelColor, regular, row) }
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
                // A text that is a date says how long ago (or in how long) like a date does.
                if !raw, let m = DateHint.parse(text) {
                    add("   " + Self.dateText(m.ms).ago, .tertiaryLabelColor, regular, row)
                }
            case .datetime:
                write(n.value, max: 300, row)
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

    // MARK: actions

    /// Double-click or Return: a plain field opens its value editor, anything else the whole document.
    func primaryAction() { open(selectedItem) }

    func open(_ item: Item?) {
        // Inside a text read as a document: the text is what can be edited.
        guard let n = item?.host.node, let tree else { return }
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
        // Inside a text read as a document, the menu is the text field's; Copy Value copies what was clicked.
        let picked = menuItem ?? selectedItem
        guard let n = picked?.host.node, let tree, docs.indices.contains(n.docIndex) else { return }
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
            let v = picked?.node.value ?? n.value, p = n.steps.dotted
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

/// Return opens the selected item like a double-click; the arrows move the selection and open or close it; ⌘C copies
/// its value (the document on a header); ⌘V pastes documents. A right-click selects what is under the pointer first.
final class DocumentCardsTableView: NSTableView {
    weak var controller: DocumentCardsController?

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

    /// A click beside the text: the item there is selected (the table has no selection of its own: a row can hold
    /// two items).
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let c = controller else { return }
        let p = convert(event.locationInWindow, from: nil)
        if let item = c.chevronItem(at: p) {
            if item.parent == nil { c.setOpen(item, !c.isOpen(item)) } else { c.toggle(item) }
            return
        }
        c.select(c.item(at: p))
        if event.clickCount == 2 { c.primaryAction() }
    }

    /// The rows' text can be selected at the first click (a table lets a text field in only on a selected row).
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        responder is CardLabel || responder is NSButton || super.validateProposedFirstResponder(responder, for: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard mods.isEmpty, let c = controller else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 36, 76: if c.selectedItem != nil { c.primaryAction() }
        case 126: c.move(-1)
        case 125: c.move(1)
        case 123: c.arrow(open: false)
        case 124: c.arrow(open: true)
        default: super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { controller?.copySelection() }
    @objc func paste(_ sender: Any?) { controller?.paste() }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let c = controller else { return super.menu(for: event) }
        let p = convert(event.locationInWindow, from: nil)
        let r = row(at: p)
        // Where a column has ended: the document's own menu.
        let item = c.item(at: p) ?? (c.rows.indices.contains(r) ? c.rows[r].root : nil)
        if let item { c.select(item) }
        c.menuItem = item
        return super.menu(for: event)
    }
}

/// An item's text: it can be selected by dragging; a click selects the item, a double click opens it, and the
/// context menu is the item's.
final class CardLabel: NSTextField, NSTextViewDelegate {
    weak var controller: DocumentCardsController?
    private var item: DocumentCardsController.Item? { (superview as? CardCell)?.item }

    override func mouseDown(with event: NSEvent) {
        controller?.select(item)
        if event.clickCount == 2, item != nil { controller?.open(item); return }
        super.mouseDown(with: event)
    }

    private var rowMenu: NSMenu? {
        guard let c = controller, let item else { return nil }
        c.select(item)
        c.menuItem = item
        guard let menu = c.table.menu else { return nil }
        c.menuNeedsUpdate(menu)
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? { rowMenu ?? super.menu(for: event) }

    /// The plain pointer, not the text one: the lines are things to click first, text to select second.
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    /// While some of the text is selected (the field editor is in): the item's menu, with Copy for the selection first.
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

/// The buttons of a document on a pill of glass: in its header, and floating at the top of the view while the header
/// of an open card is scrolled away (`DocumentCardsController.updateBar`). Placed by frames, and put in and taken
/// out of its superview rather than hidden.
@MainActor
final class ButtonPill {
    let glass = NSGlassEffectView()
    let buttons: CardButtons
    private let inside = NSView()

    init(controller: DocumentCardsController) {
        buttons = CardButtons(controller: controller)
        inside.addSubview(buttons.stack)
        glass.contentView = inside
    }

    /// The buttons' size: asked at every scroll step and every layout, worked out when what they say changes.
    private var fitted: (state: String, size: NSSize)?
    private var fit: NSSize {
        if let fitted, fitted.state == buttons.state { return fitted.size }
        let f = buttons.stack.fittingSize
        let size = NSSize(width: ceil(f.width), height: ceil(f.height))
        fitted = (buttons.state, size)
        return size
    }
    var size: NSSize { let f = fit; return NSSize(width: f.width + 28, height: f.height + 6) }

    func place(_ origin: NSPoint) {
        let f = fit, s = NSSize(width: f.width + 28, height: f.height + 6)
        let r = NSRect(origin: origin, size: s)
        if glass.frame != r { glass.frame = r }
        glass.cornerRadius = s.height / 2
        inside.frame = NSRect(origin: .zero, size: s)
        buttons.stack.frame = NSRect(x: 14, y: 3, width: f.width, height: f.height)
    }
}

/// The buttons of a document: open or close its card, edit, copy, delete.
@MainActor
final class CardButtons {
    let stack = NSStackView()
    private let fold: NSButton, all: [NSButton]

    static func button(_ symbol: String, _ title: String, _ tip: String, target: AnyObject?, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        b.isBordered = false
        b.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        b.imageHugsTitle = true
        b.contentTintColor = .labelColor
        b.font = .systemFont(ofSize: 11, weight: .medium)
        b.toolTip = tip
        b.setAccessibilityLabel(tip)
        b.symbolConfiguration = .init(pointSize: 10.5, weight: .medium)
        return b
    }

    init(controller: DocumentCardsController) {
        fold = Self.button("chevron.down", L("Open"), L("Open or Close All of This Document"), target: controller, #selector(DocumentCardsController.toggleDocument(_:)))
        let e = Self.button("pencil", L("Edit"), L("Edit Document…"), target: controller, #selector(DocumentCardsController.editDocument(_:)))
        let c = Self.button("doc.on.doc", L("Copy"), L("Copy Document"), target: controller, #selector(DocumentCardsController.copyDocument(_:)))
        let d = Self.button("trash", L("Delete"), L("Delete Document"), target: controller, #selector(DocumentCardsController.deleteDocument(_:)))
        all = [fold, e, c, d]
        stack.orientation = .horizontal
        stack.spacing = 16
        stack.setViews(all, in: .center)
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    /// `canOpen`: there is something to open (or it is open): without it the first button is left out.
    func set(doc: Int, open: Bool, canOpen: Bool = true) {
        if all[0].tag != doc { for b in all { b.tag = doc } }
        let new = "\(open)|\(canOpen)"
        guard new != state else { return }
        state = new
        if fold.isHidden == canOpen { fold.isHidden = !canOpen }
        fold.title = open ? L("Close") : L("Open")
        fold.image = NSImage(systemSymbolName: open ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
    }
    /// What the buttons say now (their size depends on it).
    private(set) var state = ""
}

/// A row of the table: the cell of what is at its left (or all across) and the one of what is at its right, each
/// where the controller says (`DocumentCardsController.cellFrame`).
final class LineCell: NSView {
    let a = CardCell()
    /// Made when a row first has something at its right.
    private(set) var b: CardCell?
    private weak var controller: DocumentCardsController?
    var header = false
    var slots: (DocumentCardsController.Slot?, DocumentCardsController.Slot?) = (nil, nil)

    func build(controller: DocumentCardsController) {
        self.controller = controller
        clipsToBounds = true
        a.build(controller: controller)
        addSubview(a)
    }

    func right() -> CardCell {
        if let b { return b }
        let c = CardCell()
        if let controller { c.build(controller: controller) }
        addSubview(c)
        b = c
        return c
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }

    override var isFlipped: Bool { true }

    func place() {
        guard let controller else { return }
        let one = controller.lineHeight + controller.rowPadding
        for (c, slot) in [(a, slots.0), (b, slots.1)] {
            guard let c, let item = c.item else { continue }
            let f = controller.cellFrame(item)
            var r = NSRect(x: f.x, y: 0, width: f.width, height: bounds.height)
            if header {
                // The gap above a card is at the top of its header's row.
                r.origin.y = controller.cardGap
                r.size.height = max(0, bounds.height - controller.cardGap)
            } else if let slot, slot.span > 1 {
                // One of the rows of a text that takes many: the whole text, moved up to the part this row shows.
                r.origin.y = -CGFloat(slot.part) * one
                r.size.height = CGFloat(slot.span) * one
            }
            if c.frame != r { c.frame = r }
        }
    }

    func showSelection(_ id: String?) {
        for c in [a, b] { c?.selected = c?.item != nil && c?.item?.node.id == id }
    }
}

/// An item of a card: its text, with a chevron at the left when it can be opened (an object or array; on a
/// document's header it opens the card). A header also has, at the right, when the document was made and, in the
/// middle, its buttons: while the pointer is over the card, and always on an open one.
final class CardCell: NSView {
    let label = CardLabel(labelWithString: "")
    var item: DocumentCardsController.Item?
    private weak var controller: DocumentCardsController?
    private let type = NSTextField(labelWithString: "")
    /// Made when first needed: most cells are plain fields, with neither.
    private var pill: ButtonPill?
    private var chevron: NSButton?
    private var chevronSize = NSSize.zero
    /// The room above the text, and the size of what the right end says (a header).
    private var inset: CGFloat = 4
    private var sideSize = NSSize.zero
    private var doc: Int?, isOpen = false, canOpen = true
    var sideTip: String? { didSet { type.toolTip = sideTip } }
    /// The date this line is, when it is one.
    var date: DateHint.Moment?
    private var dateHover: DateHover?
    /// The cell leaves its row: a date's card waiting to show, or shown, for it goes.
    func retire() { dateHover?.retire() }
    /// The fill of a staged change, and whether it is the selected item.
    private var mark: NSColor? { didSet { needsDisplay = true } }
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }

    /// What the label leaves free at its sides, besides the chevron's room.
    static let textMargins: CGFloat = 14

    /// A header's buttons: while the pointer is over its card, and always on an open one.
    func setHover(_ on: Bool) {
        guard let doc, on || isOpen, let controller else { pill?.glass.removeFromSuperview(); return }
        let p = pill ?? ButtonPill(controller: controller)
        pill = p
        p.buttons.set(doc: doc, open: isOpen, canOpen: canOpen || isOpen)
        if p.glass.superview == nil { addSubview(p.glass) }
        placePill()
    }

    /// In the middle of the header.
    private func placePill() {
        guard let p = pill, p.glass.superview != nil else { return }
        let s = p.size
        p.place(NSPoint(x: floor((bounds.width - s.width) / 2), y: floor((bounds.height - s.height) / 2)))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { layoutParts() }
    }

    override var isFlipped: Bool { true }

    /// Everything inside is placed by frames: with constraints, laying out the rows that scroll in took half of a
    /// scroll step's time (measured by `--cards-demo - bench`).
    private func layoutParts() {
        let says = !type.isHidden
        let g = Self.geometry(size: bounds.size, inset: inset, side: says ? (sideSize, type.firstBaselineOffsetFromTop) : nil,
                              labelBaseline: says ? label.firstBaselineOffsetFromTop : 0, line: controller?.lineHeight ?? chevronSize.height,
                              chevronHeight: chevronSize.height)
        if says, type.frame != g.side { type.frame = g.side }
        if label.frame != g.label { label.frame = g.label }
        if let chevron, !chevron.isHidden, chevron.frame != g.chevron { chevron.frame = g.chevron }
        placePill()
    }

    /// Where a cell's parts are, from its top left: also where a row view draws them when the row has no cell
    /// (`DocCardRowView.parts`). The text takes the cell from the chevron's room to the right margin (the width its
    /// height was measured for, `DocumentCardsController.textWidth`), under the inset; a header's right end says
    /// when the document was made, on the text's first baseline; the chevron is beside the first line.
    static func geometry(size: NSSize, inset: CGFloat, side: (size: NSSize, baseline: CGFloat)?, labelBaseline: CGFloat, line: CGFloat,
                         chevronHeight: CGFloat) -> (label: NSRect, side: NSRect, chevron: NSRect) {
        // A label's frame is two points wider at each side than its text.
        let x = DocumentCardsController.slot
        var right = size.width - (textMargins - 2) + 2
        var sideRect = NSRect.zero
        if let side {
            let tx = size.width - side.size.width
            sideRect = NSRect(x: tx, y: inset + labelBaseline - side.baseline, width: side.size.width, height: side.size.height)
            right = min(right, tx - 6)
        }
        let label = NSRect(x: x, y: inset, width: max(0, right - x), height: max(0, size.height - inset))
        let chevron = NSRect(x: 0, y: inset + floor((line - chevronHeight) / 2), width: DocumentCardsController.slot, height: chevronHeight)
        return (label, sideRect, chevron)
    }

    static func configure(_ label: NSTextField) {
        label.isSelectable = true
        label.allowsEditingTextAttributes = true
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        label.cell?.truncatesLastVisibleLine = true
        label.maximumNumberOfLines = 0
    }

    /// The fields a row view draws its texts with: made like a cell's own, so a row looks the same drawn or with
    /// its cell.
    static let drawLabel: NSTextField = {
        let l = CardLabel(labelWithString: "")
        configure(l)
        return l
    }()
    static let drawSide: NSTextField = {
        let t = NSTextField(labelWithString: "")
        t.alignment = .right
        t.textColor = .tertiaryLabelColor
        return t
    }()
    /// The chevron's height, as its button's.
    static let chevronHeight: CGFloat = {
        let b = CardButtons.button("chevron.right", "", "", target: nil, #selector(NSResponder.doCommand(by:)))
        b.symbolConfiguration = .init(pointSize: 9.5, weight: .semibold)
        return ceil(b.cell?.cellSize.height ?? 14)
    }()
    private static var chevronImages: [String: NSImage] = [:]
    /// The chevron as a row view draws it: `strong` on a header.
    static func chevronImage(open: Bool, strong: Bool) -> NSImage? {
        let key = "\(open)\(strong)"
        if let i = chevronImages[key] { return i }
        let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
            .applying(.init(paletteColors: [strong ? .labelColor : .secondaryLabelColor]))
        guard let i = (open ? chevronDown : chevronRight)?.withSymbolConfiguration(config) else { return nil }
        chevronImages[key] = i
        return i
    }

    func build(controller: DocumentCardsController) {
        self.controller = controller
        wantsLayer = true
        label.controller = controller
        Self.configure(label)
        dateHover = DateHover(view: label) { [weak self] in self?.date }
        addSubview(label)
        type.alignment = .right
        type.textColor = .tertiaryLabelColor
        type.isHidden = true
        addSubview(type)
    }

    private func makeChevron() -> NSButton {
        let v = CardButtons.button("chevron.right", "", "", target: self, #selector(chevronClicked))
        v.toolTip = nil
        v.symbolConfiguration = .init(pointSize: 9.5, weight: .semibold)
        v.image = Self.chevronRight
        chevronSize = NSSize(width: DocumentCardsController.slot, height: Self.chevronHeight)
        addSubview(v)
        chevron = v
        return v
    }

    static let chevronRight = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
    static let chevronDown = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)

    @objc private func chevronClicked() {
        guard let item, let controller else { return }
        if item.parent == nil { controller.setOpen(item, !controller.isOpen(item)) } else { controller.toggle(item) }
    }

    /// `doc`: the document's index on a header, nil on a field. `open`: the card is open, or the object or array.
    /// `branch`: it can be opened. `side`: what the right end says.
    func show(doc: Int?, open: Bool, branch: Bool, side text: String, hover: Bool, sideFont: NSFont, inset: CGFloat, mark: NSColor?, selected: Bool) {
        self.inset = inset
        self.doc = doc
        isOpen = doc != nil && open
        canOpen = branch
        // A field has nothing at its ends: its text is as wide as its height was measured for.
        let says = doc != nil && !text.isEmpty
        if type.isHidden == says { type.isHidden = !says }
        if says, type.stringValue != text || type.font != sideFont {
            type.stringValue = text
            type.font = sideFont
            let size = type.cell?.cellSize ?? .zero
            sideSize = NSSize(width: ceil(size.width), height: ceil(size.height))
        }
        if branch {
            let v = chevron ?? makeChevron()
            if v.isHidden { v.isHidden = false }
            let image = open ? Self.chevronDown : Self.chevronRight
            if v.image !== image { v.image = image }
            v.contentTintColor = doc != nil ? .labelColor : .secondaryLabelColor
        } else if let chevron, !chevron.isHidden {
            chevron.isHidden = true
        }
        layoutParts()
        setHover(hover)
        if self.mark != mark { self.mark = mark }
        self.selected = selected
    }

    /// The fill is set here, where the colours are read in the view's own appearance (light or dark).
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let wash = selected ? NSColor.controlAccentColor.withAlphaComponent(0.13) : nil
        layer?.backgroundColor = (mark ?? wash)?.cgColor
        layer?.cornerRadius = mark == nil && !selected ? 0 : 5
        layer?.borderWidth = mark != nil && selected ? 1.5 : 0
        layer?.borderColor = NSColor.controlAccentColor.cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A row of the table as a piece of its document's card: the card is one rounded panel behind all the rows of a
/// document, drawn row by row (the first rounds its top, below the gap; the last rounds its bottom). A staged
/// deletion tints it. Each row draws once and keeps it (a layer), so scrolling draws nothing again.
final class DocCardRowView: NeutralRowView {
    static let reuseID = NSUserInterfaceItemIdentifier("DocCardRow")
    /// The row's cell, while it has one (`DocumentCardsController.wantsLive`).
    var cell: LineCell?

    /// An item of the row as the row draws it (a row with no cell: `DocumentCardsController.wantsLive`): what its
    /// `CardCell` would show, where it would.
    struct Part {
        let id: String
        let x: CGFloat, width: CGFloat
        let header: Bool
        let part: Int, span: Int
        let text: NSAttributedString
        let mark: NSColor?
        let inset: CGFloat
        let chevron: (open: Bool, strong: Bool)?
        let side: String
        let sideFont: NSFont
        let line: CGFloat, one: CGFloat
    }
    var parts: [Part] = [] {
        didSet {
            needsDisplay = true
            setAccessibilityLabel(parts.isEmpty ? nil : parts.map(\.text.string).joined(separator: ", "))
        }
    }
    var selectedID: String? {
        didSet { if selectedID != oldValue, parts.contains(where: { $0.id == selectedID || $0.id == oldValue }) { needsDisplay = true } }
    }

    private func draw(_ p: Part) {
        var r = NSRect(x: p.x, y: 0, width: p.width, height: bounds.height)
        if p.header {
            r.origin.y = gap
            r.size.height = max(0, bounds.height - gap)
        } else if p.span > 1 {
            r.origin.y = -CGFloat(p.part) * p.one
            r.size.height = CGFloat(p.span) * p.one
        }
        let selected = p.id == selectedID
        if p.mark != nil || selected {
            (p.mark ?? NSColor.controlAccentColor.withAlphaComponent(0.13)).setFill()
            NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
            if p.mark != nil, selected {
                NSColor.controlAccentColor.setStroke()
                let b = NSBezierPath(roundedRect: r.insetBy(dx: 0.75, dy: 0.75), xRadius: 4.25, yRadius: 4.25)
                b.lineWidth = 1.5
                b.stroke()
            }
        }
        // The shared label is in no window, so it keeps the appearance the app had when it was made: after a change of
        // theme (or of the Mac's own, light by day and dark by night) it drew dark mode's texts on a light card.
        if CardCell.drawLabel.appearance?.name != effectiveAppearance.name { CardCell.drawLabel.appearance = effectiveAppearance }
        // The texts are drawn as strings, where a label would put them (two points in from its frame's sides). A
        // header's right end is measured as its label is, to sit on the same baseline.
        var sided: (size: NSSize, baseline: CGFloat)?
        var baseline: CGFloat = 0
        if !p.side.isEmpty {
            let label = CardCell.drawLabel, side = CardCell.drawSide
            label.attributedStringValue = p.text
            baseline = label.firstBaselineOffsetFromTop
            side.stringValue = p.side
            side.font = p.sideFont
            let size = side.cell?.cellSize ?? .zero
            sided = (NSSize(width: ceil(size.width), height: ceil(size.height)), side.firstBaselineOffsetFromTop)
        }
        let g = CardCell.geometry(size: r.size, inset: p.inset, side: sided, labelBaseline: baseline, line: p.line, chevronHeight: CardCell.chevronHeight)
        // The text, by a label of the size the cell's would have: the same wrapping and cut as a cell's. Drawn
        // twice, because that is what a label on screen amounts to: its translucent colours (the keys, the dimmed
        // notes) come out darker than the colour drawn once, by exactly a second coat (measured on the demo's
        // pictures: 61 against 121 for the keys), and a row must look the same drawn or with its cell.
        let at = g.label.offsetBy(dx: r.minX, dy: r.minY)
        let label = CardCell.drawLabel
        if label.frame.size != at.size { label.setFrameSize(at.size) }
        label.attributedStringValue = p.text
        if let context = NSGraphicsContext.current?.cgContext {
            context.saveGState()
            context.translateBy(x: at.minX, y: at.minY)
            label.cell?.draw(withFrame: label.bounds, in: label)
            label.cell?.draw(withFrame: label.bounds, in: label)
            context.restoreGState()
        }
        if sided != nil {
            let at = g.side.offsetBy(dx: r.minX, dy: r.minY)
            NSAttributedString(string: p.side, attributes: [.font: p.sideFont, .foregroundColor: NSColor.tertiaryLabelColor])
                .draw(with: at.insetBy(dx: 2, dy: 0), options: [.usesLineFragmentOrigin])
        }
        if let c = p.chevron, let image = CardCell.chevronImage(open: c.open, strong: c.strong) {
            let box = g.chevron.offsetBy(dx: r.minX, dy: r.minY), s = image.size
            let scale = window?.backingScaleFactor ?? 2
            let at = NSRect(x: (box.midX - s.width / 2) * scale, y: (box.midY - s.height / 2) * scale, width: s.width * scale, height: s.height * scale)
            // Twice, as the text: a button's dimmed chevron shows as dark as that.
            for _ in 0..<2 {
                image.draw(in: NSRect(x: at.minX.rounded() / scale, y: at.minY.rounded() / scale, width: s.width, height: s.height),
                           from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }

    var top = false
    var bottom = false
    var gap: CGFloat = 8
    var deleted = false
    var radius: CGFloat = 8

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layerContentsRedrawPolicy = .duringViewResize
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Opaque (the view's ground under the card, as the scroll view has it): text drawn on a layer with nothing
    /// behind it comes out thinner and paler than a label's.
    override var isOpaque: Bool { true }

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
        var r = bounds.insetBy(dx: DocumentCardsController.cardInset, dy: 0)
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
        DocumentCardsController.ground.setFill()
        bounds.fill()
        let fill = DocumentCardsController.cardFill
        (deleted ? ValueColors.deletedFill.blended(withFraction: 0.5, of: fill) ?? fill : fill).setFill()
        piece.fill()
        for p in parts { draw(p) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func drawSelection(in dirtyRect: NSRect) {}
}
