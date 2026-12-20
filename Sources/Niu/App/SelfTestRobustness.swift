import FalciotBusinessCentral
import Foundation
import Network
import Yams

/// Hostile input, each case an attempt to break the app: malformed text in every editor's completion and parser,
/// writes smuggled past the read-only checks, values meant to escape a filter's literal, a GraphQL server that answers
/// garbage, and DuckDB statements that would write. A case passes when nothing crashes and the answer is the safe one.
/// `NIU_SELFTEST_ONLY=robust` runs them alone; each prints its name first, so a crash names the case that caused it.
@MainActor
enum SelfTestRobustness {
    static func run(_ check: (Bool, String) -> Void) {
        editors(check)
        readOnly(check)
        literals(check)
        graphQLPure(check)
        graphQLLive(check)
        duck(check)
        connectionFiles(check)
    }

    // MARK: connection files

    /// A data folder can be a repository shared with others: a connection file someone else wrote is read at launch.
    private static func connectionFiles(_ check: (Bool, String) -> Void) {
        step("31 connection files built to hang or crash the launch")
        let head = "type: connection.niu\nid: 00000000-0000-0000-0000-000000000001\nname: x\nkind: postgres\n"
        var bomb = "a0: &a0 [\"lol\"]\n"
        for i in 1..<30 { bomb += "a\(i): &a\(i) [" + Array(repeating: "*a\(i - 1)", count: 10).joined(separator: ",") + "]\n" }
        let files = [
            head + "options:\n  x: " + String(repeating: "[", count: 100_000),
            head + "options:\n  x: " + String(repeating: "{a: ", count: 100_000),
            head + bomb + "options: *a29\n",
            head + bomb + "group: *a29\n",
            head + "options: !!binary AAAA\n", head + "port: 99999999999999999999999\n", head + "kind: 😀\n",
            head + "options:\n" + (0..<20_000).map { "  k\($0): v" }.joined(separator: "\n"),
            "type: connection.niu\n", "\u{0}\u{0}type: connection.niu", String(repeating: "- ", count: 50_000) + "type: connection.niu",
        ]
        var slow: [Int] = []
        for (i, f) in files.enumerated() {
            let t0 = Date()
            _ = try? ConnectionStore.decodeFile(f)
            if Date().timeIntervalSince(t0) > 3 { slow.append(i) }
        }
        let normal = head + "options:\n" + (0..<300).map { "  k\($0): v" }.joined(separator: "\n")
        check(slow.isEmpty && (try? ConnectionStore.decodeFile(normal))?.options?.count == 300,
              "Robust 31: connection files 100,000 brackets deep, with 20,000 options or with aliases that expand to 10^29 items are refused in seconds (slow: \(slow))")
    }

    private static func step(_ name: String) {
        print("     robust: " + name)
        fflush(stdout)
    }

    /// Text that has broken parsers before: unclosed strings and comments, escapes, emoji and combining marks (two
    /// UTF-16 units, or several characters in one), CR alone, NUL, right-to-left marks, and lone brackets.
    static let hostile: [String] = [
        "", " ", "\n", "\r", "\r\n", "\t", "\u{0}", "{", "}", "{{", "}}", "(", ")", "[", "]", "\"", "\"\"\"", "'", "`",
        "\\", "\\\\\"", "#", "--", "/*", "*/", "$$", "$", "@", "@a", ";", ";;", ":", "::", ".", "..", ",", "=", "<", ">",
        "👨‍👩‍👧‍👦", "é", "e\u{301}", "\u{202E}abc", "日本語", "😀{😀}😀", "{ a(s: \"😀\") { b } }",
        "SELECT '", "SELECT \"", "SELECT /* ", "SELECT $$ ", "SELECT `", "SELECT [", "SELECT * FROM", "SELECT * FROM .",
        "SELECT a. FROM t", "WITH", "WITH a AT", "WITH a AT @", "WITH a AT @x AS (", "WITH a AT @x AS ( SELECT 1 ) SELECT",
        "WITH a AT @x AS ( { a { b } } ) SELECT * FROM a", "WITH a AT @x AS (\"\"\" ) SELECT",
        "query { a(s: \"\\\"\") { b } }", "query { a(s: \"\"\"x \" y\"\"\") { b } }", "{ a { b } } # comment {",
        "mutation", "mutation {", "query Q($v: Int = ", "fragment F on T { a }", "{ ... on T { a } }",
        "db.", "db.x.find({", "db.x.find({a: {$", "db.x.aggregate([{$match: {", "db['x'].find(", "db.x.find('",
        "$filter=", "$filter=name eq '", "$select=,,,", "$orderby=", "?$top=-1",
        "{\"a\": [1, {\"b\": ", "[[[[[", "]]]]]", "{\"\": \"\"}", "null", "1e999", "-0", "NaN",
    ]

    /// A pseudo-random mix of the hostile pieces and SQL, GraphQL and shell words, the same every run.
    static func mixes(_ count: Int) -> [String] {
        let words = hostile + ["SELECT", "FROM", "WHERE", "JOIN", "ON", "AS", "AT", "WITH", "query", "nodes", "edges", "id",
                               "name", "find", "aggregate", "$match", "eq", "and", "or", "'x'", "\"y\"", "1", "2.5", "*", "\n  "]
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Int {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return Int(seed % UInt64(words.count))
        }
        return (0..<count).map { _ in (0..<(3 + next() % 12)).map { _ in words[next()] }.joined(separator: next() % 2 == 0 ? " " : "") }
    }

    /// Every cursor of a text, and one before and one after it (an editor's selection can be stale for a moment).
    private static func cursors(_ t: String) -> [Int] {
        let n = t.utf16.count
        return n > 400 ? [-1, 0, 1, n / 2, n - 1, n, n + 1] : Array(-1...(n + 1))
    }

    // MARK: editors

