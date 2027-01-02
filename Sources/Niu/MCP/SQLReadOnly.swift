import Foundation

/// Decides whether a SQL text sent by an MCP client only reads.
///
/// This is the first of two locks. Where the database offers it, `MCPSQLRunner` also runs the statement inside a
/// read-only transaction (PostgreSQL, MySQL/MariaDB), with `PRAGMA query_only` (SQLite, CSV) or inside a
/// transaction that is always rolled back (SQL Server), so a function with side effects that this check cannot see
/// is still refused or undone by the server. BigQuery has no such mode: there, this check is the only protection.
///
/// How it reads the text:
/// - Comments and string literals are removed first, so keywords inside them never count, and `;` inside a string
///   does not split statements.
/// - The text is read under every plausible set of lexical rules (backslash escapes on or off, `#` as a comment or
///   not, nested `/* */` or not, `--x` as a comment or as two minus signs) and must pass under all of them. A
///   server whose settings change how quotes work (MySQL `NO_BACKSLASH_ESCAPES`, PostgreSQL
///   `standard_conforming_strings = off`) therefore cannot be used to hide a second statement inside what this
///   check took for a string.
/// - Exactly one statement; it must start with SELECT, WITH, VALUES, TABLE, SHOW, EXPLAIN, DESCRIBE/DESC or a
///   read-only PRAGMA form (leading parentheses are skipped).
/// - No word anywhere in it that writes, starts another statement (SQL Server runs `SELECT 1 DELETE FROM t` as two
///   statements, without a `;`) or is a well-known function with side effects. A column whose name is one of those
///   words has to be written quoted ("load", `load`, [load]).
/// - Unterminated strings or comments, MySQL executable comments (`/*! … */`) and NUL characters are refused.
enum SQLReadOnly {
    struct Verdict: Equatable {
        var readOnly: Bool
        /// Why it was refused; empty when it passed.
        var reason: String
        /// The statement without trailing semicolons and surrounding blank space, ready to wrap.
        var statement: String
        /// First keyword, upper-cased ("SELECT", "WITH", "SHOW"…), empty when refused before it was found.
        var leading: String

        /// A plain query PostgreSQL can run through a cursor (`DECLARE … CURSOR FOR`), so only the rows asked for
        /// are read from the server.
        var cursorable: Bool { readOnly && ["SELECT", "WITH", "VALUES", "TABLE"].contains(leading) }
    }

    static let maxLength = 200_000

    /// `maxLength`: a Global SQL block with another block's values in it may be longer.
    static func check(_ sql: String, dialect: SQLDialect, maxLength: Int = SQLReadOnly.maxLength) -> Verdict {
        let statement = trimmedStatement(sql)
        func refuse(_ why: String) -> Verdict { Verdict(readOnly: false, reason: why, statement: statement, leading: "") }
        if sql.utf8.count > maxLength { return refuse("The statement is longer than \(maxLength) bytes.") }
        if sql.unicodeScalars.contains("\0") { return refuse("The statement contains a NUL character.") }
        if dialect == .bigquery {
            // BigQuery has raw strings (r'…', no escapes), escaped strings and triple-quoted strings side by side.
            // Rather than guess which one the server sees, text that could be read more than one way is refused.
            if sql.contains("\\") { return refuse("Backslashes are not accepted in read-only BigQuery statements.") }
            if sql.contains("'''") || sql.contains("\"\"\"") { return refuse("Triple-quoted strings are not accepted in read-only BigQuery statements.") }
        }
        let native = Lexer.Options.native(dialect)
        var leading = ""
        // The rules of the dialect first, so the reason given is the one that makes sense to the person.
        for (i, opts) in ([native] + Lexer.Options.variants(of: native)).enumerated() {
            let tokens: [Lexer.Token]
            do { tokens = try Lexer(opts).tokens(sql) } catch {
                return refuse(i == 0 ? "\(error)" : ambiguous("\(error)"))
            }
            switch analyse(tokens) {
            case .success(let first): if i == 0 { leading = first }
            case .failure(let why): return refuse(i == 0 ? why.message : ambiguous(why.message))
            }
        }
        return Verdict(readOnly: true, reason: "", statement: statement, leading: leading)
    }

    private static func ambiguous(_ why: String) -> String {
        "Read with other quoting or comment rules, the statement is not read-only (\(why)). Avoid backslashes inside "
            + "strings, '#', '--' not followed by a space, and nested /* */ comments."
    }

