import Foundation

// A Global SQL block that uses the values another block returned (MECHANICS.md, "Global SQL", "Values of another
// block"): a semi-join sent to the database as a list, so it returns only the rows that can match.
//
//     WITH signups   AT @logs AS ( db.events.find({ kind: "signup" }, { _id: 0, user_id: 1 }) ),
//          customers AT @shop AS ( SELECT id, name FROM customers WHERE id IN (signups.user_id) )
//     SELECT …
//
// `signups` is read first; its distinct values, without the nulls, are then written in the place of `signups.user_id`.

/// How a block names another block's column, and how the values are written there.
enum GlobalSQLListStyle: Equatable {
    /// `x IN (block.column)` and `x NOT IN (block.column)`.
    case sql(SQLDialect, DBKind)
    /// `[block.column]`, in `{ $in: [block.column] }`.
    case mongo
    /// `[block.column]`, in an argument: `customers(ids: [block.column])`.
    case graphql
    /// `field in (block.column)` in a `$filter`.
    case odata

    /// Nil: blocks of this kind cannot use another's values (an OpenAPI endpoint has no common way to take a list).
    init?(_ kind: DBKind) {
        switch kind {
        case .mongo: self = .mongo
        case .graphql: self = .graphql
        case .odata, .businesscentral: self = .odata
        case .openapi, .redis: return nil
        default: self = .sql(GlobalSQLSource.dialect(kind), kind)
        }
    }

    var rules: GlobalSQLParser.Rules {
        switch self {
        case .sql(let d, _): return .sql(d)
        case .mongo: return .mongo
        case .graphql: return .graphql
        case .odata: return .sql(.sqlite)
        }
    }

    /// The most values one statement is sent with. SQL Server's own documentation warns of errors with many thousands.
    var maxValues: Int {
        switch self {
        case .sql(.sqlserver, _), .graphql: return 10_000
        case .odata: return 1_000
        default: return 100_000
        }
    }

    /// The longest text one statement may have with the values in it, in UTF-8 bytes: below what the engines take by
    /// default (MySQL's `max_allowed_packet`, BigQuery's query length, MongoDB's document size, a URL), and no more
    /// than `requireReadQuery` reads for the engines it guards.
    var maxBytes: Int {
        switch self {
        case .sql(_, .duckdb), .sql(_, .steampipe), .sql(_, .pawrly): return SQLReadOnly.maxLength
        case .sql(.bigquery, _): return 900_000
        case .sql: return 4_000_000
        case .mongo: return 12_000_000
        case .graphql: return 1_000_000
        case .odata: return 8_000
        }
    }
}

/// The values a block takes from another's column: distinct, without nulls.
struct GlobalSQLList: Sendable, Equatable {
    var values: [GlobalSQLValues.Local]
    /// The column's class in the block that read it; nil for a column of a local block.
    var type: SQLTypeClass?
}

enum GlobalSQLLinks {
    /// One use of another block's column in a body.
    struct Ref: Equatable, Sendable {
        /// As written.
        var block: String
        var column: String
        /// What the values replace, in UTF-16 units of the body: from `IN` or `NOT IN` (OData: from the field) to the
        /// closing parenthesis; for MongoDB and GraphQL, the brackets.
        var range: NSRange
        var negated = false
        /// OData: the field compared.
        var field = ""
        var key: String { block.lowercased() }
    }

    /// A use and the values that go in its place.
    struct Use: Equatable, Sendable {
        var ref: Ref
        var list: GlobalSQLList
    }

    /// What one block waits for.
    struct Link: Equatable, Sendable {
        var refs: [Ref] = []
        /// The blocks with a database that must be read before it (also through local blocks), lowercased.
        var needs: Set<String> = []
        /// The local blocks those values are computed with, as written.
        var locals: [String] = []
        var recursive = false
    }

    // MARK: finding them

    private enum Clause { case none, with, from, on, other }

