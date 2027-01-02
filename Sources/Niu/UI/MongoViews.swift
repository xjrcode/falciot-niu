import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Document tree

func bsonColor(_ v: BSON) -> Color { ValueColors.color(bsonKind(v)) }

/// A BSON value's kind for `ValueColors`.
func bsonKind(_ v: BSON) -> ValueColors.Kind {
    switch v {
    case .string: return .string
    case .int32, .int64, .double, .decimal128: return .number
    case .bool: return .bool
    case .null, .undefined: return .null
    case .objectId: return .objectId
    case .datetime, .timestamp: return .date
    default: return .other
    }
}

/// What Copy Value puts on the clipboard: a string as it is, an object or array as indented JSON, anything else as its
/// Extended JSON (`{"$oid": …}`, `{"$date": …}`), which pastes back as the same type.
func copyText(of v: BSON) -> String {
    switch v {
    case .string(let s): return s
    case .document(let d): return MongoEJSON.pretty(d)
    case .array: return MongoEJSON.pretty(v)
    default: return MongoEJSON.compact(v)
    }
}

/// Copy _id: each `_id` as a person pastes it into a filter, one per line. Pure: tested.
enum MongoIDText {
    /// ObjectId as its 24 hex digits, a string as it is, Int32 and Int64 as plain digits; anything else (Double,
    /// Decimal128, dates, documents, a string with a line break…) as one line of relaxed Extended JSON.
    static func text(_ v: BSON) -> String {
        switch v {
        case .objectId(let o): return o.hex
        case .string(let s) where !s.contains(where: \.isNewline): return s
        case .int32(let i): return String(i)
        case .int64(let i): return String(i)
        default: return MongoEJSON.compact(v)
        }
    }

    /// The `_id`s of `docs` that have one, one per line; nil when none has.
    static func lines(_ docs: [BSONDocument]) -> String? {
        let ids = docs.compactMap { $0["_id"] }
        return ids.isEmpty ? nil : ids.map(text).joined(separator: "\n")
    }

    /// The menu item: "Copy _id", or "Copy 3 _ids" for several.
    static func title(_ count: Int) -> String { count == 1 ? L("Copy _id") : String(format: L("Copy %d _ids"), count) }
}

// MARK: - Collection tab

enum DocViewMode: String, CaseIterable { case cards = "Cards", tree = "Tree", json = "JSON", table = "Table" }
enum CollectionSection: String, CaseIterable { case documents = "Documents", aggregate = "Aggregate", indexes = "Indexes", stats = "Info" }

/// Documents read from the clipboard, waiting for the person to confirm the insert.
struct PasteDraft: Identifiable {
    let id = UUID()
    var parsed: MongoPaste.Parsed
    var newIDs = false
    /// How many of their `_id`s are already in the collection (nil while checking, or not checked).
    var existing: Int?
    var checked = 0
    /// `_id`s that appear more than once in the paste itself.
    var repeated = 0
    var withID: Int { parsed.docs.reduce(0) { $0 + ($1["_id"] == nil ? 0 : 1) } }
}

struct ExportDraft: Identifiable {
    let id = UUID()
    var options = MongoExportOptions()
    var wholeCollection = false
    var queryCount: Int?
    var collectionCount: Int?
    var query: String
}

struct ImportDraft: Identifiable {
    let id = UUID()
    let url: URL
    let isCSV: Bool
    var csv = MongoCSV.ImportOptions()
    /// The delimiter found in the first lines; `csv.delimiter` once the person picks another.
    var detected: Character = ","
    var newIDs = false
    var preview: MongoTransfer.ImportPreview?
    var format: MongoTransfer.ImportFormat { isCSV ? .csv(csv) : .json }
}

/// What an insert, an import or an export did, shown until dismissed.
struct TransferReport: Identifiable {
    let id = UUID()
    var title: String
    var lines: [String]
    var failures: [(place: String, message: String)] = []
    var failed = 0
}

@Observable @MainActor
final class MongoCollectionModel: PendingSource {
    let session: DBSession
    let driver: MongoDriver
    let db: String
    let collection: String
    var section: CollectionSection = .documents
    var viewMode: DocViewMode = .tree {
        didSet {
            viewModeSince = Date()
            if viewMode == .table { buildTable() }
            // The JSON layout starts now, off the main thread, not once SwiftUI has made the view (after a render that
            // can take 60 ms): its progress then shows on time. The view, when made, finds it under way (same version).
            if viewMode == .json, oldValue != .json {
                json.show(docs, version: version, marks: marks, keep: resultVersion == json.result)
            }
        }
    }
    var filterText = "{}"
    var projectionText = ""
    var sortText = ""
    var limit = 50
    /// How many documents the page skips (paging moves it by `limit`; Custom… sets it).
    var skip = 0
    var docs: [BSONDocument] = []
    /// `docs` as a table, built off the main thread when the table is shown, not in a view body: a view that reads the
    /// query fields (which live on this model) redraws on every keystroke and must not re-format the documents.
    private(set) var table = MongoTable()
    private var tableVersion = -1
    /// Columns of objects shown flattened into a column per field.
    var flattened: Set<[String]> = [] { didSet { tableVersion = -1; buildTable() } }
    /// The JSON view (it keeps what is collapsed while the result stays the same).
    let json = JSONFoldController()
    /// The single-field sort of the last find, shown in the table header.
    private(set) var appliedSort: (path: String, ascending: Bool)?
    var total: Int?
    /// Bumped whenever `docs` changes: a find, or a staged edit applied or taken back.
    var version = 0
    /// The page as read from the server; `docs` is it with the staged edits applied.
    private(set) var serverDocs: [BSONDocument] = []
    /// Edits waiting for Save Changes, one entry per document (by `_id`). Kept across finds: a document of another page
    /// keeps its edits, and shows them when it is on the page again.
    private(set) var staging = MongoStaging()
    /// What the views mark of `staging` on this page.
    private(set) var marks = MongoMarks()
    /// Bumped by each find only (the JSON view keeps its folds while the same result changes by staging).
    private(set) var resultVersion = 0
    /// When the view was last switched (the checks time the JSON progress against it).
    @ObservationIgnored private(set) var viewModeSince = Date()
    /// The fields of the documents on screen, for completion in the find's fields (read once per result).
    @ObservationIgnored private var fieldCache: (version: Int, fields: [MongoCompletion.Field])?
    func completionFields() -> [MongoCompletion.Field] {
        if let c = fieldCache, c.version == version { return c.fields }
        let f = MongoCompletion.fields(docs)
        fieldCache = (version, f)
        return f
    }
    @ObservationIgnored var ask: ((Confirmation) -> Void)?
    /// Save Changes: the window saves every pending change (this tab's and the others').
    @ObservationIgnored var saveAll: (() -> Void)?
    @ObservationIgnored var review: (() -> Void)?
    /// Pinned tree columns of this collection (`MongoPrefs`).
    private(set) var pins: [String] = []
    @ObservationIgnored var pinKey = "" { didSet { pins = MongoPrefs.pins(pinKey) } }
    /// The review panel: one line per changed field, before and after.
    var reviewCollapsed = MongoPrefs.value.reviewCollapsed { didSet { MongoPrefs.update { $0.reviewCollapsed = reviewCollapsed } } }
    var reviewInline = MongoPrefs.value.reviewInline { didSet { MongoPrefs.update { $0.reviewInline = reviewInline } } }
    /// The review line last clicked (shown selected).
    var reviewSelection: String?
    let treeActions = DocumentTreeActions()
    let cardActions = DocumentTreeActions()
    var error: String?
    var notice: String?
    /// A find or an aggregate is on its way: the views show `RunningOverlay` (elapsed time, Cancel).
    var running = false
    var elapsed: TimeInterval = 0
    /// The size of the documents the last find brought, in bytes (the bar under them says it).
    var received = 0
    /// When the request shown as running started.
    var runStarted: Date?
    /// The driver's byte count when the running request started; `runReceived` is what has arrived since.
    @ObservationIgnored private var runBase: Int64 = 0
    func runReceived() -> Int64 { driver.received.value - runBase }
    /// The count of the last find, asked after its page is shown (the page does not wait for it).
    var counting = false
    /// Bumped by every find and aggregate and by Cancel: an answer that comes back with an older number is dropped.
    @ObservationIgnored private var runToken = 0
    var editing: DocEdit?
    // paste, import, export, Copy All
    var transfer: MongoTransferProgress?
    var pasteDraft: PasteDraft?
    var exportDraft: ExportDraft?
    var importDraft: ImportDraft?
    var report: TransferReport?
    var copyAllCount: Int?
    // aggregate
    var pipelineText = "[\n  { $match: {} },\n  { $limit: 20 }\n]"
    var aggDocs: [BSONDocument] = []
    var aggVersion = 0
    /// An aggregate has come back at least once (for the empty state).
    var aggRan = false
    /// The last find had a filter (set when it starts; the views do not read the editor text, which changes on
    /// every keystroke).
    private(set) var hasFilter = false
    // indexes / stats
    var indexes: [BSONDocument] = []
    var stats: BSONDocument?

    static let pageSizes = [20, 50, 100, 200, 500, 1000, 5000]

    struct DocEdit: Identifiable {
        let id = UUID()
        var title: String
        var text: String
        var mode: Mode
        /// The text is a string's own text, line breaks and all, saved as typed (not shell syntax to parse).
        var plain = false
        /// A boolean or a date is chosen with a control, so only a valid one can be set; nil: the text is edited
        /// (also after Edit as Text, the way to another type or to null).
        var pick: Pick?
        enum Pick: Equatable {
            case bool(Bool)
            /// The date chosen (to the second) and the value's own milliseconds, kept when the second is not changed.
            case date(Date, original: Int64)

            var value: BSON {
                switch self {
                case .bool(let b): return .bool(b)
                case .date(let d, let original):
                    // (A date at the ends of Int64 does not fit back from a Double: it stays what it was.)
                    guard let ms = Int64(exactly: (d.timeIntervalSince1970 * 1000).rounded()) else { return .datetime(original) }
                    // The control works in seconds: the same second is the same value, milliseconds and all.
                    let s = DateHint.seconds(ms)
                    if s == DateHint.seconds(original) { return .datetime(original) }
                    let (whole, over) = s.multipliedReportingOverflow(by: 1000)
                    return .datetime(over ? original : whole)
                }
            }
        }
        /// `replace` and `setField` are staged (saved with Save Changes); `insert` is sent at once.
        enum Mode { case replace(BSON), insert, setField(BSON, [MongoStep]) }
        var staged: Bool { if case .insert = mode { return false }; return true }
    }

    init(session: DBSession, driver: MongoDriver, db: String, collection: String) {
        self.session = session
        self.driver = driver
        self.db = db
        self.collection = collection
        // The view chosen in Settings; a choice made in the tab afterwards holds for this tab only.
        viewMode = DocViewMode(rawValue: MongoPrefs.value.defaultView) ?? .tree
        run()
    }

    /// Run, Find, ⌘↩ and Reload: asks first when there are staged edits (reading the page again drops them).
    func userRun() { guarded { [weak self] in self?.run() } }
    /// Find (the button, ⌘↩, Return in a query field): asks first when there are staged edits.
    func userFind(resetPage: Bool = false) { guarded { [weak self] in self?.find(resetPage: resetPage) } }

    /// A filter is applied, or one is written that was not run yet: there is something for `showAll` to take out.
    var canShowAll: Bool {
        let t = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        return hasFilter || !(t.isEmpty || t == "{}")
    }

    /// Takes the filter out and reads the collection from its first document; the projection, the sort and the limit stay.
    func showAll() {
        guarded { [weak self] in
            self?.filterText = "{}"
            self?.find(resetPage: true)
        }
    }

    /// The query builder's conditions, fields and sort, kept while the tab lives (`MongoQueryBuilderView`).
    var builder = MongoQueryBuilder.State()

    /// Writes the builder's find, projection and sort into their fields (replacing what they had) and runs it.
    func applyBuilder() {
        let known = MongoQueryBuilder.fields(docs)
        let t = MongoQueryBuilder.texts(builder, samples: Dictionary(known.map { ($0.path, $0.sample) }, uniquingKeysWith: { a, _ in a }))
        guarded { [weak self] in
            guard let self else { return }
            self.filterText = t.filter
            self.projectionText = t.projection
            self.sortText = t.sort
            if let n = Int(self.builder.limit.trimmingCharacters(in: .whitespaces)), (1...PageSizeMenu.maxRows).contains(n) { self.limit = n }
            self.find(resetPage: true)
        }
    }

    func run() {
        switch section {
        case .documents: find()
        case .aggregate: aggregate()
        case .indexes: loadMeta()
        case .stats: info.load()
        }
    }

    /// The Info section: documents (from the statistics; exact on demand), sizes, indexes and storage.
    @ObservationIgnored private(set) lazy var info = TableInfoModel(
        read: { [session, driver, db, collection] in
            try await session.perform {
                var stats: BSONDocument?, why: String?
                do { stats = try driver.collStats(db: db, coll: collection) } catch { why = error.localizedDescription }
                let type = (try? driver.listCollections(db: db))?.first { $0.name == collection }?.type
                return TableInfoReader.mongo(stats: stats, statsError: why, type: type)
            }
        },
        count: { [session, driver, db, collection] in
            Int64(try await session.perform(origin: .user) { try driver.count(db: db, coll: collection, filter: BSONDocument()) })
        })

