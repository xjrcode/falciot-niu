import Foundation

/// `--selftest`: checks the parts that need no window and no server, in a folder of its own. Exit code = failures.
enum SelfTest {
    @MainActor
    static func run() -> Int32 {
        var failures: Int32 = 0
        func check(_ ok: Bool, _ what: String) { print((ok ? "OK   " : "FAIL ") + what); if !ok { failures += 1 } }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("niu-selftest-\(getpid())", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        Paths.profile = root.appendingPathComponent("profile", isDirectory: true)
        // NIU_SELFTEST_ONLY=drivers: the connectors alone, optionally against the test servers.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "drivers" {
            SelfTestDrivers.run(root, check)
            SelfTestMultiDB.bigQuery(check)
            SelfTestTLS.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=robust: hostile input alone (SelfTestRobustness).
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "bench" {
            SelfTestBench.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "robust" {
            SelfTestRobustness.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=globalsql: Global SQL's parser, values and local database alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "globalsql" {
            SelfTestGlobalSQL.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "bigresult" {
            SelfTestBigResult.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=summary: the summaries behind the Pivot and Chart views alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "summary" {
            SelfTestSummary.run(check)
            SelfTestSummary.nested(check)
            SelfTestSummary.sizes(check)
            SelfTestSummary.background(check)
            SelfTestSummary.pivotOrder(check)
            SelfTestSummary.tableFilter(check)
            SelfTestSummary.chartOrder(check)
            SelfTestSummary.chartNames(check)
            SelfTestSummary.seriesColours(check)
            SelfTestSummary.pieSlice(check)
            SelfTestSummary.server(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=schemamap: the Schema Map's graph, paths, JOINs and layout, and a map on a temporary SQLite file.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "schemamap" {
            SelfTestSchemaGraph.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=sqlhistory: Change History of hand-written SQL (query tabs, MCP), against a temporary SQLite file.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "sqlhistory" {
            SelfTestSQLHistory.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=rowpanel: the Row panel's checks that need no window, alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "rowpanel" {
            SelfTestRowPanel.offScreen(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=grid: the grid's checks alone (a quick run while working on the grid).
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "grid" {
            SelfTestGrid.run(check)
            SelfTestGridMarkWidths.run(check)
            SelfTestPerformanceReport.run(check)
            SelfTestMongoShellAssist.sorting(check)
            SelfTestMongoShellAssist.objectIdDates(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=completion: what the filters and the editors offer, alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "completion" {
            SelfTestValues.run(check)
            SelfTestMongoQueryBuilder.run(check)
            SelfTestFilterWords.run(check)
            SelfTestMongoShellAssist.run(check)
            SelfTestEditorCompletion.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=colours: the colours of JSON, code and values alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "colours" {
            SelfTestJSONColors.run(check)
            SelfTestMongoStaging.run(check)
            SelfTestValues.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=bc: the Business Central connection alone (a loopback fake server).
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "bc" {
            SelfTestBusinessCentral.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=updates: the updater's checks alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "updates" {
            SelfTestUpdates.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=strings: the lookups of SwiftUI texts alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "tabs" {
            SelfTestTabs.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "strings" {
            SelfTestLocalization.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=csvwrite: CSV tables written to their files alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "csvwrite" {
            SelfTestCSVWrite.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=openfile: files opened from outside alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "openfile" {
            SelfTestOpenFile.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=header: a table tab's sections in its header alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "header" {
            SelfTestHeaderSections.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=chrome: the chrome surface alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "chrome" {
            SelfTestChromeSurface.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=rowpanel: the Row panel's fields alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "rowpanel" {
            SelfTestRowPanel.run(root, check)
            SelfTestRowPanelLinks.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=filtercolumns: the column order and choice alone (filter row, Row panel, grid).
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "filtercolumns" {
            SelfTestFilterColumns.run(root, check)
            SelfTestGridColumns.run(root, check)
            SelfTestTableFilterMemory.run(root, check)
            SelfTestTableSortMemory.run(root, check)
            SelfTestColumnOrder.run(root, check)
            SelfTestGridValueFilter.run(root, check)
            SelfTestGridMarkWidths.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=fonts: the two font settings alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "fonts" {
            SelfTestFonts.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=import: importing connections from DBeaver and Studio 3T alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "import" {
            SelfTestImport.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=tabmemory: the per-tab view memory alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "tabmemory" {
            SelfTestTabMemory.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=security: the security checks alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "security" {
            try? SecretKey.save("selftest-key-ABCDE-12345")
            SelfTestSecurity.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=mongocopy: Duplicate…, Copy / Paste Collection and Copy _id alone (live with NIU_MONGO_TEST).
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "mongocopy" {
            SelfTestMongoCopy.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=mcpclients: Settings › MCP › Client setup alone (fake clients in a temporary home).
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "mcpclients" {
            SelfTestMCPClients.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=changes: Change History and undo in a table tab alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "changes" {
            try? SecretKey.save("selftest-key-ABCDE-12345")
            SelfTestChangeHistory.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=serveradmin: functions, slots, roles and users alone (live with NIU_MCP_TEST).
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "serveradmin" {
            try? SecretKey.save("selftest-key-ABCDE-12345")
            SelfTestServerAdmin.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=mcp: the MCP server's checks alone (live with NIU_MCP_TEST and the NIU_MCP_*_URL servers).
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "mcp" {
            try? SecretKey.save("selftest-key-ABCDE-12345")
            SelfTestMCP.run(check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        // NIU_SELFTEST_ONLY=sealed: the checks of sealed values alone.
        if ProcessInfo.processInfo.environment["NIU_SELFTEST_ONLY"] == "sealed" {
            SelfTestSealed.run(root, check)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            return failures
        }
        try? SecretKey.save("selftest-key-ABCDE-12345")

        // 1. Team mode: the file has no password, `.secrets` has it encrypted, `.gitignore` leaves it out.
        let store = ConnectionStore()
        let data = store.folder
        var c = ConnectionConfig()
        c.name = "Botiga Producció"; c.kind = .postgres; c.host = "db.example.test"; c.user = "app"; c.database = "shop"
        c.password = "s3cret-Pä55"; c.group = "Clients"; c.tag = .production
        c.ssh = SSHConfig(enabled: true, host: "bastion.example.test", port: 2222, user: "deploy", password: "tunnel-pw", useKey: false, keyPath: "")
        c.options = ["b": "2", "a": "1"]
        store.upsert(c)
        let file = data.appendingPathComponent("botiga-produccio.yaml")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(text.hasPrefix("type: connection.niu\nschema_version: '1.0'"), "connection file with its type first")
        check(!text.contains("s3cret") && !text.contains("tunnel-pw") && !text.contains("password"), "team mode: no password in the file")
        let enc = SecretStore.url(c.id.uuidString, in: data)
        let raw = (try? Data(contentsOf: enc)) ?? Data()
        check(!raw.isEmpty && raw.range(of: Data("s3cret".utf8)) == nil, "secrets file exists and is not readable text")
        check(((try? String(contentsOf: data.appendingPathComponent(".gitignore"), encoding: .utf8)) ?? "").contains(".secrets/"), ".gitignore leaves .secrets out")
        store.upsert(c)
        check((try? String(contentsOf: file, encoding: .utf8)) == text && (try? Data(contentsOf: enc)) == raw, "saving again changes no file")

        let again = ConnectionStore()
        check(again.connections.count == 1 && again.connections.first == c, "loaded back equal, secrets included")

        // 2. Personal mode: the password is in the file, encrypted; the same value gives the same text.
        again.setSeparateSecrets(false)
        let personal = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(personal.contains("password: enc:niu:v1:") && !personal.contains("s3cret"), "personal mode: password encrypted in the file")
        again.setSeparateSecrets(false)
        check((try? String(contentsOf: file, encoding: .utf8)) == personal, "personal mode is stable across saves")
        try? fm.removeItem(at: SecretStore.folder(in: data))
        check(ConnectionStore().connections.first == c, "personal mode: readable without .secrets")

        // 3. Another key: nothing is lost, nothing is sent as if it were the password.
        try? SecretKey.save("another-key-ZZZZZ-99999")
        let other = ConnectionStore()
        // The two values in the file (loading no longer writes a `.secrets` file the connection file does not need).
        check(other.lockedSecrets == 2 && other.connections.first.map { SecretStore.isSealed($0.password) } == true, "other key: secrets counted as locked")
        check((try? String(contentsOf: file, encoding: .utf8)) == personal, "other key: the file is left as it was")
        try? SecretKey.save("selftest-key-ABCDE-12345")
        let back = ConnectionStore()
        check(back.lockedSecrets == 0 && back.connections.first == c, "right key again: everything opens")
        back.setSeparateSecrets(true)
        check(ConnectionStore().connections.first == c, "back to team mode: equal")

        // 4. Removing: file gone from the folder, secrets deleted.
        back.remove(c)
        check(!fm.fileExists(atPath: file.path) && !fm.fileExists(atPath: enc.path), "removed connection leaves no file and no secrets")

        // 5. Import from TablePlus's files (made here, with the keys seen in real ones).
        let tp = root.appendingPathComponent("tp", isDirectory: true)
        try? fm.createDirectory(at: tp, withIntermediateDirectories: true)
        let gid = UUID().uuidString, id1 = UUID().uuidString
        let conns: [[String: Any]] = [
            ["ID": id1, "ConnectionName": "Main", "Driver": "MySQL", "GroupID": gid, "Enviroment": "staging", "DatabaseHost": "10.0.0.5",
             "DatabasePort": "3307", "DatabaseUser": "root", "DatabaseName": "app", "tLSMode": 1, "isOverSSH": 1, "isUsePrivateKey": 1,
             "ServerAddress": "jump.example.test", "ServerPort": "22", "ServerUser": "ops", "ServerPrivateKeyName": "id_ed25519"],
            ["ID": UUID().uuidString, "ConnectionName": "Cache", "Driver": "Redis", "GroupID": "", "Enviroment": "", "DatabaseHost": "", "DatabasePort": ""],
            ["ID": UUID().uuidString, "ConnectionName": "Odd", "Driver": "Cassandra"],
        ]
        let grps: [[String: Any]] = [["ID": gid, "Name": "Work", "GroupID": "", "IsExpaned": true, "items": [String]()]]
        try? PropertyListSerialization.data(fromPropertyList: conns, format: .binary, options: 0).write(to: tp.appendingPathComponent("Connections.plist"))
        try? PropertyListSerialization.data(fromPropertyList: grps, format: .xml, options: 0).write(to: tp.appendingPathComponent("ConnectionGroups.plist"))
        let r = try? TablePlusImport.read(from: tp)
        let m = r?.connections.first
        check(r?.connections.count == 2 && r?.unsupported == ["Cassandra": 1] && r?.overSSH == 1, "import: two read, one unknown driver reported")
        check(m?.kind == .mysql && m?.group == "Work" && m?.tag == .staging && m?.port == 3307 && m?.useTLS == true && m?.id.uuidString == id1
              && m?.ssh.enabled == true && m?.ssh.host == "jump.example.test" && m?.ssh.useKey == true && m?.password == "", "import: fields mapped, no password")
        check(r?.connections.last?.host == "127.0.0.1" && r?.connections.last?.port == 6379, "import: empty host and port get the defaults")
        var mine = m!; mine.password = "kept"
        back.upsert(mine)
        let merged = back.merge(r!.connections)
        check(merged.added == 1 && merged.updated == 1 && back.connections.first { $0.id == mine.id }?.password == "kept", "importing again keeps the password typed here")

        // Each check below starts from a profile of its own, so nothing above leaks into it.
        let mainProfile = Paths.profile
        func freshProfile(_ name: String) -> URL {
            let p = root.appendingPathComponent(name, isDirectory: true)
            Paths.profile = p
            try? fm.createDirectory(at: p, withIntermediateDirectories: true)
            try? SecretKey.save("selftest-key-ABCDE-12345")
            return p
        }

        // T1. Team mode, a file whose password was sealed with a key this Mac does not have: loading leaves it as it is.
        _ = freshProfile("t1")
        try? SecretStore.use(key: "foreign-key-QQQQQ-77777")
        let foreignSealed = (try? SecretStore.sealInline("their-pw", slot: "password")) ?? ""
        try? SecretStore.use(key: "selftest-key-ABCDE-12345")
        let t1Folder = Paths.defaultDataFolder
        try? fm.createDirectory(at: t1Folder, withIntermediateDirectories: true)
        let t1File = t1Folder.appendingPathComponent("theirs.yaml")
        let t1Text = "type: connection.niu\nschema_version: '1.0'\nid: \(UUID().uuidString)\nname: Theirs\nkind: postgres\n"
            + "host: db.example.test\nuser: app\npassword: \(foreignSealed)\n"
        try? t1Text.write(to: t1File, atomically: true, encoding: .utf8)
        let t1Before = try? Data(contentsOf: t1File)
        let t1Store = ConnectionStore()
        check(SecretStore.isSealed(foreignSealed) && (try? Data(contentsOf: t1File)) == t1Before && t1Store.lockedSecrets == 1,
              "T1 team mode: a password sealed with another key stays in its file, byte for byte")

        // T2. A new key: what the old one opened is written again with the new one, nothing ends up locked.
        _ = freshProfile("t2")
        let t2Store = ConnectionStore()
        var t2 = ConnectionConfig()
        t2.name = "Rekeyed"; t2.kind = .postgres; t2.host = "db.example.test"; t2.user = "app"; t2.password = "rekey-pw-1"
        t2Store.upsert(t2)
        let t2Previous = SecretKey.file.deletingLastPathComponent().appendingPathComponent("secrets.key.previous")
        do { try t2Store.setSecretKey("brand-new-key-NNNNN-55555") } catch { check(false, "T2 setSecretKey threw: \(error)") }
        let t2Fresh = ConnectionStore()
        check(t2Fresh.lockedSecrets == 0 && t2Fresh.connections.first?.password == "rekey-pw-1",
              "T2 new key: the password opens with it (locked \(t2Fresh.lockedSecrets))")
        check(!fm.fileExists(atPath: t2Previous.path), "T2 new key: the previous key is removed once everything is rewritten")

        // T3. settings.json with one field of the wrong type: the others survive the launch and the next save.
        let t3 = freshProfile("t3")
        let t3Data = t3.appendingPathComponent("data", isDirectory: true)
        try? fm.createDirectory(at: t3Data, withIntermediateDirectories: true)
        let t3Settings = t3.appendingPathComponent("settings.json")
        let t3JSON: [String: Any] = ["mcpPort": "x", "dataFolder": t3Data.path, "mcpToken": "selftest-token", "theme": "dark"]
        try? JSONSerialization.data(withJSONObject: t3JSON).write(to: t3Settings)
        let t3Store = ConnectionStore()
        check(t3Store.settings.dataFolder == t3Data.path && t3Store.settings.mcpToken == "selftest-token" && t3Store.settings.theme == "dark"
              && t3Store.settings.mcpPort == AppSettings().mcpPort, "T3 settings: a mistyped field keeps its default, the rest are read")
        t3Store.setSeparateSecrets(true)
        let t3Saved = (try? Data(contentsOf: t3Settings)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        check(t3Saved["dataFolder"] as? String == t3Data.path && t3Saved["mcpToken"] as? String == "selftest-token" && t3Saved["theme"] as? String == "dark",
              "T3 settings: saving after that keeps the data folder and the other valid fields")
        func mode(_ u: URL) -> Int { ((try? fm.attributesOfItem(atPath: u.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1 }
        check(mode(t3Settings) == 0o600 && t3Store.errors.contains { $0.contains("mcpPort") }, "settings: saved owner-only (0600), the mistyped field reported")

        // settings.json that is not JSON: copied aside, left as it is, reported; no save at launch.
        let sc = freshProfile("settings-corrupt")
        let scFile = sc.appendingPathComponent("settings.json")
        try? Data("{ \"dataFolder\": ".utf8).write(to: scFile)
        let scStore = ConnectionStore()
        let scCopies = ((try? fm.contentsOfDirectory(atPath: sc.path)) ?? []).filter { $0.hasPrefix("settings.corrupt-") }
        check((try? Data(contentsOf: scFile)) == Data("{ \"dataFolder\": ".utf8) && scCopies.count == 1 && !scStore.errors.isEmpty,
              "settings: a file that is not JSON is copied aside, reported, and not saved over at launch")

        // T2 in personal mode: the sealed values in the file are sealed again with the new key.
        _ = freshProfile("t2-personal")
        let t2p = ConnectionStore()
        t2p.setSeparateSecrets(false)
        var t2pc = ConnectionConfig()
        t2pc.name = "Personal rekey"; t2pc.kind = .mysql; t2pc.host = "db.example.test"; t2pc.user = "root"; t2pc.password = "rekey-pw-2"
        t2pc.ssh = SSHConfig(enabled: true, host: "jump.example.test", port: 22, user: "ops", password: "ssh-pw-2", useKey: false, keyPath: "")
        t2p.upsert(t2pc)
        do { try t2p.setSecretKey("personal-new-key-PPPPP-44444") } catch { check(false, "T2 personal setSecretKey threw: \(error)") }
        let t2pFresh = ConnectionStore()
        check(t2pFresh.lockedSecrets == 0 && t2pFresh.connections.first?.password == "rekey-pw-2" && t2pFresh.connections.first?.ssh.password == "ssh-pw-2",
              "T2 personal mode: both passwords open with the new key")
        let t2pEnc = SecretStore.url(t2pc.id.uuidString, in: Paths.defaultDataFolder)
        check(mode(t2pEnc) == 0o600, "secrets file is owner-only (0600)")

        // Loading rewrites only what must change: comments, unknown fields and key order of a clean file survive.
        _ = freshProfile("no-rewrite")
        let nrFolder = Paths.defaultDataFolder
        try? fm.createDirectory(at: nrFolder, withIntermediateDirectories: true)
        let cleanFile = nrFolder.appendingPathComponent("clean.yml")
        let cleanText = "# kept by hand\ntype: connection.niu\nschema_version: '1.0'\nname: Clean\nid: \(UUID().uuidString)\nkind: redis\nfutureField: 1\n"
        try? cleanText.write(to: cleanFile, atomically: true, encoding: .utf8)
        let plainFile = nrFolder.appendingPathComponent("plain.yaml")
        try? "type: connection.niu\nschema_version: '1.0'\nid: \(UUID().uuidString)\nname: Plain\nkind: postgres\npassword: in-the-clear\n"
            .write(to: plainFile, atomically: true, encoding: .utf8)
        let newerFile = nrFolder.appendingPathComponent("newer.yaml")
        let newerID = UUID()
        let newerText = "type: connection.niu\nschema_version: '2.0'\nid: \(newerID.uuidString)\nname: Newer\nkind: postgres\npassword: newer-pw\n"
        try? newerText.write(to: newerFile, atomically: true, encoding: .utf8)
        let dupFile = nrFolder.appendingPathComponent("zz-duplicate.yaml")
        try? newerText.replacingOccurrences(of: "'2.0'", with: "'1.0'").write(to: dupFile, atomically: true, encoding: .utf8)
        try? Data([0x74, 0x79, 0x70, 0x65, 0x3A, 0x20, 0xFF, 0xFE, 0x0A]).write(to: nrFolder.appendingPathComponent("latin.yaml"))
        let nr = ConnectionStore()
        let plainNow = (try? String(contentsOf: plainFile, encoding: .utf8)) ?? ""
        check((try? String(contentsOf: cleanFile, encoding: .utf8)) == cleanText, "load: a file that needs nothing is not rewritten (comment, unknown field, order kept)")
        check(!plainNow.contains("in-the-clear") && nr.connections.first { $0.name == "Plain" }?.password == "in-the-clear",
              "load: a password in the clear is moved out of the file (team mode)")
        check((try? String(contentsOf: newerFile, encoding: .utf8)) == newerText && nr.errors.contains { $0.contains("newer.yaml") },
              "load: a file of a newer schema is not rewritten, and is reported")
        var newerEdit = nr.connections.first { $0.id == newerID }
        newerEdit?.name = "Edited"
        let newerSaved = newerEdit.map { nr.upsert($0) } ?? true
        check(!newerSaved && (try? String(contentsOf: newerFile, encoding: .utf8)) == newerText, "a connection from a newer file cannot be saved over it")
        check(nr.errors.contains { $0.contains("zz-duplicate.yaml") } && nr.errors.contains { $0.contains("latin.yaml") },
              "load: a duplicate id and a file that is not UTF-8 are reported")

        // Connection files are recognised by the shape of their type (`connection.` and one lowercase word), not by a
        // name: another word is read (and written with the current type when saved); other shapes are left alone.
        _ = freshProfile("type-shape")
        let tsFolder = Paths.defaultDataFolder
        try? fm.createDirectory(at: tsFolder, withIntermediateDirectories: true)
        let tsID = UUID()
        let tsFile = tsFolder.appendingPathComponent("shaped.yaml")
        try? "type: connection.otherword\nschema_version: '1.0'\nid: \(tsID.uuidString)\nname: Shaped\nkind: redis\n".write(to: tsFile, atomically: true, encoding: .utf8)
        for (n, type) in [("upper", "connection.Other"), ("two", "connection.two words"), ("other", "collection.niu"), ("bare", "connection.")] {
            try? "type: \(type)\nschema_version: '1.0'\nid: \(UUID().uuidString)\nname: Not \(n)\nkind: redis\n"
                .write(to: tsFolder.appendingPathComponent("\(n).yaml"), atomically: true, encoding: .utf8)
        }
        let ts = ConnectionStore()
        check(ts.connections.map(\.name) == ["Shaped"] && ConnectionFile.isConnectionType(ConnectionFile.fileType),
              "load: a connection file is recognised by the shape of its type, nothing else (\(ts.connections.map(\.name)))")
        if var shaped = ts.connections.first { shaped.name = "Shaped again"; ts.upsert(shaped) }
        check(((try? String(contentsOf: tsFile, encoding: .utf8)) ?? "").hasPrefix("type: \(ConnectionFile.fileType)\n"),
              "a connection file of another word is written with the current type when saved")

        // A data folder that cannot be read: reported, nothing written, nothing created in its place.
        let gone = freshProfile("folder-gone")
        let missing = gone.appendingPathComponent("not-there", isDirectory: true)
        try? JSONSerialization.data(withJSONObject: ["dataFolder": missing.path]).write(to: gone.appendingPathComponent("settings.json"))
        let fg = ConnectionStore()
        var fgc = ConnectionConfig(); fgc.name = "Nowhere"; fgc.kind = .sqlite; fgc.filePath = "/tmp/x.sqlite"
        check(!fg.folderAvailable && !fg.errors.isEmpty && !fg.upsert(fgc) && fg.connections.isEmpty && !fm.fileExists(atPath: missing.path),
              "data folder missing: reported, saving refused, folder not created")

        // A key file that is there but empty: not replaced, reported, no secret written.
        _ = freshProfile("key-empty")
        try? Data().write(to: SecretKey.file)
        let ke = ConnectionStore()
        var kec = ConnectionConfig(); kec.name = "No key"; kec.kind = .postgres; kec.password = "never-in-clear"
        ke.upsert(kec)
        let keFile = ((try? fm.contentsOfDirectory(at: Paths.defaultDataFolder, includingPropertiesForKeys: nil)) ?? []).first { $0.pathExtension == "yaml" }
        check((try? Data(contentsOf: SecretKey.file)) == Data() && ke.secretKey == nil && ke.secretKeyProblem != nil
              && !fm.fileExists(atPath: SecretStore.url(kec.id.uuidString, in: Paths.defaultDataFolder).path)
              && !(keFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "").contains("never-in-clear") && ke.errors.count >= 2,
              "empty key file: kept, reported, and no password written anywhere")
        try? SecretStore.use(key: "selftest-key-ABCDE-12345")

        Paths.profile = mainProfile

        // Bull auto refresh: however a queue tab leaves the workspace, its timer stops (a closed session: nothing is
        // sent anywhere, the refreshes the models start fail at once).
        var rc = ConnectionConfig(); rc.name = "Queues"; rc.kind = .redis; rc.host = "127.0.0.1"; rc.port = 1
        let rs = DBSession(config: rc)
        rs.close()
        let rws = WorkspaceModel(session: rs)
        func queueTab(_ name: String) -> (WorkspaceTab, BullQueueModel) {
            let m = BullQueueModel(session: rs, driver: rs.redis!, queue: BullQueueInfo(prefix: "bull", name: name, flavor: .bullmq, isPaused: false, counts: [:]))
            return (WorkspaceTab(title: name, icon: "tray.full", content: .queue(m), key: "queue:bull:\(name)"), m)
        }
        let (ta, qa) = queueTab("a"), (tb, qb) = queueTab("b")
        check(qa.autoRefresh && !qa.isPolling, "bull: a queue's Auto refresh is on by default and waits for its view to be on screen")
        qa.resumeAutoRefresh(); let polled = qa.isPolling; qa.pauseAutoRefresh()
        check(polled && qa.autoRefresh && !qa.isPolling, "bull: a queue's view going off screen stops the polling and keeps the choice")
        rws.tabs = [ta, tb]
        qa.setAutoRefresh(true); qb.setAutoRefresh(true)
        rws.closeTab(ta.id)
        check(!qa.autoRefresh && qb.autoRefresh, "bull: closing a queue tab stops its auto refresh, not the other tabs'")
        rws.tabs.removeAll { if case .queue = $0.content { return true }; return false }
        check(!qb.autoRefresh, "bull: a queue tab removed with its database stops its auto refresh")
        // The sidebar's row of a queue follows the counts its tab reads (a job removed there: the row's number changes).
        let listed = BullQueueInfo(prefix: "bull", name: "emails-send", flavor: .bullmq, isPaused: false, counts: [.failed: 1])
        rws.space.queues = [listed]
        rws.openQueue(listed)
        var opened: BullQueueModel?
        for t in rws.tabs { if case .queue(let m) = t.content { opened = m } }
        var after = listed
        after.counts = [.failed: 0, .completed: 4]
        opened?.onQueueChange?(after)
        check(opened != nil && rws.space.queues == [after], "bull: the counts a queue's tab reads reach the sidebar's row of that queue (failed 1 → 0)")
        rws.tabs.removeAll { if case .queue = $0.content { return true }; return false }

        SelfTestFeatures.run(root, check)
        SelfTestSSH.run(check)
        SelfTestSSH.config(check)
        SelfTestSSH.live(check)
        SelfTestMCP.run(check)
        SelfTestMCPClients.run(check)
        SelfTestMongo.run(root, check)
        SelfTestMongoSidebar.run(root, check)
        SelfTestJSONColors.run(check)
        SelfTestGrid.run(check)
        SelfTestGridMarkWidths.run(check)
        SelfTestProbe.run(check)
        SelfTestPerformanceReport.run(check)
        SelfTestSidebarDensity.run(check)
        SelfTestSidebarOutline.run(check)
        SelfTestTitleBar.run(check)
        SelfTestBullDiscovery.run(check)
        SelfTestQueueBoard.run(check)
        SelfTestMongoQueryBuilder.run(check)
        SelfTestFilterWords.run(check)
        SelfTestMongoShellAssist.run(check)
        SelfTestEditorCompletion.run(check)
        SelfTestRobustness.run(check)
        SelfTestNewObjects.run(check)
        SelfTestMongoTree.run(check)
        SelfTestMongoDrill.run(check)
        SelfTestMongoStaging.run(check)
        SelfTestChangeHistory.run(root, check)
        SelfTestMultiDB.run(check)
        SelfTestFonts.run(check)
        SelfTestImport.run(root, check)
        SelfTestDrivers.run(root, check)
        SelfTestTLS.run(check)
        SelfTestMongoSRV.run(check)
        SelfTestConnectFlow.run(check)
        SelfTestMongoSRV.live(check)
        SelfTestBackup.run(root, check)
        SelfTestMongoCopy.run(check)
        SelfTestTable.run(root, check)
        SelfTestFilterColumns.run(root, check)
        SelfTestGridColumns.run(root, check)
        SelfTestTableFilterMemory.run(root, check)
        SelfTestTableSortMemory.run(root, check)
        SelfTestColumnOrder.run(root, check)
        SelfTestGridValueFilter.run(root, check)
        SelfTestChromeSurface.run(root, check)
        SelfTestHeaderSections.run(root, check)
        SelfTestOpenFile.run(root, check)
        SelfTestCSVWrite.run(root, check)
        SelfTestPaging.run(root, check)
        SelfTestTableLive.run(root, check)
        SelfTestForeignKeys.run(root, check)
        SelfTestSchemaGraph.run(check)
        SelfTestHistory.run(root, check)
        SelfTestGlobalSQL.run(check)
        SelfTestBusinessCentral.run(check)
        SelfTestStructure.run(root, check)
        SelfTestStructureLive.run(check)
        SelfTestTableInfo.run(root, check)
        SelfTestSealed.run(root, check)
        SelfTestLocalization.run(check)
        SelfTestRowPanel.run(root, check)
        SelfTestRowPanelLinks.run(root, check)
        SelfTestTabMemory.run(root, check)
        SelfTestSecurity.run(root, check)
        SelfTestUpdates.run(check)

        print(failures == 0 ? "all passed" : "\(failures) failed")
        return failures
    }
}
