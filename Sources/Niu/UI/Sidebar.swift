import SwiftUI
import AppKit

/// How the sidebar groups connections: connected ones first (in the store's order), then the others by environment
/// in `EnvTag` order: local, development, testing, staging, production last. Within a section the store's order
/// (group, then name) is kept, so a connection that connects or disconnects moves between its environment and
/// Connected at a predictable place. Every connection has a tag (new ones start as Local), so there is no untagged
/// section. Empty sections are left out.
///
/// That is the order by tag (`ConnectionSort.tag`, the default). The header's filter menu offers two more: by group
/// (a section per group in alphabetical order, the connections without one last, each section by name) and by last
/// connection (one section with every connection, the most recently connected first, those never connected after
/// them in the store's order; a connected one is listed there too, as a plain row, besides its place under
/// Connected). Connected stays on top in the three.
enum SidebarGrouping {
    /// Section keys: "connected", an environment tag's raw value, "group:<name>" ("group:" for no group), "recent".
    static func sections(_ all: [ConnectionConfig], sort: ConnectionSort = .tag, lastUsed: (UUID) -> Double? = { _ in nil },
                         connected: (UUID) -> Bool, shown: (ConnectionConfig) -> Bool)
        -> [(key: String, connections: [ConnectionConfig])] {
        var on: [ConnectionConfig] = [], off: [ConnectionConfig] = []
        for c in all where shown(c) { if connected(c.id) { on.append(c) } else { off.append(c) } }
        var out: [(key: String, connections: [ConnectionConfig])] = []
        if !on.isEmpty { out.append(("connected", on)) }
        switch sort {
        case .tag:
            let byTag = Dictionary(grouping: off, by: \.tag)
            for t in EnvTag.allCases { if let list = byTag[t], !list.isEmpty { out.append((t.rawValue, list)) } }
        case .group:
            let byGroup = Dictionary(grouping: off, by: \.group)
            let names = byGroup.keys.filter { !$0.isEmpty }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            for g in names + (byGroup[""] == nil ? [] : [""]) {
                let list = (byGroup[g] ?? []).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                out.append(("group:" + g, list))
            }
        case .lastUsed:
            // Every connection, the connected ones too (they are also under Connected): connecting one puts it first
            // here at once. Stable: equal times (and the never connected, all "0") keep the store's order.
            let list = all.filter(shown).enumerated().sorted {
                let a = lastUsed($0.element.id) ?? 0, b = lastUsed($1.element.id) ?? 0
                return a == b ? $0.offset < $1.offset : a > b
            }.map(\.element)
            if !list.isEmpty { out.append(("recent", list)) }
        }
        return out
    }
}

/// How the sidebar orders its connections (the header's filter menu; `AppSettings.sidebarConnectionSort`).
enum ConnectionSort: String, CaseIterable, Sendable {
    case tag, group, lastUsed
    init(setting: String) { self = ConnectionSort(rawValue: setting) ?? .tag }
}

/// Which connections the sidebar lists (the header's filter menu): of some kinds, of some groups ("" is "no group"),
/// with some environment tags.
/// Empty sets filter nothing. Kept for the session only, so a filter never hides connections at the next launch.
struct ConnectionFilter: Equatable, Sendable {
    var kinds: Set<DBKind> = []
    var groups: Set<String> = []
    var tags: Set<EnvTag> = []

    var isEmpty: Bool { kinds.isEmpty && groups.isEmpty && tags.isEmpty }

    /// Without the kinds and groups no connection has any more (the last one of a kind deleted, a group renamed):
    /// a filter on something that is gone would hide everything with nothing in the menu to untick.
    func effective(in all: [ConnectionConfig]) -> ConnectionFilter {
        ConnectionFilter(kinds: kinds.intersection(all.map(\.kind)), groups: groups.intersection(all.map(\.group)),
                         tags: tags.intersection(all.map(\.tag)))
    }

    func shows(_ c: ConnectionConfig) -> Bool {
        (kinds.isEmpty || kinds.contains(c.kind)) && (groups.isEmpty || groups.contains(c.group))
            && (tags.isEmpty || tags.contains(c.tag))
    }
}

/// One section of the sidebar: the connected connections, or the others of one environment, already filtered by the
/// search.
private struct GroupSection: Identifiable {
    /// "connected", or an environment tag's raw value.
    let key: String
    /// The section's connections in order, by id, and each one's configuration. The list's ForEach goes over the ids:
    /// over the configurations it copied each one (a large value) to read its id, for every row, at every update.
    let ids: [UUID]
    let connections: [UUID: ConnectionConfig]
    var id: String { "env:" + key }

    init(key: String, connections list: [ConnectionConfig]) {
        self.key = key
        ids = list.map(\.id)
        connections = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    var title: String {
        if key == "connected" { return L("Connected (group)") }
        if key == "recent" { return L("Last connection") }
        if key.hasPrefix("group:") { let g = String(key.dropFirst(6)); return g.isEmpty ? L("No group") : g }
        return L(EnvTag(rawValue: key)?.title ?? key)
    }
}

/// Group → connection → items.
struct SidebarView: View {
    @Environment(MainModel.self) var main
    @Environment(ConnectionStore.self) var store
    /// The selection is the model's (`main.sidebarSelection`), drawn by the rows themselves (`sidebarRow`): the List
    /// has no selection of its own. Where each shown row is, for the arrow keys.
    @State private var rows = SidebarRowRegistry()
    @FocusState private var focused: Bool
    /// The density the list is drawn at: follows the setting a moment after it changes (`densityChanged`), so the
    /// row at the top can be read from the list as it was and put back at the top of the list as it is now.
    @State private var shownDensity: SidebarDensity?

    private var query: String { main.search.trimmingCharacters(in: .whitespaces).lowercased() }

    private var sections: [GroupSection] {
        let q = query
        // Under Connected only once connected: a connecting one stays in its environment (with a spinner), and one whose
        // session failed stays there with its red dot and failed screen, so a failed attempt moves nothing in the list.
        let filter = main.connectionFilter.effective(in: store.connections)
        let used = store.settings.connectionLastUsed
        return SidebarGrouping.sections(store.connections, sort: ConnectionSort(setting: store.settings.sidebarConnectionSort),
                                        lastUsed: { used[$0.uuidString] }, connected: { main.isConnected($0) },
                                        shown: { filter.shows($0) && (q.isEmpty || (main.searchIncludes($0.id) && matches($0, q))) })
            .map { GroupSection(key: $0.key, connections: $0.connections) }
    }

    /// A connection is shown when its own text matches or, if it is open, one of its items does.
    private func matches(_ c: ConnectionConfig, _ q: String) -> Bool {
        if "\(c.name) \(c.kind.title) \(c.subtitle) \(c.group) \(c.tag.rawValue)".lowercased().contains(q) { return true }
        guard let ws = main.workspaces[c.id] else { return false }
        return ws.openSpaces.contains { s in
            s.items.contains { $0.name.lowercased().contains(q) } || s.queues.contains { $0.name.lowercased().contains(q) }
                || s.routines.contains { $0.name.lowercased().contains(q) } || s.name.lowercased().contains(q)
        }
    }

    var body: some View {
        let _ = MainStallWatch.count("sidebar: list body")
        let sections = self.sections
        // Read here, in the body, so this view depends on them for certain: the bindings and row closures below run
        // later, inside the List.
        let collapsed = main.collapsed, workspaces = main.workspaces
        let selection = main.sidebarSelection
        let setting = SidebarDensity(setting: store.settings.sidebarDensity)
        let density = shownDensity ?? setting
        // The connect started on the sidebar, and how far it got (connecting, connected, failed).
        let reveal: String? = main.revealConnection.map { id in
            let phase: String
            switch main.workspaces[id]?.state {
            case .ready?: phase = "ready"
            case .connecting?: phase = "connecting"
            case .failed?: phase = "failed"
            case nil: phase = "waiting"
            }
            return phase + ":" + id.uuidString
        }
        ScrollViewReader { proxy in
        List {
            if store.connections.isEmpty {
                Text("No connections yet").foregroundStyle(.secondary).sidebarDensityRow()
            } else if sections.isEmpty {
                Text("No matching connections").foregroundStyle(.secondary).sidebarDensityRow()
            }
            ForEach(sections) { s in
                let open = !query.isEmpty || !collapsed.contains(s.id)
                // The header is a row of the list at level 0 (Compact: its chevron, then the dot; the others: the dot,
                // the chevron at the trailing end), the connections rows at level 1 under it; a click anywhere on the
                // header folds the section. No system section or disclosure group: see `SidebarDensity.indentStep`.
                SectionHeaderRow(section: s, open: open, density: density) { main.toggle(s.id) }
                if open {
                    ForEach(s.ids, id: \.self) { id in
                        if let c = s.connections[id] {
                            if s.key == "recent", let ws = workspaces[id], ws.state == .ready {
                                // Its tree is under Connected: here it is a plain row that keeps its place by time.
                                ConnectionRow(config: c, workspace: ws, current: main.selectedConnection == id)
                                    .sidebarAliasRow(SidebarSelection.connection(id))
                            } else {
                                ConnectionBranch(config: c, workspace: workspaces[id], query: query)
                            }
                        }
                    }
                    .environment(\.sidebarPath, [s.id])
                }
            }
        }
        // A new list at each density: a list told a new row size redraws only some of its rows at it (still so with
        // the app's own outline: without it, one row of 55 stayed 32 pt after Comfortable → Cosy).
        .id(density)
        .sidebarDensity(density)
        // The selected row is a neutral grey with the row's own colours, focused or not (see SidebarRow).
        .environment(\.sidebarGroupsObjects, store.settings.sidebarGroupObjects)
        .environment(\.sidebarSelected, selection)
        .environment(\.sidebarRows, rows)
        .environment(\.sidebarFocus, { focused = true })
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.downArrow) { move(1, proxy) }
        .onKeyPress(.upArrow) { move(-1, proxy) }
        .onKeyPress(.leftArrow) { fold(open: false, proxy) }
        .onKeyPress(.rightArrow) { fold(open: true, proxy) }
        .onKeyPress(.return) {
            guard let s = main.sidebarSelection else { return .ignored }
            main.primaryAction(s)
            return .handled
        }
        .safeAreaBar(edge: .top, spacing: 0) { SidebarHeader(searching: !query.isEmpty) }
        .background(SidebarScrollProbe(main: main, rows: rows))
        .background(SidebarHealthProbe(main: main))
        .safeAreaBar(edge: .bottom, spacing: 0) { SidebarFooter() }
        .onChange(of: reveal) { _, r in self.reveal(r, proxy) }
        .onChange(of: setting) { _, new in densityChanged(new, proxy) }
        .onChange(of: main.revealRow) { _, row in
            guard let row else { return }
            main.revealRow = nil
            if rows.isVisible(row) != true { proxy.scrollTo(row, anchor: .center) }
        }
        .onAppear {
            main.sidebarRowVisible = { [rows] in rows.isVisible($0) }
            main.sidebarRowsInOrder = { [rows] in rows.ordered }
            main.sidebarTakeFocus = { focused = true }
            main.sidebarRowY = { [rows] in rows.windowY($0) }
        }
        }
    }
}

