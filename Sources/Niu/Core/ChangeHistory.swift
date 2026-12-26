import Foundation
import CryptoKit
import Observation

// MARK: - What is kept

/// One value of a row as it was or as it became: a column (a dotted field path for MongoDB) and its value as the grid
/// shows it (nil: NULL, or for MongoDB a field that is not there).
struct ChangeValue: Codable, Equatable, Sendable {
    var name: String
    var value: String?
    /// The grid set the column to DEFAULT: what the server put there is not known.
    var isDefault: Bool? = nil
}

enum ChangeOp: String, Codable, CaseIterable, Sendable {
    case insert, update, delete
    /// A statement written by hand (query tab, MCP client) kept as text only (structure changes, several statements…).
    case statement

    var title: String {
        switch self {
        case .insert: return L("Insert")
        case .update: return L("Update")
        case .delete: return L("Delete")
        case .statement: return L("Statement")
        }
    }

    var icon: String {
        switch self {
        case .insert: return "plus.circle"
        case .update: return "pencil.circle"
        case .delete: return "trash.circle"
        case .statement: return "terminal"
        }
    }
}

/// One row (or MongoDB document) a saved change touched.
struct ChangeRow: Codable, Equatable, Sendable {
    /// SQL: the columns that find the row (its primary key, else every column) as they were before the change; for an
    /// insert, the key columns that were set (empty when the server made the key: the row cannot be found again).
    var key: [ChangeValue] = []
    /// Update: the changed columns as they were. Delete: the whole row.
    var before: [ChangeValue] = []
    /// Update: the changed columns as they became. Insert: the columns that were set.
    var after: [ChangeValue] = []
    /// MongoDB: the `_id` and the whole document before and after, as canonical Extended JSON.
    var docID: String? = nil
    var docBefore: String? = nil
    var docAfter: String? = nil

    /// The key as it is after the change (an update may have changed a key column).
    var keyAfter: [ChangeValue] {
        key.map { k in after.first { $0.name == k.name && $0.isDefault != true }.map { ChangeValue(name: k.name, value: $0.value) } ?? k }
    }

    /// The fields the change list shows: every name in `before` or `after`, in their order.
    var fieldNames: [String] {
        var seen = Set<String>(), out: [String] = []
        for v in before + after where seen.insert(v.name).inserted { out.append(v.name) }
        return out
    }

    func value(_ side: [ChangeValue], _ name: String) -> ChangeValue? { side.first { $0.name == name } }
}

/// What a pending change will add to the history when it is saved (set where the change is made: a table tab, a
/// MongoDB collection tab, a restore).
struct ChangeDraft: Sendable {
    var op: ChangeOp
    var schema: String?
    var table: String
    var rows: [ChangeRow]
    /// This change restores an earlier one (`ChangeEntry.id`).
    var restores: UUID? = nil
}

/// One save of one kind of change to one table: when, where, what.
struct ChangeEntry: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var date = Date()
    var connectionID: String
    var connection: String
    /// `EnvTag` raw value, `DBKind` raw value.
    var tag: String
    var kind: String
    var database: String
    var schema: String?
    var table: String
    var op: ChangeOp
    var rows: [ChangeRow]
    var restores: UUID? = nil
    /// Where the change came from: nil for Niu's own grids and editors, "sql" for a statement run from a query tab,
    /// "mcp" for one an MCP client ran.
    var source: String? = nil
    /// SQL: the statement as it ran, and the number of rows the server said it changed.
    var statement: String? = nil
    var affected: Int? = nil

    var isMCP: Bool { source == Self.mcpSource }
    static let mcpSource = "mcp"
    static let sqlSource = "sql"

    var tableLabel: String { schema.map { $0.isEmpty ? table : "\($0).\(table)" } ?? table }
    var isMongo: Bool { kind == DBKind.mongo.rawValue }
}

// MARK: - Store

/// The changes saved from Niu's grids and document editors, newest first. Each save is one file in `ChangeHistory/`
/// of the app's folder (`Paths.support`, so `--profile` keeps its own), sealed with the secrets key (AES-GCM): without a
/// key in use nothing is recorded and nothing can be read. Old entries go after `days` (0: kept for ever).
@MainActor @Observable
final class ChangeHistoryStore {
    static let shared = ChangeHistoryStore(folder: Paths.support.appendingPathComponent("ChangeHistory", isDirectory: true))

