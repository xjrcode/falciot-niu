import AppKit
import SwiftUI

/// A table's sort kept between launches (`TableFilterState.sort`, in `TableFilterMemory`'s entry), offline on an
/// invented SQLite table in the self-test's profile: read back as data (old entries without a sort, a malformed one);
/// through table tabs after the file is read again: the first page is one query in the remembered order, the header
/// shows it; a sort on a column the table lost, or one the Columns popover leaves out, is dropped and forgotten;
/// Clear Sort forgets it; a tab opened by a link keeps it; the Settings default applies only when nothing is
/// remembered; removing every filter row keeps the sort and clearing the sort keeps the rows; the column choice comes
/// back in a new tab too.
enum SelfTestTableSortMemory {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        data(check)
        model(root, check)
    }

    static func data(_ check: (Bool, String) -> Void) {
        for s in [TableSort(column: "id", ascending: false), TableSort(column: "issued_on", ascending: true)] {
            let st = TableFilterState(sort: s)
            let back = (try? JSONEncoder().encode(st)).flatMap { try? JSONDecoder().decode(TableFilterState.self, from: $0) }
            check(back == st && back?.isEmpty == false, "sort memory: \(s.column) \(s.ascending ? "ascending" : "descending") reads back, with no filter rows")
        }
        let old = try? JSONDecoder().decode(TableFilterState.self, from: Data(#"{"rules": [], "showBar": true}"#.utf8))
        check(old != nil && old?.sort == nil, "sort memory: an entry written before sorts were kept reads as no sort")
        let bad = try? JSONDecoder().decode(TableFilterState.self, from: Data(#"{"rules": [{"target": {"kind": "any"}, "op": "Contains", "value": "x"}], "sort": {"column": 7}}"#.utf8))
        check(bad?.sort == nil && bad?.rules.count == 1, "sort memory: a sort that does not read is left out alone (the rows read)")
    }

    @MainActor
    static func model(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("sort-memory.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        guard SelfTestBackup.sqliteExec(path, """
            CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT);
            INSERT INTO customers VALUES (1, 'Anna'), (2, 'Bru');
            CREATE TABLE invoices (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), total REAL, memo TEXT);
            INSERT INTO invoices VALUES (101, 1, 30.0, 'a'), (102, 2, 10.0, 'b'), (103, 1, 20.0, 'c'), (104, 2, 40.0, 'd');
            """) == nil else { check(false, "sort memory: the invented tables made"); return }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest sort memory"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "sort memory: connected"); return }
        @MainActor func open(link: [LinkFilter.Condition]? = nil) -> TableTabModel? {
            let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: "invoices"), link: link)
            m.database = "main"
            return spin(30, until: { !m.loading && !m.columns.isEmpty && m.pageStarted == nil }) ? m : nil
        }
        @MainActor func settled(_ m: TableTabModel) { _ = spin(15, until: { !m.loading }) }
        func mark() -> Int { s.recorder.entries(after: 0).last?.id ?? 0 }
        func pages(after m: Int) -> [String] {
            s.recorder.entries(after: m).map(\.text).filter { $0.hasPrefix("SELECT") && $0.contains("LIMIT") && $0.contains("\"invoices\"") }
        }
        func ids(_ m: TableTabModel) -> [String] { m.grid.rows.map { $0[0] ?? "" } }
        func relaunch() { TableFilterMemory.save(); TableFilterMemory.reloadForTesting(); GridColumnChoices.reloadForTesting() }
        func fileText() -> String { (try? String(contentsOf: TableFilterMemory.file, encoding: .utf8)) ?? "" }
        let prefs = TablePrefs.value
        defer { TablePrefs.value = prefs }
        TablePrefs.value.defaultSort = .keyAscending

        guard let m = open() else { check(false, "sort memory: the table tab loads"); return }
        let key = m.widthKey
        defer { TableFilterMemory.set(key, TableFilterState()); TableFilterMemory.save(); GridColumnChoices.set(key, GridColumnChoice()) }
        check(m.order == nil && ids(m) == ["101", "102", "103", "104"], "sort memory: a table never sorted opens in its key's order")

        // id descending, the owner's case: kept, and back after a relaunch in one page query.
        m.sort(column: 0, asc: false)
        settled(m)
        check(TableFilterMemory.state(key)?.sort == TableSort(column: "id", ascending: false) && TableFilterMemory.state(key)?.rules.isEmpty == true,
              "sort memory: a header click keeps the sort for the table (no filter rows needed)")
        _ = spin(1.0, until: { fileText().contains("\"sort\"") })
        check(fileText().contains("\"sort\""), "sort memory: written to table-filters.json shortly after, without quitting")
        relaunch()
        var at = mark()
        guard let r = open() else { check(false, "sort memory: the tab opens again"); return }
        settled(r)
        var p = pages(after: at)
        check(r.order?.column == "id" && r.order?.asc == false && ids(r) == ["104", "103", "102", "101"]
              && p.count == 1 && p.first?.contains("ORDER BY \"id\" DESC") == true,
              "sort memory: after a relaunch a new tab reads its first page in the remembered order, one page query (\(p))")
        check(r.grid.sorted == GridSort(column: 0, ascending: false), "sort memory: the grid is told which column is sorted, and which way")
        let shown = headerIndicator(r.grid)
        check(shown?.0 == 0 && shown?.1 == false, "sort memory: the header shows the sort indicator on id, descending (\(String(describing: shown)))")
        let titles = r.headerMenu(column: 2).map(\.title)
        let sortAt = titles.firstIndex(of: L("Sort Ascending")) ?? titles.count
        check(Array(titles[sortAt...].prefix(3)) == [L("Sort Ascending"), L("Sort Descending"), L("Clear Sort")],
              "sort memory: a column title's menu sorts either way and clears the sort (\(titles))")

        // Another column, ascending: the key still breaks ties; the Settings default does not apply.
        TablePrefs.value.defaultSort = .keyDescending
        r.sort(column: 2, asc: true)
        settled(r)
        relaunch()
        at = mark()
        guard let r2 = open() else { check(false, "sort memory: the tab opens a third time"); return }
        settled(r2)
        p = pages(after: at)
        check(p.count == 1 && p.first?.contains("ORDER BY \"total\" ASC, \"id\" ASC") == true && ids(r2) == ["102", "103", "101", "104"],
              "sort memory: a remembered sort wins over the Settings default (key descending), the key breaking ties (\(p))")

        // A link into the table keeps the remembered sort, and leaves it remembered.
        let before = TableFilterMemory.state(key)
        guard let l = open(link: [LinkFilter.Condition(column: "customer_id", value: "1")]) else { check(false, "sort memory: the link tab opens"); return }
        settled(l)
        check(l.order?.column == "total" && ids(l) == ["103", "101"] && TableFilterMemory.state(key) == before,
              "sort memory: a tab opened by a link keeps the remembered sort and changes nothing remembered")
        l.sort(column: 2, asc: false)
        settled(l)
        check(TableFilterMemory.state(key)?.sort == TableSort(column: "total", ascending: false) && TableFilterMemory.state(key)?.rules.isEmpty == true,
              "sort memory: a sort changed in a link tab is kept alone (the link's filter is not)")

        // Filter rows and the sort share the entry: removing every row keeps the sort; clearing the sort keeps the rows.
        var f = FilterRule(); f.target = .column("memo"); f.op = .notEqual; f.value = "z"
        r2.filters = [f]
        r2.sort(column: 0, asc: false)
        settled(r2)
        check(TableFilterMemory.state(key)?.rules.count == 1 && TableFilterMemory.state(key)?.sort?.column == "id", "sort memory: rows and sort kept together")
        r2.removeFilter(f.id)
        check(TableFilterMemory.state(key)?.rules.isEmpty == true && TableFilterMemory.state(key)?.sort?.column == "id",
              "sort memory: removing every filter row keeps the remembered sort")
        r2.filters = [f]
        r2.clearSort()
        settled(r2)
        check(r2.order == nil && TableFilterMemory.state(key)?.sort == nil && TableFilterMemory.state(key)?.rules.count == 1,
              "sort memory: Clear Sort forgets the sort and keeps the rows")
        check(r2.grid.sorted == nil && r2.lastSQL.contains("ORDER BY \"id\" DESC"), "sort memory: cleared, the Settings default orders the page again")
        r2.removeFilter(f.id)
        TableFilterMemory.save()
        check(TableFilterMemory.state(key) == nil && !fileText().contains(key), "sort memory: no rows and no sort: the table is forgotten")

        // A column the table no longer has: dropped and forgotten, the default order used.
        TablePrefs.value.defaultSort = .keyAscending
        TableFilterMemory.set(key, TableFilterState(sort: TableSort(column: "fax", ascending: true)))
        at = mark()
        guard let g = open() else { check(false, "sort memory: the tab with a lost column opens"); return }
        settled(g)
        p = pages(after: at)
        check(g.order == nil && p.count == 1 && !(p.first ?? "fax").contains("fax") && TableFilterMemory.state(key) == nil,
              "sort memory: a sort on a column the table lost is dropped without a word and forgotten (\(p))")

        // A column the Columns popover leaves out: the same.
        GridColumnChoices.set(key, GridColumnChoice(hidden: ["memo"]))
        TableFilterMemory.set(key, TableFilterState(sort: TableSort(column: "memo", ascending: false)))
        at = mark()
        guard let h = open() else { check(false, "sort memory: the tab with a hidden sort column opens"); return }
        settled(h)
        p = pages(after: at)
        check(h.order == nil && p.count == 1 && !(p.first ?? "memo").contains("memo") && TableFilterMemory.state(key) == nil,
              "sort memory: a sort on a column the Columns popover leaves out is dropped and forgotten too (\(p))")

        // The column choice (columns and order) comes back in a new tab after a relaunch, with the sort.
        h.sort(column: 0, asc: false)
        settled(h)
        h.setGridChoice(GridColumnChoice(hidden: ["customer_id"], order: .alphabetical))
        settled(h)
        relaunch()
        at = mark()
        guard let k = open() else { check(false, "sort memory: the tab with a column choice opens"); return }
        settled(k)
        p = pages(after: at)
        check(k.gridChoice == GridColumnChoice(hidden: ["customer_id"], order: .alphabetical) && k.grid.columns.map(\.name) == ["id", "memo", "total"]
              && k.order?.column == "id" && p.count == 1,
              "sort memory: the column choice (left out, alphabetical) and the sort both come back after a relaunch, one page query (\(k.grid.columns.map(\.name)))")
    }

    /// The header's sort indicator once `data` is in a real grid: the sorted column and its direction.
    @MainActor
    static func headerIndicator(_ data: GridData) -> (Int, Bool)? {
        let host = NSHostingView(rootView: DataGrid(data: data).frame(width: 700, height: 300))
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 700, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        defer { w.contentView = nil; w.close() }
        var table: GridTableView?
        _ = spin(5, until: {
            host.layoutSubtreeIfNeeded()
            @MainActor func walk(_ v: NSView) { if table == nil, let t = v as? GridTableView { table = t }; v.subviews.forEach(walk) }
            walk(host)
            return (table?.numberOfRows ?? 0) > 0
        })
        guard let table, let sd = table.sortDescriptors.first, let k = sd.key, let i = Int(k),
              let col = table.tableColumns.first(where: { $0.identifier.rawValue == "c\(i)" }), table.indicatorImage(in: col) != nil else { return nil }
        return (i, sd.ascending)
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
