import Foundation

/// Who sent a statement. The log panel hides `.app` (the app's own metadata queries, keep-alive pings) by default.
enum QueryOrigin: String, Sendable {
    case user, app, mcp
}

/// One statement (or command) sent to a server, as the log keeps it: the text with its secrets masked and cut at
/// `QueryRecorder.textLimit` characters, never written to disk.
struct QueryLogEntry: Identifiable, Sendable, Equatable {
    /// Increasing within its connection's log.
    let id: Int
    let date: Date
    let duration: TimeInterval
    /// The database in use when it was sent (before it ran: a `USE` shows the database it left).
    let database: String
    let text: String
    /// `text` on one line, at most 300 characters, for the list.
    let preview: String
    let origin: QueryOrigin
    /// Rows returned (statements that return rows).
    let rows: Int?
    /// Rows changed (statements that change rows, when the server says).
    let affected: Int?
    /// The error, masked like the text.
    let error: String?
    var ok: Bool { error == nil }
}

/// One statement of the log of every connection: `id` increases across all of them.
struct ActivityEntry: Identifiable, Sendable, Equatable {
    let id: Int
    let connection: UUID
    let entry: QueryLogEntry
}

/// The statements sent on every connection, newest last, in memory only: what each connection's `QueryRecorder`
/// keeps, in one list, so what runs on a connection that is not open in the window (a client through MCP) can be
/// seen (the "Query Log of All Connections" window). Entries arrive masked and cut, as the recorder made them.
final class QueryActivity: @unchecked Sendable {   // every stored property is behind `lock`
    static let capacity = 5000
    static let shared = QueryActivity()

    private let lock = NSLock()
    private var entries: [ActivityEntry] = []
    private var nextID = 1
    private var notifyScheduled = false
    private var observers: [UUID: @MainActor @Sendable () -> Void] = [:]

    func append(_ connection: UUID, _ entry: QueryLogEntry) {
        let schedule: Bool = lock.withLock {
            entries.append(ActivityEntry(id: nextID, connection: connection, entry: entry))
            nextID += 1
            if entries.count > Self.capacity + 500 { entries.removeFirst(entries.count - Self.capacity) }
            if notifyScheduled { return false }
            notifyScheduled = true
            return true
        }
        if schedule { Task { @MainActor in self.fire() } }
    }

    /// Entries newer than `id`, oldest first (at most `capacity`).
    func entries(after id: Int) -> [ActivityEntry] {
        lock.withLock {
            guard let i = entries.firstIndex(where: { $0.id > id }) else { return [] }
            return Array(entries[max(i, entries.count - Self.capacity)...])
        }
    }

    func clear() { lock.withLock { entries.removeAll() } }

    func observe(_ token: UUID, _ f: @escaping @MainActor @Sendable () -> Void) {
        lock.withLock { observers[token] = f }
    }

    func stopObserving(_ token: UUID) { lock.withLock { observers[token] = nil } }

    private func fire() {
        let list: [@MainActor @Sendable () -> Void] = lock.withLock {
            notifyScheduled = false
            return Array(observers.values)
        }
        MainActor.assumeIsolated { for f in list { f() } }
    }
}

/// The statements sent on one connection, newest last, in memory only. One per connection id, shared by the
/// window's session and the MCP session of that connection, so the log shows both. Appended from the session queues,
/// read on the main actor; observers are called in a main-actor task, once for all the appends made before it runs.
final class QueryRecorder: @unchecked Sendable {   // every stored property is behind `lock`
    static let capacity = 5000
    static let textLimit = 10_000

    private let lock = NSLock()
    private var entries: [QueryLogEntry] = []
    private var nextID = 1
    private var notifyScheduled = false
    private var observers: [UUID: @MainActor @Sendable () -> Void] = [:]

    /// Whose log this is and the list of every connection's it also feeds; nil for a recorder that stands alone.
    private let connection: UUID?
    private let activity: QueryActivity?

    init(connection: UUID? = nil, activity: QueryActivity? = nil) {
        self.connection = connection
        self.activity = activity
    }

    private static let registry = LockedValue<[UUID: QueryRecorder]>([:])

