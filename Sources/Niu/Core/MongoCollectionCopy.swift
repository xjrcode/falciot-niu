import Foundation

/// Copies one MongoDB collection into a new collection: Duplicate… (into the same database) and Copy Collection /
/// Paste Collection (into another database of the same connection, or of another connection).
///
/// Safety, in the order it happens:
/// - The source is only read: its session is a dedicated one whose driver refuses every command that is not on
///   `ReadOnlyRun.mongoCommands` (`MongoDriver.refusesWrites`), so a mistake here can't write to it.
/// - Views, `system.*` collections and collections with Queryable Encryption (`encryptedFields`) are refused before
///   anything is written. Capped and time-series collections are copied as what they are (their options are carried).
/// - The target collection must not exist: it is looked up first, then made with `create`, which itself fails when the
///   name is taken, so nothing is ever written into, merged with or dropped from a collection that was there.
/// - Documents are read with one cursor (`find`, then `getMore`, 1000 documents per batch, the server also stops a
///   batch at 16 MB) and written with ordered inserts of at most 1000 documents or 8 MB; the next batch is read while
///   the previous one is written, so at most two batches are held. BSON is copied as BSON (never through JSON), `_id`s
///   included. Indexes (all but `_id_`) are created after the documents.
/// - Cancel and errors stop between batches. If the target collection was created, the result says so with the
///   number of documents in it, and the sheet offers to keep it or to drop it; `dropCreated` drops only the collection
///   whose UUID is the one `create` gave it.
/// Both connections get sessions of their own (sharing the window's SSH tunnel), so their tabs stay usable.
enum MongoCollectionCopy {
    /// Documents per `getMore` of the source cursor.
    static let readBatch = 1000

    // MARK: names

    /// Why `name` can't be the new collection in `database`, or nil. `existing`: the collections and views of the
    /// target database (nil while they are being read). Pure: tested.
    static func nameProblem(_ name: String, database: String, existing: Set<String>?) -> String? {
        if name.isEmpty { return L("Type a name for the new collection.") }
        if name != name.trimmingCharacters(in: .whitespacesAndNewlines) { return L("The name can't start or end with a space.") }
        if name.contains("$") { return L("A collection name can't contain $.") }
        if name.contains("\u{0}") { return L("A collection name can't contain the null character.") }
        if name.hasPrefix(".") { return L("A collection name can't start with a dot.") }
        if name.hasPrefix("system.") { return L("Names starting with system. are reserved by MongoDB.") }
        if (database + "." + name).utf8.count > 255 {
            return L("The name is too long: the database and the collection together may have at most 255 bytes.")
        }
        if let existing, existing.contains(name) {
            return String(format: L("%@ already exists in %@: choose another name."), name, database)
        }
        return nil
    }

    /// Why `name` can't be the target database, or nil. Pure: tested.
    static func databaseProblem(_ name: String) -> String? {
        if name.isEmpty { return L("Type a name for the database.") }
        if ["admin", "local", "config"].contains(name) { return L("Niu doesn't copy collections into admin, local or config.") }
        if name.utf8.count >= 64 { return L("A database name must be shorter than 64 bytes.") }
        if name.contains(where: { "/\\. \"$*<>:|?\u{0}".contains($0) }) {
            return L("A database name can't contain spaces or any of / \\ . \" $ * < > : | ?")
        }
        return nil
    }

    /// The first free name of the form `<base>_copy`, `<base>_copy_2`… Pure: tested.
    static func suggestedName(for base: String, existing: Set<String>) -> String {
        let first = base + "_copy"
        if !existing.contains(first) { return first }
        var n = 2
        while existing.contains("\(first)_\(n)") { n += 1 }
        return "\(first)_\(n)"
    }

    // MARK: what is copied

    /// What the source is, read before anything is written (the sheet shows it; the copy reads it again).
    struct Facts: Sendable, Equatable {
        /// `collection`, `timeseries` or `view` (listCollections' `type`).
        var type = "collection"
        var options = BSONDocument()
        /// Why it can't be copied (a view, a system collection…), nil when it can.
        var refusal: String?
        var estimate: Int?
        /// The documents' size uncompressed (collStats `size`).
        var size: Int64?
        /// Indexes besides `_id_`.
        var indexes: Int?

        var capped: Bool { options["capped"] == .bool(true) }
        var timeSeries: Bool { type == "timeseries" || options["timeseries"] != nil }
    }