    let folder: URL
    private(set) var entries: [ChangeEntry] = []
    private(set) var loaded = false
    /// Files that the key in use does not open (another key, or damaged): left where they are.
    private(set) var unreadable = 0
    /// Off in Settings: nothing new is kept.
    var enabled = true
    /// Days an entry is kept (0: for ever).
    var days = 90
    /// Connections (`ConnectionConfig.id`) whose changes are not recorded (Settings).
    var off: Set<String> = []
    /// How SQL written by hand (query tabs, MCP clients) is kept (Settings › Change History): its rows, restorable, or
    /// the statement alone.
    var sqlMode = SQLChangeCapture.Mode.rows
    @ObservationIgnored private let queue = DispatchQueue(label: "niu.changes.write", qos: .utility)
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(folder: URL) { self.folder = folder }

    /// Whether changes of this connection are recorded: on in Settings, not turned off for the connection, and a key
    /// to seal them with.
    func records(_ c: ConnectionConfig) -> Bool { enabled && !off.contains(c.id.uuidString) && SecretStore.keys != nil }

    /// Settings › Change History, applied at launch and on every change.
    func apply(_ s: AppSettings) {
        enabled = s.changeHistoryEnabled
        days = max(0, s.changeHistoryDays)
        off = Set(s.changeHistoryOff)
        sqlMode = SQLChangeCapture.Mode(rawValue: s.changeHistorySQL) ?? .rows
        if loaded { prune() }
    }

    /// Reads every entry once, off the main thread.
    func load() async {
        if loaded { return }
        if let loading { await loading.value; return }
        let folder = folder, keys = SecretStore.keys
        let t = Task {
            let read = await Task.detached(priority: .userInitiated) { Self.readAll(folder, keys: keys) }.value
            let known = Set(entries.map(\.id))
            entries = (entries + read.entries.filter { !known.contains($0.id) }).sorted { $0.date > $1.date }
            unreadable = read.unreadable
            loaded = true
            prune()
        }
        loading = t
        await t.value
        loading = nil
    }

    nonisolated private static func readAll(_ folder: URL, keys: SecretStore.Keys?) -> (entries: [ChangeEntry], unreadable: Int) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var out: [ChangeEntry] = [], bad = 0
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        for f in files where f.pathExtension == "enc" {
            guard let k = keys, let raw = try? Data(contentsOf: f), let box = try? AES.GCM.SealedBox(combined: raw),
                  let data = try? AES.GCM.open(box, using: k.enc), let e = try? dec.decode(ChangeEntry.self, from: data) else {
                bad += 1
                continue
            }
            out.append(e)
        }
        return (out, bad)
    }

    /// Keeps `e` (newest first) and writes its file off the main thread.
    func record(_ e: ChangeEntry) {
        guard enabled, let keys = SecretStore.keys, !e.rows.isEmpty || e.statement != nil else { return }
        entries.insert(e, at: 0)
        let url = file(e)
        queue.async {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            guard !ReadOnlyRun.blocksWrite("change history"), let data = try? enc.encode(e),
                  let sealed = try? AES.GCM.seal(data, using: keys.enc).combined else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? PrivateFile.write(sealed, to: url)
        }
    }

    private func file(_ e: ChangeEntry) -> URL {
        folder.appendingPathComponent("\(Int(e.date.timeIntervalSince1970 * 1000))-\(e.id.uuidString).enc")
    }

    /// The files are found by the entry's id: a date read back from a file has lost its milliseconds, so the name
    /// `file(_:)` would give it now is not the one it was written under.
    func remove(_ ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        let folder = folder, suffixes = Set(ids.map { "-\($0.uuidString).enc" })
        queue.async {
            for u in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where suffixes.contains { u.lastPathComponent.hasSuffix($0) } { try? FileManager.default.removeItem(at: u) }
        }
    }

    /// Every entry, and every file of the folder (those the key does not open too).
    func removeAll() {
        entries = []
        unreadable = 0
        let folder = folder
        queue.async {
            for u in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where u.pathExtension == "enc" { try? FileManager.default.removeItem(at: u) }
        }
    }

    /// Entries older than `days` go.
    func prune() {
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let old = Set(entries.filter { $0.date < cutoff }.map(\.id))
        if !old.isEmpty { remove(old) }
    }

    /// Waits for the writes queued so far (tests, quitting).
    func flush() { queue.sync {} }
}

