import Foundation

/// Tables and views of the current database with their column names, read once after connecting (and after switching
/// database or reloading) for completion in the SQL editor.
struct SchemaCatalog: Sendable, Equatable {
    struct Table: Sendable, Equatable {
        var schema: String?
        var name: String
        var isView: Bool
        var columns: [String]
    }

    struct Routine: Sendable, Equatable {
        var schema: String?
        var name: String
    }

    // Catalogs are shared by editor snapshots. Keep positions, not copies of mutable column lists.
    private var entries: [Table] = []
    private var byName: [String: [Int]] = [:]
    private var bySchema: [String: [Int]] = [:]
    var tables: [Table] {
        get { entries }
        set {
            entries = newValue
            byName = Dictionary(grouping: entries.indices, by: { entries[$0].name.lowercased() })
            bySchema = Dictionary(grouping: entries.indices.filter { entries[$0].schema != nil },
                                  by: { entries[$0].schema?.lowercased() ?? "" })
        }
    }

    mutating func appendTable(_ table: Table) {
        let i = entries.count
        entries.append(table)
        byName[table.name.lowercased(), default: []].append(i)
        if let schema = table.schema { bySchema[schema.lowercased(), default: []].append(i) }
    }

    func tables(named name: String) -> [Table] {
        (byName[name.lowercased()] ?? []).map { entries[$0] }
    }

    func tableIndices(in schema: String) -> [Int] { bySchema[schema.lowercased()] ?? [] }

    /// Functions and procedures (no system or extension ones): offered after a few letters, and after `schema.`.
    var routines: [Routine] = [] {
        didSet { routineSchemas = Set(routines.compactMap { $0.schema?.lowercased() }) }
    }
    private(set) var routineSchemas = Set<String>()
    /// Schema names (PostgreSQL, SQL Server schemas; MySQL databases; BigQuery datasets).
    var schemas: [String] = []
    /// Where unqualified names resolve (`public`, `dbo`, the MySQL database); its tables are offered unqualified.
    var defaultSchema: String?
    /// The cap was reached: some tables or columns are missing.
    var partial = false

    /// The values a column may take, for completion after `column =` / `column IN (`: an enum's labels (PostgreSQL
    /// enum types, MySQL / MariaDB ENUM), a boolean, or a date (its days by name, `DateWord`).
    struct ColumnValues: Sendable, Equatable {
        var labels: [String] = []
        var boolean = false
        var date: SQLDateKind? = nil
    }
    /// By `valuesKey(schema, table, column)`.
    var values: [String: ColumnValues] = [:]
    /// Business Central: each table's relations (navigation properties), by lowercased table name, for `$expand`.
    var relations: [String: [String]] = [:]

    static func valuesKey(_ schema: String?, _ table: String, _ column: String) -> String {
        [(schema ?? ""), table, column].map { $0.lowercased() }.joined(separator: "\u{1f}")
    }

    static let empty = SchemaCatalog()
}

/// Reads a `SchemaCatalog` in one query per database kind. Runs on the session queue (through `perform`), so the
/// query appears in the log as the app's; an error is thrown to the caller, which keeps the old catalog.
extension SchemaCatalog {
    /// The tables `text` names (as a word, any case) that the catalog lists without columns: an engine whose catalog
    /// reads tables only (Pawrly, BigQuery). Pure: tested.
    func tablesWithoutColumns(named text: String) -> [TableRef] {
        let words = Set(text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init))
        // Preserve catalog order even when the query mentions several schemas or repeats a table.
        return words.flatMap { byName[$0] ?? [] }.sorted().compactMap { i in
            let t = entries[i]
            guard t.columns.isEmpty else { return nil }
            return TableRef(schema: t.schema, name: t.name, kind: t.isView ? .view : .table)
        }
    }

    /// A table's columns, read after the catalog (`tablesWithoutColumns`); none read leaves it as it was.
    mutating func setColumns(_ columns: [String], of table: TableRef) {
        guard !columns.isEmpty, let i = byName[table.name.lowercased()]?.first(where: {
            entries[$0].schema == table.schema && entries[$0].name == table.name
        }) else { return }
        entries[i].columns = columns
    }
}

enum SchemaLoader {
    /// At most this many columns (rows of the catalog query) are read; past it the catalog is marked partial.
    static let columnCap = 50_000

