import Foundation

/// A view's Definition mode (`ViewDefinition`, `TableTabModel`'s view draft): the CREATE VIEW statements of every
/// engine split apart and put back together, the saving statement of each, and on SQLite the whole path through a
/// window (the draft as a pending change, Review Changes' save, the error in place, the tab asking before it closes).
/// With `NIU_MCP_TEST=1` and `NIU_MCP_{PG,MYSQL,MARIADB}_URL`: against those servers too, on views named
/// `niu_test_v*` (created and dropped here), checking that what a plain replace would lose stays.
enum SelfTestViewDefinition {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        parsing(check)
        sqlite(dir, check)
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_MCP_TEST"] == "1" else { return }
        if let u = env["NIU_MCP_PG_URL"], let c = SelfTestBackupLive.config(.postgres, u) { postgres(c, check) }
        if let u = env["NIU_MCP_MYSQL_URL"], let c = SelfTestBackupLive.config(.mysql, u) { mysql(c, tag: "view definition mysql", check) }
        if let u = env["NIU_MCP_MARIADB_URL"], let c = SelfTestBackupLive.config(.mariadb, u) { mysql(c, tag: "view definition mariadb", check) }
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    // MARK: offline

    @MainActor
    private static func parsing(_ check: (Bool, String) -> Void) {
        let my = ViewDefinitionSQL.parse("CREATE ALGORITHM=MERGE DEFINER=`root`@`localhost` SQL SECURITY INVOKER VIEW `v` AS select `t`.`a` AS `a` from `t` where (`t`.`a` > 0) WITH CASCADED CHECK OPTION", dialect: .mysql)
        check(my == .init(lead: "", between: " ALGORITHM=MERGE DEFINER=`root`@`localhost` SQL SECURITY INVOKER ", mid: " ",
                          body: "select `t`.`a` AS `a` from `t` where (`t`.`a` > 0) WITH CASCADED CHECK OPTION"),
              "view definition: MySQL's SHOW CREATE VIEW split, clauses and check option kept (\(String(describing: my)))")
        let ms = ViewDefinitionSQL.parse("-- totals\nCREATE OR ALTER VIEW [dbo].[v] (a, b)\nWITH SCHEMABINDING\nAS\nSELECT x AS a, y AS b FROM dbo.t;\n", dialect: .sqlserver)
        check(ms == .init(lead: "-- totals\n", between: " ", mid: " (a, b)\nWITH SCHEMABINDING ", body: "SELECT x AS a, y AS b FROM dbo.t"),
              "view definition: SQL Server's text split, comment, column list and WITH kept, OR ALTER left out (\(String(describing: ms)))")
        let lite = ViewDefinitionSQL.parse("CREATE VIEW IF NOT EXISTS \"v\"(a, b) AS WITH c AS (SELECT 1 AS a, 2 AS b) SELECT * FROM c", dialect: .sqlite)
        check(lite == .init(lead: "", between: " ", mid: " (a, b) ", body: "WITH c AS (SELECT 1 AS a, 2 AS b) SELECT * FROM c"),
              "view definition: SQLite's CREATE split at the first AS after the name and column list (\(String(describing: lite)))")
        check(ViewDefinitionSQL.parse("create temp view \"a.b\".v as select 1", dialect: .sqlite)?.between == " temp "
              && ViewDefinitionSQL.parse("CREATE TABLE t (a int)", dialect: .sqlite) == nil
              && ViewDefinitionSQL.parse("SELECT 1", dialect: .postgres) == nil
              && ViewDefinitionSQL.parse("CREATE VIEW v AS", dialect: .sqlite) == nil,
              "view definition: TEMP kept; a table, a query or a view without a query are not split")

        let pg = ViewDefinition(body: "SELECT 1", head: "CREATE OR REPLACE VIEW \"public\".\"v\" WITH (security_barrier=true) AS", method: .createOrReplace)
        check(pg.statement("  SELECT 2;\n") == "CREATE OR REPLACE VIEW \"public\".\"v\" WITH (security_barrier=true) AS\nSELECT 2"
              && !pg.changed(" SELECT 1 ;\n") && pg.changed("SELECT 2"),
              "view definition: the saving statement is the head and the query; whitespace and semicolons around it are no change")
        let sq = ViewDefinition(body: "SELECT 1", head: "CREATE VIEW \"v\" AS", drop: "DROP VIEW \"v\"", check: "SELECT * FROM \"v\" LIMIT 0",
                                triggers: ["CREATE TRIGGER x INSTEAD OF INSERT ON v BEGIN SELECT 1; END"], method: .dropAndCreate)
        let st = sq.statement("SELECT 2 -- two")
        check(st == "DROP VIEW \"v\";\nCREATE VIEW \"v\" AS\nSELECT 2 -- two\n;\nSELECT * FROM \"v\" LIMIT 0;\nCREATE TRIGGER x INSTEAD OF INSERT ON v BEGIN SELECT 1; END;",
              "view definition: SQLite drops, creates, reads and creates the triggers again; a trailing comment does not swallow the semicolon (\(st))")
        let ro = ViewDefinition(body: "SELECT 1", method: .none, readOnly: "x", materialized: true)
        check(!ro.editable && pg.editable && !ViewDefinitionPane.explanation(pg, kind: .postgres).isEmpty
              && ViewDefinitionPane.explanation(pg, kind: .mysql) != ViewDefinitionPane.explanation(pg, kind: .postgres)
              && ViewDefinitionPane.explanation(ro, kind: .postgres) == "x" && !ViewDefinitionPane.explanation(sq, kind: .sqlite).isEmpty,
              "view definition: read-only definitions say why; each engine says what Save runs")
        check(ViewDefinitionSQL.editable(.postgres) && ViewDefinitionSQL.editable(.mysql) && ViewDefinitionSQL.editable(.mariadb)
              && ViewDefinitionSQL.editable(.sqlserver) && ViewDefinitionSQL.editable(.sqlite)
              && !ViewDefinitionSQL.editable(.bigquery) && !ViewDefinitionSQL.editable(.csv),
              "view definition: PostgreSQL, MySQL, MariaDB, SQL Server and SQLite are editable; BigQuery and CSV are not")
    }

