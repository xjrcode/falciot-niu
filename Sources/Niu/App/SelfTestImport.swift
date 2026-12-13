import Foundation

/// Importing connections from DBeaver (`data-sources.json`) and Studio 3T (a file of connection strings), from files
/// made here with invented hosts, in the shapes the importers read (see `DBeaverImport`, `Studio3TImport`): what is
/// mapped, what is skipped and reported, what is never kept (passwords), files that are not of the kind, and a file
/// too large. Part of `--selftest`; no network, no other app's files.
enum SelfTestImport {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let before = Localization.language
        Localization.use("en")
        defer { Localization.use(before) }
        dbeaver(check)
        dbeaverTolerance(check)
        studio3T(check)
        studio3TTolerance(check)
        files(root, check)
        report(check)
        login(check)
    }

    // MARK: DBeaver

    static let dbeaverFile = #"""
    {
      "folders": { "Shop": {}, "Shop/EU": { "description": "invented" } },
      "connections": {
        "postgres-jdbc-18f0a1b2c3d-1a2b3c4d5e6f7a8b": {
          "provider": "postgresql", "driver": "postgres-jdbc", "name": "Orders EU", "save-password": true, "folder": "Shop/EU",
          "configuration": {
            "host": "db.eu.example.com", "port": "6432", "database": "orders", "url": "jdbc:postgresql://db.eu.example.com:6432/orders",
            "configurationType": "MANUAL", "type": "prod", "auth-model": "native", "password": "never-read",
            "handlers": {
              "ssh_tunnel": { "type": "TUNNEL", "enabled": true, "save-password": true,
                "properties": { "host": "bastion.example.com", "port": 2222, "authType": "PUBLIC_KEY", "keyPath": "/Users/someone/.ssh/id_invented", "implementation": "sshj", "password": "never-read" } },
              "postgre_ssl": { "type": "CONFIG", "enabled": true, "properties": { "sslMode": "verify-full" } }
            }
          }
        },
        "mysql8-1": { "provider": "mysql", "driver": "mysql8", "name": "Legacy", "folder": "Shop",
          "configuration": { "host": "mysql.example.com", "port": 3307, "database": "legacy", "user": "reader", "type": "dev",
            "handlers": { "mysql_ssl": { "enabled": true, "properties": { "ssl.mode": "prefer" } } } } },
        "mariaDB-1": { "provider": "mysql", "driver": "mariaDB", "name": "Maria", "configuration": { "url": "jdbc:mariadb://maria.example.com:3310/cms", "configurationType": "URL", "type": "test" } },
        "mssql-1": { "provider": "sqlserver", "driver": "microsoft", "name": "Ledger",
          "configuration": { "url": "jdbc:sqlserver://sql.example.com:1444;databaseName=ledger;encrypt=true", "properties": { "encrypt": "true" }, "type": "my-own" } },
        "sqlite_jdbc-1": { "provider": "sqlite", "driver": "sqlite_jdbc", "name": "Local file",
          "configuration": { "database": "/Users/someone/invented.db", "url": "jdbc:sqlite:/Users/someone/invented.db" } },
        "bq-1": { "provider": "bigquery", "driver": "google_bigquery_jdbc", "name": "Warehouse", "configuration": { "host": "https://www.googleapis.com/bigquery/v2", "port": "443", "database": "invented-project" } },
        "oracle-1": { "provider": "oracle", "driver": "oracle_thin", "name": "Old ERP", "configuration": { "host": "erp.example.com" } },
        "redshift-1": { "provider": "postgresql", "driver": "postgres-redshift-jdbc", "name": "Redshift", "configuration": { "host": "rs.example.com" } },
        "broken-1": "not an object"
      }
    }
    """#

    private static func dbeaver(_ check: (Bool, String) -> Void) {
        guard let r = try? DBeaverImport.read(Data(dbeaverFile.utf8)) else { check(false, "dbeaver: the invented data-sources.json reads"); return }
        func c(_ name: String) -> ConnectionConfig? { r.connections.first { $0.name == name } }
        check(r.connections.map(\.name) == ["Ledger", "Legacy", "Local file", "Maria", "Orders EU", "Warehouse"]
              && r.unsupported == ["oracle (oracle_thin)": 1, "postgresql (postgres-redshift-jdbc)": 1] && r.unreadable == ["broken-1"],
              "dbeaver: six connections read in name order; Oracle and Redshift skipped and named; an entry that is not an object reported (\(r.connections.map(\.name)), \(r.unsupported), \(r.unreadable))")
        let pg = c("Orders EU")
        check(pg?.kind == .postgres && pg?.host == "db.eu.example.com" && pg?.port == 6432 && pg?.database == "orders" && pg?.group == "Shop/EU"
              && pg?.tag == .production && pg?.useTLS == true && pg?.tlsSkipVerify == false && pg?.password == "" && pg?.user == ""
              && pg?.ssh == SSHConfig(enabled: true, host: "bastion.example.com", port: 2222, user: "", password: "", useKey: true, keyPath: "/Users/someone/.ssh/id_invented"),
              "dbeaver: PostgreSQL host, port (a string), database, folder as group, prod as Production, an enabled SSL handler as TLS (checked), the SSH tunnel with its key, no password anywhere")
        let my = c("Legacy")
        check(my?.kind == .mysql && my?.port == 3307 && my?.user == "reader" && my?.tag == .development && my?.useTLS == false && my?.group == "Shop" && my?.ssh.enabled == false,
              "dbeaver: MySQL with a port as a number, an older file's user kept, dev as Development, an SSL mode that may go without TLS left off")
        let maria = c("Maria"), ms = c("Ledger")
        check(maria?.kind == .mariadb && maria?.host == "maria.example.com" && maria?.port == 3310 && maria?.database == "cms" && maria?.tag == .testing
              && ms?.kind == .sqlserver && ms?.host == "sql.example.com" && ms?.port == 1444 && ms?.database == "ledger" && ms?.useTLS == true && ms?.tag == .local,
              "dbeaver: MariaDB's driver under the MySQL provider; a connection saved as a URL gives host, port and database (SQL Server's databaseName too); encrypt=true is TLS; a type of the person's own is Local")
        let file = c("Local file"), bq = c("Warehouse")
        check(file?.kind == .sqlite && file?.filePath == "/Users/someone/invented.db" && file?.host == ""
              && bq?.kind == .bigquery && bq?.options["bigquery.project"] == "invented-project" && bq?.host == "",
              "dbeaver: SQLite's file path is copied as text (not opened), BigQuery's database field is its project")
        let again = try? DBeaverImport.read(Data(dbeaverFile.utf8))
        check(again?.connections.map(\.id) == r.connections.map(\.id) && Set(r.connections.map(\.id)).count == r.connections.count
              && pg?.id == ConnectionImport.stableID(.dbeaver, "postgres-jdbc-18f0a1b2c3d-1a2b3c4d5e6f7a8b") && pg?.id != ConnectionImport.stableID(.studio3T, "postgres-jdbc-18f0a1b2c3d-1a2b3c4d5e6f7a8b"),
              "dbeaver: each connection's id comes from its DBeaver id, the same every time (importing again updates it)")
        check(r.withoutUser == 3 && r.overSSH == 1, "dbeaver: connections without a user name (kept by DBeaver with the password) are counted for the report (\(r.withoutUser))")
    }

    private static func dbeaverTolerance(_ check: (Bool, String) -> Void) {
        func error(_ s: String) -> String {
            do { _ = try DBeaverImport.read(Data(s.utf8)); return "" } catch { return error.localizedDescription }
        }
        let minimal = try? DBeaverImport.read(Data(#"{"connections":{"x":{"provider":"postgresql"}},"extra":[1,2]}"#.utf8))
        let odd = try? DBeaverImport.read(Data(#"{"connections":{"y":{"provider":"mysql","name":7,"configuration":{"port":"99999","host":["a"],"handlers":{"ssh_tunnel":"on"}}}}}"#.utf8))
        check(minimal?.connections.first.map { $0.host == "127.0.0.1" && $0.port == 5432 && $0.name == "x" && $0.kind == .postgres } == true
              && odd?.connections.first.map { $0.port == 3306 && $0.host == "127.0.0.1" && $0.name == "7" && !$0.ssh.enabled } == true,
              "dbeaver: missing keys take the defaults (host 127.0.0.1, the engine's port, the id as name); unknown keys and values of another type are ignored")
        check(error("not json").contains("not JSON") && error(#"{"folders":{}}"#).contains("no connections") && error("[1]").contains("not JSON")
              && error(#"{"connections":[]}"#).contains("no connections"),
              "dbeaver: a file that is not JSON, or JSON without connections, is refused with a clear message")
        let empty = try? DBeaverImport.read(Data(#"{"connections":{}}"#.utf8))
        check(empty?.connections.isEmpty == true, "dbeaver: a workspace without connections imports nothing, without an error")
        let jdbc = JDBCAddress("jdbc:postgresql://u:p@[::1]:5433/app?ssl=true"), bad = JDBCAddress("nonsense")
        check(jdbc.host == "[::1]" && jdbc.port == 5433 && jdbc.database == "app" && bad.host == nil && bad.database == nil,
              "dbeaver: a JDBC URL gives host, port and database, never its user and password")
    }

    // MARK: Studio 3T

    static let studio3TFile = """
    # Invented connections, as exported to a file
    mongodb://reader:s3cret-invented@mongo1.example.com:27018/shop?authSource=admin&replicaSet=rs0&3t.uriVersion=3&3t.connection.name=Shop+replica&3t.sshPassword=nope&tlsCertificateKeyFilePassword=nope
    Analytics: mongodb+srv://analyst@cluster0.example.com/stats?retryWrites=true&appName=Analytics
    mongodb://localhost
    this line is not a connection
    mongodb://mongo2.example.com:notaport/
    mongodb://reader:s3cret-invented@mongo1.example.com:27018/shop?authSource=admin&replicaSet=rs0&3t.uriVersion=3&3t.connection.name=Shop+replica&3t.sshPassword=nope&tlsCertificateKeyFilePassword=nope
    """

    private static func studio3T(_ check: (Bool, String) -> Void) {
        guard let r = try? Studio3TImport.read(Data(studio3TFile.utf8)) else { check(false, "studio 3t: the invented file reads"); return }
        let names = r.connections.map(\.name)
        check(names == ["Shop replica", "Analytics", "localhost"] && r.unreadable == ["line 5", "line 6"] && r.passwordsLeftOut == 1 && r.passwordsImported == 1,
              "studio 3t: three connections (a repeated line is one), named by 3t.connection.name, the text before the string, or the host; lines that are no connection string reported by number (\(names), \(r.unreadable))")
        let shop = r.connections.first, srv = r.connections.dropFirst().first, local = r.connections.last
        let stored = r.connections.map { $0.options["mongo.uri"] ?? "" }
        check(stored.allSatisfy { !$0.contains("s3cret") && !$0.contains("nope") && !$0.contains("@") && !$0.lowercased().contains("password") && !$0.contains("3t.") }
              && r.connections.map(\.password) == ["s3cret-invented", "", ""] && !r.connections.contains { $0.ssh.password != "" },
              "studio 3t: the string's own password goes to the password field and nowhere else (out of the stored string; Studio 3T's own options and password options dropped)")
        check(shop?.options["mongo.uri"] == "mongodb://mongo1.example.com:27018/shop?authSource=admin&replicaSet=rs0" && shop?.user == "reader"
              && shop?.kind == .mongo && shop?.database == "shop" && shop?.host == "mongo1.example.com" && shop?.port == 27018,
              "studio 3t: the string is kept without its credentials, its other options as written; the user goes to the user field")
        let plan = shop.flatMap { try? MongoDriver.plan($0) }
        check(plan?.user == "reader" && plan?.password == "s3cret-invented" && plan?.replicaSet == "rs0" && plan?.authSource == "admin"
              && (srv.flatMap { try? MongoDriver.plan($0) })?.password == nil,
              "studio 3t: the stored connection plans with the user and password fields and the string's options; a string without a password has none (it is asked for)")
        check(srv?.options["mongo.uri"] == "mongodb+srv://cluster0.example.com/stats?retryWrites=true&appName=Analytics" && srv?.user == "analyst"
              && srv?.useTLS == true && local?.options["mongo.uri"] == "mongodb://localhost" && local?.user == "",
              "studio 3t: mongodb+srv:// is kept as such (TLS, as the scheme implies); a string without a user stays without one")
        let again = try? Studio3TImport.read(Data(studio3TFile.utf8))
        check(again?.connections.map(\.id) == r.connections.map(\.id), "studio 3t: the same file gives the same ids (importing again updates)")
    }

    private static func studio3TTolerance(_ check: (Bool, String) -> Void) {
        func error(_ s: String) -> String {
            do { _ = try Studio3TImport.read(Data(s.utf8)); return "" } catch { return error.localizedDescription }
        }
        check(error(#"{"connections":[]}"#).contains("URI file") && error("hello\nworld").contains("no MongoDB connection strings")
              && error("").contains("no MongoDB connection strings"),
              "studio 3t: JSON, or text without a connection string, is refused with a clear message")
        let binary = (try? Studio3TImport.read(Data([0xFF, 0xFE, 0x00, 0x41]))) == nil
        let crlf = try? Studio3TImport.read(Data("\u{FEFF}Main = \"mongodb://h1.example.com\"\r\n\tSecond\tMONGODB://h2.example.com:27019\r\n".utf8))
        check(binary && crlf?.connections.map(\.name) == ["Main", "Second"] && crlf?.connections.last?.options["mongo.uri"] == "mongodb://h2.example.com:27019",
              "studio 3t: a binary file is refused; a byte-order mark, Windows line ends, quotes, tabs, \"=\" and an upper-case scheme are read")
        let token = Studio3TImport.sanitized("mongodb://u:p@h/?authMechanism=MONGODB-AWS&authMechanismProperties=AWS_SESSION_TOKEN:abc&w=1")
        check(token == "mongodb://h/?authMechanism=MONGODB-AWS&w=1", "studio 3t: authMechanismProperties carrying a token is dropped (\(token))")
    }

    // MARK: files

    @MainActor
    private static func files(_ root: URL, _ check: (Bool, String) -> Void) {
        let dir = root.appendingPathComponent("import-files", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ok = dir.appendingPathComponent("data-sources.json")
        try? Data(dbeaverFile.utf8).write(to: ok)
        let big = dir.appendingPathComponent("big.uri")
        FileManager.default.createFile(atPath: big.path, contents: Data(count: ConnectionImport.maxFileBytes + 1))
        func error(_ u: URL) -> String {
            do { _ = try ConnectionImport.readPicked(u); return "" } catch { return error.localizedDescription }
        }
        check((try? ConnectionImport.readPicked(ok))?.count == dbeaverFile.utf8.count && error(big).contains("too large")
              && !error(dir).isEmpty && !error(URL(string: "https://example.com/data-sources.json")!).isEmpty
              && !error(dir.appendingPathComponent("missing.json")).isEmpty,
              "import files: the picked file is read; one over \(ConnectionImport.maxFileBytes / 1024 / 1024) MB, a folder, a web address and a missing file are refused")
    }

    // MARK: the banner

    @MainActor
    private static func report(_ check: (Bool, String) -> Void) {
        var r = ConnectionImport.Result()
        r.passwordsLeftOut = 2
        r.passwordsImported = 3
        r.unreadable = ["line 5"]
        r.unsupported = ["oracle (oracle_thin)": 1]
        let text = MainModel.importReport(.studio3T, r, added: 3, updated: 1)
        check(text.hasPrefix("Import from Studio 3T: 3 added, 1 updated.") && text.contains("2 connection strings had a certificate or SSH password among their options: it was left out.") && text.contains("3 passwords came in the file and are kept encrypted")
              && MainModel.importReport(.studio3T, ConnectionImport.Result(), added: 1, updated: 0).contains("The file had no passwords")
              && MainModel.importReport(.dbeaver, ConnectionImport.Result(), added: 1, updated: 0).contains("Passwords are not imported")
              && text.contains("Not read: line 5.") && text.contains("1 × oracle (oracle_thin)") && text.contains("asks for it the first time")
              && MainModel.importReport(.tablePlus, ConnectionImport.Result(), added: 1, updated: 0).hasPrefix("Import from TablePlus: 1 added, 0 updated."),
              "import: the banner says what was added and updated, that passwords were not imported or were left out, and what was skipped or not read")
    }

    // MARK: asking for the password

    @MainActor
    private static func login(_ check: (Bool, String) -> Void) {
        var withUser = ConnectionConfig(); withUser.kind = .mongo; withUser.options["mongo.uri"] = "mongodb://u:p@h.example.com/"
        var bare = ConnectionConfig(); bare.kind = .mongo; bare.options["mongo.uri"] = "mongodb+srv://cluster0.example.com/"; bare.user = "analyst"
        var broken = ConnectionConfig(); broken.kind = .mongo; broken.options["mongo.uri"] = "nonsense"
        var fields = ConnectionConfig(); fields.kind = .mongo
        var file = ConnectionConfig(); file.kind = .sqlite
        var pg = ConnectionConfig(); pg.kind = .postgres
        check(!MainModel.asksForLogin(withUser) && MainModel.asksForLogin(bare) && !MainModel.asksForLogin(broken) && MainModel.asksForLogin(fields)
              && !MainModel.asksForLogin(file) && MainModel.asksForLogin(pg),
              "import: a MongoDB connection string without a user of its own (as imported) signs in with the user field, so its password is asked for; one with a user, or one that does not parse, as before")
    }
}