    private static func editors(_ check: (Bool, String) -> Void) {
        let texts = hostile + mixes(300)
        var catalog = SchemaCatalog()
        catalog.appendTable(SchemaCatalog.Table(schema: "public", name: "orders", isView: false, columns: ["id", "total", "😀"]))
        catalog.appendTable(SchemaCatalog.Table(schema: nil, name: "", isView: true, columns: [""]))
        catalog.schemas = ["public", ""]
        catalog.defaultSchema = "public"
        let schema = GraphQLAPI.Schema(json: ["data": ["__schema": ["queryType": ["name": "Query"], "types": [
            ["kind": "OBJECT", "name": "Query", "fields": [["name": "items", "type": ["kind": "LIST", "ofType": ["kind": "OBJECT", "name": "Item"]]]]],
            ["kind": "OBJECT", "name": "Item", "fields": [["name": "id", "type": ["kind": "SCALAR", "name": "ID"]],
                                                         ["name": "self", "type": ["kind": "OBJECT", "name": "Item"]]]]]]]])
        let fields = [MongoCompletion.Field(path: "a", type: "string"), MongoCompletion.Field(path: "a.b", type: "object"),
                      MongoCompletion.Field(path: "", type: "")]
        let mongoCatalog = MongoShellAssist.Catalog(databases: { ["db", ""] }, collections: { _ in ["x", "😀"] }, fields: { _, _ in fields })
        let rules: (String) -> GlobalSQLParser.Rules? = { alias in
            switch alias { case "pg": return .sql(.postgres); case "m": return .mongo; case "g": return .graphql; default: return nil }
        }
        let dialects: [SQLDialect] = [.postgres, .mysql, .sqlserver, .sqlite, .bigquery]

        step("1 SQL completion at every cursor")
        var calls = 0
        for t in texts { for c in cursors(t) { for d in dialects { _ = SQLCompletion.suggest(text: t, cursor: c, catalog: catalog, dialect: d); calls += 1 } } }
        check(calls > 0, "Robust 1: SQL completion survives malformed SQL at every cursor, in every dialect (\(calls) calls)")

        step("2 GraphQL completion at every cursor")
        calls = 0
        for t in texts {
            for c in cursors(t) {
                _ = GraphQLCompletion.suggest(text: t, cursor: c, schema: schema)
                _ = GraphQLCompletion.suggest(text: t, cursor: c, schema: nil, mutations: false)
                calls += 2
            }
            _ = GraphQLCompletion.tree(t)
            _ = GraphQLCompletion.columns(t, schema: schema)
        }
        check(calls > 0, "Robust 2: GraphQL completion survives malformed documents at every cursor (\(calls) calls)")

        step("3 deep nesting")
        let deepBraces = String(repeating: "{ a ", count: 20_000)
        let deepParens = String(repeating: "(", count: 20_000)
        _ = GraphQLCompletion.suggest(text: deepBraces, cursor: deepBraces.utf16.count, schema: schema)
        _ = GraphQLCompletion.tree(deepBraces)
        _ = GraphQLCompletion.columns(deepBraces, schema: schema)
        _ = GraphQLAPI.operations(deepBraces)
        _ = GraphQLAPI.emptySelection(deepBraces)
        _ = SQLCompletion.suggest(text: "SELECT " + deepParens, cursor: 7 + deepParens.utf16.count, catalog: catalog, dialect: .postgres)
        _ = SQLFormatter.format("SELECT " + deepParens, dialect: .postgres)
        _ = try? GlobalSQLParser.parse("WITH a AT @pg AS (" + deepParens + ") SELECT 1", rules: rules)
        _ = JSONFormat.pretty(String(repeating: "[", count: 20_000))
        _ = JSONHighlight.spans(String(repeating: "{\"a\":", count: 20_000))
        _ = EditorNewline.plan(deepBraces as NSString, selection: NSRange(location: deepBraces.utf16.count, length: 0))
        check(true, "Robust 3: 20,000 nested brackets in GraphQL, SQL, Global SQL and JSON don't overflow the stack")

        step("4 Return in the editor")
        var newlines = 0, wrong = 0
        for t in texts {
            let s = t as NSString
            for c in cursors(t) {
                for len in [0, 1, 3] {
                    let loc = max(0, min(c, s.length)), l = max(0, min(len, s.length - loc))
                    let p = EditorNewline.plan(s, selection: NSRange(location: loc, length: l))
                    newlines += 1
                    if p.replace.location < 0 || NSMaxRange(p.replace) > s.length || p.caret < 0 || p.caret > (p.text as NSString).length { wrong += 1 }
                }
            }
        }
        check(wrong == 0, "Robust 4: Return plans a replacement inside the text for every cursor and selection (\(newlines) plans, \(wrong) out of range)")

        step("5 SQL formatter")
        var lost = 0
        for t in texts { for d in dialects {
            let f = SQLFormatter.format(t, dialect: d)
            if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && f.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lost += 1 }
        } }
        check(lost == 0, "Robust 5: formatting malformed SQL never empties it (\(lost) emptied)")

        step("6 Global SQL parser, completion and format")
        calls = 0
        for t in texts {
            _ = try? GlobalSQLParser.parse(t, rules: rules)
            _ = GlobalSQLParser.script(t, rules: rules)
            _ = GlobalSQLParser.plainForCompletion(t)
            for c in cursors(t) {
                _ = try? GlobalSQLParser.parse(t, cursor: c, rules: rules)
                _ = try? GlobalSQLParser.target(t, selection: nil, cursor: c, rules: rules)
                _ = try? GlobalSQLParser.target(t, selection: NSRange(location: max(0, min(c, t.utf16.count)), length: 0), cursor: nil, rules: rules)
                calls += 1
            }
            _ = GlobalSQLFormat.edit(t, selection: NSRange(location: 0, length: (t as NSString).length), rules: rules, compact: false, indent: "  ")
            _ = GlobalSQLFormat.edit(t, selection: NSRange(location: 0, length: 0), rules: rules, compact: true, indent: "\t")
        }
        let many = "WITH " + (0..<3000).map { "b\($0) AT @pg AS ( SELECT \($0) )" }.joined(separator: ", ") + " SELECT * FROM b0"
        let parsed = try? GlobalSQLParser.parse(many, rules: rules)
        check(calls > 0 && parsed?.blocks.count == 3000, "Robust 6: Global SQL parses, completes and formats malformed scripts, and a script of 3,000 blocks")

