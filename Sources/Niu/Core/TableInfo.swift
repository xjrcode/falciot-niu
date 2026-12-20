import Foundation

/// What the Info panel of a table, collection, key or queue shows (`TableInfoPanel`): the rows the catalog keeps
/// (instantly; exact only when the person asks), sizes, and what the catalog says about the object.
///
/// Read off the main thread with read-only catalog and statistics calls only (no COUNT, no query job). Each call is
/// separate: one that fails (often a missing privilege) leaves only its own facts "Not available", with the reason,
/// and the rest of the panel is still shown.
struct TableInfo: Equatable, Sendable {
    enum Value: Equatable, Sendable {
        case count(Int64)
        case bytes(Int64)
        case text(String)
        /// A moment, shown in the person's locale.
        case date(Date)
        /// A span in milliseconds (a TTL, an idle time).
        case duration(Int64)
        /// Could not be read: why (an error, or a privilege it needs).
        case unavailable(String)
    }
    struct Fact: Equatable, Sendable, Identifiable {
        var label: String
        var value: Value
        var id: String { label }
    }
    struct Group: Equatable, Sendable, Identifiable {
        var title: String
        var facts: [Fact]
        var id: String { title }
    }

    /// What the rows are called here: rows, documents, elements…
    var rowsLabel = L("Rows")
    /// The rows the catalog keeps (nil: it keeps none; the person can count them).
    var rows: Value?
    /// Where `rows` comes from, said under the number.
    var rowsSource = ""
    /// `rows` is exact already (BigQuery metadata, a Redis length): no Count Exactly.
    var rowsExact = false
    var groups: [Group] = []

    /// Adds `facts` to the group `title` (made when missing), in order; empty facts add nothing.
    mutating func add(_ title: String, _ facts: [Fact]) {
        guard !facts.isEmpty else { return }
        if let i = groups.firstIndex(where: { $0.title == title }) { groups[i].facts += facts } else { groups.append(Group(title: title, facts: facts)) }
    }

    /// The fact `label` of any group (the checks look facts up by label).
    func fact(_ label: String) -> Value? {
        for g in groups { if let f = g.facts.first(where: { $0.label == label }) { return f.value } }
        return nil
    }

    // Group titles.
    static var sizeGroup: String { L("Size") }
    static var structureGroup: String { L("Structure") }
    static var storageGroup: String { L("Storage") }
    static var activityGroup: String { L("Activity") }
}

// MARK: - reading, per engine

/// Builds a `TableInfo` for an SQL table on the driver's own queue (call it inside `DBSession.perform`).
enum TableInfoReader {
    /// Runs `body`; a failure becomes `.unavailable` facts for `labels` (so one missing privilege costs one group of
    /// facts, not the panel).
    private static func guarded(_ info: inout TableInfo, group: String, labels: [String], _ body: (inout TableInfo) throws -> Void) {
        do { try body(&info) } catch {
            let why = error.localizedDescription
            info.add(group, labels.map { TableInfo.Fact(label: $0, value: .unavailable(why)) })
        }
    }

    static func read(_ d: SQLDriver, kind: DBKind, table t: TableRef) throws -> TableInfo {
        var info = TableInfo()
        // Columns, primary key and indexes the way the Structure view reads them (BigQuery: from the table's metadata).
        var columnsError: String?
        var columns: [ColumnDef] = []
        do { columns = try d.columns(of: t) } catch { columnsError = error.localizedDescription }
        switch kind {
        case .postgres: postgres(d, t, &info)
        case .mysql, .mariadb: mysql(d, t, &info)
        case .sqlserver: sqlServer(d, t, &info)
        case .sqlite, .csv: sqlite(d, t, &info)
        case .bigquery:
            guard let bq = d as? BigQueryDriver else { break }
            do { info = bigQuery(try bq.tableMetadata(t)) } catch {
                info.rowsExact = true
                info.rows = .unavailable(error.localizedDescription)
            }
            return info   // columns, primary key and partitioning come from the same metadata
        case .redis, .mongo, .businesscentral, .duckdb, .steampipe, .pawrly, .openapi, .odata, .graphql: break
        }
        var structure: [TableInfo.Fact] = []
        if let e = columnsError {
            structure.append(.init(label: L("Columns"), value: .unavailable(e)))
        } else {
            structure.append(.init(label: L("Columns"), value: .count(Int64(columns.count))))
            let pk = columns.filter(\.isPrimaryKey).map(\.name)
            structure.append(.init(label: L("Primary key"), value: .text(pk.isEmpty ? L("None") : pk.joined(separator: ", "))))
        }
        if t.kind != .view {
            do { structure.append(.init(label: L("Indexes"), value: .count(Int64(try d.indexes(of: t).count)))) }
            catch { structure.append(.init(label: L("Indexes"), value: .unavailable(error.localizedDescription))) }
        }
        // The engine's own structure facts (constraints, partitioning…) go after these.
        if let i = info.groups.firstIndex(where: { $0.title == TableInfo.structureGroup }) {
            info.groups[i].facts = structure + info.groups[i].facts
        } else {
            info.groups.insert(.init(title: TableInfo.structureGroup, facts: structure), at: min(1, info.groups.count))
        }
        return info
    }