    /// The text without blank space around it and without trailing semicolons (comments are kept).
    static func trimmedStatement(_ sql: String) -> String {
        var s = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix(";") { s.removeLast(); s = s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return s
    }

    // MARK: keywords

    /// Statements that read.
    static let leadingAllowed: Set<String> = ["SELECT", "WITH", "VALUES", "TABLE", "SHOW", "EXPLAIN", "DESCRIBE", "DESC", "PRAGMA"]

    /// Words that are never accepted anywhere in a read-only statement: they write, change the session or start
    /// another statement (in a SQL Server batch, statements need no `;`).
    static let forbiddenWords: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "MERGE", "UPSERT", "CREATE", "ALTER", "DROP", "TRUNCATE", "RENAME", "GRANT",
        "REVOKE", "DENY", "COPY", "CALL", "DO", "EXEC", "EXECUTE", "PREPARE", "DEALLOCATE", "DECLARE", "SET", "BEGIN",
        "COMMIT", "ROLLBACK", "SAVE", "SAVEPOINT", "LOCK", "UNLOCK", "INTO", "OUTFILE", "DUMPFILE", "ATTACH", "DETACH",
        "VACUUM", "REINDEX", "CLUSTER", "REFRESH", "LISTEN", "NOTIFY", "UNLISTEN", "DISCARD", "RESET", "BACKUP",
        "RESTORE", "DBCC", "KILL", "SHUTDOWN", "BULK", "RECONFIGURE", "WAITFOR", "CHECKPOINT", "OPENROWSET",
        "OPENDATASOURCE", "OPENQUERY", "UPDATETEXT", "WRITETEXT", "RECEIVE", "SEND", "ENABLE", "DISABLE", "HANDLER",
        "LOAD", "IMPORT", "EXPORT", "INSTALL", "UNINSTALL", "FLUSH", "PURGE", "OPTIMIZE", "REPAIR",
    ]

    /// Functions with side effects that a SELECT can call. Not complete (any user function can write): the
    /// read-only transaction is what stops the rest, on the databases that have one.
    static let forbiddenFunctions: Set<String> = [
        "NEXTVAL", "SETVAL", "SET_CONFIG", "PG_TERMINATE_BACKEND", "PG_CANCEL_BACKEND", "PG_RELOAD_CONF",
        "PG_ROTATE_LOGFILE", "PG_PROMOTE", "PG_SWITCH_WAL", "PG_CREATE_RESTORE_POINT", "PG_DROP_REPLICATION_SLOT",
        "PG_CREATE_PHYSICAL_REPLICATION_SLOT", "PG_CREATE_LOGICAL_REPLICATION_SLOT", "PG_LOGICAL_EMIT_MESSAGE",
        "PG_FILE_WRITE", "PG_FILE_UNLINK", "PG_FILE_RENAME", "LO_IMPORT", "LO_EXPORT", "LO_UNLINK", "LO_CREATE",
        "LO_CREAT", "LO_FROM_BYTEA", "LO_PUT", "DBLINK", "DBLINK_EXEC", "DBLINK_CONNECT", "DBLINK_SEND_QUERY",
        "GET_LOCK", "RELEASE_LOCK", "RELEASE_ALL_LOCKS", "LOAD_EXTENSION", "WRITEFILE",
        // Not undone by the read-only transaction's ROLLBACK (checked on PostgreSQL 18): replication slots moved,
        // copied or read to the end, a backup started in the session, replay paused on a standby, the server log.
        "PG_REPLICATION_SLOT_ADVANCE", "PG_COPY_PHYSICAL_REPLICATION_SLOT", "PG_COPY_LOGICAL_REPLICATION_SLOT",
        "PG_LOGICAL_SLOT_GET_CHANGES", "PG_LOGICAL_SLOT_GET_BINARY_CHANGES", "PG_SYNC_REPLICATION_SLOTS",
        "PG_REPLICATION_ORIGIN_ADVANCE", "PG_REPLICATION_ORIGIN_SESSION_SETUP", "PG_REPLICATION_ORIGIN_SESSION_RESET",
        "PG_REPLICATION_ORIGIN_XACT_SETUP", "PG_REPLICATION_ORIGIN_XACT_RESET",
        "PG_BACKUP_START", "PG_BACKUP_STOP", "PG_START_BACKUP", "PG_STOP_BACKUP",
        "PG_WAL_REPLAY_PAUSE", "PG_WAL_REPLAY_RESUME", "PG_XLOG_REPLAY_PAUSE", "PG_XLOG_REPLAY_RESUME",
        "PG_LOG_BACKEND_MEMORY_CONTEXTS",
    ]
    /// `PG_STAT_RESET…`: statistics reset at once, whatever the transaction does afterwards.
    static let forbiddenPrefixes = ["PG_ADVISORY", "PG_TRY_ADVISORY", "XP_", "PG_STAT_RESET", "PG_STAT_STATEMENTS_RESET"]

