import SwiftUI
import FalciotUI
import AppKit

// MARK: - Tab strip

/// The first row of the content area, at the very top of the window: the open tabs of the connection on screen, of
/// equal width until they need scrolling (falciot-core's `WorkspaceTabs`), without its "+": the band's console button
/// after it (`TabStripButtons`) says what it opens, as in the vertical layout.
struct TabStrip: View {
    let model: WorkspaceModel

    var body: some View {
        let _ = MainStallWatch.count("tabs: strip body")
        WorkspaceTabs(model.tabs, id: \.id, selection: model.selectedTab,
                      addLabel: TabStripButtons(model: model).newTabHelp,
                      add: nil) { tab in
            TabChipView(model: model, tab: tab)
        }
    }
}

/// Unsaved changes, Global SQL, new query tab, reload, query log: after the strip, or the top row with vertical tabs
/// (the same buttons in the same order in both layouts).
struct TabStripButtons: View {
    let model: WorkspaceModel

    var body: some View {
        HStack(spacing: 6) {
            let pending = model.pendingChanges.count
            if pending > 0 {
                Button { model.reviewing = true } label: {
                    Label(String(format: L("%d unsaved"), pending), systemImage: "square.and.pencil")
                        .font(.callout.weight(.medium)).monospacedDigit()
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Color.orange.opacity(0.13), in: Capsule())
                }
                .help("Review the changes waiting to be saved (⇧⌘S)")
                .padding(.trailing, 4)
            }
            GlobalSQLButton(model: model)
            // Business Central, OData and OpenAPI have no console: their tables are read with their own options, and
            // Global SQL (beside) is how to query them; the button is left out rather than shown doing nothing.
            if Self.hasConsole(model.kind) {
                Button { model.openQueryTab() } label: { RoundButtonLabel(symbol: "terminal") }
                    .iconControl(newTabLabel, help: newTabHelp)
            }
            Button { model.refreshAll() } label: { RoundButtonLabel(symbol: "arrow.clockwise") }
                .iconControl(L("Reload"), help: L("Reload (⌘R)"))
            Button { model.showLog.toggle() } label: {
                RoundButtonLabel(symbol: "list.bullet.rectangle", selected: model.showLog)
            }
            .iconControl(model.showLog ? L("Hide Query Log") : L("Show Query Log"),
                         help: model.showLog ? L("Hide the query log (⇧⌘C)") : L("Query log (⇧⌘C)"))
            .accessibilityAddTraits(model.showLog ? .isSelected : [])
            .padding(.trailing, 12)
        }
        .buttonStyle(.plain)
    }

    static func hasConsole(_ kind: DBKind) -> Bool { kind != .businesscentral && kind != .odata && kind != .openapi }

    /// The new-query button's text: what the engine's console is called elsewhere in the app (sidebar, tabs).
    static func consoleTitle(_ kind: DBKind) -> String {
        switch kind {
        case .mongo: return L("Shell")
        case .redis: return L("Console")
        case .graphql: return "GraphQL"
        default: return L("SQL")
        }
    }

    private var newTabLabel: String {
        switch model.kind {
        case .mongo: return L("New Shell Tab")
        case .redis, .graphql: return L("Open the Console")
        default: return L("New Query Tab")
        }
    }

    var newTabHelp: String {
        switch model.kind {
        case .mongo: return L("New shell tab (⌘T)")
        case .redis, .graphql: return L("Open the console (⌘T)")
        default: return L("New query tab (⌘T)")
        }
    }
}

/// The connection's header in the vertical column's All Connections view: its name, and a clear mark when it is the
/// one on screen. A click brings it to the front.
struct ConnectionTabsHeader: View {
    let ws: WorkspaceModel
    let current: Bool
    let select: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: current ? "smallcircle.filled.circle.fill" : "circle")
                .font(.system(size: 8)).foregroundStyle(current ? Color.paletteTint : Color.secondary)
            Text(verbatim: ws.session.config.name).lineLimit(1).truncationMode(.middle)
                .font(.caption.weight(current ? .bold : .semibold))
                .foregroundStyle(current ? Color.paletteText : Color.secondary)
            Spacer(minLength: 4)
            if current {
                Text("Current").font(.caption2.weight(.medium)).foregroundStyle(Color.paletteTint)
            } else {
                Text(verbatim: "\(ws.tabs.count)").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { select() }
        .help(current ? L("The connection on screen") : String(format: L("Show %@"), ws.session.config.name))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(current ? [.isHeader, .isSelected] : [.isHeader, .isButton])
    }
}

