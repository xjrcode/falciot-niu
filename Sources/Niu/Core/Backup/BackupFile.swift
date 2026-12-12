import Foundation
import zlib

// The files of a backup: written to a hidden partial file next to the target and renamed over it only when complete
// (as the MongoDB export does), optionally gzip-compressed; read back a block at a time, decompressing when the file
// starts with the gzip magic. Neither side ever holds the whole file.

/// Writes a backup file. Not thread-safe: one writer, on one queue at a time (the backup moves it between the session
/// queue and its own task, never both at once).
final class BackupSink: @unchecked Sendable {
    let target: URL
    let partial: URL
    let gzip: Bool
    private let handle: FileHandle
    private var buffer = Data()
    private var zs = z_stream()
    private var zOpen = false
    /// Bytes handed to `write` (before compression).
    private(set) var plainBytes: Int64 = 0
    /// Bytes on disk so far.
    private(set) var fileBytes: Int64 = 0
    private var finished = false
    static let flushAt = 1 << 20

    init(target: URL, gzip: Bool) throws {
        self.target = target
        self.gzip = gzip
        partial = MongoTransfer.partialURL(for: target)
        let fm = FileManager.default
        try? fm.removeItem(at: partial)
        // Owner-only from the moment it exists: a backup holds the whole database.
        guard fm.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let h = try? FileHandle(forWritingTo: partial) else {
            throw DBError(String(format: L("Can't write in %@"), target.deletingLastPathComponent().path))
        }
        handle = h
        if gzip {
            let rc = deflateInit2_(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY,
                                   zlibVersion(), Int32(MemoryLayout<z_stream>.size))
            guard rc == Z_OK else { try? h.close(); try? fm.removeItem(at: partial); throw DBError("zlib: \(rc)") }
            zOpen = true
        }
    }

    deinit {
        if zOpen { deflateEnd(&zs) }
        if !finished { try? handle.close(); try? FileManager.default.removeItem(at: partial) }
    }

    func write(_ s: String) throws { try write(Data(s.utf8)) }

    func write(_ d: Data) throws {
        plainBytes += Int64(d.count)
        buffer.append(d)
        if buffer.count >= Self.flushAt { try flush(final: false) }
    }

    private func flush(final: Bool) throws {
        if !gzip {
            if !buffer.isEmpty { try handle.write(contentsOf: buffer); fileBytes += Int64(buffer.count) }
            buffer.removeAll(keepingCapacity: true)
            return
        }
        var out = [UInt8](repeating: 0, count: 256 << 10)
        var input = [UInt8](buffer)
        buffer.removeAll(keepingCapacity: true)
        let total = input.count
        try input.withUnsafeMutableBufferPointer { inBuf in
            zs.next_in = inBuf.baseAddress
            zs.avail_in = uInt(total)
            // zlib's usual loop: run deflate until it leaves room in the output (all input taken; with Z_FINISH,
            // the stream closed).
            repeat {
                let produced: Int = try out.withUnsafeMutableBufferPointer { o in
                    zs.next_out = o.baseAddress
                    zs.avail_out = uInt(o.count)
                    let rc = deflate(&zs, final ? Z_FINISH : Z_NO_FLUSH)
                    guard rc == Z_OK || rc == Z_STREAM_END || rc == Z_BUF_ERROR else { throw DBError("zlib: \(rc)") }
                    return o.count - Int(zs.avail_out)
                }
                if produced > 0 {
                    try handle.write(contentsOf: Data(out[0..<produced]))
                    fileBytes += Int64(produced)
                }
            } while zs.avail_out == 0
            zs.next_in = nil
        }
    }

    /// Writes what is buffered, closes the file and renames it over the target.
    func finish() throws {
        try flush(final: true)
        if zOpen { deflateEnd(&zs); zOpen = false }
        try handle.synchronize()
        try handle.close()
        if rename(partial.path, target.path) != 0 {
            let msg = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: partial)
            finished = true
            throw DBError(msg)
        }
        finished = true
    }

    /// Closes and deletes the partial file; the target, if there was one, stays as it was.
    func abandon() {
        guard !finished else { return }
        finished = true
        if zOpen { deflateEnd(&zs); zOpen = false }
        try? handle.close()
        try? FileManager.default.removeItem(at: partial)
    }
}

/// Reads a backup file a block at a time, decompressing gzip on the way.
final class BackupSource: @unchecked Sendable {
    let url: URL
    let compressed: Bool
    let fileSize: Int64
    private let handle: FileHandle
    private var zs = z_stream()
    private var zOpen = false
    private var eof = false
    /// The gzip stream reached its end (a file cut short never does).
    private var streamEnded = false
    private var roomLeft = true
    /// Bytes of the file read so far (for progress against `fileSize`).
    private(set) var fileBytesRead: Int64 = 0
    static let block = 1 << 20

