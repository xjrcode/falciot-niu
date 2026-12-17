import Foundation

/// Microsoft SQL Server over its own wire protocol (TDS 7.4), written from the public protocol
/// description. Blocking; call it from the connection's background queue.
final class SQLServerDriver: SQLDriver, @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let dialect = SQLDialect.sqlserver
    let tap = QueryTap()
    private(set) var currentDatabase: String
    private let config: ConnectionConfig
    private var socket: Socket?
    private var packetSize = 4096
    /// Login-only encryption: TLS protects LOGIN7, everything after it is plain text.
    private var plainAfterLogin = false
    private var transactionDescriptor = [UInt8](repeating: 0, count: 8)

    init(config: ConnectionConfig) {
        self.config = config
        self.currentDatabase = config.database.isEmpty ? "master" : config.database
    }

    // MARK: - Connection

    func connect() throws {
        close()
        let s = Socket(host: config.host, port: config.port == 0 ? 1433 : config.port)
        try s.connect(tlsLater: true)
        socket = s
        var connected = false
        defer { if !connected { close() } }

        // PRELOGIN: ask for encryption when the connection says so.
        let clientEncrypt: UInt8 = config.useTLS ? 0x01 : 0x00
        try sendMessage(type: 0x12, payload: preloginPayload(encrypt: clientEncrypt))
        let answer = try readMessage()
        let serverEncrypt = parsePreloginEncryption(answer)

        enum Mode { case none, loginOnly, full }
        let mode: Mode
        switch serverEncrypt {
        case 0x02: // the server can't encrypt
            if config.useTLS { throw DBError("The server doesn't support encryption, but the connection asks for TLS") }
            mode = .none
        case 0x00: mode = config.useTLS ? .full : .loginOnly
        default: mode = .full // ENCRYPT_ON or ENCRYPT_REQ
        }
        // The certificate is checked when the connection asks for TLS (unless it says not to, `tlsSkipVerify`). The
        // login-only encryption of a connection without TLS, and encryption the server insists on, keep accepting
        // any certificate, as the official drivers do with Encrypt off (SQL Server's own certificate is self-signed).
        if mode == .none { try s.stayPlain() } else { try handshakeTLS(s, loginOnly: mode == .loginOnly, trust: config.useTLS ? config.tlsTrust : nil) }

        try sendMessage(type: 0x10, payload: login7Payload())
        if mode == .loginOnly { plainAfterLogin = true }

        let tokens = try readMessage()
        var parser = TDSParser(owner: self)
        _ = try parser.parse(tokens)
        if !parser.loginAcknowledged {
            throw DBError(parser.firstError ?? "The server refused the login")
        }
        s.setReadTimeout(300)
        connected = true
    }

    func close() {
        socket?.close()
        socket = nil
        // All three belong to the old TDS session. Reusing its descriptor fails the first batch after reconnect.
        transactionDescriptor = [UInt8](repeating: 0, count: 8)
        packetSize = 4096
        plainAfterLogin = false
    }

    /// TLS handshake records travel inside PRELOGIN (0x12) packets, each flight one message; once
    /// it's done, TLS records go straight over the socket (login-only: just LOGIN7, then plain text).
    private func handshakeTLS(_ s: Socket, loginOnly: Bool, trust: TLSTrust?) throws {
        let size = packetSize
        try s.startTLS(serverName: config.tlsServerName, trust: trust, framing: TLSFraming(
            headerLength: 8,
            packetLength: { Int($0[2]) << 8 | Int($0[3]) },
            wrap: { Self.packets(type: 0x12, payload: $0, packetSize: size) },
            plainAfterFirstWrite: loginOnly))
    }

    private func preloginPayload(encrypt: UInt8) -> [UInt8] {
        // option, data
        let options: [(UInt8, [UInt8])] = [
            (0x00, [0x10, 0x00, 0x00, 0x00, 0x00, 0x00]),           // VERSION
            (0x01, [encrypt]),                                      // ENCRYPTION
            (0x02, [0x00]),                                         // INSTOPT
            (0x03, [UInt8](repeating: 0, count: 4)),                // THREADID
            (0x04, [0x00]),                                         // MARS off
        ]
        var w = ByteWriter()
        var offset = options.count * 5 + 1
        var data = [UInt8]()
        for (token, bytes) in options {
            w.u8(token); w.u16be(UInt16(offset)); w.u16be(UInt16(bytes.count))
            offset += bytes.count
            data += bytes
        }
        w.u8(0xFF)
        w.append(data)
        return w.bytes
    }

    private func parsePreloginEncryption(_ b: [UInt8]) -> UInt8 {
        var i = 0
        while i + 5 <= b.count, b[i] != 0xFF {
            let token = b[i]
            let off = Int(b[i + 1]) << 8 | Int(b[i + 2])
            if token == 0x01, off < b.count { return b[off] }
            i += 5
        }
        return 0x02
    }

    private func login7Payload() -> [UInt8] {
        func ucs2(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] } }
        let password = ucs2(config.password).map { b -> UInt8 in ((b << 4) | (b >> 4)) ^ 0xA5 }
        let fields: [[UInt8]] = [
            ucs2("Niu-Mac"),                         // HostName
            ucs2(config.user),                            // UserName
            password,                                     // Password
            ucs2("Niu"),                              // AppName
            ucs2(config.tlsServerName),                   // ServerName (the real host, also through a tunnel)
            [],                                           // Unused / extension
            ucs2("Niu"),                              // CltIntName
            [],                                           // Language
            ucs2(currentDatabase),                        // Database
        ]
        let fixed = 94
        var w = ByteWriter()
        w.u32le(0) // total length, patched below
        w.u32le(0x7400_0004)
        w.u32le(UInt32(packetSize))
        w.u32le(0x0700_0000)
        w.u32le(UInt32(ProcessInfo.processInfo.processIdentifier))
        w.u32le(0)
        w.u8(0xE0); w.u8(0x03); w.u8(0x00); w.u8(0x00)
        w.i32le(0)
        w.u32le(0x0409)
        var offset = fixed
        var data = [UInt8]()
        for f in fields {
            w.u16le(UInt16(offset)); w.u16le(UInt16(f.count / 2))
            offset += f.count
            data += f
        }
        w.append([UInt8](repeating: 0, count: 6))   // ClientID
        w.u16le(UInt16(offset)); w.u16le(0)         // SSPI
        w.u16le(UInt16(offset)); w.u16le(0)         // AtchDBFile
        w.u16le(UInt16(offset)); w.u16le(0)         // ChangePassword
        w.u32le(0)                                  // cbSSPILong
        w.append(data)
        var bytes = w.bytes
        let total = UInt32(bytes.count)
        for i in 0..<4 { bytes[i] = UInt8((total >> (8 * UInt32(i))) & 0xff) }
        return bytes
    }

    // MARK: - Packets

    private func sendMessage(type: UInt8, payload: [UInt8]) throws {
        guard let s = socket else { throw DBError("Not connected") }
        let chunk = max(512, packetSize) - 8
        var pos = 0
        var packetID: UInt8 = 1
        repeat {
            let end = min(payload.count, pos + chunk)
            let w = Self.packet(type: type, payload: payload[pos..<end], last: end == payload.count, id: packetID)
            if plainAfterLogin { try s.writePlain(Data(w)) } else { try s.write(w) }
            pos = end
            packetID &+= 1
        } while pos < payload.count
    }

    private static func packet(type: UInt8, payload: ArraySlice<UInt8>, last: Bool, id: UInt8) -> [UInt8] {
        var w = ByteWriter()
        w.u8(type); w.u8(last ? 0x01 : 0x00)
        w.u16be(UInt16(8 + payload.count)); w.u16be(0)
        w.u8(id); w.u8(0)
        w.append(Array(payload))
        return w.bytes
    }

    /// A whole message as packets, as `sendMessage` sends it.
    private static func packets(type: UInt8, payload: [UInt8], packetSize: Int) -> [UInt8] {
        let chunk = max(512, packetSize) - 8
        var out = [UInt8]()
        var pos = 0
        var packetID: UInt8 = 1
        repeat {
            let end = min(payload.count, pos + chunk)
            out += packet(type: type, payload: payload[pos..<end], last: end == payload.count, id: packetID)
            pos = end
            packetID &+= 1
        } while pos < payload.count
        return out
    }

    private func readPacket() throws -> (status: UInt8, payload: [UInt8]) {
        guard let s = socket else { throw DBError("Not connected") }
        let plain = plainAfterLogin
        let header = plain ? try s.readPlain(8) : try s.readExactly(8)
        let length = Int(header[2]) << 8 | Int(header[3])
        guard length >= 8 else { throw DBError("Invalid packet from the server") }
        let body = plain ? try s.readPlain(length - 8) : try s.readExactly(length - 8)
        return (header[1], body)
    }

    private func readMessage() throws -> [UInt8] {
        var out = [UInt8]()
        while true {
            let p = try readPacket()
            out += p.payload
            if p.status & 0x01 != 0 { return out }
        }
    }

    // MARK: - Queries

    func send(_ sql: String) throws -> [ResultSet] {
        guard socket != nil else { throw DBError("Not connected") }
        let start = Date()
        var w = ByteWriter()
        w.u32le(22); w.u32le(18); w.u16le(2)
        w.append(transactionDescriptor)
        w.u32le(1)
        for u in sql.utf16 { w.u16le(u) }
        let tokens: [UInt8]
        do {
            try sendMessage(type: 0x01, payload: w.bytes)
            tokens = try readMessage()
        } catch {
            close()
            throw error
        }
        var parser = TDSParser(owner: self)
        var results = try parser.parse(tokens)
        if let err = parser.firstError { throw DBError(err) }
        if results.isEmpty {
            results = [ResultSet(message: parser.messages.isEmpty ? "Query executed" : parser.messages.joined(separator: "\n"))]
        }
        else if !parser.messages.isEmpty, results[results.count - 1].message == nil {
            results[results.count - 1].message = parser.messages.joined(separator: "\n")
        }
        let elapsed = Date().timeIntervalSince(start)
        for i in results.indices { results[i].elapsed = elapsed }
        return results
    }

    fileprivate func environmentChanged(type: UInt8, newValue: [UInt8]) {
        switch type {
        case 1: currentDatabase = TDSDecode.utf16(newValue)
        case 4: if let n = Int(TDSDecode.utf16(newValue)) { packetSize = n }
        case 8: if newValue.count == 8 { transactionDescriptor = newValue }
        case 9, 10: transactionDescriptor = [UInt8](repeating: 0, count: 8)
        default: break
        }
    }

    // MARK: - Catalog

    private func lit(_ s: String) -> String { dialect.literal(s) }

    func databases() throws -> [String] {
        try strings("SELECT name FROM sys.databases ORDER BY name")
    }

    func useDatabase(_ name: String) throws {
        _ = try execute("USE \(dialect.quoteIdent(name))")
        currentDatabase = name
    }

    func schemas() throws -> [String] {
        let list = try strings("""
            SELECT s.name FROM sys.schemas s
            WHERE EXISTS (SELECT 1 FROM sys.objects o WHERE o.schema_id = s.schema_id AND o.type IN ('U','V'))
               OR s.name = 'dbo'
            ORDER BY CASE WHEN s.name = 'dbo' THEN 0 ELSE 1 END, s.name
            """)
        return list.isEmpty ? ["dbo"] : list
    }

    func tables(schema: String?) throws -> [TableRef] {
        let filter = schema.map { " WHERE s.name = \(lit($0))" } ?? ""
        let r = try query("""
            SELECT s.name, t.name, 'T' FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id\(filter)
            UNION ALL
            SELECT s.name, v.name, 'V' FROM sys.views v JOIN sys.schemas s ON s.schema_id = v.schema_id\(filter)
            ORDER BY 2
            """)
        return r.rows.map { TableRef(schema: $0[0] ?? nil, name: ($0[1] ?? nil) ?? "", kind: ($0[2] ?? nil) == "V" ? .view : .table) }
    }

    func columns(of table: TableRef) throws -> [ColumnDef] {
        let schema = table.schema ?? "dbo"
        let r = try query("""
            SELECT c.COLUMN_NAME, c.DATA_TYPE, c.CHARACTER_MAXIMUM_LENGTH, c.NUMERIC_PRECISION, c.NUMERIC_SCALE,
                   c.DATETIME_PRECISION, c.IS_NULLABLE, c.COLUMN_DEFAULT,
                   CASE WHEN EXISTS (
                       SELECT 1 FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS tc
                       JOIN INFORMATION_SCHEMA.KEY_COLUMN_USAGE k
                         ON k.CONSTRAINT_NAME = tc.CONSTRAINT_NAME AND k.TABLE_SCHEMA = tc.TABLE_SCHEMA
                       WHERE tc.CONSTRAINT_TYPE = 'PRIMARY KEY' AND tc.TABLE_SCHEMA = c.TABLE_SCHEMA
                         AND tc.TABLE_NAME = c.TABLE_NAME AND k.COLUMN_NAME = c.COLUMN_NAME) THEN 1 ELSE 0 END,
                   COLUMNPROPERTY(OBJECT_ID(QUOTENAME(c.TABLE_SCHEMA) + '.' + QUOTENAME(c.TABLE_NAME)), c.COLUMN_NAME, 'IsIdentity')
            FROM INFORMATION_SCHEMA.COLUMNS c
            WHERE c.TABLE_SCHEMA = \(lit(schema)) AND c.TABLE_NAME = \(lit(table.name))
            ORDER BY c.ORDINAL_POSITION
            """)
        return r.rows.map { row in
            func v(_ i: Int) -> String? { row[i] ?? nil }
            let base = v(1) ?? ""
            var type = base
            switch base {
            case "char", "varchar", "nchar", "nvarchar", "binary", "varbinary":
                if let len = v(2) { type += len == "-1" ? "(max)" : "(\(len))" }
            case "decimal", "numeric":
                type += "(\(v(3) ?? "18"),\(v(4) ?? "0"))"
            case "datetime2", "time", "datetimeoffset":
                if let p = v(5) { type += "(\(p))" }
            default: break
            }
            return ColumnDef(name: v(0) ?? "", type: type, nullable: v(6) == "YES", defaultValue: v(7),
                             isPrimaryKey: v(8) == "1", extra: v(9) == "1" ? "identity" : "")
        }
    }

    func indexes(of table: TableRef) throws -> [IndexDef] {
        let obj = lit(dialect.qualified(TableRef(schema: table.schema ?? "dbo", name: table.name)))
        let r = try query("""
            SELECT i.name, i.is_unique, i.is_primary_key, i.type_desc, c.name
            FROM sys.indexes i
            JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
            JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
            WHERE i.object_id = OBJECT_ID(\(obj)) AND i.name IS NOT NULL AND ic.is_included_column = 0
            ORDER BY i.name, ic.key_ordinal
            """)
        var out: [IndexDef] = []
        for row in r.rows {
            let name = (row[0] ?? nil) ?? ""
            let col = (row[4] ?? nil) ?? ""
            if let i = out.firstIndex(where: { $0.name == name }) { out[i].columns.append(col); continue }
            out.append(IndexDef(name: name, columns: [col], unique: (row[1] ?? nil) == "1",
                                primary: (row[2] ?? nil) == "1", method: ((row[3] ?? nil) ?? "").lowercased()))
        }
        return out
    }

    // MARK: routines (not verified against a server: no SQL Server to test with)

    func routines(schema: String?, includeExtensions: Bool) throws -> [RoutineRef] {
        let s = schema ?? "dbo"
        let r = try query("""
            SELECT CAST(o.object_id AS varchar(20)), o.name, o.type FROM sys.objects o JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE s.name = \(lit(s)) AND o.type IN ('FN','IF','TF','P') AND o.is_ms_shipped = 0
            ORDER BY o.name
            """)
        return r.rows.compactMap { row in
            guard row.count >= 3, let name = row[1] else { return nil }
            let type = (row[2] ?? "").trimmingCharacters(in: .whitespaces)
            return RoutineRef(schema: s, name: name, kind: type == "P" ? .procedure : .function, objectID: row[0])
        }
    }

    func routineDefinition(_ r: RoutineRef) throws -> RoutineDefinition {
        guard RoutineSQL.isNumericID(r.objectID), let id = r.objectID else { throw DBError("No routine id") }
        guard let text = try strings("SELECT OBJECT_DEFINITION(\(id))").first else {
            throw DBError(L("The server did not return the definition (encrypted, or not visible to this login)."))
        }
        return RoutineDefinition(text: text, editable: (RoutineSQL.replacingCreate(text, with: "OR ALTER") ?? text) + "\n")
    }

    func ddl(of table: TableRef) throws -> String {
        let ref = TableRef(schema: table.schema ?? "dbo", name: table.name)
        if table.kind == .view {
            return try strings("SELECT OBJECT_DEFINITION(OBJECT_ID(\(lit(dialect.qualified(ref)))))").first ?? ""
        }
        let cols = try columns(of: ref)
        var lines = cols.map { c -> String in
            var l = "  \(dialect.quoteIdent(c.name)) \(c.type)"
            if c.extra == "identity" { l += " IDENTITY(1,1)" }
            l += c.nullable ? " NULL" : " NOT NULL"
            if let d = c.defaultValue { l += " DEFAULT \(d)" }
            return l
        }
        let pk = cols.filter(\.isPrimaryKey).map { dialect.quoteIdent($0.name) }
        if !pk.isEmpty { lines.append("  PRIMARY KEY (\(pk.joined(separator: ", ")))") }
        return "CREATE TABLE \(dialect.qualified(ref)) (\n\(lines.joined(separator: ",\n"))\n);"
    }
}

