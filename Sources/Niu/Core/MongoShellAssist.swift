import Foundation

/// The MongoDB shell's assistant: what to offer at the cursor of a command written in the shell's syntax. Pure (no
/// driver, no view): what it knows of the server comes from a `Catalog`, whose closures may start reading what they
/// do not have yet (and answer with what they have). It answers with the SQL editor's types, so the same list shows
/// it (`CompletingTextView`); any editor that holds shell commands can use it (the shell tab does).
///
/// - At the start of a command: `db`, `show`, `use`, `help`; after `show ` its words, after `use ` the databases.
/// - After `db.`: the collections of the database (a name that is not a plain one is written
///   `getCollection('some-name')`) and the database's methods; inside `db.getCollection('` and `db['` the names
///   as they are; inside `getSiblingDB('` the databases.
/// - After a collection (`db.orders.`, `db.getCollection('x').`): its methods, written with their brackets and the
///   cursor inside; after a find (`).`): the cursor's methods; after an aggregate: `limit`.
/// - Inside a method's documents: `MongoCompletion` with the collection's fields — a filter (find, countDocuments,
///   the first document of update and delete), names (projection, sort, the second of find, createIndex), a pipeline
///   (aggregate: stages, expressions, `'$field'`), an update (`$set`, `$inc`… and names), a field name inside
///   distinct's quotes.
enum MongoShellAssist {
    /// What the assistant knows of the server. Each is asked only when the cursor needs it.
    struct Catalog {
        var databases: () -> [String]
        /// The collections of a database (nil: the current one).
        var collections: (String?) -> [String]
        /// The fields of a collection (database nil: the current one), read from a sample of its documents.
        var fields: (String?, String) -> [MongoCompletion.Field]

        init(databases: @escaping () -> [String] = { [] }, collections: @escaping (String?) -> [String] = { _ in [] },
             fields: @escaping (String?, String) -> [MongoCompletion.Field] = { _, _ in [] }) {
            self.databases = databases
            self.collections = collections
            self.fields = fields
        }
    }

    /// What follows the chain so far.
    enum Receiver: Equatable {
        case db(String?)
        case collection(String?, String)
        /// The result of a find or an aggregate (`method`), which takes cursor methods.
        case cursor(String?, String, method: String)
        case other
    }

    /// Where the cursor is, read from the command it is in.
    enum Context: Equatable {
        /// The first word of a command.
        case start
        case show
        case use
        /// After a `.` of the chain.
        case member(Receiver)
        /// Inside the brackets of a call: which argument (0-based), of which method, on what.
        case argument(Receiver, method: String, index: Int)
        /// Inside `db[`.
        case bracket(String?)
        case none
    }

    typealias Template = (text: String, back: Int, says: String)

    /// How each method is put in: its text, how far before its end the cursor goes, and what its arguments are.
    private static let collectionTemplates: [String: Template] = [
        "find": ("find({  })", 3, "filter, projection"),
        "findOne": ("findOne({  })", 3, "filter, projection"),
        "aggregate": ("aggregate([  ])", 3, "[ stages ]"),
        "countDocuments": ("countDocuments({  })", 3, "filter"),
        "estimatedDocumentCount": ("estimatedDocumentCount()", 0, ""),
        "distinct": ("distinct('')", 2, "'field', filter"),
        "insertOne": ("insertOne({  })", 3, "document"),
        "insertMany": ("insertMany([  ])", 3, "[ documents ]"),
        "updateOne": ("updateOne({  }, { $set: {  } })", 19, "filter, update"),
        "updateMany": ("updateMany({  }, { $set: {  } })", 19, "filter, update"),
        "replaceOne": ("replaceOne({  }, {  })", 9, "filter, document"),
        "deleteOne": ("deleteOne({  })", 3, "filter"),
        "deleteMany": ("deleteMany({  })", 3, "filter"),
        "getIndexes": ("getIndexes()", 0, ""),
        "createIndex": ("createIndex({  })", 3, "keys, options"),
        "dropIndex": ("dropIndex('')", 2, "'name'"),
        "drop": ("drop()", 0, "drops the collection"),
        "stats": ("stats()", 0, ""),
    ]
    private static let databaseTemplates: [String: Template] = [
        "getCollection": ("getCollection('')", 2, "'name'"),
        "getSiblingDB": ("getSiblingDB('')", 2, "'database'"),
        "runCommand": ("runCommand({  })", 3, "command"),
        "adminCommand": ("adminCommand({  })", 3, "command"),
        "getCollectionNames": ("getCollectionNames()", 0, ""),
        "getCollectionInfos": ("getCollectionInfos()", 0, ""),
        "createCollection": ("createCollection('')", 2, "'name'"),
        "dropDatabase": ("dropDatabase()", 0, "drops the database"),
        "stats": ("stats()", 0, ""),
        "version": ("version()", 0, ""),
        "getName": ("getName()", 0, ""),
        "serverBuildInfo": ("serverBuildInfo()", 0, ""),
    ]
    private static let cursorTemplates: [String: Template] = [
        "sort": ("sort({  })", 3, "{ field: 1 | -1 }"),
        "skip": ("skip()", 1, "number"),
        "limit": ("limit()", 1, "number"),
        "projection": ("projection({  })", 3, "{ field: 1 }"),
        "count": ("count()", 0, ""),
        "toArray": ("toArray()", 0, ""),
        "pretty": ("pretty()", 0, ""),
    ]
    static let updateOperators = ["$set", "$unset", "$inc", "$mul", "$rename", "$min", "$max", "$push", "$pull",
                                  "$addToSet", "$pop", "$currentDate", "$setOnInsert"]

