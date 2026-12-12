import Foundation
import SQLite3

/// Splits a SQL script into statements while it is read, a block at a time, so a file of any size is never held
/// whole. Knows each dialect's quotes and comments:
///
/// - PostgreSQL: `'…'` (quotes doubled; backslash escapes only in `E'…'`), `"…"`, `$tag$…$tag$`, `--` and nested
///   `/* */` comments.
/// - MySQL / MariaDB: `'…'` and `"…"` with backslash escapes, `` `…` ``, `-- ` and `#` comments, `/* */` (`/*!…*/`
///   counts as a statement: the server runs it), and `DELIMITER` lines.
/// - SQLite: `'…'`, `"…"`, `` `…` ``, `[…]`, `--`, `/* */`.
///
/// Statements keep the comments inside them (not those before them); ones made only of comments are dropped. A `-- niu:<word> …` line between
/// statements comes out as a directive (the sections of a Niu file). It is recognised by its shape, `-- `, one lowercase
/// word and `:` (`SQLDumpHeader.directiveMarkLength`), so files this app wrote under another name read the same way.
struct ScriptSplitter {
    enum Dialect: Sendable { case postgres, mysql, sqlite }

    enum Item: Equatable, Sendable {
        /// A statement without its delimiter, and the line it starts on (1-based).
        case statement(String, line: Int)
        case directive(String, line: Int)
    }

    let dialect: Dialect
    private var buf: [UInt8] = []
    private var pos = 0
    private var cur: [UInt8] = []
    private var line = 1
    private var stmtLine = 0
    private var hasContent = false
    /// Where the statement's first real character is in `cur` (comments and blank lines before it are not sent).
    private var contentStart = 0
    private var delimiter: [UInt8] = [59]   // ;

    private enum Mode: Equatable {
        case normal
        case quote(UInt8, backslash: Bool)
        case lineComment
        case blockComment(depth: Int)
        case dollar([UInt8])
    }
    private var mode = Mode.normal
    /// Bytes kept unread at the end of a block until more come (or the end): enough for a dollar tag, a DELIMITER line.
    private static let lookahead = 512

    init(dialect: Dialect) { self.dialect = dialect }

    mutating func feed(_ data: Data, into out: inout [Item]) {
        buf.append(contentsOf: data)
        scan(final: false, into: &out)
        if pos > 0 { buf.removeFirst(pos); pos = 0 }
    }

    mutating func finish(into out: inout [Item]) {
        scan(final: true, into: &out)
        buf.removeAll(); pos = 0
        endStatement(into: &out)
    }

    /// The line the splitter has reached (for "stopped at line …").
    var currentLine: Int { line }

    private func at(_ i: Int) -> UInt8? { i < buf.count ? buf[i] : nil }

    private func matches(_ word: [UInt8], at i: Int, caseInsensitive: Bool = false) -> Bool {
        guard i + word.count <= buf.count else { return false }
        for k in 0..<word.count {
            var b = buf[i + k]
            if caseInsensitive && b >= 97 && b <= 122 { b -= 32 }
            if b != word[k] { return false }
        }
        return true
    }

    private static func isIdent(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b >= 0x80
    }

    private mutating func take(_ n: Int) {
        for k in 0..<n {
            let b = buf[pos + k]
            if b == 10 { line += 1 }
            cur.append(b)
        }
        pos += n
    }

    private mutating func content() {
        if !hasContent { hasContent = true; stmtLine = line; contentStart = cur.count }
    }

