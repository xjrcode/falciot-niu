import Foundation
import Observation

// MARK: - History

/// One statement run from a query tab. `sql` and `error` are stored masked (`SQLHistoryMask`).
struct HistoryEntry: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var sql: String
    var connection: String
    /// The connection's id, so "this connection" survives a rename; nil for entries of a file opened directly.
    var connectionID: String?
    var database: String
    var date: Date
    var millis: Int
    /// Rows returned or affected; nil when the statement failed or the driver did not say.
    var rows: Int?
    var error: String?
    /// How many times in a row it ran (a statement run again right after itself is kept once).
    var runs = 1

    init(sql: String, connection: String, connectionID: String?, database: String, date: Date = Date(), millis: Int,
         rows: Int?, error: String?) {
        self.sql = sql; self.connection = connection; self.connectionID = connectionID; self.database = database
        self.date = date; self.millis = millis; self.rows = rows; self.error = error
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        sql = try c.decode(String.self, forKey: .sql)
        connection = try c.decodeIfPresent(String.self, forKey: .connection) ?? ""
        connectionID = try c.decodeIfPresent(String.self, forKey: .connectionID)
        database = try c.decodeIfPresent(String.self, forKey: .database) ?? ""
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date(timeIntervalSince1970: 0)
        millis = try c.decodeIfPresent(Int.self, forKey: .millis) ?? 0
        rows = try c.decodeIfPresent(Int.self, forKey: .rows)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        runs = try c.decodeIfPresent(Int.self, forKey: .runs) ?? 1
    }
}

/// A JSON file of the app written whole, atomically (`PrivateFile`) and off the main thread, the last state winning.
/// Shared by the history and the saved queries.
///
/// An actor whose executor is its own serial queue (SE-0392), so its state is checked by the compiler rather than kept
/// behind a lock, while the callers stay synchronous: `write` enqueues on that queue in call order (an unstructured
/// `Task` per write would not keep the order, and an older snapshot could land last), and `flush` still waits for the
/// queue synchronously — at quit, so nothing queued is lost, and in tests.
actor JSONFileWriter {
    nonisolated let url: URL
    private nonisolated let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    /// Called on the main thread when a write fails.
    private var onError: (@MainActor @Sendable (String) -> Void)?

    init(url: URL, label: String) {
        self.url = url
        queue = DispatchSerialQueue(label: "niu.\(label).write", qos: .utility)
    }

    /// Set before the first write (it is queued ahead of anything written after this call).
    nonisolated func setOnError(_ f: @escaping @MainActor @Sendable (String) -> Void) {
        queue.async { self.assumeIsolated { $0.onError = f } }
    }

    nonisolated func write<T: Encodable & Sendable>(_ value: T, pretty: Bool) {
        queue.async { self.assumeIsolated { $0.store(value, pretty: pretty) } }
    }

    private func store<T: Encodable>(_ value: T, pretty: Bool) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys]
        guard let data = try? enc.encode(value), !ReadOnlyRun.blocksWrite("history or saved queries") else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PrivateFile.write(data, to: url)
        } catch {
            let report = onError, message = error.localizedDescription
            Task { @MainActor in report?(message) }
        }
    }

    /// Waits for the writes queued so far (tests; quitting). Never called on the writer's own queue.
    nonisolated func flush() { queue.sync {} }

    /// Reads the file. A file that does not decode is renamed aside (`name.corrupt-<time>.json`) and nil is
    /// returned with what happened, so the caller starts empty and says so once.
    static func load<T: Decodable>(_ type: T.Type, from url: URL) -> (value: T?, problem: String?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return (nil, nil) }
        do {
            let data = try Data(contentsOf: url)
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            return (try dec.decode(T.self, from: data), nil)
        } catch {
            let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withYear, .withMonth, .withDay, .withTime])
            let base = url.deletingPathExtension().lastPathComponent
            var aside = url.deletingLastPathComponent().appendingPathComponent("\(base).corrupt-\(stamp).json")
            var n = 2
            while fm.fileExists(atPath: aside.path) {
                aside = url.deletingLastPathComponent().appendingPathComponent("\(base).corrupt-\(stamp)-\(n).json"); n += 1
            }
            let moved = !ReadOnlyRun.blocksWrite("unreadable file moved aside") && (try? fm.moveItem(at: url, to: aside)) != nil
            let name = url.lastPathComponent
            if moved {
                return (nil, String(format: L("%@ could not be read. It was moved to %@ and an empty one is used."), name, aside.lastPathComponent))
            }
            return (nil, String(format: L("%@ could not be read and could not be moved aside; an empty one is used for this run."), name))
        }
    }
}

/// The SQL the person ran from query tabs, newest last, kept in `history.json` of the app's folder (`Paths.support`,
/// so `--profile` keeps its own). Only `QueryTabModel` records into it: the app's own queries, grid paging and the
/// statements of saves, imports, exports and backups never reach it.
@MainActor @Observable
final class QueryHistoryStore {
    static let defaultCap = 2000
    static var file: URL { Paths.support.appendingPathComponent("history.json") }