    // MARK: text

    private static func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 0xA0 || c == 0xFEFF }
    private static func isIdent(_ c: UInt16) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36
    }
    /// A name after `db.` may run on with `-` or `@` (a collection that needs getCollection).
    private static func isMember(_ c: UInt16) -> Bool { isIdent(c) || c == 45 || c == 64 }

    /// Where the command holding `cursor` starts (UTF-16), with the same rules as `MongoScript.split`; nil when the
    /// cursor is between commands.
    static func commandStart(_ u: [UInt16], cursor: Int) -> Int? {
        var start: Int? = nil, depth = 0, quote: UInt16? = nil
        var i = 0
        func nextVisible(_ k: Int) -> UInt16? {
            var j = k
            while j < u.count, isSpace(u[j]) { j += 1 }
            return j < u.count ? u[j] : nil
        }
        func lastVisible(_ k: Int) -> UInt16? {
            guard let s = start else { return nil }
            var j = k - 1
            while j >= s, isSpace(u[j]) { j -= 1 }
            return j >= s ? u[j] : nil
        }
        while i < min(cursor, u.count) {
            let c = u[i]
            if let q = quote {
                if c == 92 { i += 2; continue }
                if c == q { quote = nil }
                i += 1
                continue
            }
            if start == nil {
                if isSpace(c) || c == 59 { i += 1; continue }
                start = i
            }
            switch c {
            case 34, 39, 96: quote = c
            case 40, 91, 123: depth += 1
            case 41, 93, 125: depth = max(0, depth - 1)
            case 59 where depth == 0: start = nil
            case 10 where depth == 0:
                let last = lastVisible(i), next = nextVisible(i + 1)
                if !(next == 46 || last == 46 || last == 44) { start = nil }
            default: break
            }
            i += 1
        }
        return start
    }

    /// The index of the bracket that closes the one at `open` (quotes respected); nil when it is not closed before `end`.
    private static func closing(_ u: [UInt16], from open: Int, end: Int) -> Int? {
        var depth = 0, quote: UInt16? = nil, i = open
        while i < end {
            let c = u[i]
            if let q = quote {
                if c == 92 { i += 2; continue }
                if c == q { quote = nil }
            } else {
                switch c {
                case 34, 39, 96: quote = c
                case 40, 91, 123: depth += 1
                case 41, 93, 125:
                    depth -= 1
                    if depth == 0 { return i }
                default: break
                }
            }
            i += 1
        }
        return nil
    }

    /// The argument when it is one string (`'orders'`).
    private static func stringArgument(_ u: [UInt16], _ from: Int, _ to: Int) -> String? {
        let t = String(decoding: u[from..<to], as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 2, let f = t.first, f == "'" || f == "\"" || f == "`", t.last == f else { return nil }
        return String(t.dropFirst().dropLast())
    }

    private static func applying(_ r: Receiver, _ method: String, _ arg: String?) -> Receiver {
        switch r {
        case .db(let d):
            if method == "getCollection", let a = arg { return .collection(d, a) }
            if method == "getSiblingDB" || method == "getSisterDB", let a = arg { return .db(a) }
            return .other
        case .collection(let d, let c):
            return method == "find" || method == "aggregate" ? .cursor(d, c, method: method) : .other
        case .cursor: return r
        case .other: return .other
        }
    }

    // MARK: context

    /// The context at `cursor` (UTF-16) of `text`, where the word being typed starts, and where the argument the cursor
    /// is in starts (the cursor itself outside a call).
    static func context(_ text: String, cursor: Int) -> (context: Context, word: Int, argument: Int) {
        let u = Array(MongoScript.blankComments(text).utf16)
        let cur = min(max(0, cursor), u.count)
        var wordStart = cur
        while wordStart > 0, isMember(u[wordStart - 1]) { wordStart -= 1 }
        guard let start = commandStart(u, cursor: cur) else { return (.start, wordStart, cur) }
        let cmd = Array(u[start..<cur])
        // The first word of the command, or the words of show / use.
        if cmd.allSatisfy({ isIdent($0) }) { return (.start, start, cur) }
        let head = String(decoding: cmd, as: UTF16.self)
        if head.hasPrefix("show"), head.dropFirst(4).first?.isWhitespace == true,
           head.dropFirst(4).trimmingCharacters(in: .whitespaces).allSatisfy({ $0.isLetter }) { return (.show, wordStart, cur) }
        if head.hasPrefix("use"), head.dropFirst(3).first?.isWhitespace == true,
           !head.dropFirst(3).trimmingCharacters(in: .whitespaces).contains(where: { $0.isWhitespace }) { return (.use, wordStart, cur) }
        guard head.hasPrefix("db"), cmd.count == 2 || !isIdent(cmd[2]) else { return (.none, wordStart, cur) }

        var receiver = Receiver.db(nil)
        var j = start + 2
        while true {
            while j < cur, isSpace(u[j]) { j += 1 }
            if j >= cur { return (.none, wordStart, cur) }
            if u[j] == 46 {   // .
                j += 1
                while j < cur, isSpace(u[j]) { j += 1 }
                let nameStart = j
                while j < cur, isMember(u[j]) { j += 1 }
                if j >= cur { return (.member(receiver), nameStart, cur) }
                let name = String(decoding: u[nameStart..<j], as: UTF16.self)
                while j < cur, isSpace(u[j]) { j += 1 }
                if j < cur, u[j] == 40 {   // (
                    guard let close = closing(u, from: j, end: cur) else {
                        // Inside the call: which argument, and where it starts.
                        var index = 0, argStart = j + 1, depth = 0, quote: UInt16? = nil, k = j + 1
                        while k < cur {
                            let c = u[k]
                            if let q = quote {
                                if c == 92 { k += 2; continue }
                                if c == q { quote = nil }
                            } else {
                                switch c {
                                case 34, 39, 96: quote = c
                                case 40, 91, 123: depth += 1
                                case 41, 93, 125: depth -= 1
                                case 44 where depth == 0: index += 1; argStart = k + 1
                                default: break
                                }
                            }
                            k += 1
                        }
                        return (.argument(receiver, method: name, index: index), wordStart, argStart)
                    }
                    receiver = applying(receiver, name, stringArgument(u, j + 1, close))
                    j = close + 1
                } else if case .db(let d) = receiver {
                    receiver = .collection(d, name)
                } else {
                    return (.none, wordStart, cur)
                }
            } else if u[j] == 91, case .db(let d) = receiver {   // [
                guard let close = closing(u, from: j, end: cur) else { return (.bracket(d), wordStart, j + 1) }
                guard let name = stringArgument(u, j + 1, close) else { return (.none, wordStart, cur) }
                receiver = .collection(d, name)
                j = close + 1
            } else {
                return (.none, wordStart, cur)
            }
        }
    }

    // MARK: suggestions

    /// What to offer at `cursor` (UTF-16) of `text`.
    static func suggest(text: String, cursor: Int, catalog: Catalog, now: Date = Date(), calendar: Calendar = .current) -> SQLCompletion.Result? {
        let ns = text as NSString
        guard cursor >= 0, cursor <= ns.length else { return nil }
        let (ctx, word, argument) = context(text, cursor: cursor)
        var end = cursor
        while end < ns.length, isMember(ns.character(at: end)) { end += 1 }
        let typed = ns.substring(with: NSRange(location: word, length: cursor - word))
        let range = NSRange(location: word, length: end - word)

        func ranked(_ items: [(name: String, s: SQLCompletion.Suggestion)], qualified: Bool, values: Bool = false) -> SQLCompletion.Result? {
            let lower = typed.lowercased()
            var out: [(rank: Int, order: Int, s: SQLCompletion.Suggestion)] = []
            for (i, it) in items.enumerated() {
                let n = it.name.lowercased()
                let r: Int? = lower.isEmpty || n.hasPrefix(lower) ? 0 : n.contains(lower) ? 1 : nil
                if let r { out.append((r, i, it.s)) }
            }
            guard !out.isEmpty else { return nil }
            out.sort { ($0.rank, $0.order) < ($1.rank, $1.order) }
            return SQLCompletion.Result(range: range, items: out.prefix(SQLCompletion.maxItems).map(\.s), prefix: typed,
                                        qualified: qualified, values: values)
        }
        func templates(_ t: [String: Template], order: [String]) -> [(name: String, s: SQLCompletion.Suggestion)] {
            order.compactMap { n in
                t[n].map { (n, SQLCompletion.Suggestion(text: $0.text, kind: .function, detail: $0.says.isEmpty ? "" : L($0.says),
                                                         label: n, caretBack: $0.back)) }
            }
        }

        switch ctx {
        case .start:
            let words: [(String, String)] = [("db", "the database: db.orders.find()"), ("show", "show dbs, show collections"),
                                             ("use", "use <database>"), ("help", "the supported commands")]
            return ranked(words.map { ($0.0, .init(text: $0.0, kind: .keyword, detail: L($0.1))) }, qualified: false)
        case .show:
            let words: [(String, String)] = [("collections", "the collections of this database"), ("dbs", "the databases")]
            return ranked(words.map { ($0.0, .init(text: $0.0, kind: .keyword, detail: L($0.1))) }, qualified: false, values: true)
        case .use:
            return ranked(catalog.databases().map { ($0, .init(text: $0, kind: .schema)) }, qualified: false, values: true)
        case .member(let r):
            switch r {
            case .db(let d):
                let colls = catalog.collections(d).map { n -> (name: String, s: SQLCompletion.Suggestion) in
                    let text = MongoShell.written(n)
                    return (n, .init(text: text, kind: .table, detail: text == n ? "" : text, label: n))
                }
                return ranked(colls + templates(databaseTemplates, order: MongoShell.databaseMethods), qualified: true)
            case .collection:
                return ranked(templates(collectionTemplates, order: MongoShell.collectionMethods), qualified: true)
            case .cursor(_, _, let method):
                let order = method == "find" ? MongoShell.cursorMethods : ["limit", "toArray", "pretty"]
                return ranked(templates(cursorTemplates, order: order), qualified: true)
            case .other: return nil
            }
        case .bracket(let d):
            return names(catalog.collections(d), text: text, cursor: cursor, argument: argument, closer: "]")
        case .argument(let r, let method, let index):
            switch r {
            case .db(let d):
                if method == "getCollection", index == 0 { return names(catalog.collections(d), text: text, cursor: cursor, argument: argument, closer: ")") }
                if method == "getSiblingDB" || method == "getSisterDB", index == 0 {
                    return names(catalog.databases(), text: text, cursor: cursor, argument: argument, closer: ")")
                }
                return nil
            case .collection(let d, let c):
                let shape: Shape?
                switch (method, index) {
                case ("find", 0), ("findOne", 0), ("countDocuments", 0), ("count", 0), ("deleteOne", 0), ("deleteMany", 0),
                     ("remove", 0), ("updateOne", 0), ("updateMany", 0), ("update", 0), ("replaceOne", 0), ("distinct", 1):
                    shape = .filter
                case ("find", 1), ("findOne", 1), ("createIndex", 0), ("replaceOne", 1), ("insertOne", 0), ("distinct", 0):
                    shape = .names
                case ("aggregate", _): shape = .pipeline
                case ("updateOne", 1), ("updateMany", 1), ("update", 1): shape = .update
                default: shape = nil
                }
                guard let shape else { return nil }
                return inDocument(shape, fields: catalog.fields(d, c), text: text, cursor: cursor, argument: argument, now: now, calendar: calendar)
            case .cursor(let d, let c, _):
                let shape: Shape?
                switch method {
                case "sort", "projection", "project": shape = .names
                case "filter": shape = .filter
                default: shape = nil
                }
                guard let shape, index == 0 else { return nil }
                return inDocument(shape, fields: catalog.fields(d, c), text: text, cursor: cursor, argument: argument, now: now, calendar: calendar)
            case .other: return nil
            }
        case .none:
            return nil
        }
    }

    private enum Shape { case filter, names, pipeline, update }

    /// Inside an argument that is a document (or a pipeline): `MongoCompletion` on the argument's own text.
    private static func inDocument(_ shape: Shape, fields: [MongoCompletion.Field], text: String, cursor: Int, argument: Int,
                                   now: Date, calendar: Calendar) -> SQLCompletion.Result? {
        let ns = text as NSString
        let piece = (MongoScript.blankComments(text) as NSString).substring(from: argument)
        let at = cursor - argument
        // An update: its operators at its first level, the fields inside them.
        if shape == .update, let p = MongoCompletion.place(piece, upTo: at), p.key, p.keys.isEmpty {
            var start = cursor
            while start > 0, isIdent(ns.character(at: start - 1)) { start -= 1 }
            var end = cursor
            while end < ns.length, isIdent(ns.character(at: end)) { end += 1 }
            let typed = ns.substring(with: NSRange(location: start, length: cursor - start))
            let lower = typed.lowercased()
            let want = lower.hasPrefix("$") ? lower : "$" + lower
            let items = updateOperators.filter { lower.isEmpty || $0.lowercased().hasPrefix(want) }
                .map { SQLCompletion.Suggestion(text: $0 + ": {  }", kind: .keyword, label: $0, badge: "▸", caretBack: 2) }
            guard !items.isEmpty else { return nil }
            return SQLCompletion.Result(range: NSRange(location: start, length: end - start), items: items, prefix: typed, qualified: typed == "$")
        }
        let mode: MongoCompletion.Mode = shape == .filter ? .filter : shape == .pipeline ? .pipeline : .names
        guard var r = MongoCompletion.suggest(text: piece, cursor: at, fields: fields, mode: mode, now: now, calendar: calendar) else { return nil }
        r.range.location += argument
        return r
    }

    /// A name inside quotes (or where its quotes go): `getCollection('|`, `db['|`, `getSiblingDB('|`. Inside the
    /// quotes the name goes in as it is, with the closing quote when it is missing; before them, quoted, then `closer`.
    private static func names(_ list: [String], text: String, cursor: Int, argument: Int, closer: String) -> SQLCompletion.Result? {
        let ns = text as NSString
        var i = argument
        while i < cursor, isSpace(ns.character(at: i)) { i += 1 }
        let quote: unichar? = i < cursor && [34, 39, 96].contains(ns.character(at: i)) ? ns.character(at: i) : nil
        let from = quote == nil ? i : i + 1
        var end = cursor
        if let q = quote {
            while end < ns.length, ns.character(at: end) != q, ns.character(at: end) != 10 { end += 1 }
        } else {
            while end < ns.length, isMember(ns.character(at: end)) { end += 1 }
        }
        let typed = ns.substring(with: NSRange(location: from, length: max(0, cursor - from)))
        guard !typed.contains(where: { $0 == "'" || $0 == "\"" || $0 == ")" || $0 == "]" }) else { return nil }
        let lower = typed.lowercased()
        let next: unichar? = end < ns.length ? ns.character(at: end) : nil
        var out: [(rank: Int, order: Int, s: SQLCompletion.Suggestion)] = []
        for (k, n) in list.enumerated() {
            let l = n.lowercased()
            guard let r: Int = lower.isEmpty || l.hasPrefix(lower) ? 0 : l.contains(lower) ? 1 : nil else { continue }
            let insert: String
            if let q = quote {
                insert = n + (next == q ? "" : String(utf16CodeUnits: [q], count: 1))
            } else {
                let after = next.map { String(utf16CodeUnits: [$0], count: 1) }
                insert = "'" + n.replacingOccurrences(of: "'", with: "\\'") + "'" + (after == closer ? "" : closer)
            }
            out.append((r, k, .init(text: insert, kind: .table, label: n)))
        }
        guard !out.isEmpty else { return nil }
        out.sort { ($0.rank, $0.order) < ($1.rank, $1.order) }
        return SQLCompletion.Result(range: NSRange(location: from, length: end - from), items: out.prefix(SQLCompletion.maxItems).map(\.s),
                                    prefix: typed, qualified: false, values: true)
    }
}