extension SidebarView {
    /// A connect started on the sidebar: nothing while it connects (its row stays where it is) or when it fails; once
    /// connected (the row is in Connected, its children open under it) the row is scrolled into view, top first so the
    /// children show below it, when it is not in view already: one scroll, not animated, right after the list has
    /// laid the row out in its new place. It stays the selected row unless another row was
    /// chosen in the meantime. Nothing keeps the row under the pointer: it moves only once connected, which can be
    /// seconds after the double-click.
    fileprivate func reveal(_ r: String?, _ proxy: ScrollViewProxy) {
        guard let r, let colon = r.firstIndex(of: ":"), let id = UUID(uuidString: String(r[r.index(after: colon)...])) else { return }
        let phase = r[..<colon]
        if phase == "failed" { main.revealConnection = nil; return }
        guard phase == "ready", main.revealConnection == id else { return }
        // Once the list has laid the row out in its new place (the next turn of the run loop).
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard main.revealConnection == id else { return }
                main.revealConnection = nil
                let row = SidebarSelection.connection(id)
                if main.sidebarSelection == nil || main.sidebarSelection == row { main.sidebarSelection = row }
                guard rows.isVisible(row) != true else { return }
                main.revealScrolls += 1
                proxy.scrollTo(row, anchor: .top)
            }
        }
    }

    /// A new density (Settings, the View menu): the topmost row in full view now is the topmost one again once the
    /// list is drawn at the new density. What is open and what is selected live in the model and are kept as they are.
    fileprivate func densityChanged(_ new: SidebarDensity, _ proxy: ScrollViewProxy) {
        let order = rows.ordered
        let top = order.first { rows.isVisible($0) == true }
        shownDensity = new
        // At the top already (the first row in view): the new list starts there.
        guard let top, top != order.first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated { proxy.scrollTo(top, anchor: .top) }
        }
    }

    /// Left and right arrows, as in an outline: right opens the selected row (or, open, goes to its first row), left
    /// closes it (or, closed or with nothing under it, goes to the row it is in).
    fileprivate func fold(open: Bool, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard let current = main.sidebarSelection, let here = rows.outline(current) else { return .ignored }
        if let d = here.disclosure, d.open != open {
            d.toggle()
            return .handled
        }
        if open { return here.disclosure == nil ? .handled : move(1, proxy) }
        let order = rows.ordered
        guard let i = order.firstIndex(of: current) else { return .handled }
        if let parent = order[..<i].last(where: { (rows.outline($0)?.level ?? .max) < here.level }) {
            main.sidebarSelection = parent
            main.select(parent)
            proxy.scrollTo(parent)
        }
        return .handled
    }

    /// Up and down arrows: the shown row above or below the selected one, in screen order, scrolled into view.
    fileprivate func move(_ by: Int, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        let order = rows.ordered
        guard !order.isEmpty else { return .ignored }
        let next: SidebarSelection
        if let current = main.sidebarSelection, let i = order.firstIndex(of: current) {
            let j = i + by
            guard order.indices.contains(j) else { return .handled }
            next = order[j]
        } else {
            next = by > 0 ? order[0] : order[order.count - 1]
        }
        main.sidebarSelection = next
        main.select(next)
        proxy.scrollTo(next)
        return .handled
    }
}

/// A section's header row: its dot (green for Connected, the environment's colour), its name and how many connections
/// it holds; a click anywhere on it folds or unfolds the section. Compact draws its chevron first; Comfortable and
/// Cosy at the trailing end, while the pointer is over the row or the section is closed (as the system's sidebar
/// headers did).
private struct SectionHeaderRow: View {
    let section: GroupSection
    let open: Bool
    let density: SidebarDensity
    let toggle: @MainActor () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: density.iconGap) {
            if section.key == "connected" {
                Circle().fill(Color.green).frame(width: density.headerDot, height: density.headerDot)
            } else if let t = EnvTag(rawValue: section.key) {
                Circle().fill(Theme.color(t)).frame(width: density.headerDot, height: density.headerDot)
            }
            Text(verbatim: section.title)
            Text(verbatim: "\(section.ids.count)").foregroundStyle(.sidebarTertiary).monospacedDigit()
            if !density.headerChevronLeading {
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: density.chevronSize, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .opacity(hovering || !open ? 1 : 0)
                    .accessibilityHidden(true)
            }
        }
        .font(.system(size: density.headerFont, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: density.minHeaderHeight, alignment: .leading)
        .padding(.leading, density.plain ? 0 : 1)
        .sidebarIndent(level: 0, chevron: density.headerChevronLeading)
        .environment(\.sidebarDisclosure, SidebarDisclosureState(open: open, toggle: toggle))
        .contentShape(Rectangle())
        .onTapGesture { toggle() }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
        .accessibilityAction { toggle() }
        .sidebarDensityRow()
    }
}

extension View {
    /// A row that is not selectable (a spinner, an error, a folder label) drawn at the level its path gives.
    fileprivate func sidebarLeveled() -> some View { modifier(PathIndent()) }
}

private struct PathIndent: ViewModifier {
    @Environment(\.sidebarPath) private var path
    @Environment(\.sidebarDisclosure) private var disclosure
    func body(content: Content) -> some View {
        let _ = MainStallWatch.count("sidebar: leveled modifier")
        let row = content.sidebarIndent(level: path.count).frame(maxWidth: .infinity, alignment: .leading)
        // A folder's label (the Databases not open): a double click opens or closes it, like its chevron. One tap
        // gesture that reads the click count, as the rows do, so nothing waits for the double-click interval.
        if let disclosure {
            row.contentShape(Rectangle())
                .gesture(TapGesture().onEnded { if NSApp.currentEvent?.clickCount == 2 { disclosure.toggle() } })
                .sidebarDensityRow()
        } else {
            row.sidebarDensityRow()
        }
    }
}

/// What the sidebar shows for a database's objects (checks read it the way the sidebar does).
enum SidebarSpaceStatus: Equatable, CustomStringConvertible {
    /// The window or the database is connecting: a spinner and "Connecting…".
    case connecting
    /// Connected, but the database has no section yet (nothing is shown under the connection for it).
    case hidden
    case loading
    /// Read, and it has none: "No collections" / "No tables".
    case empty
    case failed(String)
    case items(Int)

    var isFailure: Bool { if case .failed = self { return true }; return false }
    var description: String {
        switch self {
        case .connecting: return "status connecting"
        case .hidden: return "status hidden"
        case .loading: return "status loading"
        case .empty: return "status empty"
        case .failed(let m): return "status failed(\(m))"
        case .items(let n): return "status items(\(n))"
        }
    }

    @MainActor static func of(_ s: DatabaseSpace, in ws: WorkspaceModel) -> SidebarSpaceStatus {
        switch ws.state {
        case .connecting: return .connecting
        case .failed(let m): return .failed(m)
        case .ready: break
        }
        // Connected, the first database not open or not listed yet: "Loading…" under the connection.
        if ws.opening && (ws.openSpaces.isEmpty || (s.isPrimary && !s.itemsLoaded && s.itemsError == nil)) { return .loading }
        if ws.hasSeveralDatabases && !s.isOpen { return .hidden }
        switch s.state {
        case .connecting: return .connecting
        case .failed(let m): return .failed(m)
        case .ready: break
        }
        if let e = s.itemsError { return .failed(e) }
        if !s.items.isEmpty { return .items(s.items.count) }
        // Not read yet counts as loading: the section starts a listing when it shows (`SpaceItems`).
        return s.loadingItems || !s.itemsLoaded ? .loading : .empty
    }
}

/// A connection row, and under it (while connected) what the connection holds.
private struct ConnectionBranch: View {
    @Environment(MainModel.self) var main
    @Environment(\.sidebarPath) private var path
    @Environment(\.sidebarGroupsObjects) private var grouped
    let config: ConnectionConfig
    let workspace: WorkspaceModel?
    let query: String

    var body: some View {
        let _ = MainStallWatch.count("sidebar: connection body")
        if let ws = workspace {
            let key = "c:" + config.id.uuidString
            let open = !query.isEmpty || main.isOpen(key)   // read in the body: see SidebarView
            SidebarDisclosure(open: open, toggle: { main.toggle(key) }) {
                WorkspaceItems(model: ws, connectionID: config.id, query: query)
                    .environment(\.sidebarPath, path + [key])
            } label: {
                ConnectionRow(config: config, workspace: ws, current: main.selectedConnection == config.id,
                              count: grouped || ws.hasSeveralDatabases || ws.state != .ready || !ws.space.itemsLoaded
                                  ? nil : SpaceItems.objectCount(ws.space))
                    .sidebarRow(SidebarSelection.connection(config.id))
            }
        } else {
            ConnectionRow(config: config, workspace: nil, current: main.selectedConnection == config.id)
                .sidebarRow(SidebarSelection.connection(config.id))
        }
    }
}

