import Foundation
import SQLite3

/// Which blocks each column of a Global SQL result comes from: the grid marks a column with the colour of the database
/// it was read from.
///
/// SQLite says it for a column that is a block's own, through local blocks and subqueries too (its column metadata).
/// For an expression it is asked what the expression reads: the columns its authorizer is told of when the expression
/// is prepared over the statement's FROM, less the ones that FROM reads by itself. What an expression takes from a
/// local block's own expression (`t.total`, where `totals` adds it up) is looked for in that block. Nothing here runs:
/// statements are only prepared. A column it cannot tell has no block.
///
/// Called on the local database's queue, after the run (its tables are the blocks).
enum GlobalSQLOrigins {
    /// The names of the blocks (lowercased) each column of `final` comes from, in the result's order.
    static func of(_ final: String, query: GlobalSQLQuery, driver: SQLiteDriver) -> [Set<String>] {
        guard let db = driver.db else { return [] }
        let tables = Set(query.sources.map { $0.name.lowercased() })
        let local = query.blocks.filter { $0.alias == nil }.map { Local(name: $0.name, columns: $0.columns, body: $0.body, definition: $0.definition) }
        return columns(final, local: local, tables: tables, db: db, depth: 0).map(\.blocks)
    }

    /// A local block, or one of a statement's own WITH (also read by `GlobalSQLJoins`).
    struct Local {
        var name: String
        var columns: [String]
        var body: String
        var definition: String
        /// Where its body starts in the text of the WITH it was read from.
        var bodyStart = 0
    }

    /// One of the things a FROM reads.
    struct FromItem {
        /// The name the statement knows it by, and the table's (empty: a subquery's), lowercased.
        var alias: String
        var table: String
        /// A subquery's text and where it starts.
        var body: String?
        var bodyStart = 0
        /// A table-valued function: `json_each(o.items)`.
        var isFunction = false
        /// The table's name or the subquery with its parentheses, and that with its alias.
        var source: Range<Int>
        var whole: Range<Int>
    }

    private struct Column {
        var name: String
        var blocks: Set<String>
    }

    private static func columns(_ sql: String, local outer: [Local], tables: Set<String>, db: OpaquePointer, depth: Int) -> [Column] {
        guard depth < 6 else { return [] }
        let u = Array(sql.utf16)
        var t = tokens(u)
        var local = outer
        // A WITH of its own: its blocks come after the outer ones.
        if t.first?.word == "with" {
            let (own, rest) = blocks(t, u)
            local += own
            t = Array(t[rest...])
        }
        var out: [Column] = []
        for branch in branches(t) {
            let part = one(branch, u, local: local, tables: tables, db: db, depth: depth)
            if out.isEmpty { out = part } else { for i in out.indices where i < part.count { out[i].blocks.formUnion(part[i].blocks) } }
        }
        return out
    }

