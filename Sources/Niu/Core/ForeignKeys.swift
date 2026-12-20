import Foundation

// Foreign keys in both directions, the filters that following one applies, and the counts of referencing rows.
// The SQL and the mapping of its rows are pure (the self-test runs them without a server); `load` runs them.

/// One foreign-key constraint: `columns` of `table` reference `refColumns` of `refTable`, pair by pair (a composite key
/// has several pairs). Both tables carry the schema the sidebar gives them, so opening one finds the tab the sidebar
/// would: PostgreSQL and SQL Server the schema; MySQL and MariaDB nil for the database in use and the database's name for
/// another; SQLite nil; BigQuery the dataset.
struct ForeignKey: Hashable, Sendable, Identifiable {
    /// The constraint's name ("" where the engine has none: SQLite).
    var name: String
    var table: TableRef
    var columns: [String]
    var refTable: TableRef
    var refColumns: [String]

    var id: String {
        [table.id, name, columns.joined(separator: ","), refTable.id, refColumns.joined(separator: ",")].joined(separator: "|")
    }

    /// `schema.table.column`; a composite key: `schema.table.(a, b)`.
    static func describe(_ t: TableRef, _ cols: [String]) -> String {
        cols.count == 1 ? t.id + "." + cols[0] : t.id + ".(" + cols.joined(separator: ", ") + ")"
    }

    /// What a menu of targets shows: `schema.table.column — constraint`.
    var targetTitle: String { Self.describe(refTable, refColumns) + (name.isEmpty ? "" : " — " + name) }
    /// What the "Referenced by" list shows: `schema.table.column — constraint`.
    var sourceTitle: String { Self.describe(table, columns) + (name.isEmpty ? "" : " — " + name) }
    /// The same without the constraint's name, which a menu shows as the item's second line (`GridMenuItem.subtitle`).
    var targetPlace: String { Self.describe(refTable, refColumns) }
    var sourcePlace: String { Self.describe(table, columns) }
}

/// A table's foreign keys: those of its own columns (`outgoing`) and those of other tables (or its own) that point at
/// it (`incoming`). A self-reference is in both.
struct TableForeignKeys: Equatable, Sendable {
    var outgoing: [ForeignKey] = []
    var incoming: [ForeignKey] = []

    var isEmpty: Bool { outgoing.isEmpty && incoming.isEmpty }
    /// The constraints `column` takes part in (more than one: the arrow asks where to go).
    func outgoing(column: String) -> [ForeignKey] { outgoing.filter { $0.columns.contains(column) } }
    /// The constraints that reference `column` (usually the primary key).
    func incoming(column: String) -> [ForeignKey] { incoming.filter { $0.refColumns.contains(column) } }
    var outgoingColumns: Set<String> { Set(outgoing.flatMap(\.columns)) }
    var incomingColumns: Set<String> { Set(incoming.flatMap(\.refColumns)) }
}

/// What following a link applies to the target table: `column = value` for each pair, joined with AND. Keyed by the
/// database it was read in and the table's schema and name (not by "the current database"), so it stays right when
/// several databases of a connection are open at once.
struct LinkFilter: Equatable, Sendable {
    struct Condition: Equatable, Sendable {
        var column: String
        var value: String
    }
    var database: String
    var table: TableRef
    var conditions: [Condition]
}

/// How many rows reference a row (the Row panel's "Referenced by" list), read lazily.
enum ReferenceCount: Equatable, Sendable {
    case loading
    /// `capped`: at least `n` (the count stops at `ForeignKeyCatalog.countCap`).
    case count(Int, capped: Bool)
    case failed(String)
}

enum ForeignKeyCatalog {
    /// Counting referencing rows stops here: "1000+" (a count of a big table without an index would scan it).
    static let countCap = 1000

    /// Engines whose foreign keys are read. CSV tables are files (none), MongoDB and Redis have none.
    static func supported(_ kind: DBKind) -> Bool {
        switch kind {
        case .postgres, .mysql, .mariadb, .sqlite, .sqlserver, .bigquery: return true
        case .csv, .mongo, .redis, .businesscentral, .duckdb, .steampipe, .pawrly, .openapi, .odata, .graphql: return false
        }
    }

    // MARK: SQL