// MARK: - Token stream

private struct TDSColumn {
    var name = ""
    var type: UInt8 = 0
    var length = 0
    var precision: UInt8 = 0
    var scale: UInt8 = 0
    var plp = false
    var typeName = ""
}

private struct TDSParser {
    unowned let owner: SQLServerDriver
    var loginAcknowledged = false
    var firstError: String?
    var messages: [String] = []

    init(owner: SQLServerDriver) { self.owner = owner }

    mutating func parse(_ bytes: [UInt8]) throws -> [ResultSet] {
        var r = ByteReader(bytes)
        var results: [ResultSet] = []
        var columns: [TDSColumn] = []
        var rows: [[Cell]] = []
        var haveColumns = false

        func finishResult(count: Int?) {
            if haveColumns {
                results.append(ResultSet(columns: columns.map { ColumnInfo(name: $0.name, typeName: $0.typeName) },
                                         rows: rows, affectedRows: nil))
            } else if let c = count {
                results.append(ResultSet(affectedRows: c, message: "\(c) row\(c == 1 ? "" : "s") affected"))
            }
            haveColumns = false; columns = []; rows = []
        }

        while !r.atEnd {
            let token = try r.u8()
            switch token {
            case 0x81: // COLMETADATA
                let count = Int(try r.u16le())
                if haveColumns { finishResult(count: nil) }
                columns = []
                if count == 0xFFFF { break }
                for _ in 0..<count {
                    _ = try r.u32le()           // user type
                    _ = try r.u16le()           // flags
                    var col = try Self.typeInfo(&r)
                    if [0x22, 0x23, 0x63].contains(col.type) {   // text/ntext/image carry a table name
                        let parts = Int(try r.u8())
                        for _ in 0..<parts { let n = Int(try r.u16le()); try r.skip(n * 2) }
                    }
                    col.name = try Self.bVarchar(&r)
                    columns.append(col)
                }
                haveColumns = true
            case 0xD1: // ROW
                rows.append(try columns.map { try Self.value($0, &r) })
            case 0xD2: // NBCROW
                let bitmap = try r.take((columns.count + 7) / 8)
                var row: [Cell] = []
                for (i, c) in columns.enumerated() {
                    if bitmap[i / 8] & (1 << UInt8(i % 8)) != 0 { row.append(nil) } else { row.append(try Self.value(c, &r)) }
                }
                rows.append(row)
            case 0xFD, 0xFE, 0xFF: // DONE, DONEPROC, DONEINPROC
                let status = try r.u16le()
                _ = try r.u16le()
                let count = Int(try r.u64le())
                if haveColumns || (status & 0x10 != 0 && token != 0xFE) {
                    finishResult(count: status & 0x10 != 0 ? count : nil)
                }
            case 0xAA, 0xAB: // ERROR, INFO
                _ = try r.u16le()
                let number = try r.u32le()
                let state = try r.u8()
                let level = try r.u8()
                let text = TDSDecode.utf16(try r.take(Int(try r.u16le()) * 2))
                _ = try Self.bVarchar(&r)         // server
                _ = try Self.bVarchar(&r)         // procedure
                let line = try r.u32le()
                if token == 0xAA {
                    if firstError == nil { firstError = "Msg \(number), Level \(level), State \(state), Line \(line): \(text)" }
                } else {
                    messages.append(text)
                }
            case 0xAD: // LOGINACK
                let len = Int(try r.u16le())
                try r.skip(len)
                loginAcknowledged = true
            case 0xE3: // ENVCHANGE
                let len = Int(try r.u16le())
                var env = ByteReader(try r.take(len))
                if let type = try? env.u8(), let newLen = try? env.u8() {
                    let binary = [7, 8, 9, 10, 11, 12].contains(type)
                    if let value = try? env.take(Int(newLen) * (binary ? 1 : 2)) {
                        owner.environmentChanged(type: type, newValue: value)
                    }
                }
            case 0x79: // RETURNSTATUS
                _ = try r.u32le()
            case 0xAC: // RETURNVALUE
                _ = try r.u16le()
                _ = try Self.bVarchar(&r)
                _ = try r.u8()
                _ = try r.u32le(); _ = try r.u16le()
                let col = try Self.typeInfo(&r)
                _ = try Self.value(col, &r)
            case 0xAE: // FEATUREEXTACK
                while true {
                    let id = try r.u8()
                    if id == 0xFF { break }
                    try r.skip(Int(try r.u32le()))
                }
            case 0xE4: // SESSIONSTATE
                try r.skip(Int(try r.u32le()))
            case 0xA9, 0xA4, 0xA5, 0xED, 0x88: // ORDER, TABNAME, COLINFO, SSPI, ALTMETADATA
                try r.skip(Int(try r.u16le()))
            default:
                throw DBError(String(format: "Unknown TDS token 0x%02X", token))
            }
        }
        if haveColumns { finishResult(count: nil) }
        return results
    }