// MARK: - Recording

extension ChangeHistoryStore {
    /// The changes of one save that the server kept, as entries: one per table and kind of change.
    func record(_ saved: [PendingChange], config c: ConnectionConfig, database: String) {
        guard records(c) else { return }
        var order: [String] = []
        var groups: [String: ChangeEntry] = [:]
        for ch in saved {
            guard let d = ch.history, !d.rows.isEmpty else { continue }
            let k = "\(d.schema ?? "")\u{1}\(d.table)\u{1}\(d.op.rawValue)\u{1}\(d.restores?.uuidString ?? "")"
            if groups[k] == nil {
                order.append(k)
                groups[k] = ChangeEntry(connectionID: c.id.uuidString, connection: c.name, tag: c.tag.rawValue, kind: c.kind.rawValue,
                                        database: database, schema: d.schema, table: d.table, op: d.op, rows: [], restores: d.restores)
            }
            groups[k]?.rows += d.rows
        }
        // Newest first: the last group of the save ends on top.
        for k in order { if let e = groups[k] { record(e) } }
    }
}

// MARK: - Undoing

/// The statements that take a change back, and the checks that it is still the latest one.
enum ChangeRevert {
    private static func cond(_ vs: [ChangeValue], _ d: SQLDialect) -> String {
        vs.map { $0.value == nil ? "\(d.quoteIdent($0.name)) IS NULL" : "\(d.quoteIdent($0.name)) = \(d.literal($0.value))" }
            .joined(separator: " AND ")
    }

    /// SQL that puts `row` back as it was: an update sets the chosen fields (`fields`, all when nil) to their old
    /// values; a delete inserts the row again; an insert deletes it. nil when it cannot (an insert whose key the
    /// server made).
    static func sql(_ e: ChangeEntry, _ row: ChangeRow, fields: Set<String>? = nil, dialect d: SQLDialect) -> String? {
        let t = d.qualified(TableRef(schema: e.schema, name: e.table))
        switch e.op {
        case .statement: return nil
        case .update:
            let sets = row.before.filter { fields?.contains($0.name) ?? true }
            guard !sets.isEmpty, !row.key.isEmpty else { return nil }
            let set = sets.map { "\(d.quoteIdent($0.name)) = \(d.literal($0.value))" }.joined(separator: ", ")
            return "UPDATE \(t) SET \(set) WHERE \(cond(row.keyAfter, d))"
        case .delete:
            guard !row.before.isEmpty else { return nil }
            let names = row.before.map { d.quoteIdent($0.name) }.joined(separator: ", ")
            let vals = row.before.map { d.literal($0.value) }.joined(separator: ", ")
            return "INSERT INTO \(t) (\(names)) VALUES (\(vals))"
        case .insert:
            guard !row.key.isEmpty else { return nil }
            return "DELETE FROM \(t) WHERE \(cond(row.key, d))"
        }
    }

    /// What the restore of `row` records in the history: the opposite change.
    static func draft(_ e: ChangeEntry, _ row: ChangeRow, fields: Set<String>? = nil) -> ChangeRow {
        switch e.op {
        case .statement: return row
        case .update:
            let names = fields ?? Set(row.before.map(\.name))
            return ChangeRow(key: row.keyAfter, before: row.after.filter { names.contains($0.name) },
                             after: row.before.filter { names.contains($0.name) },
                             docID: row.docID, docBefore: row.docAfter, docAfter: row.docBefore)
        case .delete:
            return ChangeRow(key: row.key, before: [], after: row.before, docID: row.docID, docBefore: nil, docAfter: row.docBefore)
        case .insert:
            return ChangeRow(key: row.key, before: row.after, after: [], docID: row.docID, docBefore: row.docAfter, docAfter: nil)
        }
    }

    // MARK: Business Central

