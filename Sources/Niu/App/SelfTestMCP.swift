import Foundation

/// Checks of the MCP server.
///
/// Always: the read-only classifier, the HTTP gate (token, Origin, Host, method) and that `list_connections` gives
/// away no secret. With `NIU_MCP_TEST=1`: a real server on a free loopback port, a SQLite file and connections
/// in the self-test's own profile, and real HTTP requests. With `NIU_MCP_PG_URL=postgres://user:pw@host:port/db`
/// as well: the same against that PostgreSQL server (use a throwaway one: the test creates and drops objects named
/// `niu_mcp_*`).
enum SelfTestMCP {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        SelfTestConcurrency.run(check)
        classifier(check)
        gate(check)
        secrets(check)
        if ProcessInfo.processInfo.environment["NIU_MCP_TEST"] == "1" { live(check) }
    }

    // MARK: classifier

    private static func classifier(_ check: (Bool, String) -> Void) {
        let pg = SQLDialect.postgres, my = SQLDialect.mysql, lite = SQLDialect.sqlite, ms = SQLDialect.sqlserver, bq = SQLDialect.bigquery
        let reads: [(String, SQLDialect)] = [
            ("SELECT 1", pg), ("select 1;", pg), ("select * from t where name = 'a;b'", pg),
            ("  -- comment; DELETE\nSELECT 1;", pg), ("/* delete from t; */ SELECT 1", pg),
            ("(SELECT 1) UNION (SELECT 2)", pg), ("((select 1))", lite), ("WITH x AS (SELECT 1) SELECT * FROM x", pg),
            ("with recursive r(n) as (select 1 union all select n + 1 from r where n < 5) select * from r", pg),
            ("SELECT 'drop table x; delete from y' AS s", pg), ("SELECT \"update\", \"delete\" FROM t", pg),
            ("SELECT `insert` FROM t", my), ("SELECT [order], [delete] FROM t", ms), ("EXPLAIN SELECT * FROM t", pg),
            ("EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM t", pg), ("SHOW TABLES", my), ("show server_version", pg),
            ("DESCRIBE t", my), ("PRAGMA table_info(t)", lite), ("PRAGMA main.index_list('t')", lite), ("PRAGMA user_version", lite),
            ("SELECT REPLACE(name, 'a', 'b') FROM t", my), ("SELECT $$; DELETE FROM t$$", pg), ("SELECT $tag$ ' ; drop $tag$", pg),
            ("VALUES (1), (2)", pg), ("TABLE t", pg), ("SELECT * FROM t WHERE last_update > now() AND updated_at IS NULL", pg),
            ("SELECT 'it''s'", pg), ("SELECT 'it''s'", my), ("SELECT 1 -- trailing comment", pg),
            ("SELECT 1 -- trailing comment", my), ("select count(*) from `orders` o join users u on u.id = o.user_id", my),
            ("SELECT TOP 10 * FROM dbo.t WHERE x = N'é'", ms), ("SELECT * FROM `project.dataset.table` LIMIT 5", bq),
            ("SELECT a FROM t ORDER BY a DESC", pg), ("SELECT 1.5e3, .5, 0x1F", my),
        ]
        var failedReads: [String] = []
        for (sql, d) in reads where !SQLReadOnly.check(sql, dialect: d).readOnly {
            failedReads.append("\(sql) → \(SQLReadOnly.check(sql, dialect: d).reason)")
        }
        check(failedReads.isEmpty, "read-only check accepts \(reads.count) reads" + (failedReads.isEmpty ? "" : ": " + failedReads.joined(separator: " | ")))

        // Reads that are refused on purpose: another server setting could read their quotes or comments differently.
        let ambiguous: [(String, SQLDialect)] = [("/* a /* nested */ b */ SELECT 1", pg), ("SELECT E'a\\'b'", pg), ("SELECT 'a\\'b'", my)]
        check(ambiguous.allSatisfy { !SQLReadOnly.check($0.0, dialect: $0.1).readOnly }, "read-only check refuses reads whose quotes or comments are ambiguous")

        let writes: [(String, SQLDialect)] = [
            ("select 1; drop table x", pg), ("SELECT 1;DROP TABLE x", lite), ("DROP TABLE x", pg), ("update t set a = 1", pg),
            ("WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d", pg), ("WITH x AS (SELECT 1) INSERT INTO t SELECT * FROM x", pg),
            ("with x as (select 1) update t set a = 1", pg), ("SELECT * INTO new_t FROM t", pg), ("SELECT * INTO new_t FROM t", ms),
            ("SELECT * FROM t INTO OUTFILE '/tmp/x'", my), ("SELECT 1 INTO @v", my), ("EXPLAIN ANALYZE DELETE FROM t", pg),
            ("EXPLAIN ANALYZE CREATE TABLE x AS SELECT 1", pg), ("EXPLAIN ANALYZE EXECUTE p", pg),
            ("SELECT 1 /* x */ ; INSERT INTO t VALUES (1)", pg), ("SELECT 1 DELETE FROM t", ms), ("SELECT 1 EXEC xp_cmdshell 'dir'", ms),
            ("select 1 where 'x' = 'x;'; drop table t", pg), ("SELECT 'a\\'; DELETE FROM t; --'", pg), ("SELECT 'a\\'; DELETE FROM t; --'", my),
            ("SELECT \"a\\\" ; DELETE FROM t; --\"", my), ("SELECT E'\\''; DELETE FROM t; --'", pg), ("SELECT 1 --x ; DELETE FROM t", my),
            ("SELECT 1 # c ; DELETE FROM t", my), ("SELECT 1 /* a /* b */ ; DELETE FROM t; */", pg), ("/*! DELETE FROM t */ SELECT 1", my),
            ("SELECT /*M! 1; DROP TABLE t */ 1", my), ("SELECT $a$ ; DELETE FROM t; $a$", my), ("SELECT nextval('s')", pg),
            ("SELECT pg_terminate_backend(123)", pg), ("SELECT * FROM dblink('x', 'delete from t') AS r(a int)", pg),
            ("SELECT pg_advisory_lock(1)", pg), ("SELECT * FROM t FOR UPDATE", pg), ("select * from t for share", pg),
            ("SELECT * FROM t FOR KEY SHARE", pg), ("select * from t lock in share mode", my), ("PRAGMA query_only = 0", lite),
            ("PRAGMA query_only(0)", lite), ("PRAGMA journal_mode(WAL)", lite), ("PRAGMA writable_schema", lite),
            ("REPLACE INTO t VALUES (1)", my), ("replace t set a = 1", my), ("", pg), (";", pg), ("-- only a comment", pg),
            ("CALL proc()", my), ("DO $$ BEGIN END $$", pg), ("SELECT 'unterminated", pg), ("SELECT 1 /* open", pg),
            ("SELECT \u{0} 1", pg), ("SELECT r'\\'", bq), ("SELECT '''x'''", bq), ("(DELETE FROM t)", pg),
            ("SHOW TABLES; SHOW DATABASES", my), ("SELECT 1; SELECT 2", pg), ("COPY t TO PROGRAM 'rm -rf /'", pg),
            ("SELECT 1; COPY (SELECT 1) TO '/tmp/x'", pg), ("ATTACH DATABASE 'x.db' AS x", lite), ("VACUUM", lite),
            ("TRUNCATE t", pg), ("GRANT ALL ON t TO u", pg), ("SET search_path = x", pg), ("BEGIN; DELETE FROM t; COMMIT", pg),
            ("SELECT 1 WAITFOR DELAY '00:00:10'", ms), ("MERGE INTO t USING s ON 1=1 WHEN MATCHED THEN DELETE", pg),
            ("SELECT lo_export(1, '/tmp/x')", pg), ("LOAD DATA INFILE 'x' INTO TABLE t", my), ("SELECT get_lock('x', 1)", my),
            ("INSERT INTO t SELECT 1", lite),
        ]
        var passedWrites: [String] = []
        for (sql, d) in writes where SQLReadOnly.check(sql, dialect: d).readOnly { passedWrites.append(sql) }
        check(passedWrites.isEmpty, "read-only check refuses \(writes.count) writes and tricks" + (passedWrites.isEmpty ? "" : ": let through " + passedWrites.joined(separator: " | ")))

        let v = SQLReadOnly.check("  SELECT 1 ;; \n", dialect: .postgres)
        check(v.readOnly && v.statement == "SELECT 1" && v.cursorable, "trailing semicolons removed; plain SELECT goes through a cursor")
        check(!SQLReadOnly.check("SHOW x", dialect: .postgres).cursorable && SQLReadOnly.check("SHOW x", dialect: .postgres).readOnly,
              "SHOW is read-only but not run through a cursor")
        let r = SQLReadOnly.check("select 1; drop table x", dialect: .postgres).reason
        check(r.contains("one statement"), "refusal says why (\(r))")
    }

    // MARK: gate

    private static func gate(_ check: (Bool, String) -> Void) {
        let tok = "tok-123", port = 7398
        func status(_ method: String = "POST", path: String = "/mcp", host: String? = "127.0.0.1:7398", origin: String? = nil,
                    auth: String? = "Bearer tok-123", token: String = "tok-123") -> Int {
            var h: [String: String] = [:]
            if let host { h["host"] = host }
            if let origin { h["origin"] = origin }
            if let auth { h["authorization"] = auth }
            return MCPGate.check(method: method, path: path, headers: h, port: port, token: token)?.status ?? 200
        }
        check(status() == 200 && status(host: "localhost:7398") == 200 && status(path: "/mcp?x=1") == 200, "gate: right token and host pass")
        check(status(origin: "http://127.0.0.1:7398") == 200 && status(origin: "http://localhost:7398") == 200, "gate: own origin passes")
        check(status(host: "evil.example:7398") == 403 && status(host: "127.0.0.1:7399") == 403 && status(host: nil) == 403
              && status(host: "127.0.0.1") == 403, "gate: foreign or missing Host → 403")
        check(status(origin: "http://evil.example") == 403 && status(origin: "null") == 403
              && status(origin: "https://127.0.0.1:7398") == 403 && status(origin: "http://127.0.0.1:7398.evil.example") == 403, "gate: foreign Origin → 403")
        let noAuth = MCPGate.check(method: "POST", path: "/mcp", headers: ["host": "127.0.0.1:7398"], port: port, token: tok)
        check(noAuth?.status == 401 && noAuth?.headers["WWW-Authenticate"] == "Bearer", "gate: missing token → 401 with WWW-Authenticate")
        check(status(auth: "Bearer tok-124") == 401 && status(auth: "Bearer tok-1234") == 401 && status(auth: "Bearer ") == 401
              && status(auth: "tok-123") == 401 && status(auth: "Basic dG9rLTEyMw==") == 401, "gate: wrong token → 401")
        check(status(auth: "Bearer ", token: "") == 401 && status(auth: nil, token: "") == 401, "gate: an empty token never opens it")
        let get = MCPGate.check(method: "GET", path: "/mcp", headers: ["host": "127.0.0.1:7398", "authorization": "Bearer tok-123"], port: port, token: tok)
        check(get?.status == 405 && get?.headers["Allow"] == "POST" && status("DELETE") == 405, "gate: GET → 405")
        check(status(path: "/") == 404 && status(path: "/mcpx") == 404, "gate: other paths → 404")
        check(MCPServer.newToken().count == 64 && MCPServer.newToken() != MCPServer.newToken(), "new tokens are 32 random bytes")
        let twoHosts = Data("POST /mcp HTTP/1.1\r\nHost: evil.example\r\nHost: 127.0.0.1:7398\r\nContent-Length: 0\r\n\r\n".utf8)
        if case .invalid = MCPHTTPConnection.parse(twoHosts) { check(true, "http: two Host headers refused") } else { check(false, "http: two Host headers refused") }
    }

    // MARK: secrets

    private static func secrets(_ check: (Bool, String) -> Void) {
        var pg = ConnectionConfig()
        pg.name = "PG"; pg.kind = .postgres; pg.host = "db.example.test"; pg.user = "app"; pg.password = "pw-SECRET-1"; pg.tag = .production
        pg.ssh = SSHConfig(enabled: true, host: "bastion.example.test", port: 22, user: "deploy", password: "ssh-SECRET-2", useKey: true, keyPath: "/Volumes/Demo/keys/id_SECRET-3")
        var mongo = ConnectionConfig()
        mongo.name = "Mongo"; mongo.kind = .mongo; mongo.password = "pw-SECRET-4"
        mongo.options = ["mongo.uri": "mongodb://u:uri-SECRET-5@h1.example.test:27017,h2.example.test/app?authMechanismProperties=AWS_SESSION_TOKEN:tok-SECRET-6"]
        var bq = ConnectionConfig()
        bq.name = "BQ"; bq.kind = .bigquery; bq.options = ["bigquery.project": "proj", "bigquery.keyFile": "/keys/SECRET-7.json"]
        var redis = ConnectionConfig()
        redis.name = "Redis"; redis.kind = .redis; redis.port = 6379; redis.password = "pw-SECRET-8"
        let out = [pg, mongo, bq, redis].map { MCPTools.describe($0, allowWrites: true) }
        let text = MCPJSON.text(out)
        check(!text.contains("SECRET"), "list_connections: none of 8 planted secrets (passwords, SSH password and key path, Mongo URI, key file) appears")
        check(text.contains("h1.example.test:27017") && text.contains("bastion.example.test") && text.contains("db.example.test"),
              "list_connections: hosts are still shown")
        check(out[0]["read_only"] as? Bool == true && out[3]["read_only"] as? Bool == false, "production is read-only even with writes allowed")
    }

    // MARK: live server

    private final class Box: @unchecked Sendable {   // every field is read and written under `lock`
        let lock = NSLock()
        var done = false
        var status = 0
        var data = Data()
        var headers: [AnyHashable: Any] = [:]
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    @MainActor
    private static func live(_ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        guard let profile = Paths.profile else { check(false, "live MCP test needs the self-test profile"); return }
        let file = profile.appendingPathComponent("mcp-test.sqlite")
        fm.createFile(atPath: file.path, contents: nil)
        let setup = SQLiteDriver(path: file.path)
        do {
            try setup.connect()
            _ = try setup.execute("""
                CREATE TABLE pets (id INTEGER PRIMARY KEY, name TEXT NOT NULL, kind TEXT DEFAULT 'cat');
                CREATE INDEX pets_kind ON pets(kind);
                INSERT INTO pets(name, kind) VALUES ('Mixa', 'cat'), ('Rufus', 'dog'), ('Bolet', 'cat');
                """)
        } catch { check(false, "live: create the SQLite file (\(error))"); return }

        // The second lock on its own: a write that the parser never saw is refused by PRAGMA query_only.
        do {
            let forged = SQLReadOnly.Verdict(readOnly: true, reason: "", statement: "DELETE FROM pets", leading: "SELECT")
            _ = try MCPSQLRunner.run(setup, kind: .sqlite, sql: "DELETE FROM pets", readOnly: forged, limit: 10)
            check(false, "SQLite: query_only refuses a write the parser let through")
        } catch {
            let n = (try? setup.query("SELECT count(*) FROM pets").rows.first?.first ?? nil) ?? nil
            check("\(error)".contains("readonly") && n == "3", "SQLite: query_only refuses a write the parser let through (\(error))")
        }
        _ = try? setup.execute("PRAGMA query_only = 0")
        setup.close()

        let store = ConnectionStore()
        var conn = ConnectionConfig()
        conn.name = "MCP Test SQLite"; conn.kind = .sqlite; conn.filePath = file.path; conn.tag = .development
        var prod = conn
        prod.id = UUID(); prod.name = "MCP Prod SQLite"; prod.tag = .production
        store.upsert(conn); store.upsert(prod)

        var settings = AppSettings()
        settings.mcpEnabled = true; settings.mcpPort = 0; settings.mcpToken = MCPServer.newToken()
        store.settings.mcpAllowWrites = false
        let server = MCPServer()
        server.apply(settings: settings, store: store)
        check(spin(5) { server.running } && server.boundPort > 0, "live: server listening on 127.0.0.1:\(server.boundPort)")
        guard server.running else { return }
        // Without the token, the answer comes as soon as the headers are in: a body announced as 10 MB is never waited for.
        do {
            let raw = Socket(host: "127.0.0.1", port: server.boundPort, timeout: 3)
            try raw.connect()
            try raw.write(Array("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(server.boundPort)\r\nContent-Type: application/json\r\nContent-Length: 10000000\r\n\r\n".utf8))
            let t = Date()
            let first = String(decoding: try raw.readLine(), as: UTF8.self)
            raw.close()
            check(first.hasPrefix("HTTP/1.1 401") && Date().timeIntervalSince(t) < 2,
                  "live: a request without the token is refused after its headers, before its body (\(first))")
        } catch { check(false, "live: a request without the token is refused after its headers (\(error))") }
        do {
            let raw = Socket(host: "127.0.0.1", port: server.boundPort, timeout: 3)
            try raw.connect()
            try raw.write(Array(("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(server.boundPort)\r\nX-Pad: " + String(repeating: "a", count: 70_000)).utf8))
            let first = String(decoding: try raw.readLine(), as: UTF8.self)
            raw.close()
            check(first.hasPrefix("HTTP/1.1 4"), "live: headers longer than 64 KB are refused (\(first))")
        } catch { check(false, "live: headers longer than 64 KB are refused (\(error))") }
        let url = URL(string: "http://127.0.0.1:\(server.boundPort)/mcp")!
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 60
        let http = URLSession(configuration: config)

        func send(_ method: String = "POST", body: Any?, token: String? = settings.mcpToken, headers: [String: String] = [:]) -> (Int, Any?, [AnyHashable: Any]) {
            var req = URLRequest(url: url)
            req.httpMethod = method
            if let body { req.httpBody = try? JSONSerialization.data(withJSONObject: body) }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            let box = Box()
            http.dataTask(with: req) { data, resp, _ in
                box.lock.lock(); defer { box.lock.unlock() }
                box.status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                box.headers = (resp as? HTTPURLResponse)?.allHeaderFields ?? [:]
                box.data = data ?? Data()
                box.done = true
            }.resume()
            _ = spin(90) { box.lock.lock(); defer { box.lock.unlock() }; return box.done }
            return (box.status, box.data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: box.data), box.headers)
        }
        var nextID = 1
        func rpc(_ method: String, _ params: [String: Any] = [:]) -> [String: Any]? {
            nextID += 1
            let (status, json, _) = send(body: ["jsonrpc": "2.0", "id": nextID, "method": method, "params": params])
            return status == 200 ? json as? [String: Any] : nil
        }
        /// (isError, text, parsed JSON of the text)
        func tool(_ name: String, _ args: [String: Any]) -> (Bool, String, [String: Any]) {
            let r = rpc("tools/call", ["name": name, "arguments": args])?["result"] as? [String: Any]
            let text = ((r?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "(no answer)"
            let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
            return (r?["isError"] as? Bool ?? true, text, obj)
        }

        let ini = rpc("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "selftest", "version": "1"]])
        let iniResult = ini?["result"] as? [String: Any]
        check(iniResult?["protocolVersion"] as? String == "2025-06-18" && (iniResult?["serverInfo"] as? [String: Any])?["name"] as? String == "niu",
              "live: initialize")
        check(send(body: ["jsonrpc": "2.0", "method": "notifications/initialized"]).0 == 202, "live: notification → 202")
        let names = ((rpc("tools/list")?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        check(Set(names) == ["list_connections", "list_tables", "describe_table", "run_query", "mongo_find"], "live: tools/list (\(names.joined(separator: ", ")))")

        let (lcErr, lcText, _) = tool("list_connections", [:])
        let lcList = (try? JSONSerialization.jsonObject(with: Data(lcText.utf8))) as? [[String: Any]] ?? []
        check(!lcErr && lcList.contains { $0["name"] as? String == "MCP Test SQLite" && $0["read_only"] as? Bool == true }, "live: list_connections")

        let (lsErr, _, ls) = tool("list_tables", ["connection": "MCP Test SQLite"])
        check(!lsErr && ((ls["tables"] as? [[String: Any]]) ?? []).contains { $0["name"] as? String == "pets" }, "live: list_tables")
        let (dtErr, dtText, dt) = tool("describe_table", ["connection": conn.id.uuidString, "table": "pets"])
        check(!dtErr && (dt["columns"] as? [[String: Any]])?.count == 3 && dt["primary_key"] as? [String] == ["id"]
              && ((dt["indexes"] as? [[String: Any]]) ?? []).contains { $0["name"] as? String == "pets_kind" }, "live: describe_table (\(dtErr ? dtText : "ok"))")

        let (q1Err, q1Text, q1) = tool("run_query", ["connection": "MCP Test SQLite", "sql": "SELECT id, name FROM pets ORDER BY id"])
        check(!q1Err && q1["row_count"] as? Int == 3 && (q1["rows"] as? [[Any]])?.first?.last as? String == "Mixa"
              && q1["read_only"] as? Bool == true && q1["protection"] as? String == "PRAGMA query_only" && q1["elapsed_ms"] != nil,
              "live: run_query SELECT (\(q1Err ? q1Text : "ok"))")
        let (_, _, q2) = tool("run_query", ["connection": "MCP Test SQLite", "sql": "select * from pets", "limit": 2])
        check(q2["row_count"] as? Int == 2 && q2["truncated"] as? Bool == true, "live: limit cuts rows and says so")
        let (wErr, wText, _) = tool("run_query", ["connection": "MCP Test SQLite", "sql": "DELETE FROM pets"])
        check(wErr && wText.contains("Refused"), "live: write refused in read-only mode (\(wText))")
        let (mErr, mText, _) = tool("run_query", ["connection": "MCP Test SQLite", "sql": "SELECT * FROM no_such_table"])
        check(mErr && mText.contains("no such table"), "live: database error comes back as a tool error (\(mText))")
        let (cErr, _, _) = tool("run_query", ["connection": "nope", "sql": "SELECT 1"])
        let (fErr, _, _) = tool("mongo_find", ["connection": "MCP Test SQLite", "collection": "x"])
        check(cErr && fErr, "live: unknown connection and wrong kind are tool errors")

        let gateBody: [String: Any] = ["jsonrpc": "2.0", "id": 99, "method": "tools/list"]
        let noToken = send(body: gateBody, token: nil)
        check(noToken.0 == 401, "live: missing token → 401")
        check(send(body: gateBody, token: "wrong").0 == 401, "live: wrong token → 401")
        check(send(body: gateBody, headers: ["Origin": "http://evil.example"]).0 == 403, "live: foreign Origin → 403")
        check(send("GET", body: nil).0 == 405, "live: GET → 405")

        // Writes allowed: the development connection writes, the production one still refuses.
        settings.mcpAllowWrites = true; store.settings.mcpAllowWrites = true
        let port = server.boundPort
        server.apply(settings: settings, store: store)
        check(server.running && server.boundPort == port, "live: changing only the write switch keeps the listener")
        let (iErr, iText, ins) = tool("run_query", ["connection": "MCP Test SQLite", "sql": "INSERT INTO pets(name) VALUES ('Nova')"])
        check(!iErr && ins["affected_rows"] as? Int == 1 && ins["read_only"] as? Bool == false, "live: write allowed when the setting is on (\(iErr ? iText : "ok"))")
        if let cfg = store.connections.first(where: { $0.name == "MCP Test SQLite" }), ChangeHistoryStore.shared.records(cfg) {
            let e = ChangeHistoryStore.shared.entries.first
            check(e?.isMCP == true && e?.op == .insert && e?.rows.count == 1 && e?.table == "pets" && e?.connectionID == cfg.id.uuidString,
                  "live: the MCP write is in Change History with its row")
        } else {
            print("note: Change History does not record in this run (no secrets key): the live MCP history check was skipped")
        }
        let (pErr, pText, _) = tool("run_query", ["connection": "MCP Prod SQLite", "sql": "DELETE FROM pets"])
        check(pErr && pText.contains("production"), "live: production connection stays read-only (\(pText))")
        let (_, _, cnt) = tool("run_query", ["connection": "MCP Prod SQLite", "sql": "SELECT count(*) AS n FROM pets"])
        check((cnt["rows"] as? [[Any]])?.first?.first as? String == "4", "live: the production read sees the write (count \(((cnt["rows"] as? [[Any]])?.first?.first as? String) ?? "-"))")
        // The setting in the store off while the applied copy says on: stricter wins.
        store.settings.mcpAllowWrites = false
        let (sErr, _, _) = tool("run_query", ["connection": "MCP Test SQLite", "sql": "DELETE FROM pets"])
        check(sErr, "live: writes need the switch both in the applied settings and in the store")

        let env = ProcessInfo.processInfo.environment
        if let pgURL = env["NIU_MCP_PG_URL"] {
            postgres(pgURL, store: store, server: server, settings: settings, tool: tool, check)
        }
        for (key, kind) in [("NIU_MCP_MYSQL_URL", DBKind.mysql), ("NIU_MCP_MARIADB_URL", .mariadb), ("NIU_MCP_MSSQL_URL", .sqlserver)] {
            if let u = env[key] { otherServer(kind, u, store: store, server: server, settings: settings, tool: tool, check) }
        }

        settings.mcpEnabled = false
        server.apply(settings: settings, store: store)
        check(!server.running, "live: switched off")
        http.invalidateAndCancel()
    }

    @MainActor
    private static func postgres(_ text: String, store: ConnectionStore, server: MCPServer, settings: AppSettings,
                                 tool: (String, [String: Any]) -> (Bool, String, [String: Any]), _ check: (Bool, String) -> Void) {
        guard let u = URLComponents(string: text), let host = u.host else { check(false, "pg: bad NIU_MCP_PG_URL"); return }
        var c = ConnectionConfig()
        c.name = "MCP Test Postgres"; c.kind = .postgres; c.host = host; c.port = u.port ?? 5432
        c.user = u.user ?? "postgres"; c.password = u.password ?? ""; c.database = String(u.path.dropFirst()); c.tag = .development
        let direct = PostgresDriver(config: c)
        do {
            try direct.connect()
            _ = try direct.execute("""
                DROP TABLE IF EXISTS niu_mcp_log; DROP FUNCTION IF EXISTS niu_mcp_bump();
                CREATE TABLE niu_mcp_log (id serial PRIMARY KEY, at timestamptz DEFAULT now());
                CREATE INDEX niu_mcp_log_at ON niu_mcp_log(at);
                CREATE FUNCTION niu_mcp_bump() RETURNS int LANGUAGE sql VOLATILE AS
                  'INSERT INTO niu_mcp_log DEFAULT VALUES RETURNING id';
                """)
        } catch { check(false, "pg: setup (\(error))"); return }
        defer { _ = try? direct.execute("DROP TABLE IF EXISTS niu_mcp_log; DROP FUNCTION IF EXISTS niu_mcp_bump();"); direct.close() }
        func count() -> String { ((try? direct.query("SELECT count(*) FROM niu_mcp_log").rows.first?.first) ?? nil) ?? "?" }
        store.upsert(c)
        var s = settings
        s.mcpAllowWrites = false; store.settings.mcpAllowWrites = false
        server.apply(settings: s, store: store)

        let forged = SQLReadOnly.Verdict(readOnly: true, reason: "", statement: "INSERT INTO niu_mcp_log DEFAULT VALUES", leading: "INSERT")
        do {
            _ = try MCPSQLRunner.run(direct, kind: .postgres, sql: forged.statement, readOnly: forged, limit: 10)
            check(false, "pg: a write the parser never saw is refused by the read-only transaction")
        } catch { check("\(error)".contains("read-only transaction") && count() == "0", "pg: a write the parser never saw is refused by the read-only transaction (\(error))") }
        check(SQLReadOnly.check("SELECT niu_mcp_bump()", dialect: .postgres).readOnly, "pg: the parser lets SELECT niu_mcp_bump() through")
        let (bErr, bText, _) = tool("run_query", ["connection": c.id.uuidString, "sql": "SELECT niu_mcp_bump()"])
        check(bErr && bText.contains("read-only transaction") && count() == "0", "pg: the read-only transaction refuses it (\(bText))")
        let (aErr, aText, a) = tool("run_query", ["connection": c.id.uuidString, "sql": "SELECT 1 AS one"])
        check(!aErr && (a["rows"] as? [[Any]])?.first?.first as? String == "1", "pg: the session is usable after an error (\(aErr ? aText : "ok"))")
        let (gErr, gText, g) = tool("run_query", ["connection": c.id.uuidString, "sql": "SELECT n FROM generate_series(1, 50000) AS n", "limit": 10])
        check(!gErr && g["row_count"] as? Int == 10 && g["truncated"] as? Bool == true && g["protection"] as? String == "read-only transaction",
              "pg: cursor returns 10 rows of 50000 and says truncated (\(gErr ? gText : "ok"))")
        let (shErr, shText, _) = tool("run_query", ["connection": c.id.uuidString, "sql": "SHOW transaction_read_only"])
        check(!shErr && shText.contains("on"), "pg: statements run with transaction_read_only = on (\(shErr ? shText : "ok"))")
        let (eErr, eText, _) = tool("run_query", ["connection": c.id.uuidString, "sql": "SELECT * FROM niu_mcp_nothing"])
        check(eErr && eText.contains("does not exist"), "pg: database message comes back (\(eText))")
        let (ltErr, _, lt) = tool("list_tables", ["connection": c.id.uuidString])
        check(!ltErr && ((lt["tables"] as? [[String: Any]]) ?? []).contains { $0["name"] as? String == "niu_mcp_log" }, "pg: list_tables")
        let (dErr, dText, d) = tool("describe_table", ["connection": c.id.uuidString, "table": "niu_mcp_log"])
        check(!dErr && d["primary_key"] as? [String] == ["id"] && ((d["indexes"] as? [[String: Any]]) ?? []).count == 2, "pg: describe_table (\(dErr ? dText : "ok"))")

        s.mcpAllowWrites = true; store.settings.mcpAllowWrites = true
        server.apply(settings: s, store: store)
        let (wErr, wText, _) = tool("run_query", ["connection": c.id.uuidString, "sql": "SELECT niu_mcp_bump()"])
        check(!wErr && count() == "1", "pg: with writes allowed the same call writes (\(wErr ? wText : "ok"))")
        store.remove(c)
    }

    /// MySQL, MariaDB and SQL Server: the server-side lock and the row cap, against a throwaway server.
    @MainActor
    private static func otherServer(_ kind: DBKind, _ text: String, store: ConnectionStore, server: MCPServer, settings: AppSettings,
                                    tool: (String, [String: Any]) -> (Bool, String, [String: Any]), _ check: (Bool, String) -> Void) {
        let tag = kind.rawValue
        guard let u = URLComponents(string: text), let host = u.host else { check(false, "\(tag): bad URL"); return }
        var c = ConnectionConfig()
        c.name = "MCP Test \(kind.title)"; c.kind = kind; c.host = host; c.port = u.port ?? kind.defaultPort
        c.user = u.user ?? ""; c.password = u.password?.removingPercentEncoding ?? ""; c.database = String(u.path.dropFirst()); c.tag = .development
        let direct: SQLDriver = kind == .sqlserver ? SQLServerDriver(config: c) : MySQLDriver(config: c)
        let setup: [String] = kind == .sqlserver ? [
            "IF OBJECT_ID('niu_mcp_log') IS NOT NULL DROP TABLE niu_mcp_log",
            "CREATE TABLE niu_mcp_log (id INT IDENTITY PRIMARY KEY, note NVARCHAR(50))",
            "INSERT INTO niu_mcp_log (note) VALUES ('a'), ('b'), ('c')",
        ] : [
            "DROP TABLE IF EXISTS niu_mcp_log", "DROP FUNCTION IF EXISTS niu_mcp_bump",
            "CREATE TABLE niu_mcp_log (id INT AUTO_INCREMENT PRIMARY KEY, note VARCHAR(50), KEY niu_mcp_note (note))",
            "INSERT INTO niu_mcp_log (note) VALUES ('a'), ('b'), ('c')",
            "CREATE FUNCTION niu_mcp_bump() RETURNS INT NOT DETERMINISTIC MODIFIES SQL DATA BEGIN INSERT INTO niu_mcp_log (note) VALUES ('bump'); RETURN 1; END",
        ]
        do { try direct.connect(); for q in setup { _ = try direct.execute(q) } } catch { check(false, "\(tag): setup (\(error))"); return }
        defer {
            _ = try? direct.execute(kind == .sqlserver ? "IF OBJECT_ID('niu_mcp_log') IS NOT NULL DROP TABLE niu_mcp_log" : "DROP TABLE IF EXISTS niu_mcp_log")
            if kind != .sqlserver { _ = try? direct.execute("DROP FUNCTION IF EXISTS niu_mcp_bump") }
            direct.close()
        }
        func count() -> String { ((try? direct.query("SELECT COUNT(*) FROM niu_mcp_log").rows.first?.first) ?? nil) ?? "?" }

        // Second lock alone: a write the parser never saw.
        let forged = SQLReadOnly.Verdict(readOnly: true, reason: "", statement: "INSERT INTO niu_mcp_log (note) VALUES ('forged')", leading: "INSERT")
        let outcome: String
        do { _ = try MCPSQLRunner.run(direct, kind: kind, sql: forged.statement, readOnly: forged, limit: 10); outcome = "ran" } catch { outcome = "\(error)" }
        if kind == .sqlserver {
            check(outcome == "ran" && count() == "3", "\(tag): a write the parser never saw is rolled back (count \(count()))")
        } else {
            check(outcome.uppercased().contains("READ ONLY") && count() == "3", "\(tag): a write the parser never saw is refused by the read-only transaction (\(outcome))")
        }

        store.upsert(c)
        defer { store.remove(c) }
        var s = settings
        s.mcpAllowWrites = false; store.settings.mcpAllowWrites = false
        server.apply(settings: s, store: store)
        let id = c.id.uuidString
        if kind != .sqlserver {
            let (bErr, bText, _) = tool("run_query", ["connection": id, "sql": "SELECT niu_mcp_bump()"])
            check(bErr && bText.uppercased().contains("READ ONLY") && count() == "3", "\(tag): SELECT of a writing function is refused by the server (\(bText))")
        }
        let big = kind == .sqlserver ? "SELECT * FROM sys.all_columns" : "SELECT * FROM information_schema.COLUMNS"
        let (gErr, gText, g) = tool("run_query", ["connection": id, "sql": big, "limit": 5])
        check(!gErr && g["row_count"] as? Int == 5 && g["truncated"] as? Bool == true, "\(tag): row cap 5 and truncated (\(gErr ? gText : "ok"))")
        let (eErr, eText, _) = tool("run_query", ["connection": id, "sql": "SELECT * FROM niu_mcp_nothing"])
        check(eErr && !eText.isEmpty, "\(tag): database error comes back (\(eText))")
        let (oErr, oText, o) = tool("run_query", ["connection": id, "sql": "SELECT note FROM niu_mcp_log ORDER BY id"])
        check(!oErr && o["row_count"] as? Int == 3, "\(tag): session usable after an error (\(oErr ? oText : "ok"))")
        if kind == .sqlserver {
            let (tErr, tText, t) = tool("run_query", ["connection": id, "sql": "SELECT @@TRANCOUNT AS n"])
            check(!tErr && (t["rows"] as? [[Any]])?.first?.first as? String == "1", "\(tag): statements run inside a transaction (\(tErr ? tText : "ok"))")
        }
        let (dErr, dText, d) = tool("describe_table", ["connection": id, "table": "niu_mcp_log"])
        check(!dErr && d["primary_key"] as? [String] == ["id"], "\(tag): describe_table (\(dErr ? dText : "ok"))")
        let (lErr, lText, l) = tool("list_tables", ["connection": id])
        check(!lErr && ((l["tables"] as? [[String: Any]]) ?? []).contains { $0["name"] as? String == "niu_mcp_log" }, "\(tag): list_tables (\(lErr ? lText : "ok"))")

        let (_, _, one) = tool("run_query", ["connection": id, "sql": "SELECT note FROM niu_mcp_log", "limit": 1])
        check(one["row_count"] as? Int == 1 && one["truncated"] as? Bool == true, "\(tag): limit 1")
        s.mcpAllowWrites = true; store.settings.mcpAllowWrites = true
        server.apply(settings: s, store: store)
        let (wErr, wText, _) = tool("run_query", ["connection": id, "sql": "INSERT INTO niu_mcp_log (note) VALUES ('mcp')"])
        check(!wErr && count() == "4", "\(tag): with writes allowed an INSERT writes (\(wErr ? wText : "ok"))")
        let (rErr, rText, r) = tool("run_query", ["connection": id, "sql": "SELECT note FROM niu_mcp_log"])
        check(!rErr && r["row_count"] as? Int == 4, "\(tag): sql_select_limit / ROWCOUNT reset after a read (\(rErr ? rText : "ok"))")
    }
}
