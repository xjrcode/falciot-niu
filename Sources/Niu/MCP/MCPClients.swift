import Foundation
import Darwin
import CryptoKit

// Settings › MCP › Client setup: adds this app's MCP server to a coding agent installed on this Mac, removes it, and
// tells whether it is there and current. Each client goes through its own command-line tool where that tool can do
// the job (Claude Code: `claude mcp …`); a configuration file is edited only where the vendor documents the file as the
// way to set it up and its tool cannot (Codex: `http_headers` in `~/.codex/config.toml`). Nothing is run unless the
// person clicks: when the page appears a client is only looked for as a file in the usual folders, and its state is
// read only where that is a file (Codex's `config.toml`); Claude Code's state, the login shell's `command -v` and
// every change wait for a button (`MCPClientSetup.look` against `check` / `perform`). Everything outside the
// app — the home folder, where executables are looked for, how a process is run — comes in through
// `MCPClientEnvironment`, so the self-test runs it all against a temporary home and fake executables.
// Client names appear in this file because it is the integration with them.

// MARK: - What is registered

/// This app's server as a client must reach it.
struct MCPClientTarget: Sendable, Equatable {
    /// The entry's name in the client (`niu`).
    let name: String
    let url: String
    let token: String
    var authorization: String { "Bearer " + token }

    /// What tells one address and token from another without holding the token (SHA-256 of both).
    var fingerprint: String {
        SHA256.hash(data: Data((url + "\n" + token).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Tool output with the token taken out, for anything shown or kept.
    func scrub(_ s: String) -> String { token.isEmpty ? s : s.replacingOccurrences(of: token, with: "••••••") }
}

enum MCPClientState: Sendable, Equatable {
    /// Not looked at yet.
    case unknown
    /// No executable of the client was found.
    case notInstalled
    /// Installed; whether it has the entry only its tool can say, and it is run only on a click.
    case unchecked
    case notAdded
    /// There, with this address and token.
    case added
    /// There, with another address or token (the port changed, a new token was made) or switched off.
    case stale
    /// The check itself failed: the tool's own message, token taken out.
    case failed(String)
}

struct MCPClientError: Error, LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - What this app wrote

/// The fingerprint of what this app last wrote into a client, by client id. A client that does not show the token
/// it holds (Claude Code prints the header's value hidden) cannot be compared with the current one: what this app
/// wrote can. Kept in the user's defaults, not in the profile: the client's configuration is the user's, too.
struct MCPClientReceipts: Sendable {
    var load: @Sendable (String) -> String?
    var save: @Sendable (String, String?) -> Void

    static let live = MCPClientReceipts(
        load: { UserDefaults.standard.string(forKey: "mcpClientReceipt." + $0) },
        save: { id, value in
            if let value { UserDefaults.standard.set(value, forKey: "mcpClientReceipt." + id) }
            else { UserDefaults.standard.removeObject(forKey: "mcpClientReceipt." + id) }
        })

    /// Kept in memory only (the self-test).
    static func memory() -> MCPClientReceipts {
        final class Box: @unchecked Sendable {
            let lock = NSLock(); var values: [String: String] = [:]
        }
        let box = Box()
        return MCPClientReceipts(load: { id in box.lock.withLock { box.values[id] } },
                                 save: { id, value in box.lock.withLock { box.values[id] = value } })
    }
}

// MARK: - Running tools

struct MCPProcessResult: Sendable {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
}

/// How a tool is run. The self-test's runner is the real one, pointed at fake executables in a temporary folder.
protocol MCPProcessRunning: Sendable {
    /// Runs `executable` with `arguments` (never through a shell), `input` on its standard input, waits at most
    /// `timeout` seconds. Blocks: call it off the main thread.
    func run(_ executable: URL, _ arguments: [String], input: Data?, environment: [String: String], directory: URL,
             timeout: TimeInterval) throws -> MCPProcessResult
}

/// `Process` with both pipes read as they fill, standard input written from another thread (a tool that does not read
/// it cannot block the app, nor kill it with SIGPIPE), and a time limit after which the tool is stopped.
struct MCPProcessRunner: MCPProcessRunning {
    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ d: Data) { lock.withLock { if data.count < 4_000_000 { data.append(d) } } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }

    func run(_ executable: URL, _ arguments: [String], input: Data?, environment: [String: String], directory: URL,
             timeout: TimeInterval) throws -> MCPProcessResult {
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        p.environment = environment
        p.currentDirectoryURL = directory
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let inPipe: Pipe? = input == nil ? nil : Pipe()
        p.standardInput = inPipe ?? FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in ended.signal() }
        try p.run()
        let outBuffer = Buffer(), errBuffer = Buffer()
        let readers = DispatchGroup()
        for (pipe, buffer) in [(out, outBuffer), (err, errBuffer)] {
            readers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let h = pipe.fileHandleForReading
                while true {
                    let d = h.availableData
                    if d.isEmpty { break }
                    buffer.append(d)
                }
                readers.leave()
            }
        }
        if let inPipe, let input {
            let w = inPipe.fileHandleForWriting
            _ = fcntl(w.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .userInitiated).async {
                try? w.write(contentsOf: input)
                try? w.close()
            }
        }
        var timedOut = false
        if ended.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if ended.wait(timeout: .now() + 2) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = ended.wait(timeout: .now() + 2)
            }
        }
        // A child of the tool may keep the pipes open: what has arrived by then is enough.
        _ = readers.wait(timeout: .now() + 2)
        return MCPProcessResult(status: p.isRunning ? -1 : p.terminationStatus, stdout: outBuffer.text, stderr: errBuffer.text,
                                timedOut: timedOut)
    }
}