struct ConnectionRow: View {
    @Environment(\.sidebarDensity) private var density
    let config: ConnectionConfig
    let workspace: WorkspaceModel?
    /// The connection on screen: its name in semibold with a tinted dot after it (the mark of the vertical column's
    /// header too), whatever row is selected and also among search results.
    var current = false
    /// Objects not grouped by type: how many the connection's database holds.
    var count: Int? = nil

    var body: some View {
        let _ = MainStallWatch.count("sidebar: connection row body")
        // The group after the name only when the whole name and a readable start of the group fit: squeezed
        // further, the caption came out as a sliver of one letter.
        if config.group.isEmpty {
            row(group: nil)
        } else {
            ViewThatFits(in: .horizontal) {
                row(group: config.group)
                row(group: nil)
            }
        }
    }

    /// Below this, the group caption is left out rather than cut to a letter.
    private static let groupCaptionMinimum: CGFloat = 48

    /// The badge is the row's icon: in the icon slot, like every other row's (`SidebarLabelStyle`).
    private func row(group: String?) -> some View {
        Label { details(group: group) } icon: { KindBadge(kind: config.kind, size: density.iconWidth) }
            .accessibilityValue(current ? Text("Current connection") : Text(verbatim: ""))
            .help(config.kind.title + " · " + config.subtitle + (current ? " · " + L("Current connection") : ""))
    }

    private func details(group: String?) -> some View {
        HStack(spacing: 7) {
            Text(verbatim: config.name.isEmpty ? config.kind.title : config.name).lineLimit(1).truncationMode(.tail)
                .fontWeight(current ? .semibold : nil)
            if current {
                Image(systemName: "smallcircle.filled.circle.fill").font(.system(size: 9)).foregroundStyle(Color(nsColor: Palette.sidebarGlyph))
                    .accessibilityHidden(true)
            }
            if let group {
                // Its ideal width is the minimum: the row with it fits whenever that much is left after the name.
                Text(verbatim: group).font(.caption).foregroundStyle(.sidebarTertiary).lineLimit(1).truncationMode(.tail)
                    .frame(minWidth: Self.groupCaptionMinimum, idealWidth: Self.groupCaptionMinimum, alignment: .leading)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 4)
            if let count { Text(verbatim: "\(count)").font(.caption).foregroundStyle(.sidebarTertiary).monospacedDigit() }
            if let ws = workspace { StatusDot(model: ws) }
            TagPill(tag: config.tag, font: density.tagFont, vertical: density.tagPadding)
        }
    }
}

/// Green while connected, orange while connecting, red when the connection failed; a spinner while busy.
///
/// Every query of the connection turns `busy` on and off, often in a few milliseconds and many times a second (a
/// Roles tab reads four or five things per role). Swapping the dot for a system spinner each time made the sidebar's
/// list measure and lay out every row again, which froze the window for a second or more on a long sidebar. So the
/// dot keeps one fixed size, and the spinner (drawn in SwiftUI, no AppKit view) shows only once a query has run for
/// `spinnerDelay`: a quick one changes nothing on screen.
private struct StatusDot: View {
    let model: WorkspaceModel
    @State private var spinning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let spinnerDelay: Duration = .milliseconds(400)

    var body: some View {
        let busy = model.session.busy > 0
        ZStack {
            if model.state == .connecting {
                // Connecting: a spinner on the row itself (it stays in its section until connected).
                ProgressView().controlSize(.mini).accessibilityLabel(L("Connecting…"))
            } else if spinning {
                BusyArc(still: reduceMotion).accessibilityLabel(L("Busy"))
            } else {
                Circle().fill(color).frame(width: 7, height: 7)
                    .accessibilityLabel(model.state == .ready ? L("Connected") : L("Not connected"))
            }
        }
        .frame(width: 10, height: 10)
        .task(id: busy) {
            guard busy else { spinning = false; return }
            try? await Task.sleep(for: Self.spinnerDelay)
            if !Task.isCancelled { spinning = true }
        }
    }

    private var color: Color {
        switch model.state {
        case .ready: return .green
        case .connecting: return .orange
        case .failed: return .red
        }
    }
}

/// A small turning arc: the sidebar's busy mark, in SwiftUI so it never adds an AppKit view to a row.
private struct BusyArc: View {
    let still: Bool

    var body: some View {
        if still {
            arc(0)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { t in
                arc(t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360)
            }
        }
    }

    private func arc(_ degrees: Double) -> some View {
        Circle().trim(from: 0, to: 0.7)
            .stroke(Color.secondary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .frame(width: 8, height: 8)
            .rotationEffect(.degrees(degrees))
    }
}

/// What one connected connection holds: first Saved Queries and the server's rows (Roles or Users, Replication Slots);
/// then, with several databases, the databases not open in a closed "Databases" folder (one click opens one beside the
/// others) and a section per open database (its tables, views, functions, schema objects, collections, keys, queues).
/// With one database, its items directly, as before.
private struct WorkspaceItems: View {
    @Environment(MainModel.self) var main
    @Environment(\.sidebarDensity) private var density
    @Environment(\.sidebarPath) private var path
    let model: WorkspaceModel
    let connectionID: UUID
    let query: String

    var body: some View {
        let _ = MainStallWatch.count("sidebar: workspace body")
        switch model.state {
        case .connecting:
            Label { Text("Connecting…").foregroundStyle(.secondary) } icon: { ProgressView().controlSize(.mini) }.sidebarLeveled()
        case .failed:
            Label { Text("Could not connect").foregroundStyle(.secondary) } icon: {
                SidebarSymbolIcon(.warning).foregroundStyle(.orange)
            }
            .sidebarLeveled()
        case .ready where model.opening && model.openSpaces.isEmpty:
            Label { Text("Loading…").foregroundStyle(.secondary) } icon: { ProgressView().controlSize(.mini) }.sidebarLeveled()
        case .ready:
            // What the connection offers besides its objects comes first, so it is seen before the long lists.
            savedQueriesRow
            serverRows
            if model.hasSeveralDatabases {
                closedDatabases
                ForEach(model.openSpaces) { s in SpaceSection(model: model, space: s, connectionID: connectionID, query: query) }
            } else {
                SpaceItems(model: model, space: model.space, connectionID: connectionID, query: query)
            }
        }
    }

    /// The databases (datasets) that aren't open, in a folder that starts closed.
    @ViewBuilder private var closedDatabases: some View {
        let open = Set(model.openSpaces.map(\.name))
        let rest = model.databases.filter { !open.contains($0) && (query.isEmpty || $0.lowercased().contains(query)) }
        if !rest.isEmpty {
            let key = "fo:\(connectionID.uuidString):databases"
            let isOpen = !query.isEmpty || main.isOpen(key)
            SidebarDisclosure(open: isOpen, toggle: { main.toggle(key) }) {
                ForEach(rest, id: \.self) { db in
                    Label { Text(verbatim: databaseLabel(db)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail) } icon: {
                        SidebarSymbolIcon(.database).foregroundStyle(density.secondaryIcon)
                    }
                    .help(String(format: L("Open %@ beside the databases already open"), db))
                    .sidebarRow(SidebarSelection.item(connectionID, "opendb:" + db))
                }
                .environment(\.sidebarPath, path + [key])
            } label: {
                HStack {
                    Label { Text(verbatim: model.kind == .bigquery ? L("Datasets") : L("Databases")) } icon: {
                        SidebarSymbolIcon(.databases).foregroundStyle(density.secondaryIcon)
                    }
                    Spacer()
                    Text(verbatim: "\(rest.count)").font(.caption).foregroundStyle(.sidebarTertiary)
                }
                .sidebarLeveled()
            }
        }
    }

    private func databaseLabel(_ db: String) -> String {
        if model.kind == .redis, let idx = Int(db.dropFirst(2)), let info = model.redisDBs.first(where: { $0.index == idx }) {
            return String(format: L("%@ (%d keys)"), db, info.keys)
        }
        return db
    }

    /// Saved Queries, first under the connection: they belong to it, whatever database is open.
    @ViewBuilder private var savedQueriesRow: some View {
        let savedTitle = L("Saved Queries")
        if case .sql = model.session.backend, query.isEmpty || savedTitle.lowercased().contains(query) {
            Label { Text(verbatim: savedTitle) } icon: { Image.object(.savedQueries) }
                .help("The saved queries and the query history, beside a query tab (⌥⌘Y, ⌘Y)")
                .sidebarRow(SidebarSelection.item(connectionID, "action:saved"))
        }
    }

    /// Roles or Users and Replication Slots: the server's, whatever database is open.
    @ViewBuilder private var serverRows: some View {
        if case .sql = model.session.backend {
            let rolesTitle = model.kind == .postgres ? L("Roles") : L("Users")
            let slotsTitle = L("Replication Slots")
            if model.features.roles && (query.isEmpty || rolesTitle.lowercased().contains(query)) {
                Label { Text(verbatim: rolesTitle) } icon: { SidebarSymbolIcon(.people).foregroundStyle(Color.paletteIcon) }
                    .sidebarRow(SidebarSelection.item(connectionID, "server:roles"))
            }
            if model.features.replicationSlots && (query.isEmpty || slotsTitle.lowercased().contains(query)) {
                Label { Text(verbatim: slotsTitle) } icon: {
                    SidebarSymbolIcon(.slots).foregroundStyle(Color.paletteIcon)
                }
                .sidebarRow(SidebarSelection.item(connectionID, "server:slots"))
            }
        }
    }
}

/// One open database: a header row (its name, the schema when there are several, a spinner while it connects) that
/// opens and closes, and its items. Choosing the header makes it the database new query tabs use.
private struct SpaceSection: View {
    @Environment(MainModel.self) var main
    @Environment(\.sidebarPath) private var path
    @Environment(\.sidebarGroupsObjects) private var grouped
    let model: WorkspaceModel
    let space: DatabaseSpace
    let connectionID: UUID
    let query: String

