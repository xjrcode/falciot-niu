import SwiftUI
import AppKit

// The Schema Map tab: one table in the middle with the tables it is related to around it, and the paths between two
// tables with the JOINs that follow them. The graph, the paths and the layout are `Core/SchemaGraph.swift`; the
// drawing is `SchemaMapCanvas.swift`.

/// Which columns a table shows on the map.
enum SchemaColumnMode: String, CaseIterable, Sendable {
    /// The primary key's and the foreign keys' columns.
    case keys
    case all
    /// The table's name alone.
    case none
}

/// One column as a table draws it on the map.
struct SchemaNodeRow: Hashable {
    var name: String
    var type: String
    var primary: Bool
    var foreign: Bool
    /// "… 12 more": the rows past `SchemaMapModel.rowCap`.
    var more = false
}

@Observable @MainActor
final class SchemaMapModel {
    let session: DBSession
    let source: SchemaMapSource
    @ObservationIgnored weak var space: DatabaseSpace?
    @ObservationIgnored var openTable: (TableRef) -> Void = { _ in }
    @ObservationIgnored var openQuery: (String) -> Void = { _ in }

    private(set) var graph = SchemaGraph()
    private(set) var loading = false
    private(set) var loaded = false
    var error: String?

    /// The table in the middle.
    private(set) var focus: String?
    /// Every table of the database is on the map, in layers, instead of one table and what is around it.
    var whole = false { didSet { if whole != oldValue { expanded = []; hidden = []; pinned = []; rebuild(); fit() } } }
    /// How many relations away from the focus the map reaches by itself.
    var hops = 1 { didSet { if hops != oldValue { pinned = []; rebuild(); fit() } } }
    var columnMode = SchemaColumnMode.keys { didSet { if columnMode != oldValue { rebuild() } } }
    /// The tables on the map, with their level.
    private(set) var levels: [SchemaLevel] = []
    private(set) var positions: [String: CGPoint] = [:]
    /// More tables were in reach than the map takes (`tableCap`).
    private(set) var truncated = false
    /// Each table's columns, read when the table first comes on the map.
    private(set) var columns: [String: [ColumnDef]] = [:]
    var selection: String? { didSet { if selection != oldValue { revision += 1 } } }

    var pathFrom: String?
    var pathTo: String?
    private(set) var paths: [SchemaPath] = []
    private(set) var pathsTruncated = false
    var pathIndex: Int? { didSet { if pathIndex != oldValue { rebuild() } } }
    var showPaths = false { didSet { if showPaths != oldValue { revision += 1 } } }

    /// The canvas draws again when this changes.
    private(set) var revision = 0
    private(set) var scale: CGFloat = 1
    @ObservationIgnored var offset = CGPoint.zero
    @ObservationIgnored var viewSize = CGSize.zero
    @ObservationIgnored private var fitPending = true

    /// Tables moved by hand: they stay where they were put until the focus, the reach or the view changes.
    @ObservationIgnored private var pinned = Set<String>()
    /// Tables whose relations were opened by hand ("+N"), in the order they were.
    @ObservationIgnored private var expanded: [String] = []
    @ObservationIgnored private var hidden = Set<String>()
    @ObservationIgnored private var wanted: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var columnsAsked = Set<String>()

    /// The map takes at most this many tables at once.
    static let tableCap = 300
    /// A database with at most this many tables opens whole when no table was asked for.
    static let wholeUpTo = 40
    /// A table draws at most this many columns.
    static let rowCap = 40
    static let scaleRange: ClosedRange<CGFloat> = 0.1...2.5
    /// Below this scale a table draws its name alone.
    static let detailScale: CGFloat = 0.55

    convenience init(session: DBSession, driver: SQLDriver, kind: DBKind, space: DatabaseSpace?, focus: String? = nil) {
        self.init(session: session, source: .sql(driver, kind: kind), space: space, focus: focus)
    }

    init(session: DBSession, source: SchemaMapSource, space: DatabaseSpace?, focus: String? = nil) {
        self.session = session
        self.source = source
        self.space = space
        wanted = focus
        reload()
    }