    /// The columns of one SELECT.
    private static func one(_ t: ArraySlice<Token>, _ u: [UInt16], local: [Local], tables: Set<String>, db: OpaquePointer, depth: Int) -> [Column] {
        guard let first = t.first, first.word == "select" else { return [] }
        var list = t.dropFirst()
        if let w = list.first?.word, w == "distinct" || w == "all" { list = list.dropFirst() }
        let base = first.depth
        let ends: Set<String> = ["where", "group", "having", "window", "order", "limit"]
        let from = list.firstIndex { $0.depth == base && $0.word == "from" }
        let stop = list.firstIndex { $0.depth == base && $0.word.map(ends.contains) == true } ?? t.endIndex
        let listEnd = from ?? stop
        guard list.startIndex < listEnd else { return [] }
        let items = split(list[list.startIndex..<listEnd])
        let fromTokens = from.map { t[$0..<max($0, stop)] } ?? []
        func text(_ s: ArraySlice<Token>) -> String {
            guard let a = s.first, let b = s.last else { return "" }
            return String(decoding: u[a.start..<b.end], as: UTF16.self)
        }
        let with = local.isEmpty ? "" : "WITH " + local.map(\.definition).joined(separator: ",\n") + "\n"
        let source = " " + text(fromTokens)
        guard let described = describe(with + "SELECT " + text(list[list.startIndex..<listEnd]) + source, db) else { return [] }

        let read = lazyReads(with + "SELECT 1" + source, db)
        var known: [Int: [Column]] = [:]
        let named = names(fromTokens, u)
        /// The columns of the local block or subquery `named[i]` stands for; nil: it is one of the database's tables.
        func inside(_ i: Int) -> [Column]? {
            if let k = known[i] { return k }
            let found: [Column]
            if let body = named[i].body {
                found = columns(body, local: local, tables: tables, db: db, depth: depth + 1)
            } else if let k = local.lastIndex(where: { $0.name.lowercased() == named[i].table }) {
                // It sees the ones before it, not itself.
                let own = columns(local[k].body, local: Array(local[..<k]), tables: tables, db: db, depth: depth + 1)
                found = own.enumerated().map { n, c in n < local[k].columns.count ? Column(name: local[k].columns[n], blocks: c.blocks) : c }
            } else { return nil }
            known[i] = found
            return found
        }
        func look(_ column: String, in alias: String?) -> Set<String> {
            var out = Set<String>()
            for i in named.indices where alias == nil || named[i].alias == alias {
                for c in inside(i) ?? [] where c.name.lowercased() == column { out.formUnion(c.blocks) }
            }
            return out
        }

        // The items before a `*` count from the start and the ones after it from the end.
        let stars = items.indices.filter { text(items[$0]).hasSuffix("*") }
        func item(_ i: Int) -> ArraySlice<Token>? {
            guard let star = stars.first else { return items.count == described.count ? items[i] : nil }
            if i < star { return items[i] }
            let back = described.count - i
            return stars.count == 1 && back < items.count - star ? items[items.count - back] : nil
        }
        return described.enumerated().map { i, c in
            if let table = c.table { return Column(name: c.name, blocks: tables.contains(table) ? [table] : []) }
            guard i < 400, let it = item(i) else { return Column(name: c.name, blocks: look(c.name.lowercased(), in: nil)) }
            let e = expression(it)
            var blocks = Set<String>()
            // Counted, so that a column the FROM's own conditions read too is still seen.
            if let without = read(), let all = reads(with + "SELECT " + text(e) + source, db) {
                for (k, n) in all where n > without[k, default: 0] && tables.contains(k.table) { blocks.insert(k.table) }
            }
            let words = Array(e)
            for (k, w) in words.enumerated() {
                guard let n = w.name else { continue }
                if k + 2 < words.count, words[k + 1].symbol == 46, let column = words[k + 2].name { blocks.formUnion(look(column, in: n)) }
                else if k == 0 || words[k - 1].symbol != 46, k + 1 >= words.count || words[k + 1].symbol != 40 { blocks.formUnion(look(n, in: nil)) }
            }
            return Column(name: c.name, blocks: blocks)
        }
    }

    // MARK: asking SQLite

    /// A statement's columns: their names and the table each is a column of (lowercased; nil: an expression).
    static func describe(_ sql: String, _ db: OpaquePointer) -> [(name: String, table: String?)]? {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { sqlite3_finalize(s); return nil }
        defer { sqlite3_finalize(s) }
        return (0..<sqlite3_column_count(s)).map { i in
            (sqlite3_column_name(s, i).map { String(cString: $0) } ?? "", sqlite3_column_table_name(s, i).map { String(cString: $0).lowercased() })
        }
    }

    private struct Read: Hashable { var table: String, column: String }
    private final class Reads { var count: [Read: Int] = [:] }