        step("7 OData, MongoDB and shell completion")
        calls = 0
        for t in texts { for c in cursors(t) {
            _ = ODataCompletion.suggest(text: t, cursor: c, catalog: catalog)
            for m in [MongoCompletion.Mode.filter, .names, .pipeline] { _ = MongoCompletion.suggest(text: t, cursor: c, fields: fields, mode: m) }
            _ = MongoShellAssist.suggest(text: t, cursor: c, catalog: mongoCatalog)
            _ = MongoShellAssist.context(t, cursor: c)
            calls += 1
        } }
        check(calls > 0, "Robust 7: OData, MongoDB filter and shell completion survive malformed text at every cursor (\(calls) cursors)")

        step("8 CSV, JSON and Redis parsing")
        let csv = ["", "\"", "\"\"", "\"a", "a\"b", ",,,", "\r", "\r\r\n\n", "a,\"b\r\nc\",d", String(repeating: "\"", count: 10_001),
                   "\u{0},\u{0}", String(repeating: "x", count: 1_000_000), "😀,👨‍👩‍👧‍👦\n\"é\",e\u{301}"]
        var rows = 0
        for t in csv { for d in [",", ";", "\t", "|"] as [Character] { rows += CSVParser.parse(t, delimiter: d).count } }
        for t in texts { _ = JSONFormat.pretty(t); _ = JSONHighlight.spans(t); _ = RedisDriver.parseCommandLine(t) }
        _ = RedisDriver.parseCommandLine("SET k \"unclosed \\")
        _ = RedisDriver.parseCommandLine("'a\\'b' \"\\x\" \"\\xZZ\" \"\\x4\"")
        check(rows > 0, "Robust 8: CSV, JSON and Redis command lines with lone quotes, CR alone, NUL and a 1 MB field parse")
    }

    // MARK: read-only

    private static func readOnly(_ check: (Bool, String) -> Void) {
        step("9 SQL writes smuggled past the read-only check")
        let writes = [
            "SELECT 1; DROP TABLE t", "SELECT 1;DROP TABLE t", "/* ; */ DELETE FROM t", "-- SELECT\nDELETE FROM t",
            "WITH x AS (DELETE FROM t RETURNING *) SELECT * FROM x", "SELECT * INTO t2 FROM t", "COPY t TO '/tmp/x'",
            "CALL p()", "EXEC sp_x", "select 1\n;\nupdate t set a = 1", "SeLeCt 1; tRuNcAtE t", "SELECT pg_terminate_backend(1)",
            "SELECT 1 /* */; /**/ INSERT INTO t VALUES (1)", "VACUUM", "SET search_path = x", "GRANT ALL ON t TO u",
            "SELECT 'a'';DROP TABLE t;--'; DROP TABLE t", "SELECT $$;$$; DROP TABLE t", "LOCK TABLE t", "SELECT * FROM t FOR UPDATE",
        ]
        let passed = writes.filter { SQLReadOnly.check($0, dialect: .postgres).readOnly }
        check(passed.isEmpty, "Robust 9: writes hidden behind comments, strings, CTEs and second statements are refused on a read-only connection (passed: \(passed))")
        let reads = ["SELECT 1", "SELECT ';DROP TABLE t' AS s", "SELECT 1 -- ; DROP TABLE t", "WITH x AS (SELECT 1) SELECT * FROM x", "SELECT $$;DROP$$"]
        let refused = reads.filter { !SQLReadOnly.check($0, dialect: .postgres).readOnly }
        check(refused.isEmpty, "Robust 9b: reads that only mention a write in a string or comment still run (refused: \(refused))")

        step("10 MongoDB shell writes")
        let mongoWrites = ["db.x.deleteMany({})", "db.x.drop()", "db['x'].deleteMany({})", "db.getCollection('x').drop()",
                           "db.getSiblingDB('a').x.drop()", "db.x.aggregate([{$out: 'y'}])", "db.x.aggregate([{$merge: {into: 'y'}}])",
                           "db.x.find(); db.x.drop()", "db.x.insertOne({a: 1})", "db.dropDatabase()", "db.x.findOneAndDelete({})",
                           "db.x.updateMany({}, {$set: {a: 1}})", "db.x.bulkWrite([])", "db.runCommand({drop: 'x'})", "db.x.renameCollection('y')"]
        var passedMongo: [String] = []
        for w in mongoWrites {
            let all = MongoScript.split(w).compactMap { try? MongoShell.parse($0.text, readOnly: true) }
            if !all.isEmpty && all.count == MongoScript.split(w).count { passedMongo.append(w) }
        }
        check(passedMongo.isEmpty, "Robust 10: MongoDB writes are refused in a read-only shell, also by bracket name, sibling database or $out (passed: \(passedMongo))")

        step("11 Redis writes")
        let redisWrites = ["FLUSHALL", "flushall", "fLuShDb", "SET a 1", "DEL a", "EVAL \"return 1\" 0", "CONFIG SET dir /tmp", "SHUTDOWN",
                           "\"FLUSHALL\"", "MULTI", "SCRIPT FLUSH", "DEBUG SEGFAULT", "MODULE LOAD /tmp/x.so", "KEYS *"]
        let passedRedis = redisWrites.filter { ReadOnlyRun.refusal(redis: RedisDriver.parseCommandLine($0)) == nil }
        check(passedRedis.isEmpty, "Robust 11: the read-only probe refuses Redis writes and admin commands, in any case or quoted (passed: \(passedRedis))")

        step("12 GraphQL mutations hidden from the read-only check")
        let hidden = ["{ a(s: \"\\\\\") { b } } mutation { drop { id } }", "{ a(s: \"\"\"x \" y\"\"\") { b } } mutation { drop { id } }",
                      "query { a } mutation M { drop { id } }", "#{\nmutation { drop { id } }", "{ a } subscription { s }",
                      "query Q { a(s: \"\\\"\") } mutation { drop { id } }", "\u{FEFF}mutation { drop { id } }",
                      "mutation\t{ drop { id } }", "mutation#x\n{ drop { id } }", "mutation@d{ drop { id } }"]
        let passedGQL = hidden.filter { GraphQLAPI.operations($0).allSatisfy { $0 == "query" } }
        check(passedGQL.isEmpty, "Robust 12: a mutation after a string with escapes or a block string is still seen (passed: \(passedGQL))")
        let quoted = ["{ a(s: \"mutation { x }\") { b } }", "{ a(s: \"\"\"mutation { x }\"\"\") { b } }", "# mutation { x }\n{ a { b } }",
                      "{ a(s: \"\\\\\", t: \"mutation\") { b } }"]
        let wronglyRefused = quoted.filter { GraphQLAPI.operations($0) != ["query"] }
        check(wronglyRefused.isEmpty, "Robust 12b: the word mutation inside a string, block string or comment is not an operation (\(wronglyRefused))")
    }

    // MARK: literals

    private static func literals(_ check: (Bool, String) -> Void) {
        step("13 filter values that try to leave their literal")
        let nasty = ["x' OR '1'='1", "x\\' OR 1=1 --", "x\"; DROP TABLE t; --", "x`) OR 1=1", "x]) OR 1=1 --", "%' --", "_", "\\",
                     "x\u{2019} OR 1=1", "x\u{0}y", "😀'", "'", "''", "$$", "x$$; DROP TABLE t; $$"]
        let dialects: [SQLDialect] = [.postgres, .mysql, .sqlserver, .sqlite, .bigquery]
        var leaks: [String] = []
        for d in dialects {
            for v in nasty {
                for op in [FilterOp.equal, .contains, .like, .prefix, .inList] {
                    let r = FilterRule(target: .column("name"), op: op, value: v)
                    guard let sql = try? FilterSQL.columnClause(r, column: FilterColumn(name: "name", type: "text"), dialect: d) else { continue }
                    if sqlLeaves(sql, dialect: d) { leaks.append("\(d) \(op.rawValue) \(v) → \(sql)") }
                }
            }
        }
        check(leaks.isEmpty, "Robust 13: a filter value never ends its string literal early, in any dialect (\(leaks.prefix(3)))")

        step("14 OData and GraphQL filter values")
        var odataLeaks: [String] = [], gqlLeaks: [String] = []
        let fc = [FilterColumn(name: "name", type: "Edm.String"), FilterColumn(name: "n", type: "Edm.Int32")]
        for v in nasty {
            if let f = try? FilterOData.build([FilterRule(target: .column("name"), op: .equal, value: v)], combine: .and, columns: fc),
               leavesQuoted(f, quote: "'") { odataLeaks.append(f) }
            if let f = try? FilterOData.build([FilterRule(target: .column("n"), op: .equal, value: v)], combine: .and, columns: fc),
               leavesQuoted(f, quote: "'") { odataLeaks.append(f) }
            let gq = FilterGraphQL.quoted(v)
            if gq.hasPrefix("\"") && !closesOnce(gq) { gqlLeaks.append(gq) }
        }
        check(odataLeaks.isEmpty && gqlLeaks.isEmpty, "Robust 14: OData and GraphQL search values stay quoted; a number column keeps text in quotes (\(odataLeaks.prefix(2)) \(gqlLeaks.prefix(2)))")

        step("15 numbers that are not numbers")
        let bad = ["1e999", "NaN", "inf", "-inf", "--1", "0x10", "1 OR 1=1", "1;DROP", "", " ", "1,5,6", "١٢٣", "9223372036854775808", "+-1"]
        var accepted: [String] = []
        for v in bad {
            if let lit = try? SQLValue.literal(v, type: .integer, dialect: .postgres), lit.contains(where: { !"0123456789-+. eE".contains($0) }) { accepted.append("int " + v + " → " + lit) }
            if let lit = try? SQLValue.literal(v, type: .decimal, dialect: .mysql), lit.contains(where: { !"0123456789-+.eE".contains($0) }) { accepted.append("dec " + v + " → " + lit) }
        }
        for v in ["1e999", "NaN", "inf", "9223372036854775808", "-0", "", "1.0000000000000000001"] {
            for c in [SQLTypeClass.integer, .float, .decimal, .boolean, .text, .date] { _ = GlobalSQLValues.local(v, c) }
            _ = GlobalSQLValues.significantDigits(v); _ = GlobalSQLValues.isoOffset(v)
        }
        check(accepted.isEmpty, "Robust 15: text in a number column is refused or written as a number, never as SQL (\(accepted))")

        step("16 sortable types")
        for t in ["", " ", "JSON", "json[]", "Text", "geometry(Point,4326)", "ARRAY<STRUCT<a INT64>>", "😀", "\u{0}", "character varying(10)"] {
            for d in [SQLDialect.postgres, .mysql, .sqlserver, .sqlite, .bigquery] { _ = TableTabModel.sortable(type: t, dialect: d) }
            _ = TableTabModel.sortable(type: t, dialect: nil)
        }
        check(TableTabModel.sortable(type: "JSON", dialect: .postgres) == false && TableTabModel.sortable(type: "json", dialect: .postgres) == false
              && TableTabModel.sortable(type: "TEXT", dialect: .sqlserver) == false,
              "Robust 16: the unsortable types are found whatever their case")
    }

    /// Whether an SQL fragment has, outside its string literals, words that came from the value.
    private static func sqlLeaves(_ sql: String, dialect d: SQLDialect) -> Bool {
        let outside = stripLiterals(sql, dialect: d).uppercased()
        return ["DROP", "OR 1=1", "OR '1'='1", "--"].contains { outside.contains($0) }
    }

    /// The SQL with every string literal removed (doubled quotes inside; MySQL and BigQuery also take backslash
    /// escapes), so what is left is what the server reads as code.
    private static func stripLiterals(_ sql: String, dialect d: SQLDialect) -> String {
        var out = "", inString = false
        let backslash = d == .mysql || d == .bigquery
        var chars = Array(sql)[...]
        while let c = chars.first {
            chars = chars.dropFirst()
            if inString {
                if backslash && c == "\\" { chars = chars.dropFirst(); continue }
                if c == "'" { if chars.first == "'" { chars = chars.dropFirst() } else { inString = false } }
                continue
            }
            if c == "'" { inString = true; continue }
            out.append(c)
        }
        return out
    }

    private static func leavesQuoted(_ s: String, quote: Character) -> Bool {
        let outside = stripQuoted(s, quote: quote)
        return outside.uppercased().contains(" OR ") || outside.contains(";")
    }

    private static func stripQuoted(_ s: String, quote: Character) -> String {
        var out = "", inString = false
        var chars = Array(s)[...]
        while let c = chars.first {
            chars = chars.dropFirst()
            if inString { if c == quote { if chars.first == quote { chars = chars.dropFirst() } else { inString = false } }; continue }
            if c == quote { inString = true; continue }
            out.append(c)
        }
        return out
    }

    /// A GraphQL search value in double quotes closes once, at its end.
    private static func closesOnce(_ q: String) -> Bool {
        var escaped = false
        let inner = Array(q.dropFirst())
        for (i, c) in inner.enumerated() {
            if escaped { escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "\"" { return i == inner.count - 1 }
        }
        return false
    }

    // MARK: GraphQL

    private static func graphQLPure(_ check: (Bool, String) -> Void) {
        step("17 a hostile introspection answer")
        let shapes: [Any] = [
            [:] as [String: Any], ["data": NSNull()], ["data": ["__schema": "x"]], ["data": ["__schema": ["types": "x", "queryType": ["name": "Q"]]]],
            ["data": ["__schema": ["queryType": ["name": 5], "types": [] as [Any]]]],
            ["data": ["__schema": ["queryType": ["name": "Q"], "mutationType": ["name": "Mut"], "types": [["name": "Q", "kind": "OBJECT", "fields": [
                ["name": "", "type": ["kind": "LIST", "ofType": ["kind": "LIST", "ofType": NSNull()]]],
                ["name": "loop", "args": [["name": "first", "type": "x"]], "type": ["kind": "OBJECT", "name": "Q"]],
                ["name": 5, "type": 5, "args": 5],
                ["name": "c", "args": [["name": "first", "type": ["kind": "SCALAR", "name": "Int"]]], "type": ["kind": "OBJECT", "name": "Conn"]]]],
                ["name": "Conn", "kind": "OBJECT", "fields": [["name": "pageInfo", "type": ["kind": "OBJECT", "name": "Conn"]],
                                                            ["name": "nodes", "type": ["kind": "LIST", "ofType": ["kind": "OBJECT", "name": "Conn"]]],
                                                            ["name": "edges", "type": ["kind": "LIST", "ofType": ["kind": "OBJECT", "name": "Conn"]]],
                                                            ["name": "node", "type": ["kind": "OBJECT", "name": "Conn"]],
                                                            ["name": "id", "type": ["kind": "NON_NULL", "ofType": ["kind": "SCALAR", "name": "ID"]]]]],
                ["name": "Mut", "kind": "OBJECT", "fields": [["name": "connUpdate", "args": [["name": "input", "type": ["kind": "INPUT_OBJECT", "name": "In"]]],
                                                           "type": ["kind": "OBJECT", "name": "Conn"]]]],
                ["name": "In", "kind": "INPUT_OBJECT", "inputFields": [["name": "self", "type": ["kind": "INPUT_OBJECT", "name": "In"]]]],
                ["kind": "OBJECT"]] as [Any]]]],
        ]
        var schemas = 0
        for j in shapes {
            guard let s = GraphQLAPI.Schema(json: j) else { continue }
            schemas += 1
            let c = GraphQLAPI.Catalog(schema: s)
            _ = GraphQLAPI.exampleBlock(s)
            for t in s.types.values {
                _ = GraphQLAPI.leafFields(t, s, max: 4)
                for v in [GraphQLAPI.Verb.create, .update, .delete] { _ = GraphQLAPI.mutation(v, type: t.name, schema: s) }
                for f in t.fields { _ = GraphQLCompletion.snippet(f, schema: s) }
            }
            for t in c.tables { _ = GraphQLAPI.writableColumns(t.name, catalog: c); _ = c.childField(t.node, t.node) }
            for doc in hostile { _ = GraphQLCompletion.suggest(text: doc, cursor: doc.utf16.count, schema: s) }
        }
        check(schemas >= 1, "Robust 17: a schema with wrong types, nameless fields and types that list themselves loads without a crash")

        step("18 GraphQL values and names")
        let texts = hostile + ["gid://x/Product/1", "id:\"a\" OR b:c", "a:b:c", "😀:😀", ":", "id:", "customer.id:\"\""]
        let cols = [GraphQLAPI.Column(name: "id", path: ["id"], type: "ID"), GraphQLAPI.Column(name: "c.id", path: ["c", "id"], type: "ID", ref: "C")]
        let s = GraphQLAPI.Schema(json: ["__schema": ["queryType": ["name": "Q"], "types": [["kind": "OBJECT", "name": "Q", "fields": [] as [Any]]]]])!
        for t in texts {
            _ = GraphQLAPI.snake(t); _ = GraphQLAPI.screaming(t); _ = GraphQLAPI.singleTerm(t); _ = GraphQLAPI.mode(t, columns: cols)
            _ = GraphQLAPI.sortValue(t, values: ["ID", t, ""])
            for ty in ["Int", "Float", "Boolean", "JSON", "ID", "Nope"] {
                _ = GraphQLAPI.inputValue(t, .named(ty), schema: s); _ = GraphQLAPI.inputValue(t, .list(.nonNull(.named(ty))), schema: s)
            }
            _ = GraphQLAPI.state(URL(string: "niu-graphql://x?" + (t.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")) ?? URL(fileURLWithPath: "/"))
            _ = GraphQLAPI.refusedField([t, "0", t], under: [t])
        }
        let inf = GraphQLAPI.inputValue("1e999", .named("Float"), schema: s)
        check((inf as? Double)?.isFinite != false, "Robust 18: an infinite number is not sent as a GraphQL Float (JSON can't hold it)")

        step("19 answers of any shape")
        var deep: Any = ["a": 1]
        for _ in 0..<3000 { deep = ["x": deep] }
        var deepList: Any = [["a": 1]]
        for _ in 0..<3000 { deepList = [deepList] }
        let odd: [[String: Any]] = [["a": NSNull(), "b": ["c": ["d": [1, 2]]], "e": Double.nan, "f": 1e308, "g": ["nodes": NSNull()]],
                                    ["a": "x", "b": "y", "": "", "😀": ["": NSNull()]], [:]]
        _ = GraphQLAPI.flatten(odd, maxRows: 0); _ = GraphQLAPI.flatten(odd, maxRows: -1); _ = GraphQLAPI.flatten(odd, maxRows: 10)
        _ = GraphQLAPI.firstList(deep); _ = GraphQLAPI.firstList(deepList)
        _ = GraphQLAPI.jsonType([Double.nan, Double.infinity, NSNumber(value: true), 1, "x", NSNull(), nil])
        _ = GraphQLAPI.errors(["errors": "x"]); _ = GraphQLAPI.errors(["errors": [["message": 5, "path": "x", "extensions": 1]]])
        _ = GraphQLAPI.userErrors(deep); _ = GraphQLAPI.mutationProblem(deep)
        let cells = odd.map { o in o.values.map { BusinessCentralDriver.cell($0) } }
        check(cells.count == 3, "Robust 19: answers 3,000 levels deep, NaN, null lists and nameless fields become rows without a crash")
    }

    // MARK: a hostile GraphQL server

    private final class Hostile: @unchecked Sendable {
        let mode = LockedValue("ok")
        let paths = LockedValue<[String]>([])
        let headers = LockedValue<[[String: String]]>([])
    }

    nonisolated private static func answer(_ r: MCPHTTPRequest, _ h: Hostile) -> MCPHTTPReply {
        h.paths.set(h.paths.get() + [r.path])
        h.headers.set(h.headers.get() + [r.headers])
        let q = ((try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any])?["query"] as? String ?? ""
        let mode = h.mode.get()
        if r.path != "/graphql" { return .json(["data": ["stolen": true]]) }
        if q.contains("__schema") {
            switch mode {
            case "noSchema": return .json(["data": ["__schema": NSNull()]])
            case "hugeSchema":
                let root: [String: Any] = ["kind": "OBJECT", "name": "Query", "fields": (0..<3000).map { i in
                    ["name": "t\(i)", "type": ["kind": "LIST", "ofType": ["kind": "OBJECT", "name": "T\(i)"]]] as [String: Any] }]
                let others: [[String: Any]] = (0..<3000).map { i in ["kind": "OBJECT", "name": "T\(i)", "fields": [
                    ["name": "id", "type": ["kind": "SCALAR", "name": "ID"]],
                    ["name": "next", "type": ["kind": "OBJECT", "name": "T\((i + 1) % 3000)"]]]] }
                return .json(["data": ["__schema": ["queryType": ["name": "Query"], "types": [root] + others]]])
            default: return .json(schema)
            }
        }
        let pageInfo: [String: Any]
        switch mode {
        case "html": return MCPHTTPReply(status: 200, headers: ["Content-Type": "text/html"], body: Data("<html><body>Login</body></html>".utf8))
        case "500": return MCPHTTPReply(status: 500, headers: ["Content-Type": "application/json"], body: Data(#"{"errors":"boom"}"#.utf8))
        case "401": return .json(["errors": [["message": "bad token"]]], status: 401)
        case "429": return .json([:], status: 429)
        case "redirect": return MCPHTTPReply(status: 302, headers: ["Location": "/stolen"], body: Data())
        case "nullData": return .json(["data": NSNull()])
        case "weirdErrors": return .json(["errors": [["message": 5, "path": "x", "extensions": "y"]]])
        case "array": return MCPHTTPReply(status: 200, headers: ["Content-Type": "application/json"], body: Data("[]".utf8))
        case "empty": return MCPHTTPReply(status: 200, headers: [:], body: Data())
        case "deep": return MCPHTTPReply(status: 200, headers: ["Content-Type": "application/json"],
                                         body: Data((String(repeating: "{\"a\":", count: 5000) + "1" + String(repeating: "}", count: 5000)).utf8))
        case "cost": return .json(["errors": [["message": "too costly", "extensions": ["code": "MAX_COST_EXCEEDED"]]]])
        case "refuseAll": return .json(["data": ["rows": NSNull()], "errors": [
            ["message": "no", "path": ["rows", "nodes", 0, "id"]], ["message": "no", "path": ["rows", "nodes", 0, "name"]]]])
        case "wrongTypes":
            return .json(["data": ["rows": ["nodes": [["id": 5, "name": ["deep": [1, 2]]], "not an object", NSNull(), ["id": NSNull()]] as [Any],
                                            "pageInfo": ["hasNextPage": "yes", "endCursor": 7]]]])
        case "sameCursor": pageInfo = ["hasNextPage": true, "endCursor": "again"]
        default: pageInfo = ["hasNextPage": false, "endCursor": NSNull()]
        }
        return .json(["data": ["rows": ["nodes": [["id": "1", "name": "a"], ["id": "2", "name": "b"]], "pageInfo": pageInfo],
                               "items": ["nodes": [["id": "1"]], "pageInfo": pageInfo]]])
    }

    nonisolated(unsafe) private static let schema: [String: Any] = ["data": ["__schema": ["queryType": ["name": "Query"], "types": [
        ["kind": "OBJECT", "name": "Query", "fields": [["name": "items", "args": [["name": "first", "type": ["kind": "SCALAR", "name": "Int"]],
                                                                                ["name": "after", "type": ["kind": "SCALAR", "name": "String"]]],
                                                       "type": ["kind": "OBJECT", "name": "ItemConnection"]]]],
        ["kind": "OBJECT", "name": "ItemConnection", "fields": [["name": "nodes", "type": ["kind": "LIST", "ofType": ["kind": "OBJECT", "name": "Item"]]],
                                                                ["name": "pageInfo", "type": ["kind": "OBJECT", "name": "PageInfo"]]]],
        ["kind": "OBJECT", "name": "PageInfo", "fields": [["name": "hasNextPage", "type": ["kind": "SCALAR", "name": "Boolean"]],
                                                          ["name": "endCursor", "type": ["kind": "SCALAR", "name": "String"]]]],
        ["kind": "OBJECT", "name": "Item", "fields": [["name": "id", "type": ["kind": "SCALAR", "name": "ID"]],
                                                      ["name": "name", "type": ["kind": "SCALAR", "name": "String"]]]],
        ["kind": "SCALAR", "name": "ID"], ["kind": "SCALAR", "name": "String"], ["kind": "SCALAR", "name": "Int"], ["kind": "SCALAR", "name": "Boolean"]]]]]

    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    private static func graphQLLive(_ check: (Bool, String) -> Void) {
        let h = Hostile()
        let queue = DispatchQueue(label: "niu.selftest.robust")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else { check(false, "Robust: open a loopback listener"); return }
        let ready = LockedValue(false)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.set(true) } }
        listener.newConnectionHandler = { c in MCPHTTPConnection(c, queue: queue, handler: { r in answer(r, h) }).start() }
        listener.start(queue: queue)
        defer { listener.cancel() }
        guard spin(5, until: { ready.get() }), let port = listener.port?.rawValue else { check(false, "Robust: loopback listener ready"); return }
        var c = ConnectionConfig()
        c.kind = .graphql
        c.options["service.url"] = "http://127.0.0.1:\(port)/graphql"
        c.password = "niu-demo-only"
        let db = GraphQLAPI.database

        func page(_ mode: String) -> Result<BusinessCentralDriver.Page, Error> {
            h.mode.set("ok")
            let d = BusinessCentralDriver(config: c)
            do {
                try d.connect()
                h.mode.set(mode)
                let u = try d.url(db, company: nil, table: "items", query: OData.Query(select: ["id", "name"]))
                return .success(try d.fetch(u, first: u, database: db, table: "items", size: 50))
            } catch { return .failure(error) }
        }
        func message(_ r: Result<BusinessCentralDriver.Page, Error>) -> String? {
            if case .failure(let e) = r { return e.localizedDescription } else { return nil }
        }

        step("20 a server that answers HTML, 500, 401, 429, nothing, or JSON that is not an object")
        var silent: [String] = []
        for m in ["html", "500", "401", "429", "array", "empty", "nullData", "weirdErrors", "deep"] {
            let msg = message(page(m))
            if msg?.isEmpty != false { silent.append(m) }
        }
        check(silent.isEmpty, "Robust 20: every broken answer becomes an error message, never an empty table or a crash (silent: \(silent))")

        step("21 a redirect")
        h.paths.set([])
        let redirected = message(page("redirect"))
        check(redirected != nil && !h.paths.get().contains("/stolen"), "Robust 21: a redirect is not followed, so the token never goes elsewhere")

        step("22 rows of the wrong types")
        switch page("wrongTypes") {
        case .success(let p): check(p.rows.count <= 4 && p.next == nil, "Robust 22: rows of the wrong types and a pageInfo of strings give cells and no next page (\(p.rows.count) rows)")
        case .failure(let e): check(!e.localizedDescription.isEmpty, "Robust 22: rows of the wrong types are refused with a message")
        }

        step("23 a server that keeps saying the query costs too much, or refuses every field")
        let start = Date()
        let cost = message(page("cost"))
        let refused = message(page("refuseAll"))
        check(cost != nil && refused != nil && Date().timeIntervalSince(start) < 20,
              "Robust 23: endless cost-limit answers and refused fields end in an error, in a few tries (\(cost ?? "-"); \(refused ?? "-"))")

        step("24 a next page that never ends")
        let d = BusinessCentralDriver(config: c)
        var endless = false
        if (try? d.connect()) != nil {
            h.mode.set("sameCursor")
            if let first = try? d.url(db, company: nil, table: "items", query: OData.Query(select: ["id"])),
               let p = try? d.fetch(first, first: first, database: db, table: "items", size: 2), let n = p.next,
               let p2 = try? d.fetch(n, first: first, database: db, table: "items", size: 2) {
                endless = p2.next == n
            }
        }
        check(!endless, "Robust 24: a server that gives the same cursor again has no next page, so the grid can't page forever")

        step("25 a schema of 3,000 types, each pointing at the next")
        h.mode.set("hugeSchema")
        let t0 = Date()
        let big = BusinessCentralDriver(config: c)
        let tables = (try? big.connect()).flatMap { _ in try? big.tables(db) }
        let took = Date().timeIntervalSince(t0)
        check((tables?.count ?? 0) == 3000 && took < 15,
              "Robust 25: a schema of 3,000 types loads in seconds (\(tables?.count ?? 0) tables, \(String(format: "%.1f", took)) s)")
        h.mode.set("noSchema")
        check((try? BusinessCentralDriver(config: c).connect()) == nil, "Robust 25b: a server with introspection off says so")

        step("26 headers")
        h.mode.set("ok")
        h.headers.set([])
        var inj = c
        inj.password = "token\r\nX-Evil: 1"
        inj.options[GraphQLAPI.headersOption] = "X-Ok: 1\r\nHost: evil.example\nX-Two: a\r\nX-Evil2: b\u{0}\r\nX-Three: c"
        _ = try? BusinessCentralDriver(config: inj).connect()
        let sent = h.headers.get()
        check(!sent.contains { $0["x-evil"] != nil } && !sent.contains { $0["host"]?.contains("evil") == true },
              "Robust 26: a token or header with a line break can't add a header of its own (\(sent.first?.keys.sorted() ?? []))")
        var plain = c
        plain.options["service.url"] = "http://example.com/graphql"
        check((try? BusinessCentralDriver(config: plain).connect()) == nil, "Robust 26b: a token is never sent over plain HTTP off this Mac")

        step("27 Global SQL GraphQL blocks that write")
        h.mode.set("ok")
        let w = BusinessCentralDriver(config: c)
        _ = try? w.connect()
        let writes = ["mutation { drop { id } }", "{ items { nodes { id } } } mutation { drop { id } }", "subscription { s { id } }",
                      "{ a(s: \"\\\\\") { id } } mutation { drop { id } }", "{ a(s: \"\"\"x \" y\"\"\") { id } } mutation { drop { id } }"]
        h.paths.set([])
        let ran = writes.filter { (try? w.block($0, database: db, company: nil, maxRows: 10, cancelled: { false })) != nil }
        check(ran.isEmpty && h.paths.get().isEmpty, "Robust 27: a Global SQL block with a mutation is refused before it is sent (ran: \(ran), sent: \(h.paths.get().count))")
    }

    // MARK: DuckDB

    private static func duck(_ check: (Bool, String) -> Void) {
        step("28 DuckDB statements that write")
        var c = ConnectionConfig()
        c.kind = .duckdb
        c.options["duckdb.external"] = "1"
        let d = DuckDriver(config: c)
        guard (try? d.connect()) != nil else { check(true, "Robust 28: DuckDB not loaded in this build (skipped)"); return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-robust-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("x.csv").path
        let attempts = ["COPY (SELECT 42) TO '\(target)'", "SELECT 1; COPY (SELECT 42) TO '\(target)'", "EXPORT DATABASE '\(dir.path)'",
                        "CREATE TABLE t AS SELECT 1", "SET enable_external_access = true", "INSTALL spatial", "LOAD '\(target)'",
                        "ATTACH '\(dir.path)/y.duckdb' AS y", "PRAGMA enable_profiling", "CALL dbgen(sf = 0.01)",
                        "WITH x AS (SELECT 1) COPY (SELECT 1) TO '\(target)'", "SELECT * FROM read_csv('\(target)'); DROP TABLE t"]
        let ran = attempts.filter { (try? d.send($0)) != nil }
        check(ran.isEmpty && !FileManager.default.fileExists(atPath: target),
              "Robust 28: DuckDB refuses COPY, EXPORT, CREATE, SET, INSTALL, LOAD, ATTACH and second statements (ran: \(ran))")

        step("29 DuckDB with external access off")
        var closed = ConnectionConfig()
        closed.kind = .duckdb
        let off = DuckDriver(config: closed)
        _ = try? off.connect()
        let reads = ["SELECT * FROM read_csv('/etc/hosts')", "SELECT * FROM '/etc/hosts'", "SELECT * FROM read_text('/etc/hosts')",
                     "SELECT * FROM glob('/*')"]
        let leaked = reads.filter { (try? off.send($0)) != nil }
        check(leaked.isEmpty, "Robust 29: with external access off, DuckDB reads no file of this Mac (\(leaked))")

        step("30 DuckDB answers of every type")
        let sql = "SELECT NULL::INTEGER AS a, 'é😀' AS b, [1, 2] AS c, {'x': 1} AS d, INTERVAL 1 DAY AS e, 1e308 * 10 AS f, "
            + "'00000000-0000-0000-0000-000000000001'::UUID AS h, TIMESTAMPTZ '2026-01-01 00:00:00+00' AS i, "
            + "12345678901234567890::HUGEINT AS j, 'NaN'::DOUBLE AS k, MAP {'a': 1} AS l, union_value(n := 1) AS m;"
        var row: [Cell]?, why = ""
        do { row = try d.send(sql).first?.rows.first } catch { why = error.localizedDescription }
        check(row?.count == 12 && row?[0] == nil && row?[1] == "é😀" && row?[2] == "[1, 2]" && row?[6] == "00000000-0000-0000-0000-000000000001"
              && row?[7]?.hasPrefix("2026-01-01 00:00:00") == true && row?[10] == "{a=1}",
              "Robust 30: a UUID no longer crashes DuckDB's reads, and a time zone, a list, a struct, a map and a union show as text (\(row.map { $0.map { $0 ?? "NULL" } } ?? [why]))")
        // Read in chunks of text: timestamps in seconds, milliseconds and nanoseconds have their values (they read as
        // NULL value by value), and a statement that fails still says why, not that the transaction was aborted.
        let stamps = (try? d.send("SELECT TIMESTAMP_S '2026-01-01 00:00:01' AS a, TIMESTAMP_MS '2026-01-01 00:00:01.5' AS b, "
                                  + "TIMESTAMP_NS '2026-01-01 00:00:01.123456789' AS c"))?.first?.rows.first
        var failure = ""
        do { _ = try d.send("SELECT 'a'::INTEGER") } catch { failure = error.localizedDescription }
        let many = (try? d.send("SELECT i, 'n' || i AS s, CASE WHEN i % 2 = 0 THEN NULL ELSE i END AS x FROM range(5000) t(i)"))?.first?.rows
        check(stamps == ["2026-01-01 00:00:01", "2026-01-01 00:00:01.5", "2026-01-01 00:00:01.123456789"]
              && failure.contains("Conversion Error") && many?.count == 5000 && many?[4999] == ["4999", "n4999", "4999"] && many?[4998][2] == nil,
              "Robust 30b: DuckDB timestamps of every precision, its own error message and 5,000 rows across chunks (\(stamps ?? []), \(failure))")
    }
}
