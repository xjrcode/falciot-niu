import Foundation
import SQLite3

/// Offline checks of the table tab's filters, special values, Export… and Import…: the WHERE builder for every operator
/// in every dialect, value parsing, DEFAULT / NULL / empty-string statements, JSON re-spacing, the CSV, JSON and SQL
/// writers, CSV sniffing and mapping, the import statements per engine, and a SQLite round trip through the real jobs.
enum SelfTestTable {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        filters(check)
        values(check)
        json(check)
        writers(check)
        sniffing(check)
        importSQL(check)
        model(root, check)
        roundTrip(root, check)
        sidebarGroups(check)
    }

    // MARK: sidebar

    /// Connected first, then by environment (production last); the store's order kept; the search filters every section.
    static func sidebarGroups(_ check: (Bool, String) -> Void) {
        func conn(_ name: String, _ tag: EnvTag, _ group: String = "") -> ConnectionConfig {
            var c = ConnectionConfig(); c.name = name; c.tag = tag; c.group = group; return c
        }
        let all = [conn("a-prod", .production, "Shop"), conn("b-local", .local), conn("c-stage", .staging), conn("d-local", .local, "Shop"),
                   conn("e-dev", .development), conn("f-test", .testing), conn("g-prod", .production)]
        let keys = { (s: [(key: String, connections: [ConnectionConfig])]) in s.map { $0.key + ":" + $0.connections.map(\.name).joined(separator: ",") } }
        let none = SidebarGrouping.sections(all, connected: { _ in false }, shown: { _ in true })
        check(keys(none) == ["local:b-local,d-local", "development:e-dev", "testing:f-test", "staging:c-stage", "production:a-prod,g-prod"],
              "sidebar: grouped by environment, production last, store order kept (\(keys(none)))")
        let on: Set<UUID> = [all[0].id, all[3].id]
        let some = SidebarGrouping.sections(all, connected: { on.contains($0) }, shown: { _ in true })
        check(keys(some) == ["connected:a-prod,d-local", "local:b-local", "development:e-dev", "testing:f-test", "staging:c-stage", "production:g-prod"],
              "sidebar: connected connections move to Connected on top and back when they disconnect")
        let found = SidebarGrouping.sections(all, connected: { on.contains($0) }, shown: { $0.name.contains("prod") })
        check(keys(found) == ["connected:a-prod", "production:g-prod"], "sidebar: the search runs across every section; empty sections are left out")
        // The header's filter menu: the other two orders, and the filter by kind and group.
        var more = all
        more.append(conn("h-local", .local, "analytics")); more[1].kind = .mongo; more[4].kind = .mongo
        let byGroup = SidebarGrouping.sections(more, sort: .group, connected: { $0 == more[0].id }, shown: { _ in true })
        check(keys(byGroup) == ["connected:a-prod", "group:analytics:h-local", "group:Shop:d-local", "group::b-local,c-stage,e-dev,f-test,g-prod"],
              "sidebar: by group, a section per group in alphabetical order (case ignored), no group last, Connected on top (\(keys(byGroup)))")
        let times: [UUID: Double] = [more[5].id: 300, more[2].id: 100, more[6].id: 300]
        let recent = SidebarGrouping.sections(more, sort: .lastUsed, lastUsed: { times[$0] }, connected: { _ in false }, shown: { _ in true })
        check(keys(recent) == ["recent:f-test,g-prod,c-stage,a-prod,b-local,d-local,e-dev,h-local"],
              "sidebar: by last connection, the most recent first (equal times in the store's order), the never connected after them (\(keys(recent)))")
        let recentOn = SidebarGrouping.sections(more, sort: .lastUsed, lastUsed: { times[$0] }, connected: { $0 == more[3].id || $0 == more[2].id }, shown: { _ in true })
        check(keys(recentOn) == ["connected:c-stage,d-local", "recent:f-test,g-prod,c-stage,a-prod,b-local,d-local,e-dev,h-local"],
              "sidebar: by last connection, Connected stays on top and the list still holds every connection by time, the connected ones too (\(keys(recentOn)))")
        var now = times; now[more[1].id] = 900
        let after = SidebarGrouping.sections(more, sort: .lastUsed, lastUsed: { now[$0] }, connected: { $0 == more[1].id }, shown: { _ in true })
        check(keys(after) == ["connected:b-local", "recent:b-local,f-test,g-prod,c-stage,a-prod,d-local,e-dev,h-local"],
              "sidebar: connecting one puts it first in the last connection list at once (\(keys(after)))")
        var f = ConnectionFilter(kinds: [.mongo], groups: [])
        check(more.filter(f.shows).map(\.name) == ["b-local", "e-dev"] && ConnectionFilter().isEmpty && more.allSatisfy(ConnectionFilter().shows),
              "sidebar filter: by kind; an empty filter shows everything")
        f = ConnectionFilter(kinds: [.mongo, .postgres], groups: ["", "Shop"])
        check(more.filter(f.shows).map(\.name) == ["a-prod", "b-local", "c-stage", "d-local", "e-dev", "f-test", "g-prod"]
              && more.filter(ConnectionFilter(kinds: [.mongo], groups: ["Shop"]).shows).isEmpty,
              "sidebar filter: several kinds or groups add up; kind and group must both match (\"\" is no group)")
        check(more.filter(ConnectionFilter(tags: [.production, .staging]).shows).map(\.name) == ["a-prod", "c-stage", "g-prod"]
              && more.filter(ConnectionFilter(groups: ["Shop"], tags: [.production]).shows).map(\.name) == ["a-prod"]
              && !ConnectionFilter(tags: [.local]).isEmpty,
              "sidebar filter: by environment tag, alone and together with a group")
        let gone = ConnectionFilter(kinds: [.redis, .mongo], groups: ["Old name"], tags: [.testing]).effective(in: more.filter { $0.tag != .testing })
        check(gone == ConnectionFilter(kinds: [.mongo], groups: []) && ConnectionSort(setting: "nonsense") == .tag && ConnectionSort(setting: "lastUsed") == .lastUsed,
              "sidebar filter: kinds and groups that no connection has any more stop filtering; an unknown order reads as by tag")
        var s = AppSettings(); s.sidebarConnectionSort = "group"; s.connectionLastUsed = ["x": 12]
        let back = (try? JSONEncoder().encode(s)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        check(back?.sidebarConnectionSort == "group" && back?.connectionLastUsed == ["x": 12] && AppSettings().sidebarConnectionSort == "tag",
              "sidebar: the order and the last connection times are kept in the settings (by tag by default)")
    }

    // MARK: filters

    static let cols = [FilterColumn(name: "id", type: "integer"), FilterColumn(name: "name", type: "text"),
                       FilterColumn(name: "born", type: "date"), FilterColumn(name: "price", type: "numeric(10,2)")]

    static func rule(_ target: FilterTarget, _ op: FilterOp, _ v: String = "", _ v2: String = "", enabled: Bool = true) -> FilterRule {
        FilterRule(enabled: enabled, target: target, op: op, value: v, value2: v2)
    }

    static func build(_ rules: [FilterRule], _ d: SQLDialect, _ combine: FilterCombine = .and) -> String? {
        try? FilterSQL.build(rules, combine: combine, columns: cols, dialect: d)
    }

    static func error(_ r: FilterRule, _ d: SQLDialect) -> String? {
        do { _ = try FilterSQL.build([r], combine: .and, columns: cols, dialect: d); return nil } catch { return error.localizedDescription }
    }

    static func filters(_ check: (Bool, String) -> Void) {
        let dialects: [SQLDialect] = [.postgres, .mysql, .sqlserver, .sqlite, .bigquery]
        // Every operator in every dialect, on a text and a number column: builds (ILIKE only on PostgreSQL), names
        // the column quoted, never carries the value unquoted.
        var failures: [String] = []
        for d in dialects {
            for op in FilterOp.allCases {
                for (col, v, v2) in [("name", "x'y", "z"), ("id", "5", "9")] {
                    let r = rule(.column(col), op, op == .inList || op == .notInList ? "\(v), \(v2)" : v, v2)
                    let out = build([r], d)
                    if op == .ilike && d != .postgres {
                        if out != nil { failures.append("\(d) \(op.rawValue) \(col) built") }
                        continue
                    }
                    guard let s = out else { failures.append("\(d) \(op.rawValue) \(col) failed"); continue }
                    if !s.contains(d.quoteIdent(col)) { failures.append("\(d) \(op.rawValue): \(s)") }
                    if col == "name" && op.needsValue && s.contains("x'y") { failures.append("\(d) \(op.rawValue) unescaped: \(s)") }
                }
            }
        }
        check(failures.isEmpty, "filter: every operator in every dialect builds, quoted and escaped" + (failures.isEmpty ? "" : " — " + failures.prefix(4).joined(separator: "; ")))

        check(build([rule(.column("name"), .equal, "O'Brien")], .postgres) == "\"name\" = 'O''Brien'"
              && build([rule(.column("name"), .equal, "a\\b'c")], .mysql) == "`name` = 'a\\\\b''c'"
              && build([rule(.column("name"), .notEqual, "é")], .sqlserver) == "[name] <> N'é'"
              && build([rule(.column("name"), .equal, "it's")], .bigquery) == "`name` = 'it\\'s'",
              "filter: = and <> quote the value per dialect")
        check(build([rule(.column("id"), .greaterEq, " 42 ")], .postgres) == "\"id\" >= 42"
              && build([rule(.column("price"), .less, "-1.5")], .mysql) == "`price` < -1.5"
              && build([rule(.column("born"), .greater, "2024-02-29")], .bigquery) == "`born` > DATE '2024-02-29'",
              "filter: numbers bare, dates typed")
        check(build([rule(.column("name"), .contains, "50%_off!")], .postgres) == "CAST(\"name\" AS TEXT) ILIKE '%50!%!_off!!%' ESCAPE '!'"
              && build([rule(.column("name"), .contains, "a[b]")], .sqlserver) == "CAST([name] AS NVARCHAR(MAX)) LIKE N'%a![b]%' ESCAPE '!'"
              && build([rule(.column("name"), .prefix, "10%")], .sqlite) == "\"name\" LIKE '10!%%' ESCAPE '!'"
              && build([rule(.column("name"), .suffix, "_x")], .mysql) == "CAST(`name` AS CHAR) LIKE '%!_x' ESCAPE '!'"
              && build([rule(.column("name"), .notContains, "a%\\")], .bigquery) == "CAST(`name` AS STRING) NOT LIKE '%a\\\\%\\\\\\\\%'",
              "filter: Contains, Has prefix, Has suffix escape LIKE wildcards (ESCAPE '!', BigQuery backslashes)")
        check(build([rule(.column("id"), .inList, "1, 2,3")], .postgres) == "\"id\" IN (1, 2, 3)"
              && build([rule(.column("name"), .notInList, "a, 'b, c', \"d\"\"e\"")], .sqlite) == "\"name\" NOT IN ('a', 'b, c', 'd\"e')"
              && FilterSQL.list(" , ,") == [] && FilterSQL.list("'', x") == ["", "x"],
              "filter: IN lists split on commas, quotes keep commas")
        check(build([rule(.column("id"), .between, "1", "10")], .sqlserver) == "[id] BETWEEN 1 AND 10"
              && build([rule(.column("born"), .notBetween, "2020-01-01", "2020-12-31")], .postgres) == "\"born\" NOT BETWEEN '2020-01-01' AND '2020-12-31'"
              && error(rule(.column("id"), .between, "1"), .postgres) != nil,
              "filter: BETWEEN and NOT BETWEEN take two typed values")
        check(build([rule(.column("price"), .isNull)], .mysql) == "`price` IS NULL"
              && build([rule(.column("price"), .isNotNull)], .postgres) == "\"price\" IS NOT NULL"
              && build([rule(.column("name"), .empty)], .postgres) == "(\"name\" IS NULL OR CAST(\"name\" AS TEXT) = '')",
              "filter: IS NULL, IS NOT NULL and Is empty")
        let a = rule(.column("id"), .equal, "1"), b = rule(.column("name"), .contains, "x")
        check(build([a, b], .postgres, .and) == "(\"id\" = 1) AND (CAST(\"name\" AS TEXT) ILIKE '%x%' ESCAPE '!')"
              && build([a, b], .mysql, .or) == "(`id` = 1) OR (CAST(`name` AS CHAR) LIKE '%x%' ESCAPE '!')",
              "filter: one AND / OR for the whole bar")
        // A row's own Apply builds that row alone, ticked or not (the model passes [row]); Apply All only the ticked.
        let off = rule(.column("id"), .equal, "7", enabled: false)
        check(build([off], .sqlite) == "\"id\" = 7" && build([a, off].filter(\.enabled), .sqlite) == "\"id\" = 1",
              "filter: single-row apply ignores the tick; Apply All takes the ticked rows")
        check(build([rule(.raw, .equal, "price > 10 OR name IS NULL")], .postgres) == "(price > 10 OR name IS NULL)"
              && error(rule(.raw, .equal, "1=1; DROP TABLE x"), .postgres) != nil
              && error(rule(.raw, .equal, "  "), .postgres) != nil,
              "filter: Raw SQL used as typed, in parentheses; a second statement is refused")
        check(build([rule(.any, .equal, "abc")], .postgres) == "\"name\" = 'abc'"
              && build([rule(.any, .equal, "12")], .postgres) == "(\"id\" = 12 OR \"name\" = '12' OR \"price\" = 12)"
              && build([rule(.any, .notContains, "q")], .sqlite) == "(\"id\" NOT LIKE '%q%' ESCAPE '!' AND \"name\" NOT LIKE '%q%' ESCAPE '!' AND \"born\" NOT LIKE '%q%' ESCAPE '!' AND \"price\" NOT LIKE '%q%' ESCAPE '!')",
              "filter: Any column skips columns that can't hold the value; negations join with AND")
        let bad = rule(.column("id"), .equal, "12a")
        check(error(bad, .postgres)?.contains("12a") == true && error(rule(.column("born"), .equal, "2024-13"), .mysql) != nil
              && error(rule(.column("id"), .inList, "1, x"), .sqlite) != nil && error(rule(.column("id"), .equal, ""), .postgres) != nil
              && error(rule(.column("nope"), .equal, "1"), .postgres) != nil,
              "filter: a value that does not read is an error under its row, not a server error")
        do {
            _ = try FilterSQL.build([a, bad], combine: .and, columns: cols, dialect: .postgres)
            check(false, "filter: the error names its row")
        } catch let e as FilterError {
            check(e.rule == bad.id, "filter: the error names its row")
        } catch { check(false, "filter: the error names its row") }
        check(FilterOp.offered(.postgres).contains(.ilike) && !FilterOp.offered(.mysql).contains(.ilike), "filter: ILIKE offered on PostgreSQL only")

        // Settings decode field by field; a file without the section gets the defaults.
        let s = try? JSONDecoder().decode(TableSettings.self, from: Data("{\"defaultSort\":\"keyDescending\",\"unknown\":1}".utf8))
        check(MongoCollectionModel.defaultSort(.keyDescending).map { MongoJSON.format($0, pretty: false) }?.replacingOccurrences(of: " ", with: "").contains("_id:-1") == true
              && MongoCollectionModel.defaultSort(.keyAscending) == nil && MongoCollectionModel.defaultSort(.none) == nil,
              "default sort: a MongoDB find without a sort asks for _id descending only when Settings says descending")
        check(s?.defaultSort == .keyDescending && s?.filterColumn == TableSettings().filterColumn && s?.filterNewRowTicked == TableSettings().filterNewRowTicked,
              "filter settings: decoded field by field")
        check(TableTabModel.orderClause(.postgres, sort: nil, primaryKey: ["id"], keyAscending: false) == "\"id\" DESC"
              && TableTabModel.orderClause(.postgres, sort: ("name", true), primaryKey: ["id"], keyAscending: false) == "\"name\" ASC, \"id\" ASC",
              "default sort: primary key descending when set, the person's sort first")
    }

    // MARK: values

    static func values(_ check: (Bool, String) -> Void) {
        func lit(_ v: String, _ c: SQLTypeClass, _ d: SQLDialect = .postgres, comma: Bool = false, strict: Bool = true) -> String? {
            try? SQLValue.literal(v, type: c, dialect: d, options: SQLValue.Options(decimalComma: comma, strict: strict))
        }
        check(lit("1.5", .integer) == nil && lit("+7", .integer) == "7" && lit("1 234", .integer) == "1234", "values: whole numbers")
        check(lit("1.234,5", .decimal, comma: true) == "1234.5" && lit("1,5", .decimal) == nil && lit("2e3", .float) == "2e3"
              && lit("NaN", .float) == "'NaN'" && lit("NaN", .float, .mysql) == nil && lit("-0", .float, .mysql) == "'-0'",
              "values: decimals, decimal comma, NaN where the engine has it")
        check(lit("yes", .boolean) == "TRUE" && lit("f", .boolean, .mysql) == "0" && lit("maybe", .boolean) == nil, "values: booleans")
        check(lit("2024-02-30x", .date) == nil && lit("31/12/2024", .date, strict: false) == "'31/12/2024'" && lit("12:30", .time) == "'12:30'",
              "values: dates checked in filters, left to the server in imports")
        check(lit("0xABcd", .binary) == "decode('ABCD', 'hex')" && lit("\\x00ff", .binary, .mysql) == "X'00FF'" && lit("0x1", .binary) == nil
              && lit("raw", .binary, .sqlite, strict: false) == "'raw'",
              "values: bytes in hex per dialect")
        check(lit("{\"a\":1}", .json, .bigquery) == "JSON '{\"a\":1}'" && lit("{a:1}", .json) == nil
              && lit("123e4567-e89b-12d3-a456-426614174000", .uuid) != nil && lit("123", .uuid) == nil,
              "values: JSON and UUID are checked")
        check(SQLTypeClass.of("character varying(20)", dialect: .postgres) == .text && SQLTypeClass.of("tinyint(1) unsigned", dialect: .mysql) == .integer
              && SQLTypeClass.of("bit", dialect: .sqlserver) == .boolean && SQLTypeClass.of("VARCHAR(5)", dialect: .sqlite) == .text
              && SQLTypeClass.of("", dialect: .sqlite) == .other && SQLTypeClass.of("BLOB", dialect: .sqlite) == .binary,
              "values: column types read per dialect")
    }

    // MARK: JSON

    static func json(_ check: (Bool, String) -> Void) {
        let doc = "{\"a\": [1, 2,{\"b\" :\"x, {y}\\\" z\"}], \"c\":{}}"
        let min = JSONFormat.minify(doc)
        let pretty = JSONFormat.pretty(doc)
        check(min == "{\"a\":[1,2,{\"b\":\"x, {y}\\\" z\"}],\"c\":{}}", "json: minify keeps strings whole (\(min))")
        check(pretty == "{\n  \"a\": [\n    1,\n    2,\n    {\n      \"b\": \"x, {y}\\\" z\"\n    }\n  ],\n  \"c\": {}\n}", "json: pretty-print indents (\(pretty))")
        check(JSONFormat.minify(pretty) == min && JSONFormat.isDocument(" [1] ") && !JSONFormat.isDocument("12") && !JSONFormat.isDocument("{x"),
              "json: pretty and minify round-trip; only objects and arrays are documents")
    }

    // MARK: writers

    static let exportColumns = [ExportColumn(name: "id", typeName: "integer", index: 0), ExportColumn(name: "name", typeName: "text", index: 1),
                                ExportColumn(name: "price", typeName: "numeric(10,2)", index: 2), ExportColumn(name: "note", typeName: "text", index: 3)]
    static let exportRows: [[Cell]] = [["1", "Anna", "12.50", "plain"], ["2", "O\"Hara, J.", "-0.5", "line1\nline2"],
                                       ["3", "", nil, nil], ["4", "NULL", "3", "x;y"]]

    static func write(_ o: ExportOptions, _ d: SQLDialect = .postgres, columns: [ExportColumn] = exportColumns, rows: [[Cell]] = exportRows) -> String {
        var w = ExportWriter(columns: columns, options: o, dialect: d)
        var s = w.header()
        s += w.write(Array(rows.prefix(2)))
        s += w.write(Array(rows.dropFirst(2)))
        return s + w.footer()
    }

    static func writers(_ check: (Bool, String) -> Void) {
        // "\r\n" is one Character: a check on Characters would leave such a value unquoted (and the file broken).
        check(MongoCSV.field("a\r\nb", delimiter: ",") == "\"a\r\nb\"" && MongoCSV.field("a\rb", delimiter: ";") == "\"a\rb\""
              && MongoCSV.field("plain", delimiter: ",") == "plain", "csv: a value with CRLF or CR is quoted")
        var o = ExportOptions()
        check(write(o) == "id,name,price,note\n1,Anna,12.50,plain\n2,\"O\"\"Hara, J.\",-0.5,\"line1\nline2\"\n3,\"\",,\n4,\"NULL\",3,x;y\n",
              "csv: quoted when needed, empty string as \"\", NULL empty, the text NULL quoted")
        o.csv.nullLiteral = true
        check(write(o).contains("\n3,\"\",NULL,NULL\n"), "csv: NULL as the word NULL")
        o = ExportOptions(); o.csv.delimiter = ";"; o.csv.header = false
        check(write(o) == "1;Anna;12.50;plain\n2;\"O\"\"Hara, J.\";-0.5;\"line1\nline2\"\n3;\"\";;\n4;\"NULL\";3;\"x;y\"\n", "csv: semicolon, no header")
        o = ExportOptions(); o.csv.delimiter = "\t"; o.csv.quoteAlways = true; o.csv.crlf = true
        check(write(o).hasPrefix("\"id\"\t\"name\"\t\"price\"\t\"note\"\r\n\"1\"\t\"Anna\"") && write(o).contains("\r\n\"3\"\t\"\"\t\t\r\n"),
              "csv: tab, quotes always (NULL stays an empty cell), CRLF")
        o = ExportOptions(); o.csv.decimalComma = true; o.csv.flattenLineBreaks = true; o.csv.bom = true
        let dc = write(o)
        check(dc.hasPrefix("\u{FEFF}id,") && dc.contains("1,Anna,\"12,50\",plain") && dc.contains("\"-0,5\",line1 line2\n") && dc.contains("4,\"NULL\",3,"),
              "csv: decimal comma on decimal columns only, line breaks to spaces, byte order mark")
        o = ExportOptions(); o.format = .json
        check(write(o) == "[\n{\"id\": 1, \"name\": \"Anna\", \"price\": 12.50, \"note\": \"plain\"},\n{\"id\": 2, \"name\": \"O\\\"Hara, J.\", \"price\": -0.5, \"note\": \"line1\\nline2\"},\n{\"id\": 3, \"name\": \"\", \"price\": null, \"note\": null},\n{\"id\": 4, \"name\": \"NULL\", \"price\": 3, \"note\": \"x;y\"}\n]\n",
              "json: one array of objects, numbers bare, null")
        o.ndjson = true
        let nd = write(o)
        check(nd.split(separator: "\n").count == 4 && nd.hasPrefix("{\"id\": 1,") && nd.hasSuffix("}\n"), "json: one object per line")
        check(write(o, rows: []) == "" && write(ExportOptions(format: .json), rows: []) == "[]\n", "json: no rows")
        let parsed = (try? JSONSerialization.jsonObject(with: Data(write(ExportOptions(format: .json)).utf8))) as? [[String: Any]]
        check(parsed?.count == 4 && parsed?[1]["note"] as? String == "line1\nline2", "json: the file parses back")
        check(ExportWriter.isJSONNumber("-0.5") && ExportWriter.isJSONNumber("1e+20") && !ExportWriter.isJSONNumber("007")
              && !ExportWriter.isJSONNumber("1.") && !ExportWriter.isJSONNumber("NaN") && ExportWriter.jsonString("a\u{1}\t") == "\"a\\u0001\\t\"",
              "json: number grammar and string escapes")

        o = ExportOptions(); o.format = .sql; o.sqlBatch = 2; o.sqlTable = "public.items"
        let head = "INSERT INTO \"public\".\"items\" (\"id\", \"name\", \"price\", \"note\") VALUES\n"
        check(write(o) == head + "(1, 'Anna', 12.50, 'plain'),\n(2, 'O\"Hara, J.', -0.5, 'line1\nline2');\n" + head + "(3, '', NULL, NULL),\n(4, 'NULL', 3, 'x;y');\n",
              "sql: PostgreSQL INSERTs in batches")
        o.sqlTable = "items"; o.sqlBatch = 500
        check(write(o, .mysql).contains("(2, 'O\\\"Hara, J.', -0.5, 'line1\\nline2'),\n(3, '', NULL, NULL)") && write(o, .mysql).hasPrefix("INSERT INTO `items` (`id`"),
              "sql: MySQL literals as backups write them")
        check(write(o, .sqlserver).contains("(1, N'Anna', 12.50, N'plain')") && write(o, .sqlite).contains("(4, 'NULL', 3, 'x;y');"),
              "sql: SQL Server and SQLite literals")
        o.sqlTable = "\"my schema\".t"
        check(write(o).hasPrefix("INSERT INTO \"my schema\".t ("), "sql: a table name typed with quotes is used as it is")
        let special = [ExportColumn(name: "b", typeName: "boolean", index: 0), ExportColumn(name: "bin", typeName: "varbinary(4)", index: 1)]
        check(DumpLiteral.literal("t", .boolean, dialect: .postgres) == "TRUE" && DumpLiteral.literal("true", .boolean, dialect: .bigquery) == "TRUE"
              && DumpLiteral.literal("0xABCD", .binaryHex, dialect: .sqlite) == "X'ABCD'" && DumpLiteral.literal("0xABCD", .binaryHex, dialect: .sqlserver) == "0xABCD"
              && DumpLiteral.literal("0xABCD", .binaryHex, dialect: .mysql) == "X'ABCD'" && DumpLiteral.literal("-0", .number, dialect: .sqlite) == "'-0'"
              && write(ExportOptions(format: .sql, sqlTable: "t"), .mysql, columns: special, rows: [["1", "0x00FF"]]).contains("(1, X'00FF')"),
              "sql: booleans, bytes and negative zero per dialect")
        let q = ExportQuery.table(TableRef(name: "t"), columns: ["a", "b"], where: "\"a\" = 1", orderBy: "\"a\" ASC", dialect: .sqlite)
        check(q == "SELECT CASE WHEN typeof(\"a\") = 'blob' THEN '0x' || hex(\"a\") ELSE \"a\" END AS \"a\", CASE WHEN typeof(\"b\") = 'blob' THEN '0x' || hex(\"b\") ELSE \"b\" END AS \"b\" FROM \"t\" WHERE \"a\" = 1 ORDER BY \"a\" ASC"
              && ExportQuery.table(TableRef(schema: "s", name: "t"), columns: ["a"], where: nil, orderBy: nil, dialect: .postgres) == "SELECT \"a\" FROM \"s\".\"t\"",
              "export query: chosen columns, filter and order, no paging; SQLite blobs as whole hex")
    }

    // MARK: sniffing and mapping

    static func sniffing(_ check: (Bool, String) -> Void) {
        let bom = [UInt8]([0xEF, 0xBB, 0xBF]) + Array("a;b\n1;2\n".utf8)
        let s1 = CSVSniffer.sniff(bom, fileExtension: "csv", columns: [])
        check(s1.encoding == .utf8 && s1.delimiter == ";" && s1.quote == "\"" && s1.hasHeader, "sniff: UTF-8 with BOM, semicolons, header")
        var le: [UInt8] = [0xFF, 0xFE]
        for u in "id,name\n1,Zoë 😀\n".utf16 { le += [UInt8(u & 0xFF), UInt8(u >> 8)] }
        check(CSVSniffer.encoding(le) == .utf16LE && CSVSniffer.text(le, .utf16LE).contains("Zoë 😀"), "sniff: UTF-16 LE by its BOM")
        var be: [UInt8] = []
        for u in "id,name\n1,x\n2,y\n".utf16 { be += [UInt8(u >> 8), UInt8(u & 0xFF)] }
        check(CSVSniffer.encoding(be) == .utf16BE, "sniff: UTF-16 BE without BOM, by its zero bytes")
        var latin = Array("nom;ciutat\nJos".utf8); latin.append(0xE9); latin += Array(";Girona\n".utf8)
        let s2 = CSVSniffer.sniff(latin, fileExtension: "txt", columns: ["nom"])
        check(s2.encoding == .latin1 && s2.delimiter == ";" && CSVSniffer.text(latin, .latin1).contains("José"), "sniff: Latin-1 when the bytes are not UTF-8")
        check(CSVSniffer.encoding(Array("caf".utf8) + [0xC3]) == .utf8, "sniff: a UTF-8 sample cut inside a character is still UTF-8")
        check(CSVSniffer.sniff(Array("'a','b'\n'1','2'\n".utf8), fileExtension: "csv", columns: []).quote == "'", "sniff: single quotes")
        check(!CSVSniffer.sniff(Array("1,2\n3,4\n".utf8), fileExtension: "csv", columns: []).hasHeader
              && CSVSniffer.hasHeader(["id", "5"], columns: ["id"]) && CSVSniffer.sniff(Array("a\tb\n".utf8), fileExtension: "tsv", columns: []).delimiter == "\t",
              "sniff: no header when the first row has numbers and names no column; tabs for .tsv")
        // A surrogate pair and an odd byte split between blocks.
        var t = CSVTranscoder(.utf16LE)
        var out = t.utf8([0x3D, 0xD8, 0x00])
        out += t.utf8([0xDE, 0x41])
        out += t.utf8([0x00])
        out += t.finish()
        check(String(decoding: out, as: UTF8.self) == "😀A", "transcode: UTF-16 split between blocks")
        var r = CSVRowReader(delimiter: ";", quote: "'")
        var rows: [CSVRowReader.Row] = []
        r.feed(Array("'a;b';'it''s'\n".utf8), into: &rows)
        check(rows.first?.fields.map(\.text) == ["a;b", "it's"], "reader: a quote character other than \"")

        check(CSVMapping.automatic(header: ["Customer ID", "NAME", "unknown", "email", "name"], count: 5, columns: ["customer_id", "name", "email", "id"])
              == ["customer_id", nil, nil, "email", "name"],
              "mapping: by name (exact, case, spaces and underscores), each column once")
        check(CSVMapping.automatic(header: nil, count: 3, columns: ["a", "b"]) == ["a", "b", nil], "mapping: by position without a header")
    }

    // MARK: import statements

    static func importSQL(_ check: (Bool, String) -> Void) {
        let pg = TableRef(schema: "public", name: "items"), plain = TableRef(name: "items"), ms = TableRef(schema: "dbo", name: "items")
        let rows = [["1", "'a'"], ["2", "'b'"]]
        check(ImportSQL.insert(pg, columns: ["id", "name"], rows: rows, dialect: .postgres) == "INSERT INTO \"public\".\"items\" (\"id\", \"name\") VALUES\n(1, 'a'),\n(2, 'b')",
              "import: INSERT")
        check(ImportSQL.update(pg, set: [("name", "'a'")], keys: [("id", "1")], dialect: .postgres) == "UPDATE \"public\".\"items\" SET \"name\" = 'a' WHERE \"id\" = 1",
              "import: UPDATE by key")
        check(ImportSQL.upsert(pg, columns: ["id", "name"], keys: ["id"], rows: rows, dialect: .postgres)
              == "INSERT INTO \"public\".\"items\" (\"id\", \"name\") VALUES\n(1, 'a'),\n(2, 'b')\nON CONFLICT (\"id\") DO UPDATE SET \"name\" = EXCLUDED.\"name\"",
              "import: PostgreSQL upsert is ON CONFLICT DO UPDATE")
        check(ImportSQL.upsert(plain, columns: ["id", "name"], keys: ["id"], rows: rows, dialect: .sqlite)?.hasSuffix("ON CONFLICT (\"id\") DO UPDATE SET \"name\" = excluded.\"name\"") == true
              && ImportSQL.upsert(plain, columns: ["id"], keys: ["id"], rows: [["1"]], dialect: .postgres)?.hasSuffix("ON CONFLICT (\"id\") DO NOTHING") == true,
              "import: SQLite upsert; only the key mapped does nothing on conflict")
        check(ImportSQL.upsert(plain, columns: ["id", "name"], keys: ["id"], rows: rows, dialect: .mysql)
              == "INSERT INTO `items` (`id`, `name`) VALUES\n(1, 'a'),\n(2, 'b')\nON DUPLICATE KEY UPDATE `name` = VALUES(`name`)"
              && ImportSQL.upsert(plain, columns: ["id"], keys: ["id"], rows: [["1"]], dialect: .mysql)?.hasSuffix("UPDATE `id` = VALUES(`id`)") == true,
              "import: MySQL and MariaDB upsert is ON DUPLICATE KEY UPDATE")
        check(ImportSQL.upsert(ms, columns: ["id", "name"], keys: ["id"], rows: [["1", "N'a'"]], dialect: .sqlserver)
              == "MERGE INTO [dbo].[items] AS tgt\nUSING (VALUES\n(1, N'a')) AS src ([id], [name])\nON tgt.[id] = src.[id]\nWHEN MATCHED THEN UPDATE SET tgt.[name] = src.[name]\nWHEN NOT MATCHED THEN INSERT ([id], [name]) VALUES (src.[id], src.[name]);"
              && ImportSQL.upsert(plain, columns: ["id"], keys: ["id"], rows: rows, dialect: .bigquery) == nil,
              "import: SQL Server upsert is MERGE; BigQuery has none here")
        check(ImportSQL.exists(plain, keys: ["a", "b"], rows: [["1", "'x'"], ["2", "'y'"]], dialect: .sqlite)
              == "SELECT CASE WHEN EXISTS (SELECT 1 FROM \"items\" WHERE \"a\" = 1 AND \"b\" = 'x') THEN 1 ELSE 0 END AS e0, CASE WHEN EXISTS (SELECT 1 FROM \"items\" WHERE \"a\" = 2 AND \"b\" = 'y') THEN 1 ELSE 0 END AS e1",
              "import: one EXISTS per row finds the keys the table has")
        let idx = [IndexDef(name: "u", columns: ["email"], unique: true)]
        check(ImportSQL.uniqueWarning(.postgres, keys: ["email"], primaryKey: ["id"], indexes: idx) == nil
              && ImportSQL.uniqueWarning(.postgres, keys: ["id"], primaryKey: ["id"], indexes: []) == nil
              && ImportSQL.uniqueWarning(.sqlite, keys: ["name"], primaryKey: ["id"], indexes: idx) != nil
              && ImportSQL.uniqueWarning(.mysql, keys: ["email", "id"], primaryKey: ["id"], indexes: idx) != nil,
              "import: upsert warns when no unique index covers the key")

        // Conversion of cells: empty is NULL or '' per column, the text NULL, decimal comma, errors with their line.
        var plan = ImportPlan(url: URL(fileURLWithPath: "/dev/null"), settings: CSVImportSettings(decimalComma: true),
                              targets: [ImportTarget(csvIndex: 0, name: "id", typeName: "integer", emptyIsNull: true),
                                        ImportTarget(csvIndex: 1, name: "name", typeName: "text", emptyIsNull: false),
                                        ImportTarget(csvIndex: 2, name: "note", typeName: "text", emptyIsNull: true),
                                        ImportTarget(csvIndex: 3, name: "price", typeName: "numeric", emptyIsNull: true)],
                              mode: .insert, keys: [], dialect: .postgres, kind: .postgres, table: pg)
        func f(_ t: String, _ q: Bool = false) -> CSVRowReader.Field { CSVRowReader.Field(text: t, quoted: q) }
        let conv = ImportConverter(plan)
        func values(_ fields: [CSVRowReader.Field]) -> [String]? { if case .success(let v) = conv.convert(CSVRowReader.Row(fields: fields, line: 5)) { return v }; return nil }
        check(values([f("7"), f(""), f(""), f("1.234,5")]) == ["7", "''", "NULL", "1234.5"]
              && values([f(""), f("NULL"), f("", true), f("")]) == ["NULL", "NULL", "''", "NULL"]
              && values([f("1"), f("NULL", true), f("x")]) == ["1", "'NULL'", "'x'", "NULL"],
              "import: empty cells as the column says, the text NULL, decimal comma, missing cells empty")
        if case .failure(let issue) = conv.convert(CSVRowReader.Row(fields: [f("x7")], line: 9)) {
            check(issue.line == 9 && issue.column == "id" && issue.value == "x7", "import: a cell that does not read is reported with its line and column")
        } else { check(false, "import: a cell that does not read is reported with its line and column") }
        plan.mode = .update
        check(plan.problem != nil, "import: update without keys is refused before running")
        plan.keys = ["id"]
        check(plan.problem == nil, "import: update by id with other columns mapped is ready")
        plan.kind = .bigquery
        check(plan.problem != nil, "import: BigQuery inserts only")
        var report = ImportReport()
        report.add(ImportIssue(line: 3, column: "name", value: "a,\"b\"", message: "bad"))
        check(report.issuesCSV == "line,column,value,reason\r\n3,name,\"a,\"\"b\"\"\",bad\r\n", "import: the error report is a CSV file")
    }

    // MARK: the table tab's special values

    @MainActor
    static func model(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("table-model.sqlite").path
        _ = SelfTestBackup.sqliteExec(path, """
            CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x', note TEXT, qty INTEGER DEFAULT 3, data JSON);
            INSERT INTO items VALUES (1, 'one', 'n', 5, '{"a":[1,2]}'), (2, 'two', NULL, 6, NULL);
            """)
        var c = ConnectionConfig()
        c.name = "Selftest table"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let m: TableTabModel? = SelfTestBackup.wait(15) { () -> TableTabModel? in
            do { try await s.connect() } catch { return nil }
            guard let d = s.sql else { return nil }
            let m = TableTabModel(session: s, driver: d, table: TableRef(name: "items"))
            for _ in 0..<500 where m.loading || m.grid.rows.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
            return m
        } ?? nil
        guard let m, m.grid.rows.count == 2 else { check(false, "table tab: the SQLite table loads"); return }
        let note = 2, qty = 3, name = 1, data = 4
        check(!m.canSetNull(name) && m.canSetNull(note) && m.canSetDefault(row: 0, col: qty) && !m.canSetDefault(row: 0, col: note)
              && m.canSetEmpty(note) && !m.canSetEmpty(qty) && m.jsonValue(row: 0, col: data) != nil && m.jsonValue(row: 1, col: data) == nil,
              "special values: offered as the column allows")
        m.edit(row: 0, col: note, value: "")
        m.edit(row: 1, col: note, value: nil)
        m.setDefault(row: 1, col: qty)
        let st = m.pendingStatements()
        check(st.contains("UPDATE \"items\" SET \"note\" = '' WHERE \"id\" = '1'") && st.contains("UPDATE \"items\" SET \"qty\" = (3) WHERE \"id\" = '2'"),
              "special values: empty string, and DEFAULT as SQLite's default expression (\(st))")
        check(m.grid.rows[0][note] == "" && m.isDefault(row: 1, col: qty) && m.grid.rows[1][qty] == nil, "special values: the grid keeps empty and DEFAULT apart")
        if let ch = m.pendingChanges.first(where: { $0.statement.contains("\"qty\"") }) { ch.revert() }
        check(m.pendingStatements() == ["UPDATE \"items\" SET \"note\" = '' WHERE \"id\" = '1'"] && m.grid.rows[1][qty] == "6" && !m.isDefault(row: 1, col: qty),
              "special values: undoing one change leaves the other")
        m.edit(row: 0, col: data, value: JSONFormat.pretty("{\"a\":[1,2]}"))
        check(m.pendingStatements().contains { $0.contains("\"data\" = '{\n  \"a\": [\n    1,\n    2\n  ]\n}'") }, "special values: pretty-printed JSON is a staged edit")
        m.discard()
        m.addRow()
        let r = m.grid.rows.count - 1
        check(m.pendingStatements() == ["INSERT INTO \"items\" DEFAULT VALUES"] && m.isDefault(row: r, col: name), "special values: a new row's cells are DEFAULT")
        m.edit(row: r, col: name, value: "new")
        m.setDefault(row: r, col: qty)
        check(m.pendingStatements() == ["INSERT INTO \"items\" (\"name\") VALUES ('new')"], "special values: SQLite leaves DEFAULT columns out of the INSERT")
        m.revertCell(row: r, col: name)
        check(m.isDefault(row: r, col: name) && m.pendingStatements() == ["INSERT INTO \"items\" DEFAULT VALUES"], "special values: Revert Value gives a new row's cell its default back")
        m.discard()

        // Filters through the model: a row's own Apply, Apply All of the ticked rows, Clear.
        m.addFilter()
        if let i = m.filters.indices.last { m.filters[i].target = .column("name"); m.filters[i].op = .equal; m.filters[i].value = "two" }
        m.addFilter()
        if let i = m.filters.indices.last { m.filters[i].target = .column("qty"); m.filters[i].op = .equal; m.filters[i].value = "5"; m.filters[i].enabled = false }
        m.combine = .or
        m.applyFilter(m.filters[1].id)
        let one = m.applied?.sql
        m.applyAll()
        let all = m.applied?.sql
        m.filters[1].value = "five"
        m.applyFilter(m.filters[1].id)
        let errorShown = m.filterErrors[m.filters[1].id] != nil && m.applied?.sql == all
        _ = SelfTestBackup.wait(5) { for _ in 0..<300 where m.loading { try? await Task.sleep(nanoseconds: 10_000_000) } }
        let filteredRows = m.grid.rows.count, total = m.total
        let rowsBefore = m.filters
        m.showAllRows()
        _ = SelfTestBackup.wait(5) { for _ in 0..<300 where m.loading { try? await Task.sleep(nanoseconds: 10_000_000) } }
        check(one == "\"qty\" = 5" && all == "\"name\" = 'two'" && errorShown, "filter model: a row's Apply ignores the tick, Apply All takes the ticked rows, a bad value stays local")
        check(filteredRows == 1 && total == 1 && m.applied == nil, "filter model: the grid and the count follow the filter; Show All runs without it")
        check(m.filters == rowsBefore && (m.total ?? 0) > 1, "filter model: Show All keeps every filter row as it was (column, operator, value, tick) and shows every row")
        m.applyAll()
        _ = SelfTestBackup.wait(5) { for _ in 0..<300 where m.loading { try? await Task.sleep(nanoseconds: 10_000_000) } }
        check(m.applied?.sql == all, "filter model: after Show All, Apply All puts the same filter back")
        for r in m.filters { m.removeFilter(r.id) }
        m.showAllRows()
        _ = SelfTestBackup.wait(5) { for _ in 0..<300 where m.loading { try? await Task.sleep(nanoseconds: 10_000_000) } }
        m.showFilters = false
        m.toggleFilterBar()
        check(m.showFilters && m.filters.count == 1 && m.focusedFilter == m.filters.first?.id, "filter model: ⌘F shows the bar with a row and focuses it")
        m.toggleFilterBar()
        check(!m.showFilters && m.filters.count == 1, "filter model: ⌘F again hides the bar and keeps the rows")

        // The row detail's search: column name or value, case and accents ignored; NULL is not text; staged values count.
        let every = Array(m.grid.columns.indices)
        let col = { (n: String) in m.grid.columns.firstIndex { $0.name == n } ?? -1 }
        check(RowDetail.matching(m, row: 0, search: "") == every && RowDetail.matching(m, row: 0, search: "  ") == every,
              "row detail search: empty shows every field")
        check(RowDetail.matching(m, row: 0, search: "NAM") == [col("name")], "row detail search: a column name matches, case ignored")
        check(RowDetail.matching(m, row: 0, search: "one") == [col("name")], "row detail search: a value matches")
        check(RowDetail.matching(m, row: 1, search: "null").isEmpty && RowDetail.matching(m, row: 1, search: "zzz").isEmpty,
              "row detail search: NULL is not matched as text; nothing matching gives an empty list")
        m.edit(row: 0, col: col("name"), value: "Àlex")
        check(RowDetail.matching(m, row: 0, search: "ALE") == [col("name")] && RowDetail.matching(m, row: 0, search: "one").isEmpty,
              "row detail search: a staged edit matches on its new value, accents ignored")
        m.addRow()
        let fresh = m.grid.rows.count - 1
        let defaults = (0..<m.grid.columns.count).filter { m.isDefault(row: fresh, col: $0) }
        check(!defaults.isEmpty && RowDetail.matching(m, row: fresh, search: "default").isEmpty,
              "row detail search: DEFAULT placeholders are not matched as text (\(defaults.count) default cells)")
        m.discard()
        m.detailSearch = "qty"
        check(m.detailSearch == "qty", "row detail search: the text is kept by the tab")
        m.detailSearch = ""

        // Query tabs record what the user runs, masked, with the connection and database; the same statement again
        // is collapsed; errors are kept.
        let history = QueryHistoryStore.shared
        history.clear()
        guard let qd = s.sql else { check(false, "history: query tab driver"); return }
        let q = QueryTabModel(session: s, driver: qd, text: "SELECT name FROM items ORDER BY id")
        func runQuery(_ text: String) {
            q.text = text
            q.run(all: true)
            _ = SelfTestBackup.wait(5) { for _ in 0..<300 where q.running { try? await Task.sleep(nanoseconds: 10_000_000) } }
        }
        runQuery("SELECT name FROM items ORDER BY id")
        runQuery("SELECT name FROM items ORDER BY id")
        runQuery("SELECT nope FROM items")
        runQuery("SELECT 'password=hunter2' AS x")
        let recorded = history.list(search: "", connectionID: c.id.uuidString)
        check(recorded.count == 3, "history: a query tab records each statement it runs (\(recorded.count) entries)")
        if recorded.count == 3 {
            let first = recorded[2], failed = recorded[1], masked = recorded[0]
            check(first.runs == 2 && first.rows == 2 && first.error == nil && first.connection == c.name && first.database == "main",
                  "history: the same statement twice is one entry ×2, with its rows, connection and database (\(first.database))")
            check(failed.error != nil && failed.rows == nil, "history: a failed statement is kept with its error")
            check(!masked.sql.contains("hunter2") && masked.sql.contains("password="), "history: a password in the SQL is masked before it is kept")
        }
        history.enabled = false
        runQuery("SELECT 42")
        check(history.list(search: "42").isEmpty, "history: off, nothing new is kept")
        history.enabled = true
        history.clear()

        // PostgreSQL statements (a closed session: the rows are put in by hand).
        var pc = ConnectionConfig(); pc.kind = .postgres; pc.name = "Selftest closed"
        let ps = DBSession(config: pc)
        ps.close()
        guard let pd = ps.sql else { return }
        let pm = TableTabModel(session: ps, driver: pd, table: TableRef(schema: "public", name: "items"))
        _ = SelfTestBackup.wait(5) { for _ in 0..<300 where pm.loading { try? await Task.sleep(nanoseconds: 10_000_000) } }
        pm.columns = [ColumnDef(name: "id", type: "integer", nullable: false, defaultValue: "nextval('items_id_seq'::regclass)", isPrimaryKey: true),
                      ColumnDef(name: "name", type: "text", nullable: false), ColumnDef(name: "qty", type: "integer", defaultValue: "3")]
        pm.show(ResultSet(columns: [ColumnInfo(name: "id"), ColumnInfo(name: "name"), ColumnInfo(name: "qty")], rows: [["1", "a", "5"]]))
        pm.setDefault(row: 0, col: 2)
        pm.addRow()
        pm.edit(row: 1, col: 1, value: "b")
        pm.setDefault(row: 1, col: 2)
        check(pm.pendingStatements() == ["UPDATE \"public\".\"items\" SET \"qty\" = DEFAULT WHERE \"id\" = '1'",
                                         "INSERT INTO \"public\".\"items\" (\"name\", \"qty\") VALUES ('b', DEFAULT)"],
              "special values: PostgreSQL writes the DEFAULT keyword in UPDATE and INSERT (\(pm.pendingStatements()))")
        check(!pm.canSetDefault(row: 0, col: 1) && !pm.canSetNull(1), "special values: no DEFAULT or NULL where the column has none")
    }

    // MARK: SQLite round trip through the jobs

    static func rowsOf(_ path: String, _ table: String) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT quote(id), quote(name), quote(price), quote(qty), quote(note), quote(data) FROM \(table) ORDER BY id", -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [String] = []
        while sqlite3_step(st) == SQLITE_ROW {
            out.append((0..<6).map { String(cString: sqlite3_column_text(st, Int32($0))) }.joined(separator: "|"))
        }
        return out
    }

    static let ddl = "(id INTEGER PRIMARY KEY, name TEXT NOT NULL, price REAL, qty INTEGER, note TEXT, data BLOB)"

    @MainActor
    static func roundTrip(_ root: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let path = root.appendingPathComponent("table-roundtrip.sqlite").path
        let awkward = """
            CREATE TABLE items \(ddl);
            CREATE TABLE copy \(ddl);
            CREATE TABLE fromsql \(ddl);
            INSERT INTO items VALUES
              (1, 'plain', 1.5, 10, 'a', X'00FF10'),
              (2, 'O''Hara, "J."', 0.1, -3, 'line1' || char(10) || 'line2', X''),
              (3, '', NULL, NULL, NULL, NULL),
              (4, 'NULL', 1e20, 0, '', X'41'),
              (5, '  spaces  ', 3.0, 7, 'tab' || char(9) || 'cr' || char(13) || char(10) || 'end', NULL),
              (6, 'Zoë 😀 Girona; Lleida', -2.25, 9223372036854775807, 'back\\slash ''q'' "dq"', X'DEADBEEF'),
              (7, '0x41', 2.5e-7, 1, 'NULL', NULL);
            """
        guard SelfTestBackup.sqliteExec(path, awkward) == nil else { check(false, "round trip: SQLite source made"); return }
        var c = ConnectionConfig()
        c.name = "Selftest round trip"; c.kind = .sqlite; c.filePath = path
        let window = DBSession(config: c)
        defer { window.close() }
        _ = SelfTestBackup.wait(10) { try? await window.connect() }
        let columns = ["id", "name", "price", "qty", "note", "data"], types = ["INTEGER", "TEXT", "REAL", "INTEGER", "TEXT", "BLOB"]
        let exportCols = columns.enumerated().map { ExportColumn(name: $0.element, typeName: types[$0.offset], index: $0.offset) }
        func export(_ o: ExportOptions, _ name: String, counters: BackupCounters = BackupCounters()) -> (TableExportJob.Outcome?, URL) {
            let url = root.appendingPathComponent(name)
            let req = TableExportRequest(config: c, database: "", sql: ExportQuery.table(TableRef(name: "items"), columns: columns, where: nil, orderBy: "\"id\" ASC", dialect: .sqlite),
                                         countSQL: "SELECT COUNT(*) FROM items", rows: nil, columns: exportCols, options: o, dialect: .sqlite, target: url, useWindowSession: false)
            return (SelfTestBackup.wait(30) { await TableExportJob.run(req, window: window, counters: counters) }, url)
        }
        let (r1, csv) = export(ExportOptions(), "items.csv")
        check(r1?.rows == 7 && r1?.error == nil && fm.fileExists(atPath: csv.path) && !fm.fileExists(atPath: MongoTransfer.partialURL(for: csv).path),
              "round trip: export wrote 7 rows and no partial file is left (\(r1.map { "\($0)" } ?? "timed out"))")
        let mode = ((try? fm.attributesOfItem(atPath: csv.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check(mode & 0o644 == 0o644, "round trip: the file is readable (mode \(String(mode, radix: 8)))")

        let settings = CSVSniffer.sniff(CSVImportFile.sample(csv), fileExtension: "csv", columns: columns)
        check(settings.encoding == .utf8 && settings.delimiter == "," && settings.quote == "\"" && settings.hasHeader, "round trip: the export is sniffed back")
        func plan(_ file: URL, table: String, mode: ImportMode = .insert, keys: [String] = [], targets: [String] = columns, one: Bool = true, every: Int = 1000,
                  settings s: CSVImportSettings = CSVImportSettings()) -> ImportPlan {
            let t = targets.enumerated().map { i, n in ImportTarget(csvIndex: i, name: n, typeName: types[columns.firstIndex(of: n) ?? 0], emptyIsNull: true) }
            return ImportPlan(url: file, settings: s, targets: t, mode: mode, keys: keys, dialect: .sqlite, kind: .sqlite, table: TableRef(name: table),
                              oneTransaction: one, commitEvery: every)
        }
        func run(_ p: ImportPlan, dry: Bool = false, counters: BackupCounters = BackupCounters()) -> ImportReport? {
            SelfTestBackup.wait(30) { await TableImportModel.execute(p, dry: dry, config: c, window: window, counters: counters) }
        }
        let dry = run(plan(csv, table: "copy", settings: settings), dry: true)
        check(dry?.inserted == 7 && dry?.failed == 0 && rowsOf(path, "copy").isEmpty, "round trip: the dry run counts 7 inserts and changes nothing (\(dry.map { "\($0.inserted) \($0.failed) \($0.error ?? "") \($0.issues.first?.message ?? "")" } ?? "timed out"))")
        let imp = run(plan(csv, table: "copy", settings: settings))
        let src = rowsOf(path, "items"), dst = rowsOf(path, "copy")
        check(imp?.inserted == 7 && imp?.error == nil && src.count == 7 && src == dst,
              "round trip: CSV export then import gives identical rows" + (src == dst ? "" : " — " + zip(src, dst).first { $0 != $1 }.map { "\($0.0) ≠ \($0.1)" }.debugDescription))

        // SQL INSERTs into another table give the same rows too.
        var so = ExportOptions(); so.format = .sql; so.sqlTable = "fromsql"; so.sqlBatch = 3
        let (r2, sql) = export(so, "items.sql")
        let text = (try? String(contentsOf: sql, encoding: .utf8)) ?? ""
        check(r2?.error == nil && SelfTestBackup.sqliteExec(path, text) == nil && rowsOf(path, "fromsql") == src, "round trip: SQL INSERTs export gives identical rows")
        let (r3, js) = export(ExportOptions(format: .json), "items.json")
        let parsed = (try? JSONSerialization.jsonObject(with: Data(contentsOf: js))) as? [[String: Any]]
        check(r3?.error == nil && parsed?.count == 7 && parsed?[5]["name"] as? String == "Zoë 😀 Girona; Lleida" && parsed?[2]["price"] is NSNull,
              "round trip: the JSON export parses back")

        // Upsert: two rows changed, two added.
        let up = root.appendingPathComponent("upsert.csv")
        try? "id,name,qty\n1,Changed,99\n2,Changed too,98\n1000,New,1\n1001,New 2,2\n".write(to: up, atomically: true, encoding: .utf8)
        let upPlan = plan(up, table: "copy", mode: .upsert, keys: ["id"], targets: ["id", "name", "qty"])
        let upDry = run(upPlan, dry: true)
        let upRun = run(upPlan)
        let after = rowsOf(path, "copy")
        check(upDry?.inserted == 2 && upDry?.updated == 2 && upRun?.inserted == 2 && upRun?.updated == 2 && after.count == 9
              && after.first == "1|'Changed'|1.5|99|'a'|X'00FF10'" && after.last == "1001|'New 2'|NULL|2|NULL|NULL",
              "upsert: exactly the expected rows changed and added (\(upRun.map { "\($0.inserted)/\($0.updated)" } ?? "-"))")

        // Update: a key the table does not have is reported, not inserted.
        let upd = root.appendingPathComponent("update.csv")
        try? "id;name\n1;Again\n5000;Nope\n".write(to: upd, atomically: true, encoding: .utf8)
        var semi = CSVImportSettings(); semi.delimiter = ";"
        let u = run(plan(upd, table: "copy", mode: .update, keys: ["id"], targets: ["id", "name"], settings: semi))
        check(u?.updated == 1 && u?.notFound == 1 && u?.issues.first?.line == 3 && rowsOf(path, "copy").count == 9 && rowsOf(path, "copy").first?.contains("'Again'") == true,
              "update: one row updated, the unknown key listed with its line (\(u.map { "\($0.updated) \($0.notFound) \($0.error ?? "")" } ?? "-"))")

        // A failing row rolls everything back in one transaction; commit-every goes on past it.
        let bad = root.appendingPathComponent("bad.csv")
        try? "id,name\n2000,a\n2001,\n2002,c\n".write(to: bad, atomically: true, encoding: .utf8)
        let before = rowsOf(path, "copy")
        let t1 = run(plan(bad, table: "copy", targets: ["id", "name"]))
        check(t1?.rolledBack == true && t1?.error?.contains("2–4") == true && rowsOf(path, "copy") == before,
              "transaction: a failing row rolls everything back (\(t1?.error ?? "no error"))")
        let t2 = run(plan(bad, table: "copy", targets: ["id", "name"], one: false, every: 1))
        check(t2?.inserted == 2 && t2?.failed == 1 && t2?.issues.first?.line == 3 && rowsOf(path, "copy").count == before.count + 2,
              "commit every N: the failing row is listed with its line, the others stay")
        let conv = root.appendingPathComponent("conv.csv")
        try? "id,qty\n3000,1\n3001,x\n".write(to: conv, atomically: true, encoding: .utf8)
        let t3 = run(plan(conv, table: "copy", targets: ["id", "qty"]))
        check(t3?.rolledBack == true && t3?.issues.first?.line == 3 && !rowsOf(path, "copy").contains { $0.hasPrefix("3000|") },
              "transaction: a cell that does not convert stops the import before anything stays")

        // Cancel: an export leaves no file, an import in a transaction leaves no row.
        let cancelled = BackupCounters(); cancelled.cancel()
        let (r4, gone) = export(ExportOptions(), "cancelled.csv", counters: cancelled)
        check(r4?.cancelled == true && !fm.fileExists(atPath: gone.path) && !fm.fileExists(atPath: MongoTransfer.partialURL(for: gone).path),
              "cancel: a cancelled export leaves no file")
        try? "old".write(to: gone, atomically: true, encoding: .utf8)
        _ = export(ExportOptions(), "cancelled.csv", counters: cancelled)
        check((try? String(contentsOf: gone, encoding: .utf8)) == "old", "cancel: a file that was there keeps its contents")
        let ic = BackupCounters(); ic.cancel()
        let t4 = run(plan(bad, table: "copy", targets: ["id", "name"]), counters: ic)
        check(t4?.cancelled == true && t4?.inserted == 0, "cancel: a cancelled import changes nothing")

        // Encodings: the same rows in UTF-16 and Latin-1.
        let u16 = root.appendingPathComponent("u16.csv")
        var bytes: [UInt8] = [0xFF, 0xFE]
        for x in "id,name\n4000,Zoë 😀\n".utf16 { bytes += [UInt8(x & 0xFF), UInt8(x >> 8)] }
        try? Data(bytes).write(to: u16)
        let s16 = CSVSniffer.sniff(CSVImportFile.sample(u16), fileExtension: "csv", columns: columns)
        let l1 = root.appendingPathComponent("l1.csv")
        try? Data(Array("id,name\n4001,Jos".utf8) + [0xE9] + Array("\n".utf8)).write(to: l1)
        let sl = CSVSniffer.sniff(CSVImportFile.sample(l1), fileExtension: "csv", columns: columns)
        let e1 = run(plan(u16, table: "copy", targets: ["id", "name"], settings: s16)), e2 = run(plan(l1, table: "copy", targets: ["id", "name"], settings: sl))
        let rows = rowsOf(path, "copy")
        check(e1?.inserted == 1 && e2?.inserted == 1 && rows.contains { $0.hasPrefix("4000|'Zoë 😀'") } && rows.contains { $0.hasPrefix("4001|'José'") },
              "encodings: UTF-16 and Latin-1 files import as their text")
    }
}
