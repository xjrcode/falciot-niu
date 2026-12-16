import SwiftUI
import AppKit

// MARK: - Document tree

/// One row of the document tree: a field (or array element) with its path from the document root. Children are made
/// when the row is first expanded (`children(of:)`), never for the whole result up front.
struct DocNode: Identifiable, Sendable {
    let id: String
    let docIndex: Int
    /// From the document root (empty for the document itself): fields by name, array elements by index.
    let steps: [MongoStep]
    let key: String
    let value: BSON
    /// Worked out when a row is shown (`DocumentOutlineController.Item`), not when the node is made: opening an array
    /// of 100,000 elements makes 100,000 nodes, of which a screenful is drawn.
    var summary: String { Self.summary(of: value, isRoot: steps.isEmpty) }
    var typeLabel: String { Self.typeLabel(of: value) }

    init(id: String, docIndex: Int, steps: [MongoStep], key: String, value: BSON) {
        self.id = id
        self.docIndex = docIndex
        self.steps = steps
        self.key = key
        self.value = value
    }

    /// The steps as dotted-path parts (`["items", "0", "sku"]`).
    var path: [String] { steps.map(\.dotted) }
    /// An element of an array (not a field): it cannot be removed on its own, nor pinned.
    var isElement: Bool { if case .index? = steps.last { return true }; return false }

    /// A document or an array: the row has a disclosure triangle (also when it is empty).
    var expandable: Bool { value.isContainer }

    /// One node per document. Node ids start from the document's `_id`, so expansion and selection never move over to
    /// another document when the result changes. Documents without a usable `_id` (missing, or repeated in this result)
    /// fall back to their position, prefixed with the result `version`.
    static func roots(_ docs: [BSONDocument], version: Int) -> [DocNode] {
        let idKeys = docs.map { d in d["_id"].map { MongoEJSON.compact($0) } }
        var seen: [String: Int] = [:]
        for k in idKeys { if let k { seen[k, default: 0] += 1 } }
        return docs.enumerated().map { i, d in
            let label: String
            if let id = d["_id"] { label = "(\(i + 1)) " + MongoTablePreview.text(id, max: 60) } else { label = "(\(i + 1))" }
            let rootID: String
            if let k = idKeys[i], seen[k] == 1 { rootID = "_id:" + k } else { rootID = "v\(version)#\(i)" }
            return DocNode(id: rootID, docIndex: i, steps: [], key: label, value: .document(d))
        }
    }

    /// The fields of a document or the elements of an array (empty for anything else). A key repeated inside one
    /// document (BSON allows it) gets a suffix in its id, so every row id stays unique.
    static func children(of n: DocNode) -> [DocNode] {
        let pairs: [(String, MongoStep, BSON)]
        switch n.value {
        case .document(let d): pairs = d.elements.map { ($0.key, .key($0.key), $0.value) }
        case .array(let a):
            // Indexes never repeat: no pairs and no count of keys seen (an array can hold 100,000 elements).
            let base = n.id + "\u{1}"
            var out: [DocNode] = []
            out.reserveCapacity(a.count)
            for (i, v) in a.enumerated() {
                let k = String(i)
                out.append(DocNode(id: base + k, docIndex: n.docIndex, steps: n.steps + [.index(i)], key: k, value: v))
            }
            return out
        default: return []
        }
        var used: [String: Int] = [:]
        return pairs.map { k, step, val in
            let seen = used[k, default: 0]
            used[k] = seen + 1
            let nid = n.id + "\u{1}" + k + (seen == 0 ? "" : "\u{2}\(seen)")
            return DocNode(id: nid, docIndex: n.docIndex, steps: n.steps + [step], key: k, value: val)
        }
    }

    /// The value as one line; documents and arrays show a preview of their contents.
    private static func summary(of value: BSON, isRoot: Bool) -> String {
        guard value.isContainer else { return MongoJSON.shortValue(value, max: 300) }
        var shown = value
        if isRoot, case .document(var d) = value { d.elements.removeAll { $0.key == "_id" }; shown = .document(d) }
        return MongoTablePreview.text(shown, max: 300)
    }

