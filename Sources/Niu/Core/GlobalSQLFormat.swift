import Foundation

/// Format (⌘I) and Compact (⇧⌘I) in the Global SQL editor (MECHANICS.md, "Global SQL"): each block's body in the SQL
/// of the database it runs on (MongoDB bodies are left as they are), the local blocks and the final statements in
/// SQLite's, and the `WITH` laid out one block per line. Pure (the self-test checks it).
enum GlobalSQLFormat {
    struct Edit: Equatable {
        /// The range of the text to replace, and what goes there.
        var range: NSRange
        var text: String
        /// A part that could not be formatted without changing it, left as it is.
        var note: String?
    }

    static var keptNote: String { L("A part could not be formatted without changing it: it was left as it is.") }

    /// What Format changes: the selection (a part of one block's body or of one final statement, or the whole
    /// statements it holds), else the statement under the cursor. Nil: nothing to change.
    static func edit(_ text: String, selection: NSRange, rules: (String) -> GlobalSQLParser.Rules?, compact: Bool,
                     indent: String) -> Edit? {
        let ns = text as NSString
        let sc = GlobalSQLParser.script(text, rules: rules)
        var kept = false
        func done(_ range: NSRange, _ new: String) -> Edit? {
            let old = ns.substring(with: range)
            guard new != old else { return kept ? Edit(range: range, text: old, note: keptNote) : nil }
            return Edit(range: range, text: new, note: kept ? keptNote : nil)
        }
        if selection.length > 0, NSMaxRange(selection) <= ns.length {
            let selEnd = NSMaxRange(selection)
            // Inside one block's body: that text, in the block's SQL.
            for q in sc.statements where q.holdsBlocks {
                for b in q.blocks where selection.location >= b.bodyStart && selEnd <= b.bodyStart + b.body.utf16.count {
                    guard let d = dialect(b, rules) else { return nil }
                    return piece(ns, selection, d, compact, indent, &kept).flatMap { done($0.0, $0.1) }
                }
            }
            // Whole statements.
            let inside = sc.statements.filter { selection.location <= $0.start && $0.end <= selEnd }
            if let first = inside.first, let last = inside.last {
                let range = NSRange(location: first.start, length: last.end - first.start)
                var out = ns.substring(with: range)
                for q in inside.reversed() {
                    let r = NSRange(location: q.start, length: q.end - q.start)
                    let new = statement(ns, q, rules, compact, indent, &kept)
                    out = (out as NSString).replacingCharacters(in: NSRange(location: r.location - range.location, length: r.length), with: new)
                }
                return done(range, out)
            }
            // Inside one final statement: that text, as SQLite.
            if sc.statements.contains(where: { selection.location >= $0.finalStart && selEnd <= $0.end }) {
                return piece(ns, selection, .sqlite, compact, indent, &kept).flatMap { done($0.0, $0.1) }
            }
            return nil
        }
        guard let q = sc.statement(at: selection.location) else { return nil }
        let range = NSRange(location: q.start, length: q.end - q.start)
        return done(range, statement(ns, q, rules, compact, indent, &kept))
    }

    /// The SQL a block's body is read in; nil for MongoDB (left as it is).
    private static func dialect(_ b: GlobalSQLQuery.Block, _ rules: (String) -> GlobalSQLParser.Rules?) -> SQLDialect? {
        guard let a = b.alias else { return .sqlite }
        switch rules(a) ?? .sql(.sqlite) {
        case .sql(let d): return d
        case .mongo, .graphql: return nil
        }
    }

    /// The selected text formatted, its own leading and trailing whitespace kept.
    private static func piece(_ ns: NSString, _ range: NSRange, _ d: SQLDialect, _ compact: Bool, _ indent: String,
                              _ kept: inout Bool) -> (NSRange, String)? {
        let original = ns.substring(with: range)
        let core = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty, let inner = (original as NSString).range(of: core).nilIfNotFound else { return nil }
        let r = NSRange(location: range.location + inner.location, length: inner.length)
        return (r, sql(core, d, compact, indent, &kept))
    }

    /// `core` formatted in `d`; itself when the result would not be the same statement.
    private static func sql(_ core: String, _ d: SQLDialect, _ compact: Bool, _ indent: String, _ kept: inout Bool) -> String {
        let f = SQLFormatter.format(core, dialect: d, options: .init(indent: indent, compact: compact))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard SQLFormatter.sameTokens(core, f, dialect: d) else { kept = true; return core }
        return f
    }

    /// One statement, from its start to its end: for the group's first, the `WITH` one block per line and each
    /// body indented inside its parentheses, then the final statement. Blank space between the parts is only
    /// replaced where there is nothing else (a comment there keeps the space around it).
    private static func statement(_ ns: NSString, _ q: GlobalSQLQuery, _ rules: (String) -> GlobalSQLParser.Rules?,
                                  _ compact: Bool, _ indent: String, _ kept: inout Bool) -> String {
        var edits: [(NSRange, String)] = []
        let finalRange = NSRange(location: q.finalStart, length: q.end - q.finalStart)
        if finalRange.length > 0 { edits.append((finalRange, sql(ns.substring(with: finalRange), .sqlite, compact, indent, &kept))) }
        if q.holdsBlocks {
            func gap(_ a: Int, _ b: Int, _ with: String) {
                guard b >= a else { return }
                let r = NSRange(location: a, length: b - a)
                let t = ns.substring(with: r)
                if t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { edits.append((r, with)) }
            }
            func commaGap(_ a: Int, _ b: Int) {
                guard b >= a else { return }
                let r = NSRange(location: a, length: b - a)
                if ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines) == "," {
                    edits.append((r, compact ? ", " : ",\n" + indent))
                }
            }
            if let first = q.blocks.first { gap(q.withEnd, first.start, compact ? " " : "\n" + indent) }
            for (k, b) in q.blocks.enumerated() {
                let body = NSRange(location: b.bodyStart, length: b.body.utf16.count)
                if let d = dialect(b, rules) {
                    let core = b.body.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !core.isEmpty {
                        let f = sql(core, d, compact, indent, &kept)
                        if compact {
                            edits.append((body, f))
                        } else {
                            let pad = indent + indent
                            let indented = f.components(separatedBy: "\n").map { $0.isEmpty ? $0 : pad + $0 }.joined(separator: "\n")
                            // Indenting must not change the statement (a line break inside a string would).
                            let lines = SQLFormatter.sameTokens(core, indented, dialect: d) ? indented : f
                            edits.append((body, "\n" + lines + "\n" + indent))
                        }
                    }
                }
                let close = b.bodyStart + b.body.utf16.count + 1
                if k + 1 < q.blocks.count { commaGap(close, q.blocks[k + 1].start) }
            }
            gap(q.blocksEnd, q.finalStart, compact ? " " : "\n")
        }
        var out = ns.substring(with: NSRange(location: q.start, length: q.end - q.start))
        for (r, t) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            out = (out as NSString).replacingCharacters(in: NSRange(location: r.location - q.start, length: r.length), with: t)
        }
        return out
    }
}
