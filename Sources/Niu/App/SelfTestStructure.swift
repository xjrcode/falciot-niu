import Foundation

/// Structure management without a server: the SQL each engine is given for triggers, sequences, identity columns,
/// auto-increment and enum types; parsing of what catalogs return; and SQLite end to end (triggers, AUTOINCREMENT and
/// sqlite_sequence) on a file of the self-test's folder. Part of `--selftest`.
enum SelfTestStructure {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        sql(check)
        parsing(check)
        sqlite(dir, check)
        runsFirst(dir, check)
        metadataCells(check)
        structureLoads(dir, check)
    }

    // MARK: when the Structure mode reads the server

    /// The Structure mode reads the server when first shown and after it went stale (a reload, a save, a structure
    /// change), not each time it is shown again. The table is altered behind the tab's back (another connection) to
    /// tell a fresh read from a kept one: the definition shows the new column only if it was read again.
    @MainActor
    private static func structureLoads(_ dir: URL, _ check: (Bool, String) -> Void) {
        let path = dir.appendingPathComponent("structure-loads.sqlite").path
        _ = SelfTestBackup.sqliteExec(path, "CREATE TABLE things (id INTEGER PRIMARY KEY, name TEXT)")
        var c = ConnectionConfig()
        c.name = "Selftest structure loads"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        func alter(_ col: String) { _ = SelfTestBackup.sqliteExec(path, "ALTER TABLE things ADD COLUMN \(col) TEXT") }
        let r: [String: Bool]? = SelfTestBackup.wait(30) { () -> [String: Bool]? in
            do { try await s.connect() } catch { return nil }
            guard let d = s.sql else { return nil }
            let m = TableTabModel(session: s, driver: d, table: TableRef(name: "things"))
            @MainActor func settle(_ ok: () -> Bool) async -> Bool {
                for _ in 0..<300 where !ok() { try? await Task.sleep(nanoseconds: 10_000_000) }
                return ok()
            }
            func quiet() async { try? await Task.sleep(nanoseconds: 300_000_000) }
            _ = await settle { !m.loading }
            var out: [String: Bool] = [:]
            // What the view does when the mode is shown (`.onChange(of: mode, initial: true)`).
            @MainActor func show(_ mode: TableTabModel.Mode) { m.mode = mode; if mode == .structure { m.loadStructure() } }
            show(.structure)
            out["first"] = await settle { m.ddl.contains("name") }
            alter("extra")
            show(.data); show(.structure)
            await quiet()
            out["kept"] = m.ddl.contains("name") && !m.ddl.contains("extra")
            m.structureChanged()
            out["onScreen"] = await settle { m.ddl.contains("extra") }
            alter("later")
            show(.data)
            m.structureChanged()
            await quiet()
            out["hidden"] = !m.ddl.contains("later")
            show(.structure)
            out["shown"] = await settle { m.ddl.contains("later") }
            alter("third")
            m.userReload()
            out["reload"] = await settle { m.ddl.contains("third") }
            alter("fourth")
            m.pendingSaveFinished()
            out["save"] = await settle { m.ddl.contains("fourth") }
            return out
        } ?? nil
        guard let r else { check(false, "structure loads: the SQLite table opens"); return }
        check(r["first"] == true && r["kept"] == true, "structure loads: read when first shown, not again when shown again")
        check(r["onScreen"] == true && r["hidden"] == true && r["shown"] == true,
              "structure loads: a change reads again at once when on screen, otherwise when next shown")
        check(r["reload"] == true && r["save"] == true, "structure loads: a reload and a save read the structure again")
    }

    // MARK: Structure grids: an empty value is a blank cell

    /// The Columns and Indexes grids are metadata: "" draws as a blank cell (no "empty string" placeholder), nil still
    /// as NULL. Table data and query results keep the placeholder.
    @MainActor
    private static func metadataCells(_ check: (Bool, String) -> Void) {
        let cols = [ColumnDef(name: "id", type: "integer", nullable: false, defaultValue: "nextval('orders_id_seq')", isPrimaryKey: true, extra: "", comment: ""),
                    ColumnDef(name: "note", type: "text", nullable: true, defaultValue: nil, isPrimaryKey: false, extra: "", comment: "")]
        let g = StructureView.columnsGrid(cols)
        let looks = g.rows.map { r in r.map { GridCellLook.of($0, defaulted: false, metadata: g.metadata) } }
        check(g.metadata && looks[1][4] == .blank && looks[1][5] == .blank && looks[1][6] == .blank && looks[0][5] == .blank,
              "structure grid: an empty Primary key / Extra / Comment is a blank cell (\(looks[1]))")
        check(looks[1][3] == .null && looks[0][3] == .text("nextval('orders_id_seq')") && looks[0][4] == .text("PRI"),
              "structure grid: a NULL default still reads NULL, a real default and PRI as text")
        let ix = StructureView.indexGrid([IndexDef(name: "orders_note_idx", columns: ["note"], unique: false, primary: false, method: "")])
        check(ix.metadata && GridCellLook.of(ix.rows[0][4], defaulted: false, metadata: ix.metadata) == .blank,
              "index grid: an empty method is a blank cell")
        check(!GridData(columns: [], rows: [[""]]).metadata
              && GridCellLook.of("", defaulted: false, metadata: false) == .emptyString
              && GridCellLook.of(nil, defaulted: false, metadata: false) == .null
              && GridCellLook.of("", defaulted: true, metadata: false) == .defaultValue
              && GridCellLook.of(nil, defaulted: false, metadata: true) == .null,
              "table data keeps the empty-string placeholder, NULL and DEFAULT; metadata keeps NULL")
    }

    // MARK: SQL generation

    private static func sql(_ check: (Bool, String) -> Void) {
        let pg = SQLDialect.postgres, my = SQLDialect.mysql
        let t = TableRef(schema: "public", name: "orders")
        let d = TriggerDraft(name: "orders_audit", timing: "AFTER", events: ["UPDATE", "INSERT"], updateColumns: ["status"],
                             forEachRow: true, whenClause: "OLD.status IS DISTINCT FROM NEW.status", function: "public.audit_fn", functionArgs: "'x'")
        let c = TriggerSQL.create(d, table: t, kind: .postgres, dialect: pg, pgVersion: 160000)
        check(c == "CREATE TRIGGER \"orders_audit\"\n  AFTER INSERT OR UPDATE OF \"status\" ON \"public\".\"orders\"\n  FOR EACH ROW\n  WHEN (OLD.status IS DISTINCT FROM NEW.status)\n  EXECUTE FUNCTION public.audit_fn('x')",
              "structure sql: PostgreSQL CREATE TRIGGER (events in order, UPDATE OF, WHEN, arguments)")
        check(TriggerSQL.create(d, table: t, kind: .postgres, dialect: pg, pgVersion: 100000).contains("EXECUTE PROCEDURE "),
              "structure sql: EXECUTE PROCEDURE before PostgreSQL 11")
        let orig = TriggerInfo(name: "orders_audit", timing: "AFTER", events: ["INSERT", "UPDATE"], updateColumns: ["status"], forEachRow: true,
                               enabled: false, definition: "", function: "public.audit_fn", functionArgs: "'x'",
                               whenClause: "OLD.status IS DISTINCT FROM NEW.status")
        check(TriggerSQL.save(original: orig, draft: orig.draft, table: t, kind: .postgres, dialect: pg, pgVersion: 160000) == nil,
              "structure sql: an unchanged trigger has nothing to run")
        let rn = TriggerSQL.save(original: orig, draft: { var x = orig.draft; x.name = "orders_audit2"; return x }(), table: t, kind: .postgres, dialect: pg, pgVersion: 160000)
        check(rn?.sql == "ALTER TRIGGER \"orders_audit\" ON \"public\".\"orders\" RENAME TO \"orders_audit2\";" && rn?.transactional == true,
              "structure sql: PostgreSQL rename alone is ALTER TRIGGER … RENAME TO")
        var edited = orig.draft; edited.timing = "BEFORE"
        let e14 = TriggerSQL.save(original: orig, draft: edited, table: t, kind: .postgres, dialect: pg, pgVersion: 140000)?.sql ?? ""
        check(e14.hasPrefix("CREATE OR REPLACE TRIGGER") && e14.hasSuffix("DISABLE TRIGGER \"orders_audit\";"),
              "structure sql: PostgreSQL 14+ edits with CREATE OR REPLACE and keeps a disabled trigger disabled")
        let e13 = TriggerSQL.save(original: orig, draft: edited, table: t, kind: .postgres, dialect: pg, pgVersion: 130000)?.sql ?? ""
        check(e13.hasPrefix("DROP TRIGGER \"orders_audit\" ON \"public\".\"orders\";\nCREATE TRIGGER"), "structure sql: before 14, drop and create")
        let fn = TriggerSQL.pgFunction(TriggerFunctionDraft(schema: "public", name: "f", body: "BEGIN RETURN NEW; END; -- $fn$"), dialect: pg)
        check(fn.contains("AS $fn1$") && fn.hasSuffix("$fn1$") && fn.contains("RETURNS trigger LANGUAGE plpgsql"),
              "structure sql: the function body's dollar tag is one the body does not hold")
        let myT = TableRef(schema: nil, name: "orders")
        let myOrig = TriggerInfo(name: "trg", timing: "BEFORE", events: ["INSERT"], enabled: nil, definition: "", body: "SET NEW.a = 1")
        var myD = myOrig.draft; myD.body = "BEGIN\n  SET NEW.a = 2;\nEND"
        let my1 = TriggerSQL.save(original: myOrig, draft: myD, table: myT, kind: .mysql, dialect: my) ?? PreparedStatement("")
        check(my1.sql == "DROP TRIGGER `trg`;\nCREATE TRIGGER `trg`\n  BEFORE INSERT ON `orders`\n  FOR EACH ROW\nBEGIN\n  SET NEW.a = 2;\nEND;" && !my1.transactional,
              "structure sql: MySQL edits with DROP + CREATE, marked as committing at once")
        let ma1 = TriggerSQL.save(original: myOrig, draft: myD, table: myT, kind: .mariadb, dialect: my) ?? PreparedStatement("")
        check(ma1.sql.hasPrefix("CREATE OR REPLACE TRIGGER `trg`") && !ma1.transactional, "structure sql: MariaDB edits with CREATE OR REPLACE")
        check(TriggerSQL.problem(TriggerDraft(name: "x", events: ["INSERT", "UPDATE"], body: "SET NEW.a = 1"), kind: .mysql) != nil
              && TriggerSQL.problem(TriggerDraft(name: "x", events: ["INSERT"], body: "SET NEW.a = 1"), kind: .mysql) == nil
              && TriggerSQL.problem(TriggerDraft(name: "x", events: ["TRUNCATE"], forEachRow: true, function: "f"), kind: .postgres) != nil,
              "structure sql: what each engine refuses is said before staging")
        check(TriggerSQL.setEnabled("trg", false, table: t, kind: .postgres, dialect: pg) == "ALTER TABLE \"public\".\"orders\" DISABLE TRIGGER \"trg\""
              && TriggerSQL.setEnabled("trg", true, table: TableRef(schema: "dbo", name: "o"), kind: .sqlserver, dialect: .sqlserver) == "ENABLE TRIGGER [trg] ON [dbo].[o]"
              && TriggerSQL.setEnabled("trg", true, table: myT, kind: .mysql, dialect: my) == nil,
              "structure sql: enable and disable where the engine has them")
        check(TriggerSQL.drop("trg", table: TableRef(schema: "dbo", name: "o"), kind: .sqlserver, dialect: .sqlserver) == "DROP TRIGGER [dbo].[trg]",
              "structure sql: SQL Server DROP TRIGGER names the schema")

        // Sequences and identity.
        var o = SequenceOptions(dataType: "integer", increment: 1, minValue: 1, maxValue: 2147483647, start: 1, cache: 1, cycle: false, next: 8)
        var n = o; n.increment = 5; n.next = 100; n.cycle = true
        check(SequenceSQL.alter(schema: "public", name: "s", from: o, to: n, dialect: pg) == "ALTER SEQUENCE \"public\".\"s\" INCREMENT BY 5 RESTART WITH 100 CYCLE;",
              "structure sql: ALTER SEQUENCE with only what changed, RESTART WITH (never setval)")
        check(SequenceSQL.alter(schema: "public", name: "s", from: o, to: o, dialect: pg) == nil, "structure sql: an unchanged sequence has nothing to run")
        check(SequenceSQL.alter(schema: "public", name: "s", from: o, to: o, newName: "s2", dialect: pg) == "ALTER SEQUENCE \"public\".\"s\" RENAME TO \"s2\";",
              "structure sql: rename a sequence")
        o.dataType = "bigint"; o.maxValue = Int64.max; o.next = 10
        check(SequenceSQL.create(schema: "app", name: "s", o, dialect: pg) == "CREATE SEQUENCE \"app\".\"s\"\n  START WITH 10",
              "structure sql: CREATE SEQUENCE leaves defaults out")
        check(SequenceSQL.problem(SequenceOptions(increment: 0)) != nil && SequenceSQL.problem(SequenceOptions(minValue: 5, maxValue: 10, next: 2)) != nil
              && SequenceSQL.problem(SequenceOptions()) == nil, "structure sql: impossible sequence settings are refused")
        check(IdentitySQL.add(table: t, column: "n", kind: .byDefault, start: 10, nullable: true, dialect: pg)
              == "ALTER TABLE \"public\".\"orders\"\n  ALTER COLUMN \"n\" SET NOT NULL,\n  ALTER COLUMN \"n\" ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 10);",
              "structure sql: add an identity (NOT NULL first when needed)")
        var io = SequenceOptions(); io.next = 5
        var inew = io; inew.next = 50; inew.increment = 2
        check(IdentitySQL.alter(table: t, column: "n", kindFrom: .byDefault, kindTo: .always, from: io, to: inew, dialect: pg)
              == "ALTER TABLE \"public\".\"orders\" ALTER COLUMN \"n\" SET GENERATED ALWAYS SET INCREMENT BY 2 RESTART WITH 50;",
              "structure sql: switch identity kind and restart through the column")
        check(IdentitySQL.kind(extra: "GENERATED BY DEFAULT AS IDENTITY") == .byDefault && IdentitySQL.kind(extra: "") == nil,
              "structure sql: identity kind from the column's extra")

        // MySQL AUTO_INCREMENT and ENUM columns.
        let create = """
            CREATE TABLE `orders` (
              `id` int NOT NULL AUTO_INCREMENT,
              `n` int DEFAULT NULL COMMENT 'it''s n',
              `mood` enum('a','b''c','d,e') COLLATE utf8mb4_bin NOT NULL DEFAULT 'a',
              PRIMARY KEY (`id`)
            ) ENGINE=InnoDB AUTO_INCREMENT=42 DEFAULT CHARSET=utf8mb4
            """
        check(AutoIncrementSQL.mysqlNext(fromCreate: create) == 42 && AutoIncrementSQL.mysqlNext(fromCreate: "CREATE TABLE `x` (`id` int) ENGINE=InnoDB") == nil,
              "structure sql: the next AUTO_INCREMENT from SHOW CREATE TABLE")
        let idLine = AutoIncrementSQL.mysqlColumnLine(fromCreate: create, column: "id") ?? ""
        check(idLine == "`id` int NOT NULL AUTO_INCREMENT", "structure sql: a column's line from SHOW CREATE TABLE")
        check(AutoIncrementSQL.mysqlColumnLine(idLine, autoIncrement: false) == "`id` int NOT NULL", "structure sql: take AUTO_INCREMENT out")
        let nLine = AutoIncrementSQL.mysqlColumnLine(fromCreate: create, column: "n") ?? ""
        check(AutoIncrementSQL.mysqlColumnLine(nLine, autoIncrement: true) == "`n` int AUTO_INCREMENT COMMENT 'it''s n'",
              "structure sql: put AUTO_INCREMENT in (its DEFAULT out, before COMMENT)")
        check(AutoIncrementSQL.mysqlSetNext(table: myT, 1000, dialect: my) == "ALTER TABLE `orders` AUTO_INCREMENT = 1000;", "structure sql: set the next value")
        check(EnumSQL.mysqlLabels("enum('a','b''c','d,e')") == ["a", "b'c", "d,e"] && EnumSQL.mysqlLabels("int") == nil
              && EnumSQL.mysqlLabels("enum('x\\\\y')") == ["x\\y"], "structure sql: ENUM labels from COLUMN_TYPE (quotes, commas, backslashes)")
        let moodLine = AutoIncrementSQL.mysqlColumnLine(fromCreate: create, column: "mood") ?? ""
        check(EnumSQL.mysqlColumnLine(moodLine, labels: ["a", "b'c", "new"]) == "`mood` enum('a','b''c','new') COLLATE utf8mb4_bin NOT NULL DEFAULT 'a'",
              "structure sql: replace an ENUM's value list, the rest of the column kept")
        check(AutoIncrementSQL.lowWarning(next: 5, max: 7) != nil && AutoIncrementSQL.lowWarning(next: 8, max: 7) == nil
              && AutoIncrementSQL.lowWarning(next: 1, max: nil) == nil, "structure sql: warn when the next value is not above the largest")
        check(AutoIncrementSQL.sqliteSetNext(table: "t", 10, rowExists: true, dialect: .sqlite) == "UPDATE sqlite_sequence SET seq = 9 WHERE name = 't';"
              && AutoIncrementSQL.sqliteSetNext(table: "t", 10, rowExists: false, dialect: .sqlite) == "INSERT INTO sqlite_sequence (name, seq) VALUES ('t', 9);",
              "structure sql: SQLite next value through sqlite_sequence")

        // Enum types.
        check(EnumSQL.create(schema: "public", name: "mood", labels: ["sad", "it's ok"], dialect: pg) == "CREATE TYPE \"public\".\"mood\" AS ENUM ('sad', 'it''s ok');",
              "structure sql: CREATE TYPE … AS ENUM")
        let add = EnumSQL.addValue(schema: "public", name: "mood", label: "meh", at: .after("sad"), dialect: pg)
        check(add.sql == "ALTER TYPE \"public\".\"mood\" ADD VALUE 'meh' AFTER 'sad';" && add.runsFirst && add.transactional,
              "structure sql: ADD VALUE … AFTER, marked to run first")
        check(EnumSQL.renameValue(schema: "public", name: "mood", from: "sad", to: "blue", dialect: pg) == "ALTER TYPE \"public\".\"mood\" RENAME VALUE 'sad' TO 'blue';"
              && EnumSQL.rename(schema: "public", name: "mood", to: "feeling", dialect: pg) == "ALTER TYPE \"public\".\"mood\" RENAME TO \"feeling\";"
              && EnumSQL.drop(schema: "public", name: "mood", dialect: pg) == "DROP TYPE \"public\".\"mood\";",
              "structure sql: rename a value, rename and drop a type (no CASCADE)")
        check(EnumSQL.labelProblem("sad", existing: ["sad"]) != nil && EnumSQL.labelProblem(String(repeating: "x", count: 64), existing: []) != nil
              && EnumSQL.labelProblem("ok", existing: ["sad"]) == nil, "structure sql: a repeated or too long value is refused")
    }

    // MARK: parsing

    private static func parsing(_ check: (Bool, String) -> Void) {
        let def = "CREATE TRIGGER t1 BEFORE UPDATE OF qty ON public.orders FOR EACH ROW WHEN ((old.qty IS DISTINCT FROM new.qty)) EXECUTE FUNCTION public.f('a', 'b)')"
        let p = TriggerSQL.parsePostgres(definition: def)
        check(p.when == "(old.qty IS DISTINCT FROM new.qty)" && p.function == "public.f" && p.args == "'a', 'b)'",
              "structure parse: WHEN, function and arguments from pg_get_triggerdef")
        let t = TriggerSQL.pgType(1 | 2 | 4 | 16)
        check(t.timing == "BEFORE" && t.events == ["INSERT", "UPDATE"] && t.row, "structure parse: pg_trigger.tgtype bits")
        check(TriggerSQL.pgType(64 | 1 | 8).timing == "INSTEAD OF" && TriggerSQL.pgType(32).events == ["TRUNCATE"] && !TriggerSQL.pgType(32).row,
              "structure parse: INSTEAD OF, TRUNCATE, statement level")
        let s = TriggerSQL.parseSQLite(name: "trg", sql: """
            CREATE TRIGGER "trg" AFTER UPDATE OF "qty", price ON "orders" FOR EACH ROW WHEN NEW.qty > 0 -- note
            BEGIN UPDATE stock SET n = n - 1; END
            """)
        check(s.timing == "AFTER" && s.events == ["UPDATE"] && s.updateColumns == ["qty", "price"] && s.whenClause.hasPrefix("NEW.qty > 0")
              && s.body == "BEGIN UPDATE stock SET n = n - 1; END", "structure parse: SQLite trigger (UPDATE OF, WHEN, body)")
        let s2 = TriggerSQL.parseSQLite(name: "x", sql: "CREATE TRIGGER IF NOT EXISTS main.x INSTEAD OF DELETE ON v BEGIN SELECT 1; END")
        check(s2.timing == "INSTEAD OF" && s2.events == ["DELETE"] && s2.body == "BEGIN SELECT 1; END", "structure parse: SQLite IF NOT EXISTS, schema, INSTEAD OF")
        check(AutoIncrementSQL.sqliteHasAutoincrement("CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT)")
              && !AutoIncrementSQL.sqliteHasAutoincrement("CREATE TABLE t (id INTEGER PRIMARY KEY, note TEXT DEFAULT 'AUTOINCREMENT')"),
              "structure parse: AUTOINCREMENT outside quotes only")
        check(TriggerSQL.sqliteBody("SELECT 1") == "BEGIN\n  SELECT 1;\nEND" && TriggerSQL.sqliteBody("BEGIN SELECT 1; END;") == "BEGIN SELECT 1; END",
              "structure parse: SQLite body wrapped in BEGIN … END when it is not")
    }

    // MARK: SQLite end to end

    @MainActor
    private static func sqlite(_ dir: URL, _ check: (Bool, String) -> Void) {
        let path = dir.appendingPathComponent("structure.sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let d = SQLiteDriver(path: path)
        do {
            try d.connect()
            _ = try d.execute("""
                CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, qty INTEGER, note TEXT);
                CREATE TABLE plain (id INTEGER PRIMARY KEY, n INTEGER);
                CREATE TABLE log (msg TEXT);
                INSERT INTO items (qty) VALUES (1), (2), (3);
                """)
        } catch { check(false, "structure sqlite: setup (\(error))"); return }
        defer { d.close() }
        let items = TableRef(schema: nil, name: "items"), dl = d.dialect
        func run(_ p: PreparedStatement?) -> Bool { p.map { PendingApply.run(d, kind: .sqlite, statements: [$0.sql]).ok } ?? false }
        let cols = (try? d.columns(of: items)) ?? []
        var st = (try? StructureCatalog.autoIncrement(d, kind: .sqlite, table: items, columns: cols)) ?? AutoIncrementState()
        check(st.sqliteAutoincrement && st.sqliteRowExists && st.next == 4 && st.sqliteKey == "id" && st.maxByColumn["id"] == 3,
              "structure sqlite: AUTOINCREMENT, sqlite_sequence and the next value read")
        check(run(PreparedStatement(AutoIncrementSQL.sqliteSetNext(table: "items", 100, rowExists: st.sqliteRowExists, dialect: dl))),
              "structure sqlite: set the next value")
        _ = try? d.execute("INSERT INTO items (qty) VALUES (9)")
        check((try? d.query("SELECT MAX(id) FROM items").rows.first?.first ?? nil) == "100", "structure sqlite: the next row takes the value set")
        let plainCols = (try? d.columns(of: TableRef(schema: nil, name: "plain"))) ?? []
        st = (try? StructureCatalog.autoIncrement(d, kind: .sqlite, table: TableRef(schema: nil, name: "plain"), columns: plainCols)) ?? AutoIncrementState()
        check(!st.sqliteAutoincrement && st.next == nil, "structure sqlite: a table without AUTOINCREMENT says so")

        // Triggers: create, read back, edit (drop + create in the save's transaction), drop.
        let draft = TriggerDraft(name: "items_log", timing: "AFTER", events: ["UPDATE"], updateColumns: ["qty"], forEachRow: true,
                                 whenClause: "NEW.qty > OLD.qty", body: "INSERT INTO log VALUES ('up ' || NEW.id)")
        check(TriggerSQL.problem(draft, kind: .sqlite) == nil, "structure sqlite: the draft is complete")
        check(run(TriggerSQL.save(original: nil, draft: draft, table: items, kind: .sqlite, dialect: dl)), "structure sqlite: trigger created")
        var trg = (try? StructureCatalog.triggers(d, kind: .sqlite, table: items)) ?? []
        check(trg.count == 1 && trg[0].timing == "AFTER" && trg[0].events == ["UPDATE"] && trg[0].updateColumns == ["qty"]
              && trg[0].whenClause == "NEW.qty > OLD.qty" && trg[0].body.contains("INSERT INTO log"), "structure sqlite: trigger read back as created")
        _ = try? d.execute("UPDATE items SET qty = qty + 1 WHERE id = 1")
        check((try? d.query("SELECT COUNT(*) FROM log").rows.first?.first ?? nil) == "1", "structure sqlite: the trigger fires")
        if let o = trg.first {
            var e = o.draft; e.name = "items_log2"; e.timing = "BEFORE"; e.updateColumns = []
            check(run(TriggerSQL.save(original: o, draft: e, table: items, kind: .sqlite, dialect: dl)), "structure sqlite: trigger renamed and changed")
            trg = (try? StructureCatalog.triggers(d, kind: .sqlite, table: items)) ?? []
            check(trg.map(\.name) == ["items_log2"] && trg.first?.timing == "BEFORE" && trg.first?.updateColumns == [], "structure sqlite: the change read back")
            // A failing edit leaves the old trigger: drop + create run in one transaction.
            var bad = e; bad.body = "INSERT INTO no_such_table VALUES (1)"; bad.whenClause = "NEW.("
            let failed = !run(TriggerSQL.save(original: trg[0], draft: bad, table: items, kind: .sqlite, dialect: dl))
            check(failed && ((try? StructureCatalog.triggers(d, kind: .sqlite, table: items)) ?? []).map(\.name) == ["items_log2"],
                  "structure sqlite: a failing edit is rolled back whole")
            check(run(PreparedStatement(TriggerSQL.drop("items_log2", table: items, kind: .sqlite, dialect: dl))), "structure sqlite: trigger dropped")
            check(((try? StructureCatalog.triggers(d, kind: .sqlite, table: items)) ?? []).isEmpty, "structure sqlite: no trigger left")
        }
    }

    // MARK: statements that run first

    @MainActor
    private static func runsFirst(_ dir: URL, _ check: (Bool, String) -> Void) {
        let path = dir.appendingPathComponent("first.sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let d = SQLiteDriver(path: path)
        guard (try? d.connect()) != nil, (try? d.execute("CREATE TABLE a (x INTEGER); CREATE TABLE b (x INTEGER UNIQUE)")) != nil else {
            check(false, "runs first: setup"); return
        }
        defer { d.close() }
        func count(_ t: String) -> String? { (try? d.query("SELECT COUNT(*) FROM \(t)").rows.first?.first) ?? nil }
        let out = PendingApply.run(d, kind: .sqlite, statements: ["INSERT INTO a VALUES (1)", "INSERT INTO b VALUES (1)", "INSERT INTO b VALUES (1)"],
                                   inTransaction: true, first: 1)
        check(!out.ok && out.atomic && out.firstDone == 1 && out.failedIndex == 2 && count("a") == "1" && count("b") == "0",
              "runs first: done on its own before the transaction, kept when the transaction rolls back")
        let ok = PendingApply.run(d, kind: .sqlite, statements: ["INSERT INTO a VALUES (2)", "INSERT INTO b VALUES (2)"], first: 1)
        check(ok.ok && ok.affected.count == 2 && count("a") == "2" && count("b") == "1", "runs first: every statement reports its rows")
        // The review list keeps them at the top whatever the custom order says.
        func change(_ id: String, _ seq: Int, first: Bool) -> PendingChange {
            PendingChange(id: id, seq: seq, statement: id, label: id, revert: {}, saved: { _ in }, runsFirst: first)
        }
        let arranged = PendingOrder.arrange([change("x", 1, first: false), change("y", 2, first: true), change("z", 3, first: false)], custom: ["z", "x", "y"])
        check(arranged.map(\.id) == ["y", "z", "x"], "runs first: listed first in Review Changes, the rest in the chosen order")
    }
}
