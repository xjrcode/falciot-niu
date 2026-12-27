import AppKit

/// `--screenshot <file.png> --screenshot-view <name>`: sets the window up as the view asks, lets it draw for a few
/// seconds, saves it as PNG and quits. Always in a throwaway folder with the demo data (see AppDelegate).
///
/// Views: empty, workspace (default), query, csv, failed, groups, banner, editor, editor-ssh, password, password-ssh, import,
/// about, settings-general, settings-appearance, settings-mcp, log, pending, completion (ScreenshotFeatures.swift), roles-pg,
/// roles-mysql, roles-mariadb, slots-pg, routine-pg, review-admin (ScreenshotServerAdmin.swift, against the servers of
/// NIU_MCP_*_URL), mongo-tree, mongo-table, mongo-json, mongo-paste, mongo-export, mongo-import, mongo-report
/// (ScreenshotMongo.swift, against NIU_MONGO_URL or NIU_TLS_MONGO_URL), backup, backup-restore, backup-confirm,
/// backup-progress, backup-done (ScreenshotBackup.swift), collection-copy, collection-copy-duplicate,
/// collection-copy-progress, collection-copy-partial (ScreenshotCollectionCopy.swift), table-filters, table-values, table-export, table-import,
/// table-keys (ScreenshotTable.swift), filter-columns, filter-columns-search, row-panel-order, grid-columns,
/// grid-columns-subset (ScreenshotFilterColumns.swift), column-order (ScreenshotColumnOrder.swift), editor-tls, editor-tls-insecure, editor-tls-off, failed-tls, password-held,
/// restore-commands (ScreenshotSecurity.swift), sidebar-long-names (ScreenshotSidebarNames.swift), sidebar-icons
/// (ScreenshotSidebarIcons.swift), settings-fonts,
/// settings-font-family, settings-font-face, grid-numbers, grid-number-alignment (ScreenshotFonts.swift), multidb, multidb-vertical, tabs-vertical, grid-font (ScreenshotMultiDB.swift), global-sql (ScreenshotGlobalSQL.swift, four test servers), api-sql, api-table (ScreenshotAPI.swift, the GraphQL test server), struct-triggers, struct-trigger-edit, struct-sequence, struct-sequences, struct-enums,
/// struct-enum-add, struct-review, history, saved-queries, save-query, table-bar, table-narrow (ScreenshotStructure.swift), queue-board,
/// bull-jobs (ScreenshotQueueBoard.swift, invented queues and no server), and the development aids mongo:host:port[/db],
/// redis:host:port, redis-keys:host:port. Also run-band (two statements, the band behind the one Run would send).
/// Extra flags: `--appearance light|dark`, `--lang en|es|ca`, `--glass` (Liquid Glass panels on; only a screen
/// capture shows them), `--translucent` (Translucent sidebar on).
@MainActor
enum ScreenshotRunner {
    /// Steps that wait for something (a connection to be ready) before they run.
    static var steps: [(ready: () -> Bool, run: () -> Void)] = []

    /// Runs `run` on the first frame where `ready` holds.
    static func after(_ ready: @escaping () -> Bool, _ run: @escaping () -> Void) { steps.append((ready, run)) }

    /// The ssh config screenshots read: invented hosts only.
    static let demoSSHConfig = """
    Host bastion-eu
      HostName bastion.eu.example.com
      User deploy
      Port 2222
      IdentityFile ~/.ssh/id_ed25519_work
    Host db-replica
      HostName 10.0.4.12
      User ops
      ProxyJump bastion-eu
    Host build-box
      HostName build.example.net
    Host *.internal
      User ci
    """

    /// Keeps a run behind other windows (NIU_SCREENSHOT_BACK) from being slowed down by App Nap.
    private static var activity: NSObjectProtocol?

    static func run(app: AppDelegate, path: String, view: String) {
        let main = app.main
        if AppDelegate.screenshotBehind {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Screenshot or check run")
        }
        var target: @MainActor () -> NSWindow? = { app.window }
        var frames = 240
        let demo = app.store.connections.first { $0.kind == .sqlite }
        func connectDemo() { if let d = demo { main.connect(d.id); main.sidebarSelection = .connection(d.id) } }
        func whenReady(_ run: @escaping (WorkspaceModel) -> Void) {
            steps.append((ready: {
                guard let ws = main.selectedWorkspace, ws.state == .ready else { return false }
                return !ws.items.isEmpty
            }, run: { if let ws = main.selectedWorkspace { run(ws) } }))
        }

        // Never the person's ssh config: the SSH host field and `ssh -G` read a demo one in the throwaway folder.
        let sshDemo = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())/ssh_config")
        try? demoSSHConfig.write(to: sshDemo, atomically: true, encoding: .utf8)
        setenv("NIU_SSH_CONFIG", sshDemo.path, 1)

