import Foundation
import SwiftUI

/// What a session talks to.
enum Backend {
    case sql(SQLDriver)
    case mongo(MongoDriver)
    case redis(RedisDriver)
    /// An API read as a database (Business Central).
    case api(BusinessCentralDriver)
}

/// One open connection. All database work runs on its own serial queue, one call at a time,
/// so the window never freezes and the drivers never see two calls at once.
///
/// Observable (the sidebar's status dot reads `slow`) but not main-actor isolated: the queue-side state is
/// `@ObservationIgnored` (plain stored properties, touched only on `queue`), and `busy` and the observed
/// properties (`slow`, `lastError`) are main-actor isolated.
///
/// Every statement the drivers send is recorded in `recorder`, the connection's query log (see `QueryTap`), with the
/// origin of the `perform` that sent it.
///
/// This is where the drivers' confinement lives: they are synchronous classes, and every call to them (and every
/// touch of the queue-side state) runs on `queue`, one at a time, through `perform`, `close` or the keep-alive timer.
/// That is what makes the `@unchecked Sendable` of this class and of the drivers sound (so `perform` can take a
/// `sending` closure that captures them); elsewhere only their `let`s are read.
@Observable
final class DBSession: @unchecked Sendable {
    let config: ConnectionConfig
    let backend: Backend
    private let queue: DispatchQueue
    /// Touched only on `queue`.
    @ObservationIgnored private var lastUse = Date()
    /// Touched only on `queue`.
    @ObservationIgnored private var keepAlive: DispatchSourceTimer?
    /// Set by `close()`, on `queue`. Once set, `perform` refuses new work and no keep-alive timer is installed, so a
    /// Disconnect that lands while Connect is still running can't leave a timer (or a reconnecting Redis) behind.
    @ObservationIgnored private var closed = false
    static let keepAliveSeconds = 30
    /// Calls of `perform` under way, set from `running` on the main actor (`countBusy`).
    @MainActor @ObservationIgnored private(set) var busy = 0
    /// Something has been running for `slowDelay`: the sidebar's dot turns into a spinner. Kept here and not in the row:
    /// a view that followed `busy` by itself could miss that a quick query had ended, and its spinner never stopped.
    @MainActor private(set) var slow = false
    @MainActor @ObservationIgnored private var slowTimer: Task<Void, Never>?
    static let slowDelay: Duration = .milliseconds(400)
    @MainActor var lastError: String?
    /// The count `busy` shows, kept from any thread: `perform` counts itself in and out here without waiting for the
    /// main actor.
    private let running = LockedValue(0)
    /// The connection's query log, shared with any other session of the same connection (MCP's).
    let recorder: QueryRecorder
    /// What `perform` records when its caller names no origin: `.app` for the window's sessions, `.mcp` for MCP's.
    let defaultOrigin: QueryOrigin

    /// The SSH tunnel, fixed at init (the drivers are built pointing at its local port). Shared with the other
    /// sessions the window opens on the same connection (one per open database): one ssh per connection.
    private let tunnel: SharedTunnel?
    /// SSH tunnel plan, for checks and display.
    private var tunnelSettings: SSHTunnel.Settings? { tunnel?.settings }
    /// Why this connection can't be tunnelled, reported on connect.
    private let tunnelError: String?
    /// Whether this session's driver connected through `tunnel` (and so counts as one of its users). Touched only on
    /// `queue`.
    @ObservationIgnored private var usesTunnel = false

