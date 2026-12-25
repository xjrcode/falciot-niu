import AppKit

/// Screenshot scenes of the table tab's filter bar, special values, Export… and Import…, on the demo SQLite database
/// (its throwaway copy: the dry run of `table-import` reads it, nothing is written).
///
/// Views: table-filters (three rows, one unticked, joined with OR and applied), table-values (NULL, DEFAULT and an
/// empty string staged, and a field's value menu drawn open), table-export (the sheet over a filtered table),
/// table-import (an invented CSV mapped onto customers, upsert by id, dry run done), and table-keys: the filter bar's
/// shortcuts sent as key events through the application (as typing does), with `filter-keys: <name> ok|FAILED` lines,
/// then ⌘F in the SQL editor, which must open its find bar and leave the table's filter bar alone. surface-filters (two
/// filter rows, one unticked, the first applied and focused, the Row panel open on a row) and surface-plain (the same
/// table without the filter bar): the chrome surface around the grid.
extension ScreenshotRunner {
    static let tableViews: Set<String> = ["table-filters", "table-values", "table-export", "table-import", "table-keys",
                                          "surface-filters", "surface-plain", "table-pivot", "table-pivot-two", "table-pivot-colours", "table-chart",
                                          "table-chart-lines", "table-chart-pie", "table-chart-marked", "table-chart-series", "table-chart-names",
                                          "table-pivot-year", "table-chart-year"]

    static func tableScene(_ view: String, _ ws: WorkspaceModel) {
        let name = ["table-filters", "table-export", "table-keys", "surface-filters", "surface-plain"].contains(view)
            || view.hasPrefix("table-pivot") || view.hasPrefix("table-chart") ? "orders" : "customers"
        // After the tab the demo window opens by itself (orders), or that one would end up in front.
        after({ ws.activeTab != nil }) {
            guard let t = ws.items.first(where: { $0.name == name }) else { return }
            ws.openTable(t)
            guard case .table(let m)? = ws.activeTab?.content else { return }
            after({ !m.loading && !m.grid.rows.isEmpty && !m.columns.isEmpty }) {
                switch view {
                case "table-filters": filters(m)
                case "table-values": values(m)
                case "table-export": export(m)
                case "table-keys": keys(m, ws)
                case "surface-filters", "surface-plain": surface(m, filters: view == "surface-filters")
                case "table-pivot", "table-pivot-two", "table-pivot-colours", "table-chart", "table-chart-lines", "table-chart-pie", "table-chart-marked",
                     "table-chart-series", "table-chart-names": summary(m, view)
                case "table-pivot-year", "table-chart-year": year(m, ws, view)
                default: importCSV(m)
                }
            }
        }
    }

    private static func rule(_ column: String?, _ op: FilterOp, _ value: String, enabled: Bool = true) -> FilterRule {
        var r = FilterRule()
        r.target = column.map { .column($0) } ?? .any
        r.op = op
        r.value = value
        r.enabled = enabled
        return r
    }

    /// The website's pictures: a year of invented orders added first, the sidebar hidden. table-pivot-year (month by
    /// status, with the colours) and table-chart-year (a line per status, three months marked).
    private static func year(_ m: TableTabModel, _ ws: WorkspaceModel, _ view: String) {
        guard let d = ws.session.sql else { return }
        final class Done { var on = false }
        let done = Done()
        let months = ["2025-06", "2025-07", "2025-08", "2025-09", "2025-10", "2025-11", "2025-12", "2026-01", "2026-02", "2026-03", "2026-04", "2026-05"]
        let counts = [14, 12, 9, 17, 20, 27, 32, 18, 16, 21, 24, 26]
        let states = ["shipped", "paid", "shipped", "paid", "shipped", "pending", "shipped", "paid", "cancelled", "shipped", "paid", "refunded", "pending"]
        var rows: [String] = []
        for (k, month) in months.enumerated() {
            for i in 0..<counts[k] {
                let n = rows.count
                rows.append("(\(2001 + n), \(1 + (n * 7) % 5), '\(states[(n * 5 + k) % states.count])', \(18 + (n * 37 + k * 11) % 140).\(n % 2 == 0 ? "5" : "9"), '\(month)-\(String(format: "%02d", 1 + (i * 3) % 28))')")
            }
        }
        let sql = "INSERT INTO orders (id, customer_id, status, total, ordered_at) VALUES " + rows.joined(separator: ", ")
        (NSApp.delegate as? AppDelegate)?.main.columnVisibility = .detailOnly
        Task {
            do { try await ws.session.perform { try d.execute(sql) } } catch { print("screenshot: \(view): \(error)") }
            done.on = true
        }
        after({ done.on }) {
            m.reload()
            after({ !m.loading && m.grid.rows.count > 200 }) {
                m.showDetail = false
                m.summary.chosen = SummarySpec(rows: ["ordered_at"], column: "status", value: "total", function: .sum)
                if view == "table-chart-year" { m.summary.chart = .lines; m.summary.marked = 4...6 }
                m.summary.view = view == "table-chart-year" ? .chart : .pivot
            }
        }
    }

