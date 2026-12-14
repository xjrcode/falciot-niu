import AppKit
import SwiftUI

/// A table's column order dragged by hand (`TableFilterState.columnOrder`, `GridColumns.arranged`, `TableTabModel`'s
/// `columnsMoved` / `resetColumnOrder`), offline on invented SQLite shop tables in the self-test's profile:
/// - as data: the order written and read back with the filter and the sort; an entry (and a whole file) written before
///   the order was kept, and an order that does not read, read as none, the rest kept;
/// - the merge rule (remembered order + the columns shown → the grid's order): a column gone dropped, a new one after
///   the column before it in the table's own order, a subset left out by the Columns popover, what a drag keeps;
/// - through a table tab hosted in a window with its real grid: a column moved the way a drag reports it
///   (`moveColumn`, the table's column-moved notification) is kept, written to `table-filters.json`; the row numbers
///   stay first; the selection, sorting by the header, a resize and the link marks' width are unchanged by it; a new
///   tab (same session, and after the file is read again) shows the columns in that order with one page query; a
///   column added or dropped since; a subset chosen and shown again; Reset Column Order in the title's menu (dimmed
///   when there is nothing to reset) brings the table's order back and forgets it.
enum SelfTestColumnOrder {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        data(check)
        file(check)
        merge(check)
        grid(root, check)
    }

    // MARK: As data

    static func data(_ check: (Bool, String) -> Void) {
        let st = TableFilterState(sort: TableSort(column: "total", ascending: false), columnOrder: ["status", "id", "customer_id", "total"])
        let back = (try? JSONEncoder().encode(st)).flatMap { try? JSONDecoder().decode(TableFilterState.self, from: $0) }
        check(back == st && back?.columnOrder == ["status", "id", "customer_id", "total"], "column order memory: the order reads back with the sort")
        check(!TableFilterState(columnOrder: ["status", "id"]).isEmpty && TableFilterState(columnOrder: nil).isEmpty,
              "column order memory: an order alone is worth keeping (no rows, no sort); without it the entry is empty")
        let old = try? JSONDecoder().decode(TableFilterState.self, from: Data(#"{"rules": [], "showBar": true, "sort": {"column": "id", "ascending": false}}"#.utf8))
        check(old != nil && old?.columnOrder == nil && old?.sort == TableSort(column: "id", ascending: false) && old?.showBar == true,
              "column order memory: an entry written before the order was kept reads as no order, its sort and bar kept")
        let bad = try? JSONDecoder().decode(TableFilterState.self, from: Data(#"{"sort": {"column": "id", "ascending": true}, "columnOrder": "status"}"#.utf8))
        let numbers = try? JSONDecoder().decode(TableFilterState.self, from: Data(#"{"columnOrder": [1, 2]}"#.utf8))
        let empty = try? JSONDecoder().decode(TableFilterState.self, from: Data(#"{"columnOrder": []}"#.utf8))
        check(bad?.columnOrder == nil && bad?.sort?.column == "id" && numbers != nil && numbers?.columnOrder == nil && empty?.columnOrder == nil,
              "column order memory: an order that does not read (a string, numbers) or an empty one is none, the rest of the entry read")
    }

    /// A whole `table-filters.json` as an earlier version wrote it (no order anywhere): every table reads, none with an
    /// order. The file the run had is put back afterwards.
    @MainActor
    static func file(_ check: (Bool, String) -> Void) {
        TableFilterMemory.save()
        let had = try? Data(contentsOf: TableFilterMemory.file)
        defer {
            if let had { try? had.write(to: TableFilterMemory.file, options: .atomic) } else { try? FileManager.default.removeItem(at: TableFilterMemory.file) }
            TableFilterMemory.reloadForTesting()
        }
        let json = """
        {"keys": ["selftest-co|old|main|orders", "selftest-co|old|main|customers"],
         "tables": {"selftest-co|old|main|orders": {"rules": [{"target": {"kind": "column", "column": "status"}, "op": "=", "value": "paid"}],
                                                     "combine": "AND", "showBar": true, "runningCombine": "AND"},
                    "selftest-co|old|main|customers": {"rules": [], "combine": "AND", "showBar": false, "runningCombine": "AND",
                                                        "sort": {"column": "name", "ascending": true}}}}
        """
        try? Data(json.utf8).write(to: TableFilterMemory.file, options: .atomic)
        TableFilterMemory.reloadForTesting()
        let orders = TableFilterMemory.state("selftest-co|old|main|orders"), customers = TableFilterMemory.state("selftest-co|old|main|customers")
        check(orders?.rules.first?.value == "paid" && orders?.columnOrder == nil && customers?.sort?.column == "name" && customers?.columnOrder == nil,
              "column order memory: a table-filters.json from before reads every table (rows, sort), none with an order")
    }

    // MARK: The merge rule

    static func merge(_ check: (Bool, String) -> Void) {
        let own = ["id", "customer_id", "status", "total", "ordered_at"]
        let mine = ["status", "id", "customer_id", "total", "ordered_at"]
        check(GridColumns.arranged(nil, shown: own) == own && GridColumns.arranged([], shown: own) == own && GridColumns.arranged(mine, shown: own) == mine,
              "column order: no order shows the table's own; a remembered order is shown as it is")
        // A column the table no longer has.
        let gone = ["status", "fax", "id", "customer_id", "total", "ordered_at"]
        check(GridColumns.arranged(gone, shown: own) == mine && GridColumns.pruned(order: gone, own: own) == mine,
              "column order: a column that no longer exists is skipped, and dropped from what is kept")
        // A new column: after the column before it in the table's own order, wherever that one was dragged.
        let withNew = ["id", "customer_id", "status", "channel", "total", "ordered_at"]
        check(GridColumns.arranged(mine, shown: withNew) == ["status", "channel", "id", "customer_id", "total", "ordered_at"],
              "column order: a new column comes right after the column before it in the table's order (channel after status)")
        check(GridColumns.arranged(mine, shown: ["uuid"] + own) == ["uuid"] + mine && GridColumns.arranged(mine, shown: own + ["note"]) == mine + ["note"],
              "column order: a new first column comes first; a new last column comes after the last one's place")
        // A subset chosen in the Columns popover: the columns left out are skipped, the others keep the order.
        let subset = ["id", "status", "total", "ordered_at"]
        check(GridColumns.arranged(mine, shown: subset) == ["status", "id", "total", "ordered_at"],
              "column order: with columns left out, those shown keep the remembered order")
        // What a drag keeps: the columns shown as they stand, those left out after the column they followed.
        let dragged = ["total", "status", "id", "ordered_at"]   // customer_id left out, total dragged first
        let kept = GridColumns.kept(moved: dragged, previous: mine, own: own)
        check(kept == ["total", "status", "id", "customer_id", "ordered_at"] && GridColumns.arranged(kept, shown: own) == kept,
              "column order: a drag keeps every column, one left out after the column it followed (customer_id after id)")
        check(GridColumns.kept(moved: own, previous: mine, own: own) == nil && GridColumns.kept(moved: subset, previous: nil, own: own) == nil,
              "column order: dragged back to the table's own order keeps nothing")
        check(GridColumns.pruned(order: own, own: own) == nil && GridColumns.pruned(order: ["fax"], own: own) == nil && GridColumns.pruned(order: nil, own: own) == nil,
              "column order: read back as the table's own order, or naming none of its columns, is no order")
        // Over A–Z (the Columns popover or Settings): the own order is alphabetical, the drag goes over it.
        let az = ColumnChoices.ordered(own, .alphabetical)
        check(GridColumns.kept(moved: ["total"] + az.filter { $0 != "total" }, previous: nil, own: az) == ["total", "customer_id", "id", "ordered_at", "status"],
              "column order: over A–Z a drag is kept the same way")
    }

    // MARK: Through a table tab and its grid

    @MainActor @Observable final class Host {
        var model: TableTabModel?
    }

    struct HostView: View {
        @Bindable var host: Host
        var body: some View {
            if let m = host.model { TableTabView(model: m).id(ObjectIdentifier(m)) } else { Text(verbatim: "no tab") }
        }
    }

    @MainActor
    static func grid(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("column-order.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        guard SelfTestBackup.sqliteExec(path, """
            CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, city TEXT);
            INSERT INTO customers VALUES (1, 'Laia Vidal', 'Lleida'), (2, 'Oriol Mas', 'Reus'), (3, 'Clara Font', 'Vic');
            CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), status TEXT, total REAL, ordered_at TEXT);
            INSERT INTO orders VALUES (1001, 1, 'paid', 42.5, '2026-05-02'), (1002, 2, 'shipped', 18.0, '2026-05-03'),
              (1003, 1, 'pending', 77.9, '2026-05-04'), (1004, 3, 'paid', 12.0, '2026-05-06');
            """) == nil else { check(false, "column order: the invented shop tables made"); return }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest column order"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "column order: connected"); return }

        let host = Host()
        let view = NSHostingView(rootView: HostView(host: host))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = view
        defer { host.model = nil; w.contentView = nil; w.close() }
        func settle(_ t: Double = 0.3) {
            _ = SelfTestForeignKeys.spin(t, until: { false })
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
        }
        func table() -> NSTableView? {
            var out: [NSView] = [view]; var i = 0
            while i < out.count { out.append(contentsOf: out[i].subviews); i += 1 }
            return out.compactMap { $0 as? GridTableView }.first
        }
        /// The grid's column titles left to right ("" is the row numbers).
        func titles() -> [String] { table()?.tableColumns.map(\.title) ?? [] }
        func mark() -> Int { s.recorder.entries(after: 0).last?.id ?? 0 }
        func pages(after m: Int) -> [String] {
            s.recorder.entries(after: m).map(\.text).filter { $0.hasPrefix("SELECT") && $0.contains("LIMIT") && $0.contains("\"orders\"") }
        }
        /// A new tab of the table (the old one closed), on screen once its page and its keys are in.
        func open() -> TableTabModel? {
            host.model = nil
            settle(0.1)
            let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: "orders"))
            m.database = "main"
            host.model = m
            guard SelfTestForeignKeys.spin(30, until: { !m.loading && !m.grid.rows.isEmpty && !m.foreignKeys.isEmpty }) else { return nil }
            settle()
            return m
        }
        func width(_ name: String) -> CGFloat { table()?.tableColumns.first { $0.title == name }?.width ?? -1 }
        func fileText() -> String { (try? String(contentsOf: TableFilterMemory.file, encoding: .utf8)) ?? "" }
        func relaunch() { TableFilterMemory.save(); TableFilterMemory.reloadForTesting(); ColumnWidths.save(); ColumnWidths.reloadForTesting() }
        /// The column title's menu as the grid builds it (the NSMenu of a right-click), for the data column `name`.
        func headerMenuItem(_ m: TableTabModel, _ name: String, _ title: String) -> NSMenuItem? {
            guard let t = table(), let at = t.tableColumns.firstIndex(where: { $0.title == name }) else { return nil }
            return m.gridActions.coordinator?.headerMenu(column: at)?.items.first { $0.title == title }
        }

        guard let m = open() else { check(false, "column order: the orders tab shows its grid"); return }
        let key = m.widthKey
        defer { TableFilterMemory.set(key, TableFilterState()); TableFilterMemory.save() }
        let own = ["", "id", "customer_id", "status", "total", "ordered_at"]
        let linkWidth = width("customer_id")
        check(titles() == own && m.columnOrder == nil && !m.columnOrderDiffers && m.grid.outLinks.contains(1),
              "column order: a table never arranged shows its own order (\(titles())), customer_id with its link mark")
        check(headerMenuItem(m, "status", L("Reset Column Order")).map { $0.action == nil && $0.toolTip != nil } == true,
              "column order: Reset Column Order is in the title's menu, dimmed with a tooltip while there is nothing to reset")

        // The row numbers stay first: their title is not dragged, and nothing is dropped before it.
        @MainActor func ask(_ from: Int, _ to: Int) -> Bool {
            guard let t = table() else { return false }
            return t.delegate?.tableView?(t, shouldReorderColumn: from, toColumn: to) ?? true
        }
        check(table() != nil && !ask(0, 2) && !ask(0, -1) && !ask(3, 0) && ask(3, 1) && ask(3, -1),
              "column order: the row numbers' title cannot be dragged and no column goes before it; any other can move")

        // status dragged to the first place, a row selected: kept for the table at once and on disk shortly.
        m.selection = IndexSet(integer: 2)
        settle(0.2)
        if let t = table(), let from = t.tableColumns.firstIndex(where: { $0.title == "status" }) { t.moveColumn(from, toColumn: 1) }
        settle()
        let moved = ["", "status", "id", "customer_id", "total", "ordered_at"]
        check(titles() == moved && m.columnOrder == ["status", "id", "customer_id", "total", "ordered_at"]
              && TableFilterMemory.state(key)?.columnOrder == m.columnOrder && m.columnOrderDiffers,
              "column order: a column moved as a drag reports it is kept for the table (\(String(describing: m.columnOrder)))")
        check(m.selection == IndexSet(integer: 2) && table()?.selectedRowIndexes == IndexSet(integer: 2) && m.grid.columns.map(\.name) == Array(own.dropFirst()),
              "column order: the selection stays, and the grid's data (what is read, edited and copied) keeps the table's order")
        _ = SelfTestForeignKeys.spin(1.0, until: { fileText().contains("columnOrder") })
        check(fileText().contains("\"columnOrder\""), "column order: written to table-filters.json shortly after, without quitting")
        check(headerMenuItem(m, "status", L("Reset Column Order"))?.action != nil, "column order: Reset Column Order is enabled once the order differs")

        // Sorting by a title (as its click reports it), and a resize: the order stays.
        if let t = table(), let col = t.tableColumns.first(where: { $0.title == "total" }), let proto = col.sortDescriptorPrototype {
            t.sortDescriptors = [NSSortDescriptor(key: proto.key, ascending: false)]
        }
        _ = SelfTestForeignKeys.spin(15, until: { !m.loading && m.order != nil })
        settle()
        let totals = m.grid.rows.map { $0[3] ?? "" }
        check(m.order?.column == "total" && m.order?.asc == false && totals == ["77.9", "42.5", "18.0", "12.0"] && titles() == moved
              && m.columnOrder?.first == "status",
              "column order: with a column moved, a click on a title sorts by that title's column; the order stays (\(totals), \(titles()))")
        if let col = table()?.tableColumns.first(where: { $0.title == "ordered_at" }) { col.width = 171 }
        settle(0.1)
        check(ColumnWidths.width(key, "ordered_at") == 171 && titles() == moved && TableFilterMemory.state(key)?.columnOrder == m.columnOrder,
              "column order: a resize keeps its width by name and leaves the order alone")
        m.clearSort()
        _ = SelfTestForeignKeys.spin(15, until: { !m.loading && m.order == nil })

        // The tab closed and opened again in the same session: the order comes back with one page query.
        var at = mark()
        guard let again = open() else { check(false, "column order: the tab opens again"); return }
        var p = pages(after: at)
        check(titles() == moved && again.columnOrder == m.columnOrder && p.count == 1,
              "column order: a tab of the table opened again shows the order, one page query (\(titles()), \(p.count))")
        check(abs(width("customer_id") - linkWidth) < 0.5 && again.grid.outLinks.contains(1),
              "column order: the link column keeps the width its mark needs, moved or not (\(width("customer_id")) / \(linkWidth) pt)")

        // After a relaunch (the file read again).
        relaunch()
        at = mark()
        guard let r = open() else { check(false, "column order: the tab opens after a relaunch"); return }
        p = pages(after: at)
        check(titles() == moved && p.count == 1 && p.first?.hasPrefix("SELECT * FROM") == true && width("ordered_at") == 171,
              "column order: after a relaunch the order comes back, one page query that reads as before (\(p.first ?? "none"))")

        // A column added since: after the column before it in the table's order, wherever that one went.
        let addedOK = SelfTestBackup.wait(15) { () -> Bool in (try? await s.perform { try d.execute("ALTER TABLE orders ADD COLUMN channel TEXT") }) != nil }
        check(addedOK == true, "column order: a column added to the table (through the tab's own connection)")
        guard let added = open() else { check(false, "column order: the tab with a new column opens"); return }
        check(titles() == ["", "status", "id", "customer_id", "total", "ordered_at", "channel"] && added.columnOrder == r.columnOrder,
              "column order: a new last column comes after the last one's place, the remembered order unchanged (\(titles()))")

        // A column dropped since: gone from what is shown and from what is kept.
        let droppedOK = SelfTestBackup.wait(15) { () -> Bool in (try? await s.perform { try d.execute("ALTER TABLE orders DROP COLUMN total") }) != nil }
        check(droppedOK == true, "column order: a column dropped from the table (through the tab's own connection)")
        at = mark()
        guard let dropped = open() else { check(false, "column order: the tab with a column dropped opens"); return }
        p = pages(after: at)
        check(titles() == ["", "status", "id", "customer_id", "ordered_at", "channel"] && dropped.columnOrder == ["status", "id", "customer_id", "ordered_at"]
              && TableFilterMemory.state(key)?.columnOrder == dropped.columnOrder && p.count == 1,
              "column order: a column the table no longer has is dropped from the order and from the file (\(String(describing: dropped.columnOrder)))")

        // A subset chosen in the Columns popover: kept, those shown in the order; shown again, a column comes back in its place.
        dropped.setGridChoice(GridColumnChoice(hidden: ["customer_id"]))
        _ = SelfTestForeignKeys.spin(15, until: { !dropped.loading && dropped.grid.columns.count == 4 })
        settle()
        check(titles() == ["", "status", "id", "ordered_at", "channel"] && dropped.columnOrder != nil,
              "column order: with a column left out the order stays (\(titles()))")
        if let t = table(), let from = t.tableColumns.firstIndex(where: { $0.title == "ordered_at" }) { t.moveColumn(from, toColumn: 1) }
        settle()
        check(dropped.columnOrder == ["ordered_at", "status", "id", "customer_id", "channel"],
              "column order: a drag with a column left out keeps it after the column it followed (\(String(describing: dropped.columnOrder)))")
        dropped.setGridChoice(GridColumnChoice())
        _ = SelfTestForeignKeys.spin(15, until: { !dropped.loading && dropped.grid.columns.count == 5 })
        settle()
        check(titles() == ["", "ordered_at", "status", "id", "customer_id", "channel"],
              "column order: shown again, the column comes back where it was (\(titles()))")
        dropped.setGridChoice(GridColumnChoice(order: .alphabetical))
        _ = SelfTestForeignKeys.spin(15, until: { !dropped.loading && dropped.grid.columns.first?.name == "channel" })
        settle()
        check(dropped.columnOrder == nil && TableFilterMemory.state(key)?.columnOrder == nil && titles() == ["", "channel", "customer_id", "id", "ordered_at", "status"],
              "column order: choosing A–Z in the Columns popover gives the order dragged up (\(titles()))")
        dropped.setGridChoice(GridColumnChoice())
        _ = SelfTestForeignKeys.spin(15, until: { !dropped.loading && dropped.grid.columns.first?.name == "id" })
        settle()

        // Reset Column Order, through the title's menu: the table's order back, forgotten.
        if let t = table(), let from = t.tableColumns.firstIndex(where: { $0.title == "channel" }) { t.moveColumn(from, toColumn: 2) }
        settle()
        let before = titles()
        if let item = headerMenuItem(dropped, "id", L("Reset Column Order")), let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
        settle()
        TableFilterMemory.save()
        check(before == ["", "id", "channel", "customer_id", "status", "ordered_at"] && titles() == ["", "id", "customer_id", "status", "ordered_at", "channel"]
              && dropped.columnOrder == nil && !dropped.columnOrderDiffers && TableFilterMemory.state(key) == nil && !fileText().contains(key),
              "column order: Reset Column Order puts the table's own order back and forgets it (no rows, no sort: the entry leaves the file) (\(before) → \(titles()))")
        at = mark()
        guard open() != nil else { check(false, "column order: the tab opens after the reset"); return }
        check(titles() == ["", "id", "customer_id", "status", "ordered_at", "channel"] && pages(after: at).count == 1,
              "column order: after the reset a new tab shows the table's own order")
    }
}
