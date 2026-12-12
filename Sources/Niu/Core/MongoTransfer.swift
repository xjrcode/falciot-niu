import Foundation

// Export, import, paste and Copy All for a MongoDB collection. Every command goes through `MongoDriver.runCommand` (the
// query log), one `DBSession.perform` per batch, so other work on the connection (the tab's own reload, the sidebar)
// gets its turn between batches. Files are written to a hidden `.niu-partial` file next to the target and renamed
// over it only when complete: a cancelled or failed export leaves the target as it was.

/// What is exported or copied: the find of the tab (filter, projection and sort, no paging) or the whole collection.
struct MongoQuerySpec: Sendable {
    var db: String
    var collection: String
    var filter = BSONDocument()
    var projection: BSONDocument?
    var sort: BSONDocument?
}

enum MongoExportFormat: String, CaseIterable, Sendable {
    case csv, json, ndjson

    var fileExtension: String { rawValue }
    var title: String {
        switch self {
        case .csv: return "CSV"
        case .json: return L("JSON array")
        case .ndjson: return L("NDJSON (one document per line)")
        }
    }
}

struct MongoExportOptions: Sendable, Equatable {
    var format = MongoExportFormat.json
    var delimiter: Character = ","
    /// UTF-8 byte order mark first, so Excel reads the file as UTF-8.
    var bom = false
    /// "Protect against formulas" (`CSVFormulaGuard`).
    var formulaGuard = true
}

/// Progress of a running export, import, paste or Copy All, shown in the collection tab with its Cancel button.
@Observable @MainActor
final class MongoTransferProgress {
    let title: String
    var done = 0
    var total: Int?
    /// Import: bytes of the file read so far (the total is the file size).
    var bytesRead: Int64 = 0
    var fileSize: Int64 = 0
    private(set) var cancelRequested = false
    /// The same request, readable off the main thread (the local CSV pass checks it between blocks).
    let cancelFlag = LockedValue(false)

    init(title: String, total: Int? = nil) {
        self.title = title
        self.total = total
    }

    func cancel() {
        cancelRequested = true
        cancelFlag.set(true)
    }

    var fraction: Double? {
        if fileSize > 0 { return min(1, Double(bytesRead) / Double(fileSize)) }
        guard let t = total, t > 0 else { return nil }
        return min(1, Double(done) / Double(t))
    }
}

enum MongoTransfer {
    /// Documents per batch read from a cursor (export, Copy All) and written per insert (import, paste).
    static let batchDocuments = 1000
    /// An insert also stops growing at this many bytes of source text, well under the server's 48 MB message limit.
    static let batchBytes = 8 << 20
    /// Copy All copies at most this many documents (beyond that, Export).
    static let copyAllCap = 50_000
    /// Copy All asks first above this many documents.
    static let copyAllConfirm = 1000

    enum Ending: Sendable {
        case finished
        case cancelled
        case failed(String)
    }

    // MARK: export

    struct ExportOutcome: Sendable {
        var ending: Ending
        var documents = 0
        var columns = 0
    }

    /// Turns batches of documents into file text. A value carried from batch to batch (through the session queue and
    /// back), so its state is never shared.
    struct Encoder: Sendable {
        let options: MongoExportOptions
        private(set) var columns = MongoCSV.Columns()
        private(set) var written = 0

        init(_ options: MongoExportOptions) { self.options = options }

        mutating func encode(_ docs: [BSONDocument]) -> Data {
            var out = ""
            for d in docs {
                switch options.format {
                case .json:
                    out += written == 0 ? "[\n" : ",\n"
                    out += MongoEJSON.arrayElement(d)
                case .ndjson:
                    out += MongoEJSON.compact(d) + "\n"
                case .csv:
                    // Rows go to a side file with the columns known so far; `finishCSV` writes the header (only known
                    // at the end) and pads them. A first cell `.` keeps a document with no fields from being a blank line.
                    let cells = columns.row(d)
                    out += "." + String(options.delimiter) + MongoCSV.line(cells, width: cells.count, delimiter: options.delimiter,
                                                                         guardFormulas: options.formulaGuard)
                }
                written += 1
            }
            return Data(out.utf8)
        }