    static func bVarchar(_ r: inout ByteReader) throws -> String {
        TDSDecode.utf16(try r.take(Int(try r.u8()) * 2))
    }

    static func typeInfo(_ r: inout ByteReader) throws -> TDSColumn {
        var c = TDSColumn()
        c.type = try r.u8()
        switch c.type {
        case 0x1F, 0x30, 0x32, 0x34, 0x38, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x7A, 0x7F: // fixed length
            c.length = [0x1F: 0, 0x30: 1, 0x32: 1, 0x34: 2, 0x38: 4, 0x3A: 4, 0x3B: 4, 0x3C: 8, 0x3D: 8, 0x3E: 8, 0x7A: 4, 0x7F: 8][c.type]!
        case 0x24, 0x26, 0x68, 0x6D, 0x6E, 0x6F: // 1-byte length
            c.length = Int(try r.u8())
        case 0x37, 0x3F, 0x6A, 0x6C: // decimal / numeric
            c.length = Int(try r.u8()); c.precision = try r.u8(); c.scale = try r.u8()
        case 0x28: break // date
        case 0x29, 0x2A, 0x2B: c.scale = try r.u8() // time, datetime2, datetimeoffset
        case 0xA5, 0xAD: // varbinary, binary
            c.length = Int(try r.u16le()); c.plp = c.length == 0xFFFF
        case 0xA7, 0xAF, 0xE7, 0xEF: // varchar, char, nvarchar, nchar
            c.length = Int(try r.u16le()); c.plp = c.length == 0xFFFF
            try r.skip(5) // collation
        case 0x23, 0x63: // text, ntext
            c.length = Int(try r.u32le()); try r.skip(5)
        case 0x22: c.length = Int(try r.u32le()) // image
        case 0x62: c.length = Int(try r.u32le()) // sql_variant
        case 0xF1: // xml
            if try r.u8() == 1 {
                _ = try bVarchar(&r); _ = try bVarchar(&r)
                try r.skip(Int(try r.u16le()) * 2)
            }
            c.plp = true
        case 0xF0: // CLR UDT
            c.length = Int(try r.u16le())
            _ = try bVarchar(&r); _ = try bVarchar(&r); _ = try bVarchar(&r)
            try r.skip(Int(try r.u16le()) * 2)
            c.plp = true
        case 0x2F, 0x27, 0x2D, 0x25: // legacy char, varchar, binary, varbinary
            c.length = Int(try r.u8())
            if c.type == 0x2F || c.type == 0x27 { try r.skip(5) }
        default:
            throw DBError(String(format: "Unsupported SQL Server data type 0x%02X", c.type))
        }
        c.typeName = TDSDecode.typeName(c)
        return c
    }

