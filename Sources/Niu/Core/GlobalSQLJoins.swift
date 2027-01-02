import Foundation
import SQLite3

/// Text compared without case, accents or trailing spaces, as many databases' own collations do and SQLite does not.
/// In the local database it is the collation `AI_CI`: `ON a.email = b.email COLLATE AI_CI`.
enum GlobalSQLCollation {
    static let name = "AI_CI"

    /// What two texts that compare equal have in common.
    static func key(_ s: String) -> String {
        var s = s
        if s.utf8.allSatisfy({ $0 < 128 }) { s = s.lowercased() } else {
            s = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        while s.utf8.last == 32 { s.removeLast() }
        return s
    }

    static func add(to db: OpaquePointer?) {
        guard let db else { return }
        sqlite3_create_collation_v2(db, name, SQLITE_UTF8, nil, { _, n1, p1, n2, p2 in
            let a = UnsafeRawBufferPointer(start: p1, count: Int(n1)), b = UnsafeRawBufferPointer(start: p2, count: Int(n2))
            if a.allSatisfy({ $0 < 128 }), b.allSatisfy({ $0 < 128 }) { return GlobalSQLCollation.ascii(a, b) }
            let x = GlobalSQLCollation.key(String(decoding: a, as: UTF8.self)), y = GlobalSQLCollation.key(String(decoding: b, as: UTF8.self))
            // By their bytes, the order `ascii` has too: an index sorts both kinds together.
            return x.utf8.elementsEqual(y.utf8) ? 0 : x.utf8.lexicographicallyPrecedes(y.utf8) ? -1 : 1
        }, nil)
    }

    /// `key`'s order for two ASCII texts, without making them.
    private static func ascii(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer) -> Int32 {
        func length(_ x: UnsafeRawBufferPointer) -> Int { var n = x.count; while n > 0, x[n - 1] == 32 { n -= 1 }; return n }
        func lower(_ c: UInt8) -> UInt8 { c >= 65 && c <= 90 ? c + 32 : c }
        let n = length(a), m = length(b)
        for i in 0..<min(n, m) {
            let x = lower(a[i]), y = lower(b[i])
            if x != y { return x < y ? -1 : 1 }
        }
        return n == m ? 0 : n < m ? -1 : 1
    }
}

/// The join check of a Global SQL run: how many rows of one block each row of another matched, which sums count a row
/// more than once because of it, and the text keys a JOIN leaves apart only for their case, accents or trailing spaces.
///
/// It asks the local database, over the FROM and WHERE the statement itself has, so it takes nothing for granted about
/// the sources: neither their keys nor their collations. What it cannot read it says nothing about. Called on the
/// local database's queue, after the result is shown, for `seconds` at most.
enum GlobalSQLJoins {
    /// A place in the query: in the final statement, or in the body of a local block.
    struct Place: Equatable, Sendable {
        var block: String?
        var offset: Int
    }

    struct Example: Equatable, Sendable {
        var key: String
        var rows: Int
    }

    /// A row of `one` matched several rows of `many`.
    struct Repeat: Equatable, Sendable {
        var one: String
        var many: String
        var place: Place
        /// The rows of `one` that matched more than one, and the most one of them matched.
        var rows: Int
        var most: Int
        /// The column the examples' keys are of.
        var key: String
        var examples: [Example]
    }

    /// An aggregate that counts a row more than once within a group.
    struct Sum: Equatable, Sendable {
        /// As written: `SUM(o.total)`.
        var expression: String
        /// The blocks whose rows it adds up, and the one whose rows repeat them (nil: several, or not known).
        var of: [String]
        var cause: String?
        var most: Int
        /// How many of those rows are counted more than once.
        var rows: Int
        var place: Place
    }

    /// Values that a comparison of two text columns leaves apart only for their case, accents or trailing spaces.
    struct Near: Equatable, Sendable {
        struct Pair: Equatable, Sendable { var left: String, right: String }
        /// As written: `c.email`.
        var left: String
        var right: String
        var place: Place
        var count: Int
        var examples: [Pair]
        /// What to put in the text so that they match: `length` characters at `at` give way to `text`. Nil: USING.
        var fix: Fix?
    }

    struct Fix: Equatable, Sendable {
        var at: Place
        var length: Int
        var text: String
    }

