import AppKit

/// The MongoDB shell tab without a server: the assistant's completion (`MongoShellAssist`) with an invented catalog,
/// the errors of commands that do not read (`MongoShell.parse`), the client-side sort of a result
/// (`MongoTable.order`) and the date an ObjectId holds (`DateHint.objectId`). Demo names only (shop, orders, events).
enum SelfTestMongoShellAssist {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        completion(check)
        editor(check)
        errors(check)
        sorting(check)
        objectIdDates(check)
    }

    static let orders: [BSONDocument] = [
        BSONDocument([("_id", .int32(1)), ("status", .string("paid")), ("total", .double(84.5)),
                      ("customer", .document(BSONDocument([("name", .string("Anna")), ("city", .string("Lleida"))]))),
                      ("payload", .document(BSONDocument([("@kind", .document(BSONDocument([("name", .string("gift"))])))])))]),
        BSONDocument([("_id", .int32(2)), ("status", .string("sent")), ("total", .int32(12))]),
    ]

    static var catalog: MongoShellAssist.Catalog {
        MongoShellAssist.Catalog(
            databases: { ["shop", "admin"] },
            collections: { db in db == "admin" ? ["system.users"] : ["orders", "event-log", "2024archive"] },
            fields: { _, coll in coll == "orders" || coll == "event-log" ? MongoCompletion.fields(orders) : [] })
    }

    /// `|` is the cursor.
    static func at(_ s: String) -> (text: String, result: SQLCompletion.Result?) {
        let parts = s.components(separatedBy: "|")
        let text = parts.joined()
        return (text, MongoShellAssist.suggest(text: text, cursor: (parts[0] as NSString).length, catalog: catalog))
    }

    @MainActor
    static func completion(_ check: (Bool, String) -> Void) {
        func first(_ s: String) -> String { at(s).result?.items.first?.text ?? "-" }
        func shown(_ s: String) -> [String] { at(s).result?.items.map(\.shown) ?? [] }
        func texts(_ s: String) -> [String] { at(s).result?.items.map(\.text) ?? [] }
        /// What the range of the result covers in the text.
        func covers(_ s: String) -> String {
            let (t, r) = at(s)
            guard let r else { return "-" }
            return (t as NSString).substring(with: r.range)
        }

        check(shown("|").prefix(4) == ["db", "show", "use", "help"] && first("sh|") == "show" && first("show c|") == "collections"
              && first("use s|") == "shop" && at("use |").result?.values == true,
              "shell assist: a command's first word, show's words and use's databases (\(shown("|")) \(first("show c|")) \(first("use s|")))")

        let afterDB = at("db.|").result
        check(afterDB?.qualified == true && shown("db.|").contains("orders") && shown("db.|").contains("getCollection")
              && first("db.or|") == "orders" && covers("db.or|") == "or",
              "shell assist: after db. the collections and the database's methods (\(shown("db.|").prefix(6)))")
        check(first("db.ev|") == "getCollection('event-log')" && shown("db.ev|").first == "event-log" && first("db.20|") == "getCollection('2024archive')"
              && first("db.event-l|") == "getCollection('event-log')" && covers("db.event-l|") == "event-l",
              "shell assist: a collection with “-” or a leading digit is offered as getCollection('…') (\(first("db.ev|")))")
        check(first("db.getCollection('ev|") == "event-log'" && first("db.getCollection('ev|')") == "event-log"
              && first("db.getCollection(|") == "'orders')" && first("db['ev|") == "event-log'" && at("db.getCollection(|").result?.values == true
              && first("db.getSiblingDB('ad|") == "admin'" && first("db.getSiblingDB('admin').|") == "getCollection('system.users')",
              "shell assist: names inside getCollection('…'), db['…'] and getSiblingDB('…'), closing what is missing (\(first("db.getCollection('ev|")) \(first("db.getCollection(|")))")

        let find = at("db.orders.fi|").result?.items.first
        check(find?.shown == "find" && find?.text == "find({  })" && find?.caretBack == 3 && find?.detail.isEmpty == false
              && first("db.orders.ag|") == "aggregate([  ])" && first("db.getCollection('event-log').cou|") == "countDocuments({  })"
              && shown("db.orders.|").prefix(3) == ["find", "findOne", "aggregate"],
              "shell assist: a collection's methods, with their brackets and the cursor inside (\(find?.text ?? "-"))")
        check(shown("db.orders.find({}).|").prefix(3) == ["sort", "skip", "limit"] && first("db.orders.find({ a: 1 }).so|") == "sort({  })"
              && first("db.orders.find({})\n  .li|") == "limit()" && shown("db.orders.aggregate([]).|") == ["limit", "toArray", "pretty"]
              && at("db.orders.countDocuments({}).|").result == nil,
              "shell assist: after a find its cursor's methods (also on the next line), after an aggregate limit, after a count nothing")

        check(first("db.orders.find({ st|") == "status" && covers("db.orders.find({ st|") == "st"
              && shown("db.getCollection('event-log').find({ to|").first == "total",
              "shell assist: a filter offers the collection's fields, by db.name and by getCollection (\(shown("db.orders.find({ st|")))")
        check(texts("db.orders.find({ status: 'paid' }, { cu|").contains("\"customer.city\"") && first("db.orders.find({}).sort({ to|") == "total"
              && first("db.orders.find({ status: 'x' }).projection({ cust|") == "customer",
              "shell assist: projection and sort offer the fields' paths (\(texts("db.orders.find({ status: 'paid' }, { cu|")))")
        check(at("db.orders.find({ status: |").result?.items.contains { $0.shown == "$ne" } == true,
              "shell assist: at a field's value, its operators")
        check(first("db.orders.aggregate([{ $ma|") == "$match" && texts("db.orders.aggregate([{ $group: { _id: '$cu|").contains("$customer.city")
              && first("db.orders.aggregate([{ $match: { st|") == "status" && first("db.orders.aggregate([{ $unw|") == "$unwind",
              "shell assist: a pipeline's stages, '$field' references and $match's fields (\(first("db.orders.aggregate([{ $group: { _id: '$cu|")))")
        check(texts("db.orders.aggregate([{ $match: { 'payload.@k|").contains("payload.@kind.name'") && first("db.orders.find({ pay|").contains("payload"),
              "shell assist: dotted paths with @ are offered and quoted (\(first("db.orders.aggregate([{ $match: { 'payload.@k|")))")
        check(first("db.orders.updateOne({ status: 'x' }, { $s|") == "$set: {  }" && first("db.orders.updateOne({ status: 'x' }, { $set: { to|") == "total"
              && first("db.orders.distinct('sta|") == "status'" && first("db.orders.countDocuments({ sta|") == "status",
              "shell assist: an update's operators and fields, distinct's field, countDocuments' filter")
        check(first("show dbs\ndb.or|") == "orders" && first("db.orders.find({}); db.ev|") == "getCollection('event-log')"
              && first("// db.x\ndb.or|") == "orders" && at("db.orders.find({ note: 'db.or|").result == nil,
              "shell assist: the command under the cursor in a script; nothing inside a string")
        let text = "db.getSiblingDB('shop').getCollection('event-log').find({ a: 1 }, { "
        let c = MongoShellAssist.context(text, cursor: (text as NSString).length)
        check(c.context == .argument(.collection("shop", "event-log"), method: "find", index: 1),
              "shell assist: the context follows getSiblingDB and getCollection to find's second argument (\(c.context))")
    }

    /// The list in a text view: typing `(` or `'` after getCollection opens it, and a late answer (fields read in the
    /// background) opens it where typing asked and found nothing.
    @MainActor
    static func editor(_ check: (Bool, String) -> Void) {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 500, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let tv = CompletingTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        window.contentView = tv
        window.makeFirstResponder(tv)
        defer { tv.close(); window.close() }
        var known = false
        tv.completer = { text, cursor in
            MongoShellAssist.suggest(text: text, cursor: cursor, catalog: MongoShellAssist.Catalog(
                collections: { _ in ["orders", "event-log"] },
                fields: { _, _ in known ? MongoCompletion.fields(orders) : [] }))
        }
        func type(_ s: String) { for c in s { tv.insertText(String(c), replacementRange: tv.selectedRange()) } }
        type("db.getCollection(")
        let onBracket = tv.listItems.map(\.text)
        type("'")
        let onQuote = tv.listItems.map(\.text)
        check(onBracket.first == "'orders')" && onQuote == ["orders'", "event-log'"],
              "shell editor: ( and ' after getCollection open the collections (\(onBracket) \(onQuote))")
        tv.close()
        tv.string = ""
        type("db.orders.find({ s")
        let before = tv.listOpen
        known = true
        tv.completionDataChanged()
        check(!before && tv.listItems.first?.text == "status", "shell editor: fields that arrive later open the list where typing found none (\(tv.listItems.map(\.text)))")
    }

    @MainActor
    static func errors(_ check: (Bool, String) -> Void) {
        func message(_ s: String, readOnly: Bool = false) -> String {
            do { _ = try MongoShell.parse(s, readOnly: readOnly); return "parsed" } catch { return error.localizedDescription }
        }
        func near(_ s: String) -> String { String(format: L("Did you mean %@?"), s) }
        let semi = message(";db.orders.find()")
        check(semi.contains(String(format: L("Commands start with db, show or use; this one starts with “%@”."), ";")) && semi.contains(L("Remove it: it is left over from the command before.")),
              "shell errors: a stray ; at the start is named, with what to do (\(semi))")
        let dash = message("db.event-log.find({ kind: 'x' })")
        check(dash.contains("db.getCollection('event-log').find({ kind: 'x' })") && message("db.2024archive.find()").contains("db.getCollection('2024archive').find()"),
              "shell errors: db.some-name suggests db.getCollection('some-name') with the rest of the command (\(dash))")
        let unknown = message("db.orders.query({})")
        check(unknown.contains("db.orders.query()") && unknown.contains("find, findOne, aggregate"),
              "shell errors: an unknown method lists a collection's methods (\(unknown))")
        check(message("db.orders.fnd({})").contains(near(".find()")) && message("db.orders.find().limt(5)").contains(near(".limit()"))
              && message("db.orders.find().foo()").contains(".sort()") && message("show colections").contains(near("show collections"))
              && message("db.getColection('a').find()").contains(near("db.getCollection()")),
              "shell errors: a mistyped name says the one it is near (\(message("db.orders.find().limt(5)")))")
        check(message("const a = db.orders.find()").contains(String(format: L("Commands start with db, show or use; this one starts with “%@”."), "const")) && message("SELECT * FROM orders").contains("SQL")
              && message("dv.orders.find()").contains(near("db")) && message("db.orders").contains("db.orders.find()")
              && message("db.getCollection('event-log')").contains("db.getCollection('event-log').find()"),
              "shell errors: variables, SQL, a near miss of db, and a collection without a method (\(message("db.getCollection('event-log')")))")
        check(message("db.orders.find({}) db.orders.find({})").hasPrefix(String(format: L("Unexpected “%@” after the command; only one command per line, or separate them with “;”"), "db.orders.find({})")),
              "shell errors: two commands on one line without “;” (\(message("db.orders.find({}) db.orders.find({})")))")
        let ok = try? MongoShell.parse("db.getSiblingDB('shop').getCollection('event-log').find({ n: 1 }).sort({ at: -1 }).limit(3);")
        if case .collection(let d, let n, let m, let mods)? = ok {
            check(d == "shop" && n == "event-log" && m.name == "find" && mods.map(\.name) == ["sort", "limit"],
                  "shell parse: database, collection, method and cursor methods")
        } else {
            check(false, "shell parse: a valid chain reads (\(String(describing: ok)))")
        }
        check(message("db.orders.insertOne({})", readOnly: true) == MongoShell.readOnlyRefusal && message("db.stats()", readOnly: true) == MongoShell.readOnlyRefusal
              && message("db.orders.aggregate([{ $out: 'x' }])", readOnly: true).contains("$out") && message("db.orders.countDocuments({})", readOnly: true) == "parsed",
              "shell parse: read-only refuses writes and database commands, lets reads through")
    }

    @MainActor
    static func sorting(_ check: (Bool, String) -> Void) {
        let docs: [BSONDocument] = [
            BSONDocument([("n", .string("b"))]), BSONDocument([("n", .int32(10))]), BSONDocument([("x", .int32(1))]),
            BSONDocument([("n", .double(2.5))]), BSONDocument([("n", .null)]), BSONDocument([("n", .string("a"))]),
            BSONDocument([("n", .int64(3))]), BSONDocument([("n", .int32(10))]),
        ]
        let up = MongoTable.order(docs, path: ["n"], ascending: true)
        let down = MongoTable.order(docs, path: ["n"], ascending: false)
        check(up == [2, 4, 3, 6, 1, 7, 5, 0] && down == [0, 5, 1, 7, 6, 3, 4, 2],
              "shell sort: missing, null, numbers by value whatever their type, then texts; equal values keep their order (\(up) \(down))")
        let t = MongoTable.build(docs, flattened: [], version: 1, sorted: ("n", true), rows: up)
        check(t.grid.columns.map(\.name) == ["n", "x"] && t.grid.rows.first?[1] == "1" && t.grid.rows.last?[0] == "b" && t.grid.sorted?.column == 0,
              "shell sort: the table's rows follow the order and its columns do not move (\(t.grid.columns.map(\.name)))")
    }

    @MainActor
    static func objectIdDates(_ check: (Bool, String) -> Void) {
        let hex = "65a1b2c3d4e5f60718293a4b"
        let m = DateHint.objectId(hex)
        let made = DocumentCardsController.made(ObjectId(hex: hex)!).map { Int64($0.timeIntervalSince1970 * 1000) }
        check(m?.ms == 0x65a1b2c3 * 1000 && m?.ms == made && m?.zoned == true && DateHint.objectId("65a1b2c3") == nil
              && DateHint.objectId("zz" + String(hex.dropFirst(2))) == nil,
              "grid date card: an ObjectId's cell gives the second it was made, as the cards do (\(String(describing: m)))")
    }
}
