import AppKit
import SwiftUI

/// The data grid. Offline, with a grid in an off-screen window (never shown):
/// - Copy All Column Values: the text is the column's value in every row the grid holds, in order, one per line, NULL
///   as "NULL", no header; a right-click on a cell offers it and copies that column whatever rows are selected (into
///   a private pasteboard, not the clipboard); the row-number column does not offer it;
/// - the column titles are bold, and a column is wide enough for its bold title and the sort indicator.
enum SelfTestGrid {
    /// NIU_GRID_BENCHMARK=1 measures layer updates on a wide row, excluding window layout and drawing.
    @MainActor private static func benchmark() {
        let ids = (0..<200).map { "c\($0)" }
        let frames = ids.indices.map { NSRect(x: $0 * 100, y: 0, width: 100, height: 22) }
        let g = GridColumnGeometry(ids: ids, frames: frames)
        let row = GridRowView(frame: NSRect(x: 0, y: 0, width: 20000, height: 22))
        let cells = [ids.map { GridCellContent(text: $0) }, ids.map { GridCellContent(text: "v" + $0) }]
        row.configure(row: 0, geometry: g, contents: cells[0], live: [])
        for _ in 0..<6 {
            let t0 = CACurrentMediaTime()
            for i in 0..<100 { row.setLive([ids[i]]) }
            let t1 = CACurrentMediaTime()
            row.setLive([])
            for i in 1...30 { row.configure(row: i, geometry: g, contents: cells[i % 2], live: []) }
            let t2 = CACurrentMediaTime()
            print("PERF 200 columns, 100 hover changes, 30 row changes (ms)", (t1 - t0) * 1000, (t2 - t1) * 1000, row.cellCount)
        }
    }

    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        if ProcessInfo.processInfo.environment["NIU_GRID_BENCHMARK"] == "1" { benchmark() }
        let small: [[Cell]] = [["1", "a"], [nil, "b"], ["3", nil], ["4"]]
        check(DataGrid.columnText(small, column: 1) == "a\nb\nNULL\n" && DataGrid.columnText(small, column: 0) == "1\nNULL\n3\n4",
              "grid: Copy All Column Values writes one value per row, NULL as NULL, no header")