    /// `sharing`: another session of the same connection whose SSH tunnel this one goes through (a second open
    /// database of the window's connection). Its drivers then point at that tunnel's local port; no second ssh starts.
    init(config: ConnectionConfig, origin: QueryOrigin = .app, sharing: DBSession? = nil) {
        self.config = config
        defaultOrigin = origin
        recorder = QueryRecorder.shared(for: config.id)
        queue = DispatchQueue(label: "niu.session.\(config.id.uuidString)", qos: .userInitiated)
        // With SSH on, the SQL and Redis drivers talk to 127.0.0.1:<local port> and ssh forwards that to the real
        // host:port as seen from the SSH server (-L). `config` keeps the real address for display. The port is
        // picked now because the drivers keep their config; ssh binds it when `connect` runs.
        // TLS keeps working: the drivers send the real host as the TLS server name (SNI) and check the certificate
        // against it (`tlsHost`), not against 127.0.0.1; SQL Server's login ServerName is the real host too.
        // MongoDB also gets a SOCKS port in the same ssh (-D): its driver reaches every server (the host, the hosts of
        // a connection string or of its SRV record, a replica set's primary) by its own name through it, so the SSH
        // server resolves the names, and TLS uses the real name. The -L port stays, for the official backup tools.
        var driverConfig = config
        // TLS checks the certificate against the host the person typed, also when the driver connects to a tunnel's
        // local port.
        driverConfig.tlsHost = config.host.isEmpty ? "127.0.0.1" : config.host
        var plan: SSHTunnel.Settings?
        var planError: String?
        var shared: SharedTunnel?
        if Self.tunnels(config), let other = sharing, other.config.id == config.id {
            shared = other.tunnel
            planError = other.tunnelError
            plan = shared?.settings
            if let p = plan, config.kind != .mongo {
                driverConfig.host = "127.0.0.1"
                driverConfig.port = p.localPort
            }
        } else if Self.tunnels(config) {
            do {
                let local = try SSHTunnel.freeLocalPort()
                var socks: Int?
                if config.kind == .mongo {
                    for _ in 0..<5 where socks == nil { let p = try SSHTunnel.freeLocalPort(); if p != local { socks = p } }
                    if socks == nil { throw DBError("SSH tunnel: no second free local port") }
                }
                var host = config.host.isEmpty ? "127.0.0.1" : config.host
                var port = config.port == 0 ? config.kind.defaultPort : config.port
                if config.kind == .mongo, !config.opt("mongo.uri").isEmpty {
                    // Only the official tools would use the -L forward, and they aren't offered a connection string
                    // through SSH (BackupJob); it points at the string's first host, never connected to otherwise.
                    let first = (try? MongoURI.parse(config.opt("mongo.uri")))?.hosts.first
                    host = first?.host ?? "127.0.0.1"; port = first?.port ?? 27017
                }
                plan = SSHTunnel.Settings(sshHost: config.ssh.host, sshPort: config.ssh.port, sshUser: config.ssh.user,
                                          password: config.ssh.password, passphrase: config.ssh.passphrase,
                                          keyPath: config.ssh.keyPath, useKey: config.ssh.useKey,
                                          targetHost: host, targetPort: port, localPort: local, socksPort: socks)
                if config.kind != .mongo {
                    driverConfig.host = "127.0.0.1"
                    driverConfig.port = local
                }
            } catch {
                planError = error.localizedDescription
            }
        }
        if shared == nil, let plan { shared = SharedTunnel(settings: plan) }
        tunnel = shared
        tunnelError = planError
        switch config.kind {
        case .duckdb: backend = .sql(DuckDriver(config: driverConfig))
        case .pawrly: backend = .sql(PawrlyDriver(config: driverConfig))
        case .postgres, .steampipe: backend = .sql(PostgresDriver(config: driverConfig))
        case .mysql, .mariadb: backend = .sql(MySQLDriver(config: driverConfig))
        case .sqlserver: backend = .sql(SQLServerDriver(config: driverConfig))
        case .sqlite: backend = .sql(SQLiteDriver(config: driverConfig))
        case .csv: backend = .sql(CSVDriver(config: driverConfig))
        case .bigquery: backend = .sql(BigQueryDriver(config: driverConfig))
        case .mongo: backend = .mongo(MongoDriver(config: driverConfig, proxyPort: plan?.socksPort))
        case .redis: backend = .redis(RedisDriver(config: driverConfig))
        case .businesscentral, .openapi, .odata, .graphql: backend = .api(BusinessCentralDriver(config: driverConfig))
        }
        // Before any work is queued, so this happens before everything that runs on `queue`.
        tap.recorder = recorder
        tap.origin = origin
        // Called by the driver on `queue`, where `tunnel` lives.
        if case .mongo(let d) = backend, plan?.socksPort != nil, let t = shared {
            d.forwardErrors = MongoDriver.ForwardErrors(clear: { t.clearForwardErrors() }, last: { t.lastForwardError() })
        }
        tunnel?.join()
    }

    /// The drivers' hook into the log. Its mutable state is touched only on `queue` (and in `init`).
    private var tap: QueryTap {
        switch backend {
        case .sql(let d): return d.tap
        case .mongo(let d): return d.tap
        case .redis(let d): return d.tap
        case .api(let d): return d.tap
        }
    }

    /// SSH applies to network servers only; files (SQLite, CSV) and BigQuery (web requests) ignore it.
    static func tunnels(_ c: ConnectionConfig) -> Bool {
        c.ssh.enabled && !c.kind.isFileBased && c.kind != .bigquery && !c.kind.isAPI && c.kind != .pawrly
    }