    var body: some View {
        let _ = MainStallWatch.count("sidebar: database body")
        let key = "s:" + space.id.uuidString
        let open = !query.isEmpty || main.isOpen(key)
        let focused = model.openSpaces.count > 1 && model.space === space
        SidebarDisclosure(open: open, toggle: {
            let opening = !main.isOpen(key)
            main.toggle(key)
            if opening { space.loadItemsIfNeeded() }   // opened while empty or failed: read again
        }) {
            SpaceItems(model: model, space: space, connectionID: connectionID, query: query)
                .environment(\.sidebarPath, path + [key])
        } label: {
            HStack(spacing: 6) {
                Label { Text(verbatim: space.name).fontWeight(focused ? .semibold : .regular).lineLimit(1).truncationMode(.tail) } icon: {
                    SidebarSymbolIcon(focused ? .openDatabase : .database).foregroundStyle(Color.paletteIcon)
                }
                if let s = space.currentSchema, space.schemas.count > 1, space.kind != .bigquery {
                    Text(verbatim: "· " + s).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if !grouped && space.state == .ready && space.itemsLoaded {
                    Text(verbatim: "\(SpaceItems.objectCount(space))").font(.caption).foregroundStyle(.sidebarTertiary).monospacedDigit()
                }
                switch space.state {
                case .connecting: ProgressView().controlSize(.mini)
                case .failed(let why): Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(why)
                case .ready: EmptyView()
                }
            }
            .help(space.kind == .bigquery ? String(format: L("Dataset %@"), space.name) : String(format: L("Database %@"), space.name))
            .sidebarRow(SidebarSelection.item(connectionID, space.key("space")))
        }
    }
}

/// The items of one open database.
private struct SpaceItems: View {
    @Environment(MainModel.self) var main
    @Environment(\.sidebarDensity) private var density
    @Environment(\.sidebarPath) private var path
    @Environment(\.sidebarGroupsObjects) private var grouped
    let model: WorkspaceModel
    let space: DatabaseSpace
    let connectionID: UUID
    let query: String

    private func filtered(_ list: [TableRef]) -> [TableRef] {
        query.isEmpty ? list : list.filter { $0.name.lowercased().contains(query) }
    }

    private func tag(_ local: String) -> SidebarSelection { .item(connectionID, space.key(local)) }

    /// Above (or instead of) the objects: why the last listing failed, with Retry; a spinner while they are read (a
    /// section shown before its first listing starts one); "No tables" / "No collections" once read and empty.
    @ViewBuilder private func listState(empty: String) -> some View {
        switch SidebarSpaceStatus.of(space, in: model) {
        case .failed(let why):
            HStack(spacing: 6) {
                Label { Text(verbatim: why).foregroundStyle(.secondary).lineLimit(3) } icon: {
                    SidebarSymbolIcon(.warning).foregroundStyle(.orange)
                }
                Spacer(minLength: 4)
                Button("Retry") { Task { await space.loadItems() } }.controlSize(.small)
            }
            .help(why)
            .sidebarLeveled()
        case .loading, .connecting, .hidden:
            Label { Text("Loading…").foregroundStyle(.secondary) } icon: { ProgressView().controlSize(.mini) }
                .onAppear { if !model.opening { space.loadItemsIfNeeded() } }
                .sidebarLeveled()
        case .empty:
            Text(verbatim: empty).foregroundStyle(.sidebarTertiary).sidebarLeveled()
        case .items:
            EmptyView()
        }
    }

    var body: some View {
        let _ = MainStallWatch.count("sidebar: objects body")
        switch space.state {
        case .connecting:
            Label { Text("Connecting…").foregroundStyle(.secondary) } icon: { ProgressView().controlSize(.mini) }.sidebarLeveled()
        case .failed(let why):
            Label { Text(verbatim: why).foregroundStyle(.secondary).lineLimit(3) } icon: {
                SidebarSymbolIcon(.warning).foregroundStyle(.orange)
            }
            .sidebarLeveled()
        case .ready:
            changesRow
            switch space.session.backend {
            case .sql: sql
            case .mongo: mongo
            case .redis: redis
            case .api: api
            }
        }
    }

    /// Change History, first in the database: the changes saved to it.
    @ViewBuilder private var changesRow: some View {
        let title = L("Change History")
        if space.session.sql != nil || space.session.mongo != nil || space.session.api != nil, query.isEmpty || title.lowercased().contains(query) {
            Label { Text(verbatim: title) } icon: { SidebarSymbolIcon(.history).foregroundStyle(Color.paletteIcon) }
                .help("The rows and documents changed from the grids of this database, as they were and as they became, to restore them")
                .sidebarRow(tag(WorkspaceModel.changesKey))
        }
    }

    /// The Schema Map's row: for the SQL engines whose foreign keys are read and the APIs whose metadata relates
    /// their tables.
    @ViewBuilder private var mapRow: some View {
        let title = L("Schema Map")
        if SchemaMapSource.available(space.kind, sql: space.session.sql != nil, api: space.session.api != nil),
           query.isEmpty || title.lowercased().contains(query) {
            Label { Text(verbatim: title) } icon: { SidebarSymbolIcon(.slots).foregroundStyle(Color.paletteIcon) }
                .help(L("The tables of this database and the relations between them, and the path from one table to another"))
                .sidebarRow(tag(WorkspaceModel.schemaMapKey))
        }
    }

    @ViewBuilder private var sql: some View {
        let tables = filtered(space.items.filter { $0.kind == .table })
        let views = filtered(space.items.filter { $0.kind == .view })
        let system = filtered(space.items.filter { $0.kind == .system })
        let routines = query.isEmpty ? space.routines : space.routines.filter { $0.name.lowercased().contains(query) }
        let seqTitle = L("Sequences"), enumTitle = L("Enum Types")
        let showSeq = model.features.schemaObjects && (query.isEmpty || seqTitle.lowercased().contains(query))
        let showEnums = model.features.schemaObjects && (query.isEmpty || enumTitle.lowercased().contains(query))
        if space.schemas.count > 1 && space.kind != .bigquery { SchemaSwitcherRow(space: space).sidebarLeveled() }
        // The schema's other objects before its tables, so they are seen before the long lists.
        if showSeq {
            Label { Text(verbatim: seqTitle) } icon: { Image.object(.sequences) }
                .sidebarRow(tag("schema:sequences"))
        }
        if showEnums {
            Label { Text(verbatim: enumTitle) } icon: { Image.object(.enumTypes) }
                .sidebarRow(tag("schema:enums"))
        }
        mapRow
        if space.itemsError != nil || (space.items.isEmpty && space.routines.isEmpty) {
            listState(empty: L("No tables"))
        }
        if space.items.isEmpty && space.routines.isEmpty {
            EmptyView()
        } else if !grouped {
            // Group objects by type off: one alphabetical list of every object, each with its kind's icon.
            // Sorted once per listing (DatabaseSpace.sortedObjects), not on every redraw; filtering keeps the order.
            let all = space.sortedObjects.filter { o in
                switch o {
                case .table(let t): return t.kind != .collection && (query.isEmpty || t.name.lowercased().contains(query))
                case .routine(let r): return query.isEmpty || r.name.lowercased().contains(query)
                }
            }
            ForEach(all) { o in
                switch o {
                case .table(let t): tableRow(t)
                case .routine(let r): routineRow(r)
                }
            }
        } else if views.isEmpty && system.isEmpty && routines.isEmpty && !showSeq && !showEnums && !model.features.roles {
            // Flat (only tables, or only tables match the search): the rows still know the folder they are in when the
            // tree without a search has one, so a result opened during a search is revealed in it.
            let folderless = !space.items.contains { $0.kind != .table } && space.routines.isEmpty && !model.features.schemaObjects
            ForEach(tables) { tableRow($0) }
                .environment(\.sidebarPath, folderless ? path : path + [folderKey("tables")])
                .environment(\.sidebarLevelOffset, folderless ? 0 : -1)
        } else {
            folder("tables", L("Tables"), tables.count) { ForEach(tables) { tableRow($0) } }
            if !views.isEmpty { folder("views", L("Views"), views.count) { ForEach(views) { tableRow($0) } } }
            if !routines.isEmpty || (space.showExtensionRoutines && query.isEmpty) {
                folder("routines", L("Functions"), routines.count, tag: "folder:routines") { ForEach(routines) { routineRow($0) } }
            }
            if !system.isEmpty { folder("system", L("System"), system.count) { ForEach(system) { tableRow($0) } } }
        }
    }

    /// Table and collection names shorten in the middle, unlike the other rows: names in one schema often differ only
    /// at the end (partitions, dated tables), which a cut at the tail would hide.
    private func tableRow(_ t: TableRef) -> some View {
        Label { Text(verbatim: t.name).lineLimit(1).truncationMode(.middle) } icon: { Image.object(.of(t)) }
            .help(t.materialized ? String(format: L("Materialized view %@"), t.name) : "")
            .sidebarRow(tag("table:\(t.id)"))
    }

    /// Name, then the argument types in grey: overloads differ only there.
    private func routineRow(_ r: RoutineRef) -> some View {
        Label {
            HStack(spacing: 0) {
                Text(verbatim: r.name).lineLimit(1)
                Text(verbatim: "(\(r.arguments))").foregroundStyle(.sidebarTertiary).lineLimit(1).truncationMode(.tail)
            }
        } icon: {
            Image.object(.of(r))
        }
        .help(r.kind.title + " " + r.signature + (r.result.isEmpty ? "" : " → " + r.result))
        .sidebarRow(tag("routine:\(r.id)"))
    }

