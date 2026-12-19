import Foundation
import SwiftUI
import Yams

/// A connection as its YAML file holds it (`type: connection.niu`). Everything but the id, name and kind is
/// written only when it says something.
struct ConnectionFile: Codable {
    static let fileType = "connection.niu"
    /// What every type this app has written looks like: `connection.` and one lowercase word (the app's name when it
    /// wrote the file). Recognised by that shape, not by a list of names: a file written under another name of the app
    /// is read as it is and written with `fileType` when it is saved.
    static let typePrefix = "connection."
    static func isConnectionType(_ t: String) -> Bool {
        guard t.hasPrefix(typePrefix) else { return false }
        return SQLDumpHeader.isWord(t.dropFirst(typePrefix.count), lowercase: true)
    }
    static let schemaVersion = "1.0"

    struct SSH: Codable {
        var host: String?
        var port: Int?
        var user: String?
        var password: String?
        var keyPath: String?
    }

    var type = ConnectionFile.fileType
    var schema_version: String? = ConnectionFile.schemaVersion
    var id: String
    var name: String
    var kind: String
    var group: String?
    var tag: String?
    var host: String?
    var port: Int?
    var user: String?
    var password: String?
    var database: String?
    var filePath: String?
    var useTLS: Bool?
    /// "Don't check the certificate (insecure)"; written only when on, so a missing key reads as off.
    var tlsInsecure: Bool?
    var ssh: SSH?
    /// Personal mode: where each password sealed in this file may be sent, sealed too (`SecretStore.inlineBindings`),
    /// so the record travels with the file to another Mac with the same key.
    var secretsBound: String?
    var options: [String: String]?

    init(_ c: ConnectionConfig) {
        func some(_ s: String) -> String? { s.isEmpty ? nil : s }
        id = c.id.uuidString; name = c.name; kind = c.kind.rawValue
        group = some(c.group); tag = c.tag.rawValue
        if c.kind.isFileBased { filePath = some(c.filePath) } else {
            host = some(c.host); port = c.port == 0 ? nil : c.port; user = some(c.user); database = some(c.database)
        }
        password = some(c.password)
        useTLS = c.useTLS ? true : nil
        tlsInsecure = c.tlsSkipVerify ? true : nil
        if c.ssh.enabled {
            ssh = SSH(host: some(c.ssh.host), port: c.ssh.port, user: some(c.ssh.user), password: some(c.ssh.password),
                      keyPath: c.ssh.useKey ? c.ssh.keyPath : nil)
        }
        let opts = c.options.filter { !$0.value.isEmpty }
        options = opts.isEmpty ? nil : opts
    }

    /// Whether a file's `schema_version` is newer than the one this build writes (or cannot be read as a version):
    /// such a file may hold fields this build would drop, so it is never rewritten.
    static func isNewer(_ version: String?) -> Bool {
        guard let version else { return false }
        func parts(_ v: String) -> [Int]? {
            let p = v.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            return p.contains(nil) ? nil : p.compactMap { $0 }
        }
        guard let theirs = parts(version), let mine = parts(schemaVersion) else { return true }
        for i in 0..<max(theirs.count, mine.count) {
            let a = i < theirs.count ? theirs[i] : 0, b = i < mine.count ? mine[i] : 0
            if a != b { return a > b }
        }
        return false
    }

    /// nil when the file names a kind of database this build does not know.
    var config: ConnectionConfig? {
        guard let k = DBKind(rawValue: kind) else { return nil }
        var c = ConnectionConfig()
        c.id = UUID(uuidString: id) ?? UUID(); c.name = name; c.kind = k
        c.group = group ?? ""; c.tag = tag.flatMap(EnvTag.init(rawValue:)) ?? .local
        c.host = host ?? (k.isFileBased ? "" : "127.0.0.1"); c.port = port ?? k.defaultPort
        c.user = user ?? ""; c.password = password ?? ""; c.database = database ?? ""; c.filePath = filePath ?? ""
        c.useTLS = useTLS ?? false
        c.tlsSkipVerify = tlsInsecure ?? false
        if let s = ssh {
            c.ssh = SSHConfig(enabled: true, host: s.host ?? "", port: s.port ?? 22, user: s.user ?? "", password: s.password ?? "",
                              useKey: s.keyPath != nil, keyPath: s.keyPath ?? "")
        }
        c.options = options ?? [:]
        // MongoDB connections kept the same choice as an option before every engine had it: read as the setting.
        if let legacy = c.options.removeValue(forKey: "mongo.tlsInsecure"), legacy == "true" { c.tlsSkipVerify = true }
        return c
    }

