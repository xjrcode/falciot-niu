import AppKit

/// `rowdetail-shrink`: the Row panel open on a row near the end of the demo's `orders` (in a throwaway copy of the demo
/// file), then the grid changes under it, one way after another, with the panel drawn between each:
/// 1. a filter that returns fewer rows;
/// 2. a page with fewer rows (3 rows a page, the last page has one);
/// 3. a reload after rows were deleted on the server (another connection to the same file);
/// 4. a reload after the table lost columns (ALTER TABLE … DROP COLUMN on the server);
/// 5. Discard while a new row (the last) is shown;
/// 6. a value typed in the panel for the last row, committed after another client added a row above it and the grid
///    was read again: it goes nowhere (that grid's rows are gone), never into the row now at the old position.
/// Prints `rowdetail: PASS|FAIL <what>` per step and `rowdetail: done, <n> failure(s)`; a crash ends the log early (the
/// last `rowdetail: step` line names the step that crashed it).
extension ScreenshotRunner {
    static func rowDetailScene(app: AppDelegate) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("rowdetail: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        guard let demo = app.store.connections.first(where: { $0.kind == .sqlite }) else { check(false, "the demo"); return }
        let server = SQLiteDriver(path: (demo.filePath as NSString).expandingTildeInPath)
        guard (try? server.connect()) != nil else { check(false, "a second connection to the demo file"); return }
        main.connect(demo.id)
        main.sidebarSelection = .connection(demo.id)
        var settled = false
        after({ main.workspaces[demo.id].map { $0.state == .ready && !$0.items.isEmpty } ?? false }) {
            guard let ws = main.workspaces[demo.id] else { return }
            ws.closeTabs(ws.tabs.map(\.id))
            if let o = ws.items.first(where: { $0.name == "orders" }) { ws.openTable(o) }
            later(1.2) { settled = true }
        }
        after({ settled }) {
            guard let ws = main.workspaces[demo.id], case .table(let m)? = ws.activeTab?.content else { check(false, "the orders tab"); return }
            m.showDetail = true
            m.ask = { $0.action() }   // "discard unsaved changes?": yes
            @MainActor func idle() -> Bool { !m.loading && m.pageStarted == nil }
            @MainActor func selectLast() { m.selection = IndexSet(integer: max(0, m.grid.rows.count - 1)) }
            // Each step: set up, change the grid, wait for the panel to be drawn again, check.
            let steps: [(String, @MainActor () -> Void, @MainActor () -> Void, @MainActor () -> Bool)] = [
                ("a filter that returns fewer rows",
                 { selectLast() },
                 { var r = m.newRule(); r.target = .column("status"); r.op = .equal; r.value = "paid"; m.filters = [r]; m.applyAll() },
                 { m.grid.rows.count == 4 }),
                ("",
                 { m.filters = []; m.applyAll() },
                 { },
                 { true }),
                ("", { m.changeLimit(3) }, { }, { m.grid.rows.count == 3 }),
                ("", { m.nextPage() }, { }, { m.offset == 3 }),
                ("", { m.nextPage() }, { }, { m.offset == 6 }),
                ("a page with fewer rows (the last, with one row)",
                 { selectLast() },
                 { m.nextPage() },
                 { m.offset == 9 && m.grid.rows.count == 1 }),
                ("",
                 { m.changeLimit(300) },
                 { },
                 { m.grid.rows.count == 10 }),
                ("a reload after rows were deleted on the server", { selectLast() }, { _ = try? server.execute("DELETE FROM orders WHERE id > 1005"); m.userReload() }, { m.grid.rows.count == 5 }),
                ("a reload after the table lost columns",
                 { selectLast() },
                 { _ = try? server.execute("ALTER TABLE orders DROP COLUMN ordered_at"); _ = try? server.execute("ALTER TABLE orders DROP COLUMN total")
                   m.columns = []; m.userReload(refreshKeys: true) },
                 { m.grid.columns.count == 3 && m.grid.rows.count == 5 }),
                ("Discard while a new row is shown",
                 { m.addRow(); selectLast() },
                 { m.discardAll() },
                 { m.grid.rows.count == 5 && !m.hasChanges }),
            ]
            @MainActor func step(_ i: Int) {
                guard i < steps.count else { typedAfterChange(); return }
                let (what, setUp, change, ok) = steps[i]
                print("rowdetail: step \(i) \(what.isEmpty ? "(set-up)" : what)")
                setUp()
                after({ idle() }) {
                    later(0.5) {
                        change()
                        later(0.3) {
                            after({ idle() }) {
                                later(0.8) {
                                    if !what.isEmpty || !ok() {
                                        check(ok(), "\(what.isEmpty ? "set-up \(i)" : what): the panel is drawn again without a crash (rows \(m.grid.rows.count), columns \(m.grid.columns.count), selection \(Array(m.selection)))")
                                    }
                                    step(i + 1)
                                }
                            }
                        }
                    }
                }
            }
            /// A value typed for the last row, committed (through the panel's own commit) after another client added a
            /// row above it and the grid was read again: it must not land in the row now at the old position.
            @MainActor func typedAfterChange() {
                print("rowdetail: step \(steps.count) a value committed after the grid changed")
                guard let status = m.grid.columns.firstIndex(where: { $0.name == "status" }), m.grid.rows.count == 5 else {
                    check(false, "the status column and five rows (\(m.grid.columns.map(\.name)), \(m.grid.rows.count))"); finish(); return
                }
                let last = m.grid.rows.count - 1
                let commit = RowDetail.commit(m, row: last, col: status)
                _ = try? server.execute("INSERT INTO orders (id, customer_id, status) VALUES (1000, 1, 'new')")
                m.userReload()
                after({ idle() && m.grid.rows.count == 6 }) {
                    later(0.3) {
                        let before = m.grid.rows.map { $0[status] }
                        commit("typed late")
                        let landed = m.grid.rows.indices.filter { m.grid.rows[$0][status] == "typed late" }
                        check(landed.isEmpty && !m.hasChanges,
                              "a commit made for a row of the grid before it was read again writes nothing (it landed in rows \(landed); statuses were \(before.map { $0 ?? "NULL" }))")
                        m.discardAll()
                        gridEditAcrossPage()
                    }
                }
            }
            /// A grid cell being edited (text typed, not committed) when the page changes: the text was typed for a row
            /// of the old page and must not be written into the row now at that index.
            @MainActor func gridEditAcrossPage() {
                print("rowdetail: step \(steps.count + 1) a grid cell being edited when the page changes")
                m.changeLimit(3)
                after({ idle() && m.grid.rows.count == 3 && !m.hasChanges }) {
                    later(0.8) {
                        guard let w = app.window, let t = gridTable(in: w),
                              let c = t.tableColumns.firstIndex(where: { $0.title == "status" }) else {
                            check(false, "the grid and its status column"); finish(); return
                        }
                        t.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                        t.editColumn(c, row: 1, with: nil, select: true)
                        if t.currentEditor() == nil, let cell = t.view(atColumn: c, row: 1, makeIfNecessary: false) as? NSTableCellView, let f = cell.textField {
                            // As a click in the cell does when the table did not start editing itself.
                            _ = w.makeFirstResponder(f)
                        }
                        guard let ed = (t.currentEditor() ?? w.firstResponder) as? NSTextView else {
                            let cell = t.view(atColumn: c, row: 1, makeIfNecessary: false) as? NSTableCellView
                            check(false, "a cell editor opened (key \(w.isKeyWindow), first responder \(w.firstResponder.map { "\(type(of: $0))" } ?? "none"), cell editable \(cell?.textField?.isEditable ?? false))")
                            finish(); return
                        }
                        ed.string = "typed late"
                        m.nextPage()
                        after({ idle() && m.offset == 3 }) {
                            later(0.5) {
                                _ = w.makeFirstResponder(nil)   // whatever editing is left ends here
                                later(0.3) {
                                    let landed = m.grid.rows.indices.filter { m.grid.rows[$0].contains("typed late") }
                                    check(landed.isEmpty && !m.hasChanges,
                                          "text typed in a grid cell of page 1 is not written into page 2 (landed in rows \(landed), changes \(m.hasChanges))")
                                    m.discardAll()
                                    finish()
                                }
                            }
                        }
                    }
                }
            }
            @MainActor func finish() {
                server.close()
                print("rowdetail: done, \(fails) failure(s)")
                app.store.connections.forEach { main.disconnect($0.id) }
                removeThrowawayFolder()
                exit(fails == 0 ? 0 : 1)
            }
            step(0)
        }
    }
}