    /// PRAGMAs that only read. Those in `pragmaWithArgument` may take a table or index name in parentheses; the
    /// rest only in their bare form, since `PRAGMA name(value)` is the same as `PRAGMA name = value`.
    static let pragmaReadOnly: Set<String> = [
        "TABLE_INFO", "TABLE_XINFO", "TABLE_LIST", "INDEX_LIST", "INDEX_INFO", "INDEX_XINFO", "FOREIGN_KEY_LIST",
        "FOREIGN_KEY_CHECK", "INTEGRITY_CHECK", "QUICK_CHECK", "DATABASE_LIST", "COLLATION_LIST", "FUNCTION_LIST",
        "MODULE_LIST", "PRAGMA_LIST", "COMPILE_OPTIONS", "PAGE_COUNT", "PAGE_SIZE", "FREELIST_COUNT", "ENCODING",
        "USER_VERSION", "APPLICATION_ID", "SCHEMA_VERSION", "DATA_VERSION", "JOURNAL_MODE", "FOREIGN_KEYS",
        "QUERY_ONLY", "AUTO_VACUUM", "CACHE_SIZE", "SYNCHRONOUS", "BUSY_TIMEOUT",
    ]
    static let pragmaWithArgument: Set<String> = [
        "TABLE_INFO", "TABLE_XINFO", "TABLE_LIST", "INDEX_LIST", "INDEX_INFO", "INDEX_XINFO", "FOREIGN_KEY_LIST",
        "FOREIGN_KEY_CHECK", "INTEGRITY_CHECK", "QUICK_CHECK",
    ]

    struct Refusal: Error { let message: String }

    /// Statement-level rules on the tokens of one reading. Returns the first keyword.
    static func analyse(_ tokens: [Lexer.Token]) -> Result<String, Refusal> {
        let statements = tokens.split(separator: .punct(";"), omittingEmptySubsequences: true)
        guard let first = statements.first else { return .failure(Refusal(message: "The statement is empty.")) }
        if statements.count > 1 { return .failure(Refusal(message: "Only one statement per call is accepted in read-only mode.")) }
        let t = Array(first)
        guard let start = t.firstIndex(where: { $0 != .punct("(") }), case .word(let lead) = t[start] else {
            return .failure(Refusal(message: "A read-only statement must start with SELECT, WITH, VALUES, TABLE, SHOW, EXPLAIN, DESCRIBE or PRAGMA."))
        }
        guard leadingAllowed.contains(lead) else {
            return .failure(Refusal(message: "\(lead) is not a read-only statement. Writes through MCP are off (Settings), or this connection is tagged production."))
        }
        for (i, tok) in t.enumerated() {
            guard case .word(let w) = tok else { continue }
            let next = i + 1 < t.count ? t[i + 1] : nil
            if w == "REPLACE" {
                // REPLACE(…) is a string function; REPLACE INTO / REPLACE t is MySQL's insert-or-replace.
                if next != .punct("(") { return .failure(Refusal(message: "REPLACE outside REPLACE(…) writes data.")) }
                continue
            }
            if w == "FOR", case .word(let n)? = next, n == "SHARE" || n == "KEY" {
                return .failure(Refusal(message: "Row-locking clauses (FOR SHARE, FOR KEY SHARE) are not read-only."))
            }
            if forbiddenWords.contains(w) {
                return .failure(Refusal(message: "\(w) can change data or the session; it is not accepted in read-only mode. If it is a column or table name, write it quoted."))
            }
            if forbiddenFunctions.contains(w) || forbiddenPrefixes.contains(where: { w.hasPrefix($0) }) {
                return .failure(Refusal(message: "\(w.lowercased()) has side effects; it is not accepted in read-only mode."))
            }
        }
        if lead == "PRAGMA" {
            var j = start + 1
            guard j < t.count, case .word(var name) = t[j] else { return .failure(Refusal(message: "PRAGMA without a name.")) }
            if j + 2 < t.count, t[j + 1] == .punct("."), case .word(let n) = t[j + 2] { name = n; j += 2 }   // schema.pragma
            guard pragmaReadOnly.contains(name) else { return .failure(Refusal(message: "PRAGMA \(name.lowercased()) is not on the read-only list.")) }
            let rest = t[(j + 1)...]
            if rest.contains(.punct("=")) { return .failure(Refusal(message: "PRAGMA … = value changes a setting.")) }
            if !rest.isEmpty && !pragmaWithArgument.contains(name) {
                return .failure(Refusal(message: "PRAGMA \(name.lowercased())(value) changes a setting; use the bare form to read it."))
            }
        }
        return .success(lead)
    }

