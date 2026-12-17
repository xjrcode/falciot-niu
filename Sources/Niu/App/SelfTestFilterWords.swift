import AppKit

/// What the filters offer by name and by type: the MongoDB find's completion read by the place of the cursor, the days
/// by name (`today`) in every filter, and the signs of the operators. No server.
enum SelfTestFilterWords {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 7200) ?? .current
        let now = Date(timeIntervalSince1970: 1_773_135_000)   // 2026-03-10 09:30:00 UTC, 11:30 there
        mongo(check, now: now, cal: cal)
        sql(check, now: now, cal: cal)
        editor(check)

        // The words kept in a filter are read when it runs.
        let today = DateWord.today
        check(DateWord.named(" Avui ") == .today && DateWord.named("todays") == nil && DateWord.matching("to") == [.today, .tomorrow],
              "date words: found in English, Spanish and Catalan, whole in a filter and by their start in the completion")
        check(today.isoDate(now: now, calendar: cal) == "ISODate('2026-03-09T22:00:00Z')" && DateWord.yesterday.sqlText(.day, dialect: .postgres, now: now, calendar: cal) == "2026-03-09"
              && today.sqlText(.local, dialect: .mysql, now: now, calendar: cal) == "2026-03-10 00:00:00" && today.sqlText(.local, dialect: .sqlserver, now: now, calendar: cal) == "2026-03-10T00:00:00"
              && DateWord.now.sqlText(.zoned, dialect: .postgres, now: now, calendar: cal) == "2026-03-10T11:30:00+02:00",
              "date words: a day starts in the Mac's time zone and is written as each column keeps it")
        func rule(_ type: String, _ d: SQLDialect, _ v: String = "today") -> String {
            var r = FilterRule(); r.target = .column("at"); r.op = .greaterEq; r.value = v
            return (try? FilterSQL.columnClause(r, column: FilterColumn(name: "at", type: type), dialect: d)) ?? "error"
        }
        let day = today.sqlText(.day, dialect: .postgres)
        check(rule("date", .postgres) == "\"at\" >= '\(day)'" && rule("timestamptz", .postgres).contains("'\(day)T00:00:00") && rule("datetime", .mysql) == "`at` >= '\(day) 00:00:00'"
              && rule("text", .postgres) == "\"at\" >= 'today'" && rule("date", .postgres, "soon") == "error",
              "filter bar: today in a date column is that day's date; in a text column it is the text")
        let sample = (try? MongoJSON.parse("ISODate('2026-05-02T10:00:00Z')")) ?? .null
        check(MongoQueryBuilder.value("today", sample: sample) == (try? MongoJSON.parse(today.isoDate())) && MongoQueryBuilder.value("today", sample: .string("a")) == .string("today"),
              "query builder: today in a date field is that day's date; in a text field it is the text")
    }

    /// The list in the text view itself, in a window outside the screen: what opens it and where choosing leaves the cursor.
    @MainActor
    private static func editor(_ check: (Bool, String) -> Void) {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let tv = CompletingTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        window.contentView = tv
        window.makeFirstResponder(tv)
        defer { tv.close(); window.close() }
        let fields = [MongoCompletion.Field(path: "createdAt", type: "Date"), MongoCompletion.Field(path: "paid", type: "Boolean")]
        tv.completer = { MongoCompletion.suggest(text: $0, cursor: $1, fields: fields, mode: .filter) }
        func type(_ s: String) { for c in s { tv.insertText(String(c), replacementRange: tv.selectedRange()) } }
        func choose() {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                        characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) { tv.keyDown(with: e) }
        }
        type("{ createdAt: ")
        let onSpace = tv.listItems.first?.shown
        type("$gte")
        let onDollar = tv.listItems.map(\.shown)
        choose()
        let opened = tv.string, inside = tv.selectedRange().location, dates = tv.listItems.map(\.shown)
        choose()
        check(onSpace == "today" && onDollar == ["$gte"] && opened == "{ createdAt: { $gte:  }" && inside == 21 && dates == ["today", "yesterday", "tomorrow", "now"],
              "completion list: known values open it after a space, a dollar its operators; choosing one leaves the cursor inside, with the dates (\(onSpace ?? "-") \(onDollar) \(opened) \(inside) \(dates))")
        check(tv.string == "{ createdAt: { $gte: " + DateWord.today.isoDate() + " }" && !tv.listOpen, "completion list: choosing today writes its date (\(tv.string))")
        tv.string = "{ "
        tv.setSelectedRange(NSRange(location: 2, length: 0))
        type("paid: true ")
        check(!tv.listOpen, "completion list: a value already there offers nothing after a space")
    }

    private static func mongo(_ check: (Bool, String) -> Void, now: Date, cal: Calendar) {
        let fields = [("_id", "ObjectId"), ("createdAt", "Date"), ("paid", "Boolean"), ("status", "String"), ("address", "Object"), ("address.city", "String"),
                      ("lines", "Array"), ("lines.sku", "String"), ("lines.sentAt", "Date")].map { MongoCompletion.Field(path: $0.0, type: $0.1) }
        /// `|` is the cursor.
        func at(_ s: String, _ mode: MongoCompletion.Mode = .filter) -> SQLCompletion.Result? {
            let parts = s.components(separatedBy: "|")
            return MongoCompletion.suggest(text: parts.joined(), cursor: (parts[0] as NSString).length, fields: fields, mode: mode, now: now, calendar: cal)
        }
        func shown(_ r: SQLCompletion.Result?) -> [String] { r?.items.map(\.shown) ?? [] }
        func texts(_ r: SQLCompletion.Result?) -> [String] { r?.items.map(\.text) ?? [] }

        let p = MongoCompletion.place("{ a: 1, lines: { $elemMatch: { sentAt: { $gte: ", upTo: 47)
        check(p?.path == "lines.sentAt" && p?.op == "$gte" && p?.key == false && MongoCompletion.place("{ a: 'new yo", upTo: 12) == nil
              && MongoCompletion.place("{ a: /x{", upTo: 8) == nil && MongoCompletion.place("{ a: ISODate(", upTo: 13) == nil
              && MongoCompletion.place("{ 'a.b': { ", upTo: 11)?.path == "a.b" && MongoCompletion.place("{ $or: [ { a: 1 }, { ", upTo: 21)?.key == true,
              "mongo completion: the place is read (key or value, the field's path, its operator); nothing inside a string, a pattern or a call")

        let dates = at("{ createdAt: { $gte: tod| } }"), bare = at("{ createdAt: yes| }"), inList = at("{ createdAt: { $in: [tom|] } }")
        check(texts(dates) == ["ISODate('2026-03-09T22:00:00Z')"] && shown(dates) == ["today"] && shown(bare) == ["yesterday"] && shown(inList) == ["tomorrow"]
              && dates?.range == NSRange(location: 21, length: 3) && at("{ lines: { $elemMatch: { sentAt: { $lt: no| } } } }")?.items.first?.shown == "now",
              "mongo completion: a date field takes today, yesterday, tomorrow and now, after an operator, alone, in a list and inside an array's elements")
        check(shown(at("{ paid: | }")).prefix(2) == ["true", "false"] && shown(at("{ status: { $exists: | } }")) == ["true", "false"]
              && shown(at("{ status: 'pa|' }")).isEmpty && shown(at("{ status: pa| }")).isEmpty && shown(at("{ status: yest| }")).isEmpty
              && at("{ paid: true | }") == nil && at("{ createdAt: { $in: [ISODate('2026-01-01') |] } }") == nil,
              "mongo completion: true and false for a boolean and for $exists; no field names where a value goes")

        let equal = at("{ status: equal| }"), gte = at("{ createdAt: $gte| }"), keys = at("{ createdAt: { mayor| } }"), any = at("{ status: one| }")
        check(equal?.items.first?.text == "{ $eq:  }" && equal?.items.first?.caretBack == 2 && shown(equal) == ["$eq", "$ne", "$gte", "$lte"]
              && texts(gte) == ["{ $gte:  }"] && texts(keys) == ["$gt", "$gte"] && texts(any) == ["{ $in: [] }"],
              "mongo completion: an operator is found by its plain words, and written whole where a value goes (\(shown(equal)) \(texts(keys)))")
        check(texts(at("{ $or| }")) == ["$or"] && texts(at("{ st| }")) == ["status"] && texts(at("{ or| }")).last == "$or" && texts(at("{ address: { ci| } }")) == ["city"]
              && texts(at("{ lines: { $elemMatch: { sk| } } }")) == ["sku"] && texts(at("{ 'address.ci|' }")) == ["address.city"],
              "mongo completion: names at a key, a document's own fields by their own name, and / or beside the fields")
        let signs = (at("{ status: { $| } }")?.items ?? []).prefix(8).map(\.badge)
        check(signs == ["=", "≠", ">", "≥", "<", "≤", "∈", "∉"] && Set(shown(at("{ status: | }"))).count == at("{ status: | }")?.items.count,
              "mongo completion: each operator has its own sign (\(signs))")

        check(texts(at("[{ $match: { createdAt: { $gte: tod| } } }]", .pipeline)) == ["ISODate('2026-03-09T22:00:00Z')"] && texts(at("[{ mat| }]", .pipeline)).first == "$match"
              && texts(at("[{ $group: { _id: '$sta|' } }]", .pipeline)).contains("$status") && shown(at("{ createdAt: to| }", .names)).isEmpty
              && texts(at("{ crea| }", .names)) == ["createdAt"],
              "mongo completion: a pipeline's $match completes as a filter, its stages by name; projection and sort take only names")
    }

    private static func sql(_ check: (Bool, String) -> Void, now: Date, cal: Calendar) {
        var cat = SchemaCatalog()
        cat.defaultSchema = "public"
        cat.tables = [SchemaCatalog.Table(schema: "public", name: "orders", isView: false, columns: ["id", "day", "at", "status"])]
        cat.values[SchemaCatalog.valuesKey("public", "orders", "day")] = .init(date: .day)
        cat.values[SchemaCatalog.valuesKey("public", "orders", "at")] = .init(date: .zoned)
        cat.values[SchemaCatalog.valuesKey("public", "orders", "status")] = .init(labels: ["a"])
        func items(_ q: String) -> [SQLCompletion.Suggestion] {
            SQLCompletion.suggest(text: q, cursor: (q as NSString).length, catalog: cat, dialect: .postgres, now: now, calendar: cal)?.items ?? []
        }
        let from = "select * from orders where "
        check(items(from + "day >= tod").first?.text == "'2026-03-10'" && items(from + "day = ").prefix(3).map(\.shown) == ["today", "yesterday", "tomorrow"]
              && items(from + "at < no").first?.text == "'2026-03-10T11:30:00+02:00'" && items(from + "day between 'yes").map(\.text) == ["'2026-03-09'"]
              && items(from + "day between '2026-01-01' and tod").first?.text == "'2026-03-10'",
              "sql completion: a compared date column offers the days by name and writes the date, also in a range and inside the quotes")
        check(!items(from + "status >= ").contains { $0.kind == .value } && !items(from + "id >= tod").contains { $0.kind == .value },
              "sql completion: other columns offer no dates, and an enum only after = and IN")
        check(SchemaLoader.columnValues(labels: nil, type: "timestamptz", dialect: .postgres)?.date == .zoned && SchemaLoader.columnValues(labels: nil, type: "datetime(6)", dialect: .mysql)?.date == .local
              && SchemaLoader.columnValues(labels: nil, type: "datetimeoffset", dialect: .sqlserver)?.date == .zoned && SchemaLoader.columnValues(labels: nil, type: "DATE", dialect: .sqlite)?.date == .day
              && SchemaLoader.columnValues(labels: nil, type: "time", dialect: .mysql) == nil,
              "sql completion: the catalog reads each engine's date columns")
    }
}