    /// PostgreSQL: both directions of one table, one row per column pair, in key order.
    static func postgresSQL(_ t: TableRef) -> String {
        let rel = StructureCatalog.pgRegclass(t, .postgres)
        return """
            SELECT c.conname, cn.nspname, cl.relname, a.attname, fn.nspname, fl.relname, fa.attname, k.i
            FROM pg_constraint c
            JOIN pg_class cl ON cl.oid = c.conrelid JOIN pg_namespace cn ON cn.oid = cl.relnamespace
            JOIN pg_class fl ON fl.oid = c.confrelid JOIN pg_namespace fn ON fn.oid = fl.relnamespace
            CROSS JOIN LATERAL unnest(c.conkey, c.confkey) WITH ORDINALITY AS k(a, f, i)
            JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.a
            JOIN pg_attribute fa ON fa.attrelid = c.confrelid AND fa.attnum = k.f
            WHERE c.contype = 'f' AND (c.conrelid = \(rel) OR c.confrelid = \(rel))
            ORDER BY cn.nspname, cl.relname, c.conname, k.i
            """
    }

    /// MySQL and MariaDB: `information_schema.KEY_COLUMN_USAGE`, the table's own keys and those that point at it, any
    /// database. `database` is the table's database (its schema, or the one in use).
    static func mysqlSQL(_ t: TableRef, database: String) -> String {
        let d = SQLDialect.mysql
        let db = (t.schema?.isEmpty == false) ? d.literal(t.schema!) : (database.isEmpty ? "DATABASE()" : d.literal(database))
        let cols = "CONSTRAINT_NAME, TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME, ORDINAL_POSITION"
        return """
            SELECT \(cols) FROM information_schema.KEY_COLUMN_USAGE
            WHERE REFERENCED_TABLE_NAME IS NOT NULL AND TABLE_SCHEMA = \(db) AND TABLE_NAME = \(d.literal(t.name))
            UNION ALL
            SELECT \(cols) FROM information_schema.KEY_COLUMN_USAGE
            WHERE REFERENCED_TABLE_SCHEMA = \(db) AND REFERENCED_TABLE_NAME = \(d.literal(t.name))
            ORDER BY 2, 3, 1, 8
            """
    }

    /// SQL Server: `sys.foreign_keys` and `sys.foreign_key_columns`, both directions.
    static func sqlServerSQL(_ t: TableRef) -> String {
        let d = SQLDialect.sqlserver
        let obj = "OBJECT_ID(" + d.literal(d.qualified(TableRef(schema: t.schema ?? "dbo", name: t.name))) + ")"
        return """
            SELECT fk.name, SCHEMA_NAME(pt.schema_id), pt.name, pc.name, SCHEMA_NAME(rt.schema_id), rt.name, rc.name, fkc.constraint_column_id
            FROM sys.foreign_keys fk
            JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
            JOIN sys.tables pt ON pt.object_id = fkc.parent_object_id
            JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
            JOIN sys.tables rt ON rt.object_id = fkc.referenced_object_id
            JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
            WHERE fkc.parent_object_id = \(obj) OR fkc.referenced_object_id = \(obj)
            ORDER BY 2, 3, 1, 8
            """
    }

    /// SQLite: every foreign key of the database (they are few), through the table-valued pragma.
    static let sqliteSQL = """
        SELECT m.name, p.id, p.seq, p."table", p."from", p."to"
        FROM sqlite_master m JOIN pragma_foreign_key_list(m.name) p
        WHERE m.type = 'table' ORDER BY m.name, p.id, p.seq
        """

    /// SQLite: the columns and primary-key positions of `tables` (a key written without columns references the primary
    /// key; names are matched without case, as SQLite does).
    static func sqliteColumnsSQL(_ tables: [String]) -> String {
        let list = tables.map { "lower(" + SQLDialect.sqlite.literal($0) + ")" }.joined(separator: ", ")
        return """
            SELECT m.name, i.name, i.pk FROM sqlite_master m JOIN pragma_table_info(m.name) i
            WHERE m.type = 'table' AND lower(m.name) IN (\(list)) ORDER BY m.name, i.cid
            """
    }