    /// Why a collection can't be copied, nil when it can. Pure: tested.
    static func refusal(name: String, type: String, options: BSONDocument) -> String? {
        if type == "view" || options["viewOn"] != nil {
            return String(format: L("%@ is a view: it has no documents of its own, so it can't be copied."), name)
        }
        if name.hasPrefix("system.") { return String(format: L("%@ is a system collection: it can't be copied."), name) }
        if options["encryptedFields"] != nil {
            return String(format: L("%@ uses Queryable Encryption: it can't be copied."), name)
        }
        return nil
    }

    /// Collection options carried to the copy. The others are named in the report as not copied.
    static let carriedOptions = ["validator", "validationLevel", "validationAction", "collation", "capped", "size", "max",
                                 "timeseries", "expireAfterSeconds", "clusteredIndex"]

    /// The `create` command of the copy: the source's options that describe the collection (validation, collation,
    /// capped size, time series, clustered index); storage settings of the source server and change stream pre- and
    /// post-images are left out. Pure: tested.
    static func createCommand(name: String, options: BSONDocument) -> (command: BSONDocument, copied: [String], left: [String]) {
        var cmd = BSONDocument([("create", .string(name))])
        var copied: [String] = [], left: [String] = []
        for (k, v) in options.elements {
            guard carriedOptions.contains(k) else { left.append(k); continue }
            var value = v
            // listCollections gives the clustered index with its version, which `create` does not take.
            if k == "clusteredIndex", case .document(var d) = v { d["v"] = nil; value = .document(d) }
            // listCollections also gives the bucket span a granularity implies; `create` takes one or the other.
            if k == "timeseries", case .document(var d) = v, d["granularity"] != nil {
                d["bucketMaxSpanSeconds"] = nil
                d["bucketRoundingSeconds"] = nil
                value = .document(d)
            }
            cmd[k] = value
            copied.append(k)
        }
        return (cmd, copied, left)
    }

    /// How the source is read: along the `_id` index (each document once, also while it changes), except where
    /// there is no `_id` index or the natural order is the point (capped, time-series and clustered collections),
    /// as mongodump does. Pure: tested.
    static func readHint(_ f: Facts) -> BSONDocument? {
        if f.capped || f.timeSeries || f.options["clusteredIndex"] != nil { return nil }
        return BSONDocument([("_id", .int32(1))])
    }

    /// An ordered insert of `docs`; with a validator on the copy, validation is bypassed so every document of the
    /// source goes in as it is (that takes the bypassDocumentValidation privilege). Pure: tested.
    static func insertCommand(collection: String, docs: [BSONDocument], bypassValidation: Bool) -> BSONDocument {
        var cmd = BSONDocument([("insert", .string(collection)), ("documents", .array(docs.map { .document($0) })),
                                ("ordered", .bool(true))])
        if bypassValidation { cmd["bypassDocumentValidation"] = .bool(true) }
        return cmd
    }

    /// The facts of `collection`, read with read-only commands only.
    static func facts(_ d: MongoDriver, db: String, collection: String) throws -> Facts {
        guard let info = try d.collectionInfo(db: db, name: collection) else {
            throw DBError(String(format: L("%@ is no longer in %@."), collection, db))
        }
        var f = Facts(type: info["type"]?.stringValue ?? "collection", options: info["options"]?.documentValue ?? BSONDocument())
        f.refusal = refusal(name: collection, type: f.type, options: f.options)
        guard f.refusal == nil else { return f }
        f.estimate = try? d.estimatedCount(db: db, coll: collection)
        if let st = try? d.collStats(db: db, coll: collection), let size = st["size"]?.intValue { f.size = Int64(size) }
        f.indexes = (try? d.indexes(db: db, coll: collection))?.filter { $0["name"]?.stringValue != "_id_" }.count
        return f
    }

    // MARK: running

    struct Request: Sendable {
        var source: ConnectionConfig
        var sourceDatabase: String
        var collection: String
        var target: ConnectionConfig
        var targetDatabase: String
        var targetName: String
        var indexes = true
    }

    struct Result: Sendable {
        var ending: MongoTransfer.Ending = .finished
        /// The target collection was created by this copy (and so may be dropped by it).
        var created = false
        /// Its UUID as `create` made it: `dropCreated` drops only the collection that still has it.
        var createdUUID: BSON?
        var documents = 0
        var estimate: Int?
        var bytes: Int64 = 0
        var indexes = 0
        var indexFailures: [String] = []
        var optionsCopied: [String] = []
        var optionsLeft: [String] = []
        var seconds: TimeInterval = 0
    }

    private struct Batch: Sendable {
        var docs: [BSONDocument]
        var cursor: MongoDriver.Cursor?
    }

