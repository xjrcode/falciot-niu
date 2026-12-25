import SwiftUI

/// The summaries behind the Pivot and Chart views (`Summary`): groups, functions, dates, order and totals.
enum SelfTestSummary {
    /// The pane takes the room it is given: it never asks its window for more (a window grows to its content's
    /// smallest size, and then cannot be made smaller).
    @MainActor
    static func sizes(_ check: (Bool, String) -> Void) {
        var rows: [[Cell]] = []
        for i in 0..<400 { rows.append(["\(i)", "2026-01-\(String(format: "%02d", i % 28 + 1))", "store \(i % 90)", "item \(i % 7)", "\(i)", "1.5"]) }
        let data = GridData(columns: ["id", "day", "store", "item", "qty", "price"].map { ColumnInfo(name: $0) }, rows: rows, version: 1)
        for (view, spec) in [(ResultView.pivot, SummarySpec(rows: ["store"], column: "item", value: "qty", function: .sum)),
                             (.chart, SummarySpec(rows: ["store"], value: "qty", function: .sum)),
                             (.chart, SummarySpec(rows: ["day"], column: "item", value: "qty", function: .sum))] {
            let m = SummaryModel()
            m.view = view; m.chosen = spec
            let host = NSHostingController(rootView: SummaryPane(model: m, data: data, scope: String(repeating: "A long note. ", count: 20), widthKey: "t"))
            let least = host.sizeThatFits(in: CGSize(width: 10, height: 10))
            check(least.width <= 320 && least.height <= 260, "summary: the \(view.rawValue) pane fits a small room (asks for \(Int(least.width)) × \(Int(least.height)) at least)")
        }
    }

