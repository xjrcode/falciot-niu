import Foundation

/// Driver regressions. Live checks run only with the same opt-in URLs as the other server suites.
enum SelfTestDrivers {
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        do { try sqlite(root, check) } catch { check(false, "sqlite/CSV: \(error)") }
        check((try? MongoDriver.preparedPassword("Ａ\u{00AD}\u{00A0}e\u{301}"))?.utf8.elementsEqual("A é".utf8) == true,
              "mongo: SHA-256 maps spaces, removes soft hyphens and normalizes compatible characters")
        check((try? MongoDriver.preparedPassword("א1א")) != nil && (try? MongoDriver.preparedPassword("אaא")) == nil
              && (try? MongoDriver.preparedPassword("א1")) == nil && (try? MongoDriver.preparedPassword("\u{7}")) == nil,
              "mongo: SHA-256 checks bidirectional text and disallowed characters")
        let legacy = BSONDocument([("_id", .objectId(ObjectId())), ("sym", .symbol("ç")), ("link", .dbPointer("db.items", ObjectId())),
                                   ("code", .codeWithScope("return n", BSONDocument([("n", .int64(42))])))])
        check((try? BSONDocument.decode(legacy.encode())) == legacy, "mongo: legacy BSON types retain their wire representation")
        for (format, text) in [("shell", MongoJSON.format(legacy)), ("canonical", MongoJSON.toEJSONCanonical(legacy)), ("relaxed", MongoEJSON.compact(legacy))] {
            check((try? MongoJSON.parseDocument(text)) == legacy, "mongo: symbol, DBPointer and scoped code round trip through \(format) text")
        }
        let resolver = MongoResolver(srv: { _ in [("one.db.example", 27017)] }, txt: { _ in ["loadBalanced=true"] })
        func plan(_ uri: String) -> MongoDriver.Plan? {
            var c = ConnectionConfig()
            c.options["mongo.uri"] = uri
            return try? MongoDriver.plan(c, resolver: resolver)
        }
        check(plan("mongodb+srv://cluster.db.example/")?.loadBalanced == true
              && plan("mongodb+srv://cluster.db.example/?loadBalanced=false")?.loadBalanced == false,
              "mongo: loadBalanced from TXT applies unless the URI overrides it")
        check(plan("mongodb://a,b/?loadBalanced=true") == nil && plan("mongodb://a/?loadBalanced=true&directConnection=true") == nil
              && plan("mongodb+srv://cluster.db.example/?replicaSet=rs") == nil && plan("mongodb+srv://cluster.db.example/?srvMaxHosts=2") == nil,
              "mongo: incompatible load balancer options are refused before connecting")
        let changed = BSON.document(BSONDocument([("code", .int32(10107))]))
        let duplicate = BSON.document(BSONDocument([("code", .int32(11000))]))
        check(MongoDriver.lostPrimary(BSONDocument([("ok", .int32(0)), ("code", .int32(13435))]))
              && MongoDriver.lostPrimary(BSONDocument([("ok", .int32(1)), ("writeErrors", .array([duplicate, changed]))]))
              && MongoDriver.lostPrimary(BSONDocument([("ok", .int32(1)), ("writeConcernError", changed)]))
              && !MongoDriver.lostPrimary(BSONDocument([("ok", .int32(1)), ("writeErrors", .array([duplicate]))])),
              "mongo: a step-down can be reported inside a partial batch or write concern error")
        func retryPipeline(_ stage: String) -> Bool {
            let pipeline = Array(repeating: BSON.document(BSONDocument([("$limit", .int32(1))])), count: 20)
                + [.document(BSONDocument([(stage, .string("results"))]))]
            return MongoDriver.retryableRead(BSONDocument([("aggregate", .string("docs")), ("pipeline", .array(pipeline))]))
        }
        check(MongoDriver.retryableRead(BSONDocument([("find", .string("docs"))]))
              && !MongoDriver.retryableRead(BSONDocument([("find", .string("docs")), ("txnNumber", .int64(1))]))
              && !MongoDriver.retryableRead(BSONDocument([("getMore", .int64(1))]))
              && !MongoDriver.retryableRead(BSONDocument([("update", .string("docs"))]))
              && retryPipeline("$sortByCount") && !retryPipeline("$out") && !retryPipeline("$merge"),
              "mongo: failover never retries writes, cursor fetches, transaction reads or a pipeline that writes")
        let floats = BigQueryDriver.cells(fields: [["type": "FLOAT", "mode": "REPEATED"]],
            rows: [["f": [["v": [["v": "NaN"], ["v": "Infinity"], ["v": "-Infinity"], ["v": "1.25"]]]]]])
        check(floats == [[#"["NaN","Infinity","-Infinity",1.25]"#]], "bigquery: non-finite numbers in arrays keep the value and give valid JSON")
        check(BigQueryDriver.pageToken("") == nil && BigQueryDriver.pageToken(nil) == nil && BigQueryDriver.pageToken("a+b") == "a+b",
              "bigquery: empty and missing tokens both end pagination")
        check((try? BigQueryDriver.responseJSON(Data("not JSON".utf8), status: 200)) == nil
              && (try? BigQueryDriver.responseJSON(Data("{}".utf8), status: 500)) == nil
              && (try? BigQueryDriver.responseJSON(Data("{}".utf8), status: 200)) != nil,
              "bigquery: invalid HTTP replies cannot masquerade as empty query results")

        let env = ProcessInfo.processInfo.environment
        if env["NIU_MCP_TEST"] == "1" {
            if let url = env["NIU_MCP_MSSQL_URL"], let c = SelfTestBackupLive.config(.sqlserver, url) {
                for tls in [false, true] {
                    var config = c
                    config.useTLS = tls
                    config.tlsSkipVerify = tls
                    do { try sqlServer(config, check) } catch { check(false, "SQL Server (TLS \(tls)): \(error)") }
                }
            }
            for (key, kind) in [("PG", DBKind.postgres), ("MYSQL", .mysql), ("MARIADB", .mariadb)] {
                guard let url = env["NIU_MCP_\(key)_URL"], let c = SelfTestBackupLive.config(kind, url) else { continue }
                do {
                    if kind == .postgres { try postgres(c, check) } else { try mysql(c, check) }
                } catch { check(false, "\(key) driver: \(error)") }
            }
        }
        if env["NIU_MONGO_TEST"] == "1", let uri = env["NIU_MONGO_URL"] {
            var c = ConnectionConfig()
            c.kind = .mongo
            c.options["mongo.uri"] = uri
            let server = MongoDriver(config: c)
            defer { server.close() }
            do {
                try server.connect()
                let db = "niu_test_bson_" + UUID().uuidString
                defer { try? server.dropDatabase(db) }
                _ = try server.insert(db: db, coll: "legacy", docs: [legacy])
                let stored = try server.find(db: db, coll: "legacy", filter: BSONDocument(), projection: nil, sort: nil, skip: 0, limit: 1)
                check(stored == [legacy], "mongo: stored document retains symbol, DBPointer and code with scope")
                if server.hello["setName"] == nil && server.hello["serviceId"] == nil {
                    c.options["mongo.uri"] = uri + (uri.contains("?") ? "&" : "?") + "replicaSet=niu_test_required"
                    let wrong = MongoDriver(config: c)
                    defer { wrong.close() }
                    check((try? wrong.connect()) == nil && !wrong.isConnected, "mongo: a standalone server cannot satisfy replicaSet")
                    c.options["mongo.uri"] = uri + (uri.contains("?") ? "&" : "?") + "loadBalanced=true"
                    let balanced = MongoDriver(config: c)
                    defer { balanced.close() }
                    check((try? balanced.connect()) == nil && !balanced.isConnected, "mongo: loadBalanced needs a serviceId in hello")
                }
            } catch { check(false, "mongo driver: \(error)") }
        }
        if env["NIU_MONGO_TEST"] == "1", let uri = env["NIU_MONGO_FAILOVER_URL"] {
            do { try mongoFailover(uri, check) } catch { check(false, "mongo failover: \(error)") }
        }
        if env["NIU_MONGO_TEST"] == "1", let mode = env["NIU_MONGO_FAULT"],
           let uri = env["NIU_MONGO_FAULT_URL"], let control = env["NIU_MONGO_CONTROL_URL"] {
            do { try mongoFault(mode, uri, control, check) } catch { check(false, "mongo fault: \(error)") }
        }
        if let url = env["NIU_TLS_REDIS_URL"], let u = URLComponents(string: url),
           let port = u.queryItems?.first(where: { $0.name == "plain" })?.value.flatMap(Int.init),
           var c = SelfTestBackupLive.config(.redis, url) {
            c.port = port
            do { try redis(c, check) } catch { check(false, "redis driver: \(error)") }
        }
    }

    /// Use a disposable replica set with the current primary as the only seed. At READY, change
    /// the primary externally and supply the new primary's host:port on stdin.
    private static func mongoFailover(_ uri: String, _ check: (Bool, String) -> Void) throws {
        let parsed = try MongoURI.parse(uri)
        guard parsed.hosts.count == 1, !parsed.isSRV, parsed.options["replicaset"] != nil,
              parsed.options["directconnection"] == nil else { throw DBError("Expected one seed and replicaSet") }
        var c = ConnectionConfig()
        c.kind = .mongo
        c.options["mongo.uri"] = uri
        let reader = MongoDriver(config: c), writer = MongoDriver(config: c)
        c.options["mongo.uri"] = uri + "&directConnection=true"
        let pinned = MongoDriver(config: c)
        defer { reader.close(); writer.close(); pinned.close() }
        for driver in [reader, writer, pinned] { try driver.connect() }
        guard let old = pinned.connectedTo, pinned.hello["isWritablePrimary"] == .bool(true),
              reader.connectedTo == old, writer.connectedTo == old else { throw DBError("Seed must be the primary") }
        let db = "niu_test_failover_" + UUID().uuidString
        defer { try? reader.dropDatabase(db) }
        let key = BSONDocument([("_id", .int32(1))])
        _ = try writer.insert(db: db, coll: "probe", docs: [key])
        func read() throws -> BSONDocument? {
            try reader.find(db: db, coll: "probe", filter: key, projection: nil, sort: nil, skip: 0, limit: 1).first
        }
        FileHandle.standardOutput.write(Data("READY \(old)\n".utf8))
        guard let next = readLine(), !next.isEmpty, next != old else { throw DBError("Expected a new primary") }
        do {
            let doc = try read()
            check(doc == key && reader.connectedTo == next, "mongo: first read follows the new primary")
        } catch { check(false, "mongo: first read failed: \(error)") }
        do {
            let inc = BSONDocument([("$inc", .document(BSONDocument([("n", .int32(1))])))])
            let result = try writer.update(db: db, coll: "probe", filter: key, update: .document(inc), multi: false, upsert: false)
            check(result.modified == 1 && writer.connectedTo == next, "mongo: first write follows the new primary")
        } catch { check(false, "mongo: first write failed: \(error)") }
        let role = try? pinned.runCommand(BSONDocument([("hello", .int32(1))]), db: "admin")
        check(pinned.connectedTo == nil || (pinned.connectedTo == old && role?["isWritablePrimary"] == .bool(false)),
              "mongo: directConnection stays on the seed or disconnects")
        check(try read()?["n"]?.intValue == 1, "mongo: the increment was applied exactly once")
    }

    /// Two routes to the same disposable set. The control connects directly to the primary.
    /// The other route uses mapped ports or withholds the first find/update reply.
    private static func mongoFault(_ mode: String, _ uri: String, _ control: String, _ check: (Bool, String) -> Void) throws {
        var c = ConnectionConfig()
        c.kind = .mongo
        c.options["mongo.uri"] = control
        let verifier = MongoDriver(config: c)
        c.options["mongo.uri"] = uri
        let client = mode == "timeout" ? MongoDriver(config: c, readTimeout: 0.5) : MongoDriver(config: c)
        defer { client.close(); verifier.close() }
        try verifier.connect()
        guard verifier.hello["isWritablePrimary"] == .bool(true) else { throw DBError("The control must reach the primary") }
        let db = "niu_test_fault_" + UUID().uuidString
        defer { try? verifier.dropDatabase(db) }
        let key = BSONDocument([("_id", .int32(1))])
        // Wait for replication before timing reads on a secondary of the three-member test set.
        _ = try verifier.runCommand(BSONDocument([
            ("insert", .string("probe")), ("documents", .array([.document(key)])),
            ("writeConcern", .document(BSONDocument([("w", .int32(3)), ("wtimeout", .int32(10000))]))),
        ]), db: db)
        func read(_ d: MongoDriver) throws -> BSONDocument? {
            try d.find(db: db, coll: "probe", filter: key, projection: nil, sort: nil, skip: 0, limit: 1).first
        }
        try client.connect()
        let start = ContinuousClock.now
        if mode == "timeout" || mode == "fullTimeout" {
            do { _ = try read(client); check(false, "mongo: a timed out read was retried") }
            catch {
                let elapsed = ContinuousClock.now - start
                let limit: Duration = mode == "timeout" ? .milliseconds(500) : .seconds(300)
                check(error.localizedDescription == "The server didn't answer in time" && !client.isConnected
                      && elapsed >= limit && elapsed < limit + .seconds(3),
                      "mongo: a read timeout closes the connection without a retry (\(elapsed))")
            }
            return
        }
        if mode == "secondary" || mode == "mapped" {
            for _ in 0..<2 { check(try read(client) == key, "mongo: read through a mapped port") }
        }
        let inc = BSONDocument([("$inc", .document(BSONDocument([("n", .int32(1))])))])
        var failure: String?
        do { _ = try client.update(db: db, coll: "probe", filter: key, update: .document(inc), multi: false, upsert: false) }
        catch { failure = error.localizedDescription }
        let elapsed = ContinuousClock.now - start
        let result = try read(verifier)
        guard let result else { throw DBError("Missing probe document") }
        let n = result["n"]?.intValue ?? 0
        switch mode {
        case "lostReply", "partial":
            check(failure?.contains(L("MongoDB may have applied the write. Check the data before trying again.")) == true
                  && !client.isConnected, "mongo: a missing write reply reports an uncertain outcome (\(failure ?? "no error"))")
            check(n == (mode == "lostReply" ? 1 : 0), "mongo: independent primary check after \(mode), n=\(n)")
            check(try read(client) == result, "mongo: reconnecting does not repeat the write")
        case "secondary":
            check(failure == L("MongoDB has no reachable primary. The write was not sent. Check the addresses in the connection string.")
                  && n == 0 && elapsed < .seconds(3),
                  "mongo: secondary reads and a refused write finish promptly (\(elapsed))")
        case "mapped":
            check(failure == nil && n == 1 && elapsed < .seconds(3),
                  "mongo: writes reach the mapped primary in the seed list (\(elapsed))")
        default: throw DBError("Unknown fault mode")
        }
    }

    private static func sqlite(_ root: URL, _ check: (Bool, String) -> Void) throws {
        let d = SQLiteDriver(path: ":memory:")
        try d.connect()
        defer { d.close() }
        let text = "à\0β"
        check(try d.query("SELECT 'à' || char(0) || 'β', '', NULL, X''").rows == [[text, "", nil, "0x"]],
              "sqlite: preserves embedded NUL, empty text, NULL and empty blobs")
        check((try? d.strings("SELECT " + d.dialect.literal(text))) == [text], "sqlite: text with NUL round trips through a literal")
        let csv = root.appendingPathComponent("driver.csv")
        let bytes = Data("id,v\n1,\(text)\n".utf8)
        try bytes.write(to: csv)
        var c = ConnectionConfig()
        c.kind = .csv
        c.filePath = csv.path
        let file = CSVDriver(config: c)
        try file.connect()
        defer { file.close() }
        check(try file.render("driver") == bytes, "CSV: binding and rendering text preserves bytes after NUL")
        file.close()
        try file.connect()
        check(try file.tables(schema: nil).map(\.name) == ["driver"], "CSV: reconnecting keeps the table name")
    }

    private static func postgres(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) throws {
        let d = PostgresDriver(config: c)
        try d.connect()
        defer { d.close() }
        let version = try d.serverVersionNumber()
        let generated = version >= 180000 ? ", v int GENERATED ALWAYS AS (k * 2) VIRTUAL" : ""
        let include = version >= 110000 ? " INCLUDE (label)" : ""
        _ = try d.execute("CREATE TEMP TABLE niu_test_keys (k int, label text\(generated), PRIMARY KEY (k)\(include))")
        let table = TableRef(schema: "pg_temp", name: "niu_test_keys")
        let columns = try d.columns(of: table)
        check(columns.filter(\.isPrimaryKey).map(\.name) == ["k"], "pg: INCLUDE columns are outside the primary key")
        let failed = (try? d.query("SELECT * FROM pg_temp.niu_no_such_table")) == nil
        check(failed && (try? d.strings("SELECT count(*) FROM niu_test_keys")) == ["0"],
              "pg: a statement error leaves the session and its temporary table intact")
        if version >= 180000 {
            let v = columns.first { $0.name == "v" }
            check(v?.extra.hasSuffix(" VIRTUAL") == true && v?.defaultValue == nil, "pg: virtual generated column has no default")
        }
        check((try? d.execute("COPY (SELECT 1) TO STDOUT")) == nil, "pg: an unsupported COPY cannot report success and discard the output")
        let start = Date()
        let rejected = (try? d.execute("COPY niu_test_keys (k) FROM STDIN")) == nil
        check(rejected && Date().timeIntervalSince(start) < 1.5, "pg: COPY FROM STDIN is declined without waiting for input")
        check(try d.strings("SELECT count(*) FROM niu_test_keys") == ["0"], "pg: same session usable after COPY")
        check((try? d.stream("COPY niu_test_keys (k) FROM STDIN", batch: 1) { _ in }) == nil
              && (try? d.strings("SELECT count(*) FROM niu_test_keys")) == ["0"], "pg: streaming also declines COPY and drains the reply")
    }

    private static func mysql(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) throws {
        let d = MySQLDriver(config: c)
        try d.connect()
        defer { d.close() }
        let name = "niu_test_r_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        _ = try d.execute("CREATE PROCEDURE \(name)(IN proc_arg INT) SELECT proc_arg")
        defer { _ = try? d.execute("DROP PROCEDURE \(name)") }
        _ = try d.execute("CREATE FUNCTION \(name)(fn_arg INT) RETURNS INT DETERMINISTIC RETURN fn_arg")
        defer { _ = try? d.execute("DROP FUNCTION \(name)") }
        let routines = try d.routines(schema: nil, includeExtensions: false).filter { $0.name == name }
        let p = routines.first { $0.kind == .procedure }?.arguments ?? ""
        let f = routines.first { $0.kind == .function }?.arguments ?? ""
        check(p.contains("proc_arg") && !p.contains("fn_arg") && f.contains("fn_arg") && !f.contains("proc_arg"),
              "\(c.kind.rawValue): a procedure and a function sharing a name keep their own parameters")
        let id = try d.strings("SELECT CONNECTION_ID()")
        let refused = (try? d.query("SELECT 1; SELECT * FROM \(name)")) == nil
        check(refused && (try? d.strings("SELECT CONNECTION_ID()")) == id,
              "\(c.kind.rawValue): a server error ends a multi-statement reply without losing the session")
    }

    private static func sqlServer(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) throws {
        let d = SQLServerDriver(config: c)
        defer { d.close() }
        try d.connect()
        let row = try d.query("SELECT N'català', CAST(-123.45 AS decimal(9,2)), CAST('2024-02-29' AS date), NULL")
        check(row.rows == [["català", "-123.45", "2024-02-29", nil]], "SQL Server: text, decimal, date and NULL (TLS \(c.useTLS))")
        _ = try d.execute("BEGIN TRANSACTION")
        try d.connect()
        check(try d.strings("SELECT @@TRANCOUNT") == ["0"], "SQL Server: a new session starts outside the old transaction")
    }

    private static func redis(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) throws {
        let d = RedisDriver(config: c)
        try d.connect()
        defer { d.close() }
        let args = RedisDriver.parseCommandLine(#"ECHO "\x00\xffA""#)
        let reply = try d.command(data: args)
        if case .bulk(let data) = reply {
            check(data == Data([0, 255, 65]), "redis: console hex escapes send the original bytes")
        } else { check(false, "redis: ECHO returns bytes") }
        let key = "niu_test_" + UUID().uuidString
        defer { _ = try? d.command(["DEL", key]) }
        try d.command(["HSET", key, "a", "1", "b", "2", "c", "3"])
        if case .hash(let pairs) = try d.loadValue(key: key, type: "hash", limit: 1) {
            check(pairs.count == 1, "redis: a whole hash in one HSCAN reply respects the requested limit")
        } else { check(false, "redis: HSCAN returns a hash") }
    }
}