    static func yaml(_ c: ConnectionConfig, secretsBound: String? = nil) -> String {
        let enc = YAMLEncoder()
        enc.options.sortKeys = false
        var f = ConnectionFile(c)
        f.secretsBound = secretsBound
        // A dictionary has no order of its own: written sorted, so that a save that changes nothing changes no file.
        let opts = f.options; f.options = nil
        var text = (try? enc.encode(f)) ?? ""
        if let opts, !opts.isEmpty {
            enc.options.sortKeys = true
            text += (try? enc.encode(["options": opts])) ?? ""
        }
        return text
    }
}

/// Saved connections: one YAML file each in the data folder, their passwords encrypted apart (see `SecretStore`).
///
/// Loading never rewrites a file unless it has to be brought to the current form (a password in the clear, or
/// secrets kept in the other mode); a file with values the key does not open, or written by a newer version, is
/// never rewritten at all.
///
/// Observed with Observation, like the view models: a view redraws when a property it read changes (the connections,
/// the settings, the errors…), not on every change of the store. `settings` is one value, so a view that reads any
/// setting redraws on any settings change. MainModel (`errors`) and AppDelegate (`settings`) follow changes through
/// `observeChanges`.
@Observable @MainActor
final class ConnectionStore {
    private(set) var connections: [ConnectionConfig] = []
    var settings: AppSettings
    /// Secrets the key of this Mac did not open, counted at the last load.
    private(set) var lockedSecrets = 0
    var errors: [String] = []
    /// The key in use, for Settings to show; nil when it could not be read (see `secretKeyProblem`).
    private(set) var secretKey: String?
    /// Why no key is in use. While there is none, nothing is opened and no secret is written.
    private(set) var secretKeyProblem: String?
    /// False when the data folder could not be read: nothing is written to it until it can.
    private(set) var folderAvailable = true
    @ObservationIgnored private var files: [UUID: URL] = [:]
    @ObservationIgnored private var locked: Set<UUID> = []
    /// Connections whose file has a newer `schema_version` than this build writes: shown, never rewritten.
    @ObservationIgnored private var readOnly: Set<UUID> = []
    /// Saved secrets not put into their connection because it no longer goes where they were saved for
    /// (`SecretStore.restore`). Kept, and written back as they are, until a new value replaces them.
    @ObservationIgnored private var withheld: [UUID: [String: SecretStore.Withheld]] = [:]

    var folder: URL { settings.dataFolder.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Paths.defaultDataFolder }

    init() {
        let loaded = AppSettings.load()
        settings = loaded.settings
        SecretStore.separate = settings.separateSecrets
        var startup: [String] = []
        switch loaded.state {
        case .missing: break
        case .loaded(let invalid):
            if !invalid.isEmpty {
                startup.append(String(format: L("settings.json: %@ had a value of the wrong type; the default is used instead."), invalid.joined(separator: ", ")))
            }
        case .corrupt(let backup, let reason):
            if let backup {
                startup.append(String(format: L("settings.json could not be read (%@). It was left as it is and copied to %@; the defaults are in use until a setting is changed."),
                                      reason, backup.lastPathComponent))
            } else {
                startup.append(String(format: L("settings.json could not be read (%@). It was left as it is; the defaults are in use until a setting is changed."), reason))
            }
        }
        do {
            let key = try SecretKey.load()
            try SecretStore.use(key: key)
            secretKey = key
        } catch {
            SecretStore.forget()
            secretKeyProblem = (error as? SecretKey.Unavailable ?? SecretKey.Unavailable(reason: error.localizedDescription)).errorDescription
        }
        load()
        errors = startup + errors
    }

    static func order(_ a: ConnectionConfig, _ b: ConnectionConfig) -> Bool {
        a.group == b.group ? a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                           : a.group.localizedCaseInsensitiveCompare(b.group) == .orderedAscending
    }

    /// The store keeps the order of loading; a new or moved connection goes to its place by group and name.
    func sortConnections() { connections.sort(by: Self.order) }