    struct Report: Equatable, Sendable {
        /// The joins looked at.
        var joins = 0
        var repeats: [Repeat] = []
        var sums: [Sum] = []
        var nears: [Near] = []
        /// False when the time ran out before the end.
        var complete = true

        var warnings: Int { sums.count + nears.count }
    }

    static func check(_ final: String, query: GlobalSQLQuery, driver: SQLiteDriver, seconds: Double = 3,
                      stopped: @escaping () -> Bool = { false }) -> Report {
        guard let db = driver.db else { return Report() }
        let c = Checker(db: db, tables: Dictionary(query.sources.map { ($0.name.lowercased(), $0.name) }, uniquingKeysWith: { a, _ in a }),
                        limit: Limit(until: Date().addingTimeInterval(seconds), stopped: stopped))
        // SQLite asks it every some thousand steps, so that a long statement ends too.
        sqlite3_progress_handler(db, 20_000, { Unmanaged<Limit>.fromOpaque($0!).takeUnretainedValue().over ? 1 : 0 },
                                 Unmanaged.passUnretained(c.limit).toOpaque())
        defer { withExtendedLifetime(c) { sqlite3_progress_handler(db, 0, nil, nil) } }
        do {
            var local: [GlobalSQLOrigins.Local] = []
            for b in query.blocks where b.alias == nil {
                try c.statement(b.body, block: b.name, base: 0, local: local, depth: 0)
                local.append(.init(name: b.name, columns: b.columns, body: b.body, definition: b.definition))
            }
            try c.statement(final, block: nil, base: 0, local: local, depth: 0)
        } catch { c.report.complete = false }
        return c.report
    }

    private struct TimeUp: Error {}

    private final class Limit {
        let until: Date
        let stopped: () -> Bool
        init(until: Date, stopped: @escaping () -> Bool) { self.until = until; self.stopped = stopped }
        var over: Bool { stopped() || Date() > until }
    }

    private typealias Origins = GlobalSQLOrigins
    private typealias Tokens = ArraySlice<GlobalSQLOrigins.Token>

    private final class Checker {
        let db: OpaquePointer
        /// The blocks with a database: their tables' names as written, by the lowercased ones.
        let tables: [String: String]
        let limit: Limit
        var report = Report()

        init(db: OpaquePointer, tables: [String: String], limit: Limit) { self.db = db; self.tables = tables; self.limit = limit }

        /// A statement and the ones in its own WITH and FROM. `base` is where its text starts in the block's.
        func statement(_ sql: String, block: String?, base: Int, local outer: [Origins.Local], depth: Int) throws {
            guard depth < 6 else { return }
            let u = Array(sql.utf16)
            var t = Origins.tokens(u), local = outer
            if t.first?.word == "with" {
                let (own, rest) = Origins.blocks(t, u)
                for o in own {
                    try statement(o.body, block: block, base: base + o.bodyStart, local: local, depth: depth + 1)
                    local.append(o)
                }
                t = Array(t[rest...])
            }
            for b in Origins.branches(t) { try select(b, u, block: block, base: base, local: local, depth: depth) }
        }

        /// One of the things the FROM reads, ready to be counted.
        struct Item {
            var from: Origins.FromItem
            /// How it is called in a message.
            var name: String
            /// What tells its rows apart; nil: nothing does (a table-valued function).
            var id: String?
            /// What it is read as in the check's own statements.
            var text: String
            var columns: [String]

            func quoted(_ column: String) -> String { GlobalSQLJoins.quoted(from.alias) + "." + GlobalSQLJoins.quoted(column) }
        }

        /// A comparison `a = b` the joined rows all meet, between columns of two items (the later one is `right`).
        struct Pair {
            var left: Int, leftColumn: String, leftText: String
            var right: Int, rightColumn: String, rightText: String
            var collation: String
            var fix: Fix?
        }