    /// Every `IN (a.b)` (or `[a.b]`) of a body, and the tables and aliases the body itself names in its FROM (for SQL).
    static func scan(_ body: String, _ style: GlobalSQLListStyle) -> (refs: [Ref], own: Set<String>) {
        var s = GlobalSQLParser.Scanner(Array(body.utf16))
        let rules = style.rules
        var refs: [Ref] = [], own = Set<String>()

        /// `name . name` and `close`, from `s.i`; nil (with `s.i` put back) when something else is there.
        func pair(_ close: Character) -> (String, String, Int)? {
            let mark = s.i
            s.skipTrivia(rules)
            if let a = s.identifier() {
                s.skipTrivia(rules)
                if s.peek(".") {
                    s.i += 1
                    s.skipTrivia(rules)
                    if let b = s.identifier() {
                        s.skipTrivia(rules)
                        if s.peek(close) { s.i += 1; return (a, b, s.i) }
                    }
                }
            }
            s.i = mark
            return nil
        }

        if style == .mongo || style == .graphql {
            while s.i < s.u.count {
                let before = s.i
                s.skipTrivia(rules)
                if s.i >= s.u.count { break }
                if s.i != before { continue }
                if let closed = s.passQuoted(rules) { if closed { continue } else { break } }
                let at = s.i
                s.i += 1
                if s.u[at] == 91, let (a, b, end) = pair("]") {
                    refs.append(Ref(block: a, column: b, range: NSRange(location: at, length: end - at)))
                }
            }
            return (refs, own)
        }

        let options = GlobalSQLParser.Scanner.options(rules)
        var stack: [Clause] = []
        var clause = Clause.none
        var notAt: Int?                     // where the NOT just before starts
        var afterComma = false
        var path: (text: String, at: Int)?  // the word just before (`a`, `a/b`): OData's field
        while s.i < s.u.count {
            let before = s.i
            s.skipTrivia(rules)
            if s.i >= s.u.count { break }
            if s.i != before { continue }
            let c = s.u[s.i], at = s.i
            let previousNot = notAt, previousPath = path, comma = afterComma
            notAt = nil
            path = nil
            afterComma = c == 44
            if c == 40 { stack.append(clause); clause = .none; s.i += 1; continue }
            if c == 41 { clause = stack.popLast() ?? .none; s.i += 1; continue }
            // A quoted name is read as one; any other quoted text is a string, passed over.
            let bare = GlobalSQLParser.Scanner.isWordStart(c)
            guard bare || (c == 34 && !options.double) || c == 96 || (c == 91 && options.bracketIdentifiers), let name = s.identifier() else {
                if let closed = s.passQuoted(rules) { if !closed { break } } else { s.i += 1 }
                if c == 47, let p = previousPath { path = (p.text + "/", p.at) }
                continue
            }
            if let p = previousPath, p.text.hasSuffix("/") { path = (p.text + name, p.at) } else { path = (name, at) }
            switch bare ? name.uppercased() : "" {
            case "IN":
                let afterIn = s.i
                s.skipTrivia(rules)
                if s.peek("(") {
                    s.i += 1
                    if let (a, b, end) = pair(")") {
                        if style == .odata {
                            if let p = previousPath, !p.text.hasSuffix("/") {
                                refs.append(Ref(block: a, column: b, range: NSRange(location: p.at, length: end - p.at), field: p.text))
                            }
                        } else {
                            let from = previousNot ?? at
                            refs.append(Ref(block: a, column: b, range: NSRange(location: from, length: end - from), negated: previousNot != nil))
                        }
                        path = nil
                        continue
                    }
                }
                s.i = afterIn
            case "NOT": notAt = at
            case "WITH": if clause == .none { clause = .with }
            case "FROM", "JOIN": clause = .from
            case "ON", "USING": clause = .on
            case "SELECT", "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "OFFSET", "FETCH", "UNION", "INTERSECT", "EXCEPT", "WINDOW",
                 "QUALIFY", "VALUES", "SET":
                clause = .other
            default:
                // A table or an alias of its FROM, or a name its own WITH gives: not followed by a dot.
                guard clause == .from || clause == .with || (clause == .on && comma) else { break }
                let mark = s.i
                s.skipTrivia(rules)
                // BigQuery's `project.dataset.table` in one pair of quotes: its last part is the table's name.
                if !s.peek(".") { own.insert(name.lowercased()); own.insert((name.split(separator: ".").last.map(String.init) ?? name).lowercased()) }
                s.i = mark
            }
        }
        return (refs, own)
    }