    // MARK: - Lexer

    struct Lexer {
        enum Token: Equatable {
            case word(String)       // upper-cased keyword or bare identifier
            case quoted             // string literal or quoted identifier: never a keyword
            case number
            case punct(Character)
        }

        enum Backslash { case always, never, ePrefixOnly }

        struct Options: Hashable {
            /// Backslash escapes inside '…' (ePrefixOnly: only in PostgreSQL's E'…').
            var single: Backslash
            /// Backslash escapes inside "…".
            var double: Bool
            var hashComments: Bool
            var nestedComments: Bool
            /// MySQL: `--` starts a comment only when a space or control character follows.
            var strictDashComments: Bool
            var dollarQuotes: Bool
            var bracketIdentifiers: Bool

            static func native(_ d: SQLDialect) -> Options {
                switch d {
                case .postgres: return Options(single: .ePrefixOnly, double: false, hashComments: false, nestedComments: true, strictDashComments: false, dollarQuotes: true, bracketIdentifiers: false)
                case .mysql: return Options(single: .always, double: true, hashComments: true, nestedComments: false, strictDashComments: true, dollarQuotes: false, bracketIdentifiers: false)
                case .sqlite: return Options(single: .never, double: false, hashComments: false, nestedComments: false, strictDashComments: false, dollarQuotes: false, bracketIdentifiers: true)
                case .sqlserver: return Options(single: .never, double: false, hashComments: false, nestedComments: true, strictDashComments: false, dollarQuotes: false, bracketIdentifiers: true)
                case .bigquery: return Options(single: .always, double: true, hashComments: true, nestedComments: false, strictDashComments: false, dollarQuotes: false, bracketIdentifiers: false)
                }
            }

            /// Every other reading of quotes and comments; dollar quotes and brackets stay as the dialect has them.
            static func variants(of n: Options) -> [Options] {
                var out: [Options] = []
                for s in [Backslash.always, .never, .ePrefixOnly] { for dq in [false, true] { for h in [false, true] {
                    for nest in [false, true] { for strict in [false, true] {
                        let o = Options(single: s, double: dq, hashComments: h, nestedComments: nest, strictDashComments: strict,
                                        dollarQuotes: n.dollarQuotes, bracketIdentifiers: n.bracketIdentifiers)
                        if o != n { out.append(o) }
                    } }
                } } }
                return out
            }
        }

        struct LexError: Error, CustomStringConvertible { let description: String }

        let o: Options
        init(_ o: Options) { self.o = o }

        private static func isWordStart(_ c: Unicode.Scalar) -> Bool {
            c == "_" || CharacterSet.letters.contains(c)
        }
        private static func isWordPart(_ c: Unicode.Scalar) -> Bool {
            c == "_" || c == "$" || CharacterSet.alphanumerics.contains(c)
        }
        private static func isDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 48 && c.value <= 57 }

