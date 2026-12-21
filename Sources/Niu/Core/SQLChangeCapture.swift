import Foundation

/// Change History for SQL written by hand: the statements run from a query tab, and those an MCP client runs when
/// writes are allowed.
///
/// Rows mode (the default, `AppSettings.changeHistorySQL`, Settings › General › Change History): a single-table INSERT, UPDATE or DELETE runs inside a
/// transaction together with what Niu reads around it, so the entry holds the rows as they were and as they became and
/// can be restored like a change saved from a grid:
/// - UPDATE: the rows its WHERE finds are read (and locked) first, the statement runs, the same rows are read again by
///   their primary key. The number the server reports must match (MySQL counts only the rows that really changed).
/// - DELETE: the rows its WHERE finds are read (and locked) first; the server's count must match.
/// - INSERT: `RETURNING *` (PostgreSQL, SQLite, MariaDB) or `OUTPUT INSERTED.*` (SQL Server) is added to read back what
///   was inserted, and the client gets the count it would have got; on MySQL, an auto-increment key is read with
///   `LAST_INSERT_ID()`.
/// Anything else (several statements, joins, upserts, structure changes, more than `cap` rows, a table with no primary
/// key for an UPDATE, BigQuery) is kept as the statement alone, with the number of rows the server reported: it shows
/// in Change History but cannot be restored. Statements mode keeps every write that way.
///
/// What is read for the entry never changes what the client asked for: when reading fails before the statement ran,
/// the transaction is rolled back and the statement runs on its own; when it fails after, the statement's work is
/// committed and kept as a statement entry.
enum SQLChangeCapture {
    enum Mode: String, CaseIterable { case rows, statement }

    /// A capture and the database it ran in, for the entry.
    struct Kept: Sendable {
        var captured: Captured
        var database: String

        /// The Change History entry of this capture on connection `c`; `source`: `ChangeEntry.sqlSource` or `mcpSource`.
        func entry(_ c: ConnectionConfig, source: String) -> ChangeEntry {
            ChangeEntry(connectionID: c.id.uuidString, connection: c.name, tag: c.tag.rawValue, kind: c.kind.rawValue,
                        database: database, schema: captured.schema, table: captured.table, op: captured.op, rows: captured.rows,
                        source: source, statement: captured.statement, affected: captured.affected)
        }
    }

    struct Captured: Sendable {
        var op: ChangeOp
        var schema: String?
        var table: String
        var rows: [ChangeRow]
        var statement: String
        var affected: Int?
    }

    struct Outcome {
        var results: [ResultSet]
        /// nil: nothing to record (the statement only read, or changed no row).
        var captured: Captured?
    }

    static let maxStatementChars = 20_000

    /// Sessions (`session` of `run`) with a transaction the person or client opened themselves: Niu does not open its
    /// own there (it would commit or nest theirs), so their writes are kept as statements.
    private static let openTransactions = LockedValue(Set<String>())

    /// The key of a session for `run`: one per connection to the server (a query tab's, an MCP session's).
    static func sessionKey(_ s: AnyObject) -> String { "\(ObjectIdentifier(s).hashValue)" }

    /// Runs `sql` on `d` (on its session's queue) and says what Change History should keep of it. `session`: the key
    /// of the connection it runs on (`sessionKey`), to know about transactions opened by hand.
    static func run(_ d: SQLDriver, kind: DBKind, session: String, sql: String, mode: Mode, cap: Int = MCPTools.maxRows) throws -> Outcome {
        let statement = SQLReadOnly.trimmedStatement(sql)
        let dialect = MCPSQLRunner.dialect(kind)
        let tokens = (try? Lexer(dialect).tokens(statement)) ?? []
        let lead = tokens.first?.word ?? ""
        let inTransaction = trackTransaction(tokens, session: session)
        if mode == .rows, !inTransaction, supportsRows(kind), let p = Parser(tokens: tokens, text: statement, foldsLower: kind == .postgres).parse(),
           let out = try capture(d, kind: kind, statement: statement, p, cap: cap) {
            return out
        }
        let results = try d.execute(sql)
        return Outcome(results: results, captured: statementOnly(sql, lead: lead, tokens: tokens, results: results, dialect: dialect))
    }

