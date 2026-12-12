import Foundation
import SQLite3
import CryptoKit

/// Checks of backup and restore. Offline: value literals per engine, the statement splitter (every dialect, any block
/// size), dependency order, gzip files, file recognition, tool discovery and versions, the tools' command lines run
/// against a stub that records its arguments and environment (the password never in argv), cancelling, and a full
/// SQLite round trip. Live (see `SelfTestBackupLive`): PostgreSQL, MySQL, MariaDB and MongoDB round trips with awkward
/// data, a backup through SSH, a cancelled backup.
enum SelfTestBackup {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        let root = dir.appendingPathComponent("backup", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        literals(check)
        splitter(check)
        ordering(check)
        files(root, check)
        discovery(root, check)
        commands(root, check)
        sqlite(root, check)
        SelfTestBackupLive.run(root, check)
    }

    // MARK: helpers

    final class Box<T> { var value: T?; var done = false }

    /// Runs `body` on the main actor and turns the run loop until it is done (or `seconds` pass).
    @MainActor
    static func wait<T>(_ seconds: TimeInterval, _ body: @escaping @MainActor () async -> T) -> T? {
        let box = Box<T>()
        Task { @MainActor in box.value = await body(); box.done = true }
        let end = Date().addingTimeInterval(seconds)
        while !box.done && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return box.value
    }

    static func split(_ text: String, _ d: ScriptSplitter.Dialect, block: Int = 1 << 20) -> [ScriptSplitter.Item] {
        var s = ScriptSplitter(dialect: d)
        var out: [ScriptSplitter.Item] = []
        let bytes = Array(text.utf8)
        var i = 0
        while i < bytes.count {
            s.feed(Data(bytes[i..<min(bytes.count, i + block)]), into: &out)
            i += block
        }
        s.finish(into: &out)
        return out
    }

    static func statements(_ items: [ScriptSplitter.Item]) -> [String] {
        items.compactMap { if case .statement(let s, _) = $0 { return s }; return nil }
    }

    // MARK: literals

    private static func literals(_ check: (Bool, String) -> Void) {
        let pg: [(Cell, LiteralKind, String)] = [
            (nil, .text, "NULL"), ("42", .number, "42"), ("-1.5e-07", .number, "-1.5e-07"), ("NaN", .number, "'NaN'"),
            ("Infinity", .number, "'Infinity'"), ("-0", .number, "'-0'"), ("-0.000", .number, "'-0.000'"), ("-0.5", .number, "-0.5"), ("-Infinity", .number, "'-Infinity'"), ("$1,000.00", .number, "'$1,000.00'"),
            ("t", .boolean, "TRUE"), ("f", .boolean, "FALSE"), ("it's", .text, "'it''s'"), ("C:\\dir\\", .text, "'C:\\dir\\'"),
            ("line1\nline2\ttab", .text, "'line1\nline2\ttab'"), ("\\x00ff", .text, "'\\x00ff'"), ("{1,2,NULL}", .text, "'{1,2,NULL}'"),
            ("{\"a\": \"b'c\"}", .text, "'{\"a\": \"b''c\"}'"), ("2024-01-31 10:00:00+00", .text, "'2024-01-31 10:00:00+00'"),
            ("👋🏽 ñ €", .text, "'👋🏽 ñ €'"), ("", .text, "''"),
        ]
        var bad = pg.filter { DumpLiteral.postgres($0.0, $0.1) != $0.2 }.map { "\($0.0 ?? "nil") → \(DumpLiteral.postgres($0.0, $0.1))" }
        check(bad.isEmpty, "backup literals: PostgreSQL NULL, numbers, NaN/Infinity and negative zero quoted, booleans, quotes doubled, backslashes and newlines as they are, bytea hex, arrays, JSON, unicode (\(bad))")
        let my: [(Cell, LiteralKind, String)] = [
            (nil, .text, "NULL"), ("12.50", .number, "12.50"), ("-0", .number, "'-0'"), ("-10", .number, "-10"), ("0x00FF10", .binaryHex, "X'00FF10'"), ("0x", .binaryHex, "X''"),
            ("it's", .text, "'it\\'s'"), ("a\\b", .text, "'a\\\\b'"), ("q\"", .text, "'q\\\"'"), ("nl\ncr\r", .text, "'nl\\ncr\\r'"),
            ("nul\u{0}z\u{1a}", .text, "'nul\\0z\\Z'"), ("👋🏽", .text, "'👋🏽'"), ("{\"k\": [1, 2]}", .text, "'{\\\"k\\\": [1, 2]}'"),
            ("2024-01-31 10:00:00.123456", .text, "'2024-01-31 10:00:00.123456'"),
        ]
        bad = my.filter { DumpLiteral.mysql($0.0, $0.1) != $0.2 }.map { "\($0.0 ?? "nil") → \(DumpLiteral.mysql($0.0, $0.1))" }
        check(bad.isEmpty, "backup literals: MySQL escapes as mysqldump does (\\0 \\n \\r \\Z \\' \\\" \\\\), binary as X'…', decimals bare (\(bad))")
        check(DumpLiteral.isPlainNumber("1") && DumpLiteral.isPlainNumber("-0.5") && DumpLiteral.isPlainNumber("1E+10")
              && !DumpLiteral.isPlainNumber("1e") && !DumpLiteral.isPlainNumber("--1") && !DumpLiteral.isPlainNumber("1;DROP")
              && !DumpLiteral.isPlainNumber("") && !DumpLiteral.isPlainNumber("."), "backup literals: only plain numbers go unquoted")
        check(MySQLDump.kind("varbinary") == .binaryHex && MySQLDump.kind("BIT") == .binaryHex && MySQLDump.kind("decimal") == .number
              && MySQLDump.kind("json") == .text && MySQLDump.kind("datetime") == .text, "backup literals: MySQL column kinds")
        var b = InsertBatcher(head: "INSERT INTO t (a) VALUES", maxRows: 2, maxBytes: 1 << 20)
        let s1 = b.add(["1"]), s2 = b.add(["2"]), s3 = b.add(["3"]), s4 = b.flush(), s5 = b.flush()
        check(s1 == nil && s2 == nil && s3 == "INSERT INTO t (a) VALUES\n(1),\n(2);\n" && s4 == "INSERT INTO t (a) VALUES\n(3);\n" && s5 == nil,
              "backup: INSERT batches of at most N rows")
        check(MySQLDump.withoutDefiner("CREATE DEFINER=`ro``ot`@`%` TRIGGER x") == "CREATE TRIGGER x"
              && MySQLDump.withoutDefiner("CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`localhost` SQL SECURITY DEFINER VIEW `v` AS select 1")
                == "CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v` AS select 1"
              && MySQLDump.withoutDatabase("select `shop`.`t`.`a` from `shop`.`t`", database: "shop") == "select `t`.`a` from `t`",
              "backup: MySQL DEFINER and the database's own name are left out of definitions")
    }

