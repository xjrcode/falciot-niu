import SwiftUI
import AppKit

/// The documents of a result as cards (the Cards view), on an `NSOutlineView` drawn as documents rather than as a
/// table: each document is a card (`DocCardRowView`) and each row reads `key: value` in the Code font, the value in
/// its type's colour (the JSON view's colours), a string in quotes with its line breaks as lines. An object or array
/// shows its kind and count, and a preview of what it holds only while it is closed. A document's row has, at its
/// right, buttons to copy it, edit it and open or close all of it; a field's row has its type there, dimmed. The
/// text can be selected (drag); a double click edits, as in the tree. Pinned fields are written on the document's
/// row. Compact (`TableSettings.mongoTreeCompact`, the bar's button) makes the text smaller and the rows tighter.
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
        init(_ node: DocNode) { self.node = node }
        func kids() -> [Item] {
            if let loaded { return loaded }
            let made = DocNode.children(of: node).map(Item.init)
            loaded = made
            return made
        }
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

    static var editedColor: NSColor { ValueColors.pendingFill }
    static var deletedColor: NSColor { ValueColors.deletedFill }

    override init() {
        super.init()
        let col = NSTableColumn(identifier: .init("field"))
        col.width = 600
        col.minWidth = 200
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
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        applyFont()
        // The one column is as wide as what shows: the cards end at the view's edge, with their buttons in sight.
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fitColumn), name: NSView.frameDidChangeNotification, object: scroll.contentView)
    }

    @objc private func fitColumn() {
        guard let col = outline.tableColumns.first else { return }
        let w = scroll.contentView.bounds.width
        if w > 0, abs(col.width - w) > 0.5 { col.minWidth = min(200, w); col.width = w }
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
    private func noteFold() { foldState?.set(roots.contains { outline.isItemExpanded($0) }) }

    func show(_ docs: [BSONDocument], version: Int, marks: MongoMarks = MongoMarks(), pins: [String] = []) {
        defer { noteFold() }
        fitColumn()
        let fontChanged = CodeFont.model.tableRevision + "|" + CodeFont.model.codeRevision != fontRevision || TablePrefs.value.mongoTreeCompact != compact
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
        outline.reloadData()
        restore(expanded, in: roots)
        if let selected, let row = rowIndex(of: selected) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            outline.deselectAll(nil)
        }
    }

    private func applyFont() {
        fontRevision = CodeFont.model.tableRevision + "|" + CodeFont.model.codeRevision
        compact = TablePrefs.value.mongoTreeCompact
        lineHeight = ceil(GridMetrics.lineHeight(font()))
        rowPadding = compact ? 3 : 8
        outline.rowHeight = lineHeight + rowPadding
        outline.cardGap = compact ? 5 : 10
        outline.indentationPerLevel = compact ? 13 : 18
    }

    private var lineHeight: CGFloat = 16
    private var rowPadding: CGFloat = 8

    /// The rows' font: the Code font, a point and a half smaller when compact.
    private func font(_ weight: NSFont.Weight = .regular) -> NSFont { CodeFont.ns(.code, compact ? -1.5 : 0, weight: weight) }

    /// The most lines of a string a row shows; the rest is said in a last, dimmed line (the editor has it all).
    static let maxLines = 24

    /// A string's lines as a row shows them: the first `maxLines`, and how many are left out.
    static func lines(_ text: String) -> (shown: [Substring], more: Int) {
        let all = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return all.count <= maxLines ? (all, 0) : (Array(all.prefix(maxLines)), all.count - maxLines)
    }

    /// How many text lines the row of `n` takes.
    private func lineCount(_ n: DocNode) -> Int {
        guard !n.steps.isEmpty, case .string(let t) = n.value, t.contains(where: \.isNewline) else { return 1 }
        let l = Self.lines(t)
        return l.shown.count + (l.more > 0 ? 1 : 0)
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

    /// Opens every document and everything inside it (as ⌥-clicking each document's triangle does).
    func expandAll() {
        for i in roots { outline.expandItem(i, expandChildren: true) }
    }

    /// Closes every row: only the documents are left.
    func collapseAll() {
        for i in roots { outline.collapseItem(i, collapseChildren: true) }
    }

    /// See `DocumentTreeActions.reveal`.
    func reveal(doc: Int, steps: [MongoStep]) -> Bool {
        guard roots.indices.contains(doc) else { return false }
        var item = roots[doc]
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
        return i.kids().count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let i = item as? Item else { return roots[index] }
        return i.kids()[index]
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

    /// A document's row is taller by the gap that separates its card from the one above.
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let n = (item as? Item)?.node else { return outline.rowHeight }
        return CGFloat(lineCount(n)) * lineHeight + rowPadding + (n.steps.isEmpty ? outline.cardGap : 0)
    }

    func outlineView(_ outlineView: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) { place(rowView, row) }

    /// Tells a row's view where it is in its document's card: the first row, the last one, or in between.
    private func place(_ view: NSTableRowView, _ row: Int) {
        guard let v = view as? DocCardRowView, row >= 0, row < outline.numberOfRows else { return }
        let top = outline.level(forRow: row) == 0
        let bottom = row + 1 >= outline.numberOfRows || outline.level(forRow: row + 1) == 0
        let deleted = node(atRow: row).map { marks.deleted.contains($0.docIndex) } ?? false
        if v.top != top || v.bottom != bottom || v.gap != outline.cardGap || v.deleted != deleted {
            v.top = top; v.bottom = bottom; v.gap = outline.cardGap; v.deleted = deleted
            v.radius = compact ? 5 : 8
            v.needsDisplay = true
        }
    }

    /// After rows came or went: the cards' ends may be on other rows.
    private func placeAll() { outline.enumerateAvailableRowViews { v, r in self.place(v, r) } }

    /// ⌥-click on a triangle: everything under the row opens or closes with it. Done here from the click's own event
    /// (`NSApp.currentEvent`), so it holds whatever AppKit does with the option key itself.
    private var cascading = false

    /// A row that opened or closed is drawn again: its preview shows only while it is closed.
    private func redraw(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? Item else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let row = self.outline.row(forItem: item)
                if row >= 0 { self.outline.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0)) }
            }
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        noteFold()
        placeAll()
        redraw(notification)
        guard !cascading, NSApp.currentEvent?.modifierFlags.contains(.option) == true,
              let item = notification.userInfo?["NSObject"] as? Item else { return }
        cascading = true
        outline.expandItem(item, expandChildren: true)
        cascading = false
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        noteFold()
        placeAll()
        redraw(notification)
        guard !cascading, NSApp.currentEvent?.modifierFlags.contains(.option) == true,
              let item = notification.userInfo?["NSObject"] as? Item else { return }
        cascading = true
        outline.collapseItem(item, collapseChildren: true)
        cascading = false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let col = tableColumn, let n = (item as? Item)?.node else { return nil }
        let id = col.identifier
        let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? CardCell) ?? {
            let c = CardCell()
            c.identifier = id
            c.build(controller: self)
            return c
        }()
        let t = cell.label
        let deleted = marks.deleted.contains(n.docIndex)
        var background: NSColor? = deleted ? Self.deletedColor : nil
        t.toolTip = nil
        let regular = font(), bold = font(.semibold)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let s = NSMutableAttributedString()
        func add(_ text: String, _ color: NSColor, _ f: NSFont) {
            s.append(NSAttributedString(string: text, attributes: [.font: f, .foregroundColor: color, .paragraphStyle: para]))
        }
        func color(_ v: BSON) -> NSColor { v.isContainer ? .secondaryLabelColor : JSONColors.color(bsonKind(v)) }
        let isRoot = n.steps.isEmpty
        let open = (item as? Item).map { outlineView.isItemExpanded($0) } ?? false
        if isRoot {
            add(n.key, .labelColor, bold)
            let doc = docs.indices.contains(n.docIndex) ? docs[n.docIndex] : nil
            var pinned = false
            for p in pins {
                let steps = p.split(separator: ".", omittingEmptySubsequences: false).map { MongoStep.key(String($0)) }
                guard let doc, let v = MongoDrill.value(in: doc, steps) else { continue }
                pinned = true
                add("    " + p + ": ", .secondaryLabelColor, regular)
                let at = s.length
                add(v.isContainer ? MongoTablePreview.text(v, max: 200) : Self.text(v, max: 200), color(v), regular)
                if !deleted, marks.touches(n.docIndex, steps) {
                    s.addAttribute(.backgroundColor, value: Self.editedColor, range: NSRange(location: at, length: s.length - at))
                }
            }
            // Closed and without pins: a preview of its fields.
            if !pinned, !open { add("    " + n.summary, .tertiaryLabelColor, regular) }
        } else {
            let isID = n.steps.first == .key("_id") && n.steps.count == 1
            add(n.key, isID || n.isElement ? .secondaryLabelColor : .labelColor, bold)
            add(": ", .secondaryLabelColor, regular)
            switch n.value {
            case .document, .array:
                add(n.typeLabel, .secondaryLabelColor, regular)
                if !open { add("   " + n.summary, .tertiaryLabelColor, regular) }
            case .string(let text):
                // In quotes, each of its lines on a line of the row, under the first.
                let l = Self.lines(text)
                if l.shown.count > 1 {
                    let hang = NSMutableParagraphStyle()
                    hang.lineBreakMode = .byTruncatingTail
                    hang.firstLineHeadIndent = s.size().width
                    add("\"" + String(l.shown[0]), JSONColors.string, regular)
                    for line in l.shown.dropFirst() {
                        s.append(NSAttributedString(string: "\n " + String(line), attributes: [.font: regular, .foregroundColor: JSONColors.string, .paragraphStyle: hang]))
                    }
                    if l.more > 0 {
                        s.append(NSAttributedString(string: "\n " + String(format: L("… %d more lines"), l.more),
                                                    attributes: [.font: regular, .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: hang]))
                    } else {
                        s.append(NSAttributedString(string: "\"", attributes: [.font: regular, .foregroundColor: JSONColors.string, .paragraphStyle: hang]))
                    }
                } else {
                    add("\"" + text + "\"", JSONColors.string, regular)
                    if text.count > 80 { t.toolTip = TooltipText.make(text) }
                }
            default:
                add(Self.text(n.value), color(n.value), regular)
            }
            if !deleted, isMarked(n) { background = Self.editedColor }
        }
        // A row whose value is not changed itself but holds a change further down: a dot at its end.
        if !deleted, !isMarked(n), marks.holdsChange(n.docIndex, n.steps) {
            s.append(NSAttributedString(string: "  ●", attributes: [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: NSColor.systemOrange]))
            if t.toolTip == nil { t.toolTip = L("Changes not saved yet inside this value") }
        }
        t.attributedStringValue = s
        cell.show(doc: isRoot ? n.docIndex : nil, open: open, type: isRoot || n.value.isContainer ? "" : n.typeLabel,
                  typeFont: .systemFont(ofSize: compact ? 9.5 : 11), inset: rowPadding / 2, mark: background)
        return cell
    }

    /// The document buttons of a card.
    @objc func copyDocument(_ sender: NSButton) {
        guard docs.indices.contains(sender.tag) else { return }
        copyToPasteboard(MongoEJSON.pretty(docs[sender.tag]))
    }

    @objc func editDocument(_ sender: NSButton) {
        guard docs.indices.contains(sender.tag), !marks.deleted.contains(sender.tag) else { return }
        tree?.onEditDocument?(sender.tag)
    }

    /// Opens the document down to its last level, or closes it when it is open.
    @objc func toggleDocument(_ sender: NSButton) {
        guard roots.indices.contains(sender.tag) else { return }
        let item = roots[sender.tag]
        if outline.isItemExpanded(item) { outline.collapseItem(item, collapseChildren: true) }
        else { outline.expandItem(item, expandChildren: true) }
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

    /// A document's row starts below the gap; the column leaves the card's edge and padding at both sides.
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var r = super.frameOfCell(atColumn: column, row: row)
        if level(forRow: row) == 0 { r.origin.y += cardGap; r.size.height -= cardGap }
        let side = Self.cardInset + Self.cardPadding
        r.origin.x += side
        r.size.width = max(0, r.size.width - side * 2)
        return r
    }

    /// The rows' text can be selected at the first click (a table lets a text field in only on a selected row).
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        responder is CardLabel || responder is NSButton || super.validateProposedFirstResponder(responder, for: event)
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        var r = super.frameOfOutlineCell(atRow: row)
        // Beside the row's first line of text (a string's row can have many).
        let top = (level(forRow: row) == 0 ? cardGap : 0)
        r.origin.y = rect(ofRow: row).minY + top + (rowHeight - r.height) / 2
        r.origin.x += Self.cardInset + Self.cardPadding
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