    /// Reads one value with its length framing and returns it as text.
    static func value(_ c: TDSColumn, _ r: inout ByteReader) throws -> Cell {
        if c.plp {
            let total = try r.u64le()
            if total == UInt64.max { return nil }
            var data = [UInt8]()
            while true {
                let n = Int(try r.u32le())
                if n == 0 { break }
                data += try r.take(n)
            }
            return TDSDecode.decode(type: c.type, bytes: data, scale: c.scale)
        }
        switch c.type {
        case 0x1F: return nil
        case 0x30, 0x32, 0x34, 0x38, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x7A, 0x7F:
            return TDSDecode.decode(type: c.type, bytes: try r.take(c.length), scale: c.scale)
        case 0x28, 0x29, 0x2A, 0x2B, 0x24, 0x26, 0x68, 0x6D, 0x6E, 0x6F, 0x37, 0x3F, 0x6A, 0x6C, 0x2F, 0x27, 0x2D, 0x25:
            let n = Int(try r.u8())
            if n == 0 && c.type != 0x2F && c.type != 0x27 { return nil }
            if n == 0xFF && (c.type == 0x2F || c.type == 0x27 || c.type == 0x2D || c.type == 0x25) { return nil }
            return TDSDecode.decode(type: c.type, bytes: try r.take(n), scale: c.scale)
        case 0xA5, 0xAD, 0xA7, 0xAF, 0xE7, 0xEF:
            let n = Int(try r.u16le())
            if n == 0xFFFF { return nil }
            return TDSDecode.decode(type: c.type, bytes: try r.take(n), scale: c.scale)
        case 0x23, 0x63, 0x22:
            let ptr = Int(try r.u8())
            if ptr == 0 { return nil }
            try r.skip(ptr + 8)
            return TDSDecode.decode(type: c.type, bytes: try r.take(Int(try r.u32le())), scale: c.scale)
        case 0x62:
            let n = Int(try r.u32le())
            if n == 0 { return nil }
            var v = ByteReader(try r.take(n))
            let base = try v.u8()
            let propCount = Int(try v.u8())
            let props = try v.take(propCount)
            var scale: UInt8 = 0
            if [0x37, 0x3F, 0x6A, 0x6C].contains(base), props.count >= 2 { scale = props[1] }
            if [0x29, 0x2A, 0x2B].contains(base), let s = props.first { scale = s }
            return TDSDecode.decode(type: base, bytes: v.rest(), scale: scale)
        default:
            throw DBError(String(format: "Unsupported SQL Server value type 0x%02X", c.type))
        }
    }
}