    /// SQLite through a window: open the view, edit its query, save from the window, a failing save, closing the tab.
    @MainActor
    private static func sqlite(_ dir: URL, _ check: (Bool, String) -> Void) {
        let path = dir.appendingPathComponent("view-definition.sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let setup = SQLiteDriver(path: path)
        do {
            try setup.connect()
            _ = try setup.execute("""
                CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER);
                INSERT INTO t VALUES (1, 10, 1), (2, 20, 2);
                CREATE VIEW v AS SELECT id, a FROM t;
                CREATE TRIGGER v_ins INSTEAD OF INSERT ON v BEGIN INSERT INTO t (id, a) VALUES (new.id, new.a); END;
                """)
        } catch { check(false, "view definition: SQLite setup (\(error))"); return }
        defer { setup.close() }
        func db(_ sql: String) -> [String] { ((try? setup.query(sql).rows) ?? []).map { $0.compactMap { $0 }.joined(separator: "|") } }

        var cfg = ConnectionConfig()
        cfg.name = "Views"; cfg.kind = .sqlite; cfg.filePath = path
        let session = DBSession(config: cfg)
        defer { session.close() }
        final class Flag { var on = false }
        let connected = Flag()
        Task { try? await session.connect(); connected.on = true }
        guard spin(10, until: { connected.on }), session.sql != nil else { check(false, "view definition: connect"); return }
        let ws = WorkspaceModel(session: session)
        ws.state = .ready
        ws.items = [TableRef(schema: nil, name: "t"), TableRef(schema: nil, name: "v", kind: .view)]
        ws.openTable(ws.items[0])
        guard case .table(let table)? = ws.activeTab?.content else { check(false, "view definition: table tab"); return }
        ws.openTable(ws.items[1])
        guard let tab = ws.activeTab, case .table(let m) = tab.content else { check(false, "view definition: view tab"); return }
        check(m.modes == [.data, .structure, .definition, .info] && table.modes == [.data, .structure, .info],
              "view definition: a view's tab offers Definition, a table's does not (both have Info)")
        m.mode = .definition
        m.loadViewDefinition()
        guard spin(10, until: { m.viewDefinition != nil && !m.viewLoading }), let def = m.viewDefinition else {
            check(false, "view definition: SQLite definition read (\(m.viewLoadError ?? "nothing"))"); return
        }
        check(def.method == .dropAndCreate && def.body == "SELECT id, a FROM t" && def.head == "CREATE VIEW \"v\" AS" && def.triggers.count == 1
              && m.viewDraft == def.body && !m.viewChanged && m.pendingChanges.isEmpty,
              "view definition: SQLite read as DROP and CREATE, with its trigger; nothing pending yet (\(def))")

        m.viewDraft = "SELECT id, a, b, a + b AS total FROM t"
        let pending = ws.pendingChanges
        check(pending.count == 1 && pending.first?.id == m.viewChangeID && tab.unsaved == 1 && m.hasAnyChanges && !m.hasChanges
              && pending.first?.statement.hasPrefix("DROP VIEW \"v\";\nCREATE VIEW \"v\" AS\nSELECT id, a, b, a + b AS total FROM t;\nSELECT * FROM \"v\" LIMIT 0;\nCREATE TRIGGER v_ins") == true
              && pending.first?.label.contains("v") == true,
              "view definition: the edited query is one pending change of the window and of the tab (\(pending.map(\.statement)))")

        // Closing the tab asks while the edit is not saved.
        var asked: Confirmation?
        ws.ask = { asked = $0 }
        ws.closeTab(tab.id)
        check(asked != nil && ws.tabs.contains { $0.id == tab.id }, "view definition: closing the tab asks first while the definition is unsaved")
        asked = nil

        var done: Bool?
        ws.applyPending { done = $0 }
        _ = spin(10, until: { done != nil })
        _ = spin(10, until: { !m.viewLoading && m.viewDefinition?.body.contains("total") == true && m.columns.count == 4 })
        check(done == true && !m.viewChanged && ws.pendingChanges.isEmpty && m.viewDefinition?.body == "SELECT id, a, b, a + b AS total FROM t"
              && m.columns.count == 4,
              "view definition: saved from the window; the definition and the columns are read again (\(m.viewDefinition?.body ?? "-"), \(m.columns.count) columns)")
        check(db("SELECT count(*) FROM pragma_table_info('v')") == ["4"] && db("SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'v'") == ["v_ins"],
              "view definition: SQLite has the new view, and its trigger again")
        check((try? setup.execute("INSERT INTO v (id, a) VALUES (9, 90)")) != nil && db("SELECT a FROM t WHERE id = 9") == ["90"],
              "view definition: the trigger created again still works")

        // A query SQLite would accept but cannot read: the save fails, nothing changes, the error is shown in place.
        m.viewDraft = "SELECT id, nope FROM t"
        done = nil
        ws.applyPending { done = $0 }
        _ = spin(10, until: { done != nil })
        check(done == false && ws.applyFailure?.changeID == m.viewChangeID && ws.applyFailure?.message.contains("nope") == true
              && m.viewChanged && db("SELECT count(*) FROM pragma_table_info('v')") == ["4"]
              && db("SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'v'") == ["v_ins"],
              "view definition: a failing save rolls back (view and trigger as they were), keeps the draft and names this change (\(ws.applyFailure?.message ?? "no failure"))")
        m.revertView()
        check(!m.viewChanged && ws.pendingChanges.isEmpty && ws.applyFailure == nil, "view definition: Revert puts the server's query back and clears the error")
        m.viewDraft = "SELECT 1 AS one"
        m.discardAll()
        check(!m.viewChanged && m.viewDraft == m.viewDefinition?.body, "view definition: the header's Discard takes the draft back too")
        ws.closeTab(tab.id)
        check(asked == nil && !ws.tabs.contains { $0.id == tab.id }, "view definition: with nothing unsaved the tab closes without asking")
    }

    // MARK: live

    @MainActor
    private final class Live {
        let s: DBSession
        let d: SQLDriver
        init(_ s: DBSession, _ d: SQLDriver) { self.s = s; self.d = d }
        @discardableResult func exec(_ sql: String) -> String? {
            let d = d
            let r: String?? = SelfTestBackup.wait(60) {
                do { _ = try await self.s.perform { d.tap.muted = true; defer { d.tap.muted = false }; return try d.send(sql) }; return nil }
                catch { return error.localizedDescription }
            }
            return r ?? "timed out"
        }
        /// Column `col` of the first row.
        func scalar(_ sql: String, _ col: Int = 0) -> String? {
            let d = d
            let r: String?? = SelfTestBackup.wait(60) {
                guard let row = (try? await self.s.perform { try d.query(sql) })?.rows.first, col < row.count else { return nil }
                return row[col]
            }
            return r ?? nil
        }
        /// A tab on view `t`, its definition read.
        func tab(_ t: TableRef) -> TableTabModel {
            let m = TableTabModel(session: s, driver: d, table: t)
            m.mode = .definition
            m.loadViewDefinition()
            _ = SelfTestViewDefinition.spin(20) { (m.viewDefinition != nil || m.viewLoadError != nil) && !m.viewLoading && !m.loading }
            return m
        }
        /// Saves the tab's draft as the tab does without a window; true when it was kept.
        func save(_ m: TableTabModel, until done: @escaping () -> Bool) -> Bool {
            m.commit()
            return SelfTestViewDefinition.spin(20) { m.viewSaveError != nil || (done() && !m.viewLoading) } && m.viewSaveError == nil
        }
    }

    @MainActor
    private static func postgres(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let tag = "view definition pg"
        guard let s: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(c, database: c.database) }) ?? nil, let d = s.sql else {
            check(false, "\(tag): connected"); return
        }
        let L = Live(s, d)
        func cleanUp() {
            L.exec("DROP MATERIALIZED VIEW IF EXISTS public.niu_test_vm")
            L.exec("DROP VIEW IF EXISTS public.niu_test_v")
            L.exec("DROP TABLE IF EXISTS public.niu_test_vt")
        }
        cleanUp()
        defer { cleanUp(); s.close() }
        let setup = L.exec("""
            CREATE TABLE public.niu_test_vt (id int PRIMARY KEY, a int, b int);
            INSERT INTO public.niu_test_vt VALUES (1, 10, 1), (2, 20, 2);
            CREATE VIEW public.niu_test_v WITH (security_barrier = true) AS SELECT id, a FROM public.niu_test_vt WHERE a > 0 WITH CASCADED CHECK OPTION;
            COMMENT ON VIEW public.niu_test_v IS 'kept comment';
            GRANT SELECT ON public.niu_test_v TO PUBLIC;
            CREATE MATERIALIZED VIEW public.niu_test_vm AS SELECT id FROM public.niu_test_vt;
            """)
        guard setup == nil else { check(false, "\(tag): setup (\(setup ?? ""))"); return }
        let oid = "'public.niu_test_v'::regclass"
        func state() -> [String?] {
            [L.scalar("SELECT array_to_string(reloptions, ',') FROM pg_class WHERE oid = \(oid)"),
             L.scalar("SELECT obj_description(\(oid), 'pg_class')"),
             L.scalar("SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = \(oid)"),
             L.scalar("SELECT has_table_privilege('public', \(oid), 'SELECT')::text")]
        }
        let before = state()
        let m = L.tab(TableRef(schema: "public", name: "niu_test_v", kind: .view))
        guard let def = m.viewDefinition else { check(false, "\(tag): definition read (\(m.viewLoadError ?? "nothing"))"); return }
        check(def.method == .createOrReplace && def.editable
              && def.head == "CREATE OR REPLACE VIEW \"public\".\"niu_test_v\" WITH (security_barrier=true, check_option=cascaded) AS"
              && def.body.contains("niu_test_vt") && !def.body.hasSuffix(";"),
              "\(tag): CREATE OR REPLACE with the view's options (\(def.head))")