    /// The store of this run (created on first use, so it follows `--profile`).
    static var shared: QueryHistoryStore {
        if let s = sharedStore { return s }
        let s = QueryHistoryStore(file: file)
        sharedStore = s
        return s
    }
    private static var sharedStore: QueryHistoryStore?
    /// Waits for pending writes, if the shared store was ever opened (it is not opened just for this).
    static func flushIfOpen() { sharedStore?.flush() }

    private(set) var entries: [HistoryEntry] = []
    /// Off: nothing new is recorded (what is kept stays until cleared). Follows the setting.
    var enabled = true
    let cap: Int
    /// Said once: the file could not be read (moved aside) or could not be written.
    var notice: String?
    @ObservationIgnored private let writer: JSONFileWriter
    @ObservationIgnored private var writeFailed = false

    private struct FileBody: Codable { var version = 1; var entries: [HistoryEntry] }

    init(file: URL, cap: Int = QueryHistoryStore.defaultCap) {
        self.cap = max(1, cap)
        writer = JSONFileWriter(url: file, label: "history")
        let loaded = JSONFileWriter.load(FileBody.self, from: file)
        entries = Array((loaded.value?.entries ?? []).suffix(self.cap))
        notice = loaded.problem
        writer.setOnError { [weak self] e in
            guard let self, !self.writeFailed else { return }
            self.writeFailed = true
            self.notice = String(format: L("The query history could not be saved: %@"), e)
        }
    }

    /// Keeps one statement run by the person (masked here). The same text on the same connection and database as
    /// the newest entry updates that entry instead of adding one.
    func record(sql: String, connection: String, connectionID: String?, database: String, millis: Int, rows: Int?,
                error: String?, date: Date = Date()) {
        guard enabled else { return }
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let text = SQLHistoryMask.mask(trimmed)
        let err = error.map { SQLHistoryMask.maskError($0, of: trimmed) }
        if var last = entries.last, last.sql == text, last.connection == connection, last.connectionID == connectionID,
           last.database == database {
            last.date = date; last.millis = millis; last.rows = rows; last.error = err; last.runs += 1
            entries[entries.count - 1] = last
        } else {
            entries.append(HistoryEntry(sql: text, connection: connection, connectionID: connectionID, database: database,
                                        date: date, millis: millis, rows: rows, error: err))
            if entries.count > cap { entries.removeFirst(entries.count - cap) }
        }
        save()
    }

    func delete(_ id: HistoryEntry.ID) {
        entries.removeAll { $0.id == id }
        save()
    }

    /// Every entry, or those of one connection (by id when it has one, else by name).
    func clear(connectionID: String? = nil, connection: String? = nil) {
        if connectionID == nil && connection == nil { entries = [] } else {
            entries.removeAll { e in
                if let id = connectionID { return e.connectionID == id }
                return e.connectionID == nil && e.connection == connection
            }
        }
        save()
    }

    /// The connections that have entries, as (id or nil, name), most recent first.
    var connections: [(id: String?, name: String)] {
        var seen = Set<String>(), out: [(String?, String)] = []
        for e in entries.reversed() {
            let key = e.connectionID ?? "name:" + e.connection
            if seen.insert(key).inserted { out.append((e.connectionID, e.connection)) }
        }
        return out
    }

    /// Newest first; `search` matches the text, the connection or the database, case and accents ignored.
    func list(search: String = "", connectionID: String? = nil, connection: String? = nil) -> [HistoryEntry] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return entries.reversed().filter { e in
            if let id = connectionID, e.connectionID != id { return false }
            if connectionID == nil, let name = connection, e.connection != name { return false }
            if q.isEmpty { return true }
            let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            return e.sql.range(of: q, options: opts) != nil || e.connection.range(of: q, options: opts) != nil
                || e.database.range(of: q, options: opts) != nil
        }
    }

    func flush() { writer.flush() }

    private func save() { writer.write(FileBody(entries: entries), pretty: false) }
}

// MARK: - Saved queries

struct SavedQuery: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    /// "" when it is in no group.
    var group: String = ""
    var sql: String
    /// The connection it belongs to (nil: any). The name is kept to show it when the connection is gone.
    var connectionID: String?
    var connectionName: String?
    var created = Date()
    var modified = Date()

    init(name: String, group: String = "", sql: String, connectionID: String? = nil, connectionName: String? = nil) {
        self.name = name; self.group = group; self.sql = sql; self.connectionID = connectionID; self.connectionName = connectionName
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        sql = try c.decodeIfPresent(String.self, forKey: .sql) ?? ""
        connectionID = try c.decodeIfPresent(String.self, forKey: .connectionID)
        connectionName = try c.decodeIfPresent(String.self, forKey: .connectionName)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date(timeIntervalSince1970: 0)
        modified = try c.decodeIfPresent(Date.self, forKey: .modified) ?? created
    }
}