        /// What closes the file (JSON: the bracket).
        var footer: Data {
            switch options.format {
            case .json: return Data((written == 0 ? "[]\n" : "\n]\n").utf8)
            case .ndjson, .csv: return Data()
            }
        }
    }

    static func partialURL(for url: URL, _ suffix: String = "niu-partial") -> URL {
        url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + "." + suffix)
    }

    @MainActor
    static func export(session: DBSession, driver: MongoDriver, query: MongoQuerySpec, options: MongoExportOptions,
                       to url: URL, progress: MongoTransferProgress) async -> ExportOutcome {
        let fm = FileManager.default
        let partial = partialURL(for: url)
        let rowsFile = options.format == .csv ? partialURL(for: url, "niu-rows") : partial
        func cleanUp() {
            try? fm.removeItem(at: partial)
            if rowsFile != partial { try? fm.removeItem(at: rowsFile) }
        }
        guard fm.createFile(atPath: rowsFile.path, contents: nil), let handle = try? FileHandle(forWritingTo: rowsFile) else {
            return ExportOutcome(ending: .failed(String(format: L("Can't write in %@"), url.deletingLastPathComponent().path)))
        }
        var encoder = Encoder(options)
        var cursor: MongoDriver.Cursor?
        var first = true
        let d = driver, q = query, size = batchDocuments
        do {
            repeat {
                let e = encoder, c = cursor, isFirst = first
                let (next, nextCursor, n) = try await session.perform(origin: .user) { () -> (Encoder, MongoDriver.Cursor?, Int) in
                    var e = e
                    let batch = isFirst
                        ? try d.openFind(db: q.db, coll: q.collection, filter: q.filter, projection: q.projection, sort: q.sort, batchSize: size)
                        : try d.getMore(c!, batchSize: size)
                    try handle.write(contentsOf: e.encode(batch.docs))
                    return (e, batch.cursor, batch.docs.count)
                }
                encoder = next; cursor = nextCursor; first = false
                progress.done += n
            } while cursor != nil && !progress.cancelRequested
            if progress.cancelRequested {
                if let c = cursor { _ = try? await session.perform(origin: .user) { d.killCursor(c) } }
                try? handle.close()
                cleanUp()
                return ExportOutcome(ending: .cancelled, documents: encoder.written)
            }
            try handle.write(contentsOf: encoder.footer)
            try handle.close()
            if options.format == .csv {
                let names = encoder.columns.names, flag = progress.cancelFlag
                try await offMain {
                    try finishCSV(rows: rowsFile, to: partial, header: names, options: options, cancelled: { flag.get() })
                }
                try? fm.removeItem(at: rowsFile)
                if progress.cancelRequested { cleanUp(); return ExportOutcome(ending: .cancelled, documents: encoder.written) }
            }
            if rename(partial.path, url.path) != 0 { throw DBError(String(cString: strerror(errno))) }
            return ExportOutcome(ending: .finished, documents: encoder.written, columns: encoder.columns.names.count)
        } catch {
            try? handle.close()
            if let c = cursor { _ = try? await session.perform(origin: .user) { d.killCursor(c) } }
            cleanUp()
            return ExportOutcome(ending: .failed(error.localizedDescription), documents: encoder.written)
        }
    }

    /// Second, local pass of a CSV export: the header, then every row padded to the final number of columns.
    nonisolated static func finishCSV(rows: URL, to out: URL, header: [String], options: MongoExportOptions,
                                      cancelled: () -> Bool) throws {
        guard FileManager.default.createFile(atPath: out.path, contents: nil) else { throw DBError(L("Can't create the file")) }
        let input = try FileHandle(forReadingFrom: rows)
        let output = try FileHandle(forWritingTo: out)
        defer { try? input.close(); try? output.close() }
        var head = options.bom ? "\u{FEFF}" : ""
        // Cells were guarded in the first pass, where their types are known (a Double -Infinity is not text).
        head += MongoCSV.headerLine(options.formulaGuard ? header.map(CSVFormulaGuard.protect) : header, delimiter: options.delimiter)
        try output.write(contentsOf: Data(head.utf8))
        var reader = CSVRowReader(delimiter: options.delimiter)
        let d = options.delimiter, width = header.count
        func write(_ list: [CSVRowReader.Row]) throws {
            var text = ""
            for r in list {
                let cells = r.fields.dropFirst()   // the `.` marker
                var parts: [String] = []
                parts.reserveCapacity(width)
                for f in cells { parts.append(MongoCSV.field(f.text, delimiter: d, emptyString: f.quoted)) }
                while parts.count < width { parts.append("") }
                text += parts.joined(separator: String(d)) + "\r\n"
            }
            try output.write(contentsOf: Data(text.utf8))
        }
        while true {
            if cancelled() { return }
            guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            var got: [CSVRowReader.Row] = []
            reader.feed(chunk, into: &got)
            try write(got)
        }
        var last: [CSVRowReader.Row] = []
        try reader.finish(into: &last)
        try write(last)
    }

    // MARK: Copy All

    struct CopyOutcome: Sendable {
        var ending: Ending
        var text = ""
        var documents = 0
    }

    /// The whole result of the query as one JSON array (at most `copyAllCap` documents).
    @MainActor
    static func copyAll(session: DBSession, driver: MongoDriver, query: MongoQuerySpec, progress: MongoTransferProgress) async -> CopyOutcome {
        var out = ""
        var count = 0
        var cursor: MongoDriver.Cursor?
        var first = true
        let d = driver, q = query, size = batchDocuments
        do {
            repeat {
                let c = cursor, isFirst = first
                let batch = try await session.perform(origin: .user) { () -> ([BSONDocument], MongoDriver.Cursor?) in
                    let b = isFirst
                        ? try d.openFind(db: q.db, coll: q.collection, filter: q.filter, projection: q.projection, sort: q.sort, batchSize: size)
                        : try d.getMore(c!, batchSize: size)
                    return (b.docs, b.cursor)
                }
                cursor = batch.1; first = false
                for doc in batch.0 {
                    out += count == 0 ? "[\n" : ",\n"
                    out += MongoEJSON.arrayElement(doc)
                    count += 1
                }
                progress.done = count
                if count > copyAllCap {
                    if let c = cursor { _ = try? await session.perform(origin: .user) { d.killCursor(c) } }
                    return CopyOutcome(ending: .failed(String(format: L("More than %d documents: use Export instead."), copyAllCap)))
                }
            } while cursor != nil && !progress.cancelRequested
            if progress.cancelRequested {
                if let c = cursor { _ = try? await session.perform(origin: .user) { d.killCursor(c) } }
                return CopyOutcome(ending: .cancelled)
            }
            out += count == 0 ? "[]\n" : "\n]\n"
            return CopyOutcome(ending: .finished, text: out, documents: count)
        } catch {
            if let c = cursor { _ = try? await session.perform(origin: .user) { d.killCursor(c) } }
            return CopyOutcome(ending: .failed(error.localizedDescription))
        }
    }

    // MARK: inserting (paste and import)

    /// What an insert of many documents did. `failures` keeps the first `keptFailures`, `failed` counts them all.
    struct InsertReport: Sendable {
        var total = 0
        var inserted = 0
        var failed = 0
        var failures: [(place: String, message: String)] = []
        var ending = Ending.finished
        /// Import: blank lines skipped, cells read as Windows-1252.
        var blankLines = 0
        var nonUTF8Cells = 0
        static let keptFailures = 50

        mutating func fail(_ place: String, _ message: String) {
            failed += 1
            if failures.count < Self.keptFailures { failures.append((place, message)) }
        }
    }

    /// Splits documents into inserts of at most `batchDocuments` documents and `batchBytes` bytes.
    static func batches(_ sizes: [Int], maxCount: Int = batchDocuments, maxBytes: Int = batchBytes) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = 0, bytes = 0
        for (i, s) in sizes.enumerated() {
            if i > start && (i - start >= maxCount || bytes + s > maxBytes) {
                out.append(start..<i)
                start = i
                bytes = 0
            }
            bytes += s
        }
        if start < sizes.count { out.append(start..<sizes.count) }
        return out
    }

    /// The documents without their `_id` (new ones are made when they are inserted).
    static func withoutIDs(_ docs: [BSONDocument]) -> [BSONDocument] {
        docs.map { d in var c = d; c["_id"] = nil; return c }
    }

    /// Pasted documents, inserted unordered in batches: those the server refuses are reported by their number in the
    /// paste and their `_id`.
    @MainActor
    static func insert(session: DBSession, driver: MongoDriver, db: String, collection: String, docs: [BSONDocument],
                       newIDs: Bool, progress: MongoTransferProgress) async -> InsertReport {
        var report = InsertReport(total: docs.count)
        let list = newIDs ? withoutIDs(docs) : docs.map(MongoDriver.withId)
        let ranges = batches(list.map { $0.encode().count })
        let d = driver
        for r in ranges {
            if progress.cancelRequested { report.ending = .cancelled; break }
            let batch = Array(list[r])
            do {
                let o = try await session.perform(origin: .user) { try d.insertMany(db: db, coll: collection, docs: batch) }
                report.inserted += o.inserted
                for f in o.failures {
                    let i = r.lowerBound + max(0, f.index)
                    let id = list[i]["_id"].map { MongoTablePreview.text($0, max: 60) } ?? ""
                    report.fail(String(format: L("Document %d (_id %@)"), i + 1, id), f.message)
                }
            } catch {
                report.ending = .failed(error.localizedDescription)
                break
            }
            progress.done = r.upperBound
        }
        return report
    }

    // MARK: import

    enum ImportFormat: Sendable, Equatable {
        /// A JSON array, NDJSON, or documents one after another.
        case json
        case csv(MongoCSV.ImportOptions)
    }

    /// One thing read from the file: a document ready to insert, or the reason a document or row can't be.
    enum ImportItem: Sendable {
        case document(BSONDocument, line: Int, bytes: Int)
        case failure(line: Int, message: String)
    }

    /// Reads a JSON, NDJSON or CSV file a block at a time. A value: each `next` returns it with its new position.
    struct ImportReader: Sendable {
        let format: ImportFormat
        private let handle: FileHandle
        private var splitter = JSONValueSplitter()
        private var csv: CSVRowReader
        private(set) var header: (names: [String], paths: [[String]])?
        private var pending: [ImportItem] = []
        private var documents = 0
        private(set) var eof = false
        /// Why the reading stopped, thrown once the documents before it are taken.
        private var failure: (any Error)?
        private(set) var bytesRead: Int64 = 0
        var blankLines: Int { csv.blankLines }
        var nonUTF8Cells: Int { csv.nonUTF8Cells }
        static let block = 1 << 20

        init(url: URL, format: ImportFormat) throws {
            self.format = format
            handle = try FileHandle(forReadingFrom: url)
            if case .csv(let o) = format { csv = CSVRowReader(delimiter: o.delimiter) } else { csv = CSVRowReader(delimiter: ",") }
        }

        func close() { try? handle.close() }

        /// Up to `maxCount` items (or `maxBytes` of source); empty when the file is done. Throws when the file can't be
        /// read on (a JSON value never closed, a CSV header that can't be fields): what came before stays valid.
        mutating func next(maxCount: Int = MongoTransfer.batchDocuments, maxBytes: Int = MongoTransfer.batchBytes) throws -> [ImportItem] {
            if pending.isEmpty, let f = failure { failure = nil; throw f }
            var bytes = 0
            // An error ends the reading, but the documents read before it are returned (and inserted) first.
            do {
                while !eof && (pending.count < maxCount) {
                    guard let chunk = try handle.read(upToCount: Self.block), !chunk.isEmpty else {
                        eof = true
                        try take(nil)
                        break
                    }
                    bytesRead += Int64(chunk.count)
                    try take(chunk)
                    bytes += chunk.count
                    if bytes >= maxBytes { break }
                }
            } catch {
                eof = true
                failure = error
                if pending.isEmpty { failure = nil; throw error }
            }
            var size = 0, n = 0
            while n < pending.count && n < maxCount {
                if case .document(_, _, let b) = pending[n] { size += b }
                n += 1
                if size >= maxBytes { break }
            }
            let out = Array(pending.prefix(n))
            pending.removeFirst(n)
            return out
        }

        private mutating func take(_ chunk: Data?) throws {
            switch format {
            case .json:
                var values: [JSONValueSplitter.Value] = []
                if let chunk { try splitter.feed(chunk, into: &values) } else { try splitter.finish(into: &values) }
                for v in values {
                    documents += 1
                    do { pending.append(.document(try MongoPaste.document(v, number: documents), line: v.line, bytes: v.bytes.count)) }
                    catch { pending.append(.failure(line: v.line, message: error.localizedDescription)) }
                }
            case .csv(let options):
                var rows: [CSVRowReader.Row] = []
                if let chunk { csv.feed(chunk, into: &rows) } else { try csv.finish(into: &rows) }
                for r in rows {
                    guard let h = header else {
                        header = try MongoCSV.headerPaths(r.fields.map(\.text))
                        continue
                    }
                    do {
                        let doc = try MongoCSV.document(paths: h.paths, row: r.fields, options: options)
                        pending.append(.document(doc, line: r.line, bytes: r.fields.reduce(8) { $0 + $1.text.utf8.count }))
                    } catch {
                        pending.append(.failure(line: r.line, message: error.localizedDescription))
                    }
                }
            }
        }
    }

    /// What the import sheet shows before anything is inserted: the first items and, for CSV, the columns.
    struct ImportPreview: Sendable {
        var items: [ImportItem] = []
        var header: [String] = []
        var error: String?
        var fileSize: Int64 = 0
    }

    nonisolated static func preview(url: URL, format: ImportFormat, count: Int = 20) -> ImportPreview {
        var p = ImportPreview()
        p.fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        do {
            var r = try ImportReader(url: url, format: format)
            defer { r.close() }
            p.items = try r.next(maxCount: count, maxBytes: 4 << 20)
            p.header = r.header?.names ?? []
        } catch { p.error = error.localizedDescription }
        return p
    }

    @MainActor
    static func importFile(session: DBSession, driver: MongoDriver, db: String, collection: String, url: URL,
                           format: ImportFormat, newIDs: Bool, progress: MongoTransferProgress) async -> InsertReport {
        var report = InsertReport()
        progress.fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        var reader: ImportReader
        do { reader = try ImportReader(url: url, format: format) } catch {
            report.ending = .failed(error.localizedDescription)
            return report
        }
        defer { reader.close() }
        let d = driver
        while true {
            if progress.cancelRequested { report.ending = .cancelled; break }
            let r = reader
            let read: (ImportReader, [ImportItem])
            do {
                read = try await offMain { () throws -> (ImportReader, [ImportItem]) in
                    var r = r
                    let items = try r.next()
                    return (r, items)
                }
            } catch {
                report.ending = .failed(error.localizedDescription)
                break
            }
            reader = read.0
            let items = read.1
            if items.isEmpty { break }
            var docs: [BSONDocument] = [], lines: [Int] = []
            for item in items {
                report.total += 1
                switch item {
                case .document(let doc, let line, _):
                    var x = doc
                    if newIDs { x["_id"] = nil }
                    docs.append(MongoDriver.withId(x)); lines.append(line)
                case .failure(let line, let message):
                    report.fail(String(format: L("Line %d"), line), message)
                }
            }
            if !docs.isEmpty {
                let batch = docs
                do {
                    let o = try await session.perform(origin: .user) { try d.insertMany(db: db, coll: collection, docs: batch) }
                    report.inserted += o.inserted
                    for f in o.failures {
                        let i = max(0, min(f.index, lines.count - 1))
                        report.fail(String(format: L("Line %d"), lines[i]), f.message)
                    }
                } catch {
                    report.ending = .failed(error.localizedDescription)
                    break
                }
            }
            progress.done = report.total
            progress.bytesRead = reader.bytesRead
        }
        report.blankLines = reader.blankLines
        report.nonUTF8Cells = reader.nonUTF8Cells
        return report
    }
}
