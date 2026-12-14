import AppKit
import SQLite3
import SwiftUI

/// The grid's chosen columns (`GridColumns`, `GridColumnChoices`, `TableTabModel.setGridChoice`) and the Row panel's
/// field order. Offline, on invented SQLite tables in the self-test's folder:
/// - as data: the columns always read (the primary key; every column of a table without one; none in a view), the
///   SELECT list (`*` when nothing is left out in table order), names the table no longer has dropped, the SELECT in
///   every dialect, the stored choice per table in the profile;
/// - through a table tab on a real database: the page reads only the chosen columns in the chosen order, the key
///   always; an edit, a delete and a new row made in that grid are saved by running their statements on the database,
///   which then holds exactly the change (other rows and the columns not read untouched, a new row's columns not read
///   take their defaults); a sort on a column left out is dropped; a filter on it still applies; the Row panel and
///   Export start from the chosen columns; unsaved changes are asked about first; a new tab of the table reads the
///   choice back; a column added later is shown; a table without a primary key reads every column;
/// - the Row panel: its order setting's default, and in a window Tab going from field to field in alphabetical order.
enum SelfTestGridColumns {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        data(check)
        store(check)
        model(root, check)
    }

    // MARK: As data

    static func data(_ check: (Bool, String) -> Void) {
        let cols = ["id", "name", "email", "phone", "city"]
        let pk = GridColumns.locked(columns: cols, primaryKey: ["id"], isView: false)
        check(pk == ["id"] && GridColumns.locked(columns: cols, primaryKey: [], isView: false) == Set(cols)
              && GridColumns.locked(columns: cols, primaryKey: [], isView: true).isEmpty,
              "grid columns: always read: the primary key; every column without one; none in a (read-only) view")
        check(GridColumns.selectList(columns: cols, choice: GridColumnChoice(), locked: pk) == nil
              && GridColumns.selectList(columns: [], choice: GridColumnChoice(hidden: ["name"]), locked: []) == nil,
              "grid columns: nothing left out in table order, or the columns not known, reads SELECT *")
        check(GridColumns.selectList(columns: cols, choice: GridColumnChoice(hidden: ["id", "email", "gone"]), locked: pk) == ["id", "name", "phone", "city"],
              "grid columns: the columns left out are not read; the key always is; a name the table no longer has is ignored")
        check(GridColumns.selectList(columns: cols, choice: GridColumnChoice(order: .alphabetical), locked: pk) == ["city", "email", "id", "name", "phone"]
              && GridColumns.selectList(columns: cols, choice: GridColumnChoice(hidden: ["name"], order: .alphabetical), locked: Set(cols)) == ["city", "email", "id", "name", "phone"],
              "grid columns: alphabetical lists every column read by name; without a key nothing can be left out")
        check(GridColumns.pruned(GridColumnChoice(hidden: ["gone", "phone", "email"], order: .alphabetical), columns: cols)
              == GridColumnChoice(hidden: ["email", "phone"], order: .alphabetical),
              "grid columns: what is kept drops the names the table no longer has")
        let t = TableRef(schema: "crm", name: "customers")
        let sqls = [SQLDialect.postgres, .mysql, .sqlite, .sqlserver, .bigquery].map { $0.selectPage(t, columns: ["id", "name"], where: nil, orderBy: nil, limit: 10, offset: 0) }
        check(sqls[0].hasPrefix("SELECT \"id\", \"name\" FROM ") && sqls[1].hasPrefix("SELECT `id`, `name` FROM ") && sqls[2].hasPrefix("SELECT \"id\", \"name\" FROM ")
              && sqls[3].hasPrefix("SELECT [id], [name] FROM ") && sqls[4].hasPrefix("SELECT `id`, `name` FROM ")
              && SQLDialect.postgres.selectPage(t, where: nil, orderBy: nil, limit: 10, offset: 0).hasPrefix("SELECT * FROM "),
              "grid columns: the page's SELECT lists the chosen columns, quoted as each engine quotes (\(sqls[3]))")
        let dec = try? JSONDecoder().decode(GridColumnChoice.self, from: Data(#"{"hidden":["a"],"order":"sideways"}"#.utf8))
        check(dec == GridColumnChoice(hidden: ["a"]) && dec?.order == nil, "grid columns: an unknown stored order reads as none of its own (the default), the rest kept")
        let old = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"theme":"dark"}"#.utf8))
        let fresh = AppSettings().table
        check(fresh.filterColumnOrder == .table && fresh.rowPanelColumnOrder == .table && fresh.gridColumnOrder == .table
              && old?.table.filterColumnOrder == .table && old?.table.rowPanelColumnOrder == .table && old?.table.gridColumnOrder == .table,
              "column order settings: the filter list, the Row panel and the grid's default are Table order, new and in an older settings file")
        var written = AppSettings()
        written.table.filterColumnOrder = .alphabetical; written.table.rowPanelColumnOrder = .alphabetical; written.table.gridColumnOrder = .alphabetical
        let back = (try? JSONEncoder().encode(written)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        check(back?.table == written.table, "column order settings: the three are written to the settings file and read back")
        // The grid's default (Settings) against a table's own order.
        check(GridColumns.selectList(columns: cols, choice: GridColumnChoice(), locked: pk, defaultOrder: .alphabetical) == ["city", "email", "id", "name", "phone"]
              && GridColumns.selectList(columns: cols, choice: GridColumnChoice(order: .table), locked: pk, defaultOrder: .alphabetical) == nil
              && GridColumns.selectList(columns: cols, choice: GridColumnChoice(order: .alphabetical), locked: pk, defaultOrder: .table) == ["city", "email", "id", "name", "phone"],
              "grid default order: a table without its own follows the default in Settings; one with its own keeps it either way")
        check(GridColumns.own(.alphabetical, defaultOrder: .table) == .alphabetical && GridColumns.own(.table, defaultOrder: .table) == nil
              && GridColumns.own(.table, defaultOrder: .alphabetical) == .table,
              "grid default order: Apply keeps an order of the table's own only when it differs from the default")
    }

    @MainActor
    static func store(_ check: (Bool, String) -> Void) {
        let a = "selftest|a|main|customers", b = "selftest|b|main|customers"
        GridColumnChoices.set(a, GridColumnChoice(hidden: ["email"], order: .alphabetical))
        GridColumnChoices.set(b, GridColumnChoice(hidden: ["phone"]))
        GridColumnChoices.reloadForTesting()
        let inProfile = Paths.profile.map { GridColumnChoices.file.path.hasPrefix($0.path) } ?? false
        check(inProfile && GridColumnChoices.choice(a) == GridColumnChoice(hidden: ["email"], order: .alphabetical)
              && GridColumnChoices.choice(b) == GridColumnChoice(hidden: ["phone"]) && GridColumnChoices.choice("selftest|none") == GridColumnChoice(),
              "grid columns: each table's choice is kept on its own in the profile's grid-columns.json and read back")
        GridColumnChoices.set(a, GridColumnChoice())
        GridColumnChoices.set(b, GridColumnChoice())
        GridColumnChoices.reloadForTesting()
        let text = (try? String(contentsOf: GridColumnChoices.file, encoding: .utf8)) ?? ""
        check(GridColumnChoices.choice(a) == GridColumnChoice() && !text.contains("selftest|a"), "grid columns: back to every column in table order, the table is forgotten")
    }

    // MARK: Through a table tab

    private static func query(_ path: String, _ sql: String) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [String] = []
        while sqlite3_step(st) == SQLITE_ROW {
            out.append((0..<sqlite3_column_count(st)).map { sqlite3_column_text(st, $0).map { String(cString: $0) } ?? "NULL" }.joined(separator: "|"))
        }
        return out
    }

    @MainActor
    static func model(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("grid-columns.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        guard SelfTestBackup.sqliteExec(path, """
            CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, email TEXT, phone TEXT, city TEXT, address TEXT, status TEXT DEFAULT 'new');
            INSERT INTO customers VALUES (1, 'Anna', 'a@example.com', '+34 1', 'Lleida', 'Carrer Major 1', 'gold'),
              (2, 'Bru', 'b@example.com', '+34 2', 'Reus', 'Plaça Nova 2', 'silver'),
              (3, 'Cesc', 'c@example.com', '+34 3', 'Vic', 'Rambla 3', 'gold'),
              (4, 'Dana', 'd@example.com', '+34 4', 'Olot', 'Passeig 4', 'new');
            CREATE TABLE visits (who TEXT, place TEXT, day TEXT);
            INSERT INTO visits VALUES ('Anna', 'Lleida', 'mon'), ('Bru', 'Reus', 'tue');
            """) == nil else { check(false, "grid columns: the invented tables made"); return }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest grid columns"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "grid columns: connected"); return }
        @MainActor func open(_ name: String) -> TableTabModel? {
            let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: name))
            m.database = "main"
            return spin(30, until: { !m.loading && !m.grid.rows.isEmpty && !m.columns.isEmpty }) ? m : nil
        }
        @MainActor func settled(_ m: TableTabModel) { _ = spin(15, until: { !m.loading }) }
        func names(_ m: TableTabModel) -> [String] { m.grid.columns.map(\.name) }
        func run(_ statements: [String]) -> Bool { statements.allSatisfy { SelfTestBackup.sqliteExec(path, $0) == nil } }
        let key = "\"id\""
        let savedRowOrder = TablePrefs.value.rowPanelColumnOrder
        defer { TablePrefs.value.rowPanelColumnOrder = savedRowOrder }

        guard let m = open("customers") else { check(false, "grid columns: the table tab loads"); return }
        defer { GridColumnChoices.set(m.widthKey, GridColumnChoice()) }
        check(m.lastSQL.hasPrefix("SELECT * FROM ") && names(m) == ["id", "name", "email", "phone", "city", "address", "status"],
              "grid columns: a table never chosen for reads SELECT * (\(m.lastSQL))")

        // The Row panel, every column read: alphabetical order, and Tab in that order.
        rowPanel(m, check)
        // Settings and the in-place controls: one setting, shown live both ways.
        liveLink(m, check)

        // A sort on email, then email, phone and (asked for, refused) the key left out, alphabetical.
        m.sort(column: 2, asc: false)
        settled(m)
        m.columnsMoved(["status", "id", "name", "email", "phone", "city", "address"])
        let dragged = m.columnOrder
        m.setGridChoice(GridColumnChoice(hidden: ["email", "phone", "id"], order: .alphabetical))
        settled(m)
        check(names(m) == ["address", "city", "id", "name", "status"] && m.lastSQL.hasPrefix("SELECT \"address\", \"city\", \"id\", \"name\", \"status\" FROM "),
              "grid columns: the page reads only the chosen columns, in alphabetical order, the key always (\(m.lastSQL))")
        check(m.order == nil && !m.lastSQL.contains("\"email\" DESC") && dragged != nil && m.columnOrder == nil,
              "grid columns: a sort on a column left out is dropped (the key orders again); an order dragged in the grid gives way to A–Z chosen")
        check(m.gridChoice == GridColumnChoice(hidden: ["id", "email", "phone"], order: .alphabetical) && m.hiddenColumns == ["email", "phone"],
              "grid columns: the choice is what was asked (the key stays read)")

        // An edit of a cell shown: by the key; the database changes that cell of that row only.
        let r2 = m.grid.rows.firstIndex { $0[2] == "2" } ?? -1
        m.edit(row: r2, col: 3, value: "Bruna")
        let upd = m.pendingStatements()
        let updOK = upd == ["UPDATE \"customers\" SET \"name\" = 'Bruna' WHERE \(key) = '2'"] && run(upd)
        m.discard()
        check(updOK && query(path, "SELECT * FROM customers WHERE id IN (1, 2) ORDER BY id")
              == ["1|Anna|a@example.com|+34 1|Lleida|Carrer Major 1|gold", "2|Bruna|b@example.com|+34 2|Reus|Plaça Nova 2|silver"],
              "grid columns: an edit saves by the key and changes that cell only; the columns not read keep their values (\(upd))")

        // A delete: by the key, one row.
        let r3 = m.grid.rows.firstIndex { $0[2] == "3" } ?? -1
        m.deleteRows(IndexSet(integer: r3))
        let del = m.pendingStatements()
        let delOK = del == ["DELETE FROM \"customers\" WHERE \(key) = '3'"] && run(del)
        m.discard()
        check(delOK && query(path, "SELECT id FROM customers ORDER BY id") == ["1", "2", "4"], "grid columns: a delete saves by the key and removes that row only (\(del))")

        // A new row: only what was typed is inserted; the columns not read take their defaults (not NULL).
        m.addRow()
        let rn = m.grid.rows.count - 1
        m.edit(row: rn, col: 3, value: "Eva")
        let ins = m.pendingStatements()
        let insOK = ins == ["INSERT INTO \"customers\" (\"name\") VALUES ('Eva')"] && run(ins)
        m.discard()
        check(insOK && query(path, "SELECT name, email, status FROM customers WHERE id = 5") == ["Eva|NULL|new"],
              "grid columns: a new row inserts only its typed cells; a column not read takes its default (\(ins))")

        // A filter on a column left out still applies (a WHERE); the Row panel and Export start from the chosen columns.
        m.userReload()
        settled(m)
        var f = FilterRule(); f.target = .column("email"); f.op = .equal; f.value = "d@example.com"
        m.filters = [f]
        m.applyAll()
        settled(m)
        check(m.grid.rows.count == 1 && m.grid.rows.first?[3] == "Dana" && m.lastSQL.contains("WHERE \"email\" = 'd@example.com'") && !names(m).contains("email"),
              "grid columns: a filter on a column not read still applies")
        var anyRule = FilterRule(); anyRule.target = .any; anyRule.op = .equal; anyRule.value = "b@example.com"
        m.filters = [anyRule]
        m.applyAll()
        settled(m)
        check(m.grid.rows.count == 1 && m.grid.rows.first?[3] == "Bruna" && m.lastSQL.contains("\"email\""),
              "grid columns: Any column searches every column of the table, those not read too")
        m.filters = [f]
        m.applyAll()
        settled(m)
        let fields = RowDetail.matching(m, row: 0, search: "").map { m.grid.columns[$0].name }
        let export = TableExportModel(tableTab: m)
        check(fields == names(m) && export.choices.filter(\.include).map(\.column.name) == ["id", "name", "city", "address", "status"]
              && export.choices.count == 7,
              "grid columns: the Row panel lists the columns read; Export offers every column with those not read unticked")
        m.showAllRows()
        settled(m)

        // Unsaved changes: asked about first; nothing changes until the person agrees.
        var asked: Confirmation?
        m.ask = { asked = $0 }
        m.edit(row: 0, col: 3, value: "pending")
        m.setGridChoice(GridColumnChoice())
        let waited = asked != nil && m.gridChoice.hidden.count == 3
        asked?.action()
        settled(m)
        check(waited && m.gridChoice == GridColumnChoice() && m.lastSQL.hasPrefix("SELECT * FROM ") && !m.hasChanges,
              "grid columns: with unsaved changes the choice asks first (Discard), as a reload does, then applies")
        m.ask = nil
        m.setGridChoice(GridColumnChoice(hidden: ["phone"]))
        settled(m)

        // Another tab of the table (a new launch reads the same file): the choice comes back.
        GridColumnChoices.reloadForTesting()
        let reopened = open("customers")
        check(reopened?.gridChoice == GridColumnChoice(hidden: ["phone"]) && reopened.map(names) == ["id", "name", "email", "city", "address", "status"],
              "grid columns: a new tab of the table reads its choice back (\(reopened.map(names) ?? []))")

        // A column added later is shown; a stored name the table no longer has is dropped.
        _ = SelfTestBackup.sqliteExec(path, "ALTER TABLE customers ADD COLUMN vip INTEGER DEFAULT 0")
        GridColumnChoices.set(m.widthKey, GridColumnChoice(hidden: ["phone", "fax"]))
        let later = open("customers")
        check(later.map(names) == ["id", "name", "email", "city", "address", "status", "vip"] && later?.hiddenColumns == ["phone"],
              "grid columns: a column added to the table later is shown; a remembered one it no longer has is ignored")

        // The grid's default order in Settings: a table with no order of its own follows it; one with its own keeps it.
        let savedGrid = TablePrefs.value.gridColumnOrder
        TablePrefs.value.gridColumnOrder = .alphabetical
        GridColumnChoices.set(m.widthKey, GridColumnChoice(order: .table))
        let own = open("customers"), follows = open("visits")
        TablePrefs.value.gridColumnOrder = savedGrid
        check(own.map(names) == ["id", "name", "email", "phone", "city", "address", "status", "vip"] && own?.lastSQL.hasPrefix("SELECT * FROM ") == true
              && follows.map(names) == ["day", "place", "who"],
              "grid default order: with A–Z in Settings a table without its own order is alphabetical (\(follows.map(names) ?? [])); one set to Table order keeps it")
        GridColumnChoices.set(m.widthKey, GridColumnChoice())
        if let v = follows { popoverOrder(v, check) }

        // A table without a primary key: every column is read (edits find the row by all of them); the order applies.
        guard let v = open("visits") else { check(false, "grid columns: the table without a key loads"); return }
        defer { GridColumnChoices.set(v.widthKey, GridColumnChoice()) }
        v.setGridChoice(GridColumnChoice(hidden: ["place"], order: .alphabetical))
        settled(v)
        v.deleteRows(IndexSet(integer: 0))
        let vdel = v.pendingStatements()
        v.discard()
        check(names(v) == ["day", "place", "who"] && v.hiddenColumns.isEmpty
              && vdel == ["DELETE FROM \"visits\" WHERE \"day\" = 'mon' AND \"place\" = 'Lleida' AND \"who\" = 'Anna'"],
              "grid columns: without a primary key every column is read, in the chosen order, and a delete names them all (\(vdel))")
    }

    // MARK: The Row panel's order

    @MainActor
    private static func rowPanel(_ m: TableTabModel, _ check: (Bool, String) -> Void) {
        let all = Array(m.grid.columns.indices)
        let abc = RowDetail.ordered(m, all, .alphabetical).map { m.grid.columns[$0].name }
        check(abc == ["address", "city", "email", "id", "name", "phone", "status"] && RowDetail.ordered(m, all, .table) == all,
              "row panel order: alphabetical by the column's name, or the table's order")
        TablePrefs.value.rowPanelColumnOrder = .alphabetical
        m.selection = IndexSet(integer: 0)
        m.showDetail = true
        let host = NSHostingView(rootView: RowDetail(model: m).frame(width: 280, height: 700))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        defer { w.contentView = nil; w.close() }
        func settle(_ seconds: Double) { _ = spin(seconds, until: { false }); host.layoutSubtreeIfNeeded(); host.displayIfNeeded() }
        settle(0.6)
        guard let live = RowPanelLive.lastMade, let city = m.columnIndex("city") else { check(false, "row panel order: the panel's fields"); return }
        live.activate(city, .typeText)
        settle(0.5)
        let first = (w.firstResponder as? NSTextView)?.string
        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: w.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                                    isARepeat: false, keyCode: 48) { w.sendEvent(e) }
        settle(0.4)
        let next = (w.firstResponder as? NSTextView)?.string
        check(first == "Lleida" && next == "a@example.com",
              "row panel order: alphabetical, Tab goes from a field to the next one shown (city → email, not address): \(first ?? "-") → \(next ?? "-")")
        check(m.pendingStatements().isEmpty, "row panel order: changing the order stages nothing")
        m.showDetail = false
        m.selection = []
    }

    // MARK: Settings and the in-place controls

    /// Hosts `view` in an off-screen key window.
    @MainActor
    private static func window<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        w.makeKeyAndOrderFront(nil)
        return (w, host)
    }

    /// The segmented controls in `v` (by their AppKit anchors), each as its segments left to right.
    @MainActor
    private static func segments(_ v: NSView) -> [[SegmentAnchorView]] {
        var anchors: [SegmentAnchorView] = []
        func walk(_ v: NSView) {
            if let a = v as? SegmentAnchorView, !a.isHiddenOrHasHiddenAncestor { anchors.append(a) }
            v.subviews.forEach(walk)
        }
        walk(v)
        func frame(_ a: SegmentAnchorView) -> NSRect { a.convert(a.bounds, to: nil) }
        let byLine: [Int: [SegmentAnchorView]] = Dictionary(grouping: anchors) { (a: SegmentAnchorView) -> Int in Int(frame(a).midY.rounded()) }
        return byLine.keys.sorted(by: >).map { (k: Int) -> [SegmentAnchorView] in
            (byLine[k] ?? []).sorted { (a: SegmentAnchorView, b: SegmentAnchorView) -> Bool in frame(a).minX < frame(b).minX }
        }
    }

    /// Which segment is chosen (-1: none found).
    @MainActor
    private static func chosen(_ v: NSView) -> Int { segments(v).first?.firstIndex { $0.selected } ?? -1 }

    /// A click on segment `i` of the first segmented control in `v`, as the window gets it.
    @MainActor
    private static func click(segment i: Int, in v: NSView, _ w: NSWindow) {
        guard let a = segments(v).first, i < a.count else { return }
        let f = a[i].convert(a[i].bounds, to: nil), p = NSPoint(x: f.midX, y: f.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                          pressure: type == .leftMouseDown ? 1 : 0) { w.sendEvent(e) }
        }
    }

    /// Which segment each segmented control in `v` has chosen, top to bottom.
    @MainActor
    private static func choices(_ v: NSView) -> [Int] { segments(v).map { $0.firstIndex { $0.selected } ?? -1 } }

    /// A click on segment `i` of the `n`th segmented control in `v` (top to bottom).
    @MainActor
    private static func click(control n: Int, segment i: Int, in v: NSView, _ w: NSWindow) {
        let all = segments(v)
        guard n < all.count, i < all[n].count else { return }
        let a = all[n][i], f = a.convert(a.bounds, to: nil), p = NSPoint(x: f.midX, y: f.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                          pressure: type == .leftMouseDown ? 1 : 0) { w.sendEvent(e) }
        }
    }

    /// Settings' Column order card and the in-place controls (the filter's Column list and the Row panel) in windows
    /// side by side: a choice in one shows in the other at once, both ways, and is the setting itself.
    @MainActor
    private static func liveLink(_ m: TableTabModel, _ check: (Bool, String) -> Void) {
        let saved = TablePrefs.value
        defer { TablePrefs.value = saved }
        TablePrefs.value.filterColumnOrder = .table
        TablePrefs.value.rowPanelColumnOrder = .table
        TablePrefs.value.gridColumnOrder = .table
        m.selection = IndexSet(integer: 0)
        m.showDetail = true
        defer { m.showDetail = false; m.selection = [] }
        let (sw, sv) = window(ColumnOrderSettingsCard().padding(20), width: 680, height: 420)
        let (fw, fv) = window(ColumnChoiceList(columns: m.filterColumns, primaryKey: m.primaryKey, current: .any) { _ in }, width: 300, height: 420)
        let (rw, rv) = window(RowDetail(model: m), width: 280, height: 500)
        defer { for w in [sw, fw, rw] { w.contentView = nil; w.close() } }
        func settle() { _ = spin(0.5, until: { false }); for v in [sv, fv, rv] { v.layoutSubtreeIfNeeded(); v.displayIfNeeded() } }
        settle()
        guard choices(sv).count == 3 else { check(false, "column order settings: three controls in Settings (found \(choices(sv).count))"); return }
        check(choices(sv) == [0, 0, 0] && chosen(fv) == 0 && chosen(rv) == 0,
              "column order settings: Settings shows the three settings, Table order; so do the in-place controls")
        // Settings → in place.
        for n in 0..<3 { click(control: n, segment: 1, in: sv, sw) }
        settle()
        let v = TablePrefs.value
        check(v.filterColumnOrder == .alphabetical && v.rowPanelColumnOrder == .alphabetical && v.gridColumnOrder == .alphabetical,
              "column order settings: a click on Alphabetical in each Settings row changes its setting (\(choices(sv)))")
        check(chosen(fv) == 1 && chosen(rv) == 1, "column order settings: a change in Settings shows at once in the open Column list and Row panel (A–Z)")
        // In place → Settings.
        click(segment: 0, in: fv, fw)
        click(segment: 0, in: rv, rw)
        settle()
        check(TablePrefs.value.filterColumnOrder == .table && TablePrefs.value.rowPanelColumnOrder == .table && TablePrefs.value.gridColumnOrder == .alphabetical
              && choices(sv) == [0, 0, 1],
              "column order settings: a click on Table in the Column list and the Row panel shows at once in Settings (\(choices(sv))); the grid's default stays")
    }

    /// The Columns popover's order control against the default in Settings: it opens on the order the table has (its
    /// own, or the default); Apply keeps an order of the table's own only when it differs from the default.
    @MainActor
    private static func popoverOrder(_ m: TableTabModel, _ check: (Bool, String) -> Void) {
        let saved = TablePrefs.value.gridColumnOrder
        defer { TablePrefs.value.gridColumnOrder = saved }
        TablePrefs.value.gridColumnOrder = .alphabetical
        func run(_ initial: GridColumnChoice, click i: Int) -> (opened: Int, applied: GridColumnChoice?) {
            var applied: GridColumnChoice?
            let p = GridColumnsPopover(columns: m.filterColumns, primaryKey: m.primaryKey, locked: m.lockedColumns, isView: m.isView,
                                       initial: initial) { applied = $0 }
            let (w, v) = window(p, width: 300, height: 360)
            defer { w.contentView = nil; w.close() }
            _ = spin(0.5, until: { false })
            v.layoutSubtreeIfNeeded()
            let opened = chosen(v)
            click(segment: i, in: v, w)
            _ = spin(0.3, until: { false })
            let clicked = chosen(v)
            // Return as the app gets it: a key equivalent first (Apply is the default button), the focused field next.
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: w.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                        isARepeat: false, keyCode: 36), !w.performKeyEquivalent(with: e) { w.sendEvent(e) }
            _ = spin(0.5, until: { applied != nil })
            return (opened, clicked == i ? applied : nil)
        }
        let a = run(GridColumnChoice(), click: 0)
        check(a.opened == 1 && a.applied == GridColumnChoice(order: .table),
              "grid default order: the popover opens on the default (A–Z); Table there is kept as the table's own (\(String(describing: a.applied)))")
        let b = run(GridColumnChoice(order: .table), click: 1)
        check(b.opened == 0 && b.applied == GridColumnChoice(),
              "grid default order: a table's own order shows; choosing the default again leaves the table following it (\(String(describing: b.applied)))")
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
