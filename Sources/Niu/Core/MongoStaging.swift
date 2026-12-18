import Foundation

/// One step into a value: a field of a document or an element of an array.
enum MongoStep: Hashable, Sendable {
    case key(String), index(Int)

    /// As the breadcrumb shows it: `field`, `[3]`.
    var crumb: String {
        switch self {
        case .key(let k): return k
        case .index(let i): return "[\(i)]"
        }
    }

    /// As a MongoDB dotted path part: `field`, `3` (`$set` on `items.3.sku` sets that element's field).
    var dotted: String {
        switch self {
        case .key(let k): return k
        case .index(let i): return String(i)
        }
    }
}

extension Array where Element == MongoStep {
    /// `items.3.sku`.
    var dotted: String { map(\.dotted).joined(separator: ".") }
}

/// One field that differs between a document as it was read and as it was edited.
struct MongoFieldChange: Equatable, Sendable {
    var path: [MongoStep]
    /// nil: the field was not there (it is added).
    var before: BSON?
    /// nil: the field is gone (`$unset`).
    var after: BSON?
    var dotted: String { path.dotted }
}

/// MongoDB edits waiting to be saved, one entry per document (by `_id`): the document as it was read and as it is now.
/// What changed is always worked out from those two (`diff`), so editing a field back to its value takes it out, a
/// field set twice is one change, and the paths written never overlap (`$set` of `a` and of `a.b` together is refused by
/// the server). A document can also be marked for deletion. Saving sends, per document, one `updateOne` with one `$set`
/// (and one `$unset` for fields removed), or one `deleteOne`, filtered by `_id`. Pure: tested offline.
struct MongoStaging: Sendable {
    struct Entry: Sendable {
        /// `MongoEJSON.compact` of the `_id`: the entry's identity.
        let key: String
        let id: BSON
        /// The document as read from the server.
        let original: BSONDocument
        /// The document with the staged edits.
        var current: BSONDocument
        var deleted = false
        /// When it was first staged (`PendingSeq`).
        let seq: Int
        /// `diff(original, current)`, kept with it.
        var changes: [MongoFieldChange] = []
        var isPending: Bool { deleted || !changes.isEmpty }
    }

    enum Problem: LocalizedError, Equatable {
        case noID, idChanged, deleted, path(String), unaddressable(String)
        var errorDescription: String? {
            switch self {
            case .noID: return L("This document has no _id, so it cannot be saved back.")
            case .idChanged: return L("The _id cannot be changed; remove it or keep the original.")
            case .deleted: return L("This document is marked for deletion: discard the deletion before editing it.")
            case .path(let p): return String(format: L("%@ cannot be set here: a field on the way is not a document."), p)
            case .unaddressable(let k):
                return String(format: L("The field “%@” has a dot in its name or starts with $, which $set cannot address; change it with a command in the shell."), k)
            }
        }
    }

    private(set) var entries: [Entry] = []

    static func key(_ id: BSON) -> String { MongoEJSON.compact(id) }

    var isEmpty: Bool { entries.isEmpty }
    /// Documents with something to save (each one write).
    var count: Int { entries.count }
    func entry(_ key: String) -> Entry? { entries.first { $0.key == key } }
    func has(_ id: BSON) -> Bool { entry(Self.key(id)) != nil }

    /// The document as it should be shown: with its staged edits, or as given.
    func current(_ doc: BSONDocument) -> BSONDocument {
        guard let id = doc["_id"], let e = entry(Self.key(id)) else { return doc }
        return e.current
    }

    /// Sets (or, with nil, removes) the field at `path` of `shown` (the document as shown, staged edits included).
    /// `seq`: the place of a new entry in the review order.
    mutating func set(_ shown: BSONDocument, at path: [MongoStep], to value: BSON?, seq: Int) throws {
        guard let id = shown["_id"] else { throw Problem.noID }
        guard !path.isEmpty else { throw Problem.path("") }
        if path.first == .key("_id") { throw Problem.idChanged }
        let k = Self.key(id)
        let i = entries.firstIndex { $0.key == k }
        if let i, entries[i].deleted { throw Problem.deleted }
        let base = i.map { entries[$0].current } ?? shown
        guard case .document(let next)? = Self.setting(.document(base), path[...], to: value) else { throw Problem.path(path.dotted) }
        try commit(k, id: id, original: i.map { entries[$0].original } ?? shown, next: next, seq: seq)
    }

