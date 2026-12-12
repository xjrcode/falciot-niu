import AppKit

/// Screenshot scenes of the security settings and messages, with invented names only.
///
/// Views:
/// - editor-tls, editor-tls-insecure, editor-tls-off: a PostgreSQL connection with TLS on and the certificate checked,
///   with "Don't check the certificate (insecure)" on, and with TLS off (where that option is not shown).
/// - failed-tls: the error of a connection whose server certificate is not trusted, from a real handshake with the
///   self-signed server of NIU_TLS_PG_URL (only its host and port are shown).
/// - password-held: the password sheet when the saved password was held back because the connection's server
///   changed after it was saved (the connection file is edited on disk, as a synced folder would bring it).
/// - restore-commands: the restore sheet once the file was found to hold psql client commands.
extension ScreenshotRunner {
    static let securityViews: Set<String> = ["editor-tls", "editor-tls-insecure", "editor-tls-off", "failed-tls", "password-held", "restore-commands"]

    static func securityScene(app: AppDelegate, view: String) {
        let main = app.main
        switch view {
        case "editor-tls", "editor-tls-insecure", "editor-tls-off":
            var c = ConnectionConfig()
            c.name = "Billing"
            c.kind = .postgres
            c.group = "Shop"
            c.tag = .production
            c.port = DBKind.postgres.defaultPort
            c.host = "db.billing.example.com"
            c.user = "billing"
            c.database = "billing"
            c.useTLS = view != "editor-tls-off"
            c.tlsSkipVerify = view == "editor-tls-insecure"
            main.sheet = .editor(c, isNew: false)
        case "failed-tls":
            let env = ProcessInfo.processInfo.environment
            guard let text = env["NIU_TLS_PG_URL"], let u = URLComponents(string: text), let host = u.host else {
                print("screenshot: failed-tls needs NIU_TLS_PG_URL (a PostgreSQL server with a self-signed certificate)"); return
            }
            var c = ConnectionConfig()
            c.name = "Billing"
            c.kind = .postgres
            c.tag = .staging
            c.host = host
            c.port = u.port ?? DBKind.postgres.defaultPort
            c.user = u.user?.removingPercentEncoding ?? ""
            c.database = String(u.path.dropFirst())
            c.useTLS = true
            app.store.upsert(c)
            main.resort()
            main.sidebarSelection = .connection(c.id)
            main.connect(c, password: u.password?.removingPercentEncoding ?? "", sshPassword: nil, save: false)
        case "password-held":
            var c = ConnectionConfig()
            c.name = "Billing"
            c.kind = .postgres
            c.tag = .production
            c.group = "Shop"
            c.port = DBKind.postgres.defaultPort
            c.host = "db-old.billing.example.com"
            c.user = "billing"
            c.database = "billing"
            c.password = "demo-not-a-real-password"
            app.store.upsert(c)
            // The file changes on disk (another Mac, a synced folder): the same connection now goes to another host.
            let fm = FileManager.default
            let files = (try? fm.contentsOfDirectory(at: app.store.folder, includingPropertiesForKeys: nil)) ?? []
            var moved = false
            for f in files where ["yaml", "yml"].contains(f.pathExtension.lowercased()) {
                guard let text = try? String(contentsOf: f, encoding: .utf8),
                      text.localizedCaseInsensitiveContains(c.id.uuidString), text.contains(c.host) else { continue }
                try? text.replacingOccurrences(of: c.host, with: "db.billing.example.com").write(to: f, atomically: true, encoding: .utf8)
                moved = true
            }
            if !moved { print("screenshot: password-held found no connection file to change") }
            app.store.load()
            main.resort()
            main.sidebarSelection = .connection(c.id)
            main.connect(c.id)
        case "restore-commands":
            connectDemoSQLite(app)
            let ready = { main.selectedWorkspace.map { $0.state == .ready && !$0.items.isEmpty } ?? false }
            after(ready) { restoreCommandsScene(app: app) }
        default:
            break
        }
    }

    private static func connectDemoSQLite(_ app: AppDelegate) {
        guard let d = app.store.connections.first(where: { $0.kind == .sqlite }) else { return }
        app.main.connect(d.id)
        app.main.sidebarSelection = .connection(d.id)
    }

    /// An invented SQL file with four psql client commands among ordinary statements.
    static let clientCommandsSample = """
    -- Export from the supplier's tool
    SET client_encoding = 'UTF8';
    \\! sh -c 'echo setup'
    CREATE TABLE proveidors (id integer PRIMARY KEY, nom text NOT NULL);
    INSERT INTO proveidors VALUES (1, 'Ferreteria Sants'), (2, 'Paperera del Port');
    \\o /tmp/botiga-proveidors.txt
    SELECT * FROM proveidors;
    \\copy proveidors TO '/tmp/proveidors.csv' CSV
    CREATE TABLE comandes_proveidor (id integer PRIMARY KEY, proveidor integer REFERENCES proveidors, total numeric(10,2));
    \\connect informes app other-host.example.com
    INSERT INTO comandes_proveidor VALUES (1, 1, 129.90);
    """

    /// The restore sheet as it stands after Restore… found psql commands in an invented file: the list, and the two
    /// answers (Cancel is the default).
    private static func restoreCommandsScene(app: AppDelegate) {
        var c = ConnectionConfig()
        c.name = "Botiga"
        c.kind = .postgres
        c.tag = .staging
        c.host = "db.botiga.example"
        c.port = 5432
        c.user = "app"
        c.database = "botiga_proves"
        let b = BackupController(mode: .restore, config: c, databases: ["botiga", "botiga_proves", "informes"],
                                 database: "botiga_proves", toolFolder: "", workspace: nil)
        b.screenshot = true
        b.toolsSearched = true
        b.serverMajor = 18
        // The file is scanned for psql runs: the official tool, as found on a Mac with Homebrew's libpq.
        b.tools = [DumpTools.Found(tool: .psql, path: "/opt/homebrew/opt/libpq/bin/psql", version: "18.1", major: 18, mariaDB: false)]
        b.engine = .tool
        b.file = URL(fileURLWithPath: "/Volumes/Demo/Documents/botiga-export-proveidor.sql")
        b.fileKind = .foreignSQL
        b.fileSize = 2_318_406
        b.inspection = BackupInspect.Target(tables: 0, views: 0, others: 0, names: [])
        // What the scanner itself reports for an invented file: the list is never written by hand.
        b.clientCommands = PsqlScan.scan(text: clientCommandsSample).findings
        app.main.sheet = .backup(b)
    }
}