    /// `currentSchema`: the BigQuery dataset whose tables are listed (the others' are not read).
    static func load(_ d: SQLDriver, currentSchema: String? = nil) throws -> SchemaCatalog {
        let cap = columnCap
        var cat = SchemaCatalog()
        // These engines accept PostgreSQL-style identifiers, but do not expose its system catalog.
        if d is PawrlyDriver {
            cat.schemas = try d.schemas()
            cat.defaultSchema = currentSchema
            cat.tables = try d.tables(schema: nil).map { .init(schema: $0.schema, name: $0.name, isView: false, columns: []) }
            return cat
        }
        let rows: [[Cell]]
        switch d.dialect {
        case .postgres where d is DuckDriver:
            cat.defaultSchema = "main"
            rows = try d.query("""
                SELECT c.table_schema, c.table_name, t.table_type, c.column_name
                FROM information_schema.columns c JOIN information_schema.tables t
                USING (table_catalog, table_schema, table_name)
                WHERE c.table_catalog = current_database()
                ORDER BY c.table_schema, c.table_name, c.ordinal_position LIMIT \(cap + 1)
                """).rows
        case .postgres:
            cat.defaultSchema = (try? d.strings("SELECT current_schema()"))?.first ?? "public"
            rows = try d.query("""
                SELECT n.nspname, c.relname, c.relkind::text, a.attname,
                       (SELECT string_agg(e.enumlabel, E'\\x1f' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = a.atttypid),
                       CASE WHEN a.atttypid = 'bool'::regtype THEN 'boolean'
                            WHEN a.atttypid = 'date'::regtype THEN 'date'
                            WHEN a.atttypid = 'timestamp'::regtype THEN 'timestamp'
                            WHEN a.atttypid = 'timestamptz'::regtype THEN 'timestamptz' END
                FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                WHERE c.relkind IN ('r','p','v','m','f')
                  AND n.nspname NOT IN ('pg_catalog','information_schema')
                  AND n.nspname NOT LIKE 'pg\\_toast%' AND n.nspname NOT LIKE 'pg\\_temp%'
                ORDER BY n.nspname = current_schema() DESC, n.nspname, c.relname, a.attnum
                LIMIT \(cap + 1)
                """).rows
        case .mysql:
            let db = d.currentDatabase
            cat.defaultSchema = db.isEmpty ? nil : db
            rows = try d.query("""
                SELECT c.TABLE_SCHEMA, c.TABLE_NAME, t.TABLE_TYPE, c.COLUMN_NAME, NULL, c.COLUMN_TYPE
                FROM information_schema.COLUMNS c
                JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
                WHERE c.TABLE_SCHEMA = DATABASE()
                ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION
                LIMIT \(cap + 1)
                """).rows
        case .sqlserver:
            cat.defaultSchema = (try? d.strings("SELECT SCHEMA_NAME()"))?.first ?? "dbo"
            rows = try d.query("""
                SELECT TOP \(cap + 1) s.name, o.name, o.type, c.name, NULL, TYPE_NAME(c.system_type_id)
                FROM sys.objects o JOIN sys.schemas s ON s.schema_id = o.schema_id
                LEFT JOIN sys.columns c ON c.object_id = o.object_id
                WHERE o.type IN ('U','V') AND o.is_ms_shipped = 0
                ORDER BY CASE WHEN s.name = SCHEMA_NAME() THEN 0 ELSE 1 END, s.name, o.name, c.column_id
                """).rows
        case .sqlite:
            rows = try d.query("""
                SELECT NULL, m.name, m.type, p.name, NULL, p.type
                FROM sqlite_master m LEFT JOIN pragma_table_info(m.name) p
                WHERE m.type IN ('table','view') AND m.name NOT LIKE 'sqlite\\_%' ESCAPE '\\'
                ORDER BY m.name, p.cid
                LIMIT \(cap + 1)
                """).rows
        case .bigquery:
            // Columns would take one request per table (or a billed INFORMATION_SCHEMA query per region): the
            // completion gets the datasets and the tables of the current one only, without columns.
            cat.schemas = try d.schemas()
            guard let ds = currentSchema else { return cat }
            cat.defaultSchema = ds
            cat.tables = try d.tables(schema: ds).map { SchemaCatalog.Table(schema: $0.schema, name: $0.name, isView: $0.kind == .view, columns: []) }
            return cat
        }
        cat.partial = rows.count > cap
        var order: [String] = []
        var byKey: [String: SchemaCatalog.Table] = [:]
        for r in rows.prefix(cap) where r.count >= 4 {
            guard let name = r[1] else { continue }
            let schema = r[0] ?? nil
            let key = (schema ?? "") + "\u{1f}" + name
            if byKey[key] == nil {
                let type = (r[2] ?? "").uppercased()
                let view = type == "V" || type == "M" || type.contains("VIEW")
                byKey[key] = SchemaCatalog.Table(schema: schema, name: name, isView: view, columns: [])
                order.append(key)
            }
            if let c = r[3] {
                byKey[key]!.columns.append(c)
                if let v = columnValues(labels: r.count > 4 ? r[4] : nil, type: r.count > 5 ? r[5] : nil, dialect: d.dialect) {
                    cat.values[SchemaCatalog.valuesKey(schema, name, c)] = v
                }
            }
        }
        cat.tables = order.compactMap { byKey[$0] }
        var seen = Set<String>()
        cat.schemas = cat.tables.compactMap(\.schema).filter { seen.insert($0).inserted }
        if d.dialect == .postgres || d.dialect == .sqlserver, let more = try? d.schemas() {
            for s in more where seen.insert(s).inserted { cat.schemas.append(s) }
        }
        if d.dialect == .mysql, let dbs = try? d.databases() {
            for s in dbs where seen.insert(s).inserted { cat.schemas.append(s) }
        }
        // A role that may not read them gets no routines; the tables still complete.
        if !(d is DuckDriver) { cat.routines = (try? routines(d)) ?? [] }
        return cat
    }