    /// A stretch marked on a table's chart becomes the table's filter.
    @MainActor
    static func tableFilter(_ check: (Bool, String) -> Void) {
        let path = NSTemporaryDirectory() + "niu-marked-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = SelfTestBackup.sqliteExec(path, """
            CREATE TABLE sales (id INTEGER PRIMARY KEY, day TEXT, store TEXT, qty INTEGER);
            INSERT INTO sales VALUES (1, '2026-01-05', 'North', 2), (2, '2026-01-31 23:10:00', 'South', 4), (3, '2026-02-01', 'North', 1),
                                     (4, '2026-03-09', NULL, 7), (5, '2026-04-02', 'East', 3);
            """)
        var c = ConnectionConfig()
        c.name = "Selftest marked"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        func settle(_ m: TableTabModel) async { for _ in 0..<500 where m.loading { try? await Task.sleep(nanoseconds: 10_000_000) } }
        let m: TableTabModel? = SelfTestBackup.wait(15) { () -> TableTabModel? in
            do { try await s.connect() } catch { return nil }
            guard let d = s.sql else { return nil }
            let m = TableTabModel(session: s, driver: d, table: TableRef(name: "sales"))
            for _ in 0..<500 where m.loading || m.grid.rows.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
            return m
        } ?? nil
        guard let m, m.grid.rows.count == 5 else { check(false, "marked filter: the table loads"); return }
        func mark(_ fields: [SummaryFilter.Field], _ groups: [[String]]) {
            let cond = SummaryFilter.condition(fields: fields, groups: groups, ordered: true, dialect: m.dialect) ?? ""
            m.filterByMarked(SummaryFilter.rules(fields: fields, groups: groups, ordered: true), condition: cond)
            _ = SelfTestBackup.wait(10) { try? await Task.sleep(nanoseconds: 50_000_000); await settle(m) }
        }
        let day = SummaryFilter.Field(name: "day", dated: true), store = SummaryFilter.Field(name: "store")
        mark([day], [["2026-01"], ["2026-02"]])
        check(m.grid.rows.map { $0[0] ?? "" } == ["1", "2", "3"] && m.filters.count == 2 && m.showFilters && m.applied?.rules.count == 2,
              "marked filter: two months are two rows of the bar, and the last day's evening is kept (\(m.grid.rows.count) rows, \(m.applied?.sql ?? "-"))")
        mark([day], [["2026-01"]])
        check(m.grid.rows.map { $0[0] ?? "" } == ["1", "2"] && m.filters.count == 3 && m.filters.filter(\.enabled).count == 2,
              "marked filter: a narrower stretch reuses the row that says the same and unticks the one it replaces (\(m.filters.count) rows)")
        mark([store], [["North"], ["NULL"]])
        check(m.grid.rows.map { $0[0] ?? "" } == ["1"] && m.filters.last?.target == .raw && m.filters.filter(\.enabled).count == 3,
              "marked filter: what the rows cannot say goes in as one SQL row, with the other columns' rows kept (\(m.applied?.sql ?? "-"))")

        // Rows joined with OR: the stretch narrows what the filter gives, as one row with the filter in use.
        m.filters = []; m.applied = nil
        m.reload(keepPage: false)
        _ = SelfTestBackup.wait(10) { try? await Task.sleep(nanoseconds: 50_000_000); await settle(m) }
        mark([store], [["North"]])
        let north = m.grid.rows.map { $0[0] ?? "" }
        m.combine = .or
        mark([day], [["2026-01"]])
        let both = m.grid.rows.map { $0[0] ?? "" }
        check(!north.isEmpty && Set(both).isSubset(of: Set(north)) && m.filters.filter(\.enabled).count == 1
              && m.filters.last?.target == .raw && (m.filters.last?.value.contains(") AND (") ?? false),
              "marked filter: with OR the stretch narrows the rows the filter gives (\(north) then \(both), \(m.applied?.sql ?? "-"))")
        m.combine = .and

        // A page that is not every row: the summary is the server's, of the whole table with its filter.
        m.filters = []; m.applied = nil
        m.limit = 2
        m.reload(keepPage: false)
        _ = SelfTestBackup.wait(10) { try? await Task.sleep(nanoseconds: 50_000_000); await settle(m) }
        let source = m.summarySource
        m.summary.remote = source.map(m.summaryRemote)
        m.summary.chosen = SummarySpec(rows: ["store"], value: "qty", function: .sum)
        m.summary.run(m.grid)
        _ = SelfTestBackup.wait(10) { for _ in 0..<500 where !m.summary.current(m.grid) && m.summary.failed == nil { try? await Task.sleep(nanoseconds: 10_000_000) } }
        let whole = m.summary.summary(of: m.grid)
        check(m.grid.rows.count == 2 && source == "SELECT * FROM \"sales\"" && whole.rows.map(\.labels) == [["East"], ["North"], ["South"], ["NULL"]]
              && whole.grand == 17 && m.summary.failed == nil,
              "server pivot: a table's page of \(m.grid.rows.count) rows is summarised over the whole table (\(whole.rows.count) groups, \(m.summary.failed ?? "no error"))")
        m.limit = 300
        m.reload(keepPage: false)
        _ = SelfTestBackup.wait(10) { try? await Task.sleep(nanoseconds: 50_000_000); await settle(m) }
        check(m.grid.rows.count == 5 && m.summarySource == nil, "server pivot: a table whose page holds every row is summarised from the page")
    }

    /// A statement's summary worked out by the server (GROUP BY) is the one its rows give here, and Run as Pivot
    /// reads only the statement's first rows.
    @MainActor
    static func server(_ check: (Bool, String) -> Void) {
        let path = NSTemporaryDirectory() + "niu-serverpivot-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        var values: [String] = []
        let stores = ["'North'", "'South'", "'East'", "NULL"], items = ["'Lamp'", "'Desk'", "'Chair'"]
        for i in 0..<520 {
            let day = String(format: "2025-%02d-%02d", i % 12 + 1, i % 27 + 1) + (i % 5 == 0 ? " 23:10:00" : "")
            values.append("(\(i + 1), '\(day)', \(stores[i % 4]), \(items[i % 3]), \(i % 9 == 0 ? "NULL" : "\(i % 7)"), \(Double(i % 6) * 0.25 + 1))")
        }
        _ = SelfTestBackup.sqliteExec(path, "CREATE TABLE sales (id INTEGER PRIMARY KEY, day TEXT, store TEXT, item TEXT, qty INTEGER, price REAL);"
                                          + "INSERT INTO sales VALUES " + values.joined(separator: ", ") + ";")
        var c = ConnectionConfig()
        c.name = "Selftest server pivot"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let statement = "SELECT * FROM sales WHERE id > 20"
        let all: ResultSet? = SelfTestBackup.wait(15) { () -> ResultSet? in
            do { try await s.connect() } catch { return nil }
            guard let d = s.sql else { return nil }
            return try? await s.perform { try d.query(statement) }
        } ?? nil
        guard let all, let d = s.sql, all.rows.count == 500 else { check(false, "server pivot: the rows load"); return }
        let columns = all.columns.map(\.name)
        let specs: [(String, SummarySpec)] = [
            ("months", SummarySpec(rows: ["day"], value: "qty", function: .sum)),
            ("quarters across stores", SummarySpec(rows: ["day"], columns: ["store"], values: [SummaryValue(column: "qty", function: .sum), SummaryValue(column: "price", function: .average)], dates: .quarter)),
            ("two columns down, by value", SummarySpec(rows: ["store", "item"], values: [SummaryValue(), SummaryValue(column: "qty", function: .count), SummaryValue(column: "qty", function: .min), SummaryValue(column: "qty", function: .max)], sort: .value)),
            ("different values, with totals", SummarySpec(rows: ["day"], columns: ["item"], values: [SummaryValue(column: "store", function: .distinct), SummaryValue(column: "qty", function: .sum)], dates: .year)),
            ("different values, nothing across", SummarySpec(rows: ["store"], value: "item", function: .distinct)),
            ("days", SummarySpec(rows: ["day"], value: "price", function: .sum, dates: .day)),
            ("each date", SummarySpec(rows: ["item"], column: "day", value: "qty", function: .sum, dates: .exact)),
        ]
        for (name, spec) in specs {
            let here = Summary.make(columns: columns, rows: all.rows, spec: spec)
            let dated = Summary.dated(columns: columns, rows: all.rows, spec: spec)
            var asked = 0
            let there: Summary? = SelfTestBackup.wait(15) { () -> Summary? in
                try? await s.perform { try SummarySQL.make(statement: statement, spec: spec, dated: dated, dialect: d.dialect) { try d.query($0).rows } }
            } ?? nil
            _ = try? SummarySQL.make(statement: statement, spec: spec, dated: dated, dialect: .sqlite) { _ in asked += 1; return [] }
            let same = there.map { $0.rows == here.rows && $0.columnKeys == here.columnKeys && $0.totals == here.totals && $0.grands == here.grands
                && $0.rowDated == here.rowDated && $0.datesDown == here.datesDown && $0.valueTitles == here.valueTitles } ?? false
            check(same && !here.rows.isEmpty, "server pivot: \(name) is the summary the rows give (\(here.rows.count) rows, \(asked) statements)")
        }
        // The statement to read: one row per group down and across.
        let spec = specs[1].1
        let here = Summary.make(columns: columns, rows: all.rows, spec: spec)
        let sql = SummarySQL.readable(statement: statement + ";", spec: spec, dated: ["day"], dialect: .sqlite) ?? ""
        let groups: ResultSet? = SelfTestBackup.wait(15) { try? await s.perform { try d.query(sql) } } ?? nil
        let cells = here.rows.reduce(0) { $0 + $1.values.enumerated().filter { $0.offset % 2 == 0 && $0.element != nil }.count }
        check(groups?.rows.count == cells && groups?.columns.map(\.name) == ["day", "store", "sum_qty", "avg_price"] && sql.contains("GROUP BY"),
              "server pivot: Open as SQL gives the GROUP BY statement, one row per group (\(groups?.rows.count ?? -1) of \(cells))")

        // Run as Pivot: the first rows only, the summary asked of the server when Summarise is pressed.
        let q = QueryTabModel(session: s, driver: d, text: statement + ";")
        q.runAsPivot()
        _ = SelfTestBackup.wait(15) { for _ in 0..<1000 where q.running || q.results.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) } }
        let data = q.editor(0)?.grid ?? GridData(columns: [], rows: [], version: 0)
        check(q.results.first?.rows.count == SummarySQL.sample && q.sampled != nil && q.summary.remote != nil && q.summary.view == .pivot && q.lastRun == statement + ";",
              "server pivot: Run as Pivot reads the first \(SummarySQL.sample) rows and shows the pivot (\(q.results.first?.rows.count ?? -1) rows)")
        q.summary.chosen = spec
        let before = q.summary.summary(of: data)
        check(before.rows.isEmpty && !q.summary.current(data), "server pivot: nothing is asked of the server until Summarise")
        q.summary.run(data)
        _ = SelfTestBackup.wait(15) { for _ in 0..<1000 where !q.summary.current(data) && q.summary.failed == nil { try? await Task.sleep(nanoseconds: 10_000_000) } }
        check(q.summary.summary(of: data).rows == here.rows && q.summary.failed == nil && q.summary.working == nil,
              "server pivot: the tab's pivot is of every row of the statement, not of the rows read")
        q.summary.chosen = SummarySpec(rows: ["store"], value: "qty", function: .sum)
        check(q.summary.summary(of: data).rows == here.rows && !q.summary.current(data), "server pivot: another choice keeps the summary there was until Summarise")
        q.text = "UPDATE sales SET qty = 0 WHERE id < 0"
        q.note = nil
        q.runAsPivot()
        check(q.note != nil && !q.running && q.sampled != nil, "server pivot: a statement that writes is not run as a pivot")
        q.text = statement
        q.run(all: true)
        _ = SelfTestBackup.wait(15) { for _ in 0..<1000 where q.running || q.results.first?.rows.count != 500 { try? await Task.sleep(nanoseconds: 10_000_000) } }
        check(q.results.first?.rows.count == 500 && q.sampled == nil && q.summary.remote == nil, "server pivot: Run reads every row again and the summaries are made here")
    }

    /// The chart draws its groups in the order a clicked title put the pivot in.
    @MainActor
    static func chartOrder(_ check: (Bool, String) -> Void) {
        let rows: [[Cell]] = [["b", "5"], ["a", "9"], ["c", "1"], ["a", "1"]]
        let s = Summary.make(columns: ["name", "qty"], rows: rows, spec: SummarySpec(rows: ["name"], value: "qty", function: .sum))
        let plain = SummaryPlot(s, kind: .bars).categories
        let byValue = SummaryPlot(s, kind: .bars, sort: GridSort(column: 1, ascending: true)).categories
        let byName = SummaryPlot(s, kind: .lines, sort: GridSort(column: 0, ascending: false)).categories
        check(plain == ["a", "b", "c"] && byValue == ["c", "b", "a"] && byName == ["c", "b", "a"]
              && SummaryPlot(s, kind: .bars, sort: GridSort(column: 9, ascending: true)).categories == plain,
              "summary: the chart keeps the order of the pivot's clicked title (\(byValue.joined(separator: " ")))")
    }

    /// The names at the left of the bars: as wide as the longest, never more than a third of the pane.
    @MainActor
    static func chartNames(_ check: (Bool, String) -> Void) {
        let short = SummaryChart.namesWidth(["Reus", "Tarragona"], in: 900), one = SummaryChart.namesWidth(["Reus"], in: 900)
        let long = SummaryChart.namesWidth([String(repeating: "Tarragona ", count: 60)], in: 900)
        check(one > 10 && short > one && short < 150 && long == 300 && SummaryChart.namesWidth([], in: 900) < 10,
              "summary: the bars' names take their own width, up to a third of the pane (\(one), \(short), \(long))")
    }

    /// The colours of the series: one for each that a chart can draw, none like another. The distance is OKLab's, times
    /// 100: under about 10 two of them read as the same in a legend.
    @MainActor
    static func seriesColours(_ check: (Bool, String) -> Void) {
        func lab(_ v: UInt32) -> [Double] {
            func part(_ s: UInt32) -> Double {
                let x = Double((v >> s) & 0xFF) / 255
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            let r = part(16), g = part(8), b = part(0)
            let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
            let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
            let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
            return [0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                    1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                    0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s]
        }
        func closest(_ colours: [UInt32]) -> Double {
            let labs = colours.map(lab)
            var least = Double.infinity
            for i in labs.indices { for j in labs.indices where j > i {
                least = min(least, 100 * zip(labs[i], labs[j]).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot())
            } }
            return least
        }
        let least = SeriesColours.palette.flatMap { [$0.light, $0.dark] }.map { SourceColour.contrast($0, SeriesColours.ink($0)) }.min() ?? 0
        check(least >= 4.5, "summary: the numbers over a pie's slices can be read (\(least.formatted(.number.precision(.fractionLength(1)))):1 at least)")
        let p = SeriesColours.palette, light = closest(p.map(\.light)), dark = closest(p.map(\.dark))
        check(p.count >= SummaryPlot.maxSeries && p.count >= SummaryPlot.limit(.pie) && light >= 14 && dark >= 14,
              "summary: a colour for every series of a chart, none like another (closest: light \(Int(light)), dark \(Int(dark)))")
    }

    /// The pie's slice under the pointer.
    @MainActor
    static func pieSlice(_ check: (Bool, String) -> Void) {
        let f = CGRect(x: 100, y: 50, width: 300, height: 200), v = [1.0, 1, 2]
        func at(_ x: CGFloat, _ y: CGFloat) -> Int? { SummaryChart.sector(at: CGPoint(x: x, y: y), in: f, values: v, inner: 0.55) }
        check(at(310, 90) == 0 && at(310, 210) == 1 && at(170, 150) == 2 && at(250, 150) == nil && at(120, 60) == nil && at(249, 60) == 2,
              "summary: the pie knows the slice under the pointer, and nothing in its hole or outside it")
    }

    /// Colours by value: only when asked for, each value over the largest of its kind, the totals untouched, and the
    /// text readable over the strongest tint.
    @MainActor
    static func pivotColours(_ check: (Bool, String) -> Void) {
        let rows: [[Cell]] = [["North", "Lamp", "2"], ["North", "Desk", "-10"], ["South", "Lamp", "5"], ["East", "Desk", nil]]
        let s = Summary.make(columns: ["store", "item", "qty"], rows: rows, spec: SummarySpec(rows: ["store"], column: "item", value: "qty", function: .sum))
        check(SummaryFormat.grid(s, version: 1).heat.isEmpty, "pivot colours: none unless asked for")
        func tinted(_ json: String) -> Bool? { (try? JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)))?.pivotTinted }
        check(AppSettings().pivotTinted && tinted("{}") == true && tinted(#"{"pivotColours":false}"#) == true && tinted(#"{"pivotTinted":false}"#) == false,
              "pivot colours: on by default, also with the settings of 0.7.1; off once turned off")
        // Columns: store, Desk, Lamp, Total; rows: East, North, South, Total.
        let g = SummaryFormat.grid(s, version: 1, heat: true)
        check(g.heat.count == 3 && g.rows.count == 4 && g.heat[1] == [nil, -1, 0.2] && g.heat[2][2] == 0.5 && g.heat[0][1] == nil,
              "pivot colours: each value over the largest, by its size; none on names, empty values and totals (\(g.heat))")
        let turned = SummaryFormat.grid(s, version: 1, sort: GridSort(column: 2, ascending: false), heat: true)
        check(turned.rows[0][0] == "South" && turned.heat[0][2] == 0.5, "pivot colours: they follow the rows' order")
        let two = Summary.make(columns: ["store", "item", "qty"], rows: rows,
                               spec: SummarySpec(rows: ["store"], columns: [], values: [SummaryValue(column: "qty", function: .sum), SummaryValue()]))
        let h = SummaryFormat.grid(two, version: 1, heat: true).heat
        check(h.map { $0.compactMap { $0 }.max() ?? 0 }.max() == 1 && h.count == 3, "pivot colours: two values are each measured with their own (\(h))")
        check(HeatColours.fill(0) == nil && HeatColours.fill(.nan) == nil && HeatColours.fill(1) === HeatColours.fill(3) && HeatColours.fill(1) !== HeatColours.fill(-1),
              "pivot colours: nothing at zero, one hue above it and another below")
        for (name, ground) in [(NSAppearance.Name.aqua, [0xFFFFFF, 0xF4F5F5]), (.darkAqua, [0x1E1E1E, 0x2A2A2A])] as [(NSAppearance.Name, [UInt32])] {
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                for v in [1.0, -1.0] {
                    for g in ground {
                        guard let tint = HeatColours.fill(v)?.usingColorSpace(.sRGB), let text = NSColor.labelColor.usingColorSpace(.sRGB) else { check(false, "pivot colours: the tint"); continue }
                        let c = SourceColour.contrast(over(text, over(tint, g)), over(tint, g))
                        check(c >= 4.5, String(format: "pivot colours: the text reads over the strongest tint (%@ %+.0f, %.1f)", name.rawValue, v, c))
                    }
                }
            }
        }
    }

    /// A see-through colour over an opaque one.
    private static func over(_ c: NSColor, _ ground: UInt32) -> UInt32 {
        let a = Double(c.alphaComponent)
        func mix(_ x: CGFloat, _ s: UInt32) -> UInt32 { UInt32((Double(x) * 255 * a + Double((ground >> s) & 0xFF) * (1 - a)).rounded()) << s }
        return mix(c.redComponent, 16) | mix(c.greenComponent, 8) | mix(c.blueComponent, 0)
    }

    /// A click on a pivot's column title puts its rows in that column's order.
    @MainActor
    static func pivotOrder(_ check: (Bool, String) -> Void) {
        pivotColours(check)

        let rows: [[Cell]] = [["North", "Lamp", "2"], ["North", "Desk", "9"], ["South", "Lamp", "4"], ["East", "Desk", "1"], ["East", "Lamp", nil]]
        let s = Summary.make(columns: ["store", "item", "qty"], rows: rows, spec: SummarySpec(rows: ["store"], column: "item", value: "qty", function: .sum))
        func first(_ sort: GridSort?, byValue: Bool = false) -> [String] {
            SummaryFormat.grid(s, version: 1, sort: sort, byValue: byValue).rows.map { $0[0] ?? "" }
        }
        // Columns: store, Desk, Lamp, Total.
        let plain = SummaryFormat.grid(s, version: 1)
        check(first(nil) == ["East", "North", "South", L("Total")] && plain.sorted == GridSort(column: 0, ascending: true)
              && SummaryFormat.grid(s, version: 1, byValue: true).sorted == GridSort(column: 3, ascending: false),
              "pivot order: without a click the arrow is on the title the summary's own order follows")
        check(first(GridSort(column: 0, ascending: false)) == ["South", "North", "East", L("Total")]
              && first(GridSort(column: 3, ascending: false)) == ["North", "South", "East", L("Total")]
              && first(GridSort(column: 3, ascending: true)) == ["East", "South", "North", L("Total")],
              "pivot order: a clicked title orders the rows by its names or its values, the totals last")
        check(first(GridSort(column: 1, ascending: true)) == ["East", "North", "South", L("Total")]
              && first(GridSort(column: 1, ascending: false)) == ["North", "East", "South", L("Total")]
              && first(GridSort(column: 9, ascending: true)) == first(nil),
              "pivot order: rows with no value there come last either way; a column that is not there orders nothing")
        let two = Summary.make(columns: ["store", "item", "qty"], rows: rows, spec: SummarySpec(rows: ["store", "item"], value: "qty", function: .sum))
        check(SummaryFormat.grid(two, version: 1).rows.map { $0[0] ?? "" } == ["East", "", "North", "", "South", L("Total")]
              && SummaryFormat.grid(two, version: 1, sort: GridSort(column: 2, ascending: false)).rows.map { $0[0] ?? "" } == ["North", "South", "North", "East", "East", L("Total")],
              "pivot order: ordered by a clicked title, every row carries its group's name")
    }

    /// What SQL Server needs of a statement read inside another, and the columns no statement can be read by.
    static func nested(_ check: (Bool, String) -> Void) {
        let cte = "WITH t AS (SELECT 1 AS a) -- note\nSELECT a FROM t ORDER BY a;"
        let n = QueryRewrite.nested(SummarySQL.bare(cte) ?? "", dialect: .sqlserver)
        check(n.definitions == "WITH t AS (SELECT 1 AS a)" && n.body == "SELECT a FROM t ORDER BY a OFFSET 0 ROWS",
              "server pivot: SQL Server gets a WITH's definitions apart and its ORDER BY with OFFSET 0 ROWS (\(n))")
        let first = SummarySQL.first(5, of: SummarySQL.bare(cte) ?? "", dialect: .sqlserver)
        check(first == "WITH t AS (SELECT 1 AS a),\nniu_src AS (\nSELECT a FROM t ORDER BY a OFFSET 0 ROWS\n)\nSELECT TOP 5 * FROM niu_src AS src",
              "server pivot: on SQL Server the statement goes after its own definitions, as one more (\(first))")
        let top = QueryRewrite.nested("SELECT TOP 5 a FROM t ORDER BY a", dialect: .sqlserver)
        let paged = QueryRewrite.nested("SELECT a FROM t ORDER BY a OFFSET 2 ROWS", dialect: .sqlserver)
        let union = QueryRewrite.nested("SELECT TOP 5 a FROM t UNION SELECT a FROM u ORDER BY a", dialect: .sqlserver)
        let inner = QueryRewrite.nested("SELECT a FROM (SELECT TOP 3 a FROM t ORDER BY a) x", dialect: .sqlserver)
        check(top.body.hasSuffix("ORDER BY a") && paged.body.hasSuffix("OFFSET 2 ROWS") && union.body.hasSuffix("ORDER BY a OFFSET 0 ROWS")
              && inner.body.hasSuffix(") x") && top.definitions == nil,
              "server pivot: an ORDER BY that TOP or OFFSET already allows is left alone, and so is one further in")
        let other = SummarySQL.first(5, of: "WITH t AS (SELECT 1 AS a) SELECT a FROM t ORDER BY a", dialect: .postgres)
        check(other == "SELECT * FROM (\nWITH t AS (SELECT 1 AS a) SELECT a FROM t ORDER BY a\n) AS src LIMIT 5",
              "server pivot: the other engines take the statement as it is")
        check(SummarySQL.unusable(["id", "name", "ID", "", "name", "qty"]) == ["ID", "", "name"] && SummarySQL.unusable(["a", "b"]).isEmpty,
              "server pivot: columns there twice or without a name are told (\(SummarySQL.unusable(["id", "name", "ID", "", "name", "qty"])))")
    }

    /// Many rows are summarised off the main thread: the pane is given what there was, then the summary.
    @MainActor
    static func background(_ check: (Bool, String) -> Void) {
        var rows: [[Cell]] = []
        for i in 0..<(SummaryModel.inline + 10_000) { rows.append(["store \(i % 7)", "\(i % 5)"]) }
        let data = GridData(columns: ["store", "qty"].map { ColumnInfo(name: $0) }, rows: rows, version: 1)
        let m = SummaryModel()
        m.view = .pivot
        m.chosen = SummarySpec(rows: ["store"], value: "qty", function: .sum)
        let first = m.summary(of: data)
        let done: Bool? = SelfTestBackup.wait(20) {
            for _ in 0..<1500 where m.summary(of: data).rows.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
            return m.working == nil
        }
        let want = Summary.make(columns: ["store", "qty"], rows: rows, spec: m.chosen)
        check(first.rows.isEmpty && done == true && m.summary(of: data).rows == want.rows && want.rows.count == 7,
              "summary: many rows are summarised off the main thread, and the pane gets the same summary")
        // The same rows in a grid of another version (a query's result once its model is replaced): not made again.
        let serial = m.serial
        var again = data
        again.version = 99
        let same = m.summary(of: again)
        let quiet: Bool? = SelfTestBackup.wait(5) { try? await Task.sleep(nanoseconds: 300_000_000); return m.working == nil && m.serial == serial }
        check(same.rows == want.rows && quiet == true, "summary: many rows shown again under another grid version are not summarised again")
        // Rows changed: they are no longer the rows held, whatever the version says.
        var edited = again
        edited.rows[0][1] = "1000"
        let changed: Bool? = SelfTestBackup.wait(20) {
            _ = m.summary(of: edited)
            for _ in 0..<1500 where m.serial == serial { try? await Task.sleep(nanoseconds: 10_000_000) }
            return m.serial != serial
        }
        let wantEdited = Summary.make(columns: ["store", "qty"], rows: edited.rows, spec: m.chosen)
        check(changed == true && m.summary(of: edited).rows == wantEdited.rows && wantEdited.rows != want.rows,
              "summary: many rows with one changed are summarised again, with the version left as it was")
        m.chosen = SummarySpec(rows: ["qty"])
        let stale = m.summary(of: edited)
        m.cancel()
        check(stale.rows == wantEdited.rows && m.view == .grid && m.working == nil, "summary: while another is worked out the last one stays, and Cancel goes back to the grid")
    }

    static func run(_ check: (Bool, String) -> Void) {
        let columns = ["id", "day", "store", "item", "qty", "price"]
        let rows: [[Cell]] = [
            ["1", "2026-01-05", "North", "Lamp", "2", "10.50"],
            ["2", "2026-01-20 10:00:00", "North", "Desk", "1", "100"],
            ["3", "2026-02-02", "South", "Lamp", "4", "10.50"],
            ["4", "2026-02-03", "South", "Lamp", "1", nil],
            ["5", "2026-04-01", nil, "Desk", "3", "n/a"],
            ["6", "2026-04-09", "North", "Lamp", "5", "9.25"],
        ]
        func d(_ s: String) -> Decimal { Decimal(string: s)! }
        func make(_ spec: SummarySpec) -> Summary { Summary.make(columns: columns, rows: rows, spec: spec) }

        check(Summary.number("-12.50") == d("-12.5") && Summary.number("1e3") == d("1000") && Summary.number("12 ") == nil
              && Summary.number("1,5") == nil && Summary.number("") == nil && Summary.number("abc") == nil && Summary.number("-") == nil,
              "summary: only plain numbers are numbers")
        check(Summary.looksLikeDate("2026-01-05") && Summary.looksLikeDate("2026-01-05T10:00:00Z") && Summary.looksLikeDate("2026-01-05 10:00")
              && !Summary.looksLikeDate("2026-01") && !Summary.looksLikeDate("2026-01-05x") && !Summary.looksLikeDate("North"),
              "summary: a date is yyyy-mm-dd, alone or with a time")
        check(SummaryDates.month.label("2026-04-09") == "2026-04" && SummaryDates.quarter.label("2026-04-09") == "2026-Q2"
              && SummaryDates.quarter.label("2026-12-31") == "2026-Q4" && SummaryDates.year.label("2026-04-09 10:00") == "2026"
              && SummaryDates.day.label("2026-04-09T10:00") == "2026-04-09" && SummaryDates.month.label("North") == "North",
              "summary: dates are grouped by year, quarter, month and day")

        // A stretch marked on a chart, as a condition.
        func span(_ s: String) -> String? { SummaryFilter.span(s).map { $0.from + ".." + $0.to } }
        check(span("2026") == "2026-01-01..2027-01-01" && span("2026-Q4") == "2026-10-01..2027-01-01" && span("2026-12") == "2026-12-01..2027-01-01"
              && span("2026-02") == "2026-02-01..2026-03-01" && span("2024-02-29") == "2024-02-29..2024-03-01" && span("2026-12-31") == "2026-12-31..2027-01-01"
              && span("2026-02-30") == nil && span("2026-Q5") == nil && span("2026-13") == nil && span("North") == nil && span("2026-01-05 10:00") == nil,
              "summary filter: a date group runs from its first day to the first day after it")
        typealias F = SummaryFilter.Field
        func cond(_ f: [F], _ g: [[String]], ordered: Bool = true, _ d: SQLDialect = .postgres) -> String? {
            SummaryFilter.condition(fields: f, groups: g, ordered: ordered, dialect: d)
        }
        let day = F(name: "day", dated: true), store = F(name: "store"), qty = F(name: "qty", numbers: true)
        check(cond([day], [["2026-01"], ["2026-02"], ["2026-04"]]) == #""day" >= '2026-01-01' AND "day" < '2026-05-01'"#,
              "summary filter: months in order are one range, to before the first day after the last")
        check(cond([day], [["2026-04"], ["2026-01"], ["2026-02"]], ordered: false)
              == #"("day" >= '2026-01-01' AND "day" < '2026-03-01' OR "day" >= '2026-04-01' AND "day" < '2026-05-01')"#,
              "summary filter: months not in order join only where they touch")
        check(cond([store], [["North"], ["O'Hara"], ["NULL"]]) == #"("store" IN ('North', 'O''Hara') OR "store" IS NULL)"#
              && cond([store], [["North"]], .sqlserver) == "[store] = N'North'" && cond([store], [["NULL"]]) == #""store" IS NULL"#,
              "summary filter: names are listed, quoted for the dialect, NULL apart")
        check(cond([qty], [["2"], ["3"], ["5"]]) == #""qty" BETWEEN 2 AND 5"# && cond([qty], [["2"], ["5"]], ordered: false) == #""qty" IN (2, 5)"#
              && cond([F(name: "day")], [["2026-01-05"], ["2026-01-20 10:00:00"]]) == #""day" BETWEEN '2026-01-05' AND '2026-01-20 10:00:00'"#,
              "summary filter: numbers and single dates in order are BETWEEN the first and the last")
        check(cond([store, day], [["North", "2026-01"], ["South", "2026-02"]], .mysql)
              == "(`store` = 'North' AND `day` >= '2026-01-01' AND `day` < '2026-02-01')\n   OR (`store` = 'South' AND `day` >= '2026-02-01' AND `day` < '2026-03-01')"
              && cond([store], []) == nil,
              "summary filter: several columns down give one condition per group")
        check(SummaryFilter.select(table: "\"t\"", filter: "a = 1", condition: "b = 2") == "SELECT *\nFROM \"t\"\nWHERE (a = 1)\n  AND (b = 2);"
              && SummaryFilter.select(table: "t", filter: " ", condition: "b = 2") == "SELECT *\nFROM t\nWHERE b = 2;"
              && SummaryFilter.select(statement: "SELECT 1 AS b;\n", condition: "b = 2") == "SELECT *\nFROM (\nSELECT 1 AS b\n) AS chosen\nWHERE b = 2;"
              && SummaryFilter.select(statement: nil, condition: "b = 2") == nil,
              "summary filter: the statement keeps a table's filter, or wraps the query that gave the result")
        func rules(_ f: [F], _ g: [[String]], ordered: Bool = true) -> [String]? {
            SummaryFilter.rules(fields: f, groups: g, ordered: ordered)?.map { r in
                guard case .column(let c) = r.target else { return "?" }
                return ([c, r.op.rawValue, r.value, r.value2].filter { !$0.isEmpty }).joined(separator: " ")
            }
        }
        check(rules([day], [["2026-01"], ["2026-02"]]) ?? [] == ["day >= 2026-01-01", "day < 2026-03-01"]
              && rules([qty], [["2"], ["5"]]) ?? [] == ["qty BETWEEN 2 5"] && rules([store], [["North"]]) ?? [] == ["store = North"]
              && rules([store], [["NULL"]]) ?? [] == ["store IS NULL"],
              "summary filter: one stretch of one column is rows of the filter bar")
        check(rules([store], [["North"], ["South"]]) == nil && rules([store], [["North"], ["NULL"]]) == nil
              && rules([day], [["2026-01"], ["2026-04"]], ordered: false) == nil && rules([store, day], [["North", "2026-01"]]) == nil,
              "summary filter: what the bar's rows cannot say is left to the condition")
        check(make(SummarySpec(rows: ["day", "store"])).rowDated == [true, false] && make(SummarySpec(rows: ["day"], dates: .exact)).rowDated == [false],
              "summary: it says which columns down had their dates grouped")

        let byStore = make(SummarySpec(rows: ["store"], value: "qty", function: .sum))
        check(byStore.rows.map(\.labels) == [["North"], ["South"], ["NULL"]] && byStore.rows.map(\.total) == [d("8"), d("5"), d("3")]
              && byStore.grand == d("16") && byStore.columnKeys.isEmpty && byStore.totals == [d("16")] && byStore.rows[0].values == [d("8")],
              "summary: a sum by one column, NULL last, with the grand total")

        let counted = make(SummarySpec(rows: ["store"]))
        check(counted.rows.map(\.total) == [d("3"), d("2"), d("1")] && counted.grand == d("6") && counted.valueTitle == L("Rows"),
              "summary: no value column counts the rows")

        let cross = make(SummarySpec(rows: ["store"], column: "item", value: "qty", function: .sum))
        check(cross.columnKeys == ["Desk", "Lamp"] && cross.rows[0].values == [d("1"), d("7")] && cross.rows[1].values == [nil, d("5")]
              && cross.rows[2].values == [d("3"), nil] && cross.totals == [d("4"), d("12")] && cross.rows[0].total == d("8") && cross.grand == d("16"),
              "summary: a column across gives one value per pair, empty where no row falls, and both totals")

        let monthly = make(SummarySpec(rows: ["day"], value: "qty", function: .sum, dates: .month))
        check(monthly.rows.map(\.labels) == [["2026-01"], ["2026-02"], ["2026-04"]] && monthly.rows.map(\.total) == [d("3"), d("5"), d("8")]
              && monthly.datesDown, "summary: a column of dates is grouped by month, in order")
        let quarterly = make(SummarySpec(rows: ["day"], value: "qty", function: .sum, dates: .quarter))
        check(quarterly.rows.map(\.labels) == [["2026-Q1"], ["2026-Q2"]] && quarterly.rows.map(\.total) == [d("8"), d("8")],
              "summary: … and by quarter")
        check(!byStore.datesDown && make(SummarySpec(rows: ["store"], dates: .year)).rows.count == 3, "summary: a text column is never grouped as dates")

        let average = make(SummarySpec(rows: ["item"], value: "price", function: .average))
        check(average.rows.map(\.labels) == [["Desk"], ["Lamp"]] && average.rows[0].total == d("100") && average.rows[1].total == d("30.25") / 3
              && average.skipped == 1 && average.grand == d("130.25") / 4,
              "summary: an average leaves out NULL and what is not a number, and says how many it skipped (\(average.skipped))")
        let range = make(SummarySpec(rows: ["item"], value: "price", function: .max))
        let low = make(SummarySpec(rows: ["item"], value: "price", function: .min))
        check(range.rows[1].total == d("10.5") && low.rows[1].total == d("9.25") && range.grand == d("100") && low.grand == d("9.25"),
              "summary: minimum and maximum")
        let distinct = make(SummarySpec(rows: ["store"], value: "item", function: .distinct))
        let nonNull = make(SummarySpec(rows: ["item"], value: "price", function: .count))
        check(distinct.rows.map(\.total) == [d("2"), d("1"), d("1")] && distinct.grand == d("2") && nonNull.rows.map(\.total) == [d("2"), d("3")],
              "summary: count distinct counts different values; count of a column counts its values that are not NULL")

        let byValue = make(SummarySpec(rows: ["item"], value: "qty", function: .sum, sort: .value))
        check(byValue.rows.map(\.labels) == [["Lamp"], ["Desk"]], "summary: by value, the largest first")
        let two = make(SummarySpec(rows: ["store", "item"], value: "qty", function: .sum))
        check(two.rows.map(\.labels) == [["North", "Desk"], ["North", "Lamp"], ["South", "Lamp"], ["NULL", "Desk"]] && two.rowTitles == ["store", "item"],
              "summary: two columns down, the second inside the first")
        let twoByValue = make(SummarySpec(rows: ["store", "item"], value: "qty", function: .sum, sort: .value))
        check(twoByValue.rows.map(\.labels) == [["North", "Lamp"], ["North", "Desk"], ["South", "Lamp"], ["NULL", "Desk"]],
              "summary: two columns down by value keep each first group together")

        check(Summary.before("9", "10") && Summary.before("item 2", "item 10") && Summary.before("zzz", "NULL") && !Summary.before("NULL", "a"),
              "summary: names sort with their numbers by value, NULL last")
        check(make(SummarySpec(rows: ["nope"])).rows.isEmpty && make(SummarySpec(rows: ["store"], value: "nope", function: .sum)).rows.isEmpty
              && make(SummarySpec(rows: ["store"], function: .sum)).rows.isEmpty, "summary: a spec these columns cannot serve gives nothing")
        check(SummarySpec(rows: ["store"], value: "qty", function: .sum).fits(columns) && !SummarySpec(rows: ["gone"]).fits(columns)
              && !SummarySpec().fits(columns) && !SummarySpec(rows: ["store"], function: .sum).fits(columns), "summary: a spec fits only columns that are there")

        let guess = SummarySpec.suggested(columns: columns, rows: rows)
        check(guess.rows == ["day"] && guess.values == [SummaryValue(column: "qty", function: .sum)] && guess.fits(columns),
              "summary: the first summary is by the date column, summing the first number that is not a key (\(guess.rows))")
        let plain = SummarySpec.suggested(columns: ["id", "name", "kind"], rows: [["1", "a", "x"], ["2", "b", "x"], ["3", "c", "y"]])
        check(plain.rows == ["kind"] && plain.values == [SummaryValue()], "summary: without dates or measures, it counts by the column with the fewest values")

        let many = make(SummarySpec(rows: ["store"], columns: ["item"], values: [SummaryValue(column: "qty", function: .sum), SummaryValue()]))
        check(many.valueTitles.count == 2 && many.columnKeys == ["Desk", "Lamp"] && many.rows[0].values == [d("1"), d("1"), d("7"), d("2")]
              && many.rows[1].values == [nil, nil, d("5"), d("2")] && many.rows[0].totals == [d("8"), d("3")] && many.totals == [d("4"), d("2"), d("12"), d("4")]
              && many.grands == [d("16"), d("6")], "summary: several values, each group across with all of them, and a total per value")
        let deep = make(SummarySpec(rows: ["store", "item", "day"], values: [SummaryValue(column: "qty", function: .sum)], dates: .month, sort: .value))
        check(deep.rows.map(\.labels) == [["North", "Lamp", "2026-04"], ["North", "Lamp", "2026-01"], ["North", "Desk", "2026-01"],
                                          ["South", "Lamp", "2026-02"], ["NULL", "Desk", "2026-04"]],
              "summary: three columns down by value, each level's groups together and the largest first")
        let grid2 = make(SummarySpec(rows: ["item"], columns: ["store", "day"], values: [SummaryValue()], dates: .year))
        check(grid2.columnKeys == ["North · 2026", "South · 2026", "NULL · 2026"] && grid2.rows.map(\.values) == [[d("1"), nil, d("1")], [d("2"), d("2"), nil]],
              "summary: two columns across make one group per pair (\(grid2.columnKeys))")
        check(!SummarySpec(rows: ["a", "b", "c", "d", "e"]).fits(["a", "b", "c", "d", "e"]) && !SummarySpec(rows: ["store"], values: []).fits(columns),
              "summary: at most \(SummarySpec.maxRows) columns down, and one value at least")

        var wide: [[Cell]] = []
        for i in 0..<(Summary.maxColumns + 5) { wide.append(["a", "k\(i)", "\(i + 1)"]) }
        let capped = Summary.make(columns: ["g", "k", "v"], rows: wide, spec: SummarySpec(rows: ["g"], column: "k", value: "v", function: .sum))
        check(capped.columnKeys.count == Summary.maxColumns && capped.columnsLeftOut == 5 && !capped.columnKeys.contains("k0") && capped.columnKeys.first == "k5",
              "summary: across, only the \(Summary.maxColumns) groups with the most are kept, and it says how many were left out")
    }
}
