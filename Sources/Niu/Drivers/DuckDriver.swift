import Foundation
import NiuDuck

/// Embedded engine. Only the app's signed copy is loaded in a bundle. Unbundled
/// SwiftPM builds look beside the build products, never in the current directory.
final class DuckDriver: SQLDriver, @unchecked Sendable {
    private struct Library: @unchecked Sendable {
        let api: NiuDuckAPI
        init?() {
            let bundle = Bundle.main
            let url: URL
            if bundle.bundleURL.pathExtension == "app", let frameworks = bundle.privateFrameworksURL {
                url = frameworks.appendingPathComponent("libduckdb.dylib")
            } else {
                guard var dir = bundle.executableURL?.resolvingSymlinksInPath() else { return nil }
                while dir.lastPathComponent != ".build" && dir.pathComponents.count > 1 { dir.deleteLastPathComponent() }
                guard dir.lastPathComponent == ".build" else { return nil }
                url = dir.appendingPathComponent("duckdb/libduckdb.dylib")
            }
            var api = NiuDuckAPI()
            guard niu_duck_load(url.path, &api) else { return nil }
            self.api = api
        }
    }

    private static let library = Library()
    /// Its library is where it should be (the self-test).
    static var isHere: Bool { library != nil }
    let config: ConnectionConfig
    let dialect = SQLDialect.postgres
    let tap = QueryTap()
    private var db: UnsafeMutableRawPointer?
    private var connection: UnsafeMutableRawPointer?
    var currentDatabase: String { config.filePath.isEmpty ? ":memory:" : (config.filePath as NSString).lastPathComponent }

    init(config: ConnectionConfig) { self.config = config }
    deinit { close() }
    func close() {
        // Nothing open: the library is not loaded just to close nothing.
        guard connection != nil || db != nil, let api = Self.library?.api else { return }
        if connection != nil { api.disconnect(&connection) }
        if db != nil { api.close(&db) }
    }

    func connect() throws {
        close()
        guard let api = Self.library?.api else { throw DBError("DuckDB · libduckdb.dylib") }
        var options: UnsafeMutableRawPointer?
        guard api.create_config(&options) == 0 else { throw DBError("DuckDB · config") }
        defer { api.destroy_config(&options) }
        func set(_ name: String, _ value: String) throws {
            if api.set_config(options, name, value) != 0 { throw DBError("DuckDB · " + name) }
        }
        let external = config.opt("duckdb.external") == "1"
        if !config.filePath.isEmpty { try set("access_mode", "READ_ONLY") }
        try set("allow_community_extensions", "false")
        try set("enable_external_access", external ? "true" : "false")
        try set("lock_configuration", "true")
        var message: UnsafeMutablePointer<CChar>?
        defer { if let message { api.free(message) } }
        let path = config.filePath.isEmpty ? ":memory:" : (config.filePath as NSString).expandingTildeInPath
        guard api.open_ext(path, &db, options, &message) == 0 else {
            throw DBError(message.map { String(cString: $0) } ?? "DuckDB · open")
        }
        guard api.connect(db, &connection) == 0 else { close(); throw DBError("DuckDB · connect") }
    }

    func databases() throws -> [String] { [currentDatabase] }
    func useDatabase(_ name: String) throws {
        if name != currentDatabase { throw DBError(name) }
    }
    func schemas() throws -> [String] {
        try strings("SELECT schema_name FROM information_schema.schemata WHERE catalog_name = current_database() ORDER BY schema_name != 'main', schema_name")
    }
    func tables(schema: String?) throws -> [TableRef] {
        let s = schema ?? "main"
        let rs = try query("SELECT table_name, table_type FROM information_schema.tables WHERE table_catalog = current_database() AND table_schema = " + dialect.literal(s) + " ORDER BY table_name")
        return rs.rows.compactMap { row in
            guard let name = row[0] else { return nil }
            return TableRef(schema: s, name: name, kind: row[1] == "VIEW" ? .view : .table)
        }
    }
    func columns(of table: TableRef) throws -> [ColumnDef] {
        let rs = try query("SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_catalog = current_database() AND table_schema = " + dialect.literal(table.schema ?? "main") + " AND table_name = " + dialect.literal(table.name) + " ORDER BY ordinal_position")
        return rs.rows.map { ColumnDef(name: $0[0] ?? "", type: $0[1] ?? "", nullable: $0[2] == "YES") }
    }