/// Named queries, kept as they are (no masking) in `saved-queries.json` of the app's folder, readable JSON.
@MainActor @Observable
final class SavedQueryStore {
    static var file: URL { Paths.support.appendingPathComponent("saved-queries.json") }
    static var shared: SavedQueryStore {
        if let s = sharedStore { return s }
        let s = SavedQueryStore(file: file)
        sharedStore = s
        return s
    }
    private static var sharedStore: SavedQueryStore?
    static func flushIfOpen() { sharedStore?.flush(); flushGlobalIfOpen() }

    enum Problem: Error, Equatable, LocalizedError {
        case emptyName
        case duplicate(name: String, group: String)
        case missing

        var errorDescription: String? {
            switch self {
            case .emptyName: return L("A saved query needs a name.")
            case .duplicate(let n, let g):
                return g.isEmpty ? String(format: L("There is already a saved query named “%@” outside any group."), n)
                    : String(format: L("There is already a saved query named “%@” in the group “%@”."), n, g)
            case .missing: return L("That saved query no longer exists.")
            }
        }
    }

    private(set) var queries: [SavedQuery] = []
    var notice: String?
    @ObservationIgnored private let writer: JSONFileWriter
    @ObservationIgnored private var writeFailed = false

    private struct FileBody: Codable { var version = 1; var queries: [SavedQuery] }

    init(file: URL) {
        writer = JSONFileWriter(url: file, label: "saved-queries")
        let loaded = JSONFileWriter.load(FileBody.self, from: file)
        queries = loaded.value?.queries ?? []
        notice = loaded.problem
        writer.setOnError { [weak self] e in
            guard let self, !self.writeFailed else { return }
            self.writeFailed = true
            self.notice = String(format: L("The saved queries could not be saved: %@"), e)
        }
    }

    static func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The query with that name in that group (names compare without case), other than `except`.
    func find(name: String, group: String, except: SavedQuery.ID? = nil) -> SavedQuery? {
        let n = Self.clean(name), g = Self.clean(group)
        return queries.first {
            $0.id != except && $0.name.compare(n, options: [.caseInsensitive]) == .orderedSame
                && $0.group.compare(g, options: [.caseInsensitive]) == .orderedSame
        }
    }

    private func validate(name: String, group: String, except: SavedQuery.ID?) throws -> (String, String) {
        let n = Self.clean(name), g = Self.clean(group)
        if n.isEmpty { throw Problem.emptyName }
        if find(name: n, group: g, except: except) != nil { throw Problem.duplicate(name: n, group: g) }
        return (n, g)
    }

    @discardableResult
    func add(name: String, group: String = "", sql: String, connectionID: String? = nil, connectionName: String? = nil) throws -> SavedQuery {
        let (n, g) = try validate(name: name, group: group, except: nil)
        let q = SavedQuery(name: n, group: g, sql: sql, connectionID: connectionID, connectionName: connectionName)
        queries.append(q)
        save()
        return q
    }

    /// Name, group and binding (the text stays).
    func update(_ id: SavedQuery.ID, name: String, group: String, connectionID: String?, connectionName: String?) throws {
        guard let i = queries.firstIndex(where: { $0.id == id }) else { throw Problem.missing }
        let (n, g) = try validate(name: name, group: group, except: id)
        queries[i].name = n; queries[i].group = g
        queries[i].connectionID = connectionID; queries[i].connectionName = connectionID == nil ? nil : connectionName
        queries[i].modified = Date()
        save()
    }

    /// Replaces the text (overwrite from the editor, or edit).
    func setSQL(_ id: SavedQuery.ID, _ sql: String) throws {
        guard let i = queries.firstIndex(where: { $0.id == id }) else { throw Problem.missing }
        queries[i].sql = sql; queries[i].modified = Date()
        save()
    }

    /// A copy in the same group, named "<name> copy", "<name> copy 2"…
    @discardableResult
    func duplicate(_ id: SavedQuery.ID) throws -> SavedQuery {
        guard let q = queries.first(where: { $0.id == id }) else { throw Problem.missing }
        let base = String(format: L("%@ copy"), q.name)
        var name = base, n = 2
        while find(name: name, group: q.group) != nil { name = "\(base) \(n)"; n += 1 }
        return try add(name: name, group: q.group, sql: q.sql, connectionID: q.connectionID, connectionName: q.connectionName)
    }

    func delete(_ id: SavedQuery.ID) {
        queries.removeAll { $0.id == id }
        save()
    }

    var groups: [String] { Array(Set(queries.map(\.group).filter { !$0.isEmpty })).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    /// Sorted by group (no group first), then name; `search` matches name, group or text.
    func list(search: String = "") -> [SavedQuery] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return queries.filter { s in
            q.isEmpty || s.name.range(of: q, options: opts) != nil || s.group.range(of: q, options: opts) != nil
                || s.sql.range(of: q, options: opts) != nil
        }.sorted {
            if $0.group != $1.group { return $0.group.localizedStandardCompare($1.group) == .orderedAscending }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func flush() { writer.flush() }

    private func save() { writer.write(FileBody(queries: queries), pretty: true) }
}