    // MARK: splitter

    private static func splitter(_ check: (Bool, String) -> Void) {
        let pg = """
            -- Niu backup v1 dialect=postgres
            -- niu:source {"a":1}
            SET standard_conforming_strings = on;
            -- niu:drops-begin
            DROP TABLE IF EXISTS "a;b";
            -- niu:drops-end
            CREATE FUNCTION f() RETURNS text LANGUAGE plpgsql AS $fn$ BEGIN RETURN 'x;y'; END $fn$;
            INSERT INTO t VALUES ('it''s; fine', 'C:\\dir\\', E'esc\\'aped;', $$dollar ; $$, 'multi
            line;');
            /* block ; /* nested ; */ still */ SELECT 1;
            SELECT "quoted;ident", 'a$1$b' FROM x WHERE y = $1;
            -- only a comment;
            SELECT 2
            """
        let whole = split(pg, .postgres)
        let st = statements(whole)
        let expected = [
            "SET standard_conforming_strings = on", "DROP TABLE IF EXISTS \"a;b\"",
            "CREATE FUNCTION f() RETURNS text LANGUAGE plpgsql AS $fn$ BEGIN RETURN 'x;y'; END $fn$",
            "INSERT INTO t VALUES ('it''s; fine', 'C:\\dir\\', E'esc\\'aped;', $$dollar ; $$, 'multi\nline;')",
            "SELECT 1", "SELECT \"quoted;ident\", 'a$1$b' FROM x WHERE y = $1", "SELECT 2",
        ]
        check(st == expected, "splitter pg: quotes, E'' escapes, dollar quotes, nested comments, a last statement without ; (\(st))")
        let dirs = whole.compactMap { if case .directive(let d, let l) = $0 { return "\(l):\(d)" }; return nil }
        check(dirs == ["2:source {\"a\":1}", "4:drops-begin", "6:drops-end"], "splitter: niu directives with their lines (\(dirs))")
        let lines = whole.compactMap { if case .statement(_, let l) = $0 { return l }; return nil }
        check(lines == [3, 5, 7, 8, 10, 11, 13], "splitter: each statement's first line (\(lines))")
        var sameAtAnySize = true
        for size in [1, 2, 3, 7, 64, 511, 513] where split(pg, .postgres, block: size) != whole { sameAtAnySize = false }
        check(sameAtAnySize, "splitter pg: the same statements whatever the block size (1 byte to 513)")

        let my = """
            /*!40101 SET NAMES utf8mb4 */;
            # hash comment; here
            INSERT INTO t VALUES ('a\\';b', "c\\";d", 'it''s', `we;ird`);
            SELECT 1 -- comment; here
            ;
            SELECT 3--1;
            DELIMITER ;;
            CREATE TRIGGER x BEFORE INSERT ON t FOR EACH ROW BEGIN SET NEW.a = 1; SET NEW.b = 2; END;;
            delimiter ;
            SELECT 'done';
            """
        let ms = statements(split(my, .mysql))
        let mExpected = [
            "/*!40101 SET NAMES utf8mb4 */", "INSERT INTO t VALUES ('a\\';b', \"c\\\";d\", 'it''s', `we;ird`)", "SELECT 1 -- comment; here",
            "SELECT 3--1", "CREATE TRIGGER x BEFORE INSERT ON t FOR EACH ROW BEGIN SET NEW.a = 1; SET NEW.b = 2; END", "SELECT 'done'",
        ]
        check(ms == mExpected, "splitter mysql: /*! */ kept, # comments, backslash escapes, `--` needs a space, DELIMITER (\(ms))")
        var mySame = true
        for size in [1, 5, 13, 600] where statements(split(my, .mysql, block: size)) != mExpected { mySame = false }
        check(mySame, "splitter mysql: the same statements whatever the block size")

        let lite = """
            CREATE TABLE "t;1" (a TEXT DEFAULT 'x;y', [b;c] INTEGER);
            CREATE TRIGGER tr AFTER INSERT ON "t;1" BEGIN UPDATE "t;1" SET a = 'z'; INSERT INTO log VALUES (1); END;
            INSERT INTO "t;1" VALUES ('it''s', 2);
            """
        let ls = statements(split(lite, .sqlite))
        check(ls.count == 3 && ls[1].hasSuffix("END") && ls[1].contains("VALUES (1);"), "splitter sqlite: [names], and ; inside a trigger body (\(ls))")
        check(SQLRestore.unsupported("COPY public.t (a) FROM stdin", kind: .postgres) != nil && SQLRestore.unsupported("\\connect x", kind: .postgres) != nil
              && SQLRestore.unsupported("SELECT 1", kind: .postgres) == nil, "restore: psql meta-commands and COPY FROM stdin are refused with a reason")
    }