    /// Local port the drivers use when tunnelled (for checks and display); for MongoDB, the -L port of the official
    /// tools (its driver uses `tunnelSOCKSPort`).
    var tunnelLocalPort: Int? { tunnelSettings?.localPort }
    /// `host:port` the SSH server forwards the -L port to (for checks).
    var tunnelTarget: String? { tunnelSettings.map { "\($0.targetHost):\($0.targetPort)" } }

    /// MongoDB through SSH: the SOCKS port the driver reaches its servers through.
    var tunnelSOCKSPort: Int? { tunnelSettings?.socksPort }

    /// Pid of the process that owns ssh while the tunnel runs (for checks).
    var tunnelSupervisorPid: pid_t? { queue.sync { tunnel?.supervisorPid } }

    /// Whether `other` goes through the same ssh as this session (for checks).
    func sharesTunnel(with other: DBSession) -> Bool { tunnel != nil && tunnel === other.tunnel }

    /// Starts the tunnel if there should be one and it isn't running (first connect, or ssh died).
    /// Runs on `queue`.
    private func ensureTunnel() throws {
        if let tunnelError { throw DBError(tunnelError) }
        try tunnel?.ensure()
    }

    var sql: SQLDriver? { if case .sql(let d) = backend { return d }; return nil }
    var mongo: MongoDriver? { if case .mongo(let d) = backend { return d }; return nil }
    var redis: RedisDriver? { if case .redis(let d) = backend { return d }; return nil }
    var api: BusinessCentralDriver? { if case .api(let d) = backend { return d }; return nil }

    func connect() async throws {
        // A secret the key did not open is never sent in place of the real one: refused before any ssh or socket.
        if let why = Secrets.unopenedMessage(config) { throw DBError(why) }
        let snapshot = config.kind == .openapi ? try await OpenAPICatalog.shared.load(config) : nil
        try await perform { [self, backend] in
            try self.ensureTunnel()
            self.tunnel?.clearForwardErrors()
            do {
                switch backend {
                case .sql(let d): try d.connect()
                case .mongo(let d): try d.connect()
                case .redis(let d): try d.connect()
                case .api(let d):
                    if let snapshot { d.openAPI = OpenAPIService(config: self.config, snapshot: snapshot) }
                    try d.connect()
                }
            } catch {
                // The driver only sees a dropped connection when the SSH server can't reach the database.
                let forward = self.tunnel?.lastForwardError()
                // No ssh left running behind a connection that failed (a retry starts a fresh one), unless another
                // open database of the connection is connected through it.
                self.tunnel?.stopIfUnconnected()
                if let forward, let s = self.tunnelSettings {
                    var target = "\(s.targetHost):\(s.targetPort)"
                    if case .mongo(let d) = backend, let t = d.lastTarget { target = t }
                    throw DBError(Self.forwardFailure(sshHost: s.sshHost, target: target, forward: forward, mongo: self.config.kind == .mongo,
                                                      driverError: error.localizedDescription))
                }
                throw error
            }
            if !self.usesTunnel, let t = self.tunnel { t.connected(); self.usesTunnel = true }
            // Installed here, on `queue`, in the same block as the connect: a `close()` queued meanwhile runs after
            // this block and cancels the timer, and one queued before it makes `perform` throw before we get here.
            self.startKeepAlive()
        }
    }

    /// The whole message of a connect that failed because the SSH server couldn't open the connection: said once, in
    /// the app's language, with ssh's own reason verbatim once. The driver's message is added only when it says
    /// something else (the socket's "can't reach … through the SSH tunnel (<ssh's reason>)" says the same). Pure: tested.
    static func forwardFailure(sshHost: String, target: String, forward: String, mongo: Bool, driverError: String) -> String {
        let text = forwardMessage(sshHost: sshHost, target: target, forward: forward, mongo: mongo)
        return driverError.contains(forward) ? text : text + "\n" + driverError
    }

    /// The SSH server couldn't open the connection to the database: said first (the driver only saw the connection
    /// close, often as a failed TLS handshake), with what to try when the name doesn't resolve there. Pure: tested.
    static func forwardMessage(sshHost: String, target: String, forward: String, mongo: Bool) -> String {
        var text = String(format: L("Through SSH, %@ couldn't reach %@: %@"), sshHost, target, forward)
        let unresolved = ["resolve", "not known", "nodename", "No address"].contains { forward.contains($0) }
        if unresolved {
            text += "\n" + (mongo
                ? L("The SSH server can't resolve that name. The host name of a mongodb+srv:// address names a cluster and has no address of its own: paste the whole mongodb+srv:// connection string instead (its servers are looked up on this Mac and reached through the SSH server), or use the name of one of its servers.")
                : L("The SSH server can't resolve that name: use the database's host name as the SSH server sees it."))
        }
        return text
    }

