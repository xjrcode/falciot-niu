import Foundation
import Yams
import NiuSQLiteShim

/// The security fixes: certificate checks and what the official tools are told, passwords bound to where they were
/// saved for, psql commands in a file, the MongoDB reader's depth, PostgreSQL literals, read-only functions, formulas
/// in CSV exports and the SQLite driver's hardening. All data is invented.
enum SelfTestSecurity {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let dir = root.appendingPathComponent("security", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        tlsSetting(check)
        toolFlags(dir, check)
        bindings(dir, check)
        psql(dir, check)
        mongoDepth(check)
        literals(check)
        readOnly(check)
        formulas(dir, check)
        mcpHead(check)
        sqlite(dir, check)
        livePostgresLiteral(check)
        livePsqlRestore(dir, check)
    }

    /// With `NIU_MCP_TEST=1`, `NIU_MCP_PG_URL` and `NIU_BACKUP_TOOLS_DIR`: restores with the real psql.
    @MainActor
    private static func livePsqlRestore(_ dir: URL, _ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_MCP_TEST"] == "1", let text = env["NIU_MCP_PG_URL"], let tools = SelfTestBackupLive.toolsDir,
              let c = SelfTestBackupLive.config(.postgres, text) else { return }
        guard let path = DumpTools.find(.psql, userFolder: tools, path: "") else { check(false, "psql live: psql found"); return }
        let psql = DumpTools.probe(.psql, path: path)
        let d = PostgresDriver(config: c)
        // Only the two tables this test makes.
        let cleanup = "DROP TABLE IF EXISTS niu_sec_psql_ok, niu_sec_psql_bad"
        defer { _ = try? d.execute(cleanup); d.close() }
        do { try d.connect(); _ = try d.execute(cleanup) } catch { check(false, "psql live: \(error)"); return }
        func exists(_ t: String) -> Bool { ((try? d.query("SELECT to_regclass('\(t)') IS NOT NULL"))?.rows.first?.first ?? nil) == "t" }
        func run(_ file: URL, allow: Bool = false) -> JobResult? {
            SelfTestBackup.wait(120) {
                await BackupJob.restore(RestoreRequest(config: c, database: c.database, file: file, fileKind: .foreignSQL, engine: .tool,
                                                       tool: psql, allowClientCommands: allow), counters: BackupCounters())
            }
        }
        func finished(_ r: JobResult?) -> Bool { if case .finished? = r?.ending { return true }; return false }

        let clean = dir.appendingPathComponent("clean.sql")
        try? "\\restrict Zk81\nCREATE TABLE niu_sec_psql_ok (id int);\nCOPY niu_sec_psql_ok (id) FROM stdin;\n1\n2\n\\.\n\\unrestrict Zk81\n"
            .write(to: clean, atomically: true, encoding: .utf8)
        let r1 = run(clean)
        let rows = (try? d.query("SELECT count(*) FROM niu_sec_psql_ok"))?.rows.first?.first ?? nil
        check(DumpTools.psqlRestricts(psql) && finished(r1) && r1?.clientCommands.isEmpty == true && rows == "2",
              "psql live: a pg_dump-style file (its own \\restrict lines, COPY data) restores through the restricted run (\(psql.version), rows \(rows ?? "-"))")

        let bad = dir.appendingPathComponent("bad.sql")
        try? "CREATE TABLE niu_sec_psql_bad (id int);\n\\o /dev/null\n".write(to: bad, atomically: true, encoding: .utf8)
        let r2 = run(bad)
        check(r2?.clientCommands == [PsqlScan.Finding(line: 2, command: "\\o")] && !exists("niu_sec_psql_bad"),
              "psql live: a file with \\o is stopped before anything runs (\(r2?.clientCommands ?? []))")
        let r3 = run(bad, allow: true)
        check(finished(r3) && exists("niu_sec_psql_bad"), "psql live: run as it is when the person chooses to")

        // The lock itself: restricted psql refuses even a harmless command.
        let echo = dir.appendingPathComponent("echo.sql")
        try? "SELECT 1;\n\\echo restricted-probe\n".write(to: echo, atomically: true, encoding: .utf8)
        let t = DumpTools.Target(kind: .postgres, host: c.host, port: c.port, user: c.user, password: c.password, database: c.database, tls: false)
        if var inv = try? DumpTools.restore(psql, t, dropExisting: false, sourceDatabase: nil, tempBase: dir) {
            inv.inputFilter = DumpTools.restrictedInput(dropping: [])
            let out = try? ToolRunner.run(inv, output: nil, input: echo, counters: BackupCounters())
            DumpTools.cleanUp(inv)
            check(out.map { $0.status != 0 && $0.lastLines.joined(separator: " ").contains("restricted") } == true,
                  "psql live: under Niu's \\restrict psql refuses \\echo (\(out?.lastLines.last ?? "no output"))")
        } else { check(false, "psql live: restore invocation") }
    }

