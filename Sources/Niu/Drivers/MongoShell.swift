import Foundation

enum MongoShellResult: Sendable {
    case documents([BSONDocument])
    case value(BSON)
    case message(String)
}

/// A small mongosh-like command reader: `db.coll.find({...}).sort({...}).limit(10)` and friends.
/// It reads the command; it does not run JavaScript.
enum MongoShell {
    static let supported = """
    Supported: help, show dbs (databases), show collections (tables), show collections, use <db>, db.<coll>.find/findOne/countDocuments/estimatedDocumentCount/\
    aggregate/distinct/insertOne/insertMany/updateOne/updateMany/replaceOne/deleteOne/deleteMany/getIndexes/\
    createIndex/dropIndex/drop/stats, cursor .sort() .skip() .limit() .projection() .count(), \
    db.getCollection('name'), db.getSiblingDB('name'), db.runCommand({...}), db.adminCommand({...}), \
    db.getCollectionNames(), db.createCollection('name'), db.dropDatabase(), db.stats(), db.version()
    """

    private struct Call {
        var name: String
        var args: [BSON]
    }

    static var readOnlyRefusal: String {
        L("Only commands that read can run here: db.<collection>.find(), findOne(), aggregate(), countDocuments() or distinct().")
    }

    /// Points at the help instead of repeating the whole list in every error.
    static var helpHint: String { L("Run help for the supported commands.") }