        private func select(_ t: Tokens, _ u: [UInt16], block: String?, base: Int, local: [Origins.Local], depth: Int) throws {
            guard let first = t.first, first.word == "select" else { return }
            let d = first.depth
            func text(_ r: Range<Int>) -> String { String(decoding: u[r], as: UTF16.self) }
            func text(_ s: Tokens) -> String { s.first.map { text($0.start..<(s.last?.end ?? $0.end)) } ?? "" }
            // Its clauses.
            let heads: Set<String> = ["from", "where", "group", "having", "window", "order", "limit"]
            let at = t.indices.filter { t[$0].depth == d && t[$0].word.map(heads.contains) == true }
            func clause(_ w: String) -> Tokens? {
                guard let k = at.firstIndex(where: { t[$0].word == w }) else { return nil }
                return t[at[k]..<(k + 1 < at.count ? at[k + 1] : t.endIndex)]
            }
            guard let from = clause("from") else { return }
            var list = t[(t.startIndex + 1)..<(at.first ?? t.endIndex)]
            if let w = list.first?.word, w == "distinct" || w == "all" { list = list.dropFirst() }

            let found = Origins.names(from, u)
            for f in found { if let b = f.body { try statement(b, block: block, base: base + f.bodyStart, local: local, depth: depth + 1) } }
            guard found.count > 1, found.count <= 8 else { return }
            let with = local.isEmpty ? "" : "WITH " + local.map(\.definition).joined(separator: ",\n") + "\n"

            // What tells each one's rows apart: a block's table has its rowid; a local block or a subquery gets a number.
            var items: [Item] = []
            for (i, f) in found.enumerated() {
                // `FROM a JOIN (b JOIN c …)`: its tables are not known by their place here.
                if let b = f.body, !["select", "with", "values"].contains(Origins.tokens(Array(b.utf16)).first?.word ?? "") { return }
                var f = f
                if f.alias.isEmpty { f.alias = "niu subquery \(i)" }
                let isLocal = local.contains { $0.name.lowercased() == f.table }
                let own = f.isFunction ? nil : isLocal ? local.last { $0.name.lowercased() == f.table }?.name : tables[f.table]
                var name = own ?? (f.table.isEmpty ? (f.alias.hasPrefix("niu ") ? L("the subquery") : f.alias) : f.table)
                if !f.table.isEmpty, found.contains(where: { $0.table == f.table && $0.alias != f.alias }) { name += " (\(f.alias))" }
                guard !f.isFunction else {
                    items.append(Item(from: f, name: name, id: nil, text: text(f.whole), columns: []))
                    continue
                }
                guard let c = Origins.describe(with + "SELECT * FROM " + text(f.source), db) else { return }
                let columns = c.map(\.name), lower = Set(columns.map { $0.lowercased() })
                if !isLocal, tables[f.table] != nil, let row = ["rowid", "_rowid_", "oid"].first(where: { !lower.contains($0) }) {
                    items.append(Item(from: f, name: name, id: GlobalSQLJoins.quoted(f.alias) + "." + row, text: text(f.whole), columns: columns))
                } else {
                    let row = GlobalSQLJoins.quoted("niu row \(i)")
                    items.append(Item(from: f, name: name, id: GlobalSQLJoins.quoted(f.alias) + "." + row,
                                      text: "(SELECT *, row_number() OVER () AS \(row) FROM \(text(f.source))) AS \(GlobalSQLJoins.quoted(f.alias))", columns: columns))
                }
            }
            report.joins += items.count - 1

            var source = "", end = from.first!.start
            for i in items { source += text(end..<i.from.whole.lowerBound) + i.text; end = i.from.whole.upperBound }
            source += text(end..<from.last!.end)
            let filter = clause("where").map { text($0.dropFirst()) }
            /// The joined rows that have a row of each of `ids`.
            func joined(_ ids: [String]) -> String {
                " \(source)\nWHERE " + (ids.map { "\($0) IS NOT NULL" } + (filter.map { ["(\($0)\n)"] } ?? [])).joined(separator: " AND ")
            }
            func place(_ i: Int) -> Place { Place(block: block, offset: base + items[i].from.source.lowerBound) }

            let pairs = self.pairs(from, clause("where"), items: items, u, block: block, base: base)
            func key(_ i: Int) -> String? {
                pairs.first { $0.left == i }?.leftColumn ?? pairs.first { $0.right == i }?.rightColumn ?? items[i].columns.first
            }

            // Each join, both ways.
            for right in 1..<items.count {
                let left = pairs.filter { $0.right == right }.map(\.left).max() ?? right - 1
                for (one, many) in [(left, right), (right, left)] {
                    guard let a = items[one].id, let b = items[many].id, let k = key(one) else { continue }
                    let counted = "SELECT \(items[one].quoted(k)) AS k, count(DISTINCT \(b)) AS n\(joined([a])) GROUP BY \(a) HAVING n > 1"
                    guard let r = try rows(with + "SELECT count(*), max(n) FROM (\(counted))")?.first,
                          let n = r[0].flatMap({ Int($0) }), n > 0, let most = r[1].flatMap({ Int($0) }) else { continue }
                    let top = try rows(with + "\(counted) ORDER BY n DESC, k LIMIT 20") ?? []
                    report.repeats.append(Repeat(one: items[one].name, many: items[many].name, place: place(right), rows: n, most: most, key: k,
                                                 examples: top.map { Example(key: $0[0] ?? "NULL", rows: $0[1].flatMap { Int($0) } ?? 0) }))
                }
            }

            // The aggregates: the rows each one adds up, told apart within each group.
            let groups = clause("group").map { self.groups($0, list: list, items: items, text: { text($0) }) } ?? []
            var asked: [[Int]: (rows: Int, most: Int, cause: Int?)?] = [:]
            for (expression, of) in aggregates(list, items: items, text: { text($0) })
                + (clause("having").map { aggregates($0, items: items, text: { text($0) }) } ?? [])
                + (clause("order").map { aggregates($0, items: items, text: { text($0) }) } ?? []) {
                let ids = of.compactMap { items[$0].id }
                guard ids.count == of.count, !report.sums.contains(where: { $0.expression == expression && $0.place.block == block }) else { continue }
                if asked[of] == nil {
                    let others = items.indices.filter { !of.contains($0) && items[$0].id != nil }
                    let counts = others.map { ", count(DISTINCT \(items[$0].id!)) AS d\($0)" }.joined()
                    let sql = with + "SELECT count(*), max(n)" + others.map { ", max(d\($0))" }.joined()
                        + " FROM (SELECT count(*) AS n\(counts)\(joined(ids)) GROUP BY \((ids + groups).joined(separator: ", ")) HAVING n > 1)"
                    let r = try rows(sql)?.first?.map { $0.flatMap { Int($0) } ?? 0 }
                    asked[of] = .some(r.flatMap { r in
                        guard r[0] > 0 else { return nil }
                        let best = others.indices.max { r[2 + $0] < r[2 + $1] }.flatMap { r[2 + $0] > 1 ? $0 : nil }
                        return (r[0], best.map { r[2 + $0] } ?? r[1], best.map { others[$0] })
                    })
                }
                guard case .some(.some(let a)) = asked[of] else { continue }
                report.sums.append(Sum(expression: expression, of: of.map { items[$0].name }, cause: a.cause.map { items[$0].name }, most: a.most,
                                       rows: a.rows, place: place(max(1, a.cause.map { max($0, of.max() ?? 0) } ?? items.count - 1))))
            }

            for p in pairs {
                if let n = try near(p, items, with: with, place: place(p.right), text: { text($0) }) { report.nears.append(n) }
            }
        }