/// The bottom of the vertical tab column: the tabs of the connection on screen, or of every connection. Remembered.
struct TabScopePicker: View {
    @Environment(ConnectionStore.self) private var store

    var body: some View {
        Picker(selection: Binding(get: { store.settings.tabScope }, set: { v in
            store.settings.tabScope = v
            store.settings.save()
        })) {
            Text("This Connection").tag("connection")
            Text("All Connections").tag("all")
        } label: { EmptyView() }
        .pickerStyle(.menu)
        .valuePopUp()
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .help(L("Which tabs the column lists"))
    }
}

extension View {
    /// The look of the Global SQL button: a key, as the push buttons on the chrome have (fill, hairline edge), so it
    /// reads as enabled beside the round buttons; a capsule, as tall as they are.
    func keyLook() -> some View {
        background(Capsule().fill(Color(nsColor: SecondaryButtonStyle.keyFill)))
            .overlay(Capsule().strokeBorder(Color(nsColor: SecondaryButtonStyle.keyEdge)))
            .contentShape(Capsule())
    }
}

/// A round button of the band (console, reload, query log): a symbol in a 31 pt circle, as the toolbar buttons of
/// macOS have. Global SQL keeps its text and its effects. `selected`: a toggle that is on (the query log shown).
struct RoundButtonLabel: View {
    let symbol: String
    var selected = false
    @State private var hovering = false

    var body: some View {
        Image(systemName: symbol).font(.system(size: 13, weight: .medium))
            .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.85))
            .frame(width: 31, height: 31)
            .background(Color.primary.opacity(selected ? 0.12 : hovering ? 0.08 : 0.035), in: Circle())
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
            .contentShape(Circle())
            .onHover { hovering = $0 }
            .fixedSize()
    }
}

/// The tabs as a column beside the sidebar (Settings › Appearance › Tabs: Vertical). With several databases open, the
/// tabs are grouped under their database (the server's tabs, Roles and Replication Slots, under "Server").
struct VerticalTabList: View {
    @Environment(MainModel.self) private var main
    @Environment(ConnectionStore.self) private var store
    let model: WorkspaceModel

    var body: some View {
        let _ = MainStallWatch.count("tabs: vertical list body")
        let all = store.settings.tabsOfAllConnections
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(spacing: 2) {
                        if all {
                            ForEach(Array(main.connectedInOrder.enumerated()), id: \.element.id) { i, c in
                                if i > 0 { Divider().padding(.vertical, 6) }
                                ConnectionTabsHeader(ws: c.ws, current: c.ws === model) {
                                    main.selectedConnection = c.id
                                    main.sidebarSelection = .connection(c.id)
                                }
                                groupList(c.ws, current: c.ws === model)
                            }
                        } else {
                            groupList(model, current: true)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: model.selectedTab) { _, new in
                    if let new { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(new) } }
                }
            }
            Divider()
            TabScopePicker()
        }
    }

    @ViewBuilder private func groupList(_ ws: WorkspaceModel, current: Bool) -> some View {
        let groups = Self.groups(ws)
        ForEach(Array(groups.enumerated()), id: \.element.id) { i, g in
            // Named only when the tabs come from more than one place.
            if groups.count > 1 {
                if i > 0 { Divider().padding(.top, 6) }
                Label { Text(verbatim: g.title).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: g.icon) }
                    .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.top, i > 0 ? 4 : 0).padding(.bottom, 2)
            }
            ForEach(g.tabs) { t in
                TabChipView(model: ws, tab: t, vertical: true, current: current, onSelect: current ? nil : { main.showTab(t.id) }).id(t.id)
            }
        }
    }

    struct Group: Identifiable { var id: String; var title: String; var icon: String; var tabs: [WorkspaceTab] }

    /// One group per open database, in the sidebar's order, then the server's tabs; a single group when only one
    /// database is open. Tested.
    static func groups(_ model: WorkspaceModel) -> [Group] {
        guard model.showsDatabaseNames else { return [Group(id: "all", title: "", icon: "", tabs: model.tabs)] }
        var out: [Group] = model.openSpaces.map { s in
            Group(id: s.id.uuidString, title: s.name, icon: "cylinder", tabs: model.tabs.filter { $0.spaceID == s.id })
        }
        // Global SQL tabs belong to no database (nor to this connection): a group of their own, first.
        let global = model.tabs.filter(\.isGlobalSQL)
        if !global.isEmpty { out.insert(Group(id: "global", title: L("Global SQL"), icon: "sparkles", tabs: global), at: 0) }
        let server = model.tabs.filter { t in !t.isGlobalSQL && (t.spaceID == nil || !model.openSpaces.contains { $0.id == t.spaceID }) }
        if !server.isEmpty { out.append(Group(id: "server", title: L("Server"), icon: "server.rack", tabs: server)) }
        return out.filter { !$0.tabs.isEmpty }
    }
}