        // `--switch-lang es`: changes the language as Settings does, after launch, to check the live switch.
        if let lang = AppDelegate.argument("--switch-lang") { app.store.settings.language = lang }
        if CommandLine.arguments.contains("--glass") { app.store.settings.liquidGlass = true }
        if CommandLine.arguments.contains("--translucent") { app.store.settings.translucentSidebar = true }
        // NIU_SCREENSHOT_SIDEBAR_DENSITY=cosy|compact: any scene with the sidebar at that density.
        if let d = ProcessInfo.processInfo.environment["NIU_SCREENSHOT_SIDEBAR_DENSITY"].flatMap(SidebarDensity.init(rawValue:)) {
            app.store.settings.sidebarDensity = d.rawValue
        }
        // NIU_SCREENSHOT_CONNECTION_SORT=group|lastUsed and NIU_SCREENSHOT_FILTER_KINDS=mongo,postgres: any scene with
        // the sidebar's connections in that order or filtered to those kinds (the header's filter menu).
        if let v = ProcessInfo.processInfo.environment["NIU_SCREENSHOT_CONNECTION_SORT"] {
            app.store.settings.sidebarConnectionSort = ConnectionSort(setting: v).rawValue
        }
        if let v = ProcessInfo.processInfo.environment["NIU_SCREENSHOT_FILTER_KINDS"] {
            main.connectionFilter.kinds = Set(v.split(separator: ",").compactMap { DBKind(rawValue: String($0)) })
        }