    /// BigQuery: the declared (unenforced) constraints of a dataset, from its INFORMATION_SCHEMA, in one query: `tc` rows
    /// (TABLE_CONSTRAINTS), `kcu` rows (KEY_COLUMN_USAGE) and `ccu` rows (CONSTRAINT_COLUMN_USAGE, which for a foreign
    /// key names the referenced table's columns).
    static func bigQuerySQL(project: String, dataset: String) -> String {
        let src = "`" + (project + "." + dataset).replacingOccurrences(of: "`", with: "") + "`.INFORMATION_SCHEMA."
        let s = "CAST(NULL AS STRING)"
        return """
            SELECT 'tc' AS k, constraint_name, table_catalog, table_schema, table_name, constraint_type AS a, \(s) AS b, \(s) AS c
            FROM \(src)TABLE_CONSTRAINTS
            UNION ALL
            SELECT 'kcu', constraint_name, table_catalog, table_schema, table_name, column_name, CAST(ordinal_position AS STRING),
                   CAST(position_in_unique_constraint AS STRING)
            FROM \(src)KEY_COLUMN_USAGE
            UNION ALL
            SELECT 'ccu', constraint_name, table_catalog, table_schema, table_name, column_name, \(s), \(s)
            FROM \(src)CONSTRAINT_COLUMN_USAGE
            """
    }

    // MARK: rows to keys