/// One tab: a capsule chip in the strip, a full-width row in the column. Click activates, middle-click closes, drag
/// moves it among the others.
struct TabChipView: View {
    /// A tab's symbol: in colour, the colour its kind has in the sidebar (a table blue, a view purple, a queue pink…;
    /// Global SQL its gradient); a tool with no kind (a console, Roles, Replication Slots, Change History) and the
    /// monochrome setting keep the chrome's grey, darker on the active tab. Tested.
    static func iconStyle(_ icon: String, active: Bool, inColor: Bool) -> AnyShapeStyle {
        if inColor {
            if icon == "sparkles" { return AnyShapeStyle(GlobalSQLStyle.gradient) }
            if let kind = iconKind(icon) { return AnyShapeStyle(kind.color) }
        }
        return AnyShapeStyle(active ? Color.paletteText : Color.paletteIcon)
    }

    /// The sidebar kind whose symbol a tab shows (a table's tab: `.table`); nil for a tool's symbol.
    static func iconKind(_ icon: String) -> SidebarObjectKind? {
        SidebarObjectKind.allCases.first { $0.symbol == icon }
    }

    @Environment(ConnectionStore.self) private var store
    let model: WorkspaceModel
    let tab: WorkspaceTab
    var vertical = false
    /// The tab's connection is the one on screen (the column can list every connection's tabs): only then is its
    /// selected tab shown as active.
    var current = true
    /// Instead of selecting the tab in its own workspace: brings its connection to the front too.
    var onSelect: (() -> Void)? = nil
    @State private var dropTarget = false
    @State private var hovering = false

