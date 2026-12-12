import AppKit

/// `mongo-sidebar-slow`: a MongoDB connection whose listings are slow or fail (`MongoDriver.testHook`), against the
/// server in `NIU_MONGO_URL` / `NIU_TLS_MONGO_URL` (the invented `niu_test_shop`, dropped at the end).
/// Three connects, the sidebar's state sampled every 0.1 s, rows clicked while it loads:
/// 1. slow: listDatabases and listCollections take 1.5 s each;
/// 2. failing: the first listCollections fails, then the database row is clicked (it must load again);
/// 3. a reload started while one is running (the spinner stays until the last one ends).
/// Prints `mongo-sidebar: observe …` lines and `mongo-sidebar: PASS|FAIL …`, then `mongo-sidebar: done, <n> failure(s)`.
extension ScreenshotRunner {
    /// Stills: `mongo-sidebar-failed` (the listing failed: the error in place with Retry), `mongo-sidebar-loading`
    /// (the collections still being read).
    static let mongoSidebarViews: Set<String> = ["mongo-sidebar-slow", "mongo-sidebar-failed", "mongo-sidebar-loading"]

    static func mongoSidebarScene(app: AppDelegate, view: String = "mongo-sidebar-slow") {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment
        var fails = 0
        @MainActor func check(_ ok: Bool, _ what: String) { print("mongo-sidebar: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        @MainActor func after(_ ready: @escaping () -> Bool, timeout: Double = 20, _ run: @escaping () -> Void) {
            let end = Date().addingTimeInterval(timeout)
            ScreenshotRunner.after({ ready() || Date() > end }, run)
        }
        @MainActor func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        guard let text = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"], let u = URLComponents(string: text), let host = u.host else {
            print("mongo-sidebar: needs NIU_MONGO_URL or NIU_TLS_MONGO_URL"); return
        }
        var c = ConnectionConfig()
        c.kind = .mongo
        c.name = "Shop (Mongo)"
        c.host = host; c.port = u.port ?? 27017
        c.user = u.user?.removingPercentEncoding ?? ""
        c.database = mongoShopDB
        let password = u.password?.removingPercentEncoding ?? ""
        seedShop(c, password: password)
        app.store.upsert(c)
        app.main.resort()
        let main = app.main

        // What the hook does, changed between the phases (read on the session queue).
        let mode = LockedValue("slow")
        let failures = LockedValue(0)
        MongoDriver.testHook.set { command, _ in
            switch mode.get() {
            case "slow": Thread.sleep(forTimeInterval: 1.5)
            case "fail-once":
                if command == "listCollections" && failures.get() == 0 { failures.set(1); throw DBError("injected: the server closed the connection") }
            case "slow-collections": if command == "listCollections" { Thread.sleep(forTimeInterval: 1.0) }
            default: break
            }
        }

        /// One line of what the sidebar has to go on: the window's state, the space's, its items and flags.
        @MainActor func observe(_ tag: String) -> String {
            guard let ws = main.workspaces[c.id] else { return "\(tag): no workspace" }
            let p = ws.primary
            let s = "\(tag): ws \(ws.state) dbs \(ws.databases.count) several \(ws.hasSeveralDatabases) primary '\(p.name)' open \(p.isOpen) space \(p.state) loading \(p.loadingItems) items \(p.items.count) \(SidebarSpaceStatus.of(p, in: ws)) message \(ws.message ?? "-")"
            print("mongo-sidebar: observe \(s)")
            return s
        }

        @MainActor func connect() {
            if main.workspaces[c.id] != nil { main.disconnect(c.id) }
            main.connect(c, password: password, sshPassword: nil, save: false)
            main.sidebarSelection = .connection(c.id)
        }

        if view == "mongo-sidebar-failed" || view == "mongo-sidebar-loading" {
            // Failed: every listCollections fails. Loading: it takes a minute (the picture is taken before).
            MongoDriver.testHook.set { command, _ in
                guard command == "listCollections" else { return }
                if view == "mongo-sidebar-failed" { throw DBError("not authorized on niu_test_shop to execute command { listCollections: 1 }") }
                Thread.sleep(forTimeInterval: 60)
            }
            connect()
            after({ main.workspaces[c.id].map { $0.primary.itemsError != nil || ($0.primary.isOpen && $0.primary.loadingItems) } ?? false }) {
                later(1.0) {
                    print("mongo-sidebar: still \(observe(view))")
                    if view == "mongo-sidebar-loading" { MongoDriver.testHook.set(nil) }
                }
            }
            return
        }

        // 1. Slow listings.
        mode.set("slow")
        connect()
        var samples: [String] = []
        var shellOpenedEarly: Bool?
        @MainActor func sample(_ n: Int, then: @escaping @MainActor () -> Void) {
            guard n > 0 else { then(); return }
            let s = observe("slow t\(60 - n)")
            samples.append(s)
            // While the window says connected and the database's items are not read yet, a click on Shell.
            // The first time rows are shown under the connection (not a spinner), a click on Shell: it must open.
            if shellOpenedEarly == nil, let ws = main.workspaces[c.id], ws.state == .ready,
               ![SidebarSpaceStatus.loading, .connecting].contains(SidebarSpaceStatus.of(ws.space, in: ws)) {
                main.select(.item(c.id, ws.primary.key("action:shell")))
                later(0.05) { shellOpenedEarly = ws.tabs.contains { if case .mongoShell = $0.content { return true }; return false } }
            }
            later(0.1) { sample(n - 1, then: then) }
        }
        sample(60) {
            guard let ws = main.workspaces[c.id] else { check(false, "slow: a workspace"); finish(); return }
            // Before the collections first appear: a sample where the window says connected and the sidebar shows
            // nothing under it, or "No collections".
            let first = samples.firstIndex { !$0.contains("items 0 ") } ?? samples.count
            let silent = samples.prefix(first).filter { $0.contains("ws ready") && ($0.contains("status empty") || $0.contains("status hidden")) }
            check(silent.isEmpty, "slow: never silently empty while the collections are not read yet (\(silent.count) samples)")
            check(shellOpenedEarly == true, "slow: the first rows shown under the connection open when clicked (Shell: \(String(describing: shellOpenedEarly)))")
            check(ws.primary.items.contains { $0.name == "orders" }, "slow: the collections appear (\(ws.primary.items.count))")
            phase2()
        }

        // 2. A failing listing, then a click on the database row.
        @MainActor func phase2() {
            mode.set("fail-once"); failures.set(0)
            connect()
            after({ main.workspaces[c.id].map { $0.state == .ready && $0.primary.isOpen && !$0.primary.loadingItems && failures.get() == 1 } ?? false }) {
                later(0.5) {
                    guard let ws = main.workspaces[c.id] else { return }
                    let s = observe("failed")
                    check(SidebarSpaceStatus.of(ws.primary, in: ws).isFailure, "failed: the database shows its error in place, with Retry (\(s))")
                    // The database row clicked (selected): its collections are read again.
                    main.sidebarSelection = .item(c.id, ws.primary.key("space"))
                    main.select(.item(c.id, ws.primary.key("space")))
                    after({ !ws.primary.loadingItems && !ws.primary.items.isEmpty }, timeout: 8) {
                        _ = observe("after click")
                        check(ws.primary.items.contains { $0.name == "orders" }, "failed: clicking the database row reads its collections again (\(ws.primary.items.count))")
                        phase3()
                    }
                }
            }
        }

        // 3. A reload while one runs: the spinner stays until both are done.
        @MainActor func phase3() {
            guard let ws = main.workspaces[c.id] else { finish(); return }
            mode.set("slow-collections")
            let p = ws.primary
            ws.refreshObjects(in: p)
            later(0.3) {
                ws.refreshObjects(in: p)
                var gaps = 0
                @MainActor func watch(_ n: Int) {
                    // Both reads take 1 s on the serial queue: from 0.3 s to about 2 s one of them is still running.
                    if n > 0 {
                        if !p.loadingItems && n > 3 { gaps += 1; _ = observe("reload gap") }
                        later(0.1) { watch(n - 1) }
                        return
                    }
                    check(gaps == 0, "reload: the loading state holds while a second reload still runs (\(gaps) gaps)")
                    after({ !p.loadingItems }, timeout: 6) {
                        check(p.items.contains { $0.name == "orders" }, "reload: the collections are there after both reloads")
                        finish()
                    }
                }
                watch(14)
            }
        }

        @MainActor func finish() {
            MongoDriver.testHook.set(nil)
            print("mongo-sidebar: done, \(fails) failure(s)")
        }
    }
}