    /// The whole document edited: `new` (its `_id` may be left out, never changed) in place of `shown`.
    mutating func replace(_ shown: BSONDocument, with new: BSONDocument, seq: Int) throws {
        guard let id = shown["_id"] else { throw Problem.noID }
        if let nid = new["_id"], nid != id { throw Problem.idChanged }
        let k = Self.key(id)
        let i = entries.firstIndex { $0.key == k }
        if let i, entries[i].deleted { throw Problem.deleted }
        var next = new
        if next["_id"] == nil { next.elements.insert((key: "_id", value: id), at: 0) }
        try commit(k, id: id, original: i.map { entries[$0].original } ?? shown, next: next, seq: seq)
    }

    /// Marks `shown` for deletion, or takes the mark away (its field edits, if any, come back).
    mutating func setDeleted(_ shown: BSONDocument, _ deleted: Bool, seq: Int) throws {
        guard let id = shown["_id"] else { throw Problem.noID }
        let k = Self.key(id)
        if let i = entries.firstIndex(where: { $0.key == k }) {
            entries[i].deleted = deleted
            if !entries[i].isPending { entries.remove(at: i) }
        } else if deleted {
            entries.append(Entry(key: k, id: id, original: shown, current: shown, deleted: true, seq: seq))
        }
    }

    private mutating func commit(_ k: String, id: BSON, original: BSONDocument, next: BSONDocument, seq: Int) throws {
        let changes = Self.diff(original, next)
        for c in changes {
            if c.path.first == .key("_id") { throw Problem.idChanged }
            if case .key(let top)? = c.path.first, !Self.addressable(top) { throw Problem.unaddressable(top) }
        }
        let i = entries.firstIndex { $0.key == k }
        if changes.isEmpty {
            if let i { entries.remove(at: i) }
            return
        }
        if let i {
            entries[i].current = next
            entries[i].changes = changes
        } else {
            entries.append(Entry(key: k, id: id, original: original, current: next, seq: seq, changes: changes))
        }
    }

    /// One line of the review taken back: the field gets its value as read again (an added field goes). With `path`
    /// nil, or for a deleted document, the whole entry goes.
    mutating func discard(_ key: String, path: [MongoStep]? = nil) {
        guard let i = entries.firstIndex(where: { $0.key == key }) else { return }
        guard let path, !entries[i].deleted else { entries.remove(at: i); return }
        guard let c = entries[i].changes.first(where: { $0.path == path }),
              case .document(let next)? = Self.setting(.document(entries[i].current), path[...], to: c.before) else { return }
        entries[i].current = next
        entries[i].changes = Self.diff(entries[i].original, next)
        if !entries[i].isPending { entries.remove(at: i) }
    }

    mutating func discardAll() { entries = [] }

    /// The server kept the entry: it is no longer pending.
    mutating func remove(_ key: String) { entries.removeAll { $0.key == key } }

    // MARK: paths

    /// A key `$set` and `$unset` can name in a dotted path.
    static func addressable(_ k: String) -> Bool { !k.isEmpty && !k.contains(".") && !k.hasPrefix("$") }

    /// `v` with the value at `path` replaced (nil value: the field removed). Missing documents on the way are created;
    /// nil when a step crosses a scalar, names an element an array does not have, or would remove an array element.
    static func setting(_ v: BSON, _ path: ArraySlice<MongoStep>, to new: BSON?) -> BSON? {
        guard let first = path.first else { return new }
        let rest = path.dropFirst()
        switch (first, v) {
        case (.key(let k), .document(var d)):
            if rest.isEmpty { d[k] = new; return .document(d) }
            var child = d[k]
            if child == nil, case .key? = rest.first { child = .document(BSONDocument()) }
            guard let child, let updated = setting(child, rest, to: new) else { return nil }
            d[k] = updated
            return .document(d)
        case (.index(let i), .array(var a)) where a.indices.contains(i):
            if rest.isEmpty {
                guard let new else { return nil }
                a[i] = new
                return .array(a)
            }
            guard let updated = setting(a[i], rest, to: new) else { return nil }
            a[i] = updated
            return .array(a)
        default:
            return nil
        }
    }

    // MARK: diff

    /// The fields that differ, at the deepest path both sides still share: documents are compared field by field,
    /// arrays of the same length element by element; anything else (a type change, an array that grew or shrank, a
    /// document with a key `$set` cannot address) is one change of the whole value. Key order alone is no change.
    static func diff(_ a: BSONDocument, _ b: BSONDocument) -> [MongoFieldChange] {
        var out: [MongoFieldChange] = []
        diffDocuments(a, b, path: [], into: &out)
        return out
    }