    /// The uses of other blocks' columns in the body of the block `name`. A name the body itself has in its FROM is its
    /// own table, and never the block: what ran before this existed means the same.
    static func refs(_ body: String, name: String, blocks: Set<String>, style: GlobalSQLListStyle) -> [Ref] {
        let (found, own) = scan(body, style)
        return found.filter { $0.key != name.lowercased() && blocks.contains($0.key) && !own.contains($0.key) }
    }

    /// What each block with a database waits for (only those that wait), by lowercased name. Throws when blocks wait
    /// for each other.
    static func links(_ q: GlobalSQLQuery, style: (String) -> GlobalSQLListStyle?) throws -> [String: Link] {
        let names = Set(q.blocks.map { $0.name.lowercased() })
        let byName = Dictionary(q.blocks.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        // The blocks each local block reads (a recursive one's own name aside).
        var reads: [String: Set<String>] = [:]
        for b in q.blocks where b.alias == nil {
            let key = b.name.lowercased()
            reads[key] = scan(b.body, .sql(.sqlite, .sqlite)).own.intersection(names).subtracting([key])
        }
        var out: [String: Link] = [:]
        for b in q.sources {
            guard let style = style(b.alias ?? "") else { continue }
            let refs = refs(b.body, name: b.name, blocks: names, style: style)
            guard !refs.isEmpty else { continue }
            var link = Link(refs: refs, recursive: q.recursive)
            var locals = Set<String>(), queue = refs.map(\.key)
            while let n = queue.popLast() {
                guard let found = byName[n] else { continue }
                if found.alias != nil { link.needs.insert(n); continue }
                if locals.insert(n).inserted { queue += reads[n] ?? [] }
            }
            link.locals = q.blocks.filter { locals.contains($0.name.lowercased()) }.map(\.definition)
            out[b.name.lowercased()] = link
        }
        // A block that waits, in the end, for itself.
        for b in q.sources {
            let key = b.name.lowercased()
            var seen = Set<String>(), queue = Array(out[key]?.needs ?? [])
            while let n = queue.popLast() {
                if n == key {
                    throw GlobalSQLError(message: String(format: L("The block %@ needs values that depend on its own rows: no block can be read first."), b.name),
                                         offset: b.start)
                }
                if seen.insert(n).inserted { queue += out[n]?.needs ?? [] }
            }
        }
        return out
    }

    // MARK: the values

    /// The values of `ref`'s column, from the local database. Runs on the store's queue. `types`: its block's columns'
    /// (nil for a local block). `guessed`: the block returned nothing that names its columns, so any name is fine.
    static func list(_ ref: Ref, _ link: Link, types: [SQLTypeClass]?, guessed: Bool, limit: Int, driver d: SQLiteDriver) throws -> GlobalSQLList {
        if guessed { return GlobalSQLList(values: []) }
        _ = try d.execute("PRAGMA query_only = 1")
        defer { _ = try? d.execute("PRAGMA query_only = 0") }
        let q = { (s: String) in d.dialect.quoteIdent(s) }
        let with = link.locals.isEmpty ? "" : "WITH " + (link.recursive ? "RECURSIVE " : "") + link.locals.joined(separator: ",\n") + "\n"
        // The column is looked up first: SQLite reads a quoted name it does not know as a string.
        let names = try d.send(with + "SELECT * FROM \(q(ref.block)) LIMIT 0").last?.columns.map(\.name) ?? []
        guard let i = names.firstIndex(of: ref.column) ?? names.firstIndex(where: { $0.caseInsensitiveCompare(ref.column) == .orderedSame }) else {
            throw DBError(String(format: L("The block %@ has no column %@. It has: %@"), ref.block, ref.column, names.joined(separator: ", ")))
        }
        let sql = with + "SELECT DISTINCT typeof(v), v FROM (SELECT \(q(names[i])) AS v FROM \(q(ref.block))) WHERE v IS NOT NULL LIMIT \(limit + 1)"
        let rows = try d.send(sql).last?.rows ?? []
        guard rows.count <= limit else {
            throw DBError(String(format: L("%@ has more than %@ different values, too many to send in one query: filter that block first."),
                                 ref.block + "." + ref.column, limit.formatted()))
        }
        var out: [GlobalSQLValues.Local] = []
        out.reserveCapacity(rows.count)
        for r in rows {
            guard r.count == 2, let v = r[1] else { continue }
            switch r[0] {
            case "integer": out.append(Int64(v).map { .integer($0) } ?? .text(v))
            case "real": out.append(Double(v).map { .real($0) } ?? .text(v))
            default: out.append(.text(v))
            }
        }
        return GlobalSQLList(values: out, type: types.flatMap { i < $0.count ? $0[i] : nil })
    }

    // MARK: writing them

    /// `body` with each use replaced by what `write` gives for it (and its place in `uses`).
    static func fill(_ body: String, _ uses: [Use], write: (Int, Use) throws -> String) rethrows -> String {
        let ns = body as NSString
        var out = "", at = 0
        for (i, use) in uses.enumerated().sorted(by: { $0.element.ref.range.location < $1.element.ref.range.location }) {
            out += ns.substring(with: NSRange(location: at, length: use.ref.range.location - at))
            out += try write(i, use)
            at = NSMaxRange(use.ref.range)
        }
        return out + ns.substring(from: at)
    }

    /// The body as it is sent (every style but OData's, which `BusinessCentralDriver.block` writes), no longer than
    /// its engine takes.
    static func sent(_ body: String, _ uses: [Use], style: GlobalSQLListStyle) throws -> String {
        guard !uses.isEmpty else { return body }
        let text = fill(body, uses) { _, use in
            let list = use.list
            switch style {
            case .sql(let d, let kind): return sql(use, dialect: d, kind: kind)
            case .mongo: return "[" + list.values.flatMap { mongo($0, list.type) }.joined(separator: ", ") + "]"
            case .graphql, .odata: return "[" + list.values.map { graphql($0, list.type) }.joined(separator: ", ") + "]"
            }
        }
        try checkSize(text.utf8.count, uses, style)
        return text
    }

    static func checkSize(_ bytes: Int, _ uses: [Use], _ style: GlobalSQLListStyle) throws {
        guard bytes > style.maxBytes else { return }
        let n = uses.reduce(0) { $0 + $1.list.values.count }
        throw DBError(String(format: L("Its query would be too long with the %@ values of %@: filter that block first."),
                             n.formatted(), uses.map { $0.ref.block + "." + $0.ref.column }.joined(separator: ", ")))
    }

    /// `IN (…)` with the values. An empty list matches nothing (`NOT IN`: everything), written as each engine reads it
    /// whatever the type of what is compared.
    static func sql(_ use: Use, dialect d: SQLDialect, kind: DBKind) -> String {
        let list = use.list, negated = use.ref.negated
        let word = negated ? "NOT IN " : "IN "
        guard list.values.isEmpty else {
            return word + "(" + list.values.map { literal($0, list.type, d, kind) }.joined(separator: ", ") + ")"
        }
        switch (d, kind) {
        case (_, .postgres), (_, .steampipe): return negated ? "<> ALL ('{}')" : "= ANY ('{}')"
        case (_, .duckdb), (.sqlite, _): return word + "(SELECT NULL WHERE 1 = 0)"
        case (.mysql, _): return word + "(SELECT NULL FROM DUAL WHERE 1 = 0)"
        case (.sqlserver, _): return word + "(SELECT CAST(NULL AS nvarchar(1)) WHERE 1 = 0)"
        default: return negated ? "IS NOT NULL" : "IN (NULL)"
        }
    }

    /// One value as a literal of `d`. Text comes from another database, so nothing in it may end the literal whatever
    /// the server's settings: one with a backslash or a control character goes in hex where a backslash may or may
    /// not escape. An integer goes in quotes where a quoted value takes the type of what it is compared with
    /// (PostgreSQL, DuckDB, SQL Server), so it also finds a text column's.
    static func literal(_ v: GlobalSQLValues.Local, _ type: SQLTypeClass?, _ d: SQLDialect, _ kind: DBKind) -> String {
        let text: String
        switch v {
        case .null: return "NULL"
        case .integer(let n):
            if type == .boolean { return d == .postgres || d == .bigquery ? (n == 0 ? "FALSE" : "TRUE") : String(n) }
            return [.postgres, .steampipe, .duckdb, .sqlserver].contains(kind) ? "'\(n)'" : String(n)
        case .real(let x): return x.isFinite ? number(x) : d.literal(String(x))
        case .text(let t): text = t
        }
        if type?.isNumber == true, DumpLiteral.isPlainNumber(text) { return text }
        if type == .binary { return DumpLiteral.literal(text, DumpLiteral.kind(for: .binary, dialect: d), dialect: d) }
        let odd = text.unicodeScalars.contains { $0 == "\\" || $0.value < 32 || $0.value == 127 }
        switch d {
        case .mysql where odd: return "CONVERT(X'\(Array(text.utf8).hex)' USING utf8mb4)"
        case .bigquery where odd || text.contains("'"): return "SAFE_CONVERT_BYTES_TO_STRING(FROM_HEX('\(Array(text.utf8).hex)'))"
        case .sqlite where odd: return "CAST(X'\(Array(text.utf8).hex)' AS TEXT)"
        case .sqlserver where odd:
            let bytes = text.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }
            return "CONVERT(nvarchar(\(text.utf16.count > 4000 ? "max" : "4000")), 0x\(bytes.hex))"
        default: return d.literal(text)
        }
    }