    static func supportsRows(_ k: DBKind) -> Bool { [.postgres, .mysql, .mariadb, .sqlserver, .sqlite].contains(k) }

    /// BEGIN / START TRANSACTION / autocommit off mark the connection; COMMIT / ROLLBACK / END clear it. Returns
    /// whether a transaction of the client's is open (or opening with this statement).
    private static func trackTransaction(_ t: [Lexer.Token], session: String) -> Bool {
        let words = t.prefix(3).compactMap(\.word)
        let opens = words.first == "BEGIN" || words.first == "START"
            || (words.first == "SET" && t.contains { $0.word == "AUTOCOMMIT" || $0.word == "IMPLICIT_TRANSACTIONS" })
        let closes = ["COMMIT", "ROLLBACK", "END"].contains(words.first ?? "")
        return openTransactions.update { set in
            if opens { set.insert(session) } else if closes { set.remove(session) }
            return set.contains(session)
        }
    }

    /// Statements that only steer the session: never kept on their own.
    static let sessionWords: Set<String> = ["BEGIN", "START", "COMMIT", "ROLLBACK", "END", "SAVEPOINT", "RELEASE", "SET", "USE",
                                            "SHOW", "EXPLAIN", "DESCRIBE", "DESC", "PRAGMA"]

    /// The statements of the text that write: each top-level `;` ends one; reads and session statements are left out.
    static func writes(_ tokens: [Lexer.Token], _ text: String, dialect: SQLDialect) -> [(lead: String, text: String)] {
        let u = Array(text.unicodeScalars)
        var out: [(String, String)] = [], start = 0, depth = 0
        func close(_ end: Int) {
            defer { start = end + 1 }
            let part = Array(tokens[min(start, tokens.count)..<min(end, tokens.count)])
            guard let first = part.first, let last = part.last, let lead = first.word, !sessionWords.contains(lead) else { return }
            let piece = String(String.UnicodeScalarView(u[first.start..<last.end]))
            if !SQLReadOnly.check(piece, dialect: dialect).readOnly { out.append((lead, piece)) }
        }
        for (i, t) in tokens.enumerated() {
            if t.isPunct("(") { depth += 1 } else if t.isPunct(")") { depth -= 1 } else if depth == 0 && t.isPunct(";") { close(i) }
        }
        close(tokens.count)
        return out
    }

    /// The statement as it ran, with the count the server gave; nil when nothing needs keeping.
    static func statementOnly(_ sql: String, lead: String, tokens: [Lexer.Token], results: [ResultSet], dialect: SQLDialect,
                              table: TableRef? = nil) -> Captured? {
        let trimmed = SQLReadOnly.trimmedStatement(sql)
        let toks = tokens.isEmpty ? ((try? Lexer(dialect).tokens(trimmed)) ?? []) : tokens
        let w = toks.isEmpty ? (SQLReadOnly.check(sql, dialect: dialect).readOnly ? [] : [(lead: lead, text: trimmed)]) : writes(toks, trimmed, dialect: dialect)
        guard let first = w.first else { return nil }
        let kind = Set(w.map(\.lead)).count == 1 ? first.lead : ""
        let op: ChangeOp = kind == "INSERT" ? .insert : kind == "UPDATE" ? .update : kind == "DELETE" ? .delete : .statement
        let affected = results.compactMap(\.affectedRows).last
        if op != .statement && affected == 0 { return nil }
        var text = SQLReadOnly.trimmedStatement(sql)
        if text.count > maxStatementChars { text = String(text.prefix(maxStatementChars)) + "…" }
        let t = table ?? (op == .statement || w.count > 1 ? nil
            : (try? Lexer(dialect).tokens(first.text)).flatMap { Parser(tokens: $0, text: first.text, foldsLower: dialect == .postgres).target() })
        return Captured(op: op, schema: t?.schema, table: t?.name ?? "", rows: [], statement: text, affected: affected)
    }

