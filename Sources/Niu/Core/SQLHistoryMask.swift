import Foundation

/// Takes passwords out of SQL before the query history keeps it (on disk and on screen). A pure function: the same
/// text always gives the same result, and masking a masked text changes nothing.
///
/// What it replaces with `********` (quotes kept, so the statement still reads as SQL):
/// - every quoted value after a word that introduces a secret, up to the end of that statement: `PASSWORD`, `PASSWD`,
///   `PWD`, `IDENTIFIED`, `SECRET`, and words that contain one of them (`MASTER_PASSWORD`, `old_password`, `api_secret`,
///   a quoted column `"password"`). That covers `CREATE/ALTER USER|ROLE … PASSWORD '…'`, `IDENTIFIED BY '…'`,
///   `SET PASSWORD … = '…'`, SQL Server `WITH PASSWORD = N'…'`, `OPTIONS (password '…')`, `SECRET = '…'`; single,
///   double and dollar quotes alike;
/// - anywhere (literals, comments, plain text): the value of `password=…`, `pwd: …`, `"password": "…"` (connection
///   strings, ODBC, JSON) and the password of a URL `scheme://user:password@host`.
/// When a secret word sits where the scanner cannot be sure how the server reads the text (inside a literal that is not
/// a connection string, in a `--x` comment that MySQL would run as code), everything from that word to the end is
/// masked: it masks too much rather than too little.
enum SQLHistoryMask {
    static let placeholder = "********"

    static func mask(_ sql: String) -> String { masked(sql).text }

