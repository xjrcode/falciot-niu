import Foundation

/// Format (⌘I) and Compact (⇧⌘I) for the query editor. Only whitespace changes, and the case of reserved keywords:
/// strings, quoted identifiers, comments, numbers, parameters and operators come out character for character, and
/// tokens the source wrote together (no whitespace between them) stay together unless one side is `(`, `)`, `,` or
/// `;`, or a clause keyword starts a line there. `sameTokens` checks exactly that (the app refuses a result that
/// fails it); the selftest runs it over a corpus of awkward cases in every dialect. Pure.
enum SQLFormatter {
    enum Kind: Equatable { case word, quoted, string, number, comment, lineComment, op, open, close, comma, semicolon, dot, param }

    struct Token: Equatable {
        var kind: Kind
        var text: String
        /// Whitespace came before it in the source.
        var spaced: Bool
    }

    struct Options: Equatable {
        /// One level of indentation: spaces or a tab.
        var indent = "  "
        /// One line (a line comment still ends its line: nothing may follow it there).
        var compact = false
    }

    // MARK: tokens

    /// The tokens of `sql` as `dialect` reads them (whitespace dropped, recorded in `spaced`).
    static func tokens(_ sql: String, dialect: SQLDialect) -> [Token] {
        let c = Array(sql.unicodeScalars)
        var out: [Token] = []
        var i = 0, spaced = false
        func at(_ k: Int) -> Unicode.Scalar? { k < c.count ? c[k] : nil }
        func isWordStart(_ s: Unicode.Scalar) -> Bool { CharacterSet.letters.contains(s) || s == "_" || (dialect == .sqlserver && s == "#") }
        func isWord(_ s: Unicode.Scalar) -> Bool { CharacterSet.alphanumerics.contains(s) || s == "_" || s == "$" || (dialect == .sqlserver && (s == "#" || s == "@")) }
        func text(_ a: Int, _ b: Int) -> String { var s = String.UnicodeScalarView(); s.append(contentsOf: c[a..<min(b, c.count)]); return String(s) }
        func add(_ k: Kind, _ a: Int, _ b: Int) { out.append(Token(kind: k, text: text(a, b), spaced: spaced)); spaced = false; i = b }
        /// The end of a quoted run opened at `a` by `q` (closing `close`): doubled closers stay inside; `backslash`:
        /// \x escapes too. Unclosed: the end of the text.
        func quoted(_ a: Int, open: Int, close: Unicode.Scalar, backslash: Bool) -> Int {
            var k = open
            while k < c.count {
                if backslash && c[k] == "\\" { k += 2; continue }
                if c[k] == close {
                    if at(k + 1) == close { k += 2; continue }
                    return k + 1
                }
                k += 1
            }
            return c.count
        }
        let backslashStrings = dialect == .mysql || dialect == .bigquery
        let hashComments = dialect == .mysql || dialect == .bigquery
        let opChars: Set<Unicode.Scalar> = dialect == .postgres ? Set("<>=!~+-*/%^&|@#?".unicodeScalars) : Set("<>=!~+-*/%^&|".unicodeScalars)
        while i < c.count {
            let ch = c[i]
            if CharacterSet.whitespacesAndNewlines.contains(ch) { spaced = true; i += 1; continue }
            // Comments.
            if ch == "-" && at(i + 1) == "-" && (dialect != .mysql || at(i + 2).map { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 32 } ?? true) {
                var k = i; while k < c.count && c[k] != "\n" && c[k] != "\r" { k += 1 }
                add(.lineComment, i, k); continue
            }
            if ch == "#" && hashComments {
                var k = i; while k < c.count && c[k] != "\n" && c[k] != "\r" { k += 1 }
                add(.lineComment, i, k); continue
            }
            if ch == "/" && at(i + 1) == "*" {
                let nests = dialect == .postgres || dialect == .sqlserver
                var depth = 1, k = i + 2
                while k < c.count && depth > 0 {
                    if nests && c[k] == "/" && at(k + 1) == "*" { depth += 1; k += 2; continue }
                    if c[k] == "*" && at(k + 1) == "/" { depth -= 1; k += 2; continue }
                    k += 1
                }
                add(.comment, i, k); continue
            }
            // Strings, with their prefixes (E'…', N'…', X'…', B'…', U&'…', r'…', b'…'), BigQuery's triple quotes.
            if ch == "'" || (ch == "\"" && (dialect == .mysql || dialect == .bigquery)) {
                if dialect == .bigquery, at(i + 1) == ch, at(i + 2) == ch {
                    var k = i + 3
                    while k < c.count && !(c[k] == ch && at(k + 1) == ch && at(k + 2) == ch) { k += c[k] == "\\" ? 2 : 1 }
                    add(.string, i, min(c.count, k + 3)); continue
                }
                add(.string, i, quoted(i, open: i + 1, close: ch, backslash: backslashStrings)); continue
            }
            if isWordStart(ch), ch != "#" {
                // A prefix glued to a quote.
                var k = i
                while k < c.count && (CharacterSet.letters.contains(c[k]) || c[k] == "&") && k - i < 3 { k += 1 }
                if k > i, let q = at(k), q == "'" || (dialect == .bigquery && q == "\""), text(i, k).range(of: #"^(?i)(e|n|x|b|u&|r|br|rb)$"#, options: .regularExpression) != nil {
                    let raw = text(i, k).lowercased().contains("r") && dialect == .bigquery
                    let esc = backslashStrings || text(i, k).lowercased() == "e"
                    if dialect == .bigquery, at(k + 1) == q, at(k + 2) == q {
                        var m = k + 3
                        while m < c.count && !(c[m] == q && at(m + 1) == q && at(m + 2) == q) { m += (!raw && c[m] == "\\") ? 2 : 1 }
                        add(.string, i, min(c.count, m + 3)); continue
                    }
                    add(.string, i, quoted(i, open: k + 1, close: q, backslash: esc && !raw)); continue
                }
            }
            // Dollar quoting (PostgreSQL), and $1 parameters.
            if ch == "$" && dialect == .postgres {
                var k = i + 1
                if let d = at(k), CharacterSet.decimalDigits.contains(d) {
                    while let d = at(k), CharacterSet.decimalDigits.contains(d) { k += 1 }
                    add(.param, i, k); continue
                }
                while let d = at(k), CharacterSet.alphanumerics.contains(d) || d == "_" { k += 1 }
                if at(k) == "$" {
                    let tag = text(i, k + 1)
                    let tagScalars = Array(tag.unicodeScalars)
                    var m = k + 1
                    while m < c.count {
                        if c[m] == "$", m + tagScalars.count <= c.count, Array(c[m..<m + tagScalars.count]) == tagScalars { m += tagScalars.count; break }
                        m += 1
                    }
                    add(.string, i, min(m, c.count)); continue
                }
            }
            // Quoted identifiers.
            if ch == "\"" { add(.quoted, i, quoted(i, open: i + 1, close: "\"", backslash: false)); continue }
            if ch == "`" && dialect != .postgres && dialect != .sqlserver { add(.quoted, i, quoted(i, open: i + 1, close: "`", backslash: false)); continue }
            if ch == "[" && (dialect == .sqlserver || dialect == .sqlite) { add(.quoted, i, quoted(i, open: i + 1, close: "]", backslash: false)); continue }
            // Numbers.
            if CharacterSet.decimalDigits.contains(ch) || (ch == "." && at(i + 1).map { CharacterSet.decimalDigits.contains($0) } == true) {
                var k = i
                if ch == "0", let x = at(i + 1), x == "x" || x == "X" {
                    k = i + 2
                    while let d = at(k), CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains(d) { k += 1 }
                } else {
                    while let d = at(k), CharacterSet.decimalDigits.contains(d) || d == "." { k += 1 }
                    if let e = at(k), e == "e" || e == "E", let n = at(k + 1), CharacterSet.decimalDigits.contains(n) || ((n == "+" || n == "-") && at(k + 2).map { CharacterSet.decimalDigits.contains($0) } == true) {
                        k += 2
                        while let d = at(k), CharacterSet.decimalDigits.contains(d) { k += 1 }
                    }
                }
                // 12abc is one word in some engines: keep letters glued to the number with it.
                while let d = at(k), isWord(d) { k += 1 }
                add(.number, i, k); continue
            }
            if isWordStart(ch) {
                var k = i + 1
                while let d = at(k), isWord(d) { k += 1 }
                add(.word, i, k); continue
            }
            // Parameters: ?, :name, @name / @@name.
            if ch == "?" && dialect != .postgres { add(.param, i, i + 1); continue }
            if ch == ":" && at(i + 1) != ":" && at(i + 1).map(isWordStart) == true {
                var k = i + 1; while let d = at(k), isWord(d) { k += 1 }
                add(.param, i, k); continue
            }
            if ch == "@" && dialect != .postgres {
                var k = i + 1; if at(k) == "@" { k += 1 }
                while let d = at(k), isWord(d) || d == "." && dialect == .mysql && at(k + 1).map(isWordStart) == true { k += 1 }
                add(.param, i, k); continue
            }
            switch ch {
            case "(": add(.open, i, i + 1); continue
            case ")": add(.close, i, i + 1); continue
            case ",": add(.comma, i, i + 1); continue
            case ";": add(.semicolon, i, i + 1); continue
            case ".": add(.dot, i, i + 1); continue
            default: break
            }
            if ch == ":" { add(.op, i, at(i + 1) == ":" ? i + 2 : (at(i + 1) == "=" ? i + 2 : i + 1)); continue }
            if opChars.contains(ch) {
                var k = i
                while let d = at(k), opChars.contains(d) {
                    // A comment starts here: the operator stops before it.
                    if (d == "-" && at(k + 1) == "-") || (d == "/" && at(k + 1) == "*") { break }
                    k += 1
                }
                add(.op, i, max(k, i + 1)); continue
            }
            add(.op, i, i + 1)
        }
        return out
    }