    /// A connection file's text as a connection. A file of more than 1,000 lines or 1 MB is not read: one is a few
    /// dozen lines, and the YAML reader takes time that grows with the square of a mapping's keys (a file of 20,000
    /// options, in a data folder shared with others, would hold the launch for minutes).
    nonisolated static func decodeFile(_ text: String) throws -> ConnectionFile {
        let utf8 = text.utf8
        guard utf8.count <= 1_000_000, utf8.lazy.filter({ $0 == 10 }).count <= 1_000 else {
            throw DBError(L("It is too long for a connection file (over 1,000 lines or 1 MB), so it was not read."))
        }
        return try YAMLDecoder().decode(ConnectionFile.self, from: text)
    }

    func load() {
        let fm = FileManager.default
        var list: [ConnectionConfig] = [], errs: [String] = secretKeyProblem.map { [$0] } ?? []
        var lockedCount = 0
        files = [:]; locked = []; readOnly = []; withheld = [:]
        // Secrets saved before they were bound to their server are taken as bound to it only the first time this
        // version loads this folder on this Mac; after that, an unbound one is held back (it came from elsewhere).
        let adopt = !SecretBindingLedger.adopted(folder)
        var toBind: Set<UUID> = []
        // Only the default folder is made when missing: a folder the person chose and that is not there (an unmounted
        // disk, a moved repository) is reported, not created empty.
        if settings.dataFolder == nil, !ReadOnlyRun.blocksWrite("data folder") { try? fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let found: [URL]
        do {
            found = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            folderAvailable = true
        } catch {
            found = []
            folderAvailable = false
            errs.append(String(format: L("The data folder %@ could not be read (%@). Nothing is saved to it until it can be; Settings › General can choose another."),
                               folder.path, error.localizedDescription))
        }
        for f in found.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let ext = f.pathExtension.lowercased(), name = f.lastPathComponent
            guard ext == "yaml" || ext == "yml" else { continue }
            let text: String
            do {
                let data = try Data(contentsOf: f)
                guard let t = String(data: data, encoding: .utf8) else {
                    errs.append(String(format: L("%@ is not UTF-8 text and was not read."), name)); continue
                }
                text = t
            } catch {
                errs.append("\(name): \(error.localizedDescription)"); continue
            }
            // Files of any other kind are left alone.
            guard text.contains(ConnectionFile.typePrefix) else { continue }
            do {
                let file = try Self.decodeFile(text)
                guard ConnectionFile.isConnectionType(file.type), let raw = file.config else { continue }
                if let first = files[raw.id] {
                    errs.append(String(format: L("%@ has the same id as %@ and was not loaded."), name, first.lastPathComponent)); continue
                }
                let r = SecretStore.restore(raw, dataFolder: folder, adoptUnbound: adopt, inlineBound: file.secretsBound)
                if r.locked > 0 { locked.insert(raw.id); lockedCount += r.locked }
                if !r.withheld.isEmpty { withheld[raw.id] = r.withheld }
                if r.adopted && r.locked == 0 { toBind.insert(raw.id) }
                files[raw.id] = f
                list.append(r.config)
                if ConnectionFile.isNewer(file.schema_version) {
                    readOnly.insert(raw.id)
                    errs.append(String(format: L("%@ was written by a newer version of Niu (schema %@): it is shown but never rewritten."),
                                       name, file.schema_version ?? "?"))
                    continue
                }
                // A file written in the other mode (or with a password in the clear) is brought to this one, unless
                // the key did not open all of it: then it is left exactly as it is.
                if r.locked == 0, Self.needsMigration(file: raw, loaded: r.config), let e = write(r.config) { errs.append(e) }
            } catch {
                errs.append("\(name): \(error.localizedDescription)")
            }
        }
        // The bindings taken now are written down (the `.secrets` files only; a connection file is never touched for it).
        for c in list where toBind.contains(c.id) { if let e = write(c) { errs.append(e) } }
        if adopt, folderAvailable, SecretStore.keys != nil { SecretBindingLedger.markAdopted(folder) }
        connections = list.sorted(by: Self.order)
        lockedSecrets = lockedCount
        errors = errs
    }

    /// Why the saved passwords of a connection were held back, when they were (for the password sheet).
    func withheldReason(_ id: UUID) -> String? { SecretStore.withheldMessage(withheld[id] ?? [:]) }

