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
    /// The column takes no NULL. False too while the table's columns are not read.
    var notNull = false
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
    var columnMode = SchemaColumnMode.keys {
        didSet {
            guard columnMode != oldValue else { return }
            rowsKnown = [:]
            // Columns asked for on a map too small to draw them: the map grows to the scale that shows them.
            if columnMode != .none, scale < Self.detailScale { zoom(by: Self.detailScale * 1.001 / scale) }
            settleCompact()
            rebuild()
        }
    }
    /// The map is too small for columns to be read (`detailScale`): every table is its name alone, and as tall as
    /// that, so the map is laid out for names. The layout changes when the zoom crosses that scale.
    private(set) var compact = false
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
    var showPaths = false { didSet { if showPaths != oldValue { revision += 1; panelMoved = true } } }

    /// The canvas draws again when this changes.
    private(set) var revision = 0
    private(set) var scale: CGFloat = 1
    @ObservationIgnored var offset = CGPoint.zero
    @ObservationIgnored var viewSize = CGSize.zero
    @ObservationIgnored private var fitPending = true
    /// The list of paths opened or closed: the canvas is about to take another width, and the map is fitted to it then
    /// (fitted to the old one, the end of the path was left behind the list).
    @ObservationIgnored private var panelMoved = false

    /// Tables moved by hand: they stay where they were put until the focus, the reach or the view changes.
    @ObservationIgnored private var pinned = Set<String>()
    /// Tables whose relations were opened by hand ("+N"), in the order they were.
    @ObservationIgnored private var expanded: [String] = []
    @ObservationIgnored private var hidden = Set<String>()
    @ObservationIgnored private var wanted: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var columnsAsked = Set<String>()
    @ObservationIgnored private var columnsTries: [String: Int] = [:]
    private static let columnsBatch = 20
    @ObservationIgnored private var reachKnown: [String: Set<String>] = [:]
    /// What each table draws and how many of its relations are off the map: worked out once, not at every drawing.
    @ObservationIgnored private var rowsKnown: [String: [SchemaNodeRow]] = [:]
    @ObservationIgnored private var hiddenKnown: [String: Int] = [:]
    @ObservationIgnored private var shownKnown: Set<String>?

    /// The tables a path can reach from `id`, worked out once for each graph.
    func reach(from id: String) -> Set<String> {
        if let r = reachKnown[id] { return r }
        let r = graph.reachable(from: id)
        reachKnown[id] = r
        return r
    }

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
                graph = SchemaGraph(tables: listed, foreignKeys: keys.keys, owned: keys.owned, bare: keys.bare)
                columns = [:]; columnsAsked = []; columnsTries = [:]; reachKnown = [:]; rowsKnown = [:]; hiddenKnown = [:]; shownKnown = nil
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

    /// What the Focus list offers first: the tables of the path on show, from one end to the other; without one, the
    /// two ends picked in Find Path.
    var pathTables: [String] {
        if let p = shownPath { return graph.tables(on: p).map { graph.tables[$0].id } }
        return [pathFrom, pathTo].compactMap { $0 }
    }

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
        hiddenKnown = [:]; shownKnown = nil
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
            for id in order { heights[id] = height(of: id) }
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
                // Never level 0: that is the focused table's place alone.
                for i in stride(from: first - 1, through: 0, by: -1) { let l = (level[ids[i + 1]] ?? 0) - 1; add(ids[i], l == 0 ? -1 : l) }
                for i in ids.indices.dropFirst(first + 1) { let l = (level[ids[i - 1]] ?? 0) + 1; add(ids[i], l == 0 ? 1 : l) }
            }
        }
        order.removeAll { hidden.contains($0) && $0 != focus && !onPath.contains($0) }
        levels = order.map { SchemaLevel(id: $0, level: level[$0] ?? 0) }
        truncated = cut

        var heights: [String: CGFloat] = [:]
        for id in order { heights[id] = height(of: id) }
        let placed = SchemaLayout.place(levels, heights: heights) { [graph] in graph.neighbours(of: $0) }
        var next: [String: CGPoint] = [:]
        for id in order { next[id] = pinned.contains(id) ? (positions[id] ?? placed[id] ?? .zero) : (placed[id] ?? .zero) }
        positions = next
        loadColumns(order)
    }

    /// The columns a table draws (`columnMode`). Until its columns are read, the columns its relations name.
    func rows(of id: String) -> [SchemaNodeRow] {
        if let known = rowsKnown[id] { return known }
        let out = makeRows(of: id, mode: columnMode, capped: true)
        rowsKnown[id] = out
        return out
    }

    /// The tables related to `id` that are off the map, counted.
    func hiddenCount(of id: String) -> Int {
        if let n = hiddenKnown[id] { return n }
        let shown = shownKnown ?? Set(visible)
        shownKnown = shown
        let n = graph.hidden(of: id, visible: shown).count
        hiddenKnown[id] = n
        return n
    }

    /// A table's columns for a file (`SchemaMapExport`): those of the Columns setting, every one of them (`rowCap`
    /// is the drawing's). `keys`: a file that needs the key columns to say its relations gets them with None too.
    func exportRows(of id: String, keys: Bool) -> [SchemaNodeRow] {
        makeRows(of: id, mode: columnMode == .none && keys ? .keys : columnMode, capped: false)
    }

    private func makeRows(of id: String, mode columnMode: SchemaColumnMode, capped: Bool) -> [SchemaNodeRow] {
        guard columnMode != .none, let i = graph.index(id) else { return [] }
        var foreign = Set<String>()
        for s in graph.steps(of: i) where s.forward { foreign.formUnion(graph.relations[s.relation].columns) }
        for r in graph.selfReferences(of: i) { foreign.formUnion(graph.relations[r].columns) }
        var out: [SchemaNodeRow]
        if let cols = columns[id], !cols.isEmpty {
            out = cols.filter { columnMode == .all || $0.isPrimaryKey || foreign.contains($0.name) }
                .map { SchemaNodeRow(name: $0.name, type: $0.type, primary: $0.isPrimaryKey, foreign: foreign.contains($0.name), notNull: !$0.nullable) }
        } else {
            out = foreign.sorted().map { SchemaNodeRow(name: $0, type: "", primary: false, foreign: true) }
        }
        if capped, out.count > Self.rowCap {
            let rest = out.count - Self.rowCap + 1
            out = Array(out.prefix(Self.rowCap - 1)) + [SchemaNodeRow(name: String(format: L("… %d more"), rest), type: "", primary: false, foreign: false, more: true)]
        }
        return out
    }

    func height(of id: String) -> CGFloat { compact ? SchemaLayout.headerHeight : SchemaLayout.nodeHeight(rows: rows(of: id).count) }

    /// `compact` as the scale and the columns asked for make it; true when it changed.
    @discardableResult
    private func settleCompact() -> Bool {
        let c = columnMode != .none && scale < Self.detailScale
        guard c != compact else { return false }
        compact = c
        return true
    }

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
            // A few tables at a visit, so that whatever else waits for the connection gets its turn between them.
            for from in stride(from: 0, to: missing.count, by: Self.columnsBatch) {
                guard g == generation else { return }
                let part = Array(missing[from..<min(from + Self.columnsBatch, missing.count)])
                let read = (try? await session.perform(origin: .app) { part.map { ($0.id, try? source.columns($0)) } }) ?? part.map { ($0.id, nil) }
                guard g == generation else { return }
                var any = false
                for (id, cols) in read {
                    if let cols { columns[id] = cols; rowsKnown[id] = nil; any = true; continue }
                    // Not read: asked again when the map is next made, a couple of times at most.
                    columnsTries[id, default: 0] += 1
                    if columnsTries[id, default: 0] < 3 { columnsAsked.remove(id) }
                }
                if any { rebuild() }
            }
        }
    }

    // MARK: paths

    /// The path drawn on the map: the one picked in the list, while the list is open.
    var shownPath: SchemaPath? {
        guard showPaths, let i = pathIndex, paths.indices.contains(i) else { return nil }
        return paths[i]
    }

    /// Picks one end of the path. An end the other cannot reach (`SchemaGraph.reachable`) clears the other: the
    /// lists offer it apart, to start a new pair, never to end in "no path".
    func setPath(from id: String) {
        pathFrom = id
        if let to = pathTo, !graph.reachable(from: id).contains(to) { pathTo = nil }
        findPaths()
    }

    func setPath(to id: String) {
        pathTo = id
        if let from = pathFrom, !graph.reachable(from: id).contains(from) { pathFrom = nil }
        findPaths()
    }

    /// Lists the paths between the two tables picked and shows the first on the map.
    func findPaths() {
        guard let a = pathFrom, let b = pathTo, a != b else {
            if showPaths { paths = []; pathIndex = nil; closePaths() }
            return
        }
        let found = graph.paths(from: a, to: b)
        paths = found.paths
        pathsTruncated = found.truncated
        showPaths = true
        pathIndex = paths.isEmpty ? nil : 0
        rebuild()
        fit()
    }

    /// Closes the list of paths. The map is fitted again: a path seen whole as names alone leaves the map too small
    /// for its columns, and they come back with it.
    func closePaths() {
        showPaths = false
        rebuild()
        fit()
    }

    /// Forgets both ends of the path.
    func clearPath() {
        pathFrom = nil; pathTo = nil
        paths = []; pathIndex = nil; pathsTruncated = false
        closePaths()
    }

    func swapPath() {
        (pathFrom, pathTo) = (pathTo, pathFrom)
        if showPaths { findPaths() }
    }

    /// The SELECT with the JOINs that follow `p`, in the connection's dialect; nil for an API, which has no SQL.
    func sql(_ p: SchemaPath) -> String? {
        guard let dialect = source.dialect else { return nil }
        return SchemaJoin.sql(p, in: graph, dialect: dialect) { [columns] t, c in
            // A column not read yet may hold no value: the join that keeps the rows.
            columns[t.id]?.first { $0.name == c }?.nullable ?? true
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
        // Crossing the scale at which columns are drawn lays the map out anew, for names or for columns.
        if settleCompact() { rebuild() }
        revision += 1
    }

    /// Shows every table of the map, at its natural size when they fit. While tables show columns the map is not
    /// made smaller than the scale at which columns are drawn (`detailScale`): it starts at its top-left corner and
    /// the rest is a scroll away. A path on show is the exception: it is seen whole, as names alone if it must
    /// (`compact`).
    func fit() {
        fitPending = true
        fitIfPending()
        revision += 1
    }

    /// The canvas tells its size at every layout.
    func canvasSized(_ size: CGSize) {
        if panelMoved, viewSize.width > 0, size.width != viewSize.width { panelMoved = false; fitPending = true }
        viewSize = size
        fitIfPending()
    }

    /// Fits the map if it is waiting for that and the canvas has a size.
    func fitIfPending() {
        guard fitPending, viewSize.width > 40, viewSize.height > 40 else { return }
        let margin: CGFloat = 36
        func bounds() -> CGRect {
            var box = CGRect.null
            for id in visible { if let f = frame(of: id) { box = box.union(f) } }
            return box
        }
        func fitting(_ box: CGRect) -> CGFloat { min((viewSize.width - 2 * margin) / box.width, (viewSize.height - 2 * margin) / box.height, 1) }
        // Measured with the columns on show first.
        if compact { compact = false; rebuild() }
        var box = bounds()
        guard !box.isNull else { return }
        fitPending = false
        var s = fitting(box)
        var least = columnMode == .none ? Self.scaleRange.lowerBound : Self.detailScale
        if s < least, shownPath != nil {
            // Too big for its columns: names alone, laid out for names, just under the scale where columns come back.
            compact = true
            rebuild()
            box = bounds()
            s = min(fitting(box), Self.detailScale * 0.98)
            least = Self.scaleRange.lowerBound
        }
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
                SchemaMapExportMenu(model: model)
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
                SchemaTablePicker(prompt: L("Table"), tables: tables, selection: model.focus, first: model.pathTables, title: model.title) { model.setFocus($0) }
                if labels { label(L("Reach")) }
                SegmentedPicker(selection: $model.hops, options: [(1, "1"), (2, "2"), (3, "3")])
                    .help(L("How many relations away from the focused table the map reaches"))
            }
            if labels { label(L("Columns")) }
            SegmentedPicker(selection: $model.columnMode,
                            options: [(SchemaColumnMode.keys, L("Keys")), (SchemaColumnMode.all, L("All")), (SchemaColumnMode.none, L("None"))])
            BarDivider()
            if labels { label(L("Find Path")) }
            SchemaTablePicker(prompt: L("From"), tables: tables, selection: model.pathFrom, first: [model.current].compactMap { $0 }, reach: model.pathTo.map { model.reach(from: $0) }, title: model.title) { model.setPath(from: $0) }
            Button { model.swapPath() } label: { Image(systemName: "arrow.left.arrow.right") }
                .iconControl(L("Swap the two tables"))
                .disabled(model.pathFrom == nil && model.pathTo == nil)
            SchemaTablePicker(prompt: L("To"), tables: tables, selection: model.pathTo, first: [model.current].compactMap { $0 }, reach: model.pathFrom.map { model.reach(from: $0) }, title: model.title) { model.setPath(to: $0) }
            if model.pathFrom != nil || model.pathTo != nil {
                Button { model.clearPath() } label: { Image(systemName: "xmark.circle") }
                    .iconControl(L("Clear the path"))
            }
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
        if model.compact { s += " · " + L("zoom in to see the columns") }
        if model.truncated { s += " · " + String(format: model.whole ? L("only the first %d") : L("only the first %d in reach"), SchemaMapModel.tableCap) }
        return s
    }
}