    /// An API (Business Central, OData, GraphQL): the company picker (its schemas), the Console (GraphQL), then the
    /// API's lists as tables: in a Tables folder with their count when objects are grouped by type, as a database's
    /// tables are, else one list (the count then beside the connection or database).
    @ViewBuilder private var api: some View {
        let tables = filtered(space.items)
        if !space.schemas.isEmpty { SchemaSwitcherRow(space: space).sidebarLeveled() }
        if space.session.config.kind == .graphql {
            Label { Text("Console") } icon: { SidebarSymbolIcon(.code).foregroundStyle(Color.paletteIcon) }
                .sidebarRow(tag("action:graphql"))
        }
        mapRow
        if space.itemsError != nil || space.items.isEmpty { listState(empty: L("No tables")) }
        if space.kind == .openapi && grouped {
            // An OpenAPI document's operations by their first tag, as Vola's folders; untagged ones at the top.
            let groups = Dictionary(grouping: tables) { $0.schema ?? "" }
            ForEach(groups.keys.sorted(), id: \.self) { tag in
                let members = groups[tag] ?? []
                if tag.isEmpty {
                    ForEach(members) { tableRow($0) }
                } else {
                    folder("openapi." + tag, tag, members.count) { ForEach(members) { tableRow($0) } }
                }
            }
        } else if grouped && !space.items.isEmpty {
            folder("tables", L("Tables"), tables.count) { ForEach(tables) { t in tableRow(t) } }
        } else {
            ForEach(tables) { t in tableRow(t) }
        }
    }

    @ViewBuilder private var mongo: some View {
        let colls = filtered(space.items.filter { $0.kind != .system })
        let system = filtered(space.items.filter { $0.kind == .system })
        Label { Text("Shell") } icon: { SidebarSymbolIcon(.code).foregroundStyle(Color.paletteIcon) }
            .sidebarRow(tag("action:shell"))
        if space.itemsError != nil || space.items.isEmpty { listState(empty: L("No collections")) }
        if grouped {
            ForEach(colls) { collectionRow($0) }
            if !system.isEmpty { folder("system", L("System"), system.count) { ForEach(system) { collectionRow($0) } } }
        } else {
            ForEach(space.sortedObjects.compactMap { o -> TableRef? in
                if case .table(let t) = o, query.isEmpty || t.name.lowercased().contains(query) { return t } else { return nil }
            }) { collectionRow($0) }
        }
    }

    private func collectionRow(_ t: TableRef) -> some View {
        Label { Text(verbatim: t.name).lineLimit(1).truncationMode(.middle) } icon: { Image.object(.of(t, mongo: true)) }
            .sidebarRow(tag("coll:\(t.name)"))
    }

    @ViewBuilder private var redis: some View {
        Label { Text("Keys") } icon: { Image.object(.keys) }.sidebarRow(tag("redis:keys"))
        Label { Text("Console") } icon: { SidebarSymbolIcon(.terminal).foregroundStyle(Color.paletteIcon) }.sidebarRow(tag("redis:console"))
        // The queues being found, or why they could not be (with Retry); none found shows nothing.
        switch SidebarSpaceStatus.of(space, in: model) {
        case .failed, .loading, .connecting, .hidden: listState(empty: "")
        case .empty, .items: EmptyView()
        }
        let queues = query.isEmpty ? space.queues : space.queues.filter { $0.name.lowercased().contains(query) }
        if !queues.isEmpty { bullParent(queues) }
    }

    /// Every queue of the database under one row, grouped by type or not: "Bull" ("BullMQ" when every queue found is
    /// BullMQ), with its own chevron (its open state kept as a folder's, under the key the Queues folder had) and the
    /// count; choosing it opens the board of the queues (`QueueBoardView`).
    private func bullParent(_ queues: [BullQueueInfo]) -> some View {
        let key = folderKey("queues")
        let open = !query.isEmpty || main.isOpen(key)   // read while the body runs: see SidebarView
        return SidebarDisclosure(open: open, toggle: { main.toggle(key) }) {
            ForEach(queues) { queueRow($0) }.environment(\.sidebarPath, path + [key])
        } label: {
            HStack {
                Label { Text(verbatim: QueueBoard.title(space.queues)).lineLimit(1) } icon: {
                    SidebarSymbolIcon(.queues).foregroundStyle(Color.paletteIcon)
                }
                Spacer()
                Text(verbatim: "\(queues.count)").font(.caption).foregroundStyle(.sidebarTertiary)
            }
            .help("Every queue of the database on one board")
            .sidebarRow(tag(WorkspaceModel.queueBoardKey))
        }
    }

    private func queueRow(_ q: BullQueueInfo) -> some View {
        HStack(spacing: 6) {
            Label { Text(verbatim: q.name).lineLimit(1) } icon: { Image.object(q.isPaused ? .pausedQueue : .queue) }
            Spacer(minLength: 4)
            ForEach([BullState.waiting, .active, .failed], id: \.self) { s in
                if let n = q.counts[s], n > 0 {
                    Text(verbatim: "\(n)").font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.bullColor(s))
                }
            }
        }
        .sidebarRow(tag("queue:\(q.id)"))
    }

    private func folderKey(_ id: String) -> String {
        "f:\(connectionID.uuidString):\(space.isPrimary ? "" : space.id.uuidString + ":")\(id)"
    }

    /// `tag`: the folder row can be selected, for its context menu (opening it does nothing).
    private func folder<C: View>(_ id: String, _ title: String, _ count: Int, tag local: String? = nil,
                                 @ViewBuilder content: () -> C) -> some View {
        let key = folderKey(id)
        let inner = content()
        let open = !query.isEmpty || main.isOpen(key)   // read while the body runs: see SidebarView
        return SidebarDisclosure(open: open, toggle: { main.toggle(key) }) {
            inner.environment(\.sidebarPath, path + [key])
        } label: {
            let row = HStack {
                Label { Text(verbatim: title) } icon: { SidebarSymbolIcon(.folder).foregroundStyle(density.secondaryIcon) }
                Spacer()
                Text(verbatim: "\(count)").font(.caption).foregroundStyle(.sidebarTertiary)
            }
            if let local { row.sidebarRow(tag(local)) } else { row.sidebarLeveled() }
        }
    }

    /// How many objects the database's list holds (the count shown beside it when objects are not grouped by type).
    static func objectCount(_ space: DatabaseSpace) -> Int {
        switch space.session.backend {
        case .sql: return space.items.count + space.routines.count
        case .mongo: return space.items.count
        case .redis: return space.queues.count
        case .api: return space.items.count
        }
    }
}

/// The first row of a database with several schemas: the schema its tree shows, and a menu to switch.
private struct SchemaSwitcherRow: View {
    @Environment(\.sidebarDensity) private var density
    let space: DatabaseSpace

    var body: some View {
        Menu {
            ForEach(space.schemas, id: \.self) { s in
                Button { space.switchSchema(s) } label: {
                    if s == space.currentSchema { Label(s, systemImage: "checkmark") } else { Text(verbatim: s) }
                }
            }
        } label: {
            // Colours set explicitly: a menu label in a sidebar row is drawn white otherwise.
            // The icon in the rows' icon slot, so the schema's name starts where the other rows' text does.
            HStack(spacing: density.iconGap) {
                SidebarIconSlot { SidebarSymbolIcon(.schemas).foregroundStyle(Color.secondary) }
                Text(verbatim: space.currentSchema ?? "").foregroundStyle(Color.primary).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(Color.secondary)
            }
        }
        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().valuePopUp()
        .help("Switch schema")
    }
}

// MARK: - Context menus

private struct SidebarMenu: View {
    @Environment(MainModel.self) var main
    let selection: SidebarSelection

    var body: some View {
        switch selection {
        case .connection(let id):
            if let c = main.config(id) { connectionMenu(c) }
        case .item(let id, let key):
            if let ws = main.workspaces[id] { ItemMenu(main: main, model: ws, key: key) }
        }
    }

    @ViewBuilder private func connectionMenu(_ c: ConnectionConfig) -> some View {
        if main.workspaces[c.id] == nil {
            Button("Connect") { main.connect(c.id) }
        } else {
            Button("Disconnect") { main.requestDisconnect(c.id) }
            Button("Reconnect") { main.reconnect(c.id) }
            Button("New Query Tab") { main.selectedConnection = c.id; main.workspaces[c.id]?.openQueryTab() }
            PasteCollectionItem(main: main, target: c.id, database: nil)
            if BackupSupport.supported(c.kind) {
                Divider()
                Button("Back Up…") { main.openBackup(c.id, restore: false) }.disabled(main.backupBlocker(c.id, restore: false) != nil)
                if let why = main.backupBlocker(c.id, restore: true) {
                    Button(String(format: L("Restore… (%@)"), why)) {}.disabled(true)
                } else {
                    Button("Restore…") { main.openBackup(c.id, restore: true) }
                }
            }
        }
        Divider()
        Button("Edit…") { main.edit(c.id) }
        Button("Duplicate") { main.duplicate(c.id) }
        Menu("Move to Group") {
            Button("No Group") { main.move(c.id, toGroup: "") }.disabled(c.group.isEmpty)
            if !main.groups.isEmpty { Divider() }
            ForEach(main.groups, id: \.self) { g in
                Button(g) { main.move(c.id, toGroup: g) }.disabled(g == c.group)
            }
            Divider()
            Button("New Group…") { main.sheet = .newGroup(c.id) }
        }
        if !c.group.isEmpty {
            Button(String(format: L("Rename Group “%@”…"), c.group)) { main.sheet = .renameGroup(c.group) }
        }
        if c.kind.isFileBased {
            Button("Show File in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c.filePath)]) }
        }
        Divider()
        Button("Delete…", role: .destructive) { main.askDelete(c.id) }
    }
}

/// The actions of a database section, a database not open, a table, collection, function or queue row.
private struct ItemMenu: View {
    let main: MainModel
    let model: WorkspaceModel
    let key: String

