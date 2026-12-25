import SwiftUI
import Charts

/// How a grid's rows are shown: as they are, summarised in a pivot, or the same summary drawn.
enum ResultView: String, CaseIterable { case grid = "Grid", pivot = "Pivot", chart = "Chart" }

enum SummaryChartKind: String, CaseIterable {
    case bars = "Bars", lines = "Lines", area = "Area", pie = "Pie"

    var symbol: String {
        switch self {
        case .bars: return "chart.bar"
        case .lines: return "chart.xyaxis.line"
        case .area: return "chart.line.uptrend.xyaxis"
        case .pie: return "chart.pie"
        }
    }
}

/// A tab's Pivot and Chart views: which is shown and what it summarises. Kept by the tab, so it lasts while the tab does.
@MainActor @Observable
final class SummaryModel {
    var view = ResultView.grid
    /// What the person chose; while it does not fit the grid's columns (nothing chosen yet, another result), a
    /// suggested one stands in (`spec(for:)`).
    var chosen = SummarySpec()
    /// nil: lines for dates, bars for anything else.
    var chart: SummaryChartKind?
    /// The stretch marked on the chart: its categories, by index.
    var marked: ClosedRange<Int>?
    /// The pivot's column whose title was clicked: its rows are in that column's order (nil: the spec's own order).
    var pivotSort: GridSort?

    /// Where the summary is worked out when not here: the server the rows come from. The rows the tab holds are
    /// then a sample (they give the columns and what each holds), and a summary is made when asked for (`run`).
    var remote: SummaryRemote? { didSet { if remote?.id != oldValue?.id { task?.cancel(); task = nil; pending = nil; working = nil; made = nil; failed = nil; held = [] } } }
    /// Why the server's summary could not be had.
    var failed: String?

    private struct Key: Equatable {
        var version: Int, rowSet: Int, count: Int, columns: [String], spec: SummarySpec
        var remote: String? = nil
        /// Many rows: where they are kept (`held` keeps them there), instead of the grid's version.
        var rows = 0
    }
    /// The rows of the summary made or being made off the main thread: while they are held, the same place is the
    /// same rows (a change to the grid's goes to a copy).
    @ObservationIgnored private var held: [[Cell]] = []
    private static func place(_ rows: [[Cell]]) -> Int { rows.withUnsafeBufferPointer { Int(bitPattern: $0.baseAddress) } }
    @ObservationIgnored private var made: (key: Key, summary: Summary)?
    /// More rows than this are summarised off the main thread (a couple of million take seconds).
    static let inline = 50_000
    /// When the summary being worked out off the main thread was begun; nil: none is.
    private(set) var working: Date?
    @ObservationIgnored private var pending: Key?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var guess: (columns: [String], count: Int, spec: SummarySpec)?

    func spec(for data: GridData) -> SummarySpec {
        let names = data.columns.map(\.name)
        if chosen.fits(names) { return chosen }
        if let g = guess, g.columns == names, g.count == data.rows.count { return g.spec }
        let s = SummarySpec.suggested(columns: names, rows: data.rows)
        guess = (names, data.rows.count, s)
        return s
    }

    private func key(_ data: GridData) -> Key {
        // A server's summary is of every row: the rows held here (a page, a sample) say nothing about it.
        let whole = remote != nil
        // Many rows are told apart by themselves: a result shown through another model (a query's, once it is known
        // whether it can be edited) is the same rows, and is not summarised again.
        let many = !whole && data.rows.count > Self.inline
        let fixed = whole || many
        return Key(version: fixed ? 0 : data.version, rowSet: fixed ? 0 : data.rowSet, count: whole ? 0 : data.rows.count,
                   columns: data.columns.map(\.name), spec: spec(for: data), remote: remote?.id, rows: many ? Self.place(data.rows) : 0)
    }

    /// Counts the summaries made: what is drawn from one is kept until another is made.
    @ObservationIgnored private(set) var serial = 0
    @ObservationIgnored private var drawnGrid: (stamp: Int, grid: GridData)?
    @ObservationIgnored private var drawnPlot: (stamp: Int, kind: SummaryChartKind, plot: SummaryPlot)?

    /// The summary's grid, ordered and formatted once for each `stamp` (not at every pass of the pane's body).
    func grid(_ stamp: Int, _ make: () -> GridData) -> GridData {
        if let drawnGrid, drawnGrid.stamp == stamp { return drawnGrid.grid }
        let g = make()
        drawnGrid = (stamp, g)
        return g
    }

    /// The summary's plot, likewise.
    func plot(_ stamp: Int, _ kind: SummaryChartKind, _ make: () -> SummaryPlot) -> SummaryPlot {
        if let drawnPlot, drawnPlot.stamp == stamp, drawnPlot.kind == kind { return drawnPlot.plot }
        let p = make()
        drawnPlot = (stamp, kind, p)
        return p
    }

    /// Whether the summary shown is the one the spec now asks for (a server's is made when asked: `run`).
    func current(_ data: GridData) -> Bool { remote == nil || made?.key == key(data) }

    /// Asks the server for the summary of what is chosen.
    func run(_ data: GridData) {
        guard let remote else { return }
        let key = key(data)
        failed = nil
        start(key, rows: []) { try await remote.make(key.spec, Summary.dated(columns: key.columns, rows: data.rows, spec: key.spec)) }
    }