    /// A double as every engine reads it: `10.5`, `12`, `1e+20`.
    static func number(_ x: Double) -> String {
        if x == x.rounded(), abs(x) < 1e15 { return String(Int64(x)) }
        return String(x)
    }

    /// One value in MongoDB's shell syntax. What a cell shows as text may be another type there: 24 hex digits are
    /// looked for as text and as an ObjectId, a UUID as text and as a UUID, an ISO moment as text and as a date.
    static func mongo(_ v: GlobalSQLValues.Local, _ type: SQLTypeClass?) -> [String] {
        switch v {
        case .null: return []
        case .integer(let n): return [type == .boolean ? (n == 0 ? "false" : "true") : String(n)]
        case .real(let x): return x.isFinite ? [number(x)] : []
        case .text(let t):
            let s = json(t)
            if type?.isNumber == true, DumpLiteral.isPlainNumber(t) { return ["NumberDecimal(\(s))"] }
            if t.utf8.count == 24, t.utf8.allSatisfy({ bsonHexNibble($0) != nil }) { return [s, "ObjectId(\(s))"] }
            if t.utf8.count == 36, SQLValue.isUUID(t) { return [s, "UUID(\(s))"] }
            if (20...30).contains(t.utf8.count), t.hasSuffix("Z"), SQLValue.isISOMoment(t) { return [s, "ISODate(\(s))"] }
            return [s]
        }
    }