    var body: some View {
        let (sid, local) = WorkspaceTab.split(key)
        let space = model.space(sid) ?? model.space
        if local == "space" {
            spaceItems(space)
        } else if local.hasPrefix("opendb:") {
            let db = String(local.dropFirst(7))
            Button("Open Database") { main.openItem(connectionID, key) }
            PasteCollectionItem(main: main, target: connectionID, database: db)
            backupItems(db)
        } else if local.hasPrefix("table:"), let t = space.items.first(where: { "table:\($0.id)" == local }) {
            Button("Open") { main.openItem(connectionID, key) }
            Button("Copy Name") { copyToPasteboard(t.name) }
            Button("Show Change History") { model.openChangeHistory(table: t.name, in: space) }
            if t.kind == .table, SchemaMapSource.available(space.kind, sql: space.session.sql != nil, api: space.session.api != nil) {
                Button(L("Show in Schema Map")) { model.openSchemaMap(focus: t, in: space) }
            }
            if let d = space.session.sql {
                Button("New Query: SELECT") {
                    model.openQueryTab("SELECT * FROM \(d.dialect.qualified(t))\(d.dialect == .sqlserver ? "" : " LIMIT 100");", in: space)
                }
            }
            Divider()
            if t.kind == .table {
                Button("Truncate…") {
                    main.confirmation = Confirmation(title: String(format: L("Delete every row of %@?"), t.name),
                                                     message: L("This cannot be undone."), button: L("Truncate")) { model.truncate(t, in: space) }
                }
            }
            Button("Drop…", role: .destructive) {
                main.confirmation = Confirmation(title: String(format: L("Drop %@?"), t.name),
                                                 message: t.kind == .view ? L("The view is removed from the database.")
                                                                          : L("The table and its data are removed from the database."),
                                                 button: L("Drop")) { model.dropItem(t, in: space) }
            }
        } else if local.hasPrefix("coll:"), let t = space.items.first(where: { "coll:\($0.name)" == local }) {
            Button("Open") { main.openItem(connectionID, key) }
            Button("Open in Shell") { model.openMongoShell("db.getCollection('\(t.name)').find({})", in: space) }
            Button("Copy Name") { copyToPasteboard(t.name) }
            Button("Show Change History") { model.openChangeHistory(table: t.name, in: space) }
            Divider()
            // Views and system collections have nothing of their own to copy: the items say why instead.
            if let why = Self.copyRefusal(t) {
                Button(String(format: L("Duplicate… (%@)"), why)) {}.disabled(true)
                Button(String(format: L("Copy Collection (%@)"), why)) {}.disabled(true)
            } else {
                Button("Duplicate…") { main.openDuplicate(connectionID, database: space.name, collection: t.name) }
                Button("Copy Collection") { main.copyCollection(connectionID, database: space.name, collection: t.name) }
            }
            Divider()
            Button("Export…") { model.transferCollection(t.name, export: true, in: space) }
            Button("Import…") { model.transferCollection(t.name, export: false, in: space) }
            Divider()
            Button("New Collection…") { main.sheet = .newCollection(connectionID, space: space.id) }
            Button("Drop Collection…", role: .destructive) {
                main.confirmation = Confirmation(title: String(format: L("Drop %@?"), t.name),
                                                 message: L("Every document and index in the collection is removed."),
                                                 button: L("Drop")) { model.dropItem(t, in: space) }
            }
        } else if local.hasPrefix("queue:") || local == WorkspaceModel.queueBoardKey {
            Button("Open") { main.openItem(connectionID, key) }
            Button("Reload Queues") { Task { await space.loadItems() } }
        } else if local.hasPrefix("routine:"), let r = space.routines.first(where: { "routine:\($0.id)" == local }) {
            Button("Open") { main.openItem(connectionID, key) }
            Button("Copy Name") { copyToPasteboard(r.name) }
            Divider()
            routineFolderItems(space)
            Divider()
            Button("Drop…", role: .destructive) { space.stageDropRoutine(r); model.reviewing = true }
                .help("Adds the DROP to Review Changes and opens it; nothing runs until Apply")
        } else if local == "folder:routines" {
            routineFolderItems(space)
        } else {
            Button("Open") { main.openItem(connectionID, key) }
        }
    }

    /// Why a collection row offers no Duplicate… or Copy Collection (a short reason for the menu), nil when it does.
    static func copyRefusal(_ t: TableRef) -> String? {
        switch t.kind {
        case .view: return L("views can't be copied")
        case .system: return L("system collections can't be copied")
        default: return nil
        }
    }

    /// A database section: work in it, back it up, close it.
    @ViewBuilder private func spaceItems(_ s: DatabaseSpace) -> some View {
        Button("New Query Tab") { model.openQueryTab(in: s) }
        if model.kind == .mongo { Button("New Collection…") { main.sheet = .newCollection(connectionID, space: s.id) } }
        Button("Reload") { model.refreshObjects(in: s) }
        PasteCollectionItem(main: main, target: connectionID, database: s.name)
        backupItems(s.name)
        if model.hasSeveralDatabases {
            Divider()
            Button(model.kind == .bigquery ? L("Close Dataset") : L("Close Database")) { model.closeDatabase(s) }
                .help("Closes its tabs (asking first when something is unsaved); the other open databases stay")
        }
    }

    @ViewBuilder private func backupItems(_ db: String) -> some View {
        if BackupSupport.supported(model.kind) && model.kind != .sqlite {
            Divider()
            Button("Back Up…") { main.openBackup(connectionID, restore: false, database: db) }
            if BackupSupport.restoreRefusal(model.session.config) == nil {
                Button("Restore…") { main.openBackup(connectionID, restore: true, database: db) }
            }
        }
    }

    @ViewBuilder private func routineFolderItems(_ s: DatabaseSpace) -> some View {
        if model.kind == .postgres {
            Toggle("Show Functions of Extensions", isOn: Binding(get: { s.showExtensionRoutines },
                                                                 set: { s.setShowExtensionRoutines($0) }))
        }
        Button("Reload Functions") { Task { await s.loadItems() } }
    }

    private var connectionID: UUID { main.workspaces.first { $0.value === model }?.key ?? UUID() }
}

/// Paste Collection… on a MongoDB connection, database section or database row: greyed with the reason while nothing
/// was copied or the copied collection's connection is not connected; absent for other engines.
private struct PasteCollectionItem: View {
    let main: MainModel
    let target: UUID
    /// nil: the connection's focused database.
    let database: String?

    var body: some View {
        switch main.pasteState(target: target) {
        case .hidden:
            EmptyView()
        case .disabled(let why):
            Button(String(format: L("Paste Collection (%@)"), why)) {}.disabled(true)
        case .enabled:
            Button(String(format: L("Paste Collection “%@”…"), main.copiedCollection?.collection ?? "")) {
                main.openPaste(target, database: database)
            }
        }
    }
}

// MARK: - Header and footer

/// The header's filter button: how the connections are ordered (kept in the settings) and which are listed, by kind
/// and by group (for the session). Only the kinds and groups that some connection has are offered. The icon is
/// filled and tinted while a filter is on.
private struct ConnectionFilterMenu: View {
    @Environment(MainModel.self) var main
    @Environment(ConnectionStore.self) var store
    /// The filter in force (`ConnectionFilter.effective`).
    let filter: ConnectionFilter

    var body: some View {
        let kinds = DBKind.allCases.filter { k in store.connections.contains { $0.kind == k } }
        let tags = EnvTag.allCases.filter { t in store.connections.contains { $0.tag == t } }
        let all = Set(store.connections.map(\.group))
        let groups = all.filter { !$0.isEmpty }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        Menu {
            Picker("Sort by", selection: Binding(get: { ConnectionSort(setting: store.settings.sidebarConnectionSort) },
                                                 set: { store.settings.sidebarConnectionSort = $0.rawValue; store.settings.save() })) {
                Text("Tag").tag(ConnectionSort.tag)
                Text("Group").tag(ConnectionSort.group)
                Text("Last connection").tag(ConnectionSort.lastUsed)
            }
            .pickerStyle(.inline)
            if kinds.count > 1 {
                Section("Type") {
                    ForEach(kinds) { k in
                        Toggle(k.title, isOn: Binding(get: { filter.kinds.contains(k) }, set: { on in
                            var f = filter
                            if on { f.kinds.insert(k) } else { f.kinds.remove(k) }
                            main.connectionFilter = f
                        }))
                    }
                }
            }
            if tags.count > 1 {
                Section("Tag") {
                    ForEach(tags, id: \.self) { t in
                        Toggle(L(t.title), isOn: Binding(get: { filter.tags.contains(t) }, set: { on in
                            var f = filter
                            if on { f.tags.insert(t) } else { f.tags.remove(t) }
                            main.connectionFilter = f
                        }))
                    }
                }
            }
            if !groups.isEmpty {
                Section("Group") {
                    ForEach(groups + (all.contains("") ? [""] : []), id: \.self) { g in
                        Toggle(g.isEmpty ? L("No group") : g, isOn: Binding(get: { filter.groups.contains(g) }, set: { on in
                            var f = filter
                            if on { f.groups.insert(g) } else { f.groups.remove(g) }
                            main.connectionFilter = f
                        }))
                    }
                }
            }
            Divider()
            Button("Show All") { main.connectionFilter = ConnectionFilter() }.disabled(filter.isEmpty)
        } label: {
            Image(systemName: filter.isEmpty ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(filter.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(nsColor: Palette.sidebarGlyph)))
        }
        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
        .iconControl(L("Filter and sort connections"), help: filter.isEmpty ? L("Filter by type or group, and choose the order")
                                                                              : L("Filtered: some connections are hidden"))
    }
}

/// The sidebar's search. The app's own field, not `.searchable`: the system's has a fixed place, 3 pt from the edge of
/// the floating panel (its focus ring ran over the edge), and on the panel its placeholder was grey on the same grey.
private struct SidebarSearchField: View {
    @Environment(MainModel.self) var main
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var main = main
        let prompt = Color(nsColor: Palette.searchPrompt)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(prompt).accessibilityHidden(true)
            TextField("", text: $main.search)
                .textFieldStyle(.plain).focused($focused).foregroundStyle(Color.paletteText)
                // Not the field's own prompt: it ignores any colour given to it.
                .background(alignment: .leading) {
                    if main.search.isEmpty {
                        Text("Search connections and tables").foregroundStyle(prompt).lineLimit(1).accessibilityHidden(true)
                    }
                }
                .onExitCommand { main.search = "" }
                .accessibilityLabel(Text("Search connections and tables"))
            if !main.search.isEmpty {
                Button { main.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(prompt) }
                    .buttonStyle(.borderless).iconControl(L("Clear the search"))
            }
        }
        .padding(.horizontal, 9).frame(height: 28)
        .background(Color.primary.opacity(0.08), in: Capsule())
        .overlay {
            // The focus ring inside the field, clear of the panel's edge.
            Capsule().strokeBorder(focused ? Color(nsColor: .keyboardFocusIndicatorColor) : Color.primary.opacity(0.12),
                                   lineWidth: focused ? 2 : 0.5)
        }
        .contentShape(Capsule())
        .onTapGesture { focused = true }
    }
}

