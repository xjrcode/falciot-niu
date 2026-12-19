import Foundation

/// PostgreSQL over the v3 wire protocol, simple-query (text) mode.
final class PostgresDriver: SQLDriver, @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let dialect = SQLDialect.postgres
    private var config: ConnectionConfig
    private var socket: Socket?
    private(set) var currentDatabase: String
    let tap = QueryTap()

    init(config: ConnectionConfig) {
        self.config = config
        currentDatabase = config.database.isEmpty ? (config.kind == .steampipe ? "steampipe" : "postgres") : config.database
        if config.kind == .steampipe && config.user.isEmpty { self.config.user = "steampipe" }
    }

    deinit { close() }

    // MARK: connection

    func connect() throws {
        close()
        versionNum = nil
        let s = Socket(host: config.host, port: config.port)
        try s.connect(tlsLater: config.useTLS)
        socket = s
        do {
            if config.useTLS {
                var w = ByteWriter()
                w.i32be(8); w.i32be(80877103)
                try s.write(w.bytes)
                let answer = try s.readByte()
                guard answer == UInt8(ascii: "S") else { throw DBError("The server doesn't accept TLS connections") }
                // The certificate is checked unless the connection says not to (`tlsSkipVerify`).
                try s.startTLS(serverName: config.tlsServerName, trust: config.tlsTrust)
            }
            var body = ByteWriter()
            body.i32be(196608)
            let user = config.user.isEmpty ? "postgres" : config.user
            for (k, v) in [("user", user), ("database", currentDatabase), ("application_name", "Niu"), ("client_encoding", "UTF8")] {
                body.cstring(k); body.cstring(v)
            }
            if config.kind == .steampipe {
                body.cstring("options")
                body.cstring("-c default_transaction_read_only=on")
            }
            body.u8(0)
            var start = ByteWriter()
            start.i32be(Int32(body.bytes.count + 4))
            start.append(body.bytes)
            try s.write(start.bytes)
            try authenticate(user: user)
            s.setReadTimeout(300)
        } catch {
            close()
            throw error
        }
    }

    func close() {
        if let s = socket, s.isOpen {
            try? s.write([UInt8(ascii: "X"), 0, 0, 0, 4])
        }
        socket?.close()
        socket = nil
    }

    private func authenticate(user: String) throws {
        var scram: ScramClient?
        while true {
            let (type, payload) = try readMessage()
            var r = ByteReader(payload)
            switch type {
            case "R":
                let code = try r.i32be()
                switch code {
                case 0: break
                case 3:
                    try sendMessage("p", cstr(config.password))
                case 5:
                    let salt = try r.take(4)
                    let inner = Hashes.md5Hex(Array((config.password + user).utf8))
                    let outer = "md5" + Hashes.md5Hex(Array(inner.utf8) + salt)
                    try sendMessage("p", cstr(outer))
                case 10:
                    var mechs: [String] = []
                    while r.remaining > 1 { mechs.append(try r.cstring()) }
                    guard mechs.contains("SCRAM-SHA-256") else {
                        throw DBError("The server asks for \(mechs.joined(separator: ", ")), which isn't supported")
                    }
                    let c = ScramClient(hash: .sha256, user: "", password: config.password)
                    scram = c
                    let first = Array(c.clientFirst().utf8)
                    var w = ByteWriter()
                    w.cstring("SCRAM-SHA-256"); w.i32be(Int32(first.count)); w.append(first)
                    try sendMessage("p", w.bytes)
                case 11:
                    guard let c = scram else { throw DBError("Unexpected SCRAM message") }
                    let final = try c.clientFinal(serverFirst: String(decoding: r.rest(), as: UTF8.self))
                    try sendMessage("p", Array(final.utf8))
                case 12:
                    if let c = scram, !c.verify(serverFinal: String(decoding: r.rest(), as: UTF8.self)) {
                        throw DBError("The server's SCRAM signature didn't match")
                    }
                default:
                    throw DBError("Unsupported authentication method (\(code))")
                }
            case "E":
                throw errorFrom(payload)
            case "Z":
                return
            default:
                continue // ParameterStatus, BackendKeyData, NoticeResponse
            }
        }
    }

    func useDatabase(_ name: String) throws {
        let previous = currentDatabase
        currentDatabase = name
        do { try connect() } catch {
            currentDatabase = previous
            try? connect()
            throw error
        }
    }

    // MARK: wire

    private func cstr(_ s: String) -> [UInt8] { Array(s.utf8) + [0] }

    private func sendMessage(_ type: Character, _ body: [UInt8]) throws {
        guard let s = socket else { throw DBError("Not connected") }
        var w = ByteWriter()
        w.u8(type.asciiValue!)
        w.i32be(Int32(body.count + 4))
        w.append(body)
        try s.write(w.bytes)
    }

    private func readMessage() throws -> (Character, [UInt8]) {
        guard let s = socket else { throw DBError("Not connected") }
        let head = try s.readExactly(5)
        var r = ByteReader(Array(head[1...]))
        let len = Int(try r.i32be())
        guard len >= 4 else { throw DBError("Bad message from the server") }
        return (Character(UnicodeScalar(head[0])), try s.readExactly(len - 4))
    }

    private func errorFrom(_ payload: [UInt8]) -> DBError {
        var r = ByteReader(payload)
        var fields: [UInt8: String] = [:]
        while let code = try? r.u8(), code != 0 {
            fields[code] = (try? r.cstring()) ?? ""
        }
        var msg = "\(fields[UInt8(ascii: "S")] ?? "ERROR"): \(fields[UInt8(ascii: "M")] ?? "unknown error")"
        if let d = fields[UInt8(ascii: "D")] { msg += "\nDETAIL: \(d)" }
        if let h = fields[UInt8(ascii: "H")] { msg += "\nHINT: \(h)" }
        if let p = fields[UInt8(ascii: "P")] { msg += "\nPosition: \(p)" }
        return DBError(msg, sqlState: fields[UInt8(ascii: "C")])
    }

    // MARK: queries

    /// COPY has its own exchange. Refuse input explicitly so the server can send ErrorResponse and
    /// ReadyForQuery. For output, drain the remaining frames but never report the discarded data as a success.
    private func refuseCopy(_ type: Character) throws -> DBError {
        let error = DBError(L("COPY with STDIN or STDOUT is not supported."))
        if type == "G" { try sendMessage("f", cstr(error.message)) }
        if type == "W" { throw error } // bidirectional replication stream, no end to drain
        return error
    }

    func send(_ sql: String) throws -> [ResultSet] {
        if config.kind == .steampipe && sql != "BEGIN READ ONLY" && sql != "ROLLBACK" {
            try requireReadQuery(sql)
        }
        if socket?.canSend != true {
            if tap.holdConnection { throw DBError("The connection was lost; the transaction was not completed.") }
            try connect()
        }
        let started = Date()
        // After submission a timeout can mean the server already executed the statement. Never replay it.
        var answered = false
        defer { if !answered { socket?.close(); socket = nil } }
        try sendMessage("Q", cstr(sql))
        var results: [ResultSet] = []
        var current: ResultSet?
        var failure: DBError?
        while true {
            let (type, payload) = try readMessage()
            var r = ByteReader(payload)
            switch type {
            case "T":
                let n = Int(try r.i16be())
                var cols: [ColumnInfo] = []
                for _ in 0..<n {
                    let name = try r.cstring()
                    // The table's OID and the column's number: 0 when the column is not a table's.
                    let table = try r.u32be()
                    let column = Int16(bitPattern: try r.u16be())
                    let oid = try r.u32be()
                    try r.skip(8)
                    cols.append(ColumnInfo(name: name, typeName: Self.typeName(oid),
                                           source: table == 0 || column <= 0 ? .computed : .postgres(table: table, column: column)))
                }
                current = ResultSet(columns: cols)
            case "D":
                let n = Int(try r.i16be())
                var row: [Cell] = []
                row.reserveCapacity(n)
                for _ in 0..<n {
                    let len = Int(try r.i32be())
                    row.append(len < 0 ? nil : String(decoding: try r.take(len), as: UTF8.self))
                }
                if current == nil { current = ResultSet() }
                current!.rows.append(row)
            case "C":
                let tag = (try? r.cstring()) ?? ""
                var rs = current ?? ResultSet()
                let parts = tag.split(separator: " ")
                if let verb = parts.first, ["INSERT", "UPDATE", "DELETE", "COPY", "SELECT", "MERGE", "MOVE", "FETCH"].contains(String(verb)),
                   let last = parts.last, let n = Int(last) {
                    rs.affectedRows = n
                }
                if rs.columns.isEmpty { rs.message = tag }
                rs.elapsed = Date().timeIntervalSince(started)
                results.append(rs)
                current = nil
            case "I":
                results.append(ResultSet(message: "Empty query"))
            case "G", "H", "W":
                failure = try refuseCopy(type)
            case "E":
                failure = errorFrom(payload)
                current = nil
            case "Z":
                answered = true
                if let f = failure { throw f }
                return results
            default:
                continue // notices, parameter status, notifications, discarded CopyData and CopyDone
            }
        }
    }

    /// One statement's rows, a batch at a time, without keeping them (see `SQLDriver.stream`). Never reconnects: a
    /// backup reads inside its own transaction.
    func stream(_ sql: String, batch: Int, _ onRows: ([[Cell]]) throws -> Void) throws -> [ColumnInfo] {
        if config.kind == .steampipe { try requireReadQuery(sql) }
        guard socket != nil else { throw DBError("The connection was lost.") }
        var cols: [ColumnInfo] = []
        var rows: [[Cell]] = []
        rows.reserveCapacity(batch)
        var failure: DBError?
        var answered = false
        do {
            try sendMessage("Q", cstr(sql))
            while true {
                let (type, payload) = try readMessage()
                var r = ByteReader(payload)
                switch type {
                case "T":
                    let n = Int(try r.i16be())
                    cols = []
                    for _ in 0..<n {
                        let name = try r.cstring()
                        try r.skip(6)
                        let oid = try r.u32be()
                        try r.skip(8)
                        cols.append(ColumnInfo(name: name, typeName: Self.typeName(oid)))
                    }
                case "D":
                    let n = Int(try r.i16be())
                    var row: [Cell] = []
                    row.reserveCapacity(n)
                    for _ in 0..<n {
                        let len = Int(try r.i32be())
                        row.append(len < 0 ? nil : String(decoding: try r.take(len), as: UTF8.self))
                    }
                    rows.append(row)
                    if rows.count >= batch {
                        try onRows(rows)
                        rows.removeAll(keepingCapacity: true)
                    }
                case "G", "H", "W":
                    failure = try refuseCopy(type)
                case "E":
                    failure = errorFrom(payload)
                case "Z":
                    answered = true
                    if let f = failure { throw f }
                    if !rows.isEmpty { try onRows(rows) }
                    return cols
                default:
                    continue
                }
            }
        } catch {
            // The server answered in full (an SQL error, or the last batch failed after it): the connection is fine.
            if answered && failure != nil { throw error }
            // Cancelled, the file failed, or the socket broke: the rest of the result is never read, so the
            // connection can't be used again.
            close()
            throw error
        }
    }

    static func typeName(_ oid: UInt32) -> String {
        switch oid {
        case 16: return "bool"
        case 17: return "bytea"
        case 18: return "char"
        case 19: return "name"
        case 20: return "int8"
        case 21: return "int2"
        case 23: return "int4"
        case 25: return "text"
        case 26: return "oid"
        case 114: return "json"
        case 142: return "xml"
        case 600: return "point"
        case 650: return "cidr"
        case 700: return "float4"
        case 701: return "float8"
        case 790: return "money"
        case 829: return "macaddr"
        case 869: return "inet"
        case 1042: return "bpchar"
        case 1043: return "varchar"
        case 1082: return "date"
        case 1083: return "time"
        case 1114: return "timestamp"
        case 1184: return "timestamptz"
        case 1186: return "interval"
        case 1266: return "timetz"
        case 1560: return "bit"
        case 1562: return "varbit"
        case 1700: return "numeric"
        case 2950: return "uuid"
        case 3802: return "jsonb"
        case 1000: return "bool[]"
        case 1001: return "bytea[]"
        case 1005: return "int2[]"
        case 1007: return "int4[]"
        case 1009: return "text[]"
        case 1015: return "varchar[]"
        case 1016: return "int8[]"
        case 1021: return "float4[]"
        case 1022: return "float8[]"
        case 1115: return "timestamp[]"
        case 1182: return "date[]"
        case 1185: return "timestamptz[]"
        case 1231: return "numeric[]"
        case 2951: return "uuid[]"
        case 199: return "json[]"
        case 3807: return "jsonb[]"
        default: return "oid:\(oid)"
        }
    }

    // MARK: catalog

    private func lit(_ s: String) -> String { dialect.literal(s) }

    func databases() throws -> [String] {
        try strings("SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY datname")
    }

    func schemas() throws -> [String] {
        let all = try strings("""
            SELECT nspname FROM pg_namespace
            WHERE nspname NOT IN ('pg_catalog','information_schema')
              AND nspname NOT LIKE 'pg\\_toast%' AND nspname NOT LIKE 'pg\\_temp%'
            ORDER BY nspname
            """)
        if config.kind == .steampipe { return all.filter { $0 != "public" } + all.filter { $0 == "public" } }
        return all.filter { $0 == "public" } + all.filter { $0 != "public" }
    }

    func tables(schema: String?) throws -> [TableRef] {
        let s = schema ?? "public"
        let rs = try query("""
            SELECT c.relname, c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(lit(s)) AND c.relkind IN ('r','p','v','m','f')
            ORDER BY c.relname
            """)
        return rs.rows.compactMap { row in
            guard let name = row[0] else { return nil }
            let kind: TableRef.Kind = (row[1] == "v" || row[1] == "m") ? .view : .table
            return TableRef(schema: s, name: name, kind: kind, materialized: row[1] == "m")
        }
    }

    private func regclass(_ t: TableRef) -> String { lit(dialect.qualified(TableRef(schema: t.schema ?? "public", name: t.name))) + "::regclass" }

    func columns(of table: TableRef) throws -> [ColumnDef] {
        let version = try serverVersionNumber()
        // indkey is zero-based. Since 11 only the first indnkeyatts entries participate in uniqueness.
        let keys = version >= 110000 ? "i.indkey[0:i.indnkeyatts-1]" : "i.indkey"
        let identity = version >= 100000 ? "a.attidentity" : "''"
        let generated = version >= 120000 ? "a.attgenerated" : "''"
        let rs = try query("""
            SELECT a.attname, format_type(a.atttypid, a.atttypmod), NOT a.attnotnull,
                   pg_get_expr(d.adbin, d.adrelid),
                   EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY(\(keys))),
                   \(identity), \(generated), col_description(a.attrelid, a.attnum)
            FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attrelid = \(regclass(table)) AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """)
        return rs.rows.map { r in
            var extra = ""
            let isGenerated = r[6] == "s" || r[6] == "v"
            if r[5] == "a" { extra = "GENERATED ALWAYS AS IDENTITY" }
            else if r[5] == "d" { extra = "GENERATED BY DEFAULT AS IDENTITY" }
            else if isGenerated {
                extra = "GENERATED ALWAYS AS (\(r[3] ?? "")) \(r[6] == "s" ? "STORED" : "VIRTUAL")"
            }
            return ColumnDef(name: r[0] ?? "", type: r[1] ?? "", nullable: r[2] == "t",
                             defaultValue: isGenerated ? nil : r[3], isPrimaryKey: r[4] == "t",
                             extra: extra, comment: r[7] ?? "")
        }
    }

    func indexes(of table: TableRef) throws -> [IndexDef] {
        let rs = try query("""
            SELECT ic.relname, i.indisunique, i.indisprimary, am.amname,
                   array_to_string(ARRAY(SELECT pg_get_indexdef(i.indexrelid, k + 1, true)
                                         FROM generate_subscripts(i.indkey, 1) k ORDER BY k), E'\\x1f')
            FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid JOIN pg_am am ON am.oid = ic.relam
            WHERE i.indrelid = \(regclass(table))
            ORDER BY i.indisprimary DESC, ic.relname
            """)
        return rs.rows.map { r in
            IndexDef(name: r[0] ?? "", columns: (r[4] ?? "").split(separator: "\u{1f}").map(String.init),
                     unique: r[1] == "t", primary: r[2] == "t", method: r[3] ?? "")
        }
    }

    // MARK: routines

    /// `server_version_num`, read once per connection.
    private var versionNum: Int?

    func serverVersionNumber() throws -> Int {
        if let v = versionNum { return v }
        let v = Int(try strings("SHOW server_version_num").first ?? "") ?? 0
        versionNum = v
        return v
    }

    func routines(schema: String?, includeExtensions: Bool) throws -> [RoutineRef] {
        let s = schema ?? "public"
        // prokind is PostgreSQL 11+; before it, proisagg / proiswindow.
        let kind = try serverVersionNumber() >= 110000 ? "p.prokind::text"
            : "CASE WHEN p.proisagg THEN 'a' WHEN p.proiswindow THEN 'w' ELSE 'f' END"
        let rs = try query("""
            SELECT p.oid::text, p.proname, pg_get_function_identity_arguments(p.oid), \(kind),
                   coalesce(pg_get_function_result(p.oid), ''),
                   EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e')
            FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = \(lit(s))
            ORDER BY p.proname, 3
            """)
        return rs.rows.compactMap { r -> RoutineRef? in
            guard r.count >= 6, let name = r[1] else { return nil }
            let k: RoutineRef.Kind = r[3] == "p" ? .procedure : r[3] == "a" ? .aggregate : r[3] == "w" ? .window : .function
            let ext = r[5] == "t"
            if ext && !includeExtensions { return nil }
            return RoutineRef(schema: s, name: name, arguments: r[2] ?? "", kind: k, result: r[4] ?? "", objectID: r[0] ?? nil, fromExtension: ext)
        }
    }

    func routineDefinition(_ r: RoutineRef) throws -> RoutineDefinition {
        guard RoutineSQL.isNumericID(r.objectID), let oid = r.objectID else { throw DBError("No routine id") }
        if r.kind == .aggregate {
            let rs = try query("""
                SELECT a.aggtransfn::regproc::text, format_type(a.aggtranstype, NULL),
                       NULLIF(a.aggfinalfn::oid, 0)::regproc::text, NULLIF(a.aggcombinefn::oid, 0)::regproc::text,
                       a.agginitval, NULLIF(a.aggsortop, 0)::regoper::text
                FROM pg_aggregate a WHERE a.aggfnoid = \(oid)
                """)
            guard let row = rs.rows.first, row.count >= 6 else { throw DBError(L("The routine is gone: reload the sidebar.")) }
            let text = RoutineSQL.pgAggregate(r, transition: row[0] ?? "", stateType: row[1] ?? "", final: row[2] ?? nil,
                                              combine: row[3] ?? nil, initial: row[4] ?? nil, sortOperator: row[5] ?? nil)
            return RoutineDefinition(text: text, editable: text + ";\n")
        }
        guard let def = try strings("SELECT pg_get_functiondef(\(oid))").first else {
            throw DBError(L("The routine is gone: reload the sidebar."))
        }
        // pg_get_functiondef already writes CREATE OR REPLACE.
        return RoutineDefinition(text: def, editable: def.trimmingCharacters(in: .whitespacesAndNewlines) + ";\n")
    }

    func ddl(of table: TableRef) throws -> String {
        let name = dialect.qualified(TableRef(schema: table.schema ?? "public", name: table.name))
        let kind = try strings("SELECT relkind::text FROM pg_class WHERE oid = \(regclass(table))").first ?? "r"
        if kind == "v" || kind == "m" {
            let def = try strings("SELECT pg_get_viewdef(\(regclass(table)), true)").first ?? ""
            return "CREATE \(kind == "m" ? "MATERIALIZED " : "")VIEW \(name) AS\n\(def)"
        }
        let cols = try columns(of: table)
        var lines = cols.map { c -> String in
            var l = "  \(dialect.quoteIdent(c.name)) \(c.type)"
            if !c.extra.isEmpty { l += " \(c.extra)" }
            if let d = c.defaultValue { l += " DEFAULT \(d)" }
            if !c.nullable { l += " NOT NULL" }
            return l
        }
        let constraints = try query("""
            SELECT conname, pg_get_constraintdef(oid, true) FROM pg_constraint
            WHERE conrelid = \(regclass(table)) ORDER BY contype = 'p' DESC, conname
            """)
        for r in constraints.rows {
            lines.append("  CONSTRAINT \(dialect.quoteIdent(r[0] ?? "")) \(r[1] ?? "")")
        }
        var out = "CREATE TABLE \(name) (\n\(lines.joined(separator: ",\n"))\n);"
        let idx = try strings("""
            SELECT pg_get_indexdef(i.indexrelid) FROM pg_index i
            WHERE i.indrelid = \(regclass(table))
              AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = i.indexrelid)
            """)
        for i in idx { out += "\n\(i);" }
        for c in cols where !c.comment.isEmpty {
            out += "\nCOMMENT ON COLUMN \(name).\(dialect.quoteIdent(c.name)) IS \(lit(c.comment));"
        }
        return out
    }
}