    private static func diffDocuments(_ a: BSONDocument, _ b: BSONDocument, path: [MongoStep], into out: inout [MongoFieldChange]) {
        var keys = a.keys, seen = Set(a.keys)
        for k in b.keys where seen.insert(k).inserted { keys.append(k) }
        for k in keys { diffValues(a[k], b[k], path: path + [.key(k)], into: &out) }
    }

    private static func diffValues(_ a: BSON?, _ b: BSON?, path: [MongoStep], into out: inout [MongoFieldChange]) {
        if let a, let b, a == b { return }
        switch (a, b) {
        case (.document(let x)?, .document(let y)?) where descendable(x) && descendable(y):
            diffDocuments(x, y, path: path, into: &out)
        case (.array(let x)?, .array(let y)?) where x.count == y.count:
            for i in x.indices { diffValues(x[i], y[i], path: path + [.index(i)], into: &out) }
        default:
            if a != nil || b != nil { out.append(MongoFieldChange(path: path, before: a, after: b)) }
        }
    }

    /// Its fields can be written one by one: every key addressable, none repeated.
    private static func descendable(_ d: BSONDocument) -> Bool {
        Set(d.keys).count == d.count && d.keys.allSatisfy(addressable)
    }

    // MARK: writes

    /// `{ $set: { "a.b": v, … }, $unset: { "c": "" } }` for the changes of one document.
    static func update(_ changes: [MongoFieldChange]) -> BSONDocument {
        var set = BSONDocument(), unset = BSONDocument()
        for c in changes {
            if let v = c.after { set.elements.append((key: c.dotted, value: v)) } else { unset.elements.append((key: c.dotted, value: .string(""))) }
        }
        var u = BSONDocument()
        if !set.isEmpty { u.elements.append((key: "$set", value: .document(set))) }
        if !unset.isEmpty { u.elements.append((key: "$unset", value: .document(unset))) }
        return u
    }

    /// What one entry sends.
    static func write(_ e: Entry, db: String, collection: String) -> MongoWrite {
        MongoWrite(db: db, collection: collection, id: e.id, update: e.deleted ? nil : update(e.changes))
    }

    // MARK: review

    /// One line per changed field (one per deleted document), documents in the order first staged.
    static func reviewLines(_ s: MongoStaging) -> [MongoReviewLine] {
        var out: [MongoReviewLine] = []
        for e in s.entries.sorted(by: { $0.seq < $1.seq }) {
            let short = MongoDrill.shortID(e.id)
            if e.deleted {
                out.append(MongoReviewLine(key: e.key, docID: e.id, shortID: short, path: [], kind: .deleted,
                                           before: MongoTablePreview.text(.document(e.original), max: 400), after: nil))
                continue
            }
            for c in e.changes {
                let kind: MongoReviewLine.Kind = c.before == nil ? .added : c.after == nil ? .removed : .changed
                out.append(MongoReviewLine(key: e.key, docID: e.id, shortID: short, path: c.path, kind: kind,
                                           before: c.before.map(valueText), after: c.after.map(valueText)))
            }
        }
        return out
    }

    /// A value as the review shows it: shell syntax on one line (`'text'`, `ObjectId('…')`, `Long('2')`), so a change
    /// of type shows too.
    static func valueText(_ v: BSON) -> String {
        if case .string(let s) = v { return MongoJSON.quote(s) }
        return MongoJSON.format(v, pretty: false)
    }

    /// The command as the person would type it in the shell (Review Changes shows it).
    static func shellText(_ e: Entry, collection: String) -> String {
        let coll = "db.getCollection(" + MongoJSON.quote(collection) + ")"
        let filter = "{ _id: " + MongoJSON.format(e.id, pretty: false) + " }"
        if e.deleted { return coll + ".deleteOne(" + filter + ")" }
        return coll + ".updateOne(" + filter + ", " + MongoJSON.format(update(e.changes), pretty: false) + ")"
    }
}

/// One write of a save: an `updateOne` (or, with `update` nil, a `deleteOne`) of the document with that `_id`.
struct MongoWrite: Sendable {
    var db: String
    var collection: String
    var id: BSON
    var update: BSONDocument?
    /// Insert the document when no document has this `_id` (a restore of a deleted document; `update` is then the
    /// whole document).
    var upsert = false
}