    /// The table columns a statement reads, each as many times as it names it.
    private static func reads(_ sql: String, _ db: OpaquePointer) -> [Read: Int]? {
        let seen = Reads()
        sqlite3_set_authorizer(db, { ctx, code, a1, a2, _, _ in
            // A table read for no column of it (`count(*)`) has an empty name there.
            if code == SQLITE_READ, let ctx, let a1, let a2, a2.pointee != 0 {
                Unmanaged<Reads>.fromOpaque(ctx).takeUnretainedValue()
                    .count[Read(table: String(cString: a1).lowercased(), column: String(cString: a2).lowercased()), default: 0] += 1
            }
            return SQLITE_OK
        }, Unmanaged.passUnretained(seen).toOpaque())
        defer { sqlite3_set_authorizer(db, nil, nil) }
        return withExtendedLifetime(seen) {
            var s: OpaquePointer?
            defer { sqlite3_finalize(s) }
            return sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK ? seen.count : nil
        }
    }

    private static func lazyReads(_ sql: String, _ db: OpaquePointer) -> () -> [Read: Int]? {
        var made: [Read: Int]??
        return {
            if let made { return made }
            let r = reads(sql, db)
            made = .some(r)
            return r
        }
    }

    // MARK: reading the text

    struct Token {
        /// An unquoted word, lowercased.
        var word: String?
        /// A word or a quoted name, as SQLite compares them.
        var name: String?
        /// Any other character.
        var symbol: UInt16 = 0
        var depth: Int
        var start: Int, end: Int
    }

    /// The text without its comments; strings are kept as tokens with no name. A parenthesis has the depth outside it.
    static func tokens(_ u: [UInt16]) -> [Token] {
        var out: [Token] = []
        var i = 0, depth = 0
        while i < u.count {
            let c = u[i], start = i
            if GlobalSQLParser.Scanner.isSpace(c) { i += 1; continue }
            if c == 45, i + 1 < u.count, u[i + 1] == 45 { while i < u.count, u[i] != 10 { i += 1 }; continue }
            if c == 47, i + 1 < u.count, u[i + 1] == 42 {
                i += 2
                while i < u.count, !(u[i] == 42 && i + 1 < u.count && u[i + 1] == 47) { i += 1 }
                i = min(u.count, i + 2); continue
            }
            if c == 39 || c == 34 || c == 96 || c == 91 {   // ' " ` [
                let close: UInt16 = c == 91 ? 93 : c
                i += 1
                while i < u.count {
                    if u[i] == close { if c != 91, i + 1 < u.count, u[i + 1] == close { i += 2; continue }; break }
                    i += 1
                }
                i = min(u.count, i + 1)
                let name = c == 39 ? nil : GlobalSQLColumns.unquote(String(decoding: u[start..<i], as: UTF16.self)).lowercased()
                out.append(Token(name: name, depth: depth, start: start, end: i)); continue
            }
            if GlobalSQLParser.Scanner.isWordPart(c) {
                while i < u.count, GlobalSQLParser.Scanner.isWordPart(u[i]) { i += 1 }
                let w = String(decoding: u[start..<i], as: UTF16.self).lowercased()
                let number = c >= 48 && c <= 57
                out.append(Token(word: number ? nil : w, name: number ? nil : w, depth: depth, start: start, end: i)); continue
            }
            if c == 41 { depth -= 1 }
            i += 1
            out.append(Token(symbol: c, depth: depth, start: start, end: i))
            if c == 40 { depth += 1 }
        }
        return out
    }

    /// The parts between the top-level commas.
    static func split(_ t: ArraySlice<Token>) -> [ArraySlice<Token>] {
        guard let base = t.first?.depth else { return [] }
        return t.split(whereSeparator: { $0.symbol == 44 && $0.depth == base })
    }