    /// One command. Comments are ignored (`//`, `/* */`); a trailing `;` and a `()` after `show …` / `use …` too.
    /// `readOnly` (Global SQL blocks): only a collection's find, findOne, aggregate without $out or $merge,
    /// countDocuments, estimatedDocumentCount and distinct.
    static func run(_ text: String, driver: MongoDriver, db: inout String, defaultLimit: Int, readOnly: Bool = false) throws -> MongoShellResult {
        var src = MongoScript.blankComments(text).trimmingCharacters(in: .whitespacesAndNewlines)
        while src.hasSuffix(";") { src = String(src.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !src.isEmpty else { throw DBError(L("Type a command.") + " " + helpHint) }
        if src == "help" || src == "help()" { return .message(supported) }
        if readOnly && (src.hasPrefix("show") || src.hasPrefix("use")) { throw DBError(readOnlyRefusal) }

        // show / use
        var words = src.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        if (words.first == "show" || words.first == "use"), let last = words.last, last.hasSuffix("()") { words[words.count - 1] = String(last.dropLast(2)) }
        if words.first == "show" {
            guard words.count == 2 else { throw DBError(L("Write: show dbs, show collections") + ". " + helpHint) }
            switch words[1] {
            case "dbs", "databases":
                return .documents(try driver.listDatabases().map {
                    BSONDocument([("name", .string($0.name)), ("sizeOnDisk", .int64($0.sizeOnDisk))])
                })
            case "collections", "tables":
                return .documents(try driver.listCollections(db: db).map {
                    BSONDocument([("name", .string($0.name)), ("type", .string($0.type))])
                })
            default: throw DBError(String(format: L("Unknown “show %@”."), words[1]) + " " + helpHint)
            }
        }
        if words.first == "use" {
            guard words.count == 2 else { throw DBError("Write: use <database>") }
            db = words[1]
            return .message("switched to db \(db)")
        }

        var p = MongoJSONParser(src)
        guard p.identifier() == "db" else { throw DBError(L("Commands start with db, show or use.") + " " + helpHint) }

        // Walk the chain: properties, calls, then cursor modifiers.
        var targetDB = db
        var props: [String] = []
        var calls: [Call] = []
        while true {
            p.skipSpace()
            if p.atEnd { break }
            if p.consume(".") {
                guard let name = p.identifier() else { throw p.error("Expected a name after '.'") }
                p.skipSpace()
                if p.peek() == "(" {
                    calls.append(Call(name: name, args: try p.parseArgs()))
                } else if calls.allSatisfy({ $0.name == "getSiblingDB" || $0.name == "getSisterDB" }) {
                    props.append(name)
                } else {
                    throw p.error("Unexpected '.\(name)'")
                }
            } else if p.consume("[") {
                let name = try p.parseString()
                try p.expect("]")
                guard calls.allSatisfy({ $0.name == "getSiblingDB" || $0.name == "getSisterDB" }) else { throw p.error("Unexpected '['") }
                props.append(name)
            } else {
                throw p.error("Unexpected text")
            }
        }
        guard !calls.isEmpty || !props.isEmpty else { throw DBError(L("Add a collection and a method, such as db.orders.find().") + " " + helpHint) }

        // db.getSiblingDB('x') / db.getCollection('y') at the start of the chain.
        var collection: String? = props.isEmpty ? nil : props.joined(separator: ".")
        while let first = calls.first, collection == nil || first.name == "getSiblingDB" || first.name == "getSisterDB" {
            if first.name == "getSiblingDB" || first.name == "getSisterDB" {
                guard let n = first.args.first?.stringValue else { throw DBError("\(first.name) needs a name") }
                targetDB = n
                calls.removeFirst()
                continue
            }
            if first.name == "getCollection" {
                guard let n = first.args.first?.stringValue else { throw DBError("getCollection needs a name") }
                collection = n
                calls.removeFirst()
                continue
            }
            break
        }
        guard let method = calls.first else { throw DBError(L("Add a method, such as .find().") + " " + helpHint) }
        let modifiers = Array(calls.dropFirst())
        if readOnly {
            let reads: Set<String> = ["find", "findOne", "aggregate", "countDocuments", "count", "estimatedDocumentCount", "distinct"]
            guard collection != nil, reads.contains(method.name) else { throw DBError(readOnlyRefusal) }
            var stages = method.args
            if case .array(let p)? = method.args.first { stages = p }
            if method.name == "aggregate",
               stages.contains(where: { if case .document(let d) = $0 { return d["$out"] != nil || d["$merge"] != nil }; return false }) {
                throw DBError(L("An aggregation with $out or $merge writes: it cannot run here."))
            }
        }

        guard let coll = collection else {
            return try runDatabaseMethod(method, driver: driver, db: targetDB)
        }
        return try runCollectionMethod(method, modifiers: modifiers, coll: coll, driver: driver, db: targetDB, defaultLimit: defaultLimit)
    }

    private static func doc(_ args: [BSON], _ i: Int, _ what: String) throws -> BSONDocument {
        guard i < args.count else { return BSONDocument() }
        guard case .document(let d) = args[i] else { throw DBError("\(what) must be a document { }") }
        return d
    }

    private static func ack(_ pairs: [(String, BSON)]) -> MongoShellResult {
        .value(.document(BSONDocument([("acknowledged", .bool(true))] + pairs)))
    }

    private static func runDatabaseMethod(_ m: Call, driver: MongoDriver, db: String) throws -> MongoShellResult {
        switch m.name {
        case "runCommand", "adminCommand":
            let target = m.name == "adminCommand" ? "admin" : db
            let cmd: BSONDocument
            if let s = m.args.first?.stringValue { cmd = BSONDocument([(s, .int32(1))]) } else { cmd = try doc(m.args, 0, "The command") }
            guard !cmd.isEmpty else { throw DBError("\(m.name) needs a command document") }
            return .documents([try driver.runCommand(cmd, db: target)])
        case "getCollectionNames":
            return .value(.array(try driver.listCollections(db: db).map { .string($0.name) }))
        case "getCollectionInfos":
            return .documents(try driver.listCollections(db: db).map {
                BSONDocument([("name", .string($0.name)), ("type", .string($0.type))])
            })
        case "createCollection":
            guard let n = m.args.first?.stringValue else { throw DBError("createCollection needs a name") }
            try driver.createCollection(db: db, name: n)
            return .message("Collection \(n) created")
        case "dropDatabase":
            try driver.dropDatabase(db)
            return .value(.document(BSONDocument([("ok", .int32(1)), ("dropped", .string(db))])))
        case "stats":
            return .documents([try driver.runCommand(BSONDocument([("dbStats", .int32(1))]), db: db)])
        case "version":
            return .value(try driver.serverInfo()["version"] ?? .null)
        case "serverBuildInfo", "buildInfo":
            return .documents([try driver.serverInfo()])
        case "getName":
            return .value(.string(db))
        default:
            throw DBError(String(format: L("Unknown method %@."), "db.\(m.name)()") + " " + helpHint)
        }
    }

    private static func runCollectionMethod(_ m: Call, modifiers: [Call], coll: String, driver: MongoDriver,
                                            db: String, defaultLimit: Int) throws -> MongoShellResult {
        let a = m.args
        switch m.name {
        case "find", "findOne":
            var filter = try doc(a, 0, "The filter")
            var projection = a.count > 1 ? try doc(a, 1, "The projection") : nil
            var sort: BSONDocument?
            var skip = 0
            var limit = m.name == "findOne" ? 1 : defaultLimit
            var countOnly = false
            for c in modifiers {
                switch c.name {
                case "sort": sort = try doc(c.args, 0, "sort()")
                case "skip": skip = c.args.first?.intValue ?? 0
                case "limit": let l = abs(c.args.first?.intValue ?? 0); limit = l == 0 ? defaultLimit : l
                case "projection", "project": projection = try doc(c.args, 0, "projection()")
                case "filter": filter = try doc(c.args, 0, "filter()")
                case "count", "itcount", "size": countOnly = true
                case "pretty", "toArray", "batchSize", "maxTimeMS", "comment", "hint", "allowDiskUse", "noCursorTimeout": break
                default: throw DBError("Unknown cursor method .\(c.name)()")
                }
            }
            if countOnly { return .value(.int64(Int64(try driver.count(db: db, coll: coll, filter: filter)))) }
            let docs = try driver.find(db: db, coll: coll, filter: filter, projection: projection, sort: sort, skip: skip, limit: limit)
            if m.name == "findOne" && docs.isEmpty { return .value(.null) }
            return .documents(docs)
        case "countDocuments", "count":
            return .value(.int64(Int64(try driver.count(db: db, coll: coll, filter: try doc(a, 0, "The filter")))))
        case "estimatedDocumentCount":
            return .value(.int64(Int64(try driver.estimatedCount(db: db, coll: coll))))
        case "aggregate":
            let pipeline: [BSON]
            if case .array(let p)? = a.first { pipeline = p } else { pipeline = a }
            var limit = defaultLimit
            for c in modifiers where c.name == "limit" { limit = c.args.first?.intValue ?? limit }
            return .documents(try driver.aggregate(db: db, coll: coll, pipeline: pipeline, limit: limit))
        case "distinct":
            guard let key = a.first?.stringValue else { throw DBError("distinct needs a field name") }
            return .value(.array(try driver.distinct(db: db, coll: coll, key: key, filter: try doc(a, 1, "The filter"))))
        case "insertOne", "save", "insert":
            if m.name == "insert", case .array? = a.first {
                return try runCollectionMethod(Call(name: "insertMany", args: a), modifiers: [], coll: coll, driver: driver, db: db, defaultLimit: defaultLimit)
            }
            let d = MongoDriver.withId(try doc(a, 0, "The document"))
            _ = try driver.insert(db: db, coll: coll, docs: [d])
            return ack([("insertedId", d["_id"] ?? .null)])
        case "insertMany":
            guard case .array(let items)? = a.first else { throw DBError("insertMany needs an array of documents") }
            let docs = try items.map { item -> BSONDocument in
                guard case .document(let d) = item else { throw DBError("insertMany needs documents") }
                return MongoDriver.withId(d)
            }
            let n = try driver.insert(db: db, coll: coll, docs: docs)
            return ack([("insertedCount", .int32(Int32(n))), ("insertedIds", .array(docs.map { $0["_id"] ?? .null }))])
        case "updateOne", "updateMany", "update":
            let filter = try doc(a, 0, "The filter")
            guard a.count > 1 else { throw DBError("\(m.name) needs a filter and an update") }
            let opts = try doc(a, 2, "The options")
            let multi = m.name == "updateMany" || opts["multi"] == .bool(true)
            let r = try driver.update(db: db, coll: coll, filter: filter, update: a[1], multi: multi, upsert: opts["upsert"] == .bool(true))
            return ack([("matchedCount", .int32(Int32(r.matched))), ("modifiedCount", .int32(Int32(r.modified)))])
        case "replaceOne":
            let filter = try doc(a, 0, "The filter")
            var replacement = try doc(a, 1, "The replacement")
            replacement["_id"] = nil
            let opts = try doc(a, 2, "The options")
            let r = try driver.update(db: db, coll: coll, filter: filter, update: .document(replacement), multi: false, upsert: opts["upsert"] == .bool(true))
            return ack([("matchedCount", .int32(Int32(r.matched))), ("modifiedCount", .int32(Int32(r.modified)))])
        case "deleteOne", "deleteMany", "remove":
            let multi = m.name != "deleteOne" && !(m.name == "remove" && a.count > 1 && (a[1] == .bool(true) || a[1].documentValue?["justOne"] == .bool(true)))
            let n = try driver.delete(db: db, coll: coll, filter: try doc(a, 0, "The filter"), multi: multi)
            return ack([("deletedCount", .int32(Int32(n)))])
        case "getIndexes", "indexes":
            return .documents(try driver.indexes(db: db, coll: coll))
        case "createIndex", "ensureIndex":
            let keys = try doc(a, 0, "The index keys")
            let opts = try doc(a, 1, "The options")
            try driver.createIndex(db: db, coll: coll, keys: keys, options: opts)
            return .value(opts["name"] ?? .string(MongoDriver.indexName(keys)))
        case "dropIndex":
            let name: String
            if let s = a.first?.stringValue { name = s } else { name = MongoDriver.indexName(try doc(a, 0, "The index")) }
            try driver.dropIndex(db: db, coll: coll, name: name)
            return .message("Index \(name) dropped")
        case "drop":
            try driver.dropCollection(db: db, name: coll)
            return .value(.bool(true))
        case "stats":
            return .documents([try driver.collStats(db: db, coll: coll)])
        default:
            throw DBError(String(format: L("Unknown method %@."), "db.\(coll).\(m.name)()") + " " + helpHint)
        }
    }
}


/// The shell tab's text as a script: commands separated by `;` or by line breaks, with comments and blank lines
/// ignored. A line break inside brackets, or before a line that starts with `.` (a chained call), does not end a
/// command. Pure: no driver, positions in UTF-16 units of the source (as the editor's ranges).
enum MongoScript {
    struct Command: Equatable {
        /// The command's text, comments blanked out (spaces), trimmed.
        var text: String
        /// Where it is in the source (UTF-16), from its first to its last character.
        var range: NSRange
        /// 1-based line and column of its first character.
        var line: Int
        var column: Int
    }

    /// `text` with every comment replaced by spaces (line breaks kept), so positions and line numbers do not move.
    /// Quotes are respected: `"//"` inside a string is not a comment.
    static func blankComments(_ text: String) -> String {
        var out: [UInt16] = []
        let u = Array(text.utf16)
        var i = 0
        var quote: UInt16? = nil
        let slash: UInt16 = 47, star: UInt16 = 42, nl: UInt16 = 10, space: UInt16 = 32, backslash: UInt16 = 92
        while i < u.count {
            let c = u[i]
            if let q = quote {
                out.append(c)
                if c == backslash, i + 1 < u.count { out.append(u[i + 1]); i += 2; continue }
                if c == q { quote = nil }
                i += 1
                continue
            }
            if c == 34 || c == 39 || c == 96 { quote = c; out.append(c); i += 1; continue }
            if c == slash, i + 1 < u.count, u[i + 1] == slash {
                while i < u.count, u[i] != nl { out.append(space); i += 1 }
                continue
            }
            if c == slash, i + 1 < u.count, u[i + 1] == star {
                out.append(space); out.append(space); i += 2
                while i < u.count, !(u[i] == star && i + 1 < u.count && u[i + 1] == slash) { out.append(u[i] == nl ? nl : space); i += 1 }
                if i < u.count { out.append(space); out.append(space); i += 2 }
                continue
            }
            out.append(c)
            i += 1
        }
        return String(utf16CodeUnits: out, count: out.count)
    }

    static func split(_ source: String) -> [Command] {
        let clean = Array(blankComments(source).utf16)
        var commands: [Command] = []
        var start: Int? = nil, depth = 0, quote: UInt16? = nil
        var i = 0
        func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 0xA0 || c == 0xFEFF }
        func finish(_ end: Int) {
            guard let s = start else { return }
            var e = end
            while e > s, isSpace(clean[e - 1]) { e -= 1 }
            if e > s {
                let text = String(utf16CodeUnits: Array(clean[s..<e]), count: e - s)
                var line = 1, col = 1
                for k in 0..<s { if clean[k] == 10 { line += 1; col = 1 } else { col += 1 } }
                commands.append(Command(text: text, range: NSRange(location: s, length: e - s), line: line, column: col))
            }
            start = nil
            depth = 0
        }
        /// The next character that is not white space after `k` (nil at the end).
        func nextVisible(_ k: Int) -> UInt16? {
            var j = k
            while j < clean.count, isSpace(clean[j]) { j += 1 }
            return j < clean.count ? clean[j] : nil
        }
        /// The last character that is not white space before `k` within the current command.
        func lastVisible(_ k: Int) -> UInt16? {
            var j = k - 1
            while let s = start, j >= s, isSpace(clean[j]) { j -= 1 }
            if let s = start, j >= s { return clean[j] }
            return nil
        }
        while i < clean.count {
            let c = clean[i]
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
            case 59 where depth == 0: finish(i); i += 1; continue
            case 10 where depth == 0:
                // A line break ends the command unless the command goes on: an open `.`/`,`/operator at the end of
                // this line, or a next line that starts with `.` (a chained call).
                let last = lastVisible(i), next = nextVisible(i + 1)
                if next == 46 || last == 46 || last == 44 { break }
                finish(i); i += 1; continue
            default: break
            }
            i += 1
        }
        finish(clean.count)
        return commands
    }