    /// Whether a file just read is not in the form the current mode writes: team mode wants no secret in the file;
    /// personal mode wants every secret in it, sealed.
    private static func needsMigration(file raw: ConnectionConfig, loaded c: ConnectionConfig) -> Bool {
        let inFile = Secrets.extract(raw)
        if SecretStore.separate { return !inFile.isEmpty }
        if inFile.values.contains(where: { !SecretStore.isSealed($0) }) { return true }
        return Secrets.extract(c).keys.contains { inFile[$0] == nil }
    }

    nonisolated static func slug(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        var out = "", lastDash = false
        for ch in folded.unicodeScalars {
            if ("a"..."z").contains(ch) || ("0"..."9").contains(ch) { out.unicodeScalars.append(ch); lastDash = false }
            else if !lastDash && !out.isEmpty { out.append("-"); lastDash = true }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "connection" : String(out.prefix(60))
    }

    /// Why `c` cannot be saved at all right now, if it cannot.
    private func writeBlocked(_ c: ConnectionConfig) -> String? {
        if !folderAvailable { return String(format: L("%@ was not saved: the data folder cannot be read."), c.name) }
        if readOnly.contains(c.id) { return String(format: L("%@ was not saved: its file was written by a newer version of Niu."), c.name) }
        return nil
    }

    /// Writes the secrets file and the connection file, each only when it changed. Returns what went wrong.
    /// A read-only connection (newer file) gets only its secrets file written; its own file is never touched.
    @discardableResult
    private func write(_ c: ConnectionConfig) -> String? {
        if ReadOnlyRun.blocksWrite("connection file") { return nil }
        if !folderAvailable { return writeBlocked(c) }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // Each value bound to where the connection sends it now; values held back stay as they were saved.
            try SecretStore.write(SecretStore.entry(for: c, withheld: withheld[c.id] ?? [:]),
                                  id: c.id.uuidString, dataFolder: folder, keepUnreadable: locked.contains(c.id))
            let given = Secrets.extract(c)
            if let w = withheld[c.id] {
                let left = w.filter { given[$0.key] == nil }
                withheld[c.id] = left.isEmpty ? nil : left
            }
            if readOnly.contains(c.id) { return nil }
            var url = files[c.id]
            if url == nil {
                let base = ConnectionStore.slug(c.name.isEmpty ? c.kind.title : c.name)
                var candidate = folder.appendingPathComponent(base + ".yaml"), n = 2
                while fm.fileExists(atPath: candidate.path) { candidate = folder.appendingPathComponent("\(base)-\(n).yaml"); n += 1 }
                url = candidate
            }
            let prepared = try SecretStore.prepared(c)
            let text = ConnectionFile.yaml(prepared, secretsBound: try SecretStore.inlineBindings(prepared, opened: c))
            if (try? String(contentsOf: url!, encoding: .utf8)) != text { try text.write(to: url!, atomically: true, encoding: .utf8) }
            files[c.id] = url
            return nil
        } catch {
            return "\(c.name): \(error.localizedDescription)"
        }
    }

    /// Saves `c`. Refused (and reported) while the data folder cannot be read or when its file is read-only.
    /// Returns whether it was saved.
    @discardableResult
    func upsert(_ c: ConnectionConfig) -> Bool {
        if let blocked = writeBlocked(c) { errors.append(blocked); return false }
        if let i = connections.firstIndex(where: { $0.id == c.id }) { connections[i] = c } else { connections.append(c) }
        if let e = write(c) { errors.append(e); return false }
        return true
    }

    /// The file goes to the Trash (it can be put back); its passwords are deleted.
    func remove(_ c: ConnectionConfig) {
        if ReadOnlyRun.blocksWrite("connection removal") { return }
        connections.removeAll { $0.id == c.id }
        if let u = files[c.id] { try? FileManager.default.trashItem(at: u, resultingItemURL: nil) }
        files[c.id] = nil
        withheld[c.id] = nil
        SecretStore.delete(id: c.id.uuidString, dataFolder: folder)
    }

    /// Connections are loaded with their secrets already in place.
    func withSecret(_ c: ConnectionConfig) -> ConnectionConfig { connections.first { $0.id == c.id } ?? c }

    func saveSettings() {
        if let e = settings.save() { errors.append(String(format: L("The settings could not be saved: %@"), e.localizedDescription)) }
    }