/// Everything the integrations read from outside the app.
struct MCPClientEnvironment: Sendable {
    /// The home folder: the clients' configuration lives under it, and the tools are given it as `HOME`.
    var home: URL
    /// Where executables are looked for, in order. A GUI app does not get the shell's `PATH`, so the usual places
    /// are listed (`standardDirectories`).
    var searchDirectories: [URL]
    /// The variables a tool is started with (`HOME` and `PATH` are set on top of them).
    var variables: [String: String]
    /// A login shell asked for `command -v <name>` when nothing is found in `searchDirectories`; nil: not asked.
    var loginShell: URL?
    var runner: any MCPProcessRunning
    var timeout: TimeInterval = 30
    var receipts: MCPClientReceipts = .live

    /// The home's and the system's usual places for command-line tools, then the app's own `PATH`.
    static func standardDirectories(home: URL, path: String?) -> [URL] {
        var dirs = [home.appendingPathComponent(".local/bin"), URL(fileURLWithPath: "/opt/homebrew/bin"),
                    URL(fileURLWithPath: "/usr/local/bin"), home.appendingPathComponent(".npm-global/bin"),
                    home.appendingPathComponent(".bun/bin"), home.appendingPathComponent(".volta/bin"),
                    home.appendingPathComponent("bin")]
        for p in (path ?? "").split(separator: ":") where !p.isEmpty {
            let u = URL(fileURLWithPath: String(p))
            if !dirs.contains(u) { dirs.append(u) }
        }
        return dirs
    }

    /// The real one: this user's home, the usual places, the user's login shell (only an sh-like one).
    static func live() -> MCPClientEnvironment {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let vars = ProcessInfo.processInfo.environment
        var shell: URL?
        if let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell {
            let path = String(cString: sh)
            if ["zsh", "bash", "sh", "ksh", "dash"].contains((path as NSString).lastPathComponent) { shell = URL(fileURLWithPath: path) }
        }
        return MCPClientEnvironment(home: home, searchDirectories: standardDirectories(home: home, path: vars["PATH"]),
                                    variables: vars, loginShell: shell, runner: MCPProcessRunner())
    }

    /// The variables for a tool: `HOME`, and a `PATH` that starts with the tool's own folder (a tool installed with
    /// npm finds its `node` there) and the usual places; no colour codes in its output.
    func toolVariables(for executable: URL) -> [String: String] {
        var v = variables
        v["HOME"] = home.path
        var path = [executable.deletingLastPathComponent().path]
        for d in searchDirectories where !path.contains(d.path) { path.append(d.path) }
        for d in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !path.contains(d) { path.append(d) }
        v["PATH"] = path.joined(separator: ":")
        v["NO_COLOR"] = "1"
        return v
    }

    /// Runs a client's tool from the home folder.
    func run(_ executable: URL, _ arguments: [String], input: Data? = nil) throws -> MCPProcessResult {
        try runner.run(executable, arguments, input: input, environment: toolVariables(for: executable), directory: home,
                       timeout: timeout)
    }

