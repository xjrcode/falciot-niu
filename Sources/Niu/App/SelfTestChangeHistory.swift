import Foundation
import AppKit

/// Change History and undo in a table tab: the statements a restore runs, what it records, the conflict check, the
/// sealed files, and ⌘Z taking pending changes back in the reverse of the order they were made.
enum SelfTestChangeHistory {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        // Settings › Reset Tips.
        var tips = AppSettings()
        tips.saveTourReviewed = true; tips.saveTourHistoryShown = true; tips.globalSQL.guideHidden = true
        tips.globalSQL.buttonUsed = true; tips.globalSQL.donateClicked = true; tips.globalSQL.runs = 7; tips.reviewBeforeSave = true
        check(tips.tipsSeen && !AppSettings().tipsSeen, "settings: tips seen once a first-time step was")
        tips.resetTips()
        check(!tips.tipsSeen && tips.globalSQL.donateClicked && tips.globalSQL.runs == 7 && tips.reviewBeforeSave,
              "settings: Reset Tips brings the first-time steps back and keeps the choices")
        revert(check)
        store(root, check)
        undo(root, check)
    }

    private static func entry(_ op: ChangeOp, _ rows: [ChangeRow], schema: String? = "public") -> ChangeEntry {
        ChangeEntry(connectionID: "c", connection: "Demo", tag: "", kind: DBKind.postgres.rawValue, database: "shop",
                    schema: schema, table: "members", op: op, rows: rows)
    }

    private static func v(_ n: String, _ x: String?) -> ChangeValue { ChangeValue(name: n, value: x) }

    @MainActor
    private static func revert(_ check: (Bool, String) -> Void) {
        let upd = ChangeRow(key: [v("id", "7")], before: [v("city", "Girona"), v("note", nil)], after: [v("city", "Olot"), v("note", "it's new")])
        let e = entry(.update, [upd])
        check(ChangeRevert.sql(e, upd, dialect: .postgres) == "UPDATE \"public\".\"members\" SET \"city\" = 'Girona', \"note\" = NULL WHERE \"id\" = '7'",
              "change history: an update is restored by setting the old values, found by its key (\(ChangeRevert.sql(e, upd, dialect: .postgres) ?? "nil"))")
        check(ChangeRevert.sql(e, upd, fields: ["note"], dialect: .mysql) == "UPDATE `public`.`members` SET `note` = NULL WHERE `id` = '7'",
              "change history: restoring some fields sets only those")
        // A key column the update changed: the restore finds the row by its new value.
        let moved = ChangeRow(key: [v("id", "7")], before: [v("id", "7")], after: [v("id", "8")])
        check(ChangeRevert.sql(entry(.update, [moved]), moved, dialect: .postgres)?.hasSuffix("WHERE \"id\" = '8'") == true,
              "change history: an update of the key is restored where the key is now")
        let del = ChangeRow(key: [v("id", "3")], before: [v("id", "3"), v("name", "O'Brien")])
        check(ChangeRevert.sql(entry(.delete, [del]), del, dialect: .postgres) == "INSERT INTO \"public\".\"members\" (\"id\", \"name\") VALUES ('3', 'O''Brien')",
              "change history: a deleted row is inserted again whole")
        let ins = ChangeRow(key: [v("id", "9")], after: [v("id", "9"), v("name", "Pau")])
        check(ChangeRevert.sql(entry(.insert, [ins]), ins, dialect: .sqlite) == "DELETE FROM \"public\".\"members\" WHERE \"id\" = '9'",
              "change history: an inserted row is deleted by its key")
        let serverKey = ChangeRow(key: [], after: [v("name", "Pau")])
        check(ChangeRevert.sql(entry(.insert, [serverKey]), serverKey, dialect: .postgres) == nil,
              "change history: an insert whose key the server made cannot be restored")

        let d = ChangeRevert.draft(e, upd, fields: ["city"])
        check(d.key == [v("id", "7")] && d.before == [v("city", "Olot")] && d.after == [v("city", "Girona")],
              "change history: a restore records the opposite change of the chosen fields")
        check(ChangeRevert.inverse(.delete) == .insert && ChangeRevert.inverse(.insert) == .delete && ChangeRevert.inverse(.update) == .update,
              "change history: a restore's operation is the opposite one")

        let probe = ChangeRevert.probe(e, upd, dialect: .sqlserver)
        check(probe?.sql == "SELECT TOP 2 [city], [note] FROM [public].[members] WHERE [id] = N'7'" && probe?.columns == ["city", "note"],
              "change history: the conflict check reads the changed columns by the key (\(probe?.sql ?? "nil"))")
        check(ChangeRevert.conflicts(e, upd, found: ["Olot", "it's new"], columns: ["city", "note"]).isEmpty,
              "change history: a row as the change left it is no conflict")
        check(ChangeRevert.conflicts(e, upd, found: ["Vic", "it's new"], columns: ["city", "note"]).count == 1,
              "change history: a value changed since is a conflict")
        // The number a database gives back is not the text that was typed.
        let priced = ChangeRow(key: [v("id", "7")], before: [v("total", "84.8")], after: [v("total", "124.90")])
        let p = entry(.update, [priced])
        func clash(_ found: String?, number: Bool = true) -> Int {
            ChangeRevert.conflicts(p, priced, found: [found], columns: ["total"], numbers: number ? ["total"] : []).count
        }
        check(clash("124.9") == 0 && clash("124.900") == 0 && clash("1.249e2") == 0,
              "change history: the same number written another way is no conflict")
        check(clash("124.91") == 1 && clash(nil) == 1 && clash("124.9 ") == 1, "change history: another number, or none, is a conflict")
        check(clash("124.9", number: false) == 1, "change history: a text column is compared as it is written")
        check(!ChangeRevert.sameNumber("0.10000000000000000000000000000000000000001", "0.1") && !ChangeRevert.sameNumber("", "0"),
              "change history: a number too long to read exactly is not taken for another")
        // On a real REAL column: what the probe reads after 124.90 was typed.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("niu-history-\(UUID().uuidString).db").path
        FileManager.default.createFile(atPath: file, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: file) }
        let db = SQLiteDriver(path: file), sold = entry(.update, [priced], schema: nil)
        do {
            try db.connect()
            _ = try db.execute("CREATE TABLE members (id INTEGER PRIMARY KEY, total REAL); INSERT INTO members VALUES (7, '124.90')")
            guard let q = ChangeRevert.probe(sold, priced, dialect: .sqlite) else { check(false, "change history: a probe for an update"); return }
            let rs = try db.query(q.sql)
            let numbers = Set(rs.columns.filter { SQLTypeClass.of($0.typeName, dialect: .sqlite).isNumber }.map(\.name))
            check(rs.rows.first == ["124.9"] && numbers == ["total"]
                    && ChangeRevert.conflicts(sold, priced, found: rs.rows.first, columns: q.columns, numbers: numbers).isEmpty,
                  "change history: 124.90 typed in a REAL column, read back as 124.9, can be restored (\(rs.rows), \(numbers))")
            db.close()
        } catch { check(false, "change history: the conflict check on SQLite (\(error.localizedDescription))") }
        check(ChangeRevert.conflicts(e, upd, found: nil, columns: ["city", "note"]).count == 1,
              "change history: a row gone since is a conflict")
        check(ChangeRevert.conflicts(entry(.delete, [del]), del, found: ["3"], columns: []).count == 1
                && ChangeRevert.conflicts(entry(.delete, [del]), del, found: nil, columns: []).isEmpty,
              "change history: a deleted row's key in use again is a conflict, its absence is not")
    }

    @MainActor
    private static func store(_ root: URL, _ check: (Bool, String) -> Void) {
        if SecretStore.keys == nil { try? SecretStore.use(key: "selftest-key-ABCDE-12345") }
        guard SecretStore.keys != nil else { check(false, "change history: an encryption key for the store"); return }
        let folder = root.appendingPathComponent("ChangeHistory-\(UUID().uuidString)", isDirectory: true)
        let s = ChangeHistoryStore(folder: folder)
        let row = ChangeRow(key: [v("id", "1")], before: [v("name", "Laia Vidal")], after: [v("name", "Laia V.")])
        var old = entry(.update, [row])
        old.date = Date().addingTimeInterval(-40 * 86_400)
        let new = entry(.update, [row])
        s.record(old)
        s.record(new)
        s.flush()
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let plain = files.contains { (try? Data(contentsOf: $0))?.range(of: Data("Laia".utf8)) != nil }
        check(files.count == 2 && files.allSatisfy { $0.pathExtension == "enc" } && !plain,
              "change history: one sealed file per entry, no value readable in it (\(files.count) files)")

        let again = ChangeHistoryStore(folder: folder)
        again.days = 30
        let read = SelfTestBackup.wait(10) { await again.load(); return again.entries.map(\.id) }
        check(read == [new.id], "change history: read back with the key, entries older than the days kept pruned (\(read?.count ?? -1))")
        again.flush()
        let left = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?.count ?? -1
        check(left == 1, "change history: a pruned entry's file is deleted (\(left) left)")

        s.enabled = false
        s.record(entry(.delete, [row]))
        check(s.entries.count == 2, "change history: off, nothing new is kept")
        again.removeAll()
        again.flush()
        check(again.entries.isEmpty && ((try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty ?? true),
              "change history: Clear deletes every entry and file")
    }

    @MainActor
    private static func undo(_ root: URL, _ check: (Bool, String) -> Void) {
        let dir = root.appendingPathComponent("undo-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent("members.csv")
        try? Data("id,name,city\n1,Laia Vidal,Girona\n2,Oriol Mas,Reus\n3,Nora Pons,Vic\n".utf8).write(to: u)
        var c = ConnectionConfig()
        c.name = "selftest undo"; c.kind = .csv; c.filePath = u.path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "undo: the table tab's connection"); return }
        let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: "members"))
        guard spin(30, until: { !m.loading && m.grid.rows.count == 3 }) else { check(false, "undo: the table tab read"); return }

        check(!m.canUndo, "undo: nothing to undo after loading")
        m.edit(row: 0, col: 2, value: "Olot")
        m.addRow()
        m.deleteRows(IndexSet(integer: 1))
        check(m.canUndo && m.pendingChanges.count == 3, "undo: three pending changes (\(m.pendingChanges.count))")
        m.undo()
        check(!m.grid.deleted.contains(1) && m.grid.rows.count == 4 && m.pendingChanges.count == 2, "undo: the deletion goes first, the latest")
        m.undo()
        check(m.grid.rows.count == 3 && m.grid.inserted.isEmpty && m.pendingChanges.count == 1, "undo: then the added row")
        m.undo()
        check(m.grid.rows[0][2] == "Girona" && m.pendingChanges.isEmpty && !m.hasChanges && !m.canUndo,
              "undo: then the edit, the cell back to its loaded value; nothing left")
        m.edit(row: 0, col: 2, value: "Girona")
        check(!m.canUndo, "undo: typing a cell's own value is no step")
        m.edit(row: 0, col: 2, value: "Olot")
        m.discardAll()
        check(!m.canUndo, "undo: Discard empties it")
    }

    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
