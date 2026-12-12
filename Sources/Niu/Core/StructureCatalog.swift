import Foundation

/// The state of a table's auto-increment, read for the Structure tab.
struct AutoIncrementState: Equatable, Sendable {
    /// MySQL, MariaDB: the column marked AUTO_INCREMENT (nil: none) and the table's next value.
    var mysqlColumn: String?
    var next: Int64?
    /// MySQL, MariaDB: SHOW CREATE TABLE, whose column lines the column changes start from.
    var createSQL = ""
    /// SQLite: the table was created with AUTOINCREMENT; it has a row in sqlite_sequence.
    var sqliteAutoincrement = false
    var sqliteRowExists = false
    /// SQLite: the INTEGER PRIMARY KEY column (an alias of the rowid), when there is one.
    var sqliteKey: String?
    /// PostgreSQL: the columns with a sequence (identity or serial), and the other integer columns (to add one).
    var pgColumns: [PGSequenceColumn] = []
    /// The largest value each column holds now (for the low-value warning).
    var maxByColumn: [String: Int64] = [:]
}

struct PGSequenceColumn: Identifiable, Equatable, Sendable {
    var name: String
    var type: String
    var nullable: Bool
    var defaultValue: String?
    var identity: IdentitySQL.Kind?
    /// The sequence behind it (identity or serial): nil for a plain integer column.
    var sequence: SequenceInfo?
    var id: String { name }
    var isSerial: Bool { identity == nil && sequence != nil }
}

/// Catalog reads for structure management, on the session queue. Every query goes through `execute` (the query log).
enum StructureCatalog {
    static let sep = "\u{1f}"

    private static func split(_ s: String?) -> [String] {
        guard let s, !s.isEmpty else { return [] }
        return s.components(separatedBy: sep)
    }

    static func pgRegclass(_ t: TableRef, _ d: SQLDialect) -> String {
        d.literal(d.qualified(TableRef(schema: t.schema ?? "public", name: t.name))) + "::regclass"
    }

    private static func mysqlDB(_ t: TableRef, _ d: SQLDriver) -> String {
        if let s = t.schema, !s.isEmpty { return d.dialect.literal(s) }
        return d.currentDatabase.isEmpty ? "DATABASE()" : d.dialect.literal(d.currentDatabase)
    }

    static func pgVersion(_ d: SQLDriver) -> Int { (try? (d as? PostgresDriver)?.serverVersionNumber()) ?? 0 }

    // MARK: triggers