/// A row of the cards: its text, and at the right a field's type or a document's buttons.
final class CardCell: NSTableCellView {
    let label = CardLabel(labelWithString: "")
    private let type = NSTextField(labelWithString: "")
    private let buttons = NSStackView()
    private var copyButton: NSButton?, editButton: NSButton?, foldButton: NSButton?
    private var top: NSLayoutConstraint?
    private var mark: NSColor?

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
        addSubview(label)
        textField = label
        type.alignment = .right
        type.textColor = .tertiaryLabelColor
        type.translatesAutoresizingMaskIntoConstraints = false
        type.setContentHuggingPriority(.required, for: .horizontal)
        type.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(type)
        func button(_ symbol: String, _ title: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: title) ?? NSImage(), target: controller, action: action)
            b.isBordered = false
            b.imagePosition = .imageOnly
            b.contentTintColor = .secondaryLabelColor
            b.toolTip = title
            b.setAccessibilityLabel(title)
            b.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            return b
        }
        let c = button("doc.on.doc", L("Copy Document"), #selector(DocumentCardsController.copyDocument(_:)))
        let e = button("pencil", L("Edit Document…"), #selector(DocumentCardsController.editDocument(_:)))
        let f = button("arrow.up.and.down", L("Open or Close All of This Document"), #selector(DocumentCardsController.toggleDocument(_:)))
        copyButton = c; editButton = e; foldButton = f
        buttons.orientation = .horizontal
        buttons.spacing = 10
        buttons.setViews([c, e, f], in: .trailing)
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(buttons)
        let top = label.topAnchor.constraint(equalTo: topAnchor, constant: 4)
        self.top = top
        NSLayoutConstraint.activate([
            top,
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: type.leadingAnchor, constant: -10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -10),
            type.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            type.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            buttons.topAnchor.constraint(equalTo: topAnchor),
            buttons.heightAnchor.constraint(equalTo: label.heightAnchor, constant: 8).withPriority(.defaultLow),
        ])
    }

    /// `doc`: the document's index on a document's row (its buttons show), nil on a field's (its type shows).
    func show(doc: Int?, open: Bool, type text: String, typeFont: NSFont, inset: CGFloat, mark: NSColor?) {
        top?.constant = inset
        type.stringValue = text
        type.font = typeFont
        type.isHidden = doc != nil
        buttons.isHidden = doc == nil
        for b in [copyButton, editButton, foldButton] { b?.tag = doc ?? -1 }
        foldButton?.image = NSImage(systemSymbolName: open ? "arrow.down.and.line.horizontal.and.arrow.up" : "arrow.up.and.line.horizontal.and.arrow.down",
                                    accessibilityDescription: nil) ?? foldButton?.image
        self.mark = mark
        layer?.backgroundColor = mark?.cgColor
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}

/// A row of the cards as a piece of its document's card: the card is one rounded panel behind all the rows of
/// a document, drawn row by row (the first rounds its top, below the gap; the last rounds its bottom). The selection
/// and a staged deletion fill the row's piece of the card.
final class DocCardRowView: NeutralRowView {
    var top = false
    var bottom = false
    var gap: CGFloat = 8
    var deleted = false
    var radius: CGFloat = 8

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The row's piece of the card. A side that is not an end of the card runs past the row's bounds (and is clipped),
    /// so only the ends are rounded and the sides' outline joins the next row's.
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
        return NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        let p = piece
        (deleted ? ValueColors.deletedFill : NSColor.labelColor.withAlphaComponent(0.035)).setFill()
        p.fill()
        NSColor.separatorColor.setStroke()
        p.lineWidth = 1
        p.stroke()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        Palette.selection.setFill()
        piece.fill()
    }
}