// MARK: - Value decoding

private enum TDSDecode {
    static func utf16(_ b: [UInt8]) -> String {
        var units = [UInt16]()
        units.reserveCapacity(b.count / 2)
        var i = 0
        while i + 1 < b.count { units.append(UInt16(b[i]) | UInt16(b[i + 1]) << 8); i += 2 }
        return String(decoding: units, as: UTF16.self)
    }

    static func singleByte(_ b: [UInt8]) -> String {
        if let s = String(bytes: b, encoding: .utf8) { return s }
        return String(bytes: b, encoding: .windowsCP1252) ?? String(decoding: b, as: UTF8.self)
    }

    static func le(_ b: [UInt8]) -> UInt64 {
        b.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
    }

    static func signed(_ b: [UInt8]) -> Int64 {
        let u = le(b)
        let bits = b.count * 8
        if bits >= 64 { return Int64(bitPattern: u) }
        let sign = UInt64(1) << (bits - 1)
        return u & sign != 0 ? Int64(bitPattern: u | ~((sign << 1) - 1)) : Int64(u)
    }

    static func typeName(_ c: TDSColumn) -> String {
        switch c.type {
        case 0x30: return "tinyint"
        case 0x34: return "smallint"
        case 0x38: return "int"
        case 0x7F: return "bigint"
        case 0x26: return [1: "tinyint", 2: "smallint", 4: "int", 8: "bigint"][c.length] ?? "int"
        case 0x32, 0x68: return "bit"
        case 0x3B: return "real"
        case 0x3E: return "float"
        case 0x6D: return c.length == 4 ? "real" : "float"
        case 0x3C: return "money"
        case 0x7A: return "smallmoney"
        case 0x6E: return c.length == 4 ? "smallmoney" : "money"
        case 0x3D: return "datetime"
        case 0x3A: return "smalldatetime"
        case 0x6F: return c.length == 4 ? "smalldatetime" : "datetime"
        case 0x37, 0x6A: return "decimal(\(c.precision),\(c.scale))"
        case 0x3F, 0x6C: return "numeric(\(c.precision),\(c.scale))"
        case 0x28: return "date"
        case 0x29: return "time(\(c.scale))"
        case 0x2A: return "datetime2(\(c.scale))"
        case 0x2B: return "datetimeoffset(\(c.scale))"
        case 0x24: return "uniqueidentifier"
        case 0xA7, 0x27: return c.plp ? "varchar(max)" : "varchar(\(c.length))"
        case 0xAF, 0x2F: return "char(\(c.length))"
        case 0xE7: return c.plp ? "nvarchar(max)" : "nvarchar(\(c.length / 2))"
        case 0xEF: return "nchar(\(c.length / 2))"
        case 0xA5, 0x25: return c.plp ? "varbinary(max)" : "varbinary(\(c.length))"
        case 0xAD, 0x2D: return "binary(\(c.length))"
        case 0x23: return "text"
        case 0x63: return "ntext"
        case 0x22: return "image"
        case 0xF1: return "xml"
        case 0x62: return "sql_variant"
        case 0xF0: return "udt"
        default: return "unknown"
        }
    }

