import Foundation

/// Live checks of `Socket` (Network.framework: plain TCP, STARTTLS, direct TLS) through the real drivers.
///
/// With `NIU_TLS_TEST=1` and any of `NIU_TLS_PG_URL=postgres://user:pw@host:port/db`,
/// `NIU_TLS_MYSQL_URL` / `NIU_TLS_MARIADB_URL=mysql://user:pw@host:port/db`,
/// `NIU_TLS_REDIS_URL=redis://:pw@host:tlsport?plain=port` and
/// `NIU_TLS_MONGO_URL=mongodb://user:pw@host:port/?authSource=admin` (a `preferTLS` server): each engine
/// plain, with TLS and "Don't check the certificate (insecure)" on, and with TLS as a connection gets it by default
/// (checks on), which must refuse the server's self-signed certificate with the error that names the option. Use
/// throwaway servers: the checks write and drop objects named `niu_tls_*`.
enum SelfTestTLS {
    static func run(_ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_TLS_TEST"] == "1" else { return }
        if let u = env["NIU_TLS_PG_URL"] { postgres(u, check) }
        for (key, kind) in [("NIU_TLS_MYSQL_URL", DBKind.mysql), ("NIU_TLS_MARIADB_URL", .mariadb)] {
            if let u = env[key] { mysql(kind, u, check) }
        }
        if let u = env["NIU_TLS_REDIS_URL"] { redis(u, check) }
        if let u = env["NIU_TLS_MONGO_URL"] { mongo(u, check) }
    }

    private static func config(_ kind: DBKind, _ text: String) -> ConnectionConfig? {
        guard let u = URLComponents(string: text), let host = u.host else { return nil }
        var c = ConnectionConfig()
        c.kind = kind; c.host = host; c.port = u.port ?? kind.defaultPort
        c.user = u.user?.removingPercentEncoding ?? ""; c.password = u.password?.removingPercentEncoding ?? ""
        c.database = String(u.path.dropFirst())
        return c
    }

    private static func seconds(_ body: () -> Void) -> TimeInterval { let t = Date(); body(); return Date().timeIntervalSince(t) }

    private static func failure(_ body: () throws -> Void) -> String {
        do { try body(); return "" } catch { return "\(error)" }
    }

    private static func untrusted(_ message: String) -> Bool {
        message.contains("certificate isn't trusted") || message.contains(L("the server's certificate isn't trusted:"))
    }

    /// A connection with TLS and the default settings: the driver refuses the self-signed server, and says which
    /// option would accept it.
    private static func refusedByDefault(_ tag: String, _ c: ConnectionConfig, _ connect: (ConnectionConfig) throws -> Void,
                                         _ check: (Bool, String) -> Void) {
        var c = c
        c.useTLS = true
        c.tlsSkipVerify = false
        let e = failure { try connect(c) }
        check(untrusted(e) && e.contains(TLSHandshakeError.insecureHint),
              "\(tag): a connection with default settings refuses the self-signed certificate and names the option (\(e))")
    }

    // MARK: PostgreSQL

