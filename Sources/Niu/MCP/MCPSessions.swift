import Foundation

/// Database sessions opened for MCP clients: one per connection, opened on first use, reused, closed after a few
/// idle minutes. They are the app's own `DBSession`s (so SSH tunnels and drivers behave exactly as in a window) but
/// never the ones a window uses, so nothing an MCP call does (switching database, `PRAGMA query_only`, MySQL's
/// `sql_select_limit`) leaks into what the person is doing.
actor MCPSessionPool {
    private final class Entry {
        let session: DBSession
        let config: ConnectionConfig
        let ready: Task<Void, Error>
        var lastUse = Date()
        var inUse = 0
        var retired = false
        init(session: DBSession, config: ConnectionConfig, ready: Task<Void, Error>) {
            self.session = session; self.config = config; self.ready = ready
        }
    }

    private var entries: [UUID: Entry] = [:]
    private var retiring: [Entry] = []

    /// Runs `body` with an open session for `config`. Calls on the same connection run one after the other on the
    /// session's own queue (see `DBSession.perform`).
    func with<T>(_ config: ConnectionConfig, _ body: (DBSession) async throws -> sending T) async throws -> sending T {
        let e = try await acquire(config)
        defer { release(e) }
        // The client went away (see `MCPHTTPConnection`) while the connection was opening: don't start the work.
        try Task.checkCancellation()
        return try await body(e.session)
    }

    private func acquire(_ config: ConnectionConfig) async throws -> Entry {
        if let e = entries[config.id], e.config != config {
            // Edited since it was opened (host, password, tunnel…): open a new one, close the old one when it is free.
            entries[config.id] = nil
            retire(e)
        }
        let e: Entry
        if let found = entries[config.id] { e = found } else {
            let s = DBSession(config: config, origin: .mcp)
            e = Entry(session: s, config: config, ready: Task { try await s.connect() })
            entries[config.id] = e
        }
        e.inUse += 1
        e.lastUse = Date()
        do { try await e.ready.value } catch {
            e.inUse -= 1
            if entries[config.id] === e { entries[config.id] = nil }
            e.session.close()
            throw error
        }
        return e
    }

    private func release(_ e: Entry) {
        e.inUse -= 1
        e.lastUse = Date()
        if e.retired && e.inUse == 0 { e.session.close(); retiring.removeAll { $0 === e } }
    }

    private func retire(_ e: Entry) {
        e.retired = true
        if e.inUse == 0 { e.session.close() } else { retiring.append(e) }
    }

    /// Closes sessions nobody has used for `seconds`.
    func closeIdle(olderThan seconds: TimeInterval) {
        let now = Date()
        for (id, e) in entries where e.inUse == 0 && now.timeIntervalSince(e.lastUse) > seconds {
            entries[id] = nil
            e.session.close()
        }
    }

    func closeAll() {
        for e in entries.values { retire(e) }
        entries = [:]
    }

    /// For quitting: closes every session now, in use or not, and returns them so the caller can wait for their
    /// queues to run the close (`DBSession.waitUntilClosed`).
    func closeAllNow() -> [DBSession] {
        let all = Array(entries.values) + retiring
        entries = [:]
        retiring = []
        for e in all { e.retired = true; e.session.close() }
        return all.map(\.session)
    }

    var openCount: Int { entries.count }
}