    /// A session of its own on `config`, through the window's SSH tunnel when `sharing` is a session of it.
    static func open(_ config: ConnectionConfig, sharing: DBSession?) async throws -> DBSession {
        let s = DBSession(config: config, origin: .app, sharing: sharing)
        do { try await s.connect() } catch { s.close(); throw error }
        return s
    }

    @concurrent static func run(_ r: Request, counters: BackupCounters, sourceSharing: DBSession? = nil,
                                targetSharing: DBSession? = nil) async -> Result {
        let started = Date()
        var result = Result()
        var source: DBSession?, target: DBSession?
        var openCursor: MongoDriver.Cursor?
        var copyStarted: Date?
        let sdb = r.sourceDatabase, coll = r.collection, tdb = r.targetDatabase, name = r.targetName
        do {
            counters.update { $0.phase = L("Connecting…") }
            let s = try await open(r.source, sharing: sourceSharing)
            source = s
            guard let sd = s.mongo else { throw DBError("No MongoDB driver") }
            try await s.perform { sd.refusesWrites = true }
            let t = try await open(r.target, sharing: targetSharing)
            target = t
            guard let td = t.mongo else { throw DBError("No MongoDB driver") }
            try counters.check()

            counters.update { $0.phase = L("Reading the collection…") }
            let wantIndexes = r.indexes
            let (facts, indexes) = try await s.perform(origin: .user) { () throws -> (Facts, [BSONDocument]) in
                let f = try Self.facts(sd, db: sdb, collection: coll)
                if let why = f.refusal { throw DBError(why) }
                let idx = wantIndexes
                    ? try sd.indexes(db: sdb, coll: coll).filter { $0["name"]?.stringValue != "_id_" }.map(MongoBackup.cleanIndex) : []
                return (f, idx)
            }
            result.estimate = facts.estimate
            counters.update { $0.rowsEstimate = Int64(facts.estimate ?? 0) }
            let plan = createCommand(name: name, options: facts.options)
            result.optionsCopied = plan.copied
            result.optionsLeft = plan.left
            try counters.check()

            // Never into a collection that is there: looked up first, and `create` fails on a name in use.
            counters.update { $0.phase = L("Creating the collection…") }
            let cmd = plan.command
            try await t.perform(origin: .user) {
                if try td.collectionInfo(db: tdb, name: name) != nil {
                    throw DBError(String(format: L("%@ already exists in %@: choose another name."), name, tdb))
                }
                _ = try td.runCommand(cmd, db: tdb)
            }
            result.created = true
            result.createdUUID = try? await t.perform(origin: .user) { try td.collectionInfo(db: tdb, name: name)?["info"]?.documentValue?["uuid"] }

            counters.update { $0.phase = L("Copying the documents…") }
            let hint = readHint(facts), bypass = facts.options["validator"] != nil
            copyStarted = Date()
            try await s.perform { sd.tap.muted = true }
            try await t.perform { td.tap.muted = true }
            var batch = try await s.perform(origin: .user) { () throws -> Batch in
                let b = try sd.openFind(db: sdb, coll: coll, filter: BSONDocument(), projection: nil, sort: nil, hint: hint, batchSize: readBatch)
                return Batch(docs: b.docs, cursor: b.cursor)
            }
            openCursor = batch.cursor
            while true {
                try counters.check()
                // The next batch is read while this one is written: two batches at most are held.
                let next: Task<Batch, Error>? = batch.cursor.map { c in
                    Task {
                        try await s.perform(origin: .user) { () throws -> Batch in
                            let b = try sd.getMore(c, batchSize: readBatch)
                            return Batch(docs: b.docs, cursor: b.cursor)
                        }
                    }
                }
                do {
                    let (n, bytes) = try await insert(batch.docs, into: t, td, db: tdb, collection: name, bypass: bypass, counters: counters)
                    result.documents += n
                    result.bytes += bytes
                } catch {
                    // The cursor the read in flight ends on is the one to close.
                    if let next { openCursor = (try? await next.value)?.cursor ?? openCursor }
                    throw error
                }
                guard let next else { openCursor = nil; break }
                batch = try await next.value
                openCursor = batch.cursor
            }

            if !indexes.isEmpty {
                try counters.check()
                counters.update { $0.phase = L("Creating the indexes…") }
                let list = indexes
                let made = try await t.perform(origin: .user) { () -> (Int, [String]) in
                    do {
                        _ = try td.runCommand(BSONDocument([("createIndexes", .string(name)), ("indexes", .array(list.map { .document($0) }))]), db: tdb)
                        return (list.count, [])
                    } catch {
                        // One at a time, so one index the server refuses leaves the others.
                        var n = 0
                        var failed: [String] = []
                        for i in list {
                            do {
                                _ = try td.runCommand(BSONDocument([("createIndexes", .string(name)), ("indexes", .array([.document(i)]))]), db: tdb)
                                n += 1
                            } catch {
                                failed.append("\(i["name"]?.stringValue ?? "?"): \(error.localizedDescription)")
                            }
                        }
                        return (n, failed)
                    }
                }
                result.indexes = made.0
                result.indexFailures = made.1
            }
        } catch {
            result.ending = error is BackupCancelled || counters.isCancelled ? .cancelled : .failed(error.localizedDescription)
            if let c = openCursor, let s = source, let sd = s.mongo { _ = try? await s.perform { sd.killCursor(c) } }
        }
        // One entry per side in each connection's query log, instead of every batch.
        if let begun = copyStarted {
            let n = result.documents
            let ending: String? = {
                switch result.ending {
                case .finished: return nil
                case .cancelled: return "cancelled"
                case .failed(let m): return m
                }
            }()
            if let s = source, let sd = s.mongo {
                let text = "// Niu copy: read \(n) documents of \(sdb).\(coll) into \(r.target.name) · \(tdb).\(name)"
                _ = try? await s.perform { sd.tap.muted = false; sd.tap.note(text, database: sdb, started: begun, rows: n, error: ending) }
            }
            if let t = target, let td = t.mongo {
                let text = "// Niu copy: \(n) documents into \(tdb).\(name) from \(r.source.name) · \(sdb).\(coll)"
                _ = try? await t.perform { td.tap.muted = false; td.tap.note(text, database: tdb, started: begun, affected: n, error: ending) }
            }
        }
        source?.close()
        target?.close()
        result.seconds = Date().timeIntervalSince(started)
        return result
    }