    private static func typeLabel(of value: BSON) -> String {
        switch value {
        case .document(let d): return String(format: L("Object (%d)"), d.count)
        case .array(let a): return String(format: L("Array (%d)"), a.count)
        default: return value.typeName
        }
    }
}

/// The documents of a result as an expandable tree, on an `NSOutlineView` drawn as documents rather than as a table:
/// each document is a card (`DocCardRowView`), each row reads `key: value` with the value in its type's colour, and
/// the type is dimmed at the right edge. No header, no column lines. Compact (`TableSettings.mongoTreeCompact`, the
/// bar's button) makes the text smaller and the rows tighter.
///
/// Rows are made on the main thread as they are needed: the documents of the page when the result arrives (one row
/// each, with a one-line preview), the fields of a row when it is expanded. There is no build in the background and so
/// no state in which the documents are there and the tree is not: the rows always match `docs`.
///
/// Pinned fields (a collection tab's, remembered per collection) are written on each document's own row, after its
/// label (`path: value`), in place of the preview of its fields. Staged edits are marked as in a table's grid: a changed value yellow, a document to be deleted
/// red, and a dot on the key of each row that holds a change further down.
struct DocumentTree: NSViewRepresentable {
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

    func makeCoordinator() -> DocumentOutlineController { DocumentOutlineController() }

    func makeNSView(context: Context) -> NSScrollView {
        MainStallWatch.section("tree: make view") {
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
        MainStallWatch.section("tree: update view") {
            let c = context.coordinator
            c.tree = self
            actions?.controller = c
            c.foldState = actions?.foldState
            c.show(docs, version: version, marks: marks, pins: pins)
        }
    }
}

/// Lets a collection tab act on its tree (the tree registers itself here).
@MainActor
final class DocumentTreeActions {
    weak var controller: DocumentOutlineController?
    /// On while some document is open: the bar then offers Collapse All.
    let foldState = FoldState()
    /// Opens the rows down to `steps` of document `doc`, selects that row and scrolls to it. False when the tree is not
    /// shown or the value is not there.
    @discardableResult func reveal(doc: Int, steps: [MongoStep]) -> Bool { controller?.reveal(doc: doc, steps: steps) ?? false }
    /// Every document open down to its last level, or every row closed (the bar's Expand All / Collapse All).
    func expandAll() { controller?.expandAll() }
    func collapseAll() { controller?.collapseAll() }
}

/// The outline view behind `DocumentTree`, usable on its own (the self-tests drive it without SwiftUI).
@MainActor
final class DocumentOutlineController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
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