    static func triggers(_ d: SQLDriver, kind: DBKind, table: TableRef) throws -> [TriggerInfo] {
        let dl = d.dialect
        switch kind {
        case .postgres:
            let rs = try d.query("""
                SELECT t.tgname, t.tgtype, t.tgenabled, pg_get_triggerdef(t.oid, true),
                       coalesce((SELECT string_agg(a.attname, E'\\x1f' ORDER BY k.i)
                                 FROM unnest(t.tgattr::int2[]) WITH ORDINALITY k(n, i)
                                 JOIN pg_attribute a ON a.attrelid = t.tgrelid AND a.attnum = k.n), ''),
                       t.tgconstraint <> 0, t.tgoldtable IS NOT NULL OR t.tgnewtable IS NOT NULL
                FROM pg_trigger t WHERE t.tgrelid = \(pgRegclass(table, dl)) AND NOT t.tgisinternal
                ORDER BY t.tgname
                """)
            return rs.rows.map { r in
                let type = TriggerSQL.pgType(Int(r[1] ?? "") ?? 0)
                let def = r[3] ?? ""
                let p = TriggerSQL.parsePostgres(definition: def)
                var t = TriggerInfo(name: r[0] ?? "", timing: type.timing, events: type.events, updateColumns: split(r[4]),
                                    forEachRow: type.row, enabled: r[2] != "D", definition: def, function: p.function,
                                    functionArgs: p.args, whenClause: p.when)
                if r[5] == "t" { t.notEditable = L("A constraint trigger: change it with SQL in a query tab.") }
                else if r[6] == "t" { t.notEditable = L("It uses transition tables (REFERENCING): change it with SQL in a query tab.") }
                return t
            }
        case .mysql, .mariadb:
            let rs = try d.query("""
                SELECT TRIGGER_NAME, ACTION_TIMING, EVENT_MANIPULATION, ACTION_STATEMENT
                FROM information_schema.TRIGGERS
                WHERE EVENT_OBJECT_SCHEMA = \(mysqlDB(table, d)) AND EVENT_OBJECT_TABLE = \(dl.literal(table.name))
                ORDER BY ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER
                """)
            return rs.rows.map { r in
                let name = r[0] ?? "", timing = r[1] ?? "BEFORE", ev = r[2] ?? "INSERT", body = r[3] ?? ""
                let def = "CREATE TRIGGER \(dl.quoteIdent(name)) \(timing) \(ev) ON \(dl.quoteIdent(table.name)) FOR EACH ROW\n\(body)"
                return TriggerInfo(name: name, timing: timing, events: [ev], forEachRow: true, enabled: nil, definition: def, body: body)
            }
        case .sqlite:
            let rs = try d.query("SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND tbl_name = \(dl.literal(table.name)) ORDER BY name")
            return rs.rows.map { TriggerSQL.parseSQLite(name: $0[0] ?? "", sql: $0[1] ?? "") }
        case .sqlserver:
            let obj = dl.literal(dl.qualified(TableRef(schema: table.schema ?? "dbo", name: table.name)))
            let rs = try d.query("""
                SELECT tr.name, tr.is_disabled, tr.is_instead_of_trigger, OBJECT_DEFINITION(tr.object_id),
                       OBJECTPROPERTY(tr.object_id, 'ExecIsInsertTrigger'), OBJECTPROPERTY(tr.object_id, 'ExecIsUpdateTrigger'),
                       OBJECTPROPERTY(tr.object_id, 'ExecIsDeleteTrigger')
                FROM sys.triggers tr WHERE tr.parent_id = OBJECT_ID(\(obj)) ORDER BY tr.name
                """)
            return rs.rows.map { r in
                var ev: [String] = []
                if r[4] == "1" { ev.append("INSERT") }
                if r[5] == "1" { ev.append("UPDATE") }
                if r[6] == "1" { ev.append("DELETE") }
                return TriggerInfo(name: r[0] ?? "", timing: r[2] == "1" || r[2] == "true" ? "INSTEAD OF" : "AFTER", events: ev,
                                   forEachRow: false, enabled: !(r[1] == "1" || r[1] == "true"), definition: r[3] ?? "",
                                   notEditable: L("SQL Server triggers are created and changed with SQL in a query tab."))
            }
        default:
            return []
        }
    }

    /// PostgreSQL: the functions that return `trigger`, qualified, outside the system schemas.
    static func pgTriggerFunctions(_ d: SQLDriver) throws -> [String] {
        try d.strings("""
            SELECT quote_ident(n.nspname) || '.' || quote_ident(p.proname)
            FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE p.prorettype = 'trigger'::regtype AND n.nspname NOT IN ('pg_catalog', 'information_schema')
            ORDER BY 1
            """)
    }

    // MARK: auto-increment

