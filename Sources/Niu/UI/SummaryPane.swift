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

    private struct Key: Equatable {
        var version: Int, rowSet: Int, count: Int, columns: [String], spec: SummarySpec
    }
    @ObservationIgnored private var made: (key: Key, summary: Summary)?
    @ObservationIgnored private var guess: (columns: [String], count: Int, spec: SummarySpec)?

    func spec(for data: GridData) -> SummarySpec {
        let names = data.columns.map(\.name)
        if chosen.fits(names) { return chosen }
        if let g = guess, g.columns == names, g.count == data.rows.count { return g.spec }
        let s = SummarySpec.suggested(columns: names, rows: data.rows)
        guess = (names, data.rows.count, s)
        return s
    }

    /// The summary of `data`, worked out again only when its rows or the spec change.
    func summary(of data: GridData) -> Summary {
        let names = data.columns.map(\.name)
        let key = Key(version: data.version, rowSet: data.rowSet, count: data.rows.count, columns: names, spec: spec(for: data))
        if let made, made.key == key { return made.summary }
        let s = Summary.make(columns: names, rows: data.rows, spec: key.spec)
        made = (key, s)
        return s
    }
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

    /// The pivot as a grid: the groups down first (a group's name is written on its first row only), one column per
    /// group across and their total, and the totals in the last row.
    static func grid(_ s: Summary, version: Int) -> GridData {
        var names = s.rowTitles
        var used = Set(names)
        func unique(_ n: String) -> String {
            var n = n
            while used.contains(n) { n += "\u{200B}" }
            used.insert(n)
            return n
        }
        let across = !s.columnKeys.isEmpty
        let values = across ? s.columnKeys.map(unique) + [unique(L("Total"))] : [unique(s.valueTitle)]
        let lead = names.count
        names += values
        var rows: [[Cell]] = []
        rows.reserveCapacity(s.rows.count + 1)
        var previous: String?
        for r in s.rows {
            var labels = r.labels
            if labels.count > 1, labels[0] == previous { labels[0] = "" } else { previous = r.labels.first }
            rows.append(labels + r.values.map(text) + (across ? [text(r.total)] : []))
        }
        if !s.rows.isEmpty {
            rows.append([L("Total")] + Array(repeating: "", count: lead - 1) + s.totals.map(text) + (across ? [text(s.grand)] : []))
        }
        var g = GridData(columns: names.map { ColumnInfo(name: $0) }, rows: rows, version: version)
        g.metadata = true
        g.numberColumns = Set(lead..<names.count)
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
    init(_ s: Summary, kind: SummaryChartKind) {
        var rows = Array(s.rows.enumerated())
        let cap = Self.limit(kind)
        if rows.count > cap {
            categoriesLeftOut = rows.count - cap
            if s.datesDown && kind != .pie {
                rows = Array(rows.suffix(cap))
            } else {
                let keep = Set(rows.sorted { abs(SummaryFormat.double($0.element.total) ?? 0) > abs(SummaryFormat.double($1.element.total) ?? 0) }
                    .prefix(cap).map(\.offset))
                rows = rows.filter { keep.contains($0.offset) }
            }
        }
        var columns = Array(s.columnKeys.indices)
        if kind == .pie { columns = [] }
        if columns.count > Self.maxSeries {
            seriesLeftOut = columns.count - Self.maxSeries
            let keep = Set(columns.sorted { abs(SummaryFormat.double(s.totals[$0]) ?? 0) > abs(SummaryFormat.double(s.totals[$1]) ?? 0) }.prefix(Self.maxSeries))
            columns = columns.filter(keep.contains)
        }
        series = columns.map { s.columnKeys[$0] }
        var n = 0
        for (_, r) in rows {
            let name = r.labels.joined(separator: " · ")
            categories.append(name)
            if columns.isEmpty {
                guard let v = SummaryFormat.double(r.total), kind != .pie || v > 0 else { continue }
                points.append(Point(id: n, category: name, series: "", value: v)); n += 1
            } else {
                for c in columns {
                    guard let v = SummaryFormat.double(r.values[c]) else { continue }
                    points.append(Point(id: n, category: name, series: s.columnKeys[c], value: v)); n += 1
                }
            }
        }
    }
}