        // MARK: comparisons

        /// The `a = b` of each ON and of the WHERE, when everything around them is AND, and the columns of each USING.
        private func pairs(_ from: Tokens, _ filter: Tokens?, items: [Item], _ u: [UInt16], block: String?, base: Int) -> [Pair] {
            let d = from.first!.depth
            let joins: Set<String> = ["join", "left", "right", "full", "inner", "cross", "natural"]
            var out: [Pair] = []
            var k = from.startIndex
            while k < from.endIndex {
                defer { k += 1 }
                guard from[k].depth == d, let w = from[k].word, w == "on" || w == "using" else { continue }
                let end = from[(k + 1)...].firstIndex { $0.depth == d && ($0.symbol == 44 || $0.word.map(joins.contains) == true) } ?? from.endIndex
                if w == "on" { out += conditions(from[(k + 1)..<end], items: items, u, block: block, base: base); continue }
                guard let right = items.lastIndex(where: { $0.from.whole.upperBound <= from[k].start }) else { continue }
                for n in from[(k + 1)..<end].compactMap(\.name) {
                    guard let left = items[..<right].firstIndex(where: { $0.columns.contains { $0.lowercased() == n } }) else { continue }
                    out.append(Pair(left: left, leftColumn: n, leftText: items[left].name + "." + n, right: right, rightColumn: n,
                                    rightText: items[right].name + "." + n, collation: "binary", fix: nil))
                }
            }
            return out + (filter.map { conditions($0.dropFirst(), items: items, u, block: block, base: base) } ?? [])
        }

