import Foundation

/// The built-in MySQL and MariaDB backup: `SHOW CREATE TABLE / VIEW / TRIGGER / FUNCTION / PROCEDURE` (and MariaDB's
/// `SHOW CREATE SEQUENCE`), the rows as INSERT statements, all read inside `START TRANSACTION WITH CONSISTENT SNAPSHOT`
/// (consistent for InnoDB tables; MyISAM and other engines without transactions are read as they are at that moment).
/// Runs on the session queue with a session of its own; rows are streamed, never held whole.
///
/// The file restores with FOREIGN_KEY_CHECKS off, so the table order does not matter (tables still come after those
/// they reference). DEFINER clauses are left out: views, routines and triggers belong to the account that restores.
/// Not carried: events, accounts and privileges, the history rows of MariaDB system-versioned tables.
struct MySQLDump {
    let driver: MySQLDriver
    let sink: BackupSink
    let counters: BackupCounters
    let source: [String: String]
    var readBatch = 1000

    private var d: SQLDialect { .mysql }
    private func id(_ s: String) -> String { d.quoteIdent(s) }
    private func rows(_ sql: String) throws -> [[Cell]] { try driver.query(sql).rows }

    /// The column of a SHOW CREATE result whose name starts with `prefix`.
    private func show(_ sql: String, _ prefix: String) throws -> (text: String?, row: [String: String]) {
        let rs = try driver.query(sql)
        guard let row = rs.rows.first else { return (nil, [:]) }
        var named: [String: String] = [:]
        for (i, c) in rs.columns.enumerated() where i < row.count { if let v = row[i] { named[c.name] = v } }
        let col = rs.columns.firstIndex { $0.name.hasPrefix(prefix) }
        return (col.flatMap { row[$0] }, named)
    }

    /// `CREATE DEFINER=`u`@`h` …` → `CREATE …`.
    static func withoutDefiner(_ s: String) -> String {
        guard let r = s.range(of: #"DEFINER\s*=\s*(`(?:[^`]|``)*`|'(?:[^']|'')*'|[^\s@]+)@(`(?:[^`]|``)*`|'(?:[^']|'')*'|[^\s]+)\s+"#,
                              options: .regularExpression) else { return s }
        return s.replacingCharacters(in: r, with: "")
    }

    /// A view's text names its own database (`` `shop`.`orders` ``); the file must restore into any database.
    static func withoutDatabase(_ s: String, database: String) -> String {
        s.replacingOccurrences(of: SQLDialect.mysql.quoteIdent(database) + ".", with: "")
    }

