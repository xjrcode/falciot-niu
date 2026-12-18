import Foundation

/// What acts on a table row later (a Row panel field's commit, a value menu's action) finds its row by identity, not
/// by position: on a SQLite table, rows taken out above it, a reload and Discard, checked through the model. Also the
/// Row panel's helpers with stale rows, and the Settings page height cap.
enum SelfTestRowIdentity {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        settingsCap(check)
        rows(dir, check)
    }

    private static func settingsCap(_ check: (Bool, String) -> Void) {
        let H = SettingsPageHeight.self
        check(H.cap(screen: 1000, override: nil) == 880 && H.cap(screen: 300, override: nil) == 240 && H.cap(screen: nil, override: nil) == 680,
              "settings page: capped at the screen's height minus \(Int(H.screenMargin)) pt, never under \(Int(H.minimum)) (\(H.cap(screen: 1000, override: nil)), \(H.cap(screen: 300, override: nil)), \(H.cap(screen: nil, override: nil)))")
        check(H.cap(screen: 1000, override: "420") == 420 && H.cap(screen: 1000, override: "0") == 880
              && H.cap(screen: 1000, override: "-5") == 880 && H.cap(screen: 1000, override: "tall") == 880 && H.cap(screen: 1000, override: "inf") == 880,
              "settings page: a positive override wins, anything else in it is ignored")
        check(H.pageCap(screen: 1400, override: nil) == H.preferred && H.pageCap(screen: 500, override: nil) == 380
              && H.pageCap(screen: 1400, override: "900") == 900,
              "settings page: never taller than \(Int(H.preferred)) pt on a large screen, the screen's cap on a small one")
    }

    @MainActor
    private static func rows(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("row-identity.sqlite").path
        _ = SelfTestBackup.sqliteExec(path, """
            CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, note TEXT);
            INSERT INTO items VALUES (1, 'one', 'a'), (2, 'two', 'b'), (3, 'three', 'c');
            """)
        var c = ConnectionConfig()
        c.name = "Selftest row identity"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let m: TableTabModel? = SelfTestBackup.wait(15) { () -> TableTabModel? in
            do { try await s.connect() } catch { return nil }
            guard let d = s.sql else { return nil }
            let m = TableTabModel(session: s, driver: d, table: TableRef(name: "items"))
            for _ in 0..<500 where m.loading || m.grid.rows.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
            return m
        } ?? nil
        guard let m, m.grid.rows.count == 3 else { check(false, "row identity: the SQLite table loads"); return }
        let note = 2

        // Two new rows; a commit made for the second; the first taken back (the second moves up one place).
        m.addRow(); m.addRow()
        let set0 = m.grid.rowSet
        let toFifth = RowDetail.commit(m, row: 4, col: note)
        let menu = CellValueMenu.items(m, rows: IndexSet(integer: 4), col: note)
        if let ch = m.pendingChanges.first(where: { $0.statement.contains("INSERT") }) { ch.revert() }
        check(m.grid.rows.count == 4 && m.grid.rowSet != set0, "row identity: taking a new row back moves the rows below it (rows \(m.grid.rows.count), row set \(set0) → \(m.grid.rowSet))")
        toFifth("late")
        check(m.grid.rows[3][note] == "late" && m.grid.rows.prefix(3).allSatisfy { $0[note] != "late" },
              "row identity: a field's commit follows its row to its new place (\(m.grid.rows.map { $0[note] ?? "NULL" }))")
        menu.first { $0.title == L("Set NULL") }?.action()
        check(m.grid.rows[3][note] == nil && m.grid.rows[2][note] == "c", "row identity: a value menu made before the move acts on its own row")

        // A reload: every row is new, what was made before writes nothing.
        m.discardAll()
        let toThird = RowDetail.commit(m, row: 2, col: note)
        let menu2 = CellValueMenu.items(m, rows: IndexSet(integer: 2), col: note)
        let set1 = m.grid.rowSet
        if let rs = try? m.driver.query("SELECT * FROM items") { m.show(rs) }
        toThird("stale")
        menu2.first { $0.title == L("Set NULL") }?.action()
        check(m.grid.rowSet != set1 && !m.hasChanges && m.grid.rows.map { $0[note] } == ["a", "b", "c"],
              "row identity: after a reload, a commit or menu made for the old rows writes nothing (\(m.grid.rows.map { $0[note] ?? "NULL" }))")

        // Discard with a new row selected: the selection does not point past the end.
        m.addRow()
        m.selection = IndexSet(integer: 3)
        m.discardAll()
        check(m.selection.allSatisfy { $0 < m.grid.rows.count }, "row identity: Discard leaves no selection past the last row (\(Array(m.selection)))")

        // The panel's helpers with rows that are not there any more: no trap, nothing shown for them.
        let stale = RowDetail.bulkValue(m, rows: [0, 7, 9], col: 9)
        let match = RowDetail.matching(m, row: 9, search: "x")
        check(stale == BulkValue.of([nil], defaulted: [false]) && match.count == m.grid.columns.count,
              "row identity: the Row panel's helpers take stale rows and columns without trapping (\(stale), \(match))")
    }
}