    var body: some View {
        let _ = MainStallWatch.count("tabs: chip body")
        let active = current && model.selectedTab == tab.id
        let database = model.databaseLabel(of: tab)
        // The column groups tabs under their database; the strip shows it after the title, quieter. The close button
        // and the tooltip name both.
        let title = (database.map { $0 + " · " } ?? "").appending(tab.title)
        let unsaved = tab.unsaved
        Group {
            if vertical {
                HStack(spacing: 6) {
                    Image(systemName: tab.icon).font(.caption).foregroundStyle(Self.iconStyle(tab.icon, active: active, inColor: store.settings.tabIconsInColor))
                        .frame(minWidth: 16)
                    Text(verbatim: tab.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.callout.weight(active ? .medium : .regular))
                        .foregroundStyle(Color.paletteText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if unsaved > 0 {
                        Circle().fill(Color.orange).frame(width: 7, height: 7)
                            .accessibilityLabel(String(format: L("%d unsaved"), unsaved))
                    }
                    Button { model.closeTab(tab.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.paletteIcon)
                    }
                        .buttonStyle(.borderless)
                        .opacity(active || hovering ? 1 : 0.6)
                        .iconControl(String(format: L("Close %@"), title))
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(active ? Color.paletteSelection : hovering ? Color.paletteHoverTab : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .onHover { hovering = $0 }
            } else {
                // The tab's symbol (table, query, view…) before its title, as in the vertical column; its database
                // after the title when several are open and there is room for it whole (falciot-core's `detail`).
                WorkspaceTabLabel(tab.title, detail: database, active: active, modified: unsaved > 0,
                                  closeLabel: String(format: L("Close %@"), title), close: { model.closeTab(tab.id) }) {
                    Image(systemName: tab.icon).font(.caption).foregroundStyle(Self.iconStyle(tab.icon, active: active, inColor: store.settings.tabIconsInColor))
                }
            }
        }
        .overlay(alignment: vertical ? .top : .leading) {
            if dropTarget {
                Rectangle().fill(Color.paletteTint).frame(width: vertical ? nil : 2, height: vertical ? 2 : nil)
            }
        }
        .background(MiddleClickCatcher { model.closeTab(tab.id) })
        .contentShape(vertical ? AnyShape(RoundedRectangle(cornerRadius: 6)) : AnyShape(Rectangle()))
        .help(unsaved > 0 ? title + " — " + String(format: L("%d unsaved"), unsaved) : title)
        .onTapGesture { if let onSelect { onSelect() } else { model.selectedTab = tab.id } }
        .draggable(tab.id.uuidString)
        .dropDestination(for: String.self) { items, _ in
            guard let s = items.first, let id = UUID(uuidString: s), id != tab.id,
                  let to = model.tabs.firstIndex(where: { $0.id == tab.id }) else { return false }
            model.moveTab(id, to: to)
            return true
        } isTargeted: { dropTarget = $0 }
        .contextMenu {
            Button("Close Tab") { model.closeTab(tab.id) }
            Button("Close Other Tabs") { model.closeTabs(model.tabs.filter { $0.id != tab.id }.map(\.id)) }
            if model.showsDatabaseNames, let s = model.space(tab.spaceID) {
                Button(String(format: L("Close the Tabs of %@"), s.name)) { model.closeTabs(model.tabs(of: s).map(\.id)) }
            }
            Divider()
            // The same setting as Settings › Appearance › Tabs, for whoever never opens Settings.
            Picker("Tab layout", selection: Binding(get: { store.settings.tabLayout }, set: { v in
                store.settings.tabLayout = v
                store.settings.save()
            })) {
                Text("Horizontal Tabs").tag("horizontal")
                Text("Vertical Tabs").tag("vertical")
            }
            .pickerStyle(.inline)
        }
    }
}

/// The right edge of the vertical tab column: drag to resize (140–480 pt), double-click for the standard width.
/// The grip is `grip` points of layout of its own, the line in its middle: an overlay wider than the line (as before)
/// lay over the tab list's and the content's AppKit views, which take the mouse first, so only the line's own pixel
/// reacted. The sidebar's divider reacts about as wide.
struct TabColumnDivider: View {
    static let standard = 200.0
    static let range = 140.0...480.0
    static let grip: CGFloat = 9
    @Binding var width: Double
    @State private var dragStart: Double?
    @State private var hovering = false

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .frame(width: Self.grip)
            .frame(maxHeight: .infinity)
            .overlay {
                Color.clear.frame(width: Self.grip).contentShape(Rectangle())
                    .onHover { inside in
                        guard inside != hovering else { return }
                        hovering = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { v in
                                let start = dragStart ?? width
                                dragStart = start
                                width = min(max(start + Double(v.translation.width), Self.range.lowerBound), Self.range.upperBound)
                            }
                            .onEnded { _ in dragStart = nil }
                    )
                    .onTapGesture(count: 2) { width = Self.standard }
            }
            .zIndex(1)
            .onDisappear { if hovering { NSCursor.pop(); hovering = false } }
    }
}

// MARK: - Middle click

/// SwiftUI has no middle-click gesture. This view sits behind a tab chip; it returns nil from hitTest, so left and
/// right clicks reach SwiftUI as before, and one app-wide local monitor for `.otherMouseUp` finds the catcher under
/// the pointer.
struct MiddleClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MiddleClickView {
        let v = MiddleClickView()
        v.action = action
        return v
    }

    func updateNSView(_ v: MiddleClickView, context: Context) { v.action = action }
}

final class MiddleClickView: NSView {
    var action: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { MiddleClickMonitor.shared.register(self) }
    }
}

@MainActor
final class MiddleClickMonitor {
    static let shared = MiddleClickMonitor()
    private let views = NSHashTable<MiddleClickView>.weakObjects()
    private var monitor: Any?

    func register(_ v: MiddleClickView) {
        views.add(v)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) { event in
            let consumed = MainActor.assumeIsolated { MiddleClickMonitor.shared.handle(event) }
            return consumed ? nil : event
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.buttonNumber == 2, let window = event.window else { return false }
        for v in views.allObjects where v.window === window && !v.isHiddenOrHasHiddenAncestor {
            let p = v.convert(event.locationInWindow, from: nil)
            if let sv = v.enclosingScrollView, !sv.bounds.contains(sv.convert(event.locationInWindow, from: nil)) { continue }
            if v.bounds.contains(p) && v.visibleRect.contains(p) {
                v.action?()
                return true
            }
        }
        return false
    }
}
