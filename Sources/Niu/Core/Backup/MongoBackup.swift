import Foundation

/// The built-in MongoDB backup: one text file per database (optionally gzip-compressed), line by line:
///
///     # niu-mongo-backup v1
///     # niu:source {"connection":…,"database":…,"server":…,"created":…}
///     # niu:objects {"collections":[…],…}
///     #collection {"name":"orders","type":"collection","options":{…},"indexes":[…]}
///     {"_id":{"$oid":"…"},…}                  ← one document per line, relaxed Extended JSON (MongoEJSON)
///     #end {"name":"orders","documents":1234}
///
/// Views carry their definition (`viewOn`, `pipeline`) and no documents; they are created after every collection.
/// Collection options (validators, capped sizes, collation, time series…) and indexes (all but `_id_`) are carried.
/// Each collection is read when its turn comes: the file is not one snapshot of the whole database. Not carried:
/// users and roles, `system.*` collections, the data of `system.profile`.
enum MongoBackup {
    static let magic = "# niu-mongo-backup v1"
    /// Whether `line` is the first line of this format: `# <name>-mongo-backup v1`, `<name>` one lowercase word. The
    /// shape is what is recognised, not the name, so a file this app wrote under another name reads the same way.
    static func isFirstLine(_ line: Substring) -> Bool {
        guard line.hasPrefix("# "), line.hasSuffix("-mongo-backup v1") else { return false }
        return SQLDumpHeader.isWord(line.dropFirst(2).dropLast("-mongo-backup v1".count), lowercase: true)
    }
    static let collectionMark = "#collection "
    static let endMark = "#end "

    // MARK: backup

    static func dump(driver: MongoDriver, db: String, sink: BackupSink, counters: BackupCounters, source: [String: String]) throws -> DumpReport {
        var report = DumpReport()
        let tap = driver.tap
        counters.update { $0.phase = L("Reading the collections…") }
        let infos = try driver.collectionInfos(db: db).filter { !(($0["name"]?.stringValue ?? "").hasPrefix("system.")) }
        // By name, so two backups of the same database are written in the same order (views keep the server's order:
        // one may be defined on another).
        let collections = infos.filter { ($0["type"]?.stringValue ?? "collection") != "view" }
            .sorted { ($0["name"]?.stringValue ?? "") < ($1["name"]?.stringValue ?? "") }
        let views = infos.filter { $0["type"]?.stringValue == "view" }
        var server = ""
        if let info = try? driver.serverInfo(), let v = info["version"]?.stringValue { server = "MongoDB \(v)" }
        var estimates: [String: Int] = [:]
        for c in collections {
            let name = c["name"]?.stringValue ?? ""
            estimates[name] = (try? driver.estimatedCount(db: db, coll: name)) ?? 0
        }
        report.objects.collections = infos.map { $0["name"]?.stringValue ?? "" }
        var head = magic + "\n"
        head += "# niu:source " + SQLDumpHeader.json(source.merging(["server": server]) { a, _ in a }) + "\n"
        head += "# niu:objects " + SQLDumpHeader.json(report.objects.json) + "\n"
        try sink.write(head)
        counters.update {
            $0.phase = L("Writing the documents…")
            $0.itemsTotal = infos.count
            $0.rowsEstimate = Int64(estimates.values.reduce(0, +))
        }
        let started = Date()
        tap.muted = true
        defer { tap.muted = false }
        for info in collections + views {
            try counters.check()
            let name = info["name"]?.stringValue ?? ""
            let type = info["type"]?.stringValue ?? "collection"
            counters.update { $0.item = name }
            var meta = BSONDocument([("name", .string(name)), ("type", .string(type))])
            meta["options"] = info["options"] ?? .document(BSONDocument())
            if type != "view" {
                let idx = try driver.indexes(db: db, coll: name).filter { $0["name"]?.stringValue != "_id_" }
                meta["indexes"] = .array(idx.map { .document(cleanIndex($0)) })
                report.indexes += idx.count
            }
            try sink.write(collectionMark + MongoEJSON.compact(meta) + "\n")
            var count = 0
            if type != "view" {
                var batch = try driver.openFind(db: db, coll: name, filter: BSONDocument(), projection: nil, sort: nil, batchSize: MongoTransfer.batchDocuments)
                while true {
                    var text = ""
                    for d in batch.docs { text += MongoEJSON.compact(d) + "\n" }
                    try sink.write(text)
                    count += batch.docs.count
                    let n = batch.docs.count
                    counters.update { $0.rows += Int64(n); $0.bytes = sink.fileBytes }
                    guard let c = batch.cursor else { break }
                    if counters.isCancelled { driver.killCursor(c); throw BackupCancelled() }
                    batch = try driver.getMore(c, batchSize: MongoTransfer.batchDocuments)
                }
                report.collections += 1
                report.documents += Int64(count)
            } else {
                report.views += 1
            }
            try sink.write(endMark + SQLDumpHeader.json(["name": name, "documents": count]) + "\n")
            counters.update { $0.itemsDone += 1 }
        }
        tap.muted = false
        tap.note("// Niu backup: \(report.collections) collections, \(report.views) views, \(report.documents) documents of \(db)",
                 database: db, started: started, rows: Int(report.documents))
        counters.update { $0.item = "" }
        return report
    }

    /// An index as listIndexes gives it, without what createIndexes doesn't take back (`v`, `ns`).
    static func cleanIndex(_ d: BSONDocument) -> BSONDocument {
        var c = d
        c["v"] = nil
        c["ns"] = nil
        return c
    }

    // MARK: restore