/// A button that names a table and opens a list of the database's tables with a search field.
struct SchemaTablePicker: View {
    let prompt: String
    let tables: [TableRef]
    let selection: String?
    /// The tables offered first in the list, in this order: the one the map is on (Find Path), the path's (Focus).
    var first: [String] = []
    /// The tables a path can join to the other end, when that end is picked: the rest are listed apart, dimmed.
    var reach: Set<String>? = nil
    let title: (String) -> String
    let pick: (String) -> Void

    @State private var open = false
    @State private var query = ""
    @FocusState private var searching: Bool

    /// What the list offers: the tables asked for first, in the order asked; then the others by name; under them,
    /// apart, the tables no path joins to the other end.
    struct Offer: Equatable {
        var first: [TableRef] = []
        var others: [TableRef] = []
        var apart: [TableRef] = []
        var isEmpty: Bool { first.isEmpty && others.isEmpty && apart.isEmpty }
        var top: TableRef? { first.first ?? others.first ?? apart.first }
    }

    nonisolated static func offer(_ tables: [TableRef], query: String, first: [String], reach: Set<String>?, limit: Int = 300) -> Offer {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let all = Array((q.isEmpty ? tables : tables.filter { $0.id.lowercased().contains(q) }).prefix(limit))
        var o = Offer()
        for t in all {
            if let reach, !reach.contains(t.id) { o.apart.append(t) }
            else if first.contains(t.id) { o.first.append(t) }
            else { o.others.append(t) }
        }
        o.first.sort { (first.firstIndex(of: $0.id) ?? 0) < (first.firstIndex(of: $1.id) ?? 0) }
        return o
    }