    /// The commands to run for a cursor or a selection: those the selection touches, or the one the cursor is in (or
    /// right after, on the same line; else the nearest one before it, else the first after it).
    static func commands(in source: String, selection: NSRange) -> [Command] {
        let all = split(source)
        if selection.length > 0 {
            return all.filter { NSIntersectionRange($0.range, selection).length > 0 }
        }
        let at = selection.location
        if let inside = all.first(where: { at >= $0.range.location && at <= NSMaxRange($0.range) }) { return [inside] }
        if let before = all.last(where: { NSMaxRange($0.range) <= at }) { return [before] }
        return all.first.map { [$0] } ?? []
    }

    /// An error of `command`, with where it is: "Line 2 · show colections: …". The parser's own "at line, column"
    /// counts from the command's start; it is turned into the line in the editor.
    static func located(_ message: String, _ command: Command) -> String {
        var msg = message
        var line = command.line
        if let r = msg.range(of: #" at line (\d+), column (\d+)$"#, options: .regularExpression) {
            let nums = msg[r].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            msg.removeSubrange(r)
            if nums.count == 2 {
                line = command.line + nums[0] - 1
                let col = nums[0] == 1 ? command.column + nums[1] - 1 : nums[1]
                let head = command.text.split(separator: "\n").first.map(String.init) ?? command.text
                return String(format: L("Line %d, column %d · %@: %@"), line, col, String(head.prefix(40)), msg)
            }
        }
        let head = command.text.split(separator: "\n").first.map(String.init) ?? command.text
        return String(format: L("Line %d · %@: %@"), line, String(head.prefix(40)), msg)
    }
}