    /// The SELECTs a UNION, INTERSECT or EXCEPT joins.
    static func branches(_ t: [Token]) -> [ArraySlice<Token>] {
        guard let base = t.first?.depth else { return [] }
        return t[...].split(whereSeparator: { $0.depth == base && ["union", "intersect", "except"].contains($0.word ?? "") })
            .map { $0.first?.word == "all" ? $0.dropFirst() : $0 }
    }

    /// An item without the name it is given (`… AS x`).
    static func expression(_ t: ArraySlice<Token>) -> ArraySlice<Token> {
        guard let base = t.first?.depth, t.count > 2, let last = t.last, last.name != nil, last.depth == base else { return t }
        return t[t.endIndex - 2].word == "as" && t[t.endIndex - 2].depth == base ? t.dropLast(2) : t
    }

    /// The blocks of a statement's own WITH, and where what follows them starts.
    static func blocks(_ t: [Token], _ u: [UInt16]) -> ([Local], Int) {
        var out: [Local] = []
        var i = t.count > 1 && t[1].word == "recursive" ? 2 : 1
        while i < t.count, let name = t[i].name {
            let start = i
            i += 1
            var names: [String] = []
            if i < t.count, t[i].symbol == 40 {
                let d = t[i].depth
                i += 1
                while i < t.count, !(t[i].symbol == 41 && t[i].depth == d) { if let n = t[i].name { names.append(n) }; i += 1 }
                i += 1
            }
            while i < t.count, t[i].symbol != 40 { i += 1 }
            guard i < t.count else { return (out, t.count) }
            let open = i, d = t[i].depth
            i += 1
            while i < t.count, !(t[i].symbol == 41 && t[i].depth == d) { i += 1 }
            guard i < t.count else { return (out, t.count) }
            out.append(Local(name: name, columns: names, body: String(decoding: u[t[open].end..<t[i].start], as: UTF16.self),
                             definition: String(decoding: u[t[start].start..<t[i].end], as: UTF16.self), bodyStart: t[open].end))
            i += 1
            guard i < t.count, t[i].symbol == 44 else { break }
            i += 1
        }
        return (out, min(i, t.count))
    }

    /// What a FROM reads, in order.
    static func names(_ t: ArraySlice<Token>, _ u: [UInt16]) -> [FromItem] {
        guard let base = t.first?.depth else { return [] }
        let words: Set<String> = ["left", "right", "full", "inner", "outer", "cross", "natural", "join", "on", "using", "indexed", "not"]
        var out: [FromItem] = []
        let a = Array(t)
        var i = 0
        while i < a.count {
            defer { i += 1 }
            guard a[i].depth == base, a[i].word == "from" || a[i].word == "join" || a[i].symbol == 44, i + 1 < a.count else { continue }
            var k = i + 1
            let start = a[k].start
            var item = FromItem(alias: "", table: "", source: start..<start, whole: start..<start)
            /// The `)` of the `(` at `k`.
            func close() -> Int? { a[k...].dropFirst().firstIndex { $0.symbol == 41 && $0.depth == base } }
            if a[k].symbol == 40 {
                let open = k
                guard let c = close() else { break }
                k = c
                item.body = String(decoding: u[a[open].end..<a[k].start], as: UTF16.self)
                item.bodyStart = a[open].end
            } else if let n = a[k].name {
                item.table = n
                while k + 2 < a.count, a[k + 1].symbol == 46, let n = a[k + 2].name { item.table = n; k += 2 }
                if k + 1 < a.count, a[k + 1].symbol == 40 {
                    k += 1
                    guard let c = close() else { break }
                    k = c
                    item.isFunction = true
                }
            } else { continue }
            item.source = start..<a[k].end
            item.alias = item.table
            if k + 1 < a.count, a[k + 1].word == "as" { k += 1 }
            if k + 1 < a.count, a[k + 1].depth == base, let n = a[k + 1].name, a[k + 1].word.map(words.contains) != true { item.alias = n; k += 1 }
            item.whole = start..<a[k].end
            out.append(item)
            i = k
        }
        return out
    }
}