    init(url: URL) throws {
        self.url = url
        handle = try FileHandle(forReadingFrom: url)
        fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        let head = (try? handle.read(upToCount: 2)) ?? Data()
        try handle.seek(toOffset: 0)
        compressed = head.count == 2 && head[head.startIndex] == 0x1f && head[head.startIndex + 1] == 0x8b
        if compressed {
            let rc = inflateInit2_(&zs, 15 + 32, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
            guard rc == Z_OK else { try? handle.close(); throw DBError("zlib: \(rc)") }
            zOpen = true
        }
    }

    deinit {
        if zOpen { inflateEnd(&zs) }
        try? handle.close()
    }

    /// The next block of plain bytes; nil at the end of the file.
    func read() throws -> Data? {
        if eof { return nil }
        guard let chunk = try handle.read(upToCount: Self.block), !chunk.isEmpty else {
            eof = true
            if compressed && !streamEnded && fileBytesRead > 0 { throw DBError(L("The compressed file ends in the middle.")) }
            return nil
        }
        fileBytesRead += Int64(chunk.count)
        if !compressed { return chunk }
        var input = [UInt8](chunk)
        var result = Data()
        var out = [UInt8](repeating: 0, count: 1 << 20)
        let total = input.count
        try input.withUnsafeMutableBufferPointer { inBuf in
            zs.next_in = inBuf.baseAddress
            zs.avail_in = uInt(total)
            // Until the input is used up and inflate leaves room in the output (nothing left inside zlib).
            while zs.avail_in > 0 || !roomLeft {
                let (produced, rc): (Int, Int32) = out.withUnsafeMutableBufferPointer { o in
                    zs.next_out = o.baseAddress
                    zs.avail_out = uInt(o.count)
                    let rc = inflate(&zs, Z_NO_FLUSH)
                    return (o.count - Int(zs.avail_out), rc)
                }
                roomLeft = zs.avail_out != 0
                if produced > 0 { result.append(contentsOf: out[0..<produced]) }
                if rc == Z_STREAM_END {
                    streamEnded = true
                    // Concatenated gzip members (gzip -c a b > c) are read one after another.
                    if zs.avail_in > 0 { inflateReset(&zs); streamEnded = false; continue }
                    break
                }
                streamEnded = false
                if rc == Z_BUF_ERROR { break }
                guard rc == Z_OK else { throw DBError(L("The compressed file is damaged.")) }
            }
            zs.next_in = nil
        }
        return result
    }

    /// The first `count` plain bytes (for recognising the file), then back to the start.
    static func peek(_ url: URL, count: Int = 4096) -> (bytes: [UInt8], compressed: Bool)? {
        guard let s = try? BackupSource(url: url) else { return nil }
        var out = [UInt8]()
        while out.count < count, let d = try? s.read() { out += [UInt8](d) }
        return (Array(out.prefix(count)), s.compressed)
    }
}

/// Names and what a file holds, as the restore sheet recognises it from its first bytes.
enum BackupFileKind: Equatable, Sendable {
    /// A SQL file Niu wrote, for this dialect name ("postgres", "mysql", "sqlite").
    case niuSQL(dialect: String)
    case niuMongo
    /// A SQLite database file (a backup made with VACUUM INTO, or any SQLite file).
    case sqliteFile
    /// pg_dump's custom format (pg_restore reads it).
    case pgCustom
    /// mongodump's archive (mongorestore reads it).
    case mongoArchive
    /// Any other text: SQL written by something else.
    case foreignSQL
    case unknown

    static func recognise(_ bytes: [UInt8]) -> BackupFileKind {
        if bytes.starts(with: Array("SQLite format 3\0".utf8)) { return .sqliteFile }
        if bytes.starts(with: Array("PGDMP".utf8)) { return .pgCustom }
        if bytes.starts(with: [0x6d, 0xe2, 0x99, 0x81]) { return .mongoArchive }   // 0x8199e26d, little-endian
        let text = String(decoding: bytes.prefix(4096), as: UTF8.self)
        let first = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        if MongoBackup.isFirstLine(first) { return .niuMongo }
        if let d = SQLDumpHeader.dialect(firstLine: first) {
            return ["postgres", "mysql", "sqlite"].contains(d) ? .niuSQL(dialect: d) : .foreignSQL
        }
        if bytes.contains(0) { return .unknown }
        return .foreignSQL
    }
}

/// What the first lines of a file Niu wrote say: where it comes from, what it creates, what it doesn't carry.
struct BackupHeader: Sendable {
    var source: [String: String] = [:]
    var objects: DumpObjects?
    var notCarried: [String] = []

    static func read(_ url: URL) -> BackupHeader {
        var h = BackupHeader()
        guard let p = BackupSource.peek(url, count: 1 << 20) else { return h }
        let text = String(decoding: p.bytes, as: UTF8.self)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).prefix(400) {
            let l = line.hasPrefix("-- ") ? line.dropFirst(3) : line.hasPrefix("# ") ? line.dropFirst(2) : nil
            guard let l else {
                if line.isEmpty || line == "--" { continue }
                break
            }
            // `niu:source …` (any one lowercase word before the colon: the shape, not the name).
            let directive = SQLDumpHeader.directive(l)
            if let r = directive, r.hasPrefix("source "), let d = r.dropFirst(7).data(using: .utf8),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                for (k, v) in o { h.source[k] = "\(v)" }
            } else if let r = directive, r.hasPrefix("objects ") {
                h.objects = DumpObjects(json: String(r.dropFirst(8)))
            } else if l.hasPrefix("Not carried: ") {
                h.notCarried.append(String(l.dropFirst(13)))
            }
        }
        return h
    }
}

enum BackupNaming {
    /// `<connection>-<database>-<yyyyMMdd-HHmm>.<ext>`, the names folded to letters, digits, `-` and `_`.
    static func defaultName(connection: String, database: String, ext: String, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmm"
        func fold(_ s: String) -> String {
            let folded = s.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
            var out = ""
            for ch in folded.unicodeScalars {
                if CharacterSet.alphanumerics.contains(ch) && ch.isASCII || ch == "_" { out.unicodeScalars.append(ch) }
                else if !out.hasSuffix("-") { out += "-" }
            }
            let t = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            return t.isEmpty ? "db" : String(t.prefix(60))
        }
        let db = database.isEmpty ? "" : "-" + fold(database)
        return fold(connection) + db + "-" + f.string(from: date) + "." + ext
    }
}