    /// The masked text, the values it hid (to scrub them from an error message that quotes them) and whether the
    /// end of the text was hidden whole.
    static func masked(_ sql: String) -> (text: String, hidden: [String], truncated: Bool) {
        let u = Array(sql.utf16)
        let n = u.count
        var out: [UInt16] = []
        out.reserveCapacity(n)
        var hidden: [String] = []
        var armed = false
        /// The first place the scanner could not read for certain: (index in `out`, index in `u`).
        var unsure: (out: Int, raw: Int)?
        let ph = Array(placeholder.utf16)

        /// Copies u[a..<b], masked, and reports a secret word that is not the key of a value when `strict`.
        func inline(_ a: Int, _ b: Int, strict: Bool, bare: Bool = true) {
            guard b > a else { return }
            let r = maskInline(u, a, b, bare: bare)
            if strict, unsure == nil, let s = r.stray { unsure = (out.count + s.outOffset, s.raw) }
            out += r.text
            hidden += r.hidden
        }
        /// Plain SQL between quotes and comments: its secret words arm the statement.
        func plain(_ a: Int, _ b: Int) {
            guard b > a else { return }
            var k = a
            while k < b {
                if isKeyUnit(u[k]) && (k == a || !isKeyUnit(u[k - 1])) {
                    let s = k
                    while k < b && isKeyUnit(u[k]) { k += 1 }
                    if isSecretWord(Array(u[s..<k])) { armed = true }
                } else { k += 1 }
            }
            // `password = x` in plain SQL compares with a column or calls a function: only literals are values there.
            inline(a, b, strict: false, bare: false)
        }

        var i = 0
        var run = 0   // start of the plain text not copied yet
        while i < n {
            let c = u[i]
            // -- comment: certain when a space or control character follows (every engine); MySQL runs `--x` as code.
            if c == 45, i + 1 < n, u[i + 1] == 45 {
                plain(run, i)
                let s = i
                while i < n && u[i] != 10 { i += 1 }
                let certain = s + 2 >= n || u[s + 2] <= 32
                inline(s, i, strict: !certain)
                run = i
                continue
            }
            // /* comment */, but not MySQL's /*! … */, whose text runs (it stays plain text).
            if c == 47, i + 1 < n, u[i + 1] == 42, !(i + 2 < n && u[i + 2] == 33) {
                plain(run, i)
                let s = i
                i += 2
                while i + 1 < n && !(u[i] == 42 && u[i + 1] == 47) { i += 1 }
                i = min(n, i + 2)
                inline(s, i, strict: false)
                run = i
                continue
            }
            if c == 39 || c == 34 || c == 96 {   // ' " `
                plain(run, i)
                let q = c
                var j = i + 1
                var closed = false
                while j < n {
                    if u[j] == 92 && q != 96 { j += 2; continue }   // backslash escapes (MySQL); elsewhere it only masks more
                    if u[j] == q {
                        if j + 1 < n && u[j + 1] == q { j += 2; continue }
                        closed = true; break
                    }
                    j += 1
                }
                let end = min(j, n)
                if q != 96 && armed {
                    out.append(q); out += ph; if closed { out.append(q) }
                    hidden.append(String(decoding: u[(i + 1)..<end], as: UTF16.self))
                } else if (q == 96 || q == 34) && isSecretWord(Array(u[(i + 1)..<end])) {
                    // A quoted identifier naming a secret column: what follows it in the statement is masked.
                    armed = true
                    out += u[i..<(closed ? end + 1 : end)]
                } else {
                    out.append(q)
                    inline(i + 1, end, strict: q != 96)
                    if closed { out.append(q) }
                }
                i = closed ? end + 1 : n
                run = i
                continue
            }
            if c == 36, i == 0 || !isWordUnit(u[i - 1]) {   // $tag$ … $tag$
                var j = i + 1
                while j < n && isWordUnit(u[j]) && u[j] != 36 { j += 1 }
                if j < n && u[j] == 36 {
                    plain(run, i)
                    let tag = Array(u[i...j])
                    var k = j + 1, found = -1
                    while k + tag.count <= n {
                        if Array(u[k..<(k + tag.count)]) == tag { found = k; break }
                        k += 1
                    }
                    let contentEnd = found >= 0 ? found : n
                    out += tag
                    if armed {
                        out += ph
                        hidden.append(String(decoding: u[(j + 1)..<contentEnd], as: UTF16.self))
                    } else { inline(j + 1, contentEnd, strict: true) }
                    if found >= 0 { out += tag }
                    i = found >= 0 ? found + tag.count : n
                    run = i
                    continue
                }
            }
            if c == 59 {   // ; ends the statement
                plain(run, i)
                out.append(c)
                armed = false
                i += 1
                run = i
                continue
            }
            i += 1
        }
        plain(run, n)
        hidden = hidden.filter { !$0.isEmpty && $0 != placeholder }
        if let h = unsure {
            hidden.append(String(decoding: u[h.raw...], as: UTF16.self))
            return (String(decoding: out[..<h.out], as: UTF16.self) + placeholder, hidden, true)
        }
        return (String(decoding: out, as: UTF16.self), hidden, false)
    }

    /// An error message about `sql`, with what `mask` hid in `sql` hidden here too (servers quote the text near an
    /// error). When the end of the statement was hidden whole, so is the message.
    static func maskError(_ message: String, of sql: String) -> String {
        let m = masked(sql)
        if m.truncated { return L("(The message is hidden: the statement held a password.)") }
        var out = mask(message)
        for v in m.hidden.sorted(by: { $0.count > $1.count }) { out = out.replacingOccurrences(of: v, with: placeholder) }
        return out
    }

    /// Whether `sql` holds something `mask` would hide (the save sheet of a query warns about it).
    static func looksSecret(_ sql: String) -> Bool { mask(sql) != sql }

    /// A word that introduces a secret.
    static func isSecretWord(_ w: [UInt16]) -> Bool {
        guard !w.isEmpty, w.count <= 64 else { return false }
        let s = String(decoding: w, as: UTF16.self).uppercased()
        if s.contains("PASSWORD") || s.contains("PASSWD") || s.contains("SECRET") { return true }
        return s == "PWD" || s.hasSuffix("_PWD") || s.hasPrefix("PWD_") || s == "IDENTIFIED"
    }

    // MARK: - pieces

