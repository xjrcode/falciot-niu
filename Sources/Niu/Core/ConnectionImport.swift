import Foundation
import CryptoKit

/// What the import sheet offers (File › Import…, the sidebar's + menu, Settings › General): connections saved by
/// another client. TablePlus is read from its own folder on this Mac; DBeaver and Studio 3T from a file the person
/// picks. TablePlus and DBeaver bring no passwords (each connection asks for its password the first time); a
/// Studio 3T file exported with passwords brings them.
enum ImportSource: String, CaseIterable, Identifiable, Sendable {
    case tablePlus, dbeaver, studio3T

    var id: String { rawValue }

    /// The other product's own name (shown as it is in every language).
    var title: String {
        switch self {
        case .tablePlus: return "TablePlus"
        case .dbeaver: return "DBeaver"
        case .studio3T: return "Studio 3T"
        }
    }
}

/// Shared by the importers: what one read gave, and how a picked file is read.
enum ConnectionImport {
    /// What an importer read.
    struct Result {
        var connections: [ConnectionConfig] = []
        /// Kinds of connection this app has no driver for (the other app's own name for them), with how many each.
        var unsupported: [String: Int] = [:]
        var overSSH = 0
        /// What could not be read as a connection: "line 4" (Studio 3T: never the line's text, which may hold a
        /// password), or a DBeaver connection id whose entry is not an object.
        var unreadable: [String] = []
        /// Connection strings whose own password was imported (Studio 3T, a file exported with passwords).
        var passwordsImported = 0
        /// Connection strings with a password among their options (a certificate's, an SSH server's): left out.
        var passwordsLeftOut = 0
        /// Connections that came without a user name (DBeaver keeps it with the password, which is not read).
        var withoutUser = 0
    }

    /// A picked file is read whole only up to this size: anything larger is not a connection list.
    static let maxFileBytes = 5 * 1024 * 1024

    /// The bytes of a file the person picked: a regular local file (not a folder; a link is read as the file it points
    /// to; nothing is fetched from the network), at most `maxFileBytes`. Nothing else is opened: paths named inside it are not read.
    static func readPicked(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw DBError(L("Only a file on this Mac can be imported.")) }
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true else { throw DBError(L("That is not a file that can be imported.")) }
        if let size = values?.fileSize, size > maxFileBytes {
            throw DBError(String(format: L("The file is too large to be a list of connections (over %d MB)."), maxFileBytes / 1024 / 1024))
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
        if data.count > maxFileBytes {
            throw DBError(String(format: L("The file is too large to be a list of connections (over %d MB)."), maxFileBytes / 1024 / 1024))
        }
        return data
    }

    /// A connection id that is the same each time the same entry is imported (so importing again updates it and
    /// keeps the passwords typed here): a UUID made from a hash of the source and the entry's own key.
    static func stableID(_ source: ImportSource, _ key: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data((source.rawValue + "\u{0}" + key).utf8)))
        var b = Array(digest.prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50   // version 5 layout (name-based); the hash is SHA-256, cut to 16 bytes
        b[8] = (b[8] & 0x3F) | 0x80   // RFC 4122 variant
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// Text that is not UTF-8 (a file of another kind) reads as nil.
    static func text(_ data: Data) -> String? {
        var d = data
        if d.starts(with: [0xEF, 0xBB, 0xBF]) { d = d.dropFirst(3) }
        return String(data: d, encoding: .utf8)
    }
}