    // MARK: Capture

    private enum Step: Error { case bail }

    private static func capture(_ d: SQLDriver, kind: DBKind, statement: String, _ p: Parsed, cap: Int) throws -> Outcome? {
        let dialect = MCPSQLRunner.dialect(kind)
        guard let cols = try? d.columns(of: p.table), !cols.isEmpty else { return nil }
        let pk = cols.filter(\.isPrimaryKey).map(\.name)
        let generated = Set(cols.filter { isGenerated($0) }.map(\.name))
        let upperPK = Set(pk.map { $0.uppercased() })
        if p.op == .update && (pk.isEmpty || p.setColumns.contains { upperPK.contains($0.uppercased()) }) { return nil }

        enum Insert { case returning, output, lastID(String) }
        var insert: Insert?
        if p.op == .insert {
            switch kind {
            case .postgres, .sqlite, .mariadb: insert = .returning
            case .sqlserver: insert = .output
            case .mysql:
                guard p.insertValues, let names = p.insertColumns, pk.count == 1,
                      let key = cols.first(where: { $0.name == pk[0] }), key.extra.lowercased().contains("auto_increment"),
                      !names.contains(where: { $0.uppercased() == pk[0].uppercased() }) else { return nil }
                insert = .lastID(pk[0])
            default: return nil
            }
        }

        let tx = Transaction(kind: kind)
        try? tx.begin(d)
        guard tx.open else { return nil }
        var results: [ResultSet] = []
        var ran = false
        do {
            func keep(_ rows: [ChangeRow], _ affected: Int?) throws -> Outcome {
                try tx.commit(d)
                guard !rows.isEmpty else {
                    return Outcome(results: results, captured: statementOnly(statement, lead: p.op == .insert ? "INSERT" : p.op == .update ? "UPDATE" : "DELETE",
                                                                             tokens: [], results: results, dialect: dialect, table: p.table))
                }
                return Outcome(results: results, captured: Captured(op: p.op, schema: p.table.schema, table: p.table.name, rows: rows,
                                                                    statement: String(statement.prefix(maxStatementChars)), affected: affected))
            }
            /// After the statement ran, what Niu reads may fail: the work is kept, as a statement.
            func after<T>(_ body: () throws -> T) throws -> T? {
                if kind == .postgres { _ = try d.execute("SAVEPOINT niu_mcp_history") }
                do { return try body() } catch {
                    if kind == .postgres { _ = try d.execute("ROLLBACK TO SAVEPOINT niu_mcp_history") }
                    return nil
                }
            }
            switch p.op {
            case .update, .delete:
                let before: ResultSet
                do { before = try d.query(selectSQL(p, dialect: dialect, kind: kind, limit: cap + 1)) } catch { throw Step.bail }
                guard before.rows.count <= cap else { throw Step.bail }
                ran = true
                results = try d.execute(statement)
                let n = results.compactMap(\.affectedRows).last
                let names = before.columns.map(\.name)
                let keyNames = pk.isEmpty ? names : pk
                func values(_ row: [Cell], _ only: [String]) -> [ChangeValue] {
                    only.compactMap { name in names.firstIndex(of: name).map { ChangeValue(name: name, value: row[$0]) } }
                }
                if p.op == .delete {
                    guard n == nil || n == before.rows.count else { return try keep([], n) }
                    let kept = names.filter { !generated.contains($0) }
                    return try keep(before.rows.map { ChangeRow(key: values($0, keyNames), before: values($0, kept)) }, n)
                }
                guard let now = try after({ try rowsByKey(d, p.table, before.rows.map { values($0, pk) }, dialect: dialect) }) else { return try keep([], n) }
                let afterNames = now.columns.map(\.name)
                var byKey: [[String?]: [Cell]] = [:]
                for r in now.rows { byKey[pk.map { k in afterNames.firstIndex(of: k).flatMap { r[$0] } }] = r }
                var rows: [ChangeRow] = []
                for r in before.rows {
                    let key = values(r, pk)
                    guard let a = byKey[key.map(\.value)] else { continue }
                    var old: [ChangeValue] = [], new: [ChangeValue] = []
                    for (i, name) in names.enumerated() where !generated.contains(name) {
                        guard let j = afterNames.firstIndex(of: name), r[i] != a[j] else { continue }
                        old.append(ChangeValue(name: name, value: r[i]))
                        new.append(ChangeValue(name: name, value: a[j]))
                    }
                    if !new.isEmpty { rows.append(ChangeRow(key: key, before: old, after: new)) }
                }
                let counted = kind == .mysql || kind == .mariadb ? rows.count : before.rows.count
                guard n == nil || n == counted else { return try keep([], n) }
                return try keep(rows, n)
            case .insert:
                let read: ResultSet
                switch insert {
                case .returning?, .output?:
                    // On a line of its own: a trailing `--` comment would otherwise swallow it.
                    var text = statement + "\nRETURNING *"
                    if case .output? = insert { text = p.withOutput(statement) }
                    let all: [ResultSet]
                    do { all = try d.execute(text) } catch { throw Step.bail }
                    ran = true
                    guard let rows = all.last(where: { !$0.columns.isEmpty }) else {
                        results = all
                        return try keep([], all.compactMap(\.affectedRows).last)
                    }
                    read = rows
                    results = [ResultSet(affectedRows: read.rows.count, message: "\(read.rows.count) row(s) affected")]
                    guard read.rows.count <= cap else { return try keep([], read.rows.count) }
                case .lastID(let key)?:
                    ran = true
                    results = try d.execute(statement)
                    let n = results.compactMap(\.affectedRows).last ?? 0
                    guard n > 0, n <= cap,
                          let ids = try after({ try d.query("SELECT LAST_INSERT_ID(), @@auto_increment_increment").rows.first }),
                          let first = ids?.first.flatMap({ $0 }).flatMap(Int.init), first > 0,
                          let step = ids?.dropFirst().first.flatMap({ $0 }).flatMap(Int.init), step > 0,
                          let found = try after({ try rowsByKey(d, p.table, (0..<n).map { [ChangeValue(name: key, value: String(first + $0 * step))] }, dialect: dialect) }),
                          found.rows.count == n else { return try keep([], n) }
                    read = found
                case nil:
                    return nil
                }
                let names = read.columns.map(\.name)
                let keyNames = pk.isEmpty ? names : pk
                let rows = read.rows.map { r in
                    ChangeRow(key: keyNames.compactMap { k in names.firstIndex(of: k).map { ChangeValue(name: k, value: r[$0]) } },
                              after: names.enumerated().map { ChangeValue(name: $0.element, value: r[$0.offset]) })
                }
                return try keep(rows, read.rows.count)
            case .statement:
                throw Step.bail
            }
        } catch Step.bail where !ran {
            tx.rollback(d)
            return nil
        } catch let e as Transaction.CommitFailed {
            tx.rollback(d)
            throw MCPToolError(message: "The statement ran but its transaction could not be committed, so nothing was changed: \(e.message)")
        } catch {
            tx.rollback(d)
            throw error
        }
    }

