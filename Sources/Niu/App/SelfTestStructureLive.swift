import Foundation

/// Structure management against the test servers (PostgreSQL, MySQL, MariaDB), in their `shop` database: triggers,
/// auto-increment, sequences, identity columns and enum types are created, changed, read back from the catalog and
/// dropped, through the same SQL builders and `PendingApply` the app uses. Every object is named `niu_test_*` and
/// dropped at the start and at the end, also when a check fails.
///
/// Gated like the other live suites: `NIU_MCP_TEST=1` with `NIU_MCP_PG_URL`, `_MYSQL_URL`, `_MARIADB_URL`.
enum SelfTestStructureLive {
    static let table = "niu_test_st"
    static let other = "niu_test_st2"

    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_MCP_TEST"] == "1" else { return }
        if let u = env["NIU_MCP_PG_URL"], let c = SelfTestBackupLive.config(.postgres, u) { postgres(c, check) }
        if let u = env["NIU_MCP_MYSQL_URL"], let c = SelfTestBackupLive.config(.mysql, u) { mysql(c, tag: "structure mysql", check) }
        if let u = env["NIU_MCP_MARIADB_URL"], let c = SelfTestBackupLive.config(.mariadb, u) { mysql(c, tag: "structure mariadb", check) }
    }

    /// The session and small helpers around it.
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
        func scalar(_ sql: String) -> String? {
            let d = d
            let r: String?? = SelfTestBackup.wait(60) { (try? await self.s.perform { try d.query(sql) })?.rows.first?.first ?? nil }
            return r ?? nil
        }
        /// A save as the app runs it: statements in order, those marked `runsFirst` first, a transaction when all allow it.
        func apply(_ ps: [PreparedStatement?]) -> PendingApply.Outcome {
            let list = ps.compactMap { $0 }
            let ordered = list.filter(\.runsFirst) + list.filter { !$0.runsFirst }
            let first = list.filter(\.runsFirst).count
            let tx = !list.contains { !$0.transactional }
            let d = d, kind = s.config.kind
            let r: PendingApply.Outcome? = SelfTestBackup.wait(60) {
                (try? await self.s.perform { PendingApply.run(d, kind: kind, statements: ordered.map(\.sql), inTransaction: tx, first: first) })
                    ?? PendingApply.Outcome(error: "perform failed")
            }
            return r ?? PendingApply.Outcome(error: "timed out")
        }
        func read<T: Sendable>(_ body: @escaping @Sendable (SQLDriver) throws -> T) -> T? {
            let d = d
            let r: T?? = SelfTestBackup.wait(60) { try? await self.s.perform { try body(d) } }
            return r ?? nil
        }
    }

    // MARK: PostgreSQL

    @MainActor
    private static func postgres(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let tag = "structure pg"
        guard let s: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(c, database: c.database) }) ?? nil, let d = s.sql else {
            check(false, "\(tag): connected"); return
        }
        let L = Live(s, d), dl = d.dialect
        let t = TableRef(schema: "public", name: table)
        let version = L.read { StructureCatalog.pgVersion($0) } ?? 0
        func cleanUp() {
            L.exec("DROP TABLE IF EXISTS public.\(table), public.\(other) CASCADE")
            L.exec("DROP SEQUENCE IF EXISTS public.niu_test_seq, public.niu_test_seq2")
            L.exec("DROP TYPE IF EXISTS public.niu_test_mood, public.niu_test_feeling")
            L.exec("DROP FUNCTION IF EXISTS public.niu_test_trgfn(), public.niu_test_trgfn2()")
        }
        cleanUp()
        defer { cleanUp(); s.close() }
        guard L.exec("CREATE TABLE public.\(table) (id serial PRIMARY KEY, n integer, qty integer, note text)") == nil else {
            check(false, "\(tag): table created"); return
        }
        L.exec("INSERT INTO public.\(table) (n, qty) VALUES (1, 1), (2, 2), (3, 3)")

        // Triggers: a new function written in the sheet and the trigger, in one save.
        let fn = TriggerFunctionDraft(schema: "public", name: "niu_test_trgfn", body: "BEGIN\n  NEW.note := coalesce(NEW.note, '') || 't';\n  RETURN NEW;\nEND;")
        var draft = TriggerDraft(name: "niu_test_trg", timing: "BEFORE", events: ["INSERT"], forEachRow: true,
                                 function: "public.niu_test_trgfn")
        let created = L.apply([TriggerSQL.save(original: nil, draft: draft, table: t, kind: .postgres, dialect: dl, pgVersion: version, newFunction: fn)])
        check(created.ok, "\(tag): function and trigger created in one save" + (created.error.map { " — \($0)" } ?? ""))
        check(L.read { try StructureCatalog.pgTriggerFunctions($0) }?.contains("public.niu_test_trgfn") == true,
              "\(tag): the new function is offered as a trigger function")
        var list = L.read { try StructureCatalog.triggers($0, kind: .postgres, table: t) } ?? []
        check(list.count == 1 && list[0].timing == "BEFORE" && list[0].events == ["INSERT"] && list[0].forEachRow && list[0].enabled == true
              && list[0].function.hasSuffix("niu_test_trgfn") && list[0].notEditable == nil,
              "\(tag): trigger read back (timing, events, row level, enabled, function)")
        L.exec("INSERT INTO public.\(table) (n) VALUES (4)")
        check(L.scalar("SELECT note FROM public.\(table) WHERE n = 4") == "t", "\(tag): the trigger fires")

        // Edit: more events, UPDATE OF, WHEN; then rename; then disable and edit again.
        if let o = list.first {
            draft = o.draft
            draft.events = ["INSERT", "UPDATE"]; draft.updateColumns = ["qty"]; draft.whenClause = "NEW.qty IS NOT NULL"
            let e = L.apply([TriggerSQL.save(original: o, draft: draft, table: t, kind: .postgres, dialect: dl, pgVersion: version)])
            list = L.read { try StructureCatalog.triggers($0, kind: .postgres, table: t) } ?? []
            check(e.ok && list.first?.events == ["INSERT", "UPDATE"] && list.first?.updateColumns == ["qty"] && list.first?.whenClause.contains("qty IS NOT NULL") == true,
                  "\(tag): trigger edited (events, UPDATE OF, WHEN) and read back" + (e.error.map { " — \($0)" } ?? ""))
        }
        if let o = list.first {
            var r = o.draft; r.name = "niu_test_trg2"
            let e = L.apply([TriggerSQL.save(original: o, draft: r, table: t, kind: .postgres, dialect: dl, pgVersion: version)])
            list = L.read { try StructureCatalog.triggers($0, kind: .postgres, table: t) } ?? []
            check(e.ok && list.map(\.name) == ["niu_test_trg2"], "\(tag): trigger renamed")
        }
        if let o = list.first {
            let e = L.apply([TriggerSQL.setEnabled(o.name, false, table: t, kind: .postgres, dialect: dl).map { PreparedStatement($0) }])
            list = L.read { try StructureCatalog.triggers($0, kind: .postgres, table: t) } ?? []
            check(e.ok && list.first?.enabled == false, "\(tag): trigger disabled (ALTER TABLE … DISABLE TRIGGER)")
            if let o2 = list.first {
                var x = o2.draft; x.timing = "AFTER"
                let e2 = L.apply([TriggerSQL.save(original: o2, draft: x, table: t, kind: .postgres, dialect: dl, pgVersion: version)])
                list = L.read { try StructureCatalog.triggers($0, kind: .postgres, table: t) } ?? []
                check(e2.ok && list.first?.timing == "AFTER" && list.first?.enabled == false, "\(tag): a disabled trigger edited stays disabled")
            }
            let e3 = L.apply([TriggerSQL.setEnabled("niu_test_trg2", true, table: t, kind: .postgres, dialect: dl).map { PreparedStatement($0) }])
            check(e3.ok && (L.read { try StructureCatalog.triggers($0, kind: .postgres, table: t) } ?? []).first?.enabled == true, "\(tag): trigger enabled again")
        }
        // A statement-level TRUNCATE trigger, then drop everything.
        let st = TriggerDraft(name: "niu_test_trg3", timing: "AFTER", events: ["TRUNCATE"], forEachRow: false, function: "public.niu_test_trgfn")
        let stOut = L.apply([TriggerSQL.save(original: nil, draft: st, table: t, kind: .postgres, dialect: dl, pgVersion: version)])
        list = L.read { try StructureCatalog.triggers($0, kind: .postgres, table: t) } ?? []
        check(stOut.ok && list.contains { $0.name == "niu_test_trg3" && !$0.forEachRow && $0.events == ["TRUNCATE"] },
              "\(tag): statement-level TRUNCATE trigger")
        let dropped = L.apply(list.map { PreparedStatement(TriggerSQL.drop($0.name, table: t, kind: .postgres, dialect: dl)) })
        check(dropped.ok && L.read({ try StructureCatalog.triggers($0, kind: .postgres, table: t) })?.isEmpty == true,
              "\(tag): triggers dropped")

        // Serial column: its owned sequence, RESTART WITH (transactional, unlike setval) and the options.
        var cols = L.read { d in try d.columns(of: t) } ?? []
        var ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: .postgres, table: t, columns: cols) } ?? AutoIncrementState()
        let idCol = ai.pgColumns.first { $0.name == "id" }
        check(idCol?.isSerial == true && idCol?.sequence?.options.next == 5 && ai.maxByColumn["id"] == 4,
              "\(tag): serial column with its sequence and next value read")
        if let seq = idCol?.sequence {
            var n = seq.options; n.next = 100; n.increment = 5; n.cycle = false
            let sql = SequenceSQL.alter(schema: seq.schema, name: seq.name, from: seq.options, to: n, dialect: dl)
            // In a save that fails afterwards, the restart is rolled back.
            let failing = L.apply([sql.map { PreparedStatement($0) }, PreparedStatement("SELECT 1/0")])
            let after = L.read { try StructureCatalog.pgSequence($0, qualifiedName: "public.\(table)_id_seq") }
            check(!failing.ok && after??.options.next == 5, "\(tag): RESTART WITH is rolled back with the rest of a failed save")
            let ok = L.apply([sql.map { PreparedStatement($0) }])
            let back = L.read { try StructureCatalog.pgSequence($0, qualifiedName: "public.\(table)_id_seq") }
            check(ok.ok && back??.options.next == 100 && back??.options.increment == 5, "\(tag): owned sequence restarted and its increment changed")
            L.exec("INSERT INTO public.\(table) (n) VALUES (5)")
            check(L.scalar("SELECT max(id) FROM public.\(table)") == "100", "\(tag): the next row takes the new value")
        }

        // Identity on a plain integer column: add (NOT NULL first), switch kind, change options, drop.
        L.exec("UPDATE public.\(table) SET n = id")
        let addId = L.apply([PreparedStatement(IdentitySQL.add(table: t, column: "n", kind: .byDefault, start: 200, nullable: true, dialect: dl))])
        cols = L.read { d in try d.columns(of: t) } ?? []
        ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: .postgres, table: t, columns: cols) } ?? AutoIncrementState()
        var nCol = ai.pgColumns.first { $0.name == "n" }
        check(addId.ok && nCol?.identity == .byDefault && nCol?.sequence?.options.next == 200 && nCol?.sequence?.identity == true && nCol?.nullable == false,
              "\(tag): identity added to a column with data (BY DEFAULT, START WITH)" + (addId.error.map { " — \($0)" } ?? ""))
        if let seq = nCol?.sequence {
            var n = seq.options; n.next = 500; n.increment = 2
            let alt = L.apply([IdentitySQL.alter(table: t, column: "n", kindFrom: .byDefault, kindTo: .always, from: seq.options, to: n, dialect: dl).map { PreparedStatement($0) }])
            ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: .postgres, table: t, columns: cols) } ?? AutoIncrementState()
            nCol = ai.pgColumns.first { $0.name == "n" }
            check(alt.ok && nCol?.identity == .always && nCol?.sequence?.options.next == 500 && nCol?.sequence?.options.increment == 2,
                  "\(tag): identity switched to ALWAYS, restarted and its increment changed")
        }
        let serialAdd = L.apply([PreparedStatement(IdentitySQL.add(table: t, column: "id", kind: .always, start: nil, nullable: false, dialect: dl))])
        check(!serialAdd.ok && serialAdd.error?.contains("default") == true, "\(tag): a serial column refuses an identity while it has its default (why the editor does not offer it)")
        let dropId = L.apply([PreparedStatement(IdentitySQL.drop(table: t, column: "n", dialect: dl))])
        ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: .postgres, table: t, columns: cols) } ?? AutoIncrementState()
        check(dropId.ok && ai.pgColumns.first { $0.name == "n" }?.identity == nil, "\(tag): identity dropped")

        // Standalone sequences: create, list, change, rename, drop.
        // A new sequence starts at its next value: the editor sets start = next (CREATE SEQUENCE … START WITH).
        var so = SequenceOptions(dataType: "integer", increment: 10, minValue: 1, maxValue: 1000, start: 50, cache: 1, cycle: true, next: 50)
        let cs = L.apply([PreparedStatement(SequenceSQL.create(schema: "public", name: "niu_test_seq", so, dialect: dl))])
        var seqs = L.read { try StructureCatalog.pgSequences($0, schema: "public") } ?? []
        var mine = seqs.first { $0.name == "niu_test_seq" }
        check(cs.ok && mine?.options == so && mine?.ownedBy == nil, "\(tag): sequence created and read back with its settings"
              + (mine?.options == so ? "" : " — read \(String(describing: mine?.options))"))
        check(seqs.contains { $0.name == "\(table)_id_seq" && $0.ownedBy == "\(table).id" && !$0.identity },
              "\(tag): the serial's sequence is listed with its owning column")
        if let m = mine {
            so.maxValue = 5000; so.cycle = false; so.next = 70
            let alt = L.apply([SequenceSQL.alter(schema: "public", name: m.name, from: m.options, to: so, newName: "niu_test_seq2", dialect: dl).map { PreparedStatement($0) }])
            seqs = L.read { try StructureCatalog.pgSequences($0, schema: "public") } ?? []
            mine = seqs.first { $0.name == "niu_test_seq2" }
            check(alt.ok && mine?.options == so, "\(tag): sequence changed and renamed" + (mine?.options == so ? "" : " — read \(String(describing: mine?.options))"))
            let drop = L.apply([PreparedStatement(SequenceSQL.drop(schema: "public", name: "niu_test_seq2", dialect: dl))])
            check(drop.ok && !(L.read { try StructureCatalog.pgSequences($0, schema: "public") } ?? []).contains { $0.name.hasPrefix("niu_test_seq") },
                  "\(tag): sequence dropped")
        }
        let ownedDrop = L.apply([PreparedStatement(SequenceSQL.drop(schema: "public", name: "\(table)_id_seq", dialect: dl))])
        check(!ownedDrop.ok && ownedDrop.error?.isEmpty == false, "\(tag): dropping a sequence a column uses fails with the server's message")

        // Enum types.
        let ct = L.apply([PreparedStatement(EnumSQL.create(schema: "public", name: "niu_test_mood", labels: ["sad", "ok", "it's fine"], dialect: dl))])
        L.exec("CREATE TABLE public.\(other) (id integer PRIMARY KEY, mood public.niu_test_mood, moods public.niu_test_mood[])")
        var types = L.read { try StructureCatalog.pgEnumTypes($0, schema: "public") } ?? []
        var mood = types.first { $0.name == "niu_test_mood" }
        check(ct.ok && mood?.labels == ["sad", "ok", "it's fine"] && mood?.usedBy == ["\(other).mood", "\(other).moods"],
              "\(tag): enum type listed with its values in order and where it is used")
        let o2 = TableRef(schema: "public", name: other)
        check(L.read { try StructureCatalog.enumLabels($0, kind: .postgres, table: o2, columns: []) }?["mood"] == ["sad", "ok", "it's fine"],
              "\(tag): an enum column's values for the cell editor and the filter")
        // Completion after a comparison, and the error banner's labels.
        L.exec("ALTER TABLE public.\(other) ADD COLUMN flag boolean NOT NULL DEFAULT false")
        if let cat = L.read({ try SchemaLoader.load($0) }) {
            check(cat.values[SchemaCatalog.valuesKey("public", other, "mood")]?.labels == ["sad", "ok", "it's fine"]
                  && cat.values[SchemaCatalog.valuesKey("public", other, "flag")]?.boolean == true,
                  "\(tag): the completion catalog has the enum column's labels and the boolean column")
            let q = "SELECT * FROM \(other) o WHERE o.mood = "
            let r = SQLCompletion.suggest(text: q, cursor: (q as NSString).length, catalog: cat, dialect: .postgres)
            check(r?.items.prefix(3).map(\.text) == ["'sad'", "'ok'", "'it''s fine'"] && r?.values == true,
                  "\(tag): completion after o.mood = offers the labels as quoted literals first (\(r?.items.prefix(4).map(\.text) ?? []))")
            let q2 = "UPDATE \(other) SET id = 1 WHERE flag <> "
            check(SQLCompletion.suggest(text: q2, cursor: (q2 as NSString).length, catalog: cat, dialect: .postgres)?.items.prefix(2).map(\.text) == ["TRUE", "FALSE"],
                  "\(tag): completion after a boolean comparison offers TRUE / FALSE first")
        } else { check(false, "\(tag): completion catalog read") }
        let insert = "INSERT INTO public.\(other) (id, mood) VALUES (99, 'nope')"
        let failed: [String] = L.read { d -> [String] in
            do { _ = try d.send(insert); return [] } catch let e as DBError { return [e.sqlState ?? "", e.message] }
        } ?? []
        let hint: [String?]? = L.read { d in try d.query(EnumErrorHint.labelsSQL(message: failed.last ?? "") ?? "SELECT 1 WHERE false").rows.first } ?? nil
        check(failed.first == EnumErrorHint.sqlState && hint == ["niu_test_mood", "sad, ok, it's fine"],
              "\(tag): an invalid enum literal fails with SQLSTATE 22P02; the catalog gives its type and labels (\(failed.first ?? "-"), \(hint.map { "\($0)" } ?? "none"))")
        // The same from a message in another language; a rejected value that happens to be a type's name is not taken for it.
        let es: [String?]? = L.read { d in try d.query(EnumErrorHint.labelsSQL(message: "ERROR: la sintaxis de entrada no es válida para el enum niu_test_mood: «nope»") ?? "").rows.first } ?? nil
        let notEnum: Int? = L.read { d in try d.query(EnumErrorHint.labelsSQL(message: #"ERROR: invalid input syntax for type integer: "niu_test_mood""#) ?? "").rows.count }
        check(es?.first == "niu_test_mood" && notEnum == 0,
              "\(tag): the hint does not depend on the message's language, and the quoted value is not matched (\(es.map { "\($0)" } ?? "none"), \(notEnum ?? -1))")
        // A boolean cell's literal (t / f), written and read back as TRUE / FALSE.
        L.exec("INSERT INTO public.\(other) (id, mood) VALUES (7, 'ok')")
        L.exec("UPDATE public.\(other) SET flag = \(SQLDialect.postgres.literal(BoolColumn.literal(true, kind: .postgres))) WHERE id = 7")
        let flag = L.scalar("SELECT flag FROM public.\(other) WHERE id = 7")
        check(BoolColumn.display(flag) == "TRUE" && BoolColumn.isBoolean(type: (L.read { try $0.columns(of: o2) } ?? []).first { $0.name == "flag" }?.type ?? "", kind: .postgres),
              "\(tag): a boolean column is recognised; its literal is written and reads back TRUE (\(flag ?? "nil"))")
        L.exec("DELETE FROM public.\(other) WHERE id = 7")   // the checks below read the table's only row
        // ADD VALUE and a row that uses it, in one save: in one transaction the server refuses it.
        let add = EnumSQL.addValue(schema: "public", name: "niu_test_mood", label: "meh", at: .after("sad"), dialect: dl)
        var inside = add; inside.runsFirst = false
        let refused = L.apply([inside, PreparedStatement("INSERT INTO public.\(other) VALUES (1, 'meh')")])
        check(!refused.ok && L.read({ try StructureCatalog.pgEnumTypes($0, schema: "public") })?.first { $0.name == "niu_test_mood" }?.labels.contains("meh") == false,
              "\(tag): observed — a value added in a transaction cannot be used in it (\(refused.error?.prefix(60) ?? "no error"))")
        let firstRun = L.apply([PreparedStatement("INSERT INTO public.\(other) VALUES (1, 'meh')"), add])
        types = L.read { try StructureCatalog.pgEnumTypes($0, schema: "public") } ?? []
        mood = types.first { $0.name == "niu_test_mood" }
        check(firstRun.ok && firstRun.firstDone == 1 && mood?.labels == ["sad", "meh", "ok", "it's fine"] && L.scalar("SELECT mood FROM public.\(other)") == "meh",
              "\(tag): run first, the value is added and the same save uses it" + (firstRun.error.map { " — \($0)" } ?? ""))
        let before = L.apply([EnumSQL.addValue(schema: "public", name: "niu_test_mood", label: "glad", at: .before("ok"), dialect: dl),
                              EnumSQL.addValue(schema: "public", name: "niu_test_mood", label: "zzz", at: .end, dialect: dl)])
        let rv = L.apply([PreparedStatement(EnumSQL.renameValue(schema: "public", name: "niu_test_mood", from: "sad", to: "blue", dialect: dl))])
        types = L.read { try StructureCatalog.pgEnumTypes($0, schema: "public") } ?? []
        check(before.ok && rv.ok && types.first { $0.name == "niu_test_mood" }?.labels == ["blue", "meh", "glad", "ok", "it's fine", "zzz"],
              "\(tag): values added BEFORE and at the end, a value renamed")
        let dup = L.apply([EnumSQL.addValue(schema: "public", name: "niu_test_mood", label: "ok", at: .end, dialect: dl)])
        check(!dup.ok, "\(tag): a value that exists is refused by the server too")
        let rt = L.apply([PreparedStatement(EnumSQL.rename(schema: "public", name: "niu_test_mood", to: "niu_test_feeling", dialect: dl))])
        types = L.read { try StructureCatalog.pgEnumTypes($0, schema: "public") } ?? []
        check(rt.ok && types.contains { $0.name == "niu_test_feeling" } && !types.contains { $0.name == "niu_test_mood" }, "\(tag): type renamed")
        let inUse = L.apply([PreparedStatement(EnumSQL.drop(schema: "public", name: "niu_test_feeling", dialect: dl))])
        check(!inUse.ok && inUse.error?.contains("depend") == true, "\(tag): a type in use is not dropped; the server says why")
        L.exec("DROP TABLE public.\(other)")
        let dt = L.apply([PreparedStatement(EnumSQL.drop(schema: "public", name: "niu_test_feeling", dialect: dl))])
        check(dt.ok && !(L.read { try StructureCatalog.pgEnumTypes($0, schema: "public") } ?? []).contains { $0.name.hasPrefix("niu_test") },
              "\(tag): type dropped once unused")
    }

    // MARK: MySQL, MariaDB

    @MainActor
    private static func mysql(_ c: ConnectionConfig, tag: String, _ check: (Bool, String) -> Void) {
        guard let s: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(c, database: c.database) }) ?? nil, let d = s.sql else {
            check(false, "\(tag): connected"); return
        }
        let L = Live(s, d), dl = d.dialect, kind = c.kind
        let t = TableRef(schema: nil, name: table)
        func cleanUp() { L.exec("DROP TABLE IF EXISTS \(dl.quoteIdent(table))") }
        cleanUp()
        defer { cleanUp(); s.close() }
        guard L.exec("""
            CREATE TABLE \(dl.quoteIdent(table)) (id int NOT NULL AUTO_INCREMENT PRIMARY KEY,
              mood enum('a','b''c') NOT NULL DEFAULT 'a', qty int DEFAULT NULL COMMENT 'how many', note varchar(50), flag BOOLEAN)
            """) == nil else { check(false, "\(tag): table created"); return }
        if let cat = L.read({ try SchemaLoader.load($0) }) {
            let v = cat.values[SchemaCatalog.valuesKey(cat.defaultSchema, table, "mood")], f = cat.values[SchemaCatalog.valuesKey(cat.defaultSchema, table, "flag")]
            check(v?.labels == ["a", "b'c"] && f?.boolean == true, "\(tag): the completion catalog has the ENUM labels and the BOOLEAN (tinyint(1)) column")
            let q = "select * from \(table) where mood in ('a', "
            check(SQLCompletion.suggest(text: q, cursor: (q as NSString).length, catalog: cat, dialect: .mysql)?.items.first?.text == "'a'",
                  "\(tag): completion inside IN ( after a first value offers the labels again")
            let q2 = "select * from \(table) where mood = 'b"
            check(SQLCompletion.suggest(text: q2, cursor: (q2 as NSString).length, catalog: cat, dialect: .mysql)?.items.map(\.text) == ["'b''c'"],
                  "\(tag): completion inside the quotes offers only the matching labels")
        } else { check(false, "\(tag): completion catalog read") }
        let flagType = (L.read { try $0.columns(of: TableRef(schema: nil, name: table)) } ?? []).first { $0.name == "flag" }?.type ?? ""
        check(BoolColumn.isBoolean(type: flagType, kind: .mysql), "\(tag): BOOLEAN reads back as \(flagType) and is a boolean column")
        L.exec("INSERT INTO \(dl.quoteIdent(table)) (qty) VALUES (1), (2), (3)")

        // Triggers: a BEGIN … END body with several statements (no DELIMITER over the protocol).
        let draft = TriggerDraft(name: "niu_test_trg", timing: "BEFORE", events: ["INSERT"],
                                 body: "BEGIN\n  SET NEW.note = 'a';\n  SET NEW.note = CONCAT(NEW.note, 'b');\nEND")
        let cr = L.apply([TriggerSQL.save(original: nil, draft: draft, table: t, kind: kind, dialect: dl)])
        var list = L.read { try StructureCatalog.triggers($0, kind: kind, table: t) } ?? []
        check(cr.ok && list.count == 1 && list[0].timing == "BEFORE" && list[0].events == ["INSERT"] && list[0].body.contains("CONCAT"),
              "\(tag): trigger with a BEGIN … END body created and read back" + (cr.error.map { " — \($0)" } ?? ""))
        L.exec("INSERT INTO \(dl.quoteIdent(table)) (qty) VALUES (4)")
        check(L.scalar("SELECT note FROM \(dl.quoteIdent(table)) WHERE qty = 4") == "ab", "\(tag): the trigger fires")
        if let o = list.first {
            var e = o.draft; e.body = "SET NEW.note = 'edited'"; e.timing = "BEFORE"; e.events = ["UPDATE"]
            let out = L.apply([TriggerSQL.save(original: o, draft: e, table: t, kind: kind, dialect: dl)])
            list = L.read { try StructureCatalog.triggers($0, kind: kind, table: t) } ?? []
            check(out.ok && list.first?.events == ["UPDATE"] && list.first?.body.contains("edited") == true,
                  "\(tag): trigger edited (\(kind == .mariadb ? "CREATE OR REPLACE" : "DROP + CREATE in one change"))" + (out.error.map { " — \($0)" } ?? ""))
        }
        if let o = list.first {
            var r = o.draft; r.name = "niu_test_trg2"
            let out = L.apply([TriggerSQL.save(original: o, draft: r, table: t, kind: kind, dialect: dl)])
            list = L.read { try StructureCatalog.triggers($0, kind: kind, table: t) } ?? []
            check(out.ok && list.map(\.name) == ["niu_test_trg2"], "\(tag): trigger renamed (drop + create)")
            L.exec("UPDATE \(dl.quoteIdent(table)) SET qty = 9 WHERE id = 1")
            check(L.scalar("SELECT note FROM \(dl.quoteIdent(table)) WHERE id = 1") == "edited", "\(tag): the edited trigger fires on UPDATE")
        }
        let drop = L.apply(list.map { PreparedStatement(TriggerSQL.drop($0.name, table: t, kind: kind, dialect: dl), transactional: false) })
        check(drop.ok && L.read({ try StructureCatalog.triggers($0, kind: kind, table: t) })?.isEmpty == true, "\(tag): trigger dropped")

        // AUTO_INCREMENT: read, set the next value (SHOW CREATE TABLE is read, not the cached information_schema), toggle.
        var cols = L.read { d in try d.columns(of: t) } ?? []
        var ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: kind, table: t, columns: cols) } ?? AutoIncrementState()
        check(ai.mysqlColumn == "id" && ai.next == 5 && ai.maxByColumn["id"] == 4, "\(tag): AUTO_INCREMENT column, next value and largest value read")
        let setNext = L.apply([PreparedStatement(AutoIncrementSQL.mysqlSetNext(table: t, 1000, dialect: dl), transactional: false)])
        ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: kind, table: t, columns: cols) } ?? AutoIncrementState()
        check(setNext.ok && ai.next == 1000, "\(tag): next value set and read back at once")
        let low = L.apply([PreparedStatement(AutoIncrementSQL.mysqlSetNext(table: t, 2, dialect: dl), transactional: false)])
        ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: kind, table: t, columns: cols) } ?? AutoIncrementState()
        check(low.ok && ai.next == 5, "\(tag): observed — a value below the largest is moved above it by the server (hence a warning, not a block)")
        if let line = AutoIncrementSQL.mysqlColumnLine(fromCreate: ai.createSQL, column: "id") {
            let off = L.apply([PreparedStatement(AutoIncrementSQL.mysqlModify(table: t, line: AutoIncrementSQL.mysqlColumnLine(line, autoIncrement: false), dialect: dl), transactional: false)])
            cols = L.read { d in try d.columns(of: t) } ?? []
            check(off.ok && !(cols.first { $0.name == "id" }?.extra.lowercased().contains("auto_increment") ?? true), "\(tag): AUTO_INCREMENT taken off a column")
            ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: kind, table: t, columns: cols) } ?? AutoIncrementState()
            if let l2 = AutoIncrementSQL.mysqlColumnLine(fromCreate: ai.createSQL, column: "id") {
                let on = L.apply([PreparedStatement(AutoIncrementSQL.mysqlModify(table: t, line: AutoIncrementSQL.mysqlColumnLine(l2, autoIncrement: true), dialect: dl), transactional: false)])
                cols = L.read { d in try d.columns(of: t) } ?? []
                check(on.ok && cols.first { $0.name == "id" }?.extra.lowercased().contains("auto_increment") == true, "\(tag): AUTO_INCREMENT put back")
            }
            // A column that is not a key cannot take it: the server's message is shown.
            if let q = AutoIncrementSQL.mysqlColumnLine(fromCreate: ai.createSQL, column: "qty") {
                let bad = L.apply([PreparedStatement(AutoIncrementSQL.mysqlModify(table: t, line: AutoIncrementSQL.mysqlColumnLine(q, autoIncrement: true), dialect: dl), transactional: false)])
                check(!bad.ok && bad.error?.isEmpty == false, "\(tag): a second AUTO_INCREMENT column is refused by the server")
            }
        } else { check(false, "\(tag): the id column's line in SHOW CREATE TABLE") }

        // ENUM values of a column.
        cols = L.read { d in try d.columns(of: t) } ?? []
        let labels = L.read { [cols] d in try StructureCatalog.enumLabels(d, kind: kind, table: t, columns: cols) } ?? [:]
        check(labels["mood"] == ["a", "b'c"], "\(tag): ENUM values read (a quote inside one)")
        ai = L.read { [cols] d in try StructureCatalog.autoIncrement(d, kind: kind, table: t, columns: cols) } ?? AutoIncrementState()
        if let line = AutoIncrementSQL.mysqlColumnLine(fromCreate: ai.createSQL, column: "mood"),
           let newLine = EnumSQL.mysqlColumnLine(line, labels: ["a", "b'c", "d\\e"]) {
            let out = L.apply([PreparedStatement(AutoIncrementSQL.mysqlModify(table: t, line: newLine, dialect: dl), transactional: false)])
            cols = L.read { d in try d.columns(of: t) } ?? []
            let after = L.read { [cols] d in try StructureCatalog.enumLabels(d, kind: kind, table: t, columns: cols) } ?? [:]
            check(out.ok && after["mood"] == ["a", "b'c", "d\\e"], "\(tag): ENUM value list changed and read back" + (out.error.map { " — \($0)" } ?? ""))
            check(["a", "'a'"].contains(cols.first { $0.name == "mood" }?.defaultValue ?? "") && cols.first { $0.name == "mood" }?.nullable == false,
                  "\(tag): the rest of the column (NOT NULL, DEFAULT) is kept")
        } else { check(false, "\(tag): the mood column's line") }
    }
}
