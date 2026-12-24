import SwiftUI
import AppKit

/// What a grid shows. Bump `version` to make the table reload.
struct GridData {
    var columns: [ColumnInfo] = []
    var rows: [[Cell]] = []
    /// Cells edited but not saved yet: row -> set of column indexes.
    var edited: [Int: Set<Int>] = [:]
    /// Cells that are DEFAULT (a new row's untouched cells, or set to DEFAULT): row -> set of column indexes.
    var defaulted: [Int: Set<Int>] = [:]
    var deleted: Set<Int> = []
    var inserted: Set<Int> = []
    var version = 0
    /// Changes when the rows are replaced or move (a reload, another page, a row taken out above others), not when a
    /// value changes in place: a cell being edited when it changes commits nothing (its row index now names another
    /// row). 0 everywhere a grid's rows never move under an edit.
    var rowSet = 0
    /// How each cell is drawn (MongoDB documents: types, missing fields). Empty: as SQL values, nil as NULL.
    var kinds: [[GridCellKind]] = []
    /// The column the rows are sorted by, shown in its header (MongoDB: the server sorts).
    var sorted: GridSort?
    /// A structure or metadata grid (a table's columns, its indexes), not table data: an empty value is a blank cell,
    /// without the "empty string" placeholder. nil still reads NULL.
    var metadata = false
    /// Columns of the table's own foreign keys: a non-NULL cell has an arrow at its right edge that goes to the
    /// referenced row (`GridCallbacks.links`).
    var outLinks: Set<Int> = []
    /// Columns other tables' foreign keys point at: a saved row's non-NULL cell has an incoming-link mark at its left
    /// edge that lists the rows referencing it.
    var inLinks: Set<Int> = []
    /// Boolean columns: their cells read TRUE / FALSE (see `BoolColumn`).
    var boolColumns: Set<Int> = []
    /// Columns whose cells have a value list (enums, booleans): a small chevron at the cell's right opens it.
    var choiceColumns: Set<Int> = []
    /// Number columns: their cells (NULL included) and their title are aligned as Settings › Appearance says
    /// (`NumberAlignment`; boolean columns never are). SQL: the columns whose type is a number
    /// (`numberColumns(_:dialect:)`); MongoDB: those whose values are all numbers (`numberColumns(kinds:)`), and any
    /// other number cell (`GridCellKind.number`) is aligned on its own.
    var numberColumns: Set<Int> = []
    /// Applied once when this version is shown: scroll position and selection to come back to (a drilled MongoDB
    /// level going back up).
    var restore: GridViewState?
    /// Added to the row numbers (a page after the first counts on from the rows before it).
    var rowNumberOffset = 0
    /// Applied once: a cell to select and scroll to (column nil: the row).
    var reveal: GridReveal?
    /// Columns never typed into, in a grid that is `editable` (a query result's computed columns).
    var readOnlyColumns: Set<Int> = []
    /// Bumped to put `sorted` back on the header (a click on a title the owner did not sort by).
    var sortToken = 0
    /// A tint behind some cells by their value, -1…1 (`HeatColours`): row by row, nil where there is none.
    var heat: [[Double?]] = []
    /// Global SQL: the database each column was read from (a bar in its colour on the title and the cells).
    var columnMarks: [Int: GridColumnMark] = [:]
    /// Columns the rows can't be sorted by (a GraphQL list's fields outside its sortKey): their title says so.
    var unsortable: Set<Int> = []
}

/// Where a column comes from: its colour (nil: from several places) and the words for the title's tooltip.
struct GridColumnMark: Equatable {
    var colour: SourceColour?
    var note: String
}

extension GridData {
    /// The columns whose type `SQLTypeClass` reads as a number (integer, decimal, float), as the filters, imports and
    /// exports read them. A column without a type (a SQLite expression) is not one.
    static func numberColumns(_ columns: [ColumnInfo], dialect: SQLDialect) -> Set<Int> {
        Set(columns.indices.filter { SQLTypeClass.of(columns[$0].typeName, dialect: dialect).isNumber })
    }

    /// MongoDB grids: the columns with at least one number and nothing but numbers besides missing fields and nulls,
    /// by the kinds the grid colours its cells with.
    static func numberColumns(kinds: [[GridCellKind]]) -> Set<Int> {
        let width = kinds.map(\.count).max() ?? 0
        var out = Set<Int>()
        for c in 0..<width {
            var number = false, other = false
            for row in kinds where c < row.count {
                switch row[c] {
                case .number: number = true
                case .missing, .null: break
                default: other = true
                }
                if other { break }
            }
            if number && !other { out.insert(c) }
        }
        return out
    }
}

struct GridReveal: Equatable {
    let id = UUID()
    var row: Int
    var column: Int?
    /// The cell to the middle of the grid, marked for a moment (the Row panel's Show in Grid); false: just into view.
    var center = false
}

/// Where a grid was: its top visible y and its selected rows.
struct GridViewState: Equatable {
    var top: CGFloat = 0
    var selection = IndexSet()
}

/// Where a grid was left, kept by its owner while the grid is made again (another tab, another mode, a new code font)
/// and put back when it is: by rows and column names, not points, so a font that changes the row height or the
/// columns' widths still comes back to the same rows and columns. In memory only (`GridActions.memory`).
struct GridMemory: Equatable {
    /// The first row in view (under the header), and how far into it the view starts.
    var topRow = 0
    var topOffset: CGFloat = 0
    /// The data column at the left edge of the view (nil: the row numbers, or none), and how far into it.
    var leftColumn: String?
    var leftOffset: CGFloat = 0
    /// The data columns' names in the order they were dragged to (nil: never dragged, the data's order).
    var columnOrder: [String]?
}

/// Which way a cell's link goes: to the row its foreign key references, or to the rows that reference it.
enum GridLinkDirection: Sendable { case outgoing, incoming }

/// Lets the grid's owner act on the grid's focused cell (menu commands): the grid registers itself here.
@MainActor
final class GridActions {
    weak var coordinator: DataGrid.Coordinator?
    /// ⌘J / ⇧⌘J: follows the link of the focused cell (the last clicked column of the selected row), or of the row when
    /// that column has none. False when there is nothing to follow.
    @discardableResult func followLink(_ direction: GridLinkDirection) -> Bool { coordinator?.followFocused(direction) ?? false }
    /// The grid's scroll position and selection now (nil before it is shown).
    var viewState: GridViewState? {
        guard let t = coordinator?.table else { return nil }
        return GridViewState(top: t.enclosingScrollView?.contentView.bounds.origin.y ?? 0, selection: t.selectedRowIndexes)
    }
    /// Screenshot mode: the link menu of a cell drawn open in place (a menu is a window of its own).
    func drawLinkMenu(row: Int, col: Int, _ direction: GridLinkDirection) { coordinator?.drawLinkMenu(row: row, col: col, direction) }
    /// Screenshot mode: a cell's context menu (or its column title's) drawn open in place.
    func drawMenu(row: Int, col: Int, header: Bool, highlight: String? = nil) {
        coordinator?.drawMenu(row: row, col: col, header: header, highlight: highlight)
    }
    /// Selects `row` and scrolls it (and the data column `column`, when given) into view. False before the grid is shown
    /// or when the row is not there.
    @discardableResult func reveal(row: Int, column: Int?) -> Bool { coordinator?.reveal(row: row, column: column) ?? false }
    /// Where each of the owner's grids was left (`GridMemory`), by the grid's `memoryKey` (a query tab: one per
    /// result). Not observed: kept as the grid scrolls, read when a grid is made.
    var memory: [String: GridMemory] = [:]
}

/// How a SQL grid cell looks (`GridData.kinds` empty).
enum GridCellLook: Equatable {
    case text(String), emptyString, blank, null, defaultValue

    static func of(_ value: Cell, defaulted: Bool, metadata: Bool) -> GridCellLook {
        if defaulted { return .defaultValue }
        guard let v = value else { return .null }
        if v.isEmpty { return metadata ? .blank : .emptyString }
        return .text(v)
    }
}

struct GridSort: Equatable, Sendable {
    var column: Int
    var ascending: Bool
}

enum GridCellKind: UInt8, Sendable {
    case plain, missing, null, string, number, bool, objectId, date, container, other
}

/// An item of a menu the grid's owner adds (rows, column headers).
struct GridMenuItem {
    var title: String
    var destructive = false
    /// A submenu: the item opens it instead of running `action`.
    var children: [GridMenuItem]? = nil
    /// A section title (disabled, runs nothing).
    var isHeader = false
    /// False: shown dimmed (its `toolTip` says why).
    var enabled = true
    var toolTip: String? = nil
    /// A second, smaller grey line under the title (a foreign key's name under the place it leads to).
    var subtitle: String? = nil
    var action: () -> Void = {}
    static var separator: GridMenuItem { GridMenuItem(title: "") {} }
    static func header(_ title: String) -> GridMenuItem { GridMenuItem(title: title, isHeader: true) }
}

struct GridCallbacks {
    var onEdit: ((Int, Int, Cell) -> Void)? = nil
    var onSelect: ((IndexSet) -> Void)? = nil
    var onSort: ((Int, Bool) -> Void)? = nil
    var onDoubleClick: ((Int) -> Void)? = nil
    var onDeleteRows: ((IndexSet) -> Void)? = nil
    var onCopySQL: ((IndexSet) -> String)? = nil
    /// Double-click on a cell (column nil: the row number), called instead of `onDoubleClick`.
    var onDoubleClickCell: ((Int, Int?) -> Void)? = nil
    /// Replaces the copy-as items of a row's menu (rows, clicked column).
    var rowMenu: ((IndexSet, Int?) -> [GridMenuItem])? = nil
    /// Menu of a column header.
    var headerMenu: ((Int) -> [GridMenuItem])? = nil
    /// ⌘V and Edit > Paste while the grid has the focus.
    var onPaste: (() -> Void)? = nil
    /// Special values for the clicked column of the rows (Set NULL, Set DEFAULT…), in place of Set NULL / Set Empty.
    var cellMenu: ((IndexSet, Int?) -> [GridMenuItem])? = nil
    /// Items at the end of every cell menu (Export Rows…, Import Rows…).
    var tailMenu: (() -> [GridMenuItem])? = nil
    /// The values a cell may take (an enum's labels): a double-click lists them instead of starting to type, with
    /// "Type a Value…" at the end. Nil or empty: typing as usual.
    var choices: ((Int, Int) -> [GridMenuItem]?)? = nil
    /// Where a cell's link leads (row, column — nil: any column of the row —, direction): one item runs at once, several
    /// pop up as a menu at the cell.
    var links: ((Int, Int?, GridLinkDirection) -> [GridMenuItem])? = nil
    /// Escape while the grid has the focus (and no cell is being typed in). Nil: passed on as usual.
    var onEscape: (() -> Void)? = nil
    /// A cell's value list (`ValueChoices`): the chevron, a double-click and the keys of a boolean cell use it. A
    /// boolean column's list (TRUE first) opens as a menu, an enum's as a list that typing filters.
    var valueChoices: ((Int, Int) -> [ValueChoice]?)? = nil
    /// An entry of that list chosen for (row, column).
    var onChoose: ((Int, Int, ValueChoice) -> Void)? = nil
    /// Items of a cell's menu for the rows (the selection, or the row right-clicked) and the clicked data column, in a
    /// group of their own after the copy items (Filter by This Value).
    var filterMenu: ((IndexSet, Int) -> [GridMenuItem])? = nil
    /// The person dragged a column title elsewhere: the data columns' names in the order they stand now. Given, the
    /// owner keeps the order and gives it back (`DataGrid.columnOrder`); `GridMemory` does not keep it.
    var onColumnsMoved: (([String]) -> Void)? = nil
    /// ⌘Z and Edit › Undo while the grid has the focus (and no cell is being typed in): takes back the latest pending
    /// change. Nil: the grid leaves Undo to the window.
    var onUndo: (() -> Void)? = nil
    var canUndo: (() -> Bool)? = nil
}

/// A fast spreadsheet-like grid built on NSTableView (cells are reused, so large results
/// stay light on memory).
struct DataGrid: NSViewRepresentable {
    /// Copy All Column Values (and Copy Column Values, the selected rows only, offered instead when several rows are
    /// selected): one line per row in the grid's order, a NULL as "NULL" (as Copy writes a cell), no header.
    /// Where Copy (⌘C) and Copy All Column Values write: the general pasteboard; the self-test puts a private one here.
    @MainActor static var copyPasteboard = NSPasteboard.general