    /// Rows of (constraint, schema, table, column, referenced schema, referenced table, referenced column, position), as
    /// PostgreSQL, MySQL/MariaDB and SQL Server give them, grouped into keys. A schema equal to `localSchema` becomes nil
    /// (MySQL: the database in use, as the sidebar names its tables); with `keepSchemas` every schema stays.
    static func assemble(_ rows: [[Cell]], localSchema: String? = nil, keepSchemas: Bool = true) -> [ForeignKey] {
        func schema(_ s: String?) -> String? {
            guard let s, !s.isEmpty else { return nil }
            if !keepSchemas, s == localSchema { return nil }
            return s
        }
        var order: [String] = []
        var byKey: [String: (fk: ForeignKey, pairs: [(Int, String, String)])] = [:]
        for r in rows where r.count >= 8 {
            guard let name = r[0], let table = r[2], let col = r[3], let refTable = r[5], let refCol = r[6] else { continue }
            let t = TableRef(schema: schema(r[1]), name: table)
            let key = t.id + "\u{1f}" + name
            let pos = Int((r[7] ?? "").trimmingCharacters(in: .whitespaces)) ?? 0
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = (ForeignKey(name: name, table: t, columns: [], refTable: TableRef(schema: schema(r[4]), name: refTable), refColumns: []), [])
            }
            byKey[key]!.pairs.append((pos, col, refCol))
        }
        return order.compactMap { k in
            guard var e = byKey[k] else { return nil }
            let pairs = e.pairs.sorted { $0.0 < $1.0 }
            e.fk.columns = pairs.map(\.1)
            e.fk.refColumns = pairs.map(\.2)
            return e.fk
        }
    }

    /// SQLite: `fkRows` are (table, id, seq, referenced table, from, to); `columns` are (table, column, pk position) of
    /// the referenced tables. Names take the case the tables and columns have (SQLite compares them without case); a key
    /// without columns references the primary key.
    static func assembleSQLite(_ fkRows: [[Cell]], columns: [[Cell]]) -> [ForeignKey] {
        var tableName: [String: String] = [:]
        var cols: [String: [(name: String, pk: Int)]] = [:]
        for r in columns where r.count >= 3 {
            guard let t = r[0], let c = r[1] else { continue }
            tableName[t.lowercased()] = t
            cols[t.lowercased(), default: []].append((c, Int(r[2] ?? "0") ?? 0))
        }
        var order: [String] = []
        var byKey: [String: ForeignKey] = [:]
        for r in fkRows where r.count >= 6 {
            guard let child = r[0], let id = r[1], let parent = r[3], let from = r[4] else { continue }
            let key = child + "\u{1f}" + id
            let pTable = tableName[parent.lowercased()] ?? parent
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = ForeignKey(name: "", table: TableRef(name: child), columns: [], refTable: TableRef(name: pTable), refColumns: [])
            }
            byKey[key]!.columns.append(from)
            let to = r[5]
            if let to, !to.isEmpty {
                byKey[key]!.refColumns.append(cols[parent.lowercased()]?.first { $0.name.lowercased() == to.lowercased() }?.name ?? to)
            }
        }
        return order.compactMap { k in
            guard var fk = byKey[k] else { return nil }
            if fk.refColumns.count != fk.columns.count {
                // REFERENCES parent: its primary key, in key order.
                let pk = (cols[fk.refTable.name.lowercased()] ?? []).filter { $0.pk > 0 }.sorted { $0.pk < $1.pk }.map(\.name)
                guard pk.count == fk.columns.count else { return nil }
                fk.refColumns = pk
            }
            return fk
        }
    }

    /// BigQuery: the rows of `bigQuerySQL`. A key's referenced columns are the referenced table's primary-key columns at
    /// `position_in_unique_constraint`; when that table's key is not in this dataset, the columns CONSTRAINT_COLUMN_USAGE
    /// lists, in its order. A reference to another project is left out (the grid could not open it).
    static func assembleBigQuery(_ rows: [[Cell]], project: String) -> [ForeignKey] {
        struct KCU { var table: String; var column: String; var ordinal: Int; var position: Int? }
        var tc: [(name: String, schema: String, table: String, type: String)] = []
        var kcu: [String: [KCU]] = [:]
        var ccu: [String: [(catalog: String, schema: String, table: String, column: String)]] = [:]
        for r in rows where r.count >= 8 {
            guard let kind = r[0], let name = r[1], let schema = r[3], let table = r[4] else { continue }
            switch kind {
            case "tc": tc.append((name, schema, table, r[5] ?? ""))
            case "kcu":
                kcu[name + "\u{1f}" + table, default: []].append(KCU(table: table, column: r[5] ?? "", ordinal: Int(r[6] ?? "") ?? 0,
                                                                      position: r[7].flatMap { Int($0) }))
            case "ccu": ccu[name, default: []].append((r[2] ?? "", schema, table, r[5] ?? ""))
            default: break
            }
        }
        var out: [ForeignKey] = []
        for c in tc where c.type.uppercased() == "FOREIGN KEY" {
            let own = (kcu[c.name + "\u{1f}" + c.table] ?? []).sorted { $0.ordinal < $1.ordinal }
            guard !own.isEmpty, let refs = ccu[c.name], let first = refs.first else { continue }
            if !first.catalog.isEmpty, !project.isEmpty, first.catalog != project { continue }
            var refCols: [String] = []
            if let pk = tc.first(where: { $0.type.uppercased() == "PRIMARY KEY" && $0.table == first.table && $0.schema == first.schema }) {
                let pkCols = kcu[pk.name + "\u{1f}" + pk.table] ?? []
                refCols = own.compactMap { k in pkCols.first { $0.ordinal == (k.position ?? k.ordinal) }?.column }
            }
            if refCols.count != own.count { refCols = refs.map(\.column) }
            guard refCols.count == own.count else { continue }
            out.append(ForeignKey(name: c.name, table: TableRef(schema: c.schema, name: c.table), columns: own.map(\.column),
                                  refTable: TableRef(schema: first.schema, name: first.table), refColumns: refCols))
        }
        return out
    }

    /// The keys of `all` that leave `table` and those that point at it. SQLite compares names without case.
    static func split(_ all: [ForeignKey], for table: TableRef, caseInsensitive: Bool = false) -> TableForeignKeys {
        func same(_ a: TableRef, _ b: TableRef) -> Bool {
            let sa = a.schema ?? "", sb = b.schema ?? ""
            if caseInsensitive { return sa.lowercased() == sb.lowercased() && a.name.lowercased() == b.name.lowercased() }
            return sa == sb && a.name == b.name
        }
        return TableForeignKeys(outgoing: all.filter { same($0.table, table) }, incoming: all.filter { same($0.refTable, table) })
    }

    // MARK: reading

    /// Both directions of `table`'s foreign keys, on the session queue (through `execute`: the query log has them).
    static func load(_ d: SQLDriver, kind: DBKind, table: TableRef) throws -> TableForeignKeys {
        guard supported(kind) else { return TableForeignKeys() }
        switch kind {
        case .postgres:
            let t = TableRef(schema: table.schema ?? "public", name: table.name)
            return split(assemble(try d.query(postgresSQL(t)).rows), for: t)
        case .mysql, .mariadb:
            let db = d.currentDatabase
            let local = TableRef(schema: table.schema == db ? nil : table.schema, name: table.name)
            return split(assemble(try d.query(mysqlSQL(local, database: db)).rows, localSchema: db, keepSchemas: false), for: local)
        case .sqlserver:
            let t = TableRef(schema: table.schema ?? "dbo", name: table.name)
            return split(assemble(try d.query(sqlServerSQL(t)).rows), for: t)
        case .sqlite:
            let fkRows = try d.query(sqliteSQL).rows
            if fkRows.isEmpty { return TableForeignKeys() }
            let names = Array(Set(fkRows.compactMap { $0.count > 3 ? $0[3] : nil }.map { $0.lowercased() })) + [table.name]
            let cols = try d.query(sqliteColumnsSQL(names)).rows
            return split(assembleSQLite(fkRows, columns: cols), for: TableRef(name: table.name), caseInsensitive: true)
        case .bigquery:
            guard let ds = table.schema, !ds.isEmpty else { return TableForeignKeys() }
            let project = d.currentDatabase
            return split(assembleBigQuery(try d.query(bigQuerySQL(project: project, dataset: ds)).rows, project: project), for: table)
        case .csv, .mongo, .redis, .businesscentral, .duckdb, .steampipe, .pawrly, .openapi, .odata, .graphql:
            return TableForeignKeys()
        }
    }

    // MARK: following a key

    /// Following `fk` from a row of its table (`value` gives a column's cell): the referenced table filtered by its
    /// columns. Nil when one of the values is NULL (nothing is referenced) or missing.
    static func outgoing(_ fk: ForeignKey, database: String, value: (String) -> Cell?) -> LinkFilter? {
        var conds: [LinkFilter.Condition] = []
        for (c, rc) in zip(fk.columns, fk.refColumns) {
            guard let cell = value(c), let v = cell else { return nil }
            conds.append(.init(column: rc, value: v))
        }
        return conds.isEmpty ? nil : LinkFilter(database: database, table: fk.refTable, conditions: conds)
    }

    /// The rows of `fk.table` that reference a row of `fk.refTable` (`value` gives the referenced row's cells).
    static func incoming(_ fk: ForeignKey, database: String, value: (String) -> Cell?) -> LinkFilter? {
        var conds: [LinkFilter.Condition] = []
        for (c, rc) in zip(fk.columns, fk.refColumns) {
            guard let cell = value(rc), let v = cell else { return nil }
            conds.append(.init(column: c, value: v))
        }
        return conds.isEmpty ? nil : LinkFilter(database: database, table: fk.table, conditions: conds)
    }

    /// The filter bar after following a link: each condition reuses a row that already says exactly it (ticked or
    /// not), else a row an earlier link added and nobody changed since (`marks`: row id → the value the link gave it) on
    /// the same column, which takes the new value, else a new row at the end. Those rows are ticked and every other row
    /// unticked: no row is removed, and its column, operator and value stay, so a tick and Apply All bring it back.
    /// `applied` is what runs (the link's rows, in the conditions' order).
    static func merge(_ conds: [LinkFilter.Condition], into existing: [FilterRule], marks: [UUID: String])
        -> (filters: [FilterRule], applied: [FilterRule], marks: [UUID: String]) {
        merge(rules: conds.map { FilterRule(enabled: true, target: .column($0.column), op: .equal, value: $0.value) },
              into: existing, marks: marks, mark: true)
    }

    /// The same for any rows (`wanted`: their column, operator and value): a grid's Filter by This Value goes through
    /// here too, so both put their rows in the bar alike. `mark` false: its rows are not a link's (a later link does not
    /// take them over).
    static func merge(rules wanted: [FilterRule], into existing: [FilterRule], marks: [UUID: String], mark: Bool)
        -> (filters: [FilterRule], applied: [FilterRule], marks: [UUID: String]) {
        var filters = existing, marks = marks, used = Set<UUID>(), applied: [FilterRule] = []
        for w in wanted {
            let i: Int
            if let j = filters.firstIndex(where: { !used.contains($0.id) && $0.target == w.target && $0.op == w.op && $0.value == w.value && $0.value2 == w.value2 }) {
                i = j
                if marks[filters[i].id] != nil { marks[filters[i].id] = w.value }
            } else if mark, let j = filters.firstIndex(where: { r in
                !used.contains(r.id) && r.target == w.target && r.op == w.op && marks[r.id] == r.value }) {
                i = j
                filters[i].value = w.value
                marks[filters[i].id] = w.value
            } else {
                filters.append(FilterRule(enabled: true, target: w.target, op: w.op, value: w.value, value2: w.value2))
                i = filters.count - 1
                if mark { marks[filters[i].id] = w.value }
            }
            filters[i].enabled = true
            used.insert(filters[i].id)
            applied.append(filters[i])
        }
        for i in filters.indices where !used.contains(filters[i].id) { filters[i].enabled = false }
        return (filters, applied, marks)
    }

    /// `SELECT COUNT(*)` of the rows `f` finds, stopped at `cap` + 1 rows. `types` gives each column's type (the
    /// referenced column's, for a key's own column: they match), so values are written as literals of their type.
    static func countSQL(_ f: LinkFilter, types: [String: String], dialect d: SQLDialect, cap: Int = countCap) throws -> String {
        let rules = f.conditions.map { FilterRule(enabled: true, target: .column($0.column), op: .equal, value: $0.value) }
        let cols = f.conditions.map { FilterColumn(name: $0.column, type: types[$0.column] ?? "") }
        let w = try FilterSQL.build(rules, combine: .and, columns: cols, dialect: d) ?? "1 = 1"
        let t = d.qualified(f.table)
        if d == .sqlserver { return "SELECT COUNT(*) FROM (SELECT TOP \(cap + 1) 1 AS x FROM \(t) WHERE \(w)) AS c" }
        return "SELECT COUNT(*) FROM (SELECT 1 AS x FROM \(t) WHERE \(w) LIMIT \(cap + 1)) AS c"
    }
}

