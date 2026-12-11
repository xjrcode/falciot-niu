import Foundation
import CryptoKit
import CommonCrypto
import os

/// Which values of a connection are secrets: its password, the password of its SSH server, and a MongoDB
/// connection string (it usually carries a user and password).
enum Secrets {
    static let secretOptions: Set<String> = ["mongo.uri"]

    /// The secret values the connection holds now, by a key that is stable across saves.
    static func extract(_ c: ConnectionConfig) -> [String: String] {
        var out: [String: String] = [:]
        if !c.password.isEmpty { out["password"] = c.password }
        if !c.ssh.password.isEmpty { out["ssh.password"] = c.ssh.password }
        for k in secretOptions { if let v = c.options[k], !v.isEmpty { out["option/" + k] = v } }
        return out
    }

    /// Visits every place a secret can be; `body` returns the value to keep.
    static func map(_ c: ConnectionConfig, _ body: (String, String) -> String) -> ConnectionConfig {
        var c = c
        c.password = body("password", c.password)
        c.ssh.password = body("ssh.password", c.ssh.password)
        for k in secretOptions { if let v = c.options[k] { c.options[k] = body("option/" + k, v) } }
        return c
    }

    /// The connection with the database and SSH passwords that this Mac's key did not open left empty, so the
    /// window asks for them like missing ones. A connection string cannot be typed in that sheet: `unopenedMessage`.
    static func unopenedAsMissing(_ c: ConnectionConfig) -> ConnectionConfig {
        map(c) { slot, v in slot != "option/mongo.uri" && SecretStore.isSealed(v) ? "" : v }
    }

    /// Why a connection cannot be opened as it is, when a secret it would send is still sealed (the key did not
    /// open it): nil when every secret is plain. A sealed value is never sent to a server in its place.
    static func unopenedMessage(_ c: ConnectionConfig) -> String? {
        if SecretStore.isSealed(c.password) {
            return L("The password of this connection cannot be opened with this Mac's key, so it was not sent. Enter it again, or set the same key as on the other Mac in Settings › General.")
        }
        if c.ssh.enabled, SecretStore.isSealed(c.ssh.password) {
            return L("The SSH password of this connection cannot be opened with this Mac's key, so it was not sent. Enter it again, or set the same key as on the other Mac in Settings › General.")
        }
        if secretOptions.contains(where: { SecretStore.isSealed(c.options[$0] ?? "") }) {
            return L("The connection string of this connection cannot be opened with this Mac's key, so it was not used. Enter it again in the connection, or set the same key as on the other Mac in Settings › General.")
        }
        return nil
    }

    /// The connection as it may be shared: every secret replaced by an empty text.
    static func stripped(_ c: ConnectionConfig) -> ConnectionConfig { map(c) { _, _ in "" } }

    /// Where a secret goes when it is used, as it was saved with it (`SecretStore.Entry.bound`): a saved password is
    /// sent only while the connection still goes there. Readable on purpose (it is shown when a password is held back);
    /// it lives inside the encrypted `.secrets` file, so nobody without the key can write a matching one.
    ///
    /// - The database password: the engine, the server (host and port, or a MongoDB connection string without its
    ///   password), the user, whether TLS is on and checked, and the SSH route.
    /// - The SSH password: the SSH server (host or alias, port) and user. A ProxyJump comes from this Mac's own ssh
    ///   config, which a shared data folder cannot change.
    /// - A MongoDB connection string is recorded with the SSH route but not held back: it names its own servers and
    ///   cannot be changed without the key, and the password sheet could not ask for it.
    static func endpoint(_ slot: String, of c: ConnectionConfig) -> String {
        let route = c.ssh.enabled ? " via ssh://" + sshAccount(c) : ""
        switch slot {
        case "ssh.password": return "ssh://" + sshAccount(c)
        case "password":
            let uri = c.kind == .mongo ? c.options["mongo.uri"] ?? "" : ""
            let server: String
            if !uri.isEmpty { server = MongoURIRedactor.redact(uri) } else {
                let host = (c.host.isEmpty ? "127.0.0.1" : c.host).lowercased()
                server = "\(c.kind.rawValue)://\(c.user)@\(host):\(c.port == 0 ? c.kind.defaultPort : c.port)"
            }
            let tls = c.useTLS ? (c.tlsSkipVerify ? " tls=unchecked" : " tls=checked") : ""
            return server + tls + route
        default: return "\(slot)" + route
        }
    }