    // MARK: keywords

    /// Reserved in every dialect here (never an unquoted name): upper-cased everywhere but in name positions.
    static let common: Set<String> = ["SELECT", "FROM", "WHERE", "AND", "OR", "NOT", "IN", "IS", "NULL", "AS", "ON", "JOIN", "LEFT",
                                      "RIGHT", "INNER", "OUTER", "FULL", "CROSS", "GROUP", "BY", "ORDER", "HAVING", "UNION", "ALL",
                                      "DISTINCT", "CASE", "WHEN", "THEN", "ELSE", "END", "WITH", "INSERT", "INTO", "VALUES", "UPDATE",
                                      "SET", "DELETE", "BETWEEN", "LIKE", "EXISTS", "ASC", "DESC", "INTERSECT", "EXCEPT", "CREATE",
                                      "VIEW", "TABLE", "DROP", "ALTER", "OVER"]
    /// Words whose case never matters to the other engines' name lookup (their unquoted names are case-blind).
    static let extra: Set<String> = ["LIMIT", "OFFSET", "TRUE", "FALSE", "PARTITION", "ROWS", "RANGE", "PRECEDING", "FOLLOWING",
                                     "UNBOUNDED", "CURRENT", "ROW", "NULLS", "FIRST", "LAST", "FILTER", "WINDOW", "RETURNING", "LATERAL",
                                     "RECURSIVE", "USING", "NATURAL", "CAST", "INTERVAL", "FETCH", "NEXT", "ONLY", "QUALIFY", "ILIKE",
                                     "REPLACE", "CONFLICT", "DO", "NOTHING", "ESCAPE", "COLLATE", "SIMILAR", "TO"]