/// The Pivot or the Chart of a grid's rows, with what it summarises chosen above it.
struct SummaryPane: View {
    @Bindable var model: SummaryModel
    let data: GridData
    /// Said above the summary when the rows are not everything there is (a table's page).
    var scope: String? = nil
    var widthKey: String
    var actions: GridActions? = nil

    private static let none = "\u{1}none"

    var body: some View {
        let spec = model.spec(for: data)
        let summary = model.summary(of: data)
        let kind = model.chart ?? (summary.datesDown ? .lines : .bars)
        let plot = model.view == .chart ? SummaryPlot(summary, kind: kind) : nil
        VStack(spacing: 0) {
            controls(spec, kind: kind)
            Divider()
            let said = notes(summary, plot: plot)
            if !said.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(verbatim: said.joined(separator: " ")).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                Divider()
            }
            if summary.rows.isEmpty {
                Text(verbatim: L("Nothing to summarise")).foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let plot {
                SummaryChart(plot: plot, kind: kind, valueTitle: summary.valueTitle, dates: summary.datesDown)
            } else {
                DataGrid(data: SummaryFormat.grid(summary, version: stamp(spec)), selectableCells: true, showRowNumbers: false, actions: actions)
                    .widths(widthKey, persist: false)
            }
        }
    }

    /// A grid version that changes with the rows and with the spec.
    private func stamp(_ spec: SummarySpec) -> Int {
        var h = Hasher()
        h.combine(data.version); h.combine(data.rowSet); h.combine(data.rows.count)
        h.combine(spec.rows); h.combine(spec.column); h.combine(spec.value)
        h.combine(spec.function); h.combine(spec.dates); h.combine(spec.sort)
        return h.finalize()
    }