        m.viewDraft = "SELECT id, a, b\nFROM public.niu_test_vt\nWHERE a > 0"
        check(m.pendingChanges.count == 1 && m.pendingChanges.first?.statement.hasPrefix(def.head + "\nSELECT id, a, b") == true,
              "\(tag): the edit is a pending change of the tab")
        let saved = L.save(m) { m.viewDefinition?.body.contains("b") == true && m.columns.count == 3 }
        let after = state()
        check(saved && !m.viewChanged && m.columns.count == 3, "\(tag): a column added at the end is saved; the columns are read again (\(m.viewSaveError ?? "ok"))")
        check(after == before && before[0] == "security_barrier=true,check_option=cascaded" && before[1] == "kept comment" && before[3] == "true",
              "\(tag): options, comment, owner and grant stay (\(before.map { $0 ?? "nil" }) → \(after.map { $0 ?? "nil" }))")

        // Dropping a column: the server refuses, its error is shown in place, nothing is dropped.
        m.viewDraft = "SELECT id, b FROM public.niu_test_vt"
        let refused = !L.save(m) { false }
        check(refused && (m.viewSaveError ?? "").contains("column") && m.viewChanged
              && L.scalar("SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'niu_test_v'") == "3"
              && state() == before,
              "\(tag): a column dropped is refused by the server, shown in place; the view stays as it was (\(m.viewSaveError ?? "no error"))")
        m.revertView()