    func run() throws -> DumpReport {
        var report = DumpReport()
        let db = driver.currentDatabase
        guard !db.isEmpty else { throw DBError(L("Choose a database to back up.")) }
        counters.update { $0.phase = L("Reading the schema…") }
        _ = try driver.execute("SET SESSION time_zone = '+00:00'")
        _ = try driver.execute("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        _ = try driver.execute("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY")
        driver.tap.holdConnection = true
        defer {
            _ = try? driver.execute("ROLLBACK")
            driver.tap.holdConnection = false
        }
        let mariadb = driver.isMariaDB
        let list = try rows("""
            SELECT TABLE_NAME, TABLE_TYPE, COALESCE(TABLE_ROWS, 0), COALESCE(ENGINE, '') FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME
            """)
        let tableNames = list.filter { $0[1] == "BASE TABLE" || $0[1] == "SYSTEM VERSIONED" }.compactMap { $0[0] }
        let viewNames = list.filter { $0[1] == "VIEW" }.compactMap { $0[0] }
        let sequenceNames = list.filter { $0[1] == "SEQUENCE" }.compactMap { $0[0] }
        let estimates = Dictionary(list.map { ($0[0] ?? "", Int64($0[2] ?? "0") ?? 0) }, uniquingKeysWith: { a, _ in a })
        var columns: [String: [(name: String, kind: LiteralKind)]] = [:]
        for r in try rows("""
            SELECT TABLE_NAME, COLUMN_NAME, DATA_TYPE, EXTRA FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME, ORDINAL_POSITION
            """) {
            let extra = (r[3] ?? "").uppercased()
            // Generated columns are computed again by the server; MySQL marks expression defaults DEFAULT_GENERATED.
            if extra.contains("VIRTUAL GENERATED") || extra.contains("STORED GENERATED") || extra.contains("PERSISTENT GENERATED") { continue }
            columns[r[0] ?? "", default: []].append((r[1] ?? "", Self.kind(r[2] ?? "")))
        }
        var refs: [String: Set<String>] = [:]
        for r in try rows("""
            SELECT DISTINCT TABLE_NAME, REFERENCED_TABLE_NAME FROM information_schema.KEY_COLUMN_USAGE
            WHERE TABLE_SCHEMA = DATABASE() AND REFERENCED_TABLE_SCHEMA = DATABASE() AND REFERENCED_TABLE_NAME IS NOT NULL
            """) {
            if let a = r[0], let b = r[1], a != b { refs[a, default: []].insert(b) }
        }
        let ordered = DependencyOrder.sort(tableNames, dependsOn: refs)
        let routines = try rows("""
            SELECT ROUTINE_NAME, ROUTINE_TYPE FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE()
              AND ROUTINE_TYPE IN ('FUNCTION', 'PROCEDURE') ORDER BY ROUTINE_TYPE, ROUTINE_NAME
            """)
        let triggers = try rows("""
            SELECT TRIGGER_NAME FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = DATABASE() ORDER BY EVENT_OBJECT_TABLE, ACTION_ORDER, TRIGGER_NAME
            """).compactMap { $0[0] }
        let eventCell = try rows("SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = DATABASE()").first?.first ?? nil
        let events = Int(eventCell ?? "0") ?? 0
        if events > 0 { report.notCarried.append("\(events) \(L("events"))") }
        let versioned = list.filter { $0[1] == "SYSTEM VERSIONED" }.count
        if versioned > 0 { report.notCarried.append("\(versioned) \(L("system-versioned tables: their history rows"))") }
        let nonTransactional = list.filter { $0[1] == "BASE TABLE" && !["InnoDB", ""].contains($0[3] ?? "") }.compactMap { $0[0] }

        // Definitions, read before anything is written so a refusal leaves no file behind.
        var creates: [String: String] = [:]
        for t in ordered {
            guard let text = try show("SHOW CREATE TABLE \(id(t))", "Create Table").text else { throw DBError("SHOW CREATE TABLE \(t): no answer") }
            creates[t] = text
        }
        var seqCreates: [(String, String, String?)] = []
        for s in sequenceNames {
            let text = try show("SHOW CREATE SEQUENCE \(id(s))", "Create").text ?? ""
            let next = try rows("SELECT next_not_cached_value FROM \(id(s))").first?.first ?? nil
            seqCreates.append((s, text, next))
        }
        var viewCreates: [String: String] = [:]
        for v in viewNames {
            guard let text = try show("SHOW CREATE VIEW \(id(v))", "Create View").text else { throw DBError("SHOW CREATE VIEW \(v): no answer") }
            viewCreates[v] = Self.withoutDatabase(Self.withoutDefiner(text), database: db)
        }
        var viewDeps: [String: Set<String>] = [:]
        for (v, text) in viewCreates {
            for other in viewNames where other != v && text.contains(id(other)) { viewDeps[v, default: []].insert(other) }
        }
        let viewOrder = DependencyOrder.sort(viewNames, dependsOn: viewDeps)
        var routineCreates: [(name: String, type: String, mode: String, text: String)] = []
        for r in routines {
            let name = r[0] ?? "", type = r[1] ?? "FUNCTION"
            let got = try show("SHOW CREATE \(type) \(id(name))", "Create ")
            guard let text = got.text else {
                throw DBError(String(format: L("The server did not return the definition of %@: this account may see it only as its definer or with the SHOW_ROUTINE privilege."), name))
            }
            routineCreates.append((name, type, got.row["sql_mode"] ?? "", Self.withoutDefiner(text)))
        }
        var triggerCreates: [(name: String, mode: String, text: String)] = []
        for t in triggers {
            let got = try show("SHOW CREATE TRIGGER \(id(t))", "SQL Original Statement")
            guard let text = got.text else { continue }
            triggerCreates.append((t, got.row["sql_mode"] ?? "", Self.withoutDefiner(text)))
        }

        var objects = DumpObjects()
        objects.tables = ordered
        objects.views = viewOrder
        objects.functions = routineCreates.map(\.name)
        objects.sequences = sequenceNames
        report.objects = objects

        var head = SQLDumpHeader.firstLine(dialect: "mysql")
        head += "-- niu:source " + SQLDumpHeader.json(source.merging(["server": (mariadb ? "MariaDB " : "MySQL ") + driver.serverVersion]) { a, _ in a }) + "\n"
        head += "-- niu:objects " + SQLDumpHeader.json(objects.json) + "\n"
        head += "--\n-- Written by Niu's built-in backup, not mysqldump. Restore it with Niu (Restore…) or the mysql client.\n"
        for line in report.notCarried { head += "-- Not carried: \(line)\n" }
        if !nonTransactional.isEmpty { head += "-- Read without a snapshot (no transactions in their engine): \(nonTransactional.joined(separator: ", "))\n" }
        head += """

            SET NAMES utf8mb4;
            SET TIME_ZONE = '+00:00';
            SET FOREIGN_KEY_CHECKS = 0;
            SET UNIQUE_CHECKS = 0;
            SET SQL_MODE = 'NO_AUTO_VALUE_ON_ZERO';

            -- niu:\(SQLDumpHeader.dropsBegin)

            """
        for v in viewOrder.reversed() { head += "DROP VIEW IF EXISTS \(id(v));\n" }
        for t in ordered.reversed() { head += "DROP TABLE IF EXISTS \(id(t));\n" }
        for s in sequenceNames { head += "DROP SEQUENCE IF EXISTS \(id(s));\n" }
        for r in routineCreates { head += "DROP \(r.type) IF EXISTS \(id(r.name));\n" }
        head += "-- niu:\(SQLDumpHeader.dropsEnd)\n\n"
        try sink.write(head)

        var ddl = ""
        for t in ordered { ddl += "\n" + (creates[t] ?? "") + ";\n" }
        for s in seqCreates { ddl += "\n" + s.1 + ";\n"; report.sequences += 1 }
        try sink.write(ddl)

        let estimate = ordered.reduce(Int64(0)) { $0 + (estimates[$1] ?? 0) }
        counters.update { $0.phase = L("Writing the rows…"); $0.itemsTotal = ordered.count; $0.rowsEstimate = estimate }
        for t in ordered {
            try counters.check()
            counters.update { $0.item = t }
            report.rows += try dumpRows(t, columns: columns[t] ?? [])
            report.tables += 1
            counters.update { $0.itemsDone += 1 }
        }

        counters.update { $0.phase = L("Writing keys, indexes, views and triggers…") }
        var post = ""
        if !seqCreates.isEmpty {
            post += "\n-- Sequence values\n"
            for s in seqCreates { if let v = s.2 { post += "SELECT SETVAL(\(id(s.0)), \(v), 0);\n" } }
        }
        if !routineCreates.isEmpty {
            post += "\n-- Functions and procedures\nDELIMITER ;;\n"
            for r in routineCreates {
                post += "SET SESSION SQL_MODE = \(DumpLiteral.mysqlQuote(r.mode));;\n\(r.text);;\n"
                report.functions += 1
            }
            post += "SET SESSION SQL_MODE = 'NO_AUTO_VALUE_ON_ZERO';;\nDELIMITER ;\n"
        }
        if !viewOrder.isEmpty {
            post += "\n-- Views\n"
            for v in viewOrder { post += (viewCreates[v] ?? "") + ";\n"; report.views += 1 }
        }
        if !triggerCreates.isEmpty {
            post += "\n-- Triggers\nDELIMITER ;;\n"
            for t in triggerCreates {
                post += "SET SESSION SQL_MODE = \(DumpLiteral.mysqlQuote(t.mode));;\n\(t.text);;\n"
                report.triggers += 1
            }
            post += "SET SESSION SQL_MODE = 'NO_AUTO_VALUE_ON_ZERO';;\nDELIMITER ;\n"
        }
        post += "\nSET FOREIGN_KEY_CHECKS = 1;\nSET UNIQUE_CHECKS = 1;\n"
        try sink.write(post)
        counters.update { $0.item = "" }
        return report
    }

    static func kind(_ dataType: String) -> LiteralKind {
        switch dataType.lowercased() {
        case "tinyint", "smallint", "mediumint", "int", "integer", "bigint", "decimal", "numeric", "float", "double", "real":
            return .number
        case "binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob", "bit",
             "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon", "geometrycollection", "geomcollection":
            return .binaryHex
        default:
            return .text
        }
    }

    private func dumpRows(_ table: String, columns cols: [(name: String, kind: LiteralKind)]) throws -> Int64 {
        guard !cols.isEmpty else { return 0 }
        let name = id(table)
        try sink.write("\n-- Data of \(name)\n")
        var batcher = InsertBatcher(head: "INSERT INTO \(name) (\(cols.map { id($0.name) }.joined(separator: ", "))) VALUES")
        let kinds = cols.map(\.kind)
        let sink = self.sink, counters = self.counters
        var n: Int64 = 0
        _ = try driver.stream("SELECT \(cols.map { id($0.name) }.joined(separator: ", ")) FROM \(name)", batch: readBatch) { batch in
            try counters.check()
            var text = ""
            for row in batch {
                var values: [String] = []
                values.reserveCapacity(row.count)
                for (i, v) in row.enumerated() { values.append(DumpLiteral.mysql(v, kinds[i])) }
                if let s = batcher.add(values) { text += s }
            }
            try sink.write(text)
            n += Int64(batch.count)
            counters.update { $0.rows += Int64(batch.count); $0.bytes = sink.fileBytes }
        }
        if let s = batcher.flush() { try sink.write(s) }
        return n
    }
}