    /// One value as a GraphQL literal: a number bare (an `ID` takes an integer too), anything else a string.
    static func graphql(_ v: GlobalSQLValues.Local, _ type: SQLTypeClass?) -> String {
        switch v {
        case .null: return "null"
        case .integer(let n): return type == .boolean ? (n == 0 ? "false" : "true") : String(n)
        case .real(let x): return x.isFinite ? number(x) : "null"
        case .text(let t): return type?.isNumber == true && DumpLiteral.isPlainNumber(t) ? t : json(t)
        }
    }

    private static func json(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            default:
                if u.value < 0x20 || u.value == 0x2028 || u.value == 0x2029 {
                    let h = String(u.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - h.count) + h
                } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    /// `(field eq a or field eq b)`, each value as the field's type wants it (`FilterOData`). An empty list: two values
    /// the field cannot have at once.
    static func odata(_ use: Use, columns: [FilterColumn], enums: [String: [String]]) throws -> String {
        let ref = use.ref, list = use.list
        guard let c = columns.first(where: { $0.name == ref.field }) else {
            throw DBError(String(format: L("The column %@ is not in this table."), ref.field))
        }
        func equal(_ v: String) throws -> String {
            do { return try FilterOData.columnClause(FilterRule(target: .column(c.name), op: .equal, value: v), column: c, enums: enums) }
            catch let p as ValueProblem { throw DBError(p.message) }
        }
        if list.values.isEmpty {
            let samples = [enums[c.name] ?? [], ["0", "1"], ["true", "false"], ["2000-01-01", "2000-01-02"],
                           ["2000-01-01T00:00:00Z", "2000-01-02T00:00:00Z"],
                           ["00000000-0000-0000-0000-000000000000", "00000000-0000-0000-0000-000000000001"]]
            for s in samples where s.count > 1 {
                if let a = try? equal(s[0]), let b = try? equal(s[1]), a != b { return "(\(a) and \(b))" }
            }
            throw DBError(String(format: L("%@ has no values to look for."), ref.block + "." + ref.column))
        }
        return "(" + (try list.values.map { v -> String in
            switch v {
            case .null: return "\(c.name) eq null"
            case .integer(let n): return try equal(list.type == .boolean ? (n == 0 ? "false" : "true") : String(n))
            case .real(let x): return try equal(number(x))
            case .text(let t): return try equal(t)
            }
        }).joined(separator: " or ") + ")"
    }

    /// `s` inside a URL's query: everything that would end it or the option it is in is encoded.
    static func urlEncoded(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+#&=?;%")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    // MARK: completion

    /// A block's or a column's name as a use writes it: quoted when it is not a plain word.
    static func written(_ name: String) -> String {
        var s = GlobalSQLParser.Scanner(Array(name.utf16))
        if s.word() != nil, s.i == s.u.count { return name }
        return "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Where another block's values can go: just after `IN (` or `[` (`block` nil: its name is being typed), or after
    /// `IN (signups.` (the column's).
    static func place(_ body: String, cursor: Int, style: GlobalSQLListStyle) -> (block: String?, typed: String, start: Int)? {
        let ns = body as NSString
        guard cursor >= 0, cursor <= ns.length else { return nil }
        let from = max(0, cursor - 400)
        let before = ns.substring(with: NSRange(location: from, length: cursor - from))
        let open = style == .mongo || style == .graphql ? #"\["# : #"(?i:\bIN)\s*\("#
        guard let re = try? NSRegularExpression(pattern: open + #"\s*(?:([A-Za-z_][A-Za-z0-9_]*)\.)?([A-Za-z0-9_]*)$"#),
              let m = re.firstMatch(in: before, range: NSRange(location: 0, length: (before as NSString).length)) else { return nil }
        let b = before as NSString
        let block = m.range(at: 1).location == NSNotFound ? nil : b.substring(with: m.range(at: 1))
        return (block, b.substring(with: m.range(at: 2)), from + m.range(at: 2).location)
    }
}
