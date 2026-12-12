import AppKit

/// `values-pg-grid`, `values-pg-row`, `values-pg-keys` (need NIU_MCP_PG_URL): a table of invented orders with an
/// enum (`niu_test_status`), two booleans and a jsonb column, created on the test server and dropped at exit.
/// - grid: the chevrons and TRUE / FALSE; the enum list opened on a cell, typed into (`<path>-list.png`).
/// - row: a row selected; the Row panel's enum dropdown, boolean menu and coloured JSON field.
/// - keys: real clicks and key presses posted to the event queue on a boolean cell: space toggles, n sets NULL,
///   t sets TRUE; Return on the enum cell opens its list. Prints `values: PASS|FAIL <what>` lines.
extension ScreenshotRunner {
    static let valuesViews: Set<String> = ["values-pg-grid", "values-pg-row", "values-pg-keys"]

    static func valuesScene(app: AppDelegate, view: String, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("values: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        guard let text = ProcessInfo.processInfo.environment["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host else {
            check(false, "needs NIU_MCP_PG_URL"); return
        }
        let main = app.main
        main.screenshot = false
        var c = ConnectionConfig()
        c.kind = .postgres
        c.name = "Shop"
        c.tag = .staging
        c.host = host; c.port = u.port ?? DBKind.postgres.defaultPort
        c.user = u.user ?? ""; c.database = String(u.path.dropFirst())
        let password = u.password ?? ""
        var cc = c
        cc.password = password
        let d = PostgresDriver(config: cc)
        guard (try? d.connect()) != nil else { check(false, "cannot reach the server"); return }
        let drop = "DROP TABLE IF EXISTS public.niu_test_values; DROP TYPE IF EXISTS public.niu_test_status"
        _ = try? d.execute(drop)
        _ = try? d.execute("""
            CREATE TYPE public.niu_test_status AS ENUM ('pending', 'paid', 'shipped', 'cancelled', 'refunded');
            CREATE TABLE public.niu_test_values (id int PRIMARY KEY, status public.niu_test_status NOT NULL DEFAULT 'pending',
              gift boolean, paid boolean NOT NULL DEFAULT false, details jsonb, note text);
            INSERT INTO public.niu_test_values VALUES
              (1001, 'paid', false, true, '{"items": [{"sku": "TEE-RED-M", "qty": 2, "price": 19.5}], "coupon": null, "express": true}', 'Leave at the door'),
              (1002, 'shipped', true, true, '{"items": [{"sku": "MUG-01", "qty": 1, "price": 9.9}], "coupon": "WELCOME10", "express": false}', NULL),
              (1003, 'pending', NULL, false, '{"items": [], "coupon": null}', 'Customer asked to call before delivery, any weekday after five in the afternoon'),
              (1004, 'cancelled', false, false, NULL, NULL),
              (1005, 'refunded', true, true, '{"items": [{"sku": "CAP-BLUE", "qty": 1, "price": 14}], "express": true}', 'Refunded in full');
            """)
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            _ = try? d.execute(drop)
            d.close()
        }
        app.store.upsert(c)
        main.resort()
        main.connect(c, password: password, sshPassword: nil, save: false)
        main.sidebarSelection = .connection(c.id)
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }

        after({ main.workspaces[c.id].map { $0.state == .ready && !$0.loadingItems && $0.items.contains { $0.name == "niu_test_values" } } ?? false }) {
            guard let ws = main.workspaces[c.id], let t = ws.items.first(where: { $0.name == "niu_test_values" }) else { return }
            ws.openTable(t)
            guard case .table(let m)? = ws.activeTab?.content else { check(false, "the table tab"); return }
            after({ !m.loading && !m.grid.rows.isEmpty && m.grid.choiceColumns.count == 3 }) {
                let col = { (n: String) in m.grid.columns.firstIndex { $0.name == n } ?? 0 }
                check(m.grid.choiceColumns == [col("status"), col("gift"), col("paid")] && m.grid.boolColumns == [col("gift"), col("paid")],
                      "the enum and the two booleans have value lists")
                guard let w = app.window, let table = valuesGrid(in: w) else { check(false, "the grid"); return }
                switch view {
                case "values-pg-grid":
                    m.selection = [1]
                    later(0.5) {
                        let r = table.frameOfCell(atColumn: tableColumn(table, col("status")), row: 1)
                        ChoicePopover.show(m.valueChoices(row: 1, col: col("status")) ?? [], current: m.grid.rows[1][col("status")], relativeTo: r, of: table) { _ in }
                        later(0.8) {
                            if let pw = NSApp.windows.first(where: { $0.isVisible && $0 !== w && $0.className.contains("Popover") }) {
                                _ = photograph(pw, to: path.replacingOccurrences(of: ".png", with: "-list.png"))
                            } else { check(false, "the list's window") }
                        }
                    }
                case "values-pg-row":
                    m.showDetail = true
                    m.selection = [0]
                default:
                    keys(m, table, w, col("gift"), col("status"), check) {
                        // "Manage values…" of the enum: Enum Types opens filtered to the type, selected; asked again
                        // with Enum Types already open (filter cleared, the table tab in front), the same.
                        let tableTab = ws.selectedTab
                        m.manageValues(col("status"))
                        @MainActor func enumTab() -> EnumTypesTabModel? { if case .enumTypes(let e)? = ws.activeTab?.content { return e }; return nil }
                        @MainActor func filtered(_ e: EnumTypesTabModel) -> Bool {
                            e.selected?.name == "niu_test_status" && e.filter == "niu_test_status"
                                && e.shown.first?.name == "niu_test_status" && e.shown.allSatisfy { $0.name.contains("niu_test_status") }
                        }
                        after({ enumTab().map { !$0.loading && $0.selected != nil } ?? false }) {
                            guard let e = enumTab() else { return }
                            check(filtered(e), "Manage values… opens Enum Types filtered to the type, selected first (\(e.filter), \(e.shown.map(\.name)), of \(e.types.count))")
                            e.filter = ""
                            e.selection = nil
                            ws.selectedTab = tableTab
                            later(0.3) {
                                m.manageValues(col("status"))
                                later(0.5) {
                                    check(enumTab().map(filtered) ?? false, "with Enum Types already open, Manage values… filters and selects again")
                                    print("values: done, \(fails) failure(s)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func tableColumn(_ t: NSTableView, _ dataColumn: Int) -> Int {
        t.tableColumns.firstIndex { $0.identifier.rawValue == "c\(dataColumn)" } ?? 0
    }

    private static func valuesGrid(in w: NSWindow) -> GridTableView? {
        var found: GridTableView?
        func walk(_ v: NSView) { if found == nil, let t = v as? GridTableView, !t.isHiddenOrHasHiddenAncestor { found = t }; v.subviews.forEach(walk) }
        if let c = w.contentView { walk(c) }
        return found
    }

    /// Real events on row 0's `gift` (false): a click, space (→ TRUE), n (→ NULL), t (→ TRUE), f (→ FALSE); then
    /// Return on `status` opens the list.
    private static func keys(_ m: TableTabModel, _ table: GridTableView, _ w: NSWindow, _ gift: Int, _ status: Int,
                             _ check: @escaping (Bool, String) -> Void, done: @escaping @MainActor () -> Void) {
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        func center(_ col: Int) -> NSPoint {
            let r = table.frameOfCell(atColumn: tableColumn(table, col), row: 0)
            return table.convert(NSPoint(x: r.minX + 12, y: r.midY), to: nil)
        }
        w.makeFirstResponder(table)
        postClick(at: center(gift), in: w)
        let steps: [(UInt16, Int, Cell, String)] = [(49, 32, "t", "space toggles FALSE to TRUE"), (45, 110, nil, "n sets NULL"),
                                                     (17, 116, "t", "t sets TRUE"), (3, 102, "f", "f sets FALSE")]
        func step(_ i: Int) {
            guard i < steps.count else {
                postClick(at: center(status), in: w)
                later(0.4) {
                    postKey(36, 13, in: w)
                    later(0.8) {
                        check(ChoicePopover.isShown, "Return on the enum cell opens its list")
                        ChoicePopover.close()
                        done()
                    }
                }
                return
            }
            let (code, ch, want, what) = steps[i]
            postKey(code, ch, in: w)
            later(0.4) {
                let v = m.grid.rows[0][gift]
                check(v == want && m.isEdited(row: 0, col: gift) == (want != "f"), "a real key on a boolean cell: \(what) (\(v ?? "NULL"); focus \(w.firstResponder.map { String(describing: type(of: $0)) } ?? "none"))")
                step(i + 1)
            }
        }
        later(0.6) {
            check(table.selectedRowIndexes == [0], "a real click selects the row")
            step(0)
        }
    }
}