    private static func postgres(_ text: String, _ check: (Bool, String) -> Void) {
        guard var c = config(.postgres, text) else { check(false, "tls pg: bad NIU_TLS_PG_URL"); return }
        refusedByDefault("tls pg", c, { let d = PostgresDriver(config: $0); defer { d.close() }; try d.connect() }, check)
        for tls in [false, true] {
            let tag = "tls pg \(tls ? "TLS" : "plain")"
            c.useTLS = tls
            c.tlsSkipVerify = tls
            let d = PostgresDriver(config: c)
            do {
                try d.connect()
                let ssl = try d.query("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()").rows.first?.first ?? nil
                check(ssl == (tls ? "t" : "f"), "\(tag): the server sees ssl = \(ssl ?? "-")")
                let big = try d.query("SELECT n, repeat('x', 100) FROM generate_series(1, 200000) AS n")
                check(big.rows.count == 200000 && big.rows.last?.first == "200000", "\(tag): 200000 rows come through (\(big.rows.count))")
                var e = ""
                let t = seconds { e = failure { _ = try d.execute("SELECT pg_terminate_backend(pg_backend_pid())") } }
                check(!e.isEmpty && t < 5, "\(tag): the server ending the session is reported in \(String(format: "%.2f", t))s (\(e))")
                let again = (try? d.query("SELECT 1"))?.rows.first?.first ?? nil
                check(again == "1", "\(tag): the next query opens the connection again")
            } catch { check(false, "\(tag): \(error)") }
            d.close()
        }

        // Socket level: checks on refuse the self-signed certificate; a read timeout under TLS leaves the connection usable.
        func startTLS(verify: Bool, name: String?) throws -> Socket {
            let s = Socket(host: c.host, port: c.port, timeout: 5)
            try s.connect(tlsLater: true)
            try s.write([0, 0, 0, 8, 4, 210, 22, 47])   // SSLRequest
            guard try s.readByte() == UInt8(ascii: "S") else { throw DBError("the server doesn't accept TLS") }
            try s.startTLS(serverName: name, verify: verify)
            return s
        }
        let refused = failure { _ = try startTLS(verify: true, name: "localhost") }
        check(untrusted(refused), "tls pg: checks on refuse the self-signed certificate (\(refused))")
        do {
            let s = try startTLS(verify: false, name: nil)
            s.setReadTimeout(1)
            var e = ""
            let t = seconds { e = failure { _ = try s.readByte() } }
            check(e == "The server didn't answer in time" && t >= 0.9 && t < 2.5, "tls pg: read timeout under TLS after \(String(format: "%.2f", t))s")
            var body = ByteWriter()
            body.i32be(196608); body.cstring("user"); body.cstring(c.user); body.cstring("database"); body.cstring(c.database); body.u8(0)
            var w = ByteWriter()
            w.i32be(Int32(body.bytes.count + 4)); w.append(body.bytes)
            try s.write(w.bytes)
            check(try s.readByte() == UInt8(ascii: "R"), "tls pg: the connection still works after the timeout")
            s.close()
        } catch { check(false, "tls pg: socket level (\(error))") }
    }

    // MARK: MySQL, MariaDB

    private static func mysql(_ kind: DBKind, _ text: String, _ check: (Bool, String) -> Void) {
        let name = "tls \(kind.rawValue)"
        guard var c = config(kind, text) else { check(false, "\(name): bad URL"); return }
        refusedByDefault(name, c, { let d = MySQLDriver(config: $0); defer { d.close() }; try d.connect() }, check)
        for tls in [false, true] {
            let tag = "\(name) \(tls ? "TLS" : "plain")"
            c.useTLS = tls
            c.tlsSkipVerify = tls
            let d = MySQLDriver(config: c)
            do {
                try d.connect()
                let cipher = (try d.query("SHOW SESSION STATUS LIKE 'Ssl_cipher'").rows.first?.last ?? nil) ?? ""
                check(tls ? !cipher.isEmpty : cipher.isEmpty, "\(tag): Ssl_cipher '\(cipher)'")
                _ = try d.execute(kind == .mysql ? "SET SESSION cte_max_recursion_depth = 200000" : "SET SESSION max_recursive_iterations = 200000")
                let big = try d.query("WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 100000) SELECT n, REPEAT('x', 100) FROM t")
                check(big.rows.count == 100000 && big.rows.last?.first == "100000", "\(tag): 100000 rows come through (\(big.rows.count))")
                _ = try? d.execute("KILL CONNECTION_ID()")
                var e = ""
                let t = seconds { e = failure { _ = try d.query("SELECT 1") } }
                check(!e.isEmpty && t < 5, "\(tag): the server ending the session is reported in \(String(format: "%.2f", t))s (\(e))")
            } catch { check(false, "\(tag): \(error)") }
            d.close()
        }
        // Socket level, checks on: greeting, SSL request, handshake.
        let refused = failure {
            let s = Socket(host: c.host, port: c.port, timeout: 5)
            try s.connect(tlsLater: true)
            let h = try s.readExactly(4)
            _ = try s.readExactly(Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16)
            var w = ByteWriter()
            w.append([32, 0, 0, 1])
            w.u32le(0x0008_0000 | 0x8000 | 0x0800 | 0x0200); w.u32le(1 << 24); w.u8(33); w.append([UInt8](repeating: 0, count: 23))
            try s.write(w.bytes)
            try s.startTLS(serverName: "localhost", verify: true)
        }
        check(untrusted(refused), "\(name): checks on refuse the self-signed certificate (\(refused))")
    }