    /// table-pivot (the orders' total by month and status), table-pivot-two (by status then customer, the days across, two values),
    /// table-chart (the total by status, bars), table-chart-series (by customer too, stacked), table-chart-names (long names, some marked), table-chart-lines (by month, one line per status), table-chart-pie.
    private static func summary(_ m: TableTabModel, _ view: String) {
        m.showDetail = false
        switch view {
        case "table-pivot-colours": m.summary.chosen = SummarySpec(rows: ["ordered_at"], column: "status", value: "total", function: .sum, dates: .day)
        case "table-pivot": m.summary.chosen = SummarySpec(rows: ["ordered_at"], column: "status", value: "total", function: .sum)
        case "table-pivot-two":
            m.summary.chosen = SummarySpec(rows: ["status", "customer_id"], columns: ["ordered_at"],
                                           values: [SummaryValue(column: "total", function: .sum), SummaryValue()], dates: .day, sort: .value)
        case "table-chart-lines": m.summary.chosen = SummarySpec(rows: ["ordered_at"], column: "status", value: "total", function: .sum)
        case "table-chart-marked":
            m.summary.chosen = SummarySpec(rows: ["ordered_at"], value: "total", function: .sum, dates: .day)
            m.summary.chart = .bars
            m.summary.marked = 1...3
        case "table-chart-series": m.summary.chosen = SummarySpec(rows: ["status"], column: "customer_id", value: "total", function: .sum, sort: .value)
        case "table-chart-names":
            m.summary.chosen = SummarySpec(rows: ["status", "ordered_at", "customer_id"], column: "status", value: "total", function: .sum, sort: .value)
            m.summary.marked = 1...3
        case "table-chart-pie": m.summary.chosen = SummarySpec(rows: ["status"]); m.summary.chart = .pie
        default: m.summary.chosen = SummarySpec(rows: ["status"], value: "total", function: .sum, sort: .value)
        }
        m.summary.view = view.hasPrefix("table-pivot") ? .pivot : .chart
        let s = m.summary.summary(of: m.grid)
        print("screenshot: summary \(view): \(s.rows.count) rows, across \(s.columnKeys), grand \(SummaryFormat.text(s.grand)), dates \(s.datesDown)")
    }

    private static func surface(_ m: TableTabModel, filters: Bool) {
        if filters {
            m.filters = [rule("status", .equal, "paid"), rule("total", .greater, "50", enabled: false)]
            m.showFilters = true
            m.applyAll()
            m.focus(m.filters[0].id)
        } else {
            m.showFilters = false
        }
        after({ !m.loading }) {
            m.selection = IndexSet(integer: 0)
            m.showDetail = true
        }
    }

    private static func filters(_ m: TableTabModel) {
        m.filters = [rule("status", .equal, "paid"), rule("customer_id", .inList, "2, 5", enabled: false), rule("total", .greater, "50")]
        m.combine = .or
        m.showFilters = true
        m.applyAll()
        m.focus(m.filters[2].id)
    }

    private static func values(_ m: TableTabModel) {
        func col(_ n: String) -> Int { m.grid.columns.firstIndex { $0.name == n } ?? 0 }
        m.edit(row: 1, col: col("city"), value: "")
        m.edit(row: 4, col: col("city"), value: nil)
        m.setDefault(row: 2, col: col("created_at"))
        m.selection = IndexSet(integer: 2)
        m.showDetail = true
        FieldEditor.screenshotMenu = "created_at"
    }

    private static func export(_ m: TableTabModel) {
        m.filters = [rule("status", .inList, "paid, shipped")]
        m.showFilters = true
        m.applyAll()
        after({ m.applied != nil && !m.loading && m.total != nil }) {
            m.beginExport()
            guard let e = m.exportSheet else { return }
            e.fileName = "comandes-pagades.csv"
            e.options.csv.delimiter = ";"
            e.options.csv.decimalComma = true
            e.options.csv.bom = true
            // The customer left out, and the date moved up after the id.
            if let i = e.choices.firstIndex(where: { $0.column.name == "customer_id" }) { e.choices[i].include = false }
            if let i = e.choices.firstIndex(where: { $0.column.name == "ordered_at" }) { e.choices.insert(e.choices.remove(at: i), at: 1) }
        }
    }

    /// Invented rows: two customers of the demo (by id) and two new ones; the header's names differ from the table's.
    static let demoImportCSV = """
    id;nom;correu;ciutat;alta;notes
    3;Laia Vidal;laia.vidal@example.com;Lleida;2026-02-11 09:05:00;canvi de correu
    6;Oriol Mas;oriol@example.com;Tarragona;;s'ha mudat
    9;Martina Serra;martina@example.com;Figueres;2026-06-01 10:00:00;
    10;Biel Torrent;;Olot;;sense correu

    """

