import Foundation

/// Change History of SQL written by hand (`SQLChangeCapture`): how statements are read, and the capture itself against a
/// SQLite file in a temporary folder (rows before and after, restores, statement-only entries, transactions).
enum SelfTestSQLHistory {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        parser(check)
        sqlite(check)
        queryTab(check)
    }

    /// A query tab on a SQLite file: its writes reach Change History as "SQL" entries, its reads do not, and Statement
    /// only keeps no rows.
    @MainActor
    static func queryTab(_ check: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-sql-history-tab-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tab.db").path
        FileManager.default.createFile(atPath: file, contents: nil)
        let setup = SQLiteDriver(path: file)
        do {
            try setup.connect()
            _ = try setup.execute("CREATE TABLE pets (id INTEGER PRIMARY KEY, name TEXT, age INT)")
            _ = try setup.execute("INSERT INTO pets (name, age) VALUES ('Rex', 3), ('Nina', 5)")
            setup.close()
        } catch { check(false, "sql history: query tab set-up (\(error))"); return }
        var c = ConnectionConfig()
        c.name = "Selftest SQL history"; c.kind = .sqlite; c.filePath = file
        let s = DBSession(config: c)
        defer { s.close() }
        let store = ChangeHistoryStore.shared
        if SecretStore.keys == nil { try? SecretStore.use(key: "selftest-key-ABCDE-12345") }
        guard SelfTestBackup.wait(15, { do { try await s.connect(); return true } catch { return false } }) == true, let qd = s.sql else {
            check(false, "sql history: query tab connects"); return
        }
        guard store.records(c) else { check(false, "sql history: Change History records in this run (secrets key)"); return }
        let before = Set(store.entries.map(\.id))
        let q = QueryTabModel(session: s, driver: qd, text: "")
        func runQuery(_ text: String) {
            q.text = text
            q.run(all: true)
            _ = SelfTestBackup.wait(5) { for _ in 0..<300 where q.running { try? await Task.sleep(nanoseconds: 10_000_000) } }
        }
        runQuery("UPDATE pets SET age = 4 WHERE id = 1")
        let e = store.entries.first
        check(e?.source == ChangeEntry.sqlSource && e?.op == .update && e?.rows.count == 1 && e?.connectionID == c.id.uuidString
              && e?.rows.first?.before.first?.value == "3" && e?.rows.first?.after.first?.value == "4" && q.results.last?.affectedRows == 1,
              "sql history: an UPDATE run from a query tab is in Change History with its row")
        let count = store.entries.count
        runQuery("SELECT * FROM pets")
        check(store.entries.count == count && q.results.last?.rows.count == 2, "sql history: a query tab's read is not recorded")
        let mode = store.sqlMode
        store.sqlMode = .statement
        runQuery("UPDATE pets SET age = 6 WHERE id = 2")
        store.sqlMode = mode
        check(store.entries.first?.rows.isEmpty == true && store.entries.first?.statement == "UPDATE pets SET age = 6 WHERE id = 2",
              "sql history: Statement only keeps the query tab's statement without rows")
        store.remove(Set(store.entries.map(\.id)).subtracting(before))
    }

    private static func parse(_ sql: String, _ d: SQLDialect = .sqlite) -> SQLChangeCapture.Parsed? {
        guard let t = try? SQLChangeCapture.Lexer(d).tokens(sql) else { return nil }
        return SQLChangeCapture.Parser(tokens: t, text: sql, foldsLower: d == .postgres).parse()
    }

    static func parser(_ check: (Bool, String) -> Void) {
        let u = parse("UPDATE \"pets\" AS p SET age = p.age + 1, note = 'a = b' WHERE p.name <> 'x;y'")
        check(u?.op == .update && u?.tableText == "\"pets\"" && u?.table.name == "pets" && u?.alias == "p"
              && u?.setColumns == ["AGE", "NOTE"] && u?.whereText == "p.name <> 'x;y'",
              "sql history: an UPDATE with an alias, its columns and WHERE (\(String(describing: u)))")
        let d = parse("DELETE FROM main.pets WHERE id IN (SELECT id FROM pets WHERE age > 3)")
        check(d?.op == .delete && d?.table.schema == "main" && d?.whereText?.hasPrefix("id IN (") == true, "sql history: a DELETE with a subquery")
        let all = parse("delete from pets")
        check(all?.op == .delete && all?.whereText == nil, "sql history: a DELETE without WHERE reads every row")
        let text = "INSERT INTO pets (name, age) VALUES ('Nova', 2)"
        let i = parse(text, .sqlserver)
        check(i?.op == .insert && i?.insertColumns == ["NAME", "AGE"] && i?.insertValues == true
              && i.map { $0.withOutput(text) } == "INSERT INTO pets (name, age)  OUTPUT INSERTED.* VALUES ('Nova', 2)",
              "sql history: an INSERT and where SQL Server's OUTPUT goes")
        check(parse("SELECT 1; DELETE FROM pets") == nil, "sql history: several statements are not followed row by row")
        check(parse("UPDATE pets SET age = 1 FROM owners WHERE owners.id = pets.owner", .postgres) == nil, "sql history: UPDATE … FROM is not followed")
        check(parse("INSERT INTO pets (id) VALUES (1) ON CONFLICT (id) DO NOTHING", .postgres) == nil, "sql history: an upsert is not followed")
        check(parse("INSERT INTO pets (id) VALUES (1) RETURNING id", .postgres) == nil, "sql history: an INSERT with its own RETURNING is not followed")
        check(parse("UPDATE pets SET (a, b) = (1, 2) WHERE id = 1", .postgres) == nil, "sql history: a row assignment is not followed")
        check(parse("DELETE FROM ONLY pets WHERE id = 1", .postgres) == nil, "sql history: DELETE FROM ONLY is not followed")
        check(parse("UPDATE pets SET a = 1 WHERE id = 1 LIMIT 1", .mysql) == nil, "sql history: UPDATE … LIMIT is not followed")
        check(parse("UPDATE Pets SET a = 1", .postgres)?.table.name == "pets" && parse("UPDATE \"Pets\" SET a = 1", .postgres)?.table.name == "Pets",
              "sql history: PostgreSQL folds unquoted names to lower case")
        check(parse("UPDATE pets SET note = $$it's; fine$$ WHERE id = 1", .postgres)?.whereText == "id = 1", "sql history: dollar quotes")
        check(parse("UPDATE pets SET note = 'it\\'s' WHERE id = 1", .mysql)?.whereText == "id = 1", "sql history: MySQL backslash escapes")
    }

    static func sqlite(_ check: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-mcp-history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("pets.db").path
        FileManager.default.createFile(atPath: file, contents: nil)
        let d = SQLiteDriver(path: file)
        do {
            try d.connect()
            _ = try d.execute("CREATE TABLE pets (id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INT, note TEXT)")
            _ = try d.execute("INSERT INTO pets (name, age) VALUES ('Rex', 3), ('Nina', 5), ('Toby', 7)")
            _ = try d.execute("CREATE TABLE loose (name TEXT, age INT)")
            _ = try d.execute("INSERT INTO loose VALUES ('a', 1), ('b', 2)")
        } catch { check(false, "sql history: SQLite set-up (\(error))"); return }
        let id = UUID().uuidString
        func run(_ sql: String, _ mode: SQLChangeCapture.Mode = .rows, cap: Int = 1000) -> SQLChangeCapture.Outcome? {
            do { return try SQLChangeCapture.run(d, kind: .sqlite, session: id, sql: sql, mode: mode, cap: cap) } catch {
                check(false, "sql history: \(sql) failed (\(error))")
                return nil
            }
        }
        func value(_ sql: String) -> String? { ((try? d.query(sql))?.rows.first?.first).flatMap { $0 } }
        func entry(_ c: SQLChangeCapture.Captured) -> ChangeEntry {
            ChangeEntry(connectionID: id, connection: "t", tag: "development", kind: "sqlite", database: "pets.db",
                        schema: c.schema, table: c.table, op: c.op, rows: c.rows, source: ChangeEntry.mcpSource, statement: c.statement, affected: c.affected)
        }
        func revert(_ c: SQLChangeCapture.Captured) {
            let e = entry(c)
            for r in e.rows { if let s = ChangeRevert.sql(e, r, dialect: .sqlite) { _ = try? d.execute(s) } }
        }

        // UPDATE: two rows, only the column that changed, found by the key; the restore puts them back.
        if let o = run("UPDATE pets SET age = age + 1, note = note WHERE name <> 'Rex'"), let c = o.captured {
            check(c.op == .update && c.table == "pets" && c.rows.count == 2 && c.affected == 2
                  && c.rows.allSatisfy { $0.key.map(\.name) == ["id"] && $0.before.map(\.name) == ["age"] && $0.after.map(\.name) == ["age"] }
                  && c.rows.first?.before.first?.value == "5" && c.rows.first?.after.first?.value == "6",
                  "sql history: an UPDATE keeps each row's changed columns before and after (\(c.rows))")
            check(o.results.last?.affectedRows == 2, "sql history: the client gets the UPDATE's own count")
            revert(c)
            check(value("SELECT group_concat(age) FROM (SELECT age FROM pets ORDER BY id)") == "3,5,7", "sql history: the UPDATE restores like a grid change")
        } else { check(false, "sql history: the UPDATE was captured") }

        // INSERT: RETURNING reads the server's keys; the client still gets a count.
        if let o = run("INSERT INTO pets (name, age) VALUES ('Nova', 2), ('Luna', 4)"), let c = o.captured {
            check(c.op == .insert && c.rows.count == 2 && c.rows.allSatisfy { $0.key.first?.name == "id" && $0.key.first?.value != nil }
                  && c.rows.first?.after.contains { $0.name == "name" && $0.value == "Nova" } == true,
                  "sql history: an INSERT keeps the rows with the keys the server made")
            check(o.results.count == 1 && o.results[0].columns.isEmpty && o.results[0].affectedRows == 2, "sql history: RETURNING stays hidden from the client")
            revert(c)
            check(value("SELECT count(*) FROM pets") == "3", "sql history: the INSERT restores by deleting the rows")
        } else { check(false, "sql history: the INSERT was captured") }

        // A trailing comment does not hide the RETURNING Niu adds.
        let commented = run("INSERT INTO pets (name) VALUES ('Kit') -- one more")?.captured
        check(commented?.rows.count == 1 && commented.map { c in revert(c); return value("SELECT count(*) FROM pets") == "3" } == true,
              "sql history: an INSERT ending in a comment is still read back")

        // DELETE: whole rows; the restore inserts them again.
        if let o = run("DELETE FROM pets WHERE age >= 5"), let c = o.captured {
            check(c.op == .delete && c.rows.count == 2 && c.rows.allSatisfy { $0.before.count == 4 } && value("SELECT count(*) FROM pets") == "1",
                  "sql history: a DELETE keeps the whole rows")
            revert(c)
            check(value("SELECT group_concat(name) FROM (SELECT name FROM pets ORDER BY id)") == "Rex,Nina,Toby", "sql history: the DELETE restores the rows")
        } else { check(false, "sql history: the DELETE was captured") }

        // Kept as the statement alone.
        let noKey = run("UPDATE loose SET age = age * 10")?.captured
        check(noKey?.op == .update && noKey?.rows.isEmpty == true && noKey?.affected == 2 && noKey?.table == "loose"
              && value("SELECT sum(age) FROM loose") == "30", "sql history: an UPDATE of a table with no key is kept as its statement")
        let ddl = run("CREATE INDEX pets_age ON pets(age)")?.captured
        check(ddl?.op == .statement && ddl?.statement == "CREATE INDEX pets_age ON pets(age)" && ddl?.table == "", "sql history: a structure change is kept as a statement")
        check(run("SELECT * FROM pets")?.captured == nil, "sql history: a read is not recorded")
        check(run("UPDATE pets SET age = 1 WHERE id = -1")?.captured == nil, "sql history: an UPDATE that changed no row is not recorded")
        let many = run("UPDATE pets SET note = 'x' WHERE id = 1; UPDATE pets SET note = 'y' WHERE id = 2")?.captured
        check(many?.op == .update && many?.rows.isEmpty == true && value("SELECT note FROM pets WHERE id = 2") == "y",
              "sql history: several statements run and are kept as text")
        check(run("SELECT 1; SELECT count(*) FROM pets")?.captured == nil, "sql history: a script of reads is not recorded")
        check(run("SAVEPOINT a; RELEASE a")?.captured == nil, "sql history: statements that only steer the session are not recorded")
        let mixed = run("SELECT 1; UPDATE pets SET note = 'm' WHERE id = 3")?.captured
        check(mixed?.op == .update && mixed?.table == "pets" && mixed?.affected == 1, "sql history: a read and a write: kept as the write's kind and table")
        let plain = run("UPDATE pets SET note = 'z' WHERE id = 1", .statement)?.captured
        check(plain?.rows.isEmpty == true && plain?.affected == 1, "sql history: Statement only keeps no rows")
        let capped = run("UPDATE pets SET note = 'c'", cap: 2)?.captured
        check(capped?.rows.isEmpty == true && value("SELECT count(*) FROM pets WHERE note = 'c'") == "3",
              "sql history: more rows than the cap run and are kept as the statement")

        // A failing statement: the error reaches the client and no transaction stays open.
        do {
            _ = try SQLChangeCapture.run(d, kind: .sqlite, session: id, sql: "UPDATE pets SET nope = 1 WHERE id = 1", mode: .rows)
            check(false, "sql history: a failing UPDATE throws")
        } catch {
            check("\(error)".contains("nope"), "sql history: a failing UPDATE gives the database's error (\(error))")
        }
        check((run("UPDATE pets SET age = 9 WHERE id = 1")?.captured?.rows.count ?? 0) == 1, "sql history: no transaction is left open after an error")

        // A transaction the client opened: Niu does not open its own inside it.
        _ = run("BEGIN")
        let inside = run("UPDATE pets SET age = 10 WHERE id = 1")?.captured
        _ = run("COMMIT")
        check(inside?.rows.isEmpty == true && value("SELECT age FROM pets WHERE id = 1") == "10", "sql history: inside the client's transaction, the statement is kept alone")
        check((run("UPDATE pets SET age = 11 WHERE id = 1")?.captured?.rows.count ?? 0) == 1, "sql history: after COMMIT, rows are kept again")
        d.close()
    }
}