    /// The log of a connection (made on first use, kept while the app runs).
    static func shared(for connection: UUID) -> QueryRecorder {
        registry.update { all in
            if let r = all[connection] { return r }
            let r = QueryRecorder(connection: connection, activity: .shared)
            all[connection] = r
            return r
        }
    }

    /// Records a statement. `secrets` come from `SecretMask` (the text is masked here, before anything is kept).
    func append(text raw: String, database: String, origin: QueryOrigin, started: Date, rows: Int?, affected: Int?, error: String?) {
        let masked = SecretMask.mask(raw)
        var text = masked.text
        if text.count > Self.textLimit {
            let more = text.count - Self.textLimit
            text = String(text.prefix(Self.textLimit)) + "\n… (\(more) more characters)"
        }
        let err = error.map { SecretMask.scrub($0, secrets: masked.secrets) }
        let preview = Self.oneLine(text)
        let duration = Date().timeIntervalSince(started)
        let (schedule, added): (Bool, QueryLogEntry) = lock.withLock {
            let e = QueryLogEntry(id: nextID, date: started, duration: duration, database: database, text: text, preview: preview,
                                  origin: origin, rows: rows, affected: affected, error: err)
            nextID += 1
            entries.append(e)
            // Trimmed in chunks so appending stays cheap.
            if entries.count > Self.capacity + 500 { entries.removeFirst(entries.count - Self.capacity) }
            if notifyScheduled { return (false, e) }
            notifyScheduled = true
            return (true, e)
        }
        if let connection, let activity { activity.append(connection, added) }
        if schedule { Task { @MainActor in self.fire() } }
    }

    /// Entries newer than `id`, oldest first (at most `capacity`).
    func entries(after id: Int) -> [QueryLogEntry] {
        lock.withLock {
            guard let i = entries.firstIndex(where: { $0.id > id }) else { return [] }
            return Array(entries[max(i, entries.count - Self.capacity)...])
        }
    }

    func clear() { lock.withLock { entries.removeAll() } }

    var count: Int { lock.withLock { entries.count } }

    func observe(_ token: UUID, _ f: @escaping @MainActor @Sendable () -> Void) {
        lock.withLock { observers[token] = f }
    }

    func stopObserving(_ token: UUID) { lock.withLock { observers[token] = nil } }

    private func fire() {
        let list: [@MainActor @Sendable () -> Void] = lock.withLock {
            notifyScheduled = false
            return Array(observers.values)
        }
        MainActor.assumeIsolated { for f in list { f() } }
    }

    static func oneLine(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(min(s.count, 300))
        var lastSpace = false
        for ch in s {
            if out.count >= 300 { out += "…"; break }
            if ch.isWhitespace {
                if !lastSpace && !out.isEmpty { out.append(" ") }
                lastSpace = true
            } else {
                out.append(ch); lastSpace = false
            }
        }
        return out
    }
}

/// Each driver's hook into the query log. Confined with its driver to the session queue: `DBSession` sets it up
/// before any work is queued and changes `origin` and `holdConnection` only on that queue.
final class QueryTap {
    var recorder: QueryRecorder?
    var origin: QueryOrigin = .app
    /// While set, a driver whose connection dropped fails instead of opening a new one by itself: the transaction
    /// `PendingApply` opened would be gone, and the statements after it would run outside it, one by one.
    var holdConnection = false
    /// While set, statements are not recorded one by one: a backup or restore sends thousands, and records one summary
    /// per phase instead (`note`).
    var muted = false

    /// What a round trip gave: rows returned, rows changed, or an error the server answered without failing the call
    /// (a Redis error reply).
    struct Outcome {
        var rows: Int? = nil
        var affected: Int? = nil
        var error: String? = nil
    }

    /// Runs `run` (one round trip with the server) and records it.
    func record<T>(_ text: @autoclosure () -> String, database: @autoclosure () -> String,
                   summary: (T) -> Outcome, _ run: () throws -> T) throws -> T {
        guard let recorder, !muted else { return try run() }
        let db = database()
        let started = Date()
        do {
            let value = try run()
            let s = summary(value)
            recorder.append(text: text(), database: db, origin: origin, started: started, rows: s.rows, affected: s.affected, error: s.error)
            return value
        } catch {
            recorder.append(text: text(), database: db, origin: origin, started: started, rows: nil, affected: nil, error: error.localizedDescription)
            throw error
        }
    }