    private var offer: Offer { Self.offer(tables, query: query, first: first, reach: reach) }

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
                    .onSubmit { if let t = offer.top { choose(t.id) } }
                let o = offer
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(o.first, id: \.id) { row($0, dimmed: false) }
                        if !o.first.isEmpty, !o.others.isEmpty { Divider().padding(.vertical, 4) }
                        ForEach(o.others, id: \.id) { row($0, dimmed: false) }
                        if !o.apart.isEmpty {
                            if !o.first.isEmpty || !o.others.isEmpty { Divider().padding(.vertical, 4) }
                            Text(verbatim: L("No path joins these to the other table")).font(.caption).foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.bottom, 2)
                            ForEach(o.apart, id: \.id) { row($0, dimmed: true) }
                        }
                    }
                }
                if o.isEmpty { Text(verbatim: L("No tables")).foregroundStyle(.secondary).padding(.bottom, 6) }
            }
            .padding(8)
            .frame(width: 280, height: 320)
            .onAppear { searching = true }
        }
    }

    private func row(_ t: TableRef, dimmed: Bool) -> some View {
        Button { choose(t.id) } label: {
            Text(verbatim: title(t.id)).font(Theme.tableMono).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(dimmed ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3).padding(.horizontal, 6)
                .background(t.id == selection ? Color.paletteSelection : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