    static func isGenerated(_ c: ColumnDef) -> Bool {
        let x = c.extra.uppercased()
        return x.hasPrefix("GENERATED ALWAYS AS (") || x.contains("VIRTUAL GENERATED") || x.contains("STORED GENERATED")
    }

    private static func selectSQL(_ p: Parsed, dialect: SQLDialect, kind: DBKind, limit: Int) -> String {
        let alias = p.alias.map { " " + $0 } ?? ""
        let cond = p.whereText.map { " WHERE " + $0 } ?? ""
        switch kind {
        case .sqlserver: return "SELECT TOP (\(limit)) * FROM \(p.tableText)\(alias) WITH (UPDLOCK, HOLDLOCK)\(cond)"
        case .sqlite: return "SELECT * FROM \(p.tableText)\(alias)\(cond) LIMIT \(limit)"
        default: return "SELECT * FROM \(p.tableText)\(alias)\(cond) LIMIT \(limit) FOR UPDATE"
        }
    }

    /// The rows with these keys, read in chunks.
    private static func rowsByKey(_ d: SQLDriver, _ t: TableRef, _ keys: [[ChangeValue]], dialect: SQLDialect) throws -> ResultSet {
        var out = ResultSet()
        var i = 0
        while i < keys.count {
            let chunk = keys[i..<min(keys.count, i + 100)]
            let cond = chunk.map { k in
                "(" + k.map { $0.value == nil ? "\(dialect.quoteIdent($0.name)) IS NULL" : "\(dialect.quoteIdent($0.name)) = \(dialect.literal($0.value))" }
                    .joined(separator: " AND ") + ")"
            }.joined(separator: " OR ")
            let rs = try d.query("SELECT * FROM \(dialect.qualified(t)) WHERE \(cond)")
            if out.columns.isEmpty { out.columns = rs.columns }
            out.rows += rs.rows
            i += 100
        }
        return out
    }