private struct SidebarHeader: View {
    @Environment(MainModel.self) var main
    @Environment(ConnectionStore.self) var store
    let searching: Bool

    var body: some View {
        let _ = MainStallWatch.count("sidebar: header body")
        VStack(spacing: 0) {
        SidebarSearchField().padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 2)
        if searching, let id = main.selectedConnection, let c = main.config(id) {
            // The search's scope, under the search field: the connection on screen (named) or every connection.
            Picker(selection: Binding(get: { main.searchScope }, set: { main.searchScope = $0 })) {
                Text(verbatim: c.name.isEmpty ? c.kind.title : c.name).tag(SidebarSearchScope.connection)
                Text("All").tag(SidebarSearchScope.all)
            } label: { EmptyView() }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.top, 6)
            .help(L("Search this connection or all of them"))
            .accessibilityLabel(Text("Search scope"))
        }
        HStack(spacing: 6) {
            Label { Text("Connections").foregroundStyle(Color.paletteText) } icon: {
                Image(systemName: "cylinder.split.1x2").foregroundStyle(Color.paletteIcon)
            }
            .lineLimit(1)
            let filter = main.connectionFilter.effective(in: store.connections)
            let total = store.connections.count
            // With a filter on: how many of them it leaves.
            Text(verbatim: filter.isEmpty ? "\(total)" : "\(store.connections.filter(filter.shows).count)/\(total)")
                .font(.caption).foregroundStyle(.sidebarTertiary).monospacedDigit()
            Spacer(minLength: 0)
            ConnectionFilterMenu(filter: filter)
            Menu {
                Button("New Connection…") { main.newConnection() }
                Button("Open File…") { main.chooseFile() }
                Divider()
                Button("Import…") { main.sheet = .importer }
            } label: { Image(systemName: "plus") }
            .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
            .iconControl(L("Add"), help: L("New connection, open a file or import"))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .tint(Color(nsColor: Palette.sidebarGlyph))
    }
}

/// Finds the sidebar list's scroll view so the search can put the scroll offset back, and its outline view for
/// `SidebarHealth`. Public AppKit only: the window's views, `NSClipView.scroll(to:)`.
private struct SidebarScrollProbe: NSViewRepresentable {
    let main: MainModel
    let rows: SidebarRowRegistry

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let rows = self.rows
        // The list that holds the sidebar's own rows; the table under this view's centre only while no row is drawn
        // (the detail's content can reach under the sidebar, and a table there holds the same point).
        let find: () -> NSScrollView? = { [weak v] in rows.outline?.enclosingScrollView ?? v.flatMap(Self.scrollView) }
        main.sidebarOutline = { rows.outline }
        main.sidebarDocumentHeight = { find()?.documentView?.frame.height }
        main.sidebarScroll = (get: { find()?.contentView.bounds.origin },
                              set: { p in
                                  guard let sv = find() else { return }
                                  // Between the top and the bottom as the list scrolls them, its header and footer bars
                                  // (content insets) included: at the top the offset is minus the top inset, not 0.
                                  let doc = sv.documentView?.frame.height ?? 0, visible = sv.contentView.bounds.height
                                  let top = max(sv.contentInsets.top, sv.contentView.contentInsets.top)
                                  let bottom = max(sv.contentInsets.bottom, sv.contentView.contentInsets.bottom)
                                  let low = -top, high = max(low, doc - visible + bottom)
                                  sv.contentView.scroll(to: NSPoint(x: p.x, y: max(low, min(p.y, high))))
                                  sv.reflectScrolledClipView(sv.contentView)
                              })
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}

    /// The scroll view of the table view whose frame holds this view's centre.
    static func scrollView(_ probe: NSView) -> NSScrollView? {
        guard let w = probe.window, let root = w.contentView else { return nil }
        let r = probe.convert(probe.bounds, to: nil)
        let mid = NSPoint(x: r.midX, y: r.midY)
        var found: NSScrollView?
        func walk(_ v: NSView) {
            if found == nil, let t = v as? NSTableView, let sv = t.enclosingScrollView, !sv.isHiddenOrHasHiddenAncestor,
               sv.convert(sv.bounds, to: nil).contains(mid) { found = sv }
            if found == nil { v.subviews.forEach(walk) }
        }
        walk(root)
        return found
    }
}

/// The database (and schema) of the connection on screen, and the data folder.
private struct SidebarFooter: View {
    @Environment(MainModel.self) var main
    @Environment(ConnectionStore.self) var store
    static let contentHeight: CGFloat = 16

    var body: some View {
        let _ = MainStallWatch.count("sidebar: footer body")
        HStack(spacing: 10) {
            if let ws = main.selectedWorkspace, let c = main.config(ws.session.config.id) {
                DatabasePicker(model: ws, tag: c.tag)
            }
            Spacer(minLength: 0)
            if let ws = main.selectedWorkspace, ws.kind != .csv { NewObjectMenu(model: ws) }
            Button { main.openDataFolder() } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless)
                .iconControl(L("Open the data folder"), help: L("Open the data folder") + "\n" + (store.folder.path as NSString).abbreviatingWithTildeInPath)
        }
        // As tall with the database picker as without it (measured: 16 pt with it, 14 pt without): the footer is the
        // list's bottom inset, so choosing a connection that is not connected (no picker) must not change it, or the
        // list scrolled to its end moves.
        .frame(minHeight: Self.contentHeight)
        .foregroundStyle(.secondary)
        .tint(Color(nsColor: Palette.sidebarGlyph))
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}


/// The footer's + button: what can be created on the connection on screen, in its focused database. On a SQL
/// connection each choice opens a query tab with the statement to fill in and run (`NewObject`); nothing is run by
/// choosing. MongoDB: New Collection… (asks the name, creates it).
private struct NewObjectMenu: View {
    @Environment(MainModel.self) var main
    let model: WorkspaceModel

    var body: some View {
        let space = model.space
        Menu {
            switch space.session.backend {
            case .sql:
                if let d = space.session.sql {
                    let all = NewObject.available(d.dialect, mariadb: model.kind == .mariadb)
                    ForEach(all.filter { !$0.isServerLevel }) { o in item(o, d.dialect, space) }
                    let server = all.filter(\.isServerLevel)
                    if !server.isEmpty {
                        Divider()
                        ForEach(server) { o in item(o, d.dialect, space) }
                    }
                    Divider()
                }
                Button { model.openQueryTab(in: space) } label: { Label(L("New Query Tab"), systemImage: "terminal") }
            case .mongo:
                Button { main.sheet = .newCollection(model.session.config.id, space: space.id) } label: {
                    Label(L("New Collection…"), systemImage: "tray")
                }
                Divider()
                Button { model.openQueryTab(in: space) } label: { Label(L("New Query Tab"), systemImage: "terminal") }
            case .redis:
                Button { model.openQueryTab(in: space) } label: { Label(L("New Query Tab"), systemImage: "terminal") }
            case .api:
                Button { space.refreshObjects() } label: { Label(L("Reload the Tables"), systemImage: "arrow.clockwise") }
            }
        } label: { Image(systemName: "plus") }
        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
        .iconControl(L("New"), help: L("New table, view, function and more: opens a query with the statement to fill in"))
    }

    private func item(_ o: NewObject, _ d: SQLDialect, _ space: DatabaseSpace) -> some View {
        Button { model.openQueryTab(o.template(d, schema: space.currentSchema), in: space) } label: {
            Label(L(o.rawValue) + "…", systemImage: o.icon)
        }
    }
}

/// Colour dot (the connection's tag) + the database new query tabs use (the focused one); a menu with every database
/// (the open ones ticked: choosing one brings it forward, choosing another opens it beside them), and the schemas of
/// the focused one.
private struct DatabasePicker: View {
    let model: WorkspaceModel
    let tag: EnvTag