        private func conditions(_ c: Tokens, items: [Item], _ u: [UInt16], block: String?, base: Int) -> [Pair] {
            guard let d = c.first?.depth else { return [] }
            // ( … )
            if c.count > 2, c.first?.symbol == 40, let close = c.dropFirst().firstIndex(where: { $0.symbol == 41 && $0.depth == d }),
               close == c.endIndex - 1 { return conditions(c.dropFirst().dropLast(), items: items, u, block: block, base: base) }
            guard !c.contains(where: { $0.depth == d && $0.word == "or" }) else { return [] }
            let parts = c.split { $0.depth == d && $0.word == "and" }
            if parts.count > 1 { return parts.flatMap { conditions($0, items: items, u, block: block, base: base) } }
            guard let eq = c.firstIndex(where: { $0.depth == d && $0.symbol == 61 }) else { return [] }
            let after = eq + 1 < c.endIndex && c[eq + 1].symbol == 61 ? eq + 2 : eq + 1
            guard let a = column(c[c.startIndex..<eq], items), after < c.endIndex, let b = column(c[after...], items), a.item != b.item else { return [] }
            func text(_ r: Range<Int>) -> String { String(decoding: u[r], as: UTF16.self) }
            // SQLite goes by the left one's collation first.
            let given = a.collation ?? b.collation
            let fix = Fix(at: Place(block: block, offset: base + (given?.range.lowerBound ?? c.last!.end)), length: given?.range.count ?? 0,
                          text: given == nil ? " COLLATE " + GlobalSQLCollation.name : GlobalSQLCollation.name)
            let (l, r) = a.item < b.item ? (a, b) : (b, a)
            return [Pair(left: l.item, leftColumn: l.column, leftText: text(l.range), right: r.item, rightColumn: r.column, rightText: text(r.range),
                         collation: given?.name ?? "binary", fix: fix)]
        }

        private struct Column {
            var item: Int, column: String, range: Range<Int>
            var collation: (name: String, range: Range<Int>)?
        }

        /// `c.email`, `email` or either with a COLLATE; nil: anything else.
        private func column(_ t: Tokens, _ items: [Item]) -> Column? {
            var t = Array(t)
            var collation: (String, Range<Int>)?
            if t.count > 2, t[t.count - 2].word == "collate", let n = t[t.count - 1].name {
                collation = (n, t[t.count - 1].start..<t[t.count - 1].end)
                t.removeLast(2)
            }
            guard let first = t.first, let last = t.last, let name = last.name else { return nil }
            if t.count == 1 { return owner(name, items).map { Column(item: $0, column: name, range: first.start..<last.end, collation: collation) } }
            guard t.count == 3, t[1].symbol == 46, let alias = first.name, let i = items.firstIndex(where: { $0.from.alias == alias }) else { return nil }
            return Column(item: i, column: name, range: first.start..<last.end, collation: collation)
        }

        /// The item that has a column named without its table.
        private func owner(_ name: String, _ items: [Item]) -> Int? {
            items.firstIndex { $0.columns.contains { $0.lowercased() == name } }
        }

        // MARK: aggregates

        /// The aggregates that a repeated row changes, as written, each with the items whose columns it reads. Not
        /// the DISTINCT ones, nor those of a window or with a FILTER.
        private func aggregates(_ t: Tokens, items: [Item], text: (Tokens) -> String) -> [(String, [Int])] {
            let names: Set<String> = ["sum", "total", "avg", "count", "group_concat", "string_agg"]
            var out: [(String, [Int])] = []
            var k = t.startIndex
            func close(_ open: Int) -> Int { t[(open + 1)...].firstIndex { $0.symbol == 41 && $0.depth == t[open].depth } ?? t.endIndex - 1 }
            while k < t.endIndex {
                defer { k += 1 }
                guard k + 1 < t.endIndex else { break }
                // A subquery has its own rows.
                if t[k].symbol == 40, t[k + 1].word == "select" { k = close(k); continue }
                guard let w = t[k].word, names.contains(w), t[k + 1].symbol == 40 else { continue }
                let c = close(k + 1), args = t[(k + 2)..<max(k + 2, c)]
                let start = k
                k = c
                let next = c + 1 < t.endIndex ? t[c + 1].word : nil
                guard next != "over", next != "filter", args.first?.word != "distinct", !args.contains(where: { $0.word == "select" }) else { continue }
                var of = Set<Int>()
                for i in args.indices {
                    guard let n = args[i].name, i == args.startIndex || args[i - 1].symbol != 46 else { continue }
                    let after = i + 1 < args.endIndex ? args[i + 1].symbol : 0
                    if after == 46 { if let k = items.firstIndex(where: { $0.from.alias == n }) { of.insert(k) } }
                    else if after != 40, let k = owner(n, items) { of.insert(k) }
                }
                guard !of.isEmpty else { continue }
                let written = text(t[start...c]).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                out.append((written.count > 48 ? written.prefix(47) + "…" : written, of.sorted()))
            }
            return out
        }

