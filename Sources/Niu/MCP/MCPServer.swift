import Foundation
import Network

/// Local MCP server: lets an AI client (Claude Code, Claude Desktop…) list the saved connections, look at their
/// tables and run queries, through the same drivers (and SSH tunnels) as the app.
///
/// Transport: MCP "Streamable HTTP" answered with plain JSON (no SSE stream, no sessions), which the specification
/// allows, at `http://127.0.0.1:<port>/mcp`. Listens on the loopback address only; every call needs
/// `Authorization: Bearer <token>`; a foreign `Origin` or `Host` gets 403 (a web page cannot reach it through the
/// browser or DNS rebinding); GET gets 405. Off by default. Secrets are never returned.
///
/// Read-only unless `AppSettings.mcpAllowWrites` is on, and always read-only on connections tagged production;
/// see `SQLReadOnly` and `MCPSQLRunner` for how.
/// Observed by Settings (`running`, `lastError`, `boundPort`); the rest is the listener's own state.
@MainActor @Observable
final class MCPServer {
    private(set) var running = false
    private(set) var lastError: String?
    /// Port the listener actually holds: the setting, or the one the system chose when the setting is 0 (tests).
    private(set) var boundPort = 0

    @ObservationIgnored private var store: ConnectionStore?
    @ObservationIgnored private var settings = AppSettings()
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var applied: (enabled: Bool, port: Int, token: String)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var token = ""
    /// `boundPort` for the connections' early gate, read off the main actor.
    @ObservationIgnored private let boundPortBox = LockedValue(0)
    private let queue = DispatchQueue(label: "niu.mcp")
    let sessions = MCPSessionPool()
    @ObservationIgnored private var sweeper: Task<Void, Never>?
    /// Sessions unused for this long are closed.
    static let idleSeconds: TimeInterval = 300

    nonisolated static func newToken() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Starts, stops or rebinds the listener to match `settings`. Call it whenever the settings change: the
    /// listener is only restarted when the switch, the port or the token change. Writes need `mcpAllowWrites` both
    /// here and in `store.settings`, so a stale copy can only make the server stricter.
    func apply(settings: AppSettings, store: ConnectionStore) {
        self.settings = settings
        self.store = store
        let wanted = (enabled: settings.mcpEnabled, port: settings.mcpPort, token: settings.mcpToken)
        if let a = applied, a == wanted, !wanted.enabled || listener != nil { return }
        applied = wanted
        generation += 1
        let wasListening = listener != nil
        stopListening()
        guard wanted.enabled else { return }
        guard wanted.port == 0 || (1024...65535).contains(wanted.port) else {
            lastError = L("Port not valid (1024–65535)."); return
        }
        guard !wanted.token.isEmpty else { lastError = L("No token: create one first."); return }
        token = wanted.token
        startSweeper()
        // A cancelled listener gives its port back a moment later: starting at once on the same port fails with
        // "address already in use".
        let gen = generation
        if wasListening { Task { @MainActor [weak self] in try? await Task.sleep(for: .milliseconds(400)); self?.listen(wanted.port, attempt: 0, generation: gen) } }
        else { listen(wanted.port, attempt: 0, generation: gen) }
    }

    private func stopListening() {
        listener?.cancel(); listener = nil
        running = false
        lastError = nil
        boundPort = 0
        sweeper?.cancel(); sweeper = nil
        let pool = sessions
        Task { await pool.closeAll() }
    }

    /// For quitting: closes every MCP session at once and returns them, so the caller can wait for their queues to
    /// run the close. Blocks the main thread until `deadline` at most (the pool is an actor off the main thread).
    func closeSessionsForQuit(deadline: DispatchTime) -> [DBSession] {
        final class Box: @unchecked Sendable {   // written once by the task, read after the semaphore: lock anyway
            let lock = NSLock()
            var sessions: [DBSession] = []
        }
        let pool = sessions, box = Box(), done = DispatchSemaphore(value: 0)
        Task.detached {
            let closed = await pool.closeAllNow()
            box.lock.withLock { box.sessions = closed }
            done.signal()
        }
        guard done.wait(timeout: deadline) == .success else { return [] }
        return box.lock.withLock { box.sessions }
    }

