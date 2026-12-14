import AppKit
import SwiftUI

/// Filtering from the grid's context menus, through a real table tab (its view, its grid, right-clicks as events) on an
/// invented SQLite table: a cell's Filter by This Value on text, a number, a boolean and NULL (the other filter rows
/// unticked, never removed; the query run and its rows); a right-click outside the selection filters by that row;
/// several rows give IN with their distinct values (one with a comma, quoted as the bar reads it) and leave NULL out
/// with a note; a value not saved yet and one longer than a cell are offered dimmed with the reason; unsaved changes
/// are asked about first; a column title's Filter… adds a row for the column and asks for the focus without running
/// anything, and its Filter by These Values uses the selection; what this does is remembered as any change of the
/// filter. As data: booleans as the bar reads them on PostgreSQL, SQL Server and SQLite.
enum SelfTestGridValueFilter {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        data(check)
        grid(root, check)
    }

    static func data(_ check: (Bool, String) -> Void) {
        let pg = FilterColumn(name: "active", type: "boolean")
        let f = TableTabModel.valueFilter(["f"], column: pg, boolean: true, dialect: .postgres)
        let sql = f.rule.flatMap { try? FilterSQL.columnClause($0, column: pg, dialect: .postgres) }
        check(f.rule?.op == .equal && f.rule?.value == "false" && sql == "\"active\" = FALSE",
              "value filter: a PostgreSQL boolean shown FALSE becomes active = false, as typed in the bar (\(sql ?? "nil"))")
        let bit = TableTabModel.valueFilter(["1"], column: FilterColumn(name: "active", type: "bit"), boolean: true, dialect: .sqlserver)
        check(bit.rule?.value == "true", "value filter: a SQL Server bit 1 becomes = true")
        let lite = TableTabModel.valueFilter(["0"], column: FilterColumn(name: "active", type: "BOOLEAN"), boolean: true, dialect: .sqlite)
        check(lite.rule?.value == "0", "value filter: SQLite's BOOLEAN (a number to the filter) keeps the stored 0, which the bar reads the same way")
        let tricky = ["Desk, oak", "it's", " padded ", "'quoted", ""]
        let joined = tricky.map(TableTabModel.listItem).joined(separator: ", ")
        check(FilterSQL.list(joined) == tricky, "value filter: IN values with a comma, a quote, spaces or nothing read back from the bar's list (\(joined))")
        let blob = TableTabModel.valueFilter(["abc"], column: FilterColumn(name: "photo", type: "bytea"), boolean: false, dialect: .postgres)
        let arr = TableTabModel.valueFilter(["[1,2]"], column: FilterColumn(name: "tags", type: "ARRAY<INT64>"), boolean: false, dialect: .bigquery)
        check(blob.rule == nil && blob.problem != nil && arr.rule == nil && arr.problem != nil,
              "value filter: bytes not written in hex and a BigQuery array are offered dimmed, with the reason")
    }

    @MainActor
    static func grid(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("value-filter.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        let long = String(repeating: "long note ", count: 40)
        guard SelfTestBackup.sqliteExec(path, """
            CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT, price REAL, active BOOLEAN, note TEXT);
            INSERT INTO products VALUES (1, 'Lamp', 12.5, 1, 'plain'), (2, 'Desk, oak', 120.0, 0, NULL), (3, 'Chair', 45.0, 0, 'it''s'),
              (4, 'Shelf', 45.0, 1, NULL), (5, 'Rug', 80.0, 0, 'plain'), (6, 'Stool', 9.0, 1, '\(long)');
            """) == nil else { check(false, "value filter: the invented table made"); return }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest value filter"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "value filter: connected"); return }
        let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: "products"))
        m.database = "main"
        guard SelfTestForeignKeys.spin(30, until: { !m.loading && m.grid.rows.count == 6 }) else { check(false, "value filter: rows read"); return }
        let key = m.widthKey
        defer { TableFilterMemory.set(key, TableFilterState()); TableFilterMemory.save() }
        var asked: Confirmation?
        m.ask = { asked = $0 }

        let view = NSHostingView(rootView: TableTabView(model: m))
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1100, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = view
        defer { w.contentView = nil; w.close() }
        func settle(_ t: Double = 0.3) {
            _ = SelfTestForeignKeys.spin(t, until: { false })
            view.layoutSubtreeIfNeeded()
            _ = SelfTestForeignKeys.spin(15, until: { !m.loading })
            _ = SelfTestForeignKeys.spin(0.1, until: { false })
        }
        func table() -> GridTableView? {
            var out: [NSView] = [view]; var i = 0
            while i < out.count { out.append(contentsOf: out[i].subviews); i += 1 }
            return out.compactMap { $0 as? GridTableView }.first
        }
        settle(0.6)
        guard let t = table() else { check(false, "value filter: the grid is shown"); return }
        func col(_ name: String) -> Int { (t.tableColumns.firstIndex { $0.title == name }) ?? -1 }
        func data(_ name: String) -> Int { m.grid.columns.firstIndex { $0.name == name } ?? -1 }
        func rightClick(row: Int, _ name: String) -> NSMenu? {
            let r = t.frameOfCell(atColumn: col(name), row: row)
            let p = t.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
            guard let e = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
            return t.menu(for: e)
        }
        func headerClick(_ name: String) -> NSMenu? {
            guard let h = t.headerView else { return nil }
            let r = h.headerRect(ofColumn: col(name))
            let p = h.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
            guard let e = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return nil }
            return h.menu(for: e)
        }
        func choose(_ menu: NSMenu?, _ title: String) -> Bool {
            guard let i = menu?.items.first(where: { $0.title == L(title) }), let a = i.action else { return false }
            NSApp.sendAction(a, to: i.target, from: i)
            settle()
            return true
        }
        func ids() -> [String] { m.grid.rows.map { $0[0] ?? "" } }
        func mark() -> Int { s.recorder.entries(after: 0).last?.id ?? 0 }
        let one = "Filter by This Value", several = "Filter by These Values"

        // The person's own rows first: two ticked, one running.
        var a = FilterRule(); a.target = .column("name"); a.op = .contains; a.value = "a"
        var b = FilterRule(); b.target = .column("price"); b.op = .greater; b.value = "0"
        m.filters = [a, b]
        m.applyAll()
        settle()

        // Text, right-clicked outside the selection: that row is selected, and only the new row runs.
        m.selection = IndexSet(integer: 0)
        settle()
        let menu = rightClick(row: 1, "name")
        let titles = menu?.items.map(\.title) ?? []
        let at = titles.firstIndex(of: L(one)), insert = titles.firstIndex(of: L("Copy Rows as INSERT"))
        check(t.selectedRowIndexes == IndexSet(integer: 1) && at != nil && insert != nil && at == insert! + 2 && menu?.items[insert! + 1].isSeparatorItem == true,
              "value filter: a right-click outside the selection selects that row; Filter by This Value is in its own group after the copy items (\(titles))")
        let q = mark()
        _ = choose(menu, one)
        let sent = s.recorder.entries(after: q).map(\.text).filter { $0.contains("LIMIT") }
        check(m.filters.count == 3 && !m.filters[0].enabled && !m.filters[1].enabled && m.filters[2] == FilterRule(id: m.filters[2].id, enabled: true, target: .column("name"), op: .equal, value: "Desk, oak")
              && m.applied?.rules == [m.filters[2]] && m.showFilters && ids() == ["2"] && sent.last?.contains("WHERE \"name\" = 'Desk, oak'") == true,
              "value filter: text: the other rows unticked and kept, name = Desk, oak added ticked, the bar shown, only it runs (\(sent.last ?? "none"))")
        check(TableFilterMemory.state(key)?.running == [m.filters[2]] && TableFilterMemory.state(key)?.rules.count == 3,
              "value filter: what it did is remembered as any change of the filter")

        // A number: the raw value, the earlier value row unticked and kept.
        m.userReload(); settle()
        m.showAllRows(); settle()
        _ = choose(rightClick(row: 2, "price"), one)
        check(m.filters.count == 4 && m.filters[3].op == .equal && m.filters[3].value == "45.0" && !m.filters[2].enabled && ids() == ["3", "4"],
              "value filter: a number: price = 45.0, rows 3 and 4; the earlier row unticked, kept")
        // A boolean (SQLite keeps 0 / 1).
        m.showAllRows(); settle()
        _ = choose(rightClick(row: 1, "active"), one)
        check(m.filters.last?.value == "0" && ids() == ["2", "3", "5"], "value filter: a boolean shown FALSE: active = 0 on SQLite, rows 2, 3, 5")
        // NULL.
        m.showAllRows(); settle()
        _ = choose(rightClick(row: 1, "note"), one)
        check(m.filters.last?.op == .isNull && ids() == ["2", "4"], "value filter: NULL: note IS NULL, rows 2 and 4")
        // The same value again reuses its row (as a link does) instead of adding one.
        let count = m.filters.count
        m.showAllRows(); settle()
        _ = choose(rightClick(row: 3, "note"), one)
        check(m.filters.count == count && m.filters.filter(\.enabled).count == 1 && ids() == ["2", "4"], "value filter: a row that already says the same is reused and ticked")

        // Several rows: IN with the distinct values, one with a comma.
        m.showAllRows(); settle()
        m.selection = IndexSet([0, 1, 2]); settle()
        t.selectRowIndexes(IndexSet([0, 1, 2]), byExtendingSelection: false)
        let many = rightClick(row: 1, "name")
        check(t.selectedRowIndexes == IndexSet([0, 1, 2]) && many?.items.contains { $0.title == L(several) } == true,
              "value filter: inside a selection of several rows the item reads Filter by These Values")
        _ = choose(many, several)
        check(m.filters.last?.op == .inList && FilterSQL.list(m.filters.last?.value ?? "") == ["Lamp", "Desk, oak", "Chair"] && ids() == ["1", "2", "3"],
              "value filter: several rows: name IN (Lamp, 'Desk, oak', Chair), rows 1–3 (\(m.filters.last?.value ?? ""))")
        // Several with a NULL among them: left out, and the item says so.
        m.showAllRows(); settle()
        t.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false); settle()
        let withNull = rightClick(row: 0, "note")?.items.first { $0.title == L(several) }
        check(withNull?.toolTip?.contains("NULL") == true && withNull?.action != nil, "value filter: NULL among the values: the item says NULL is left out")
        if let withNull, let act = withNull.action { NSApp.sendAction(act, to: withNull.target, from: withNull); settle() }
        check(m.filters.last?.op == .equal && m.filters.last?.value == "plain" && ids() == ["1", "5"], "value filter: …and filters by the other value (note = plain)")

        // Dimmed: a value longer than a cell shows; a value not saved yet.
        m.showAllRows(); settle()
        let longItem = rightClick(row: 5, "note")?.items.first { $0.title == L(one) }
        check(longItem != nil && longItem?.action == nil && longItem?.toolTip?.isEmpty == false, "value filter: a value longer than a cell is offered dimmed, with the reason")
        m.edit(row: 0, col: data("name"), value: "Lamp, brass")
        settle()
        let edited = rightClick(row: 0, "name")?.items.first { $0.title == L(one) }
        check(edited?.action == nil && edited?.toolTip == L("This value is not saved yet: save or revert it first."), "value filter: a value not saved yet is offered dimmed, with the reason")

        // Unsaved changes are asked about first; the filter waits for the answer.
        let before = m.filters
        asked = nil
        _ = choose(rightClick(row: 4, "name"), one)
        check(asked != nil && m.filters == before && m.hasChanges, "value filter: with unsaved changes it asks first and changes nothing yet")
        asked?.action(); settle()
        check(!m.hasChanges && m.filters.last?.value == "Rug" && ids() == ["5"], "value filter: once the changes are discarded, it filters")

        // The column title's menu: Filter… adds a row and asks for the focus; nothing runs.
        m.showAllRows(); settle()
        m.selection = []; settle()
        t.selectRowIndexes([], byExtendingSelection: false); settle()
        let head = headerClick("price")
        let headTitles = head?.items.map(\.title) ?? []
        check(headTitles.first == L("Filter…") && !headTitles.contains(L(one)) && headTitles.contains(L("Sort Ascending")) && headTitles.contains(L("Sort Descending")),
              "value filter: a column title's menu has Filter… and the sort items; no value item without a selection (\(headTitles))")
        let ran = mark(), n = m.filters.count, running = m.applied, ticks = m.filters.map(\.enabled)
        _ = choose(head, "Filter…")
        let added = m.filters.last
        let queries = s.recorder.entries(after: ran).map(\.text).filter { $0.contains("LIMIT") }
        check(m.filters.count == n + 1 && added?.target == .column("price") && added?.enabled == true && m.focusRequest?.id == added?.id
              && m.showFilters && m.applied?.rules == running?.rules && queries.isEmpty && Array(m.filters.prefix(n).map(\.enabled)) == ticks,
              "value filter: Filter… adds a ticked price row at the end (the others as they were), shows the bar, asks for its focus, runs nothing")
        // With rows selected, the title's menu filters by their values in that column.
        t.selectRowIndexes(IndexSet([0, 4]), byExtendingSelection: false); settle()
        let head2 = headerClick("price")
        check(head2?.items.contains { $0.title == L(several) } == true, "value filter: with rows selected the title's menu offers Filter by These Values")
        _ = choose(head2, several)
        check(m.filters.last?.op == .inList && FilterSQL.list(m.filters.last?.value ?? "") == ["12.5", "80.0"] && ids() == ["1", "5"]
              && m.filters.filter(\.enabled).count == 1,
              "value filter: from the title's menu: price IN (12.5, 80.0), only it ticked, rows 1 and 5")

        // Remembered: a new tab after the file is read again runs the same.
        let kept = m.applied?.rules
        TableFilterMemory.save(); TableFilterMemory.reloadForTesting()
        let r = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: "products"))
        r.database = "main"
        _ = SelfTestForeignKeys.spin(30, until: { !r.loading && !r.grid.rows.isEmpty })
        check(r.applied?.rules == kept && r.grid.rows.map { $0[0] ?? "" } == ["1", "5"], "value filter: a new tab after a relaunch runs the same filter")
    }
}