    nonisolated static func columnText(_ rows: [[Cell]], column: Int) -> String {
        rows.map { column < $0.count ? ($0[column] ?? "NULL") : "" }.joined(separator: "\n")
    }

    var data: GridData
    var editable = false
    /// A read-only grid whose cells a double-click (or Return) opens read-only: the value's text can be selected,
    /// in part, and copied (Global SQL's result).
    var selectableCells = false
    var showRowNumbers = true
    /// When given, the table's selected rows follow it (for instance, cleared when the model reloads).
    var selection: IndexSet? = nil
    var callbacks = GridCallbacks()
    /// Menu commands reach the grid's focused cell through it.
    var actions: GridActions? = nil
    /// Whose column widths these are (`ColumnWidths`): widths set by hand are kept under it and read back when the
    /// grid is made again (a tab switch, a reload). Nil: not kept.
    var widthKey: String? = nil
    /// The widths outlive the app (a table, a collection); false: only while the app runs (a query tab).
    var persistWidths = true
    /// Which of `actions.memory` this grid keeps its position and column order in (see `GridMemory`). Nil: none.
    var memoryKey: String? = nil
    /// With `GridCallbacks.onColumnsMoved`: the order the owner keeps for the data columns, by name
    /// (`GridColumns.arranged` over the data's order; nil: the data's order). Put on the columns when they are made
    /// and whenever it changes (a reset).
    var columnOrder: [String]? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// The data columns in `order` (see `columnOrder`), kept by the owner through `GridCallbacks.onColumnsMoved`.
    func arranged(_ order: [String]?) -> DataGrid {
        var g = self
        g.columnOrder = order
        return g
    }

    /// Keeps the widths set by hand under `key` (see `widthKey`).
    func widths(_ key: String?, persist: Bool = true) -> DataGrid {
        var g = self
        g.widthKey = key
        g.persistWidths = persist
        return g
    }

    /// Keeps where the grid was in `actions.memory[key]`, and puts it back when the grid is made again (nil: not kept).
    func remembers(_ key: String?) -> DataGrid {
        var g = self
        g.memoryKey = key
        return g
    }

    func makeNSView(context: Context) -> NSScrollView {
        MainStallWatch.section("grid: make view") {
            let table = GridTableView()
            table.usesAlternatingRowBackgroundColors = true
            table.allowsMultipleSelection = true
            table.allowsColumnReordering = true
            table.allowsColumnResizing = true
            table.columnAutoresizingStyle = .noColumnAutoresizing
            // The vertical lines are drawn by the rows and the table (`GridRowView`, `GridTableView.drawBackground`): the
            // table's own grid lines are views that it sorts among its rows on every layout, about a fifth of a scroll step.
            table.gridStyleMask = []
            // From the code font's metrics (21 with the default font).
            table.rowHeight = GridMetrics.rowHeight(CodeFont.grid)
            table.intercellSpacing = NSSize(width: 0, height: 0)
            table.style = .plain
            table.dataSource = context.coordinator
            table.delegate = context.coordinator
            table.target = context.coordinator
            table.doubleAction = #selector(Coordinator.doubleClicked(_:))
            table.coordinator = context.coordinator
            let header = GridHeaderView()
            header.coordinator = context.coordinator
            table.headerView = header
            context.coordinator.table = table
            let scroll = GridScrollView()
            scroll.coordinator = context.coordinator
            // A new grid: the place it was left (if any) comes back with its first rows (`applyMemory`).
            context.coordinator.memoryKeyShown = memoryKey
            if let key = memoryKey { context.coordinator.pendingMemory = actions?.memory[key] }
            scroll.documentView = table
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            return scroll
        }
    }