    /// The first executable with one of `names` in the search folders, else — with `askShell`, only after a click —
    /// what the login shell's `command -v` gives (an absolute path to an executable file; aliases and functions are
    /// ignored). Without `askShell` nothing is run: a file-existence check only.
    func locate(_ names: [String], askShell: Bool = true) -> URL? {
        let fm = FileManager.default
        for dir in searchDirectories {
            for n in names {
                let u = dir.appendingPathComponent(n)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: u.path, isDirectory: &isDir), !isDir.boolValue, fm.isExecutableFile(atPath: u.path) { return u }
            }
        }
        guard askShell, let shell = loginShell else { return nil }
        for n in names {
            // The name is passed as an argument ($1), never put into the command text.
            guard let r = try? runner.run(shell, ["-l", "-c", "command -v -- \"$1\"", "niu-locate", n], input: nil,
                                          environment: variables.merging(["HOME": home.path]) { $1 }, directory: home, timeout: 5),
                  !r.timedOut, r.status == 0 else { continue }
            for line in r.stdout.split(separator: "\n").reversed() {
                let path = line.trimmingCharacters(in: .whitespaces)
                if path.hasPrefix("/"), fm.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
            }
        }
        return nil
    }
}

// MARK: - Integrations

protocol MCPClientIntegration: Sendable {
    var id: String { get }
    /// The product's name, shown as it is in every language.
    var displayName: String { get }
    var executableNames: [String] { get }
    /// Where the entry is kept, for the row's detail.
    var location: String { get }
    /// The state read with nothing run (a file), or nil where only the client's tool can tell.
    func knownStatus(_ target: MCPClientTarget, in env: MCPClientEnvironment) -> MCPClientState?
    /// The state, running the client's tool if that is how it is read. Only after a click.
    func status(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) -> MCPClientState
    func add(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws
    func remove(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws
    /// Brings a stale entry to the current address and token.
    func update(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws
}

/// What a button asks for. `check` reads the state (running the tool if need be); `add` on an entry that is already
/// there and current does nothing, and on a stale one updates it.
enum MCPClientAction: Sendable { case check, add, remove, update }

enum MCPClientSetup {
    static let integrations: [any MCPClientIntegration] = [ClaudeCodeClient(), CodexClient()]

    /// What the page shows when it appears, with nothing run: the client looked for as a file in the usual folders,
    /// and its state where a file holds it (`unchecked` where only its tool can tell).
    static func look(_ client: any MCPClientIntegration, _ target: MCPClientTarget, in env: MCPClientEnvironment) -> MCPClientState {
        guard env.locate(client.executableNames, askShell: false) != nil else { return .notInstalled }
        return client.knownStatus(target, in: env) ?? .unchecked
    }

    /// Finds the client (the login shell too) and reads its state, running its tool if need be. Only after a click.
    static func probe(_ client: any MCPClientIntegration, _ target: MCPClientTarget, in env: MCPClientEnvironment) -> MCPClientState {
        guard let exe = env.locate(client.executableNames) else { return .notInstalled }
        return client.status(target, executable: exe, in: env)
    }

    /// Does what the person clicked, then reads the state again.
    static func perform(_ action: MCPClientAction, _ client: any MCPClientIntegration, _ target: MCPClientTarget,
                        in env: MCPClientEnvironment) throws -> MCPClientState {
        guard let exe = env.locate(client.executableNames) else { return .notInstalled }
        switch action {
        case .check: break
        case .add:
            switch client.status(target, executable: exe, in: env) {
            case .added: return .added
            case .stale: try client.update(target, executable: exe, in: env)
            case .failed(let m): throw MCPClientError(m)
            default: try client.add(target, executable: exe, in: env)
            }
        case .remove: try client.remove(target, executable: exe, in: env)
        case .update: try client.update(target, executable: exe, in: env)
        }
        return client.status(target, executable: exe, in: env)
    }

    /// A tool that failed, in its own words (standard error, else standard output), token taken out.
    static func toolFailure(_ client: String, _ r: MCPProcessResult, _ target: MCPClientTarget) -> String {
        if r.timedOut { return String(format: L("%@ did not answer in time."), client) }
        var text = stripANSI(r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = stripANSI(r.stdout).trimmingCharacters(in: .whitespacesAndNewlines) }
        if text.isEmpty { text = String(format: L("exit status %d"), Int(r.status)) }
        if text.count > 600 { text = "…" + String(text.suffix(600)) }
        return String(format: L("%@ failed: %@"), client, target.scrub(text))
    }

    static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
    }
}

// MARK: Claude Code

/// Claude Code, through its own `claude mcp` commands, at user scope (every project; `~/.claude.json`).
/// Documented at https://code.claude.com/docs/en/mcp. Since 2.1.327 `claude mcp add-json <name> -` reads the JSON from
/// standard input, so the token is not on the command line; older versions get `claude mcp add … --header`.
struct ClaudeCodeClient: MCPClientIntegration {
    let id = "claude-code"
    let displayName = "Claude Code"
    let executableNames = ["claude"]
    var location: String { L("User scope, in ~/.claude.json, through the claude command.") }
    static let stdinVersion = [2, 1, 327]

    /// Its entry lives in `~/.claude.json`, a file Claude Code owns and rewrites: only `claude mcp get` reads it.
    func knownStatus(_ target: MCPClientTarget, in env: MCPClientEnvironment) -> MCPClientState? { nil }

    func status(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) -> MCPClientState {
        let r: MCPProcessResult
        do { r = try env.run(executable, ["mcp", "get", target.name]) } catch { return .failed(error.localizedDescription) }
        if !r.timedOut, r.status != 0, (r.stdout + r.stderr).contains("No MCP server named") { return .notAdded }
        guard !r.timedOut, r.status == 0 else { return .failed(MCPClientSetup.toolFailure(displayName, r, target)) }
        return Self.state(get: MCPClientSetup.stripANSI(r.stdout), target, receipt: env.receipts.load(id))
    }

    /// Reads `claude mcp get`'s report: an entry at user scope with this URL and `Authorization` header is current.
    /// One at another scope (a project's) is not this app's. Claude Code prints the header's value hidden (seen in
    /// 2.1.347: a bracketed word instead of `Bearer …`), so the token cannot be read back: then the entry is current
    /// when the URL is and `receipt`, the fingerprint of what this app last wrote, is the current one's.
    static func state(get out: String, _ target: MCPClientTarget, receipt: String? = nil) -> MCPClientState {
        var scope: String?, url: String?, auth: String?
        var inHeaders = false
        for raw in out.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let text = line.trimmingCharacters(in: .whitespaces)
            let indent = line.prefix { $0 == " " }.count
            if inHeaders, indent >= 4, let colon = text.firstIndex(of: ":") {
                if text[..<colon].lowercased() == "authorization" {
                    auth = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            inHeaders = false
            if text.hasPrefix("Scope:") { scope = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            else if text.hasPrefix("URL:") { url = String(text.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
            else if text.hasPrefix("Headers:") { inHeaders = true }
        }
        guard let scope, scope.lowercased().hasPrefix("user") else { return .notAdded }
        guard url == target.url else { return .stale }
        if let auth, auth.hasPrefix("Bearer ") { return auth == target.authorization ? .added : .stale }
        return receipt == target.fingerprint ? .added : .stale
    }

    static func version(_ s: String) -> [Int]? {
        guard let r = s.range(of: #"[0-9]+\.[0-9]+\.[0-9]+"#, options: .regularExpression) else { return nil }
        return s[r].split(separator: ".").compactMap { Int($0) }
    }

    func add(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws {
        let v = (try? env.run(executable, ["--version"])).flatMap { Self.version($0.stdout) }
        let r: MCPProcessResult
        if let v, v.lexicographicallyPrecedes(Self.stdinVersion) {
            // Before 2.1.327: the header is an argument (visible in the process list while the command runs).
            r = try env.run(executable, ["mcp", "add", "--transport", "http", "--scope", "user", target.name, target.url,
                                         "--header", "Authorization: " + target.authorization])
        } else {
            let json: [String: Any] = ["type": "http", "url": target.url, "headers": ["Authorization": target.authorization]]
            let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])
            r = try env.run(executable, ["mcp", "add-json", "--scope", "user", target.name, "-"], input: data)
        }
        guard !r.timedOut, r.status == 0 else { throw MCPClientError(MCPClientSetup.toolFailure(displayName, r, target)) }
        env.receipts.save(id, target.fingerprint)
    }

    func remove(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws {
        let r = try env.run(executable, ["mcp", "remove", target.name, "--scope", "user"])
        if !r.timedOut, r.status != 0, (r.stdout + r.stderr).contains("No MCP server named") { env.receipts.save(id, nil); return }
        guard !r.timedOut, r.status == 0 else { throw MCPClientError(MCPClientSetup.toolFailure(displayName, r, target)) }
        env.receipts.save(id, nil)
    }

    func update(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws {
        try remove(target, executable: executable, in: env)
        try add(target, executable: executable, in: env)
    }
}

// MARK: Codex

/// Codex. `codex mcp add --url` cannot set a static header (only `--bearer-token-env-var`, a variable Codex would have
/// to be started with), so the entry is written into `config.toml` as Codex documents it
/// (https://learn.chatgpt.com/docs/extend/mcp?surface=cli: `[mcp_servers.<name>]`, `url`, `http_headers`), changing
/// only this app's table (`CodexConfigEdit`). Removing goes through `codex mcp remove <name>`.
struct CodexClient: MCPClientIntegration {
    let id = "codex"
    let displayName = "Codex"
    let executableNames = ["codex"]
    var location: String { L("In ~/.codex/config.toml; removed with the codex command.") }

    /// `$CODEX_HOME/config.toml`, else `~/.codex/config.toml` (the same file `codex mcp remove` edits).
    static func configFile(_ env: MCPClientEnvironment) -> URL {
        if let h = env.variables["CODEX_HOME"], !h.isEmpty { return URL(fileURLWithPath: h).appendingPathComponent("config.toml") }
        return env.home.appendingPathComponent(".codex/config.toml")
    }

    func knownStatus(_ target: MCPClientTarget, in env: MCPClientEnvironment) -> MCPClientState? {
        status(target, in: env)
    }

    func status(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) -> MCPClientState {
        status(target, in: env)
    }

    /// Read from `config.toml`; nothing is run.
    func status(_ target: MCPClientTarget, in env: MCPClientEnvironment) -> MCPClientState {
        let file = Self.configFile(env)
        guard FileManager.default.fileExists(atPath: file.path) else { return .notAdded }
        do {
            let text = try MCPConfigFile.read(file)
            return CodexConfigEdit.state(try MCPConfigFile.parseTOML(text, file), target)
        } catch {
            return .failed(target.scrub(error.localizedDescription))
        }
    }

    func add(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws {
        try MCPConfigFile.rewrite(Self.configFile(env), backupTag: target.name) { text in try CodexConfigEdit.apply(text, target) }
    }

    func update(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws {
        try add(target, executable: executable, in: env)
    }

    func remove(_ target: MCPClientTarget, executable: URL, in env: MCPClientEnvironment) throws {
        let r = try env.run(executable, ["mcp", "remove", target.name])
        guard !r.timedOut, r.status == 0 else { throw MCPClientError(MCPClientSetup.toolFailure(displayName, r, target)) }
    }
}

/// This app's table in Codex's `config.toml`: read, and written in place of whatever defined it before.
enum CodexConfigEdit {
    static func base(_ t: MCPClientTarget) -> [String] { ["mcp_servers", t.name] }

    static func state(_ doc: TOMLDocument, _ t: MCPClientTarget) -> MCPClientState {
        let base = base(t)
        let leaves = doc.leaves().filter { $0.path.starts(with: base) }
        guard !leaves.isEmpty || doc.headers.contains(where: { $0.path.starts(with: base) }) else { return .notAdded }
        let url = leaves.first { $0.path == base + ["url"] }?.value.string
        let auth = leaves.first {
            $0.path.count == base.count + 2 && $0.path[base.count] == "http_headers" && $0.path.last?.lowercased() == "authorization"
        }?.value.string
        let enabled = leaves.first { $0.path == base + ["enabled"] }?.value.bool ?? true
        return url == t.url && auth == t.authorization && enabled ? .added : .stale
    }

    static func quoted(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if u.value < 0x20 || u.value == 0x7F { out += String(format: "\\u%04X", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    static func block(_ t: MCPClientTarget) -> String {
        "[mcp_servers.\(t.name)]\nurl = \(quoted(t.url))\nhttp_headers = { Authorization = \(quoted(t.authorization)) }\n"
    }

    /// The text with this app's entry as it should be: where a single `[mcp_servers.<name>]` table stood, in its
    /// place; otherwise every line that defined it taken out and the table added at the end. Every other byte is
    /// kept. Refuses a file where `mcp_servers` itself is an inline table or an array of tables (the entry could not
    /// be added without rewriting the person's lines).
    static func apply(_ text: String, _ t: MCPClientTarget) throws -> String {
        let doc = try MCPConfigFile.parseTOML(text, nil)
        let base = base(t)
        if doc.pairs.contains(where: { $0.path.count < base.count && base.starts(with: $0.path) })
            || doc.headers.contains(where: { $0.isArray && (base.starts(with: $0.path) || $0.path.starts(with: base)) }) {
            throw MCPClientError(L("config.toml writes mcp_servers in a form that can't be changed safely (an inline table or an array of tables). Nothing was changed; add the entry by hand."))
        }
        var sections: [Range<Int>] = []
        var owned = Set<Int>()
        for (n, h) in doc.headers.enumerated() where h.path.starts(with: base) {
            owned.insert(n)
            let end = doc.pairs.last(where: { $0.header == n })?.end ?? h.end
            sections.append(h.start..<end)
        }
        var ranges = sections
        for p in doc.pairs where p.path.starts(with: base) && !(p.header.map { owned.contains($0) } ?? false) {
            ranges.append(p.start..<p.end)
        }
        var bytes = doc.bytes
        let block = Array(block(t).utf8)
        if ranges.count == 1, sections.count == 1 {
            bytes.replaceSubrange(ranges[0], with: block)
        } else {
            for r in ranges.sorted(by: { $0.lowerBound > $1.lowerBound }) { bytes.removeSubrange(r) }
            if !bytes.isEmpty {
                if bytes.last != 0x0A { bytes.append(0x0A) }
                if bytes.count < 2 || bytes[bytes.count - 2] != 0x0A { bytes.append(0x0A) }
            }
            bytes.append(contentsOf: block)
        }
        let result = String(decoding: bytes, as: UTF8.self)
        // What is written must read back, with the entry current.
        guard let again = try? TOMLDocument(result), state(again, t) == .added else {
            throw MCPClientError(L("The edited config.toml did not read back as expected. Nothing was changed."))
        }
        return result
    }
}

// MARK: - Configuration files

/// Reading and writing a client's configuration file: UTF-8 only; written to a temporary file in the same folder and
/// renamed over the old one (so a reader sees the old file or the new, never half of one), with the old one's
/// permissions; through a symbolic link to the file it points at; a copy `<file>.<tag>-backup` made the first time
/// the file is changed; refused if the file changed while it was being edited.
enum MCPConfigFile {
    static func read(_ file: URL) throws -> String {
        let data = try Data(contentsOf: file)
        guard let text = String(data: data, encoding: .utf8) else {
            throw MCPClientError(String(format: L("%@ is not UTF-8 text. Nothing was changed."), display(file)))
        }
        return text
    }

    static func parseTOML(_ text: String, _ file: URL?) throws -> TOMLDocument {
        do { return try TOMLDocument(text) } catch {
            throw MCPClientError(String(format: L("%@ does not parse (%@). Nothing was changed; fix the file or add the entry by hand."),
                                        file.map(display) ?? "config.toml", error.description))
        }
    }

    /// `~/…` for a path in the home folder.
    static func display(_ file: URL) -> String { (file.path as NSString).abbreviatingWithTildeInPath }

    static func rewrite(_ file: URL, backupTag: String, _ transform: (String) throws -> String) throws {
        let fm = FileManager.default
        let real = file.resolvingSymlinksInPath()
        let exists = fm.fileExists(atPath: real.path)
        let original = exists ? try Data(contentsOf: real) : nil
        let text = exists ? try read(real) : ""
        let new = try transform(text)
        guard new != text else { return }
        let dir = real.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var mode: Int = 0o600
        if exists {
            mode = ((try? fm.attributesOfItem(atPath: real.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
            let backup = URL(fileURLWithPath: real.path + ".\(backupTag)-backup")
            if !fm.fileExists(atPath: backup.path) { try fm.copyItem(at: real, to: backup) }
        }
        let tmp = dir.appendingPathComponent(".\(real.lastPathComponent).\(backupTag)-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: Data(new.utf8), attributes: [.posixPermissions: mode]) else {
            throw MCPClientError(String(format: L("Could not write %@. Nothing was changed."), display(real)))
        }
        let now = fm.fileExists(atPath: real.path) ? try? Data(contentsOf: real) : nil
        guard now == original else {
            try? fm.removeItem(at: tmp)
            throw MCPClientError(String(format: L("%@ changed while it was being edited. Nothing was changed; try again."), display(real)))
        }
        guard Darwin.rename(tmp.path, real.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? fm.removeItem(at: tmp)
            throw MCPClientError(String(format: L("Could not write %@ (%@). Nothing was changed."), display(real), reason))
        }
    }
}