/// The value a column has across several selected rows (the Row panel with more than one row).
enum BulkValue: Equatable {
    /// Every row has this value (nil: NULL).
    case same(Cell)
    /// Every row is a new row whose cell is DEFAULT.
    case allDefault
    /// The rows differ: "Multiple values".
    case mixed

    /// Stops at the first difference. `defaulted[i]` says whether row i's cell is DEFAULT.
    static func of(_ values: [Cell], defaulted: [Bool]) -> BulkValue {
        guard let first = values.first else { return .mixed }
        let firstDefault = defaulted.first ?? false
        for i in values.indices.dropFirst() {
            let dflt = i < defaulted.count ? defaulted[i] : false
            if dflt != firstDefault || (!dflt && values[i] != first) { return .mixed }
        }
        return firstDefault ? .allDefault : .same(first)
    }
}

/// Saved-row updates with the same SET in a table with a one-column primary key become one statement per chunk:
/// `UPDATE t SET c = v WHERE pk IN (…)`. Pure, so the self-test can check it.
enum UpdateGrouping {
    /// Keys per statement.
    static let chunk = 500

    struct Row: Equatable {
        var key: String
        var sets: String
        /// The primary key's value as a literal (nil: no one-column key, the row's own WHERE is used).
        var keyLiteral: String?
        var whereSQL: String
    }