    /// Writes one batch read from the source as ordered inserts of at most 1000 documents or 8 MB. Returns the
    /// documents and bytes written.
    private static func insert(_ docs: [BSONDocument], into t: DBSession, _ td: MongoDriver, db: String, collection: String,
                               bypass: Bool, counters: BackupCounters) async throws -> (Int, Int64) {
        let sizes = docs.map { $0.encode().count }
        var written = 0
        var bytes: Int64 = 0
        for range in MongoTransfer.batches(sizes) {
            try counters.check()
            let chunk = Array(docs[range])
            let size = Int64(sizes[range].reduce(0, +))
            let n = try await t.perform(origin: .user) { () throws -> Int in
                let reply = try td.runCommand(insertCommand(collection: collection, docs: chunk, bypassValidation: bypass), db: db)
                return reply["n"]?.intValue ?? 0
            }
            written += n
            bytes += size
            counters.update { $0.rows += Int64(n); $0.bytes += size }
            if n != chunk.count {
                throw DBError(String(format: L("The server wrote %d of %d documents of a batch."), n, chunk.count))
            }
        }
        return (written, bytes)
    }

    /// Drops the collection a copy created, after checking that it is still that one (its UUID). Throws, dropping
    /// nothing, when it can't tell.
    @concurrent static func dropCreated(_ config: ConnectionConfig, database: String, name: String, uuid: BSON?,
                                        sharing: DBSession?) async throws {
        guard let uuid else {
            throw DBError(String(format: L("Niu couldn't confirm that %@ is the collection this copy created, so it was not dropped."), name))
        }
        let t = try await open(config, sharing: sharing)
        defer { t.close() }
        guard let td = t.mongo else { throw DBError("No MongoDB driver") }
        try await t.perform(origin: .user) {
            guard let info = try td.collectionInfo(db: database, name: name), info["info"]?.documentValue?["uuid"] == uuid else {
                throw DBError(String(format: L("%@ is no longer the collection this copy created, so it was not dropped."), name))
            }
            try td.dropCollection(db: database, name: name)
        }
    }
}

/// What Copy Collection remembers (in memory, for this run of the app): where the collection is. Paste reads it from
/// that connection as it is then, which must still be connected.
struct CopiedCollection: Equatable, Sendable {
    var connectionID: UUID
    var connectionName: String
    var database: String
    var collection: String

    /// How Paste Collection shows on a target, given what was copied. Pure: tested.
    enum PasteState: Equatable {
        /// Not a MongoDB target: no item.
        case hidden
        /// Shown greyed, with the reason.
        case disabled(String)
        case enabled
    }

    static func pasteState(_ copied: CopiedCollection?, targetKind: DBKind, sourceConnected: Bool) -> PasteState {
        guard targetKind == .mongo else { return .hidden }
        guard let copied else { return .disabled(L("copy a collection first")) }
        guard sourceConnected else { return .disabled(String(format: L("connect to %@ first"), copied.connectionName)) }
        return .enabled
    }
}
