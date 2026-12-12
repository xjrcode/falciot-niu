import Foundation

/// Finds the psql meta-commands of a SQL file that act on this Mac rather than in the database, before psql runs it.
///
/// psql runs a backslash command wherever one stands outside quotes and comments, and some of them reach this Mac:
/// `\!` runs a program, `\copy`, `\o`, `\w`, `\g file` and `\lo_export` write files, `\i` and `\lo_import` read
/// them, a back-quoted argument (`\set x `cmd``) runs a program, and `\connect host=…` would send the password to
/// another server.
///
/// An allow-list: only commands pg_dump and pg_dumpall write, and that touch nothing outside the database, pass
/// (`\restrict`, `\unrestrict`, `\connect` to a database by name, `\set`, `\unset`, `\echo`, `\qecho`, `\warn`,
/// `\encoding`, `\pset`, `\timing`, `\x`, `\q`), and those only without a back-quoted argument. Everything else is
/// reported: a command that is harmless but unknown here costs a question, not a restore.
///
/// The reader follows psql's lexer as far as it matters: '…' and E'…' strings, "…" names, $tag$ bodies, -- and nested
/// /* */ comments, `\\` (back to SQL), statements that end only outside parentheses and outside a function's
/// BEGIN ATOMIC body, and the data of `COPY … FROM stdin` up to its `\.` line. Where the two readings could part
/// (the file changes standard_conforming_strings, or picks a client encoding whose characters can contain a
/// backslash byte; text after `COPY … FROM stdin;` on its line; a backslash in COPY data that is not one of COPY's
/// escapes), that is reported too.
///
/// It is the question, not the lock: with a psql that has `\restrict` (`DumpTools.psqlRestricts`), a file that passes
/// and has no backslash command but its own `\restrict` lines (every pg_dump plain file) is run restricted, and psql
/// itself refuses any backslash command the reading missed.
struct PsqlScan {
    struct Finding: Equatable, Sendable {
        /// 1-based line of the file (of its plain text, when it is gzip).
        var line: Int
        /// The command as written, with its backslash (`\!`, `\copy`), plus why when the name alone does not say
        /// (`\set` with a back-quoted argument, `\connect` to another server).
        var command: String
    }

    struct Result: Equatable, Sendable {
        var findings: [Finding] = []
        /// Lines that hold only the file's own `\restrict KEY` or `\unrestrict KEY` (pg_dump 17.6 and later write
        /// them): a restricted run leaves them out, or psql would refuse the second restriction.
        var restrictLines: [Int] = []
        /// An allowed command other than those lines (`\set`, `\echo`, `\connect`…): psql's own restriction would
        /// refuse it, so such a file can't be run restricted.
        var otherCommands = false
    }

    static let allowed: Set<String> = ["restrict", "unrestrict", "connect", "c", "set", "unset", "echo", "qecho", "warn",
                                       "encoding", "pset", "timing", "x", "q"]

    /// Client encodings whose multibyte characters can contain the byte of `\` or `'`: psql reads them differently.
    static let unsafeEncodings = ["SJIS", "SHIFT_JIS", "SHIFTJIS", "MSKANJI", "WIN932", "BIG5", "WIN950", "GBK", "WIN936",
                                  "CP936", "UHC", "WIN949", "GB18030", "JOHAB"]

    /// How many findings are kept; reading stops at the last one.
    let limit: Int
    private(set) var result = Result()
    var findings: [Finding] { result.findings }
    var done: Bool { result.findings.count >= limit }

    init(limit: Int = 5) { self.limit = limit }

    private enum State {
        case normal
        case lineComment
        case blockComment(depth: Int)
        case quote(escapes: Bool)
        case ident
        case dollar(tag: [UInt8])
        case metaName
        case metaArgs
        case argQuote
        case argDQuote
        case argBacktick
        /// After `COPY … FROM stdin;`: the rest of that line, then data lines up to `\.`.
        case copyRest
        case copyData
    }

    private var state = State.normal
    private var line = 1
    /// Offset in the file of the first byte of `bytes` in `feed`, and of the start of the current line.
    private var base = 0
    private var lineStart = 0
    /// Bytes kept from the last block: a `$tag$` or `/*` that it cut in two is read whole with the next one.
    private var carry: [UInt8] = []
    private var escapeNext = false
    /// The last byte read in SQL text (to tell E'…' and $tag$ from identifiers).
    private var previous: UInt8 = 0
    private var beforePrevious: UInt8 = 0