    private func parseOptional(_ text: String, _ what: String) throws -> BSONDocument? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t != "{}" else { return nil }
        do { return try MongoJSON.parseDocument(t) } catch { throw DBError("\(L(what)): \(error.localizedDescription)") }
    }

    /// The sort of a find whose Sort field is empty, from Settings › Default sort: newest first (`{ _id: -1 }`, served by
    /// the `_id` index) for "Primary key, descending"; none otherwise, since the server's own order of a collection is
    /// already the order of insertion and a sort would only give the planner a reason to leave a filter's index.
    nonisolated static func defaultSort(_ setting: TableSettings.DefaultSort) -> BSONDocument? {
        setting == .keyDescending ? try? MongoJSON.parseDocument("{ _id: -1 }") : nil
    }

    /// The find of the tab without paging (or the whole collection): what Copy All and Export read.
    func querySpec(wholeCollection: Bool = false) throws -> MongoQuerySpec {
        var q = MongoQuerySpec(db: db, collection: collection)
        if wholeCollection { return q }
        q.filter = try parseOptional(filterText, "Filter") ?? BSONDocument()
        q.projection = try parseOptional(projectionText, "Projection")
        q.sort = try parseOptional(sortText, "Sort") ?? Self.defaultSort(TablePrefs.value.defaultSort)
        return q
    }

    /// How long the server may spend counting what a filter matches. A filter no index serves (a regular expression
    /// in the middle of a text, say) reads the whole collection to count; the page is there already, and the session
    /// sends one thing at a time, so a long count would hold the next find back. Past the limit there is no total.
    nonisolated static let countLimitMS = 4_000

    func find(resetPage: Bool = false) {
        if resetPage { self.skip = 0 }
        let d = driver, db = db, c = collection, skip = self.skip, lim = limit
        let filter: BSONDocument, proj: BSONDocument?, sort: BSONDocument?
        do {
            filter = try parseOptional(filterText, "Filter") ?? BSONDocument()
            proj = try parseOptional(projectionText, "Projection")
            sort = try parseOptional(sortText, "Sort") ?? Self.defaultSort(TablePrefs.value.defaultSort)
        } catch { self.error = error.localizedDescription; return }
        hasFilter = !filter.isEmpty
        let token = begin()
        let start = runStarted ?? Date()
        Task {
            do {
                let list = try await session.perform(origin: .user) {
                    try d.find(db: db, coll: c, filter: filter, projection: proj, sort: sort, skip: skip, limit: lim)
                }
                guard token == runToken else { return }   // cancelled, or a newer request
                running = false
                elapsed = Date().timeIntervalSince(start)
                // What came: the documents' size as the server sends them (BSON).
                received = list.reduce(0) { $0 + $1.encode().count }
                serverDocs = list
                resultVersion += 1
                docs = list.map { staging.current($0) }
                marks = MongoMarks.of(docs, staging)
                total = nil
                if let s = sort, s.count == 1, let e = s.elements.first, let dir = e.value.intValue, dir == 1 || dir == -1 {
                    appliedSort = (e.key, dir == 1)
                } else { appliedSort = nil }
                // An edit sent from a drilled level reads the page again and stays there; any other find (Run, paging,
                // Reload) goes back to the top.
                if keepDrill { keepDrill = false; refreshDrill() } else { leaveDrill() }
                version += 1
                buildTable()
                // The count after the page, so a slow count never holds the page back.
                counting = true
                let n = try? await session.perform(origin: .user) { () -> Int in
                    filter.isEmpty ? try d.estimatedCount(db: db, coll: c) : try d.count(db: db, coll: c, filter: filter, maxTimeMS: Self.countLimitMS)
                }
                guard token == runToken else { return }
                total = n
                counting = false
            } catch {
                guard token == runToken else { return }
                running = false
                elapsed = Date().timeIntervalSince(start)
                self.error = error.localizedDescription
            }
        }
    }

    /// Starts a request shown as running; returns its token.
    private func begin() -> Int {
        runToken += 1
        running = true
        counting = false
        error = nil
        runStarted = Date()
        runBase = driver.received.value
        return runToken
    }

    /// Cancel while a find or an aggregate runs: the views stop waiting at once and its answer is dropped. The
    /// driver has no way to interrupt a request on the wire, so the server finishes it, and the next request on this
    /// connection starts after it (the notice says so).
    func cancelRun() {
        guard running || counting else { return }
        let wasRunning = running
        runToken += 1
        running = false
        counting = false
        runStarted = nil
        if wasRunning {
            notice = L("Stopped waiting. The server may still be working on that request; the next one starts after it.")
        }
    }

    /// Builds the table of the current result (only while the table is shown; switching to it builds it).
    private func buildTable() {
        guard viewMode == .table, tableVersion != version else { return }
        tableVersion = version
        let list = docs, fl = flattened, v = version, s = appliedSort, mk = marks, offset = skip
        let gridVersion = Int(Date().timeIntervalSinceReferenceDate * 1000)
        Task {
            let t = await offMain { () -> MongoTable in
                var t = MongoTable.build(list, flattened: fl, version: gridVersion, sorted: s)
                t.grid.rowNumberOffset = offset
                MongoCollectionModel.mark(&t, mk)
                return t
            }
            guard v == version, fl == flattened else { return }
            table = t
        }
    }

    /// The staged edits on the table's cells: a cell whose value is changed, inside a changed value or holding one is
    /// edited; a document to be deleted is a deleted row.
    nonisolated static func mark(_ t: inout MongoTable, _ m: MongoMarks) {
        guard !m.isEmpty else { return }
        t.grid.deleted = m.deleted
        for row in m.changed.keys {
            let cols = Set(t.paths.indices.filter { m.touches(row, MongoDrill.steps(t.paths[$0])) })
            if !cols.isEmpty { t.grid.edited[row] = cols }
        }
    }

    // MARK: staged edits

    var hasChanges: Bool { !staging.isEmpty }
    var reviewLines: [MongoReviewLine] { MongoStaging.reviewLines(staging) }

    /// `docs` again from the page as read and the staged edits; every view redraws (the tree keeps what is expanded,
    /// the JSON view what is collapsed, a drilled level stays open).
    private func applyStaging() {
        docs = serverDocs.map { staging.current($0) }
        marks = MongoMarks.of(docs, staging)
        version += 1
        refreshDrill()
        buildTable()
    }

    private func stage(_ change: (inout MongoStaging) throws -> Void) {
        var s = staging
        do { try change(&s) } catch { self.error = error.localizedDescription; return }
        staging = s
        error = nil
        applyStaging()
    }

    /// Sets (nil: removes) the field at `path` of the page's document `i`.
    func stageField(_ i: Int, _ path: [MongoStep], _ value: BSON?) {
        guard docs.indices.contains(i) else { return }
        let d = docs[i]
        stage { try $0.set(d, at: path, to: value, seq: PendingSeq.next()) }
    }

    func removeField(_ n: DocNode) { stageField(n.docIndex, n.steps, nil) }

    /// Marks the page's document `i` for deletion, or takes the mark back.
    func setDeleted(_ i: Int, _ deleted: Bool) {
        guard docs.indices.contains(i) else { return }
        let d = docs[i]
        stage { try $0.setDeleted(d, deleted, seq: PendingSeq.next()) }
    }

    func discard(_ line: MongoReviewLine) {
        stage { $0.discard(line.key, path: line.kind == .deleted ? nil : line.path) }
        if reviewSelection == line.id { reviewSelection = nil }
    }

    func discardDocument(_ key: String) { stage { $0.discard(key) } }

    /// Discard All of the review panel: this tab's staged edits.
    func discardAll() {
        stage { $0.discardAll() }
        reviewSelection = nil
    }

    func togglePin(_ path: String) {
        guard !pinKey.isEmpty else { return }
        MongoPrefs.togglePin(pinKey, path)
        pins = MongoPrefs.pins(pinKey)
    }

    /// Runs `action` (which reads the page again) at once, or after asking when there are staged edits; going ahead
    /// discards them.
    func guarded(_ action: @escaping () -> Void) {
        guard hasChanges, let ask else { action(); return }
        ask(Confirmation(title: String(format: L("Discard %d unsaved changes in %@?"), staging.count, collection),
                         message: L("Reading the documents again drops the edits that are not saved yet."),
                         button: L("Discard Changes"), action: { [weak self] in
                             self?.staging.discardAll()
                             self?.reviewSelection = nil
                             action()
                         }))
    }

    /// A line of the review panel clicked: the value is shown in the view in use (the tree opens down to it, the
    /// table selects its cell or opens the level that holds it, the JSON view unfolds to its line).
    func reveal(_ line: MongoReviewLine) {
        reviewSelection = line.id
        guard let i = docs.firstIndex(where: { $0["_id"].map(MongoStaging.key) == line.key }) else {
            notice = String(format: L("The document %@ is not on this page."), line.shortID)
            return
        }
        switch viewMode {
        case .tree:
            treeActions.reveal(doc: i, steps: line.path)
        case .cards:
            cardActions.reveal(doc: i, steps: line.path)
        case .json:
            json.reveal(doc: i, dotted: line.dotted)
        case .table:
            revealInTable(i, line.path)
        }
    }

    private func revealInTable(_ i: Int, _ path: [MongoStep]) {
        // The value's own column (a top-level field, or a flattened one): that cell of the documents.
        if let c = table.paths.firstIndex(where: { MongoDrill.steps($0) == path }) {
            showTopCell(i, c)
            return
        }
        // Inside an object or array: the deepest one on the way opened as a level, the value's row selected there.
        var parent = Array(path.dropLast())
        while !parent.isEmpty && !MongoDrill.canDrill(MongoDrill.value(in: docs[i], parent)) { parent.removeLast() }
        guard !parent.isEmpty, let id = docs[i]["_id"] else {
            let c = path.first.flatMap { p in table.paths.firstIndex { MongoDrill.steps($0) == [p] } }
            showTopCell(i, c)
            return
        }
        drill = []
        savedStates = []
        push(DrillLevel(id: id, docIndex: i, path: parent))
        let rest = Array(path.dropFirst(parent.count))
        for (r, o) in drillOrder.enumerated() {
            if let c = drillTable.paths[o].firstIndex(where: { $0 == rest }) {
                drillGrid.reveal = GridReveal(row: r, column: drillTable.shape == .fields ? 1 : c)
                break
            }
        }
    }

    /// Selects a cell of the documents (back from a drilled level first).
    private func showTopCell(_ row: Int, _ column: Int?) {
        if drilled { goToLevel(0) }
        table.grid.reveal = GridReveal(row: row, column: column)
    }

    // MARK: PendingSource

    /// One pending change per document: its `updateOne` (or `deleteOne`) in shell form, its fields before and after.
    var pendingChanges: [PendingChange] {
        let db = db, c = collection
        return staging.entries.map { e in
            let key = e.key
            var p = PendingChange(id: "mongo/\(db)/\(c)/" + key, seq: e.seq, statement: MongoStaging.shellText(e, collection: c),
                                  label: c + " · _id " + MongoDrill.shortID(e.id),
                                  revert: { [weak self] in self?.discardDocument(key) },
                                  saved: { [weak self] _ in self?.markSaved(key) })
            p.transactional = false
            p.icon = e.deleted ? "trash" : "doc.text"
            p.mongo = MongoStaging.write(e, db: db, collection: c)
            p.fields = e.deleted ? [] : e.changes.map {
                PendingField(name: $0.dotted, before: $0.before.map(MongoStaging.valueText), after: $0.after.map(MongoStaging.valueText))
            }
            let row = ChangeRow(
                before: e.deleted ? e.original.elements.map { ChangeValue(name: $0.key, value: MongoStaging.valueText($0.value)) }
                    : e.changes.map { ChangeValue(name: $0.dotted, value: $0.before.map(MongoStaging.valueText)) },
                after: e.deleted ? [] : e.changes.map { ChangeValue(name: $0.dotted, value: $0.after.map(MongoStaging.valueText)) },
                docID: MongoEJSON.compact(e.id), docBefore: MongoEJSON.compact(e.original),
                docAfter: e.deleted ? nil : MongoEJSON.compact(e.current))
            p.history = ChangeDraft(op: e.deleted ? .delete : .update, schema: nil, table: c, rows: [row])
            return p
        }
    }

    /// The server kept the document's write: the page shows it as saved (a deleted document leaves the page).
    private func markSaved(_ key: String) {
        guard let e = staging.entry(key) else { return }
        if let i = serverDocs.firstIndex(where: { $0["_id"].map(MongoStaging.key) == key }) {
            if e.deleted { serverDocs.remove(at: i); total = total.map { max(0, $0 - 1) } } else { serverDocs[i] = e.current }
        }
        staging.remove(key)
        if reviewSelection?.hasPrefix(key + "\u{1}") == true { reviewSelection = nil }
        applyStaging()
    }

    /// Saves this tab's staged edits on their own, in the order they were made (the window's Save Changes saves them
    /// with every other pending change, in the order of Review Changes; the self-tests call this). nil when all were
    /// saved, else what failed and what stays pending.
    func saveOwn() async -> String? {
        let group = pendingChanges.sorted { $0.seq < $1.seq }
        guard !group.isEmpty else { return nil }
        let out = await MongoSave.run(group, session: session, driver: driver)
        if !out.affected.isEmpty { pendingSaveFinished() }
        return out.ok ? nil : MongoApply.failureText(out, labels: group.map(\.label))
    }

    /// After a save: with nothing left pending the page is read again (what the server has now); after a partial save
    /// the page stays as it is, with what is still pending.
    func pendingSaveFinished() {
        guard staging.isEmpty, section == .documents else { return }
        keepDrill = drilled
        find()
    }

    func aggregate() {
        let d = driver, db = db, c = collection
        let pipeline: [BSON]
        do {
            guard let a = try MongoJSON.parse(pipelineText).arrayValue else { throw DBError(L("The pipeline must be an array of stages: [ {...}, {...} ]")) }
            pipeline = a
        } catch { self.error = error.localizedDescription; return }
        let token = begin()
        let start = runStarted ?? Date()
        Task {
            do {
                let list = try await session.perform(origin: .user) { try d.aggregate(db: db, coll: c, pipeline: pipeline, limit: 1000) }
                guard token == runToken else { return }
                running = false
                elapsed = Date().timeIntervalSince(start)
                aggDocs = list
                aggVersion += 1
                aggRan = true
            } catch {
                guard token == runToken else { return }
                running = false
                elapsed = Date().timeIntervalSince(start)
                self.error = error.localizedDescription
            }
        }
    }

    func loadMeta() {
        let d = driver, db = db, c = collection
        Task {
            do {
                let (ix, st) = try await session.perform { (try d.indexes(db: db, coll: c), try? d.collStats(db: db, coll: c)) }
                indexes = ix
                stats = st
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    /// Sent at once (inserts, indexes): then the page is read again, staged edits kept.
    private func write(_ label: String, _ work: @escaping @Sendable (MongoDriver, String, String) throws -> String) {
        let d = driver, db = db, c = collection
        Task {
            do {
                notice = try await session.perform(origin: .user) { try work(d, db, c) }
                error = nil
                keepDrill = drilled && section == .documents
                run()
            } catch { self.error = error.localizedDescription }
        }
    }

    // MARK: editing (a document's edits are staged until Save Changes; inserts are sent at once)

    /// The page's document `i`, found again when an action made for it runs later (a menu chosen, a callback): by its
    /// `_id`, so a reload or another page never turns it into the document now at that place. A document without `_id`
    /// is found only while that place still holds the very same document.
    func locator(_ i: Int) -> () -> Int? {
        guard docs.indices.contains(i) else { return { nil } }
        return Self.locator(docs[i], at: i) { [weak self] in self?.docs ?? [] }
    }

    static func locator(_ doc: BSONDocument, at i: Int, in docs: @escaping () -> [BSONDocument]) -> () -> Int? {
        let id = doc["_id"]
        return {
            let now = docs()
            if let id { return now.firstIndex { $0["_id"] == id } }
            return now.indices.contains(i) && now[i] == doc ? i : nil
        }
    }

    func editDocument(_ i: Int) {
        guard docs.indices.contains(i) else { return }
        let d = docs[i]
        guard let id = d["_id"] else { error = L("This document has no _id, so it cannot be saved back."); return }
        if marks.deleted.contains(i) { error = MongoStaging.Problem.deleted.localizedDescription; return }
        editing = DocEdit(title: String(format: L("Edit document %@"), MongoJSON.shortValue(id, max: 60)), text: MongoJSON.format(d), mode: .replace(id))
    }

    func newDocument() { editing = DocEdit(title: L("Insert document"), text: "{\n  \n}", mode: .insert) }

    func duplicate(_ i: Int) {
        guard docs.indices.contains(i) else { return }
        var d = docs[i]
        d.elements.removeAll { $0.key == "_id" }
        editing = DocEdit(title: L("Insert a copy"), text: MongoJSON.format(d), mode: .insert)
    }

    func editValue(_ n: DocNode) { editField(n.docIndex, steps: n.steps) }

    /// Edit Value… on a line of the JSON view: the dotted path read against the document (a number inside an array is
    /// an element).
    func editValue(doc i: Int, dotted: String) {
        guard docs.indices.contains(i) else { return }
        var steps: [MongoStep] = [], cur: BSON? = .document(docs[i])
        for part in dotted.split(separator: ".", omittingEmptySubsequences: false).map(String.init) {
            if case .array? = cur, let n = Int(part) { steps.append(.index(n)) } else { steps.append(.key(part)) }
            cur = cur.flatMap { MongoDrill.value($0, [steps.last!]) }
        }
        editField(i, steps: steps)
    }

    func editField(_ i: Int, path: [String]) { editField(i, steps: MongoDrill.steps(path)) }

    /// Edits one value (a missing field starts as null); the change is staged.
    func editField(_ i: Int, steps: [MongoStep]) {
        guard docs.indices.contains(i), let id = docs[i]["_id"] else {
            error = L("This document has no _id, so it cannot be saved back."); return
        }
        if marks.deleted.contains(i) { error = MongoStaging.Problem.deleted.localizedDescription; return }
        let v = MongoDrill.value(in: docs[i], steps) ?? .null
        editing = Self.fieldEdit(id: id, steps, v)
    }

    func filterBy(_ n: DocNode) { filter(path: n.path, value: n.value) }

    func filter(path: [String], value: BSON) {
        guarded { [weak self] in
            guard let self else { return }
            self.filterText = Self.addingCondition(to: self.filterText, path.joined(separator: "."), value)
            self.find(resetPage: true)
        }
    }

    /// Filter by This Value adds its condition to the filter already there (the find then wants both), as the SQL
    /// filter bar keeps its rows: the text stays as typed and the condition goes before its closing brace. A field the
    /// filter already names takes the new value instead (the document is written out again); a filter that doesn't
    /// parse is replaced, since it couldn't run anyway.
    nonisolated static func addingCondition(to filter: String, _ key: String, _ value: BSON) -> String {
        let cond = "\(MongoJSON.quote(key)): \(MongoJSON.format(value, pretty: false))"
        let t = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, var doc = try? MongoJSON.parseDocument(t), !doc.isEmpty else { return "{ \(cond) }" }
        if doc[key] != nil {
            guard doc[key] != value else { return filter }
            doc[key] = value
            return MongoJSON.format(doc, pretty: t.contains("\n"))
        }
        guard t.hasSuffix("}") else { return "{ \(cond) }" }
        var head = String(t.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        if head.hasSuffix(",") { head.removeLast() }
        guard t.contains("\n") else { return head + ", " + cond + " }" }
        // A filter on several lines gets the condition on a line of its own, indented as the one before it.
        let last = head.split(separator: "\n").last.map(String.init) ?? ""
        let indent = String(last.prefix { $0 == " " || $0 == "\t" })
        return head + ",\n" + (indent.isEmpty ? "  " : indent) + cond + "\n}"
    }

    /// The sheet that sets one value: a string is edited as its own text (real line breaks, no quotes or escapes),
    /// anything else in shell syntax.
    static func fieldEdit(id: BSON, _ steps: [MongoStep], _ v: BSON) -> DocEdit {
        let title = String(format: L("Set %@"), steps.dotted)
        if case .string(let text) = v { return DocEdit(title: title, text: text, mode: .setField(id, steps), plain: true) }
        var edit = DocEdit(title: title, text: MongoJSON.format(v), mode: .setField(id, steps))
        switch v {
        case .bool(let b): edit.pick = .bool(b)
        case .datetime(let ms): edit.pick = .date(Date(timeIntervalSince1970: Double(ms) / 1000), original: ms)
        default: break
        }
        return edit
    }

    /// Returns an error message to show in the sheet, or nil when the edit was staged (or the insert sent).
    func save(_ edit: DocEdit) -> String? {
        switch edit.mode {
        case .replace(let id):
            guard let doc = try? MongoJSON.parseDocument(edit.text) else { return parseError(edit.text) }
            if let newId = doc["_id"], newId != id { return L("The _id cannot be changed; remove it or keep the original.") }
            guard let shown = docs.first(where: { $0["_id"] == id }) else { return L("The document is no longer on this page.") }
            var s = staging
            do { try s.replace(shown, with: doc, seq: PendingSeq.next()) } catch { return error.localizedDescription }
            staging = s
            applyStaging()
        case .insert:
            let docs: [BSONDocument]
            if let v = try? MongoJSON.parse(edit.text), let arr = v.arrayValue {
                docs = arr.compactMap { $0.documentValue }
                if docs.count != arr.count { return L("Every element of the array must be a document.") }
            } else if let doc = try? MongoJSON.parseDocument(edit.text) {
                docs = [doc]
            } else { return parseError(edit.text) }
            write("Insert") { d, db, c in String(format: L("Documents inserted: %d"), try d.insert(db: db, coll: c, docs: docs)) }
        case .setField(let id, let path):
            guard let v = edit.pick?.value ?? (edit.plain ? BSON.string(edit.text) : try? MongoJSON.parse(edit.text)) else {
                return parseError(edit.text)
            }
            guard let shown = docs.first(where: { $0["_id"] == id }) else { return L("The document is no longer on this page.") }
            var s = staging
            do { try s.set(shown, at: path, to: v, seq: PendingSeq.next()) } catch { return error.localizedDescription }
            staging = s
            applyStaging()
        }
        return nil
    }

    private func parseError(_ text: String) -> String {
        do { _ = try MongoJSON.parse(text); return L("Expected a document { ... }") } catch { return error.localizedDescription }
    }

    /// Delete Document: staged (marked red until Save Changes); again on a marked document takes the mark back.
    func delete(_ i: Int) {
        guard docs.indices.contains(i) else { return }
        guard docs[i]["_id"] != nil else { error = L("This document has no _id, so it cannot be saved back."); return }
        setDeleted(i, !marks.deleted.contains(i))
    }

    func createIndex(_ keysText: String, unique: Bool) -> String? {
        guard let keys = try? MongoJSON.parseDocument(keysText), !keys.isEmpty else { return parseError(keysText) }
        write("Create index") { d, db, c in
            try d.createIndex(db: db, coll: c, keys: keys, options: unique ? BSONDocument([("unique", .bool(true))]) : BSONDocument())
            return String(format: L("Index %@ created"), MongoDriver.indexName(keys))
        }
        return nil
    }

    func dropIndex(_ name: String) { write("Drop index") { d, db, c in try d.dropIndex(db: db, coll: c, name: name); return String(format: L("Index %@ dropped"), name) } }

    var shellCommand: String {
        var s = queryCommand
        if skip > 0 { s += ".skip(\(skip))" }
        return s + ".limit(\(limit))"
    }

    /// The find without paging (what Export and Copy All read).
    var queryCommand: String {
        var s = "db.getCollection(\(MongoJSON.quote(collection))).find(\(filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : filterText))"
        if !projectionText.trimmingCharacters(in: .whitespaces).isEmpty { s = s.replacingOccurrences(of: ")$", with: ", \(projectionText))", options: .regularExpression) }
        if !sortText.trimmingCharacters(in: .whitespaces).isEmpty { s += ".sort(\(sortText))" }
        return s
    }

    // MARK: table

    /// Header click: the server sorts by that field (a new find from the first page).
    func sort(column: Int, ascending: Bool) {
        guard table.paths.indices.contains(column) else { return }
        let p = table.name(column)
        guarded { [weak self] in
            self?.sortText = "{ \(MongoJSON.isIdentifier(p) ? p : MongoJSON.quote(p)): \(ascending ? 1 : -1) }"
            self?.find(resetPage: true)
        }
    }

    func clearSort() {
        guarded { [weak self] in
            self?.sortText = ""
            self?.find(resetPage: true)
        }
    }

    /// Previous / next page and the page size: ask first when there are staged edits.
    func goTo(skip n: Int) { guarded { [weak self] in self?.skip = max(0, n); self?.find() } }
    func setPageSize(_ n: Int) { guarded { [weak self] in self?.limit = n; self?.find(resetPage: true) } }
    /// Custom…: `n` documents after skipping `from`, exactly what the next find asks for.
    func setPage(limit n: Int, skip from: Int) { guarded { [weak self] in self?.limit = n; self?.skip = from; self?.find() } }

    /// Double-click on a cell: `$set` of that field; on the row number or `_id`, the whole document.
    func editCell(row: Int, column: Int?) {
        guard let c = column, table.paths.indices.contains(c), table.paths[c].first != "_id" else { editDocument(row); return }
        if docs.indices.contains(row), MongoDrill.canDrill(table.value(docs[row], column: c)) {
            drillInto(row, path: MongoDrill.steps(table.paths[c]))
            return
        }
        editField(row, steps: MongoDrill.steps(table.paths[c]))
    }

    // MARK: drill-down (Table view)

    /// One drilled level: a value inside one document of the page (found again by `_id` after a write).
    struct DrillLevel: Equatable {
        var id: BSON?
        var docIndex: Int
        var path: [MongoStep]
    }
    /// The levels opened, outermost first; empty: the documents of the page.
    private(set) var drill: [DrillLevel] = []
    private(set) var drillTable = MongoDrill.Table()
    /// What the grid shows at a drilled level (filtered and sorted locally).
    private(set) var drillGrid = GridData()
    /// Row shown -> row of `drillTable`.
    private(set) var drillOrder: [Int] = []
    /// Sorting and filtering inside a drilled level are local to that level's rows; the server is not asked.
    var drillFilter = "" { didSet { if drillFilter != oldValue { showDrill(restore: nil) } } }
    private(set) var drillSort: (column: Int, ascending: Bool)?
    /// Scroll position and selection of each level left by going deeper (0: the documents of the page).
    private var savedStates: [GridViewState] = []
    /// The grid of the Table view: its scroll position and selection are kept per level.
    let tableGrid = GridActions()
    private var keepDrill = false
    private var gridSerial = 0

    var drilled: Bool { !drill.isEmpty }
    var drillCrumbs: [String] {
        guard let l = drill.last else { return [] }
        return MongoDrill.crumbs(collection: collection, id: l.id ?? .null, path: l.path)
    }
    /// The grid the Table view shows.
    var shownGrid: GridData { drilled ? drillGrid : table.grid }

    private func nextGridVersion() -> Int {
        gridSerial += 1
        return Int(Date().timeIntervalSinceReferenceDate * 1000) * 16 + gridSerial % 16
    }

    /// The document a level belongs to, in the current page.
    private func document(_ l: DrillLevel) -> (index: Int, doc: BSONDocument)? {
        if let id = l.id, let i = docs.firstIndex(where: { $0["_id"] == id }) { return (i, docs[i]) }
        if l.id == nil, docs.indices.contains(l.docIndex) { return (l.docIndex, docs[l.docIndex]) }
        return nil
    }

    /// Opens `path` of the page's document `row` as a table.
    func drillInto(_ row: Int, path: [MongoStep]) {
        guard docs.indices.contains(row) else { return }
        push(DrillLevel(id: docs[row]["_id"], docIndex: row, path: path))
    }

    private func push(_ l: DrillLevel) {
        savedStates = Array(savedStates.prefix(drill.count))
        savedStates.append(tableGrid.viewState ?? GridViewState())
        drill.append(l)
        drillFilter = ""
        drillSort = nil
        tableSelection = []
        showDrill(restore: nil)
    }

    /// Back one level (⌘[, Escape when nothing is being edited).
    func drillBack() { goToLevel(drill.count - 1) }

    /// Keeps the first `n` levels (0: back to the documents), the scroll position and selection as they were left.
    func goToLevel(_ n: Int) {
        guard n >= 0, n < drill.count else { return }
        let state = savedStates.indices.contains(n) ? savedStates[n] : nil
        drill = Array(drill.prefix(n))
        savedStates = Array(savedStates.prefix(n))
        drillFilter = ""
        drillSort = nil
        // The grid puts the level's selection back without reporting it: the panel takes it from the same state.
        tableSelection = state?.selection ?? []
        if drilled {
            showDrill(restore: state)
        } else {
            table.grid.version = nextGridVersion()
            table.grid.restore = state
        }
    }

    /// A crumb: 0 the collection (the documents), 1 the document itself (its fields), then each step.
    func goToCrumb(_ i: Int) {
        guard let last = drill.last else { return }
        if i == 0 { goToLevel(0); return }
        let target = Array(last.path.prefix(i - 1))
        if let n = drill.firstIndex(where: { $0.path == target }) { goToLevel(n + 1); return }
        // The document itself (or a step skipped on the way in): opened in place of the deeper levels.
        drill = drill.filter { $0.path.count < target.count }
        savedStates = Array(savedStates.prefix(drill.count))
        push(DrillLevel(id: last.id, docIndex: last.docIndex, path: target))
    }

    /// Back to the documents at once (a new find).
    private func leaveDrill() {
        guard drilled else { return }
        drill = []
        savedStates = []
        drillFilter = ""
        drillSort = nil
    }

    /// After a write: every level read again from the new page; levels that are gone (the document left the page, the
    /// value is no longer a document or array) are closed.
    private func refreshDrill() {
        guard drilled else { return }
        let state = tableGrid.viewState
        while let l = drill.last {
            if let (_, d) = document(l), MongoDrill.canDrill(MongoDrill.value(in: d, l.path)) || (l.path.isEmpty && !d.isEmpty) { break }
            drill.removeLast()
        }
        savedStates = Array(savedStates.prefix(drill.count))
        if drilled { showDrill(restore: state) }
    }

    /// Builds the drilled level's table (small: one value of one document, on the main thread).
    private func showDrill(restore: GridViewState?) {
        guard let l = drill.last, let (_, d) = document(l), let v = l.path.isEmpty ? .document(d) : MongoDrill.value(in: d, l.path) else {
            drillTable = MongoDrill.Table(); drillOrder = []; drillGrid = GridData(version: nextGridVersion()); return
        }
        drillTable = MongoDrill.build(v)
        drillOrder = MongoDrill.order(drillTable, filter: drillFilter, sort: drillSort)
        var g = GridData(columns: drillTable.columns.map { ColumnInfo(name: $0, typeName: "") },
                         rows: drillOrder.map { drillTable.rows[$0] }, version: nextGridVersion())
        g.kinds = drillOrder.map { drillTable.kinds[$0] }
        g.numberColumns = GridData.numberColumns(kinds: g.kinds)
        if let i = document(l)?.index {
            for (r, o) in drillOrder.enumerated() {
                if marks.deleted.contains(i) { g.deleted.insert(r); continue }
                var cols = Set<Int>()
                for (c, rel) in drillTable.paths[o].enumerated() {
                    guard let rel, drillTable.shape != .fields || c == 1 else { continue }
                    if marks.touches(i, l.path + rel) { cols.insert(c) }
                }
                if !cols.isEmpty { g.edited[r] = cols }
            }
        }
        if let s = drillSort { g.sorted = GridSort(column: s.column, ascending: s.ascending) }
        g.restore = restore
        drillGrid = g
    }

    /// Path (from the drilled value) of a shown cell: the cell's own, or for `#` and the row number the element.
    private func drillPath(row: Int, column: Int?) -> [MongoStep]? {
        guard drillOrder.indices.contains(row) else { return nil }
        let r = drillOrder[row]
        if let c = column, drillTable.paths[r].indices.contains(c), let p = drillTable.paths[r][c] { return p }
        switch drillTable.shape {
        case .documents, .values: return [.index(r)]
        case .fields: return drillTable.paths[r].first ?? nil
        }
    }

    /// Double-click or Return in a drilled level: a document or array opens one level deeper; anything else is edited
    /// with `$set` on its full dotted path (arrays by index).
    func drillCell(row: Int, column: Int?) {
        guard let l = drill.last, let rel = drillPath(row: row, column: column), let (_, d) = document(l) else { return }
        let full = l.path + rel
        let v = MongoDrill.value(in: d, full)
        if MongoDrill.canDrill(v) { push(DrillLevel(id: l.id, docIndex: l.docIndex, path: full)); return }
        editDrilled(full, value: v)
    }

    private func editDrilled(_ full: [MongoStep], value: BSON?) {
        guard let l = drill.last, let id = l.id else { error = L("This document has no _id, so it cannot be saved back."); return }
        if let i = document(l)?.index, marks.deleted.contains(i) { error = MongoStaging.Problem.deleted.localizedDescription; return }
        editing = Self.fieldEdit(id: id, full, value ?? .null)
    }

    // MARK: document panel (Table view)

    /// The panel beside the Table view's grid, as the Row panel of a table: the selected row's value field by field.
    var showDetail = true
    var detailSearch = ""
    @ObservationIgnored var detailWidth: CGFloat = 280
    /// The rows selected in the Table view's grid, at the level shown.
    var tableSelection = IndexSet()

    /// One field of the panel. `id` names the document and the path, so a field of another row is another view and
    /// text typed and not committed never lands in the row selected next.
    struct PanelField: Identifiable, Equatable {
        var id: String
        var name: String
        var type: String
        /// What an editor starts from: a string's own text, anything else in shell syntax on one line.
        var text: String
        var kind: GridCellKind
        var doc: BSON?
        var path: [MongoStep]
        var value: BSON
        var container: Bool
        /// An array's element: listed in its own order whatever the field order chosen.
        var indexed: Bool
        /// Edited in the panel; false for `_id`, a marked-for-deletion document, one without `_id`, and text too long
        /// to edit in a field (a click opens the sheet).
        var editable: Bool
        /// Has a staged change.
        var edited: Bool
        var isString: Bool { if case .string = value { return true }; return false }
    }
    /// The panel never lists more fields than this (an array of a hundred thousand numbers is read in the grid), and
    /// edits in place text up to this long.
    static let panelLimit = 1_000
    static let panelTextLimit = 20_000

    /// What the panel shows: the selected document, or at a drilled level the selected row's value, with its path
    /// from the document root.
    private func panelTarget() -> (doc: Int, path: [MongoStep], value: BSON)? {
        guard tableSelection.count == 1, let r = tableSelection.first else { return nil }
        guard let l = drill.last else { return docs.indices.contains(r) ? (r, [], .document(docs[r])) : nil }
        guard let (i, d) = document(l), let rel = drillPath(row: r, column: nil),
              let v = MongoDrill.value(in: d, l.path + rel) else { return nil }
        return (i, l.path + rel, v)
    }

    var panelHasRow: Bool { panelTarget() != nil }

    /// The fields of the selected value: a document's fields, an array's elements, or the one scalar. `hidden`: how
    /// many are left out past `panelLimit`. The search keeps those whose name or value contains it; `alphabetical`
    /// sorts a document's fields by name (an array keeps its order).
    func panelFields(alphabetical: Bool) -> (shown: [PanelField], hidden: Int) {
        guard let t = panelTarget(), docs.indices.contains(t.doc) else { return ([], 0) }
        let id = docs[t.doc]["_id"], gone = marks.deleted.contains(t.doc)
        let key = id.map { MongoJSON.format($0, pretty: false) } ?? "#\(t.doc)"
        var out: [PanelField] = []
        func add(_ name: String, _ v: BSON, _ p: [MongoStep], indexed: Bool) {
            let kind = MongoTable.cell(v).1
            var text: String
            if case .string(let s) = v { text = s } else { text = MongoDrill.canDrill(v) ? MongoTablePreview.text(v, max: 200) : MongoJSON.format(v, pretty: false) }
            let long = text.utf8.count > Self.panelTextLimit
            if long { text = String(text.prefix(Self.panelTextLimit)) + "…" }
            out.append(PanelField(id: key + "/" + p.dotted, name: name, type: MongoDrill.typeLabel(v), text: text, kind: kind, doc: id,
                                  path: p, value: v, container: MongoDrill.canDrill(v), indexed: indexed,
                                  editable: id != nil && !gone && !long && p.first != .key("_id") && !p.isEmpty,
                                  edited: marks.touches(t.doc, p)))
        }
        switch t.value {
        case .document(let d): for (k, e) in d.elements { add(k, e, t.path + [.key(k)], indexed: false) }
        case .array(let a): for (i, e) in a.enumerated() { add(MongoStep.index(i).crumb, e, t.path + [.index(i)], indexed: true) }
        default: add(t.path.last?.crumb ?? "value", t.value, t.path, indexed: true)
        }
        let q = detailSearch.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            out = out.filter { $0.name.range(of: q, options: opts) != nil || $0.text.range(of: q, options: opts) != nil }
        }
        if alphabetical, out.first?.indexed == false {
            out.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        let hidden = max(0, out.count - Self.panelLimit)
        return (Array(out.prefix(Self.panelLimit)), hidden)
    }

    private func panelDoc(_ f: PanelField) -> Int? {
        guard let id = f.doc else { return nil }
        return docs.firstIndex { $0["_id"] == id }
    }

    /// A click on a field that is not edited in place: a document or array opens as a level of the Table view (the
    /// breadcrumb leads back); `_id` opens the whole document, as its cell does; anything else opens the sheet.
    func openPanelField(_ f: PanelField) {
        guard let i = panelDoc(f) ?? panelTarget()?.doc, docs.indices.contains(i) else { return }
        if f.container { push(DrillLevel(id: docs[i]["_id"], docIndex: i, path: f.path)); return }
        if f.path == [.key("_id")] || f.path.isEmpty { editDocument(i); return }
        editField(i, steps: f.path)
    }

    /// Text committed in a field of the panel: staged as a `$set`, like an edit in the sheet. A string stays a string,
    /// exactly as typed; any other value is read as shell syntax (so `null`, `42`, `true`, `ISODate('…')`, and a
    /// quoted text to turn it into a string). Returns the problem to show under the field, or nil.
    func setPanelField(_ f: PanelField, text: String) -> String? {
        guard let i = panelDoc(f) else { return L("The document is no longer on this page.") }
        let v: BSON
        if f.isString { v = .string(text) } else {
            do { v = try MongoJSON.parse(text) } catch { return error.localizedDescription }
        }
        guard v != f.value else { return nil }
        var st = staging
        do { try st.set(docs[i], at: f.path, to: v, seq: PendingSeq.next()) } catch { return error.localizedDescription }
        staging = st
        error = nil
        applyStaging()
        return nil
    }

    func sortDrilled(column: Int, ascending: Bool) {
        drillSort = (column, ascending)
        showDrill(restore: nil)
    }

    func drillRowMenu(rows: IndexSet, column: Int?) -> [GridMenuItem] {
        guard rows.count == 1, let row = rows.first, let l = drill.last, let rel = drillPath(row: row, column: column),
              let (_, d) = document(l) else { return [] }
        let full = l.path + rel
        let v = MongoDrill.value(in: d, full)
        var items: [GridMenuItem] = []
        if MongoDrill.canDrill(v) {
            items.append(GridMenuItem(title: String(format: L("Open %@"), rel.last?.crumb ?? "")) { [weak self] in self?.drillCell(row: row, column: column) })
        }
        if l.id != nil {
            items.append(GridMenuItem(title: L("Edit Value…")) { [weak self] in self?.editDrilled(full, value: v) })
            if case .key? = full.last, v != nil, let i = document(l)?.index {
                let at = locator(i)
                items.append(GridMenuItem(title: L("Remove Field")) { [weak self] in if let i = at() { self?.stageField(i, full, nil) } })
            }
        }
        items.append(.separator)
        if let v { items.append(GridMenuItem(title: L("Copy Value")) { copyToPasteboard(copyText(of: v)) }) }
        items.append(GridMenuItem(title: L("Copy Field Path")) { copyToPasteboard(MongoDrill.dotted(full)) })
        // Every row of a drilled level is inside the one document of the breadcrumb.
        if let id = l.id { items.append(GridMenuItem(title: MongoIDText.title(1)) { copyToPasteboard(MongoIDText.text(id)) }) }
        if l.id != nil {
            items.append(GridMenuItem(title: L("Edit Document…")) { [weak self] in
                guard let self, let (i, _) = self.document(l) else { return }
                self.editDocument(i)
            })
        }
        return items
    }

    func tableRowMenu(rows: IndexSet, column: Int?) -> [GridMenuItem] {
        var items: [GridMenuItem] = []
        let list = rows.filter { docs.indices.contains($0) }
        guard let first = list.first else { return items }
        let path = column.flatMap { table.paths.indices.contains($0) ? table.paths[$0] : nil }
        let value = path.flatMap { MongoTable.lookup(docs[first], $0) }
        // The actions find the document again by its _id when chosen (the page may have changed meanwhile).
        let at = locator(first)
        if list.count == 1, let path, MongoDrill.canDrill(value) {
            items.append(GridMenuItem(title: String(format: L("Open %@"), path.joined(separator: "."))) { [weak self] in
                if let i = at() { self?.drillInto(i, path: MongoDrill.steps(path)) }
            })
        }
        if list.count == 1 {
            items.append(GridMenuItem(title: L("Edit Document…")) { [weak self] in if let i = at() { self?.editDocument(i) } })
            if let path, path.first != "_id", !marks.deleted.contains(first) {
                items.append(GridMenuItem(title: L("Edit Value…")) { [weak self] in if let i = at() { self?.editField(i, path: path) } })
                if value != nil {
                    items.append(GridMenuItem(title: L("Remove Field")) { [weak self] in if let i = at() { self?.stageField(i, MongoDrill.steps(path), nil) } })
                }
            }
            if let path, let value, !value.isContainer {
                items.append(GridMenuItem(title: L("Filter by This Value")) { [weak self] in self?.filter(path: path, value: value) })
            }
            items.append(.separator)
        }
        let chosen = list.map { docs[$0] }
        items.append(GridMenuItem(title: list.count == 1 ? L("Copy Document") : String(format: L("Copy %d Documents"), list.count)) {
            copyToPasteboard(list.count == 1 ? MongoEJSON.pretty(chosen[0]) : MongoEJSON.array(chosen))
        })
        if let ids = MongoIDText.lines(chosen) {
            let n = chosen.filter { $0["_id"] != nil }.count
            items.append(GridMenuItem(title: MongoIDText.title(n)) { copyToPasteboard(ids) })
        }
        if list.count == 1, let value { items.append(GridMenuItem(title: L("Copy Value")) { copyToPasteboard(copyText(of: value)) }) }
        if let path { items.append(GridMenuItem(title: L("Copy Field Path")) { copyToPasteboard(path.joined(separator: ".")) }) }
        if list.count == 1 {
            items.append(.separator)
            items.append(GridMenuItem(title: L("Duplicate Document")) { [weak self] in if let i = at() { self?.duplicate(i) } })
            if marks.deleted.contains(first) {
                items.append(GridMenuItem(title: L("Discard Deletion")) { [weak self] in if let i = at() { self?.delete(i) } })
            } else {
                items.append(GridMenuItem(title: L("Delete Document"), destructive: true) { [weak self] in if let i = at() { self?.delete(i) } })
            }
        }
        return items
    }

    func tableHeaderMenu(column c: Int) -> [GridMenuItem] {
        guard table.paths.indices.contains(c) else { return [] }
        let path = table.paths[c], name = table.name(c)
        var items = [
            GridMenuItem(title: L("Sort Ascending")) { [weak self] in self?.sort(column: c, ascending: true) },
            GridMenuItem(title: L("Sort Descending")) { [weak self] in self?.sort(column: c, ascending: false) },
        ]
        if appliedSort != nil || !sortText.trimmingCharacters(in: .whitespaces).isEmpty {
            items.append(GridMenuItem(title: L("Clear Sort")) { [weak self] in self?.clearSort() })
        }
        items.append(.separator)
        if table.flattenable.contains(c) {
            items.append(GridMenuItem(title: String(format: L("Flatten %@ into Columns"), name)) { [weak self] in self?.flattened.insert(path) })
        }
        // The flattened column this one came from (itself, or the nearest parent).
        if let parent = (1...path.count).reversed().map({ Array(path.prefix($0)) }).first(where: { flattened.contains($0) }) {
            items.append(GridMenuItem(title: String(format: L("Show %@ in One Column"), parent.joined(separator: "."))) { [weak self] in
                guard let self else { return }
                self.flattened = self.flattened.filter { !$0.starts(with: parent) }
            })
        }
        if !table.flattenable.isEmpty {
            items.append(GridMenuItem(title: L("Flatten Every Object Column")) { [weak self] in
                guard let self else { return }
                self.flattened.formUnion(self.table.flattenable.map { self.table.paths[$0] })
            })
        }
        if !flattened.isEmpty {
            items.append(GridMenuItem(title: L("Show Objects in One Column")) { [weak self] in self?.flattened = [] })
        }
        items.append(.separator)
        items.append(GridMenuItem(title: L("Copy Field Path")) { copyToPasteboard(name) })
        return items
    }

    // MARK: copy

    func copyPage() {
        copyToPasteboard(MongoEJSON.array(docs))
        notice = String(format: L("Copied %d documents as JSON"), docs.count)
    }

    /// Copy All: counts the whole result first, asks above `copyAllConfirm` documents, refuses above `copyAllCap`.
    func copyAllResults() {
        guard transfer == nil else { return }
        let spec: MongoQuerySpec
        do { spec = try querySpec() } catch { self.error = error.localizedDescription; return }
        let d = driver
        Task {
            do {
                let n = try await session.perform(origin: .user) { try d.count(db: spec.db, coll: spec.collection, filter: spec.filter) }
                if n > MongoTransfer.copyAllCap {
                    error = String(format: L("The query returns %d documents, more than Copy All copies (%d). Use Export instead."), n, MongoTransfer.copyAllCap)
                } else if n > MongoTransfer.copyAllConfirm {
                    copyAllCount = n
                } else {
                    runCopyAll(expected: n)
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    func runCopyAll(expected: Int) {
        guard transfer == nil, let spec = try? querySpec() else { return }
        let progress = MongoTransferProgress(title: L("Copying documents"), total: expected)
        transfer = progress
        Task {
            let r = await MongoTransfer.copyAll(session: session, driver: driver, query: spec, progress: progress)
            transfer = nil
            switch r.ending {
            case .finished:
                copyToPasteboard(r.text)
                notice = String(format: L("Copied %d documents as JSON"), r.documents)
            case .cancelled: notice = L("Copy cancelled; the clipboard was not changed.")
            case .failed(let m): error = m
            }
        }
    }

    // MARK: paste

    func pasteFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string) else { error = L("The clipboard has no text."); return }
        paste(text)
    }

    /// Reads `text` as documents and opens the paste sheet (nothing is inserted before the person confirms).
    func paste(_ text: String) {
        guard transfer == nil, pasteDraft == nil else { return }
        Task {
            let parsed = await offMain { () -> Result<MongoPaste.Parsed, Error> in
                Result { try MongoPaste.parse(text) }
            }
            switch parsed {
            case .success(let p):
                var draft = PasteDraft(parsed: p)
                var seen = Set<String>()
                for d in p.docs { if let id = d["_id"], !seen.insert(MongoEJSON.compact(id)).inserted { draft.repeated += 1 } }
                pasteDraft = draft
                checkExistingIDs(draft.id, p.docs)
            case .failure(let e):
                error = L("Nothing to paste: ") + e.localizedDescription
            }
        }
    }

    /// Counts how many of the pasted `_id`s the collection already has (the first 5,000, in queries of 1,000).
    private func checkExistingIDs(_ draftID: UUID, _ docs: [BSONDocument]) {
        let ids = Array(docs.compactMap { $0["_id"] }.prefix(5000))
        guard !ids.isEmpty else { pasteDraft?.existing = 0; return }
        let d = driver, db = db, c = collection
        Task {
            let found = try? await session.perform(origin: .user) { () -> Int in
                var n = 0
                for start in stride(from: 0, to: ids.count, by: 1000) {
                    let part = Array(ids[start..<min(start + 1000, ids.count)])
                    let filter = BSONDocument([("_id", .document(BSONDocument([("$in", .array(part))])))])
                    n += try d.count(db: db, coll: c, filter: filter)
                }
                return n
            }
            guard pasteDraft?.id == draftID else { return }
            pasteDraft?.existing = found
            pasteDraft?.checked = ids.count
        }
    }

    func insertPasted(_ draft: PasteDraft) {
        pasteDraft = nil
        guard transfer == nil else { return }
        let progress = MongoTransferProgress(title: L("Inserting documents"), total: draft.parsed.docs.count)
        transfer = progress
        Task {
            let r = await MongoTransfer.insert(session: session, driver: driver, db: db, collection: collection, docs: draft.parsed.docs,
                                               newIDs: draft.newIDs, progress: progress)
            transfer = nil
            report = Self.report(L("Paste"), r)
            find()
        }
    }

    static func report(_ title: String, _ r: MongoTransfer.InsertReport, extra: [String] = []) -> TransferReport {
        var lines = [String(format: L("Inserted %d of %d documents."), r.inserted, r.total)]
        if r.failed > 0 { lines.append(String(format: L("Failed: %d"), r.failed)) }
        switch r.ending {
        case .finished: break
        case .cancelled: lines.append(L("Cancelled: the documents inserted before stay in the collection."))
        case .failed(let m): lines.append(L("Stopped: ") + m + " " + L("The documents inserted before stay in the collection."))
        }
        lines += extra
        return TransferReport(title: title, lines: lines, failures: r.failures, failed: r.failed)
    }

    // MARK: export

    func beginExport() {
        guard transfer == nil else { return }
        section = .documents
        var draft = ExportDraft(query: queryCommand)
        let spec = try? querySpec()
        draft.wholeCollection = spec == nil
        exportDraft = draft
        let d = driver, db = db, c = collection, id = draft.id
        Task {
            let counts = try? await session.perform(origin: .user) { () -> (Int?, Int?) in
                var q: Int?
                if let f = spec?.filter { q = try? d.count(db: db, coll: c, filter: f) }
                return (q, try? d.estimatedCount(db: db, coll: c))
            }
            guard exportDraft?.id == id else { return }
            exportDraft?.queryCount = counts?.0
            exportDraft?.collectionCount = counts?.1
        }
    }

    func runExport(_ draft: ExportDraft) {
        exportDraft = nil
        guard transfer == nil else { return }
        let spec: MongoQuerySpec
        do { spec = try querySpec(wholeCollection: draft.wholeCollection) } catch { self.error = error.localizedDescription; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = collection + "." + draft.options.format.fileExtension
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: draft.options.format.fileExtension) ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let progress = MongoTransferProgress(title: String(format: L("Exporting to %@"), url.lastPathComponent),
                                             total: draft.wholeCollection ? draft.collectionCount : draft.queryCount)
        transfer = progress
        Task {
            let r = await MongoTransfer.export(session: session, driver: driver, query: spec, options: draft.options, to: url, progress: progress)
            transfer = nil
            switch r.ending {
            case .finished:
                notice = draft.options.format == .csv
                    ? String(format: L("Exported %d documents (%d columns) to %@"), r.documents, r.columns, url.lastPathComponent)
                    : String(format: L("Exported %d documents to %@"), r.documents, url.lastPathComponent)
            case .cancelled: notice = L("Export cancelled; no file was written.")
            case .failed(let m): error = String(format: L("Export failed after %d documents; no file was written. %@"), r.documents, m)
            }
        }
    }

    // MARK: import

    func beginImport() {
        guard transfer == nil else { return }
        section = .documents
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(format: L("Choose a JSON, NDJSON or CSV file to import into %@"), collection)
        var types: [UTType] = [.json, .commaSeparatedText, .tabSeparatedText, .plainText]
        for e in ["ndjson", "jsonl", "tsv", "csv"] { if let t = UTType(filenameExtension: e) { types.append(t) } }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openImport(url)
    }

    /// The import sheet for `url` (also used by the screenshots).
    func openImport(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        var draft = ImportDraft(url: url, isCSV: ["csv", "tsv", "txt", "tab"].contains(ext))
        if draft.isCSV {
            let sample = (try? FileHandle(forReadingFrom: url)).flatMap { h in defer { try? h.close() }; return try? h.read(upToCount: 64 << 10) } ?? Data()
            draft.detected = CSVRowReader.detectDelimiter([UInt8](sample), fileExtension: ext)
            draft.csv.delimiter = draft.detected
        }
        importDraft = draft
        loadImportPreview()
    }

    func loadImportPreview() {
        guard let draft = importDraft else { return }
        let url = draft.url, format = draft.format, id = draft.id
        Task {
            let p = await offMain { MongoTransfer.preview(url: url, format: format) }
            guard importDraft?.id == id, importDraft?.format == format else { return }
            importDraft?.preview = p
        }
    }

    func runImport(_ draft: ImportDraft) {
        importDraft = nil
        guard transfer == nil else { return }
        let progress = MongoTransferProgress(title: String(format: L("Importing %@"), draft.url.lastPathComponent))
        transfer = progress
        Task {
            let r = await MongoTransfer.importFile(session: session, driver: driver, db: db, collection: collection, url: draft.url,
                                                   format: draft.format, newIDs: draft.newIDs, progress: progress)
            transfer = nil
            var extra: [String] = []
            if r.blankLines > 0 { extra.append(String(format: L("%d blank lines skipped."), r.blankLines)) }
            if r.nonUTF8Cells > 0 { extra.append(String(format: L("%d cells were not UTF-8 and were read as Windows-1252."), r.nonUTF8Cells)) }
            report = Self.report(String(format: L("Import of %@"), draft.url.lastPathComponent), r, extra: extra)
            find()
        }
    }
}

struct MongoCollectionView: View {
    @Bindable var model: MongoCollectionModel

    private func transferMenu(iconOnly: Bool) -> some View {
        Menu {
            Button("Export…") { model.beginExport() }
            Button("Import…") { model.beginImport() }
            Divider()
            Button("Paste Documents…") { model.pasteFromClipboard() }
        } label: {
            if iconOnly { Image(systemName: "arrow.up.arrow.down").accessibilityLabel(L("Import and Export")) }
            else { Label("Import and Export", systemImage: "arrow.up.arrow.down") }
        }
        .fixedSize()
        .disabled(model.transfer != nil)
        .help("Export documents to a file, import them from one, or paste them")
    }

    private var sectionPicker: some View {
        SegmentedPicker(selection: $model.section, options: CollectionSection.allCases.map { ($0, L($0.rawValue)) })
    }

    /// The sections as a pop-up, for when the segmented control does not fit.
    private var sectionMenu: some View {
        Picker("", selection: $model.section) {
            ForEach(CollectionSection.allCases, id: \.self) { Text(verbatim: L($0.rawValue)).tag($0) }
        }.valuePopUp()
        .pickerStyle(.menu).labelsHidden().fixedSize()
    }

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: model.collection, subtitle: String(format: L("Collection in %@"), model.db)) {
                if model.running { ProgressView().controlSize(.small) }
                // Narrow windows (and longer translations): the menu keeps only its icon, then the sections become a
                // pop-up. Every control keeps its natural width, so none is drawn over another or cut at the edge.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { transferMenu(iconOnly: false); sectionPicker }
                    HStack(spacing: 10) { transferMenu(iconOnly: true); sectionPicker }
                    HStack(spacing: 10) { transferMenu(iconOnly: true); sectionMenu }
                }
                // Back to Documents with staged edits: the page stays as it is (reading it again would drop them).
                .onChange(of: model.section) { _, s in if s != .documents || !model.hasChanges { model.run() } }
            }
            Divider()
            if let e = model.error { ErrorBanner(text: e) { model.error = nil } }
            if let n = model.notice { NoticeBanner(text: n) { model.notice = nil } }
            switch model.section {
            case .documents: documents
            case .aggregate: AggregatePane(model: model)
            case .indexes: IndexesPane(model: model)
            case .stats: TableInfoPanel(model: model.info)
            }
            if model.hasChanges && model.section != .documents { Divider(); MongoReviewPanel(model: model) }
        }
        .appSheet(item: $model.editing) { edit in DocumentEditorSheet(edit: edit, model: model).environment(\.locale, Localization.locale) }
        .appSheet(item: $model.pasteDraft) { d in MongoPasteSheet(draft: d, model: model).environment(\.locale, Localization.locale) }
        .appSheet(item: $model.exportDraft) { d in MongoExportSheet(draft: d, model: model).environment(\.locale, Localization.locale) }
        .appSheet(item: $model.importDraft) { _ in MongoImportSheet(model: model).environment(\.locale, Localization.locale) }
        .appSheet(item: $model.report) { r in MongoReportSheet(report: r).environment(\.locale, Localization.locale) }
        .alert(String(format: L("Copy %d documents?"), model.copyAllCount ?? 0), isPresented: Binding(
            get: { model.copyAllCount != nil }, set: { if !$0 { model.copyAllCount = nil } })) {
            Button("Copy") { let n = model.copyAllCount ?? 0; model.copyAllCount = nil; model.runCopyAll(expected: n) }
            Button("Cancel", role: .cancel) { model.copyAllCount = nil }
        } message: {
            Text("Every document of the query, without paging, goes to the clipboard as one JSON array.")
        }
    }

    private var documents: some View {
        VStack(spacing: 0) {
            QueryFields(model: model)
            Divider()
            DocViewStack(mode: model.viewMode) { mode in
                switch mode {
                case .tree:
                    DocumentTree(docs: model.docs, version: model.version, marks: model.marks, pins: model.pins,
                                 compact: TablePrefs.value.mongoTreeCompact,
                                 onEditDocument: { model.editDocument($0) }, onEditValue: { model.editValue($0) },
                                 onDuplicate: { model.duplicate($0) }, onDelete: { model.delete($0) },
                                 onFilterBy: { model.filterBy($0) }, onPaste: { model.pasteFromClipboard() },
                                 onTogglePin: { model.togglePin($0) }, onRemoveField: { model.removeField($0) },
                                 onRestore: { model.delete($0) }, actions: model.treeActions)
                case .cards:
                    DocumentCards(docs: model.docs, version: model.version, marks: model.marks, pins: model.pins,
                                  compact: TablePrefs.value.mongoTreeCompact, raw: TablePrefs.value.mongoCardsRaw,
                                  onEditDocument: { model.editDocument($0) }, onEditValue: { model.editValue($0) },
                                  onDuplicate: { model.duplicate($0) }, onDelete: { model.delete($0) },
                                  onFilterBy: { model.filterBy($0) }, onPaste: { model.pasteFromClipboard() },
                                  onTogglePin: { model.togglePin($0) }, onRemoveField: { model.removeField($0) },
                                  onRestore: { model.delete($0) }, actions: model.cardActions)
                case .json:
                    MongoJSONView(controller: model.json, docs: model.docs, version: model.version, marks: model.marks,
                                  result: model.resultVersion, lineBreaks: TablePrefs.value.mongoJSONLineBreaks,
                                  onEditDocument: { model.editDocument($0) }, onEditValue: { model.editValue(doc: $0, dotted: $1) },
                                  onPaste: { model.pasteFromClipboard() })
                    .overlay { JSONBuildingOverlay(progress: model.json.progress) }
                case .table:
                    SidePaneSplit(edge: .trailing, width: model.detailWidth, minWidth: 200, maxWidth: 560, showSide: model.showDetail,
                                  onResize: { model.detailWidth = $0 }) {
                        MongoRowPanel(model: model)
                    } main: {
                    VStack(spacing: 0) {
                        if model.drilled {
                            DrillBar(model: model).glassBand()
                            Divider().bandDivider()
                        }
                        DataGrid(data: model.shownGrid, callbacks: model.drilled
                            ? GridCallbacks(
                                onSelect: { model.tableSelection = $0 },
                                onSort: { model.sortDrilled(column: $0, ascending: $1) },
                                onDoubleClickCell: { model.drillCell(row: $0, column: $1) },
                                rowMenu: { model.drillRowMenu(rows: $0, column: $1) },
                                onEscape: { model.drillBack() })
                            : GridCallbacks(
                                onSelect: { model.tableSelection = $0 },
                                onSort: { model.sort(column: $0, ascending: $1) },
                                onDoubleClickCell: { model.editCell(row: $0, column: $1) },
                                rowMenu: { model.tableRowMenu(rows: $0, column: $1) },
                                headerMenu: { model.tableHeaderMenu(column: $0) },
                                onPaste: { model.pasteFromClipboard() }),
                                 actions: model.tableGrid)
                        .widths(ColumnWidths.key(connection: model.session.config.id, "mongo", model.db, model.collection, model.drilled ? "drilled" : nil))
                        // The documents' place is kept across tab switches; a drilled level has its own way back up
                        // (`GridData.restore`) and is not kept.
                        .remembers(model.drilled ? nil : "documents")
                    }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if model.running {
                    RunningOverlay(started: model.runStarted, what: L("Reading the documents…"), received: { model.runReceived() }) { model.cancelRun() }
                } else if model.docs.isEmpty, model.version > 0 || model.error != nil {
                    ResultEmptyState(failed: model.error != nil, filtered: model.hasFilter,
                                     showAll: model.hasFilter ? { model.showAll() } : nil)
                }
            }
            if let t = model.transfer { Divider(); MongoTransferStrip(progress: t) }
            if model.hasChanges { Divider(); MongoReviewPanel(model: model) }
            Divider()
            BottomBar {
                SegmentedPicker(selection: $model.viewMode, options: DocViewMode.allCases.map { ($0, L($0.rawValue)) })
                // Short of room, the button keeps only its icon (the segmented control keeps its natural width).
                ViewThatFits(in: .horizontal) {
                    Button { model.newDocument() } label: { Label("Insert", systemImage: "plus") }.fixedSize()
                    Button { model.newDocument() } label: { Image(systemName: "plus") }.iconControl(L("Insert"), help: L("Insert a document")).fixedSize()
                }
                .help("Insert a document")
                Menu {
                    Button { model.copyPage() } label: { Text(verbatim: String(format: L("Copy This Page as JSON (%d)"), model.docs.count)) }
                    Button { model.copyAllResults() } label: {
                        Text(verbatim: model.total.map { String(format: L("Copy All %d Results as JSON…"), $0) } ?? L("Copy All Results as JSON…"))
                    }
                    Divider()
                    Button("Paste Documents…") { model.pasteFromClipboard() }
                    Divider()
                    Button("Copy Query as Shell Command") { copyToPasteboard(model.shellCommand) }
                } label: { Image(systemName: "doc.on.doc") }
                .menuIndicator(.hidden).fixedSize()
                .disabled(model.transfer != nil)
                .iconControl(L("Copy or Paste Documents"), help: L("Copy documents as JSON, or paste them"))
                // One button, the one that does something now: Expand All while something is folded (JSON) or
                // nothing is open (tree), Collapse All otherwise. The context menus keep both.
                if model.viewMode == .json {
                    let on = TablePrefs.value.mongoJSONLineBreaks
                    Button { TablePrefs.update { $0.mongoJSONLineBreaks = !on } } label: { Image(systemName: "text.append") }
                        .iconControl(L("Line Breaks in Strings"), help: on ? L("Show strings as JSON writes them (\\n)") : L("Show the line breaks of strings as lines"))
                        .foregroundStyle(on ? Color.accentColor : Color.primary)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    FoldAllButton(expands: model.json.foldState.on, expand: { model.json.expandAll() }, collapse: { model.json.collapseAll() })
                }
                if model.viewMode == .cards {
                    let raw = TablePrefs.value.mongoCardsRaw
                    Button { TablePrefs.update { $0.mongoCardsRaw = !raw } } label: { Image(systemName: "curlybraces") }
                        .iconControl(L("Raw Values"), help: raw ? L("Values written for reading: dates, links, text without quotes")
                                                                : L("Raw values: as the shell writes them"))
                        .accessibilityAddTraits(raw ? .isSelected : [])
                }
                if model.viewMode == .tree || model.viewMode == .cards {
                    let compact = TablePrefs.value.mongoTreeCompact
                    Button { TablePrefs.update { $0.mongoTreeCompact = !compact } } label: {
                        Image(systemName: compact ? "textformat.size.larger" : "textformat.size.smaller")
                    }
                    .iconControl(L("Compact Rows"), help: compact ? L("Comfortable rows: larger text") : L("Compact rows: smaller text, more of the document on screen"))
                    .accessibilityAddTraits(compact ? .isSelected : [])
                    // As in the JSON view; ⌥-click on a triangle does it for one document or value.
                    let actions = model.viewMode == .tree ? model.treeActions : model.cardActions
                    FoldAllButton(expands: !actions.foldState.on, expandHelp: L("Expand All (⌥-click a triangle: everything under it)"),
                                  collapseHelp: L("Collapse All (⌥-click a triangle: everything under it)"),
                                  expand: { actions.expandAll() }, collapse: { actions.collapseAll() })
                }
                if model.viewMode == .table, model.table.hiddenColumns > 0 {
                    Text(verbatim: String(format: L("%d more columns not shown"), model.table.hiddenColumns)).foregroundStyle(.secondary)
                }
                Spacer()
                OffsetChip(offset: model.skip) { model.goTo(skip: 0) }
                Text(verbatim: rangeText).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
                Text(verbatim: "·").foregroundStyle(.secondary)
                ElapsedText(seconds: model.elapsed).lineLimit(1).layoutPriority(1)
                if model.received > 0 {
                    Text(verbatim: "· " + formatBytes(Int64(model.received))).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                        .help(L("Size of the documents received"))
                }
                Button { model.goTo(skip: model.skip - model.limit) } label: { Image(systemName: "chevron.left") }.disabled(model.skip == 0)
                    .iconControl(L("Previous page"))
                Button { model.goTo(skip: model.skip + model.limit) } label: { Image(systemName: "chevron.right") }
                    .disabled(model.docs.count < model.limit || model.total.map { model.skip + model.limit >= $0 } == true)
                    .iconControl(L("Next page"))
                PageSizeMenu(presets: MongoCollectionModel.pageSizes, limit: model.limit, offset: model.skip,
                             choose: { model.setPageSize($0) }, apply: { model.setPage(limit: $0, skip: $1) })
                if model.viewMode == .table {
                    Button { model.showDetail.toggle() } label: { Image(systemName: "sidebar.right") }.iconControl(L("Row detail"))
                        .accessibilityAddTraits(model.showDetail ? .isSelected : [])
                }
            }
        }
    }

    private var rangeText: String {
        let from = model.skip
        if model.docs.isEmpty { return L("No documents") }
        if let t = model.total { return String(format: L("%d–%d of %d"), from + 1, from + model.docs.count, t) }
        let range = String(format: L("%d–%d"), from + 1, from + model.docs.count)
        return range + (model.counting ? " · " + L("counting…") : "")
    }
}

/// A field of the find (filter, projection, sort): a small code editor, so it is coloured and can take several
/// lines; it grows with its text up to `maxHeight`. Return (or ⌘↩) runs the find; ⇧↩ or ⌥↩ is a new line. It
/// completes the names of the fields of the documents on screen and the operators (`MongoCompletion`).
private struct QueryEditor: View {
    @Binding var text: String
    let prompt: String
    var maxHeight: CGFloat = 90
    var fields: () -> [MongoCompletion.Field] = { [] }
    /// The filter itself: values and operators are offered too, not only names.
    var query = false
    let run: () -> Void
    @State private var height: CGFloat = 27

    var body: some View {
        CodeEditor(text: $text, language: .javascript, onRun: run, returnRuns: true, onContentHeight: { h in
            let next = min(max(27, h), maxHeight)
            if abs(next - height) > 0.5 { height = next }
        }, completion: { text, cursor in MongoCompletion.suggest(text: text, cursor: cursor, fields: fields(), mode: query ? .filter : .names) })
        .frame(height: height)
        .overlay(alignment: .topLeading) {
            if text.isEmpty {
                Text(verbatim: prompt).font(Theme.codeMono).foregroundStyle(.tertiary).padding(.leading, 11).padding(.top, 6).allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.18)))
    }
}

private struct QueryFields: View {
    @Bindable var model: MongoCollectionModel
    @State private var building = false
    @State private var limitText = ""
    @State private var skipText = ""

    private func sync() {
        limitText = String(model.limit)
        skipText = String(model.skip)
    }

    /// Find, with the skip and limit typed: a new limit starts from the first document unless a skip was typed too.
    private func submit() {
        func number(_ t: String, _ range: ClosedRange<Int>) -> Int? {
            Int(t.trimmingCharacters(in: .whitespaces)).flatMap { range.contains($0) ? $0 : nil }
        }
        let l = number(limitText, 1...PageSizeMenu.maxRows) ?? model.limit
        let s = number(skipText, 0...PageSizeMenu.maxOffset) ?? model.skip
        if s != model.skip { model.setPage(limit: l, skip: s) }
        else if l != model.limit { model.setPage(limit: l, skip: 0) }
        else { model.userFind(resetPage: true) }
        sync()
    }

    var body: some View {
        func label(_ t: String, bold: Bool = false) -> some View {
            Text(verbatim: t).font(.system(size: 11, weight: bold ? .semibold : .regular, design: .monospaced)).foregroundStyle(.secondary).padding(.top, 7)
        }
        return VStack(spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                label("find", bold: true).frame(width: 74, alignment: .trailing)
                QueryEditor(text: $model.filterText, prompt: "{ field: 'value' }", maxHeight: 190, fields: { model.completionFields() }, query: true, run: submit)
                // The app's icon button (SecondaryButtonStyle's glyph, a fill on hover), not `.borderless`, whose
                // glyph the system draws faint, as if disabled.
                Button { building.toggle() } label: { Image(systemName: "wand.and.stars") }
                    .iconControl(L("Build Query"), help: L("Build the find, the fields returned and the sort from fields, operators and values"))
                    .appPopover(isPresented: $building, arrowEdge: .bottom) {
                        MongoQueryBuilderView(model: model) { building = false }
                    }
                // As in a table's filter bar: Show All, then the button that applies.
                Button("Show All") { model.showAll() }
                    .fixedSize()
                    .disabled(!model.canShowAll)
                    .help(L("Take the filter out and show every document"))
                Button("Find", action: submit).keyboardShortcut(.return, modifiers: .command).primaryButton()
                    .help(L("Find (⌘↩). Return in the fields makes a new line."))
            }
            HStack(alignment: .top, spacing: 6) {
                label("projection").frame(width: 74, alignment: .trailing)
                QueryEditor(text: $model.projectionText, prompt: "{ name: 1, _id: 0 }", maxHeight: 90, fields: { model.completionFields() }, run: submit)
                label("sort")
                QueryEditor(text: $model.sortText, prompt: "{ createdAt: -1 }", maxHeight: 90, fields: { model.completionFields() }, run: submit)
                label("skip")
                TextField("", text: $skipText, prompt: Text(verbatim: "0"))
                    .font(Theme.codeMono).textFieldStyle(.roundedBorder).frame(width: 76).onSubmit(submit)
                    .accessibilityLabel(Text(verbatim: "skip")).padding(.top, 2)
                label("limit")
                TextField("", text: $limitText, prompt: Text(verbatim: "50"))
                    .font(Theme.codeMono).textFieldStyle(.roundedBorder).frame(width: 64).onSubmit(submit)
                    .accessibilityLabel(Text(verbatim: "limit")).padding(.top, 2)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .onAppear(perform: sync)
        .onChange(of: model.limit) { _, _ in sync() }
        .onChange(of: model.skip) { _, _ in sync() }
    }
}

private struct AggregatePane: View {
    @Bindable var model: MongoCollectionModel
    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                CodeEditor(text: $model.pipelineText, language: .javascript, onRun: { model.aggregate() },
                           completion: { text, cursor in
                               MongoCompletion.suggest(text: text, cursor: cursor, fields: model.completionFields(), mode: .pipeline)
                           })
                Divider()
                BottomBar {
                    Button { model.aggregate() } label: { Label("Run Pipeline", systemImage: "play.fill") }
                    Spacer()
                    Text(verbatim: String(format: L("%d results (up to 1000)"), model.aggDocs.count)).foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 120, idealHeight: 200)
            DocumentTree(docs: model.aggDocs, version: model.aggVersion).frame(minHeight: 150)
                .overlay {
                    if model.running {
                        RunningOverlay(started: model.runStarted, what: L("Running the pipeline…"), received: { model.runReceived() }) { model.cancelRun() }
                    } else if model.aggDocs.isEmpty, model.aggRan || model.error != nil {
                        ResultEmptyState(failed: model.error != nil, filtered: true)
                    }
                }
        }
    }
}

private struct IndexesPane: View {
    let model: MongoCollectionModel
    @State private var keys = "{ field: 1 }"
    @State private var unique = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Table(model.indexes.enumerated().map { IndexRow(i: $0.offset, doc: $0.element) }) {
                TableColumn(L("Name")) { r in Text(r.doc["name"]?.stringValue ?? "").font(.system(size: 12, design: .monospaced)) }
                TableColumn(L("Keys")) { r in Text(r.doc["key"].map { MongoJSON.format($0, pretty: false) } ?? "").font(.system(size: 12, design: .monospaced)) }
                TableColumn(L("Options")) { r in
                    let extra = r.doc.elements.filter { !["v", "key", "name"].contains($0.key) }
                    Text(extra.map { "\($0.key): \(MongoJSON.shortValue($0.value, max: 60))" }.joined(separator: ", ")).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                TableColumn("") { r in
                    let name = r.doc["name"]?.stringValue ?? ""
                    if name != "_id_" { Button("Drop") { model.dropIndex(name) }.buttonStyle(.borderless).font(.system(size: 11)) }
                }
                .width(50)
            }
            Divider()
            HStack(spacing: 8) {
                Text("New index")
                TextField("", text: $keys, prompt: Text(verbatim: "{ field: 1 }")).font(.system(size: 12, design: .monospaced)).textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                Toggle("Unique", isOn: $unique).toggleStyle(.checkbox)
                Button("Create") { problem = model.createIndex(keys, unique: unique) }
                if let p = problem { Text(verbatim: p).foregroundStyle(.red).font(.caption).lineLimit(1) }
                Spacer()
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    /// Index names are unique within a collection, so rows keep their identity when an index is dropped.
    struct IndexRow: Identifiable { let i: Int; let doc: BSONDocument; var id: String { doc["name"]?.stringValue ?? "#\(i)" } }
}

struct DocumentEditorSheet: View {
    @State var edit: MongoCollectionModel.DocEdit
    let model: MongoCollectionModel
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: edit.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                // A sheet has no close button of its own: this one, Cancel and Escape all leave without saving.
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless)
                    .iconControl(L("Close"), help: L("Close without saving (Esc)"))
            }
            if let pick = edit.pick {
                picker(pick)
                Spacer(minLength: 0)
            } else {
                Text(edit.plain ? "Text: saved as a string exactly as typed, line breaks included."
                     : "Shell syntax works: ObjectId('…'), ISODate('…'), NumberLong(…), unquoted keys, comments.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                CodeEditor(text: $edit.text, language: edit.plain ? .plain : .javascript)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(problem == nil ? Color(nsColor: .separatorColor) : .red))
            }
            HStack {
                if let p = problem { Text(verbatim: p).foregroundStyle(.red).font(.caption).lineLimit(2) }
                else if edit.staged {
                    Text("Not written yet: the change waits for Save Changes (⌘S).").foregroundStyle(.secondary).font(.caption).lineLimit(2)
                }
                Spacer()
                if let pick = edit.pick {
                    // The way to another type, or to null: the value as text, in shell syntax.
                    Button("Edit as Text") { edit.text = MongoJSON.format(pick.value); edit.pick = nil }
                        .help(L("Write the value in shell syntax, to set another type or null"))
                } else if !edit.plain {
                    Button("Format") {
                        if let v = try? MongoJSON.parse(edit.text) { edit.text = MongoJSON.format(v); problem = nil }
                        else { problem = (try? MongoJSON.parse(edit.text)).map { _ in "" } ?? parseMessage() }
                    }
                }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(edit.staged ? "Apply" : "Insert") {
                    if let p = model.save(edit) { problem = p } else { dismiss() }
                }
                .keyboardShortcut("s", modifiers: .command)
            }
        }
        .padding(18)
        // Never taller than the window it hangs from (a sheet taller than its window runs off the bottom of the screen
        // and takes its buttons with it): a long value scrolls inside the editor, the buttons stay at the bottom.
        .frame(minWidth: 480, idealWidth: edit.pick == nil ? 640 : 480, maxWidth: 1100,
               minHeight: min(edit.pick == nil ? 300 : 170, Self.room),
               idealHeight: min(edit.pick == nil ? 520 : 170, Self.room), maxHeight: Self.room)
        .onExitCommand { dismiss() }
    }

    /// A boolean is one of two; a date is a date the control holds valid.
    @ViewBuilder private func picker(_ pick: MongoCollectionModel.DocEdit.Pick) -> some View {
        switch pick {
        case .bool(let b):
            Text("Boolean: choose true or false.").font(.system(size: 11)).foregroundStyle(.secondary)
            SegmentedPicker(selection: Binding(get: { b }, set: { edit.pick = .bool($0) }),
                            options: [(true, "true"), (false, "false")])
                .frame(width: 180)
        case .date(let d, let original):
            Text(verbatim: String(format: L("Date and time in your time zone (%@)."), TimeZone.current.identifier))
                .font(.system(size: 11)).foregroundStyle(.secondary)
            DateField(date: Binding(get: { d }, set: { edit.pick = .date($0, original: original) }))
                .fixedSize()
            if case .datetime(let ms) = pick.value, let iso = MongoJSON.isoString(ms: ms) {
                Text(verbatim: "UTC  " + iso).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    /// The height a sheet can take: the window's content height, less a margin; the screen's when there is no window.
    static var room: CGFloat {
        let window = NSApp.keyWindow.flatMap { $0.sheetParent ?? $0 } ?? NSApp.mainWindow
        let h = window?.contentLayoutRect.height ?? NSScreen.main?.visibleFrame.height ?? 700
        return max(240, h - 40)
    }

    private func parseMessage() -> String {
        do { _ = try MongoJSON.parse(edit.text); return "" } catch { return error.localizedDescription }
    }
}

/// A date and its time to the second, typed part by part or stepped: it never holds a date that does not exist.
private struct DateField: NSViewRepresentable {
    @Binding var date: Date

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSDatePicker {
        let p = NSDatePicker()
        p.datePickerStyle = .textFieldAndStepper
        p.datePickerElements = [.yearMonthDay, .hourMinuteSecond]
        p.dateValue = date
        p.target = context.coordinator
        p.action = #selector(Coordinator.changed(_:))
        return p
    }

    func updateNSView(_ p: NSDatePicker, context: Context) {
        context.coordinator.parent = self
        if p.dateValue != date { p.dateValue = date }
    }

    final class Coordinator: NSObject {
        var parent: DateField
        init(_ parent: DateField) { self.parent = parent }
        @objc func changed(_ sender: NSDatePicker) { parent.date = sender.dateValue }
    }
}

// MARK: - Shell tab

@Observable @MainActor
final class MongoShellModel {
    let session: DBSession
    let driver: MongoDriver
    let editor = EditorHandle()
    var db: String
    var text: String
    /// The documents of the last result, in the server's order (Load More adds to them).
    var docs: [BSONDocument] = []
    /// `docs` as a table, built off the main thread once per result (and only while the table is shown), not in a view
    /// body: a view that reads the editor text (which lives on this model) redraws on every keystroke.
    private(set) var table = MongoTable()
    private var tableVersion = -1
    var flattened: Set<[String]> = [] { didSet { tableVersion = -1; buildTable() } }
    /// The table's sort (a column title clicked): the documents of the result are put in order here, not on the server.
    private(set) var tableSort: (path: [String], ascending: Bool)?
    let json = JSONFoldController()
    var output: String?
    var version = 0
    var viewMode: DocViewMode = .tree { didSet { buildTable() } }
    var error: String?
    var notice: String?
    var running = false
    var elapsed: TimeInterval = 0
    var runStarted: Date?
    /// The driver's byte count when the running request started; `runReceived` is what has arrived since.
    @ObservationIgnored private var runBase: Int64 = 0
    func runReceived() -> Int64 { driver.received.value - runBase }
    /// A command has come back at least once (for the empty state).
    var ran = false
    @ObservationIgnored private var runToken = 0
    /// The last result came from a find or an aggregate without a limit of its own and stopped at the shell's limit:
    /// there may be more. `more` is the command that gave it and the database it ran in (Load More, Show All).
    private(set) var capped = false
    @ObservationIgnored private var more: (command: MongoScript.Command, parsed: MongoShell.Parsed, db: String)?

    init(session: DBSession, driver: MongoDriver, db: String, text: String) {
        self.session = session
        self.driver = driver
        self.db = db.isEmpty ? driver.defaultDatabase : db
        self.text = text.isEmpty ? Self.starter : text
    }

    /// What a new shell tab starts with: comments and a command, which runs as it is.
    static var starter: String {
        "// " + L("One command per line, or several separated by “;”. ⌘↩ runs the command under the cursor (or the selection), Run All runs them all.") + "\n"
            + "// " + L("help lists the supported commands.") + "\n"
            + "show collections\n"
    }

    /// ⌘↩ and Run: the commands the selection touches, or the one under the cursor; `all`: every command, in order.
    /// They run one after the other; the first error stops the rest and says on which line it is. The result shown
    /// is the last command's. A find or an aggregate without a limit of its own brings `mongoShellLimit` documents.
    func run(all: Bool = false) {
        let selection = editor.textView?.selectedRange() ?? NSRange(location: (text as NSString).length, length: 0)
        let commands = all ? MongoScript.split(text) : MongoScript.commands(in: text, selection: selection)
        guard !commands.isEmpty else {
            error = L("Type a command.") + " " + MongoShell.helpHint
            return
        }
        // Every command is read before any runs: a mistake in the third does not leave the first two done.
        var reading: [MongoShell.Parsed] = []
        for c in commands {
            do { reading.append(try MongoShell.parse(c.text)) } catch {
                self.error = MongoScript.located(error.localizedDescription, c)
                notice = nil
                return
            }
        }
        let parsed = reading
        let d = driver, startDB = db, limit = TablePrefs.value.mongoShellLimit
        start()
        let token = runToken, started = runStarted ?? Date()
        Task {
            do {
                let (outcome, newDB, lastDB) = try await session.perform(origin: .user) { () -> (MongoShell.Outcome, String, String) in
                    var current = startDB, before = startDB
                    var last = MongoShell.Outcome(result: .message(""))
                    for (c, p) in zip(commands, parsed) {
                        before = current
                        do { last = try MongoShell.execute(p, driver: d, db: &current, window: .init(limit: limit)) }
                        catch { throw DBError(MongoScript.located(error.localizedDescription, c)) }
                    }
                    return (last, current, before)
                }
                guard token == runToken else { return }   // cancelled, or a newer command
                finish(started)
                db = newDB
                if commands.count > 1 { notice = String(format: L("Ran %d commands; the result is the last one’s."), commands.count) }
                tableSort = nil
                capped = outcome.capped
                more = outcome.capped ? (commands[commands.count - 1], parsed[parsed.count - 1], lastDB) : nil
                switch outcome.result {
                case .documents(let list): docs = list; output = nil
                case .value(let v): docs = []; output = MongoJSON.format(v)
                case .message(let m): docs = []; output = m
                }
                if case .collection(let cdb, let coll, _, _)? = parsed.last, case .documents(let list) = outcome.result {
                    learnFields(db: cdb ?? lastDB, collection: coll, from: list)
                }
                version += 1
                buildTable()
            } catch {
                guard token == runToken else { return }
                finish(started)
                self.error = error.localizedDescription
            }
        }
    }

    /// Load More (`all` false: as many again as the shell brings at first) or Show All (`all`: every document left):
    /// the same command again, passing over the documents already here, which stay; the new ones go after them.
    func loadMore(all: Bool) {
        guard let m = more, !running else { return }
        let d = driver, have = docs.count, limit = all ? 0 : TablePrefs.value.mongoShellLimit
        start()
        let token = runToken, started = runStarted ?? Date()
        Task {
            do {
                let outcome = try await session.perform(origin: .user) { () -> MongoShell.Outcome in
                    var current = m.db
                    do { return try MongoShell.execute(m.parsed, driver: d, db: &current, window: .init(limit: limit, skip: have)) }
                    catch { throw DBError(MongoScript.located(error.localizedDescription, m.command)) }
                }
                guard token == runToken else { return }
                finish(started)
                if case .documents(let list) = outcome.result { docs += list }
                capped = outcome.capped
                if !capped { more = nil }
                version += 1
                tableVersion = -1
                buildTable()
            } catch {
                guard token == runToken else { return }
                finish(started)
                self.error = error.localizedDescription
            }
        }
    }

    private func start() {
        runToken += 1
        running = true
        error = nil
        notice = nil
        runStarted = Date()
        runBase = driver.received.value
    }

    private func finish(_ started: Date) {
        running = false
        elapsed = Date().timeIntervalSince(started)
        ran = true
    }

    /// Cancel while a command runs: as `MongoCollectionModel.cancelRun` (the server finishes the request).
    func cancelRun() {
        guard running else { return }
        runToken += 1
        running = false
        runStarted = nil
        notice = L("Stopped waiting. The server may still be working on that request; the next one starts after it.")
    }

    /// Bumped by each table build; a build applies only while it is still the latest.
    @ObservationIgnored private var tableBuild = 0

    private func buildTable() {
        guard viewMode == .table, tableVersion != version else { return }
        tableVersion = version
        tableBuild += 1
        let list = docs, fl = flattened, v = version, s = tableSort, build = tableBuild
        let gridVersion = Int(Date().timeIntervalSinceReferenceDate * 1000)
        Task {
            let t = await offMain {
                MongoTable.build(list, flattened: fl, version: gridVersion, sorted: s.map { ($0.path.joined(separator: "."), $0.ascending) },
                                 rows: s.map { MongoTable.order(list, path: $0.path, ascending: $0.ascending) })
            }
            // Only the latest build: two quick clicks on a title build at once, and the older order must not win.
            guard v == version, fl == flattened, build == tableBuild else { return }
            table = t
        }
    }

    /// A column title clicked: the documents here are put in order by that field (on this Mac; the server is not
    /// asked again). With more documents on the server, only those loaded are sorted, and a note says so.
    func sortTable(column c: Int, ascending: Bool) {
        guard table.paths.indices.contains(c) else { return }
        tableSort = (table.paths[c], ascending)
        if capped {
            notice = String(format: L("Sorted the %d documents loaded. To sort them all, add .sort({ %@: %d }) to the command."),
                            docs.count, MongoCompletion.keyText(table.name(c)), ascending ? 1 : -1)
        }
        tableVersion = -1
        buildTable()
    }

    func tableHeaderMenu(column c: Int) -> [GridMenuItem] {
        guard table.paths.indices.contains(c) else { return [] }
        let path = table.paths[c], name = table.name(c)
        var items: [GridMenuItem] = []
        if table.flattenable.contains(c) {
            items.append(GridMenuItem(title: String(format: L("Flatten %@ into Columns"), name)) { [weak self] in self?.flattened.insert(path) })
        }
        if !flattened.isEmpty {
            items.append(GridMenuItem(title: L("Show Objects in One Column")) { [weak self] in self?.flattened = [] })
        }
        items.append(GridMenuItem(title: L("Copy Field Path")) { copyToPasteboard(name) })
        return items
    }

    // MARK: the assistant's catalog

    /// What the editor's completion knows: databases, each database's collections, each collection's fields (from a
    /// sample of its newest documents, and from what a find or an aggregate of it brought). Read once, in the
    /// background, the first time the cursor needs it; until then the list offers what it has.
    @ObservationIgnored private var databaseNames: [String]?
    @ObservationIgnored private var collectionNames: [String: [String]] = [:]
    @ObservationIgnored private var fieldSamples: [String: [MongoCompletion.Field]] = [:]
    @ObservationIgnored private var reading: Set<String> = []
    /// How many documents the sample of a collection reads for its fields.
    nonisolated static let sampleSize = 50

    var catalog: MongoShellAssist.Catalog {
        MongoShellAssist.Catalog(
            databases: { [weak self] in self?.databases() ?? [] },
            collections: { [weak self] d in self?.collections(d) ?? [] },
            fields: { [weak self] d, c in self?.fields(d, c) ?? [] })
    }

    func completion(_ text: String, _ cursor: Int) -> SQLCompletion.Result? {
        MongoShellAssist.suggest(text: text, cursor: cursor, catalog: catalog)
    }

    private func databases() -> [String] {
        if let n = databaseNames { return n }
        read("dbs") { d in try d.listDatabases().map(\.name) } done: { [weak self] in self?.databaseNames = $0 }
        return []
    }

    private func collections(_ name: String?) -> [String] {
        let target = name ?? db
        if let n = collectionNames[target] { return n }
        read("c:" + target) { d in try d.listCollections(db: target).map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
            done: { [weak self] in self?.collectionNames[target] = $0 }
        return []
    }

    private func fields(_ name: String?, _ coll: String) -> [MongoCompletion.Field] {
        let target = name ?? db, key = target + "\u{0}" + coll
        if let f = fieldSamples[key] { return f }
        read("f:" + key) { d in
            try d.find(db: target, coll: coll, filter: BSONDocument(), projection: nil,
                       sort: BSONDocument([("_id", .int32(-1))]), skip: 0, limit: Self.sampleSize)
        } done: { [weak self] docs in self?.learnFields(db: target, collection: coll, from: docs) }
        return []
    }

    /// The fields of `docs` join those known for the collection (first seen first).
    private func learnFields(db target: String, collection coll: String, from docs: [BSONDocument]) {
        let key = target + "\u{0}" + coll
        let old = fieldSamples[key] ?? []
        let seen = Set(old.map(\.path))
        fieldSamples[key] = old + MongoCompletion.fields(docs).filter { !seen.contains($0.path) }
    }

    /// Reads something for the catalog once (`what` names it), on the session's queue, then tells the editor. A read
    /// that fails is not tried again in this tab (no request at every key typed); the list offers what it has.
    private func read<T: Sendable>(_ what: String, _ work: @escaping @Sendable (MongoDriver) throws -> T, done: @escaping (T) -> Void) {
        guard !reading.contains(what) else { return }
        reading.insert(what)
        let d = driver
        Task {
            let value = try? await session.perform(origin: .app) { try work(d) }
            if let value { done(value) }
            (editor.textView as? CompletingTextView)?.completionDataChanged()
        }
    }
}

/// The values of the shell's first-run limit menu (with the setting's own value when it is not one of them).
enum ShellLimitMenu {
    @MainActor static var choices: [Int] {
        let c = TablePrefs.value.mongoShellLimit, l = TableSettings.mongoShellLimits
        return l.contains(c) ? l : (l + [c]).sorted()
    }
}

struct MongoShellView: View {
    @Bindable var model: MongoShellModel
    let title: String

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: title, subtitle: model.session.config.name) {
                if model.running { ProgressView().controlSize(.small) }
                Text(verbatim: model.db).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Color.green.opacity(0.15), in: Capsule())
                    .help("Current database")
                ShellHelpButton()
                Button { model.run(all: true) } label: { Label("Run All", systemImage: "forward.fill") }
                    .help(L("Run every command, in order"))
                Button { model.run() } label: { Label("Run", systemImage: "play.fill") }
                    .primaryButton()
                    .help(L("Run the selection, or the command under the cursor (⌘↩)"))
            }
            Divider()
            VSplitView {
                CodeEditor(text: $model.text, language: .javascript, handle: model.editor, onRun: { model.run() },
                           completion: { model.completion($0, $1) })
                    .frame(minHeight: 110, idealHeight: 180)
                VStack(spacing: 0) {
                    if let e = model.error {
                        ErrorBanner(text: e) { model.error = nil }
                    }
                    if let n = model.notice { NoticeBanner(text: n) { model.notice = nil } }
                    if model.running {
                        RunningOverlay(started: model.runStarted, what: L("Running…"), received: { model.runReceived() }) { model.cancelRun() }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let o = model.output {
                        CodeEditor(text: .constant(o), language: .javascript, editable: false)
                    } else if model.docs.isEmpty, model.ran || model.error != nil {
                        ResultEmptyState(failed: model.error != nil, filtered: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if model.docs.isEmpty {
                        VStack(spacing: 6) {
                            Text("Results show here").foregroundStyle(.tertiary)
                            Text(verbatim: "db.orders.find({ status: 'paid' }).sort({ total: -1 })").font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                            Text("Type db. and the list offers the collections, then their methods and fields (⌃Space opens it anywhere).")
                                .font(.caption).foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        switch model.viewMode {
                        case .tree: DocumentTree(docs: model.docs, version: model.version)
                        case .cards: DocumentCards(docs: model.docs, version: model.version)
                        case .json: MongoJSONView(controller: model.json, docs: model.docs, version: model.version)
                            .overlay { JSONBuildingOverlay(progress: model.json.progress) }
                        case .table: DataGrid(data: model.table.grid, callbacks: GridCallbacks(
                                onSort: { model.sortTable(column: $0, ascending: $1) },
                                headerMenu: { model.tableHeaderMenu(column: $0) }))
                            .widths("shell|\(ObjectIdentifier(model).hashValue)", persist: false)
                        }
                    }
                    if model.output == nil, model.capped, !model.running {
                        Divider()
                        ShellMoreBar(model: model)
                    }
                    Divider()
                    BottomBar {
                        SegmentedPicker(selection: $model.viewMode, options: DocViewMode.allCases.map { ($0, L($0.rawValue)) })
                        if model.output == nil, !model.docs.isEmpty {
                            Button { copyToPasteboard(MongoEJSON.array(model.docs)) } label: { Image(systemName: "doc.on.doc") }
                                .iconControl(L("Copy Documents"), help: L("Copy these documents as a JSON array"))
                        }
                        if model.viewMode == .json, model.output == nil {
                            FoldAllButton(expands: model.json.foldState.on, expand: { model.json.expandAll() }, collapse: { model.json.collapseAll() })
                        }
                        Spacer()
                        if model.output == nil {
                            Text(verbatim: model.capped ? String(format: L("First %d documents"), model.docs.count) : String(format: L("%d documents"), model.docs.count))
                                .foregroundStyle(.secondary)
                        }
                        ElapsedText(seconds: model.elapsed)
                    }
                }
                .frame(minHeight: 150)
            }
        }
    }
}

/// Under a result that stopped at the shell's limit: what is shown, Load More, Show All, and the limit itself (the
/// setting `mongoShellLimit`, also in Settings › MongoDB documents). Never a silent cap.
private struct ShellMoreBar: View {
    let model: MongoShellModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "ellipsis.circle").foregroundStyle(Color.paletteIcon)
            Text(verbatim: String(format: L("Showing the first %d documents; there may be more."), model.docs.count))
                .lineLimit(1).truncationMode(.tail)
            let n = TablePrefs.value.mongoShellLimit
            Button(String(format: L("Load %d More"), n)) { model.loadMore(all: false) }
                .help(L("Runs the command again for the next documents, passing over those already here"))
            Button(L("Show All")) { model.loadMore(all: true) }
                .help(L("Runs the command again for every document left; a large result takes time and memory"))
            Spacer(minLength: 8)
            Menu {
                ForEach(ShellLimitMenu.choices, id: \.self) { v in
                    Button { TablePrefs.update { $0.mongoShellLimit = v } } label: {
                        if v == n { Label(v.formatted(), systemImage: "checkmark") } else { Text(verbatim: v.formatted()) }
                    }
                }
            } label: {
                Text(verbatim: String(format: L("At first: %d"), n))
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help(L("How many documents a find or an aggregate without a .limit() brings at first (Settings › MongoDB documents)"))
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}


/// Above a drilled level of the Table view: back, the breadcrumb (each crumb goes back to its level) and a filter of
/// this level's rows. ⌘[ goes back one level, and so does Escape while the grid has the focus.
struct DrillBar: View {
    @Bindable var model: MongoCollectionModel

    var body: some View {
        HStack(spacing: 6) {
            Button { model.drillBack() } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.borderless)
                .keyboardShortcut("[", modifiers: .command)
                .iconControl(L("Back"), help: L("Back one level (⌘[ or Escape)"))
            let crumbs = model.drillCrumbs
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                        if i > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                        if i == crumbs.count - 1 {
                            Text(verbatim: c).font(.callout.weight(.semibold)).lineLimit(1)
                        } else {
                            CrumbLink(title: c) { model.goToCrumb(i) }
                                .help(i == 0 ? L("Back to the documents") : L("Back to this level"))
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            TextField(L("Filter these rows"), text: $model.drillFilter)
                .textFieldStyle(.roundedBorder).frame(width: 200)
                .help(L("Rows of this level with a cell containing the text; sorting and filtering here stay local to this level"))
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}

/// A crumb that goes back to its level: primary text, no accent; underlined with a pointing hand under the pointer,
/// and set apart from the current level (semibold, not a button) and from its neighbours by chevrons.
struct CrumbLink: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) { Text(verbatim: title).underline(hovering).lineLimit(1) }
            .buttonStyle(.borderless).font(.callout)
            .tint(Color.paletteText).foregroundStyle(Color.paletteText)
            .onHover { inside in
                hovering = inside
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
    }
}

/// Over the result while a find or an aggregate runs: what is happening, the time it has taken so far (every
/// second) and Cancel. The result under it stays as it was until the answer comes.
struct RunningOverlay: View {
    let started: Date?
    let what: String
    /// What has arrived from the server since the request started (asked every second; nil: no size line). It tells
    /// a slow server (nothing arrives) from a large answer (it keeps growing).
    var received: (() -> Int64)? = nil
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.regular)
            Text(verbatim: what).font(.callout.weight(.medium))
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let s = max(0, Int(context.date.timeIntervalSince(started ?? context.date)))
                // One under the other: a timeline's views are otherwise laid one over the other.
                VStack(spacing: 3) {
                    Text(verbatim: s < 60 ? String(format: L("%d s"), s) : String(format: L("%d min %02d s"), s / 60, s % 60))
                    if let n = received?(), n >= 1024 {
                        Text(verbatim: String(format: L("%@ received"), formatBytes(n))).font(.caption)
                    }
                }
                .monospacedDigit().foregroundStyle(.secondary)
            }
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .accessibilityElement(children: .contain)
    }
}

/// Where a result would be when there is none: nothing matched (or the collection is empty), or the request failed
/// (its message is in the banner above).
struct ResultEmptyState: View {
    let failed: Bool
    let filtered: Bool
    /// Takes the filter out (a button under the text), where there is one to take out.
    var showAll: (() -> Void)?

    var body: some View {
        VStack(spacing: 6) {
            texts
            if let showAll { Button("Show All", action: showAll).help(L("Take the filter out and show every document")).padding(.top, 4) }
        }
    }

    private var texts: some View {
        VStack(spacing: 6) {
            Image(systemName: failed ? "exclamationmark.triangle" : "tray").font(.title2).foregroundStyle(Color.paletteIcon)
            Text(verbatim: failed ? L("The request failed") : filtered ? L("No documents match") : L("The collection has no documents"))
                .font(.callout.weight(.medium))
            if failed { Text("See the message above.").font(.caption).foregroundStyle(.secondary) }
        }
        .allowsHitTesting(false)
    }
}


/// The shell's supported commands, behind a button (errors only point at it).
private struct ShellHelpButton: View {
    @State private var open = false
    var body: some View {
        Button { open.toggle() } label: { Image(systemName: "questionmark.circle") }
            .buttonStyle(.borderless)
            .iconControl(L("Supported commands"))
            .appPopover(isPresented: $open, arrowEdge: .bottom) {
                Text(verbatim: MongoShell.supported)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 420, alignment: .leading)
                    .padding(14)
            }
    }
}