        let mv = L.tab(TableRef(schema: "public", name: "niu_test_vm", kind: .view))
        mv.viewDraft = "SELECT 1"
        check(mv.viewDefinition?.materialized == true && mv.viewDefinition?.editable == false && mv.viewDefinition?.readOnly != nil
              && mv.viewDefinition?.body.contains("niu_test_vt") == true && !mv.viewChanged && mv.pendingChanges.isEmpty,
              "\(tag): a materialized view's definition is shown read-only; typing makes no change")
    }

    @MainActor
    private static func mysql(_ c: ConnectionConfig, tag: String, _ check: (Bool, String) -> Void) {
        guard let s: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(c, database: c.database) }) ?? nil, let d = s.sql else {
            check(false, "\(tag): connected"); return
        }
        let L = Live(s, d)
        func cleanUp() {
            L.exec("DROP VIEW IF EXISTS niu_test_v")
            L.exec("DROP TABLE IF EXISTS niu_test_vt")
        }
        cleanUp()
        defer { cleanUp(); s.close() }
        let setup = L.exec("""
            CREATE TABLE niu_test_vt (id int PRIMARY KEY, a int, b int);
            INSERT INTO niu_test_vt VALUES (1, 10, 1), (2, 20, 2);
            CREATE ALGORITHM=MERGE SQL SECURITY INVOKER VIEW niu_test_v AS SELECT id, a FROM niu_test_vt WHERE a > 0 WITH CASCADED CHECK OPTION;
            """)
        guard setup == nil else { check(false, "\(tag): setup (\(setup ?? ""))"); return }
        func create() -> String { L.scalar("SHOW CREATE VIEW niu_test_v", 1) ?? "" }
        // What SHOW CREATE VIEW writes between CREATE and VIEW.
        func clauses(_ s: String) -> String {
            guard let r = s.range(of: " VIEW ") else { return "" }
            return String(s[..<r.lowerBound])
        }
        let before = clauses(create())
        let m = L.tab(TableRef(schema: c.database.isEmpty ? nil : c.database, name: "niu_test_v", kind: .view))
        guard let def = m.viewDefinition else { check(false, "\(tag): definition read (\(m.viewLoadError ?? "nothing"))"); return }
        check(def.method == .createOrReplace && def.head.hasPrefix("CREATE OR REPLACE ALGORITHM=MERGE DEFINER=")
              && def.head.contains("SQL SECURITY INVOKER VIEW") && def.head.hasSuffix("`niu_test_v` AS")
              && def.body.hasSuffix("WITH CASCADED CHECK OPTION"),
              "\(tag): CREATE OR REPLACE with the view's algorithm, definer and SQL security (\(def.head))")

        m.viewDraft = "SELECT id, a, b FROM niu_test_vt WHERE a > 0 WITH CASCADED CHECK OPTION"
        let saved = L.save(m) { m.viewDefinition?.body.contains("`b`") == true && m.columns.count == 3 }
        let after = create()
        check(saved && !m.viewChanged && m.columns.count == 3 && clauses(after) == before && before.contains("ALGORITHM=MERGE")
              && before.contains("SQL SECURITY INVOKER") && after.contains("`b`") && after.hasSuffix("WITH CASCADED CHECK OPTION"),
              "\(tag): saved; algorithm, definer, SQL security and check option as they were (\(before) → \(clauses(after)); \(m.viewSaveError ?? "ok"))")

        m.viewDraft = "SELECT id, niu_nope FROM niu_test_vt"
        let refused = !L.save(m) { false }
        check(refused && (m.viewSaveError ?? "").contains("niu_nope") && m.viewChanged && create() == after,
              "\(tag): an unknown column is refused, shown in place; the view stays as it was (\(m.viewSaveError ?? "no error"))")
        m.revertView()
    }
}