    // The statement being read, as psql sees its end: a `;` outside parentheses and outside BEGIN ATOMIC.
    /// Its SQL text, upper-cased, without quoted parts (only its start matters: COPY … FROM STDIN).
    private var statement: [UInt8] = []
    /// All of it, quoted parts too, while short (for the SET forms that are allowed).
    private var full: [UInt8] = []
    /// The last bytes of the statement with quoted parts (to spot setting names anywhere in it).
    private var window: [UInt8] = []
    private var mentionsStrings = false
    private var mentionsEncoding = false
    private var mentionsUnsafeEncoding = false
    private var statementLine = 1
    private var parenDepth = 0
    private var beginDepth = 0
    /// The word being read and the first letters of the statement's first four words (psql's BEGIN ATOMIC rule).
    private var word: [UInt8] = []
    private var wordLetters: [UInt8] = []

    private var metaName: [UInt8] = []
    private var metaArgs: [UInt8] = []
    private var metaBacktick = false
    private var metaLine = 0
    private var metaAtLineStart = false
    /// The current line of COPY data, as far as `\.` needs it.
    private var copyLine: [UInt8] = []

    // MARK: input

    /// Reads a block of the file; `final` on the last one.
    mutating func feed(_ data: some Collection<UInt8>, final: Bool = false) {
        guard !done else { return }
        var bytes = carry
        bytes.append(contentsOf: data)
        // Up to 130 bytes of lookahead are needed (a $tag$ of 63 bytes, twice): keep them for the next block.
        let stop = final ? bytes.count : max(0, bytes.count - 130)
        var i = 0
        while i < stop && !done { i = step(bytes, i) }
        base += i
        carry = i < bytes.count ? Array(bytes[i...]) : []
        if final && !done { finish() }
    }

    /// The whole file (gzip read as its plain text). Throws when it can't be read.
    static func scan(_ url: URL, limit: Int = 5, check: () throws -> Void = {}) throws -> Result {
        let src = try BackupSource(url: url)
        var s = PsqlScan(limit: limit)
        while !s.done, let d = try src.read() { try check(); s.feed(d) }
        if !s.done { s.feed([UInt8](), final: true) }
        return s.result
    }

    static func scan(text: String, limit: Int = 5) -> Result {
        var s = PsqlScan(limit: limit)
        s.feed(Array(text.utf8), final: true)
        return s.result
    }

    /// The question's text: the first findings, one per line.
    static func describe(_ list: [Finding]) -> String {
        list.map { String(format: L("Line %d: %@"), $0.line, $0.command) }.joined(separator: "\n")
    }

    // MARK: lexer

