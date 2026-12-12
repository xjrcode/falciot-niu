import Foundation

/// Query history and saved queries: the password masking, the history file (cap, repeats, off, clear, a file that
/// does not read) and the saved-query file (unique names, rename, duplicate, delete). Part of `--selftest`.
enum SelfTestHistory {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        mask(check)
        history(dir, check)
        saved(dir, check)
    }

    // MARK: masking

    private static func mask(_ check: (Bool, String) -> Void) {
        let P = SQLHistoryMask.placeholder
        func eq(_ sql: String, _ want: String, _ what: String) {
            let got = SQLHistoryMask.mask(sql)
            check(got == want, "history mask: \(what)" + (got == want ? "" : " — got: \(got)"))
            check(SQLHistoryMask.mask(got) == got, "history mask: \(what) (masking again changes nothing)")
        }
        func hides(_ sql: String, _ secret: String, _ what: String) {
            let got = SQLHistoryMask.mask(sql)
            check(!got.contains(secret), "history mask: \(what)" + (got.contains(secret) ? " — got: \(got)" : ""))
        }

        // Statements that carry a password.
        eq("CREATE USER bob WITH PASSWORD 'pä55''word'", "CREATE USER bob WITH PASSWORD '\(P)'", "CREATE USER … PASSWORD (doubled quote)")
        eq("ALTER ROLE app PASSWORD 'x1' VALID UNTIL '2030-01-01'", "ALTER ROLE app PASSWORD '\(P)' VALID UNTIL '\(P)'",
           "ALTER ROLE masks every literal after PASSWORD")
        eq("ALTER USER 'app'@'%' IDENTIFIED BY 'Secr3t!'", "ALTER USER 'app'@'%' IDENTIFIED BY '\(P)'", "MySQL IDENTIFIED BY")
        eq("CREATE USER 'a'@'h' IDENTIFIED WITH caching_sha2_password BY 'zz'", "CREATE USER 'a'@'h' IDENTIFIED WITH caching_sha2_password BY '\(P)'",
           "IDENTIFIED WITH plugin BY")
        eq("SET PASSWORD FOR 'app'@'%' = 'n3w'", "SET PASSWORD FOR '\(P)'@'\(P)' = '\(P)'", "SET PASSWORD (account quoted after the word too)")
        eq("set password = PASSWORD('old')", "set password = PASSWORD('\(P)')", "lower case and PASSWORD() function")
        eq("CREATE LOGIN app WITH PASSWORD = N'Sql$erver1'", "CREATE LOGIN app WITH PASSWORD = N'\(P)'", "SQL Server N'' literal")
        eq("CREATE ROLE r PASSWORD \"dq\"", "CREATE ROLE r PASSWORD \"\(P)\"", "double-quoted value")
        eq("CREATE USER u PASSWORD $pw$dollar'quoted$pw$", "CREATE USER u PASSWORD $pw$\(P)$pw$", "dollar-quoted value")
        eq("CREATE USER u PASSWORD $$x$$", "CREATE USER u PASSWORD $$\(P)$$", "empty-tag dollar quote")
        eq("ALTER USER x IDENTIFIED BY 'a\\'b'", "ALTER USER x IDENTIFIED BY '\(P)'", "backslash-escaped quote inside the value")
        eq("CREATE SERVER s FOREIGN DATA WRAPPER postgres_fdw OPTIONS (host 'h'); CREATE USER MAPPING FOR me SERVER s OPTIONS (user 'u', password 'p')",
           "CREATE SERVER s FOREIGN DATA WRAPPER postgres_fdw OPTIONS (host 'h'); CREATE USER MAPPING FOR me SERVER s OPTIONS (user 'u', password '\(P)')",
           "only the statement with the word is masked")
        eq("CHANGE REPLICATION SOURCE TO SOURCE_HOST='h', SOURCE_PASSWORD='rp'", "CHANGE REPLICATION SOURCE TO SOURCE_HOST='h', SOURCE_PASSWORD='\(P)'",
           "SOURCE_PASSWORD = value")
        eq("CREATE SECRET s (TYPE s3, KEY_ID 'k', SECRET 'abc')", "CREATE SECRET s (TYPE s3, KEY_ID '\(P)', SECRET '\(P)')", "SECRET word")

        // Several statements, comments, statements that are not about passwords.
        eq("SELECT 'a'; ALTER USER u PASSWORD 'b'; SELECT 'c'", "SELECT 'a'; ALTER USER u PASSWORD '\(P)'; SELECT 'c'", "multi-statement script")
        eq("SELECT name, 'x' FROM users WHERE id = 1", "SELECT name, 'x' FROM users WHERE id = 1", "plain SQL is unchanged")
        eq("SELECT password_hash FROM users WHERE email = 'a@b.c'", "SELECT password_hash FROM users WHERE email = '\(P)'",
           "a column named like a password masks the literals after it")
        eq("UPDATE users SET \"password\" = 'x' WHERE id = 2", "UPDATE users SET \"password\" = '\(P)' WHERE id = 2", "quoted password column")
        eq("UPDATE t SET `passwd` = 'x'", "UPDATE t SET `passwd` = '\(P)'", "backquoted passwd column")
        eq("-- set the password\nSELECT 1", "-- set the password\nSELECT 1", "a comment that names passwords and has no value")
        eq("SELECT 1 -- password=hunter2\n", "SELECT 1 -- password=\(P)\n", "password= in a comment")
        eq("/* pwd: hunter2 */ SELECT 1", "/* pwd: \(P) */ SELECT 1", "pwd: in a block comment")
        eq("SELECT 1;\n--password 'x'", "SELECT 1;\n--\(P)", "MySQL runs --x as code: unsure, the rest is hidden")

        // Connection strings and URLs.
        eq("SELECT dblink_connect('host=db port=5432 user=app password=s3cr3t dbname=shop')",
           "SELECT dblink_connect('host=db port=5432 user=app password=\(P) dbname=shop')", "libpq key=value string")
        eq("SELECT * FROM dblink('postgresql://app:s3cr3t@db:5432/shop', 'select 1')",
           "SELECT * FROM dblink('postgresql://app:\(P)@db:5432/shop', 'select 1')", "URL with user:password@")
        eq("SELECT 'mysql://root:p@ss@word@db/x'", "SELECT 'mysql://root:\(P)@db/x'", "a password that holds @ (up to the last @)")
        eq("SELECT 'https://example.test/path?x=1'", "SELECT 'https://example.test/path?x=1'", "a URL without a password is unchanged")
        eq("SELECT 'Driver={SQL Server};Server=s;Uid=u;Pwd={a;b}'", "SELECT 'Driver={SQL Server};Server=s;Uid=u;Pwd={\(P)}'", "ODBC Pwd={…}")
        eq("SELECT 'Server=s;User Id=u;Password=abc;'", "SELECT 'Server=s;User Id=u;Password=\(P);'", "ADO Password=…;")
        eq("INSERT INTO cfg VALUES ('{\"user\": \"u\", \"password\": \"pw1\"}')", "INSERT INTO cfg VALUES ('{\"user\": \"u\", \"password\": \"\(P)\"}')",
           "JSON \"password\": \"…\"")
        eq("SELECT $q$host=h password=dd$q$", "SELECT $q$host=h password=\(P)$q$", "a key=value string in dollar quotes")
        eq("SELECT x::text FROM t", "SELECT x::text FROM t", "a cast is not a key: value")

        // Where the scanner cannot be sure: everything from the word on.
        eq("DO $$BEGIN EXECUTE 'ALTER ROLE r PASSWORD ''x'''; END$$", "DO $$BEGIN EXECUTE 'ALTER ROLE r \(P)", "PASSWORD inside a string run as code")
        eq("SELECT 'it''s the password'", "SELECT 'it''s the \(P)", "the word inside an ordinary literal hides the rest")
        hides("SELECT 'unterminated, password 'x", "x", "an unterminated literal")
        hides("ALTER USER u PASSWORD 'never closed", "never closed", "a value that is never closed")
        hides("alter user u identified by \n  'multi\nline'", "multi", "a value on its own lines")

        // The error message of a statement with a password.
        let err = SQLHistoryMask.maskError("syntax error near 'hunter2' at line 1", of: "ALTER USER u IDENTIFIED BY 'hunter2' x")
        check(!err.contains("hunter2"), "history mask: a value quoted back by the server's error is hidden there too")
        check(SQLHistoryMask.maskError("relation \"t\" does not exist", of: "SELECT * FROM t") == "relation \"t\" does not exist",
              "history mask: other errors are unchanged")
        check(SQLHistoryMask.looksSecret("ALTER USER u PASSWORD 'x'") && !SQLHistoryMask.looksSecret("SELECT 1"),
              "history mask: looksSecret tells which text carries a password")
    }

    // MARK: history store

    @MainActor
    private static func history(_ dir: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let folder = dir.appendingPathComponent("history-test", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("history.json")

        let h = QueryHistoryStore(file: file, cap: 5)
        check(h.entries.isEmpty && h.notice == nil, "history: no file, empty, nothing to say")
        h.record(sql: "  SELECT 1  ", connection: "Shop", connectionID: "A", database: "shop", millis: 3, rows: 1, error: nil)
        h.record(sql: "SELECT 1", connection: "Shop", connectionID: "A", database: "shop", millis: 4, rows: 1, error: nil)
        check(h.entries.count == 1 && h.entries[0].runs == 2 && h.entries[0].millis == 4, "history: the same statement right after itself is kept once")
        h.record(sql: "SELECT 1", connection: "Shop", connectionID: "A", database: "other", millis: 1, rows: 1, error: nil)
        check(h.entries.count == 2, "history: the same text on another database is another entry")
        h.record(sql: "ALTER USER u PASSWORD 'hunter2'", connection: "Shop", connectionID: "A", database: "shop", millis: 1, rows: nil,
                 error: "near 'hunter2'")
        h.flush()
        let raw = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(!raw.isEmpty && !raw.contains("hunter2"), "history: the password is masked on disk, the error included")
        check(h.entries.last?.sql.contains("hunter2") == false, "history: the password is masked in memory (the panel)")
        let perms = (try? fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0
        check(perms == 0o600, "history: the file is the owner's only (0600)")
        let tmps = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".tmp") }
        check(tmps.isEmpty, "history: the atomic write leaves no temporary file")

        // The writer (an actor on its own queue) keeps the order of the saves: the last state is the one on disk.
        for i in 0..<200 { h.record(sql: "SELECT \(i) AS ordered", connection: "Shop", connectionID: "A", database: "o", millis: 1, rows: 1, error: nil) }
        h.flush()
        check(QueryHistoryStore(file: file).entries.last?.sql == "SELECT 199 AS ordered", "history: 200 saves in a row reach the disk in order (the last one is the file)")
        for i in 0..<6 { h.record(sql: "SELECT \(i)", connection: "Other", connectionID: "B", database: "x", millis: 1, rows: 1, error: nil) }
        check(h.entries.count == 5 && h.entries.first?.sql == "SELECT 1" && h.entries.last?.sql == "SELECT 5",
              "history: over the cap, the oldest go")
        check(h.list().first?.sql == "SELECT 5", "history: listed newest first")
        check(h.list(search: "select 3").count == 1 && h.list(connectionID: "B").count == 5 && h.list(connectionID: "A").isEmpty,
              "history: search and filter by connection")

        h.enabled = false
        h.record(sql: "SELECT 'off'", connection: "Other", connectionID: "B", database: "x", millis: 1, rows: 1, error: nil)
        check(!h.entries.contains { $0.sql.contains("off") }, "history: switched off, nothing is recorded")
        h.enabled = true
        h.record(sql: "SELECT 'a'", connection: "Shop", connectionID: "A", database: "shop", millis: 1, rows: 1, error: nil)
        h.clear(connectionID: "B")
        check(h.entries.count == 1 && h.entries[0].connectionID == "A", "history: clear one connection keeps the others")
        if let id = h.entries.first?.id { h.delete(id) }
        check(h.entries.isEmpty, "history: delete one entry")
        h.record(sql: "SELECT 'kept'", connection: "Shop", connectionID: "A", database: "shop", millis: 1, rows: 1, error: nil)
        h.flush()
        let again = QueryHistoryStore(file: file, cap: 5)
        check(again.entries.count == 1 && again.entries[0].sql == "SELECT 'kept'", "history: read back after a restart")
        again.clear()
        again.flush()
        check(QueryHistoryStore(file: file).entries.isEmpty, "history: clear all is saved")

        // A file that does not read: moved aside, empty, said once, and the next save works.
        try? Data("{ not json".utf8).write(to: file)
        let broken = QueryHistoryStore(file: file)
        let aside = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("history.corrupt-") }
        check(broken.entries.isEmpty && broken.notice != nil && aside.count == 1, "history: a corrupt file is moved aside and the store starts empty")
        broken.record(sql: "SELECT 2", connection: "S", connectionID: nil, database: "", millis: 1, rows: 1, error: nil)
        broken.flush()
        check(QueryHistoryStore(file: file).entries.count == 1, "history: after a corrupt file, new entries are saved")
        try? Data("[1, 2]".utf8).write(to: file)
        check(QueryHistoryStore(file: file).entries.isEmpty, "history: a file of the wrong shape is handled the same way")

        // Nowhere to write: no crash, one notice.
        let blocked = folder.appendingPathComponent("blocked", isDirectory: false)
        try? Data("x".utf8).write(to: blocked)
        let nowhere = QueryHistoryStore(file: blocked.appendingPathComponent("history.json"))
        nowhere.record(sql: "SELECT 1", connection: "S", connectionID: nil, database: "", millis: 1, rows: 1, error: nil)
        nowhere.flush()
        let until = Date().addingTimeInterval(3)
        while nowhere.notice == nil && Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        check(nowhere.notice != nil, "history: a write that fails is said, without stopping anything")
        try? fm.removeItem(at: folder)
    }

    // MARK: saved queries

    @MainActor
    private static func saved(_ dir: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let folder = dir.appendingPathComponent("saved-test", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("saved-queries.json")
        let s = SavedQueryStore(file: file)
        let a = try? s.add(name: " Top customers ", group: "Reports", sql: "SELECT 1", connectionID: "A", connectionName: "Shop")
        check(a?.name == "Top customers" && a?.group == "Reports", "saved: name and group are trimmed")
        var dup: Error?
        do { try s.add(name: "top CUSTOMERS", group: "reports", sql: "x") } catch { dup = error }
        check((dup as? SavedQueryStore.Problem) == .duplicate(name: "top CUSTOMERS", group: "reports"), "saved: a name used in the group is refused")
        check((dup as? LocalizedError)?.errorDescription?.isEmpty == false, "saved: the refusal says why")
        check((try? s.add(name: "Top customers", group: "", sql: "SELECT 2")) != nil, "saved: the same name in another group is allowed")
        var empty: Error?
        do { try s.add(name: "  ", sql: "x") } catch { empty = error }
        check((empty as? SavedQueryStore.Problem) == .emptyName, "saved: an empty name is refused")
        if let a {
            let copy = try? s.duplicate(a.id)
            let copy2 = try? s.duplicate(a.id)
            check(copy?.name == String(format: L("%@ copy"), "Top customers") && copy2?.name == String(format: L("%@ copy"), "Top customers") + " 2"
                  && copy?.group == "Reports" && copy?.connectionID == "A", "saved: duplicate takes a free name in the same group")
            var clash: Error?
            do { try s.update(a.id, name: copy?.name ?? "", group: "Reports", connectionID: nil, connectionName: nil) } catch { clash = error }
            check(clash != nil, "saved: rename onto a used name is refused")
            try? s.update(a.id, name: "Best customers", group: "Sales", connectionID: nil, connectionName: "Shop")
            try? s.setSQL(a.id, "SELECT 'new' -- password=keepme")
            let now = s.queries.first { $0.id == a.id }
            check(now?.name == "Best customers" && now?.group == "Sales" && now?.connectionID == nil && now?.connectionName == nil
                  && now?.sql == "SELECT 'new' -- password=keepme", "saved: rename, regroup, unbind and overwrite the text (no masking)")
            if let c = copy2 { s.delete(c.id) }
        }
        check(s.list().map(\.group) == ["", "Reports", "Sales"] && s.list(search: "best").count == 1 && s.groups == ["Reports", "Sales"],
              "saved: listed by group then name, searchable")
        s.flush()
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(text.contains("\n") && text.contains("\"name\" : \"Best customers\""), "saved: the file is readable JSON")
        check(SavedQueryStore(file: file).queries.count == s.queries.count, "saved: read back after a restart")
        try? Data("garbage".utf8).write(to: file)
        let broken = SavedQueryStore(file: file)
        check(broken.queries.isEmpty && broken.notice != nil, "saved: a corrupt file is moved aside and said once")
        try? fm.removeItem(at: folder)
    }
}