    // MARK: Redis (TLS from the first byte)

    private static func redis(_ text: String, _ check: (Bool, String) -> Void) {
        guard let u = URLComponents(string: text), let host = u.host, let tlsPort = u.port,
              let plainPort = u.queryItems?.first(where: { $0.name == "plain" })?.value.flatMap(Int.init) else {
            check(false, "tls redis: bad NIU_TLS_REDIS_URL"); return
        }
        for tls in [false, true] {
            let tag = "tls redis \(tls ? "TLS" : "plain")"
            var c = ConnectionConfig()
            c.kind = .redis; c.host = host; c.port = tls ? tlsPort : plainPort; c.useTLS = tls; c.tlsSkipVerify = tls
            c.password = u.password?.removingPercentEncoding ?? ""
            if tls { refusedByDefault("tls redis", c, { let d = RedisDriver(config: $0); defer { d.close() }; try d.connect() }, check) }
            let d = RedisDriver(config: c)
            do {
                try d.connect()
                let value = String(repeating: "niu", count: 125_000)
                try d.command(["SET", "niu_tls_check", value])
                let back = try d.command(["GET", "niu_tls_check"]).string
                try d.command(["DEL", "niu_tls_check"])
                check(back == value, "\(tag): 1 MB value written and read back")
                if let id = try d.command(["CLIENT", "ID"]).int {
                    _ = try? d.command(["CLIENT", "KILL", "ID", String(id)])
                    var e = ""
                    let t = seconds { e = failure { try d.command(["PING"]) } }
                    let again = (try? d.command(["PING"]).string) ?? nil
                    check(t < 5 && again == "PONG", "\(tag): a killed connection fails at once (\(e.isEmpty ? "reconnected" : e)) and the next call reconnects")
                }
            } catch { check(false, "\(tag): \(error)") }
            d.close()
        }
        let refused = failure {
            let s = Socket(host: host, port: tlsPort, timeout: 5)
            try s.connect()
            try s.startTLS(serverName: "localhost", verify: true)
        }
        check(untrusted(refused), "tls redis: checks on refuse the self-signed certificate (\(refused))")
        let late = failure {
            let s = Socket(host: host, port: plainPort, timeout: 5)
            try s.connect()
            try s.write(Array("PING\r\n".utf8))
            _ = try s.readLine()
            try s.startTLS()
        }
        check(late.contains("before any other data"), "tls redis: TLS asked for after plain traffic is refused, not ignored (\(late))")
    }

    // MARK: MongoDB

    private static func mongo(_ text: String, _ check: (Bool, String) -> Void) {
        let sep = text.contains("?") ? "&" : "?"
        let variants: [(String, String)] = [("plain", text), ("TLS", text + sep + "tls=true&tlsAllowInvalidCertificates=true")]
        for (label, uri) in variants {
            let tag = "tls mongo \(label)"
            var c = ConnectionConfig()
            c.kind = .mongo
            c.options["mongo.uri"] = uri
            let d = MongoDriver(config: c)
            do {
                try d.connect()
                let big = String(repeating: "m", count: 1_000_000)
                _ = try d.insert(db: "niu_tls_check", coll: "docs", docs: [BSONDocument([("_id", .int32(1)), ("big", .string(big))])])
                let back = try d.find(db: "niu_tls_check", coll: "docs", filter: BSONDocument(), projection: nil, sort: nil, skip: 0, limit: 1)
                check(back.first?["big"] == .string(big), "\(tag): 1 MB document written and read back")
                try d.dropDatabase("niu_tls_check")
            } catch { check(false, "\(tag): \(error)") }
            d.close()
        }
        var c = ConnectionConfig()
        c.kind = .mongo
        c.options["mongo.uri"] = text + sep + "tls=true"
        let d = MongoDriver(config: c)
        let refused = failure { try d.connect() }
        d.close()
        check(untrusted(refused), "tls mongo: checks on refuse the self-signed certificate (\(refused))")
        // The connection's own setting (not the string) accepts it.
        c.tlsSkipVerify = true
        let accepted = MongoDriver(config: c)
        let e = failure { try accepted.connect(); _ = try accepted.listDatabases() }
        accepted.close()
        check(e.isEmpty, "tls mongo: \"Don't check the certificate (insecure)\" accepts it (\(e.isEmpty ? "connected" : e))")
    }
}
