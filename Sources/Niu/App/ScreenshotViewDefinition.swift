import AppKit

/// Screenshot scenes of a view's Definition mode.
///
/// - `viewdef-sqlite`: the demo's `order_summary`, a column added to its query and formatted with a real ⌘I in the
///   editor (a key event handed to the window's key-equivalent handling, as `format-keys` does); the tab says it has
///   unsaved changes.
/// - `viewdef-sqlite-review`: the same edit in Review Changes: SQLite's DROP and CREATE, labelled as such.
/// - `viewdef-sqlite-error`: a query naming a missing column, saved from the window: the save fails, the error is shown
///   in the tab, the draft stays.
/// - `viewdef-pg`, `viewdef-pg-matview`: a real PostgreSQL server (`NIU_MCP_PG_URL`): a view with options whose
///   query drops a column (the server refuses, shown in place), and a materialized view (read-only). The objects are
///   named `niu_test_*` and dropped before the process exits.
///
/// Prints `viewdef: PASS|FAIL <what>` and `viewdef: done, <n> failure(s)`.
extension ScreenshotRunner {
    static let viewDefinitionViews: Set<String> = ["viewdef-sqlite", "viewdef-sqlite-review", "viewdef-sqlite-error", "viewdef-pg", "viewdef-pg-matview"]