    /// Reads every relation of the database again (a SQL database's foreign keys in one catalog query, an API's from
    /// its metadata) and draws the map anew around its focus.
    func reload() {
        let source = source
        let schema = space?.currentSchema
        let listed = (space?.items ?? []).filter { $0.kind == .table }
        generation += 1
        let g = generation
        loading = true
        Task {
            defer { if g == generation { loading = false } }
            do {
                let keys = try await session.perform(origin: .app) { try source.keys(schema) }
                guard g == generation else { return }
                graph = SchemaGraph(tables: listed, foreignKeys: keys)
                columns = [:]; columnsAsked = []
                let first = !loaded
                loaded = true
                error = nil
                if first, wanted == nil, graph.tables.count <= Self.wholeUpTo { whole = true }
                let next = [wanted, focus].compactMap { $0 }.first { graph.index($0) != nil } ?? graph.mostConnected
                wanted = nil
                if pathFrom.map({ graph.index($0) == nil }) ?? false { pathFrom = nil }
                if pathTo.map({ graph.index($0) == nil }) ?? false { pathTo = nil }
                paths = []; pathIndex = nil
                centre(next)
            } catch {
                guard g == generation else { return }
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: what is on the map

    var visible: [String] { levels.map(\.id) }

    /// The table the map is on: the focused one, or in the whole view the selected one. Find Path offers it first.
    var current: String? { whole ? selection : focus }

    /// Puts `id` in the middle, with its relations around it.
    func setFocus(_ id: String?) {
        guard loaded else { wanted = id; return }
        if whole {
            focus = id
            selection = id
            whole = false
        } else {
            centre(id)
        }
    }

    /// Draws the map anew around `id`, in the view it is in.
    private func centre(_ id: String?) {
        focus = id
        selection = whole ? nil : id
        expanded = []; hidden = []; pinned = []
        rebuild()
        fit()
    }

    /// Brings the tables related to `id` that are off the map.
    func expand(_ id: String) {
        hidden.subtract(graph.neighbours(of: id))
        if !expanded.contains(id) { expanded.append(id) }
        rebuild()
    }

    func hide(_ id: String) {
        guard whole || id != focus else { return }
        hidden.insert(id)
        expanded.removeAll { $0 == id }
        if selection == id { selection = nil }
        rebuild()
    }

    func move(_ id: String, to p: CGPoint) {
        positions[id] = p
        pinned.insert(id)
        revision += 1
    }

    func open(_ id: String) {
        guard let t = space?.items.first(where: { $0.id == id }) ?? graph.table(id) else { return }
        openTable(t)
    }

    /// What a table is called on the map: its name, with its schema when that is not the one on screen.
    func title(_ id: String) -> String {
        guard let t = graph.table(id) else { return id }
        if let s = t.schema, !s.isEmpty, s != space?.currentSchema { return s + "." + t.name }
        return t.name
    }

    /// The levels, the places and the columns to read, from the focus, the reach, what was opened or hidden by hand
    /// and the path on show; or from the whole database (`whole`).
    private func rebuild() {
        defer { revision += 1 }
        let onPath = Set(shownPath.map { graph.tables(on: $0).map { graph.tables[$0].id } } ?? [])
        if whole {
            let all = graph.layers(cap: Self.tableCap)
            func shown(_ id: String) -> Bool { !hidden.contains(id) || onPath.contains(id) }
            let layered = all.levels.filter { shown($0.id) }
            let loose = all.loose.filter(shown)
            levels = layered + loose.map { SchemaLevel(id: $0, level: 0) }
            truncated = all.truncated
            let order = levels.map(\.id)
            var heights: [String: CGFloat] = [:]
            for id in order { heights[id] = SchemaLayout.nodeHeight(rows: rows(of: id).count) }
            let placed = SchemaLayout.placeAll(layered, loose: loose, heights: heights) { [graph] in graph.neighbours(of: $0) }
            var next: [String: CGPoint] = [:]
            for id in order { next[id] = pinned.contains(id) ? (positions[id] ?? placed[id] ?? .zero) : (placed[id] ?? .zero) }
            positions = next
            loadColumns(order)
            return
        }
        guard let focus, graph.index(focus) != nil else { levels = []; positions = [:]; truncated = false; return }
        let near = graph.neighbourhood(of: focus, hops: max(hops, 1), cap: Self.tableCap)
        var order = near.levels.map(\.id)
        var level: [String: Int] = [:]
        for l in near.levels { level[l.id] = l.level }
        var cut = near.truncated
        func add(_ id: String, _ l: Int) {
            guard level[id] == nil else { return }
            if order.count >= Self.tableCap { cut = true; return }
            level[id] = l
            order.append(id)
        }
        for x in expanded {
            guard let lx = level[x] else { continue }
            for n in graph.neighbours(of: x) { add(n, lx + (lx < 0 ? -1 : 1)) }
        }
        // The path on show brings its tables: each one beside the table before it on the path.
        if let p = shownPath {
            let ids = graph.tables(on: p).map { graph.tables[$0].id }
            if let first = ids.firstIndex(where: { level[$0] != nil }) {
                for i in stride(from: first - 1, through: 0, by: -1) { add(ids[i], (level[ids[i + 1]] ?? 0) - 1) }
                for i in ids.indices.dropFirst(first + 1) { add(ids[i], (level[ids[i - 1]] ?? 0) + 1) }
            }
        }
        order.removeAll { hidden.contains($0) && $0 != focus && !onPath.contains($0) }
        levels = order.map { SchemaLevel(id: $0, level: level[$0] ?? 0) }
        truncated = cut

        var heights: [String: CGFloat] = [:]
        for id in order { heights[id] = SchemaLayout.nodeHeight(rows: rows(of: id).count) }
        let placed = SchemaLayout.place(levels, heights: heights) { [graph] in graph.neighbours(of: $0) }
        var next: [String: CGPoint] = [:]
        for id in order { next[id] = pinned.contains(id) ? (positions[id] ?? placed[id] ?? .zero) : (placed[id] ?? .zero) }
        positions = next
        loadColumns(order)
    }

    /// The columns a table draws (`columnMode`). Until its columns are read, the columns its relations name.
    func rows(of id: String) -> [SchemaNodeRow] {
        guard columnMode != .none, let i = graph.index(id) else { return [] }
        var foreign = Set<String>()
        for s in graph.steps(of: i) where s.forward { foreign.formUnion(graph.relations[s.relation].columns) }
        for r in graph.selfReferences(of: i) { foreign.formUnion(graph.relations[r].columns) }
        var out: [SchemaNodeRow]
        if let cols = columns[id], !cols.isEmpty {
            out = cols.filter { columnMode == .all || $0.isPrimaryKey || foreign.contains($0.name) }
                .map { SchemaNodeRow(name: $0.name, type: $0.type, primary: $0.isPrimaryKey, foreign: foreign.contains($0.name)) }
        } else {
            out = foreign.sorted().map { SchemaNodeRow(name: $0, type: "", primary: false, foreign: true) }
        }
        if out.count > Self.rowCap {
            let rest = out.count - Self.rowCap + 1
            out = Array(out.prefix(Self.rowCap - 1)) + [SchemaNodeRow(name: String(format: L("… %d more"), rest), type: "", primary: false, foreign: false, more: true)]
        }
        return out
    }

    func height(of id: String) -> CGFloat { SchemaLayout.nodeHeight(rows: rows(of: id).count) }

    func frame(of id: String) -> CGRect? {
        positions[id].map { CGRect(x: $0.x, y: $0.y, width: SchemaLayout.nodeWidth, height: height(of: id)) }
    }

    /// Reads the columns of the tables that came on the map, once each, in one visit to the session queue.
    private func loadColumns(_ ids: [String]) {
        let missing = ids.filter { !columnsAsked.contains($0) }.compactMap { graph.table($0) }
        guard !missing.isEmpty else { return }
        for t in missing { columnsAsked.insert(t.id) }
        let source = source, g = generation
        Task {
            let read = (try? await session.perform(origin: .app) { missing.map { ($0.id, (try? source.columns($0)) ?? []) } }) ?? []
            guard g == generation, !read.isEmpty else { return }
            for (id, cols) in read { columns[id] = cols }
            rebuild()
        }
    }

    // MARK: paths

    /// The path drawn on the map: the one picked in the list, while the list is open.
    var shownPath: SchemaPath? {
        guard showPaths, let i = pathIndex, paths.indices.contains(i) else { return nil }
        return paths[i]
    }

    /// Lists the paths between the two tables picked and shows the first on the map.
    func findPaths() {
        guard let a = pathFrom, let b = pathTo, a != b else { return }
        let found = graph.paths(from: a, to: b)
        paths = found.paths
        pathsTruncated = found.truncated
        showPaths = true
        pathIndex = paths.isEmpty ? nil : 0
        rebuild()
        fit()
    }

    func closePaths() {
        showPaths = false
        rebuild()
    }

    func swapPath() {
        (pathFrom, pathTo) = (pathTo, pathFrom)
        if showPaths { findPaths() }
    }

    /// The SELECT with the JOINs that follow `p`, in the connection's dialect; nil for an API, which has no SQL.
    func sql(_ p: SchemaPath) -> String? {
        guard let dialect = source.dialect else { return nil }
        return SchemaJoin.sql(p, in: graph, dialect: dialect) { [columns] t, c in
            columns[t.id]?.first { $0.name == c }?.nullable ?? false
        }
    }

    // MARK: view

    func zoom(by factor: CGFloat, at point: CGPoint? = nil) {
        let p = point ?? CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
        let next = min(max(scale * factor, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
        guard next != scale else { return }
        let k = next / scale
        offset = CGPoint(x: p.x - (p.x - offset.x) * k, y: p.y - (p.y - offset.y) * k)
        scale = next
        revision += 1
    }

    /// Shows every table of the map, at its natural size when they fit. While tables show columns the map is not
    /// made smaller than the scale at which columns are drawn (`detailScale`): it starts at its top-left corner and
    /// the rest is a scroll away, instead of tall boxes with a name alone.
    func fit() {
        fitPending = true
        fitIfPending()
        revision += 1
    }

    /// The canvas calls this once it has a size.
    func fitIfPending() {
        guard fitPending, viewSize.width > 40, viewSize.height > 40 else { return }
        var box = CGRect.null
        for id in visible { if let f = frame(of: id) { box = box.union(f) } }
        guard !box.isNull else { return }
        fitPending = false
        let margin: CGFloat = 36
        let s = min((viewSize.width - 2 * margin) / box.width, (viewSize.height - 2 * margin) / box.height, 1)
        // A path on show is seen whole, whatever the scale.
        let least = columnMode == .none || shownPath != nil ? Self.scaleRange.lowerBound : Self.detailScale
        scale = min(max(s, least), Self.scaleRange.upperBound)
        func start(_ room: CGFloat, _ low: CGFloat, _ mid: CGFloat, _ length: CGFloat) -> CGFloat {
            length * scale <= room - 2 * margin ? room / 2 - mid * scale : margin - low * scale
        }
        offset = CGPoint(x: start(viewSize.width, box.minX, box.midX, box.width), y: start(viewSize.height, box.minY, box.midY, box.height))
    }
}

// MARK: - View

struct SchemaMapTabView: View {
    @Bindable var model: SchemaMapModel

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: L("Schema Map"),
                      subtitle: model.loaded ? String(format: L("%d tables · %d relations"), model.graph.tables.count, model.graph.relations.count) : nil) {
                if model.loading { ProgressView().controlSize(.small) }
                Button { model.reload() } label: { Label(L("Refresh"), systemImage: "arrow.clockwise") }
                    .help(L("Read the tables' foreign keys again"))
            }
            if let e = model.error { ErrorBanner(text: e) { model.error = nil } }
            Divider()
            controls
            Divider()
            HStack(spacing: 0) {
                SchemaMapCanvasView(model: model, revision: model.revision)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .overlay(alignment: .top) { notice }
                if model.showPaths {
                    Divider()
                    SchemaPathsPanel(model: model).frame(width: 340)
                }
            }
            Divider()
            BottomBar {
                Text(verbatim: status).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer()
                Text(verbatim: L("Double-click a table to open it. Drag a table to move it.")).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var tables: [TableRef] { model.graph.tables }

    /// The bar, with its labels when they fit: a narrow tab (the paths open, a long language) drops them before a
    /// label wraps or a table's name is cut to nothing.
    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            bar(labels: true)
            bar(labels: false)
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .chromeSurface()
    }

    private func label(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(.secondary).lineLimit(1).fixedSize()
    }

    @ViewBuilder private func bar(labels: Bool) -> some View {
        HStack(spacing: 10) {
            SegmentedPicker(selection: $model.whole, options: [(false, L("Focus")), (true, L("Whole Schema"))])
                .help(L("One table with the tables around it, or every table of the database"))
            if !model.whole {
                SchemaTablePicker(prompt: L("Table"), tables: tables, selection: model.focus, title: model.title) { model.setFocus($0) }
                if labels { label(L("Reach")) }
                SegmentedPicker(selection: $model.hops, options: [(1, "1"), (2, "2"), (3, "3")])
                    .help(L("How many relations away from the focused table the map reaches"))
            }
            if labels { label(L("Columns")) }
            SegmentedPicker(selection: $model.columnMode,
                            options: [(SchemaColumnMode.keys, L("Keys")), (SchemaColumnMode.all, L("All")), (SchemaColumnMode.none, L("None"))])
            BarDivider()
            if labels { label(L("Find Path")) }
            SchemaTablePicker(prompt: L("From"), tables: tables, selection: model.pathFrom, first: model.current, title: model.title) { model.pathFrom = $0; model.findPaths() }
            Button { model.swapPath() } label: { Image(systemName: "arrow.left.arrow.right") }
                .iconControl(L("Swap the two tables"))
                .disabled(model.pathFrom == nil && model.pathTo == nil)
            SchemaTablePicker(prompt: L("To"), tables: tables, selection: model.pathTo, first: model.current, title: model.title) { model.pathTo = $0; model.findPaths() }
            Spacer(minLength: 8)
            Button { model.zoom(by: 1 / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                .iconControl(L("Zoom Out"))
            Text(verbatim: String(Int((model.scale * 100).rounded())) + " %").monospacedDigit().frame(minWidth: 44)
            Button { model.zoom(by: 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                .iconControl(L("Zoom In"))
            Button { model.fit() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .iconControl(L("Zoom to Fit"))
        }
    }

    @ViewBuilder private var notice: some View {
        if model.loaded, model.graph.relations.isEmpty {
            Text(verbatim: L("This database declares no foreign keys, so the map has no relations to draw."))
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 10)
        }
    }

    private var status: String {
        guard model.loaded else { return model.loading ? L("Reading the relations…") : "" }
        var s = String(format: L("Showing %d of %d tables"), model.visible.count, model.graph.tables.count)
        if model.truncated { s += " · " + String(format: model.whole ? L("only the first %d") : L("only the first %d in reach"), SchemaMapModel.tableCap) }
        return s
    }
}

/// A button that names a table and opens a list of the database's tables with a search field.
struct SchemaTablePicker: View {
    let prompt: String
    let tables: [TableRef]
    let selection: String?
    /// The table offered first in the list: the one the map is on.
    var first: String? = nil
    let title: (String) -> String
    let pick: (String) -> Void

    @State private var open = false
    @State private var query = ""
    @FocusState private var searching: Bool

    private var matches: [TableRef] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var all = q.isEmpty ? tables : tables.filter { $0.id.lowercased().contains(q) }
        if let first, let i = all.firstIndex(where: { $0.id == first }), i > 0 { all.insert(all.remove(at: i), at: 0) }
        return Array(all.prefix(300))
    }

    var body: some View {
        Button { query = ""; open = true } label: {
            HStack(spacing: 4) {
                Text(verbatim: selection.map(title) ?? prompt)
                    .lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small).foregroundStyle(.secondary)
            }
            .frame(minWidth: 70, maxWidth: 170)
        }
        .help(selection.map { prompt + ": " + title($0) } ?? prompt)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(spacing: 6) {
                TextField(L("Search tables"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searching)
                    .onSubmit { if let t = matches.first { choose(t.id) } }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches, id: \.id) { t in
                            Button { choose(t.id) } label: {
                                Text(verbatim: title(t.id)).font(Theme.tableMono).lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 3).padding(.horizontal, 6)
                                    .background(t.id == selection ? Color.paletteSelection : .clear, in: RoundedRectangle(cornerRadius: 5))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if matches.isEmpty { Text(verbatim: L("No tables")).foregroundStyle(.secondary).padding(.bottom, 6) }
            }
            .padding(8)
            .frame(width: 280, height: 320)
            .onAppear { searching = true }
        }
    }

    private func choose(_ id: String) {
        open = false
        pick(id)
    }
}

/// The paths between the two tables picked, and the SQL that follows the one selected.
struct SchemaPathsPanel: View {
    @Bindable var model: SchemaMapModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: L("Paths")).font(.headline)
                Spacer()
                Button { model.closePaths() } label: { Image(systemName: "xmark") }
                    .iconControl(L("Close"))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            if model.paths.isEmpty {
                Text(verbatim: L("No path of up to 6 relations joins these two tables through their foreign keys."))
                    .foregroundStyle(.secondary).padding(12)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.paths.enumerated()), id: \.element.id) { i, p in
                            Button { model.pathIndex = i } label: { row(i, p) }.buttonStyle(.plain)
                        }
                        if model.pathsTruncated {
                            Text(verbatim: L("There are more paths; only the shortest are listed."))
                                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 4)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: .infinity)
                if let p = model.shownPath, let sql = model.sql(p) {
                    Divider()
                    ScrollView {
                        Text(verbatim: sql).font(Theme.codeMono).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    }
                    .frame(height: 200)
                    Divider()
                    HStack {
                        Button(L("Copy SQL")) { copyToPasteboard(sql) }
                        Spacer()
                        Button(L("Open in Query Tab")) { model.openQuery(sql) }.buttonStyle(PrimaryButtonStyle())
                    }
                    .controlSize(.small)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                }
            }
        }
        .chromeSurface()
    }

    @ViewBuilder private func row(_ i: Int, _ p: SchemaPath) -> some View {
        let n = p.steps.count
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: n == 1 ? L("1 join") : String(format: L("%d joins"), n)).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: model.graph.describe(p, columns: false)).font(Theme.tableMono).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: model.graph.keys(of: p).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(model.pathIndex == i ? Color.paletteSelection : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }
}