    var tree: DocumentTree?
    let outline = DocumentOutlineView()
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
        for (id, width, minWidth) in [("field", 600.0, 200.0), ("type", 120.0, 60.0)] {
            let col = NSTableColumn(identifier: .init(id))
            col.width = width
            col.minWidth = minWidth
            if id == "type" { col.maxWidth = 120 }
            outline.addTableColumn(col)
            if id == "field" { outline.outlineTableColumn = col }
        }
        outline.headerView = nil
        outline.usesAlternatingRowBackgroundColors = false
        outline.backgroundColor = .clear
        outline.style = .plain
        outline.intercellSpacing = .zero
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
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
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        applyFont()
    }

    /// Shows result `version`. The same version again changes nothing (expanded rows and the selection stay); a new one
    /// keeps expanded the rows whose ids are still there (ids come from `_id`). New marks or pins redraw the rows.
    /// Where the bar's fold button reads whether some document is open (`DocumentTreeActions.foldState`).
    weak var foldState: FoldState? { didSet { noteFold() } }
    private func noteFold() { foldState?.set(roots.contains { outline.isItemExpanded($0) }) }

    func show(_ docs: [BSONDocument], version: Int, marks: MongoMarks = MongoMarks(), pins: [String] = []) {
        defer { noteFold() }
        let fontChanged = CodeFont.model.tableRevision != fontRevision || TablePrefs.value.mongoTreeCompact != compact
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
        fontRevision = CodeFont.model.tableRevision
        compact = TablePrefs.value.mongoTreeCompact
        let line = ceil(GridMetrics.lineHeight(font()))
        outline.rowHeight = compact ? max(14, line + 1) : max(20, line + 6)
        outline.cardGap = compact ? 4 : 8
        outline.indentationPerLevel = compact ? 12 : 16
    }

    /// The rows' font: the Tables font, two points smaller when compact.
    private func font(_ weight: NSFont.Weight = .regular) -> NSFont { CodeFont.ns(.table, compact ? -2 : 0, weight: weight) }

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
        (item as? Item)?.node.expandable ?? false
    }

    // MARK: delegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { DocCardRowView() }

    /// A document's row is taller by the gap that separates its card from the one above.
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        (item as? Item)?.node.steps.isEmpty == true ? outline.rowHeight + outline.cardGap : outline.rowHeight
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
            v.needsDisplay = true
        }
    }

    /// After rows came or went: the cards' ends may be on other rows.
    private func placeAll() { outline.enumerateAvailableRowViews { v, r in self.place(v, r) } }

    /// ⌥-click on a triangle: everything under the row opens or closes with it. Done here from the click's own event
    /// (`NSApp.currentEvent`), so it holds whatever AppKit does with the option key itself.
    private var cascading = false

    func outlineViewItemDidExpand(_ notification: Notification) {
        noteFold()
        placeAll()
        guard !cascading, NSApp.currentEvent?.modifierFlags.contains(.option) == true,
              let item = notification.userInfo?["NSObject"] as? Item else { return }
        cascading = true
        outline.expandItem(item, expandChildren: true)
        cascading = false
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        noteFold()
        placeAll()
        guard !cascading, NSApp.currentEvent?.modifierFlags.contains(.option) == true,
              let item = notification.userInfo?["NSObject"] as? Item else { return }
        cascading = true
        outline.collapseItem(item, collapseChildren: true)
        cascading = false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let col = tableColumn, let n = (item as? Item)?.node else { return nil }
        let id = col.identifier
        let reuse = id
        let cell = (outlineView.makeView(withIdentifier: reuse, owner: self) as? TreeCell) ?? {
            let c = TreeCell()
            c.identifier = reuse
            c.wantsLayer = true
            let t = NSTextField(labelWithString: "")
            t.lineBreakMode = .byTruncatingTail
            t.cell?.usesSingleLineMode = true
            t.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(t)
            c.textField = t
            NSLayoutConstraint.activate([
                t.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                t.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -2),
                t.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        guard let t = cell.textField else { return cell }
        let deleted = marks.deleted.contains(n.docIndex)
        var background: NSColor? = deleted ? Self.deletedColor : nil
        t.toolTip = nil
        if id.rawValue == "type" {
            // A document or array has its kind and count beside its key already.
            t.stringValue = n.value.isContainer ? "" : n.typeLabel
            t.font = .systemFont(ofSize: compact ? 9.5 : 11)
            t.alignment = .right
            t.textColor = .tertiaryLabelColor
            cell.show(text: t.textColor, mark: background)
            return cell
        }
        let regular = font(), bold = font(.semibold)
        let s = NSMutableAttributedString()
        func add(_ text: String, _ color: NSColor, _ f: NSFont) { s.append(NSAttributedString(string: text, attributes: [.font: f, .foregroundColor: color])) }
        let isRoot = n.steps.isEmpty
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
                add(MongoTablePreview.text(v, max: 200), v.isContainer ? .secondaryLabelColor : NSColor(bsonColor(v)), regular)
                if !deleted, marks.touches(n.docIndex, steps) {
                    s.addAttribute(.backgroundColor, value: Self.editedColor, range: NSRange(location: at, length: s.length - at))
                }
            }
            // Without pins, a preview of its fields.
            if !pinned { add("    " + n.summary, .tertiaryLabelColor, regular) }
        } else {
            let isID = n.steps.first == .key("_id") && n.steps.count == 1
            add(n.key, isID || n.isElement ? .secondaryLabelColor : .labelColor, bold)
            add(": ", .secondaryLabelColor, regular)
            let summary = n.summary
            if n.value.isContainer {
                add(n.typeLabel, .secondaryLabelColor, regular)
                add("   " + summary, .tertiaryLabelColor, regular)
            } else {
                add(summary, NSColor(bsonColor(n.value)), regular)
            }
            if !deleted, isMarked(n) { background = Self.editedColor }
            // The value with its real line breaks (the row shows ↵ on one line), capped (TooltipText).
            // (A document or array keeps its one-line preview: printing it whole for every row would cost too much.)
            if summary.count > 60 || summary.contains("↵") {
                t.toolTip = TooltipText.make(n.value.isContainer ? summary : copyText(of: n.value))
            }
        }
        // A row whose value is not changed itself but holds a change further down: a dot at its end.
        if !deleted, !isMarked(n), marks.holdsChange(n.docIndex, n.steps) {
            s.append(NSAttributedString(string: "  ●", attributes: [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: NSColor.systemOrange]))
            if t.toolTip == nil { t.toolTip = L("Changes not saved yet inside this value") }
        }
        t.alignment = .left
        t.attributedStringValue = s
        cell.show(text: nil, mark: background)
        return cell
    }

    // MARK: actions

    /// Double-click or Return: a plain field opens its value editor, anything else the whole document.
    @objc func primaryAction(_ sender: Any?) {
        let row = sender is NSOutlineView && outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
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
final class DocumentOutlineView: NSOutlineView {
    weak var controller: DocumentOutlineController?

    /// The disclosure triangles of object and array rows, in the primary text colour (the system's own grey read as
    /// faint on our grey rows). A ⌥-click on one opens or closes everything under it (NSOutlineView's own behaviour).
    static var disclosureTint: NSColor { .labelColor }

    /// The space above each document's card (`DocumentOutlineController.applyFont`).
    var cardGap: CGFloat = 8
    /// What the cards leave free at the sides, and the text's inset inside them.
    static let cardInset: CGFloat = 8, cardPadding: CGFloat = 8

    /// A document's row starts below the gap; the first column leaves the card's edge and padding, the last its own.
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var r = super.frameOfCell(atColumn: column, row: row)
        if level(forRow: row) == 0 { r.origin.y += cardGap; r.size.height -= cardGap }
        let side = Self.cardInset + Self.cardPadding
        if column == 0 { r.origin.x += side; r.size.width = max(0, r.size.width - side) }
        if column == numberOfColumns - 1 { r.size.width = max(0, r.size.width - side) }
        return r
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        var r = super.frameOfOutlineCell(atRow: row)
        if level(forRow: row) == 0 { r.origin.y += cardGap / 2 }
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

/// A cell of the document tree: on a selected row of the focused outline its text takes the selection's text colour
/// (the type colours, red strings included, do not read on the accent) and the pending mark gives way to the
/// selection; otherwise the type colour and the mark show.
final class TreeCell: NSTableCellView {
    private var textColor: NSColor?
    private var mark: NSColor?

    /// `text` nil: the text field keeps its own (attributed) colours.
    func show(text: NSColor?, mark: NSColor?) {
        textColor = text
        self.mark = mark
        apply()
    }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { apply() } }

    private func apply() {
        let selected = backgroundStyle == .emphasized
        if let textColor { textField?.textColor = selected ? .alternateSelectedControlTextColor : textColor }
        layer?.backgroundColor = selected ? nil : mark?.cgColor
    }
}

/// A row of the document tree as a piece of its document's card: the card is one rounded panel behind all the rows of
/// a document, drawn row by row (the first rounds its top, below the gap; the last rounds its bottom). The selection
/// and a staged deletion fill the row's piece of the card.
final class DocCardRowView: NeutralRowView {
    var top = false
    var bottom = false
    var gap: CGFloat = 8
    var deleted = false
    static let radius: CGFloat = 8

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The row's piece of the card. A side that is not an end of the card runs past the row's bounds (and is clipped),
    /// so only the ends are rounded and the sides' outline joins the next row's.
    private var piece: NSBezierPath {
        var r = bounds.insetBy(dx: DocumentOutlineView.cardInset, dy: 0)
        let over = Self.radius + 2
        // The gap is above a document's row; "above" is the low y of a flipped view.
        let up = isFlipped
        var low = r.minY, high = r.maxY
        if top { if up { low += gap } else { high -= gap } } else { if up { low -= over } else { high += over } }
        if !bottom { if up { high += over } else { low -= over } }
        r.origin.y = low
        r.size.height = max(0, high - low)
        return NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.radius, yRadius: Self.radius)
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