    private final class Transaction {
        struct CommitFailed: Error { let message: String }
        let kind: DBKind
        private(set) var open = false
        init(kind: DBKind) { self.kind = kind }

        func begin(_ d: SQLDriver) throws {
            switch kind {
            case .postgres: _ = try d.execute("BEGIN")
            case .mysql, .mariadb: _ = try d.execute("START TRANSACTION")
            case .sqlserver: _ = try d.execute("BEGIN TRANSACTION")
            default: _ = try d.execute("BEGIN IMMEDIATE")
            }
            open = true
        }

        func commit(_ d: SQLDriver) throws {
            guard open else { return }
            do { _ = try d.execute(kind == .sqlserver ? "COMMIT TRANSACTION" : "COMMIT") } catch {
                throw CommitFailed(message: error.localizedDescription)
            }
            open = false
        }

        func rollback(_ d: SQLDriver) {
            guard open else { return }
            _ = try? d.execute(kind == .sqlserver ? "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION" : "ROLLBACK")
            open = false
        }
    }

    // MARK: Reading the statement

    struct Parsed {
        var op: ChangeOp
        /// The table as written (quotes kept), and as names.
        var tableText: String
        var table: TableRef
        var alias: String?
        /// UPDATE / DELETE: what follows WHERE (nil: every row).
        var whereText: String?
        var setColumns: [String] = []
        /// INSERT: the column list (nil when the statement has none); whether the rows come from VALUES; where an
        /// `OUTPUT` clause goes (offset in unicode scalars).
        var insertColumns: [String]?
        var insertValues = false
        var outputAt = 0

        func withOutput(_ s: String) -> String {
            let u = Array(s.unicodeScalars)
            var v = String.UnicodeScalarView(u[..<outputAt])
            v.append(contentsOf: " OUTPUT INSERTED.* ".unicodeScalars)
            v.append(contentsOf: u[outputAt...])
            return String(v)
        }
    }

    struct Lexer {
        struct Token {
            enum Kind { case word, ident, string, number, punct }
            var kind: Kind
            /// Upper-cased for words, unquoted for identifiers, the character for punctuation.
            var value: String
            var start: Int
            var end: Int
            var word: String? { kind == .word ? value : nil }
            var name: String? { kind == .word || kind == .ident ? value : nil }
            func isPunct(_ c: String) -> Bool { kind == .punct && value == c }
        }
        struct Unreadable: Error {}

        let dialect: SQLDialect
        init(_ d: SQLDialect) { dialect = d }

