import Foundation
import CryptoKit

/// Live checks of filters, Export… and Import… against the test servers (PostgreSQL, MySQL, MariaDB), in their `shop`
/// database. A `niu_test_awkward` table of 50 000 rows (quotes, backslashes, CR/LF, tabs, delimiters, the text
/// NULL, empty strings and NULLs, unicode and emoji, padded text, decimals, floats, booleans, dates, timestamps, JSON
/// and bytes) is exported to CSV and imported by INSERT into an empty `niu_test_copy`, and both are hashed cell by
/// cell. Filters are compared with hand-written SQL; UPDATE and UPSERT must change exactly the expected rows; a failing
/// row must roll the whole import back; an export cancelled half way must leave no file. Both tables are dropped at the
/// start and at the end, also when a check fails.
///
/// Gated like the other live suites: `NIU_MCP_TEST=1` with `NIU_MCP_PG_URL`, `_MYSQL_URL`, `_MARIADB_URL`.
enum SelfTestTableLive {
    static let source = "niu_test_awkward"
    static let copy = "niu_test_copy"
    static let rows = 50_000

    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_MCP_TEST"] == "1" else { return }
        if let u = env["NIU_MCP_PG_URL"], let c = SelfTestBackupLive.config(.postgres, u) { engine(c, tag: "table pg", root: root, check) }
        if let u = env["NIU_MCP_MYSQL_URL"], let c = SelfTestBackupLive.config(.mysql, u) { engine(c, tag: "table mysql", root: root, check) }
        if let u = env["NIU_MCP_MARIADB_URL"], let c = SelfTestBackupLive.config(.mariadb, u) { engine(c, tag: "table mariadb", root: root, check) }
    }

    static func ddl(_ kind: DBKind, _ name: String) -> String {
        if kind == .postgres {
            return """
                CREATE TABLE \(name) (id integer PRIMARY KEY, name text NOT NULL, note text, price numeric(12,3), ratio double precision,
                  flag boolean, born date, seen timestamp, data jsonb, raw bytea)
                """
        }
        return """
            CREATE TABLE \(name) (id int PRIMARY KEY, name varchar(200) NOT NULL, note text, price decimal(12,3), ratio double,
              flag tinyint(1), born date, seen datetime, data json, raw varbinary(64)) DEFAULT CHARSET=utf8mb4
            """
    }

    /// Row `i` as literals of `d`.
    static func values(_ i: Int, _ d: SQLDialect) -> [String] {
        let names = ["plain \(i)", "O'Hara \"\(i)\"", "back\\slash \(i)", "line\n\(i)", "crlf\r\n\(i)", "tab\t\(i);semi,comma",
                     "Zoë 😀 \(i)", "NULL", "", "  pad \(i)  ", "under_score%pct \(i)"]
        let name = names[i % names.count]
        let note: String? = i % 7 == 0 ? nil : i % 7 == 1 ? "" : "nota \(i) · àèé"
        let price: String? = i % 11 == 0 ? nil : String(format: "%d.%03d", i % 100_000, i % 1000)
        let ratio: String? = i % 13 == 0 ? nil : String(Double(i) / 8)
        let flag: String? = i % 3 == 0 ? nil : (i % 2 == 0 ? (d == .postgres ? "TRUE" : "1") : (d == .postgres ? "FALSE" : "0"))
        let born = String(format: "%04d-%02d-%02d", 1990 + i % 30, 1 + i % 12, 1 + i % 28)
        let seen = born + String(format: " %02d:%02d:%02d", i % 24, i % 60, (i * 7) % 60)
        let data: String? = i % 5 == 0 ? nil : "{\"i\": \(i), \"s\": \"q\\\"uote \(i)\", \"a\": [1, 2]}"
        var bytes = withUnsafeBytes(of: UInt32(i).bigEndian, Array.init)
        bytes += [0x00, 0xFF]
        let raw: String? = i % 4 == 0 ? nil : i % 4 == 1 ? SQLValue.binaryLiteral(hex: "", dialect: d)
            : SQLValue.binaryLiteral(hex: bytes.map { String(format: "%02X", $0) }.joined(), dialect: d)
        func lit(_ s: String?) -> String { s.map { d.literal($0) } ?? "NULL" }
        return [String(i), lit(name), lit(note), price ?? "NULL", ratio ?? "NULL", flag ?? "NULL", lit(born), lit(seen), lit(data), raw ?? "NULL"]
    }

    @MainActor
    static func engine(_ c: ConnectionConfig, tag: String, root: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        guard let s: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(c, database: c.database) }) ?? nil, let d = s.sql else {
            check(false, "\(tag): connected"); return
        }
        let dl = d.dialect
        func q(_ n: String) -> String { dl.quoteIdent(n) }
        @discardableResult func exec(_ sql: String) -> String? {
            let r: String?? = SelfTestBackup.wait(120) {
                do { _ = try await s.perform { d.tap.muted = true; defer { d.tap.muted = false }; return try d.send(sql) }; return nil } catch { return error.localizedDescription }
            }
            return r ?? "timed out"
        }
        func scalar(_ sql: String) -> String? {
            let r: String?? = SelfTestBackup.wait(60) { (try? await s.perform { try d.query(sql) })?.rows.first?.first ?? nil }
            return r ?? nil
        }
        func cleanUp() {
            exec("DROP TABLE IF EXISTS \(q(source))")
            exec("DROP TABLE IF EXISTS \(q(copy))")
        }
        cleanUp()
        defer { cleanUp(); s.close() }

        // The source: 50 000 awkward rows; the copy: empty, same columns.
        var failed = exec(ddl(c.kind, q(source))) ?? exec(ddl(c.kind, q(copy)))
        var batcher = InsertBatcher(head: "INSERT INTO \(q(source)) VALUES", maxRows: 1000)
        var statements: [String] = []
        for i in 1...rows { if let st = batcher.add(values(i, dl)) { statements.append(st) } }
        if let st = batcher.flush() { statements.append(st) }
        for st in statements where failed == nil { failed = exec(st) }
        check(failed == nil && scalar("SELECT COUNT(*) FROM \(q(source))") == String(rows), "\(tag): 50 000 awkward rows made (\(failed ?? "ok"))")
        guard failed == nil else { return }

        // Custom page: 1 row from offset 3 is exactly that SELECT, and the server returns the 4th row by key.
        let pageSQL = dl.selectPage(TableRef(name: source), where: nil, orderBy: q("id"), limit: 1, offset: 3)
        check(pageSQL.hasSuffix(" LIMIT 1 OFFSET 3") && scalar(pageSQL) == "4",
              "\(tag): a page of 1 row at offset 3 asks LIMIT 1 OFFSET 3 and gets the 4th row (\(scalar(pageSQL) ?? "nil"))")

        func digest(_ table: String, where w: String = "") -> String {
            let sql = "SELECT * FROM \(q(table))\(w.isEmpty ? "" : " WHERE " + w) ORDER BY \(q("id"))"
            let r: String?? = SelfTestBackup.wait(120) {
                try? await s.perform { () -> String in
                    var h = SHA256()
                    var n = 0
                    _ = try d.stream(sql, batch: 5000) { batch in
                        for row in batch {
                            for cell in row { h.update(data: Data((cell.map { "S" + $0 } ?? "\u{0}N").utf8)); h.update(data: Data([1])) }
                            h.update(data: Data([10]))
                            n += 1
                        }
                    }
                    return "\(n):" + h.finalize().map { String(format: "%02x", $0) }.joined()
                }
            }
            return (r ?? nil) ?? "failed"
        }
        let columns: [ColumnDef] = (SelfTestBackup.wait(30) { try? await s.perform { try d.columns(of: TableRef(name: copy)) } } ?? nil) ?? []
        let filterCols = columns.map { FilterColumn(name: $0.name, type: $0.type) }

        // Filters: the WHERE built from the bar's rows counts what hand-written SQL counts.
        func count(_ rules: [FilterRule], _ combine: FilterCombine = .and) -> String? {
            guard let w = try? FilterSQL.build(rules, combine: combine, columns: filterCols, dialect: dl) else { return "build failed" }
            return scalar(dl.count(TableRef(name: source), where: w))
        }
        func hand(_ w: String) -> String? { scalar("SELECT COUNT(*) FROM \(q(source)) WHERE \(w)") }
        let pos = dl == .postgres ? "strpos(name, 'e_s') > 0" : "LOCATE('e_s', name) > 0"
        let cases: [(String, String?, String?)] = [
            ("contains O'Hara", count([FilterRule(target: .column("name"), op: .contains, value: "o'hara")]),
             hand(dl == .postgres ? "name ILIKE '%o''hara%'" : "name LIKE '%o''hara%'")),
            ("contains e_s (wildcard escaped)", count([FilterRule(target: .column("name"), op: .contains, value: "e_s")]), hand(pos)),
            ("price between", count([FilterRule(target: .column("price"), op: .between, value: "10", value2: "20.5")]), hand("price BETWEEN 10 AND 20.5")),
            ("id in", count([FilterRule(target: .column("id"), op: .inList, value: "1, 2, 3, 99999")]), hand("id IN (1, 2, 3, 99999)")),
            ("note null OR flag true", count([FilterRule(target: .column("note"), op: .isNull),
                                              FilterRule(target: .column("flag"), op: .equal, value: dl == .postgres ? "true" : "1")], .or),
             hand("note IS NULL OR flag = \(dl == .postgres ? "TRUE" : "1")")),
            ("born and seen", count([FilterRule(target: .column("born"), op: .greaterEq, value: "2010-01-01"),
                                     FilterRule(target: .column("seen"), op: .less, value: "2015-06-01 12:00:00")]),
             hand("born >= '2010-01-01' AND seen < '2015-06-01 12:00:00'")),
            ("not contains excludes NULL", count([FilterRule(target: .column("note"), op: .notContains, value: "1")]), hand("note NOT LIKE '%1%'")),
            ("name is empty", count([FilterRule(target: .column("name"), op: .empty)]), hand("name IS NULL OR name = ''")),
            ("raw SQL", count([FilterRule(target: .raw, value: "id % 1000 = 7")]), hand("id % 1000 = 7")),
            ("text NULL", count([FilterRule(target: .column("name"), op: .equal, value: "NULL")]), hand("name = 'NULL'")),
        ]
        let wrong = cases.filter { $0.1 == nil || $0.1 != $0.2 }
        check(wrong.isEmpty, "\(tag): filters count what hand-written SQL counts" + (wrong.isEmpty ? "" : " — " + wrong.map { "\($0.0): \($0.1 ?? "nil") vs \($0.2 ?? "nil")" }.joined(separator: "; ")))
        if let w = try? FilterSQL.build([FilterRule(target: .column("name"), op: .contains, value: "pad")], combine: .and, columns: filterCols, dialect: dl) {
            let page = dl.selectPage(TableRef(name: source), where: w, orderBy: TableTabModel.orderClause(dl, sort: nil, primaryKey: ["id"], keyAscending: false),
                                     limit: 5, offset: 3)
            let ids: [String]? = SelfTestBackup.wait(30) { (try? await s.perform { try d.query(page) })?.rows.compactMap { $0.first ?? nil } } ?? nil
            let handSQL = "SELECT id FROM \(q(source)) WHERE name LIKE '%pad%' ORDER BY id DESC LIMIT 5 OFFSET 3"
            let handIDs: [String]? = SelfTestBackup.wait(30) {
                (try? await s.perform { try d.query(handSQL) })?.rows.compactMap { $0.first ?? nil }
            } ?? nil
            check(ids != nil && ids == handIDs, "\(tag): the filter composes with the key order and paging (\(ids ?? []))")
        }

        // Export the whole table to CSV, import it by INSERT into the empty copy, compare every cell.
        let csv = root.appendingPathComponent("\(tag.replacingOccurrences(of: " ", with: "-")).csv")
        let exportCols = columns.enumerated().map { ExportColumn(name: $0.element.name, typeName: $0.element.type, index: $0.offset) }
        let req = TableExportRequest(config: c, database: c.database,
                                     sql: ExportQuery.table(TableRef(name: source), columns: columns.map(\.name), where: nil, orderBy: q("id") + " ASC", dialect: dl),
                                     countSQL: nil, rows: nil, columns: exportCols, options: ExportOptions(), dialect: dl, target: csv, useWindowSession: false)
        let started = Date()
        let ex = SelfTestBackup.wait(300) { await TableExportJob.run(req, window: s, counters: BackupCounters()) }
        let exportSeconds = Date().timeIntervalSince(started)
        check(ex?.rows == Int64(rows) && ex?.error == nil && fm.fileExists(atPath: csv.path),
              "\(tag): exported 50 000 rows to CSV in \(String(format: "%.1f", exportSeconds)) s (\(ex.map { "\($0)" } ?? "timed out"))")
        let settings = CSVSniffer.sniff(CSVImportFile.sample(csv), fileExtension: "csv", columns: columns.map(\.name))
        func plan(_ url: URL, mode: ImportMode = .insert, keys: [String] = [], only: [String]? = nil, one: Bool = true) -> ImportPlan {
            let names = only ?? columns.map(\.name)
            let targets = names.enumerated().map { i, n in
                ImportTarget(csvIndex: i, name: n, typeName: columns.first { $0.name == n }?.type ?? "", emptyIsNull: true)
            }
            return ImportPlan(url: url, settings: only == nil ? settings : CSVImportSettings(), targets: targets, mode: mode, keys: keys,
                              dialect: dl, kind: c.kind, table: TableRef(name: copy), oneTransaction: one, commitEvery: 500)
        }
        func run(_ p: ImportPlan, dry: Bool = false) -> ImportReport? {
            SelfTestBackup.wait(600) { await TableImportModel.execute(p, dry: dry, config: c, window: s, counters: BackupCounters()) }
        }
        let t0 = Date()
        let imp = run(plan(csv))
        let importSeconds = Date().timeIntervalSince(t0)
        let a = digest(source), b = digest(copy)
        check(imp?.inserted == rows && imp?.error == nil && a.hasPrefix("\(rows):") && a == b,
              "\(tag): CSV import by INSERT gives identical checksums in \(String(format: "%.1f", importSeconds)) s (\(imp?.error ?? "\(imp?.inserted ?? -1) rows"); \(a.prefix(14)) vs \(b.prefix(14)))")

        // UPDATE: 100 rows by key, one key the table has not; nothing else changes.
        let upd = root.appendingPathComponent("\(tag)-update.csv".replacingOccurrences(of: " ", with: "-"))
        try? ("id,name\n" + (1...100).map { "\($0),updated \($0)" }.joined(separator: "\n") + "\n999999,nobody\n").write(to: upd, atomically: true, encoding: .utf8)
        let u = run(plan(upd, mode: .update, keys: ["id"], only: ["id", "name"]))
        check(u?.updated == 100 && u?.notFound == 1 && u?.issues.first?.line == 102
              && scalar("SELECT COUNT(*) FROM \(q(copy)) WHERE name LIKE 'updated %'") == "100"
              && digest(copy, where: "id > 100") == digest(source, where: "id > 100") && scalar("SELECT COUNT(*) FROM \(q(copy))") == String(rows),
              "\(tag): UPDATE changes exactly the 100 rows and lists the unknown key (\(u.map { "\($0.updated)/\($0.notFound) \($0.error ?? "")" } ?? "timed out"))")

        // UPSERT: 50 rows changed, 50 added.
        let ups = root.appendingPathComponent("\(tag)-upsert.csv".replacingOccurrences(of: " ", with: "-"))
        try? ("id,name\n" + (101...150).map { "\($0),upserted \($0)" }.joined(separator: "\n") + "\n" + (60_001...60_050).map { "\($0),new \($0)" }.joined(separator: "\n") + "\n")
            .write(to: ups, atomically: true, encoding: .utf8)
        let upPlan = plan(ups, mode: .upsert, keys: ["id"], only: ["id", "name"])
        let dry = run(upPlan, dry: true)
        let up = run(upPlan)
        check(dry?.updated == 50 && dry?.inserted == 50 && up?.updated == 50 && up?.inserted == 50 && up?.error == nil
              && scalar("SELECT COUNT(*) FROM \(q(copy))") == String(rows + 50)
              && scalar("SELECT COUNT(*) FROM \(q(copy)) WHERE name LIKE 'upserted %' AND id BETWEEN 101 AND 150") == "50"
              && digest(copy, where: "id > 150 AND id <= \(rows)") == digest(source, where: "id > 150"),
              "\(tag): UPSERT changes 50 rows and adds 50, nothing else (\(up.map { "\($0.inserted)/\($0.updated) \($0.error ?? "")" } ?? "timed out"))")

        // A failing row (a key the table has) rolls the whole import back.
        let bad = root.appendingPathComponent("\(tag)-bad.csv".replacingOccurrences(of: " ", with: "-"))
        try? "id,name\n70001,first\n1,duplicate key\n70003,third\n".write(to: bad, atomically: true, encoding: .utf8)
        let before = digest(copy)
        let t = run(plan(bad, only: ["id", "name"]))
        check(t?.rolledBack == true && t?.error != nil && digest(copy) == before && scalar("SELECT COUNT(*) FROM \(q(copy)) WHERE id = 70001") == "0",
              "\(tag): a failing row rolls the whole import back (\(t?.error?.prefix(80) ?? "no error"))")
        let t2 = run(plan(bad, only: ["id", "name"], one: false))
        check(t2?.inserted == 2 && t2?.failed == 1 && t2?.issues.first?.line == 3, "\(tag): commit every N goes on past the failing row and lists its line")

        // Cancel half way: no file, no partial file.
        let big = root.appendingPathComponent("\(tag)-cancelled.csv".replacingOccurrences(of: " ", with: "-"))
        let counters = BackupCounters()
        var bigReq = req
        bigReq.target = big
        bigReq.sql = "SELECT a.* FROM \(q(source)) a CROSS JOIN (SELECT 1 AS k UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5) b"
        let cancelled = SelfTestBackup.wait(300) { () -> TableExportJob.Outcome in
            let task = Task { await TableExportJob.run(bigReq, window: s, counters: counters) }
            let deadline = Date().addingTimeInterval(60)
            while counters.snapshot().rows == 0 && Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
            counters.cancel()
            return await task.value
        }
        check(cancelled?.cancelled == true && (cancelled?.rows ?? 0) < Int64(rows * 5) && !fm.fileExists(atPath: big.path)
              && !fm.fileExists(atPath: MongoTransfer.partialURL(for: big).path),
              "\(tag): an export cancelled half way leaves no file (\(cancelled.map { "\($0.rows) rows" } ?? "timed out"))")
    }
}