    private static func sshAccount(_ c: ConnectionConfig) -> String {
        let port = c.ssh.port == 0 || c.ssh.port == 22 ? "" : ":\(c.ssh.port)"
        return (c.ssh.user.isEmpty ? "" : c.ssh.user + "@") + c.ssh.host.lowercased() + port
    }

    /// Puts `values` back where the connection has an empty place. A value present in the file always wins.
    static func filled(_ c: ConnectionConfig, from values: [String: String]) -> ConnectionConfig {
        var c = map(c) { key, v in v.isEmpty ? (values[key] ?? v) : v }
        // An option left out of the file altogether is not visited by `map`.
        for k in secretOptions where (c.options[k] ?? "").isEmpty { if let v = values["option/" + k] { c.options[k] = v } }
        return c
    }
}

/// The key that encrypts the secrets kept on disk. The app makes one the first time; Settings shows it and lets
/// the person replace it, so that their other Macs can use the same one and open the same secrets.
/// It lives in the app's own folder (0600), never in the data folder.
enum SecretKey {
    static let minimumLength = 16
    static var file: URL { Paths.support.appendingPathComponent("secrets.key") }

    /// 25 characters of a 32-letter alphabet without look-alikes: 125 bits, written in groups of five.
    static func generate() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var bytes = [UInt8](repeating: 0, count: 25)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let chars = bytes.map { alphabet[Int($0) & 31] }
        return stride(from: 0, to: 25, by: 5).map { String(chars[$0..<$0 + 5]) }.joined(separator: "-")
    }

    static func problem(_ key: String) -> String? {
        key.trimmingCharacters(in: .whitespacesAndNewlines).count < minimumLength
            ? String(format: L("The key must have at least %d characters."), minimumLength) : nil
    }

    /// The key the secrets were encrypted with before the last change, kept (0600) only while they are being
    /// encrypted again with the new one: if that is interrupted, the old key is still there to open them.
    static var previousFile: URL { Paths.support.appendingPathComponent("secrets.key.previous") }

    struct Unavailable: LocalizedError {
        var reason: String
        var errorDescription: String? {
            String(format: L("The encryption key could not be read (%@). Passwords cannot be opened or saved until a key is set in Settings › General."), reason)
        }
    }

    /// The saved key. A new one is made (and saved) only when there is no key file at all: a file that is there but
    /// cannot be read, or is empty, is an error, never a reason to replace it (that would lock every secret for good).
    static func load() throws -> String {
        guard FileManager.default.fileExists(atPath: file.path) else {
            let k = generate()
            try save(k)
            return k
        }
        let text: String
        do { text = try String(contentsOf: file, encoding: .utf8) } catch { throw Unavailable(reason: error.localizedDescription) }
        let k = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { throw Unavailable(reason: L("the key file is empty")) }
        return k
    }

    static func save(_ key: String) throws { try save(key, to: file) }

    static func save(_ key: String, to url: URL) throws {
        if ReadOnlyRun.blocksWrite("secret key") { return }
        try PrivateFile.write(Data((key.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").utf8), to: url)
    }
}

/// Where the secrets of each connection are kept, always encrypted with the key of `SecretKey`:
///
/// - `<data folder>/.secrets/<connection id>.enc`, one per connection, written on every save. The folder's
///   `.gitignore` leaves `.secrets/` out, so git never carries it; a synced folder does, and another Mac with the
///   same key opens it.
/// - With secrets kept apart ("team", the default) the connection file has no password at all.
///   Otherwise ("personal") the file carries each secret as `enc:niu:v1:…`, so it can go anywhere.
///
/// A value that the key does not open is never thrown away: it stays as it is until the right key is set.
enum SecretStore {
    struct Keys: Sendable { let enc: SymmetricKey; let mac: SymmetricKey }
    /// No key in use (it could not be read or derived): nothing is opened, and no secret is written.
    struct NoKey: LocalizedError {
        var errorDescription: String? { L("No encryption key is in use, so passwords cannot be saved.") }
    }
    struct Config: Sendable { var separate = true; var keys: Keys? }
    static let config = OSAllocatedUnfairLock(initialState: Config())
    static let inlinePrefix = "enc:niu:v1:"
    /// The PBKDF2 salt of the key derivation.
    static let keySalt = Data("niu.secrets.v1".utf8)
    static let folderName = ".secrets"
    static let iterations = 600_000

    /// The values held back when the connection no longer goes where they were saved for.
    static let boundSlots: Set<String> = ["password", "ssh.password"]

    /// `bound`: for each value, where it may be sent (`Secrets.endpoint`). nil in files written before bindings
    /// existed (and by older versions of the app, which drop it when they rewrite the file).
    struct Entry: Codable, Equatable {
        var values: [String: String] = [:]
        var bound: [String: String]? = nil
    }

    /// A saved secret not put into the connection because the connection no longer goes where it was saved for
    /// (`savedFor`), or because it was saved without that record (`savedFor` nil). Kept in the `.secrets` file as it
    /// is until a new value replaces it.
    struct Withheld: Equatable, Sendable {
        var value: String
        var savedFor: String?
    }

    /// The entry written for a connection: its values, each bound to where the connection sends it now, plus the
    /// values held back that it has no new value for (kept with what they were bound to).
    static func entry(for c: ConnectionConfig, withheld: [String: Withheld] = [:]) -> Entry {
        var values = Secrets.extract(Secrets.map(c) { _, v in isSealed(v) ? "" : v })
        var bound: [String: String] = [:]
        for slot in values.keys { bound[slot] = Secrets.endpoint(slot, of: c) }
        for (slot, w) in withheld where values[slot] == nil {
            values[slot] = w.value
            if let s = w.savedFor { bound[slot] = s }
        }
        return Entry(values: values, bound: values.isEmpty ? nil : bound)
    }

    static var separate: Bool {
        get { config.withLock { $0.separate } }
        set { config.withLock { $0.separate = newValue } }
    }

    /// Deriving takes a moment on purpose (PBKDF2); it happens once per key. If it fails, no key is in use (never a
    /// random one in its place, which would seal secrets nobody can open).
    static func use(key: String) throws {
        let text = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let keys: Keys
        do { keys = try derivedKeys(text) } catch {
            forget()
            throw error
        }
        config.withLock { $0.keys = keys }
    }

    /// The cipher and nonce keys of a key text: PBKDF2-SHA256 with `keySalt`, then HKDF.
    static func derivedKeys(_ text: String) throws -> Keys {
        let master = try derive(text, salt: keySalt, iterations: iterations)
        return Keys(enc: HKDF<SHA256>.deriveKey(inputKeyMaterial: master, info: Data("enc".utf8), outputByteCount: 32),
                    mac: HKDF<SHA256>.deriveKey(inputKeyMaterial: master, info: Data("nonce".utf8), outputByteCount: 32))
    }

    /// No key in use: secrets are neither opened nor written until `use(key:)` succeeds.
    static func forget() {
        config.withLock { $0.keys = nil }
    }

    static var keys: Keys? { config.withLock { $0.keys } }

    // MARK: one value inside a connection file

    /// Same place and same value give the same text, so a save that changes nothing changes no file; the nonce
    /// comes from a keyed hash of both, and so is never reused for two different values.
    /// Throws rather than ever giving the value back unsealed.
    static func sealInline(_ v: String, slot: String) throws -> String {
        guard let k = keys else { throw NoKey() }
        return try sealInline(v, slot: slot, with: k)
    }

    /// `v` sealed with `k`, written with the current prefix.
    static func sealInline(_ v: String, slot: String, with k: Keys) throws -> String {
        let data = Data(v.utf8)
        let tag = HMAC<SHA256>.authenticationCode(for: Data(slot.utf8) + [0] + data, using: k.mac)
        let nonce = try AES.GCM.Nonce(data: Data(tag.prefix(12)))
        guard let combined = try AES.GCM.seal(data, using: k.enc, nonce: nonce).combined else { throw CocoaError(.coderInvalidValue) }
        return inlinePrefix + combined.base64EncodedString()
    }

    static func openInline(_ text: String) -> String? { openInline(text, with: keys) }

    /// `text` opened with `k`. Only `inlinePrefix` is opened.
    static func openInline(_ text: String, with k: Keys?) -> String? {
        guard let k, text.hasPrefix(inlinePrefix), let raw = Data(base64Encoded: String(text.dropFirst(inlinePrefix.count))),
              let box = try? AES.GCM.SealedBox(combined: raw), let data = try? AES.GCM.open(box, using: k.enc) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Whether `v` is a sealed value: `enc:<one lowercase word>:v1:`. Only `inlinePrefix` is ever opened; any other
    /// text of that shape (another format, or another app's) is a value nobody here can open. Either way it is never
    /// taken as the secret itself: it is kept as it is, counted as locked, and never sent nor sealed again.
    static func isSealed(_ v: String) -> Bool {
        if v.hasPrefix(inlinePrefix) { return true }
        guard v.hasPrefix("enc:") else { return false }
        let rest = v.dropFirst(4)
        guard let colon = rest.firstIndex(of: ":"), rest[colon...].hasPrefix(":v1:") else { return false }
        return SQLDumpHeader.isWord(rest[..<colon], lowercase: true)
    }

    /// The connection as it is written to its file in the current mode. A value still sealed after loading is one
    /// the key did not open: it is kept as it is in both modes (in team mode it cannot be moved to `.secrets`
    /// without being opened, and blanking it would delete it). Everything else is blanked (team) or sealed (personal).
    static func prepared(_ c: ConnectionConfig) throws -> ConnectionConfig {
        if separate { return Secrets.map(c) { _, v in isSealed(v) ? v : "" } }
        var failure: Error?
        let out = Secrets.map(c) { slot, v in
            if v.isEmpty || isSealed(v) { return v }
            do { return try sealInline(v, slot: slot) } catch { failure = failure ?? error; return "" }
        }
        if let failure { throw failure }
        return out
    }

    // MARK: the file of a connection in `.secrets`

    /// An id comes from a file somebody else may have written: never let it choose the path.
    static func safeName(_ id: String) -> String {
        let safe = id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-" }
        return safe && !id.isEmpty && id.count <= 80 ? id : SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func folder(in dataFolder: URL) -> URL { dataFolder.appendingPathComponent(folderName, isDirectory: true) }
    static func url(_ id: String, in dataFolder: URL) -> URL { folder(in: dataFolder).appendingPathComponent(safeName(id) + ".enc") }
    /// A file the key did not open when something new had to be written: kept beside, for when the right key comes.
    static func asideURL(_ id: String, in dataFolder: URL) -> URL { folder(in: dataFolder).appendingPathComponent(safeName(id) + ".unreadable.enc") }

    static func encoded(_ e: Entry) -> Data {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(e)) ?? Data()
    }

    /// nil when there is no file or the key does not open it.
    static func read(_ url: URL) -> Entry? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        return openEntry(raw, with: keys)
    }

    /// The bytes of a `.secrets` file opened with `k` alone.
    static func openEntry(_ raw: Data, with k: Keys?) -> Entry? {
        guard let k, let box = try? AES.GCM.SealedBox(combined: raw), let data = try? AES.GCM.open(box, using: k.enc) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    /// Writes only when something changed. `keepUnreadable`: the connection was loaded without some of its secrets
    /// (other key), so a file the key does not open is put aside instead of being replaced.
    /// Without a key in use nothing is touched: an empty entry is a no-op, anything else an error.
    static func write(_ entry: Entry, id: String, dataFolder: URL, keepUnreadable: Bool) throws {
        if ReadOnlyRun.blocksWrite("secrets file") { return }
        guard let k = keys else {
            if entry.values.isEmpty { return }
            throw NoKey()
        }
        let fm = FileManager.default
        let u = url(id, in: dataFolder), aside = asideURL(id, in: dataFolder)
        let exists = fm.fileExists(atPath: u.path)
        let current = exists ? read(u) : nil
        if entry.values.isEmpty {
            if exists, current != nil || !keepUnreadable { try fm.removeItem(at: u) }
            return
        }
        if let current, current == entry { return }
        try fm.createDirectory(at: folder(in: dataFolder), withIntermediateDirectories: true)
        ensureIgnored(in: dataFolder)
        if exists, current == nil, keepUnreadable, !fm.fileExists(atPath: aside.path) { try fm.moveItem(at: u, to: aside) }
        guard let combined = try AES.GCM.seal(encoded(entry), using: k.enc).combined else { throw CocoaError(.fileWriteUnknown) }
        try PrivateFile.write(combined, to: u)
        if fm.fileExists(atPath: aside.path), read(aside) != nil { try? fm.removeItem(at: aside) }
    }

    static func delete(id: String, dataFolder: URL) {
        if ReadOnlyRun.blocksWrite("secrets removal") { return }
        try? FileManager.default.removeItem(at: url(id, in: dataFolder))
        try? FileManager.default.removeItem(at: asideURL(id, in: dataFolder))
    }

    /// The data folder's `.gitignore` leaves `.secrets/` out. Made when missing; a line is added to an existing one.
    static func ensureIgnored(in dataFolder: URL) {
        if ReadOnlyRun.blocksWrite("gitignore") { return }
        let u = dataFolder.appendingPathComponent(".gitignore")
        let line = folderName + "/"
        if let text = try? String(contentsOf: u, encoding: .utf8) {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            if lines.contains(where: { $0 == line || $0 == folderName || $0 == "/" + line || $0 == "/" + folderName }) { return }
            try? (text + (text.hasSuffix("\n") || text.isEmpty ? "" : "\n") + line + "\n").write(to: u, atomically: true, encoding: .utf8)
        } else if !FileManager.default.fileExists(atPath: u.path) {
            try? ("# Niu: passwords of the connections (encrypted). Never commit them.\n" + line + "\n").write(to: u, atomically: true, encoding: .utf8)
        }
    }

    struct Restored {
        var config: ConnectionConfig
        /// Values the key did not open.
        var locked = 0
        /// Saved values not put into the connection (see `Withheld`), by slot.
        var withheld: [String: Withheld] = [:]
        /// Values saved without a binding that were taken as bound to where the connection goes now
        /// (`adoptUnbound`): the `.secrets` file should be written again to record it.
        var adopted = false
    }

    /// What loading does with a connection just read: empty places come from `.secrets`, and values encrypted in
    /// the file are opened. `locked` counts what the key did not open.
    ///
    /// A saved value (from `.secrets`, or sealed in the file) is put in only while the connection still goes where it
    /// was saved for (`Entry.bound`); otherwise it is held back and the password is asked for, so a connection file
    /// changed by someone else (a shared data folder) never receives this Mac's password for its old server. A value
    /// saved before bindings existed has none: with `adoptUnbound` (the first load of this data folder by this version)
    /// it is taken as bound to where the connection goes now; afterwards it is held back like a changed one. A value
    /// written in the clear in the file is the file's own, not a saved secret: it is used as it is.
    static func restore(_ raw: ConnectionConfig, dataFolder: URL, adoptUnbound: Bool = true, inlineBound: String? = nil) -> Restored {
        var c = raw, locked = 0
        let fm = FileManager.default, id = c.id.uuidString
        var bound: [String: String]?, stored: [String: String] = [:]
        for (i, u) in [url(id, in: dataFolder), asideURL(id, in: dataFolder)].enumerated() where fm.fileExists(atPath: u.path) {
            if let e = read(u) {
                c = Secrets.filled(c, from: e.values)
                if i == 0 { bound = e.bound; stored = e.values }
            } else { locked += 1 }
        }
        let inline = openBindings(inlineBound)
        c = Secrets.map(c) { _, v in
            guard isSealed(v) else { return v }
            if let opened = openInline(v) { return opened }
            locked += 1
            return v
        }
        var out = Restored(config: c, locked: locked)
        let inFile = Secrets.extract(raw)
        let held = Secrets.extract(c).filter { slot, v in
            // The two passwords, saved (not the file's own plain value) and opened.
            Self.boundSlots.contains(slot) && !isSealed(v) && (inFile[slot].map { isSealed($0) } ?? true)
        }
        var withheld: [String: Withheld] = [:]
        for (slot, v) in held {
            // The connection as it would be used: the endpoint of the password may depend on the connection string.
            let now = Secrets.endpoint(slot, of: c)
            // A value sealed in the file: its record in the file (for that very sealed text), or the one in `.secrets`
            // when `.secrets` holds the same value. A value from `.secrets`: the record beside it.
            let record: String?
            if let sealed = inFile[slot], isSealed(sealed) {
                let fromFile = inline[slot].flatMap { $0.value == sealed ? $0.for : nil }
                let fromStore = stored[slot] == v ? bound?[slot] : nil
                record = fromFile == now || fromStore == now ? now : (fromFile ?? fromStore)
            } else {
                record = bound?[slot]
            }
            if let b = record {
                if b != now { withheld[slot] = Withheld(value: v, savedFor: b) }
            } else if adoptUnbound {
                out.adopted = true
            } else {
                withheld[slot] = Withheld(value: v, savedFor: nil)
            }
        }
        if !withheld.isEmpty { out.config = Secrets.map(c) { slot, v in withheld[slot] == nil ? v : "" } }
        out.withheld = withheld
        return out
    }

    struct InlineBinding: Codable, Equatable {
        var `for`: String
        /// The sealed text in the file it is for: a record copied beside another sealed value does not fit it.
        var value: String
    }

    /// Personal mode: the record of where each password sealed in the connection file may go, sealed as one value
    /// (deterministic, like the passwords, so saving again changes nothing). `prepared` is the connection as written
    /// (sealed values), `opened` the same with them in the clear. nil when nothing is sealed in the file.
    static func inlineBindings(_ prepared: ConnectionConfig, opened: ConnectionConfig) throws -> String? {
        guard !separate else { return nil }
        let sealed = Secrets.extract(prepared), plain = Secrets.extract(opened)
        var map: [String: InlineBinding] = [:]
        for slot in boundSlots {
            guard let s = sealed[slot], isSealed(s), let p = plain[slot], !isSealed(p) else { continue }
            map[slot] = InlineBinding(for: Secrets.endpoint(slot, of: opened), value: s)
        }
        guard !map.isEmpty else { return nil }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try sealInline(String(decoding: try enc.encode(map), as: UTF8.self), slot: "secretsBound")
    }

    static func openBindings(_ text: String?) -> [String: InlineBinding] {
        guard let text, let json = openInline(text),
              let map = try? JSONDecoder().decode([String: InlineBinding].self, from: Data(json.utf8)) else { return [:] }
        return map
    }

    /// Why the saved passwords of a connection were not used, for the password sheet.
    static func withheldMessage(_ w: [String: Withheld]) -> String? {
        guard !w.isEmpty else { return nil }
        if let saved = w.values.compactMap(\.savedFor).sorted().first {
            // A word joiner after each "/" and "-" keeps an address such as postgres://user@db-old.example.com:5432
            // on one line (text wraps after those otherwise); it still wraps at the spaces before "tls=" and "via".
            let shown = saved.replacingOccurrences(of: "/", with: "/\u{2060}").replacingOccurrences(of: "-", with: "-\u{2060}")
            return String(format: L("The saved password was not sent: it was saved for %@, and the connection has changed since (its server, user, TLS or SSH settings). Type it again to use it with the connection as it is now."), shown)
        }
        return L("The saved password was not sent: it was saved without a record of the server it is for, and this connection's file came from elsewhere. Type it again to use it with this connection.")
    }

    static func derive(_ password: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        var out = [UInt8](repeating: 0, count: 32)
        let pw = Array(password.precomposedStringWithCanonicalMapping.utf8)
        let status = salt.withUnsafeBytes { s in
            pw.withUnsafeBufferPointer { p in
                p.withMemoryRebound(to: CChar.self) { chars in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), chars.baseAddress, pw.count,
                                         s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &out, out.count)
                }
            }
        }
        guard status == kCCSuccess else { throw CocoaError(.fileWriteUnknown) }
        return SymmetricKey(data: out)
    }
}