        switch view {
        case "empty":
            frames = 120
        case "query":
            connectDemo()
            // After the demo's own orders tab has opened, or that tab lands in front of the query tab.
            whenReady { ws in after({ ws.activeTab != nil }) {
                ws.openQueryTab("""
                -- Best customers this year
                SELECT c.name, c.city, COUNT(o.id) AS orders, ROUND(SUM(o.total), 2) AS spent
                FROM customers c
                JOIN orders o ON o.customer_id = c.id
                GROUP BY c.id
                ORDER BY spent DESC
                LIMIT 20;
                """)
                if case .query(let m)? = ws.activeTab?.content { m.run(all: false) }
            } }
        case "run-band":
            // Two statements, the cursor in the second: the band behind the statement Run would send.
            connectDemo()
            whenReady { ws in
                ws.openQueryTab("""
                SELECT c.name, c.city
                FROM customers c
                WHERE c.city LIKE 'B%';

                select * from orders;
                """)
                if case .query(let m)? = ws.activeTab?.content {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        guard let tv = m.editor.textView else { return }
                        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
                    }
                }
            }
        case "csv":
            if let c = app.store.connections.first(where: { $0.kind == .csv }) {
                main.connect(c.id); main.sidebarSelection = .connection(c.id)
            }
        case "failed":
            var c = ConnectionConfig()
            c.name = "Billing"
            c.kind = .postgres
            c.tag = .staging
            c.host = "127.0.0.1"
            c.port = 1
            c.user = "app"
            c.password = "demo"
            app.store.upsert(c)
            main.resort()
            main.connect(c.id)
            main.sidebarSelection = .connection(c.id)
        case "groups":
            addFakeConnections(app)
            main.collapsed.insert("env:testing")
            connectDemo()
        case "banner":
            connectDemo()
            main.banner = String(format: L("Import from TablePlus: %d added, %d updated."), 24, 2) + " "
                + L("Passwords are not imported: each connection asks for its password the first time.") + " "
                + String(format: L("%d go through SSH; their SSH settings came along, without passwords."), 5)
        case "editor":
            var c = ConnectionConfig()
            c.name = "Orders replica"
            c.kind = .postgres
            c.port = DBKind.postgres.defaultPort
            c.host = "10.0.4.12"
            c.user = "reporting"
            c.database = "orders"
            c.group = "Shop"
            c.tag = .staging
            c.ssh.enabled = true
            c.ssh.host = "bastion.example.com"
            c.ssh.user = "deploy"
            c.ssh.useKey = true
            c.ssh.keyPath = "~/.ssh/id_ed25519"
            main.sheet = .editor(c, isNew: true)
            frames = 150
        case _ where view.hasPrefix("editor-kind-"):
            // The connection editor of one engine, with invented values: `editor-kind-<postgres|mysql|…>`.
            guard let kind = DBKind(rawValue: String(view.dropFirst("editor-kind-".count))) else { break }
            var c = ConnectionConfig()
            c.kind = kind
            c.name = "Shop " + kind.title
            c.group = "Shop"
            c.tag = .staging
            c.port = kind.defaultPort
            switch kind {
            case .sqlite: c.filePath = "~/Documents/shop.sqlite"; c.host = ""
            case .csv:
                // An invented bank export, in the run's own folder: the editor reads it to show its columns.
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())/account.csv")
                try? Data(("Item;Day;Amount;Balance\nRent;14/12/2025;-1.346,20;615,40 EUR\nRefund;02/11/2025;+275,00;2.408,60 EUR\n"
                           + "Water;27/10/2025;-38,75;1.702,90 EUR\n").utf8).write(to: file)
                c.filePath = file.path
                c.host = ""
                c.options[CSVReadOptions.columnsOption] = CSVReadOptions.json(["": ["Day": .dayFirst]])
                ConnectionEditor.screenshotShowsColumns = true
            case .bigquery:
                c.host = ""
                c.options["bigquery.project"] = "shop-analytics"
                c.options["bigquery.location"] = "EU"
            case .redis: c.host = "cache.example.internal"
            default:
                c.host = "db.example.internal"
                c.user = "reporting"
                c.database = kind == .mongo ? "shop" : "orders"
            }
            main.sheet = .editor(c, isNew: false)
            frames = 150
        case "editor-ssh":
            var c = ConnectionConfig()
            c.name = "Orders replica"
            c.kind = .postgres
            c.port = DBKind.postgres.defaultPort
            c.host = "127.0.0.1"
            c.user = "reporting"
            c.database = "orders"
            c.tag = .staging
            c.ssh.enabled = true
            c.ssh.host = "db-replica"
            c.ssh.useKey = true
            ConnectionEditor.screenshotShowsSSH = true
            main.sheet = .editor(c, isNew: false)
            frames = 200
        case "editor-mongo-ssh":
            var c = ConnectionConfig()
            c.name = "Shop cluster"
            c.kind = .mongo
            c.port = DBKind.mongo.defaultPort
            c.host = ""
            c.tag = .production
            c.options["mongo.uri"] = "mongodb+srv://shop:demo@cluster0-shop.db.example.com/shop?ssl=true"
            c.options["mongo.tlsCAFile"] = "~/Downloads/ca-certificate.crt"
            c.ssh.enabled = true
            c.ssh.host = "db-bastion"
            c.ssh.useKey = true
            ConnectionEditor.screenshotShowsSSH = CommandLine.arguments.contains("--show-ssh")
            main.sheet = .editor(c, isNew: false)
            frames = 200
        case "password-ssh":
            var c = ConnectionConfig()
            c.name = "Orders replica"
            c.kind = .postgres
            c.host = "127.0.0.1"
            c.database = "orders"
            c.ssh.enabled = true
            c.ssh.host = "db-replica"
            main.sheet = .sshLogin(c, SSHCredentialNeeded.Need(password: true, passphraseKey: NSHomeDirectory() + "/.ssh/id_ed25519_work"),
                                   account: "ops@10.0.4.12")
            frames = 150
        case "password":
            var c = ConnectionConfig()
            c.name = "Warehouse"
            c.kind = .mysql
            c.port = DBKind.mysql.defaultPort
            c.host = "db.example.com"
            c.user = "reader"
            c.ssh.enabled = true
            c.ssh.host = "bastion.example.com"
            c.ssh.user = "deploy"
            app.store.upsert(c)
            main.resort()
            main.sidebarSelection = .connection(c.id)
            main.connect(c.id)
            frames = 150
        case "import":
            ImportSheet.screenshotFound = true
            main.sheet = .importer
            frames = 150
        case "log", "pending", "pending-failed", "completion":
            connectDemo()
            whenReady { ws in featureScene(view, ws) }
            frames = view == "completion" ? 900 : 480
        case "about":
            // The standard About panel (name, version and icon come from the bundle).
            app.showAbout()
            let window = app.window
            target = { NSApp.windows.first { $0 is NSPanel && $0.isVisible && $0 !== window } }
            if AppDelegate.screenshotBehind { target()?.orderBack(nil) }
            frames = 120
        case "settings-general", "settings-appearance", "settings-mcp":
            if view == "settings-mcp" {
                app.store.settings.mcpEnabled = true
                app.store.settings.mcpToken = "demo-token-not-real-0000000000000000"
            }
            let tab = ["settings-general": 0, "settings-appearance": 1, "settings-mcp": 2][view] ?? 0
            SettingsWindow.show(tab: tab, orderFrontOnly: true)
            target = { SettingsWindow.current }
            frames = 120
        case "settings-fonts":
            // Settings › Appearance scrolled down NIU_SETTINGS_SCROLL points (default: to its end), for the font cards.
            applyFontEnvironment(app: app)
            SettingsWindow.show(tab: 1, orderFrontOnly: true)
            target = { SettingsWindow.current }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { scrollSettings() }
            frames = 300
        case _ where schemaMapViews.contains(view):
            connectDemo()
            whenReady { ws in schemaMapScene(view, ws) }
            frames = 480
        case _ where foreignKeyViews.contains(view):
            connectDemo()
            whenReady { ws in foreignKeyScene(view, ws) }
            frames = 480
        case _ where valuesViews.contains(view):
            valuesScene(app: app, view: view, path: path)
            frames = 900
        case _ where filterColumnViews.contains(view):
            filterColumnsScene(app: app, view: view, path: path)
            frames = 720
        case _ where columnOrderViews.contains(view):
            connectDemo()
            whenReady { ws in columnOrderScene(ws) }
            frames = 480
        case "format-keys":
            formatScene(app: app)
            frames = 600
        case _ where mongoSidebarViews.contains(view):
            mongoSidebarScene(app: app, view: view)
            frames = view == "mongo-sidebar-slow" ? 2400 : 480
        case "redis-sidebar-two":
            redisSidebarScene(app: app, path: path)
            frames = 10_000_000   // quits on its own when its steps are done
        case "mongo-huge":
            mongoHugeScene(app: app)
            frames = 10_000_000   // quits on its own when its steps are done
        case "rowdetail-shrink":
            rowDetailScene(app: app)
            frames = 10_000_000   // quits on its own when its steps are done
        case _ where chromeViews.contains(view):
            chromeScene(app: app, view: view, path: path)
            frames = 480
        case _ where viewDefinitionViews.contains(view):
            viewDefinitionScene(app: app, view: view)
            frames = 600
        case _ where tabViews.contains(view):
            tabsScene(app: app, view: view, path: path)
            frames = 720
        case "sidebar-long-names":
            sidebarLongNamesScene(app: app)
            frames = 300
        case "tab-divider":
            app.store.settings.tabLayout = "vertical"
            app.store.settings.tabColumnWidth = TabColumnDivider.standard
            connectDemo()
            whenReady { ws in tabDividerScene(app: app, ws: ws) }
            frames = 600
        case "header-narrow", "header-narrow-unsaved":
            headerNarrowScene(app: app, unsaved: view == "header-narrow-unsaved")
            frames = 420
        case _ where headerSectionViews.contains(view):
            connectDemo()
            whenReady { ws in headerSectionsDemo(view, ws) }
            frames = 420
        case _ where tableViews.contains(view):
            connectDemo()
            app.store.settings.pivotTinted = view == "table-pivot-colours" || view == "table-pivot-year"
            whenReady { ws in tableScene(view, ws) }
            frames = view == "table-import" ? 600 : 420
        case _ where securityViews.contains(view):
            securityScene(app: app, view: view)
            frames = view == "failed-tls" || view == "restore-commands" ? 420 : 200
        case _ where collectionCopyViews.contains(view):
            connectDemo()
            whenReady { _ in collectionCopyScene(app: app, view: view) }
            frames = 300
        case _ where backupViews.contains(view):
            connectDemo()
            whenReady { _ in backupScene(app: app, view: view) }
            frames = 300
        case _ where structureViews.contains(view):
            structureScene(app: app, view: view)
            frames = 600
        case _ where bullViews.contains(view):
            bullScene(app: app, view: view)
            frames = 300
        case _ where redisInfoViews.contains(view):
            redisKeyInfoScene(app: app, view: view)
            frames = 420
        case _ where queryToolViews.contains(view):
            connectDemo()
            whenReady { ws in queryToolScene(view, ws, app: app) }
            frames = 420
        case _ where serverAdminViews.contains(view):
            serverAdminScene(app: app, view: view)
            frames = 600
        case _ where multiDBViews.contains(view):
            multiDBScene(app: app, view: view)
            frames = 600
        case _ where globalSQLViews.contains(view):
            globalSQLScene(app: app, view: view)
            frames = 720
        case _ where apiViews.contains(view):
            apiScene(app: app, view: view)
            frames = 720
        case _ where slowTableViews.contains(view):
            slowTableScene(app: app, path: path)
            frames = 2400
        case "activity-log":
            // The window of every connection's statements, with invented ones: two connections, one only through MCP.
            let shop = UUID(), ledger = UUID()
            QueryActivity.shared.clear()
            let samples: [(UUID, String, String, QueryOrigin, Int?, Int?, String?)] = [
                (shop, "shop", "SELECT id, title, price FROM books WHERE price > 20 ORDER BY title LIMIT 100", .user, 37, nil, nil),
                (ledger, "ledger", "SELECT count(*) FROM invoices WHERE issued_on >= '2026-01-01'", .mcp, 1, nil, nil),
                (ledger, "ledger", "SELECT customer_id, sum(total) AS total FROM invoices GROUP BY customer_id ORDER BY total DESC LIMIT 20", .mcp, 20, nil, nil),
                (shop, "shop", "UPDATE books SET price = 24.50 WHERE id = 12", .user, nil, 1, nil),
                (ledger, "ledger", "DELETE FROM invoices WHERE id = 7", .mcp, nil, nil, "This connection is read-only for MCP."),
                (ledger, "ledger", "SELECT * FROM payments WHERE invoice_id = 7", .mcp, 2, nil, nil),
            ]
            for (i, s) in samples.enumerated() {
                let e = QueryLogEntry(id: i + 1, date: Date(timeIntervalSince1970: 1_780_000_000 + Double(i) * 7.3), duration: 0.004 + Double(i) * 0.011,
                                      database: s.1, text: s.2, preview: QueryRecorder.oneLine(s.2), origin: s.3, rows: s.4, affected: s.5, error: s.6)
                QueryActivity.shared.append(s.0, e)
            }
            ActivityWindow.show(orderFrontOnly: true, names: [shop: "Bookshop", ledger: "Ledger (reports)"])
            target = { ActivityWindow.current }
            frames = 120
        case "buttons":
            let w = buttonsWindow()
            target = { w }
        case "sidebar-icons":
            let w = sidebarIconsWindow()
            target = { w }
        case "sidebar-density":
            sidebarDensityScene(app: app, path: path)
            frames = 10_000_000   // quits on its own when its steps are done
        case "sidebar-objects":
            sidebarObjectsScene(app: app, path: path)
            frames = 10_000_000   // quits on its own
        case "page-offset":
            pageOffsetScene(app: app, path: path)
            frames = 10_000_000   // quits on its own
        case "grid-scroll":
            let w = gridScrollScene()
            target = { w }
            frames = 400
        case "grid-widths":
            let w = gridWidthsScene()
            target = { w }
            frames = 600
        case "sidebar-reveal":
            sidebarRevealScene(app: app, path: path)
            frames = 1500
        case "sidebar-click":
            sidebarClickScene(app: app, path: path)
            frames = 1500
        case "title-zoom":
            titleZoomScene(app: app, path: path)
            frames = 10_000_000   // ends on its own (finishNow)
        case "switch-widths":
            switchWidthsScene(app: app, path: path)
            frames = 10_000_000   // ends on its own (finishNow)
        case "sidebar-jump":
            sidebarJumpScene(app: app, path: path)
            frames = 10_000_000   // ends on its own (finishNow)
        case "table-perf":
            tablePerfScene(app: app, path: path)
            frames = 10_000_000   // ends on its own (finishNow)
        case "window-perf":
            windowPerfScene(app: app, path: path)
            frames = 10_000_000   // ends on its own (finishNow)
        case _ where stressViews.contains(view):
            if view == "sidebar-stress" { sidebarStress(app: app) } else { clickProbe(app: app, view: view) }
            frames = 10_000_000   // they quit on their own
        case _ where fontViews.contains(view):
            let scene = fontScene(app: app, view: view, path: path)
            target = scene.target
            frames = scene.frames
        case _ where mongoViews.contains(view):
            mongoScene(app: app, view: view)
            frames = view == "mongo-drill-clicks" ? 2400 : 600
        default:
            if let server = serverConfig(view) {
                // Development aid: `--screenshot-view mongo:127.0.0.1:27017[/db]` or `redis:host:port`.
                app.store.upsert(server)
                main.connect(server.id)
                main.sidebarSelection = .connection(server.id)
            } else {
                connectDemo()
            }
        }

        var frame = 0
        // NIU_SCREENSHOT_WIDTH=<points>: the window that wide (at least its minimum width).
        // NIU_SCREENSHOT_KEY: "1" draws the window as the key window of the active app (KeyLookingWindow), "main"
        // as main but not key, "real" activates the app for real (the system may refuse it to a process started in the
        // background). Without it the window is shown as one in the background (not key), which some controls draw
        // differently.
        let env = ProcessInfo.processInfo.environment
        let width = env["NIU_SCREENSHOT_WIDTH"].flatMap(Double.init)
        let makeKey = ["1", "main", "real"].contains(env["NIU_SCREENSHOT_KEY"] ?? "")
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { timer in
            // The timer stays out of the main-actor blocks (it isn't Sendable): the first says whether to save now.
            let due = MainActor.assumeIsolated { () -> Bool in
                frame += 1
                if frame == 10, let w = app.window {
                    if let width { var f = w.frame; f.size.width = max(w.minSize.width, width); w.setFrame(f, display: true) }
                    if makeKey { NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil) }
                }
                // NIU_SCREENSHOT_CLICKAT=x,y: a real click at that point (points from the window's top left), with
                // the views under it printed.
                if let at = env["NIU_SCREENSHOT_CLICKAT"], frame == frames - 120, let w = app.window {
                    let xy = at.split(separator: ",").compactMap { Double($0) }
                    if xy.count == 2 {
                        let before = mongoCrumbs()
                        if env["NIU_SCREENSHOT_CLICKKEY"] == "back" {
                            // ⌘[ as a real key event instead of a click.
                            for type in [NSEvent.EventType.keyDown, .keyUp] {
                                if let ev = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                                             windowNumber: w.windowNumber, context: nil, characters: "[", charactersIgnoringModifiers: "[",
                                                             isARepeat: false, keyCode: 33) { NSApp.sendEvent(ev) }
                            }
                            print("screenshot: sent ⌘[")
                        } else {
                            clickAt(NSPoint(x: xy[0], y: w.frame.height - xy[1]), in: w)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            print("screenshot: crumbs \(before ?? []) → \(mongoCrumbs() ?? [])")
                        }
                    }
                }
                // NIU_SCREENSHOT_FOCUS=sidebar|content: the sidebar's list, or the rightmost table or outline (the
                // tree, the grid), takes the focus a second before the picture (where a list would draw its selection
                // emphasised).
                if let focus = env["NIU_SCREENSHOT_FOCUS"], focus == "sidebar" || focus == "content", frame == frames - 60, let w = app.window {
                    var tables: [NSTableView] = []
                    @MainActor func walk(_ v: NSView) { if let o = v as? NSTableView, !o.isHiddenOrHasHiddenAncestor { tables.append(o) }; v.subviews.forEach(walk) }
                    if let c = w.contentView { walk(c) }
                    let x = { (t: NSTableView) in t.convert(t.bounds, to: nil).minX }
                    let target = focus == "sidebar" ? tables.filter { $0 is NSOutlineView }.min { x($0) < x($1) } : tables.max { x($0) < x($1) }
                    let row = target?.selectedRow ?? -1
                    let emphasized = row >= 0 ? (target?.rowView(atRow: row, makeIfNecessary: false)?.isEmphasized).map(String.init) ?? "no row view" : "no selection"
                    print("screenshot: \(focus) focus \(target.map { w.makeFirstResponder($0) } ?? false), highlight \(target?.selectionHighlightStyle.rawValue ?? -9), selected row emphasised \(emphasized)")
                }
                // NIU_SCREENSHOT_DEACTIVATE=1: the app gives up the focus a second before the picture.
                if env["NIU_SCREENSHOT_DEACTIVATE"] == "1", frame == frames - 60 {
                    print("screenshot: before deactivating, key \(app.window?.isKeyWindow ?? false), active \(NSApp.isActive)")
                    NSApp.deactivate()
                }
                if makeKey, frame == frames - 5, let w = app.window { print("screenshot: key window \(w.isKeyWindow), app active \(NSApp.isActive)") }
                // NIU_SCREENSHOT_POPUPS=1: which window is key, and how each pop-up button draws (to tell a control
                // drawn dim on purpose from one drawn as in a background window).
                if env["NIU_SCREENSHOT_POPUPS"] == "1", frame == frames - 5 { describePopUps() }
                if let i = steps.firstIndex(where: { $0.ready() }) {
                    let s = steps.remove(at: i)
                    s.run()
                }
                guard let window = target() else { return false }
                window.contentView?.needsDisplay = true
                return frame >= frames || finishNow
            }
            guard due else { return }
            timer.invalidate()
            MainActor.assumeIsolated {
                // No window to photograph: still drop what the scene made on the servers (its test database) and quit.
                guard let window = target() else { print("screenshot: no window to capture"); runCleanups(); removeThrowawayFolder(); exit(1) }
                let ok = photograph(window, to: path)
                runCleanups()
                removeThrowawayFolder()
                exit(ok ? 0 : 1)
            }
        }
    }

    /// Settings' tallest scroll view moved down by NIU_SETTINGS_SCROLL points from the top (to the end without it).
    static func scrollSettings() {
        guard let content = SettingsWindow.current?.contentView else { return }
        var views: [NSScrollView] = []
        @MainActor func walk(_ v: NSView) { if let s = v as? NSScrollView { views.append(s) }; v.subviews.forEach(walk) }
        walk(content)
        guard let sv = views.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }), let doc = sv.documentView else { return }
        let room = max(0, doc.frame.height - sv.contentView.bounds.height)
        let down = min(room, ProcessInfo.processInfo.environment["NIU_SETTINGS_SCROLL"].flatMap(Double.init).map { CGFloat($0) } ?? room)
        sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? down : room - down))
        sv.reflectScrolledClipView(sv.contentView)
        print("screenshot: settings scrolled \(Int(down)) of \(Int(room)) pt")
    }

    /// The run's own `niu-shot-<pid>` folder (its profile: demo database, settings, history), once nothing more
    /// is written to it.
    static func removeThrowawayFolder() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())")
        guard Paths.profile?.standardizedFileURL.path == dir.standardizedFileURL.path else { return }
        QueryHistoryStore.flushIfOpen()
        SavedQueryStore.flushIfOpen()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Prints every visible window's key and main state, and each pop-up button in it (title, enabled, tint, bezel).
    static func describePopUps() {
        print("screenshot: app active \(NSApp.isActive), key window \(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none")")
        for w in NSApp.windows where w.isVisible {
            print("screenshot: window \(type(of: w)) key \(w.isKeyWindow) main \(w.isMainWindow) sheet \(w.sheetParent != nil)")
            @MainActor func walk(_ v: NSView) {
                if let p = v as? NSPopUpButton {
                    // The tint as this control's appearance resolves it: a borderless pop-up draws its title in it
                    // while the window is key.
                    var tint = "nil"
                    if let c = p.contentTintColor {
                        p.effectiveAppearance.performAsCurrentDrawingAppearance {
                            if let s = c.usingColorSpace(.sRGB) {
                                tint = String(format: "#%02X%02X%02X", Int(s.redComponent * 255), Int(s.greenComponent * 255), Int(s.blueComponent * 255))
                            }
                        }
                    }
                    let item = p.selectedItem?.title ?? ""
                    print("screenshot:   popup \"\(item)\" enabled \(p.isEnabled) bordered \(p.isBordered) tint \(tint) appearance \(p.effectiveAppearance.name.rawValue)")
                }
                v.subviews.forEach(walk)
            }
            if let c = w.contentView?.superview ?? w.contentView { walk(c) }
        }
    }

    /// About thirty connections in several groups, none of them reachable (they are never opened).
    static func addFakeConnections(_ app: AppDelegate) {
        let plan: [(String, [(String, DBKind, EnvTag)])] = [
            ("Shop", [("Orders", .postgres, .production), ("Orders replica", .postgres, .staging), ("Catalog", .mongo, .production),
                      ("Carts", .redis, .production), ("Search index", .mysql, .staging), ("Payments", .postgres, .production)]),
            ("Warehouse", [("Stock", .mysql, .production), ("Stock (staging)", .mysql, .staging), ("Labels", .postgres, .testing),
                           ("Pick lists", .mariadb, .development), ("Workers", .redis, .staging)]),
            ("Analytics", [("Events", .bigquery, .production), ("Reports", .postgres, .staging), ("Dashboards", .mysql, .development),
                           ("Exports", .mongo, .testing)]),
            ("Local", [("Scratch", .postgres, .local), ("Fixtures", .mysql, .local), ("Queues", .redis, .local),
                       ("Docs", .mongo, .local), ("Playground", .mariadb, .local)]),
            ("Archive", [("Old shop", .mysql, .production), ("Legacy CRM", .sqlserver, .production), ("2019 import", .postgres, .testing),
                         ("Newsletter", .mysql, .staging)]),
        ]
        var n = 0
        for (group, items) in plan {
            for (name, kind, tag) in items {
                n += 1
                var c = ConnectionConfig()
                c.name = name
                c.kind = kind
                c.tag = tag
                c.group = group
                c.host = kind == .bigquery ? "" : "db\(n).example.internal"
                c.port = kind.defaultPort
                c.user = kind == .redis || kind == .bigquery ? "" : "app"
                if n % 4 == 0 { c.ssh.enabled = true; c.ssh.host = "bastion.example.com"; c.ssh.user = "deploy"; c.ssh.useKey = true }
                app.store.upsert(c)
            }
        }
        for (name, kind, tag) in [("Personal notes", DBKind.sqlite, EnvTag.local), ("Sandbox", .postgres, .development)] {
            var c = ConnectionConfig()
            c.name = name; c.kind = kind; c.tag = tag
            c.host = kind == .sqlite ? "" : "127.0.0.1"
            c.port = kind.defaultPort
            c.filePath = kind == .sqlite ? "/tmp/personal-notes.sqlite" : ""
            app.store.upsert(c)
        }
        app.main.resort()
    }

    private static func serverConfig(_ view: String) -> ConnectionConfig? {
        var parts = view.split(separator: ":", maxSplits: 1).map(String.init)
        let keysOnly = parts.first == "redis-keys"
        if keysOnly { parts[0] = "redis" }
        guard parts.count == 2, let kind = DBKind(rawValue: parts[0]), kind == .mongo || kind == .redis else { return nil }
        var rest = parts[1], db = ""
        if let slash = rest.firstIndex(of: "/") { db = String(rest[rest.index(after: slash)...]); rest = String(rest[..<slash]) }
        let hp = rest.split(separator: ":").map(String.init)
        var c = ConnectionConfig()
        c.kind = kind
        c.name = kind == .mongo ? "Catalog (Mongo)" : "Jobs (Redis)"
        c.tag = .staging
        c.host = hp.first ?? "127.0.0.1"
        c.port = hp.count > 1 ? Int(hp[1]) ?? kind.defaultPort : kind.defaultPort
        c.database = db
        if keysOnly { c.options["screenshot.keys"] = "1" }
        return c
    }

    /// The window, with its sheet (if one is open) drawn where it sits.
    static func save(_ window: NSWindow, to path: String) -> Bool {
        guard let base = image(of: window) else { return false }
        var out = base
        if let sheet = window.attachedSheet, let top = image(of: sheet) {
            let size = window.frame.size
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            base.draw(in: NSRect(origin: .zero, size: size))
            let f = sheet.frame, w = window.frame
            top.draw(in: NSRect(x: f.minX - w.minX, y: f.minY - w.minY, width: f.width, height: f.height))
            NSGraphicsContext.restoreGraphicsState()
            out = rep
        }
        guard let png = out.representation(using: .png, properties: [:]) else { return false }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try png.write(to: url); return true } catch { return false }
    }

    /// The window as the screen shows it when this process may record the screen (or `--screencapture` asks for it):
    /// `cacheDisplay` draws some things unlike the screen (a selected sidebar row comes out as a black bar, a search
    /// field white in dark mode, no Liquid Glass). Without the permission, or `--cachedisplay`, or if the capture fails,
    /// `cacheDisplay`, with a warning that the picture may differ from the screen.
    static func photograph(_ window: NSWindow, to path: String) -> Bool {
        let args = CommandLine.arguments
        let screen = !args.contains("--cachedisplay") && (args.contains("--screencapture") || CGPreflightScreenCaptureAccess())
        if screen {
            if capture(window, to: path) { return true }
            print("screenshot: the screen capture failed; drawing the window with cacheDisplay instead (selected sidebar rows and some controls may look unlike the screen)")
        } else if !args.contains("--cachedisplay") {
            print("screenshot: no screen-recording permission; drawing the window with cacheDisplay (selected sidebar rows and some controls may look unlike the screen)")
        }
        return save(window, to: path)
    }

    /// `--screencapture`: the window as the screen shows it (Liquid Glass included, which `cacheDisplay` cannot draw),
    /// through the system's `screencapture`. Needs the screen-recording permission of whoever launched the app.
    /// Windows of the app over `window` (a sheet, the completion list, a popover) are separate windows to the system:
    /// each is captured on its own and drawn where it sits.
    static func capture(_ window: NSWindow, to path: String) -> Bool {
        let over = NSApp.orderedWindows.reversed().filter { w in
            w !== window && w.isVisible && w.windowNumber > 0 && (w.sheetParent === window || w.parent === window)
        }
        guard !over.isEmpty else { return screencapture(window.windowNumber, to: path) }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        func tmp(_ i: Int) -> String { dir.appendingPathComponent("capture-part-\(getpid())-\(i).png").path }
        defer { for i in 0...over.count { try? FileManager.default.removeItem(atPath: tmp(i)) } }
        guard screencapture(window.windowNumber, to: tmp(0)), let base = NSBitmapImageRep(data: (try? Data(contentsOf: URL(fileURLWithPath: tmp(0)))) ?? Data()) else { return false }
        let size = window.frame.size
        let scale = CGFloat(base.pixelsWide) / size.width
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        base.draw(in: NSRect(origin: .zero, size: size))
        for (i, w) in over.enumerated() where screencapture(w.windowNumber, to: tmp(i + 1)) {
            guard let img = NSBitmapImageRep(data: (try? Data(contentsOf: URL(fileURLWithPath: tmp(i + 1)))) ?? Data()) else { continue }
            // Without its shadow, the capture is the window's frame at the same scale; a sheet (macOS 26) comes back
            // as the whole parent window with the sheet over it.
            let f = w.frame, o = window.frame
            let whole = img.pixelsWide == base.pixelsWide && img.pixelsHigh == base.pixelsHigh
            let rect = whole ? NSRect(origin: .zero, size: size)
                             : NSRect(x: f.minX - o.minX, y: f.minY - o.minY, width: CGFloat(img.pixelsWide) / scale, height: CGFloat(img.pixelsHigh) / scale)
            img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        do { try png.write(to: URL(fileURLWithPath: path)); return true } catch { return false }
    }

    static func screencapture(_ number: Int, to path: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l\(number)", path]
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path)
    }

    private static func image(of window: NSWindow) -> NSBitmapImageRep? {
        guard let view = window.contentView?.superview ?? window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
}