    private func notes(_ s: Summary, plot: SummaryPlot?) -> [String] {
        var out: [String] = []
        if let scope { out.append(scope) }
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

    private func set(_ change: (inout SummarySpec) -> Void) {
        var s = model.spec(for: data)
        change(&s)
        model.chosen = s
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

    private func holdsDates(_ name: String?) -> Bool {
        guard let name, let c = data.columns.firstIndex(where: { $0.name == name }) else { return false }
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
        let columns = names.map { ($0, $0) }
        let optional = [(Self.none, L("None"))] + columns
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                menu(L("Rows"), Binding(get: { spec.rows.first ?? "" }, set: { v in set { $0.rows = [v] + $0.rows.dropFirst().filter { $0 != v } } }), columns)
                menu(L("then"), Binding(get: { spec.rows.count > 1 ? spec.rows[1] : Self.none },
                                        set: { v in set { $0.rows = Array($0.rows.prefix(1)) + (v == Self.none || v == $0.rows.first ? [] : [v]) } }), optional)
                menu(L("Columns"), Binding(get: { spec.column ?? Self.none }, set: { v in set { $0.column = v == Self.none ? nil : v } }), optional)
                HStack(spacing: 4) {
                    menu(L("Values"), Binding(get: { spec.value ?? Self.none }, set: { v in
                        set {
                            if v == Self.none { $0.value = nil; $0.function = .count; return }
                            $0.value = v
                            if $0.function == .count || $0.function.needsNumbers { $0.function = holdsNumbers(v) ? ($0.function == .count ? .sum : $0.function) : .count }
                        }
                    }), [(Self.none, L("Rows"))] + columns)
                    menu(nil, Binding(get: { spec.function.rawValue }, set: { v in set { $0.function = SummaryFunction(rawValue: v) ?? .count } }),
                         SummaryFunction.allCases.map { ($0.rawValue, L($0.rawValue)) })
                        .disabled(spec.value == nil)
                }
                if holdsDates(spec.rows.first) || holdsDates(spec.rows.dropFirst().first) || holdsDates(spec.column) {
                    menu(L("Dates"), Binding(get: { spec.dates.rawValue }, set: { v in set { $0.dates = SummaryDates(rawValue: v) ?? .month } }),
                         SummaryDates.allCases.map { ($0.rawValue, L($0.rawValue)) })
                }
                menu(L("Order"), Binding(get: { spec.sort.rawValue }, set: { v in set { $0.sort = SummarySort(rawValue: v) ?? .label } }),
                     SummarySort.allCases.map { ($0.rawValue, L($0.rawValue)) })
                if model.view == .chart {
                    SegmentedPicker(selection: Binding(get: { kind }, set: { model.chart = $0 }),
                                    options: SummaryChartKind.allCases.map { ($0, L($0.rawValue)) })
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
        .chromeSurface()
    }

    private func menu(_ title: String?, _ selection: Binding<String>, _ options: [(String, String)]) -> some View {
        HStack(spacing: 4) {
            if let title { Text(verbatim: title).foregroundStyle(.secondary) }
            Picker("", selection: selection) {
                ForEach(options, id: \.0) { Text(verbatim: $0.1).tag($0.0) }
            }
            .valuePopUp().pickerStyle(.menu).labelsHidden().fixedSize()
            .accessibilityLabel(Text(verbatim: title ?? L("Function")))
        }
    }
}

/// A summary drawn: bars (lying down for names, standing for dates), lines, areas or a pie. Resting the pointer on a
/// group shows its values.
struct SummaryChart: View {
    let plot: SummaryPlot
    let kind: SummaryChartKind
    let valueTitle: String
    let dates: Bool

    @State private var hover: String?

    private var lying: Bool { kind == .bars && !dates }
    private var seriesName: String { L("Series") }
    private var groupName: String { L("Group") }

    var body: some View {
        GeometryReader { geo in
            if kind == .pie {
                pie.padding(20).frame(width: geo.size.width, height: geo.size.height)
            } else if lying {
                // One line per group: past the pane's height, the chart scrolls.
                ScrollView(.vertical) {
                    chart.frame(height: CGFloat(plot.categories.count) * 30 + 70).padding(12)
                        .frame(minHeight: geo.size.height, alignment: .top)
                }
            } else {
                chart.padding(12).frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    private var pie: some View {
        Chart(plot.points) { p in
            SectorMark(angle: .value(valueTitle, p.value), innerRadius: .ratio(0.55), angularInset: 1.5)
                .cornerRadius(3)
                .foregroundStyle(by: .value(groupName, p.category))
                .annotation(position: .overlay) {
                    if plot.points.count <= 8 { Text(verbatim: short(p.value)).font(.caption).foregroundStyle(.white) }
                }
        }
        .chartLegend(position: .trailing, alignment: .center)
    }

    private var chart: some View {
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
        .chartLegend(plot.series.isEmpty ? .hidden : .visible)
        .chartLegend(position: .bottom, alignment: .leading)
        .modifier(Domain(categories: plot.categories, lying: lying))
        .chartOverlay { proxy in
            GeometryReader { g in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let at) = phase, let frame = proxy.plotFrame else { hover = nil; return }
                        let origin = g[frame].origin
                        hover = lying ? proxy.value(atY: at.y - origin.y, as: String.self) : proxy.value(atX: at.x - origin.x, as: String.self)
                    }
            }
        }
    }

    /// The groups in the summary's order (Charts would otherwise sort nothing but also drop the order between series).
    private struct Domain: ViewModifier {
        let categories: [String]
        let lying: Bool

        func body(content: Content) -> some View {
            if lying {
                content.chartYScale(domain: categories)
                    .chartYAxis { AxisMarks(position: .leading) { AxisValueLabel() } }
            } else {
                content.chartXScale(domain: categories)
                    .chartXAxis { AxisMarks(values: .automatic(desiredCount: 12)) { AxisGridLine(); AxisTick(); AxisValueLabel(collisionResolution: .greedy) } }
            }
        }
    }

    private func card(_ category: String) -> some View {
        let rows = plot.points.filter { $0.category == category }
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: category).font(.callout.weight(.semibold))
            ForEach(rows) { p in
                HStack(spacing: 8) {
                    if !p.series.isEmpty { Text(verbatim: p.series).foregroundStyle(.secondary) }
                    Spacer(minLength: 8)
                    Text(verbatim: short(p.value)).monospacedDigit()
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