    /// The grid takes the room it is offered. Without this SwiftUI asks the scroll view for its fitting size on each
    /// layout, and AppKit answers by loading the constraints of every view under it (every row and every cell, of
    /// every column) into a layout engine: about 80 ms each time rows scroll into view in a wide result (measured by
    /// the `grid-scroll` screenshot view). With no size offered (an ideal size), the system's answer as before.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let w = proposal.width, let h = proposal.height, w.isFinite, h.isFinite else { return nil }
        return CGSize(width: w, height: h)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        // Kept but not shown (DocViewStack): hidden, and it gives up the keyboard focus it had.
        let hide = context.environment.docViewHidden
        if scroll.isHidden != hide {
            if hide, let w = scroll.window, let r = w.firstResponder as? NSView, r.isDescendant(of: scroll) { w.makeFirstResponder(nil) }
            scroll.isHidden = hide
        }
        // Hidden, it is not updated at all (a new page while another view is shown costs nothing here); shown
        // again, the environment change brings an update with what is current.
        if hide { return }
        MainStallWatch.section("grid: update view") {
            let c = context.coordinator
            c.parent = self
            actions?.coordinator = c
            guard let table = c.table else { return }
            if memoryKey != c.memoryKeyShown {
                c.memoryKeyShown = memoryKey
                c.pendingMemory = memoryKey.flatMap { actions?.memory[$0] }
            }
            let names = data.columns.map(\.name)
            if names != c.columnNames || showRowNumbers != c.showRowNumbers {
                c.columnNames = names
                c.showRowNumbers = showRowNumbers
                c.rebuildColumns()
                c.version = -1
            }
            let remark = names == c.columnNames && c.data.columnMarks != data.columnMarks
            if c.version != data.version {
                c.version = data.version
                c.data = data
                c.resizeForMarks()
                // reloadData drops the selection here (without telling the delegate): an edit in place (a typed value, a
                // chosen value, space on a boolean) would leave the row unselected while the model still has it, and the
                // next key would go nowhere. Put it back.
                let kept = table.selectedRowIndexes
                c.dropLive()
                table.reloadData()
                let back = kept.filteredIndexSet { $0 < table.numberOfRows }
                if data.restore == nil, !back.isEmpty, table.selectedRowIndexes != back {
                    c.applyingSelection = true
                    table.selectRowIndexes(back, byExtendingSelection: false)
                    c.applyingSelection = false
                }
                if let r = data.restore {
                    c.applyingSelection = true
                    table.selectRowIndexes(r.selection.filteredIndexSet { $0 < table.numberOfRows }, byExtendingSelection: false)
                    c.applyingSelection = false
                    if let clip = table.enclosingScrollView?.contentView {
                        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: r.top))
                        table.enclosingScrollView?.reflectScrolledClipView(clip)
                    }
                }

            } else {
                c.data = data
                // Other colours for the same rows: the ones in view are filled again where they are.
                if remark { table.enumerateAvailableRowViews { v, r in (v as? GridRowView).map { c.fill($0, row: r) } } }
            }
            if remark { c.titlesChanged() }
            // The owner's order changed with the columns in place (a reset): the columns go to it.
            if c.ownerOrders, columnOrder != c.arrangedOrder { c.applyOwnerOrder() }
            c.alignHeaders()
            // A grid made again (or showing another result) goes back to where it was left, once it has rows.
            c.applyMemory()
            if let r = data.reveal, r.id != c.revealed {
                c.revealed = r.id
                _ = c.reveal(row: r.row, column: r.column, center: r.center)
            }
            if data.sorted != c.shownSort || c.sortStale || data.sortToken != c.sortToken {
                c.sortStale = false
                c.sortToken = data.sortToken
                c.shownSort = data.sorted
                c.applyingSort = true
                if let s = data.sorted, s.column < data.columns.count {
                    table.sortDescriptors = [NSSortDescriptor(key: "\(s.column)", ascending: s.ascending)]
                } else if !table.sortDescriptors.isEmpty {
                    table.sortDescriptors = []
                }
                c.showSortIndicator(data.sorted)
                c.applyingSort = false
            }
            // Push the selection only when the model changed it (a reload clearing it, say), so a redraw in the
            // middle of a mouse selection does not undo what the user is doing.
            if let selection, selection != c.modelSelection {
                c.modelSelection = selection
                let wanted = selection.filteredIndexSet { $0 < table.numberOfRows }
                if wanted != table.selectedRowIndexes {
                    // Not a user change: don't report it back through onSelect while SwiftUI is updating.
                    c.applyingSelection = true
                    table.selectRowIndexes(wanted, byExtendingSelection: false)
                    c.applyingSelection = false
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
        var parent: DataGrid!
        weak var table: NSTableView?
        var data = GridData()
        var columnNames: [String] = []
        var showRowNumbers = true
        var version = -1
        /// The selection the model last asked for, or last heard about from the table.
        var modelSelection: IndexSet?
        var applyingSelection = false
        var shownSort: GridSort?
        /// `GridData.sortToken` last applied.
        var sortToken = 0
        /// Columns were rebuilt: the header's sort indicator is set again from `data.sorted`.
        var sortStale = false
        var applyingSort = false
        /// The data column of the last click in the grid: the focused cell's column for ⌘J.
        var focusedColumn: Int?
        /// The last `GridData.reveal` applied.
        var revealed: UUID?
        /// Where the grid was left (`GridMemory`), to put back once the grid has rows; nil once done (or nothing kept).
        /// Until then nothing is kept: the new grid's first position (the top) is not where the person left it.
        var pendingMemory: GridMemory?
        /// The `memoryKey` the grid keeps its place under now: another one (a query tab's other result) puts back
        /// that one's place.
        var memoryKeyShown: String?
        /// The memory being put back: the moves it makes are not the person's.
        private var applyingMemory = false

        /// The code font (Settings › Appearance), fixed for the grid's life: a change rebuilds the grid.
        private let font = CodeFont.grid
        /// How number cells are aligned (Settings › Appearance › Tables and fields), fixed for the grid's life like the
        /// font: a change rebuilds the grid.
        let numberAlignment = CodeFont.numberAlignment.text
        /// The alignment each column's title was last given (`alignHeaders`), by column identifier.
        private var headerAlignments: [String: NSTextAlignment] = [:]
        private let rowNumFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

        func rebuildColumns() {
            guard let table else { return }
            for col in table.tableColumns { table.removeTableColumn(col) }
            sizedMarks = [:]
            sizedEmpty = []
            if showRowNumbers {
                let rn = NSTableColumn(identifier: .init("#"))
                rn.title = ""
                rn.width = 44
                rn.minWidth = 30
                rn.isEditable = false
                table.addTableColumn(rn)
            }
            sortStale = true
            headerAlignments = [:]
            sizingColumns = true
            defer { sizingColumns = false }
            for (i, info) in parent.data.columns.enumerated() {
                let col = NSTableColumn(identifier: .init("c\(i)"))
                col.title = info.name
                // Bold titles (the cell's font alone is drawn only for the sorted column); the widths below measure them
                // in the same font.
                col.headerCell.attributedStringValue = GridMetrics.headerTitle(info.name, bar: parent.data.columnMarks[i]?.colour != nil)
                col.headerToolTip = titleTip(i, parent.data)
                col.minWidth = 36
                sizedMarks[i] = markRoom(i, parent.data)
                if parent.data.rows.isEmpty { sizedEmpty.insert(i) }
                col.width = parent.widthKey.flatMap { ColumnWidths.width($0, info.name) } ?? automaticWidth(i, parent.data)
                col.sortDescriptorPrototype = NSSortDescriptor(key: "\(i)", ascending: true)
                table.addTableColumn(col)
            }
            applyColumnOrder()
            columnsChanged()
        }

        private func titleTip(_ i: Int, _ d: GridData) -> String {
            let info = d.columns[i]
            return (info.typeName.isEmpty ? info.name : "\(info.name) — \(info.typeName)")
                + (d.columnMarks[i].map { "\n" + $0.note } ?? "")
                + (d.unsortable.contains(i) ? "\n" + L("This column can't be sorted.") : "")
        }

        /// The columns' marks changed: their titles are set again (the bar takes room from the title).
        func titlesChanged() {
            guard let table else { return }
            headerAlignments = [:]
            for col in table.tableColumns {
                guard let i = Int(col.identifier.rawValue.dropFirst()), i < data.columns.count else { continue }
                col.headerToolTip = titleTip(i, data)
            }
            table.headerView?.needsDisplay = true
        }

        /// The room data column `i`'s marks take in its cells (`GridCellContent.markRoom`).
        func markRoom(_ i: Int, _ d: GridData) -> CGFloat {
            GridCellContent.markRoom(hasIn: d.inLinks.contains(i), hasOut: d.outLinks.contains(i),
                                     hasChoice: d.choiceColumns.contains(i) && parent.editable)
        }

        /// A column's starting width: its name and its first 40 values (an empty string's placeholder counts), and the
        /// room its marks take.
        func automaticWidth(_ i: Int, _ d: GridData) -> CGFloat {
            let empty = L("empty string")
            let samples = d.rows.prefix(40).map { r -> String in
                let v = r.count > i ? (r[i] ?? "NULL") : ""
                if d.boolColumns.contains(i), let b = BoolColumn.display(v) { return b }
                return (v.isEmpty && r.count > i && !d.metadata ? empty : v.replacingOccurrences(of: "\n", with: "↵ "))
            }
            return GridMetrics.columnWidth(name: i < d.columns.count ? d.columns[i].name : "", samples: samples, font: font, marks: markRoom(i, d))
        }

        /// The mark room each column's width was worked out with, by data column.
        var sizedMarks: [Int: CGFloat] = [:]
        /// The data columns sized while the grid had no rows (an empty page, a filter that found nothing): only as wide
        /// as their titles, so they are sized again when rows come with the same columns.
        var sizedEmpty: Set<Int> = []

        /// The marks came after the columns were sized (a table's foreign keys are read after its first page), or the
        /// rows did: a column whose marks changed, or that was sized with no rows, takes its starting width again, with
        /// its values and its marks' room, unless the person set its width.
        func resizeForMarks() {
            guard let table else { return }
            sizingColumns = true
            defer { sizingColumns = false }
            for col in table.tableColumns where col.identifier.rawValue != "#" {
                guard let i = Int(col.identifier.rawValue.dropFirst()), i < data.columns.count else { continue }
                let room = markRoom(i, data)
                let firstRows = !data.rows.isEmpty && sizedEmpty.contains(i)
                guard room != sizedMarks[i] || firstRows else { continue }
                sizedMarks[i] = room
                if !data.rows.isEmpty { sizedEmpty.remove(i) }
                if let key = parent?.widthKey, ColumnWidths.width(key, data.columns[i].name) != nil { continue }
                col.width = automaticWidth(i, data)
            }
        }

        /// The header's arrow on the sorted column (none elsewhere). A click on a title draws it itself; a sort the
        /// model sets (a remembered one, the server's) does not, so it is drawn here.
        func showSortIndicator(_ sort: GridSort?) {
            guard let table else { return }
            var sortedColumn: NSTableColumn?
            for col in table.tableColumns {
                let mine = sort.map { col.identifier.rawValue == "c\($0.column)" } ?? false
                let image = mine ? NSImage(named: sort?.ascending == true ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator") : nil
                if table.indicatorImage(in: col) != image { table.setIndicatorImage(image, in: col) }
                if mine { sortedColumn = col }
            }
            if table.highlightedTableColumn != sortedColumn { table.highlightedTableColumn = sortedColumn }
        }

        /// The memory of this grid (`DataGrid.memoryKey`), read or written.
        private var memory: GridMemory? {
            get { parent?.memoryKey.flatMap { parent.actions?.memory[$0] } }
            set { if let key = parent?.memoryKey, let a = parent.actions { a.memory[key] = newValue } }
        }

        /// The data columns' names in the table's order now.
        private func shownColumnOrder() -> [String] {
            (table?.tableColumns ?? []).compactMap { col in
                guard col.identifier.rawValue != "#", let i = Int(col.identifier.rawValue.dropFirst()), i < parent.data.columns.count else { return nil }
                return parent.data.columns[i].name
            }
        }

        /// The owner keeps the columns' order (`GridCallbacks.onColumnsMoved`, a table tab), not `GridMemory`.
        var ownerOrders: Bool { parent?.callbacks.onColumnsMoved != nil }
        /// The owner's order (`DataGrid.columnOrder`) last put on the columns.
        var arrangedOrder: [String]?

        /// The order the columns were dragged to, put on the columns as they are made: the owner's when it keeps one
        /// (`applyOwnerOrder`), otherwise the one `GridMemory` kept, put back on the columns of a grid made again: those
        /// still there, in that order; a column the memory does not name keeps its own place. Columns rebuilt in a grid
        /// on screen (other columns in a query's result) come in the data's order, as before.
        private func applyColumnOrder() {
            if ownerOrders { applyOwnerOrder(); return }
            guard let order = pendingMemory?.columnOrder else { return }
            let names = shownColumnOrder()
            guard Set(order).intersection(names).count > 1 else { return }
            var wanted = order.filter { names.contains($0) }
            let others = names.filter { !wanted.contains($0) }
            // Columns the memory does not know (added since) go where they are, the remembered ones fill the rest.
            var result: [String] = []
            for n in names { if others.contains(n) { result.append(n) } else { result.append(wanted.removeFirst()) } }
            move(to: result)
        }

        /// The owner's order on the data's columns (`GridColumns.arranged`: a column it does not name after the one
        /// before it in the data).
        func applyOwnerOrder() {
            arrangedOrder = parent.columnOrder
            move(to: GridColumns.arranged(parent.columnOrder, shown: parent.data.columns.map(\.name)))
        }

        /// Puts the data columns in the order of `names` (by name), after the row numbers. Moves made from code: not
        /// reported as the person's.
        private func move(to names: [String]) {
            guard let table, names != shownColumnOrder() else { return }
            let first = showRowNumbers ? 1 : 0
            let was = sizingColumns
            sizingColumns = true
            defer { sizingColumns = was }
            for (target, name) in names.enumerated() {
                guard let at = table.tableColumns.firstIndex(where: { $0.identifier.rawValue != "#" && Int($0.identifier.rawValue.dropFirst()).map { $0 < parent.data.columns.count && parent.data.columns[$0].name == name } == true }),
                      at != target + first else { continue }
                table.moveColumn(at, toColumn: target + first)
            }
        }

        /// Puts back where the grid was left (`pendingMemory`), once it has rows (a grid made while its rows are read
        /// waits for them). Rows past the end come back as the last row; a column gone puts the view at the left.
        func applyMemory() {
            guard let m = pendingMemory, let table, let scroll = table.enclosingScrollView as? GridScrollView else { return }
            guard table.numberOfRows > 0 || (m.topRow == 0 && m.topOffset == 0) else { return }
            pendingMemory = nil
            let clip = scroll.contentView
            let insets = clip.contentInsets
            var y: CGFloat = 0
            if table.numberOfRows > 0 {
                let r = min(m.topRow, table.numberOfRows - 1)
                y = table.rect(ofRow: r).minY + (r == m.topRow ? m.topOffset : 0)
            }
            var x: CGFloat = 0
            if let name = m.leftColumn, let i = parent.data.columns.firstIndex(where: { $0.name == name }) {
                let col = table.column(withIdentifier: .init("c\(i)"))
                if col >= 0 { x = table.rect(ofColumn: col).minX + m.leftOffset }
            } else if m.leftColumn == nil {
                x = m.leftOffset
            }
            applyingMemory = true
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: x - insets.left, y: y - insets.top), size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
            applyingMemory = false
            remember()
        }

        /// Notes where the grid is now in its memory (`GridScrollView` calls it at every move of the view).
        func remember() {
            guard parent?.memoryKey != nil, pendingMemory == nil, !applyingMemory, let table,
                  let scroll = table.enclosingScrollView, scroll.window != nil, scroll.frame.height > 0 else { return }
            let clip = scroll.contentView, insets = clip.contentInsets
            var m = memory ?? GridMemory()
            let y = max(0, clip.bounds.minY + insets.top)
            let r = table.numberOfRows > 0 ? table.row(at: NSPoint(x: 0, y: y)) : -1
            if r >= 0 { m.topRow = r; m.topOffset = y - table.rect(ofRow: r).minY } else { m.topRow = 0; m.topOffset = 0 }
            let x = max(0, clip.bounds.minX + insets.left)
            let c = table.tableColumns.isEmpty ? -1 : table.column(at: NSPoint(x: x, y: max(0, y)))
            if c >= 0, let i = Int(table.tableColumns[c].identifier.rawValue.dropFirst()), table.tableColumns[c].identifier.rawValue != "#",
               i < parent.data.columns.count {
                m.leftColumn = parent.data.columns[i].name
                m.leftOffset = x - table.rect(ofColumn: c).minX
            } else {
                m.leftColumn = nil
                m.leftOffset = x
            }
            memory = m
        }

        func numberOfRows(in tableView: NSTableView) -> Int { data.rows.count }

        /// While the columns are made or fitted from code: their widths are not the person's.
        var sizingColumns = false

        /// A width the person set (a drag on the header's edge) is kept under the grid's key.
        func tableViewColumnDidResize(_ notification: Notification) {
            // Every resize (from code too) moves the cells the rows show.
            columnsChanged()
            guard !sizingColumns, let key = parent?.widthKey,
                  let col = notification.userInfo?["NSTableColumn"] as? NSTableColumn, col.identifier.rawValue != "#",
                  let i = Int(col.identifier.rawValue.dropFirst()), i < data.columns.count else { return }
            ColumnWidths.set(key, data.columns[i].name, col.width, persist: parent.persistWidths)
        }

        /// A double-click on a column's right edge: the column fits its name and its loaded values (a spreadsheet's
        /// auto-fit), and that width is kept as if dragged there.
        func fitColumn(_ index: Int) {
            guard let table, index >= 0, index < table.tableColumns.count else { return }
            let col = table.tableColumns[index]
            guard col.identifier.rawValue != "#", let i = Int(col.identifier.rawValue.dropFirst()), i < data.columns.count else { return }
            let empty = L("empty string")
            let samples = data.rows.prefix(5000).map { r -> String in
                let v = r.count > i ? (r[i] ?? "NULL") : ""
                return v.isEmpty && r.count > i && !data.metadata ? empty : v.replacingOccurrences(of: "\n", with: "↵ ")
            }
            col.width = GridMetrics.fitWidth(name: data.columns[i].name, samples: samples, font: font, marks: markRoom(i, data))
            // reported through tableViewColumnDidResize, and kept
        }

        /// Row views are reused like cells: a new row view for each row coming into view cost most of a scroll step
        /// (measured by the `grid-scroll` screenshot view: 28 ms a three-row step in 61 columns, 4.6 ms with reuse).
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            if let v = tableView.makeView(withIdentifier: GridRowView.reuseID, owner: self) as? GridRowView { fill(v, row: row); return v }
            let v = GridRowView()
            v.identifier = GridRowView.reuseID
            fill(v, row: row)
            ScrollPerf.shared.rowViewMade()
            return v
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            MainStallWatch.section("grid: cell fill") { cellView(tableView, viewFor: tableColumn, row: row) }
        }

        /// A cell has a view only while it is live (see `GridRowView`): the row shows every other cell.
        private func cellView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, live.contains(GridCellKey(row: row, id: tableColumn.identifier.rawValue)) else { return nil }
            let id = tableColumn.identifier
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? GridCell) ?? GridCell(identifier: id)
            cell.editDelegate = self
            cell.row = row
            cell.col = Int(id.rawValue.dropFirst()) ?? -1
            cell.rowSet = data.rowSet
            cell.apply(content(row: row, id: id.rawValue), target: self)
            return cell
        }

        /// What the cell of `row` in the table column `id` ("#" or "c<data column>") shows.
        func content(row: Int, id: String) -> GridCellContent {
            var c = GridCellContent(font: font)
            if id == "#" {
                c.text = "\(row + 1 + data.rowNumberOffset)"
                c.font = rowNumFont
                c.color = .tertiaryLabelColor
                c.alignment = .right
                return c
            }
            let ci = Int(id.dropFirst()) ?? 0
            c.bar = data.columnMarks[ci]?.colour?.soft
            let value: Cell = (row < data.rows.count && ci < data.rows[row].count) ? data.rows[row][ci] : nil
            if row < data.kinds.count, ci < data.kinds[row].count {
                let kind = data.kinds[row][ci]
                c.text = Self.oneLine(value ?? "")
                c.font = kind == .null ? italic : font
                c.color = Self.color(kind)
                if kind == .number || data.numberColumns.contains(ci) { c.alignment = numberAlignment }
                // Staged MongoDB edits: the same marks as a table's unsaved rows and cells.
                c.fill = data.deleted.contains(row) ? ValueColors.deletedFill
                    : data.edited[row]?.contains(ci) == true ? ValueColors.pendingFill : nil
                return c
            }
            // NULL, DEFAULT and the empty string each look their own way (italic, the empty string as a placeholder
            // so editing starts from nothing).
            switch GridCellLook.of(value, defaulted: data.defaulted[row]?.contains(ci) == true, metadata: data.metadata) {
            case .defaultValue:
                c.text = "DEFAULT"; c.font = italic; c.color = .systemPurple
            case .null:
                c.text = "NULL"; c.font = italic; c.color = .tertiaryLabelColor
            case .emptyString:
                c.placeholder = emptyPlaceholder
            case .blank:
                break
            case .text(let v):
                c.text = data.boolColumns.contains(ci) ? (BoolColumn.display(v) ?? v) : Self.oneLine(v)
            }
            if isNumberColumn(ci) { c.alignment = numberAlignment }
            // A value cut for display (over 300 characters) is edited in the Row panel: editing the cut text in place
            // would save it cut.
            c.editable = parent.editable && !data.readOnlyColumns.contains(ci) && !data.deleted.contains(row) && !Self.isCut(value)
            c.hasOut = data.outLinks.contains(ci)
            c.hasIn = data.inLinks.contains(ci)
            c.showOut = c.hasOut && value != nil
            c.showIn = c.hasIn && value != nil && !data.inserted.contains(row)
            let choice = data.choiceColumns.contains(ci) && parent.editable && !data.readOnlyColumns.contains(ci)
            c.hasChoice = choice
            c.showChoice = choice && !data.deleted.contains(row)
            // A value list replaces typing in place (a double-click or the chevron opens it).
            if choice { c.editable = false }
            c.fill = data.deleted.contains(row) ? ValueColors.deletedFill
                : data.inserted.contains(row) ? ValueColors.insertedFill
                : data.edited[row]?.contains(ci) == true ? ValueColors.pendingFill
                : row < data.heat.count && ci < data.heat[row].count ? data.heat[row][ci].flatMap(HeatColours.fill) : nil
            return c
        }

        /// Whether data column `i` is a number column (`GridData.numberColumns`; a boolean column never is).
        func isNumberColumn(_ i: Int) -> Bool { data.numberColumns.contains(i) && !data.boolColumns.contains(i) }

        /// A number column's title is aligned as its numbers; the others keep the header's natural alignment. Done when
        /// the data changes (a column can become one: its type read after the rows, another page of documents).
        func alignHeaders() {
            guard let table else { return }
            var changed = false
            for col in table.tableColumns where col.identifier.rawValue != "#" {
                guard let i = Int(col.identifier.rawValue.dropFirst()), i < data.columns.count else { continue }
                let a: NSTextAlignment = isNumberColumn(i) ? numberAlignment : .natural
                guard headerAlignments[col.identifier.rawValue] != a else { continue }
                headerAlignments[col.identifier.rawValue] = a
                col.headerCell.alignment = a
                col.headerCell.attributedStringValue = GridMetrics.headerTitle(data.columns[i].name, alignment: a, bar: data.columnMarks[i]?.colour != nil)
                changed = true
            }
            if changed { table.headerView?.needsDisplay = true }
        }

        // MARK: rows and live cells

        /// The columns as the rows lay their cells out; made again when a column is added, removed, moved or resized.
        private var geometry: GridColumnGeometry?

        func columnGeometry() -> GridColumnGeometry {
            if let geometry { return geometry }
            let cols = table?.tableColumns ?? []
            let h = table?.rowHeight ?? 0
            var x: CGFloat = 0, frames: [NSRect] = []
            for col in cols {
                frames.append(NSRect(x: x, y: 0, width: col.width, height: h))
                x += col.width
            }
            let g = GridColumnGeometry(ids: cols.map(\.identifier.rawValue), frames: frames)
            geometry = g
            return g
        }

        /// The columns changed: rows in view lay their cells out again now, the others when they are next used.
        func columnsChanged() {
            geometry = nil
            guard let table else { return }
            let g = columnGeometry()
            table.enumerateAvailableRowViews { rv, _ in (rv as? GridRowView)?.relayout(g) }
        }

        func tableViewColumnDidMove(_ notification: Notification) {
            columnsChanged()
            // A column dragged elsewhere: its order is kept, by the owner when it keeps one, otherwise in the grid's
            // memory (`GridMemory.columnOrder`); not one moved from code.
            guard !sizingColumns else { return }
            if let moved = parent?.callbacks.onColumnsMoved { moved(shownColumnOrder()); return }
            guard parent?.memoryKey != nil, pendingMemory == nil else { return }
            var m = memory ?? GridMemory()
            m.columnOrder = shownColumnOrder()
            memory = m
        }

        /// The row numbers stay first: their title is not dragged, and no column is dropped before it. -1 (the drag
        /// starting) is any column's but theirs.
        func tableView(_ tableView: NSTableView, shouldReorderColumn columnIndex: Int, toColumn newColumnIndex: Int) -> Bool {
            guard columnIndex >= 0, columnIndex < tableView.tableColumns.count else { return true }
            if tableView.tableColumns[columnIndex].identifier.rawValue == "#" { return false }
            return !(showRowNumbers && newColumnIndex == 0)
        }

        private var dateIDsKey = ""
        private var dateIDsFound: Set<String> = []
        /// The table columns ("c<data column>") whose values are dates: the first value of the column that is not
        /// empty, in its first rows, reads as one (`DateHint`), or is a MongoDB ObjectId (`GridData.kinds`), which
        /// holds the second it was made. Their cells show the date's card. Looked at again when the data changes.
        var dateIDs: Set<String> {
            let key = "\(data.version) \(data.rowSet) \(data.columns.count) \(data.rows.count)"
            if key == dateIDsKey { return dateIDsFound }
            dateIDsKey = key
            var found = Set<String>()
            if !data.metadata {
                for ci in data.columns.indices where !data.boolColumns.contains(ci) {
                    for (r, row) in data.rows.prefix(30).enumerated() where ci < row.count {
                        guard let v = row[ci], !v.isEmpty else { continue }
                        if DateHint.parse(v) != nil || (isObjectId(row: r, ci) && DateHint.objectId(v) != nil) { found.insert("c\(ci)") }
                        break
                    }
                }
            }
            dateIDsFound = found
            return found
        }

        /// The date the cell of `row` in the table column `id` is, when it is one.
        func dateMoment(row: Int, id: String) -> DateHint.Moment? {
            guard let ci = Int(id.dropFirst()), row >= 0, row < data.rows.count, ci < data.rows[row].count,
                  let v = data.rows[row][ci] else { return nil }
            return isObjectId(row: row, ci) ? DateHint.objectId(v) : DateHint.parse(v)
        }

        private func isObjectId(row: Int, _ ci: Int) -> Bool {
            row < data.kinds.count && ci < data.kinds[row].count && data.kinds[row][ci] == .objectId
        }

        /// Fills a row view with its row's cells.
        func fill(_ v: GridRowView, row: Int) {
            MainStallWatch.section("grid: cell fill") {
                let g = columnGeometry()
                v.grid = self
                v.configure(row: row, geometry: g, live: Set(live.filter { $0.row == row }.map(\.id)))
            }
        }

        /// Cells with a view of their own (see `GridRowView`): the one under the pointer when it has marks, and the one
        /// being edited.
        private(set) var live: Set<GridCellKey> = []
        private var hovered: GridCellKey?
        private var editing: GridCellKey?

        private func updateLive() {
            guard let table else { return }
            let new = Set([hovered, editing].compactMap { $0 }.filter { $0.row < table.numberOfRows })
            guard new != live else { return }
            let changed = new.symmetricDifference(live)
            live = new
            for r in Set(changed.map(\.row)) {
                (table.rowView(atRow: r, makeIfNecessary: false) as? GridRowView)?.setLive(Set(new.filter { $0.row == r }.map(\.id)))
            }
            // Loading the cells again gives a live one its view (asked for at once) and takes it from the others (a cell
            // the table was given no view for is not asked again by `view(atColumn:row:makeIfNecessary:)`).
            let g = columnGeometry()
            let cols = IndexSet(changed.compactMap { g.index[$0.id] })
            table.reloadData(forRowIndexes: IndexSet(changed.map(\.row)), columnIndexes: cols)
        }

        /// The whole value of a cell that does not show it all (wider than its column, or more than one line), for
        /// the pointer's tooltip; cut at 2,000 characters. Nil for the row number and for a value that fits.
        func tip(row: Int, column: Int) -> String? {
            guard let table, row >= 0, column >= 0, column < table.tableColumns.count else { return nil }
            let col = table.tableColumns[column], id = col.identifier.rawValue
            guard id != "#", let ci = Int(id.dropFirst()), row < data.rows.count, ci < data.rows[row].count,
                  let v = data.rows[row][ci], !v.isEmpty else { return nil }
            let fits = v.prefix(400).endIndex == v.endIndex && !v.contains(where: \.isNewline)
                && (v as NSString).size(withAttributes: [.font: font]).width <= col.width - 10
            if fits { return nil }
            let preview = v.prefix(2_000)
            return preview.endIndex == v.endIndex ? v : String(preview) + "…"
        }

        /// The pointer is over `p` (table coordinates), or left the grid.
        func hover(at p: NSPoint?) {
            guard let table else { return }
            var key: GridCellKey?
            if let p {
                let r = table.row(at: p), c = table.column(at: p)
                if r >= 0, c >= 0, c < table.tableColumns.count {
                    let id = table.tableColumns[c].identifier.rawValue
                    if content(row: r, id: id).hasMarks { key = GridCellKey(row: r, id: id) }
                }
            }
            guard key != hovered else { return }
            hovered = key
            updateLive()
        }

        /// The cell at (row, table column) gets a view to type into; false when it cannot be edited.
        func beginEdit(row: Int, column: Int) -> Bool {
            guard let table, column >= 0, column < table.tableColumns.count else { return false }
            let id = table.tableColumns[column].identifier.rawValue
            guard id != "#", content(row: row, id: id).editable else { return false }
            editing = GridCellKey(row: row, id: id)
            updateLive()
            return true
        }

        /// Opens the cell at (row, table column) read-only (`DataGrid.selectableCells`): a field over it holding the whole
        /// value, its text selected, that can be selected in part and copied but not changed. It goes as an edit does.
        @discardableResult func look(row: Int, column: Int) -> Bool {
            guard let table, row >= 0, row < data.rows.count, column >= 0, column < table.tableColumns.count else { return false }
            let id = table.tableColumns[column].identifier.rawValue
            guard id != "#", let ci = Int(id.dropFirst()), ci < data.rows[row].count else { return false }
            editing = GridCellKey(row: row, id: id)
            updateLive()
            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? GridCell else { endEdit(); return false }
            cell.beginEditing(readOnly: data.rows[row][ci] ?? "NULL")
            guard let f = cell.editor, table.window?.makeFirstResponder(f) == true else { cell.endEditing(); endEdit(); return false }
            f.selectText(nil)
            return true
        }

        func endEdit() {
            guard editing != nil else { return }
            editing = nil
            updateLive()
        }

        /// The rows are loaded again: no cell is live (a cell being edited stops, as it did when its view was reused).
        func dropLive() {
            hovered = nil
            editing = nil
            live = []
        }

        /// Whether a click at the cell (row, table column) types into it.
        func isEditable(row: Int, column: Int) -> Bool {
            guard let table, row >= 0, column >= 0, column < table.tableColumns.count else { return false }
            let id = table.tableColumns[column].identifier.rawValue
            return id != "#" && content(row: row, id: id).editable
        }

        /// The mark the row shows under `p` (table coordinates) in the cell (row, table column), if any.
        func mark(at p: NSPoint, row: Int, column: Int) -> GridMark? {
            guard let table, row >= 0, column >= 0, column < table.tableColumns.count else { return nil }
            let id = table.tableColumns[column].identifier.rawValue
            let c = content(row: row, id: id)
            guard c.hasMarks else { return nil }
            let f = table.frameOfCell(atColumn: column, row: row)
            let local = NSPoint(x: p.x - f.minX, y: p.y - f.minY)
            return GridMark.allCases.first { c.shows($0) && c.markFrame($0, f.size).contains(local) }
        }

        /// A click (or an accessibility press) on a mark the row shows: the cell gets its view, and its button is
        /// clicked, so it does what a click on the button does.
        @discardableResult
        func markClicked(_ mark: GridMark, row: Int, id: String) -> Bool {
            guard let table, let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == id }) else { return false }
            hovered = GridCellKey(row: row, id: id)
            updateLive()
            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? GridCell, let b = cell.button(mark) else { return false }
            b.performClick(nil)
            return true
        }

        /// What a cell shows of a value: its first 300 characters, line breaks as "↵ ". Only the shown part is looked
        /// at, so a long JSON or text value costs no more than a short one (`count` would walk all of it).
        static func oneLine(_ v: String) -> String {
            let cut = isCut(v)
            let shown = cut ? String(v.prefix(cellLimit)) : v
            let line = shown.contains("\n") ? shown.replacingOccurrences(of: "\n", with: "↵ ") : shown
            return cut ? line + "…" : line
        }

        /// Cells show at most this many characters of a value.
        nonisolated static let cellLimit = 300

        /// Whether a value is longer than a cell shows (in O(limit), whatever the value's length).
        static func isCut(_ v: Cell) -> Bool {
            guard let v, v.utf8.count > cellLimit else { return false }
            return v.prefix(cellLimit).endIndex != v.endIndex
        }

        private lazy var emptyPlaceholder = NSAttributedString(string: L("empty string"), attributes: [
            .font: italic, .foregroundColor: NSColor.quaternaryLabelColor])

        private lazy var italic = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)

        static func color(_ k: GridCellKind) -> NSColor {
            switch k {
            case .plain, .string: return ValueColors.ns(.string)
            case .missing, .null, .container, .other: return ValueColors.ns(.null)
            case .number: return ValueColors.ns(.number)
            case .bool: return ValueColors.ns(.bool)
            case .objectId: return ValueColors.ns(.objectId)
            case .date: return ValueColors.ns(.date)
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField, let cell = field.superview as? GridCell else { return }
            // The field goes once its own notification is over (a reload may also have reused the cell by then).
            DispatchQueue.main.async { [weak self] in
                if cell.editor === field { cell.endEditing() }
                self?.endEdit()
            }
            // A cell opened read-only (`look`) changes nothing.
            guard field.isEditable else { return }
            let row = cell.row, col = cell.col
            // The rows changed while the cell was being edited (another page, a reload): the text was typed for a
            // row that is not at this index any more, so it is dropped rather than written into whatever row is.
            guard cell.rowSet == data.rowSet, row < data.rows.count, col < data.rows[row].count else { return }
            let old = data.rows[row][col]
            let isDefault = data.defaulted[row]?.contains(col) == true
            let shown = isDefault ? "DEFAULT" : (old.map { $0.replacingOccurrences(of: "\n", with: "↵ ") } ?? "NULL")
            let new = field.stringValue
            // Leaving a cell untouched is no change (also when what it shows is not the value as stored).
            if new == shown || new == displayed(old, defaulted: isDefault) { return }
            let value: Cell = (new == "NULL" && old == nil && !isDefault) ? nil : new
            parent.callbacks.onEdit?(row, col, value)
        }

        /// The text a cell shows for `value` (see `tableView(_:viewFor:row:)`).
        private func displayed(_ value: Cell, defaulted: Bool) -> String {
            switch GridCellLook.of(value, defaulted: defaulted, metadata: data.metadata) {
            case .defaultValue: return "DEFAULT"
            case .null: return "NULL"
            case .emptyString, .blank: return ""
            case .text(let v):
                return Self.oneLine(v)
            }
        }

        // MARK: links

        @objc func chevronClicked(_ sender: NSButton) {
            guard let cell = sender.superview as? GridCell else { return }
            focusedColumn = cell.col
            if let table, !table.selectedRowIndexes.contains(cell.row) {
                table.selectRowIndexes(IndexSet(integer: cell.row), byExtendingSelection: false)
            }
            _ = openChoices(row: cell.row, col: cell.col)
        }

        /// The value list of (row, data column) at the cell: a menu for a boolean, a filtering list for an enum. False
        /// when the cell has none.
        func openChoices(row: Int, col: Int) -> Bool {
            guard let table, let list = parent.callbacks.valueChoices?(row, col), !list.isEmpty,
                  let tc = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "c\(col)" }) else { return false }
            let rect = table.frameOfCell(atColumn: tc, row: row)
            let choose = parent.callbacks.onChoose
            if data.boolColumns.contains(col) {
                let m = NSMenu()
                for (i, ch) in list.enumerated() {
                    if i > 0, ch.kind != .value, list[i - 1].kind == .value { m.addItem(.separator()) }
                    let item = NSMenuItem(title: ch.title, action: #selector(runMenuItem(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = MenuAction { choose?(row, col, ch) }
                    let current = row < data.rows.count && col < data.rows[row].count ? data.rows[row][col] : nil
                    if ch.kind == .value, BoolColumn.truth(current) == BoolColumn.truth(ch.value) { item.state = .on }
                    m.addItem(item)
                }
                m.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY), in: table)
            } else {
                ChoicePopover.show(list, current: row < data.rows.count && col < data.rows[row].count ? data.rows[row][col] : nil, relativeTo: rect, of: table) { ch in choose?(row, col, ch) }
            }
            return true
        }

        @objc func linkClicked(_ sender: NSButton) {
            guard let cell = sender.superview as? GridCell else { return }
            focusedColumn = cell.col
            follow(row: cell.row, col: cell.col, sender.tag == 1 ? .incoming : .outgoing, anchor: sender)
        }

        /// One place: go there; several: a menu under `anchor` (or under the cell).
        private func follow(row: Int, col: Int?, _ dir: GridLinkDirection, anchor: NSView?) {
            let items = parent.callbacks.links?(row, col, dir) ?? []
            let actionable = items.filter { !$0.isHeader && !$0.title.isEmpty }
            if actionable.isEmpty { NSSound.beep(); return }
            if actionable.count == 1 { actionable[0].action(); return }
            let m = NSMenu()
            add(items, to: m)
            if let anchor {
                m.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY + 2), in: anchor)
            } else if let table, let c = col.flatMap(tableColumnIndex) {
                let rect = table.frameOfCell(atColumn: c, row: row)
                m.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY), in: table)
            } else if let table {
                let rect = table.rect(ofRow: row)
                m.popUp(positioning: nil, at: NSPoint(x: rect.minX + 44, y: rect.maxY), in: table)
            }
        }

        /// The table column that shows data column `dataColumn`.
        func tableColumn(of dataColumn: Int) -> Int? { tableColumnIndex(dataColumn) }

        /// A cell opened read-only: Escape or Return gives the focus back to the grid (which ends it).
        func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
            guard let f = control as? NSTextField, !f.isEditable,
                  sel == #selector(NSResponder.cancelOperation(_:)) || sel == #selector(NSResponder.insertNewline(_:)) else { return false }
            if let table { table.window?.makeFirstResponder(table) }
            return true
        }

        private func tableColumnIndex(_ dataColumn: Int) -> Int? {
            table?.tableColumns.firstIndex { $0.identifier.rawValue == "c\(dataColumn)" }
        }

        /// The selected row's link in the focused column, or (that column has none) any of the row's.
        func followFocused(_ dir: GridLinkDirection) -> Bool {
            guard let table else { return false }
            let row = table.selectedRow >= 0 ? table.selectedRow : (table.selectedRowIndexes.first ?? -1)
            guard row >= 0 else { return false }
            let marked = dir == .outgoing ? data.outLinks : data.inLinks
            let col = focusedColumn.flatMap { marked.contains($0) ? $0 : nil }
            if let col, let c = tableColumnIndex(col), let cell = table.view(atColumn: c, row: row, makeIfNecessary: false) as? GridCell {
                follow(row: row, col: col, dir, anchor: dir == .outgoing ? cell.outButton : cell.inButton)
            } else {
                follow(row: row, col: col, dir, anchor: nil)
            }
            return true
        }

        private var menuPicture: NSView?

        /// Screenshot mode: the menu a right-click on the cell (`header` false) or on the column's title opens, as
        /// the grid builds it, drawn open in place.
        func drawMenu(row: Int, col: Int, header: Bool, highlight: String?) {
            guard let table, let c = tableColumnIndex(col) else { return }
            let menu = header ? headerMenu(column: c) : menu(for: row, column: c)
            let items = (menu?.items ?? []).map { i in i.isSeparatorItem ? GridMenuItem.separator : GridMenuItem(title: i.title, enabled: i.action != nil) }
            menuPicture?.removeFromSuperview()
            let host = NSHostingView(rootView: MenuPicture(items: items, highlight: highlight).fixedSize())
            let top = table.visibleRect.minY + (table.enclosingScrollView?.contentView.contentInsets.top ?? 0)
            let rect = header ? NSRect(x: table.rect(ofColumn: c).minX, y: top, width: 0, height: 0) : table.frameOfCell(atColumn: c, row: row)
            host.frame = NSRect(origin: NSPoint(x: rect.minX + 4, y: rect.maxY + 1), size: host.fittingSize)
            table.addSubview(host)
            menuPicture = host
        }

        /// Screenshot mode: the items of a cell's link menu drawn under the cell, as the open menu looks.
        func drawLinkMenu(row: Int, col: Int, _ dir: GridLinkDirection) {
            guard let table, let c = tableColumnIndex(col) else { return }
            let items = parent.callbacks.links?(row, col, dir) ?? []
            menuPicture?.removeFromSuperview()
            let host = NSHostingView(rootView: MenuPicture(items: items).fixedSize())
            let rect = table.frameOfCell(atColumn: c, row: row)
            host.frame = NSRect(origin: NSPoint(x: dir == .outgoing ? max(0, rect.maxX - 40) : rect.minX + 4, y: rect.maxY + 1), size: host.fittingSize)
            table.addSubview(host)
            menuPicture = host
        }

        func reveal(row: Int, column: Int?, center: Bool = false) -> Bool {
            guard let table, row >= 0, row < table.numberOfRows else { return false }
            applyingSelection = true
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            applyingSelection = false
            modelSelection = table.selectedRowIndexes
            let c = column.flatMap { tableColumnIndex($0) }
            if center, let clip = table.enclosingScrollView?.contentView {
                // The cell (or the row) to the middle of what is shown, as far as the grid's edges allow.
                let cell = c.map { table.frameOfCell(atColumn: $0, row: row) } ?? table.rect(ofRow: row)
                let shown = clip.documentVisibleRect
                var to = NSPoint(x: c == nil ? shown.minX : cell.midX - shown.width / 2, y: cell.midY - shown.height / 2)
                to = clip.constrainBoundsRect(NSRect(origin: to, size: clip.bounds.size)).origin
                clip.scroll(to: to)
                table.enclosingScrollView?.reflectScrolledClipView(clip)
                if c != nil { flash(table.frameOfCell(atColumn: c!, row: row), in: table) }
            } else {
                table.scrollRowToVisible(row)
                if let c { table.scrollColumnToVisible(c) }
            }
            if let column, c != nil { focusedColumn = column }
            table.window?.makeFirstResponder(table)
            return true
        }

        /// A ring round `rect` of the table that fades out: where Show in Grid brought the eye.
        private func flash(_ rect: NSRect, in table: NSTableView) {
            let ring = NSView(frame: rect.insetBy(dx: -1, dy: -1))
            ring.wantsLayer = true
            ring.layer?.borderColor = NSColor.controlAccentColor.cgColor
            ring.layer?.borderWidth = 2
            ring.layer?.cornerRadius = 4
            table.addSubview(ring)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.4; ring.animator().alphaValue = 0 }) {
                    MainActor.assumeIsolated { ring.removeFromSuperview() }
                }
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table, !applyingSelection else { return }
            ScrollPerf.shared.selectionChanged()
            modelSelection = table.selectedRowIndexes
            parent.callbacks.onSelect?(table.selectedRowIndexes)
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applyingSort, let sd = tableView.sortDescriptors.first, let key = sd.key, let i = Int(key) else { return }
            parent.callbacks.onSort?(i, sd.ascending)
        }

        @objc func doubleClicked(_ sender: Any?) {
            guard let table, table.clickedRow >= 0 else { return }
            if let f = parent.callbacks.onDoubleClickCell { f(table.clickedRow, clickedColumnIndex); return }
            if !parent.editable, parent.selectableCells { look(row: table.clickedRow, column: table.clickedColumn); return }
            if !parent.editable { parent.callbacks.onDoubleClick?(table.clickedRow); return }
            let col = table.clickedColumn
            guard col >= 0 else { return }
            let row = table.clickedRow
            if let ci = clickedColumnIndex, openChoices(row: row, col: ci) { return }
            if let ci = clickedColumnIndex, let items = parent.callbacks.choices?(row, ci), !items.isEmpty {
                let m = NSMenu()
                add(items, to: m)
                m.addItem(.separator())
                let type = NSMenuItem(title: L("Type a Value…"), action: #selector(typeValue(_:)), keyEquivalent: "")
                type.target = self
                type.representedObject = [row, col]
                m.addItem(type)
                let rect = table.frameOfCell(atColumn: col, row: row)
                m.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY), in: table)
                return
            }
            table.editColumn(col, row: row, with: nil, select: true)
        }

        @objc func typeValue(_ sender: NSMenuItem) {
            guard let table, let rc = sender.representedObject as? [Int], rc.count == 2 else { return }
            table.editColumn(rc[1], row: rc[0], with: nil, select: true)
        }

        // MARK: context menu actions

        func menu(for row: Int, column: Int) -> NSMenu {
            let m = NSMenu()
            func item(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
                let i = NSMenuItem(title: L(title), action: sel, keyEquivalent: key)
                i.target = self
                return i
            }
            m.addItem(item("Copy", #selector(copyCells)))
            if let table, column >= 0, column < table.tableColumns.count, let ci = Int(table.tableColumns[column].identifier.rawValue.dropFirst()),
               table.tableColumns[column].identifier.rawValue != "#" {
                // Several rows selected: the column's values of those rows only; otherwise of every row the grid holds.
                let several = targetRows.count > 1
                let all = several ? item("Copy Column Values", #selector(copySelectedColumn(_:))) : item("Copy All Column Values", #selector(copyColumn(_:)))
                all.representedObject = ci
                m.addItem(all)
            }
            if let custom = parent.callbacks.rowMenu {
                m.addItem(.separator())
                add(custom(targetRows, clickedColumnIndex), to: m)
                addTail(m)
                return m
            }
            m.addItem(item("Copy Rows as CSV", #selector(copyCSV)))
            m.addItem(item("Copy Rows as JSON", #selector(copyJSON)))
            if parent.callbacks.onCopySQL != nil { m.addItem(item("Copy Rows as INSERT", #selector(copyInsert))) }
            // The column the menu is for (a right-click's, or the one a picture names).
            let dataColumn = table.flatMap { t -> Int? in
                guard column >= 0, column < t.tableColumns.count, t.tableColumns[column].identifier.rawValue != "#" else { return nil }
                return Int(t.tableColumns[column].identifier.rawValue.dropFirst())
            }
            if let f = parent.callbacks.filterMenu, let ci = dataColumn {
                let items = f(targetRows, ci)
                if !items.isEmpty { m.addItem(.separator()); add(items, to: m) }
            }
            if parent.editable {
                m.addItem(.separator())
                if let f = parent.callbacks.cellMenu {
                    let items = f(targetRows, clickedColumnIndex)
                    if !items.isEmpty { add(items, to: m); m.addItem(.separator()) }
                } else {
                    m.addItem(item("Set NULL", #selector(setNull)))
                    m.addItem(item("Set Empty", #selector(setEmpty)))
                }
                if parent.callbacks.onDeleteRows != nil { m.addItem(item("Delete Row", #selector(deleteRows))) }
            }
            addTail(m)
            return m
        }

        private func addTail(_ m: NSMenu) {
            guard let tail = parent.callbacks.tailMenu?(), !tail.isEmpty else { return }
            m.addItem(.separator())
            add(tail, to: m)
        }

        func headerMenu(column: Int) -> NSMenu? {
            guard let f = parent.callbacks.headerMenu, let table, column >= 0, column < table.tableColumns.count else { return nil }
            let id = table.tableColumns[column].identifier.rawValue
            guard id != "#", let ci = Int(id.dropFirst()) else { return nil }
            let items = f(ci)
            if items.isEmpty { return nil }
            let m = NSMenu()
            add(items, to: m)
            return m
        }

        private func add(_ items: [GridMenuItem], to m: NSMenu) {
            for g in items {
                if g.title.isEmpty { m.addItem(.separator()); continue }
                if g.isHeader {
                    let h = NSMenuItem(title: g.title, action: nil, keyEquivalent: "")
                    h.isEnabled = false
                    m.addItem(h)
                    continue
                }
                if let kids = g.children {
                    let i = NSMenuItem(title: g.title, action: nil, keyEquivalent: "")
                    let sub = NSMenu(title: g.title)
                    add(kids, to: sub)
                    i.submenu = sub
                    m.addItem(i)
                    continue
                }
                // A dimmed item has no action (the menu validates it off) and says why in its tooltip.
                let i = NSMenuItem(title: g.title, action: g.enabled ? #selector(runMenuItem(_:)) : nil, keyEquivalent: "")
                i.target = self
                i.representedObject = MenuAction(g.action)
                i.toolTip = g.toolTip
                if let s = g.subtitle, !s.isEmpty { i.subtitle = s }
                m.addItem(i)
            }
        }

        @objc func runMenuItem(_ sender: NSMenuItem) { (sender.representedObject as? MenuAction)?.run() }

        var clickedColumnIndex: Int? {
            guard let table, table.clickedColumn >= 0 else { return nil }
            let id = table.tableColumns[table.clickedColumn].identifier.rawValue
            return id == "#" ? nil : Int(id.dropFirst())
        }

        var targetRows: IndexSet {
            guard let table else { return [] }
            if table.clickedRow >= 0 && !table.selectedRowIndexes.contains(table.clickedRow) { return [table.clickedRow] }
            return table.selectedRowIndexes
        }

        @objc func copyCells() {
            let rows = targetRows
            var lines: [String] = []
            if rows.count == 1, let r = rows.first, let c = clickedColumnIndex, r < data.rows.count, c < data.rows[r].count {
                lines = [data.rows[r][c] ?? "NULL"]
            } else {
                lines = rows.filter { $0 < data.rows.count }.map { r in data.rows[r].map { $0 ?? "NULL" }.joined(separator: "\t") }
            }
            DataGrid.copyPasteboard.clearContents()
            DataGrid.copyPasteboard.setString(lines.joined(separator: "\n"), forType: .string)
        }

        /// The clicked column's value in every row the grid holds (the loaded page), top to bottom, whatever is selected.
        @objc func copyColumn(_ sender: NSMenuItem) {
            guard let c = sender.representedObject as? Int else { return }
            let pb = DataGrid.copyPasteboard
            pb.clearContents()
            pb.setString(DataGrid.columnText(data.rows, column: c), forType: .string)
        }

        /// Copy Column Values: the column's value in each selected row, in the grid's order, written as `copyColumn` does.
        @objc func copySelectedColumn(_ sender: NSMenuItem) {
            guard let c = sender.representedObject as? Int else { return }
            let rows = targetRows.filter { $0 < data.rows.count }.map { data.rows[$0] }
            let pb = DataGrid.copyPasteboard
            pb.clearContents()
            pb.setString(DataGrid.columnText(rows, column: c), forType: .string)
        }

        @objc func copyCSV() {
            var out = CSVParser.line(data.columns.map(\.name), delimiter: ",")
            for r in targetRows where r < data.rows.count { out += CSVParser.line(data.rows[r].map { $0 ?? "" }, delimiter: ",") }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(out, forType: .string)
        }

        @objc func copyJSON() {
            let objs: [[String: Any]] = targetRows.compactMap { r in
                guard r < data.rows.count else { return nil }
                var o: [String: Any] = [:]
                for (i, c) in data.columns.enumerated() where i < data.rows[r].count { o[c.name] = data.rows[r][i] ?? NSNull() }
                return o
            }
            if let d = try? JSONSerialization.data(withJSONObject: objs, options: [.prettyPrinted, .sortedKeys]),
               let s = String(data: d, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(s, forType: .string)
            }
        }

        @objc func copyInsert() {
            guard let f = parent.callbacks.onCopySQL else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(f(targetRows), forType: .string)
        }

        @objc func setNull() { setValue(nil) }
        @objc func setEmpty() { setValue("") }
        private func setValue(_ v: Cell) {
            guard let c = clickedColumnIndex else { return }
            for r in targetRows { parent.callbacks.onEdit?(r, c, v) }
        }

        @objc func deleteRows() { parent.callbacks.onDeleteRows?(targetRows) }
    }
}

/// The grid's scroll view: times each scroll-wheel event it handles, for the performance report (`ScrollPerf`).
/// Also notes every move of its visible area (momentum the scroll view tracks itself, the scroller, keys).
final class GridScrollView: NSScrollView {
    private var origin = NSPoint.zero
    private var watching = false
    /// The grid's coordinator: told of every move, to keep where the grid is (`GridMemory`).
    weak var coordinator: DataGrid.Coordinator?

    override func scrollWheel(with event: NSEvent) {
        let t0 = CACurrentMediaTime()
        super.scrollWheel(with: event)
        ScrollPerf.shared.scrolled(self, event: event, ms: (CACurrentMediaTime() - t0) * 1000)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !watching else { return }
        watching = true
        contentView.postsBoundsChangedNotifications = true
        origin = contentView.bounds.origin
        NotificationCenter.default.addObserver(self, selector: #selector(clipMoved(_:)), name: NSView.boundsDidChangeNotification, object: contentView)
    }

    /// A press on a scroller goes to the scroller, also while an overlay scroller is faded out: AppKit then gives it
    /// to the rows under it (the horizontal scroller lies over the last rows in view), so a drag meant to move the grid
    /// across selected rows instead, one more at every step, each selection redrawing the Row panel. Only where the
    /// grid can scroll that way; the price is that the scroller's strip (17 pt) of the last row or column in view
    /// takes no clicks of its own: scrolling a little brings it out from under the scroller.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        if let doc = documentView {
            let clip = contentView.bounds
            for (bar, scrolls) in [(horizontalScroller, doc.frame.width > clip.width + 0.5), (verticalScroller, doc.frame.height > clip.height + 0.5)] {
                guard scrolls, let bar, !bar.isHidden, bar.superview === self, bar.frame.contains(p) else { continue }
                return bar.hitTest(p) ?? bar
            }
        }
        return super.hitTest(point)
    }

    private func refreshColumns() {
        guard let table = coordinator?.table, table.numberOfColumns > 72 else { return }
        table.enumerateAvailableRowViews { row, _ in (row as? GridRowView)?.updateViewport() }
    }

    override func tile() {
        super.tile()
        refreshColumns()
    }

    @objc private func clipMoved(_ n: Notification) {
        let now = contentView.bounds.origin
        ScrollPerf.shared.moved(self, from: origin, to: now)
        if now.x != origin.x { refreshColumns() }
        origin = now
        coordinator?.remember()
    }
}

final class GridTableView: NSTableView {
    weak var coordinator: DataGrid.Coordinator?

    /// The colour of the lines between columns (what `gridColor` was with the table's own lines).
    static var lineColor: NSColor { NSColor.separatorColor.withAlphaComponent(0.15) }

    /// Below the last row: the lines between columns go on to the bottom, as the table's own lines did.
    override func drawBackground(inClipRect clipRect: NSRect) {
        super.drawBackground(inClipRect: clipRect)
        Self.lineColor.setFill()
        for i in columnIndexes(in: clipRect) {
            let r = rect(ofColumn: i)
            NSRect(x: r.maxX - 1, y: clipRect.minY, width: 1, height: clipRect.height).fill()
        }
    }

    /// A cell is typed into through a text field put over it for the time of the edit (see `GridCell`).
    override func editColumn(_ column: Int, row: Int, with event: NSEvent?, select: Bool) {
        guard coordinator?.beginEdit(row: row, column: column) ?? false else { return }
        let cell = view(atColumn: column, row: row, makeIfNecessary: true) as? GridCell
        if let cell {
            guard cell.editable else { coordinator?.endEdit(); return }
            cell.beginEditing()
        }
        super.editColumn(column, row: row, with: event, select: select)
        // The cell got its view just now (see `GridRowView`): the table leaves itself the first responder then, so the
        // field is made the one being typed in (its text selected, as the table does).
        if let f = cell?.editor, f.currentEditor() == nil {
            window?.makeFirstResponder(f)
            if !select { f.currentEditor()?.selectedRange = NSRange(location: f.stringValue.utf16.count, length: 0) }
        }
    }

    /// The entry a key picks in a boolean cell's list (`ValueChoices.booleanKey`, on the list the cell offers).
    static func booleanPick(_ key: String, list: [ValueChoice], current: Cell) -> ValueChoice? {
        let values = list.filter { $0.kind == .value }
        guard values.count == 2 else { return nil }
        switch key.lowercased() {
        case "t": return values[0]
        case "f": return values[1]
        case "n": return list.first { $0.kind == .null }
        case " ": return BoolColumn.truth(current) == true ? values[1] : values[0]
        default: return nil
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        let r = row(at: p)
        guard r >= 0, let c = coordinator else { return nil }
        // Let clickedRow/clickedColumn reflect the right-click.
        _ = super.menu(for: event)
        // A right-click on a row outside the selection selects that row, so the menu is plainly about the row under
        // the pointer; inside the selection it keeps the selection and the menu is about all of it.
        if !selectedRowIndexes.contains(r) { selectRowIndexes([r], byExtendingSelection: false) }
        return c.menu(for: r, column: column(at: p))
    }

    @objc func paste(_ sender: Any?) { coordinator?.parent.callbacks.onPaste?() }


    /// The pointer's cell gets a view of its own while it has marks (see `GridRowView`).
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverArea == nil else { return }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        hoverArea = a
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let p = convert(event.locationInWindow, from: nil)
        coordinator?.hover(at: p)
        updateTip(at: p)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        coordinator?.hover(at: nil)
        updateTip(at: nil)
    }

    /// The tooltip of the pointer's cell: one tooltip rectangle, moved to the cell under the pointer when that cell
    /// does not show its whole value (`Coordinator.tip`), so the system shows the value after its usual delay.
    private var tipCell: (row: Int, column: Int)?
    private var tipTag: NSView.ToolTipTag?
    private var tipText = ""

    private func updateTip(at p: NSPoint?) {
        var cell: (row: Int, column: Int)?
        if let p { let r = row(at: p), c = column(at: p); if r >= 0, c >= 0 { cell = (r, c) } }
        if cell?.row == tipCell?.row, cell?.column == tipCell?.column { return }
        tipCell = cell
        if let t = tipTag { removeToolTip(t); tipTag = nil }
        guard let cell, let text = coordinator?.tip(row: cell.row, column: cell.column) else { return }
        tipText = text
        tipTag = addToolTip(frameOfCell(atColumn: cell.column, row: cell.row), owner: self, userData: nil)
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        tipText
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let c = column(at: p), r = row(at: p)
        // A mark the row shows (no button there yet: the pointer came without moving, after a scroll): what a click on
        // its button does.
        if event.clickCount == 1, let co = coordinator, let mark = co.mark(at: p, row: r, column: c) {
            co.markClicked(mark, row: r, id: tableColumns[c].identifier.rawValue)
            return
        }
        if c >= 0, c < tableColumns.count, let i = Int(tableColumns[c].identifier.rawValue.dropFirst()), tableColumns[c].identifier.rawValue != "#" {
            coordinator?.focusedColumn = i
        }
        // A click on a cell of the row that was already the selection types into it, as a click on an editable text
        // field in a selected row of a table does (the cells draw their text and have no field until then).
        let wasSelected = r >= 0 && selectedRowIndexes == IndexSet(integer: r)
        super.mouseDown(with: event)
        guard event.clickCount == 1, wasSelected, c >= 0, selectedRowIndexes == IndexSet(integer: r),
              let up = window?.mouseLocationOutsideOfEventStream, column(at: convert(up, from: nil)) == c, row(at: convert(up, from: nil)) == r,
              coordinator?.isEditable(row: r, column: c) == true, (view(atColumn: c, row: r, makeIfNecessary: false) as? GridCell)?.editor == nil else { return }
        editColumn(c, row: r, with: event, select: false)
    }

    @objc func undo(_ sender: Any?) { coordinator?.parent.callbacks.onUndo?() }

    /// Without `onUndo` the grid is skipped for Undo, which goes on along the responder chain.
    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(undo(_:)) { return coordinator?.parent.callbacks.onUndo != nil }
        return super.responds(to: selector)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) { return coordinator?.parent.callbacks.canUndo?() ?? false }
        if item.action == #selector(paste(_:)) { return coordinator?.parent.callbacks.onPaste != nil }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117, let c = coordinator, c.parent.editable, !selectedRowIndexes.isEmpty {
            c.parent.callbacks.onDeleteRows?(selectedRowIndexes)
            return
        }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "c" {
            coordinator?.copyCells()
            return
        }
        if event.keyCode == 53, let f = coordinator?.parent.callbacks.onEscape {
            f()
            return
        }
        // A boolean cell: space toggles, t / f / n choose; Return (or ⌥↓) on any cell with a value list opens it.
        if let c = coordinator, c.parent.editable, selectedRowIndexes.count == 1, let row = selectedRowIndexes.first,
           let col = c.focusedColumn, c.data.choiceColumns.contains(col), !event.modifierFlags.contains(.command) {
            let chars = event.charactersIgnoringModifiers ?? ""
            if c.data.boolColumns.contains(col), let list = c.parent.callbacks.valueChoices?(row, col),
               let pick = Self.booleanPick(chars, list: list, current: row < c.data.rows.count && col < c.data.rows[row].count ? c.data.rows[row][col] : nil) {
                c.parent.callbacks.onChoose?(row, col, pick)
                return
            }
            if event.keyCode == 36 || event.keyCode == 76 || (event.keyCode == 125 && event.modifierFlags.contains(.option)) {
                if c.openChoices(row: row, col: col) { return }
            }
        }
        // Return on a grid whose cells open read-only: the focused cell opens.
        if event.keyCode == 36 || event.keyCode == 76, let c = coordinator, !c.parent.editable, c.parent.selectableCells,
           selectedRowIndexes.count == 1, let row = selectedRowIndexes.first, let col = c.focusedColumn ?? (c.data.columns.isEmpty ? nil : 0),
           let tc = c.tableColumn(of: col) {
            c.look(row: row, column: tc)
            return
        }
        // Return on a read-only grid with a cell action (MongoDB): what a double-click on the focused cell does.
        if event.keyCode == 36 || event.keyCode == 76, let c = coordinator, !c.parent.editable,
           let f = c.parent.callbacks.onDoubleClickCell, selectedRowIndexes.count == 1, let row = selectedRowIndexes.first {
            f(row, c.focusedColumn)
            return
        }
        super.keyDown(with: event)
    }
}

/// Column headers with the owner's menu (flatten a column, sort).
final class GridHeaderView: NSTableHeaderView {
    weak var coordinator: DataGrid.Coordinator?

    /// The column whose right edge is within the resize zone of `p` (the zone AppKit resizes from), or nil.
    func columnEdge(at p: NSPoint) -> Int? {
        guard let table = tableView else { return nil }
        for i in 0..<table.numberOfColumns where abs(headerRect(ofColumn: i).maxX - p.x) <= 4 { return i }
        return nil
    }

    /// Over the titles, the bar of each column's mark (`GridData.columnMarks`).
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let table = tableView, let marks = coordinator?.data.columnMarks, !marks.isEmpty else { return }
        for (k, col) in table.tableColumns.enumerated() {
            guard let i = Int(col.identifier.rawValue.dropFirst()), let colour = marks[i]?.colour else { continue }
            let r = headerRect(ofColumn: k)
            colour.mark.setFill()
            NSRect(x: r.minX, y: r.minY, width: GridCellContent.barWidth, height: r.height).fill()
        }
    }

    /// A double-click on a column's right edge fits the column to its content.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let i = columnEdge(at: convert(event.locationInWindow, from: nil)) {
            coordinator?.fitColumn(i)
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let col = column(at: convert(event.locationInWindow, from: nil))
        return coordinator?.headerMenu(column: col) ?? super.menu(for: event)
    }
}

/// A closure carried by a menu item.
final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

final class GridCell: NSTableCellView {
    var row = 0
    var col = 0
    /// The grid's `rowSet` when this cell was filled.
    var rowSet = 0
    /// Whether a double-click or a click in the selected row types into the cell.
    var editable = false
    /// Gets the edit when the cell's text field ends editing (the grid's coordinator).
    weak var editDelegate: NSTextFieldDelegate?
    /// Room kept for the marks (see `setLinks`).
    private var leadingInset: CGFloat = 5
    private var trailingInset: CGFloat = 4
    private var madeOut: NSButton?
    private var madeIn: NSButton?
    private var madeChevron: NSButton?
    /// Room for the value list's chevron (`setChoice`).
    private var choiceInset: CGFloat = 0

    /// What the cell shows. Not a text field (one per cell cost most of the time a row took to come into view: its
    /// layout and its cell's set-up; a field is made only while the cell is being edited) and not drawn by the view
    /// either: AppKit drew every cell of the grid again on each step of a horizontal scroll (all 1,530 cells of a
    /// 50-column table, those out of view too), and drew a new row's cells after the frame that showed the row, so a
    /// fast scroll showed cells with only their buttons. The text is a Core Animation text layer of the cell's own: it
    /// changes only when the text, the cell's size or its appearance does, and a change is part of the same
    /// transaction as the row it shows in.
    private(set) var string = ""
    private var font: NSFont = CodeFont.grid
    private var color: NSColor = .labelColor
    private var alignment: NSTextAlignment = .left
    private var placeholder: NSAttributedString?
    /// The field while the cell is being edited (`beginEditing`), nil otherwise.
    private(set) var editor: NSTextField?
    private let textLayer = CATextLayer()

    static let outSymbol = "arrow.right.circle"
    static let inSymbol = "arrow.turn.down.right"

    /// The foreign-key arrow (right edge) and the "referenced by" mark (left edge), made the first time a cell of a
    /// column that has them needs them. A column that has one keeps its room in every cell, so text never moves when
    /// a cell shows or hides it.
    var outButton: NSButton { madeOut ?? makeButton(out: true) }
    var inButton: NSButton { madeIn ?? makeButton(out: false) }

    /// Laid out by hand, with no constraints and no hidden buttons: every row in view has a cell for every column
    /// (NSTableView makes them all, not only the columns in view), so each cell must be cheap to make, to fill and
    /// to lay out. With constraints and two buttons per cell, 30 rows of 200 columns took about 4 s per layout.
    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true
        // No implicit animation: the text changes with the row it is in, never fades or slides.
        textLayer.actions = ["contents": NSNull(), "string": NSNull(), "bounds": NSNull(), "position": NSNull(),
                             "frame": NSNull(), "hidden": NSNull(), "foregroundColor": NSNull(), "contentsScale": NSNull(),
                             "font": NSNull(), "fontSize": NSNull(), "alignmentMode": NSNull()]
        textLayer.isWrapped = false
        textLayer.truncationMode = .end
        layer?.addSublayer(textLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// On screen the view draws nothing itself (the text is `textLayer`, the marks are buttons).
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    /// Drawing into a context of its own (`cacheDisplay`, printing), which does not render the text layer: the text
    /// as the layer shows it.
    override func draw(_ dirtyRect: NSRect) {
        guard editor == nil else { return }
        let r = textFrame.insetBy(dx: 2, dy: 0)
        guard r.width > 0 else { return }
        if string.isEmpty {
            placeholder?.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        (Self.fitting(string, width: r.width, font: font) as NSString).draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                                                            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    /// Shows `c` (see `GridCellContent`); `target` gets the marks' clicks.
    func apply(_ c: GridCellContent, target: AnyObject) {
        show(c.text, font: c.font, color: c.color, alignment: c.alignment, placeholder: c.placeholder)
        editable = c.editable
        setLinks(out: c.hasOut, showOut: c.showOut, in: c.hasIn, showIn: c.showIn, target: target)
        setChoice(c.hasChoice, show: c.showChoice, target: target)
        setFill(c.fill)
    }

    /// The button of a mark the cell shows, or nil.
    func button(_ mark: GridMark) -> NSButton? {
        switch mark {
        case .out: return madeOut.flatMap { $0.isHidden ? nil : $0 }
        case .incoming: return madeIn.flatMap { $0.isHidden ? nil : $0 }
        case .chevron: return madeChevron.flatMap { $0.isHidden ? nil : $0 }
        }
    }

    /// Sets what the cell shows; the text layer changes only when something changed.
    func show(_ s: String, font f: NSFont, color c: NSColor, alignment a: NSTextAlignment = .left, placeholder p: NSAttributedString? = nil) {
        guard s != string || f != font || c != color || a != alignment || p != placeholder else { return }
        string = s; font = f; color = c; alignment = a; placeholder = p
        ScrollPerf.shared.cellTextChanged()
        applyText()
    }

    /// The text's frame: where the field goes while editing, and where the text is (2 pt in, as a field draws it).
    private var textFrame: NSRect {
        let b = bounds
        let size = font.pointSize
        if measured.size != size || measured.height == 0 { measured = (size, Self.fieldHeight(font)) }
        let h = measured.height
        return NSRect(x: leadingInset, y: ((b.height - h) / 2).rounded(), width: max(0, b.width - leadingInset - trailingInset - choiceInset), height: h)
    }

    /// A borderless single-line field's height for a font (measured once per font, as the field measured itself).
    /// Asked for every cell a row shows: the fonts last asked for are found by identity first (hashing an NSFont for
    /// the dictionary was a share of the row panel's and the grid's stalls in a person's samples).
    private static var heights: [NSFont: CGFloat] = [:]
    private static var recentHeights: [(font: NSFont, height: CGFloat)] = []
    static func fieldHeight(_ font: NSFont) -> CGFloat {
        if let hit = recentHeights.first(where: { $0.font === font }) { return hit.height }
        let h = measuredHeight(font)
        recentHeights.insert((font, h), at: 0)
        if recentHeights.count > 8 { recentHeights.removeLast() }
        return h
    }

    private static func measuredHeight(_ font: NSFont) -> CGFloat {
        if let h = heights[font] { return h }
        let f = NSTextField(labelWithString: "Xg")
        f.font = font
        f.cell?.usesSingleLineMode = true
        let h = ceil(f.intrinsicContentSize.height)
        heights[font] = h
        return h
    }

    /// The text last handed to the text layer, and whether the layer still has to render it (checks: a cell in view
    /// whose text is not rendered shows empty).
    private(set) var drawnString: String?
    var textPending: Bool { textLayer.needsDisplay() }

    /// Puts the text (or the placeholder) into the text layer: its frame, its scale, the colours resolved in the
    /// cell's appearance (a layer does not follow the appearance by itself).
    private func applyText() {
        MainStallWatch.section("grid: cell text") {
            let r = textFrame.insetBy(dx: 2, dy: 0)
            textLayer.frame = r
            textLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            textLayer.isHidden = editor != nil
            drawnString = string
            guard r.width > 0 else { textLayer.string = nil; return }
            textLayer.alignmentMode = alignment == .right ? .right : alignment == .center ? .center : .left
            // A plain string with the layer's own font and colour: with an attributed string, a text layer draws
            // nothing at all when the text needs truncating (seen: enum values wider than their column were blank).
            let shown = string.isEmpty ? placeholder?.string ?? "" : string
            let attrs = string.isEmpty && placeholder?.length ?? 0 > 0 ? placeholder?.attributes(at: 0, effectiveRange: nil) ?? [:] : [:]
            let f = attrs[.font] as? NSFont ?? font
            let c = attrs[.foregroundColor] as? NSColor ?? color
            textLayer.font = f
            textLayer.fontSize = f.pointSize
            effectiveAppearance.performAsCurrentDrawingAppearance { textLayer.foregroundColor = c.cgColor }
            textLayer.string = shown.isEmpty ? nil : Self.fitting(shown, width: r.width, font: f)
        }
    }

    /// At most what can show in `width`: a cell of 200 pt never shows 300 characters, and truncating a long line to the
    /// cell's width was most of the time a long value took to draw. No glyph is narrower than 0.15 em, so the text cut
    /// to `width / 0.15 em` characters still fills the cell; the cut is marked with "…" (the line is truncated again to
    /// the width, which puts its own "…" when even the cut text does not fit).
    static func fitting(_ s: String, width: CGFloat, font: NSFont) -> String {
        let limit = max(1, Int((width / (font.pointSize * 0.15)).rounded(.up)) + 1)
        guard s.utf16.count > limit, s.count > limit else { return s }
        return String(s.prefix(limit)) + "…"
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyText()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyText()
    }

    /// Puts a text field over the cell, holding what it shows, for the table to edit (`GridTableView.editColumn`).
    /// `readOnly`: the text to show, selectable and not editable (`DataGrid.selectableCells`); nil: an edit.
    func beginEditing(readOnly: String? = nil) {
        guard editor == nil else { return }
        let f = NSTextField()
        f.isBordered = false
        f.drawsBackground = false
        f.lineBreakMode = .byTruncatingTail
        f.cell?.usesSingleLineMode = true
        f.font = font
        f.alignment = alignment
        f.textColor = color
        f.stringValue = readOnly ?? string
        f.placeholderAttributedString = placeholder
        f.isEditable = readOnly == nil
        f.isSelectable = true
        f.delegate = editDelegate
        f.frame = textFrame
        addSubview(f)
        textField = f
        editor = f
        textLayer.isHidden = true
    }

    /// Takes the field away (the edit was handed over in `controlTextDidEndEditing`).
    func endEditing() {
        guard let f = editor else { return }
        editor = nil
        textField = nil
        f.delegate = nil
        f.removeFromSuperview()
        textLayer.isHidden = false
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        endEditing()
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .cell }
    override func accessibilityValue() -> Any? { string.isEmpty ? placeholder?.string ?? "" : string }
    override func accessibilityLabel() -> String? { string.isEmpty ? placeholder?.string : string }
    override func isAccessibilityElement() -> Bool { true }

    private func makeButton(out: Bool) -> NSButton {
        let mark: GridMark = out ? .out : .incoming
        let label = mark.label
        let b = NSButton()
        b.image = mark.image
        b.isBordered = false
        b.imagePosition = .imageOnly
        b.tag = out ? 0 : 1
        b.toolTip = label
        b.setAccessibilityLabel(label)
        b.isHidden = true
        addSubview(b)
        if out { madeOut = b } else { madeIn = b }
        tint()
        needsLayout = true
        return b
    }

    /// The text's height for its font, measured once per font.
    private var measured: (size: CGFloat, height: CGFloat) = (0, 0)

    override func layout() {
        super.layout()
        if textFrame.insetBy(dx: 2, dy: 0) != textLayer.frame { applyText() }
        let b = bounds
        editor?.frame = textFrame
        madeChevron?.frame = NSRect(x: b.width - trailingInset - choiceInset + 1, y: 0, width: 13, height: b.height)
        madeOut?.frame = NSRect(x: b.width - 3 - 15, y: 0, width: 15, height: b.height)
        madeIn?.frame = NSRect(x: 4, y: 0, width: 15, height: b.height)
    }

    /// `out` / `in`: the column has the mark (room is kept); `showOut` / `showIn`: this cell shows it.
    func setLinks(out: Bool, showOut: Bool, in incoming: Bool, showIn: Bool, target: AnyObject) {
        let lead: CGFloat = incoming ? 23 : 5, trail: CGFloat = out ? 20 : 4
        if lead != leadingInset || trail != trailingInset { leadingInset = lead; trailingInset = trail; needsLayout = true }
        if showOut || madeOut != nil { outButton.isHidden = !showOut }
        if showIn || madeIn != nil { inButton.isHidden = !showIn }
        for b in [madeOut, madeIn].compactMap({ $0 }) where b.target !== target {
            b.target = target
            b.action = #selector(DataGrid.Coordinator.linkClicked(_:))
        }
    }

    /// `column`: the column has a value list (room is kept); `show`: this cell shows the chevron that opens it.
    func setChoice(_ column: Bool, show: Bool, target: AnyObject) {
        let inset: CGFloat = column ? 14 : 0
        if inset != choiceInset { choiceInset = inset; needsLayout = true }
        guard column || madeChevron != nil else { return }
        if madeChevron == nil {
            let label = GridMark.chevron.label
            let b = NSButton()
            b.image = GridMark.chevron.image
            b.isBordered = false
            b.imagePosition = .imageOnly
            b.toolTip = label
            b.setAccessibilityLabel(label)
            addSubview(b)
            madeChevron = b
            needsLayout = true
            tint()
        }
        madeChevron?.isHidden = !show
        if let b = madeChevron, b.target !== target {
            b.target = target
            b.action = #selector(DataGrid.Coordinator.chevronClicked(_:))
        }
    }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { tint() } } }

    /// A staged change's colour behind the cell (deleted, inserted, edited), or nil.
    func setFill(_ color: NSColor?) {
        if color == nil, layer?.backgroundColor == nil { return }
        wantsLayer = true
        layer?.backgroundColor = color?.cgColor
    }

    /// Grey (out) and teal (in) in a plain row; the selection's text colour on an emphasised one (not drawn: Palette).
    private func tint() {
        let selected = backgroundStyle == .emphasized
        madeOut?.contentTintColor = selected ? .alternateSelectedControlTextColor : GridMark.out.tint
        madeIn?.contentTintColor = selected ? .alternateSelectedControlTextColor : GridMark.incoming.tint
        madeChevron?.contentTintColor = selected ? .alternateSelectedControlTextColor : GridMark.chevron.tint
    }
}


extension GridTableView {
    /// The colour a row view shows behind its cells: of the layers in its tree (its own layer, the sublayers AppKit or
    /// the row adds, a subview's layer), the last one drawn that covers the whole row with an opaque background colour,
    /// as Core Animation composites them (a sublayer over its parent, later siblings over earlier ones). Its own layer's
    /// colour alone is not what the screen shows when a layer over it has a colour of its own.
    static func shownBackground(_ v: NSView) -> CGColor? {
        guard let root = v.layer else { return nil }
        let whole = root.bounds.insetBy(dx: 0.5, dy: 0.5)
        var shown: CGColor?
        func walk(_ l: CALayer) {
            guard !l.isHidden, l.opacity > 0.99 else { return }
            if let c = l.backgroundColor, c.alpha > 0.99, root.convert(l.bounds, from: l).contains(whole) { shown = c }
            l.sublayers?.forEach(walk)
        }
        walk(root)
        return shown
    }

    /// The rows in view whose background is not the one of their row's parity (checks): each as its row, the row the
    /// row view was last filled for, and which of the two alternating colours it shows (0, 1, or -1 for another one),
    /// read as the screen composites the row's layers (`shownBackground`). Selected rows are left out (they show the
    /// selection).
    func stripeMismatches() -> (checked: Int, wrong: [(row: Int, filled: Int, shows: Int)]) {
        let range = rows(in: visibleRect)
        var checked = 0, wrong: [(Int, Int, Int)] = []
        guard range.length > 0 else { return (0, []) }
        for r in range.location..<(range.location + range.length) {
            guard let v = rowView(atRow: r, makeIfNecessary: false) as? GridRowView, !v.isSelected, let shown = Self.shownBackground(v) else { continue }
            var colours: [CGColor] = []
            v.effectiveAppearance.performAsCurrentDrawingAppearance {
                colours = [GridRowView.stripe(0).cgColor, GridRowView.stripe(1).cgColor]
            }
            func same(_ a: CGColor, _ b: CGColor) -> Bool {
                guard let s = CGColorSpace(name: CGColorSpace.sRGB), let x = a.converted(to: s, intent: .defaultIntent, options: nil),
                      let y = b.converted(to: s, intent: .defaultIntent, options: nil), let p = x.components, let q = y.components, p.count == q.count else { return false }
                return zip(p, q).allSatisfy { abs($0 - $1) < 0.004 }
            }
            checked += 1
            let shows = colours.firstIndex { same($0, shown) } ?? -1
            if shows != r % 2 { wrong.append((r, v.filledRow, shows)) }
        }
        return (checked, wrong)
    }
}
