import Foundation
import CryptoKit

/// Live backup and restore checks against the test servers. Each engine gets a `niu_test_src` database full of
/// awkward data (every type the dumps treat specially, foreign keys between tables whose names sort the wrong way, a
/// view on a view, functions, a trigger that would change the data if it ran during the restore, a sequence mid-way,
/// unicode and emoji, a 5 MB value, 50 000 rows), is backed up, restored into a fresh `niu_test_restore` and
/// compared with the source row for row (checksums the server computes, or hashes of every cell) and definition for
/// definition (the catalogs, SHOW CREATE). Restoring into the non-empty copy must stop (and, where the restore is one
/// transaction, leave it as it was); with “drop first” it must work. Also: one backup through the SSH tunnel, and a
/// backup cancelled half way that must leave no file. Every database made here is dropped afterwards, also on failure.
///
/// Gated like the other live suites: `NIU_MCP_TEST=1` with `NIU_MCP_PG_URL`, `_MYSQL_URL`, `_MARIADB_URL`;
/// `NIU_TLS_TEST=1` with `NIU_TLS_PG_URL` (over TLS) and `NIU_TLS_MONGO_URL`; `NIU_SSH_TEST=1` for
/// the tunnel (see `SelfTestSSH.live`).
enum SelfTestBackupLive {
    static let src = "niu_test_src"
    static let dst = "niu_test_restore"

    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        if env["NIU_MCP_TEST"] == "1" {
            if let u = env["NIU_MCP_PG_URL"], let c = config(.postgres, u) {
                postgres(c, tag: "backup pg", gzip: false, root: root, check) { srcConfig, plainFile in
                    cancelMidway(srcConfig, root: root, check)
                    throughSSH(directFile: plainFile, root: root, check)
                }
            }
            if let u = env["NIU_MCP_MYSQL_URL"], let c = config(.mysql, u) { mysql(c, tag: "backup mysql", gzip: true, root: root, check) }
            if let u = env["NIU_MCP_MARIADB_URL"], let c = config(.mariadb, u) { mysql(c, tag: "backup mariadb", gzip: false, root: root, check) }
        }
        if env["NIU_TLS_TEST"] == "1" {
            if let u = env["NIU_TLS_PG_URL"], var c = config(.postgres, u) {
                c.useTLS = true
                c.tlsSkipVerify = true   // the test server's certificate is self-signed
                postgres(c, tag: "backup pg tls", gzip: true, root: root, check) { _, _ in }
            }
            if let u = env["NIU_TLS_MONGO_URL"] { mongo(u, root: root, check) }
        }
    }

    static func config(_ kind: DBKind, _ text: String) -> ConnectionConfig? {
        guard let u = URLComponents(string: text), let host = u.host else { return nil }
        var c = ConnectionConfig()
        c.name = "Selftest \(kind.rawValue)"
        c.kind = kind; c.host = host; c.port = u.port ?? kind.defaultPort
        c.user = u.user?.removingPercentEncoding ?? ""; c.password = u.password?.removingPercentEncoding ?? ""
        c.database = String(u.path.dropFirst())
        return c
    }

    private static func ended(_ r: JobResult?) -> String {
        guard let r else { return "timed out" }
        switch r.ending {
        case .finished: return "finished"
        case .cancelled: return "cancelled"
        case .failed(let m): return "failed: \(m)" + (r.errorLine.map { " (line \($0))" } ?? "")
        }
    }

    private static func finished(_ r: JobResult?) -> Bool { if case .finished? = r?.ending { return true }; return false }

    @MainActor
    private static func backup(_ c: ConnectionConfig, _ db: String, gzip: Bool, to url: URL, counters: BackupCounters = BackupCounters()) -> JobResult? {
        SelfTestBackup.wait(900) { await BackupJob.backup(BackupRequest(config: c, database: db, engine: .builtIn, tool: nil, gzip: gzip, target: url), counters: counters) }
    }

    @MainActor
    private static func restore(_ c: ConnectionConfig, _ db: String, from url: URL, create: Bool, drop: Bool) -> JobResult? {
        let kind = BackupFileKind.recognise(BackupSource.peek(url)?.bytes ?? [])
        return SelfTestBackup.wait(900) {
            await BackupJob.restore(RestoreRequest(config: c, database: db, createDatabase: create, file: url, fileKind: kind, engine: .builtIn, dropExisting: drop),
                                    counters: BackupCounters())
        }
    }

    /// The first difference between two sorted lists of lines, for the failure message.
    private static func firstDifference(_ a: [String], _ b: [String]) -> String {
        if a == b { return "same" }
        let sa = Set(a), sb = Set(b)
        let onlyA = a.filter { !sb.contains($0) }.prefix(2).map { String($0.prefix(300)) }
        let onlyB = b.filter { !sa.contains($0) }.prefix(2).map { String($0.prefix(300)) }
        return "\(a.count) vs \(b.count) lines; only in source: \(onlyA); only in copy: \(onlyB)"
    }

    // MARK: PostgreSQL

    static let pgSetup = #"""
        CREATE EXTENSION IF NOT EXISTS citext;
        CREATE SCHEMA app;
        CREATE TYPE app.mood AS ENUM ('sad', 'ok', 'happy', 'it''s');
        CREATE DOMAIN app.posint AS integer CHECK (VALUE > 0);
        CREATE TYPE app.pair AS (a integer, b text);
        CREATE SEQUENCE app.ticket_seq START 100 INCREMENT 5;
        SELECT nextval('app.ticket_seq'), nextval('app.ticket_seq'), nextval('app.ticket_seq');
        CREATE TABLE app.z_customers (
            id integer GENERATED ALWAYS AS IDENTITY (START WITH 10 INCREMENT BY 3) PRIMARY KEY,
            name text NOT NULL, email citext UNIQUE, mood app.mood DEFAULT 'ok', created timestamptz DEFAULT now(), pair app.pair,
            CONSTRAINT name_not_blank CHECK (name <> ''));
        CREATE TABLE app.a_orders (
            id bigserial PRIMARY KEY, customer integer NOT NULL REFERENCES app.z_customers (id) ON DELETE CASCADE,
            ticket integer DEFAULT nextval('app.ticket_seq'), qty app.posint, total numeric(14,3), ratio double precision, small real,
            flag boolean, tags text[], matrix integer[], doc jsonb, raw json, note text, at timestamptz, day date, clock time,
            span interval, uid uuid, blob bytea, net inet, cash money, twice numeric GENERATED ALWAYS AS (total * 2) STORED);
        CREATE TABLE app.m_items (order_id bigint REFERENCES app.a_orders (id), line integer, payload text COLLATE "C", PRIMARY KEY (order_id, line));
        CREATE TABLE public."Mixed Case; table" ("Weird ""col""" text, n integer);
        CREATE INDEX a_orders_customer_at ON app.a_orders (customer, at DESC);
        CREATE UNIQUE INDEX a_orders_ticket ON app.a_orders (ticket) WHERE ticket IS NOT NULL;
        CREATE INDEX z_lower_name ON app.z_customers (lower(name));
        CREATE VIEW app.v_spend AS SELECT c.name, sum(o.total) AS spent FROM app.z_customers c JOIN app.a_orders o ON o.customer = c.id GROUP BY c.name;
        CREATE VIEW app.a_top AS SELECT * FROM app.v_spend WHERE spent > 0;
        CREATE MATERIALIZED VIEW app.mv_count AS SELECT customer, count(*) AS n FROM app.a_orders GROUP BY customer;
        CREATE FUNCTION app.touch() RETURNS trigger LANGUAGE plpgsql AS $fn$ BEGIN NEW.note := coalesce(NEW.note, 'touched; ok'); RETURN NEW; END $fn$;
        CREATE FUNCTION app.add(a integer, b integer DEFAULT 1) RETURNS integer LANGUAGE sql IMMUTABLE AS $$ SELECT a + b $$;
        CREATE TRIGGER a_orders_touch BEFORE INSERT ON app.a_orders FOR EACH ROW EXECUTE FUNCTION app.touch();
        COMMENT ON TABLE app.a_orders IS 'Orders, ''quoted'' and 👋';
        COMMENT ON COLUMN app.a_orders.total IS 'with tax';
        INSERT INTO app.z_customers (name, email, mood, pair) VALUES ('Núria ''la'' \ 👋', 'N@x.test', 'happy', ROW(1, 'a,b')),
            (E'line\nbreak\ttab', 'b@x.test', 'it''s', NULL), ('gone', 'g@x.test', 'sad', NULL), ('third', NULL, NULL, ROW(NULL, NULL));
        DELETE FROM app.z_customers WHERE name = 'gone';
        INSERT INTO app.a_orders (customer, qty, total, ratio, small, flag, tags, matrix, doc, raw, note, at, day, clock, span, uid, blob, net, cash) VALUES
            (10, 1, 'NaN', 'NaN', 'Infinity', true, ARRAY['a,b', NULL, 'q"x', 'back\slash', '', 'NULL'], '{{1,2},{3,4}}',
             '{"a": [1, 2.50, "x\"y"], "e": "👋", "n": null}', '{"dup": 1,  "dup": 2}', NULL, '2024-02-29 23:59:59.123456+05:30', '0001-01-01',
             '24:00:00', '1 year 2 mons -3 days 04:05:06.789', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11',
             (SELECT decode(string_agg(lpad(to_hex(i), 2, '0'), ''), 'hex') FROM generate_series(0, 255) i), '192.168.0.1/24', 1234.56),
            (13, 2, -0.001, '-Infinity', '-0', false, '{}', NULL, '[]', '"s"', E'tab\t; backslash \\ ''quote'' \r\n crlf', 'infinity', '-infinity',
             '00:00', '0', NULL, '\x', NULL, -0.5),
            (10, NULL, 12345678901.123, 1e308, 3.4e38, NULL, NULL, NULL, '{"deep": {"k": [true, false, null]}}', NULL, 'emoji 😀🏳️‍🌈',
             '1999-12-31 23:00:00-01', '2000-01-01', '12:34:56.789', '-1 day', NULL, NULL, '::1', 0);
        INSERT INTO app.a_orders (customer, blob) SELECT 13, string_agg(sha256(int4send(i)), ''::bytea) FROM generate_series(1, 163840) i;
        INSERT INTO app.a_orders (customer, qty, total, ratio, flag, note, at, uid)
            SELECT CASE WHEN i % 2 = 0 THEN 10 ELSE 13 END, 1 + i % 7, i * 1.5, i / 7.0, i % 3 = 0,
                   CASE WHEN i % 5 = 0 THEN NULL ELSE 'row ' || i END, timestamptz '2020-01-01 00:00:00+00' + i * interval '1 minute', md5(i::text)::uuid
            FROM generate_series(1, 50000) i;
        DELETE FROM app.a_orders WHERE id > 49990;
        INSERT INTO app.m_items SELECT id, 1, 'p' || id FROM app.a_orders WHERE id % 100 = 0;
        INSERT INTO public."Mixed Case; table" VALUES ('x', 1), (NULL, NULL);
        REFRESH MATERIALIZED VIEW app.mv_count;
        """#

    /// Every user table: row count and the md5 of its rows as text, sorted (the server's own rendering of each value).
    static func pgRows(_ d: PostgresDriver) throws -> [String] {
        let tables = try d.query("""
            SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%' ORDER BY 1
            """).rows.compactMap { $0.first ?? nil }
        return try tables.map { t in
            let r = try d.query("SELECT count(*), md5(coalesce(string_agg(x::text, E'\\n' ORDER BY x::text), '')) FROM ONLY \(t) x").rows.first
            return "\(t) \(r?[0] ?? "-") \(r?[1] ?? "-")"
        }
    }

    /// The first `app.a_orders` row that differs, as text (only to explain a failure).
    static func pgRowDiff(_ a: PostgresDriver, _ b: PostgresDriver) -> String {
        let sql = "SELECT id, left(x::text, 400) FROM app.a_orders x ORDER BY id"
        guard let ra = try? a.query(sql).rows, let rb = try? b.query(sql).rows else { return "?" }
        for (x, y) in zip(ra, rb) where x != y { return "\(x.map { $0 ?? "NULL" }) vs \(y.map { $0 ?? "NULL" })" }
        return "none in the first 400 characters"
    }

    /// The definitions, one line each, from the catalogs.
    static func pgDefinitions(_ d: PostgresDriver) throws -> [String] {
        let user = "(SELECT oid FROM pg_namespace WHERE nspname NOT IN ('pg_catalog', 'information_schema') AND nspname NOT LIKE 'pg\\_%')"
        let notExt = { (oid: String) in "NOT EXISTS (SELECT 1 FROM pg_depend e WHERE e.objid = \(oid) AND e.deptype = 'e')" }
        let sql = """
            SELECT line FROM (
              SELECT 'schema ' || nspname AS line FROM pg_namespace WHERE oid IN \(user)
              UNION ALL SELECT 'ext ' || extname FROM pg_extension
              UNION ALL SELECT 'rel ' || c.oid::regclass::text || ' kind=' || c.relkind::text || ' persistence=' || c.relpersistence::text || ' opts=' || coalesce(array_to_string(c.reloptions, ','), '')
                || ' comment=' || coalesce(obj_description(c.oid, 'pg_class'), '')
                FROM pg_class c WHERE c.relnamespace IN \(user) AND c.relkind IN ('r', 'v', 'm', 'S', 'i', 'c') AND \(notExt("c.oid"))
              UNION ALL SELECT 'col ' || c.oid::regclass::text || '.' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod) || ' nn=' || a.attnotnull
                || ' id=' || a.attidentity::text || ' gen=' || a.attgenerated::text || ' def=' || coalesce(pg_get_expr(ad.adbin, ad.adrelid), '')
                || ' coll=' || coalesce(co.collname, '') || ' comment=' || coalesce(col_description(c.oid, a.attnum), '')
                FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
                LEFT JOIN pg_collation co ON co.oid = a.attcollation
                WHERE a.attnum > 0 AND NOT a.attisdropped AND c.relnamespace IN \(user) AND c.relkind IN ('r', 'v', 'm', 'c') AND \(notExt("c.oid"))
              UNION ALL SELECT 'con ' || coalesce(nullif(conrelid, 0)::regclass::text, contypid::regtype::text) || ' ' || conname || ' ' || pg_get_constraintdef(oid)
                FROM pg_constraint WHERE connamespace IN \(user)
              UNION ALL SELECT 'idx ' || indexdef FROM pg_indexes WHERE schemaname IN (SELECT nspname FROM pg_namespace WHERE oid IN \(user))
              UNION ALL SELECT 'view ' || c.oid::regclass::text || ' ' || pg_get_viewdef(c.oid) FROM pg_class c WHERE c.relkind IN ('v', 'm') AND c.relnamespace IN \(user)
              UNION ALL SELECT 'fn ' || pg_get_functiondef(p.oid) FROM pg_proc p WHERE p.pronamespace IN \(user) AND p.prokind IN ('f', 'p', 'w') AND \(notExt("p.oid"))
              UNION ALL SELECT 'trg ' || pg_get_triggerdef(t.oid) || ' enabled=' || t.tgenabled::text FROM pg_trigger t WHERE NOT t.tgisinternal
              UNION ALL SELECT 'seq ' || schemaname || '.' || sequencename || ' ' || data_type || ' ' || start_value || ' ' || min_value || ' ' || max_value
                || ' ' || increment_by || ' ' || cycle || ' ' || cache_size || ' last=' || coalesce(last_value::text, 'null') FROM pg_sequences
              UNION ALL SELECT 'own ' || d.objid::regclass::text || ' ' || d.deptype::text || ' ' || d.refobjid::regclass::text || '.' || a.attname
                FROM pg_depend d JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S' JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
                WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass AND d.deptype IN ('a', 'i')
              UNION ALL SELECT 'enum ' || t.typname || ' ' || string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) FROM pg_enum e JOIN pg_type t ON t.oid = e.enumtypid GROUP BY t.typname
              UNION ALL SELECT 'type ' || t.oid::regtype::text || ' ' || t.typtype::text || ' ' || format_type(t.typbasetype, t.typtypmod) || ' nn=' || t.typnotnull
                || ' def=' || coalesce(t.typdefault, '') FROM pg_type t WHERE t.typnamespace IN \(user) AND t.typtype IN ('d', 'e', 'c') AND \(notExt("t.oid"))
                AND NOT EXISTS (SELECT 1 FROM pg_class r WHERE r.oid = t.typrelid AND r.relkind <> 'c')
            ) x ORDER BY line
            """
        return try d.query(sql).rows.map { $0.first.flatMap { $0 } ?? "" }
    }

    @MainActor
    static func postgres(_ base: ConnectionConfig, tag: String, gzip: Bool, root: URL, _ check: (Bool, String) -> Void,
                         extra: (ConnectionConfig, URL) -> Void) {
        let admin = PostgresDriver(config: base)
        func cleanup() {
            for db in [src, dst] { _ = try? admin.execute("DROP DATABASE IF EXISTS \(db) WITH (FORCE)") }
        }
        var srcConfig = base; srcConfig.database = src
        var dstConfig = base; dstConfig.database = dst
        let file = root.appendingPathComponent(BackupNaming.defaultName(connection: tag, database: src, ext: gzip ? "sql.gz" : "sql"))
        do {
            try admin.connect()
            cleanup()
            defer { cleanup(); admin.close() }
            _ = try admin.execute("CREATE DATABASE \(src)")
            let s = PostgresDriver(config: srcConfig)
            try s.connect()
            defer { s.close() }
            let made = Date()
            _ = try s.execute(pgSetup)
            let rows = try pgRows(s), defs = try pgDefinitions(s)
            check(rows.count == 5 && defs.count > 40, "\(tag): source made in \(Int(Date().timeIntervalSince(made))) s (\(rows.count) tables, \(defs.count) definitions)")

            let started = Date()
            let b = backup(srcConfig, src, gzip: gzip, to: file)
            let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue ?? 0
            check(finished(b) && size > 0 && b?.report.tables == 4 && b?.report.rows ?? 0 > 49_990 && b?.report.views == 3 && b?.report.triggers == 1,
                  "\(tag): backup \(ended(b)) in \(Int(Date().timeIntervalSince(started))) s, \(size) bytes\(gzip ? " gzip" : ""), \(b?.report.tables ?? -1) tables, \(b?.report.rows ?? -1) rows, \(b?.report.views ?? -1) views incl. 1 materialized, \(b?.report.triggers ?? -1) trigger")
            check(BackupFileKind.recognise(BackupSource.peek(file)?.bytes ?? []) == .niuSQL(dialect: "postgres"), "\(tag): the file says it is a Niu PostgreSQL backup")

            // Into a database that doesn't exist yet: CREATE DATABASE, then the file in one transaction.
            let r = restore(dstConfig.with(database: base.database), dst, from: file, create: true, drop: false)
            check(finished(r) && r?.transactional == true && r?.statements ?? 0 > 100, "\(tag): restore into a new \(dst): \(ended(r)), \(r?.statements ?? -1) statements in one transaction")
            let d = PostgresDriver(config: dstConfig)
            try d.connect()
            defer { d.close() }
            let rows2 = try pgRows(d), defs2 = try pgDefinitions(d)
            if rows2 != rows { check(false, "\(tag): first differing order: " + pgRowDiff(s, d)) }
            check(rows2 == rows, "\(tag): every row equal (count and md5 of each table, 5 MB bytea, NaN/±Infinity, arrays, json/jsonb, money, intervals…) — \(firstDifference(rows, rows2))")
            check(defs2 == defs, "\(tag): every definition equal (columns, identity, generated, defaults, constraints, indexes, views, functions, trigger, sequences mid-way and their owners, enum, domain, composite, comments, extension) — \(firstDifference(defs, defs2))")

            // Again, into the copy that now has it all: stops at the first object, rolls back, changes nothing.
            let again = restore(dstConfig, dst, from: file, create: false, drop: false)
            let failed: Bool = { if case .failed? = again?.ending { return true }; return false }()
            check(failed && again?.rolledBack == true && again?.errorLine != nil && (try? pgRows(d)) == rows,
                  "\(tag): into the non-empty copy without “drop first”: \(ended(again)), rolled back, nothing changed")
            // With "drop first": the file's DROP section runs, then everything again.
            let dropped = restore(dstConfig, dst, from: file, create: false, drop: true)
            check(finished(dropped) && (try? pgRows(d)) == rows && (try? pgDefinitions(d)) == defs,
                  "\(tag): with “drop first” the copy is replaced and equal again (\(ended(dropped)))")
            extra(srcConfig, file)
            if let dir = toolsDir {
                d.close()
                _ = try admin.execute("DROP DATABASE IF EXISTS \(dst) WITH (FORCE)")
                toolRoundTrip(tag + " pg_dump", backupTool: .pgDump, restoreTool: .pgRestore, dir: dir, source: srcConfig, into: base,
                              create: true, gzip: false, root: root, check) {
                    let t = PostgresDriver(config: dstConfig)
                    defer { t.close() }
                    guard (try? t.connect()) != nil, let r = try? pgRows(t), let f = try? pgDefinitions(t) else { return (false, "can't read the copy") }
                    return (r == rows && f == defs, "rows: \(firstDifference(rows, r)); definitions: \(firstDifference(defs, f))")
                }
            }
        } catch {
            check(false, "\(tag): \(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: file)
    }

    /// A backup cancelled after some thousand rows: ends as cancelled, leaves neither the file nor the partial file.
    @MainActor
    static func cancelMidway(_ c: ConnectionConfig, root: URL, _ check: (Bool, String) -> Void) {
        let url = root.appendingPathComponent("cancelled-backup.sql")
        let counters = BackupCounters()
        final class Holder { var result: JobResult?; var done = false }
        let h = Holder()
        Task { @MainActor in
            h.result = await BackupJob.backup(BackupRequest(config: c, database: src, engine: .builtIn, tool: nil, gzip: false, target: url), counters: counters)
            h.done = true
        }
        var sawPartial = false
        let end = Date().addingTimeInterval(120)
        while !h.done && Date() < end {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            if !counters.isCancelled && counters.snapshot().rows >= 2000 {
                sawPartial = FileManager.default.fileExists(atPath: MongoTransfer.partialURL(for: url).path)
                counters.cancel()
            }
        }
        let cancelled: Bool = { if case .cancelled? = h.result?.ending { return true }; return false }()
        check(cancelled && sawPartial && !FileManager.default.fileExists(atPath: url.path)
              && !FileManager.default.fileExists(atPath: MongoTransfer.partialURL(for: url).path),
              "backup pg: Cancel half way (after \(counters.snapshot().rows) rows) ends as cancelled and removes the partial file; no backup file is left (\(ended(h.result)))")
    }

    /// The same database backed up through the SSH tunnel: the file equals the direct one but for its `source` line.
    @MainActor
    static func throughSSH(directFile: URL, root: URL, _ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_SSH_TEST"] == "1", let cfg = env["NIU_SSH_TEST_CONFIG"], let alias = env["NIU_SSH_TEST_ALIAS"],
              let url = env["NIU_SSH_TEST_DB_URL"].flatMap(URLComponents.init(string:)), let dbHost = url.host else { return }
        setenv("NIU_SSH_CONFIG", cfg, 1)
        if let kh = env["NIU_SSH_TEST_KNOWN_HOSTS"] { setenv("NIU_SSH_KNOWN_HOSTS", kh, 1) }
        defer { unsetenv("NIU_SSH_CONFIG"); unsetenv("NIU_SSH_KNOWN_HOSTS") }
        var c = ConnectionConfig()
        c.name = "Selftest SSH"; c.kind = .postgres; c.host = dbHost; c.port = url.port ?? 5432
        c.user = url.user ?? ""; c.password = url.password ?? ""; c.database = src
        c.ssh.enabled = true; c.ssh.host = alias
        // A tool would connect to the tunnel's local end.
        let tunnel = SelfTestBackup.wait(60) { () -> (DumpTools.Target?, Int?) in
            guard let s = try? await BackupJob.open(c, database: src) else { return (nil, nil) }
            let t = BackupJob.target(s, database: src), port = s.tunnelLocalPort
            s.close()
            return (t, port)
        }
        let t = tunnel?.0
        check(t != nil && t?.host == "127.0.0.1" && t?.port == tunnel?.1 && t?.port != c.port,
              "backup ssh: an official tool would connect to the tunnel's local port (\(t.map { "\($0.host):\($0.port)" } ?? "no session"))")
        let file = root.appendingPathComponent("through-ssh.sql")
        let b = backup(c, src, gzip: false, to: file)
        func body(_ u: URL) -> [Substring] {
            guard let text = try? String(contentsOf: u, encoding: .utf8) else { return [] }
            return text.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("-- niu:source ") }
        }
        let same = finished(b) && body(file) == body(directFile) && !body(file).isEmpty
        check(same, "backup ssh: through the tunnel (\(ended(b))) the file equals the direct backup line for line, but for its source line")
        try? FileManager.default.removeItem(at: file)
    }


    // MARK: official tools

    /// Where the real tools are, when the self-test may run them (`NIU_BACKUP_TOOLS_DIR`; the test setup points
    /// it at wrappers that run the tools inside the test containers).
    static var toolsDir: String? { ProcessInfo.processInfo.environment["NIU_BACKUP_TOOLS_DIR"].flatMap { $0.isEmpty ? nil : $0 } }

    /// Backup with the official tool, restore with its partner into a fresh `niu_test_restore`, then `compare`.
    @MainActor
    static func toolRoundTrip(_ tag: String, backupTool: DumpTools.Tool, restoreTool: DumpTools.Tool, dir: String, source: ConnectionConfig,
                              into target: ConnectionConfig, create: Bool, gzip: Bool, root: URL, _ check: (Bool, String) -> Void,
                              compare: () -> (Bool, String)) {
        guard let bp = DumpTools.find(backupTool, userFolder: dir, path: ""), let rp = DumpTools.find(restoreTool, userFolder: dir, path: "") else {
            check(false, "\(tag): \(backupTool.rawValue) and \(restoreTool.rawValue) found in the tools folder"); return
        }
        let bf = DumpTools.probe(backupTool, path: bp), rf = DumpTools.probe(restoreTool, path: rp)
        check(bf.major != nil && rf.major != nil, "\(tag): versions read (\(bf.version) / \(rf.version))")
        let ext = BackupSupport.fileExtension(kind: source.kind, engine: .tool, gzip: gzip)
        let file = root.appendingPathComponent(BackupNaming.defaultName(connection: tag, database: src, ext: ext))
        defer { try? FileManager.default.removeItem(at: file) }
        let counters = BackupCounters()
        let b = SelfTestBackup.wait(900) {
            await BackupJob.backup(BackupRequest(config: source, database: src, engine: .tool, tool: bf, gzip: gzip, target: file), counters: counters)
        }
        let kind = BackupFileKind.recognise(BackupSource.peek(file)?.bytes ?? [])
        let lines = counters.snapshot().toolLines
        check(finished(b) && kind != .unknown && !lines.isEmpty,
              "\(tag): \(backupTool.rawValue) \(ended(b)), \(b?.fileBytes ?? 0) bytes (\(kind)), \(lines.count) lines of its output shown")
        let r = SelfTestBackup.wait(900) {
            await BackupJob.restore(RestoreRequest(config: target, database: dst, createDatabase: create, file: file, fileKind: kind, engine: .tool, tool: rf),
                                    counters: BackupCounters())
        }
        let (same, detail) = compare()
        check(finished(r) && same, "\(tag): \(restoreTool.rawValue) \(ended(r)) into \(dst); the copy equals the source — \(detail)\(finished(r) ? "" : " " + (r?.toolLines.suffix(3).joined(separator: " | ") ?? ""))")
    }

    // MARK: MySQL and MariaDB

    private static let digits = "(SELECT 0 d UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9)"

    static func mysqlSetup(maria: Bool) -> [String] {
        var s = [
            #"CREATE TABLE z_customers (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100) NOT NULL, email VARCHAR(200) UNIQUE, mood ENUM('sad','ok','happy','it''s') DEFAULT 'ok', tags SET('a','b','c'), created TIMESTAMP(6) NULL DEFAULT CURRENT_TIMESTAMP(6), note TEXT, CONSTRAINT name_not_blank CHECK (name <> '')) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='customers ''q'' 👋'"#,
            #"CREATE TABLE a_orders (id BIGINT AUTO_INCREMENT PRIMARY KEY, customer INT NOT NULL, total DECIMAL(14,4), ratio DOUBLE, small FLOAT, flag TINYINT(1), bits BIT(10), doc JSON, note TEXT, at DATETIME(6), day DATE, clock TIME(3), yr YEAR, uid BINARY(16), blob_col LONGBLOB, vb VARBINARY(20), latin VARCHAR(20) CHARACTER SET latin1, twice DECIMAL(15,4) AS (total * 2) STORED, KEY customer_at (customer, at), CONSTRAINT fk_customer FOREIGN KEY (customer) REFERENCES z_customers (id) ON DELETE CASCADE) ENGINE=InnoDB"#,
            #"CREATE TABLE m_items (order_id BIGINT NOT NULL, line INT NOT NULL, payload VARCHAR(50), PRIMARY KEY (order_id, line), CONSTRAINT fk_order FOREIGN KEY (order_id) REFERENCES a_orders (id))"#,
            #"CREATE TABLE `Mixed Case; table` (`weird ``col``` TEXT, n INT)"#,
            #"CREATE VIEW v_spend AS SELECT c.name, SUM(o.total) AS spent FROM z_customers c JOIN a_orders o ON o.customer = c.id GROUP BY c.name"#,
            #"CREATE VIEW a_top AS SELECT * FROM v_spend WHERE spent > 0"#,
            #"CREATE FUNCTION f_double(x INT) RETURNS INT DETERMINISTIC RETURN x * 2"#,
            #"CREATE PROCEDURE p_count(OUT n INT) BEGIN SELECT COUNT(*) INTO n FROM a_orders; END"#,
            #"CREATE TRIGGER a_orders_touch BEFORE INSERT ON a_orders FOR EACH ROW BEGIN IF NEW.note IS NULL THEN SET NEW.note = 'touched; ok'; END IF; END"#,
            #"INSERT INTO z_customers (name, email, mood, tags, note) VALUES ('Núria ''la'' \\ 👋', 'n@x.test', 'happy', 'a,c', 'nul\0z\Zcr\r\nq"'), ('line\nbreak', 'b@x.test', 'it''s', '', NULL), ('gone', 'g@x.test', 'sad', NULL, NULL)"#,
            #"DELETE FROM z_customers WHERE name = 'gone'"#,
            #"INSERT INTO a_orders (customer, total, ratio, small, flag, bits, doc, note, at, day, clock, yr, uid, blob_col, vb, latin) VALUES (1, -0.0001, 1e308, 3.14159, 1, b'1010101010', '{"a": [1, 2.50, "x\\"y"], "e": "👋", "n": null}', NULL, '2024-02-29 23:59:59.123456', '1000-01-01', '-838:59:59.000', 2155, UNHEX('00112233445566778899AABBCCDDEEFF'), UNHEX('00FF'), X'', 'àé'), (2, 9999999999.9999, -2.5e-300, NULL, 0, b'0', '[]', '', '9999-12-31 23:59:59.999999', NULL, '00:00:00', 1901, NULL, NULL, NULL, NULL)"#,
            "INSERT INTO a_orders (customer, ratio, small) VALUES (1, -0e0, -0e0)",
            #"INSERT INTO a_orders (customer, blob_col) VALUES (2, REPEAT(UNHEX('00FF7F80275C0A0D1A22'), 524288))"#,
            "INSERT INTO a_orders (customer, total, ratio, flag, note, at, uid) SELECT 1 + n % 2, n * 1.5, n / 7, n % 3 = 0, IF(n % 5 = 0, NULL, CONCAT('row ', n)), TIMESTAMP '2020-01-01 00:00:00' + INTERVAL n MINUTE, UNHEX(MD5(n)) FROM (SELECT a.d + b.d * 10 + c.d * 100 + e.d * 1000 + f.d * 10000 + 1 AS n FROM \(digits) a, \(digits) b, \(digits) c, \(digits) e, \(digits) f) s WHERE n <= 50000 ORDER BY n",
            "DELETE FROM a_orders WHERE id > 49990",
            "INSERT INTO m_items SELECT id, 1, CONCAT('p', id) FROM a_orders WHERE id % 100 = 0",
            #"INSERT INTO `Mixed Case; table` VALUES ('x', 1), (NULL, NULL)"#,
        ]
        if maria {
            s += ["CREATE SEQUENCE s_ticket START WITH 100 INCREMENT BY 5", "SELECT NEXTVAL(s_ticket), NEXTVAL(s_ticket), NEXTVAL(s_ticket)"]
        }
        return s
    }

    /// Every table's rows, ordered, every cell hashed.
    static func mysqlRows(_ d: MySQLDriver) throws -> [String] {
        let order = ["z_customers": "id", "a_orders": "id", "m_items": "order_id, line", "Mixed Case; table": "1, 2"]
        return try order.keys.sorted().map { t in
            var h = SHA256()
            var n = 0
            _ = try d.stream("SELECT * FROM \(d.dialect.quoteIdent(t)) ORDER BY \(order[t]!)", batch: 1000) { rows in
                for r in rows {
                    n += 1
                    for cell in r { h.update(data: Data((cell.map { "v" + $0 } ?? "NULL").utf8)); h.update(data: Data([0])) }
                }
            }
            return "\(t) \(n) " + h.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    /// SHOW CREATE of every object, DEFINER and the database's own name taken out, plus each sequence's state.
    static func mysqlDefinitions(_ d: MySQLDriver, database: String) throws -> [String] {
        func clean(_ s: String) -> String { MySQLDump.withoutDatabase(MySQLDump.withoutDefiner(s), database: database) }
        var out: [String] = []
        let q = { (s: String) in d.dialect.quoteIdent(s) }
        for row in try d.query("SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() ORDER BY 1").rows {
            let name = row[0] ?? "", type = row[1] ?? ""
            if type == "VIEW" {
                out.append("view " + clean(try d.query("SHOW CREATE VIEW \(q(name))").rows.first?[1] ?? ""))
            } else if type == "SEQUENCE" {
                out.append("seq " + (try d.query("SHOW CREATE SEQUENCE \(q(name))").rows.first?[1] ?? ""))
                out.append("seqstate " + (try d.query("SELECT * FROM \(q(name))").rows.first?.map { $0 ?? "NULL" }.joined(separator: ",") ?? ""))
            } else {
                out.append("table " + (try d.query("SHOW CREATE TABLE \(q(name))").rows.first?[1] ?? ""))
            }
        }
        for row in try d.query("SELECT ROUTINE_NAME, ROUTINE_TYPE FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE() ORDER BY 1").rows {
            let r = try d.query("SHOW CREATE \(row[1] ?? "") \(q(row[0] ?? ""))").rows.first
            out.append("routine \(r?[1] ?? "") " + clean(r?[2] ?? ""))
        }
        for row in try d.query("SELECT TRIGGER_NAME FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = DATABASE() ORDER BY 1").rows {
            let r = try d.query("SHOW CREATE TRIGGER \(q(row[0] ?? ""))").rows.first
            out.append("trigger \(r?[1] ?? "") " + clean(r?[2] ?? ""))
        }
        return out
    }

    @MainActor
    static func mysql(_ base: ConnectionConfig, tag: String, gzip: Bool, root: URL, _ check: (Bool, String) -> Void) {
        let admin = MySQLDriver(config: base)
        func cleanup() { for db in [src, dst] { _ = try? admin.execute("DROP DATABASE IF EXISTS \(db)") } }
        var srcConfig = base; srcConfig.database = src
        var dstConfig = base; dstConfig.database = dst
        let file = root.appendingPathComponent(BackupNaming.defaultName(connection: tag, database: src, ext: gzip ? "sql.gz" : "sql"))
        do {
            try admin.connect()
            cleanup()
            defer { cleanup(); admin.close() }
            _ = try admin.execute("CREATE DATABASE \(src) CHARACTER SET utf8mb4")
            let s = MySQLDriver(config: srcConfig)
            try s.connect()
            defer { s.close() }
            let made = Date()
            for stmt in mysqlSetup(maria: base.kind == .mariadb) { _ = try s.execute(stmt) }
            let rows = try mysqlRows(s), defs = try mysqlDefinitions(s, database: src)
            check(rows.count == 4 && defs.count >= 9, "\(tag): source made in \(Int(Date().timeIntervalSince(made))) s (\(rows.count) tables, \(defs.count) definitions)")
            let started = Date()
            let b = backup(srcConfig, src, gzip: gzip, to: file)
            let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue ?? 0
            check(finished(b) && size > 0 && b?.report.tables == 4 && b?.report.views == 2 && b?.report.functions == 2 && b?.report.triggers == 1,
                  "\(tag): backup \(ended(b)) in \(Int(Date().timeIntervalSince(started))) s, \(size) bytes\(gzip ? " gzip" : ""), \(b?.report.tables ?? -1) tables, \(b?.report.rows ?? -1) rows, \(b?.report.views ?? -1) views, \(b?.report.functions ?? -1) routines, \(b?.report.triggers ?? -1) trigger")
            let r = restore(dstConfig.with(database: base.database), dst, from: file, create: true, drop: false)
            check(finished(r) && r?.transactional == false, "\(tag): restore into a new \(dst): \(ended(r)), \(r?.statements ?? -1) statements (not one transaction: DDL commits)")
            let d = MySQLDriver(config: dstConfig)
            try d.connect()
            defer { d.close() }
            let rows2 = try mysqlRows(d), defs2 = try mysqlDefinitions(d, database: dst)
            check(rows2 == rows, "\(tag): every row equal (hash of every cell: 5 MB blob, BIT, JSON, \\0 \\Z \\r\\n, latin1, emoji, DOUBLE extremes, TIME, YEAR) — \(firstDifference(rows, rows2))")
            check(defs2 == defs, "\(tag): every SHOW CREATE equal (tables with AUTO_INCREMENT mid-way, generated column, CHECK, FKs, views, function, procedure, trigger\(base.kind == .mariadb ? ", sequence and its state" : "")) — \(firstDifference(defs, defs2))")
            let again = restore(dstConfig, dst, from: file, create: false, drop: false)
            let failed: Bool = { if case .failed? = again?.ending { return true }; return false }()
            check(failed && again?.errorLine != nil && (try? mysqlRows(d)) == rows,
                  "\(tag): into the non-empty copy without “drop first”: stops at the first CREATE (\(ended(again))), the data untouched")
            let dropped = restore(dstConfig, dst, from: file, create: false, drop: true)
            check(finished(dropped) && (try? mysqlRows(d)) == rows && (try? mysqlDefinitions(d, database: dst)) == defs,
                  "\(tag): with “drop first” the copy is replaced and equal again (\(ended(dropped)))")
            if let dir = toolsDir {
                d.close()
                _ = try admin.execute("DROP DATABASE IF EXISTS \(dst)")
                let maria = base.kind == .mariadb
                // mysqldump writes a DOUBLE/FLOAT negative zero as a bare -0, which loads as 0 (its own limit, seen here):
                // the source row gets a plain 0 for this comparison, which is about Niu's command lines.
                var expected = rows
                if !maria {
                    _ = try s.execute("UPDATE a_orders SET ratio = 0, small = 0 WHERE ratio = 0 AND small = 0")
                    expected = try mysqlRows(s)
                }
                toolRoundTrip(tag + (maria ? " mariadb-dump" : " mysqldump"), backupTool: maria ? .mariadbDump : .mysqldump,
                              restoreTool: maria ? .mariadb : .mysql, dir: dir, source: srcConfig, into: base, create: true, gzip: true, root: root, check) {
                    let t = MySQLDriver(config: dstConfig)
                    defer { t.close() }
                    guard (try? t.connect()) != nil, let r = try? mysqlRows(t), let f = try? mysqlDefinitions(t, database: dst) else { return (false, "can't read the copy") }
                    return (r == expected && f == defs, "rows: \(firstDifference(expected, r)); definitions: \(firstDifference(defs, f))")
                }
            }
        } catch {
            check(false, "\(tag): \(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: file)
    }

    // MARK: MongoDB

    @MainActor
    static func mongo(_ uri: String, root: URL, _ check: (Bool, String) -> Void) {
        let tag = "backup mongo"
        var c = ConnectionConfig()
        c.name = "Selftest Mongo"; c.kind = .mongo
        c.options["mongo.uri"] = uri
        let d = MongoDriver(config: c)
        let file = root.appendingPathComponent(BackupNaming.defaultName(connection: tag, database: src, ext: "mongo.ndjson.gz"))
        func cleanup() { for db in [src, dst] { try? d.dropDatabase(db) } }
        do {
            try d.connect()
            cleanup()
            defer { cleanup(); d.close() }
            try make(d)
            let before = try mongoState(d, src)
            check(before.count >= 6, "\(tag): source made (\(before.count) collections and views)")
            let b = backup(c, src, gzip: true, to: file)
            check(finished(b) && b?.report.collections == 4 && b?.report.views == 1 && b?.report.documents == 50_000 + 13 + 10 + 3,
                  "\(tag): backup \(ended(b)), \(b?.report.collections ?? -1) collections, \(b?.report.views ?? -1) view, \(b?.report.documents ?? -1) documents, \(b?.report.indexes ?? -1) indexes")
            check(BackupFileKind.recognise(BackupSource.peek(file)?.bytes ?? []) == .niuMongo, "\(tag): the file says it is a Niu MongoDB backup")
            let r = restore(c, dst, from: file, create: false, drop: false)
            let after = try mongoState(d, dst)
            check(finished(r) && after == before, "\(tag): restored into \(dst) (\(ended(r))): every document byte for byte (BSON types incl. Int32/Int64/Double/-0.0/NaN/Decimal128/dates/binary/regex/timestamp/MinKey), options (validator, capped, collation), indexes (unique partial, TTL, text, compound), the view — \(firstDifference(before.map { String($0.prefix(200)) }, after.map { String($0.prefix(200)) }))")
            let again = restore(c, dst, from: file, create: false, drop: false)
            // The message is in the app's language: compare with the pieces of the sentence, not English words.
            let pieces = L("The collection %@ already exists in %@ (tick “Drop them first” to replace it).").components(separatedBy: "%@")
            let failed: Bool = {
                if case .failed(let m)? = again?.ending { return pieces.allSatisfy { m.contains($0) } && m.contains(dst) }
                return false
            }()
            check(failed && (try? mongoState(d, dst)) == before, "\(tag): into the non-empty copy without “drop first”: refused, nothing changed (\(ended(again)))")
            let dropped = restore(c, dst, from: file, create: false, drop: true)
            check(finished(dropped) && (try? mongoState(d, dst)) == before, "\(tag): with “drop first” the copy is replaced and equal again (\(ended(dropped)))")
            if let dir = toolsDir {
                try d.dropDatabase(dst)
                toolRoundTrip(tag + " mongodump", backupTool: .mongodump, restoreTool: .mongorestore, dir: dir, source: c, into: c, create: false,
                              gzip: true, root: root, check) {
                    guard let after = try? mongoState(d, dst) else { return (false, "can't read the copy") }
                    return (after == before, firstDifference(before.map { String($0.prefix(200)) }, after.map { String($0.prefix(200)) }))
                }
            }
        } catch {
            check(false, "\(tag): \(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: file)
    }

    private static func make(_ d: MongoDriver) throws {
        _ = try d.runCommand(BSONDocument([("create", .string("z_people")),
                                           ("validator", .document(BSONDocument([("name", .document(BSONDocument([("$exists", .bool(true))])))]))),
                                           ("validationLevel", .string("moderate"))]), db: src)
        _ = try d.runCommand(BSONDocument([("create", .string("a_capped")), ("capped", .bool(true)), ("size", .int64(1 << 20)), ("max", .int32(1000))]), db: src)
        _ = try d.runCommand(BSONDocument([("create", .string("c_collated")),
                                           ("collation", .document(BSONDocument([("locale", .string("es")), ("strength", .int32(2))])))]), db: src)
        func oid(_ n: UInt8) -> BSON { .objectId(ObjectId(raw: [0x65, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, n])) }
        var people: [BSONDocument] = [
            BSONDocument([("_id", oid(1)), ("name", .string("Núria 'la' \"q\" \\ 👋")), ("email", .string("n@x.test")),
                          ("i32", .int32(-7)), ("i64", .int64(1 << 40)), ("one64", .int64(1)), ("dbl", .double(1.0)), ("negzero", .double(-0.0)),
                          ("nan", .double(.nan)), ("inf", .double(.infinity)), ("ninf", .double(-.infinity)), ("tiny", .double(5e-324)),
                          ("dec", .decimal128([0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x3c, 0x30])),
                          ("when", .datetime(1_709_251_199_123)), ("old", .datetime(-62_135_596_800_000)), ("far", .datetime(253_402_300_800_000)),
                          ("bin", .binary(0, Data([0, 1, 2, 255]))), ("uuid", .binary(4, Data((0..<16).map { UInt8($0) }))),
                          ("re", .regex("^a.*b$", "imsx")), ("ts", .timestamp(1_700_000_000, 7)), ("min", .minKey), ("max", .maxKey),
                          ("nested", .document(BSONDocument([("arr", .array([.int32(1), .string("two"), .null, .array([]), .document(BSONDocument())]))]))),
                          ("null", .null), ("t", .bool(true)), ("js", .javascript("function () { return 1; }")),
                          ("line", .string("a\nb\r\nc\u{2028}d\u{0}e"))]),
            BSONDocument([("_id", .int32(2)), ("name", .string("second")), ("email", .string("s@x.test"))]),
            BSONDocument([("_id", .string("three")), ("name", .string("third"))]),
        ]
        for i in 0..<10 { people.append(BSONDocument([("_id", .int64(Int64(100 + i))), ("name", .string("p\(i)")), ("email", .string("p\(i)@x.test"))])) }
        _ = try d.insert(db: src, coll: "z_people", docs: people)
        _ = try d.insert(db: src, coll: "a_capped", docs: (0..<10).map { BSONDocument([("_id", .int32(Int32($0))), ("n", .int32(Int32($0)))]) })
        _ = try d.insert(db: src, coll: "c_collated", docs: ["Ábaco", "abaco", "Zeta"].enumerated().map { BSONDocument([("_id", .int32(Int32($0.offset))), ("w", .string($0.element))]) })
        var big = Data(count: 5 * 1024 * 1024)
        big.withUnsafeMutableBytes { p in for i in 0..<p.count { p[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 13) } }
        var events: [BSONDocument] = [BSONDocument([("_id", .int32(0)), ("kind", .string("big")), ("at", .datetime(1_600_000_000_000)), ("blob", .binary(0, big))])]
        _ = try d.insert(db: src, coll: "events", docs: events)
        events = []
        for i in 1..<50_000 {
            events.append(BSONDocument([("_id", .int32(Int32(i))), ("kind", .string(i % 3 == 0 ? "a" : "b")), ("at", .datetime(1_600_000_000_000 + Int64(i) * 60_000)),
                                        ("n", i % 2 == 0 ? .int64(Int64(i)) : .double(Double(i) / 7)), ("tags", .array([.string("t\(i % 10)")]))]))
            if events.count == 5000 { _ = try d.insertMany(db: src, coll: "events", docs: events); events = [] }
        }
        if !events.isEmpty { _ = try d.insertMany(db: src, coll: "events", docs: events) }
        try d.createIndex(db: src, coll: "z_people", keys: BSONDocument([("email", .int32(1))]),
                          options: BSONDocument([("name", .string("email_unique")), ("unique", .bool(true)),
                                                 ("partialFilterExpression", .document(BSONDocument([("email", .document(BSONDocument([("$exists", .bool(true))])))])))]))
        try d.createIndex(db: src, coll: "z_people", keys: BSONDocument([("name", .string("text"))]),
                          options: BSONDocument([("name", .string("name_text")), ("default_language", .string("spanish"))]))
        try d.createIndex(db: src, coll: "events", keys: BSONDocument([("at", .int32(-1)), ("kind", .int32(1))]), options: BSONDocument([("name", .string("at_kind"))]))
        try d.createIndex(db: src, coll: "events", keys: BSONDocument([("at", .int32(1))]),
                          options: BSONDocument([("name", .string("ttl")), ("expireAfterSeconds", .int32(1_000_000_000))]))
        _ = try d.runCommand(BSONDocument([("create", .string("v_recent")), ("viewOn", .string("events")),
                                           ("pipeline", .array([.document(BSONDocument([("$match", .document(BSONDocument([("kind", .string("a"))])))]))]))]), db: src)
    }

    /// Each collection's options and indexes, and the hash of its documents in `_id` order (their BSON bytes).
    private static func mongoState(_ d: MongoDriver, _ db: String) throws -> [String] {
        var out: [String] = []
        for info in try d.collectionInfos(db: db).sorted(by: { ($0["name"]?.stringValue ?? "") < ($1["name"]?.stringValue ?? "") }) {
            let name = info["name"]?.stringValue ?? ""
            if name.hasPrefix("system.") { continue }
            let type = info["type"]?.stringValue ?? ""
            out.append("coll \(name) \(type) " + MongoEJSON.compact(info["options"] ?? .null))
            guard type != "view" else { continue }
            for i in try d.indexes(db: db, coll: name).map(MongoBackup.cleanIndex).sorted(by: { ($0["name"]?.stringValue ?? "") < ($1["name"]?.stringValue ?? "") }) {
                out.append("index \(name) " + MongoEJSON.compact(i))
            }
            var h = SHA256()
            var n = 0
            var batch = try d.openFind(db: db, coll: name, filter: BSONDocument(), projection: nil, sort: BSONDocument([("_id", .int32(1))]), batchSize: 2000)
            while true {
                for doc in batch.docs { h.update(data: Data(doc.encode())); n += 1 }
                guard let cur = batch.cursor else { break }
                batch = try d.getMore(cur, batchSize: 2000)
            }
            out.append("docs \(name) \(n) " + h.finalize().map { String(format: "%02x", $0) }.joined())
        }
        return out
    }
}

private extension ConnectionConfig {
    func with(database: String) -> ConnectionConfig { var c = self; c.database = database; return c }
}