    func setSeparateSecrets(_ on: Bool) {
        settings.separateSecrets = on; saveSettings()
        SecretStore.separate = on
        for c in connections where !readOnly.contains(c.id) { if let e = write(c) { errors.append(e) } }
    }

    /// Sets the key. What the old key opened is in memory: after switching, every connection that was readable is
    /// written again with its secrets under the new key; what only the new key opens (another Mac's) is read now.
    /// The old key stays in `secrets.key.previous` (0600) until that is done, and is kept if anything failed.
    func setSecretKey(_ key: String) throws {
        if ReadOnlyRun.blocksWrite("secret key") { return }
        let fm = FileManager.default
        let plain = connections, wasLocked = locked, previous = secretKey
        if let previous { try SecretKey.save(previous, to: SecretKey.previousFile) }
        do {
            try SecretKey.save(key)
            try SecretStore.use(key: key)
        } catch {
            // Back to the key that was in use, so nothing is written under a key that is not saved.
            if let previous {
                try? SecretKey.save(previous); try? SecretStore.use(key: previous)
                try? fm.removeItem(at: SecretKey.previousFile)
            }
            throw error
        }
        secretKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        secretKeyProblem = nil
        load()
        var failed: [String] = []
        for old in plain where !wasLocked.contains(old.id) {
            guard let i = connections.firstIndex(where: { $0.id == old.id }) else { continue }
            // The file as it is now, with the secrets the old key opened.
            let c = Secrets.filled(Secrets.stripped(connections[i]), from: Secrets.extract(old))
            connections[i] = c
            // What the new key cannot open is the old copy of these same secrets: replaced, not put aside.
            locked.remove(c.id)
            if let e = write(c) { failed.append(e) }
        }
        load()
        let stillLocked = plain.contains { !wasLocked.contains($0.id) && locked.contains($0.id) }
        errors += failed
        if failed.isEmpty && !stillLocked {
            try? fm.removeItem(at: SecretKey.previousFile)
        } else {
            errors.append(L("Some passwords could not be encrypted again with the new key. The previous key is kept in secrets.key.previous, in the app's folder."))
        }
    }

    func setDataFolder(_ url: URL?) {
        settings.dataFolder = url?.path; saveSettings()
        load()
    }

    /// Adds or replaces connections that come from another app. One that is already here (same id) keeps the
    /// secrets it has when the incoming one brings none. Counts only what was saved.
    @discardableResult
    func merge(_ incoming: [ConnectionConfig]) -> (added: Int, updated: Int) {
        var added = 0, updated = 0
        for var c in incoming {
            let old = connections.first(where: { $0.id == c.id })
            if let old { c = Secrets.filled(c, from: Secrets.extract(old)) }
            if upsert(c) { if old == nil { added += 1 } else { updated += 1 } }
        }
        return (added, updated)
    }

    /// A small SQLite database with sample tables, so there is something to open on first run.
    private var seeded: Bool { FileManager.default.fileExists(atPath: Paths.support.appendingPathComponent(".demo-seeded").path) }

    func ensureDemo() {
        if ReadOnlyRun.blocksWrite("demo database") { return }
        let path = Paths.support.appendingPathComponent("demo-shop.sqlite").path
        if !FileManager.default.fileExists(atPath: path) {
            let d = SQLiteDriver(path: path)
            _ = FileManager.default.createFile(atPath: path, contents: nil)
            if (try? d.connect()) != nil {
                _ = try? d.execute(DemoData.sql)
                d.close()
            }
        }
        let csvPath = Paths.support.appendingPathComponent("demo-orders.csv").path
        if !FileManager.default.fileExists(atPath: csvPath) {
            try? DemoData.csv.write(toFile: csvPath, atomically: true, encoding: .utf8)
        }
        if !connections.contains(where: { $0.kind == .sqlite && $0.filePath == path }) && !seeded {
            var c = ConnectionConfig()
            c.name = "Demo shop"
            c.kind = .sqlite
            c.tag = .local
            c.filePath = path
            var csv = ConnectionConfig()
            csv.name = "Orders CSV"
            csv.kind = .csv
            csv.tag = .development
            csv.filePath = csvPath
            try? Data().write(to: Paths.support.appendingPathComponent(".demo-seeded"))
            upsert(c); upsert(csv)
        }
    }
}