    var body: some View {
        let space = model.space
        if model.state == .ready && (!space.name.isEmpty || !model.databases.isEmpty) {
            let open = Set(model.openSpaces.map(\.name))
            HStack(spacing: 10) {
                Menu {
                    ForEach(model.databases, id: \.self) { db in
                        Button { model.openDatabase(db) } label: {
                            if open.contains(db) { Label(label(db), systemImage: "checkmark") } else { Text(verbatim: label(db)) }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(Theme.color(tag)).frame(width: 9, height: 9)
                        Text(verbatim: space.name.isEmpty ? L("No database open") : space.name).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.primary)
                        if model.databases.count > 1 {
                            Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }
                }
                // Not fixed in width: a name longer than the footer is shortened (…) rather than making the sidebar wider,
                // which made the sidebar change width with each connection shown.
                .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true).valuePopUp()
                .layoutPriority(1)
                .disabled(model.databases.count < 2)
                .help(model.kind == .bigquery ? L("Dataset") : L("Database"))
                if space.schemas.count > 1 && model.kind != .bigquery {
                    Menu {
                        ForEach(space.schemas, id: \.self) { s in
                            Button { space.switchSchema(s) } label: {
                                if s == space.currentSchema { Label(s, systemImage: "checkmark") } else { Text(verbatim: s) }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.stack.3d.up").font(.caption)
                            Text(verbatim: space.currentSchema ?? "").lineLimit(1).truncationMode(.middle).foregroundStyle(.primary)
                            Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                        }
                    }
                    .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true).valuePopUp()
                    .help(L("Schema"))
                }
            }
        }
    }

    private func label(_ db: String) -> String {
        if model.kind == .redis, let idx = Int(db.dropFirst(2)), let info = model.redisDBs.first(where: { $0.index == idx }) {
            return String(format: L("%@ (%d keys)"), db, info.keys)
        }
        return db
    }
}

// MARK: - Selection highlight

/// The sidebar's selection is drawn by Niu, not by the list: a neutral grey band with the row's own text and
/// tag colours, the same whether the sidebar has the focus or not, in every system accent colour. The List has no
/// selection of its own (public API only: no switching off of its highlight); each row selects itself on a click,
/// runs its primary action on a double-click, and has its own context menu.
private struct SidebarSelectedKey: EnvironmentKey { static let defaultValue: SidebarSelection? = nil }
private struct SidebarRowsKey: EnvironmentKey { static let defaultValue: SidebarRowRegistry? = nil }
private struct SidebarFocusKey: EnvironmentKey { static let defaultValue: (@MainActor () -> Void)? = nil }
/// The open/closed keys of the sections, connection, database and folder a row is inside, outermost first.
private struct SidebarPathKey: EnvironmentKey { static let defaultValue: [String] = [] }

extension EnvironmentValues {
    var sidebarSelected: SidebarSelection? {
        get { self[SidebarSelectedKey.self] }
        set { self[SidebarSelectedKey.self] = newValue }
    }
    var sidebarRows: SidebarRowRegistry? {
        get { self[SidebarRowsKey.self] }
        set { self[SidebarRowsKey.self] = newValue }
    }
    var sidebarFocus: (@MainActor () -> Void)? {
        get { self[SidebarFocusKey.self] }
        set { self[SidebarFocusKey.self] = newValue }
    }
    fileprivate var sidebarPath: [String] {
        get { self[SidebarPathKey.self] }
        set { self[SidebarPathKey.self] = newValue }
    }
}

/// The shown sidebar rows, for the arrow keys. Each row carries a small AppKit view (`RowAnchor`); when a key is
/// pressed the rows are put in order by where those views are in the window right now, so the order is always what is
/// on screen (scrolling, sections opening and closing, the search, rows moving between sections). Not observed:
/// reading it never redraws anything.
@MainActor
final class SidebarRowRegistry {
    private final class Weak { weak var view: RowAnchorView?; init(_ v: RowAnchorView) { view = v } }
    private var anchors: [ObjectIdentifier: Weak] = [:]

    fileprivate func note(_ v: RowAnchorView) { anchors[ObjectIdentifier(v)] = Weak(v) }

    /// The outline view the shown rows are in (nil while none is drawn).
    var outline: NSOutlineView? {
        for w in anchors.values {
            guard let v = w.view, v.window != nil else { continue }
            var p = v.superview
            while let s = p { if let o = s as? NSOutlineView { return o }; p = s.superview }
        }
        return nil
    }

    /// The shown rows from top to bottom (a row in a closed section or scrolled out of the list's views is left out).
    var ordered: [SidebarSelection] {
        anchors = anchors.filter { $0.value.view != nil }
        let shown = anchors.values.compactMap { w -> (SidebarSelection, CGFloat)? in
            guard let v = w.view, let value = v.value, v.window != nil, !v.isHiddenOrHasHiddenAncestor else { return nil }
            return (value, v.convert(v.bounds, to: nil).midY)
        }
        var seen = Set<SidebarSelection>()
        // Window coordinates grow upwards: the top row has the largest y.
        return shown.sorted { $0.1 > $1.1 }.map(\.0).filter { seen.insert($0).inserted }
    }

    /// The level and chevron of row `value` as drawn (nil: not drawn).
    func outline(_ value: SidebarSelection) -> (level: Int, disclosure: SidebarDisclosureState?)? {
        for w in anchors.values {
            guard let v = w.view, v.value == value, v.window != nil, !v.isHiddenOrHasHiddenAncestor else { continue }
            return (v.level, v.disclosure)
        }
        return nil
    }

    /// The middle of row `value` in window coordinates (nil: not drawn).
    func windowY(_ value: SidebarSelection) -> CGFloat? {
        for w in anchors.values {
            guard let v = w.view, v.value == value, v.window != nil, !v.isHiddenOrHasHiddenAncestor else { continue }
            return v.convert(v.bounds, to: nil).midY
        }
        return nil
    }

    /// Whether row `value` is wholly inside the visible part of the list (not under its header or footer bar). Nil
    /// when the list has no view for it (a row scrolled far away is not made at all).
    func isVisible(_ value: SidebarSelection) -> Bool? {
        var found = false
        for w in anchors.values {
            guard let v = w.view, v.value == value, let win = v.window, !v.isHiddenOrHasHiddenAncestor,
                  let scroll = v.enclosingScrollView, scroll.window === win else { continue }
            found = true
            var shown = scroll.convert(scroll.bounds, to: nil)
            shown.origin.y += scroll.contentInsets.bottom
            shown.size.height -= scroll.contentInsets.top + scroll.contentInsets.bottom
            // The row: the anchor fills it (it is the row content's background).
            let row = v.convert(v.bounds, to: nil)
            if shown.insetBy(dx: 0, dy: -1).contains(row) { return true }
        }
        return found ? false : nil
    }
}

/// Marks where a sidebar row is (see SidebarRowRegistry), its level in the outline and its chevron (for the arrow
/// keys). Draws nothing and takes no clicks.
final class RowAnchorView: NSView {
    var value: SidebarSelection?
    var level = 0
    var disclosure: SidebarDisclosureState?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

private struct RowAnchor: NSViewRepresentable {
    let value: SidebarSelection
    let level: Int
    let disclosure: SidebarDisclosureState?
    let registry: SidebarRowRegistry?

    func makeNSView(context: Context) -> RowAnchorView { RowAnchorView() }

    func updateNSView(_ v: RowAnchorView, context: Context) {
        MainStallWatch.count("sidebar: row anchor update")
        v.value = value
        v.level = level
        v.disclosure = disclosure
        registry?.note(v)
    }
}

extension View {
    /// A selectable sidebar row (see SidebarSelectedKey).
    func sidebarRow(_ value: SidebarSelection) -> some View {
        modifier(SidebarRow(value: value))
    }
}

/// A second row for something that has its own selectable row elsewhere in the list (a connected connection in the
/// "last connection" section): it is clicked and has the menu like that one, but it is not the row the selection,
/// the arrow keys, Reveal or the scroll position go by, so it has no identity, anchor or path of its own.
private struct SidebarAliasRow: ViewModifier {
    @Environment(MainModel.self) private var main
    @Environment(\.sidebarFocus) private var focus
    @Environment(\.sidebarPath) private var path
    let value: SidebarSelection

    func body(content: Content) -> some View {
        content
            .sidebarIndent(level: path.count)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(TapGesture().onEnded {
                focus?()
                main.rowTapped(value, clickCount: NSApp.currentEvent?.clickCount ?? 1)
            })
            .contextMenu { SidebarMenu(selection: value) }
            .accessibilityAddTraits(.isButton)
            .sidebarDensityRow()
    }
}

extension View {
    func sidebarAliasRow(_ value: SidebarSelection) -> some View { modifier(SidebarAliasRow(value: value)) }
}

private struct SidebarRow: ViewModifier {
    @Environment(MainModel.self) private var main
    @Environment(\.sidebarSelected) private var selected
    @Environment(\.sidebarRows) private var rows
    @Environment(\.sidebarFocus) private var focus
    @Environment(\.sidebarPath) private var path
    @Environment(\.sidebarDisclosure) private var disclosure
    let value: SidebarSelection

    func body(content: Content) -> some View {
        let _ = MainStallWatch.count("sidebar: row modifier")
        main.notePath(value, path)
        return content
            .sidebarIndent(level: path.count)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // One tap gesture, no double-tap one: a click is handled at once (never held back for the double-click
            // interval) and the second click of a double-click says so itself (`MainModel.rowTapped`).
            .gesture(TapGesture().onEnded {
                focus?()
                main.rowTapped(value, clickCount: NSApp.currentEvent?.clickCount ?? 1)
            })
            .contextMenu { SidebarMenu(selection: value) }
            .id(value)
            .background(RowAnchor(value: value, level: path.count, disclosure: disclosure, registry: rows))
            .listRowBackground(
                Group {
                    if selected == value {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.paletteSelection)
                            .padding(.horizontal, 10)
                    }
                }
            )
            .accessibilityAddTraits(selected == value ? [.isSelected, .isButton] : .isButton)
            .sidebarDensityRow()
    }
}
