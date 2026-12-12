import Foundation

/// Checks of the MongoDB JSON view, table, paste, import and export (part of `--selftest`).
///
/// Pure part (no server): Extended JSON of every BSON type written and read back, paste detection (array, one document,
/// NDJSON; relaxed and canonical Extended JSON, shell syntax), the splitter's errors, the date fast path against the
/// formatter, CSV writing and reading (quotes, line breaks in cells, BOM, CRLF, ragged rows), type inference, header
/// paths, the table and the JSON view's layout.
///
/// Live part, with `NIU_MONGO_TEST=1` or `NIU_TLS_TEST=1` and `NIU_MONGO_URL` (or
/// `NIU_TLS_MONGO_URL`): paste with an `_id` conflict, export → import round trips in CSV, JSON and NDJSON with every
/// type, a cancelled or failed export leaving no file, and a cursor export of 25,000 documents. Everything goes into the
/// database `niu_test_transfer`, dropped at the end (and at the start, in case a previous run was killed).
enum SelfTestMongo {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        ejson(check)
        paste(check)
        dates(check)
        csv(check)
        table(check)
        layout(check)
        shellScript(check)
        let env = ProcessInfo.processInfo.environment
        if env["NIU_MONGO_TEST"] == "1" || env["NIU_TLS_TEST"] == "1",
           let url = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"] {
            live(url, dir, check)
        }
    }

    // MARK: shell script

    /// The shell tab's text: comments, blank lines, several commands, the command under the cursor, located errors.
    @MainActor
    static func shellScript(_ check: (Bool, String) -> Void) {
        let starter = MongoShellModel.starter
        let s1 = MongoScript.split(starter)
        check(s1.map(\.text) == ["show collections"], "shell: the text a new tab starts with is one runnable command (\(s1.map(\.text)))")
        let s2 = MongoScript.split("// Supported: show dbs, use <db>\nshow collections")
        check(s2.map(\.text) == ["show collections"] && s2.first?.line == 2, "shell: a leading // comment line is ignored, the command is on line 2")
        let src = "/* a\n   b */\nshow dbs;  use shop\n\n\ndb.orders.find({ status: 'paid' // trailing\n})\n  .sort({ total: -1 })\n  .limit(5); db.orders.countDocuments()\n"
        let s3 = MongoScript.split(src)
        let squeezed = s3.map { $0.text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        check(squeezed == ["show dbs", "use shop", "db.orders.find({ status: 'paid' }) .sort({ total: -1 }) .limit(5)", "db.orders.countDocuments()"],
              "shell: commands split on ; and line breaks; a call chained on the next line and brackets across lines stay one command (\(squeezed))")
        check(s3.map(\.line) == [3, 3, 6, 9], "shell: each command knows its line (\(s3.map(\.line)))")
        let quoted = MongoScript.split("db.notes.find({ url: 'http://x.example/a;b' }); db.notes.find({ t: \"/* no */\" })")
        check(quoted.count == 2 && quoted[0].text.contains("'http://x.example/a;b'") && quoted[1].text.contains("\"/* no */\""),
              "shell: // /* and ; inside quotes are text, not comments or separators")
        // The command under the cursor (no selection) and a selection over two commands.
        let ns = src as NSString
        let inFind = ns.range(of: ".sort").location
        check(MongoScript.commands(in: src, selection: NSRange(location: inFind, length: 0)).first?.text.hasPrefix("db.orders.find") == true,
              "shell: the cursor inside a multi-line command picks that whole command")
        let atEnd = MongoScript.commands(in: src, selection: NSRange(location: ns.length, length: 0))
        check(atEnd.map(\.text) == ["db.orders.countDocuments()"], "shell: the cursor after the last command runs it")
        let both = MongoScript.commands(in: src, selection: ns.range(of: "show dbs;  use"))
        check(both.map(\.text) == ["show dbs", "use shop"], "shell: a selection runs every command it touches")
        check(MongoScript.split("  \n// only a comment\n/* and */ ;;\n").isEmpty, "shell: comments, blank lines and stray ; alone are no command")
        // Errors say where they are, briefly.
        let cmd = MongoScript.split("// x\nshow colections").first!
        let e1 = MongoScript.located(String(format: L("Unknown “show %@”."), "colections") + " " + MongoShell.helpHint, cmd)
        check(e1.hasPrefix(String(format: L("Line %d · %@: %@"), 2, "show colections", "")) && !e1.contains("getSiblingDB"),
              "shell: an error names its line and command and leaves the long list to help (\(e1))")
        let multi = MongoScript.split("show dbs\ndb.orders.find({ a: 1,\n  b: })").last!
        let e2 = MongoScript.located("Unexpected '}' at line 2, column 6", multi)
        check(e2.hasPrefix(String(format: L("Line %d, column %d · %@: %@"), 3, 6, "db.orders.find({ a: 1,", "")), "shell: a parser error points at the line and column in the editor (\(e2))")
    }

    // MARK: sample values

    /// Same value, doubles compared bit for bit (so -0.0 and NaN payloads count).
    static func same(_ a: BSON, _ b: BSON) -> Bool {
        switch (a, b) {
        case let (.double(x), .double(y)): return x.bitPattern == y.bitPattern || (x.isNaN && y.isNaN)
        case let (.document(x), .document(y)): return same(x, y)
        case let (.array(x), .array(y)): return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
        default: return a == b
        }
    }

    static func same(_ a: BSONDocument, _ b: BSONDocument) -> Bool {
        a.count == b.count && zip(a.elements, b.elements).allSatisfy { $0.key == $1.key && same($0.value, $1.value) }
    }

    /// The first field that differs, for the failure message.
    static func difference(_ a: BSONDocument, _ b: BSONDocument) -> String {
        for e in a.elements where !(b[e.key].map { same(e.value, $0) } ?? false) {
            return "\(e.key): \(MongoEJSON.compact(e.value)) vs \(b[e.key].map { MongoEJSON.compact($0) } ?? "missing")"
        }
        for e in b.elements where a[e.key] == nil { return "\(e.key): missing vs \(MongoEJSON.compact(e.value))" }
        return "same"
    }

    static let oid = ObjectId(hex: "65a1b2c3d4e5f60718293a4b")!

    /// A document with every BSON type the driver reads, and the edges of each.
    static func everyType(_ id: Int32 = 1) -> BSONDocument {
        BSONDocument([
            ("_id", .int32(id)),
            ("string", .string("quote \" backslash \\ newline \n tab \t é 漢字 🙂 \u{2028} \u{0001}")),
            ("emptyString", .string("")),
            ("int32", .int32(-2_147_483_648)),
            ("int32max", .int32(2_147_483_647)),
            ("int64small", .int64(42)),
            ("int64", .int64(9_007_199_254_740_993)),
            ("int64min", .int64(Int64.min)),
            ("double", .double(1.5)),
            ("doubleWhole", .double(3)),
            ("doubleTiny", .double(5e-324)),
            ("doubleBig", .double(1.7976931348623157e308)),
            ("negZero", .double(-0.0)),
            ("nan", .double(.nan)),
            ("inf", .double(.infinity)),
            ("negInf", .double(-.infinity)),
            ("decimal", .decimal128(Decimal128Text.parse("1234567890.123456789")!)),
            ("decimalNeg", .decimal128(Decimal128Text.parse("-0.00010")!)),
            ("true", .bool(true)),
            ("false", .bool(false)),
            ("null", .null),
            ("oid", .objectId(oid)),
            ("date", .datetime(1_706_695_200_123)),
            ("date1969", .datetime(-1)),
            ("date1600", .datetime(-11_676_096_000_000)),
            ("date9999", .datetime(253_402_300_799_999)),
            ("dateFar", .datetime(253_402_300_800_000)),
            ("dateBC", .datetime(-62_198_755_200_000)),
            ("bin0", .binary(0, Data([0, 1, 2, 255]))),
            ("bin2", .binary(2, Data("old".utf8))),
            ("uuid", .binary(4, Data((0..<16).map { UInt8($0) }))),
            ("md5", .binary(5, Data(repeating: 0xAB, count: 16))),
            ("user", .binary(0x80, Data())),
            ("timestamp", .timestamp(1_706_695_200, 7)),
            ("regex", .regex("^a\"b\\d+$", "im")),
            ("code", .javascript("function () { return \"x\"; }")),
            ("minKey", .minKey),
            ("maxKey", .maxKey),
            ("undefined", .undefined),
            ("emptyDoc", .document(BSONDocument())),
            ("emptyArray", .array([])),
            ("nested", .document(BSONDocument([("a", .document(BSONDocument([("b", .array([.int32(1), .document(BSONDocument([("c", .null)]))]))]))),
                                               ("dotted.key", .string("x")), ("$dollar", .int32(1))]))),
            ("mixed", .array([.int32(1), .string("two"), .double(3.5), .objectId(oid), .datetime(0), .array([.bool(true)])])),
        ])
    }

    // MARK: Extended JSON

    private static func ejson(_ check: (Bool, String) -> Void) {
        let d = everyType()
        for (label, text) in [("pretty", MongoEJSON.pretty(d)), ("compact", MongoEJSON.compact(d))] {
            do {
                let back = try MongoJSON.parseDocument(text)
                check(same(d, back), "ejson \(label): every BSON type reads back the same (\(difference(d, back)))")
            } catch { check(false, "ejson \(label): reads back (\(error))") }
        }
        let c = MongoEJSON.compact(d)
        check(!c.contains("\n") && !c.contains("\u{2028}"), "ejson compact: one line (newlines and U+2028 escaped)")
        check(c.contains("\"int64\":{\"$numberLong\":\"9007199254740993\"}"), "ejson: Int64 kept as $numberLong")
        check(c.contains("\"int64small\":{\"$numberLong\":\"42\"}"), "ejson: a small Int64 stays Int64")
        check(c.contains("\"doubleWhole\":3.0"), "ejson: a whole double keeps its fraction")
        check(c.contains("\"date\":{\"$date\":\"2024-01-31T10:00:00.123Z\"}"), "ejson: a date as ISO text")
        check(c.contains("\"date1969\":{\"$date\":{\"$numberLong\":\"-1\"}}"), "ejson: a date before 1970 as $numberLong")
        check(c.contains("\"oid\":{\"$oid\":\"65a1b2c3d4e5f60718293a4b\"}"), "ejson: ObjectId as $oid")
        check(c.contains("\"uuid\":{\"$binary\":{\"base64\":\"AAECAwQFBgcICQoLDA0ODw==\",\"subType\":\"04\"}}"), "ejson: binary with base64 and subType")
        check(c.contains("\"nan\":{\"$numberDouble\":\"NaN\"}"), "ejson: NaN as $numberDouble")
        check(c.contains("\"decimal\":{\"$numberDecimal\":\"1234567890.123456789\"}"), "ejson: Decimal128 as $numberDecimal")
        // A page as an array, and back.
        let docs = (1...5).map { everyType(Int32($0)) }
        do {
            let p = try MongoPaste.parse(MongoEJSON.array(docs))
            check(p.shape == .array && p.docs.count == 5 && zip(docs, p.docs).allSatisfy { same($0, $1) }, "ejson: a page copied as an array pastes back the same 5 documents")
        } catch { check(false, "ejson: page round trip (\(error))") }
        check(MongoEJSON.array([]) == "[]", "ejson: an empty page is []")
        // Each element of an export written one at a time is what the whole array writes.
        let joined = "[\n" + docs.map(MongoEJSON.arrayElement).joined(separator: ",\n") + "\n]"
        check(joined == MongoEJSON.array(docs), "ejson: the export's streamed array is the same text as the whole array")
        check(copyText(of: .string("a\nb")) == "a\nb" && copyText(of: .objectId(oid)) == "{\"$oid\":\"65a1b2c3d4e5f60718293a4b\"}",
              "copy value: a string as it is, other values as Extended JSON")
    }

    // MARK: paste

    private static func paste(_ check: (Bool, String) -> Void) {
        func parsed(_ s: String) -> MongoPaste.Parsed? { try? MongoPaste.parse(s) }
        func error(_ s: String) -> String {
            do { _ = try MongoPaste.parse(s); return "" } catch { return error.localizedDescription }
        }
        let canonical = """
        {"_id": {"$oid": "65a1b2c3d4e5f60718293a4b"}, "i": {"$numberInt": "5"}, "l": {"$numberLong": "9"},
         "d": {"$numberDouble": "1.5"}, "nd": {"$numberDouble": "-Infinity"}, "dec": {"$numberDecimal": "1.10"},
         "at": {"$date": {"$numberLong": "-1000"}}, "b": {"$binary": {"base64": "AQI=", "subType": "04"}},
         "legacy": {"$binary": "AQI=", "$type": "00"}, "ts": {"$timestamp": {"t": 1, "i": 2}},
         "re": {"$regularExpression": {"pattern": "x", "options": "i"}}, "min": {"$minKey": 1}, "u": {"$undefined": true}}
        """
        if let p = parsed(canonical), let d = p.docs.first {
            let want = BSONDocument([
                ("_id", .objectId(oid)), ("i", .int32(5)), ("l", .int64(9)), ("d", .double(1.5)), ("nd", .double(-.infinity)),
                ("dec", .decimal128(Decimal128Text.parse("1.10")!)), ("at", .datetime(-1000)), ("b", .binary(4, Data([1, 2]))),
                ("legacy", .binary(0, Data([1, 2]))), ("ts", .timestamp(1, 2)), ("re", .regex("x", "i")), ("min", .minKey),
                ("u", .undefined),
            ])
            check(p.shape == .single && same(d, want), "paste: canonical Extended JSON reads every wrapper (\(difference(want, d)))")
        } else { check(false, "paste: canonical Extended JSON (\(error(canonical)))") }
        let shell = "{ _id: ObjectId('65a1b2c3d4e5f60718293a4b'), at: ISODate('2024-01-31T10:00:00Z'), n: NumberLong(5), s: 'it\\'s', x: 1, }"
        if let d = parsed(shell)?.docs.first {
            check(d["_id"] == .objectId(oid) && d["at"] == .datetime(1_706_695_200_000) && d["n"] == .int64(5) && d["s"] == .string("it's"),
                  "paste: shell syntax (ObjectId, ISODate, NumberLong, single quotes, trailing comma)")
        } else { check(false, "paste: shell syntax (\(error(shell)))") }
        check(parsed("[{\"a\":1},{\"a\":2},]").map { $0.shape == .array && $0.docs.count == 2 } == true, "paste: a JSON array (trailing comma allowed)")
        check(parsed("  {\"a\": 1}\n").map { $0.shape == .single } == true, "paste: one document")
        check(parsed("\u{FEFF}{\"a\":1}\r\n{\"a\":2}\r\n\r\n{\"a\":3}").map { $0.shape == .lines && $0.docs.count == 3 } == true,
              "paste: NDJSON with a BOM, CRLF and a blank line")
        check(parsed("{\n  \"a\": 1\n}\n\n{\n  \"a\": 2\n}").map { $0.shape == .lines && $0.docs.count == 2 } == true,
              "paste: indented documents one after another")
        check(parsed("{\"a\":1},{\"a\":2}").map { $0.docs.count == 2 } == true, "paste: documents separated by commas")
        check(parsed("[{\"s\":\"] } [ { ,\"}]")?.docs.first?["s"] == .string("] } [ { ,"), "paste: brackets inside strings are text")
        check(error("") == L("The clipboard has no text."), "paste: empty text says so")
        check(error("[]") == L("There are no documents in the text."), "paste: an empty array says there is nothing")
        check(error("[{\"a\":1}").contains("]"), "paste: an array not closed (\(error("[{\"a\":1}")))")
        check(error("{\"a\":1}\n{\"b\":\n").contains("2"), "paste: a document not closed names its line (\(error("{\"a\":1}\n{\"b\":\n")))")
        check(error("{\"a\":1}\n{\"b\":\"x}\n").contains("2"), "paste: an unterminated string names its line")
        check(error("[{\"a\":1},,{\"a\":2}]").contains("1"), "paste: an empty array element is refused")
        check(error("[{\"a\":1}] x").contains("1"), "paste: text after the closing ] is refused")
        check(error("{\"a\":1}\n42\n").contains("2"), "paste: a value that is not a document names its number (\(error("{\"a\":1}\n42\n")))")
        check(error("{\"a\":1}\n{\"b\": nope}\n").contains("line 2") || error("{\"a\":1}\n{\"b\": nope}\n").contains("2"),
              "paste: a bad document names its line")
        check(error("}") != "", "paste: an unbalanced bracket is refused")
        // Fed a byte at a time, the splitter finds the same values.
        let text = "[\n  {\"a\": \"x,y\"},\n  {\"b\": [1, 2, {\"c\": \"]\"}]}\n]"
        var whole = JSONValueSplitter(), bytewise = JSONValueSplitter()
        var a: [JSONValueSplitter.Value] = [], b: [JSONValueSplitter.Value] = []
        try? whole.feed(text.utf8, into: &a); try? whole.finish(into: &a)
        for c in text.utf8 { try? bytewise.feed([c], into: &b) }
        try? bytewise.finish(into: &b)
        check(a.count == 2 && a.map(\.bytes) == b.map(\.bytes) && a.map(\.line) == [2, 3] && b.map(\.line) == [2, 3],
              "paste: the splitter fed a byte at a time finds the same documents and lines")
    }

    // MARK: dates

    private static func dates(_ check: (Bool, String) -> Void) {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var gen = SystemRandomNumberGenerator()
        var bad: [String] = []
        for i in 0..<3000 {
            let ms = Int64.random(in: -11_676_096_000_000...253_402_300_799_999, using: &gen)
            guard var s = MongoJSON.isoString(ms: ms) else { bad.append("no text for \(ms)"); continue }
            if i % 3 == 1 { s = String(s.dropLast(5)) + "Z" }                      // no fraction
            if i % 3 == 2 { s = String(s.dropLast(3)) + "Z" }                      // one digit of fraction
            let fast = MongoJSONParser.fastISODate(s)
            let slow: Int64? = {
                if let d = f.date(from: s) { return Int64((d.timeIntervalSince1970 * 1000).rounded()) }
                let g = ISO8601DateFormatter()
                g.timeZone = TimeZone(identifier: "UTC")
                g.formatOptions = [.withInternetDateTime]
                return g.date(from: s).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
            }()
            if fast == nil || fast != slow { bad.append("\(s): \(String(describing: fast)) vs \(String(describing: slow))") }
        }
        check(bad.isEmpty, "dates: the fast ISO path gives the formatter's milliseconds over 3,000 random dates 1600–9999 \(bad.prefix(3))")
        check(MongoJSONParser.fastISODate("2023-02-29T00:00:00Z") == nil && MongoJSONParser.fastISODate("2024-02-29T00:00:00Z") != nil
              && MongoJSONParser.fastISODate("1599-12-31T23:59:59Z") == nil && MongoJSONParser.fastISODate("2024-01-31T10:00:00+01:00") == nil,
              "dates: the fast path refuses impossible days, years before 1600 and offsets (the formatter handles those)")
        check(MongoJSONParser.parseDate("2024-01-31T11:00:00+01:00") == 1_706_695_200_000, "dates: an offset still reads through the formatter")
    }

    // MARK: CSV

    private static func rows(_ text: String, delimiter: Character = ",", chunk: Int = 1 << 20) -> (rows: [[CSVRowReader.Field]], lines: [Int], blank: Int, error: String?) {
        var r = CSVRowReader(delimiter: delimiter)
        var out: [CSVRowReader.Row] = []
        let bytes = Array(text.utf8)
        var i = 0
        while i < bytes.count { r.feed(bytes[i..<min(i + chunk, bytes.count)], into: &out); i += chunk }
        do { try r.finish(into: &out) } catch { return (out.map(\.fields), out.map(\.line), r.blankLines, error.localizedDescription) }
        return (out.map(\.fields), out.map(\.line), r.blankLines, nil)
    }

    private static func csv(_ check: (Bool, String) -> Void) {
        func q(_ s: String) -> CSVRowReader.Field { CSVRowReader.Field(text: s, quoted: true) }
        func u(_ s: String) -> CSVRowReader.Field { CSVRowReader.Field(text: s, quoted: false) }
        let hostile = "\u{FEFF}name,note,n\r\n\"Smith, J.\",\"said \"\"hi\"\"\r\nand left\",1\r\n\r\nplain,,2\r\n\"\",x\r\nlast,\"q\",3"
        let whole = rows(hostile)
        let want: [[CSVRowReader.Field]] = [
            [u("name"), u("note"), u("n")],
            [q("Smith, J."), q("said \"hi\"\r\nand left"), u("1")],
            [u("plain"), u(""), u("2")],
            [q(""), u("x")],
            [u("last"), q("q"), u("3")],
        ]
        check(whole.error == nil && whole.rows == want, "csv: BOM, CRLF, quotes, doubled quotes, a line break in a cell, a ragged row, no final newline")
        check(whole.lines == [1, 2, 5, 6, 7] && whole.blank == 1, "csv: rows keep their first line number; the blank line is counted (\(whole.lines), \(whole.blank))")
        let bytewise = rows(hostile, chunk: 1)
        check(bytewise.rows == want && bytewise.lines == whole.lines, "csv: the reader fed a byte at a time reads the same rows")
        check(rows("a,b\rc,d\r").rows == [[u("a"), u("b")], [u("c"), u("d")]], "csv: CR line ends")
        check(rows("a;\"b;c\"\n", delimiter: ";").rows == [[u("a"), q("b;c")]], "csv: another delimiter")
        check(rows("a,\"open\n").error != nil, "csv: a quoted cell never closed is an error (\(rows("a,\"open\n").error ?? "none"))")
        check(rows("\u{FEFF}").rows.isEmpty && rows("").rows.isEmpty, "csv: an empty file (or only a BOM) has no rows")
        var latin = CSVRowReader(delimiter: ",")
        var lr: [CSVRowReader.Row] = []
        latin.feed([0x63, 0x61, 0x66, 0xE9, 0x0A], into: &lr)   // "café" in Windows-1252
        try? latin.finish(into: &lr)
        check(lr.first?.fields.first?.text == "café" && latin.nonUTF8Cells == 1, "csv: a cell that is not UTF-8 reads as Windows-1252 and is counted")

        // Writing.
        check(MongoCSV.field("a,b", delimiter: ",") == "\"a,b\"" && MongoCSV.field("say \"x\"", delimiter: ",") == "\"say \"\"x\"\"\""
              && MongoCSV.field("l1\nl2", delimiter: ",") == "\"l1\nl2\"" && MongoCSV.field("", delimiter: ",", emptyString: true) == "\"\""
              && MongoCSV.field("plain", delimiter: ";") == "plain" && MongoCSV.field("a;b", delimiter: ";") == "\"a;b\"",
              "csv: fields quoted as RFC 4180 says, an empty string as \"\"")
        var cols = MongoCSV.Columns(startingWith: ["_id"])
        let r1 = cols.row(BSONDocument([("_id", .int32(1)), ("a", .document(BSONDocument([("b", .int32(2)), ("c", .array([.int32(1)]))])))]))
        let r2 = cols.row(BSONDocument([("_id", .int32(2)), ("z", .string("")), ("a", .document(BSONDocument([("b", .null)])))]))
        check(cols.names == ["_id", "a.b", "a.c", "z"], "csv: nested fields become dotted columns, in the order they appear (\(cols.names))")
        let line1 = MongoCSV.line(r1, width: cols.names.count, delimiter: ","), line2 = MongoCSV.line(r2, width: cols.names.count, delimiter: ",")
        check(line1 == "1,2,[1],\r\n" && line2 == "2,null,,\"\"\r\n", "csv: an array as JSON text, null as null, a missing field empty, an empty string \"\" (\(line1.debugDescription) \(line2.debugDescription))")

        // Reading back.
        let o = MongoCSV.ImportOptions()
        let header = try? MongoCSV.headerPaths(["_id", "a.b", "a.c", "z", "w"])
        if let h = header, let doc = try? MongoCSV.document(paths: h.paths, row: [u("1"), u("2"), u("[1]"), q(""), u("")], options: o) {
            let want = BSONDocument([("_id", .int32(1)), ("a", .document(BSONDocument([("b", .int32(2)), ("c", .array([.int32(1)]))]))), ("z", .string(""))])
            check(same(doc, want), "csv: dotted columns become nested fields; a quoted empty cell is an empty string; an empty cell is left out (\(difference(want, doc)))")
            var asNull = o; asNull.empty = .null
            check((try? MongoCSV.document(paths: h.paths, row: [u("1")], options: asNull))?["w"] == .null, "csv: empty cells as null when asked")
            var asText = o; asText.empty = .emptyString
            check((try? MongoCSV.document(paths: h.paths, row: [u("1")], options: asText))?["w"] == .string(""), "csv: empty cells as empty strings when asked")
            check((try? MongoCSV.document(paths: h.paths, row: [u("1"), u(""), u(""), u(""), u(""), u("extra")], options: o)) == nil,
                  "csv: a row with more filled cells than the header is an error, not cut")
            check((try? MongoCSV.document(paths: h.paths, row: [u("1"), u(""), u(""), u(""), u(""), u("")], options: o)) != nil,
                  "csv: trailing empty extra cells are ignored")
            var noTypes = o; noTypes.detectTypes = false
            check((try? MongoCSV.document(paths: h.paths, row: [u("1"), u("true")], options: noTypes))?["_id"] == .string("1"), "csv: without type detection every cell is a string")
        } else { check(false, "csv: header paths") }
        check((try? MongoCSV.headerPaths(["a", "a.b"])) == nil, "csv: a column that is both a value and a parent is refused")
        check((try? MongoCSV.headerPaths(["a..b"])) == nil, "csv: an empty part in a dotted column is refused")
        check((try? MongoCSV.headerPaths(["x", "x", " ", ""]))?.names == ["x", "x_2", "field3", "field4"], "csv: repeated and blank column names get unique names")

        // Inference.
        let cases: [(String, BSON)] = [
            ("42", .int32(42)), ("-7", .int32(-7)), ("3000000000", .int64(3_000_000_000)), ("007", .string("007")),
            ("99999999999999999999", .string("99999999999999999999")), ("+34", .string("+34")), ("1.5", .double(1.5)),
            ("2.0", .double(2)), ("-0.0", .double(-0.0)), ("1e3", .double(1000)), ("1.", .string("1.")), ("NaN", .double(.nan)),
            ("-Infinity", .double(-.infinity)), ("TRUE", .bool(true)), ("false", .bool(false)), ("null", .null), ("Null", .string("Null")),
            ("65a1b2c3d4e5f60718293a4b", .objectId(oid)), ("2024-01-31T10:00:00.123Z", .datetime(1_706_695_200_123)),
            ("2024-01-31T11:00:00+01:00", .datetime(1_706_695_200_000)), ("2024-01-31", .string("2024-01-31")),
            ("{\"a\":{\"$numberLong\":\"5\"}}", .document(BSONDocument([("a", .int64(5))]))), ("[1,\"x\"]", .array([.int32(1), .string("x")])),
            ("{not json", .string("{not json")), ("hello", .string("hello")), ("12:30", .string("12:30")),
        ]
        let wrong = cases.filter { !same(MongoCSV.infer($0.0), $0.1) }.map { "\($0.0) → \(MongoEJSON.compact(MongoCSV.infer($0.0)))" }
        check(wrong.isEmpty, "csv: type inference (numbers, leading zeros, booleans, null, ObjectId, dates, JSON) \(wrong)")
        // Every cell type written and read back.
        let d = everyType()
        var c2 = MongoCSV.Columns()
        let cells = c2.row(d)
        let text = MongoCSV.headerLine(c2.names, delimiter: ",") + MongoCSV.line(cells, width: cells.count, delimiter: ",")
        let back = rows(text)
        if back.rows.count == 2, let h = try? MongoCSV.headerPaths(back.rows[0].map(\.text)), let doc = try? MongoCSV.document(paths: h.paths, row: back.rows[1], options: o) {
            let changed = Self.csvChanges(d, doc)
            check(changed.isEmpty, "csv: every type written and read back as the CSV rules say \(changed)")
        } else { check(false, "csv: every type written and read back") }
    }

    /// Fields of `a` that came back from CSV other than the documented CSV rules allow: an Int64 in the Int32 range comes
    /// back Int32, Decimal128 comes back Double, an empty object is `{}` (read back as an empty object).
    static func csvChanges(_ a: BSONDocument, _ b: BSONDocument) -> [String] {
        var out: [String] = []
        var la: [(path: String, value: BSON)] = [], lb: [(path: String, value: BSON)] = []
        MongoCSV.flatten(a, into: &la)
        MongoCSV.flatten(b, into: &lb)
        let mb = Dictionary(lb.map { ($0.path, $0.value) }, uniquingKeysWith: { x, _ in x })
        for (p, v) in la {
            guard let w = mb[p] else { out.append("\(p) missing"); continue }
            var expected = v
            switch v {
            case .int64(let i) where Int64(Int32.min)...Int64(Int32.max) ~= i: expected = .int32(Int32(i))
            case .decimal128(let bytes): expected = .double(Double(Decimal128Text.toString(bytes)) ?? .nan)
            default: break
            }
            if !same(expected, w) { out.append("\(p): \(MongoEJSON.compact(v)) → \(MongoEJSON.compact(w))") }
        }
        if la.count != lb.count { out.append("\(la.count) fields → \(lb.count)") }
        return out
    }

    // MARK: table

    private static func table(_ check: (Bool, String) -> Void) {
        let docs = [
            BSONDocument([("name", .string("a")), ("_id", .int32(1)), ("address", .document(BSONDocument([("city", .string("Girona")), ("geo", .document(BSONDocument([("lat", .double(42))])))]))), ("n", .null)]),
            BSONDocument([("_id", .int32(2)), ("address", .string("unknown")), ("tags", .array([.string("x")])), ("at", .datetime(0))]),
            BSONDocument([("_id", .int32(3)), ("address", .document(BSONDocument([("zip", .string("17001"))])))]),
        ]
        let t = MongoTable.build(docs, flattened: [], version: 1, sorted: ("name", false))
        check(t.grid.columns.map(\.name) == ["_id", "name", "address", "n", "tags", "at"], "table: _id first, then fields in the order they first appear (\(t.grid.columns.map(\.name)))")
        check(t.grid.rows[1][1] == "" && t.grid.kinds[1][1] == .missing && t.grid.rows[0][3] == "null" && t.grid.kinds[0][3] == .null,
              "table: a missing field is empty, null is written null")
        check(t.grid.kinds[0][2] == .container && t.grid.rows[1][5] == "1970-01-01T00:00:00.000Z" && t.grid.kinds[1][5] == .date,
              "table: objects as a short preview, dates as ISO text")
        check(t.grid.sorted == GridSort(column: 1, ascending: false), "table: the sorted column is marked in the header")
        check(t.flattenable == [2], "table: a column with objects can be flattened")
        let f = MongoTable.build(docs, flattened: [["address"]], version: 2, sorted: nil)
        check(f.grid.columns.map(\.name) == ["_id", "name", "address", "address.city", "address.geo", "address.zip", "n", "tags", "at"],
              "table: flattening one level keeps the column for values that are not objects (\(f.grid.columns.map(\.name)))")
        check(f.grid.rows[0][2] == "" && f.grid.rows[1][2] == "unknown" && f.grid.rows[0][3] == "Girona" && f.grid.kinds[0][4] == .container,
              "table: flattened values go to their own columns; deeper objects stay one cell")
        let f2 = MongoTable.build(docs, flattened: [["address"], ["address", "geo"]], version: 3, sorted: nil)
        check(f2.grid.columns.map(\.name).contains("address.geo.lat"), "table: a flattened column can be flattened again")
        let wide = BSONDocument((0..<700).map { ("f\($0)", BSON.int32(Int32($0))) })
        let w = MongoTable.build([wide], flattened: [], version: 4, sorted: nil)
        check(w.grid.columns.count == MongoTable.maxColumns && w.hiddenColumns == 200, "table: at most 500 columns, the rest counted")
        // Speed: 3,000 documents of 60 fields.
        func field(_ k: Int, _ i: Int) -> (String, BSON) {
            let v: BSON
            switch k % 3 {
            case 0: v = .string("text \(i)")
            case 1: v = .double(Double(i) / 7)
            default: v = .document(BSONDocument([("x", .int32(Int32(i)))]))
            }
            return ("k\(k)", v)
        }
        let many: [BSONDocument] = (0..<3000).map { i in
            var pairs: [(String, BSON)] = [("_id", .objectId(ObjectId()))]
            for k in 0..<60 { pairs.append(field(k, i)) }
            return BSONDocument(pairs)
        }
        let start = Date()
        let big = MongoTable.build(many, flattened: [], version: 5, sorted: nil)
        let took = Date().timeIntervalSince(start)
        check(big.grid.rows.count == 3000 && took < 3, "table: 3,000 documents × 61 fields built in \(String(format: "%.2f", took)) s (off the main thread)")
    }

    // MARK: JSON view layout

    private static func layout(_ check: (Bool, String) -> Void) {
        let docs = [everyType(1), BSONDocument([("_id", .objectId(oid)), ("list", .array((0..<12).map { .int32(Int32($0)) }))])]
        let l = EJSONLayout.make(docs)
        check(l.text == MongoEJSON.array(docs), "json view: the text shown is the text copied")
        check(l.lineStarts.count == l.text.split(separator: "\n", omittingEmptySubsequences: false).count, "json view: one line start per line")
        check(l.documentLines.count == 2 && l.document(atLine: l.documentLines[1] + 1) == 1 && l.document(atLine: 0) == nil,
              "json view: lines map to their document")
        let ns = l.text as NSString
        var foldsOK = true
        for (i, f) in l.folds.enumerated() {
            guard let f else { continue }
            let open = ns.substring(with: NSRange(location: l.lineStarts[i] + f.prefixEnd - 1, length: 1))
            let close = ns.substring(with: NSRange(location: l.lineStarts[f.endLine] + f.suffixStart, length: 1))
            if !((open == "{" && close == "}") || (open == "[" && close == "]")) || (open == "[") != f.isArray { foldsOK = false }
        }
        check(foldsOK && l.folds[0]?.depth == 0 && l.folds[l.documentLines[0]]?.document == 0, "json view: every fold opens and closes on a bracket")
        let tokensOK = l.tokens.allSatisfy { Int($0.start) + Int($0.length) <= l.length }
            && l.tokens.contains { $0.kind == .objectId } && l.tokens.contains { $0.kind == .date } && l.tokens.contains { $0.kind == .key }
        check(tokensOK && l.length == ns.length, "json view: colour runs lie inside the text (UTF-16 offsets, emoji included)")
        let pathLine = l.linePaths.firstIndex(of: "nested.a.b") ?? -1
        check(pathLine > 0 && ns.substring(with: NSRange(location: l.lineStarts[pathLine], length: l.lineLength(pathLine))).contains("\"b\""),
              "json view: a line knows its field path")
        check(l.documentIDs == ["1", oid.hex], "json view: collapsed documents show their _id")

        // Laid out document by document at once and joined: the same layout as one pass, to the offset.
        let several = [everyType(1), BSONDocument([("_id", .int32(7))]), docs[1], everyType(2), BSONDocument([("_id", .int32(8)), ("e", .document(BSONDocument()))])]
        let one = EJSONLayout.makeInOnePass(several), joined = EJSONLayout.make(several)
        func same(_ a: EJSONLayout.Fold?, _ b: EJSONLayout.Fold?) -> Bool {
            guard let a, let b else { return a == nil && b == nil }
            return a.endLine == b.endLine && a.prefixEnd == b.prefixEnd && a.suffixStart == b.suffixStart && a.count == b.count
                && a.isArray == b.isArray && a.depth == b.depth && a.document == b.document
        }
        let sameTokens = one.tokens.count == joined.tokens.count
            && zip(one.tokens, joined.tokens).allSatisfy { $0.start == $1.start && $0.length == $1.length && $0.kind == $1.kind }
        check(one.text == joined.text && one.length == joined.length && one.lineStarts == joined.lineStarts && sameTokens
              && one.folds.count == joined.folds.count && zip(one.folds, joined.folds).allSatisfy(same)
              && one.linePaths.elementsEqual(joined.linePaths) && one.documentLines == joined.documentLines && one.documentIDs == joined.documentIDs,
              "json view: documents laid out at once and joined give the layout of one pass (text, lines, colours, folds, paths)")
        let asciiDocs = [BSONDocument([("_id", .int32(1)), ("a", .string("x"))]), BSONDocument([("_id", .int32(2)), ("b", .array([.int32(1), .document(BSONDocument([("c", .null)]))]))])]
        for (what, list) in [("ASCII", asciiDocs), ("with emoji and accents", several)] {
            let view = EJSONLayout.makeForView(list), plain = EJSONLayout.makeInOnePass(list)
            let shown = (view.text ?? EJSONLayout.textStore(view.layout.text)) as String
            check(shown == plain.text && view.layout.length == (shown as NSString).length && view.layout.lineStarts == plain.lineStarts,
                  "json view: the text kept for the view (\(what)) is the text of one pass, offsets included")
        }
        check(MongoJSON.quote("plain text", "\"") == "\"plain text\"" && MongoJSON.quote("a\"b\\c\nd\u{2028}", "\"") == "\"a\\\"b\\\\c\\nd\\u2028\""
              && MongoJSON.quote("l'eau", "'") == "'l\\'eau'" && MongoJSON.quote("café ✓", "\"") == "\"café ✓\"",
              "json: quoting escapes what needs it and copies the rest as it is")
    }

    // MARK: live

    @MainActor
    private final class Ref<T> {
        var value: T?
    }

    private final class Box {
        var results: [(Bool, String)] = []
        var done = false
        func check(_ ok: Bool, _ what: String) { results.append((ok, "mongo live: " + what)) }
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    static let testDB = "niu_test_transfer"

    @MainActor
    private static func live(_ url: String, _ dir: URL, _ check: (Bool, String) -> Void) {
        let box = Box()
        var c = ConnectionConfig()
        c.name = "selftest mongo transfer"
        c.kind = .mongo
        c.options["mongo.uri"] = url
        let session = DBSession(config: c)
        let files = dir.appendingPathComponent("mongo-transfer", isDirectory: true)
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        Task { @MainActor in
            do {
                try await session.connect()
                guard let d = session.mongo else { throw DBError("no MongoDB driver") }
                _ = try? await session.perform { try d.dropDatabase(testDB) }
                await liveChecks(session, d, files, box)
            } catch { box.check(false, "connect and run (\(error.localizedDescription))") }
            // Always dropped, also after a failure above.
            if let d = session.mongo {
                let name = testDB
                let left = try? await session.perform { () -> [String] in
                    try d.dropDatabase(name)
                    return try d.listDatabases().map(\.name)
                }
                box.check(left.map { !$0.contains(name) } ?? false, "the test database \(name) is dropped at the end")
                box.check(left.map { !$0.contains(ScreenshotRunner.mongoShopDB) } ?? false, "no screenshot database (\(ScreenshotRunner.mongoShopDB)) is left on the server")
            }
            box.done = true
        }
        if !spin(900, until: { box.done }) { box.check(false, "finished within 15 minutes") }
        session.close()
        for (ok, what) in box.results { check(ok, what) }
    }

    /// The shell tab on the server: its starter text runs as it is, a comment line before a command, several commands
    /// with Run All, aliases, a trailing ; and (), and an error located on its line.
    @MainActor
    private static func liveShell(_ s: DBSession, _ d: MongoDriver, _ box: Box) async {
        func runShell(_ text: String, all: Bool = true) async -> MongoShellModel {
            let m = MongoShellModel(session: s, driver: d, db: testDB, text: text)
            m.run(all: all)
            let end = Date().addingTimeInterval(20)
            while m.running && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
            return m
        }
        let starter = await runShell("")
        box.check(starter.error == nil && starter.docs.contains { $0["name"] == .string("types") },
                  "shell live: a new tab's text runs as it is and lists the collections (\(starter.error ?? "\(starter.docs.count) rows"))")
        let comment = await runShell("// Supported: show dbs, show collections, use <db>, db.<coll>.find/…\nshow collections")
        box.check(comment.error == nil && comment.docs.contains { $0["name"] == .string("types") }, "shell live: a comment line before show collections is ignored (\(comment.error ?? "ok"))")
        let several = await runShell("show databases;\nshow tables;\nuse \(testDB)\ndb.types.find({})\n  .sort({ _id: -1 })\n  .limit(2);")
        box.check(several.error == nil && several.docs.count == 2 && several.docs.first?["_id"] == .int32(3) && several.notice != nil,
                  "shell live: Run All runs every command; aliases, ; and a chained call over lines work; the last result is shown (\(several.error ?? "\(several.docs.count) docs"))")
        let paren = await runShell("show collections();")
        box.check(paren.error == nil && !paren.docs.isEmpty, "shell live: show collections(); is accepted (\(paren.error ?? "ok"))")
        let bad = await runShell("show dbs\n// two\nshow colections\nshow dbs")
        box.check(bad.error?.hasPrefix(String(format: L("Line %d · %@: %@"), 3, "show colections", "")) == true && bad.error?.contains("getSiblingDB") == false,
                  "shell live: an error stops the run and names line 3 and its command, without the long list (\(bad.error ?? "no error"))")
        let help = await runShell("help")
        box.check(help.output?.contains("show collections") == true, "shell live: help lists the supported commands")
    }

    @MainActor
    private static func liveChecks(_ s: DBSession, _ d: MongoDriver, _ files: URL, _ box: Box) async {
        let db = testDB
        let fm = FileManager.default
        func all(_ coll: String) async throws -> [BSONDocument] {
            try await s.perform { try d.find(db: db, coll: coll, filter: BSONDocument(), projection: nil, sort: BSONDocument([("_id", .int32(1))]), skip: 0, limit: 0) }
        }
        func leftovers() -> [String] {
            ((try? fm.contentsOfDirectory(atPath: files.path)) ?? []).filter { $0.contains("niu-partial") || $0.contains("niu-rows") }
        }
        do {
            // Custom page: skip 3, limit 1 of ten documents sorted by _id is the 4th one.
            _ = try await s.perform { try d.insert(db: db, coll: "paging", docs: (1...10).map { BSONDocument([("_id", .int32(Int32($0)))]) }) }
            let page = try await s.perform {
                try d.find(db: db, coll: "paging", filter: BSONDocument(), projection: nil, sort: BSONDocument([("_id", .int32(1))]), skip: 3, limit: 1)
            }
            box.check(page.count == 1 && page.first?["_id"]?.intValue == 4, "a page of 1 document at offset 3 is the 4th one (\(page.map { $0["_id"]?.intValue ?? -1 }))")
            // Every type, three documents.
            let source = (1...3).map { everyType(Int32($0)) }
            _ = try await s.perform { try d.insert(db: db, coll: "types", docs: source) }
            let stored = try await all("types")
            box.check(stored.count == 3 && same(stored[0], source[0]), "every BSON type stored and read back (\(stored.first.map { difference(source[0], $0) } ?? "none"))")
            await liveShell(s, d, box)

            // Paste: one _id already there fails and is reported; the others go in.
            _ = try await s.perform { try d.insert(db: db, coll: "paste", docs: [BSONDocument([("_id", .int32(2)), ("old", .bool(true))])]) }
            let pasted = try MongoPaste.parse(MongoEJSON.array(source))
            let p1 = MongoTransferProgress(title: "paste")
            let r1 = await MongoTransfer.insert(session: s, driver: d, db: db, collection: "paste", docs: pasted.docs, newIDs: false, progress: p1)
            box.check(r1.total == 3 && r1.inserted == 2 && r1.failed == 1 && r1.failures.first?.place.contains("2") == true
                      && r1.failures.first?.message.contains("E11000") == true,
                      "paste: an _id already in the collection fails and is named, the others are inserted (\(r1.inserted) of \(r1.total); \(r1.failures.first.map { "\($0.place): \($0.message)" } ?? "no failure"))")
            let p2 = MongoTransferProgress(title: "paste")
            let r2 = await MongoTransfer.insert(session: s, driver: d, db: db, collection: "paste", docs: pasted.docs, newIDs: true, progress: p2)
            let pasteCount = try await s.perform { try d.count(db: db, coll: "paste", filter: BSONDocument()) }
            box.check(r2.inserted == 3 && r2.failed == 0 && pasteCount == 6, "paste: with new _ids every document is inserted (\(pasteCount) in the collection)")
            let back = try await all("paste")
            box.check(back.contains { same($0, source[0]) }, "paste: a pasted document is stored with every type intact")

            // Export → import round trips.
            for format in MongoExportFormat.allCases {
                let url = files.appendingPathComponent("types.\(format.fileExtension)")
                var o = MongoExportOptions()
                o.format = format
                o.bom = format == .csv
                let pe = MongoTransferProgress(title: "export")
                let ex = await MongoTransfer.export(session: s, driver: d, query: MongoQuerySpec(db: db, collection: "types"), options: o, to: url, progress: pe)
                guard case .finished = ex.ending else { box.check(false, "export \(format.rawValue): \(ex.ending)"); continue }
                let head = (try? FileHandle(forReadingFrom: url)).flatMap { h in defer { try? h.close() }; return try? h.read(upToCount: 3) } ?? Data()
                if format == .csv { box.check(head == Data([0xEF, 0xBB, 0xBF]), "export csv: starts with the byte order mark when asked") }
                let target = "rt_\(format.rawValue)"
                let pi = MongoTransferProgress(title: "import")
                let fmt: MongoTransfer.ImportFormat = format == .csv ? .csv(MongoCSV.ImportOptions()) : .json
                let im = await MongoTransfer.importFile(session: s, driver: d, db: db, collection: target, url: url, format: fmt, newIDs: false, progress: pi)
                let got = try await all(target)
                if format == .csv {
                    let changes = got.count == 3 ? csvChanges(source[0], got[0]) : ["\(got.count) documents"]
                    box.check(im.inserted == 3 && im.failed == 0 && changes.isEmpty,
                              "export → import csv: 3 documents, every field back as the CSV rules say \(changes)")
                } else {
                    box.check(im.inserted == 3 && im.failed == 0 && got.count == 3 && zip(source, got).allSatisfy { same($0, $1) },
                              "export → import \(format.rawValue): every type comes back identical (\(got.first.map { difference(source[0], $0) } ?? "none"))")
                }
            }
            box.check(leftovers().isEmpty, "export: no partial files left after finished exports")

            // 25,000 documents: more than one cursor batch.
            let bigDocs = (0..<25_000).map { i in BSONDocument([("_id", .int32(Int32(i))), ("n", .int32(Int32(i % 97))), ("s", .string("row \(i)")), ("sub", .document(BSONDocument([("k", .int32(Int32(i)))])))]) }
            let pb = MongoTransferProgress(title: "insert")
            let rb = await MongoTransfer.insert(session: s, driver: d, db: db, collection: "big", docs: bigDocs, newIDs: false, progress: pb)
            box.check(rb.inserted == 25_000 && rb.failed == 0, "25,000 documents inserted in batches (\(rb.inserted))")
            let logStart = s.recorder.entries(after: 0).last?.id ?? 0
            let ndjson = files.appendingPathComponent("big.ndjson")
            var o = MongoExportOptions(); o.format = .ndjson
            let pn = MongoTransferProgress(title: "export")
            let en = await MongoTransfer.export(session: s, driver: d, query: MongoQuerySpec(db: db, collection: "big", sort: BSONDocument([("_id", .int32(1))])), options: o, to: ndjson, progress: pn)
            let lines = (try? String(contentsOf: ndjson, encoding: .utf8))?.split(separator: "\n") ?? []
            let ids = Set(lines.compactMap { (try? MongoJSON.parseDocument(String($0)))?["_id"]?.intValue })
            box.check(en.documents == 25_000 && lines.count == 25_000 && ids.count == 25_000, "cursor export: 25,000 documents, one line each, none repeated or lost (\(lines.count) lines, \(ids.count) _ids)")
            let logged = s.recorder.entries(after: logStart).map(\.text)
            box.check(logged.contains { $0.contains("getMore") } && logged.filter { $0.contains("getMore") }.count >= 24,
                      "cursor export: every getMore is in the query log (\(logged.filter { $0.contains("getMore") }.count))")
            let csvURL = files.appendingPathComponent("big.csv")
            o.format = .csv
            let pc = MongoTransferProgress(title: "export")
            let ec = await MongoTransfer.export(session: s, driver: d, query: MongoQuerySpec(db: db, collection: "big"), options: o, to: csvURL, progress: pc)
            let csvRows = rows((try? String(contentsOf: csvURL, encoding: .utf8)) ?? "")
            box.check(ec.documents == 25_000 && csvRows.rows.count == 25_001 && csvRows.rows.first?.map(\.text) == ["_id", "n", "s", "sub.k"],
                      "cursor export csv: header and 25,000 rows (\(csvRows.rows.count))")
            let pr = MongoTransferProgress(title: "import")
            let ir = await MongoTransfer.importFile(session: s, driver: d, db: db, collection: "big_back", url: csvURL, format: .csv(MongoCSV.ImportOptions()), newIDs: false, progress: pr)
            box.check(ir.inserted == 25_000 && ir.failed == 0 && ir.total == 25_000, "import csv: 25,000 rows inserted in batches (\(ir.inserted) of \(ir.total))")
            let pa = MongoTransferProgress(title: "copy")
            let ca = await MongoTransfer.copyAll(session: s, driver: d, query: MongoQuerySpec(db: db, collection: "big"), progress: pa)
            box.check(ca.documents == 25_000 && (try? MongoPaste.parse(ca.text))?.docs.count == 25_000, "Copy All: the whole result of 25,000 documents as one array")

            // Cancel in the middle: the file that was there stays as it was, and nothing else is left.
            let target = files.appendingPathComponent("cancelled.json")
            try Data("old content\n".utf8).write(to: target)
            o.format = .json
            let pk = MongoTransferProgress(title: "export")
            let outcome = Ref<MongoTransfer.ExportOutcome>()
            let opts = o
            Task { @MainActor in
                outcome.value = await MongoTransfer.export(session: s, driver: d, query: MongoQuerySpec(db: db, collection: "big"), options: opts, to: target, progress: pk)
            }
            while pk.done < 1000 && outcome.value == nil { try await Task.sleep(nanoseconds: 1_000_000) }
            pk.cancel()
            while outcome.value == nil { try await Task.sleep(nanoseconds: 5_000_000) }
            let cancelled = outcome.value!
            let kept = (try? String(contentsOf: target, encoding: .utf8)) == "old content\n"
            if case .cancelled = cancelled.ending {
                box.check(kept && leftovers().isEmpty && cancelled.documents < 25_000,
                          "export cancelled after \(cancelled.documents) documents: the old file is untouched, no partial file left")
            } else { box.check(false, "export cancel: \(cancelled.ending)") }
            let killed = s.recorder.entries(after: logStart).contains { $0.text.contains("killCursors") }
            box.check(killed, "export cancel: the server cursor is killed (and logged)")
            // A failed export (the server refuses the filter): no file.
            let failedURL = files.appendingPathComponent("failed.ndjson")
            let pf = MongoTransferProgress(title: "export")
            var bad = MongoQuerySpec(db: db, collection: "big")
            bad.filter = BSONDocument([("$nope", .int32(1))])
            let ef = await MongoTransfer.export(session: s, driver: d, query: bad, options: MongoExportOptions(), to: failedURL, progress: pf)
            if case .failed = ef.ending { box.check(!fm.fileExists(atPath: failedURL.path) && leftovers().isEmpty, "export failed: no file and no partial file") }
            else { box.check(false, "export with a refused filter fails (\(ef.ending))") }

            // Import with bad rows: each counted and named by line, the good ones inserted.
            let csvBad = files.appendingPathComponent("bad.csv")
            try Data("_id,name\n1,a\n2,b,extra\n\n3,\"multi\nline\"\n1,dup\n".utf8).write(to: csvBad)
            let pbad = MongoTransferProgress(title: "import")
            let rbad = await MongoTransfer.importFile(session: s, driver: d, db: db, collection: "imp_csv", url: csvBad, format: .csv(MongoCSV.ImportOptions()), newIDs: false, progress: pbad)
            let places = rbad.failures.map(\.place)
            box.check(rbad.total == 4 && rbad.inserted == 2 && rbad.failed == 2 && rbad.blankLines == 1
                      && places.contains(String(format: L("Line %d"), 3)) && places.contains(String(format: L("Line %d"), 7)),
                      "import csv: an over-long row and a duplicate _id fail by line, the blank line is counted, nothing is dropped silently (\(rbad.inserted)/\(rbad.total), \(places))")
            let ndBad = files.appendingPathComponent("bad.ndjson")
            try Data("{\"a\":1}\n{\"a\":2}\n{\"a\": nope}\n{\"a\":4}\n".utf8).write(to: ndBad)
            let pnd = MongoTransferProgress(title: "import")
            let rnd = await MongoTransfer.importFile(session: s, driver: d, db: db, collection: "imp_nd", url: ndBad, format: .json, newIDs: false, progress: pnd)
            box.check(rnd.total == 4 && rnd.inserted == 3 && rnd.failed == 1 && rnd.failures.first?.place == String(format: L("Line %d"), 3),
                      "import ndjson: a document that does not read fails with its line; the others are inserted (\(rnd.inserted)/\(rnd.total))")
            let ndOpen = files.appendingPathComponent("open.json")
            try Data("[{\"a\":1},{\"a\":2},\n{\"a\":".utf8).write(to: ndOpen)
            let pop = MongoTransferProgress(title: "import")
            let rop = await MongoTransfer.importFile(session: s, driver: d, db: db, collection: "imp_open", url: ndOpen, format: .json, newIDs: false, progress: pop)
            if case .failed(let m) = rop.ending {
                box.check(rop.inserted == 2, "import json: a file cut in the middle stops with a reason after the complete documents (\(rop.inserted); \(m))")
            } else { box.check(false, "import json: a file cut in the middle is reported (\(rop.ending))") }
            let preview = MongoTransfer.preview(url: csvBad, format: .csv(MongoCSV.ImportOptions()))
            box.check(preview.header == ["_id", "name"] && preview.items.count == 4, "import preview: header and the first rows")
        } catch {
            box.check(false, "live checks stopped: \(error.localizedDescription)")
        }
    }
}