    /// Pings network servers every 30 s while idle so firewalls and servers don't drop the
    /// connection. Files (SQLite, CSV) and BigQuery (plain web requests) need nothing. Runs on `queue`.
    private func startKeepAlive() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed, !config.kind.isFileBased, config.kind != .bigquery, !config.kind.isAPI, config.kind != .pawrly else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        let every = DispatchTimeInterval.seconds(Self.keepAliveSeconds)
        t.schedule(deadline: .now() + every, repeating: every, leeway: .seconds(2))
        t.setEventHandler { [weak self] in
            guard let self, !self.closed, Date().timeIntervalSince(self.lastUse) >= Double(Self.keepAliveSeconds) - 5 else { return }
            self.lastUse = Date()
            let tap = self.tap, before = tap.origin
            tap.origin = .app
            defer { tap.origin = before }
            switch self.backend {
            case .sql(let d): _ = try? d.execute("SELECT 1")
            case .mongo(let d): _ = try? d.runCommand(BSONDocument([("ping", .int32(1))]), db: "admin")
            case .redis(let d): _ = try? d.command(["PING"])
            case .api: break
            }
        }
        keepAlive?.cancel()
        keepAlive = t
        t.resume()
    }

    /// For checks: whether a keep-alive timer is installed right now (waits for the work queued before it).
    var hasKeepAlive: Bool { queue.sync { keepAlive != nil } }

    /// For checks: whether `close()` has run on the session queue (waits for the work queued before it).
    var isClosed: Bool { queue.sync { closed } }

    /// Closes the drivers and the tunnel on the session queue, after whatever is already queued. Returns at once;
    /// `waitUntilClosed` waits for it. Every `perform` queued after this throws.
    func close() {
        queue.async {
            let first = !self.closed
            self.closed = true
            self.keepAlive?.cancel()
            self.keepAlive = nil
            switch self.backend {
            case .sql(let d): d.close()
            case .mongo(let d): d.close()
            case .redis(let d): d.close()
            case .api(let d): d.close()
            }
            // After the drivers so their goodbye still goes through; the last session of the connection to close
            // terminates ssh.
            if first { self.tunnel?.leave(connected: self.usesTunnel) }
            self.usesTunnel = false
        }
    }

    /// Waits until everything queued on the session so far, including a `close()`, has run, or until `deadline`.
    /// True if it finished in time. Blocks the calling thread: meant for quitting, where nothing else is waited on.
    @discardableResult
    func waitUntilClosed(deadline: DispatchTime) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: deadline) == .success
    }

    /// Runs `work` on the session queue and returns its result on the caller's actor.
    ///
    /// `work` is `sending`, not `@Sendable`: it may capture the drivers (`@unchecked Sendable`, confined to `queue`)
    /// and values made for it, and it runs there once, while the caller waits. Being `sending`, it is never isolated
    /// to the caller's actor, so the compiler refuses main-actor state inside it, and closures written inside it
    /// (`map`, `sorted`, `withLock`…) are nonisolated. A plain non-Sendable closure would be inferred main-actor
    /// isolated: main-actor code in it compiled without a word, and a closure nested in it that went to the standard
    /// library or Foundation trapped (SIGTRAP, no message) on the queue. What it sends is logged with `origin`
    /// (`.user` for what the person asked for, `defaultOrigin` when nil).
    ///
    /// Nothing is awaited before `work` is queued: calls made one after the other from one actor reach the queue in
    /// that order, and a caller off the main actor (a backup, an export, an MCP request) never waits for the main
    /// thread to start or to finish (`busy` and `lastError` are set without being waited for, see `onMain`).
    func perform<T>(isolation: isolated (any Actor)? = #isolation, origin: QueryOrigin? = nil,
                    _ work: sending @escaping () throws -> sending T) async throws -> sending T {
        countBusy(+1, isolation)
        defer { countBusy(-1, isolation) }
        let job = QueueJob(run: work)
        do {
            let value: T = try await withCheckedThrowingContinuation { cont in
                queue.async {
                    if self.closed {
                        cont.resume(throwing: DBError("The connection was closed."))
                        return
                    }
                    self.lastUse = Date()
                    let tap = self.tap
                    tap.origin = origin ?? self.defaultOrigin
                    defer { tap.origin = self.defaultOrigin }
                    do {
                        // ssh died after connecting (network change, server restart): bring it back so
                        // drivers that reconnect on their own (Redis) get through again.
                        if let t = self.tunnel, t.needsRestart { try self.ensureTunnel() }
                        cont.resume(returning: try job.run())
                    } catch { cont.resume(throwing: error) }
                }
            }
            return value
        } catch {
            let msg = error.localizedDescription
            Self.onMain(isolation) { self.lastError = msg }
            throw error
        }
    }

    /// One `perform` in (+1) or out (-1); `busy` shows the new count.
    private func countBusy(_ delta: Int, _ isolation: (any Actor)?) {
        running.update { $0 += delta }
        Self.onMain(isolation) {
            self.busy = self.running.get()
            self.followBusy()
        }
    }

    /// Turns `slow` on once `busy` has stayed above zero for `slowDelay`, and off as soon as nothing runs.
    @MainActor private func followBusy() {
        guard busy > 0 else {
            slowTimer?.cancel()
            slowTimer = nil
            if slow { slow = false }
            return
        }
        guard slowTimer == nil else { return }
        slowTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.slowDelay)
            guard !Task.isCancelled, let self, self.busy > 0 else { return }
            self.slow = true
        }
    }

    /// Runs `body` on the main actor without waiting for it: at once when the caller is on the main actor (the
    /// window's own calls: the sidebar's dot is on before the work is queued), otherwise in a main-actor task. A task
    /// that runs late reads the count as it is then (`countBusy`), so `busy` ends right whatever order they run in.
    private static func onMain(_ isolation: (any Actor)?, _ body: @escaping @MainActor @Sendable () -> Void) {
        if let isolation, isolation === MainActor.shared {
            MainActor.assumeIsolated(body)
        } else {
            Task { @MainActor in body() }
        }
    }
}