    /// Records one entry that stands for many statements (a phase of a backup or restore), muted or not.
    func note(_ text: String, database: String, started: Date, rows: Int? = nil, affected: Int? = nil, error: String? = nil) {
        recorder?.append(text: text, database: database, origin: origin, started: started, rows: rows, affected: affected, error: error)
    }

    /// Rows returned and rows changed, added up over the statements of one SQL message.
    static func summary(_ results: [ResultSet]) -> Outcome {
        var o = Outcome()
        for r in results {
            if !r.columns.isEmpty { o.rows = (o.rows ?? 0) + r.rows.count }
            else if let n = r.affectedRows { o.affected = (o.affected ?? 0) + n }
        }
        return o
    }

    static func none(_: Void) -> Outcome { Outcome() }
}

// MARK: - Masking secrets

/// Takes passwords out of statements before the log keeps them.
///
/// SQL: once a word that introduces a secret appears outside quotes and comments (`PASSWORD`, `…_PASSWORD`,
/// `IDENTIFIED`, `SECRET`), every quoted value after it in the same statement is replaced by `'********'`, user and
/// host names included (masking too much is harmless). If such a word appears only where the scanner could not place
/// it (inside a literal, a MySQL `#` comment that hides a quote…), everything from that word to the end is masked.
/// Redis: the arguments of `AUTH`, `HELLO … AUTH`, `MIGRATE … AUTH/AUTH2`, `CONFIG SET requirepass|masterauth` and the
/// `>pass` / `<pass` / `#hash` rules of `ACL SETUSER`. MongoDB: `pwd` fields (see `MongoDriver`).
enum SecretMask {
    static let placeholder = "********"
    private static let triggers = ["password", "passwd", "identified", "secret"]

    static func mask(_ sql: String) -> (text: String, secrets: [String]) {
        guard triggers.contains(where: { sql.range(of: $0, options: .caseInsensitive) != nil }) else { return (sql, []) }
        let u = Array(sql.utf16)
        let n = u.count
        var out = [UInt16]()
        out.reserveCapacity(n)
        var secrets: [String] = []
        var armed = false
        /// Where, in `out`, the first trigger word seen inside an unmasked literal starts (and in `u`).
        var hidden: (out: Int, raw: Int)?
        var i = 0
        func emitMasked(open: [UInt16], close: [UInt16], from a: Int, to b: Int) {
            if b > a { secrets.append(String(decoding: u[a..<b], as: UTF16.self)) }
            out += open; out += Array(placeholder.utf16); out += close
        }
        func emitPlain(_ a: Int, _ b: Int) {
            if hidden == nil, let p = triggerWord(in: u, from: a, to: b) { hidden = (out.count + (p - a), p) }
            out += u[a..<b]
        }
        while i < n {
            let c = u[i]
            if c == 45, i + 1 < n, u[i + 1] == 45 {   // -- comment
                let s = i
                while i < n && u[i] != 10 { i += 1 }
                out += u[s..<i]; continue
            }
            if c == 47, i + 1 < n, u[i + 1] == 42 {   // /* comment */
                let s = i
                i += 2
                while i + 1 < n && !(u[i] == 42 && u[i + 1] == 47) { i += 1 }
                i = min(n, i + 2)
                out += u[s..<i]; continue
            }
            if c == 39 || c == 34 || c == 96 {        // ' " `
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
                if armed && q != 96 { emitMasked(open: [q], close: closed ? [q] : [], from: i + 1, to: end) }
                else { emitPlain(i, closed ? end + 1 : end) }
                i = closed ? end + 1 : n
                continue
            }
            if c == 36, i == 0 || !isWordUnit(u[i - 1]) {   // $tag$ … $tag$
                var j = i + 1
                while j < n && isWordUnit(u[j]) && u[j] != 36 { j += 1 }
                if j < n && u[j] == 36 {
                    let tag = Array(u[i...j])
                    var k = j + 1, found = -1
                    while k + tag.count <= n {
                        if Array(u[k..<(k + tag.count)]) == tag { found = k; break }
                        k += 1
                    }
                    let contentEnd = found >= 0 ? found : n
                    if armed { emitMasked(open: tag, close: found >= 0 ? tag : [], from: j + 1, to: contentEnd) }
                    else { emitPlain(i, found >= 0 ? found + tag.count : n) }
                    i = found >= 0 ? found + tag.count : n
                    continue
                }
            }
            if isWordUnit(c) {
                let s = i
                while i < n && isWordUnit(u[i]) { i += 1 }
                let w = String(decoding: u[s..<i], as: UTF16.self).uppercased()
                if w == "PASSWORD" || w == "PASSWD" || w.hasSuffix("_PASSWORD") || w == "IDENTIFIED" || w == "SECRET" { armed = true }
                out += u[s..<i]; continue
            }
            if c == 59 { armed = false }   // ; ends the statement
            out.append(c)
            i += 1
        }
        if let h = hidden {
            // A trigger word inside a literal (a connection string, or a quote the scanner read differently from the
            // server, like one in a MySQL `#` comment): everything from it to the end is masked.
            secrets.append(String(decoding: u[h.raw...], as: UTF16.self))
            return (String(decoding: out[..<h.out], as: UTF16.self) + placeholder, secrets)
        }
        return (String(decoding: out, as: UTF16.self), secrets)
    }