/// A line of the review panel: one changed field of one document.
struct MongoReviewLine: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case changed, added, removed, deleted }
    /// The document's entry (`MongoStaging.key`).
    let key: String
    let docID: BSON
    /// The `_id` shortened as the drill breadcrumb shows it.
    let shortID: String
    let path: [MongoStep]
    let kind: Kind
    /// Shell text of the value as read (nil: the field was not there) and as it will be (nil: removed, or the document
    /// deleted).
    let before: String?
    let after: String?
    var dotted: String { path.dotted }
    /// Document and path: unique in a review.
    var id: String { key + "\u{1}" + dotted }
}

/// What the views mark: per document (its position in the page), the paths changed and whether it is to be deleted.
struct MongoMarks: Equatable, Sendable {
    var changed: [Int: [[MongoStep]]] = [:]
    var deleted: Set<Int> = []

    var isEmpty: Bool { changed.isEmpty && deleted.isEmpty }

    /// The value at `path` is changed itself, or lies inside a value that is.
    func isChanged(_ doc: Int, _ path: [MongoStep]) -> Bool {
        changed[doc]?.contains { path.starts(with: $0) } ?? false
    }

    /// A change lies below `path` (not at it).
    func holdsChange(_ doc: Int, _ path: [MongoStep]) -> Bool {
        changed[doc]?.contains { $0.count > path.count && $0.starts(with: path) } ?? false
    }

    /// A cell showing the value at `path` shows something changed: the value itself, inside it, or what contains it.
    func touches(_ doc: Int, _ path: [MongoStep]) -> Bool { isChanged(doc, path) || holdsChange(doc, path) }

    /// The marks of a page: `docs` as shown, with `staging`'s entries found by `_id`.
    static func of(_ docs: [BSONDocument], _ staging: MongoStaging) -> MongoMarks {
        var m = MongoMarks()
        guard !staging.isEmpty else { return m }
        for (i, d) in docs.enumerated() {
            guard let id = d["_id"], let e = staging.entry(MongoStaging.key(id)) else { continue }
            if e.deleted { m.deleted.insert(i) }
            if !e.changes.isEmpty { m.changed[i] = e.changes.map(\.path) }
        }
        return m
    }
}

/// Remembered for MongoDB collection tabs (in settings.json).
struct MongoSettings: Codable, Equatable, Sendable {
    /// Fields shown as columns of the tree's document rows, per collection (`MongoPrefs.collectionKey`), in order.
    var pins: [String: [String]] = [:]
    /// The review panel shown as its header only.
    var reviewCollapsed = false
    /// The review panel shows before and after on one line (struck through, then new) instead of in two columns.
    var reviewInline = false
    /// How a collection tab shows its documents when it opens ("Tree", "JSON" or "Table"); each tab can still switch.
    var defaultView = "Cards"
    static let views = ["Cards", "Tree", "JSON", "Table"]

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        pins = (try? c.decodeIfPresent([String: [String]].self, forKey: .pins)) ?? [:]
        reviewCollapsed = (try? c.decodeIfPresent(Bool.self, forKey: .reviewCollapsed)) ?? false
        reviewInline = (try? c.decodeIfPresent(Bool.self, forKey: .reviewInline)) ?? false
        let view = (try? c.decodeIfPresent(String.self, forKey: .defaultView)) ?? "Cards"
        defaultView = Self.views.contains(view) ? view : "Cards"
    }
}

/// The MongoDB settings collection tabs read and change; MainModel wires `save` to settings.json.
@MainActor
enum MongoPrefs {
    static var value = MongoSettings()
    static var save: ((MongoSettings) -> Void)?

    static func update(_ change: (inout MongoSettings) -> Void) {
        let before = value
        change(&value)
        if value != before { save?(value) }
    }

    /// `connection id/database/collection`.
    static func collectionKey(connection: UUID, db: String, collection: String) -> String {
        connection.uuidString + "/" + db + "/" + collection
    }

    static func pins(_ key: String) -> [String] { value.pins[key] ?? [] }

    /// Pins `field` (a top-level field name or dotted path), or unpins it if it is pinned.
    static func togglePin(_ key: String, _ field: String) {
        update { s in
            var list = s.pins[key] ?? []
            if let i = list.firstIndex(of: field) { list.remove(at: i) } else { list.append(field) }
            s.pins[key] = list.isEmpty ? nil : list
        }
    }
}
