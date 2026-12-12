import Foundation

/// Connecting a SAVED connection the way the window does (editor Save/Connect, double-click, Try Again), with no
/// server: what reaches the session after saving and reading the connection back from disk (secrets included), for
/// both MongoDB connection-string forms, with and without SSH; that a failed connection is reopened with the
/// connection as saved now (never a stale copy held by the failed session); how a failed one is listed; and the
/// message of a connection the SSH server could not open. Every session is closed before it can reach the network.
@MainActor
enum SelfTestConnectFlow {
    static func run(_ check: (Bool, String) -> Void) {
        let cluster = "cluster-flow.db.example.test"
        let resolver = MongoResolver(srv: { name in
            name == "_mongodb._tcp." + cluster ? [("m1.db.example.test.", 27017), ("m2.db.example.test", 27018)] : []
        }, txt: { _ in ["authSource=admin"] })
        let store = ConnectionStore()
        defer { for c in store.connections where c.name.hasPrefix("flow ") { store.remove(c) } }

        let srvURI = "mongodb+srv://flowuser:flow-PW-1@\(cluster)/app?ssl=true&authSource=admin"
        let stdURI = "mongodb://flowuser:flow-PW-2@h1.db.example.test:27017,h2.db.example.test:27018/app?replicaSet=rs0"
        for (form, uri) in [("srv", srvURI), ("standard", stdURI)] {
            for ssh in [false, true] {
                var c = ConnectionConfig()
                c.name = "flow \(form) \(ssh ? "ssh" : "direct")"; c.kind = .mongo; c.port = 27017
                c.options["mongo.uri"] = uri
                // No SSH user: ssh's own config decides, so no SSH password is asked for.
                if ssh { c.ssh = SSHConfig(enabled: true, host: "bastion.example.test") }
                let what = "connect flow (\(form), \(ssh ? "SSH" : "direct"))"

                // Editor → Connect: saved, then connected from the store.
                let main = MainModel(store: store)
                main.save(c, connect: true)
                inspect(main, c, uri: uri, resolver: resolver, what + ": Connect from the editor", check)

                // Read back from disk (the secrets file supplies the connection string) and connected as a double-click does.
                let reloaded = ConnectionStore()
                check(reloaded.connections.first { $0.id == c.id }?.opt("mongo.uri") == uri, what + ": the connection string is read back from the secrets")
                let again = MainModel(store: reloaded)
                again.primaryAction(.connection(c.id))
                inspect(again, c, uri: uri, resolver: resolver, what + ": double-click on the saved connection", check)
            }
        }
        stale(srvURI, check)
    }