    static func autoIncrement(_ d: SQLDriver, kind: DBKind, table: TableRef, columns: [ColumnDef]) throws -> AutoIncrementState {
        let dl = d.dialect
        var st = AutoIncrementState()
        func maxOf(_ col: String) -> Int64? {
            guard let v = try? d.query("SELECT MAX(\(dl.quoteIdent(col))) FROM \(dl.qualified(table))").rows.first?.first ?? nil else { return nil }
            return Int64(v) ?? Double(v).map { Int64($0) }
        }
        switch kind {
        case .mysql, .mariadb:
            st.createSQL = try d.ddl(of: table)
            st.mysqlColumn = columns.first { $0.extra.lowercased().contains("auto_increment") }?.name
            st.next = AutoIncrementSQL.mysqlNext(fromCreate: st.createSQL) ?? (st.mysqlColumn == nil ? nil : 1)
            if let c = st.mysqlColumn, let m = maxOf(c) { st.maxByColumn[c] = m }
        case .sqlite:
            let sql = try d.strings("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = \(dl.literal(table.name))").first ?? ""
            st.sqliteAutoincrement = AutoIncrementSQL.sqliteHasAutoincrement(sql)
            let pk = columns.filter(\.isPrimaryKey)
            if pk.count == 1, pk[0].type.uppercased() == "INTEGER" { st.sqliteKey = pk[0].name }
            if st.sqliteAutoincrement {
                let seq = try? d.query("SELECT seq FROM sqlite_sequence WHERE name = \(dl.literal(table.name))").rows.first?.first ?? nil
                st.sqliteRowExists = seq != nil
                let maxRowid = (try? d.query("SELECT MAX(rowid) FROM \(dl.qualified(table))").rows.first?.first ?? nil).flatMap { Int64($0) }
                // SQLite hands out max(seq, largest rowid) + 1.
                st.next = max(seq.flatMap { Int64($0) } ?? 0, maxRowid ?? 0) + 1
                if let k = st.sqliteKey { st.maxByColumn[k] = maxRowid ?? 0 }
            }
        case .postgres:
            let rs = try d.query("""
                SELECT a.attname, format_type(a.atttypid, a.atttypmod), NOT a.attnotnull, pg_get_expr(ad.adbin, ad.adrelid),
                       a.attidentity, pg_get_serial_sequence(\(dl.literal(dl.qualified(TableRef(schema: table.schema ?? "public", name: table.name)))), a.attname)
                FROM pg_attribute a LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
                WHERE a.attrelid = \(pgRegclass(table, dl)) AND a.attnum > 0 AND NOT a.attisdropped
                  AND a.atttypid IN ('smallint'::regtype, 'integer'::regtype, 'bigint'::regtype)
                ORDER BY a.attnum
                """)
            for r in rs.rows {
                let name = r[0] ?? ""
                var col = PGSequenceColumn(name: name, type: r[1] ?? "", nullable: r[2] == "t", defaultValue: r[3],
                                           identity: r[4] == "a" ? .always : (r[4] == "d" ? .byDefault : nil))
                if let seq = r[5], !seq.isEmpty {
                    col.sequence = try? pgSequence(d, qualifiedName: seq)
                    col.sequence?.identity = col.identity != nil
                    col.sequence?.ownedBy = table.name + "." + name
                    if let m = maxOf(name) { st.maxByColumn[name] = m }
                }
                st.pgColumns.append(col)
            }
        default:
            break
        }
        return st
    }

    static func columnMax(_ d: SQLDriver, table: TableRef, column: String) -> Int64? {
        let dl = d.dialect
        guard let v = try? d.query("SELECT MAX(\(dl.quoteIdent(column))) FROM \(dl.qualified(table))").rows.first?.first ?? nil else { return nil }
        return Int64(v)
    }

    // MARK: PostgreSQL sequences

    /// One sequence by its qualified name as `pg_get_serial_sequence` writes it.
    static func pgSequence(_ d: SQLDriver, qualifiedName q: String) throws -> SequenceInfo? {
        let dl = d.dialect
        let rs = try d.query("""
            SELECT n.nspname, c.relname, format_type(s.seqtypid, NULL), s.seqincrement, s.seqmin, s.seqmax, s.seqstart, s.seqcache, s.seqcycle
            FROM pg_sequence s JOIN pg_class c ON c.oid = s.seqrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE s.seqrelid = \(dl.literal(q))::regclass
            """)
        guard let r = rs.rows.first else { return nil }
        var info = sequenceRow(r)
        info.options.next = try nextValue(d, schema: info.schema, name: info.name, increment: info.options.increment) ?? info.options.start
        return info
    }

    private static func sequenceRow(_ r: [Cell]) -> SequenceInfo {
        let o = SequenceOptions(dataType: r[2] ?? "bigint", increment: Int64(r[3] ?? "") ?? 1, minValue: Int64(r[4] ?? "") ?? 1,
                                maxValue: Int64(r[5] ?? "") ?? Int64.max, start: Int64(r[6] ?? "") ?? 1,
                                cache: Int64(r[7] ?? "") ?? 1, cycle: r[8] == "t", next: Int64(r[6] ?? "") ?? 1)
        return SequenceInfo(schema: r[0] ?? "", name: r[1] ?? "", options: o)
    }