        /// What the statement groups by, with the select list's numbers and names written out.
        private func groups(_ g: Tokens, list: Tokens, items: [Item], text: (Tokens) -> String) -> [String] {
            let select = Origins.split(list)
            return Origins.split(g.dropFirst(2)).map { e in
                let written = text(e)
                if let n = Int(written), n > 0, n <= select.count { return text(Origins.expression(select[n - 1])) }
                if e.count == 1, let name = e.first?.name, owner(name, items) == nil,
                   let s = select.first(where: { $0.count > 1 && $0.last?.name == name && $0[$0.endIndex - 2].symbol != 46 }) {
                    return text(s[s.endIndex - 2].word == "as" ? s.dropLast(2) : s.dropLast())
                }
                return written
            }
        }

        // MARK: text

        private func near(_ p: Pair, _ items: [Item], with: String, place: Place, text: (Range<Int>) -> String) throws -> Near? {
            let same: (String, String) -> Bool
            switch p.collation {
            case "binary": same = { $0.utf8.elementsEqual($1.utf8) }
            case "nocase": same = { a, b in
                let low = { (c: UInt8) in c >= 65 && c <= 90 ? c + 32 : c }
                return a.utf8.lazy.map(low).elementsEqual(b.utf8.lazy.map(low))
            }
            case "rtrim": same = { a, b in
                func cut(_ s: String) -> Substring.UTF8View { var t = s[...]; while t.utf8.last == 32 { t.removeLast() }; return t.utf8 }
                return cut(a).elementsEqual(cut(b))
            }
            default: return nil
            }
            func values(_ i: Int, _ column: String) throws -> [String]? {
                guard items[i].id != nil else { return nil }
                let c = items[i].quoted(column)
                return try rows(with + "SELECT DISTINCT \(c) FROM \(text(items[i].from.source)) AS \(GlobalSQLJoins.quoted(items[i].from.alias)) WHERE typeof(\(c)) = 'text'")?
                    .compactMap { $0[0] }
            }
            guard let left = try values(p.left, p.leftColumn), !left.isEmpty, let right = try values(p.right, p.rightColumn), !right.isEmpty else { return nil }
            var by: [String: [String]] = [:]
            for (i, v) in left.enumerated() {
                if i % 2000 == 0, limit.over { throw TimeUp() }
                by[GlobalSQLCollation.key(v), default: []].append(v)
            }
            var count = 0, examples: [Near.Pair] = []
            for (i, v) in right.enumerated() {
                if i % 2000 == 0, limit.over { throw TimeUp() }
                let k = GlobalSQLCollation.key(v)
                guard !k.isEmpty, let l = by[k]?.first(where: { !same($0, v) }) else { continue }
                count += 1
                if examples.count < 20 { examples.append(.init(left: l, right: v)) }
            }
            return count == 0 ? nil : Near(left: p.leftText, right: p.rightText, place: place, count: count, examples: examples, fix: p.fix)
        }

        /// The rows of a statement as text; nil: SQLite does not take it (the check then has nothing to say).
        private func rows(_ sql: String) throws -> [[String?]]? {
            if limit.over { throw TimeUp() }
            var s: OpaquePointer?
            defer { sqlite3_finalize(s) }
            guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { return nil }
            var out: [[String?]] = []
            while true {
                switch sqlite3_step(s) {
                case SQLITE_ROW:
                    out.append((0..<sqlite3_column_count(s)).map { i in
                        sqlite3_column_text(s, i).map { String(decoding: UnsafeBufferPointer(start: $0, count: Int(sqlite3_column_bytes(s, i))), as: UTF8.self) }
                    })
                case SQLITE_DONE: return out
                case SQLITE_INTERRUPT: throw TimeUp()
                default: return nil
                }
            }
        }
    }

    private static func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
}
