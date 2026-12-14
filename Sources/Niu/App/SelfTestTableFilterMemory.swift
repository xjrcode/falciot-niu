import AppKit
import SQLite3

/// A table tab's filter kept between launches (`TableFilterMemory`), offline on an invented SQLite table in the
/// self-test's profile:
/// - as data: every operator and every target written and read back; a row with an operator the app does not know, or
///   a malformed one, left out alone (the other rows and tables read); a running filter with such a row not run;
/// - through table tabs: the rows, the combination, the bar and the running filter come back in a new tab after the
///   file is read again (as at a launch), and its first page is already filtered (one page query); a value typed and
///   not applied is kept; the file is written shortly after a change and at quit; Show All keeps the rows and runs
///   nothing; a row on a column the table no longer has shows its error and is not sent; a tab opened by a link keeps
///   the remembered rows (unticked) and does not change what is remembered until the person changes the filter;
///   removing every row forgets the table.
enum SelfTestTableFilterMemory {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        data(check)
        model(root, check)
    }

    // MARK: As data

    static func data(_ check: (Bool, String) -> Void) {
        var rules: [FilterRule] = []
        for (i, op) in FilterOp.allCases.enumerated() {
            let target: FilterTarget = [.any, .raw, .column("email")][i % 3]
            rules.append(FilterRule(enabled: i % 2 == 0, target: target, op: op, value: "v\(i) ‘é’, \"q\"", value2: op.needsSecondValue ? "w\(i)" : ""))
        }
        let st = TableFilterState(rules: rules, combine: .or, showBar: true, running: Array(rules.prefix(2)), runningCombine: .or)
        let back = (try? JSONEncoder().encode(st)).flatMap { try? JSONDecoder().decode(TableFilterState.self, from: $0) }
        check(back == st && Set(rules.map(\.op)).count == FilterOp.allCases.count,
              "filter memory: every operator (\(FilterOp.allCases.count)) and target (any, raw, column), values, ticks, AND/OR, bar and running filter read back")
        let id = UUID()
        let json = """
        {"rules": [
          {"target": {"kind": "column", "column": "email"}, "op": "=", "value": "a@example.com", "id": "\(id.uuidString)"},
          {"target": {"kind": "column", "column": "email"}, "op": "Sounds like", "value": "x"},
          {"target": {"kind": "sideways"}, "op": "="},
          {"op": "="},
          "nonsense",
          {"target": {"kind": "any"}, "op": "Contains", "value": "Lleida", "enabled": false}
        ], "combine": "XOR", "showBar": true,
        "running": [{"target": {"kind": "any"}, "op": "Sounds like", "value": "x"}]}
        """
        let d = try? JSONDecoder().decode(TableFilterState.self, from: Data(json.utf8))
        check(d?.rules.count == 2 && d?.rules.first?.id == id && d?.rules.last?.enabled == false && d?.rules.last?.target == .any
              && d?.combine == .and && d?.showBar == true,
              "filter memory: a row with an unknown operator or target, or malformed, is left out alone; the others read (an unknown AND/OR reads as AND)")
        check(d != nil && d?.running == nil, "filter memory: a running filter with a row that does not read is not run")
    }

    // MARK: Through table tabs

    @MainActor
    static func model(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("filter-memory.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        guard SelfTestBackup.sqliteExec(path, """
            CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, email TEXT, city TEXT, segment TEXT);
            INSERT INTO customers VALUES (1, 'Anna', 'a@example.com', 'Lleida', 'retail'), (2, 'Bru', 'b@example.com', 'Reus', 'retail'),
              (3, 'Cesc', 'c@example.com', 'Vic', 'trade'), (4, 'Dana', 'd@example.com', 'Lleida', 'trade'), (5, 'Eva', 'e@example.com', 'Olot', 'retail');
            CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), total REAL);
            INSERT INTO orders VALUES (10, 1, 5.0), (11, 4, 7.5);
            """) == nil else { check(false, "filter memory: the invented tables made"); return }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest filter memory"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "filter memory: connected"); return }
        @MainActor func open(_ name: String = "customers", link: [LinkFilter.Condition]? = nil) -> TableTabModel? {
            let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: name), link: link)
            m.database = "main"
            return spin(30, until: { !m.loading && !m.columns.isEmpty }) ? m : nil
        }
        @MainActor func settled(_ m: TableTabModel) { _ = spin(15, until: { !m.loading }) }
        func pageQueries(after mark: Int) -> [String] {
            s.recorder.entries(after: mark).map(\.text).filter { $0.hasPrefix("SELECT") && $0.contains("LIMIT") && $0.contains("\"customers\"") }
        }
        func names(_ m: TableTabModel) -> [String] { m.grid.rows.map { $0[1] ?? "" } }
        func fileText() -> String { (try? String(contentsOf: TableFilterMemory.file, encoding: .utf8)) ?? "" }

        guard let m = open() else { check(false, "filter memory: the table tab loads"); return }
        let key = m.widthKey
        defer { TableFilterMemory.set(key, TableFilterState()); TableFilterMemory.save() }
        check(m.filters.isEmpty && m.applied == nil && TableFilterMemory.state(key) == nil, "filter memory: a table never filtered opens without filter rows")

        // Two rows applied with OR, a third typed and not applied, the bar shown.
        var a = FilterRule(); a.target = .column("city"); a.op = .equal; a.value = "Lleida"
        var b = FilterRule(); b.target = .column("segment"); b.op = .equal; b.value = "trade"
        m.filters = [a, b]
        m.combine = .or
        m.showFilters = true
        m.applyAll()
        settled(m)
        var t = FilterRule(); t.target = .any; t.op = .contains; t.value = ""; t.enabled = false
        m.filters.append(t)
        m.filters[2].value = "typed, not applied"
        check(names(m) == ["Anna", "Cesc", "Dana"] && TableFilterMemory.state(key)?.rules.last?.value == "typed, not applied",
              "filter memory: a value being typed is kept at once (in memory), before any Apply")
        _ = spin(1.0, until: { fileText().contains("typed, not applied") })
        check(fileText().contains("typed, not applied") && TableFilterMemory.file.path.hasPrefix(Paths.support.path),
              "filter memory: written to the profile's table-filters.json shortly after the change, without quitting")
        let before = m.filterState

        // A relaunch: the file read again, a new tab of the table; one page query, already filtered.
        TableFilterMemory.save()   // what quitting does
        TableFilterMemory.reloadForTesting()
        let mark = s.recorder.entries(after: 0).last?.id ?? 0
        guard let r = open() else { check(false, "filter memory: the table tab opens again"); return }
        settled(r)
        let pages = pageQueries(after: mark)
        check(r.filters == before.rules && r.combine == .or && r.showFilters && r.applied?.rules == before.running && r.applied?.combine == .or,
              "filter memory: a new tab after a relaunch has the rows (ids, ticks, values, the one not applied), OR, the bar and the running filter")
        check(names(r) == ["Anna", "Cesc", "Dana"] && pages.count == 1 && pages.first?.contains("WHERE") == true,
              "filter memory: its first page is already filtered, one page query (\(pages))")
        check(r.applied?.rules.count == 2, "filter memory: the bottom bar's Filtered chip has what it reads (the running filter: 2 conditions, OR)")

        // Show All: the rows stay, nothing runs, and that is what is remembered.
        r.showAllRows()
        settled(r)
        check(r.filters.count == 3 && TableFilterMemory.state(key)?.running == nil && TableFilterMemory.state(key)?.rules.count == 3,
              "filter memory: Show All keeps the rows and remembers that nothing runs")
        r.applyFilter(r.filters[0].id)
        settled(r)
        check(TableFilterMemory.state(key)?.running == [r.filters[0]], "filter memory: one row applied alone is remembered as such")

        // A link into the table (a new tab): the remembered rows stay (unticked), the link's row runs alone, and what is
        // remembered is not changed by it; the person's next change is.
        let remembered = TableFilterMemory.state(key)
        guard let l = open(link: [LinkFilter.Condition(column: "id", value: "4")]) else { check(false, "filter memory: the link tab opens"); return }
        settled(l)
        check(names(l) == ["Dana"] && l.filters.count == 4 && l.filters.prefix(3).allSatisfy { !$0.enabled } && l.filters[3].target == .column("id")
              && l.linkHolds && TableFilterMemory.state(key) == remembered,
              "filter memory: a tab opened by a link keeps the remembered rows, unticked, runs the link's row, and leaves what is remembered as it was")
        l.toggleFilter(l.filters[0].id)
        check(!l.linkHolds && TableFilterMemory.state(key) == l.filterState && TableFilterMemory.state(key)?.rules.count == 4,
              "filter memory: once the person changes the filter there, the tab's filter (the link's row too) is what is remembered")

        // A column the table no longer has: kept, its error under the row, not sent; the page is the whole table.
        var gone = FilterRule(); gone.target = .column("fax"); gone.op = .equal; gone.value = "123"
        var ok = FilterRule(); ok.target = .column("city"); ok.op = .equal; ok.value = "Reus"
        TableFilterMemory.set(key, TableFilterState(rules: [gone, ok], combine: .and, showBar: false, running: [gone, ok]))
        let mark2 = s.recorder.entries(after: 0).last?.id ?? 0
        guard let g = open() else { check(false, "filter memory: the tab with a lost column opens"); return }
        settled(g)
        let sent = s.recorder.entries(after: mark2).map(\.text).filter { $0.contains("fax") }
        check(g.filters == [gone, ok] && g.applied == nil && g.filterErrors[gone.id]?.contains("fax") == true && g.showFilters
              && names(g).count == 5 && sent.isEmpty,
              "filter memory: a row on a column the table lost is kept with its error, nothing of it is sent, and the filter does not run (as Apply All refuses it)")

        // Removing every row forgets the table, on disk too.
        for id in g.filters.map(\.id) { g.removeFilter(id) }
        TableFilterMemory.save()
        check(TableFilterMemory.state(key) == nil && !fileText().contains(key) && !fileText().contains("Reus"),
              "filter memory: removing every row forgets the table (its values leave the file)")
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