    private func startSweeper() {
        let pool = sessions
        sweeper = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                await pool.closeIdle(olderThan: Self.idleSeconds)
            }
        }
    }

    private func listen(_ port: Int, attempt: Int, generation gen: Int) {
        guard gen == generation else { return }
        let retry: @MainActor (String) -> Void = { [weak self] message in
            guard let self, gen == self.generation else { return }
            self.listener?.cancel(); self.listener = nil
            self.running = false
            // The port can still be held by an instance that is quitting (relaunch): try a few more times.
            if attempt < 6 { Task { @MainActor [weak self] in try? await Task.sleep(for: .milliseconds(700)); self?.listen(port, attempt: attempt + 1, generation: gen) } }
            else { self.lastError = message }
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: UInt16(port))!
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)   // never reachable from the network
        do {
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] s in
                // The main queue, not a Task: the states must be applied in the order they came (ready, then failed).
                DispatchQueue.main.async {
                    guard let self, self.listener === l else { return }
                    switch s {
                    case .ready:
                        self.boundPort = Int(l.port?.rawValue ?? UInt16(port))
                        self.boundPortBox.set(self.boundPort)
                        self.running = true
                        self.lastError = nil
                    case .failed(let e), .waiting(let e): retry(e.localizedDescription)
                    default: break
                    }
                }
            }
            // One hop to the main actor for a snapshot; parsing (up to 16 MB), the tool call and serialization
            // run off it (`MCPRequestHandler.respond` is @concurrent), so a big request never stalls the window.
            let handler: @Sendable (MCPHTTPRequest) async -> MCPHTTPReply = { [weak self] req in
                guard let self, let snap = await self.snapshot() else { return MCPHTTPReply(status: 503) }
                return await MCPRequestHandler.respond(to: req, snap)
            }
            // The token and the port checked before the body is read (`MCPHTTPConnection.gate`); the full gate runs
            // again with the request. Port 0 (any) is known once the listener is ready.
            let token = self.token, wantedPort = port, bound = boundPortBox
            bound.set(0)
            let gate: @Sendable (MCPHTTPRequest) -> MCPHTTPReply? = { r in
                let p = bound.get()
                return MCPGate.check(method: r.method, path: r.path, headers: r.headers, port: p != 0 ? p : wantedPort, token: token)
            }
            l.newConnectionHandler = { [queue] c in MCPHTTPConnection(c, queue: queue, gate: gate, handler: handler).start() }
            l.start(queue: queue)
            listener = l
        } catch { retry(error.localizedDescription) }
    }

    // MARK: HTTP

    /// What answering a request needs from the main actor, read in one go. nil while not listening.
    private func snapshot() -> MCPRequestHandler.Snapshot? {
        guard running, boundPort != 0 else { return nil }
        return MCPRequestHandler.Snapshot(
            port: boundPort, token: token, connections: store?.connections,
            // Writes need the switch both in the applied settings and in the store (a stale copy only makes it stricter).
            allowWrites: settings.mcpAllowWrites && (store?.settings.mcpAllowWrites ?? false), pool: sessions)
    }
}

/// Answers one HTTP request from a main-actor snapshot, entirely off the main actor: the gate, JSON parsing, the
/// JSON-RPC dispatch, the tool call (database work runs on the session queues) and serialization.
enum MCPRequestHandler {
    struct Snapshot: Sendable {
        let port: Int
        let token: String
        /// nil when the server has no store yet.
        let connections: [ConnectionConfig]?
        let allowWrites: Bool
        let pool: MCPSessionPool
    }

    @concurrent
    static func respond(to r: MCPHTTPRequest, _ snap: Snapshot) async -> MCPHTTPReply {
        if let refused = MCPGate.check(method: r.method, path: r.path, headers: r.headers, port: snap.port, token: snap.token) { return refused }
        guard let json = try? JSONSerialization.jsonObject(with: r.body) else {
            return .json(rpcError(NSNull(), -32700, "Parse error"), status: 400)
        }
        if let batch = json as? [[String: Any]] {
            var out: [[String: Any]] = []
            for m in batch {
                if Task.isCancelled { break }   // the client hung up: the rest of the batch is not run
                if let a = await rpc(m, snap) { out.append(a) }
            }
            return out.isEmpty ? MCPHTTPReply(status: 202) : .json(out)
        }
        guard let msg = json as? [String: Any] else { return .json(rpcError(NSNull(), -32600, "Invalid Request"), status: 400) }
        guard let answer = await rpc(msg, snap) else { return MCPHTTPReply(status: 202) }
        return .json(answer)
    }

    // MARK: JSON-RPC

    private static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private static func rpcError(_ id: Any, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    /// nil for notifications (no `id`): they get no JSON-RPC answer.
    private static func rpc(_ m: [String: Any], _ snap: Snapshot) async -> [String: Any]? {
        guard let id = m["id"], !(id is NSNull) else { return nil }
        guard let method = m["method"] as? String else { return rpcError(id, -32600, "Invalid Request") }
        let params = m["params"] as? [String: Any] ?? [:]
        func ok(_ result: Any) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return ok([
                "protocolVersion": protocolVersions.contains(asked) ? asked : protocolVersions[0],
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "niu", "title": "Niu",
                               "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"],
                "instructions": "Niu is the user's database client. Start with list_connections, then list_tables and describe_table, then run_query (SQL) or mongo_find (MongoDB). Queries are read-only unless the user allowed writes in Niu's settings, and connections tagged production are always read-only. Results are capped (limit, default 100 rows, at most 1000). Passwords and other secrets are never returned.",
            ])
        case "ping": return ok([String: Any]())
        case "tools/list": return ok(["tools": MCPTools.definitions])
        case "tools/call":
            guard let name = params["name"] as? String else { return rpcError(id, -32602, "Missing tool name") }
            guard MCPTools.names.contains(name) else { return rpcError(id, -32602, "Unknown tool: \(name)") }
            guard let connections = snap.connections else { return rpcError(id, -32603, "Niu is not ready") }
            let tools = MCPTools(connections: connections, allowWrites: snap.allowWrites, pool: snap.pool)
            let args = params["arguments"] as? [String: Any] ?? [:]
            // Two encodings, neither redundant: MCP wants the tool's answer as a text block (pretty, sorted JSON),
            // and that text then travels inside the JSON-RPC envelope that `MCPHTTPReply.json` encodes.
            do {
                let value = try await tools.call(name, args)
                return ok(["content": [["type": "text", "text": MCPJSON.text(value)]], "isError": false])
            } catch {
                let message = (error as? MCPToolError)?.message ?? error.localizedDescription
                return ok(["content": [["type": "text", "text": message]], "isError": true])
            }
        default: return rpcError(id, -32601, "Method not found: \(method)")
        }
    }
}