    static func viewDefinitionScene(app: AppDelegate, view: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("viewdef: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        let pg = view.hasPrefix("viewdef-pg")
        let viewName = pg ? (view == "viewdef-pg-matview" ? "niu_test_order_months" : "niu_test_order_totals") : "order_summary"
        var id: UUID
        if pg {
            guard let text = ProcessInfo.processInfo.environment["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host else {
                print("screenshot: \(view) needs NIU_MCP_PG_URL"); return
            }
            var c = ConnectionConfig()
            c.kind = .postgres; c.name = "Shop"; c.tag = .staging
            c.host = host; c.port = u.port ?? DBKind.postgres.defaultPort
            c.user = u.user ?? ""; c.database = String(u.path.dropFirst())
            let password = u.password ?? ""
            preparePG(c, password: password)
            app.store.upsert(c)
            main.resort()
            main.connect(c, password: password, sshPassword: nil, save: false)
            id = c.id
        } else {
            guard let demo = app.store.connections.first(where: { $0.kind == .sqlite }) else { check(false, "the demo"); return }
            main.connect(demo.id)
            id = demo.id
        }
        main.sidebarSelection = .connection(id)
        var settled = false
        after({ main.workspaces[id].map { $0.state == .ready && !$0.loadingItems && $0.items.contains { $0.name == viewName } } ?? false }) {
            later(1.0) { settled = true }
        }
        after({ settled }) {
            guard let ws = main.workspaces[id], let item = ws.items.first(where: { $0.name == viewName }) else { return }
            ws.closeTabs(ws.tabs.map(\.id))
            ws.openTable(item)
            guard let tab = ws.activeTab, case .table(let m) = tab.content else { check(false, "the view's tab"); return }
            m.mode = .definition
            var loaded = false
            after({ m.viewDefinition != nil && !m.viewLoading }) { later(0.6) { loaded = true } }
            after({ loaded }) {
                guard let def = m.viewDefinition else { return }
                switch view {
                case "viewdef-sqlite": sqliteFormat(app: app, ws: ws, tab: tab, m: m, def: def, check: check, later: later) { print("viewdef: done, \(fails) failure(s)") }
                    return
                case "viewdef-sqlite-review":
                    m.viewDraft = def.body.replacingOccurrences(of: "SELECT c.name,", with: "SELECT c.name, c.city,")
                    let p = ws.pendingChanges
                    check(p.count == 1 && p[0].statement.hasPrefix("DROP VIEW \"order_summary\";\nCREATE VIEW \"order_summary\" AS")
                          && p[0].label.contains(String(format: L("%@ · view dropped and created again in one transaction"), "order_summary")),
                          "Review Changes lists SQLite's drop and create as one change, saying so (\(p.map(\.label)))")
                    ws.reviewing = true
                case "viewdef-sqlite-error":
                    m.viewDraft = def.body.replacingOccurrences(of: "SELECT c.name,", with: "SELECT c.nickname,")
                    var done: Bool?
                    ws.applyPending { done = $0 }
                    after({ done != nil }) {
                        check(done == false && ws.applyFailure?.changeID == m.viewChangeID && ws.applyFailure?.message.contains("nickname") == true
                              && m.viewChanged && m.viewDefinition?.body == def.body,
                              "a failing save is named in the tab, the draft and the view stay (\(ws.applyFailure?.message ?? "no failure"))")
                        later(0.3) { main.banner = nil }
                        print("viewdef: done, \(fails) failure(s)")
                    }
                    return
                case "viewdef-pg":
                    check(def.head == "CREATE OR REPLACE VIEW \"public\".\"niu_test_order_totals\" WITH (security_barrier=true) AS",
                          "PostgreSQL: CREATE OR REPLACE with the view's options (\(def.head))")
                    m.viewDraft = "SELECT customer_id\nFROM public.niu_test_orders\nGROUP BY customer_id"
                    var done: Bool?
                    ws.applyPending { done = $0 }
                    after({ done != nil }) {
                        check(done == false && ws.applyFailure?.changeID == m.viewChangeID && (ws.applyFailure?.message ?? "").contains("column"),
                              "PostgreSQL refuses a dropped column; the error is the tab's (\(ws.applyFailure?.message ?? "no failure"))")
                        later(0.3) { main.banner = nil }
                        print("viewdef: done, \(fails) failure(s)")
                    }
                    return
                case "viewdef-pg-matview":
                    m.viewDraft = "SELECT 1"
                    check(def.materialized && !def.editable && def.readOnly != nil && !m.viewChanged && ws.pendingChanges.isEmpty,
                          "a materialized view is read-only; typing changes nothing")
                default: break
                }
                print("viewdef: done, \(fails) failure(s)")
            }
        }
    }

    /// `viewdef-sqlite`: a column added on one line, then a real ⌘I in the editor formats it.
    @MainActor
    private static func sqliteFormat(app: AppDelegate, ws: WorkspaceModel, tab: WorkspaceTab, m: TableTabModel, def: ViewDefinition,
                                     check: @escaping (Bool, String) -> Void, later: @escaping (Double, @escaping @MainActor () -> Void) -> Void,
                                     done: @escaping @MainActor () -> Void) {
        guard let w = app.window, let tv = m.viewEditor.textView else { check(false, "the Definition editor"); done(); return }
        m.viewDraft = def.body.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "SELECT c.name,", with: "SELECT c.name, c.city,")
        later(0.4) {
            w.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: 3, length: 0))
            if let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: w.windowNumber, context: nil, characters: "i", charactersIgnoringModifiers: "i",
                                         isARepeat: false, keyCode: 34) {
                // A background app does not offer ⌘ keys to the window itself: the key equivalent goes its way here.
                if !w.performKeyEquivalent(with: ev) { _ = NSApp.mainMenu?.performKeyEquivalent(with: ev) }
            }
            later(0.6) {
                check(m.viewDraft.hasPrefix("SELECT\n  c.name,\n  c.city,") && tv.string == m.viewDraft,
                      "a real ⌘I in the Definition editor formats the query (\(m.viewDraft.prefix(40).replacingOccurrences(of: "\n", with: "⏎")))")
                check(m.viewChanged && tab.unsaved == 1 && ws.pendingChanges.count == 1 && m.hasAnyChanges,
                      "the edited definition is an unsaved change of the tab and of the window")
                tv.setSelectedRange(NSRange(location: 0, length: 0))
                done()
            }
        }
    }

    /// The PostgreSQL objects of the pictures, dropped at exit.
    private static func preparePG(_ c: ConnectionConfig, password: String) {
        var cc = c
        cc.password = password
        let d = PostgresDriver(config: cc)
        guard (try? d.connect()) != nil else { return }
        func drop() {
            _ = try? d.execute("DROP MATERIALIZED VIEW IF EXISTS public.niu_test_order_months")
            _ = try? d.execute("DROP VIEW IF EXISTS public.niu_test_order_totals")
            _ = try? d.execute("DROP TABLE IF EXISTS public.niu_test_orders")
        }
        drop()
        for st in ["CREATE TABLE public.niu_test_orders (id serial PRIMARY KEY, customer_id int, total numeric(10,2), ordered_at date)",
                   "INSERT INTO public.niu_test_orders (customer_id, total, ordered_at) VALUES (1, 84.80, '2026-05-02'), (2, 59.00, '2026-05-03'), (1, 29.00, '2026-06-06')",
                   "CREATE VIEW public.niu_test_order_totals WITH (security_barrier = true) AS SELECT customer_id, sum(total) AS total FROM public.niu_test_orders GROUP BY customer_id",
                   "CREATE MATERIALIZED VIEW public.niu_test_order_months AS SELECT date_trunc('month', ordered_at)::date AS month, sum(total) AS total FROM public.niu_test_orders GROUP BY 1"] {
            _ = try? d.execute(st)
        }
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            drop()
            d.close()
        }
    }
}