    /// A connection that failed (the string pasted into the Host field), edited and connected again: the new session
    /// is built from the edited, saved connection, not from the failed one's copy.
    private static func stale(_ uri: String, _ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        var c = ConnectionConfig()
        c.name = "flow stale"; c.kind = .mongo; c.port = 27017
        c.host = "mongodb+srv://cluster-flow.db.example.test"
        c.ssh = SSHConfig(enabled: true, host: "bastion.example.test")
        let main = MainModel(store: store)
        main.save(c, connect: true)
        guard let failed = main.workspaces[c.id] else { check(false, "stale: a session is opened"); return }
        failed.session.close()
        _ = SelfTestForeignKeys.spin(5) { if case .failed = failed.state { return true }; return false }
        check({ if case .failed = failed.state { return true }; return false }(), "stale: the first attempt fails")

        var edited = c
        edited.host = "127.0.0.1"; edited.options["mongo.uri"] = uri
        main.save(edited, connect: true)
        let ws = main.workspaces[c.id]
        check(ws != nil && ws !== failed && ws?.session.mongo?.config.opt("mongo.uri") == uri,
              "stale: Connect after editing a failed connection opens a new session with the edited connection")
        check(main.isLive(c.id), "stale: the new attempt is listed as an open session")
        ws?.session.close()
        if let ws { _ = SelfTestForeignKeys.spin(5) { if case .failed = ws.state { return true }; return false } }
        check(!main.isLive(c.id) && main.workspaces[c.id] != nil,
              "stale: a failed connection is not listed under Connected, and its failed screen stays reachable")
        let groups = SidebarGrouping.sections(store.connections, connected: { main.isLive($0) }, shown: { $0.id == c.id })
        check(groups.map(\.key) == [c.tag.rawValue], "stale: the sidebar lists it in its environment (\(groups.map(\.key)))")

        // Try Again after an edit saved meanwhile: the new session has the edit.
        var later = edited
        later.options["mongo.uri"] = uri.replacingOccurrences(of: "/app?", with: "/other?")
        store.upsert(later)
        main.retry(c.id)
        let retried = main.workspaces[c.id]
        check(retried != nil && retried !== ws && retried?.session.mongo?.config.opt("mongo.uri") == later.opt("mongo.uri"),
              "stale: Try Again uses the connection as saved now")
        retried?.session.close()
        main.disconnect(c.id)
        store.remove(later)

        // The editor moves a connection string pasted into the Host field to the connection string field.
        var pasted = ConnectionConfig(); pasted.kind = .mongo; pasted.host = " " + uri + " "
        let moved = ConnectionEditor.movingConnectionString(pasted)
        check(moved.opt("mongo.uri") == uri && moved.host == "127.0.0.1", "editor: a connection string typed as the host goes to its own field")
        var both = pasted; both.options["mongo.uri"] = "mongodb://h1.example.test/app"
        check(ConnectionEditor.movingConnectionString(both).opt("mongo.uri") == "mongodb://h1.example.test/app",
              "editor: a connection string already set is kept")
        var pg = ConnectionConfig(); pg.kind = .postgres; pg.host = "mongodb://x"
        check(ConnectionEditor.movingConnectionString(pg).host == "mongodb://x", "editor: other kinds are left alone")
        messages(check)
    }

    /// The failure of a connection the SSH server couldn't open, in Catalan: one message, ssh's reason once, nothing
    /// left in English.
    private static func messages(_ check: (Bool, String) -> Void) {
        let before = Localization.language
        Localization.use("ca")
        defer { Localization.use(before) }
        let reason = "connect failed: Name or service not known"
        let socket = String(format: L("Can't reach %@ through the SSH tunnel (%@)"), "m1.db.example.test:27017", reason)
        let text = DBSession.forwardFailure(sshHost: "bastion.example.test", target: "m1.db.example.test:27017", forward: reason,
                                            mongo: true, driverError: socket)
        check(text.components(separatedBy: reason).count == 2 && !text.contains("through the SSH tunnel") && !text.contains("couldn't reach")
              && text.contains("A través d'SSH"), "ssh failure: said once, in the app's language (\(text.prefix(90))…)")
        let other = DBSession.forwardFailure(sshHost: "b", target: "t:1", forward: reason, mongo: false, driverError: "TLS handshake failed")
        check(other.hasSuffix("\nTLS handshake failed"), "ssh failure: a driver error that says something else is kept")
    }

    /// The session the window opened for `c`: built from the saved connection, its MongoDB plan the connection
    /// string's (SRV looked up here), the SSH forward pointed at a host, never at the string. Closed at once.
    private static func inspect(_ main: MainModel, _ c: ConnectionConfig, uri: String, resolver: MongoResolver, _ what: String,
                                _ check: (Bool, String) -> Void) {
        guard let ws = main.workspaces[c.id] else { check(false, what + ": a session is opened"); return }
        ws.session.close()
        let cfg = ws.session.mongo?.config
        check(cfg?.opt("mongo.uri") == uri, what + ": the driver gets the saved connection string")
        let hosts = (cfg.flatMap { try? MongoDriver.plan($0, resolver: resolver) })?.hosts.map { "\($0.host):\($0.port)" } ?? []
        check(!hosts.isEmpty && !hosts.contains { $0.contains("://") || $0.contains("@") },
              what + ": the plan's servers are host names (\(hosts))")
        if c.ssh.enabled {
            let target = ws.session.tunnelTarget ?? ""
            check(!target.isEmpty && !target.contains("://") && !target.contains("@"), what + ": the SSH forward names a host (\(target))")
        }
        main.disconnect(c.id)
    }
}