    /// What nextval() returns next: last_value, plus the increment once it has been called.
    static func nextValue(_ d: SQLDriver, schema: String, name: String, increment: Int64) throws -> Int64? {
        guard let r = try d.query("SELECT last_value, is_called FROM \(SequenceSQL.qualified(schema, name, d.dialect))").rows.first,
              let last = Int64(r[0] ?? "") else { return nil }
        return r[1] == "t" ? last &+ increment : last
    }

    /// The sequences of a schema, with the column that owns each.
    static func pgSequences(_ d: SQLDriver, schema: String) throws -> [SequenceInfo] {
        let dl = d.dialect
        let rs = try d.query("""
            SELECT n.nspname, c.relname, format_type(s.seqtypid, NULL), s.seqincrement, s.seqmin, s.seqmax, s.seqstart, s.seqcache, s.seqcycle,
                   (SELECT dc.relname || '.' || a.attname || \(dl.literal(sep)) || dep.deptype::text
                    FROM pg_depend dep JOIN pg_class dc ON dc.oid = dep.refobjid
                    JOIN pg_attribute a ON a.attrelid = dep.refobjid AND a.attnum = dep.refobjsubid
                    WHERE dep.classid = 'pg_class'::regclass AND dep.objid = c.oid AND dep.refclassid = 'pg_class'::regclass
                      AND dep.deptype IN ('a', 'i') LIMIT 1)
            FROM pg_sequence s JOIN pg_class c ON c.oid = s.seqrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(dl.literal(schema))
            ORDER BY c.relname
            """)
        return rs.rows.map { r in
            var info = sequenceRow(r)
            let owner = split(r[9])
            if owner.count == 2 { info.ownedBy = owner[0]; info.identity = owner[1] == "i" }
            info.options.next = (try? nextValue(d, schema: info.schema, name: info.name, increment: info.options.increment)) ?? info.options.start
            return info
        }
    }

    // MARK: PostgreSQL enum types

    static func pgEnumTypes(_ d: SQLDriver, schema: String) throws -> [EnumTypeInfo] {
        let dl = d.dialect
        let rs = try d.query("""
            SELECT t.typname,
                   coalesce((SELECT string_agg(e.enumlabel, E'\\x1f' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = t.oid), ''),
                   coalesce((SELECT string_agg(CASE WHEN cn.nspname = n.nspname THEN '' ELSE cn.nspname || '.' END || c.relname || '.' || a.attname,
                                               E'\\x1f' ORDER BY cn.nspname, c.relname, a.attnum)
                             FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace cn ON cn.oid = c.relnamespace
                             WHERE a.atttypid IN (t.oid, t.typarray) AND a.attnum > 0 AND NOT a.attisdropped
                               AND c.relkind IN ('r', 'p', 'v', 'm', 'f')), '')
            FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
            WHERE t.typtype = 'e' AND n.nspname = \(dl.literal(schema))
            ORDER BY t.typname
            """)
        return rs.rows.map { r in
            // A type with no value yet: one empty label would be read as a value.
            EnumTypeInfo(schema: schema, name: r[0] ?? "", labels: (r[1] ?? "").isEmpty ? [] : split(r[1]), usedBy: split(r[2]))
        }
    }

    /// The labels of each enum column of a table, in order (PostgreSQL types; MySQL/MariaDB `enum(...)` columns).
    static func enumLabels(_ d: SQLDriver, kind: DBKind, table: TableRef, columns: [ColumnDef]) throws -> [String: [String]] {
        switch kind {
        case .postgres:
            let rs = try d.query("""
                SELECT a.attname, coalesce((SELECT string_agg(e.enumlabel, E'\\x1f' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = a.atttypid), '')
                FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid
                WHERE a.attrelid = \(pgRegclass(table, d.dialect)) AND a.attnum > 0 AND NOT a.attisdropped AND t.typtype = 'e'
                """)
            var out: [String: [String]] = [:]
            for r in rs.rows { if let n = r[0] { out[n] = split(r[1]) } }
            return out
        case .mysql, .mariadb:
            var out: [String: [String]] = [:]
            for c in columns { if let l = EnumSQL.mysqlLabels(c.type) { out[c.name] = l } }
            return out
        default:
            return [:]
        }
    }
}
