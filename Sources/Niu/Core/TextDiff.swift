import Foundation

/// Which parts of a value changed between its old and new text, for the review lists (the MongoDB review panel and
/// Review Changes): only the characters or words that differ are emphasised, the rest is plain. Pure: tested offline.
///
/// Texts are compared by grapheme clusters (what reads as one character: "é" written either way, a flag, a family
/// emoji), never by UTF-16 units or scalars, so a highlight never cuts a character in two. The common start and end
/// are trimmed character by character (`customer_entity` → `customee_entity` marks just `r` / `e`); what is left in
/// between is compared word by word (runs of letters, digits and `_`, runs of spaces, any other character alone) with
/// a longest common subsequence, so one changed word inside a sentence is emphasised alone. A middle too large to
/// compare that way (more than `maxCells` word pairs) is one change.
///
/// Values that have little in common are shown as replaced whole (`isWhole`): less than `minShared` of the longer
/// one unchanged, or more than `maxRuns` separate changes with less than `fragmentedShared` unchanged, or `NULL` /
/// `DEFAULT` / `null` on either side, or a value that looks binary (control characters, U+FFFD, a long hex blob).
/// Long texts are cut around the changes (`clip`), with `elided` segments where text was left out.
enum TextDiff {
    enum Kind: Equatable, Sendable { case same, removed, added, elided }

    struct Segment: Equatable, Sendable {
        var kind: Kind
        var text: String
        init(_ kind: Kind, _ text: String) { self.kind = kind; self.text = text }
    }

    struct Result: Equatable, Sendable {
        /// The old text: `same` and `removed` parts (and `elided` where it was cut).
        var before: [Segment]
        /// The new text: `same` and `added` parts (and `elided` where it was cut).
        var after: [Segment]
        var changed: Bool { before.contains { $0.kind == .removed } || after.contains { $0.kind == .added } }
    }

    /// Word pairs compared at most (the table of the longest common subsequence).
    static let maxCells = 40_000
    /// Share of the longer value that must stay unchanged for the change to be shown character by character.
    static let minShared = 0.5
    /// More separate changes than this, with less than `fragmentedShared` unchanged: replaced whole.
    static let maxRuns = 3
    static let fragmentedShared = 0.8
    /// Values that stand for no value: never compared character by character.
    static let wholeValues: Set<String> = ["NULL", "DEFAULT", "null"]
    /// What `elided` segments read.
    static let ellipsis = "…"

    /// The two texts as segments. `limit`: characters shown per side at most (0: no cut); `context`: unchanged characters
    /// kept on each side of a change when cutting.
    static func diff(_ a: String, _ b: String, limit: Int = 160, context: Int = 24) -> Result {
        let ca = Array(a), cb = Array(b)
        var p = 0
        while p < ca.count, p < cb.count, ca[p] == cb[p] { p += 1 }
        var s = 0
        while s < ca.count - p, s < cb.count - p, ca[ca.count - 1 - s] == cb[cb.count - 1 - s] { s += 1 }
        let prefix = String(ca[0..<p]), suffix = String(ca[(ca.count - s)...])
        let midA = String(ca[p..<(ca.count - s)]), midB = String(cb[p..<(cb.count - s)])

        var before: [Segment] = [], after: [Segment] = []
        if !prefix.isEmpty { before.append(Segment(.same, prefix)); after.append(Segment(.same, prefix)) }
        let ta = tokens(midA), tb = tokens(midB)
        if !ta.isEmpty || !tb.isEmpty {
            if ta.isEmpty || tb.isEmpty || ta.count * tb.count > maxCells {
                if !midA.isEmpty { before.append(Segment(.removed, midA)) }
                if !midB.isEmpty { after.append(Segment(.added, midB)) }
            } else {
                let (x, y) = lcs(ta, tb)
                before += x; after += y
            }
        }
        if !suffix.isEmpty { before.append(Segment(.same, suffix)); after.append(Segment(.same, suffix)) }
        var r = Result(before: merged(before), after: merged(after))
        if r.changed && isWhole(a, b, r) {
            r = Result(before: a.isEmpty ? [] : [Segment(.removed, a)], after: b.isEmpty ? [] : [Segment(.added, b)])
        }
        guard limit > 0 else { return r }
        return Result(before: clip(r.before, limit: limit, context: context), after: clip(r.after, limit: limit, context: context))
    }

    /// Whether a change is better shown as the whole value replaced (see the type's comment).
    static func isWhole(_ a: String, _ b: String, _ r: Result) -> Bool {
        if wholeValues.contains(a) || wholeValues.contains(b) || looksBinary(a) || looksBinary(b) { return true }
        let longer = max(a.count, b.count)
        guard longer > 0 else { return false }
        let shared = Double(r.before.filter { $0.kind == .same }.reduce(0) { $0 + $1.text.count }) / Double(longer)
        let runs = max(r.before.filter { $0.kind == .removed }.count, r.after.filter { $0.kind == .added }.count)
        return shared < minShared || (runs > maxRuns && shared < fragmentedShared)
    }