    static func keyDict(_ vs: [ChangeValue]) -> [String: String?] {
        Dictionary(vs.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    /// The request that takes a Business Central change back: an update's old values `PATCH`ed (the fields chosen),
    /// a deleted row `POST`ed again (its values, those the server computes left out), an inserted row `DELETE`d. Each
    /// `PATCH` and `DELETE` carries the etag the row has now (`etag`, read by the restore's check). nil: nothing to
    /// send (no key, nothing left to write). Pure: tested.
    static func odata(_ e: ChangeEntry, _ row: ChangeRow, fields: Set<String>? = nil, place: BusinessCentralDriver.Place,
                      etag: String?) -> BusinessCentralDriver.Write? {
        switch e.op {
        case .statement: return nil
        case .update:
            let sets = row.before.filter { (fields?.contains($0.name) ?? true) && !place.readOnly.contains($0.name) }
            guard !sets.isEmpty, let path = place.rowPath(keyDict(row.keyAfter)) else { return nil }
            let body = BusinessCentralDriver.body(sets.map { ($0.name, $0.value) }, types: place.types, enums: place.enums)
            return .init(method: .patch, path: path, etag: etag, body: body)
        case .delete:
            let vals = row.before.filter { $0.value != nil && !place.readOnly.contains($0.name) && place.types[$0.name] != nil }
            guard !vals.isEmpty else { return nil }
            let body = BusinessCentralDriver.body(vals.map { ($0.name, $0.value) }, types: place.types, enums: place.enums)
            return .init(method: .post, path: place.setPath, etag: nil, body: body)
        case .insert:
            guard let path = place.rowPath(keyDict(row.key)) else { return nil }
            return .init(method: .delete, path: path, etag: etag, body: nil)
        }
    }

    /// A Business Central restore as text to copy: the method, the table and key, the values. Pure.
    static func odataText(_ e: ChangeEntry, _ row: ChangeRow, fields: Set<String>? = nil) -> String? {
        func key(_ vs: [ChangeValue]) -> String { "(" + vs.map { "\($0.name)=\($0.value ?? "null")" }.joined(separator: ",") + ")" }
        func json(_ vs: [ChangeValue]) -> String {
            String(decoding: BusinessCentralDriver.body(vs.map { ($0.name, $0.value) }, types: [:]), as: UTF8.self)
        }
        switch e.op {
        case .statement: return nil
        case .update:
            let sets = row.before.filter { fields?.contains($0.name) ?? true }
            guard !sets.isEmpty, !row.keyAfter.isEmpty else { return nil }
            return "PATCH " + e.table + key(row.keyAfter) + " " + json(sets)
        case .delete:
            guard !row.before.isEmpty else { return nil }
            return "POST " + e.table + " " + json(row.before.filter { $0.value != nil })
        case .insert:
            guard !row.key.isEmpty else { return nil }
            return "DELETE " + e.table + key(row.key)
        }
    }

    /// The opposite operation (a restore of a delete is an insert…).
    static func inverse(_ op: ChangeOp) -> ChangeOp {
        switch op { case .insert: return .delete; case .delete: return .insert; case .update: return .update; case .statement: return .statement }
    }

    /// The query that reads the row as it is now, to compare with what the change left. nil: nothing to compare (an
    /// insert whose key is unknown).
    static func probe(_ e: ChangeEntry, _ row: ChangeRow, dialect d: SQLDialect) -> (sql: String, columns: [String])? {
        let t = d.qualified(TableRef(schema: e.schema, name: e.table))
        let key = e.op == .update ? row.keyAfter : row.key
        guard !key.isEmpty else { return nil }
        let cols = expected(e, row).map(\.name)
        let list = cols.isEmpty ? "1" : cols.map { d.quoteIdent($0) }.joined(separator: ", ")
        let w = cond(key, d)
        switch d {
        case .sqlserver: return ("SELECT TOP 2 \(list) FROM \(t) WHERE \(w)", cols)
        default: return ("SELECT \(list) FROM \(t) WHERE \(w) LIMIT 2", cols)
        }
    }

    /// What the row should hold now if nothing changed it after: the values the change wrote (DEFAULT ones unknown).
    /// A delete expects no row.
    static func expected(_ e: ChangeEntry, _ row: ChangeRow) -> [ChangeValue] {
        switch e.op {
        case .statement: return []
        case .update, .insert: return row.after.filter { $0.isDefault != true }
        case .delete: return []
        }
    }

    /// What differs between what the change left and the row read now (`found`: nil, no row). Empty: no conflict.
    /// `numbers`: the columns of a number type, compared by value: the history has the text typed ("124.90"), and the
    /// database writes the number its own way ("124.9" from a REAL, "12.50" from a NUMERIC(10,2) given 12.5).
    static func conflicts(_ e: ChangeEntry, _ row: ChangeRow, found: [Cell]?, columns: [String], numbers: Set<String> = []) -> [String] {
        switch e.op {
        case .statement: return []
        case .delete:
            return found == nil ? [] : [L("A row with the same key exists now.")]
        case .update, .insert:
            guard let found else { return [L("The row is no longer there.")] }
            var out: [String] = []
            let want = expected(e, row)
            for (i, name) in columns.enumerated() where i < found.count {
                let w = want.first { $0.name == name }?.value
                if found[i] != w, !(numbers.contains(name) && sameNumber(found[i], w)) {
                    out.append(String(format: L("%@ is now %@ (the change left %@)."), name, found[i] ?? "NULL", w ?? "NULL"))
                }
            }
            return out
        }
    }

    /// Two texts of the same number. False for one that is not a number, or too long to be read exactly.
    static func sameNumber(_ a: String?, _ b: String?) -> Bool {
        func value(_ s: String?) -> Decimal? {
            guard let s, s.count <= 38, !s.contains(","), CSVFormulaGuard.isNumber(s) else { return nil }
            return Decimal(string: s, locale: Locale(identifier: "en_US_POSIX"))
        }
        guard let x = value(a), let y = value(b) else { return false }
        return x == y
    }

    // MARK: MongoDB

    /// The write that puts a document back: the whole document as it was (`replaceOne`, inserted again when it was
    /// deleted), or only the chosen fields (`$set` of their old values, `$unset` of those that were not there). An
    /// insert is taken back by deleting the document.
    static func mongo(_ e: ChangeEntry, _ row: ChangeRow, fields: Set<String>? = nil, db: String) throws -> MongoWrite? {
        guard let idText = row.docID else { return nil }
        let idValue = try MongoJSON.parse(idText)
        switch e.op {
        case .statement: return nil
        case .delete, .update:
            guard let text = row.docBefore, case .document(let before) = try MongoJSON.parse(text) else { return nil }
            if e.op == .update, let fields {
                var set: [(String, BSON)] = [], unset: [(String, BSON)] = []
                for f in fields.sorted() {
                    if let v = lookup(before, f) { set.append((f, v)) } else { unset.append((f, .string(""))) }
                }
                var u: [(String, BSON)] = []
                if !set.isEmpty { u.append(("$set", .document(BSONDocument(set)))) }
                if !unset.isEmpty { u.append(("$unset", .document(BSONDocument(unset)))) }
                guard !u.isEmpty else { return nil }
                return MongoWrite(db: db, collection: e.table, id: idValue, update: BSONDocument(u))
            }
            var w = MongoWrite(db: db, collection: e.table, id: idValue, update: before)
            w.upsert = e.op == .delete
            return w
        case .insert:
            return MongoWrite(db: db, collection: e.table, id: idValue, update: nil)
        }
    }

    /// The value at a dotted path (`a.b.0.c`) of a document; nil when it is not there.
    static func lookup(_ d: BSONDocument, _ path: String) -> BSON? {
        var cur: BSON = .document(d)
        for part in path.split(separator: ".", omittingEmptySubsequences: false).map(String.init) {
            switch cur {
            case .document(let doc): guard let v = doc[part] else { return nil }; cur = v
            case .array(let a): guard let i = Int(part), a.indices.contains(i) else { return nil }; cur = a[i]
            default: return nil
            }
        }
        return cur
    }

    /// What differs between the document now (`found`: nil, gone) and what the change left.
    static func mongoConflicts(_ e: ChangeEntry, _ row: ChangeRow, found: BSONDocument?) -> [String] {
        switch e.op {
        case .statement: return []
        case .delete: return found == nil ? [] : [L("A document with the same _id exists now.")]
        case .update, .insert:
            guard let found else { return [L("The document is no longer there.")] }
            guard let text = row.docAfter else { return [] }
            return MongoEJSON.compact(found) == text ? [] : [L("The document was changed after this change.")]
        }
    }

    /// The shell form of a restore, for Copy.
    static func mongoText(_ w: MongoWrite) -> String {
        let coll = "db.getCollection(\(MongoEJSON.quote(w.collection)))"
        let filter = "{\"_id\": \(MongoEJSON.compact(w.id))}"
        guard let u = w.update else { return "\(coll).deleteOne(\(filter))" }
        let replacement = !u.elements.contains { $0.key.hasPrefix("$") }
        return "\(coll).\(replacement ? "replaceOne" : "updateOne")(\(filter), \(MongoEJSON.compact(u))\(w.upsert ? ", {\"upsert\": true}" : ""))"
    }
}