    /// The summary of `data`, worked out again only when its rows or the spec change.
    func summary(of data: GridData) -> Summary {
        let names = data.columns.map(\.name)
        let key = key(data)
        if let made, made.key == key { return made.summary }
        // The server's: the one there is of these columns until another is asked for.
        if remote != nil { return made.flatMap { $0.key.columns == names ? $0.summary : nil } ?? Summary() }
        guard data.rows.count > Self.inline else {
            let s = Summary.make(columns: names, rows: data.rows, spec: key.spec)
            made = (key, s)
            held = []
            serial += 1
            return s
        }
        // Meanwhile: the summary there was of these columns (the pane says it is working), else nothing.
        if pending != key { start(key, rows: data.rows) }
        return made.flatMap { $0.key.columns == names ? $0.summary : nil } ?? Summary()
    }

    private func start(_ key: Key, rows: [[Cell]], elsewhere: (@Sendable () async throws -> Summary)? = nil) {
        pending = key
        task?.cancel()
        if key.rows != 0 {
            // The rows held until now are let go: their place may be another's next.
            if made?.key.rows != key.rows { made?.key.rows = -1 }
            held = rows
        }
        task = Task { [weak self] in
            // Not from inside the body that asked: what the pane watches changes after it.
            await Task.yield()
            guard let self, self.pending == key else { return }
            if self.working == nil { self.working = Date() }
            var s = Summary(), why: String?
            if let elsewhere {
                do { s = try await elsewhere() } catch { why = error.localizedDescription }
            } else {
                // Detached work does not hear this task's cancellation by itself: it is passed on.
                let work = Task.detached(priority: .userInitiated) { Summary.make(columns: key.columns, rows: rows, spec: key.spec) }
                s = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            }
            guard !Task.isCancelled, self.pending == key else { return }
            if let why { self.failed = why } else { self.made = (key, s); self.serial += 1 }
            self.pending = nil
            self.working = nil
        }
    }

    /// The tab's rows were read again: the ones held for a summary are let go (the summary stays on show until the
    /// new rows' is made).
    func rowsReplaced() {
        guard remote == nil, !held.isEmpty else { return }
        task?.cancel(); task = nil
        pending = nil
        working = nil
        held = []
        made?.key.rows = -1
    }

    /// Stops the summary being worked out and goes back to the grid (a server's: stops waiting for it).
    func cancel() {
        task?.cancel(); task = nil
        pending = nil
        working = nil
        if remote == nil { view = .grid }
    }
}

/// A summary worked out away from the rows the tab holds.
struct SummaryRemote {
    /// What it summarises: another one's summaries are not this one's.
    var id: String
    /// The summary of a spec; the set: the columns whose dates are grouped.
    var make: @Sendable (SummarySpec, Set<String>) async throws -> Summary
}

/// Grid / Pivot / Chart, for a tab's bottom bar.
struct ResultViewPicker: View {
    @Bindable var model: SummaryModel

    var body: some View {
        SegmentedPicker(selection: $model.view, options: ResultView.allCases.map { ($0, L($0.rawValue)) })
            .help(L("Show the rows, a pivot of them, or a chart"))
            // A bar's other controls are a point shorter above and below: the bar keeps its height with or without this one.
            .padding(.vertical, -1)
    }
}

@MainActor
enum SummaryFormat {
    /// A summary's value as read: grouped, four decimals at most.
    static func text(_ d: Decimal?) -> String {
        guard let d else { return "" }
        return d.formatted(.number.precision(.fractionLength(0...4)).locale(Localization.locale))
    }

    static func double(_ d: Decimal?) -> Double? { d.map { NSDecimalNumber(decimal: $0).doubleValue } }