    private static let types: [Int32: String] = [
        1:"boolean", 2:"tinyint", 3:"smallint", 4:"integer", 5:"bigint", 6:"smallint", 7:"integer",
        8:"bigint", 9:"numeric", 10:"float", 11:"double", 12:"timestamp", 13:"date", 14:"time",
        15:"interval", 16:"numeric", 17:"varchar", 18:"blob", 19:"decimal", 20:"timestamp",
        21:"timestamp", 22:"timestamp", 27:"uuid", 31:"timestamptz", 32:"numeric"
    ]

    /// The types DuckDB's value-by-value reads turn into text (booleans, integers, floats, decimals, dates, times,
    /// timestamps without a zone, intervals, text, blobs). Every other one is cast to text by the query (`stream`).
    private static let plainTypes: Set<Int32> = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 32]

    /// A value as text; a NULL comes back as no text (`value_is_null` alone misses some).
    private static func cell(_ api: NiuDuckAPI, _ r: UnsafeMutablePointer<NiuDuckResult>, _ col: UInt64, _ row: UInt64) -> Cell {
        if api.value_is_null(r, col, row) { return nil }
        guard let value = api.value_varchar(r, col, row) else { return nil }
        defer { api.free(value) }
        return String(cString: value)
    }

    /// A query read once, every column cast to text by DuckDB (`SELECT COLUMNS(*)::VARCHAR FROM (…)`), a chunk of
    /// up to 2,048 rows at a time straight from its vectors; the names and types come from preparing the statement
    /// as written. Reading value by value (`value_varchar`, below) made DuckDB build a value and a C string for every
    /// cell: a million rows took over half a second. nil: the statement can't be read this way (SHOW, DESCRIBE,
    /// PRAGMA…), nothing was sent to `onRows`.
    private static func streamAsText(_ api: NiuDuckAPI, _ connection: UnsafeMutableRawPointer, _ sql: String, batch: Int,
                                     _ onRows: ([[Cell]]) throws -> Void) throws -> [ColumnInfo]? {
        var prepared: UnsafeMutableRawPointer?
        defer { api.destroy_prepare(&prepared) }
        // A statement that fails here aborts the transaction: a new one for the reading below, which then reports
        // the statement's own error.
        func again() -> [ColumnInfo]? {
            _ = api.query(connection, "ROLLBACK", nil)
            _ = api.query(connection, "BEGIN TRANSACTION READ ONLY", nil)
            return nil
        }
        guard api.prepare(connection, sql, &prepared) == 0, let prepared else { return again() }
        let count = api.prepared_statement_column_count(prepared)
        guard count > 0 else { return nil }
        var columns: [ColumnInfo] = []
        for i in 0..<count {
            let type = api.prepared_statement_column_type(prepared, i)
            guard type != 0, let name = api.prepared_statement_column_name(prepared, i) else { return nil }
            defer { api.free(name) }
            columns.append(ColumnInfo(name: String(cString: name), typeName: types[type] ?? "text"))
        }
        var inner = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while inner.hasSuffix(";") { inner = String(inner.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        var result = NiuDuckResult()
        defer { api.destroy_result(&result) }
        guard api.query(connection, "SELECT COLUMNS(*)::VARCHAR FROM (\n" + inner + "\n) AS niu_rows", &result) == 0 else { return again() }
        guard api.column_count(&result) == count else { return nil }
        let width = Int(count)
        var rows = [[Cell]]()
        rows.reserveCapacity(batch)
        var data = [UnsafeMutableRawPointer?](repeating: nil, count: width)
        var validity = [UnsafeMutablePointer<UInt64>?](repeating: nil, count: width)
        while let next = api.fetch_chunk(result) {
            var owned: UnsafeMutableRawPointer? = next
            defer { api.destroy_data_chunk(&owned) }
            let chunk = next
            let size = Int(api.data_chunk_get_size(chunk))
            if size == 0 { break }
            for c in 0..<width {
                let vector = api.data_chunk_get_vector(chunk, UInt64(c))
                data[c] = vector.flatMap { api.vector_get_data($0) }
                validity[c] = vector.flatMap { api.vector_get_validity($0) }
            }
            for r in 0..<size {
                var row = [Cell](repeating: nil, count: width)
                for c in 0..<width {
                    guard let base = data[c] else { continue }
                    if let v = validity[c], v[r >> 6] & (1 << UInt64(r & 63)) == 0 { continue }
                    // duckdb_string_t: the length, then up to 12 bytes inline or a prefix and a pointer.
                    let cell = base + r * 16
                    let length = Int(cell.load(as: UInt32.self))
                    let bytes = length <= 12 ? UnsafeRawPointer(cell + 4) : UnsafeRawPointer(cell.load(fromByteOffset: 8, as: UnsafeRawPointer.self))
                    row[c] = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
                }
                rows.append(row)
                if rows.count >= batch { try onRows(rows); rows.removeAll(keepingCapacity: true) }
            }
        }
        if !rows.isEmpty { try onRows(rows) }
        return columns
    }

    func send(_ sql: String) throws -> [ResultSet] {
        let start = Date()
        var rows = [[Cell]]()
        let columns = try stream(sql, batch: 1000) { rows.append(contentsOf: $0) }
        return [ResultSet(columns: columns, rows: rows, elapsed: Date().timeIntervalSince(start))]
    }

    func stream(_ sql: String, batch: Int, _ onRows: ([[Cell]]) throws -> Void) throws -> [ColumnInfo] {
        try requireReadQuery(sql)
        guard let api = Self.library?.api, let connection else { throw DBError("DuckDB · connect") }
        // DuckDB also parses the statement itself. Keep even a memory session
        // inside a read-only transaction for the lifetime of the result.
        var statements: UnsafeMutableRawPointer?
        let statementCount = api.extract_statements(connection, sql, &statements)
        defer { api.destroy_extracted(&statements) }
        guard statementCount == 1 else { throw DBError(L("Enter a single valid SQL statement.")) }
        guard api.query(connection, "BEGIN TRANSACTION READ ONLY", nil) == 0 else { throw DBError("DuckDB · BEGIN") }
        defer { _ = api.query(connection, "ROLLBACK", nil) }
        if let columns = try Self.streamAsText(api, connection, sql, batch: batch, onRows) { return columns }
        var result = NiuDuckResult()
        defer { api.destroy_result(&result) }
        guard api.query(connection, sql, &result) == 0 else {
            throw DBError(api.result_error(&result).map { String(cString: $0) } ?? "DuckDB · query")
        }
        let count = api.column_count(&result)
        let ids = (0..<count).map { api.column_type(&result, $0) }
        let columns = (0..<count).map { i in
            ColumnInfo(name: api.column_name(&result, i).map { String(cString: $0) } ?? "", typeName: Self.types[ids[Int(i)]] ?? "text")
        }
        // DuckDB's value-by-value reads give text only for plain types: a UUID crashes them, a TIMESTAMPTZ, a list, a
        // struct, a map or a union comes back as nothing. With such a column the statement is read again with every
        // column cast to text by DuckDB itself; if that can't be done (a statement that is not a query), those
        // columns stay empty rather than crash.
        var text = NiuDuckResult()
        defer { api.destroy_result(&text) }
        var unsafe = Set((0..<Int(count)).filter { !Self.plainTypes.contains(ids[$0]) })
        var useText = false
        if !unsafe.isEmpty {
            var inner = sql.trimmingCharacters(in: .whitespacesAndNewlines)
            while inner.hasSuffix(";") { inner = String(inner.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
            if api.query(connection, "SELECT COLUMNS(*)::VARCHAR FROM (\n" + inner + "\n) AS niu_rows", &text) == 0,
               api.column_count(&text) == count, api.row_count(&text) == api.row_count(&result) {
                useText = true
                unsafe = []
            }
        }
        var rows = [[Cell]]()
        for row in 0..<(useText ? api.row_count(&text) : api.row_count(&result)) {
            rows.append((0..<count).map { col -> Cell in
                if unsafe.contains(Int(col)) { return nil }
                return useText ? Self.cell(api, &text, col, row) : Self.cell(api, &result, col, row)
            })
            if rows.count >= batch { try onRows(rows); rows.removeAll(keepingCapacity: true) }
        }
        if !rows.isEmpty { try onRows(rows) }
        return columns
    }
}