    private static func isWordUnit(_ c: UInt16) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c >= 0x80
    }

    private static func isKeyUnit(_ c: UInt16) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95
    }

    /// Masks `key=value` pairs and URL passwords in u[a..<b]. `stray`: the first secret word that is not the key of a
    /// value (its place in the result, and in `u`).
    private static func maskInline(_ u: [UInt16], _ a: Int, _ b: Int, bare: Bool) -> (text: [UInt16], stray: (outOffset: Int, raw: Int)?, hidden: [String]) {
        var out: [UInt16] = []
        out.reserveCapacity(b - a)
        var hidden: [String] = []
        var stray: (outOffset: Int, raw: Int)?
        let ph = Array(placeholder.utf16)
        var i = a
        while i < b {
            let c = u[i]
            // scheme://user:password@host — the password ends at the last @ before the address ends.
            if c == 58, i + 2 < b, u[i + 1] == 47, u[i + 2] == 47, i > a, isSchemeUnit(u[i - 1]) {
                var j = i + 3
                while j < b && !isURLStop(u[j]) && u[j] != 58 && u[j] != 47 && u[j] != 64 { j += 1 }
                if j < b && u[j] == 58 {
                    var k = j + 1, at = -1
                    while k < b && !isURLStop(u[k]) { if u[k] == 64 { at = k }; k += 1 }
                    if at > j + 1 {
                        hidden.append(String(decoding: u[(j + 1)..<at], as: UTF16.self))
                        out += u[i...j]
                        out += ph
                        i = at
                        continue
                    }
                }
                out += u[i..<(i + 3)]
                i += 3
                continue
            }
            if isKeyUnit(c) && (i == a || !isKeyUnit(u[i - 1])) {
                var j = i
                while j < b && isKeyUnit(u[j]) { j += 1 }
                if isSecretWord(Array(u[i..<j])) {
                    if let v = valueRange(u, after: j, to: b, bare: bare) {
                        hidden.append(String(decoding: u[v], as: UTF16.self))
                        out += u[i..<v.lowerBound]
                        out += ph
                        i = v.upperBound
                        continue
                    }
                    if stray == nil { stray = (out.count, i) }
                }
                out += u[i..<j]
                i = j
                continue
            }
            out.append(c)
            i += 1
        }
        return (out, stray, hidden)
    }

    /// The value after a key that ends at `k`: `= v`, `: v`, `=> v`, `"key": "v"`; quoted, in braces or bare. Nil when
    /// no value follows (`PASSWORD 'x'` is left to the statement rule).
    private static func valueRange(_ u: [UInt16], after k: Int, to b: Int, bare: Bool) -> Range<Int>? {
        var j = k
        if j < b && (u[j] == 34 || u[j] == 39) { j += 1 }            // the closing quote of a JSON key
        while j < b && (u[j] == 32 || u[j] == 9) { j += 1 }
        guard j < b else { return nil }
        if u[j] == 61 {                                             // =  or =>
            j += 1
            if j < b && u[j] == 62 { j += 1 }
        } else if u[j] == 58 {                                      // :  (not the cast ::)
            if j + 1 < b && u[j + 1] == 58 { return nil }
            j += 1
        } else { return nil }
        while j < b && (u[j] == 32 || u[j] == 9) { j += 1 }
        guard j < b else { return nil }
        let open = u[j]
        if open == 34 || open == 39 {
            var e = j + 1
            while e < b && u[e] != open { e += 1 }
            return e > j + 1 ? (j + 1)..<e : nil
        }
        if open == 123 {                                            // {…} (ODBC)
            var e = j + 1
            while e < b && u[e] != 125 { e += 1 }
            return e > j + 1 ? (j + 1)..<e : nil
        }
        guard bare else { return nil }
        var e = j
        while e < b && !(u[e] <= 32 || u[e] == 59 || u[e] == 38 || u[e] == 44 || u[e] == 125 || u[e] == 41 || u[e] == 40
                         || u[e] == 39 || u[e] == 34) { e += 1 }
        return e > j ? j..<e : nil
    }

    private static func isSchemeUnit(_ c: UInt16) -> Bool { isKeyUnit(c) || c == 43 || c == 45 || c == 46 }

    private static func isURLStop(_ c: UInt16) -> Bool { c <= 32 || c == 39 || c == 34 || c == 96 || c == 41 || c == 59 }
}
