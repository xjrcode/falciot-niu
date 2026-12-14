import AppKit

/// Screenshot scenes of a table tab's sections (Data / Structure / Definition / Info) in its header:
/// - header-structure, header-info: the demo's `orders` on Structure and on Info;
/// - header-view: the demo's view `order_summary` on Definition;
/// - header-narrow: an invented SQLite table with a very long name, at the window's minimum size, the sidebar and the
///   Row panel open on a row; `header-narrow: <what> ok|FAILED` lines check that the three segments are in the header,
///   inside the window;
/// - header-narrow-unsaved: the same with a cell edit staged, so Discard, Review… and Save Changes share the header
///   with the sections (which may become a pop-up there: the line says which);
/// - header-routine: a function's tab, for comparison (its buttons in the same place). SQLite has no functions and
///   the real scene (routine-pg) needs a server: this one opens the tab of an invented function on the demo and shows
///   an invented definition in it.
extension ScreenshotRunner {
    static let headerSectionViews: Set<String> = ["header-structure", "header-info", "header-view", "header-narrow", "header-narrow-unsaved",
                                                  "header-routine"]

    static let longTableName = "customer_loyalty_programme_membership_history_with_regional_breakdown"

    /// The demo scenes (header-structure, header-info, header-view), once the demo database is ready.
    static func headerSectionsDemo(_ view: String, _ ws: WorkspaceModel) {
        if view == "header-routine" {
            let r = RoutineRef(schema: nil, name: "order_total", arguments: "order_id integer", kind: .function, result: "numeric")
            ws.openRoutine(r)
            guard case .routine(let m)? = ws.activeTab?.content else { return }
            after({ !m.loading }) {
                m.error = nil
                let text = "CREATE FUNCTION order_total(order_id integer) RETURNS numeric\nLANGUAGE sql STABLE\nAS $$\n"
                    + "  SELECT sum(quantity * unit_price) FROM order_lines WHERE order_lines.order_id = order_total.order_id\n$$;"
                m.definition = RoutineDefinition(text: text, editable: text)
            }
            return
        }
        let name = view == "header-view" ? "order_summary" : "orders"
        after({ ws.items.contains { $0.name == name } }) {
            guard let t = ws.items.first(where: { $0.name == name }) else { return }
            ws.openTable(t)
            guard case .table(let m)? = ws.activeTab?.content else { return }
            after({ !m.loading && !m.columns.isEmpty }) {
                m.mode = view == "header-structure" ? .structure : view == "header-info" ? .info : .definition
            }
        }
    }

    /// header-narrow, on its own invented database.
    static func headerNarrowScene(app: AppDelegate, unsaved: Bool) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())/long-name.sqlite").path
        try? FileManager.default.removeItem(atPath: file)
        let sql = "CREATE TABLE \(longTableName) (id INTEGER PRIMARY KEY, member TEXT, region TEXT, points INTEGER); "
            + "INSERT INTO \(longTableName) VALUES (1, 'Laia Vidal', 'Lleida', 320), (2, 'Oriol Mas', 'Tarragona', 85), (3, 'Nora Pons', 'Girona', 1210);"
        guard SelfTestBackup.sqliteExec(file, sql) == nil else { print("header-narrow: the invented table FAILED"); return }
        var c = ConnectionConfig()
        c.name = "Loyalty"; c.kind = .sqlite; c.tag = .staging; c.filePath = file
        app.store.upsert(c)
        main.resort()
        main.connect(c.id)
        main.sidebarSelection = .connection(c.id)
        if let w = app.window { var f = w.frame; f.size = w.minSize; w.setFrame(f, display: true) }
        after({ main.workspaces[c.id].map { $0.state == .ready && $0.items.contains { $0.name == longTableName } } ?? false }) {
            guard let ws = main.workspaces[c.id], let t = ws.items.first(where: { $0.name == longTableName }) else { return }
            ws.openTable(t)
            guard case .table(let m)? = ws.activeTab?.content else { return }
            after({ !m.loading && !m.grid.rows.isEmpty }) {
                m.selection = IndexSet(integer: 0)
                m.showDetail = true
                if unsaved { m.edit(row: 1, col: 2, value: "Reus") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated { checkNarrow(app, unsaved: unsaved) } }
            }
        }
    }

    /// The sections' segments: on screen whole, in the window, in the header band (above the first hairline under it),
    /// right of the title's text.
    @MainActor
    private static func checkNarrow(_ app: AppDelegate, unsaved: Bool) {
        guard let w = app.window, let content = w.contentView else { return }
        func report(_ what: String, _ ok: Bool, _ detail: String = "") {
            print("header-narrow: \(what) \(ok ? "ok" : "FAILED")\(ok || detail.isEmpty ? "" : " (\(detail))")")
        }
        var anchors: [SegmentAnchorView] = []
        func walk(_ v: NSView) {
            if let a = v as? SegmentAnchorView, !a.isHiddenOrHasHiddenAncestor { anchors.append(a) }
            v.subviews.forEach(walk)
        }
        walk(content)
        let frames = anchors.map { $0.convert($0.bounds, to: nil) }
        // The header band: the top 130 pt of the window (the tab strip and the header); the Row panel's Table / A–Z
        // sits lower.
        let bounds = content.bounds
        let header = frames.filter { bounds.maxY - $0.maxY < 130 }
        report("the window at its minimum width (\(Int(w.frame.width)) pt)", w.frame.width <= w.minSize.width + 1)
        if unsaved {
            // With Discard, Review… and Save Changes there the sections may become a pop-up; either is whole.
            print("header-narrow: the sections are \(header.isEmpty ? "a pop-up" : "a segmented control (\(header.count) segments)")")
        } else {
            report("the sections in the header as a segmented control (\(header.count) segments)", header.count == 3)
        }
        report("every segment inside the window", header.allSatisfy { bounds.contains($0) }, header.map { "\($0)" }.joined(separator: " "))
    }
}