    // MARK: F1 - certificates

    private static func tlsSetting(_ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.name = "TLS check"; c.kind = .postgres; c.host = "db.example.test"; c.port = 5432; c.useTLS = true
        func decoded(_ text: String) -> ConnectionConfig? { (try? YAMLDecoder().decode(ConnectionFile.self, from: text))?.config }
        let off = ConnectionFile.yaml(c)
        check(!off.contains("tlsInsecure") && decoded(off)?.tlsSkipVerify == false && decoded(off)?.useTLS == true,
              "tls: the setting is off by default and not written while off (a file without it reads as off)")
        c.tlsSkipVerify = true
        let on = ConnectionFile.yaml(c)
        check(on.contains("tlsInsecure: true") && decoded(on)?.tlsSkipVerify == true, "tls: \"Don't check the certificate\" is saved with the connection")
        var m = ConnectionConfig()
        m.name = "Mongo TLS"; m.kind = .mongo; m.host = "m.example.test"; m.useTLS = true; m.options["mongo.tlsInsecure"] = "true"
        let legacy = decoded(ConnectionFile.yaml(m))
        check(legacy?.tlsSkipVerify == true && legacy?.options["mongo.tlsInsecure"] == nil,
              "tls: MongoDB's former option is read as the connection's setting")
        m.options["mongo.tlsInsecure"] = "false"
        check(decoded(ConnectionFile.yaml(m))?.tlsSkipVerify == false, "tls: MongoDB's former option off stays off")

        // The name checked, also through a tunnel, and nothing about it saved.
        var d = ConnectionConfig()
        d.host = "db.example.test"
        check(d.tlsServerName == "db.example.test" && d.tlsTrust != nil, "tls: checks on by default, against the host typed")
        d.host = "127.0.0.1"; d.tlsHost = "db.example.test"
        check(d.tlsServerName == "db.example.test" && !ConnectionFile.yaml(d).contains("db.example.test"),
              "tls: through a tunnel the certificate is checked against the real host (not saved)")
        d.tlsSkipVerify = true
        check(d.tlsTrust == nil, "tls: \"Don't check the certificate\" accepts any certificate")
        let e = TLSHandshakeError(host: "db.example.test", reason: .certificate(.issuer)).description
        check(e.contains(TLSHandshakeError.insecureHint) && TLSHandshakeError.insecureHint.contains(L("Don't check the certificate (insecure)")),
              "tls: a refused certificate says it could not be verified and names the option (\(e))")
        let proto = TLSHandshakeError(host: "h", reason: .proto("-9836")).description
        check(!proto.contains(TLSHandshakeError.insecureHint), "tls: a protocol failure does not suggest the option")
        check(!MySQLDriver.clearPasswordRefused.isEmpty, "tls: mysql_clear_password without TLS has its own refusal")
    }