    static let routineCap = 5_000

    /// A catalog row's values: PostgreSQL's labels (joined by U+001F) or "boolean"; elsewhere from the declared type
    /// (`enum('a','b')`, booleans as `BoolColumn` reads them). Pure: tested.
    static func columnValues(labels: String?, type: String?, dialect: SQLDialect) -> SchemaCatalog.ColumnValues? {
        if let l = labels, !l.isEmpty { return .init(labels: l.components(separatedBy: "\u{1f}")) }
        guard let t = type, !t.isEmpty else { return nil }
        let kind: DBKind
        switch dialect {
        case .postgres: kind = .postgres
        case .mysql: kind = .mysql
        case .sqlserver: kind = .sqlserver
        case .sqlite: kind = .sqlite
        default: return nil
        }
        if t == "boolean" && dialect == .postgres { return .init(boolean: true) }
        if dialect == .mysql, let l = EnumSQL.mysqlLabels(t) { return .init(labels: l) }
        if BoolColumn.isBoolean(type: t, kind: kind) { return .init(boolean: true) }
        return SQLDateKind.of(t, dialect: dialect).map { .init(date: $0) }
    }

    private static func routines(_ d: SQLDriver) throws -> [SchemaCatalog.Routine] {
        let sql: String
        switch d.dialect {
        case .postgres:
            sql = """
                SELECT DISTINCT n.nspname, p.proname
                FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg\\_%'
                  AND NOT EXISTS (SELECT 1 FROM pg_depend e WHERE e.classid = 'pg_proc'::regclass AND e.objid = p.oid AND e.deptype = 'e')
                ORDER BY 1, 2 LIMIT \(routineCap)
                """
        case .mysql:
            sql = """
                SELECT DISTINCT ROUTINE_SCHEMA, ROUTINE_NAME FROM information_schema.ROUTINES
                WHERE ROUTINE_SCHEMA = DATABASE() ORDER BY 2 LIMIT \(routineCap)
                """
        case .sqlserver:
            sql = """
                SELECT DISTINCT TOP \(routineCap) s.name, o.name FROM sys.objects o JOIN sys.schemas s ON s.schema_id = o.schema_id
                WHERE o.type IN ('FN','IF','TF','P') AND o.is_ms_shipped = 0 ORDER BY 1, 2
                """
        case .sqlite, .bigquery:
            return []
        }
        return try d.query(sql).rows.compactMap { r in
            guard r.count >= 2, let name = r[1] else { return nil }
            return SchemaCatalog.Routine(schema: r[0], name: name)
        }
    }
}