    // MARK: ordering

    @MainActor private static func ordering(_ check: (Bool, String) -> Void) {
        let order = DependencyOrder.sort(["a_orders", "b_items", "z_customers", "m_self"],
                                         dependsOn: ["a_orders": ["z_customers"], "b_items": ["a_orders", "z_customers"], "m_self": ["m_self"]])
        check(order == ["z_customers", "a_orders", "b_items", "m_self"] || order == ["a_orders", "z_customers", "b_items", "m_self"].sorted() && false
              || order.firstIndex(of: "z_customers")! < order.firstIndex(of: "a_orders")! && order.firstIndex(of: "a_orders")! < order.firstIndex(of: "b_items")!,
              "backup: tables come after those they reference, whatever their names (\(order))")
        let cycle = DependencyOrder.sort(["x", "y", "z"], dependsOn: ["x": ["y"], "y": ["x"]])
        check(cycle.count == 3 && cycle.first == "z", "backup: a cycle keeps every name, after what can be ordered (\(cycle))")
        check(BackupNaming.defaultName(connection: "Botiga Producció", database: "shop/2", ext: "sql.gz", date: Date(timeIntervalSince1970: 0))
                .range(of: #"^Botiga-Produccio-shop-2-19700101-\d{4}\.sql\.gz$"#, options: .regularExpression) != nil,
              "backup: default file name <connection>-<database>-<yyyyMMdd-HHmm>.sql.gz")
        check(BackupSupport.fileExtension(kind: .postgres, engine: .builtIn, gzip: false) == "sql"
              && BackupSupport.fileExtension(kind: .mysql, engine: .builtIn, gzip: true) == "sql.gz"
              && BackupSupport.fileExtension(kind: .postgres, engine: .tool, gzip: false) == "dump"
              && BackupSupport.fileExtension(kind: .sqlite, engine: .builtIn, gzip: true) == "sqlite"
              && !BackupSupport.canCompress(kind: .postgres, engine: .tool) && BackupSupport.canCompress(kind: .mongo, engine: .tool),
              "backup: file extensions per engine")
        check(BackupSupport.reason(.redis) != nil && BackupSupport.reason(.sqlserver) != nil && BackupSupport.reason(.bigquery) != nil
              && BackupSupport.reason(.csv) != nil && BackupSupport.reason(.mongo) == nil, "backup: SQL Server, BigQuery, CSV and Redis say why not")
        var prod = ConnectionConfig(); prod.kind = .postgres; prod.tag = .production
        var dev = prod; dev.tag = .development
        prod.name = "Botiga"
        check(BackupSupport.restoreRefusal(prod) == nil && BackupSupport.restoreRefusal(dev) == nil
              && BackupSupport.productionWarning(prod, database: "shop").map { $0.contains("Botiga") && $0.contains("shop") } == true
              && BackupSupport.productionWarning(dev, database: "shop") == nil,
              "restore: offered on connections tagged production, with a warning that names the connection and the database")
        let bc = BackupController(mode: .restore, config: prod, databases: ["shop"], database: "shop", toolFolder: "", workspace: nil)
        let blockedBefore = bc.restoreBlocker
        bc.productionAccepted = true
        check(blockedBefore != nil && blockedBefore != bc.restoreBlocker && bc.restoreBlocker == L("Choose a backup file."),
              "restore: on production, Restore… waits for the confirmation to be ticked")
        bc.newDatabase = true
        bc.newName = "shop_copy"
        check(!bc.productionAccepted && bc.restoreBlocker == L("Tick the Production confirmation to restore."),
              "restore: on production, another target needs the confirmation again")
        let devc = BackupController(mode: .restore, config: dev, databases: ["shop"], database: "shop", toolFolder: "", workspace: nil)
        check(devc.productionWarning == nil && devc.restoreBlocker == L("Choose a backup file."), "restore: other tags need no confirmation")
    }

    // MARK: files

    private static func files(_ root: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        // Big enough for several zlib blocks, with text and random bytes.
        var payload = Data()
        for i in 0..<40_000 { payload.append(Data("line \(i) ñ 👋 \(i * 7919 % 104729)\n".utf8)) }
        var rnd = SystemRandomNumberGenerator()
        payload.append(Data((0..<300_000).map { _ in UInt8.random(in: 0...255, using: &rnd) }))
        for gz in [false, true] {
            let url = root.appendingPathComponent("plain\(gz ? ".gz" : "")")
            do {
                let sink = try BackupSink(target: url, gzip: gz)
                let perms = ((try? fm.attributesOfItem(atPath: sink.partial.path))?[.posixPermissions] as? NSNumber)?.intValue
                var i = 0
                while i < payload.count { try sink.write(payload[i..<min(payload.count, i + 77_777)]); i += 77_777 }
                check(!fm.fileExists(atPath: url.path) && fm.fileExists(atPath: sink.partial.path) && perms == 0o600,
                      "backup file\(gz ? " (gzip)" : ""): written to a hidden partial file, owner-only, while it runs")
                try sink.finish()
                let src = try BackupSource(url: url)
                var back = Data()
                while let d = try src.read() { back.append(d) }
                check(back == payload && src.compressed == gz && !fm.fileExists(atPath: sink.partial.path),
                      "backup file\(gz ? " (gzip)" : ""): renamed when complete, read back byte for byte (\(back.count) of \(payload.count))")
            } catch { check(false, "backup file: \(error)") }
        }
        // Cancelled: no target, no partial, an older file left as it was.
        let keep = root.appendingPathComponent("keep.sql")
        try? Data("old".utf8).write(to: keep)
        if let sink = try? BackupSink(target: keep, gzip: true) {
            try? sink.write("new content")
            sink.abandon()
            check((try? Data(contentsOf: keep)) == Data("old".utf8) && !fm.fileExists(atPath: sink.partial.path),
                  "backup file: abandoned → the partial file is deleted and the file that was there stays as it was")
        }
        // A gzip file cut short says so.
        let gzURL = root.appendingPathComponent("plain.gz")
        if let full = try? Data(contentsOf: gzURL) {
            let cut = root.appendingPathComponent("cut.gz")
            try? full.prefix(full.count / 2).write(to: cut)
            var err: String?
            do { let s = try BackupSource(url: cut); while try s.read() != nil {} } catch { err = error.localizedDescription }
            check(err != nil, "backup file: a gzip file cut short is reported (\(err ?? "no error"))")
        }
        check(BackupFileKind.recognise(Array("-- Niu backup v1 dialect=mysql\n".utf8)) == .niuSQL(dialect: "mysql")
              && BackupFileKind.recognise(Array("SQLite format 3\0abc".utf8)) == .sqliteFile
              && BackupFileKind.recognise(Array("PGDMP\u{1}".utf8)) == .pgCustom
              && BackupFileKind.recognise([0x6d, 0xe2, 0x99, 0x81, 1, 2]) == .mongoArchive
              && BackupFileKind.recognise(Array("# niu-mongo-backup v1\n".utf8)) == .niuMongo
              && BackupFileKind.recognise(Array("--\n-- PostgreSQL database dump\n".utf8)) == .foreignSQL
              && BackupFileKind.recognise([0, 1, 2, 3]) == .unknown, "restore: files recognised from their first bytes")
        // The format is recognised by its shape, not the app's name: any one word in the first line and the directives.
        check(BackupFileKind.recognise(Array("-- Otherword backup v1 dialect=postgres\n".utf8)) == .niuSQL(dialect: "postgres")
              && BackupFileKind.recognise(Array("# otherword-mongo-backup v1\n".utf8)) == .niuMongo
              && BackupFileKind.recognise(Array("-- Otherword backup v1 dialect=oracle\n".utf8)) == .foreignSQL
              && BackupFileKind.recognise(Array("-- Two words backup v1 dialect=postgres\n".utf8)) == .foreignSQL
              && BackupFileKind.recognise(Array("# Other-mongo-backup v1\n".utf8)) == .foreignSQL,
              "restore: the first line is recognised by its shape (one word as the name), nothing else")
        let shaped = """
            -- Otherword backup v1 dialect=mysql
            -- otherword:source {"database":"shop"}
            -- otherword:objects {"tables":["t"]}
            -- otherword:drops-begin
            DROP TABLE IF EXISTS t;
            -- otherword:drops-end
            -- Not a:directive
            CREATE TABLE t (a int);
            """
        let shapedItems = split(shaped, .mysql)
        let shapedDirs = shapedItems.compactMap { if case .directive(let d, _) = $0 { return d }; return nil }
        check(shapedDirs == ["source {\"database\":\"shop\"}", "objects {\"tables\":[\"t\"]}", "drops-begin", "drops-end"]
              && statements(shapedItems) == ["DROP TABLE IF EXISTS t", "CREATE TABLE t (a int)"],
              "splitter: directives are recognised by their shape (\(shapedDirs))")
        let shapedFile = root.appendingPathComponent("shaped.sql")
        try? Data(shaped.utf8).write(to: shapedFile)
        let shapedHeader = BackupHeader.read(shapedFile)
        check(shapedHeader.source["database"] == "shop" && shapedHeader.objects?.tables == ["t"],
              "restore: the header's directives are read whatever the word before the colon (\(shapedHeader.source))")
    }

    // MARK: tools

    private static func stub(_ folder: URL, _ name: String, body: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try? ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
    }

    private static func discovery(_ root: URL, _ check: (Bool, String) -> Void) {
        let a = root.appendingPathComponent("tools-a"), b = root.appendingPathComponent("tools-b")
        stub(a, "pg_dump", body: "echo 'pg_dump (PostgreSQL) 16.4 (Homebrew)'\n")
        stub(b, "pg_dump", body: "echo 'pg_dump (PostgreSQL) 18.1'\n")
        stub(b, "mysqldump", body: "echo 'mysqldump  Ver 8.4.13 for macos15 on arm64 (Homebrew)'\n")
        try? FileManager.default.createDirectory(at: b.appendingPathComponent("mongodump"), withIntermediateDirectories: true)   // a folder, not a tool
        let path = a.path + ":" + b.path
        check(DumpTools.find(.pgDump, userFolder: nil, path: path) == a.appendingPathComponent("pg_dump").path,
              "tools: PATH order decides which one is found first")
        check(DumpTools.find(.pgDump, userFolder: b.path, path: path) == b.appendingPathComponent("pg_dump").path,
              "tools: the folder set in the sheet comes before PATH")
        check(DumpTools.find(.mongodump, userFolder: nil, path: path) == nil || DumpTools.find(.mongodump, userFolder: nil, path: path)?.hasPrefix(root.path) == false,
              "tools: a folder with the tool's name is not taken for the tool")
        let folders = DumpTools.searchFolders(userFolder: "~/bin", path: "/usr/bin:/opt/homebrew/bin")
        check(folders.first == NSHomeDirectory() + "/bin" && folders.contains("/opt/homebrew/opt/libpq/bin")
              && folders.contains("/Applications/Postgres.app/Contents/Versions/latest/bin") && folders.filter { $0 == "/opt/homebrew/bin" }.count == 1,
              "tools: searched in the sheet's folder, PATH, Homebrew (libpq, mysql-client), /usr/local/bin and Postgres.app, once each")
        let old = DumpTools.probe(.pgDump, path: a.appendingPathComponent("pg_dump").path)
        check(old.major == 16 && old.version.contains("16.4"), "tools: version read from --version (\(old.version))")
        let warn = DumpTools.versionWarning(old, kind: .postgres, serverMajor: 18, serverIsMariaDB: false)
        check(warn?.contains("16") == true && warn?.contains("18") == true, "tools: a pg_dump older than the server is warned about (\(warn ?? "none"))")
        check(DumpTools.versionWarning(DumpTools.probe(.pgDump, path: b.appendingPathComponent("pg_dump").path), kind: .postgres, serverMajor: 18, serverIsMariaDB: false) == nil,
              "tools: the same major version as the server is fine")
        let samples: [(DumpTools.Tool, String, Int, Bool)] = [
            (.pgDump, "pg_dump (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)", 18, false),
            (.mysqldump, "mysqldump  Ver 8.4.13 for Linux on aarch64 (MySQL Community Server - GPL)", 8, false),
            (.mariadbDump, "mariadb-dump from 11.8.10-MariaDB, client 10.20 for debian-linux-gnu (aarch64)", 11, true),
            (.mysqldump, "mysqldump  Ver 10.19 Distrib 10.11.6-MariaDB, for osx10.19 (arm64)", 10, true),
            (.mongodump, "mongodump version: 100.17.0", 100, false),
        ]
        let wrong = samples.filter { DumpTools.majorVersion($0.0, $0.1) != $0.2 || $0.1.contains("MariaDB") != $0.3 }
        check(wrong.isEmpty, "tools: major versions of pg_dump, mysqldump, mariadb-dump (both spellings) and mongodump (\(wrong.map(\.1)))")
        // A program set for one tool: it wins over the folder and PATH; the wrong tool, a file that can't run, a
        // folder or nothing at the path is a plain error (and nothing else is looked for).
        let own = root.appendingPathComponent("tools-own")
        stub(own, "pg_dump", body: "echo 'pg_dump (PostgreSQL) 17.2'\n")
        stub(own, "psql-as-dump", body: "echo 'psql (PostgreSQL) 17.2'\n")
        stub(own, "mysqldump", body: "echo 'mysqldump  Ver 8.4.13 for macos15 on arm64 (Homebrew)'\n")
        stub(own, "silent", body: "exit 0\n")
        let plainFile = own.appendingPathComponent("not-executable")
        try? "echo 'pg_dump (PostgreSQL) 17.2'\n".write(to: plainFile, atomically: true, encoding: .utf8)
        chmod(plainFile.path, 0o644)
        let explicit = DumpTools.resolve(.pgDump, explicit: own.appendingPathComponent("pg_dump").path, userFolder: b.path, path: path)
        check(explicit.explicit && explicit.found?.path == own.appendingPathComponent("pg_dump").path && explicit.found?.major == 17 && explicit.error == nil,
              "tool path: a program set for the tool wins over the folder and PATH")
        let auto = DumpTools.resolve(.pgDump, explicit: "  ", userFolder: b.path, path: path)
        check(!auto.explicit && auto.found?.path == b.appendingPathComponent("pg_dump").path, "tool path: an empty one falls back to the folder and the search")
        let wrongTool = DumpTools.resolve(.pgDump, explicit: own.appendingPathComponent("psql-as-dump").path, userFolder: b.path, path: path)
        let otherEngine = DumpTools.validate(.pgDump, path: own.appendingPathComponent("mysqldump").path)
        check(wrongTool.found == nil && wrongTool.error?.contains("psql") == true && otherEngine.found == nil && otherEngine.error != nil
              && DumpTools.validate(.mysqldump, path: own.appendingPathComponent("mysqldump").path).found?.major == 8,
              "tool path: the wrong tool at the path is an error, not a fallback (\(wrongTool.error ?? "none"))")
        let notExec = DumpTools.validate(.pgDump, path: plainFile.path)
        check(notExec.found == nil && notExec.error?.contains("executable") == true, "tool path: a file that is not executable is refused (\(notExec.error ?? "none"))")
        check(DumpTools.validate(.pgDump, path: own.appendingPathComponent("missing").path).error != nil
              && DumpTools.validate(.pgDump, path: own.path).error != nil
              && DumpTools.validate(.pgDump, path: own.appendingPathComponent("silent").path).error != nil,
              "tool path: nothing there, a folder, or a program that gives no version is refused")
        let mixed = DumpTools.Found(tool: .mysqldump, path: "/x", version: "", major: 8, mariaDB: false)
        check(DumpTools.versionWarning(mixed, kind: .mariadb, serverMajor: 11, serverIsMariaDB: true) != nil, "tools: mysqldump against MariaDB is warned about")
    }

    /// The command lines, run for real against a stub that writes down its arguments, environment and the files it
    /// was given, prints the password on stderr (it must come out masked) and some bytes on stdout (the backup).
    @MainActor
    private static func commands(_ root: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("stub")
        let record = root.appendingPathComponent("stub-record", isDirectory: true)
        try? fm.createDirectory(at: record, withIntermediateDirectories: true)
        // Records argv one per line, the environment, the option/config file's content and permissions; echoes it
        // all on stderr; the backup is "STUB-BACKUP" on stdout; reads stdin when it restores.
        let body = """
            R='\(record.path)'
            : > "$R/argv"; for a in "$@"; do printf '%s\\n' "$a" >> "$R/argv"; done
            env > "$R/env"
            : > "$R/file"; : > "$R/perm"
            for a in "$@"; do case "$a" in --defaults-extra-file=*|--config=*) f="${a#*=}"; cat "$f" > "$R/file"; stat -f %Lp "$f" > "$R/perm";; esac; done
            echo "connecting with ${PGPASSWORD:-none} and $(cat "$R/file")" >&2
            case "$(basename "$0")" in *restore|psql|mysql|mariadb) cat > "$R/stdin";; *) printf 'STUB-BACKUP';; esac
            exit 0
            """
        for t in DumpTools.Tool.allCases { stub(folder, t.rawValue, body: body) }
        let pw = "p4ss 'w\"or$d\\é"
        var cfg = ConnectionConfig()
        cfg.user = "app"; cfg.password = pw; cfg.host = "db.example.test"
        func target(_ kind: DBKind, tls: Bool = false, uri: String = "") -> DumpTools.Target {
            DumpTools.Target(kind: kind, host: "127.0.0.1", port: 54321, user: "app", password: pw, database: "shop", tls: tls, mongoURI: uri, authSource: "admin")
        }
        func read(_ name: String) -> String { (try? String(contentsOf: record.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        func runBackup(_ tool: DumpTools.Tool, _ t: DumpTools.Target) -> (ToolRunner.Result?, DumpTools.Invocation?, URL) {
            let out = root.appendingPathComponent("stub-\(tool.rawValue).bak")
            let found = DumpTools.Found(tool: tool, path: folder.appendingPathComponent(tool.rawValue).path, version: "", major: nil,
                                        mariaDB: tool == .mariadbDump)
            guard let inv = try? DumpTools.backup(found, t), let sink = try? BackupSink(target: out, gzip: false) else { return (nil, nil, out) }
            let r = try? ToolRunner.run(inv, output: sink, input: nil, counters: BackupCounters())
            if r?.status == 0 { try? sink.finish() } else { sink.abandon() }
            DumpTools.cleanUp(inv)
            return (r, inv, out)
        }

        // PostgreSQL: the password only in PGPASSWORD.
        let (pr, pinv, pout) = runBackup(.pgDump, target(.postgres, tls: true))
        let pargv = read("argv"), penv = read("env")
        check(pr?.status == 0 && (try? String(contentsOf: pout, encoding: .utf8)) == "STUB-BACKUP", "tools stub: pg_dump ran and its output is the backup file")
        check(!pargv.contains(pw) && pargv.contains("--format=custom") && pargv.contains("--no-password") && pargv.contains("--port=54321")
              && pargv.contains("--dbname=shop"), "tools stub: pg_dump arguments without the password")
        let pwLines = penv.split(separator: "\n").filter { $0.contains(pw) }
        check(pwLines == ["PGPASSWORD=\(pw)"] && penv.contains("PGSSLMODE=verify-full") && !penv.contains(SSHTunnel.askpassSecretVar),
              "tools stub: the password reaches pg_dump only as PGPASSWORD, TLS as PGSSLMODE=verify-full (certificate checked) (\(pwLines.count) lines carry it)")
        check(pr?.lastLines.contains { $0.contains(pw) } == false && pr?.lastLines.contains { $0.contains("********") } == true,
              "tools stub: the password is masked in what the tool prints")
        check(pinv.map { !$0.arguments.joined().contains(pw) } ?? false, "tools: the pg_dump invocation carries no password in its arguments")

        // MySQL: an option file, 0600, first argument, removed afterwards.
        let (mr, minv, _) = runBackup(.mysqldump, target(.mysql))
        let margv = read("argv").split(separator: "\n").map(String.init)
        let file = minv?.tempFiles.first
        check(mr?.status == 0 && margv.first?.hasPrefix("--defaults-extra-file=") == true && !margv.joined().contains(pw)
              && margv.contains("--single-transaction") && margv.contains("--set-gtid-purged=OFF") && margv.suffix(2) == ["--", "shop"],
              "tools stub: mysqldump gets the option file first, no password in its arguments (\(margv.prefix(3)))")
        check(read("perm").trimmingCharacters(in: .whitespacesAndNewlines) == "600" && read("file").contains("password=")
              && !read("env").contains(pw), "tools stub: the option file is 0600 and holds the password; the environment does not")
        check(file.map { !fm.fileExists(atPath: $0.path) && !fm.fileExists(atPath: $0.deletingLastPathComponent().path) } ?? false,
              "tools stub: the option file and its folder are removed afterwards")
        check(DumpTools.optionFileText(password: "a\"b\\c") == "[client]\npassword=\"a\\\"b\\\\c\"\n", "tools: option file quoting")

        // MariaDB: its TLS switches.
        _ = runBackup(.mariadbDump, target(.mariadb, tls: true))
        let rargv = read("argv")
        check(rargv.contains("--ssl\n") && rargv.contains("--ssl-verify-server-cert\n") && !rargv.contains("--skip-ssl-verify-server-cert") && !rargv.contains("--set-gtid-purged") && !rargv.contains(pw),
              "tools stub: mariadb-dump with TLS (--ssl, certificate checked), no GTID option")

        // MongoDB: --config with the password, or with the whole connection string.
        _ = runBackup(.mongodump, target(.mongo))
        let gargv = read("argv")
        check(!gargv.contains(pw) && gargv.contains("--username=app") && gargv.contains("--config=") && read("file").hasPrefix("password: '")
              && read("perm").trimmingCharacters(in: .whitespacesAndNewlines) == "600" && gargv.contains("--archive"),
              "tools stub: mongodump gets the password in a 0600 --config file")
        let uri = "mongodb://app:\(pw.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)@db.example.test/?authSource=admin"
        let (ur, _, _) = runBackup(.mongodump, target(.mongo, uri: uri))
        check(!read("argv").contains("mongodb://") && read("file").hasPrefix("uri: '") && ur?.lastLines.contains { $0.contains("mongodb://app:") && !$0.contains("********") } == false,
              "tools stub: a connection string goes in the --config file, and is masked when the tool prints it")

        // Restore: the file on stdin (gzip decompressed), --nsFrom/--nsTo for another database, --drop only when asked.
        let gz = root.appendingPathComponent("restore-in.archive.gz")
        if let s = try? BackupSink(target: gz, gzip: true) { try? s.write("ARCHIVE-BYTES"); try? s.finish() }
        let found = DumpTools.Found(tool: .mongorestore, path: folder.appendingPathComponent("mongorestore").path, version: "", major: nil, mariaDB: false)
        if let inv = try? DumpTools.restore(found, target(.mongo), dropExisting: false, sourceDatabase: "old") {
            let r = try? ToolRunner.run(inv, output: nil, input: gz, counters: BackupCounters())
            DumpTools.cleanUp(inv)
            let a = read("argv")
            check(r?.status == 0 && read("stdin") == "ARCHIVE-BYTES" && a.contains("--nsFrom=old.*") && a.contains("--nsTo=shop.*") && !a.contains("--drop"),
                  "tools stub: mongorestore reads the decompressed file on stdin, renamed into the target database, no --drop")
        }
        let pgr = DumpTools.Found(tool: .pgRestore, path: folder.appendingPathComponent("pg_restore").path, version: "", major: 18, mariaDB: false)
        if let inv = try? DumpTools.restore(pgr, target(.postgres), dropExisting: true, sourceDatabase: nil) {
            check(inv.arguments.contains("--clean") && inv.arguments.contains("--if-exists") && inv.arguments.contains("--single-transaction")
                  && inv.arguments.contains("--exit-on-error") && inv.environment["PGPASSWORD"] == pw, "tools: pg_restore drops first only when asked, in one transaction")
        }
        // A failing tool: non-zero exit is a failure with its message; the partial file goes.
        let failing = root.appendingPathComponent("failing")
        stub(failing, "pg_dump", body: "printf 'half a dump'\necho 'pg_dump: error: connection to server failed' >&2\nexit 3\n")
        let ff = DumpTools.Found(tool: .pgDump, path: failing.appendingPathComponent("pg_dump").path, version: "", major: nil, mariaDB: false)
        let fout = root.appendingPathComponent("failed.dump")
        if let inv = try? DumpTools.backup(ff, target(.postgres)), let sink = try? BackupSink(target: fout, gzip: false) {
            let r = try? ToolRunner.run(inv, output: sink, input: nil, counters: BackupCounters())
            if r?.status == 0 { try? sink.finish() } else { sink.abandon() }
            check(r?.status == 3 && r?.lastLines.last?.contains("connection to server failed") == true && !fm.fileExists(atPath: fout.path)
                  && !fm.fileExists(atPath: sink.partial.path), "tools stub: a non-zero exit fails with the tool's message and leaves no file (\(r?.status ?? -1))")
        }
        // Cancel: a tool that would run for a minute is stopped (through its supervisor) and leaves nothing.
        let slow = root.appendingPathComponent("slow")
        stub(slow, "pg_dump", body: "printf 'partial'\nsleep 60\n")
        let counters = BackupCounters()
        let sf = DumpTools.Found(tool: .pgDump, path: slow.appendingPathComponent("pg_dump").path, version: "", major: nil, mariaDB: false)
        let cout = root.appendingPathComponent("cancelled.dump")
        if let inv = try? DumpTools.backup(sf, target(.postgres)), let sink = try? BackupSink(target: cout, gzip: false) {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { counters.cancel() }
            let begun = Date()
            let r = try? ToolRunner.run(inv, output: sink, input: nil, counters: counters)
            sink.abandon()
            check(r?.cancelled == true && Date().timeIntervalSince(begun) < 10 && !fm.fileExists(atPath: cout.path)
                  && !fm.fileExists(atPath: sink.partial.path),
                  "tools stub: Cancel stops the tool and what it started within seconds and leaves no file (\(r.map { "\($0.cancelled)" } ?? "nil"), \(Int(Date().timeIntervalSince(begun))) s)")
        }
        // The same, as the backup job runs it: through onBlockingThread from main-actor code, Cancel from the main
        // thread while the tool runs. The main thread stays free meanwhile (the wait below runs its run loop).
        let counters2 = BackupCounters()
        let cout2 = root.appendingPathComponent("cancelled-async.dump")
        if let inv = try? DumpTools.backup(sf, target(.postgres)), let sink = try? BackupSink(target: cout2, gzip: false) {
            let begun = Date()
            let r = SelfTestBackup.wait(20) { () -> ToolRunner.Result? in
                Task { @MainActor in try? await Task.sleep(nanoseconds: 1_000_000_000); counters2.cancel() }
                return try? await onBlockingThread { try ToolRunner.run(inv, output: sink, input: nil, counters: counters2) }
            } ?? nil
            sink.abandon()
            check(r?.cancelled == true && Date().timeIntervalSince(begun) < 10 && !fm.fileExists(atPath: cout2.path),
                  "tools stub: run through onBlockingThread, Cancel still stops the tool within seconds (\(r.map { "\($0.cancelled)" } ?? "nil"), \(Int(Date().timeIntervalSince(begun))) s)")
        }
        check(ToolRunner.environment(DumpTools.Invocation(executable: "x", arguments: [], environment: ["PGPASSWORD": "a"]),
                                     base: ["PGPASSWORD": "old", "MYSQL_PWD": "x", SSHTunnel.askpassSecretVar: "s", "HOME": "/h"])
              == ["PGPASSWORD": "a", "HOME": "/h"], "tools: the tool's environment drops other passwords and the SSH helper's variables")
    }

    // MARK: SQLite round trip

    static func sqliteExec(_ path: String, _ sql: String) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { return "open" }
        defer { sqlite3_close(db) }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK { let m = err.map { String(cString: $0) }; sqlite3_free(err); return m ?? "error" }
        return nil
    }

    /// Every table's rows (hex for blobs) and the schema, hashed.
    static func sqliteDigest(_ path: String) -> String {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return "" }
        defer { sqlite3_close(db) }
        var h = SHA256()
        func each(_ sql: String, _ row: (OpaquePointer) -> Void) {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
            while sqlite3_step(st) == SQLITE_ROW { row(st!) }
            sqlite3_finalize(st)
        }
        var tables: [String] = []
        each("SELECT type, name, sql FROM sqlite_master ORDER BY type, name") { st in
            let t = String(cString: sqlite3_column_text(st, 0)), n = String(cString: sqlite3_column_text(st, 1))
            let sql = sqlite3_column_text(st, 2).map { String(cString: $0) } ?? ""
            h.update(data: Data("\(t)|\(n)|\(sql)\n".utf8))
            if t == "table" && !n.hasPrefix("sqlite_") { tables.append(n) }
        }
        for t in tables {
            each("SELECT * FROM \"\(t)\" ORDER BY rowid") { st in
                for i in 0..<sqlite3_column_count(st) {
                    let type = sqlite3_column_type(st, i)
                    var cell = "\(type):"
                    if type == SQLITE_BLOB {
                        let n = Int(sqlite3_column_bytes(st, i))
                        if let p = sqlite3_column_blob(st, i) { h.update(data: Data(bytes: p, count: n)) }
                        cell += "\(n)"
                    } else if type != SQLITE_NULL {
                        cell += String(cString: sqlite3_column_text(st, i))
                    }
                    h.update(data: Data((cell + "|").utf8))
                }
            }
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    private static func sqlite(_ root: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let src = root.appendingPathComponent("source.sqlite").path
        let dst = root.appendingPathComponent("restored.sqlite").path
        fm.createFile(atPath: src, contents: nil)
        fm.createFile(atPath: dst, contents: nil)
        let blob = (0..<200_000).map { String(format: "%02x", ($0 * 31 + 7) % 256) }.joined()
        let setup = """
            PRAGMA foreign_keys = ON;
            CREATE TABLE z_customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, note TEXT);
            CREATE TABLE a_orders (id INTEGER PRIMARY KEY AUTOINCREMENT, customer INTEGER REFERENCES z_customers(id), total REAL, data BLOB);
            CREATE INDEX a_orders_customer ON a_orders(customer);
            CREATE VIEW v_totals AS SELECT c.name, sum(o.total) AS spent FROM z_customers c JOIN a_orders o ON o.customer = c.id GROUP BY c.name;
            CREATE TRIGGER t_note AFTER INSERT ON a_orders BEGIN UPDATE z_customers SET note = 'ordered; again' WHERE id = NEW.customer; END;
            INSERT INTO z_customers VALUES (1, 'Núria ''la'' \\ 👋', NULL), (2, 'line
            break', 'x');
            INSERT INTO a_orders (customer, total, data) VALUES (1, 12.5, X'\(blob)'), (2, -0.000001, NULL), (1, 1e300, X'');
            WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < 5000)
              INSERT INTO a_orders (customer, total) SELECT 1 + n % 2, n * 1.5 FROM s;
            DELETE FROM a_orders WHERE id > 4990;
            """
        check(sqliteExec(src, setup) == nil, "sqlite round trip: source database made")
        var c = ConnectionConfig()
        c.name = "Selftest SQLite"; c.kind = .sqlite; c.filePath = src
        let out = root.appendingPathComponent(BackupNaming.defaultName(connection: c.name, database: "main", ext: "sqlite"))
        let counters = BackupCounters()
        let r = wait(60) { await BackupJob.backup(BackupRequest(config: c, database: "", engine: .builtIn, tool: nil, gzip: false, target: out), counters: counters) }
        let finished: Bool = { if case .finished? = r?.ending { return true }; return false }()
        check(finished && fm.fileExists(atPath: out.path) && r?.report.tables == 2 && r?.report.views == 1 && r?.report.triggers == 1,
              "sqlite backup: VACUUM INTO wrote a copy (\(r?.report.tables ?? -1) tables, \(r?.report.views ?? -1) view, \(r?.report.triggers ?? -1) trigger; \(r.map { "\($0.ending)" } ?? "timed out"))")
        check(BackupFileKind.recognise(BackupSource.peek(out)?.bytes ?? []) == .sqliteFile, "sqlite backup: the file is recognised as a SQLite database")
        check(sqliteDigest(out.path) == sqliteDigest(src), "sqlite backup: the copy has the same schema and rows")
        var d = c; d.filePath = dst; d.name = "Selftest SQLite restored"
        _ = sqliteExec(dst, "CREATE TABLE junk (x); INSERT INTO junk VALUES (1);")
        let rr = wait(60) { await BackupJob.restore(RestoreRequest(config: d, database: "", file: out, fileKind: .sqliteFile, engine: .builtIn), counters: BackupCounters()) }
        let restored: Bool = { if case .finished? = rr?.ending { return true }; return false }()
        check(restored && sqliteDigest(dst) == sqliteDigest(src), "sqlite restore: the backup API copied it over the database; schema and every row equal, the old table gone")
        // A .sql file into SQLite runs in one transaction: a failing statement leaves nothing behind.
        let bad = root.appendingPathComponent("bad.sql")
        try? "CREATE TABLE ok1 (a);\nINSERT INTO ok1 VALUES ('x;y');\nCREATE TRIGGER tr AFTER INSERT ON ok1 BEGIN SELECT 1; SELECT 2; END;\nINSERT INTO missing VALUES (1);\n".write(to: bad, atomically: true, encoding: .utf8)
        let before = sqliteDigest(dst)
        let br = wait(60) { await BackupJob.restore(RestoreRequest(config: d, database: "", file: bad, fileKind: .foreignSQL, engine: .builtIn), counters: BackupCounters()) }
        let failedAt4: Bool = { if case .failed? = br?.ending { return br?.errorLine == 4 && br?.rolledBack == true && br?.statements == 3 }; return false }()
        check(failedAt4 && sqliteDigest(dst) == before, "sqlite restore of a .sql file: the error names line 4, after 3 statements, and everything is rolled back")
        check(!((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).contains { $0.hasSuffix(".niu-partial") }, "backup: no partial files left behind")
    }
}