    private static func toolFlags(_ dir: URL, _ check: (Bool, String) -> Void) {
        let psql = DumpTools.Found(tool: .psql, path: "/x/psql", version: "psql (PostgreSQL) 18.1", major: 18, mariaDB: false)
        let psql15 = DumpTools.Found(tool: .psql, path: "/x/psql", version: "psql (PostgreSQL) 15.2", major: 15, mariaDB: false)
        var t = DumpTools.Target(kind: .postgres, host: "db.example.test", port: 5432, user: "app", password: "", database: "d", tls: true)
        t.tlsHost = "db.example.test"
        func env(_ t: DumpTools.Target, _ f: DumpTools.Found = psql) -> [String: String] {
            var inv = DumpTools.Invocation(executable: "/x/psql", arguments: [])
            DumpTools.pgEnvironment(&inv, t, f)
            return inv.environment
        }
        var e = env(t)
        check(e["PGSSLMODE"] == "verify-full" && e["PGSSLROOTCERT"] == "system" && e["PGHOSTADDR"] == nil && DumpTools.pgHost(t) == "db.example.test",
              "tools pg: TLS checks chain and name against the system's roots (verify-full, sslrootcert=system)")
        check(env(t, psql15)["PGSSLMODE"] == "verify-full" && env(t, psql15)["PGSSLROOTCERT"] == nil,
              "tools pg: libpq before 16 checks with its own root file")
        var tunnel = t
        tunnel.host = "127.0.0.1"; tunnel.port = 40001; tunnel.tunnelled = true
        e = env(tunnel)
        check(DumpTools.pgHost(tunnel) == "db.example.test" && e["PGHOSTADDR"] == "127.0.0.1",
              "tools pg: through a tunnel, the real name is checked while the tool connects to the tunnel")
        t.tlsInsecure = true
        e = env(t)
        check(e["PGSSLMODE"] == "require" && e["PGSSLROOTCERT"] == nil, "tools pg: \"Don't check\" → sslmode=require")
        t.tls = false
        check(env(t)["PGSSLMODE"] == "prefer", "tools pg: without TLS → sslmode=prefer (as before)")

        let mysql = DumpTools.Found(tool: .mysql, path: "/x/mysql", version: "mysql  Ver 8.4.3", major: 8, mariaDB: false)
        let maria = DumpTools.Found(tool: .mariadb, path: "/x/mariadb", version: "mariadb from 11.8.2-MariaDB", major: 11, mariaDB: true)
        var m = DumpTools.Target(kind: .mysql, host: "db.example.test", port: 3306, user: "app", password: "", database: "d", tls: true)
        let ca = "/etc/ssl/cert.pem"
        check(DumpTools.tlsArguments(mysql, m, caBundle: ca) == ["--ssl-mode=VERIFY_IDENTITY", "--ssl-ca=\(ca)"]
              && DumpTools.tlsArguments(maria, m, caBundle: ca) == ["--ssl", "--ssl-verify-server-cert", "--ssl-ca=\(ca)"],
              "tools mysql/mariadb: TLS checks the certificate against the system's CA bundle")
        m.tunnelled = true
        check(DumpTools.tlsArguments(mysql, m, caBundle: ca) == ["--ssl-mode=VERIFY_CA", "--ssl-ca=\(ca)"],
              "tools mysql: through a tunnel the chain is checked (the name would be 127.0.0.1)")
        m.tlsInsecure = true
        check(DumpTools.tlsArguments(mysql, m, caBundle: ca) == ["--ssl-mode=REQUIRED"]
              && DumpTools.tlsArguments(maria, m, caBundle: ca) == ["--ssl", "--skip-ssl-verify-server-cert"],
              "tools mysql/mariadb: \"Don't check\" → TLS without checks")
        m.tls = false
        check(DumpTools.tlsArguments(mysql, m, caBundle: ca) == ["--ssl-mode=PREFERRED"] && DumpTools.tlsArguments(maria, m, caBundle: ca) == ["--skip-ssl"],
              "tools mysql/mariadb: without TLS as before")
        m.tls = true; m.tlsInsecure = false; m.tunnelled = false
        if let inv = try? DumpTools.restore(mysql, m, dropExisting: false, sourceDatabase: nil, tempBase: dir) {
            check(inv.arguments.contains("--binary-mode") && inv.arguments.contains("--local-infile=0"),
                  "tools mysql: restores keep client commands off and LOAD DATA LOCAL off")
            DumpTools.cleanUp(inv)
        } else { check(false, "tools mysql: restore invocation") }

        let dump = DumpTools.Found(tool: .mongodump, path: "/x/mongodump", version: "mongodump version: 100.10.0", major: 100, mariaDB: false)
        var g = DumpTools.Target(kind: .mongo, host: "m.example.test", port: 27017, user: "", password: "", database: "d", tls: true)
        func args(_ t: DumpTools.Target) -> [String] { (try? DumpTools.backup(dump, t, tempBase: dir))?.arguments ?? [] }
        check(args(g).contains("--ssl") && !args(g).contains("--tlsInsecure"), "tools mongo: TLS checks the certificate (no --tlsInsecure)")
        g.caFile = "/x/ca.pem"
        check(args(g).contains("--sslCAFile=/x/ca.pem"), "tools mongo: the connection's CA file is passed on")
        g.tlsInsecure = true
        check(args(g).contains("--tlsInsecure"), "tools mongo: --tlsInsecure only when the option is on")

        // psql's own restriction: which versions have it.
        func restricts(_ v: String, _ major: Int) -> Bool {
            DumpTools.psqlRestricts(DumpTools.Found(tool: .psql, path: "", version: v, major: major, mariaDB: false))
        }
        check(restricts("psql (PostgreSQL) 18.0", 18) && restricts("psql (PostgreSQL) 17.6 (Homebrew)", 17) && !restricts("psql (PostgreSQL) 17.5", 17)
              && restricts("psql (PostgreSQL) 16.10", 16) && !restricts("psql (PostgreSQL) 16.9", 16) && restricts("psql (PostgreSQL) 13.22", 13)
              && !restricts("psql (PostgreSQL) 12.22", 12)
              && !DumpTools.psqlRestricts(DumpTools.Found(tool: .mysql, path: "", version: "mysql Ver 8.4", major: 8, mariaDB: false)),
              "tools psql: \\restrict known from 17.6, 16.10, 15.14, 14.19, 13.22")
        var f = DumpTools.restrictedInput(dropping: [1, 4], key: "K1")
        let out = f.pass(Data("\\restrict abc\nSELECT 1;\n".utf8)) + f.pass(Data("SELECT 2;\n\\unrestrict abc\nSELECT 3;".utf8))
        check(String(decoding: out, as: UTF8.self) == "\\restrict niuK1 \\\\ \nSELECT 1;\nSELECT 2;\n\nSELECT 3;",
              "tools psql: a restricted run puts Niu's \\restrict first and leaves the file's own out, lines kept")
    }