        func tokens(_ text: String) throws -> [Token] {
            let s = Array(text.unicodeScalars)
            var out: [Token] = []
            var i = 0
            func at(_ k: Int) -> Unicode.Scalar? { k < s.count ? s[k] : nil }
            func str(_ a: Int, _ b: Int) -> String { String(String.UnicodeScalarView(s[a..<b])) }
            func isWordStart(_ c: Unicode.Scalar) -> Bool { c == "_" || CharacterSet.letters.contains(c) }
            func isWordPart(_ c: Unicode.Scalar) -> Bool { c == "_" || c == "$" || CharacterSet.alphanumerics.contains(c) }
            /// Reads a quoted run from `i` (the opening quote) to its closing quote; doubled quotes stay inside.
            func quoted(_ close: Unicode.Scalar, backslash: Bool) throws -> (String, Int) {
                var k = i + 1, value = String.UnicodeScalarView()
                while k < s.count {
                    let c = s[k]
                    if backslash && c == "\\", k + 1 < s.count { value.append(s[k + 1]); k += 2; continue }
                    if c == close {
                        if at(k + 1) == close { value.append(c); k += 2; continue }
                        return (String(value), k + 1)
                    }
                    value.append(c); k += 1
                }
                throw Unreadable()
            }
            let mysql = dialect == .mysql || dialect == .bigquery
            while i < s.count {
                let c = s[i]
                if CharacterSet.whitespacesAndNewlines.contains(c) { i += 1; continue }
                if (c == "-" && at(i + 1) == "-") || (c == "#" && mysql) {
                    while i < s.count && s[i] != "\n" { i += 1 }
                    continue
                }
                if c == "/" && at(i + 1) == "*" {
                    var depth = 0, k = i
                    let nests = dialect == .postgres || dialect == .sqlserver
                    repeat {
                        if at(k) == "/" && at(k + 1) == "*" { depth += (nests || depth == 0) ? 1 : 0; k += 2 }
                        else if at(k) == "*" && at(k + 1) == "/" { depth -= 1; k += 2 }
                        else if k < s.count { k += 1 }
                        else { throw Unreadable() }
                    } while depth > 0
                    i = k
                    continue
                }
                let start = i
                if c == "'" {
                    let backslash = mysql || (dialect == .postgres && out.last.map { $0.kind == .word && $0.value == "E" && $0.end == i } == true)
                    let (_, end) = try quoted("'", backslash: backslash)
                    i = end
                    out.append(Token(kind: .string, value: "", start: start, end: end))
                } else if c == "\"" {
                    let (v, end) = try quoted("\"", backslash: mysql)
                    i = end
                    out.append(Token(kind: mysql ? .string : .ident, value: v, start: start, end: end))
                } else if c == "`" && dialect != .sqlserver && dialect != .postgres {
                    let (v, end) = try quoted("`", backslash: false)
                    i = end
                    out.append(Token(kind: .ident, value: v, start: start, end: end))
                } else if c == "[" && (dialect == .sqlserver || dialect == .sqlite) {
                    let (v, end) = try quoted("]", backslash: false)
                    i = end
                    out.append(Token(kind: .ident, value: v, start: start, end: end))
                } else if c == "$" && dialect == .postgres, let close = dollarTag(s, i) {
                    let tag = Array(s[i..<close])
                    var k = close
                    while k + tag.count <= s.count && Array(s[k..<k + tag.count]) != tag { k += 1 }
                    guard k + tag.count <= s.count else { throw Unreadable() }
                    i = k + tag.count
                    out.append(Token(kind: .string, value: "", start: start, end: i))
                } else if isWordStart(c) {
                    var k = i + 1
                    while let n = at(k), isWordPart(n) { k += 1 }
                    out.append(Token(kind: .word, value: str(i, k).uppercased(), start: start, end: k))
                    i = k
                } else if CharacterSet.decimalDigits.contains(c) {
                    var k = i + 1
                    while let n = at(k), CharacterSet.alphanumerics.contains(n) || n == "." { k += 1 }
                    out.append(Token(kind: .number, value: str(i, k), start: start, end: k))
                    i = k
                } else {
                    out.append(Token(kind: .punct, value: String(c), start: start, end: i + 1))
                    i += 1
                }
            }
            return out
        }

