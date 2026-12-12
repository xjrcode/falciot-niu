import Foundation

/// The engines' own backup tools (pg_dump, mysqldump, mongodump… and their restore twins), used when they are on this
/// Mac. Niu never installs them. Passwords never go in an argument list:
///
/// - PostgreSQL: `PGPASSWORD` in the tool's environment (and `-w`, so it never asks).
/// - MySQL / MariaDB: a temporary option file (0600, removed afterwards) given as `--defaults-extra-file`, which the
///   tools take only as their first argument.
/// - MongoDB: a temporary YAML file (0600, removed afterwards) given as `--config`, with `password:` (host and port
///   connections) or `uri:` (connection strings, which carry the password).
///
/// Through an SSH tunnel the tool is pointed at the tunnel's local port. Tool output is shown with the password taken
/// out (mongodump repeats a connection string in its errors).
enum DumpTools {
    enum Tool: String, CaseIterable, Sendable {
        case pgDump = "pg_dump", pgRestore = "pg_restore", psql
        case mysqldump, mysql
        case mariadbDump = "mariadb-dump", mariadb
        case mongodump, mongorestore
    }

    /// Searched in this order after the folder the person set in the sheet and PATH.
    static let standardFolders = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/opt/libpq/bin", "/opt/homebrew/opt/mysql-client/bin",
                                  "/Applications/Postgres.app/Contents/Versions/latest/bin"]

    /// Which tools back up and restore each kind. MariaDB falls back to the mysql-named tools (they are the same
    /// programs in older MariaDB releases).
    static func backupTools(_ kind: DBKind) -> [Tool] {
        switch kind {
        case .postgres: return [.pgDump]
        case .mysql: return [.mysqldump]
        case .mariadb: return [.mariadbDump, .mysqldump]
        case .mongo: return [.mongodump]
        default: return []
        }
    }

    static func restoreTools(_ kind: DBKind, file: BackupFileKind) -> [Tool] {
        switch (kind, file) {
        case (.postgres, .pgCustom): return [.pgRestore]
        // Not Niu's own SQL files: psql or mysql would run their DROP section, which the built-in engine runs only
        // when asked.
        case (.postgres, .foreignSQL): return [.psql]
        case (.mysql, .foreignSQL): return [.mysql]
        case (.mariadb, .foreignSQL): return [.mariadb, .mysql]
        case (.mongo, .mongoArchive): return [.mongorestore]
        default: return []
        }
    }

    static func searchFolders(userFolder: String?, path: String? = ProcessInfo.processInfo.environment["PATH"]) -> [String] {
        var out: [String] = []
        if let u = userFolder?.trimmingCharacters(in: .whitespaces), !u.isEmpty { out.append((u as NSString).expandingTildeInPath) }
        for p in (path ?? "").split(separator: ":").map(String.init) where !p.isEmpty { out.append(p) }
        out += standardFolders
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    /// The first executable named `tool` in the folders. A user folder may also name the executable itself.
    static func find(_ tool: Tool, userFolder: String?, path: String? = ProcessInfo.processInfo.environment["PATH"]) -> String? {
        let fm = FileManager.default
        if let u = userFolder?.trimmingCharacters(in: .whitespaces), !u.isEmpty {
            let full = (u as NSString).expandingTildeInPath
            if (full as NSString).lastPathComponent == tool.rawValue, fm.isExecutableFile(atPath: full) { return full }
        }
        for folder in searchFolders(userFolder: userFolder, path: path) {
            let p = (folder as NSString).appendingPathComponent(tool.rawValue)
            var dir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &dir), !dir.boolValue, fm.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Checks an executable the person pointed at for `tool`: it exists, is a file, can be run, and its `--version`
    /// names that tool with a version Niu can read. The error is a plain sentence.
    static func validate(_ tool: Tool, path typed: String) -> (found: Found?, error: String?) {
        let path = (typed.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        let fm = FileManager.default
        var dir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &dir) else { return (nil, String(format: L("There is no file at %@."), path)) }
        if dir.boolValue { return (nil, String(format: L("%@ is a folder, not the %@ program."), path, tool.rawValue)) }
        guard fm.isExecutableFile(atPath: path) else { return (nil, String(format: L("%@ can't be run: it is not marked executable."), path)) }
        let f = probe(tool, path: path)
        let first = f.version.split(separator: " ").first.map(String.init) ?? ""
        if f.version.isEmpty { return (nil, String(format: L("%@ did not answer --version: it does not look like %@."), path, tool.rawValue)) }
        // The tools print their own name first ("pg_dump (PostgreSQL) 18.1", "mysqldump  Ver 8.4", "mongodump version: …").
        guard first == tool.rawValue, f.major != nil else {
            return (nil, String(format: L("%@ says “%@”: it is not %@."), path, String(f.version.prefix(80)), tool.rawValue))
        }
        return (f, nil)
    }

    /// Which program runs as `tool`: the path the person set for it (it wins, and a wrong one is an error, not a reason
    /// to look elsewhere), else the folder set in the sheet, PATH and the usual places.
    struct Resolution: Sendable, Equatable {
        var found: Found?
        var error: String?
        var explicit = false
    }

    static func resolve(_ tool: Tool, explicit: String?, userFolder: String?, path: String? = ProcessInfo.processInfo.environment["PATH"]) -> Resolution {
        if let e = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty {
            let v = validate(tool, path: e)
            return Resolution(found: v.found, error: v.error, explicit: true)
        }
        guard let p = find(tool, userFolder: userFolder, path: path) else { return Resolution() }
        return Resolution(found: probe(tool, path: p))
    }

    struct Found: Sendable, Equatable {
        var tool: Tool
        var path: String
        var version: String
        /// Major version (PostgreSQL 18, MySQL 8, MariaDB 11; mongodump's own 100).
        var major: Int?
        var mariaDB: Bool
    }

    /// Runs `<tool> --version` (5 s at most) and reads the version.
    static func probe(_ tool: Tool, path: String) -> Found {
        let text = runQuick(path, ["--version"]) ?? ""
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return Found(tool: tool, path: path, version: first.trimmingCharacters(in: .whitespaces), major: majorVersion(tool, first),
                     mariaDB: first.contains("MariaDB"))
    }

    /// "pg_dump (PostgreSQL) 18.7 (…)" → 18; "mysqldump  Ver 8.4.13 for Linux" → 8; "mariadb-dump from 11.8.10-MariaDB,
    /// client 10.20" → 11; "mysqldump  Ver 10.19 Distrib 10.11.6-MariaDB" → 10; "mongodump version: 100.17.0" → 100.
    static func majorVersion(_ tool: Tool, _ line: String) -> Int? {
        func firstNumber(after marker: String) -> Int? {
            guard let r = line.range(of: marker) else { return nil }
            let rest = line[r.upperBound...].drop { !$0.isNumber }
            return Int(rest.prefix { $0.isNumber })
        }
        if line.contains("MariaDB") {
            if let n = firstNumber(after: "Distrib ") { return n }
            if let n = firstNumber(after: "from ") { return n }
        }
        switch tool {
        case .pgDump, .pgRestore, .psql: return firstNumber(after: ")")
        case .mysqldump, .mysql, .mariadbDump, .mariadb: return firstNumber(after: "Ver ")
        case .mongodump, .mongorestore: return firstNumber(after: "version")
        }
    }

    /// Why the tool may not work against this server, or nil. pg_dump refuses a server newer than itself.
    static func versionWarning(_ f: Found, kind: DBKind, serverMajor: Int?, serverIsMariaDB: Bool) -> String? {
        switch kind {
        case .postgres:
            if let t = f.major, let s = serverMajor, t < s {
                return String(format: L("%@ %d is older than the server (PostgreSQL %d): it refuses to work with a newer server. Install version %d or later, or use the built-in engine."),
                              f.tool.rawValue, t, s, s)
            }
        case .mysql, .mariadb:
            if serverIsMariaDB != f.mariaDB {
                return String(format: L("%@ comes from %@ and the server is %@: they may not understand each other."), f.tool.rawValue,
                              f.mariaDB ? "MariaDB" : "MySQL", serverIsMariaDB ? "MariaDB" : "MySQL")
            }
            if let t = f.major, let s = serverMajor, t < s {
                return String(format: L("%@ %d is older than the server (%d)."), f.tool.rawValue, t, s)
            }
        default: break
        }
        return nil
    }

    // MARK: command lines

    /// Where the tool connects (the tunnel's local port when there is one) and as whom.
    struct Target: Sendable {
        var kind: DBKind
        var host: String
        var port: Int
        var user: String
        var password: String
        var database: String
        var tls: Bool
        /// "Don't check the certificate (insecure)": with TLS, the tool accepts any certificate. Otherwise it checks the
        /// chain against the system's roots and, where it can, the name against `tlsHost`.
        var tlsInsecure = false
        /// The host the person typed (the name the certificate must be for); `host` is 127.0.0.1 through a tunnel.
        var tlsHost = ""
        /// Through an SSH tunnel: `host` is 127.0.0.1 and the port the tunnel's.
        var tunnelled = false
        /// MongoDB: the CA file chosen for the connection.
        var caFile = ""
        /// MongoDB: the connection string (carries the password) when the connection is given that way.
        var mongoURI: String = ""
        var authSource: String = ""
    }

    /// A command ready to start: arguments without secrets, extra environment, files written for it (0600) and
    /// deleted afterwards, and the secrets to take out of its output.
    struct Invocation: Sendable {
        var executable: String
        var arguments: [String]
        var environment: [String: String] = [:]
        var tempFiles: [URL] = []
        var secrets: [String] = []
        /// Feed the backup file on standard input (restores); otherwise standard output is the backup.
        var readsStdin = false
        /// What standard input gets instead of the file as it is (psql run restricted).
        var inputFilter: LineFilter?
    }

    /// Whether this psql has `\restrict` (17.6, 16.10, 15.14, 14.19, 13.22 and later): it then refuses every
    /// backslash command of the file itself.
    static func psqlRestricts(_ f: Found) -> Bool {
        guard f.tool == .psql, let major = f.major else { return false }
        if major >= 18 { return true }
        let needed: [Int: Int] = [17: 6, 16: 10, 15: 14, 14: 19, 13: 22]
        guard let minNeeded = needed[major] else { return false }
        // "psql (PostgreSQL) 17.6 (Homebrew)": the number after the major's point.
        guard let r = f.version.range(of: "\(major).") else { return false }
        let minor = Int(f.version[r.upperBound...].prefix { $0.isNumber }) ?? 0
        return minor >= minNeeded
    }

    /// The file's own `\restrict` lines out and one of Niu's own in front (on the first line, so psql's line numbers
    /// stay the file's): psql then refuses every backslash command after it.
    static func restrictedInput(dropping lines: [Int], key: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")) -> LineFilter {
        LineFilter(drop: Set(lines), prefix: "\\restrict niu\(key) \\\\ ")
    }

    /// A 0600 file in a 0700 folder of its own, for an option or config file that holds a password.
    static func secretFile(_ text: String, name: String, in base: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let dir = base.appendingPathComponent("niu-tool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url = dir.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw DBError(L("Can't write a temporary file for the tool."))
        }
        return url
    }

    /// Removes the files of an invocation and their folders.
    static func cleanUp(_ inv: Invocation) {
        for f in inv.tempFiles {
            try? FileManager.default.removeItem(at: f)
            try? FileManager.default.removeItem(at: f.deletingLastPathComponent())
        }
    }

    static func optionFileText(password: String) -> String {
        // Option files read values in quotes with backslash escapes.
        let v = password.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "[client]\npassword=\"\(v)\"\n"
    }

    static func mongoConfigText(password: String?, uri: String?) -> String {
        func yaml(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
        var t = ""
        if let p = password, !p.isEmpty { t += "password: \(yaml(p))\n" }
        if let u = uri, !u.isEmpty { t += "uri: \(yaml(u))\n" }
        return t
    }

    static func secrets(_ t: Target) -> [String] {
        var s: [String] = []
        for v in [t.password, t.mongoURI] where !v.isEmpty {
            s.append(v)
            if let enc = v.addingPercentEncoding(withAllowedCharacters: .alphanumerics), enc != v { s.append(enc) }
        }
        if !t.mongoURI.isEmpty, let c = URLComponents(string: t.mongoURI), let p = c.password, !p.isEmpty {
            s.append(p)
            if let pe = c.percentEncodedPassword, pe != p { s.append(pe) }
        }
        return s
    }

    /// The backup command. Output goes to standard output (the app writes the file).
    static func backup(_ found: Found, _ t: Target, tempBase: URL = FileManager.default.temporaryDirectory) throws -> Invocation {
        var inv = Invocation(executable: found.path, arguments: [])
        inv.secrets = secrets(t)
        switch found.tool {
        case .pgDump:
            inv.arguments = ["--format=custom", "--verbose", "--no-password", "--host=\(pgHost(t))", "--port=\(t.port)",
                             "--username=\(t.user)", "--dbname=\(t.database)"]
            pgEnvironment(&inv, t, found)
        case .mysqldump, .mariadbDump:
            let file = try secretFile(optionFileText(password: t.password), name: "client.cnf", in: tempBase)
            inv.tempFiles.append(file)
            inv.arguments = ["--defaults-extra-file=\(file.path)", "--host=\(t.host)", "--port=\(t.port)", "--protocol=TCP",
                             "--user=\(t.user)", "--single-transaction", "--routines", "--triggers", "--events", "--hex-blob",
                             "--default-character-set=utf8mb4", "--verbose"]
            if !found.mariaDB && found.tool == .mysqldump && t.kind == .mysql { inv.arguments.append("--set-gtid-purged=OFF") }
            inv.arguments += tlsArguments(found, t)
            inv.arguments += ["--", t.database]
        case .mongodump:
            try mongoArguments(&inv, t, tempBase: tempBase)
            inv.arguments += ["--db=\(t.database)", "--archive"]
        default:
            throw DBError(L("This tool doesn't make backups."))
        }
        return inv
    }

    /// The restore command; the file comes on standard input.
    static func restore(_ found: Found, _ t: Target, dropExisting: Bool, sourceDatabase: String?,
                        tempBase: URL = FileManager.default.temporaryDirectory) throws -> Invocation {
        var inv = Invocation(executable: found.path, arguments: [], readsStdin: true)
        inv.secrets = secrets(t)
        switch found.tool {
        case .pgRestore:
            inv.arguments = ["--verbose", "--no-password", "--single-transaction", "--exit-on-error", "--host=\(pgHost(t))", "--port=\(t.port)",
                             "--username=\(t.user)", "--dbname=\(t.database)"]
            if dropExisting { inv.arguments += ["--clean", "--if-exists"] }
            pgEnvironment(&inv, t, found)
        case .psql:
            inv.arguments = ["--no-password", "--no-psqlrc", "--set=ON_ERROR_STOP=1", "--single-transaction", "--quiet",
                             "--host=\(pgHost(t))", "--port=\(t.port)", "--username=\(t.user)", "--dbname=\(t.database)", "--file=-"]
            pgEnvironment(&inv, t, found)
        case .mysql, .mariadb:
            let file = try secretFile(optionFileText(password: t.password), name: "client.cnf", in: tempBase)
            inv.tempFiles.append(file)
            // --binary-mode: with the file on standard input, the client also refuses its own commands (system, \\!,
            // source, tee, pager, connect…; delimiter and charset stay), checked with mysql 8.4 and mariadb 11.8.
            // --local-infile=0: LOAD DATA LOCAL in the file can't send files of this Mac to the server.
            inv.arguments = ["--defaults-extra-file=\(file.path)", "--host=\(t.host)", "--port=\(t.port)", "--protocol=TCP",
                             "--user=\(t.user)", "--default-character-set=utf8mb4", "--binary-mode", "--local-infile=0"]
            inv.arguments += tlsArguments(found, t)
            inv.arguments += ["--", t.database]
        case .mongorestore:
            try mongoArguments(&inv, t, tempBase: tempBase)
            inv.arguments.append("--archive")
            if let src = sourceDatabase, !src.isEmpty, src != t.database {
                inv.arguments += ["--nsFrom=\(src).*", "--nsTo=\(t.database).*"]
            } else {
                inv.arguments.append("--nsInclude=\(t.database).*")
            }
            if dropExisting { inv.arguments.append("--drop") }
        default:
            throw DBError(L("This tool doesn't restore backups."))
        }
        return inv
    }

    /// The host libpq is given: through a tunnel with the certificate checked, the real name (the check is made
    /// against it) while `PGHOSTADDR` makes it connect to the tunnel.
    static func pgHost(_ t: Target) -> String {
        t.tls && !t.tlsInsecure && t.tunnelled && !t.tlsHost.isEmpty ? t.tlsHost : t.host
    }

    /// The system's CA bundle for the tools built on OpenSSL (macOS keeps one in PEM form).
    static let systemCABundle = "/etc/ssl/cert.pem"

    static func pgEnvironment(_ inv: inout Invocation, _ t: Target, _ found: Found) {
        if !t.password.isEmpty { inv.environment["PGPASSWORD"] = t.password }
        // Like the app's own driver: TLS when the connection asks for it, the certificate checked unless the connection
        // says not to. verify-full checks the chain and the name; `system` (libpq 16 and later) takes the system's
        // roots, older libpq its ~/.postgresql/root.crt.
        if t.tls && !t.tlsInsecure {
            inv.environment["PGSSLMODE"] = "verify-full"
            if (found.major ?? 16) >= 16 { inv.environment["PGSSLROOTCERT"] = "system" }
            if pgHost(t) != t.host { inv.environment["PGHOSTADDR"] = t.host }
        } else {
            inv.environment["PGSSLMODE"] = t.tls ? "require" : "prefer"
        }
        inv.environment["PGAPPNAME"] = "Niu"
        inv.environment["PGCONNECT_TIMEOUT"] = "15"
    }

    /// MySQL's and MariaDB's TLS options. The certificate is checked against the system's CA bundle; through a tunnel
    /// (the tool connects to 127.0.0.1) mysql checks only the chain (VERIFY_CA), mariadb has no such mode and
    /// checks the name, so a tunnelled MariaDB tool needs the option or the built-in engine.
    static func tlsArguments(_ found: Found, _ t: Target, caBundle: String? = FileManager.default.fileExists(atPath: systemCABundle) ? systemCABundle : nil) -> [String] {
        let maria = found.mariaDB || found.tool == .mariadb || found.tool == .mariadbDump
        let ca = caBundle.map { ["--ssl-ca=\($0)"] } ?? []
        if maria {
            guard t.tls else { return ["--skip-ssl"] }
            return t.tlsInsecure ? ["--ssl", "--skip-ssl-verify-server-cert"] : ["--ssl", "--ssl-verify-server-cert"] + ca
        }
        guard t.tls else { return ["--ssl-mode=PREFERRED"] }
        if t.tlsInsecure { return ["--ssl-mode=REQUIRED"] }
        return ["--ssl-mode=\(t.tunnelled ? "VERIFY_CA" : "VERIFY_IDENTITY")"] + ca
    }

    private static func mongoArguments(_ inv: inout Invocation, _ t: Target, tempBase: URL) throws {
        if !t.mongoURI.isEmpty {
            let file = try secretFile(mongoConfigText(password: nil, uri: t.mongoURI), name: "mongo.yaml", in: tempBase)
            inv.tempFiles.append(file)
            inv.arguments = ["--config=\(file.path)"]
            return
        }
        inv.arguments = ["--host=\(t.host)", "--port=\(t.port)"]
        if !t.user.isEmpty {
            inv.arguments += ["--username=\(t.user)", "--authenticationDatabase=\(t.authSource.isEmpty ? "admin" : t.authSource)"]
            let file = try secretFile(mongoConfigText(password: t.password, uri: nil), name: "mongo.yaml", in: tempBase)
            inv.tempFiles.append(file)
            inv.arguments.append("--config=\(file.path)")
        }
        // The certificate checked unless the connection says not to: against the CA file chosen for the connection,
        // or the system's roots. mongodump has no switch for the name alone: through a tunnel it checks 127.0.0.1.
        if t.tls {
            inv.arguments.append("--ssl")
            if t.tlsInsecure { inv.arguments.append("--tlsInsecure") }
            else if !t.caFile.isEmpty { inv.arguments.append("--sslCAFile=\((t.caFile as NSString).expandingTildeInPath)") }
        }
    }

    /// Takes the secrets out of a line of tool output.
    static func scrub(_ text: String, _ secrets: [String]) -> String { SecretMask.scrub(text, secrets: secrets) }

    /// Runs a short command and returns its output (stdout and stderr), or nil if it didn't finish in time.
    static func runQuick(_ path: String, _ args: [String], timeout: TimeInterval = 5) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = LockedValue(Data())
        let reader = pipe.fileHandleForReading
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            while true {
                let d = reader.availableData
                if d.isEmpty { break }
                data.update { $0.append(d) }
            }
            done.signal()
        }
        let end = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < end { usleep(20_000) }
        if p.isRunning { p.terminate(); return nil }
        _ = done.wait(timeout: .now() + 1)
        return String(decoding: data.get(), as: UTF8.self)
    }
}