    private static func isIdent(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b >= 0x80 || b == 0x24
    }
    private static func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x0B }
    private static func upper(_ b: UInt8) -> UInt8 { b >= 0x61 && b <= 0x7A ? b - 0x20 : b }

    /// The tag of a dollar quote starting at `i` (`$$` or `$name$`), or nil.
    private static func dollarTag(_ b: [UInt8], _ i: Int) -> [UInt8]? {
        var j = i + 1
        guard j < b.count else { return nil }
        if b[j] == 0x24 { return [0x24, 0x24] }
        let first = b[j]
        guard (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) || first == 0x5F || first >= 0x80 else { return nil }
        while j < b.count, j - i < 70 {
            let c = b[j]
            if c == 0x24 { return Array(b[i...j]) }
            guard isIdent(c) else { return nil }
            j += 1
        }
        return nil
    }

    private mutating func newline(at i: Int) {
        line += 1
        lineStart = base + i + 1
    }

    /// A byte of the statement inside quotes: kept for the setting checks only.
    private mutating func quoted(_ c: UInt8, at i: Int) {
        if c == 0x0A { newline(at: i) }
        remember(c)
    }

    private mutating func remember(_ c: UInt8) {
        let u = Self.isSpace(c) ? 0x20 : Self.upper(c)
        if full.count < 256, !(u == 0x20 && (full.isEmpty || full.last == 0x20)) { full.append(u) }
        if full.count >= 256 { full.append(0) }   // too long to be one of the allowed forms
        if full.count > 300 { full.removeLast(full.count - 300) }
        window.append(u)
        if window.count > 40 { window.removeFirst(window.count - 40) }
        if window.count >= 27 && window.suffix(27).elementsEqual("STANDARD_CONFORMING_STRINGS".utf8) { mentionsStrings = true }
        if window.count >= 15 && window.suffix(15).elementsEqual("CLIENT_ENCODING".utf8) { mentionsEncoding = true }
        if window.count >= 5 && window.suffix(5).elementsEqual("NAMES".utf8) { mentionsEncoding = true }
        for e in Self.unsafeEncodings where window.count >= e.utf8.count && window.suffix(e.utf8.count).elementsEqual(e.utf8) {
            mentionsUnsafeEncoding = true
        }
    }

    /// Reads from `i`; returns where to go on.
    private mutating func step(_ b: [UInt8], _ i: Int) -> Int {
        let c = b[i]
        let next: UInt8? = i + 1 < b.count ? b[i + 1] : nil
        switch state {
        case .normal:
            if !Self.isIdent(c) || c == 0x24 { endWord() }
            switch c {
            case 0x2D where next == 0x2D:                                   // --
                state = .lineComment; return i + 2
            case 0x2F where next == 0x2A:                                   // /*
                state = .blockComment(depth: 1); return i + 2
            case 0x27:                                                      // '
                let e = (previous == 0x45 || previous == 0x65) && !Self.isIdent(beforePrevious)
                state = .quote(escapes: e); escapeNext = false
                pushStatement(0x20); remember(c)
                return i + 1
            case 0x22:                                                      // "
                state = .ident; pushStatement(0x20); remember(c); return i + 1
            case 0x24 where !Self.isIdent(previous):                        // $tag$
                if let tag = Self.dollarTag(b, i) {
                    state = .dollar(tag: tag); pushStatement(0x20); remember(0x20)
                    return i + tag.count
                }
            case 0x5C:                                                      // backslash
                if let n = next, n == 0x5C || n == 0x3B || n == 0x3A {      // \\ \; \: are SQL text to psql
                    advance(c, at: i); advance(n, at: i + 1); return i + 2
                }
                state = .metaName; metaName = []; metaArgs = []; metaBacktick = false
                metaLine = line; metaAtLineStart = base + i == lineStart
                return i + 1
            case 0x28: parenDepth += 1
            case 0x29: if parenDepth > 0 { parenDepth -= 1 }
            case 0x3B where parenDepth == 0 && beginDepth == 0:            // ;
                advance(c, at: i)
                if endStatement() { state = .copyRest }
                return i + 1
            default: break
            }
            if Self.isIdent(c) && c != 0x24 { if word.count < 16 { word.append(Self.upper(c)) } else { word.append(0) } }
            advance(c, at: i)
            pushStatement(Self.isSpace(c) ? 0x20 : Self.upper(c))
            remember(c)
            return i + 1
        case .lineComment:
            if c == 0x0A { newline(at: i); state = .normal; previous = 0x20 }
            return i + 1
        case .blockComment(let depth):
            if c == 0x2F && next == 0x2A { state = .blockComment(depth: depth + 1); return i + 2 }
            if c == 0x2A && next == 0x2F {
                state = depth == 1 ? .normal : .blockComment(depth: depth - 1)
                previous = 0x20
                return i + 2
            }
            if c == 0x0A { newline(at: i) }
            return i + 1
        case .quote(let escapes):
            quoted(c, at: i)
            if escapeNext { escapeNext = false; return i + 1 }
            if escapes && c == 0x5C { escapeNext = true; return i + 1 }
            if c == 0x27 { state = .normal; previous = 0x27; beforePrevious = 0 }   // '' reads as two strings: same thing
            return i + 1
        case .ident:
            quoted(c, at: i)
            if c == 0x22 { state = .normal; previous = 0x22; beforePrevious = 0 }
            return i + 1
        case .dollar(let tag):
            if c == 0x24, i + tag.count <= b.count, b[i..<(i + tag.count)].elementsEqual(tag) {
                state = .normal; previous = 0x24; beforePrevious = 0
                return i + tag.count
            }
            quoted(c, at: i)
            return i + 1
        case .metaName:
            if Self.isSpace(c) || c == 0x5C {
                if metaName.isEmpty { report(metaLine, "\\"); state = .normal; return i }
                state = .metaArgs
                return i   // the space or backslash is read as part of the arguments
            }
            metaName.append(c)
            return i + 1
        case .metaArgs:
            switch c {
            case 0x0A:
                finishMeta(wholeLine: true); state = .normal; previous = 0x20; newline(at: i); return i + 1
            case 0x5C:
                finishMeta(wholeLine: false)
                if next == 0x5C { state = .normal; previous = 0x20; return i + 2 }    // \\: back to SQL
                state = .metaName; metaName = []; metaArgs = []; metaBacktick = false; metaLine = line; metaAtLineStart = false
                return i + 1
            case 0x27: state = .argQuote; escapeNext = false
            case 0x22: state = .argDQuote
            case 0x60: state = .argBacktick; metaBacktick = true
            default: break
            }
            if metaArgs.count < 4096 { metaArgs.append(c) }
            return i + 1
        case .argQuote, .argDQuote, .argBacktick:
            // A meta-command's arguments end with its line, quoted or not.
            if c == 0x0A { finishMeta(wholeLine: true); state = .normal; previous = 0x20; newline(at: i); return i + 1 }
            if metaArgs.count < 4096 { metaArgs.append(c) }
            if case .argQuote = state {
                if escapeNext { escapeNext = false } else if c == 0x5C { escapeNext = true } else if c == 0x27 { state = .metaArgs }
            } else if case .argDQuote = state, c == 0x22 { state = .metaArgs }
            else if case .argBacktick = state, c == 0x60 { state = .metaArgs }
            return i + 1
        case .copyRest:
            // psql reads the data from the next line and the rest of this one after it: there must be nothing.
            if c == 0x0A { newline(at: i); state = .copyData; copyLine = []; return i + 1 }
            if !Self.isSpace(c) {
                report(line, L("text after COPY … FROM stdin on its line"))
                state = .copyData; copyLine = []
            }
            return i + 1
        case .copyData:
            if c == 0x0A {
                var l = copyLine
                if l.last == 0x0D { l.removeLast() }
                if l == [0x5C, 0x2E] { state = .normal; previous = 0x20 }      // \.
                newline(at: i)
                copyLine = []
                return i + 1
            }
            if copyLine.count < 3 { copyLine.append(c) }
            if c == 0x5C, let n = next {
                // COPY's text format writes a backslash only before one of these; anything else would be a psql
                // command if psql were not reading data here.
                if n == 0x2E && copyLine.count == 1 { return i + 1 }
                let escapes: [UInt8] = Array("N\\tnrbfvx01234567.".utf8)
                if !escapes.contains(n) { report(line, L("a backslash in COPY data that is not a COPY escape")) }
                if copyLine.count < 3 { copyLine.append(n) }
                return i + 2
            }
            return i + 1
        }
    }

    private mutating func advance(_ c: UInt8, at i: Int) {
        if c == 0x0A { newline(at: i) }
        beforePrevious = previous
        previous = c
    }

    private mutating func pushStatement(_ c: UInt8) {
        if statement.isEmpty { statementLine = line }
        guard statement.count < 4096 else { return }
        if c == 0x20 && (statement.isEmpty || statement.last == 0x20) { return }
        statement.append(c)
    }

    /// A word of SQL text ended: psql's count of BEGIN … END inside CREATE FUNCTION / PROCEDURE.
    private mutating func endWord() {
        guard !word.isEmpty else { return }
        defer { word = [] }
        guard let first = word.first, !(first >= 0x30 && first <= 0x39) else { return }
        if wordLetters.count < 4 { wordLetters.append(first) }
        let w = String(decoding: word, as: UTF8.self)
        if w == "BEGIN" || w == "CASE" {
            let l = wordLetters + [0, 0, 0, 0]
            let routine = l[0] == 0x43 && (l[1] == 0x46 || l[1] == 0x50 || (l[1] == 0x4F && l[2] == 0x52 && (l[3] == 0x46 || l[3] == 0x50)))
            if routine && parenDepth == 0 { beginDepth += 1 }
        } else if w == "END", beginDepth > 0 {
            beginDepth -= 1
        }
    }

    /// The statement ended at a `;`. Returns whether it was `COPY … FROM STDIN` (data follows).
    private mutating func endStatement() -> Bool {
        endWord()
        let text = String(decoding: statement, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        let copy = text.hasPrefix("COPY ") && text.contains(" FROM STDIN")
        if mentionsStrings {
            // pg_dump writes `SET standard_conforming_strings = on;`: that, and nothing else, keeps psql's reading.
            let f = String(decoding: full.filter { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " ;"))
            let ok = full.count < 256 && ["SET STANDARD_CONFORMING_STRINGS = ON", "SET STANDARD_CONFORMING_STRINGS TO ON",
                                         "SET STANDARD_CONFORMING_STRINGS = 'ON'", "SET STANDARD_CONFORMING_STRINGS TO 'ON'",
                                         "SET SESSION STANDARD_CONFORMING_STRINGS = ON", "SET SESSION STANDARD_CONFORMING_STRINGS TO ON"].contains(f)
            if !ok { report(statementLine, L("a change of standard_conforming_strings")) }
        }
        if mentionsEncoding && mentionsUnsafeEncoding { report(statementLine, L("a client encoding that psql reads differently")) }
        statement = []; full = []; window = []
        mentionsStrings = false; mentionsEncoding = false; mentionsUnsafeEncoding = false
        parenDepth = 0; beginDepth = 0; wordLetters = []
        return copy
    }

    private mutating func finish() {
        switch state {
        case .metaName, .metaArgs, .argQuote, .argDQuote, .argBacktick:
            if case .metaName = state, metaName.isEmpty { report(metaLine, "\\"); return }
            finishMeta(wholeLine: true)
        default:
            if !statement.isEmpty || mentionsStrings { _ = endStatement() }
        }
    }

    // MARK: commands

    private mutating func report(_ line: Int, _ command: String) {
        guard result.findings.count < limit else { return }
        result.findings.append(Finding(line: line, command: command))
    }

    /// Decides about the meta-command just read (`metaName`, `metaArgs`); `wholeLine` when its line ended with it.
    private mutating func finishMeta(wholeLine: Bool) {
        let name = String(decoding: metaName, as: UTF8.self)
        let args = String(decoding: metaArgs, as: UTF8.self)
        defer { metaName = []; metaArgs = []; metaBacktick = false }
        guard Self.allowed.contains(name) else { return report(metaLine, "\\" + name) }
        if metaBacktick { return report(metaLine, "\\" + name + " `…`") }
        if name == "connect" || name == "c", !Self.connectStaysHere(args) {
            return report(metaLine, "\\" + name + " " + L("(another server)"))
        }
        if name == "encoding", Self.unsafeEncodings.contains(where: { args.uppercased().contains($0) }) {
            return report(metaLine, "\\encoding " + args.trimmingCharacters(in: .whitespaces))
        }
        if (name == "restrict" || name == "unrestrict") && metaAtLineStart && wholeLine && Self.splitArgs(args).count == 1 {
            result.restrictLines.append(metaLine)
        } else {
            result.otherCommands = true
        }
    }

    /// `\connect` that goes to another database of the same server: a database name and at most a user, or
    /// pg_dumpall's `-reuse-previous=on "dbname='name'"`. A host, a port, a connection string with any other key, or
    /// a variable (which an earlier \set could have pointed anywhere) is not.
    static func connectStaysHere(_ args: String) -> Bool {
        var words = splitArgs(args)
        if let f = words.first, f.lowercased().hasPrefix("-reuse-previous") { words.removeFirst() }
        guard words.count <= 2 else { return false }
        for (n, w) in words.enumerated() {
            if w.hasPrefix(":") || w.contains("://") { return false }
            if w.contains("=") {
                // Only "dbname=…" as the first word, nothing else in it.
                guard n == 0 else { return false }
                let pairs = w.split(whereSeparator: { $0 == " " }).map(String.init)
                guard pairs.count == 1, pairs[0].lowercased().hasPrefix("dbname=") else { return false }
            }
        }
        return true
    }

    /// psql's arguments: words split at spaces, '…' and "…" kept together (quotes removed).
    static func splitArgs(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character?, any = false
        for ch in s {
            if let q = quote {
                if ch == q { quote = nil } else { cur.append(ch) }
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; any = true; continue }
            if ch.isWhitespace {
                if !cur.isEmpty || any { out.append(cur) }
                cur = ""; any = false
                continue
            }
            cur.append(ch)
        }
        if !cur.isEmpty || any { out.append(cur) }
        return out
    }
}

/// Copies a file to a tool's standard input with some whole lines left out (as empty lines, so line numbers in the
/// tool's messages stay those of the file) and text put in front of the first line.
struct LineFilter {
    let drop: Set<Int>
    var prefix: [UInt8]
    private var line = 1
    private var dropping: Bool

    init(drop: Set<Int>, prefix: String = "") {
        self.drop = drop
        self.prefix = Array(prefix.utf8)
        dropping = drop.contains(1)
    }

    mutating func pass(_ block: Data) -> Data {
        var out = Data()
        if !prefix.isEmpty { out.append(contentsOf: prefix); prefix = [] }
        if drop.isEmpty { out.append(block); return out }
        var from = block.startIndex
        for i in block.indices where block[i] == 0x0A {
            if !dropping { out.append(block[from..<i]) }
            out.append(0x0A)
            line += 1
            dropping = drop.contains(line)
            from = i + 1
        }
        if !dropping && from < block.endIndex { out.append(block[from..<block.endIndex]) }
        return out
    }
}