    static func decode(type: UInt8, bytes b: [UInt8], scale: UInt8) -> String {
        switch type {
        case 0x30: return String(b[0])
        case 0x34, 0x38, 0x7F: return String(signed(b))
        case 0x26: return b.count == 1 ? String(b[0]) : String(signed(b))
        case 0x32, 0x68: return b.first == 0 ? "0" : "1"
        case 0x3B: return "\(Float(bitPattern: UInt32(le(b))))"
        case 0x3E: return "\(Double(bitPattern: le(b)))"
        case 0x6D: return b.count == 4 ? "\(Float(bitPattern: UInt32(le(b))))" : "\(Double(bitPattern: le(b)))"
        case 0x3C, 0x7A, 0x6E:
            let v: Int64 = b.count == 4 ? signed(b)
                : Int64(bitPattern: le(Array(b[0..<4])) << 32 | le(Array(b[4..<8])))
            return scaled(magnitude: v.magnitude.description, negative: v < 0, scale: 4)
        case 0x3D, 0x3A, 0x6F:
            if b.count == 4 {
                let days = Int(le(Array(b[0..<2]))), minutes = Int(le(Array(b[2..<4])))
                return date(daysFrom1970: days - 25567) + " " + time(ticks: Int64(minutes) * 600_000_000, digits: 0)
            }
            let days = Int(signed(Array(b[0..<4])))
            let ticks300 = Int64(le(Array(b[4..<8])))
            let ms = (ticks300 * 10 + 1) / 3
            return date(daysFrom1970: days - 25567) + " " + time(ticks: ms * 10_000, digits: 3)
        case 0x37, 0x3F, 0x6A, 0x6C:
            guard let sign = b.first else { return "" }
            return scaled(magnitude: bigDecimal(Array(b.dropFirst())), negative: sign == 0, scale: Int(scale))
        case 0x28:
            return date(daysFrom1970: Int(le(b)) - 719_162)
        case 0x29:
            return time(ticks: timeTicks(b, scale), digits: Int(scale))
        case 0x2A:
            let t = b.count - 3
            return date(daysFrom1970: Int(le(Array(b[t...]))) - 719_162) + " " + time(ticks: timeTicks(Array(b[..<t]), scale), digits: Int(scale))
        case 0x2B:
            let t = b.count - 5
            let offset = Int(signed(Array(b[(t + 3)...])))
            var ticks = timeTicks(Array(b[..<t]), scale) + Int64(offset) * 600_000_000
            var days = Int(le(Array(b[t..<(t + 3)]))) - 719_162
            let day: Int64 = 864_000_000_000
            while ticks < 0 { ticks += day; days -= 1 }
            while ticks >= day { ticks -= day; days += 1 }
            let sign = offset < 0 ? "-" : "+"
            let off = abs(offset)
            return date(daysFrom1970: days) + " " + time(ticks: ticks, digits: Int(scale))
                + String(format: " %@%02d:%02d", sign, off / 60, off % 60)
        case 0x24:
            guard b.count == 16 else { return "0x" + b.hex.uppercased() }
            let ordered = [b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + Array(b[8...])
            let h = ordered.hex.uppercased()
            let parts = [h.prefix(8), h.dropFirst(8).prefix(4), h.dropFirst(12).prefix(4), h.dropFirst(16).prefix(4), h.dropFirst(20)]
            return parts.map(String.init).joined(separator: "-")
        case 0xA7, 0xAF, 0x23, 0x2F, 0x27: return singleByte(b)
        case 0xE7, 0xEF, 0x63, 0xF1: return utf16(b)
        default: return "0x" + b.hex.uppercased()
        }
    }

    static func timeTicks(_ b: [UInt8], _ scale: UInt8) -> Int64 {
        var v = Int64(le(b))
        for _ in Int(scale)..<7 { v *= 10 }
        return v
    }

    /// Days since 1970-01-01 to yyyy-MM-dd (proleptic Gregorian).
    static func date(daysFrom1970 z0: Int) -> String {
        let z = z0 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        let y = yoe + era * 400 + (m <= 2 ? 1 : 0)
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// 100-nanosecond ticks since midnight to HH:mm:ss[.fraction].
    static func time(ticks: Int64, digits: Int) -> String {
        let secs = ticks / 10_000_000
        var s = String(format: "%02lld:%02lld:%02lld", secs / 3600, secs / 60 % 60, secs % 60)
        if digits > 0 {
            let frac = String(format: "%07lld", ticks % 10_000_000)
            s += "." + frac.prefix(digits)
        }
        return s
    }

    static func scaled(magnitude: String, negative: Bool, scale: Int) -> String {
        var digits = magnitude
        if scale > 0 {
            if digits.count <= scale { digits = String(repeating: "0", count: scale - digits.count + 1) + digits }
            digits.insert(".", at: digits.index(digits.endIndex, offsetBy: -scale))
        }
        return (negative && digits.contains(where: { $0 != "0" && $0 != "." }) ? "-" : "") + digits
    }

    /// Little-endian unsigned integer of any width to decimal digits.
    static func bigDecimal(_ b: [UInt8]) -> String {
        var limbs: [UInt32] = stride(from: 0, to: b.count, by: 4).map { i in
            UInt32(le(Array(b[i..<min(i + 4, b.count)])))
        }
        var out = ""
        while limbs.contains(where: { $0 != 0 }) {
            var rem: UInt64 = 0
            for i in stride(from: limbs.count - 1, through: 0, by: -1) {
                let cur = rem << 32 | UInt64(limbs[i])
                limbs[i] = UInt32(cur / 10)
                rem = cur % 10
            }
            out.append(Character(String(rem)))
        }
        return out.isEmpty ? "0" : String(out.reversed())
    }
}
