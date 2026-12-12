import AppKit

/// `sidebar-long-names`: connections and a group whose names do not fit the sidebar, with the demo database open
/// (its tables and views below), to see how each kind of row shortens a long name. Invented names only.
extension ScreenshotRunner {
    static func sidebarLongNamesScene(app: AppDelegate) {
        let rows: [(String, DBKind, EnvTag, String)] = [
            ("Shop (Mongo replica, eu-west-1)", .mongo, .staging, "Logistics and warehouse operations"),
            ("Warehouse reporting (read-only replica)", .postgres, .production, "Logistics and warehouse operations"),
            ("Invoices", .mysql, .production, "Logistics and warehouse operations"),
        ]
        for (name, kind, tag, group) in rows {
            var c = ConnectionConfig()
            c.name = name; c.kind = kind; c.tag = tag; c.group = group
            c.host = "db.example.internal"; c.port = kind.defaultPort; c.user = "app"
            app.store.upsert(c)
        }
        app.main.resort()
        if let d = app.store.connections.first(where: { $0.kind == .sqlite }) {
            app.main.connect(d.id)
            app.main.sidebarSelection = .connection(d.id)
        }
    }
}