    struct Statement: Equatable {
        var keys: [String]
        var sql: String
    }

    /// One statement per row, except rows that share their SET clause and have a key literal, which are joined (at most
    /// `chunk` per statement) in the order their first row comes.
    static func statements(table: String, keyColumn: String?, rows: [Row], suffix: String = "") -> [Statement] {
        var out: [Statement] = []
        var groups: [String: [Row]] = [:]
        var order: [String] = []
        for r in rows {
            guard keyColumn != nil, r.keyLiteral != nil else {
                order.append("\u{1}" + r.key)
                groups["\u{1}" + r.key] = [r]
                continue
            }
            if groups[r.sets] == nil { order.append(r.sets) }
            groups[r.sets, default: []].append(r)
        }
        for g in order {
            let members = groups[g] ?? []
            if members.count == 1 || keyColumn == nil {
                for r in members { out.append(Statement(keys: [r.key], sql: "UPDATE \(table) SET \(r.sets) WHERE \(r.whereSQL)\(suffix)")) }
                continue
            }
            var i = 0
            while i < members.count {
                let part = Array(members[i..<min(members.count, i + chunk)])
                if part.count == 1 {
                    out.append(Statement(keys: [part[0].key], sql: "UPDATE \(table) SET \(part[0].sets) WHERE \(part[0].whereSQL)\(suffix)"))
                } else {
                    let list = part.compactMap(\.keyLiteral).joined(separator: ", ")
                    out.append(Statement(keys: part.map(\.key), sql: "UPDATE \(table) SET \(part[0].sets) WHERE \(keyColumn!) IN (\(list))"))
                }
                i += chunk
            }
        }
        return out
    }
}