/// The SSH tunnel of one connection, shared by the sessions the window opens on it (one per open database): one ssh,
/// one local port. It starts when the first of them needs it, comes back when ssh died, and stops when the last
/// session that joined it closes (or when a connect fails while no session is connected through it, so a retry
/// starts afresh). Every method may be called from any session's queue: the state is under `lock`, and `ensure`
/// holds it while ssh starts, so two sessions never start two.
final class SharedTunnel: @unchecked Sendable {
    let settings: SSHTunnel.Settings
    private let lock = NSLock()
    private var tunnel: SSHTunnel?
    /// Sessions made with it and not closed yet.
    private var members = 0
    /// Of those, the ones whose driver connected through it.
    private var connectedMembers = 0

    init(settings: SSHTunnel.Settings) { self.settings = settings }

    func join() { lock.withLock { members += 1 } }

    /// A session's driver connected through it.
    func connected() { lock.withLock { connectedMembers += 1 } }

    /// A session closed: the last one stops ssh.
    func leave(connected: Bool) {
        let stop: SSHTunnel? = lock.withLock {
            members = max(0, members - 1)
            if connected { connectedMembers = max(0, connectedMembers - 1) }
            guard members == 0 else { return nil }
            defer { tunnel = nil }
            return tunnel
        }
        stop?.stop(wait: true)
    }

    /// A connect failed: ssh stops unless another session is connected through it.
    func stopIfUnconnected() {
        let stop: SSHTunnel? = lock.withLock {
            guard connectedMembers == 0 else { return nil }
            defer { tunnel = nil }
            return tunnel
        }
        stop?.stop(wait: true)
    }

    /// Starts ssh if it isn't running (first use, or it died).
    func ensure() throws {
        try lock.withLock {
            if let t = tunnel, t.isRunning { return }
            let t = tunnel ?? SSHTunnel(settings: settings)
            tunnel = t
            do { try t.start() } catch { tunnel = nil; throw error }
        }
    }

    /// It ran and ssh died since (a dropped network): the next call starts it again.
    var needsRestart: Bool { lock.withLock { tunnel.map { !$0.isRunning } ?? false } }
    var supervisorPid: pid_t? { lock.withLock { tunnel?.supervisorPid } }
    func clearForwardErrors() { lock.withLock { tunnel }?.clearForwardErrors() }
    func lastForwardError() -> String? { lock.withLock { tunnel }?.lastForwardError() }
}

/// Carries a `perform` closure to the session queue. Unchecked: the closure was handed over (`sending`), runs once,
/// on that queue, while its caller waits, and what it shares with others (the drivers) is confined to that queue.
private struct QueueJob<T>: @unchecked Sendable {
    let run: () throws -> sending T
}