/// The Tree, JSON and Table views of a page of documents. Tree and Table, once shown, are kept (hidden while another
/// view is shown: `docViewHidden`), so switching back to them makes nothing again: making a view of a page of large
/// documents took 100–650 ms of the main thread at each switch. The JSON view is made each time it is shown (its
/// text, kept by its controller, is put in at once) and let go when another is shown: kept, it would hold the page's
/// laid-out text (about 450 MB for a page of fifty 10 MB documents). A view shown for the first time first shows
/// "Preparing the view…" (drawn at once), then is made in the next turn of the run loop.
struct DocViewStack<Content: View>: View {
    let mode: DocViewMode
    @ViewBuilder var content: (DocViewMode) -> Content
    /// Views made so far (Tree and Table; JSON is never kept).
    @State private var made: Set<DocViewMode> = []
    @State private var preparing: DocViewMode?

    var body: some View {
        ZStack {
            ForEach([DocViewMode.tree, .cards, .table], id: \.self) { m in
                if made.contains(m) || (made.isEmpty && m == mode) {   // the tab's first view: in the first frame
                    content(m)
                        .environment(\.docViewHidden, mode != m)
                        .opacity(mode == m ? 1 : 0)
                        .allowsHitTesting(mode == m)
                        .accessibilityHidden(mode != m)
                }
            }
            if mode == .json { content(.json) }
        }
        .overlay {
            if let p = preparing, p == mode {
                PreparingViewOverlay()
            }
        }
        .onChange(of: mode, initial: true) { _, m in show(m) }
    }

    private func show(_ m: DocViewMode) {
        guard m != .json, !made.contains(m) else { preparing = nil; return }
        if made.isEmpty {   // the first view of the tab: made at once, as before
            made.insert(m)
            return
        }
        preparing = m
        // After the overlay has been drawn (a run-loop turn ends with the drawing).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            MainActor.assumeIsolated {
                made.insert(m)
                DispatchQueue.main.async { MainActor.assumeIsolated { if preparing == m { preparing = nil } } }
            }
        }
    }
}

extension EnvironmentValues {
    /// A kept document view that is not the one shown (`DocViewStack`): its AppKit view is hidden, so it draws
    /// nothing, takes no clicks or keys and is left out of the key-view loop.
    @Entry var docViewHidden: Bool = false
}

/// Over a document view being made for the first time: a spinner and "Preparing the view…".
struct PreparingViewOverlay: View {
    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Preparing the view…").font(.callout).foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}