    private mutating func endStatement(into out: inout [Item]) {
        if hasContent {
            // Leading comments and blank lines stay out of the text sent (the line number says where it starts).
            var s = String(decoding: cur[contentStart...], as: UTF8.self)
            while let last = s.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) { s.unicodeScalars.removeLast() }
            out.append(.statement(s, line: stmtLine))
        }
        cur.removeAll(keepingCapacity: true)
        hasContent = false
        stmtLine = 0
        contentStart = 0
    }

    static func sqliteComplete(_ text: [UInt8]) -> Bool {
        var t = text
        t += [59, 0]
        return t.withUnsafeBufferPointer { p in
            p.baseAddress!.withMemoryRebound(to: CChar.self, capacity: t.count) { sqlite3_complete($0) != 0 }
        }
    }

    private mutating func scan(final: Bool, into out: inout [Item]) {
        let stop = final ? buf.count : max(0, buf.count - Self.lookahead)
        while pos < stop {
            let c = buf[pos]
            switch mode {
            case .quote(let q, let backslash):
                if c == 92 && backslash { take(min(2, buf.count - pos)); continue }
                if c == q {
                    if at(pos + 1) == q { take(2); continue }
                    mode = .normal
                }
                take(1)
            case .lineComment:
                if c == 10 { mode = .normal }
                take(1)
            case .blockComment(let depth):
                if c == 42 && at(pos + 1) == 47 {
                    take(2)
                    mode = depth > 1 ? .blockComment(depth: depth - 1) : .normal
                } else if dialect == .postgres && c == 47 && at(pos + 1) == 42 {
                    take(2)
                    mode = .blockComment(depth: depth + 1)
                } else { take(1) }
            case .dollar(let tag):
                if c == 36 && matches(tag, at: pos) { take(tag.count); mode = .normal } else { take(1) }
            case .normal:
                // Between statements: directives and DELIMITER lines.
                if !hasContent {
                    if c == 45, let mark = SQLDumpHeader.directiveMarkLength(buf, at: pos) {
                        guard let nl = buf[pos...].firstIndex(of: 10) ?? (final ? buf.count : nil) else { return }
                        let text = String(decoding: buf[(pos + mark)..<nl], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                        out.append(.directive(text, line: line))
                        pos = min(nl + 1, buf.count)
                        if nl < buf.count { line += 1 }
                        cur.removeAll(keepingCapacity: true)
                        continue
                    }
                    if dialect == .mysql && (c == 68 || c == 100) && matches(Array("DELIMITER".utf8), at: pos, caseInsensitive: true),
                       let sp = at(pos + 9), sp == 32 || sp == 9 {
                        guard let nl = buf[pos...].firstIndex(of: 10) ?? (final ? buf.count : nil) else { return }
                        let word = String(decoding: buf[(pos + 10)..<nl], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                        if !word.isEmpty { delimiter = Array(word.utf8) }
                        pos = min(nl + 1, buf.count)
                        if nl < buf.count { line += 1 }
                        cur.removeAll(keepingCapacity: true)
                        continue
                    }
                }
                if matches(delimiter, at: pos) {
                    // SQLite: a `;` inside CREATE TRIGGER … BEGIN … END does not end it (sqlite3_complete decides,
                    // as the sqlite3 shell does).
                    if dialect == .sqlite && hasContent && !Self.sqliteComplete(cur) { content(); take(1); continue }
                    pos += delimiter.count
                    endStatement(into: &out)
                    continue
                }
                switch c {
                case 39:   // '
                    content()
                    var backslash = dialect == .mysql
                    if dialect == .postgres, let p = cur.last, (p == 69 || p == 101), cur.count < 2 || !Self.isIdent(cur[cur.count - 2]) { backslash = true }   // E'…'
                    mode = .quote(39, backslash: backslash); take(1)
                case 34:   // "
                    content(); mode = .quote(34, backslash: dialect == .mysql); take(1)
                case 96 where dialect != .postgres:   // `
                    content(); mode = .quote(96, backslash: false); take(1)
                case 91 where dialect == .sqlite:     // [
                    content(); mode = .quote(93, backslash: false); take(1)
                case 45 where at(pos + 1) == 45:      // --
                    if dialect == .mysql, let n = at(pos + 2), !(n == 32 || n == 9 || n == 10 || n == 13) { content(); take(1); break }
                    mode = .lineComment; take(2)
                case 35 where dialect == .mysql:      // #
                    mode = .lineComment; take(1)
                case 47 where at(pos + 1) == 42:      // /*
                    if dialect == .mysql && (at(pos + 2) == 33 || (at(pos + 2) == 77 && at(pos + 3) == 33)) { content() }
                    mode = .blockComment(depth: 1); take(2)
                case 36 where dialect == .postgres:   // $tag$
                    if let p = cur.last, Self.isIdent(p) { content(); take(1); break }
                    var j = pos + 1
                    while j < buf.count, Self.isIdent(buf[j]), buf[j] != 36 { j += 1 }
                    if j < buf.count, buf[j] == 36, !(pos + 1 < j && buf[pos + 1] >= 48 && buf[pos + 1] <= 57) {
                        let tag = Array(buf[pos...j])
                        content(); take(tag.count); mode = .dollar(tag)
                    } else { content(); take(1) }
                case 32, 9, 10, 13:
                    take(1)
                default:
                    content(); take(1)
                }
            }
        }
    }
}