    // MARK: F2 - passwords bound to their server

    @MainActor
    private static func bindings(_ dir: URL, _ check: (Bool, String) -> Void) {
        let savedProfile = Paths.profile, savedSeparate = SecretStore.separate
        defer {
            Paths.profile = savedProfile
            SecretStore.separate = savedSeparate
            if let k = try? SecretKey.load() { try? SecretStore.use(key: k) } else { SecretStore.forget() }
        }
        for team in [true, false] {
            let mode = team ? "team" : "personal"
            let profile = dir.appendingPathComponent("bind-\(mode)", isDirectory: true)
            try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            Paths.profile = profile
            SecretStore.forget()
            try? SecretKey.save("bindings-test-key-\(mode)-CCCCC-33333")
            let store = ConnectionStore()
            store.setSeparateSecrets(team)
            var c = ConnectionConfig()
            c.name = "Bound pg"; c.kind = .postgres; c.host = "db1.example.test"; c.port = 5432; c.user = "app"; c.password = "bound-pw-1"
            var s = ConnectionConfig()
            s.name = "Bound tunnel"; s.kind = .mysql; s.host = "10.0.0.5"; s.port = 3306; s.user = "app"; s.password = "bound-pw-2"
            s.ssh.enabled = true; s.ssh.host = "bastion.example.test"; s.ssh.port = 22; s.ssh.user = "ops"; s.ssh.password = "ssh-pw-2"
            store.upsert(c); store.upsert(s)
            let folder = store.folder
            func load() -> ConnectionStore { ConnectionStore() }
            func file(_ name: String) -> URL? {
                (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
                    .first { ($0.pathExtension == "yaml") && ((try? String(contentsOf: $0, encoding: .utf8))?.contains("name: \(name)") ?? false) }
            }
            func edit(_ name: String, _ from: String, _ to: String) {
                guard let u = file(name), let t = try? String(contentsOf: u, encoding: .utf8) else { return }
                try? t.replacingOccurrences(of: from, with: to).write(to: u, atomically: true, encoding: .utf8)
            }
            func pw(_ st: ConnectionStore, _ id: UUID) -> ConnectionConfig? { st.connections.first { $0.id == id } }

            check(pw(load(), c.id)?.password == "bound-pw-1" && pw(load(), s.id)?.ssh.password == "ssh-pw-2",
                  "bind \(mode): an unchanged connection gets its saved passwords")
            // Someone else changes the server in the shared file.
            edit("Bound pg", "db1.example.test", "evil.example.test")
            var st = load()
            let reason = st.withheldReason(c.id) ?? ""
            check(pw(st, c.id)?.password == "" && reason.contains("db1.example.test"),
                  "bind \(mode): a changed host gets no saved password, and the sheet says why (\(reason))")
            // Saving something else keeps the held-back password, bound as it was.
            if var x = pw(st, c.id) { x.tag = .testing; st.upsert(x) }
            edit("Bound pg", "evil.example.test", "db1.example.test")
            check(pw(load(), c.id)?.password == "bound-pw-1", "bind \(mode): a held-back password is kept until replaced (no silent loss)")
            // Port, user and TLS count too.
            edit("Bound pg", "user: app", "user: postgres")
            check(pw(load(), c.id)?.password == "", "bind \(mode): a changed user gets no saved password")
            edit("Bound pg", "user: postgres", "user: app")
            edit("Bound pg", "port: 5432", "port: 6543")
            check(pw(load(), c.id)?.password == "", "bind \(mode): a changed port gets no saved password")
            edit("Bound pg", "port: 6543", "port: 5432")
            // A new password typed for the new server is bound to it.
            edit("Bound pg", "db1.example.test", "db2.example.test")
            st = load()
            if var x = pw(st, c.id) { x.password = "bound-pw-new"; st.upsert(x) }
            check(pw(load(), c.id)?.password == "bound-pw-new" && load().withheldReason(c.id) == nil,
                  "bind \(mode): a password typed again is saved for the connection as it is now")
            // SSH: another jump server gets neither password.
            edit("Bound tunnel", "bastion.example.test", "evil-bastion.example.test")
            st = load()
            check(pw(st, s.id)?.ssh.password == "" && pw(st, s.id)?.password == "",
                  "bind \(mode): another SSH server gets neither the SSH password nor the database password")
            edit("Bound tunnel", "evil-bastion.example.test", "bastion.example.test")
            check(pw(load(), s.id)?.ssh.password == "ssh-pw-2" && pw(load(), s.id)?.password == "bound-pw-2",
                  "bind \(mode): back to its server, both passwords are used again")
            if !team {
                // Personal mode on another Mac (same key, a synced folder without `.secrets`): the file carries the record.
                try? FileManager.default.removeItem(at: SecretStore.folder(in: folder))
                check(pw(load(), c.id)?.password == "bound-pw-new", "bind personal: the record travels in the file (no .secrets)")
                edit("Bound pg", "db2.example.test", "evil.example.test")
                check(pw(load(), c.id)?.password == "", "bind personal: without .secrets a changed host still gets no password")
                edit("Bound pg", "evil.example.test", "db2.example.test")
                // A record copied from another connection's file does not fit this file's sealed password.
                func line(_ name: String) -> String? {
                    file(name).flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
                        .split(separator: "\n").first { $0.hasPrefix("secretsBound:") }.map(String.init)
                }
                if let mine = line("Bound pg"), let theirs = line("Bound tunnel") {
                    edit("Bound pg", mine, theirs)
                    check(pw(load(), c.id)?.password == "", "bind personal: another connection's record does not fit")
                    edit("Bound pg", theirs, mine)
                    check(pw(load(), c.id)?.password == "bound-pw-new", "bind personal: its own record fits again")
                } else { check(false, "bind personal: the files carry secretsBound") }
            }
        }

        // Passwords saved before bindings existed: taken once, on this version's first load of the folder.
        let profile = dir.appendingPathComponent("bind-legacy", isDirectory: true)
        try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        Paths.profile = profile
        SecretStore.forget()
        try? SecretKey.save("bindings-test-key-legacy-DDDDD-44444")
        let store = ConnectionStore()
        store.setSeparateSecrets(true)
        var a = ConnectionConfig()
        a.name = "Legacy one"; a.kind = .postgres; a.host = "old1.example.test"; a.user = "app"
        var b = a
        b.id = UUID(); b.name = "Legacy two"; b.host = "old2.example.test"
        store.upsert(a); store.upsert(b)
        try? SecretStore.write(.init(values: ["password": "legacy-pw-1"]), id: a.id.uuidString, dataFolder: store.folder, keepUnreadable: false)
        try? FileManager.default.removeItem(at: SecretBindingLedger.file)
        let first = ConnectionStore()
        let bound = SecretStore.read(SecretStore.url(a.id.uuidString, in: first.folder))?.bound?["password"]
        check(first.connections.first { $0.id == a.id }?.password == "legacy-pw-1" && bound == Secrets.endpoint("password", of: a),
              "bind legacy: a password saved before bindings is kept and bound on the first load (\(bound ?? "none"))")
        check(SecretBindingLedger.adopted(first.folder), "bind legacy: the first load is recorded on this Mac")
        // An unbound value that turns up afterwards came from elsewhere.
        try? SecretStore.write(.init(values: ["password": "legacy-pw-2"]), id: b.id.uuidString, dataFolder: first.folder, keepUnreadable: false)
        let later = ConnectionStore()
        check(later.connections.first { $0.id == b.id }?.password == ""
              && later.withheldReason(b.id) == SecretStore.withheldMessage(["password": .init(value: "x", savedFor: nil)]),
              "bind legacy: an unbound password found after the first load is asked for (\(later.withheldReason(b.id) ?? "none"))")
    }

    // MARK: F3 - psql commands

    private static func psql(_ dir: URL, _ check: (Bool, String) -> Void) {
        let clean = """
        --
        -- PostgreSQL database dump (invented)
        --
        \\restrict AbC123xyz
        SET statement_timeout = 0;
        SET client_encoding = 'UTF8';
        SET standard_conforming_strings = on;
        SELECT pg_catalog.set_config('search_path', '', false);
        CREATE TABLE public.notes (id integer, body text DEFAULT 'C:\\temp\\' CHECK (body ~ '^\\d+$'));
        CREATE FUNCTION public.f() RETURNS text LANGUAGE sql AS $_$ SELECT '\\! not a command' $_$;
        CREATE FUNCTION public.g() RETURNS integer LANGUAGE sql
        BEGIN ATOMIC
         SELECT 1;
        END;
        COPY public.notes (id, body) FROM stdin;
        1\ta\\\\b
        2\t\\N
        3\ttab\\there \\\\! still data
        \\.
        COMMENT ON TABLE public.notes IS 'a \\ backslash';
        SELECT E'it\\'s \\\\! inside', "odd\\!name" FROM public.notes; -- \\! in a comment
        /* \\! /* nested */ \\! */
        \\connect -reuse-previous=on "dbname='other'"
        \\connect app_db
        \\set ON_ERROR_STOP on
        \\unrestrict AbC123xyz

        """
        let r = PsqlScan.scan(text: clean)
        check(r.findings.isEmpty, "psql scan: a dump with strings, $$ bodies, BEGIN ATOMIC, COPY data and comments has nothing (\(r.findings))")
        check(r.restrictLines == [4, 26] && r.otherCommands, "psql scan: the file's own \\restrict lines are found (\(r.restrictLines))")
        let dumpOnly = PsqlScan.scan(text: "\\restrict k9\nSELECT 1;\n\\unrestrict k9\n")
        check(dumpOnly.findings.isEmpty && dumpOnly.restrictLines == [1, 3] && !dumpOnly.otherCommands,
              "psql scan: a file with only its own \\restrict lines can run restricted")
        var bytes = PsqlScan(limit: 5)
        for b in clean.utf8 { bytes.feed([b]) }
        bytes.feed([UInt8](), final: true)
        check(bytes.result == r, "psql scan: the same reading a byte at a time (block edges)")

        let bad = """
        SELECT 1;
        \\! touch /tmp/niu-never
        SELECT 2; \\copy public.notes TO '/tmp/niu-never'
        \\set x `id`
        \\connect postgres host=evil.example.test
        \\o /tmp/niu-never
        \\i more.sql
        """
        let b = PsqlScan.scan(text: bad).findings
        check(b.map(\.line) == [2, 3, 4, 5, 6] && b.map(\.command) == ["\\!", "\\copy", "\\set `…`", "\\connect " + L("(another server)"), "\\o"],
              "psql scan: \\!, \\copy, a back-quoted \\set, \\connect to another host, \\o: lines and names, first five (\(b))")
        let traps: [(String, Int, String)] = [
            ("SELECT 'a\\'; \\! yes", 1, "a quote after a backslash ends a standard string"),
            ("COPY t FROM stdin; \\! x\n1\n\\.\n", 1, "text after COPY … FROM stdin"),
            ("COPY t FROM stdin;\n1\t\\! x\n\\.\n", 2, "a backslash in COPY data that is not an escape"),
            ("SELECT (1; COPY x FROM STDIN;\n\\! evil\n", 2, "a ; inside parentheses does not end the statement"),
            ("CREATE FUNCTION f() RETURNS int LANGUAGE sql BEGIN ATOMIC; COPY x FROM STDIN; END;\n\\! evil\n", 2, "BEGIN ATOMIC keeps the statement open"),
            ("SET standard_conforming_strings = off;", 1, "standard_conforming_strings off"),
            ("SELECT set_config('standard_conforming_strings', 'off', false);", 1, "set_config of standard_conforming_strings"),
            ("SET client_encoding = 'SJIS';", 1, "a client encoding whose bytes can be a backslash"),
            ("\\encoding BIG5", 1, "\\encoding to such an encoding"),
            ("SELECT 1 \\g |cat", 1, "\\g to a program"),
            ("\\echo a \\! b", 1, "a command after another on the same line"),
            ("\\lo_import /etc/hosts", 1, "\\lo_import"),
            ("\\connect :evil", 1, "\\connect to a variable"),
            ("\\setenv PAGER x", 1, "\\setenv"),
        ]
        var missed: [String] = []
        for (text, line, what) in traps where PsqlScan.scan(text: text).findings.first?.line != line { missed.append(what) }
        check(missed.isEmpty, "psql scan: \(traps.count) ways to hide a command are reported (missed: \(missed))")

        // A file of a few MB, read in blocks, with the command after the data.
        var big = "SET standard_conforming_strings = on;\nCOPY public.notes (id, body) FROM stdin;\n"
        for i in 1...120_000 { big += "\(i)\tsome text \\\\ with escapes \\N\n" }
        big += "\\.\n\\! touch /tmp/niu-never\n"
        let file = dir.appendingPathComponent("big.sql")
        try? big.write(to: file, atomically: true, encoding: .utf8)
        let f = (try? PsqlScan.scan(file))?.findings ?? []
        check(f.count == 1 && f.first?.line == 120_004 && f.first?.command == "\\!", "psql scan: a large file read in blocks, line number exact (\(f))")
        check(PsqlScan.describe([.init(line: 3, command: "\\!")]).contains("3") , "psql scan: the warning lists line and command")
    }

    // MARK: F4

    private static func mongoDepth(_ check: (Bool, String) -> Void) {
        let ok = String(repeating: "[", count: MongoJSONParser.maxDepth) + String(repeating: "]", count: MongoJSONParser.maxDepth)
        check((try? MongoJSON.parse(ok)) != nil, "mongo json: \(MongoJSONParser.maxDepth) levels are read")
        let deep = String(repeating: "[", count: MongoJSONParser.maxDepth + 1) + String(repeating: "]", count: MongoJSONParser.maxDepth + 1)
        var e = ""
        do { _ = try MongoJSON.parse(deep) } catch { e = "\(error)" }
        check(e.contains("Nested more than \(MongoJSONParser.maxDepth) levels"), "mongo json: one level more is an error, not a crash (\(e))")
        let huge = String(repeating: "{\"a\":", count: 100_000) + "1" + String(repeating: "}", count: 100_000)
        check((try? MongoJSON.parse(huge)) == nil, "mongo json: 100000 levels are refused without exhausting the stack")
    }

    // MARK: V1

    private static func literals(_ check: (Bool, String) -> Void) {
        let payload = "\\'; SELECT 42 AS injected; --"
        check(SQLDialect.postgres.literal(payload) == "E'\\\\''; SELECT 42 AS injected; --'"
              && SQLDialect.postgres.literal("O'Hara") == "'O''Hara'" && SQLDialect.postgres.literal(nil) == "NULL",
              "pg literal: a value with a backslash is written as E'…' (reads the same whatever standard_conforming_strings says)")
        check(SQLDialect.sqlite.literal("a\\b") == "'a\\b'", "sqlite literal: backslashes stay as they are")
    }

    /// With `NIU_MCP_TEST=1` and `NIU_MCP_PG_URL`: the literal against a server whose session has
    /// standard_conforming_strings off.
    private static func livePostgresLiteral(_ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_MCP_TEST"] == "1", let text = env["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host else { return }
        var c = ConnectionConfig()
        c.kind = .postgres; c.host = host; c.port = u.port ?? 5432
        c.user = u.user?.removingPercentEncoding ?? ""; c.password = u.password?.removingPercentEncoding ?? ""
        c.database = String(u.path.dropFirst())
        let d = PostgresDriver(config: c)
        defer { d.close() }
        let payload = "\\'; SELECT 42 AS injected; --"
        do {
            try d.connect()
            for mode in ["off", "on"] {
                _ = try d.execute("SET standard_conforming_strings = \(mode)")
                let r = try d.query("SELECT \(SQLDialect.postgres.literal(payload)) AS v")
                check(r.rows.count == 1 && r.rows.first?.first == payload,
                      "pg literal live: with standard_conforming_strings \(mode) the value comes back as it is, nothing else runs")
            }
        } catch { check(false, "pg literal live: \(error)") }
    }

    // MARK: V2

    private static func readOnly(_ check: (Bool, String) -> Void) {
        let refused = ["SELECT pg_stat_reset()", "SELECT pg_stat_reset_shared('bgwriter')", "SELECT pg_stat_reset_single_table_counters(1)",
                       "SELECT pg_stat_statements_reset()", "SELECT pg_replication_slot_advance('s', '0/0')",
                       "SELECT pg_copy_physical_replication_slot('a', 'b')", "SELECT * FROM pg_logical_slot_get_changes('s', NULL, NULL)",
                       "SELECT pg_backup_start('x')", "SELECT pg_log_backend_memory_contexts(1)", "SELECT pg_wal_replay_pause()",
                       "SELECT pg_replication_origin_advance('o', '0/0')"]
        let wrong = refused.filter { SQLReadOnly.check($0, dialect: .postgres).readOnly }
        check(wrong.isEmpty, "read-only: \(refused.count) PostgreSQL functions with lasting effects are refused (let through: \(wrong))")
        let fine = ["SELECT * FROM pg_stat_activity", "SELECT pg_size_pretty(1)", "SELECT now()"]
        check(fine.allSatisfy { SQLReadOnly.check($0, dialect: .postgres).readOnly }, "read-only: statistics views and plain functions still pass")
    }

    // MARK: CSV formulas

    private static func formulas(_ dir: URL, _ check: (Bool, String) -> Void) {
        let cases: [(String, String)] = [("=1+1", "'=1+1"), ("+cmd", "'+cmd"), ("@SUM(A1)", "'@SUM(A1)"), ("\tx", "'\tx"), ("\rx", "'\rx"),
                                          ("-", "'-"), ("-abc", "'-abc"), ("-5", "-5"), ("+3.2", "+3.2"), ("-1,5", "-1,5"), ("-1e5", "-1e5"),
                                          ("-2.5E-3", "-2.5E-3"), ("plain", "plain"), ("", ""), ("1=1", "1=1")]
        let wrong = cases.filter { CSVFormulaGuard.protect($0.0) != $0.1 }
        check(wrong.isEmpty, "csv formulas: = + - @ tab CR get a ' in front; numbers are left alone (wrong: \(wrong.map(\.0)))")
        let cols = [ExportColumn(name: "name", typeName: "text", index: 0), ExportColumn(name: "price", typeName: "numeric(10,2)", index: 1)]
        let rows: [[Cell]] = [["=HYPERLINK(\"http://x.example.test\")", "-0.5"], ["-cmd", "3"]]
        var o = ExportOptions()
        check(SelfTestTable.write(o, columns: cols, rows: rows) == "name,price\n\"'=HYPERLINK(\"\"http://x.example.test\"\")\",-0.5\n'-cmd,3\n",
              "csv formulas: on by default in the export")
        o.csv.delimiter = "\t"
        check(SelfTestTable.write(o, columns: cols, rows: rows).contains("'-cmd\t3"), "csv formulas: TSV too")
        o.csv.formulaGuard = false
        check(SelfTestTable.write(o, columns: cols, rows: rows).contains("\n-cmd\t3"), "csv formulas: off writes values as they are")
        check(ExportCSVOptions().formulaGuard && MongoExportOptions().formulaGuard, "csv formulas: on by default (tables and MongoDB)")

        // MongoDB's CSV: strings are guarded where their type is known; a Double -Infinity or -5 is not text.
        let line = MongoCSV.line([.string("=cmd"), .double(-.infinity), .int32(-5), .string("+x")], width: 4, delimiter: ",", guardFormulas: true)
        check(line == "'=cmd,-Infinity,-5,'+x\r\n" || (line.hasPrefix("'=cmd,") && line.hasSuffix(",-5,'+x\r\n") && !line.contains("'-")),
              "csv formulas: MongoDB exports guard strings only (\(line.debugDescription))")
        check(MongoCSV.line([.string("=cmd")], width: 1, delimiter: ",") == "=cmd\r\n", "csv formulas: MongoDB with the option off")
        let rowsFile = dir.appendingPathComponent("rows.csv"), out = dir.appendingPathComponent("mongo.csv")
        try? ".,x,y\r\n".write(to: rowsFile, atomically: true, encoding: .utf8)
        var mo = MongoExportOptions()
        mo.format = .csv
        try? MongoTransfer.finishCSV(rows: rowsFile, to: out, header: ["=a", "b"], options: mo, cancelled: { false })
        check((try? String(contentsOf: out, encoding: .utf8)) == "'=a,b\r\nx,y\r\n", "csv formulas: MongoDB column names too")
    }

    // MARK: MCP

    private static func mcpHead(_ check: (Bool, String) -> Void) {
        let head = MCPHTTPConnection.head(Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7000\r\nContent-Length: 9999999\r\n\r\n{\"partial".utf8))
        check(head?.method == "POST" && head?.path == "/mcp" && head.flatMap { MCPGate.check(method: $0.method, path: $0.path, headers: $0.headers, port: 7000, token: "t")?.status } == 401,
              "mcp: the headers alone are enough to refuse a request without the token")
        check(MCPHTTPConnection.head(Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:7000\r\n".utf8)) == nil, "mcp: no decision before the headers end")
    }

    // MARK: SQLite

    private static func sqlite(_ dir: URL, _ check: (Bool, String) -> Void) {
        let path = dir.appendingPathComponent("hardened.sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let d = SQLiteDriver(path: path)
        defer { d.close() }
        do {
            try d.connect()
            check(d.db.map { niu_sqlite_is_hardened($0) == 1 } ?? false, "sqlite: defensive on, trusted_schema off")
            _ = try d.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
            _ = try d.execute("INSERT INTO t (v) VALUES ('a')")
            check(try d.query("SELECT v FROM t").rows.first?.first == "a", "sqlite: ordinary work goes on")
            _ = try? d.execute("PRAGMA writable_schema = ON")
            var e = ""
            do { _ = try d.execute("UPDATE sqlite_master SET sql = 'CREATE TABLE t (x)' WHERE name = 't'") } catch { e = "\(error)" }
            check(!e.isEmpty, "sqlite: the schema can't be written by SQL (\(e))")
            check(try d.query("PRAGMA trusted_schema").rows.first?.first == "0", "sqlite: PRAGMA trusted_schema reads 0")
        } catch { check(false, "sqlite: \(error)") }
    }
}