    /// SQL Server can compare names case-sensitively (a _CS collation): only its reserved words change case there.
    static func keywords(_ d: SQLDialect) -> Set<String> {
        d == .sqlserver ? common.union(["TOP", "PERCENT", "FETCH", "USING"]) : common.union(extra)
    }

    static let clauseStarts: Set<String> = ["SELECT", "FROM", "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "OFFSET", "UNION", "INTERSECT",
                                            "EXCEPT", "WINDOW", "RETURNING", "VALUES", "SET", "INSERT", "UPDATE", "DELETE", "WITH", "FETCH",
                                            "QUALIFY"]
    static let joinWords: Set<String> = ["JOIN", "LEFT", "RIGHT", "FULL", "INNER", "CROSS", "NATURAL"]

    // MARK: layout

    private enum Clause { case none, select, from, whereLike, on, list, set, values, with, other }
    private struct Frame {
        var query: Bool
        var base: Int
        var clause = Clause.none
        var caseBase: Int?
        var betweenPending = false
    }

    /// The formatted text of `sql` (one or more statements). Whitespace before the first and after the last token is
    /// left out; the caller keeps the original's.
    static func format(_ sql: String, dialect: SQLDialect, options: Options = Options()) -> String {
        let toks = tokens(sql, dialect: dialect)
        let kw = keywords(dialect)
        var out = ""
        var frames = [Frame(query: true, base: 0)]
        var lineLevel = 0
        var forceNewline = false      // after a line comment
        var breakNext: Int?           // the next token starts a line at this level
        var caseStack: [Int] = []
        var prevWord = ""             // the previous word token, upper-cased ("" after anything else)
        var lastSignificant: Token?

        func upper(_ i: Int) -> String? { toks[i].kind == .word ? toks[i].text.uppercased() : nil }
        func nextSignificant(_ i: Int) -> Int? {
            var k = i + 1
            while k < toks.count, toks[k].kind == .comment || toks[k].kind == .lineComment { k += 1 }
            return k < toks.count ? k : nil
        }
        /// A reserved word in a place where it is not a name (after or before a dot, after AS, a table position).
        func isKeyword(_ i: Int) -> Bool {
            guard let u = upper(i), kw.contains(u) else { return false }
            if i > 0, toks[i - 1].kind == .dot { return false }
            if let n = nextSignificant(i), toks[n].kind == .dot { return false }
            if prevWord == "AS" && lastSignificant?.kind == .word { return false }
            if frames.last?.clause == .from && !(clauseStarts.contains(u) || joinWords.contains(u)
                || ["AS", "ON", "OUTER", "LATERAL", "USING", "AND", "OR", "NOT", "IN", "IS", "NULL", "ONLY"].contains(u)) { return false }
            return true
        }

        for (i, t) in toks.enumerated() {
            let key = isKeyword(i) ? t.text.uppercased() : nil
            var text = key ?? t.text
            var lineAt: Int?                     // a new line at this level
            if let b = breakNext { lineAt = b; breakNext = nil }
            var f = frames[frames.count - 1]

            if let k = key, !options.compact {
                let nextUpper = nextSignificant(i).flatMap(upper)
                if f.query {
                    if clauseStarts.contains(k) {
                        var starts = true
                        switch k {
                        case "SELECT": f.clause = .select
                        case "FROM": if prevWord == "DELETE" { starts = false }; f.clause = .from
                        case "UPDATE": if ["DO", "FOR", "ON", "KEY"].contains(prevWord) { starts = false } else { f.clause = .from }
                        case "WHERE", "HAVING", "QUALIFY": f.clause = .whereLike
                        case "SET": if prevWord == "CHARACTER" || prevWord == "UPDATE" && f.clause != .from { starts = false } else { f.clause = .set }
                        case "VALUES": if prevWord == "DEFAULT" { starts = false } else { f.clause = .values }
                        case "WITH":
                            // A statement's (or a subquery's) WITH; not WITH TIES, WITH (NOLOCK), WITH ORDINALITY…
                            if lastSignificant == nil || lastSignificant?.kind == .semicolon || lastSignificant?.kind == .open { f.clause = .with } else { starts = false }
                        case "GROUP", "ORDER": if prevWord == "WITHIN" { starts = false } else { f.clause = .list }
                        case "DELETE": if prevWord == "ON" { starts = false } else { f.clause = .other }
                        default: f.clause = .other
                        }
                        if starts && lineAt != -1 { lineAt = f.base }
                        if starts { f.betweenPending = false }   // -1: the blank line after a statement
                    } else if joinWords.contains(k), k == "JOIN" || k == "NATURAL" || ["JOIN", "OUTER"].contains(nextUpper ?? "") {
                        if !joinWords.contains(prevWord) && prevWord != "OUTER" { lineAt = f.base + 1 }
                        f.clause = .from
                    } else if k == "ON" && f.clause == .from && prevWord != "DISTINCT" {
                        f.clause = .on
                    } else if k == "AND" && f.betweenPending {
                        f.betweenPending = false   // BETWEEN x AND y
                    } else if (k == "AND" || k == "OR") && (f.clause == .whereLike || f.clause == .on) {
                        lineAt = f.base + (f.clause == .on ? 2 : 1)
                    } else if k == "BETWEEN" {
                        f.betweenPending = true
                    }
                }
                if k == "CASE" { caseStack.append(max(0, lineAt ?? lineLevel)) }
                else if (k == "WHEN" || k == "ELSE"), let cb = caseStack.last { lineAt = cb + 1 }
                else if k == "END", let cb = caseStack.last { caseStack.removeLast(); lineAt = cb }
            }
            frames[frames.count - 1] = f

            // Lists: the select list, SET, VALUES rows and the CTEs, one per line.
            if !options.compact, f.query, t.kind == .comma {
                switch f.clause {
                case .select, .set, .values: breakNext = f.base + 1
                case .with: breakNext = f.base
                default: break
                }
            }
            // The first item of SELECT / SET goes under it (after DISTINCT / ALL / TOP n).
            if !options.compact, f.query, let k = key, k == "SELECT" || k == "SET" && f.clause == .set {
                breakNext = f.base + 1
            }
            if !options.compact, f.query, f.clause == .select, let k = key, ["DISTINCT", "ALL", "TOP"].contains(k), prevWord == "SELECT" {
                lineAt = nil; breakNext = f.base + 1
            }
            if !options.compact, f.query, f.clause == .select, prevWord == "TOP", t.kind == .number { lineAt = nil; breakNext = f.base + 1 }

            // Parentheses: a subquery opens a level; anything else stays on its line.
            if t.kind == .open {
                let n = nextSignificant(i).flatMap(upper)
                let sub = !options.compact && (n == "SELECT" || n == "WITH" || n == "VALUES" && f.clause != .values)
                frames.append(Frame(query: sub, base: sub ? lineLevelFor(lineAt, lineLevel) + 1 : f.base))
                if sub { breakNext = frames[frames.count - 1].base }
            } else if t.kind == .close, frames.count > 1 {
                let closing = frames.removeLast()
                if closing.query && !options.compact { lineAt = closing.base - 1; breakNext = nil }
            } else if t.kind == .semicolon {
                frames = [Frame(query: true, base: 0)]
                caseStack = []
                if !options.compact { breakNext = -1 }  // a blank line, then the next statement
            }

            // Whitespace before the token.
            if out.isEmpty {
                // nothing
            } else if forceNewline {
                out += "\n" + indent(options, lineAt ?? lineLevel)
                lineLevel = lineAt ?? lineLevel
            } else if let l = lineAt {
                if l < 0 { out += "\n\n"; lineLevel = 0 } else { out += "\n" + indent(options, l); lineLevel = l }
            } else if t.kind == .comma || t.kind == .close || t.kind == .semicolon || lastSignificant?.kind == .open {
                // no space
            } else if t.kind == .lineComment || t.kind == .comment {
                if t.spaced { out += " " }
            } else if t.spaced || lastSignificant?.kind == .comma || lastSignificant?.kind == .semicolon {
                out += " "
            }
            forceNewline = false
            if t.kind == .lineComment { forceNewline = true; text = t.text }
            out += text
            if t.kind == .word { prevWord = t.text.uppercased() } else if t.kind != .comment && t.kind != .lineComment { prevWord = "" }
            if t.kind != .comment && t.kind != .lineComment { lastSignificant = t }
        }
        return out
    }