        func tokens(_ text: String) throws -> [Token] {
            let s = Array(text.unicodeScalars)
            var out: [Token] = []
            var i = 0
            func at(_ k: Int) -> Unicode.Scalar? { k < s.count ? s[k] : nil }

            while i < s.count {
                let c = s[i]
                if CharacterSet.whitespacesAndNewlines.contains(c) || CharacterSet.controlCharacters.contains(c) { i += 1; continue }

                // -- comment
                if c == "-", at(i + 1) == "-" {
                    let after = at(i + 2)
                    let isComment = !o.strictDashComments || after == nil
                        || CharacterSet.whitespacesAndNewlines.contains(after!) || CharacterSet.controlCharacters.contains(after!)
                    if isComment {
                        while i < s.count, s[i] != "\n", s[i] != "\r" { i += 1 }
                        continue
                    }
                }
                // # comment
                if c == "#", o.hashComments {
                    while i < s.count, s[i] != "\n", s[i] != "\r" { i += 1 }
                    continue
                }
                // /* comment */
                if c == "/", at(i + 1) == "*" {
                    if at(i + 2) == "!" || (at(i + 2) == "M" && at(i + 3) == "!") {
                        throw LexError(description: "MySQL executable comments (/*! … */) are not accepted.")
                    }
                    var depth = 1
                    i += 2
                    while depth > 0 {
                        guard i < s.count else { throw LexError(description: "Unterminated /* comment.") }
                        if s[i] == "*", at(i + 1) == "/" { depth -= 1; i += 2; continue }
                        if o.nestedComments, s[i] == "/", at(i + 1) == "*" { depth += 1; i += 2; continue }
                        i += 1
                    }
                    continue
                }
                // '…'
                if c == "'" {
                    let escapes: Bool
                    switch o.single {
                    case .always: escapes = true
                    case .never: escapes = false
                    case .ePrefixOnly:
                        // E'…' right after a lone E (not the end of a longer word).
                        if i > 0, s[i - 1] == "E" || s[i - 1] == "e", i < 2 || !Self.isWordPart(s[i - 2]) { escapes = true } else { escapes = false }
                    }
                    i = try skipQuoted(s, from: i, close: "'", backslash: escapes)
                    out.append(.quoted); continue
                }
                if c == "\"" { i = try skipQuoted(s, from: i, close: "\"", backslash: o.double); out.append(.quoted); continue }
                if c == "`" { i = try skipQuoted(s, from: i, close: "`", backslash: false); out.append(.quoted); continue }
                if c == "[", o.bracketIdentifiers { i = try skipQuoted(s, from: i, close: "]", backslash: false); out.append(.quoted); continue }
                // $tag$ … $tag$
                if c == "$", o.dollarQuotes {
                    var j = i + 1
                    if let f = at(j), Self.isWordStart(f) { while let x = at(j), Self.isWordPart(x), x != "$" { j += 1 } }
                    if at(j) == "$" {
                        let tag = Array(s[i...j])
                        var k = j + 1
                        var closed = false
                        while k + tag.count <= s.count {
                            if Array(s[k..<(k + tag.count)]) == tag { closed = true; break }
                            k += 1
                        }
                        guard closed else { throw LexError(description: "Unterminated dollar-quoted string.") }
                        i = k + tag.count
                        out.append(.quoted); continue
                    }
                }
                if Self.isWordStart(c) {
                    var j = i
                    while let x = at(j), Self.isWordPart(x) { j += 1 }
                    out.append(.word(String(String.UnicodeScalarView(s[i..<j])).uppercased()))
                    i = j; continue
                }
                if Self.isDigit(c) || (c == "." && at(i + 1).map(Self.isDigit) == true) {
                    var j = i
                    while let x = at(j), Self.isDigit(x) || x == "." { j += 1 }
                    if let e = at(j), e == "e" || e == "E" {
                        var k = j + 1
                        if let sign = at(k), sign == "+" || sign == "-" { k += 1 }
                        if let d = at(k), Self.isDigit(d) { j = k; while let x = at(j), Self.isDigit(x) { j += 1 } }
                    }
                    out.append(.number)
                    i = j; continue
                }
                out.append(.punct(Character(c)))
                i += 1
            }
            return out
        }

        /// Index just past the closing quote. A doubled closing character is an escaped one.
        private func skipQuoted(_ s: [Unicode.Scalar], from start: Int, close: Unicode.Scalar, backslash: Bool) throws -> Int {
            var i = start + 1
            while i < s.count {
                let c = s[i]
                if backslash, c == "\\" { i += 2; continue }
                if c == close {
                    if i + 1 < s.count, s[i + 1] == close { i += 2; continue }
                    return i + 1
                }
                i += 1
            }
            throw LexError(description: "Unterminated quoted text starting with \(Character(close == "]" ? "[" : close)).")
        }
    }
}