    /// SELECT COUNT(*) of the whole table: only when the person asks (it reads every row).
    static func exactCount(_ d: SQLDriver, table t: TableRef) throws -> Int64 {
        let rs = try d.query(d.dialect.count(t, where: nil))
        guard let v = rs.rows.first?.first ?? nil, let n = Int64(v) else { throw DBError(L("The server gave no count.")) }
        return n
    }

    private static func one(_ d: SQLDriver, _ sql: String) throws -> [String?] {
        let rs = try d.query(sql)
        guard let row = rs.rows.first else { throw DBError(L("The catalog has no row for this table.")) }
        return row
    }
    private static func int(_ s: String??) -> Int64? { (s ?? nil).flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) } }
    private static func text(_ s: String??) -> String? { (s ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
    /// "2026-12-11 02:00:00.123456+01" → "2026-12-11 02:00:00": the catalog's own time, without fractions.
    static func shortTime(_ s: String) -> String {
        if let dot = s.firstIndex(of: "."), s.distance(from: s.startIndex, to: dot) == 19 { return String(s[..<dot]) }
        return s.count > 19 && s.dropFirst(19).first == "+" ? String(s.prefix(19)) : s
    }

    // MARK: PostgreSQL

    private static func postgres(_ d: SQLDriver, _ t: TableRef, _ info: inout TableInfo) {
        let dl = d.dialect
        let schema = dl.literal(t.schema ?? "public"), name = dl.literal(t.name)
        let size = TableInfo.sizeGroup, structure = TableInfo.structureGroup, storage = TableInfo.storageGroup, activity = TableInfo.activityGroup
        var estimate: Int64?
        // Constraints: primary key, unique, foreign key, check, exclusion (PostgreSQL 18 also lists NOT NULL; left out,
        // as the other versions and engines do).
        guarded(&info, group: size, labels: [L("Total size"), L("Table data"), L("Index size"), L("TOAST")]) { info in
            let r = try one(d, """
                SELECT c.reltuples::bigint, pg_total_relation_size(c.oid), pg_relation_size(c.oid), pg_indexes_size(c.oid),
                       CASE WHEN c.reltoastrelid = 0 THEN 0 ELSE pg_total_relation_size(c.reltoastrelid) END,
                       pg_get_userbyid(c.relowner), c.relpersistence::text, COALESCE(t.spcname, ''),
                       (SELECT count(*) FROM pg_constraint k WHERE k.conrelid = c.oid AND k.contype <> 'n'), COALESCE(obj_description(c.oid, 'pg_class'), '')
                FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace LEFT JOIN pg_tablespace t ON t.oid = c.reltablespace
                WHERE n.nspname = \(schema) AND c.relname = \(name)
                """)
            if let e = int(r[0]), e >= 0 { estimate = e }
            info.add(size, [.init(label: L("Total size"), value: int(r[1]).map { .bytes($0) } ?? .unavailable("")),
                            .init(label: L("Table data"), value: int(r[2]).map { .bytes($0) } ?? .unavailable("")),
                            .init(label: L("Index size"), value: int(r[3]).map { .bytes($0) } ?? .unavailable("")),
                            .init(label: L("TOAST"), value: .bytes(int(r[4]) ?? 0))])
            info.add(structure, [.init(label: L("Constraints"), value: .count(int(r[8]) ?? 0))])
            var st: [TableInfo.Fact] = [.init(label: L("Owner"), value: .text(text(r[5]) ?? "—"))]
            let persistence = text(r[6]) == "u" ? L("Unlogged") : text(r[6]) == "t" ? L("Temporary") : L("Logged")
            st.append(.init(label: L("Persistence"), value: .text(persistence)))
            st.append(.init(label: L("Tablespace"), value: .text(text(r[7]) ?? L("Default"))))
            if let c = text(r[9]) { st.append(.init(label: L("Comment"), value: .text(c))) }
            info.add(storage, st)
        }
        var live: Int64?
        guarded(&info, group: activity, labels: [L("Last analyzed"), L("Last vacuumed")]) { info in
            let rs = try d.query("""
                SELECT n_live_tup, n_dead_tup, last_analyze, last_autoanalyze, last_vacuum, last_autovacuum, seq_scan, idx_scan
                FROM pg_stat_user_tables WHERE schemaname = \(schema) AND relname = \(name)
                """)
            guard let r = rs.rows.first else { return }   // a view, or a table the statistics have not seen
            live = int(r[0])
            func latest(_ a: String??, _ b: String??) -> String {
                let x = text(a), y = text(b)
                guard let v = [x, y].compactMap({ $0 }).max() else { return L("Never") }
                return shortTime(v)
            }
            info.add(activity, [.init(label: L("Last analyzed"), value: .text(latest(r[2], r[3]))),
                                .init(label: L("Last vacuumed"), value: .text(latest(r[4], r[5]))),
                                .init(label: L("Dead rows"), value: .count(int(r[1]) ?? 0)),
                                .init(label: L("Sequential scans"), value: .count(int(r[6]) ?? 0)),
                                .init(label: L("Index scans"), value: .count(int(r[7]) ?? 0))])
        }
        guarded(&info, group: structure, labels: [L("Partitioning")]) { info in
            let r = try one(d, """
                SELECT COALESCE(pg_get_partkeydef(c.oid), ''), (SELECT count(*) FROM pg_inherits i WHERE i.inhparent = c.oid),
                       c.relispartition
                FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = \(schema) AND c.relname = \(name)
                """)
            if let key = text(r[0]) {
                info.add(structure, [.init(label: L("Partitioning"), value: .text(key)),
                                     .init(label: L("Partitions"), value: .count(int(r[1]) ?? 0))])
            } else {
                info.add(structure, [.init(label: L("Partitioning"), value: .text(text(r[2]) == "t" ? L("A partition of another table") : L("None")))])
            }
        }
        guarded(&info, group: storage, labels: [L("Database collation")]) { info in
            let r = try one(d, "SELECT datcollate FROM pg_database WHERE datname = current_database()")
            info.add(storage, [.init(label: L("Database collation"), value: .text(text(r[0]) ?? "—"))])
        }
        // reltuples is -1 (PostgreSQL 14+) or 0 before the first ANALYZE: the statistics' live rows then.
        if let e = estimate, e > 0 {
            info.rows = .count(e); info.rowsSource = L("Estimated from the catalog (pg_class, as of the last ANALYZE or VACUUM)")
        } else if let l = live {
            info.rows = .count(l); info.rowsSource = L("Estimated from the statistics (pg_stat_user_tables)")
        } else if let e = estimate {
            info.rows = .count(e); info.rowsSource = L("Estimated from the catalog (pg_class, as of the last ANALYZE or VACUUM)")
        }
    }

    // MARK: MySQL / MariaDB

    private static func mysql(_ d: SQLDriver, _ t: TableRef, _ info: inout TableInfo) {
        let dl = d.dialect
        let db = (t.schema?.isEmpty == false ? t.schema : nil) ?? (d.currentDatabase.isEmpty ? nil : d.currentDatabase)
        let schema = db.map { dl.literal($0) } ?? "DATABASE()", name = dl.literal(t.name)
        let size = TableInfo.sizeGroup, structure = TableInfo.structureGroup, storage = TableInfo.storageGroup, activity = TableInfo.activityGroup
        guarded(&info, group: size, labels: [L("Total size"), L("Table data"), L("Index size")]) { info in
            let r = try one(d, """
                SELECT TABLE_ROWS, DATA_LENGTH, INDEX_LENGTH, DATA_FREE, ENGINE, TABLE_COLLATION, ROW_FORMAT, AVG_ROW_LENGTH,
                       AUTO_INCREMENT, CREATE_TIME, UPDATE_TIME, CHECK_TIME, TABLE_COMMENT, CREATE_OPTIONS
                FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(name)
                """)
            if let n = int(r[0]) {
                info.rows = .count(n)
                info.rowsSource = L("Estimated from the catalog (information_schema.TABLES; InnoDB samples it)")
            }
            let data = int(r[1]), index = int(r[2])
            if let data, let index { info.add(size, [.init(label: L("Total size"), value: .bytes(data + index))]) }
            info.add(size, [.init(label: L("Table data"), value: data.map { .bytes($0) } ?? .unavailable("")),
                            .init(label: L("Index size"), value: index.map { .bytes($0) } ?? .unavailable("")),
                            .init(label: L("Free space"), value: .bytes(int(r[3]) ?? 0))])
            if let a = int(r[7]) { info.add(size, [.init(label: L("Average row"), value: .bytes(a))]) }
            var st: [TableInfo.Fact] = []
            if let e = text(r[4]) { st.append(.init(label: L("Engine"), value: .text(e))) }
            if let c = text(r[5]) { st.append(.init(label: L("Collation"), value: .text(c))) }
            if let f = text(r[6]) { st.append(.init(label: L("Row format"), value: .text(f))) }
            if let o = text(r[13]) { st.append(.init(label: L("Options"), value: .text(o))) }
            if let c = text(r[12]) { st.append(.init(label: L("Comment"), value: .text(c))) }
            info.add(storage, st)
            if let a = text(r[8]) { info.add(structure, [.init(label: L("Next auto-increment"), value: .text(a))]) }
            info.add(activity, [.init(label: L("Created"), value: .text(text(r[9]).map(shortTime) ?? "—")),
                                .init(label: L("Last modified"), value: .text(text(r[10]).map(shortTime) ?? L("Not recorded"))),
                                .init(label: L("Last checked"), value: .text(text(r[11]).map(shortTime) ?? L("Never")))])
        }
        guarded(&info, group: structure, labels: [L("Constraints")]) { info in
            let r = try one(d, "SELECT COUNT(*) FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(name)")
            info.add(structure, [.init(label: L("Constraints"), value: .count(int(r[0]) ?? 0))])
        }
        guarded(&info, group: structure, labels: [L("Partitioning")]) { info in
            let r = try one(d, """
                SELECT COUNT(*), MAX(PARTITION_METHOD), MAX(PARTITION_EXPRESSION), MAX(SUBPARTITION_METHOD)
                FROM information_schema.PARTITIONS WHERE TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(name) AND PARTITION_NAME IS NOT NULL
                """)
            let n = int(r[0]) ?? 0
            if n > 0 {
                var how = [text(r[1]), text(r[2]).map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
                if let sub = text(r[3]) { how += " · " + String(format: L("subpartitioned by %@"), sub) }
                info.add(structure, [.init(label: L("Partitioning"), value: .text(how)), .init(label: L("Partitions"), value: .count(n))])
            } else {
                info.add(structure, [.init(label: L("Partitioning"), value: .text(L("None")))])
            }
        }
        // InnoDB's persistent statistics: needs SELECT on the mysql schema (often not granted: then only this fact goes).
        guarded(&info, group: activity, labels: [L("Last analyzed")]) { info in
            let rs = try d.query("""
                SELECT last_update FROM mysql.innodb_table_stats WHERE database_name = \(schema) AND table_name = \(name)
                """)
            let v = rs.rows.first.flatMap { text($0.first) }
            info.add(activity, [.init(label: L("Last analyzed"), value: .text(v.map(shortTime) ?? L("Never")))])
        }
    }

    // MARK: SQL Server

    private static func sqlServer(_ d: SQLDriver, _ t: TableRef, _ info: inout TableInfo) {
        let dl = d.dialect
        let object = dl.literal(dl.quoteIdent(t.schema ?? "dbo") + "." + dl.quoteIdent(t.name))   // N'[dbo].[name]'
        let size = TableInfo.sizeGroup, structure = TableInfo.structureGroup, storage = TableInfo.storageGroup, activity = TableInfo.activityGroup
        // sys.dm_db_partition_stats needs VIEW DATABASE STATE; without it, sys.partitions still gives the rows.
        var sized = false
        do {
            let r = try one(d, """
                SELECT CAST(SUM(CASE WHEN index_id IN (0, 1) THEN row_count ELSE 0 END) AS bigint),
                       CAST(SUM(reserved_page_count) AS bigint) * 8192,
                       CAST(SUM(CASE WHEN index_id IN (0, 1) THEN in_row_data_page_count + lob_used_page_count + row_overflow_used_page_count ELSE 0 END) AS bigint) * 8192,
                       CAST(SUM(used_page_count) AS bigint) * 8192
                FROM sys.dm_db_partition_stats WHERE object_id = OBJECT_ID(\(object))
                """)
            if let n = int(r[0]) { info.rows = .count(n); info.rowsSource = L("From the catalog (sys.dm_db_partition_stats)") }
            let reserved = int(r[1]), data = int(r[2]), used = int(r[3])
            info.add(size, [.init(label: L("Total size"), value: reserved.map { .bytes($0) } ?? .unavailable("")),
                            .init(label: L("Table data"), value: data.map { .bytes($0) } ?? .unavailable("")),
                            .init(label: L("Index size"), value: (used.flatMap { u in data.map { max(0, u - $0) } }).map { .bytes($0) } ?? .unavailable(""))])
            sized = true
        } catch {
            let why = error.localizedDescription
            info.add(size, [L("Total size"), L("Table data"), L("Index size")].map { .init(label: $0, value: .unavailable(why)) })
        }
        if !sized {
            if let r = try? one(d, "SELECT CAST(SUM(rows) AS bigint) FROM sys.partitions WHERE object_id = OBJECT_ID(\(object)) AND index_id IN (0, 1)"),
               let n = int(r[0]) {
                info.rows = .count(n); info.rowsSource = L("From the catalog (sys.partitions)")
            }
        }
        guarded(&info, group: activity, labels: [L("Created"), L("Last modified")]) { info in
            let r = try one(d, """
                SELECT CONVERT(varchar(19), t.create_date, 120), CONVERT(varchar(19), t.modify_date, 120),
                       USER_NAME(COALESCE(t.principal_id, s.principal_id)),
                       (SELECT COUNT(*) FROM sys.objects o WHERE o.parent_object_id = t.object_id AND o.type IN ('PK', 'UQ', 'F', 'C', 'D')),
                       (SELECT COUNT(DISTINCT p.partition_number) FROM sys.partitions p WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)),
                       CONVERT(varchar(19), (SELECT MAX(STATS_DATE(st.object_id, st.stats_id)) FROM sys.stats st WHERE st.object_id = t.object_id), 120),
                       CAST(DATABASEPROPERTYEX(DB_NAME(), 'Collation') AS nvarchar(128)),
                       (SELECT TOP 1 ps.name + N' (' + pf.name + N')' FROM sys.indexes i
                          JOIN sys.partition_schemes ps ON ps.data_space_id = i.data_space_id
                          JOIN sys.partition_functions pf ON pf.function_id = ps.function_id
                        WHERE i.object_id = t.object_id AND i.index_id IN (0, 1))
                FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE t.object_id = OBJECT_ID(\(object))
                """)
            info.add(activity, [.init(label: L("Created"), value: .text(text(r[0]) ?? "—")),
                                .init(label: L("Last modified"), value: .text(text(r[1]) ?? "—")),
                                .init(label: L("Last analyzed"), value: .text(text(r[5]) ?? L("Never")))])
            info.add(structure, [.init(label: L("Constraints"), value: .count(int(r[3]) ?? 0))])
            let parts = int(r[4]) ?? 1
            info.add(structure, [.init(label: L("Partitioning"), value: .text(text(r[7]) ?? L("None")))])
            if parts > 1 { info.add(structure, [.init(label: L("Partitions"), value: .count(parts))]) }
            info.add(storage, [.init(label: L("Owner"), value: .text(text(r[2]) ?? "—")),
                               .init(label: L("Database collation"), value: .text(text(r[6]) ?? "—"))])
        }
    }

    // MARK: SQLite

    private static func sqlite(_ d: SQLDriver, _ t: TableRef, _ info: inout TableInfo) {
        let dl = d.dialect
        let name = dl.literal(t.name)
        let schema = (t.schema?.isEmpty == false ? t.schema! : "main")
        let master = dl.quoteIdent(schema) + ".sqlite_master"
        let size = TableInfo.sizeGroup, structure = TableInfo.structureGroup, storage = TableInfo.storageGroup
        // SQLite keeps no row count; ANALYZE leaves one in sqlite_stat1 (its first number).
        if let rs = try? d.query("SELECT stat FROM \(dl.quoteIdent(schema)).sqlite_stat1 WHERE tbl = \(name) LIMIT 1"),
           let stat = rs.rows.first.flatMap({ text($0.first) }), let n = Int64(stat.split(separator: " ").first ?? "") {
            info.rows = .count(n); info.rowsSource = L("From the last ANALYZE (sqlite_stat1)")
        }
        // Page by page with dbstat when SQLite was built with it; otherwise the database file as a whole.
        do {
            let table = try one(d, "SELECT COALESCE(SUM(pgsize), 0) FROM dbstat(\(dl.literal(schema))) WHERE name = \(name)")
            let index = try one(d, """
                SELECT COALESCE(SUM(pgsize), 0) FROM dbstat(\(dl.literal(schema)))
                WHERE name IN (SELECT name FROM \(master) WHERE type = 'index' AND tbl_name = \(name))
                """)
            let a = int(table[0]) ?? 0, b = int(index[0]) ?? 0
            info.add(size, [.init(label: L("Total size"), value: .bytes(a + b)), .init(label: L("Table data"), value: .bytes(a)),
                            .init(label: L("Index size"), value: .bytes(b))])
        } catch {
            info.add(size, [.init(label: L("Total size"), value: .unavailable(L("This SQLite has no dbstat table: sizes per table cannot be read.")))])
            if let r = try? one(d, "SELECT page_count * page_size, freelist_count * page_size FROM pragma_page_count(), pragma_page_size(), pragma_freelist_count()") {
                info.add(size, [.init(label: L("Database file (every table)"), value: int(r[0]).map { .bytes($0) } ?? .unavailable("")),
                                .init(label: L("Free space"), value: .bytes(int(r[1]) ?? 0))])
            }
        }
        guarded(&info, group: structure, labels: [L("Constraints")]) { info in
            let fk = try one(d, "SELECT COUNT(DISTINCT id) FROM pragma_foreign_key_list(\(name), \(dl.literal(schema)))")
            info.add(structure, [.init(label: L("Foreign keys"), value: .count(int(fk[0]) ?? 0))])
            let sql = try one(d, "SELECT sql FROM \(master) WHERE type = 'table' AND name = \(name)")
            let options = sqliteOptions(text(sql[0]) ?? "")
            info.add(storage, [.init(label: L("Options"), value: .text(options.isEmpty ? L("None") : options.joined(separator: ", ")))])
        }
    }

    /// WITHOUT ROWID and STRICT: the words after the closing parenthesis of a CREATE TABLE. Pure: tested.
    static func sqliteOptions(_ createSQL: String) -> [String] {
        guard let close = createSQL.lastIndex(of: ")") else { return [] }
        let tail = createSQL[createSQL.index(after: close)...].uppercased()
        var out: [String] = []
        if tail.range(of: #"WITHOUT\s+ROWID"#, options: .regularExpression) != nil { out.append("WITHOUT ROWID") }
        if tail.range(of: #"\bSTRICT\b"#, options: .regularExpression) != nil { out.append("STRICT") }
        return out
    }

    // MARK: BigQuery

    /// A table's `tables.get` resource (a free metadata call, no query job) as Info. Pure: tested on a fixture.
    static func bigQuery(_ j: [String: Any]) -> TableInfo {
        var info = TableInfo()
        func i64(_ v: Any?) -> Int64? { (v as? String).flatMap { Int64($0) } ?? (v as? NSNumber)?.int64Value }
        func ms(_ v: Any?) -> Date? { i64(v).map { Date(timeIntervalSince1970: Double($0) / 1000) } }
        let size = TableInfo.sizeGroup, structure = TableInfo.structureGroup, storage = TableInfo.storageGroup, activity = TableInfo.activityGroup
        info.rowsExact = true
        if let n = i64(j["numRows"]) {
            info.rows = .count(n)
            info.rowsSource = L("From the table's metadata (no query is run)")
        } else {
            info.rows = nil
            info.rowsSource = L("The metadata gives no row count for this kind of table.")
        }
        var sizes: [TableInfo.Fact] = []
        if let b = i64(j["numBytes"]) { sizes.append(.init(label: L("Logical size"), value: .bytes(b))) }
        if let b = i64(j["numLongTermBytes"]) { sizes.append(.init(label: L("Long-term storage"), value: .bytes(b))) }
        if let b = i64(j["numTotalPhysicalBytes"]) ?? i64(j["numPhysicalBytes"]) { sizes.append(.init(label: L("Physical size"), value: .bytes(b))) }
        if let sb = j["streamingBuffer"] as? [String: Any] {
            if let r = i64(sb["estimatedRows"]) { sizes.append(.init(label: L("Streaming buffer rows (estimated)"), value: .count(r))) }
            if let b = i64(sb["estimatedBytes"]) { sizes.append(.init(label: L("Streaming buffer (estimated)"), value: .bytes(b))) }
        }
        info.add(size, sizes)

        let fields = (j["schema"] as? [String: Any])?["fields"] as? [[String: Any]] ?? []
        let constraints = j["tableConstraints"] as? [String: Any]
        let pk = (constraints?["primaryKey"] as? [String: Any])?["columns"] as? [String] ?? []
        var st: [TableInfo.Fact] = [.init(label: L("Columns"), value: .count(Int64(fields.count))),
                                    .init(label: L("Primary key"), value: .text(pk.isEmpty ? L("None") : pk.joined(separator: ", ")))]
        if let fks = constraints?["foreignKeys"] as? [Any], !fks.isEmpty { st.append(.init(label: L("Foreign keys"), value: .count(Int64(fks.count)))) }
        if let tp = j["timePartitioning"] as? [String: Any] {
            let unit = (tp["type"] as? String) ?? "DAY"
            let field = (tp["field"] as? String) ?? "_PARTITIONTIME"
            var how = String(format: L("By time: %@ of %@"), unit, field)
            if let e = i64(tp["expirationMs"]) { how += " · " + String(format: L("partitions expire after %@"), durationText(e)) }
            st.append(.init(label: L("Partitioning"), value: .text(how)))
        } else if let rp = j["rangePartitioning"] as? [String: Any] {
            let r = rp["range"] as? [String: Any] ?? [:]
            let how = String(format: L("By range: %@ from %@ to %@, every %@"), (rp["field"] as? String) ?? "?",
                             "\(r["start"] ?? "?")", "\(r["end"] ?? "?")", "\(r["interval"] ?? "?")")
            st.append(.init(label: L("Partitioning"), value: .text(how)))
        } else {
            st.append(.init(label: L("Partitioning"), value: .text(L("None"))))
        }
        if let n = i64(j["numPartitions"]) { st.append(.init(label: L("Partitions"), value: .count(n))) }
        if (j["requirePartitionFilter"] as? Bool) == true { st.append(.init(label: L("Partition filter"), value: .text(L("Required")))) }
        let clustering = (j["clustering"] as? [String: Any])?["fields"] as? [String] ?? []
        st.append(.init(label: L("Clustering"), value: .text(clustering.isEmpty ? L("None") : clustering.joined(separator: ", "))))
        info.add(structure, st)

        var sto: [TableInfo.Fact] = []
        if let t = j["type"] as? String { sto.append(.init(label: L("Type"), value: .text(t))) }
        if let l = j["location"] as? String { sto.append(.init(label: L("Location"), value: .text(l))) }
        if let c = j["defaultCollation"] as? String, !c.isEmpty { sto.append(.init(label: L("Collation"), value: .text(c))) }
        if let labels = j["labels"] as? [String: String], !labels.isEmpty {
            sto.append(.init(label: L("Labels"), value: .text(labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))))
        }
        if let d = j["description"] as? String, !d.isEmpty { sto.append(.init(label: L("Description"), value: .text(d))) }
        info.add(storage, sto)

        var act: [TableInfo.Fact] = []
        if let d = ms(j["creationTime"]) { act.append(.init(label: L("Created"), value: .date(d))) }
        if let d = ms(j["lastModifiedTime"]) { act.append(.init(label: L("Last modified"), value: .date(d))) }
        act.append(.init(label: L("Expires"), value: ms(j["expirationTime"]).map { .date($0) } ?? .text(L("Never"))))
        info.add(activity, act)
        return info
    }

    /// 2 592 000 000 → "30 d". Pure.
    static func durationText(_ ms: Int64) -> String {
        let s = ms / 1000
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        if s < 86400 { return "\(s / 3600) h" }
        return "\(s / 86400) d"
    }
}

// MARK: - MongoDB

extension TableInfoReader {
    /// A collection's `$collStats` / `collStats` (see `MongoDriver.collStats`) and its `listCollections` type as Info.
    /// Pure: tested.
    static func mongo(stats: BSONDocument?, statsError: String?, type: String?) -> TableInfo {
        var info = TableInfo()
        info.rowsLabel = L("Documents")
        let size = TableInfo.sizeGroup, structure = TableInfo.structureGroup, storage = TableInfo.storageGroup
        guard let s = stats else {
            let why = statsError ?? L("The server gave no statistics.")
            info.rows = .unavailable(why)
            info.add(size, [.init(label: L("Data size"), value: .unavailable(why))])
            if let type { info.add(storage, [.init(label: L("Type"), value: .text(type))]) }
            return info
        }
        func n(_ k: String) -> Int64? { s[k]?.intValue.map(Int64.init) }
        if let c = n("count") {
            info.rows = .count(c)
            info.rowsSource = L("From the collection's statistics (kept by the storage engine; can drift after an unclean shutdown)")
        }
        var sz: [TableInfo.Fact] = []
        if let t = n("totalSize") { sz.append(.init(label: L("Total size"), value: .bytes(t))) }
        if let v = n("size") { sz.append(.init(label: L("Data size"), value: .bytes(v))) }
        if let v = n("storageSize") { sz.append(.init(label: L("Storage size"), value: .bytes(v))) }
        if let v = n("freeStorageSize") { sz.append(.init(label: L("Free space"), value: .bytes(v))) }
        if let v = n("totalIndexSize") { sz.append(.init(label: L("Index size"), value: .bytes(v))) }
        if let v = n("avgObjSize") { sz.append(.init(label: L("Average document"), value: .bytes(v))) }
        info.add(size, sz)
        var st: [TableInfo.Fact] = []
        if let v = n("nindexes") { st.append(.init(label: L("Indexes"), value: .count(v))) }
        if case .document(let ix)? = s["indexSizes"] {
            for e in ix.elements { if let b = e.value.intValue { st.append(.init(label: e.key, value: .bytes(Int64(b)))) } }
        }
        info.add(structure, st)
        var sto: [TableInfo.Fact] = []
        if let type { sto.append(.init(label: L("Type"), value: .text(type))) }
        let capped: Bool = { if case .bool(let b)? = s["capped"] { return b }; return false }()
        sto.append(.init(label: L("Capped"), value: .text(capped ? L("Yes") : L("No"))))
        if capped {
            if let m = n("maxSize") { sto.append(.init(label: L("Maximum size"), value: .bytes(m))) }
            if let m = n("max"), m > 0 { sto.append(.init(label: L("Maximum documents"), value: .count(m))) }
        }
        info.add(storage, sto)
        return info
    }
}

// MARK: - Redis

/// One key's facts, read in one pipeline of read-only commands (TYPE, PTTL, MEMORY USAGE, OBJECT ENCODING, OBJECT
/// IDLETIME and the length command of its type).
struct RedisKeyFacts: Equatable, Sendable {
    var key: String
    var type: String
    var length: Int64?
    var lengthError: String?
    var memory: Int64?
    var memoryError: String?
    var ttlMs: Int64
    var encoding: String?
    var idleSeconds: Int64?

    /// The command that gives a key's length for its type (nil: none, e.g. a missing key). Pure.
    static func lengthCommand(type: String, key: String) -> [String]? {
        switch type {
        case "string": return ["STRLEN", key]
        case "list": return ["LLEN", key]
        case "hash": return ["HLEN", key]
        case "set": return ["SCARD", key]
        case "zset": return ["ZCARD", key]
        case "stream": return ["XLEN", key]
        case "ReJSON-RL": return ["JSON.DEBUG", "MEMORY", key]   // no length for JSON: its own size
        default: return nil
        }
    }

    /// What the length counts, for the panel's top number. Pure.
    static func lengthLabel(type: String) -> String {
        switch type {
        case "string": return L("Length (bytes)")
        case "list", "zset", "set": return L("Elements")
        case "hash": return L("Fields")
        case "stream": return L("Entries")
        default: return L("Length")
        }
    }
}

extension TableInfoReader {
    static func redis(_ f: RedisKeyFacts) -> TableInfo {
        var info = TableInfo()
        info.rowsLabel = RedisKeyFacts.lengthLabel(type: f.type)
        info.rowsExact = true
        if f.type == "ReJSON-RL" {
            info.rows = nil
        } else if let l = f.length {
            info.rows = .count(l)
            info.rowsSource = L("Exact (the server keeps it)")
        } else {
            info.rows = .unavailable(f.lengthError ?? L("The server gave no length."))
        }
        info.add(TableInfo.sizeGroup, [.init(label: L("Memory"), value: f.memory.map { .bytes($0) } ?? .unavailable(f.memoryError ?? L("MEMORY USAGE gave nothing.")))])
        var st: [TableInfo.Fact] = [.init(label: L("Type"), value: .text(f.type))]
        if let e = f.encoding { st.append(.init(label: L("Encoding"), value: .text(e))) }
        st.append(.init(label: L("Expires"), value: f.ttlMs >= 0 ? .duration(f.ttlMs) : .text(L("Never"))))
        if let i = f.idleSeconds { st.append(.init(label: L("Idle"), value: .duration(i * 1000))) }
        info.add(TableInfo.storageGroup, st)
        return info
    }

    /// A queue's own keys (wait, active, completed… — not its job hashes, which are one key per job) as Info.
    static func redisQueue(_ keys: [RedisKeyFacts]) -> TableInfo {
        var info = TableInfo()
        info.rowsLabel = L("Keys")
        info.rowsExact = true
        info.rows = .count(Int64(keys.count))
        info.rowsSource = L("The queue's lists and sets (each job's own hash is not included)")
        let memory = keys.compactMap(\.memory).reduce(0, +)
        info.add(TableInfo.sizeGroup, [.init(label: L("Memory of these keys"), value: .bytes(memory))])
        for k in keys {
            let len = k.length.map { TableInfo.Value.count($0) } ?? .unavailable(k.lengthError ?? "")
            info.add(L("Keys"), [.init(label: k.key, value: len)])
        }
        return info
    }
}

extension RedisDriver {
    /// One key's facts (see `RedisKeyFacts`): read-only commands in one pipeline; an error reply costs only its fact
    /// (MEMORY USAGE and OBJECT are often not allowed on managed servers).
    func keyFacts(_ key: String) throws -> RedisKeyFacts {
        let head = try pipeline([["TYPE", key], ["PTTL", key], ["MEMORY", "USAGE", key], ["OBJECT", "ENCODING", key], ["OBJECT", "IDLETIME", key]])
        let type = head[0].string ?? "none"
        var f = RedisKeyFacts(key: key, type: type, ttlMs: head[1].int ?? -2)
        if head[2].isError { f.memoryError = head[2].string } else { f.memory = head[2].int }
        if !head[3].isError { f.encoding = head[3].string }
        if !head[4].isError { f.idleSeconds = head[4].int }
        if let cmd = RedisKeyFacts.lengthCommand(type: type, key: key), type != "ReJSON-RL" {
            let r = try command(cmd)
            if r.isError { f.lengthError = r.string } else { f.length = r.int }
        }
        return f
    }
}