    /// A summary's rows in the order of the pivot's column `sort` (the columns down first, then the values and the
    /// totals, as `grid` lays them out); nil: as they are.
    static func rows(_ s: Summary, sort: GridSort?) -> [Summary.Row] {
        guard let sort else { return s.rows }
        let c = sort.column, lead = s.rowTitles.count
        func value(_ r: Summary.Row) -> Decimal? {
            let i = c - lead
            return i < r.values.count ? r.values[i] : (i - r.values.count < r.totals.count ? r.totals[i - r.values.count] : nil)
        }
        // Stable, so rows that are equal there keep the order they had; rows with no value last either way.
        return s.rows.enumerated().sorted { a, b in
            if c < lead {
                let x = a.element.labels[c], y = b.element.labels[c]
                if x != y { return sort.ascending ? Summary.before(x, y) : Summary.before(y, x) }
            } else {
                let x = value(a.element), y = value(b.element)
                if x != y {
                    guard let x else { return false }
                    guard let y else { return true }
                    return sort.ascending ? x < y : x > y
                }
            }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Each value over the largest of its kind (every value summed is measured with its own), for the tint behind it;
    /// not the totals, beside which any group is small.
    static func heat(_ s: Summary, _ rows: [Summary.Row]) -> [[Double?]] {
        let kinds = max(1, s.valueTitles.count)
        var top = Array(repeating: 0.0, count: kinds)
        for r in rows { for (i, v) in r.values.enumerated() { if let v = double(v) { top[i % kinds] = max(top[i % kinds], abs(v)) } } }
        return rows.map { r in r.values.enumerated().map { i, v in double(v).flatMap { top[i % kinds] > 0 ? $0 / top[i % kinds] : nil } } }
    }

    /// The pivot as a grid: the groups down first (a group's name is written on its first row only), one column per
    /// group across and their total, and the totals in the last row.
    /// `sort`: a column of this grid to put the rows in order by (every row then carries its names; the totals stay
    /// last). `byValue`: without `sort`, the rows are in the order of their first value, largest first, not by name.
    static func grid(_ s: Summary, version: Int, sort: GridSort? = nil, byValue: Bool = false, heat: Bool = false) -> GridData {
        var names = s.rowTitles
        var used = Set(names)
        func unique(_ n: String) -> String {
            var n = n
            while used.contains(n) { n += "\u{200B}" }
            used.insert(n)
            return n
        }
        let across = !s.columnKeys.isEmpty
        let several = s.valueTitles.count > 1
        var values: [String] = []
        for key in s.columnKeys { for t in s.valueTitles { values.append(unique(several ? key + " · " + t : key)) } }
        if across { for t in s.valueTitles { values.append(unique(several ? L("Total") + " · " + t : L("Total"))) } }
        else { values = s.valueTitles.map(unique) }
        let lead = names.count
        names += values
        var rows: [[Cell]] = []
        rows.reserveCapacity(s.rows.count + 1)
        var previous: [String] = []
        let sort = sort.flatMap { $0.column < names.count ? $0 : nil }
        let ordered = Self.rows(s, sort: sort)
        for r in ordered {
            // A group's name on its first row only: blank while everything before it is as in the row above.
            var labels = r.labels
            for i in 0..<(sort == nil ? max(0, labels.count - 1) : 0) {
                guard i < previous.count, previous[i] == r.labels[i] else { break }
                labels[i] = ""
            }
            previous = r.labels
            rows.append(labels + r.values.map(text) + (across ? r.totals.map(text) : []))
        }
        if !s.rows.isEmpty {
            rows.append([L("Total")] + Array(repeating: "", count: lead - 1) + s.totals.map(text) + (across ? s.grands.map(text) : []))
        }
        var g = GridData(columns: names.map { ColumnInfo(name: $0) }, rows: rows, version: version)
        g.metadata = true
        g.numberColumns = Set(lead..<names.count)
        if heat { g.heat = Self.heat(s, ordered).map { Array(repeating: nil, count: lead) + $0 } }
        // The title that carries the arrow: the clicked one, else the one the spec's order follows.
        g.sorted = sort ?? (byValue ? GridSort(column: lead + (across ? s.columnKeys.count * s.valueTitles.count : 0), ascending: false)
                                    : GridSort(column: 0, ascending: true))
        return g
    }
}

/// What a chart draws of a summary: its groups down as categories, its groups across as series.
struct SummaryPlot {
    struct Point: Identifiable {
        let id: Int
        let category: String
        let series: String
        let value: Double
    }

    var categories: [String] = []
    /// Each category's labels, one per column down.
    var labels: [[String]] = []
    var series: [String] = []
    var points: [Point] = []
    /// Groups not drawn (the chart keeps the largest).
    var categoriesLeftOut = 0
    var seriesLeftOut = 0

    static let maxSeries = 12

    static func limit(_ kind: SummaryChartKind) -> Int {
        switch kind {
        case .bars: return 60
        case .pie: return 12
        case .lines, .area: return 500
        }
    }

    @MainActor
    init(_ s: Summary, kind: SummaryChartKind, sort: GridSort? = nil) {
        // In the order the pivot was put in by a clicked title, when it was.
        let sort = sort.flatMap { $0.column < s.rowTitles.count + (s.rows.first.map { $0.values.count + $0.totals.count } ?? 0) ? $0 : nil }
        var rows = Array(SummaryFormat.rows(s, sort: sort).enumerated())
        let cap = Self.limit(kind)
        if rows.count > cap {
            categoriesLeftOut = rows.count - cap
            if s.datesDown && kind != .pie && sort == nil {
                rows = Array(rows.suffix(cap))
            } else {
                let keep = Set(rows.sorted { abs(SummaryFormat.double($0.element.total) ?? 0) > abs(SummaryFormat.double($1.element.total) ?? 0) }
                    .prefix(cap).map(\.offset))
                rows = rows.filter { keep.contains($0.offset) }
            }
        }
        // A series per group across and value; a pie draws the first value alone.
        let count = s.valueTitles.count
        var named: [(index: Int, name: String)] = []
        if kind != .pie {
            if s.columnKeys.isEmpty {
                if count > 1 { named = s.valueTitles.enumerated().map { ($0.offset, $0.element) } }
            } else {
                for (k, key) in s.columnKeys.enumerated() {
                    for (v, t) in s.valueTitles.enumerated() { named.append((k * count + v, count > 1 ? key + " · " + t : key)) }
                }
            }
        }
        func size(_ i: Int) -> Double { abs(SummaryFormat.double(i < s.totals.count ? s.totals[i] : nil) ?? 0) }
        if named.count > Self.maxSeries {
            seriesLeftOut = named.count - Self.maxSeries
            let keep = Set(named.map(\.index).sorted { size($0) > size($1) }.prefix(Self.maxSeries))
            named = named.filter { keep.contains($0.index) }
        }
        series = named.map(\.name)
        var n = 0
        for (_, r) in rows {
            let name = r.labels.joined(separator: " · ")
            categories.append(name); labels.append(r.labels)
            if named.isEmpty {
                guard let v = SummaryFormat.double(r.total), kind != .pie || v > 0 else { continue }
                points.append(Point(id: n, category: name, series: "", value: v)); n += 1
            } else {
                for (i, title) in named {
                    guard i < r.values.count, let v = SummaryFormat.double(r.values[i]) else { continue }
                    points.append(Point(id: n, category: name, series: title, value: v)); n += 1
                }
            }
        }
    }
}

/// What a tab lets a stretch marked on its chart become.
struct SummaryDrill {
    var dialect: SQLDialect
    /// The statement that reads the rows a condition keeps; nil: only the condition can be had.
    var select: ((String) -> String?)? = nil
    /// Opens a statement in a new query tab.
    var open: ((String) -> Void)? = nil
    /// Makes what is marked the tab's own filter: as rows of its filter bar when it can be said so, else the condition.
    var filter: (([FilterRule]?, String) -> Void)? = nil
    /// The statement that gives a summary (its spec, and the columns whose dates are grouped) with a GROUP BY.
    var grouped: ((SummarySpec, Set<String>) -> String?)? = nil
}

/// The Pivot or the Chart of a grid's rows, with what it summarises chosen above it.
struct SummaryPane: View {
    @Bindable var model: SummaryModel
    let data: GridData
    /// Said above the summary when the rows are not everything there is (a table's page).
    var scope: String? = nil
    var widthKey: String
    var actions: GridActions? = nil
    /// What a stretch marked on the chart can become: nil, nothing can be marked.
    var drill: SummaryDrill? = nil

    private static let none = "\u{1}none"
    @Environment(ConnectionStore.self) private var store: ConnectionStore?
    private var heat: Bool { store?.settings.pivotTinted ?? true }

    var body: some View {
        let spec = model.spec(for: data)
        let summary = model.summary(of: data)
        let kind = model.chart ?? (summary.datesDown ? .lines : .bars)
        let stamp = stamp(spec)
        let plot = model.view == .chart ? model.plot(stamp, kind) { SummaryPlot(summary, kind: kind, sort: model.pivotSort) } : nil
        let stale = !model.current(data)
        VStack(spacing: 0) {
            controls(spec, kind: kind)
            Divider()
            let said = notes(summary, plot: plot)
            if !said.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(verbatim: said.joined(separator: " ")).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(2).help(said.joined(separator: " "))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                Divider()
            }
            if let why = model.failed {
                ErrorBanner(text: why) { model.failed = nil }
                Divider()
            }
            if summary.rows.isEmpty, model.working != nil {
                Color.clear
            } else if stale, summary.rows.isEmpty {
                VStack(spacing: 10) {
                    Text(verbatim: L("Choose what to summarise, then ask the server for it.")).foregroundStyle(.secondary)
                    Button { model.run(data) } label: { Text(verbatim: L("Summarise")) }.primaryButton()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if summary.rows.isEmpty {
                Text(verbatim: L("Nothing to summarise")).foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let plot {
                SummaryChart(plot: plot, kind: kind, valueTitle: summary.valueTitle, dates: summary.datesDown,
                             marked: $model.marked, chosen: drill.map { d in { chosen(plot, $0, summary: summary, spec: spec, drill: d) } }, open: drill?.open)
            } else {
                DataGrid(data: model.grid(stamp) { SummaryFormat.grid(summary, version: stamp, sort: model.pivotSort, byValue: spec.sort == .value, heat: heat) },
                         selectableCells: true, showRowNumbers: false,
                         callbacks: GridCallbacks(onSort: { c, asc in model.pivotSort = GridSort(column: c, ascending: asc) }), actions: actions)
                    .widths(widthKey, persist: false)
            }
        }
        .overlay {
            if model.working != nil { RunningOverlay(started: model.working, what: L("Summarising the rows…")) { model.cancel() } }
        }
        // Whatever the summary holds, the pane asks its window for nothing: it is drawn in the room the tab has.
        .frame(minWidth: 0, idealWidth: 400, maxWidth: .infinity, minHeight: 0, idealHeight: 300, maxHeight: .infinity)
    }

    /// A grid version that changes with the rows and with the spec.
    private func stamp(_ spec: SummarySpec) -> Int {
        var h = Hasher()
        h.combine(data.version); h.combine(data.rowSet); h.combine(data.rows.count)
        h.combine(spec.rows); h.combine(spec.columns); h.combine(spec.values)
        h.combine(spec.dates); h.combine(spec.sort)
        h.combine(model.pivotSort?.column); h.combine(model.pivotSort?.ascending)
        h.combine(model.serial)
        h.combine(heat)
        return h.finalize()
    }

    private func notes(_ s: Summary, plot: SummaryPlot?) -> [String] {
        var out: [String] = []
        if let scope { out.append(scope) }
        if model.remote != nil, !model.current(data), !s.rows.isEmpty { out.append(L("This is the summary of what was chosen before: Summarise asks the server for the new one.")) }
        if s.skipped > 0 { out.append(String(format: L("%d values that are not numbers were left out."), s.skipped)) }
        if s.columnsLeftOut > 0 {
            out.append(String(format: L("Across, only the %d groups with the most are shown (%d left out)."), Summary.maxColumns, s.columnsLeftOut))
        }
        if let plot {
            if plot.categoriesLeftOut > 0 {
                out.append(String(format: L("The chart draws %d groups; %d more are in the pivot."), plot.categories.count, plot.categoriesLeftOut))
            }
            if plot.seriesLeftOut > 0 {
                out.append(String(format: L("The chart draws the %d largest series (%d left out)."), SummaryPlot.maxSeries, plot.seriesLeftOut))
            }
        }
        return out
    }

    /// The condition and the statement for the categories `range` of the chart.
    private func chosen(_ plot: SummaryPlot, _ range: ClosedRange<Int>, summary: Summary, spec: SummarySpec, drill: SummaryDrill) -> SummaryChart.Chosen? {
        guard range.upperBound < plot.labels.count else { return nil }
        let fields = spec.rows.enumerated().map { i, name in
            SummaryFilter.Field(name: name, dated: i < summary.rowDated.count && summary.rowDated[i], numbers: holdsNumbers(name))
        }
        // In the summary's own order and with every group drawn, what lies between two groups is in the stretch.
        let ordered = spec.sort == .label && plot.categoriesLeftOut == 0 && model.pivotSort == nil
        guard let condition = SummaryFilter.condition(fields: fields, groups: Array(plot.labels[range]), ordered: ordered, dialect: drill.dialect) else { return nil }
        let rules = SummaryFilter.rules(fields: fields, groups: Array(plot.labels[range]), ordered: ordered)
        return SummaryChart.Chosen(condition: condition, sql: drill.select?(condition), filter: drill.filter.map { f in { f(rules, condition) } })
    }

    private func set(_ change: (inout SummarySpec) -> Void) {
        var s = model.spec(for: data)
        change(&s)
        model.chosen = s
        // Another summary, or the order chosen in the bar: the clicked title no longer says the order.
        model.pivotSort = nil
    }

    private func holdsNumbers(_ name: String) -> Bool {
        guard let c = data.columns.firstIndex(where: { $0.name == name }) else { return false }
        var any = false
        for r in data.rows.prefix(500) where c < r.count {
            guard let v = r[c] else { continue }
            guard Summary.number(v) != nil else { return false }
            any = true
        }
        return any
    }

    private func holdsDates(_ name: String) -> Bool {
        guard let c = data.columns.firstIndex(where: { $0.name == name }) else { return false }
        var any = false
        for r in data.rows.prefix(500) where c < r.count {
            guard let v = r[c] else { continue }
            guard Summary.looksLikeDate(v) else { return false }
            any = true
        }
        return any
    }

    private func controls(_ spec: SummarySpec, kind: SummaryChartKind) -> some View {
        var seen = Set<String>()
        let names = data.columns.map(\.name).filter { seen.insert($0).inserted }
        let fields = names.map { ($0, $0) }
        let used = Set(spec.rows + spec.columns)
        let free = names.filter { !used.contains($0) }
        return HStack(spacing: 0) {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text(verbatim: L("Rows")).foregroundStyle(.secondary)
                    ForEach(Array(spec.rows.enumerated()), id: \.offset) { i, name in
                        menu(L("Rows"), name, fields, removable: spec.rows.count > 1) { v in
                            set { s in
                                if v == Self.remove { s.rows.remove(at: i); return }
                                // A field already down changes places with this one; one across moves down.
                                if let j = s.rows.firstIndex(of: v) { s.rows.swapAt(i, j) } else { s.rows[i] = v; s.columns.removeAll { $0 == v } }
                            }
                        }
                    }
                    if spec.rows.count < SummarySpec.maxRows, !free.isEmpty {
                        add(L("Add a column down"), free) { v in set { $0.rows.append(v) } }
                    }
                }
                HStack(spacing: 4) {
                    Text(verbatim: L("Columns")).foregroundStyle(.secondary)
                    ForEach(Array(spec.columns.enumerated()), id: \.offset) { i, name in
                        menu(L("Columns"), name, fields, removable: true) { v in
                            set { s in
                                if v == Self.remove { s.columns.remove(at: i); return }
                                if let j = s.columns.firstIndex(of: v) { s.columns.swapAt(i, j); return }
                                // The only field down stays down.
                                guard !s.rows.contains(v) || s.rows.count > 1 else { return }
                                s.rows.removeAll { $0 == v }
                                s.columns[i] = v
                            }
                        }
                    }
                    if spec.columns.count < SummarySpec.maxColumns, !free.isEmpty {
                        add(L("Add a column across"), free) { v in set { $0.columns.append(v) } }
                    }
                }
                HStack(spacing: 4) {
                    Text(verbatim: L("Values")).foregroundStyle(.secondary)
                    ForEach(Array(spec.values.enumerated()), id: \.offset) { i, value in
                        menu(L("Values"), value.column ?? Self.none, [(Self.none, L("Rows"))] + fields, removable: spec.values.count > 1) { v in
                            set { s in
                                if v == Self.remove { s.values.remove(at: i); return }
                                if v == Self.none { s.values[i] = SummaryValue(); return }
                                var f = s.values[i].function
                                if f == .count || f.needsNumbers { f = holdsNumbers(v) ? (f == .count ? .sum : f) : .count }
                                s.values[i] = SummaryValue(column: v, function: f)
                            }
                        }
                        menu(L("Function"), value.function.rawValue, SummaryFunction.allCases.map { ($0.rawValue, L($0.rawValue)) }, removable: false) { v in
                            set { $0.values[i].function = SummaryFunction(rawValue: v) ?? .count }
                        }
                        .disabled(value.column == nil)
                    }
                    if spec.values.count < SummarySpec.maxValues {
                        add(L("Add a value"), [Self.none] + names) { v in
                            set { $0.values.append(v == Self.none ? SummaryValue() : SummaryValue(column: v, function: holdsNumbers(v) ? .sum : .count)) }
                        }
                    }
                }
                if (spec.rows + spec.columns).contains(where: holdsDates) {
                    HStack(spacing: 4) {
                        Text(verbatim: L("Dates")).foregroundStyle(.secondary)
                        menu(L("Dates"), spec.dates.rawValue, SummaryDates.allCases.map { ($0.rawValue, L($0.rawValue)) }, removable: false) { v in
                            set { $0.dates = SummaryDates(rawValue: v) ?? .month }
                        }
                    }
                }
                HStack(spacing: 4) {
                    Text(verbatim: L("Order")).foregroundStyle(.secondary)
                    menu(L("Order"), spec.sort.rawValue, SummarySort.allCases.map { ($0.rawValue, L($0.rawValue)) }, removable: false) { v in
                        set { $0.sort = SummarySort(rawValue: v) ?? .label }
                    }
                }
                if model.view == .chart {
                    SegmentedPicker(selection: Binding(get: { kind }, set: { model.chart = $0 }),
                                    options: SummaryChartKind.allCases.map { ($0, L($0.rawValue)) })
                }
                if model.remote != nil {
                    Button { model.run(data) } label: { Text(verbatim: L("Summarise")) }.primaryButton()
                        .disabled(model.working != nil)
                        .help(L("Ask the server for the summary of what is chosen"))
                }
                if let grouped = drill?.grouped, let open = drill?.open {
                    Button {
                        if let sql = grouped(spec, Summary.dated(columns: data.columns.map(\.name), rows: data.rows, spec: spec)) { open(sql) }
                    } label: { Text(verbatim: L("Open as SQL")) }
                    .help(L("Open the GROUP BY statement that gives this summary in a new query tab"))
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
        // Outside the part that scrolls: in view however many fields there are.
        if model.view == .pivot, let store {
            Toggle(isOn: Binding(get: { heat }, set: { store.settings.pivotTinted = $0; store.saveSettings() })) {
                Label { Text(verbatim: L("Colours")) } icon: { Image(systemName: heat ? "paintpalette.fill" : "paintpalette") }
                    .foregroundStyle(heat ? Color(nsColor: Palette.action) : Color.primary)
            }
            .toggleStyle(.button).controlSize(.small)
            .help(L("Tint each cell by its value: the larger, the stronger (below zero, in orange)"))
            .padding(.horizontal, 12)
        }
        }
        .chromeSurface()
    }

    private static let remove = "\u{1}remove"

    /// One chosen field as a pop-up of the fields it can be; `removable`: with Remove at its end.
    private func menu(_ title: String, _ current: String, _ options: [(String, String)], removable: Bool, choose: @escaping (String) -> Void) -> some View {
        Picker("", selection: Binding(get: { current }, set: { if $0 != current { choose($0) } })) {
            ForEach(options, id: \.0) { Text(verbatim: $0.1).tag($0.0) }
            if removable {
                Divider()
                Text(verbatim: L("Remove")).tag(Self.remove)
            }
        }
        .valuePopUp().pickerStyle(.menu).labelsHidden().fixedSize()
        .accessibilityLabel(Text(verbatim: title))
    }

    /// The + after a group's fields: the fields that can be added to it.
    private func add(_ title: String, _ options: [String], choose: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(options, id: \.self) { o in
                Button { choose(o) } label: { Text(verbatim: o == Self.none ? L("Rows") : o) }
            }
        } label: { Image(systemName: "plus").font(.body.weight(.medium)).foregroundStyle(Color.primary) }
        // As the pop-ups beside it: in the label colour (the neutral tint reads as a control that is off).
        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().valuePopUp()
        .help(title).accessibilityLabel(Text(verbatim: title))
    }
}

/// A summary drawn: bars (lying down for names, standing for dates), lines, areas or a pie. Resting the pointer on a
/// group shows its values.
struct SummaryChart: View {
    let plot: SummaryPlot
    let kind: SummaryChartKind
    let valueTitle: String
    let dates: Bool
    /// The stretch marked (categories, by index).
    @Binding var marked: ClosedRange<Int>?
    /// The condition (and statement) for a stretch of categories; nil: nothing can be marked.
    var chosen: ((ClosedRange<Int>) -> Chosen?)? = nil
    var open: ((String) -> Void)? = nil

    struct Chosen {
        var condition: String
        var sql: String?
        /// Filters the tab by what is marked.
        var filter: (() -> Void)? = nil
    }

    @State private var hover: String?
    /// Where the pointer rests on the pie.
    @State private var pieAt: CGPoint?
    /// Where the drag that marks a stretch began.
    @State private var anchor: Int?
    /// What was marked before the drag under way.
    @State private var wasMarked: ClosedRange<Int>?

    private var lying: Bool { kind == .bars && !dates }
    private var seriesName: String { L("Series") }
    private var groupName: String { L("Group") }

    var body: some View {
        GeometryReader { geo in
            if kind == .pie {
                pie.padding(20).frame(width: geo.size.width, height: geo.size.height)
            } else if lying {
                // One line per group: past the pane's height, the chart scrolls. The plot has its own height, so the
                // legend, of one line or of several, never takes any from the bars.
                let names = Self.namesWidth(plot.categories, in: geo.size.width)
                ScrollView(.vertical) {
                    chart(names: names)
                        .chartPlotStyle { $0.frame(height: CGFloat(plot.categories.count) * Self.line) }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, names + Self.namesGap).padding(12)
                        .frame(minHeight: geo.size.height, alignment: .top)
                }
            } else {
                chart(names: 0).padding(12).frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .overlay(alignment: .top) { if let marked, kind != .pie { markedBar(marked) } }
        .onChange(of: plot.categories) { marked = nil; anchor = nil }
    }

    /// What is marked and what to do with it, over the top of the chart.
    @ViewBuilder private func markedBar(_ r: ClosedRange<Int>) -> some View {
        if r.upperBound < plot.categories.count, let c = chosen?(r) {
            let a = plot.categories[r.lowerBound], b = plot.categories[r.upperBound]
            HStack(spacing: 8) {
                Text(verbatim: a == b ? a : a + " – " + b).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if let filter = c.filter {
                    Button { marked = nil; filter() } label: { Text(verbatim: L("Filter")) }
                        .help(L("Filter the table by what is marked"))
                }
                if let sql = c.sql, let open {
                    Button { open(sql) } label: { Text(verbatim: L("Open as SQL")) }
                        .help(L("Open a query with the rows of what is marked in a new query tab"))
                }
                Button { copyToPasteboard(c.condition) } label: { Text(verbatim: L("Copy Condition")) }.help(c.condition)
                Button { marked = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Clear the selection"))
            }
            .controlSize(.small).font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator))
            .padding(.top, 6).padding(.horizontal, 12)
        }
    }

    private var pie: some View {
        Chart(plot.points) { p in
            SectorMark(angle: .value(valueTitle, p.value), innerRadius: .ratio(0.55), angularInset: 1.5)
                .cornerRadius(3)
                .foregroundStyle(by: .value(groupName, p.category))
                .annotation(position: .overlay) {
                    if plot.points.count <= 8, let i = plot.categories.firstIndex(of: p.category) {
                        Text(verbatim: short(p.value)).font(.caption).foregroundStyle(SeriesColours.inks[i % SeriesColours.inks.count])
                    }
                }
        }
        .chartForegroundStyleScale(domain: plot.categories, range: SeriesColours.first(plot.categories.count))
        .chartLegend(position: .trailing, alignment: .center)
        .chartOverlay { proxy in
            GeometryReader { g in
                let frame = proxy.plotFrame.map { g[$0] }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let at) = phase, let frame,
                              let i = Self.sector(at: at, in: frame, values: plot.points.map(\.value), inner: 0.55) else { hover = nil; pieAt = nil; return }
                        hover = plot.points[i].category; pieAt = at
                    }
                if let hover, let at = pieAt {
                    // Beside the pointer, on the side with room.
                    let left = at.x > g.size.width / 2
                    card(hover, share: true).fixedSize(horizontal: false, vertical: true)
                        .frame(width: 280, alignment: left ? .trailing : .leading)
                        .offset(x: left ? at.x - 292 : at.x + 12, y: max(0, min(at.y + 12, g.size.height - 90)))
                        .allowsHitTesting(false)
                }
            }
        }
    }

    /// The slice of a ring drawn in `frame` that holds `p`: the slices start at twelve o'clock and go clockwise, each
    /// as wide as its value; `inner`: the hole's radius as a part of the ring's. Nil: outside the ring, or in its hole.
    static func sector(at p: CGPoint, in frame: CGRect, values: [Double], inner: Double) -> Int? {
        let total = values.reduce(0, +)
        guard total > 0 else { return nil }
        let dx = p.x - frame.midX, dy = p.y - frame.midY, radius = min(frame.width, frame.height) / 2
        let d = (dx * dx + dy * dy).squareRoot()
        guard radius > 0, d <= radius, d >= radius * inner else { return nil }
        var turn = atan2(dx, -dy) / (2 * .pi)
        if turn < 0 { turn += 1 }
        var upTo = 0.0
        for (i, v) in values.enumerated() {
            upTo += v / total
            if turn < upTo { return i }
        }
        return values.indices.last
    }

    /// The height of a group's line in the bars that lie down.
    static let line: CGFloat = 30
    /// Between the names of the groups and their bars.
    static let namesGap: CGFloat = 8

    /// The width of the names at the left of the bars that lie down: the longest one's, up to a third of the pane (a
    /// longer one is cut in the middle).
    static func namesWidth(_ names: [String], in width: CGFloat) -> CGFloat {
        let font = NSFont.preferredFont(forTextStyle: .callout)
        let longest = names.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(longest.rounded(.up) + 2, max(60, width / 3))
    }

    /// `names`: the width kept at its left for the groups' names, for bars that lie down.
    private func chart(names: CGFloat) -> some View {
        Chart {
            ForEach(plot.points) { p in
                switch kind {
                case .bars:
                    if lying {
                        BarMark(x: .value(valueTitle, p.value), y: .value(groupName, p.category), height: .ratio(0.7))
                            .foregroundStyle(by: .value(seriesName, p.series))
                            .annotation(position: .trailing) {
                                if plot.series.isEmpty { Text(verbatim: short(p.value)).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                            }
                    } else {
                        BarMark(x: .value(groupName, p.category), y: .value(valueTitle, p.value)).foregroundStyle(by: .value(seriesName, p.series))
                    }
                case .lines:
                    LineMark(x: .value(groupName, p.category), y: .value(valueTitle, p.value), series: .value(seriesName, p.series))
                        .foregroundStyle(by: .value(seriesName, p.series))
                    if plot.categories.count <= 60 {
                        PointMark(x: .value(groupName, p.category), y: .value(valueTitle, p.value))
                            .foregroundStyle(by: .value(seriesName, p.series)).symbolSize(24)
                    }
                case .area, .pie:
                    AreaMark(x: .value(groupName, p.category), y: .value(valueTitle, p.value))
                        .foregroundStyle(by: .value(seriesName, p.series)).opacity(0.75)
                }
            }
            if let hover {
                if lying {
                    RuleMark(y: .value(groupName, hover)).foregroundStyle(.secondary.opacity(0.35)).lineStyle(StrokeStyle(lineWidth: 1))
                        .annotation(position: .top, alignment: .trailing, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) { card(hover) }
                } else {
                    RuleMark(x: .value(groupName, hover)).foregroundStyle(.secondary.opacity(0.35)).lineStyle(StrokeStyle(lineWidth: 1))
                        .annotation(position: .trailing, alignment: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) { card(hover) }
                }
            }
        }
        .chartForegroundStyleScale(domain: plot.series.isEmpty ? [""] : plot.series, range: SeriesColours.first(plot.series.count))
        .chartLegend(plot.series.isEmpty ? .hidden : .visible)
        .chartLegend(position: .bottom, alignment: .leading)
        .modifier(Domain(categories: plot.categories, lying: lying))
        .chartOverlay { proxy in
            GeometryReader { g in
                let frame = proxy.plotFrame.map { g[$0] }
                if lying, let frame {
                    // The names, each beside its bar. Drawn here and not by the axis, which on macOS 27 puts them over
                    // the bars, in the bars' own height.
                    ForEach(plot.categories, id: \.self) { name in
                        if let y = proxy.position(forY: name) {
                            Text(verbatim: name).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                .frame(width: names, height: Self.line, alignment: .trailing)
                                .offset(x: frame.minX - names - Self.namesGap, y: frame.minY + y - Self.line / 2)
                                .help(name)
                        }
                    }
                    .accessibilityHidden(true)
                }
                if let marked, let frame, let band = band(marked, proxy) {
                    // The stretch marked, over the marks.
                    RoundedRectangle(cornerRadius: 3).fill(Color.accentColor.opacity(0.14))
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.accentColor.opacity(0.6)))
                        .frame(width: lying ? frame.width : band.upperBound - band.lowerBound,
                               height: lying ? band.upperBound - band.lowerBound : frame.height)
                        .offset(x: frame.minX + (lying ? 0 : band.lowerBound), y: frame.minY + (lying ? band.lowerBound : 0))
                        .allowsHitTesting(false)
                }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let at) = phase, let frame, anchor == nil else { hover = nil; return }
                        hover = lying ? proxy.value(atY: at.y - frame.minY, as: String.self) : proxy.value(atX: at.x - frame.minX, as: String.self)
                    }
                    .gesture(chosen == nil ? nil : DragGesture(minimumDistance: 0)
                        .onChanged { d in
                            guard let frame else { return }
                            let lying = lying
                            func index(_ p: CGPoint) -> Int? {
                                // Past an end of the plot: its first or last group.
                                let at = lying ? min(max(p.y - frame.minY, 1), frame.height - 1) : min(max(p.x - frame.minX, 1), frame.width - 1)
                                let name = lying ? proxy.value(atY: at, as: String.self) : proxy.value(atX: at, as: String.self)
                                return name.flatMap(plot.categories.firstIndex(of:))
                            }
                            if anchor == nil { wasMarked = marked; anchor = index(d.startLocation); hover = nil }
                            guard let a = anchor, let b = index(d.location) else { return }
                            // A click on the one group already marked takes the mark away (decided when it ends).
                            if a != b || marked != a...a || abs(d.translation.width) + abs(d.translation.height) > 3 { marked = min(a, b)...max(a, b) }
                        }
                        .onEnded { d in
                            if let a = anchor, marked == a...a, wasMarked == a...a, abs(d.translation.width) + abs(d.translation.height) <= 3 { marked = nil }
                            anchor = nil
                        })
            }
        }
    }

    /// Where the categories `r` lie along the chart's axis of groups, in the plot's own coordinates.
    private func band(_ r: ClosedRange<Int>, _ proxy: ChartProxy) -> ClosedRange<CGFloat>? {
        guard r.upperBound < plot.categories.count else { return nil }
        func range(_ i: Int) -> ClosedRange<CGFloat>? {
            lying ? proxy.positionRange(forY: plot.categories[i]) : proxy.positionRange(forX: plot.categories[i])
        }
        guard let a = range(r.lowerBound), let b = range(r.upperBound) else { return nil }
        return min(a.lowerBound, b.lowerBound)...max(a.upperBound, b.upperBound)
    }

    /// The groups in the summary's order (Charts would otherwise sort nothing but also drop the order between series).
    private struct Domain: ViewModifier {
        let categories: [String]
        let lying: Bool

        func body(content: Content) -> some View {
            if lying {
                content.chartYScale(domain: categories)
                    .chartYAxis(.hidden)
            } else {
                content.chartXScale(domain: categories)
                    .chartXAxis { AxisMarks(values: .automatic(desiredCount: 12)) { AxisGridLine(); AxisTick(); AxisValueLabel(collisionResolution: .greedy) } }
            }
        }
    }

    /// `share`: with what the group is of everything drawn (a pie's slice).
    private func card(_ category: String, share: Bool = false) -> some View {
        let rows = plot.points.filter { $0.category == category }
        let all = plot.points.reduce(0) { $0 + $1.value }
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: category).font(.callout.weight(.semibold))
            ForEach(rows) { p in
                HStack(spacing: 8) {
                    if !p.series.isEmpty { Text(verbatim: p.series).foregroundStyle(.secondary) }
                    Spacer(minLength: 8)
                    Text(verbatim: short(p.value)).monospacedDigit()
                }
            }
            if share, all > 0 {
                HStack {
                    Text(verbatim: L("Percentage")).foregroundStyle(.secondary); Spacer(minLength: 8)
                    Text(verbatim: (rows.reduce(0) { $0 + $1.value } / all).formatted(.percent.precision(.fractionLength(0...1)).locale(Localization.locale))).monospacedDigit()
                }
            }
            if rows.count > 1 {
                Divider()
                HStack { Text(verbatim: L("Total")).foregroundStyle(.secondary); Spacer(minLength: 8); Text(verbatim: short(rows.reduce(0) { $0 + $1.value })).monospacedDigit() }
            }
        }
        .font(.callout)
        .padding(8)
        .frame(minWidth: 120, maxWidth: 280)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }

    private func short(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...2)).locale(Localization.locale))
    }
}