    private static func lineLevelFor(_ lineAt: Int?, _ current: Int) -> Int { max(0, lineAt ?? current) }

    private static func indent(_ o: Options, _ level: Int) -> String {
        String(repeating: o.indent, count: max(0, level))
    }

    /// The same statement: the same tokens in the same order, reserved words compared without case (every other
    /// word, string, quoted name, comment, number and operator exactly), and the same tokens written together.
    static func sameTokens(_ a: String, _ b: String, dialect: SQLDialect) -> Bool {
        let x = tokens(a, dialect: dialect), y = tokens(b, dialect: dialect)
        guard x.count == y.count else { return false }
        let kw = keywords(dialect)
        let glue: Set<Kind> = [.open, .close, .comma, .semicolon]
        for (i, (p, q)) in zip(x, y).enumerated() {
            guard p.kind == q.kind else { return false }
            if p.text != q.text {
                guard p.kind == .word, p.text.uppercased() == q.text.uppercased(), kw.contains(p.text.uppercased()) else { return false }
            }
            // Glued in the source: glued in the result, unless one side is a parenthesis, comma or semicolon, or a
            // reserved word meets a quote / parenthesis (a line may start or end there: the lexers split there anyway).
            if i > 0, !p.spaced, q.spaced, !glue.contains(p.kind), !glue.contains(x[i - 1].kind), x[i - 1].kind != .lineComment {
                // A keyword may start a line where the source glued it to a parenthesis or quote only.
                let prev = x[i - 1]
                let keywordStarts = p.kind == .word && kw.contains(p.text.uppercased()) && [.quoted, .string, .close].contains(prev.kind)
                let afterKeyword = prev.kind == .word && kw.contains(prev.text.uppercased())   // SELECT-1: a line after SELECT
                if !keywordStarts && !afterKeyword { return false }
            }
        }
        return true
    }
}

extension NSRange {
    /// Nil for `NSNotFound`.
    var nilIfNotFound: NSRange? { location == NSNotFound ? nil : self }
}