    /// Control characters (other than the `↵` / `⇥` of `oneLine`), the replacement character, or a hex blob
    /// (`\x…`, `0x…`, `X'…'` with at least 16 digits).
    static func looksBinary(_ s: String) -> Bool {
        if s.unicodeScalars.contains(where: { ($0.value < 0x20 && $0 != "\n" && $0 != "\t" && $0 != "\r") || $0.value == 0x7F || $0 == "\u{FFFD}" }) { return true }
        var body = Substring(s)
        if body.hasPrefix("\\x") || body.hasPrefix("0x") { body = body.dropFirst(2) }
        else if body.hasPrefix("X'") && body.hasSuffix("'") && body.count >= 3 { body = body.dropFirst(2).dropLast() }
        else { return false }
        return body.count >= 16 && body.allSatisfy(\.isHexDigit)
    }

    /// Letters, digits and `_` in runs; spaces in runs; anything else alone.
    static func tokens(_ s: String) -> [String] {
        var out: [String] = []
        var run = "", runKind = 0   // 1 word, 2 space
        func kind(_ c: Character) -> Int { c.isLetter || c.isNumber || c == "_" ? 1 : c.isWhitespace ? 2 : 0 }
        for c in s {
            let k = kind(c)
            if k != 0 && k == runKind { run.append(c); continue }
            if !run.isEmpty { out.append(run); run = "" }
            if k == 0 { out.append(String(c)); runKind = 0 } else { run = String(c); runKind = k }
        }
        if !run.isEmpty { out.append(run) }
        return out
    }

    /// Longest common subsequence of two token lists, as same / removed and same / added segments.
    private static func lcs(_ a: [String], _ b: [String]) -> ([Segment], [Segment]) {
        let n = a.count, m = b.count
        // Lengths of the common subsequence of a[i...] and b[j...], one row per i.
        var t = [Int](repeating: 0, count: (n + 1) * (m + 1))
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                t[i * (m + 1) + j] = a[i] == b[j] ? t[(i + 1) * (m + 1) + j + 1] + 1 : max(t[(i + 1) * (m + 1) + j], t[i * (m + 1) + j + 1])
            }
        }
        var x: [Segment] = [], y: [Segment] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                x.append(Segment(.same, a[i])); y.append(Segment(.same, b[j])); i += 1; j += 1
            } else if j < m, i == n || t[i * (m + 1) + j + 1] >= t[(i + 1) * (m + 1) + j] {
                y.append(Segment(.added, b[j])); j += 1
            } else {
                x.append(Segment(.removed, a[i])); i += 1
            }
        }
        return (x, y)
    }

    /// Neighbouring segments of one kind joined.
    static func merged(_ list: [Segment]) -> [Segment] {
        var out: [Segment] = []
        for s in list where !s.text.isEmpty {
            if let last = out.last, last.kind == s.kind { out[out.count - 1].text += s.text } else { out.append(s) }
        }
        return out
    }

    /// One side cut to about `limit` characters around its changes: an unchanged start keeps its last `context`
    /// characters, an unchanged stretch between changes its first and last `context`, a change at most `limit`
    /// characters; past `limit` the rest is left out. Each cut is an `elided` segment.
    static func clip(_ list: [Segment], limit: Int, context: Int) -> [Segment] {
        let total = list.reduce(0) { $0 + $1.text.count }
        guard total > limit else { return list }
        var out: [Segment] = []
        let firstChange = list.firstIndex { $0.kind != .same }
        let lastChange = list.lastIndex { $0.kind != .same }
        for (i, s) in list.enumerated() {
            let chars = Array(s.text)
            switch s.kind {
            case .same where firstChange == nil:
                out.append(Segment(.same, String(chars.prefix(limit))))
            case .same where i < firstChange!:
                if chars.count > context { out.append(Segment(.elided, ellipsis)); out.append(Segment(.same, String(chars.suffix(context)))) }
                else { out.append(s) }
            case .same where i > lastChange!:
                out.append(Segment(.same, String(chars.prefix(context))))
                if chars.count > context { out.append(Segment(.elided, ellipsis)) }
            case .same:
                if chars.count > 2 * context + 1 {
                    out.append(Segment(.same, String(chars.prefix(context))))
                    out.append(Segment(.elided, ellipsis))
                    out.append(Segment(.same, String(chars.suffix(context))))
                } else { out.append(s) }
            default:
                if chars.count > limit { out.append(Segment(s.kind, String(chars.prefix(limit)))); out.append(Segment(.elided, ellipsis)) }
                else { out.append(s) }
            }
        }
        // Still too long (many changes): everything after `limit` characters goes.
        var shown = 0, cut: [Segment] = []
        for s in out {
            if s.kind == .elided { if cut.last?.kind != .elided { cut.append(s) }; continue }
            let room = limit - shown
            if room <= 0 { if cut.last?.kind != .elided { cut.append(Segment(.elided, ellipsis)) }; break }
            if s.text.count > room {
                cut.append(Segment(s.kind, String(s.text.prefix(room))))
                cut.append(Segment(.elided, ellipsis))
                break
            }
            cut.append(s)
            shown += s.text.count
        }
        if firstChange == nil, cut.last?.kind != .elided { cut.append(Segment(.elided, ellipsis)) }
        return merged(cut)
    }

    /// A value on one line, as review lists show it: line breaks as `↵`, tabs as `⇥`.
    static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "↵").replacingOccurrences(of: "\n", with: "↵")
            .replacingOccurrences(of: "\r", with: "↵").replacingOccurrences(of: "\t", with: "⇥")
    }
}