        var rows: [[Cell]] = (0..<25).map { i in ["\(i)", i % 4 == 0 ? nil : "value \(i)", "x"] }
        let preview = String(repeating: "e\u{301}", count: 2_000)
        rows[23][2] = preview
        rows[24][2] = preview + "more"
        let long = "customer_shipping_address_line_2"
        let data = GridData(columns: [ColumnInfo(name: "id", typeName: "int"), ColumnInfo(name: "note", typeName: "text"),
                                      ColumnInfo(name: long, typeName: "text")], rows: rows, version: 1)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DataGrid(data: data, selection: IndexSet([2, 3])).frame(width: 900, height: 700))
        defer { window.contentView = nil; window.close() }
        var table: GridTableView?
        let end = Date().addingTimeInterval(5)
        while table == nil || (table?.numberOfRows ?? 0) == 0, Date() < end {
            window.contentView?.layoutSubtreeIfNeeded()
            func walk(_ v: NSView) { if table == nil, let t = v as? GridTableView { table = t }; v.subviews.forEach(walk) }
            if let c = window.contentView { walk(c) }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard let table, table.numberOfRows == 25, table.numberOfColumns == 4 else { check(false, "grid: the off-screen grid is made"); return }
        check(table.coordinator?.tip(row: 0, column: 3) == nil && table.coordinator?.tip(row: 23, column: 3) == preview
              && table.coordinator?.tip(row: 24, column: 3) == preview + "…", "grid: tooltips truncate only past 2,000 complete characters")

        func rightClick(row: Int, column: Int) -> NSMenu? {
            let r = table.frameOfCell(atColumn: column, row: row)
            let p = table.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
            guard let e = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
            return table.menu(for: e)
        }
        let title = L("Copy All Column Values")
        let pb = NSPasteboard(name: NSPasteboard.Name("niu-selftest-grid-\(getpid())"))
        let saved = DataGrid.copyPasteboard
        DataGrid.copyPasteboard = pb
        defer { DataGrid.copyPasteboard = saved; pb.releaseGlobally() }
        let menu = rightClick(row: 7, column: 2)   // the "note" column (column 0 is the row numbers)
        let item = menu?.items.first { $0.title == title }
        let copyIndex = menu?.items.firstIndex { $0.title == L("Copy") }
        check(item != nil && copyIndex != nil && menu?.items.firstIndex(of: item!) == copyIndex! + 1,
              "grid: a cell's menu offers Copy All Column Values, right after Copy")
        if let item, let action = item.action {
            pb.clearContents()
            NSApp.sendAction(action, to: item.target, from: item)
            let expected = rows.map { $0[1] ?? "NULL" }.joined(separator: "\n")
            check(pb.string(forType: .string) == expected,
                  "grid: Copy All Column Values copies the clicked column of all 25 loaded rows in order when one row is selected")
        }
        // Row 7 was outside the selection (rows 2 and 3): the right-click selected it alone.
        check(table.selectedRowIndexes == IndexSet(integer: 7), "grid: a right-click on a row outside the selection selects that row alone (\(Array(table.selectedRowIndexes)))")
        // A right-click inside a selection of several rows keeps it and offers the column's values of those rows only.
        table.selectRowIndexes(IndexSet([2, 3, 5]), byExtendingSelection: false)
        let inside = rightClick(row: 3, column: 2)
        let some = inside?.items.first { $0.title == L("Copy Column Values") }
        check(table.selectedRowIndexes == IndexSet([2, 3, 5]) && some != nil && inside?.items.contains { $0.title == title } == false,
              "grid: a right-click inside a selection of several rows keeps it and offers Copy Column Values instead of Copy All Column Values")
        if let some, let action = some.action {
            pb.clearContents()
            NSApp.sendAction(action, to: some.target, from: some)
            check(pb.string(forType: .string) == [2, 3, 5].map { rows[$0][1] ?? "NULL" }.joined(separator: "\n"),
                  "grid: Copy Column Values copies the clicked column of the selected rows only, in order")
        }
        let numbers = rightClick(row: 7, column: 0)
        check(numbers != nil && numbers?.items.contains { $0.title == title } == false, "grid: the row-number column does not offer Copy All Column Values")

        let noteColumn = table.tableColumns.first { $0.title == "note" }
        let head = noteColumn?.headerCell.attributedStringValue ?? NSAttributedString()
        let font = head.length > 0 ? head.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil
        check(head.string == "note" && font.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } == true,
              "grid: the column titles are bold (and the column's title is still its name)")
        let longColumn = table.tableColumns[3]
        let need = ceil((long as NSString).size(withAttributes: [.font: GridMetrics.headerFont]).width) + 30
        check(longColumn.width >= need, "grid: a column is wide enough for its bold title and the sort indicator (\(Int(longColumn.width)) ≥ \(Int(need)) pt)")

        // The rows show their cells (no view per cell, no text field): the text shown is the value on one line, and the
        // row gives VoiceOver the cell with its value.
        let row1 = table.rowView(atRow: 1, makeIfNecessary: true) as? GridRowView
        let id = table.tableColumns[2].identifier.rawValue
        let axCell = row1?.accessibilityChildren()?.compactMap { $0 as? GridAccessibilityCell }
            .first { $0.accessibilityValue() as? String == "value 1" }
        check(row1?.cellState(id)?.string == "value 1" && table.view(atColumn: 2, row: 1, makeIfNecessary: true) == nil
              && axCell?.accessibilityRole() == .cell,
              "grid: a row shows the value of its cell, with no cell view or text field while not edited (and says it to VoiceOver)")
        check(DataGrid.Coordinator.oneLine("a\nb") == "a↵ b" && !DataGrid.Coordinator.isCut(nil) && !DataGrid.Coordinator.isCut(String(repeating: "x", count: DataGrid.Coordinator.cellLimit))
              && DataGrid.Coordinator.isCut(String(repeating: "x", count: DataGrid.Coordinator.cellLimit + 1))
              && !DataGrid.Coordinator.isCut(String(repeating: "é", count: DataGrid.Coordinator.cellLimit))
              && DataGrid.Coordinator.oneLine(String(repeating: "y", count: 100_000)) == String(repeating: "y", count: DataGrid.Coordinator.cellLimit) + "…",
              "grid: a cell shows a value on one line, and only its first \(DataGrid.Coordinator.cellLimit) characters (counted as characters, not bytes)")
        editing(check)
        rowViews(table, check)
        cellLayers(check)
        stripes(check)
    }

    @MainActor private static func cellLayers(_ check: (Bool, String) -> Void) {
        let row = GridRowView(frame: NSRect(x: 0, y: 0, width: 900, height: 22))
        let narrow = NSRect(x: 0, y: 0, width: 50, height: 22)
        let wide = NSRect(x: 50, y: 0, width: 850, height: 22)
        let value = String(repeating: "w", count: 100)
        let initial = GridColumnGeometry(ids: ["c0", "c1"], frames: [narrow, wide])
        let marked = GridCellContent(text: value, fill: .systemOrange, hasOut: true, showOut: true)
        row.configure(row: 0, geometry: initial, contents: [marked, GridCellContent(text: "b")], live: ["c0"])
        let hidden = row.visibleLayers("c0")
        row.setLive(["c0", "c1"])
        row.setLive(["c1"])
        let restored = row.visibleLayers("c0")
        check(hidden?.text == nil && hidden?.fill == false && hidden?.marks == 0 && restored?.text != nil && restored?.fill == true
              && restored?.marks == 1 && row.visibleLayers("c1")?.text == nil,
              "grid: leaving a live cell restores its text, colour and marks while another cell is still being edited")
        row.setLive([])
        let cut = restored?.text?.hasSuffix("…") == true
        row.relayout(GridColumnGeometry(ids: ["c1", "c0"], frames: [narrow, wide]))
        check(cut && row.visibleLayers("c0")?.text == value && row.visibleLayers("c1")?.text == "b",
              "grid: values follow moved columns and a wider text layer shows text previously cut short")
        row.relayout(GridColumnGeometry(ids: ["c0"], frames: [narrow]))
        check(row.cellCount == 1 && row.cellState("c0")?.string == value, "grid: removing a column drops just its layers")
        row.configure(row: 1, geometry: initial, contents: [GridCellContent(text: "plain"), marked], live: ["c0"])
        row.setLive([])
        let plain = row.visibleLayers("c0")
        check(plain?.text == "plain" && plain?.marks == 0 && plain?.fill == false, "grid: reused cells leave old marks and fills hidden")
    }

    /// Editing in place: a text field is put in the cell only while it is edited, and taken away after.
    @MainActor private static func editing(_ check: (Bool, String) -> Void) {
        let data = GridData(columns: [ColumnInfo(name: "id", typeName: "int"), ColumnInfo(name: "note", typeName: "text")],
                            rows: [["1", "first"], ["2", "second"]], version: 1)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DataGrid(data: data, editable: true).frame(width: 500, height: 300))
        defer { window.contentView = nil; window.close() }
        var table: GridTableView?
        let end = Date().addingTimeInterval(5)
        while table == nil || (table?.numberOfRows ?? 0) == 0, Date() < end {
            window.contentView?.layoutSubtreeIfNeeded()
            func walk(_ v: NSView) { if table == nil, let t = v as? GridTableView { table = t }; v.subviews.forEach(walk) }
            if let c = window.contentView { walk(c) }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard let table, table.numberOfRows == 2 else { check(false, "grid: the editable off-screen grid is made"); return }
        table.editColumn(2, row: 1, with: nil, select: true)
        let cell = table.view(atColumn: 2, row: 1, makeIfNecessary: false) as? GridCell
        let field = cell?.editor
        check(field != nil && field?.stringValue == "second" && field?.currentEditor() != nil,
              "grid: editing a cell puts a text field with its value in it, being typed in (cell \(cell == nil ? "none" : "made"), field \(field == nil ? "none" : field!.stringValue), editor \(field?.currentEditor() != nil), first responder \(String(describing: window.firstResponder.map { type(of: $0) })))")
        window.makeFirstResponder(nil)
        let until = Date().addingTimeInterval(1)
        while cell?.editor != nil, Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        let row = table.rowView(atRow: 1, makeIfNecessary: false) as? GridRowView
        check(cell?.editor == nil && table.view(atColumn: 2, row: 1, makeIfNecessary: false) == nil && row?.cellState("c1")?.string == "second"
              && row?.live.isEmpty == true,
              "grid: when editing ends the text field and the cell's view go, and the row shows the value again")
    }

    /// The alternating backgrounds follow the rows' parity as the rows scroll (row views are used again for other rows),
    /// read as the row's layers are composited (`GridTableView.shownBackground`: a layer over the row's own with a
    /// colour of its own is what shows): jumps of odd and even row counts, down and up, then a selection and back.
    @MainActor private static func stripes(_ check: (Bool, String) -> Void) {
        let data = GridData(columns: [ColumnInfo(name: "id", typeName: "int"), ColumnInfo(name: "note", typeName: "text")],
                            rows: (0..<400).map { ["\($0)", "invented \($0)"] }, version: 1)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DataGrid(data: data).frame(width: 500, height: 400))
        defer { window.contentView = nil; window.close() }
        var table: GridTableView?
        let end = Date().addingTimeInterval(5)
        while table == nil || (table?.numberOfRows ?? 0) == 0, Date() < end {
            window.contentView?.layoutSubtreeIfNeeded()
            func walk(_ v: NSView) { if table == nil, let t = v as? GridTableView { table = t }; v.subviews.forEach(walk) }
            if let c = window.contentView { walk(c) }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard let table, let scroll = table.enclosingScrollView, table.numberOfRows == 400 else { check(false, "grid: the off-screen striped grid is made"); return }
        func settle() {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.03))
            // A window never shown does not always run the display pass: each row view is asked to, as on screen.
            table.enumerateAvailableRowViews { v, _ in v.displayIfNeeded() }
            window.displayIfNeeded()
        }
        var checks = 0, failed: [String] = []
        func verify(_ what: String) {
            settle()
            let s = table.stripeMismatches()
            checks += 1
            if s.checked == 0 || !s.wrong.isEmpty {
                failed.append("\(what): \(s.checked) rows, wrong \(s.wrong.prefix(6).map { "\($0.row) (shows \($0.shows))" })")
            }
        }
        verify("at the top")
        var row = 0
        for jump in [7, 33, -11, 61, -1, 120, -3, 59, 2, -200, 5] {
            row = max(0, min(table.numberOfRows - 15, row + jump))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY))
            scroll.reflectScrolledClipView(scroll.contentView)
            verify("a jump of \(jump) rows")
        }
        table.selectRowIndexes(IndexSet(integersIn: (row + 1)...(row + 3)), byExtendingSelection: false)
        verify("selecting three rows")
        table.deselectAll(nil)
        verify("deselecting them")
        check(failed.isEmpty, "grid: every row in view shows its parity's background after each of \(checks) scroll and selection steps\(failed.isEmpty ? "" : ": " + failed.prefix(4).joined(separator: "; "))")
    }

    /// Rows are views used again as they scroll in (a new one per row took most of a scroll step).
    @MainActor private static func rowViews(_ table: GridTableView, _ check: (Bool, String) -> Void) {
        let first = table.rowView(atRow: 0, makeIfNecessary: false)
        check(first is GridRowView && first?.identifier == GridRowView.reuseID && table.gridStyleMask.isEmpty,
              "grid: rows are reusable row views that draw the column lines (the table draws none of its own)")
    }
}
