import Foundation
import Security

/// MySQL and MariaDB over the classic client/server protocol, text-query mode.
final class MySQLDriver: SQLDriver, @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let dialect = SQLDialect.mysql
    private var config: ConnectionConfig
    private var socket: Socket?
    private var seq: UInt8 = 0
    private(set) var currentDatabase: String
    private(set) var serverVersion = ""
    let tap = QueryTap()

    private enum Cap {
        static let longPassword: UInt32 = 0x1
        static let longFlag: UInt32 = 0x4
        static let connectWithDB: UInt32 = 0x8
        static let protocol41: UInt32 = 0x200
        static let ssl: UInt32 = 0x800
        static let transactions: UInt32 = 0x2000
        static let secureConnection: UInt32 = 0x8000
        static let multiStatements: UInt32 = 0x10000
        static let multiResults: UInt32 = 0x20000
        static let psMultiResults: UInt32 = 0x40000
        static let pluginAuth: UInt32 = 0x80000
        static let pluginAuthLenenc: UInt32 = 0x200000
    }

    private static let moreResultsFlag: UInt16 = 0x0008
    private static let charset: UInt8 = 45 // utf8mb4_general_ci, known to MySQL 5.5+ and MariaDB

    init(config: ConnectionConfig) {
        self.config = config
        currentDatabase = config.database
    }

    deinit { close() }

    // MARK: packets

    private func readPacket() throws -> [UInt8] {
        guard let s = socket else { throw DBError("Not connected") }
        var out = [UInt8]()
        while true {
            let h = try s.readExactly(4)
            let len = Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16
            seq = h[3] &+ 1
            out += try s.readExactly(len)
            if len < 0xffffff { return out }
        }
    }

    private func writePacket(_ body: [UInt8]) throws {
        guard let s = socket else { throw DBError("Not connected") }
        var data = [UInt8]()
        var offset = 0
        repeat {
            let n = min(0xffffff, body.count - offset)
            data += [UInt8(n & 0xff), UInt8((n >> 8) & 0xff), UInt8(n >> 16), seq]
            data += body[offset..<(offset + n)]
            seq &+= 1
            offset += n
            if n < 0xffffff { break }
        } while true
        try s.write(data)
    }

    private func serverError(_ p: [UInt8]) -> DBError {
        var r = ByteReader(p)
        _ = try? r.u8()
        let code = (try? r.u16le()) ?? 0
        var state = ""
        if r.remaining > 0 && r.bytes[r.pos] == UInt8(ascii: "#") {
            _ = try? r.u8()
            state = String(decoding: (try? r.take(5)) ?? [], as: UTF8.self)
        }
        let msg = String(decoding: r.rest(), as: UTF8.self)
        return DBError(state.isEmpty ? "ERROR \(code): \(msg)" : "ERROR \(code) (\(state)): \(msg)")
    }

    // MARK: connection

    func connect() throws {
        close()
        let s = Socket(host: config.host, port: config.port)
        try s.connect(tlsLater: config.useTLS)
        socket = s
        do {
            try handshake()
            s.setReadTimeout(300)
        } catch {
            close()
            throw error
        }
    }

    func close() {
        if let s = socket, s.isOpen {
            seq = 0
            try? writePacket([0x01])
        }
        socket?.close()
        socket = nil
    }

    private func handshake() throws {
        seq = 0
        let hello = try readPacket()
        if hello.first == 0xff { throw serverError(hello) }
        var r = ByteReader(hello)
        let proto = try r.u8()
        guard proto == 10 else { throw DBError("Unsupported MySQL protocol version \(proto)") }
        serverVersion = try r.cstring()
        try r.skip(4)
        var scramble = try r.take(8)
        try r.skip(1)
        var serverCaps = UInt32(try r.u16le())
        if r.remaining > 0 {
            try r.skip(3)
            serverCaps |= UInt32(try r.u16le()) << 16
            let authLen = Int(try r.u8())
            try r.skip(10)
            if serverCaps & Cap.secureConnection != 0 {
                let part2 = try r.take(max(13, authLen - 8))
                scramble += part2.prefix(12)
            }
        }
        var plugin = "mysql_native_password"
        if serverCaps & Cap.pluginAuth != 0, r.remaining > 0 {
            let rest = r.rest()
            plugin = String(decoding: rest.prefix { $0 != 0 }, as: UTF8.self)
        }

        var caps = Cap.longPassword | Cap.longFlag | Cap.protocol41 | Cap.transactions | Cap.secureConnection |
            Cap.multiStatements | Cap.multiResults | Cap.psMultiResults | Cap.pluginAuth | Cap.pluginAuthLenenc
        if !currentDatabase.isEmpty { caps |= Cap.connectWithDB }
        caps &= serverCaps | Cap.connectWithDB

        if config.useTLS {
            guard serverCaps & Cap.ssl != 0 else { throw DBError("The server doesn't accept TLS connections") }
            caps |= Cap.ssl
            var w = ByteWriter()
            w.u32le(caps); w.u32le(1 << 24); w.u8(Self.charset); w.append([UInt8](repeating: 0, count: 23))
            try writePacket(w.bytes)
            // The certificate is checked unless the connection says not to (`tlsSkipVerify`).
            try socket!.startTLS(serverName: config.tlsServerName, trust: config.tlsTrust)
        }

        let user = config.user.isEmpty ? "root" : config.user
        let authData = try initialAuth(plugin: plugin, scramble: scramble)
        var w = ByteWriter()
        w.u32le(caps); w.u32le(1 << 24); w.u8(Self.charset); w.append([UInt8](repeating: 0, count: 23))
        w.cstring(user)
        if caps & Cap.pluginAuthLenenc != 0 {
            w.append(lenenc(authData.count)); w.append(authData)
        } else {
            w.u8(UInt8(authData.count)); w.append(authData)
        }
        if caps & Cap.connectWithDB != 0 { w.cstring(currentDatabase) }
        if caps & Cap.pluginAuth != 0 { w.cstring(plugin) }
        try writePacket(w.bytes)
        try finishAuth(plugin: plugin, scramble: scramble)
    }

    /// Why a server asking for the password in clear (`mysql_clear_password`) over a connection without TLS is refused.
    static var clearPasswordRefused: String {
        L("The server asked for the password in clear text (mysql_clear_password) over a connection without TLS, so it was not sent. Turn on Use TLS for this connection.")
    }

    private func initialAuth(plugin: String, scramble: [UInt8]) throws -> [UInt8] {
        let pw = Array(config.password.utf8)
        switch plugin {
        case "mysql_native_password":
            guard !pw.isEmpty else { return [] }
            let h1 = Hashes.sha1(pw)
            let h2 = Hashes.sha1(scramble + Hashes.sha1(h1))
            return zip(h1, h2).map { $0 ^ $1 }
        case "caching_sha2_password":
            guard !pw.isEmpty else { return [] }
            let h1 = Hashes.sha256(pw)
            let h2 = Hashes.sha256(Hashes.sha256(h1) + scramble)
            return zip(h1, h2).map { $0 ^ $1 }
        case "sha256_password":
            if pw.isEmpty { return [0] }
            return socket?.isTLS == true ? pw + [0] : [1]
        case "mysql_clear_password":
            // The password itself: only inside TLS. Without it anyone on the way (or a server pretending to be this
            // one) would read it; the mysql client refuses it the same way unless told otherwise.
            guard socket?.isTLS == true else { throw DBError(Self.clearPasswordRefused) }
            return pw + [0]
        case "client_ed25519":
            throw DBError("This user signs in with ed25519, which isn't supported yet. Use mysql_native_password for this user.")
        default:
            throw DBError("Unsupported sign-in method \(plugin)")
        }
    }

    private func finishAuth(plugin startPlugin: String, scramble startScramble: [UInt8]) throws {
        var plugin = startPlugin
        var scramble = startScramble
        while true {
            let p = try readPacket()
            guard let first = p.first else { throw DBError("Empty answer while signing in") }
            switch first {
            case 0x00:
                return
            case 0xff:
                throw serverError(p)
            case 0xfe:
                var r = ByteReader(Array(p.dropFirst()))
                plugin = (try? r.cstring()) ?? "mysql_native_password"
                var data = r.rest()
                if data.last == 0 { data.removeLast() }
                scramble = data
                try writePacket(try initialAuth(plugin: plugin, scramble: scramble))
            case 0x01:
                let more = Array(p.dropFirst())
                if plugin == "caching_sha2_password", more.count == 1 {
                    if more[0] == 0x03 { continue }
                    if more[0] == 0x04 {
                        if socket?.isTLS == true {
                            try writePacket(Array(config.password.utf8) + [0])
                        } else {
                            try writePacket([0x02])
                        }
                        continue
                    }
                }
                let pem = String(decoding: more, as: UTF8.self)
                guard pem.contains("BEGIN") else { throw DBError("Unexpected sign-in data from the server") }
                try writePacket(try rsaEncryptPassword(pem: pem, scramble: scramble))
            default:
                throw DBError("Unexpected sign-in answer (\(first))")
            }
        }
    }

    private func rsaEncryptPassword(pem: String, scramble: [UInt8]) throws -> [UInt8] {
        let b64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard var der = Data(base64Encoded: b64).map({ [UInt8]($0) }) else { throw DBError("The server's public key couldn't be read") }
        if pem.contains("BEGIN PUBLIC KEY") { der = try Self.pkcs1FromSPKI(der) }
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attrs as CFDictionary, &err) else {
            throw DBError("The server's public key couldn't be used")
        }
        let pw = Array(config.password.utf8) + [0]
        let mixed = pw.enumerated().map { $0.element ^ scramble[$0.offset % max(1, scramble.count)] }
        guard let enc = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, Data(mixed) as CFData, &err) else {
            throw DBError("The password couldn't be encrypted for the server")
        }
        return [UInt8](enc as Data)
    }

    /// SubjectPublicKeyInfo → the PKCS#1 RSAPublicKey inside its BIT STRING.
    private static func pkcs1FromSPKI(_ der: [UInt8]) throws -> [UInt8] {
        var r = ByteReader(der)
        func header() throws -> (tag: UInt8, len: Int) {
            let tag = try r.u8()
            var len = Int(try r.u8())
            if len & 0x80 != 0 {
                let n = len & 0x7f
                len = try r.take(n).reduce(0) { $0 << 8 | Int($1) }
            }
            return (tag, len)
        }
        guard try header().tag == 0x30 else { throw DBError("Bad public key") }
        let algo = try header()
        try r.skip(algo.len)
        let bits = try header()
        guard bits.tag == 0x03 else { throw DBError("Bad public key") }
        try r.skip(1)
        return try r.take(bits.len - 1)
    }

    /// COM_INIT_DB, recorded in the log as the `USE` it stands for.
    func useDatabase(_ name: String) throws {
        try tap.record("USE \(dialect.quoteIdent(name))", database: currentDatabase, summary: QueryTap.none) {
            if socket == nil { try connect() }
            seq = 0
            try writePacket([0x02] + Array(name.utf8))
            let p = try readPacket()
            if p.first == 0xff { throw serverError(p) }
        }
        currentDatabase = name
    }

    // MARK: queries

    private func lenenc(_ n: Int) -> [UInt8] {
        switch n {
        case ..<251: return [UInt8(n)]
        case ..<0x10000: return [0xfc, UInt8(n & 0xff), UInt8(n >> 8)]
        case ..<0x1000000: return [0xfd, UInt8(n & 0xff), UInt8((n >> 8) & 0xff), UInt8(n >> 16)]
        default:
            var w = ByteWriter(); w.u8(0xfe); w.u64le(UInt64(n)); return w.bytes
        }
    }

    private func readLenenc(_ r: inout ByteReader) throws -> UInt64? {
        let b = try r.u8()
        switch b {
        case 0xfb: return nil
        case 0xfc: return UInt64(try r.u16le())
        case 0xfd: let t = try r.take(3); return UInt64(t[0]) | UInt64(t[1]) << 8 | UInt64(t[2]) << 16
        case 0xfe: return try r.u64le()
        default: return UInt64(b)
        }
    }

    private func lenencString(_ r: inout ByteReader) throws -> [UInt8]? {
        guard let n = try readLenenc(&r) else { return nil }
        return try r.take(Int(n))
    }

    private struct Field {
        var name: String; var type: UInt8; var flags: UInt16; var charset: UInt16
        /// Where the column comes from (read by `send` only).
        var source: ColumnSource? = nil
    }

    func send(_ sql: String) throws -> [ResultSet] {
        if socket?.canSend != true {
            if tap.holdConnection { throw DBError("The connection was lost; the transaction was not completed.") }
            try connect()
        }
        let started = Date()
        // A failed send may already have reached the server. Discard incomplete exchanges without
        // retrying the command. An ERR packet, like the final EOF or OK, ends the exchange cleanly.
        var answered = false
        defer { if !answered { socket?.close(); socket = nil } }
        func response() throws -> [UInt8] {
            let p = try readPacket()
            if p.first == 0xff { answered = true; throw serverError(p) }
            return p
        }
        seq = 0
        try writePacket([0x03] + Array(sql.utf8))
        var results: [ResultSet] = []
        while true {
            let p = try response()
            guard let first = p.first else { throw DBError("Empty answer from the server") }
            if first == 0xfb { throw DBError("LOAD DATA LOCAL INFILE isn't supported") }
            var r = ByteReader(p)
            if first == 0x00 {
                _ = try r.u8()
                let affected = Int(try readLenenc(&r) ?? 0)
                let insertId = try readLenenc(&r) ?? 0
                let status = try r.u16le()
                var rs = ResultSet(affectedRows: affected, message: "\(affected) row(s) affected" + (insertId > 0 ? ", last insert id \(insertId)" : ""))
                rs.elapsed = Date().timeIntervalSince(started)
                results.append(rs)
                if status & Self.moreResultsFlag == 0 { answered = true; return results }
                continue
            }
            let count = Int(try readLenenc(&r) ?? 0)
            var fields: [Field] = []
            for _ in 0..<count {
                var c = ByteReader(try response())
                // catalog, schema, table (as aliased), org_table (the table itself), name, org_name (the column itself)
                func text(_ b: [UInt8]?) -> String { String(decoding: b ?? [], as: UTF8.self) }
                _ = try lenencString(&c)
                let schema = text(try lenencString(&c))
                _ = try lenencString(&c)
                let orgTable = text(try lenencString(&c))
                let name = text(try lenencString(&c))
                let orgName = text(try lenencString(&c))
                _ = try readLenenc(&c)
                let charset = try c.u16le()
                try c.skip(4)
                let type = try c.u8()
                let flags = try c.u16le()
                fields.append(Field(name: name, type: type, flags: flags, charset: charset,
                                    source: orgTable.isEmpty || orgName.isEmpty ? .computed
                                        : .table(schema: schema.isEmpty ? nil : schema, table: orgTable, column: orgName)))
            }
            var status: UInt16 = 0
            _ = try response() // EOF after field definitions
            var rs = ResultSet(columns: fields.map { ColumnInfo(name: $0.name, typeName: Self.typeName($0), source: $0.source) })
            while true {
                let row = try response()
                if row.first == 0xfe && row.count < 9 {
                    var e = ByteReader(row)
                    try e.skip(1)
                    if e.remaining >= 4 { try e.skip(2); status = try e.u16le() }
                    break
                }
                var rr = ByteReader(row)
                var cells: [Cell] = []
                cells.reserveCapacity(fields.count)
                for f in fields {
                    guard let raw = try lenencString(&rr) else { cells.append(nil); continue }
                    cells.append(Self.isBinary(f) ? "0x" + raw.hex.uppercased() : String(decoding: raw, as: UTF8.self))
                }
                rs.rows.append(cells)
            }
            rs.affectedRows = rs.rows.count
            rs.elapsed = Date().timeIntervalSince(started)
            results.append(rs)
            if status & Self.moreResultsFlag == 0 { answered = true; return results }
        }
    }

    /// One statement's rows, a batch at a time, without keeping them (see `SQLDriver.stream`). Binary columns come
    /// as `0x` and hex digits, like `send`. Never reconnects: a backup reads inside its own transaction.
    func stream(_ sql: String, batch: Int, _ onRows: ([[Cell]]) throws -> Void) throws -> [ColumnInfo] {
        guard socket != nil else { throw DBError("The connection was lost.") }
        var serverFailed = false
        do {
            seq = 0
            try writePacket([0x03] + Array(sql.utf8))
            let head = try readPacket()
            guard let first = head.first else { throw DBError("Empty answer from the server") }
            if first == 0xff { serverFailed = true; throw serverError(head) }
            if first == 0x00 { return [] }
            var r = ByteReader(head)
            let count = Int(try readLenenc(&r) ?? 0)
            var fields: [Field] = []
            for _ in 0..<count {
                var c = ByteReader(try readPacket())
                for _ in 0..<4 { _ = try lenencString(&c) }
                let name = String(decoding: try lenencString(&c) ?? [], as: UTF8.self)
                _ = try lenencString(&c)
                _ = try readLenenc(&c)
                let charset = try c.u16le()
                try c.skip(4)
                let type = try c.u8()
                let flags = try c.u16le()
                fields.append(Field(name: name, type: type, flags: flags, charset: charset))
            }
            let eof = try readPacket()
            if eof.first == 0xff { serverFailed = true; throw serverError(eof) }
            let binary = fields.map(Self.isBinary)
            var rows: [[Cell]] = []
            rows.reserveCapacity(batch)
            var status: UInt16 = 0
            while true {
                let row = try readPacket()
                if row.first == 0xff { serverFailed = true; throw serverError(row) }
                if row.first == 0xfe && row.count < 9 {
                    var e = ByteReader(row)
                    try e.skip(1)
                    if e.remaining >= 4 { try e.skip(2); status = try e.u16le() }
                    break
                }
                var rr = ByteReader(row)
                var cells: [Cell] = []
                cells.reserveCapacity(fields.count)
                for i in 0..<fields.count {
                    guard let raw = try lenencString(&rr) else { cells.append(nil); continue }
                    cells.append(binary[i] ? "0x" + Self.upperHex(raw) : String(decoding: raw, as: UTF8.self))
                }
                rows.append(cells)
                if rows.count >= batch {
                    try onRows(rows)
                    rows.removeAll(keepingCapacity: true)
                }
            }
            if !rows.isEmpty { try onRows(rows) }
            if status & Self.moreResultsFlag != 0 { throw DBError("Only one statement can be read at a time.") }
            return fields.map { ColumnInfo(name: $0.name, typeName: Self.typeName($0)) }
        } catch {
            // An SQL error ends the answer cleanly. Anything else (cancelled, the file failed, the socket broke) leaves
            // the rest of the result unread, so the connection can't be used again.
            if !serverFailed { close() }
            throw error
        }
    }

    /// Hex digits, upper case, quickly (a backup writes blobs of megabytes this way).
    static func upperHex(_ bytes: [UInt8]) -> String {
        let digits: [UInt8] = Array("0123456789ABCDEF".utf8)
        return String(unsafeUninitializedCapacity: bytes.count * 2) { buf in
            var i = 0
            for b in bytes {
                buf[i] = digits[Int(b >> 4)]
                buf[i + 1] = digits[Int(b & 0x0f)]
                i += 2
            }
            return i
        }
    }

    private static func isBinary(_ f: Field) -> Bool {
        guard f.charset == 63 else { return false }
        return [15, 16, 249, 250, 251, 252, 253, 254, 255].contains(f.type)
    }

    private static func typeName(_ f: Field) -> String {
        let binary = f.charset == 63
        var name: String
        switch f.type {
        case 0, 246: name = "decimal"
        case 1: name = "tinyint"
        case 2: name = "smallint"
        case 3: name = "int"
        case 4: name = "float"
        case 5: name = "double"
        case 6: name = "null"
        case 7: name = "timestamp"
        case 8: name = "bigint"
        case 9: name = "mediumint"
        case 10, 14: name = "date"
        case 11: name = "time"
        case 12: name = "datetime"
        case 13: name = "year"
        case 15, 253: name = binary ? "varbinary" : "varchar"
        case 16: name = "bit"
        case 245: name = "json"
        case 247: name = "enum"
        case 248: name = "set"
        case 249, 250, 251, 252: name = binary ? "blob" : "text"
        case 254:
            if f.flags & 256 != 0 { name = "enum" } else if f.flags & 2048 != 0 { name = "set" } else { name = binary ? "binary" : "char" }
        case 255: name = "geometry"
        default: name = "type:\(f.type)"
        }
        if f.flags & 32 != 0 && [0, 1, 2, 3, 4, 5, 8, 9, 246].contains(f.type) { name += " unsigned" }
        return name
    }

    // MARK: catalog

    private func lit(_ s: String) -> String { dialect.literal(s) }

    private func dbExpr(_ schema: String?) -> String {
        if let s = schema, !s.isEmpty { return lit(s) }
        return currentDatabase.isEmpty ? "DATABASE()" : lit(currentDatabase)
    }

    func databases() throws -> [String] { try strings("SHOW DATABASES") }

    func schemas() throws -> [String] { [] }

    func tables(schema: String?) throws -> [TableRef] {
        let rs = try query("""
            SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = \(dbExpr(schema)) ORDER BY TABLE_NAME
            """)
        return rs.rows.compactMap { r in
            guard let name = r[0] else { return nil }
            let type = r[1] ?? ""
            let kind: TableRef.Kind = type == "SYSTEM VIEW" ? .system : (type.contains("VIEW") ? .view : .table)
            return TableRef(schema: schema, name: name, kind: kind)
        }
    }

    func columns(of table: TableRef) throws -> [ColumnDef] {
        let rs = try query("""
            SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, COLUMN_KEY, EXTRA, COLUMN_COMMENT
            FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = \(dbExpr(table.schema)) AND TABLE_NAME = \(lit(table.name))
            ORDER BY ORDINAL_POSITION
            """)
        return rs.rows.map { r in
            ColumnDef(name: r[0] ?? "", type: r[1] ?? "", nullable: r[2] == "YES", defaultValue: r[3],
                      isPrimaryKey: r[4] == "PRI", extra: r[5] ?? "", comment: r[6] ?? "")
        }
    }

    func indexes(of table: TableRef) throws -> [IndexDef] {
        let rs = try query("SHOW INDEX FROM \(dialect.qualified(table))")
        let idx = Dictionary(uniqueKeysWithValues: rs.columns.enumerated().map { ($1.name.lowercased(), $0) })
        func col(_ row: [Cell], _ name: String) -> String? { idx[name].flatMap { row[$0] } }
        var order: [String] = []
        var byName: [String: IndexDef] = [:]
        for row in rs.rows {
            let name = col(row, "key_name") ?? ""
            if byName[name] == nil {
                order.append(name)
                byName[name] = IndexDef(name: name, columns: [], unique: col(row, "non_unique") == "0",
                                        primary: name == "PRIMARY", method: col(row, "index_type") ?? "")
            }
            byName[name]!.columns.append(col(row, "column_name") ?? col(row, "expression") ?? "")
        }
        return order.compactMap { byName[$0] }
    }

    // MARK: routines

    var isMariaDB: Bool { serverVersion.contains("MariaDB") }

    /// The current database's functions and procedures (MySQL has no overloads; the arguments are for display).
    func routines(schema: String?, includeExtensions: Bool) throws -> [RoutineRef] {
        let rs = try query("""
            SELECT r.ROUTINE_NAME, r.ROUTINE_TYPE, r.DTD_IDENTIFIER,
                   (SELECT GROUP_CONCAT(CONCAT_WS(' ', IF(r.ROUTINE_TYPE = 'PROCEDURE', p.PARAMETER_MODE, NULL), p.PARAMETER_NAME, p.DTD_IDENTIFIER)
                           ORDER BY p.ORDINAL_POSITION SEPARATOR ', ')
                    FROM information_schema.PARAMETERS p
                    WHERE p.SPECIFIC_SCHEMA = r.ROUTINE_SCHEMA AND p.SPECIFIC_NAME = r.SPECIFIC_NAME
                      AND p.ROUTINE_TYPE = r.ROUTINE_TYPE AND p.ORDINAL_POSITION > 0)
            FROM information_schema.ROUTINES r
            WHERE r.ROUTINE_SCHEMA = \(dbExpr(schema)) AND r.ROUTINE_TYPE IN ('FUNCTION', 'PROCEDURE')
            ORDER BY r.ROUTINE_NAME
            """)
        return rs.rows.compactMap { r in
            guard r.count >= 4, let name = r[0] else { return nil }
            return RoutineRef(schema: schema, name: name, arguments: r[3] ?? "", kind: r[1] == "PROCEDURE" ? .procedure : .function,
                              result: r[2] ?? "")
        }
    }

    func routineDefinition(_ r: RoutineRef) throws -> RoutineDefinition {
        let db = (r.schema?.isEmpty == false ? r.schema! : currentDatabase)
        let kw = RoutineSQL.keyword(r.kind)
        let rs = try query("SHOW CREATE \(kw) \(dialect.quoteIdent(db)).\(dialect.quoteIdent(r.name))")
        let col = rs.columns.firstIndex { $0.name.hasPrefix("Create ") } ?? 2
        guard let row = rs.rows.first, col < row.count else { throw DBError(L("The routine is gone: reload the sidebar.")) }
        guard let text = row[col] else {
            // MySQL leaves the text out for an account that is neither its definer nor has SHOW_ROUTINE / SELECT on
            // mysql.proc.
            throw DBError(L("The server did not return the definition: this account may see it only as its definer or with the SHOW_ROUTINE privilege."))
        }
        return RoutineDefinition(text: text, editable: RoutineSQL.mysqlEditable(text, r, database: db, mariadb: isMariaDB))
    }

    func ddl(of table: TableRef) throws -> String {
        let kind = table.kind == .view ? "VIEW" : "TABLE"
        let rs = try query("SHOW CREATE \(kind) \(dialect.qualified(table))")
        guard let row = rs.rows.first, row.count > 1 else { return "" }
        return (row[1] ?? "") + ";"
    }
}