    private static func importCSV(_ m: TableTabModel) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("clients-botiga.csv")
        try? demoImportCSV.write(to: url, atomically: true, encoding: .utf8)
        cleanups.append { try? FileManager.default.removeItem(at: url) }
        m.beginImport()
        guard let im = m.importSheet else { return }
        im.load(url)
        after({ !im.mappings.isEmpty }) {
            // The names that differ are mapped by hand, as the person would; "notes" stays skipped.
            im.setTarget(1, "name")
            im.setTarget(2, "email")
            im.setTarget(3, "city")
            im.setTarget(4, "created_at")
            im.mode = .upsert
            im.keys = ["id"]
            im.run(dry: true)
        }
    }

    // MARK: keys

    /// A key press routed as AppKit routes one typed in the key window (a screenshot run is in the background, so the
    /// window is not key and the application would drop it): with ⌘, the window's key equivalents (its SwiftUI
    /// shortcuts) first, then the menu bar; otherwise the window's keyDown.
    private static func press(_ window: NSWindow, _ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = []) {
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { continue }
            if t == .keyDown && mods.contains(.command) {
                if !window.performKeyEquivalent(with: e) { _ = NSApp.mainMenu?.performKeyEquivalent(with: e) }
            } else {
                window.sendEvent(e)
            }
        }
    }

    /// Runs `steps` one after another, `gap` frames apart (SwiftUI needs frames to show the bar and move the focus).
    private static func sequence(_ steps: [() -> Void], gap: Int = 20) {
        guard let first = steps.first else { return }
        var waited = 0
        after({ waited += 1; return waited >= gap }) {
            first()
            sequence(Array(steps.dropFirst()), gap: gap)
        }
    }

    private static func keys(_ m: TableTabModel, _ ws: WorkspaceModel) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else {
            print("filter-keys: setup FAILED (no window)"); return
        }
        m.showFilters = false
        m.filters = []
        var passed = 0, failed = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok { passed += 1 } else { failed += 1 }
            print("filter-keys: \(name) \(ok ? "ok" : "FAILED")\(ok ? "" : " (\(detail()))")")
            fflush(stdout)
        }
        var queryEditor: NSTextView?
        sequence([
            { press(window, "f", 3, .command) },
            { check("⌘F shows the bar with one row", m.showFilters && m.filters.count == 1, "shown \(m.showFilters), rows \(m.filters.count)")
              press(window, "i", 34, .command) },
            { check("⌘I adds a row", m.filters.count == 2, "rows \(m.filters.count)")
              check("the new row has the focus", m.focusedFilter == m.filters.last?.id)
              press(window, "b", 11, .command) },
            { check("⌘B unticks the focused row", m.filters.last?.enabled == false, "ticks \(m.filters.map(\.enabled))")
              press(window, "b", 11, .command) },
            { check("⌘B ticks it again", m.filters.last?.enabled == true, "ticks \(m.filters.map(\.enabled))")
              m.addFilter(after: m.filters.last?.id) },
            // The ⌫ key types U+007F; U+0008 is what SwiftUI's `.delete` names: each removes exactly one row.
            { press(window, "\u{7F}", 51, [.command, .shift]) },
            { check("⇧⌘⌫ (as the ⌫ key types it) removes the focused row", m.filters.count == 2, "rows \(m.filters.count)")
              press(window, "\u{8}", 51, [.command, .shift]) },
            { check("⇧⌘⌫ (U+0008) removes the focused row", m.filters.count == 1, "rows \(m.filters.count)")
              if let id = m.filters.first?.id, let i = m.filters.firstIndex(where: { $0.id == id }) {
                  m.filters[i].target = .column("status"); m.filters[i].op = .equal; m.filters[i].value = "paid"
              }
              press(window, "\r", 36, .command) },
            { check("⌘↩ applies the ticked rows", m.applied?.sql.contains("'paid'") == true, "applied \(m.applied?.sql ?? "nil")")
              press(window, "\u{1B}", 53) },
            { check("Esc hides the bar", !m.showFilters)
              check("Esc keeps the filter", m.applied != nil)
              press(window, "f", 3, .command) },
            { check("⌘F shows it again, rows kept", m.showFilters && m.filters.count == 1, "shown \(m.showFilters), rows \(m.filters.count)")
              ws.openQueryTab("SELECT * FROM orders WHERE status = 'paid'") },
            { guard case .query(let q)? = ws.activeTab?.content, let tv = q.editor.textView else {
                  check("query tab opens", false); return
              }
              queryEditor = tv
              window.makeFirstResponder(tv)
              // What the Find… menu item (⌘F) runs, with this window as the key one.
              let item = NSMenuItem()
              item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
              (NSApp.delegate as? AppDelegate)?.find(in: window, item) },
            { let bar = queryEditor?.enclosingScrollView?.isFindBarVisible == true
              check("⌘F in the SQL editor opens its find bar", bar)
              check("⌘F in the SQL editor leaves the table's bar alone", m.showFilters && m.filters.count == 1)
              print("filter-keys: \(passed) ok, \(failed) failed"); fflush(stdout) },
        ])
    }
}