    private static func isWordUnit(_ c: UInt16) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c >= 0x80
    }

    /// First trigger word in u[a..<b] standing as a word of its own (`password=…` yes, `password_hash` no).
    private static func triggerWord(in u: [UInt16], from a: Int, to b: Int) -> Int? {
        func letter(_ c: UInt16) -> Bool { (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
        let words = triggers.map { Array($0.utf16) }
        var i = a
        while i < b {
            if !(i > a && letter(u[i - 1])) {
                for w in words where i + w.count <= b {
                    var match = true
                    for (k, ch) in w.enumerated() where (u[i + k] | 0x20) != ch { match = false; break }
                    if match && (i + w.count == b || !letter(u[i + w.count])) { return i }
                }
            }
            i += 1
        }
        return nil
    }

    /// Removes masked values from a server message (MySQL quotes the text near a syntax error).
    static func scrub(_ message: String, secrets: [String]) -> String {
        var m = message
        for s in secrets.sorted(by: { $0.count > $1.count }) where s.count >= 1 {
            m = m.replacingOccurrences(of: s, with: placeholder)
        }
        return m
    }

    /// A Redis command with its secret arguments masked.
    static func redis(_ args: [String]) -> [String] {
        guard let first = args.first?.uppercased() else { return args }
        var a = args
        func maskFrom(_ i: Int) { var k = i; while k < a.count { a[k] = placeholder; k += 1 } }
        switch first {
        case "AUTH": maskFrom(1)
        case "HELLO":
            if let i = a.firstIndex(where: { $0.uppercased() == "AUTH" }) { maskFrom(i + 1) }
        case "MIGRATE":
            if let i = a.firstIndex(where: { ["AUTH", "AUTH2"].contains($0.uppercased()) }) {
                let n = a[i].uppercased() == "AUTH2" ? 2 : 1
                for k in (i + 1)..<min(a.count, i + 1 + n) { a[k] = placeholder }
            }
        case "CONFIG":
            if a.count > 3, a[1].uppercased() == "SET" {
                var k = 2
                while k + 1 < a.count {
                    if ["REQUIREPASS", "MASTERAUTH", "MASTERUSER"].contains(a[k].uppercased()) { a[k + 1] = placeholder }
                    k += 2
                }
            }
        case "ACL":
            if a.count > 2, a[1].uppercased() == "SETUSER" {
                for k in 3..<max(3, a.count) where a[k].hasPrefix(">") || a[k].hasPrefix("<") || a[k].hasPrefix("#") || a[k].hasPrefix("!") {
                    a[k] = String(a[k].prefix(1)) + placeholder
                }
            }
        default: break
        }
        return a
    }
}