        /// `$tag$` starting at `i`: the offset just past it.
        private func dollarTag(_ s: [Unicode.Scalar], _ i: Int) -> Int? {
            var k = i + 1
            while k < s.count, s[k] == "_" || CharacterSet.alphanumerics.contains(s[k]) { k += 1 }
            return k < s.count && s[k] == "$" ? k + 1 : nil
        }
    }

    struct Parser {
        let tokens: [Lexer.Token]
        let text: String
        /// PostgreSQL folds names written without quotes to lower case.
        var foldsLower = false
        private var scalars: [Unicode.Scalar] { Array(text.unicodeScalars) }

        private static let notAlias: Set<String> = ["WHERE", "SET", "FROM", "USING", "OUTPUT", "RETURNING", "JOIN", "INNER", "LEFT",
                                                    "RIGHT", "CROSS", "ORDER", "LIMIT", "WITH", "VALUES", "SELECT", "ON", "AS", "ONLY",
                                                    "TOP", "LOW_PRIORITY", "QUICK", "IGNORE"]

        private func slice(_ a: Int, _ b: Int) -> String {
            let s = scalars
            return String(String.UnicodeScalarView(s[a..<b])).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// Index past the top-level token matching `pred` from `i`, nil when there is none.
        private func topLevel(from i: Int, _ pred: (Lexer.Token) -> Bool) -> Int? {
            var depth = 0
            for k in i..<tokens.count {
                let t = tokens[k]
                if t.isPunct("(") { depth += 1 } else if t.isPunct(")") { depth -= 1 }
                else if depth == 0 && pred(t) { return k }
            }
            return nil
        }

        /// A table name of one to three parts at `i`: its text, the names, and the index after it.
        private func table(at i: Int) -> (String, TableRef, Int)? {
            var parts: [String] = [], k = i
            while k < tokens.count, let n = tokens[k].name {
                if tokens[k].kind == .word && Self.notAlias.contains(n) { return nil }
                parts.append(tokens[k].kind == .word ? (foldsLower ? text(of: tokens[k]).lowercased() : text(of: tokens[k])) : n)
                k += 1
                guard k < tokens.count, tokens[k].isPunct("."), parts.count < 3 else { break }
                k += 1
            }
            guard !parts.isEmpty, parts.count <= 2, k > i else { return nil }
            return (slice(tokens[i].start, tokens[k - 1].end), TableRef(schema: parts.count == 2 ? parts[0] : nil, name: parts.last!), k)
        }

        private func text(of t: Lexer.Token) -> String { slice(t.start, t.end) }

        /// The table the statement writes to, when it is a plain INSERT, UPDATE or DELETE (for statement entries).
        func target() -> TableRef? {
            guard let lead = tokens.first?.word else { return nil }
            var i = 1
            if lead == "INSERT" || (lead == "DELETE" && tokens.count > 1 && tokens[1].word == "FROM") { i = 2 }
            guard ["INSERT", "UPDATE", "DELETE"].contains(lead), i < tokens.count else { return nil }
            return table(at: i)?.1
        }

        func parse() -> Parsed? {
            guard let lead = tokens.first?.word, !tokens.contains(where: { $0.isPunct(";") }) else { return nil }
            switch lead {
            case "UPDATE": return update()
            case "DELETE": return delete()
            case "INSERT": return insert()
            default: return nil
            }
        }

        private func alias(at i: Int) -> (String?, Int) {
            var k = i
            if k < tokens.count, tokens[k].word == "AS" { k += 1 }
            if k < tokens.count, let n = tokens[k].name, !(tokens[k].kind == .word && Self.notAlias.contains(n)) {
                return (text(of: tokens[k]), k + 1)
            }
            return (nil, i)
        }

        /// What follows WHERE at `i` (nil: no WHERE). Fails on clauses the SELECT that reads the rows cannot take.
        private func whereClause(at i: Int) -> (ok: Bool, text: String?) {
            if i >= tokens.count { return (true, nil) }
            guard tokens[i].word == "WHERE", i + 1 < tokens.count else { return (false, nil) }
            let stop: Set<String> = ["RETURNING", "OUTPUT", "ORDER", "LIMIT", "OPTION"]
            if topLevel(from: i + 1, { $0.word.map(stop.contains) ?? false }) != nil { return (false, nil) }
            return (true, slice(tokens[i + 1].start, scalars.count))
        }

        private func update() -> Parsed? {
            guard tokens.count > 3, let (t, ref, after) = table(at: 1) else { return nil }
            let (a, k) = alias(at: after)
            guard k < tokens.count, tokens[k].word == "SET" else { return nil }
            let whereAt = topLevel(from: k + 1) { ["WHERE", "FROM", "RETURNING", "OUTPUT", "ORDER", "LIMIT"].contains($0.word ?? "") } ?? tokens.count
            if whereAt < tokens.count && tokens[whereAt].word != "WHERE" { return nil }
            // The columns set: what comes before each top-level `=` of the assignment list.
            var columns: [String] = [], depth = 0, startOfItem = k + 1
            for j in (k + 1)..<whereAt {
                let tk = tokens[j]
                if tk.isPunct("(") { depth += 1 } else if tk.isPunct(")") { depth -= 1 }
                if depth == 0 && tk.isPunct("=") && j > startOfItem {
                    guard let n = tokens[j - 1].name else { return nil }
                    columns.append(n)
                    startOfItem = .max
                } else if depth == 0 && tk.isPunct(",") { startOfItem = j + 1 }
                if j == k + 1 && tk.isPunct("(") { return nil }
            }
            guard !columns.isEmpty else { return nil }
            let w = whereClause(at: whereAt)
            guard w.ok else { return nil }
            return Parsed(op: .update, tableText: t, table: ref, alias: a, whereText: w.text, setColumns: columns)
        }

        private func delete() -> Parsed? {
            var i = 1
            if i < tokens.count, tokens[i].word == "FROM" { i += 1 }
            guard let (t, ref, after) = table(at: i) else { return nil }
            let (a, k) = alias(at: after)
            let w = whereClause(at: k)
            guard w.ok else { return nil }
            return Parsed(op: .delete, tableText: t, table: ref, alias: a, whereText: w.text)
        }

        private func insert() -> Parsed? {
            guard tokens.count > 2, tokens[1].word == "INTO", let (t, ref, after) = table(at: 2) else { return nil }
            var k = after, columns: [String]?
            if k < tokens.count, tokens[k].isPunct("(") {
                var names: [String] = []
                k += 1
                while k < tokens.count, !tokens[k].isPunct(")") {
                    if let n = tokens[k].name { names.append(n) } else if !tokens[k].isPunct(",") { return nil }
                    k += 1
                }
                guard k < tokens.count else { return nil }
                columns = names
                k += 1
            }
            guard k < tokens.count else { return nil }
            let body = tokens[k]
            let values = body.word == "VALUES" || body.word == "VALUE"
            guard values || body.word == "SELECT" || body.word == "WITH" || body.word == "DEFAULT" || body.isPunct("(") else { return nil }
            var depth = 0
            for j in k..<tokens.count {
                let tk = tokens[j]
                if tk.isPunct("(") { depth += 1 } else if tk.isPunct(")") { depth -= 1 }
                guard depth == 0 else { continue }
                if tk.word == "RETURNING" || tk.word == "OUTPUT" { return nil }
                if tk.word == "ON", j + 1 < tokens.count, ["CONFLICT", "DUPLICATE"].contains(tokens[j + 1].word ?? "") { return nil }
            }
            return Parsed(op: .insert, tableText: t, table: ref, insertColumns: columns, insertValues: values, outputAt: body.start)
        }
    }
}