enum DemoData {
    static let sql = """
    CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT UNIQUE, city TEXT, created_at TEXT DEFAULT CURRENT_TIMESTAMP);
    CREATE TABLE products (id INTEGER PRIMARY KEY, sku TEXT NOT NULL, title TEXT NOT NULL, price REAL NOT NULL, stock INTEGER DEFAULT 0);
    CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), status TEXT, total REAL, ordered_at TEXT);
    CREATE INDEX orders_customer ON orders(customer_id);
    CREATE VIEW order_summary AS SELECT c.name, COUNT(o.id) AS orders, ROUND(SUM(o.total), 2) AS spent FROM customers c LEFT JOIN orders o ON o.customer_id = c.id GROUP BY c.id;
    INSERT INTO customers (id, name, email, city, created_at) VALUES
     (1,'Anna Puig','anna@example.com','Barcelona','2026-01-04 10:12:00'),
     (2,'Marc Soler','marc@example.com','Girona','2026-01-09 16:40:00'),
     (3,'Laia Vidal','laia@example.com','Lleida','2026-02-11 09:05:00'),
     (4,'Pau Ferrer',NULL,'Tarragona','2026-02-20 18:30:00'),
     (5,'Júlia Roca','julia@example.com','Vic','2026-03-02 12:00:00'),
     (6,'Oriol Mas','oriol@example.com','Reus','2026-03-15 08:45:00'),
     (7,'Clara Font','clara@example.com','Manresa','2026-04-01 19:20:00'),
     (8,'Jordi Camps','jordi@example.com','Sabadell','2026-04-18 11:11:00');
    INSERT INTO products (id, sku, title, price, stock) VALUES
     (1,'TSH-001','Organic cotton tee',24.9,120),(2,'SWT-002','Knit sweater',59.0,35),
     (3,'JKT-003','Rain jacket',89.5,12),(4,'HAT-004','Wool beanie',19.0,0),
     (5,'SCK-005','Striped socks',9.9,300),(6,'BAG-006','Canvas tote',29.0,64);
    INSERT INTO orders (id, customer_id, status, total, ordered_at) VALUES
     (1001,1,'paid',84.8,'2026-05-02 10:00:00'),(1002,2,'shipped',59.0,'2026-05-03 12:30:00'),
     (1003,3,'pending',19.0,'2026-05-04 09:15:00'),(1004,1,'paid',29.0,'2026-05-06 17:45:00'),
     (1005,5,'cancelled',89.5,'2026-05-07 08:00:00'),(1006,6,'shipped',134.4,'2026-05-09 14:20:00'),
     (1007,7,'paid',9.9,'2026-05-10 11:05:00'),(1008,8,'pending',48.9,'2026-05-12 16:00:00'),
     (1009,4,'paid',59.0,'2026-05-13 13:30:00'),(1010,2,'refunded',24.9,'2026-05-15 10:10:00');
    """

    static let csv = """
    order_id,customer,country,amount,status,ordered_at
    5001,Anna Puig,ES,84.80,paid,2026-05-02
    5002,Marc Soler,ES,59.00,shipped,2026-05-03
    5003,Emma Dubois,FR,19.00,pending,2026-05-04
    5004,Luca Rossi,IT,29.00,paid,2026-05-06
    5005,Sara Lind,SE,89.50,cancelled,2026-05-07
    5006,Tom Baker,UK,134.40,shipped,2026-05-09

    """
}

/// The data folders whose secrets saved before bindings existed were bound, once, to where their connections went
/// then (`SecretStore.restore`). A file of this Mac's own (the app's folder), never in the data folder: a shared folder
/// cannot say it was already done.
enum SecretBindingLedger {
    static var file: URL { Paths.support.appendingPathComponent("secret-bindings.json") }

    private static func folders() -> Set<String> {
        guard let data = try? Data(contentsOf: file), let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(list)
    }

    static func key(_ folder: URL) -> String { folder.standardizedFileURL.resolvingSymlinksInPath().path }

    static func adopted(_ folder: URL) -> Bool { folders().contains(key(folder)) }

    static func markAdopted(_ folder: URL) {
        if ReadOnlyRun.blocksWrite("secret bindings") { return }
        var all = folders()
        guard all.insert(key(folder)).inserted else { return }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .prettyPrinted]
        if let data = try? enc.encode(all.sorted()) { try? PrivateFile.write(data, to: file) }
    }
}