    struct Outcome: Sendable {
        var collections = 0
        var views = 0
        var documents = 0
        var failedDocuments = 0
        var indexes = 0
        var error: String?
        var errorLine: Int?
        var firstFailure: String?
        var cancelled = false
        var dropped = 0
    }

    /// Reads the file line by line and recreates its collections in `db`. A collection that already exists is dropped
    /// first when `dropExisting`, otherwise the restore stops there.
    static func restore(driver: MongoDriver, db: String, url: URL, dropExisting: Bool, counters: BackupCounters) -> Outcome {
        var out = Outcome()
        let tap = driver.tap
        let started = Date()
        let source: BackupSource
        do { source = try BackupSource(url: url) } catch { out.error = error.localizedDescription; return out }
        counters.update { $0.bytesTotal = source.fileSize; $0.phase = L("Inserting the documents…") }
        var existing = Set<String>()
        var current: (name: String, indexes: [BSONDocument])?
        var batch: [BSONDocument] = []
        var batchBytes = 0
        var pendingViews: [BSONDocument] = []
        var lineNo = 0
        var sawMagic = false
        var lines = LineReader()

        func flush() throws {
            guard let c = current, !batch.isEmpty else { return }
            let o = try driver.insertMany(db: db, coll: c.name, docs: batch)
            out.documents += o.inserted
            out.failedDocuments += o.failures.count
            if out.firstFailure == nil, let f = o.failures.first { out.firstFailure = "\(c.name): \(f.message)" }
            let n = out.documents
            counters.update { $0.rows = Int64(n) }
            batch.removeAll(keepingCapacity: true)
            batchBytes = 0
        }
        func create(_ meta: BSONDocument) throws {
            let name = meta["name"]?.stringValue ?? ""
            if existing.contains(name) {
                guard dropExisting else {
                    throw DBError(String(format: L("The collection %@ already exists in %@ (tick “Drop them first” to replace it)."), name, db))
                }
                try driver.dropCollection(db: db, name: name)
                out.dropped += 1
            }
            var cmd = BSONDocument([("create", .string(name))])
            if let opts = meta["options"]?.documentValue { for e in opts.elements { cmd[e.key] = e.value } }
            _ = try driver.runCommand(cmd, db: db)
        }
        func handle(_ text: String) throws {
            if text.isEmpty { return }
            if text.hasPrefix("#") {
                if !sawMagic, Self.isFirstLine(Substring(text)) { sawMagic = true; return }
                if text.hasPrefix(collectionMark) {
                    try flush()
                    let meta = try MongoJSON.parseDocument(String(text.dropFirst(collectionMark.count)))
                    let name = meta["name"]?.stringValue ?? ""
                    counters.update { $0.item = name }
                    if meta["type"]?.stringValue == "view" { pendingViews.append(meta); current = nil; return }
                    try create(meta)
                    out.collections += 1
                    current = (name, (meta["indexes"]?.arrayValue ?? []).compactMap(\.documentValue))
                } else if text.hasPrefix(endMark) {
                    try flush()
                    if let c = current, !c.indexes.isEmpty {
                        _ = try driver.runCommand(BSONDocument([("createIndexes", .string(c.name)), ("indexes", .array(c.indexes.map { .document($0) }))]), db: db)
                        out.indexes += c.indexes.count
                    }
                    current = nil
                    counters.update { $0.itemsDone += 1 }
                }
                return
            }
            guard sawMagic else { throw DBError(L("This is not a MongoDB backup written by Niu.")) }
            guard current != nil else { throw DBError(L("A document comes before its collection.")) }
            batch.append(try MongoJSON.parseDocument(text))
            batchBytes += text.utf8.count
            if batch.count >= MongoTransfer.batchDocuments || batchBytes >= MongoTransfer.batchBytes { try flush() }
        }

        tap.muted = true
        do {
            existing = Set(try driver.listCollections(db: db).map(\.name))
            while let block = try source.read() {
                for l in lines.feed(block) {
                    lineNo += 1
                    try counters.check()
                    do { try handle(l) } catch { out.errorLine = lineNo; throw error }
                }
                let read = source.fileBytesRead
                counters.update { $0.bytes = read }
            }
            for l in lines.finish() {
                lineNo += 1
                do { try handle(l) } catch { out.errorLine = lineNo; throw error }
            }
            try flush()
            for v in pendingViews {
                try counters.check()
                try create(v)
                out.views += 1
            }
        } catch {
            if error is BackupCancelled { out.cancelled = true } else { out.error = error.localizedDescription }
        }
        tap.muted = false
        var text = "// Niu restore: \(out.collections) collections, \(out.views) views, \(out.documents) documents from \(url.lastPathComponent)"
        if out.failedDocuments > 0 { text += ", \(out.failedDocuments) documents failed" }
        if out.cancelled { text += ", cancelled" }
        tap.note(text, database: db, started: started, affected: out.documents, error: out.error)
        return out
    }
}

/// Splits bytes into lines (`\n`, a `\r` before it dropped) as they come, a block at a time.
struct LineReader {
    private var rest: [UInt8] = []

    mutating func feed(_ data: Data) -> [String] {
        rest.append(contentsOf: data)
        var out: [String] = []
        var start = 0
        var i = 0
        let n = rest.count
        while i < n {
            if rest[i] == 10 {
                var end = i
                if end > start && rest[end - 1] == 13 { end -= 1 }
                out.append(String(decoding: rest[start..<end], as: UTF8.self))
                start = i + 1
            }
            i += 1
        }
        if start > 0 { rest.removeFirst(start) }
        return out
    }

    mutating func finish() -> [String] {
        defer { rest = [] }
        if rest.isEmpty { return [] }
        return [String(decoding: rest, as: UTF8.self)]
    }
}
