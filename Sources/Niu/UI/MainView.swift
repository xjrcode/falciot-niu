import SwiftUI
import AppKit

/// What lies behind the sidebar's search field, header, list and footer.
/// - Translucent sidebar (Settings › Appearance › Sidebar): the desktop, blurred (a behind-window material) instead
///   of the system's own sidebar surface.
/// - Glass panels (Settings › Appearance › Liquid Glass): the sidebar is one floating panel, `inset` points inside
///   the column on every side (title bar included, so the window buttons are on it), with `radius` corners. The
///   system draws the column as an edge-to-edge surface with a divider line at its right; nothing public insets it
///   or removes the line, so the column is covered with the window's colour and the panel is drawn over that, and
///   `SidebarDividerCover` hides the line. No system view is looked for or changed.
///   The list blurs what scrolls under its header and footer, the panel behind them included, which smeared the
///   panel's corners: the surround of the panel and its hairline edge are therefore drawn again in front of the
///   content (`SidebarPanelSurround`), where they take no click.
/// Values, not branches: switching either setting keeps the list (its scroll position, its rows) as it is.
struct SidebarSurface: ViewModifier {
    let floating: Bool
    let translucent: Bool
    static let inset: CGFloat = 6
    static let radius: CGFloat = 16
    static var gap: Color { Color(nsColor: .windowBackgroundColor) }

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(floating || translucent ? .hidden : .automatic)
            .padding([.horizontal, .bottom], floating ? Self.inset : 0)
            .background {
                // No clicks: it lies in front of the title bar's marker (`TitleBarArea`) and would take its double-click.
                Group {
                    if floating {
                        ZStack {
                            Self.gap
                            Group {
                                if translucent {
                                    BehindWindowMaterial(radius: Self.radius)
                                } else {
                                    Color.clear.glassEffect(.regular, in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
                                }
                            }
                            .padding(Self.inset)
                        }
                        .ignoresSafeArea()
                    } else if translucent {
                        BehindWindowMaterial(radius: 0).ignoresSafeArea()
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay {
                if floating {
                    ZStack {
                        SidebarPanelSurround(inset: Self.inset, radius: Self.radius)
                            .fill(Self.gap, style: FillStyle(eoFill: true))
                        RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                            .padding(Self.inset)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }
            }
    }
}

/// The column around the floating panel: everything but the panel's rounded rectangle (filled even-odd).
private struct SidebarPanelSurround: Shape {
    let inset: CGFloat
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path(rect)
        p.addPath(RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect.insetBy(dx: inset, dy: inset)))
        return p
    }
}

/// The desktop behind the window, blurred, as the system's sidebar material. Rounded through the view's own mask
/// image: a behind-window material is not clipped by a layer mask or a SwiftUI clip shape.
private struct BehindWindowMaterial: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        guard radius > 0 else { v.maskImage = nil; return }
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        v.maskImage = image
    }
}

/// Where the sidebar ends and the content starts, in the window: kept outside `MainView`'s own state so that dragging
/// the sidebar redraws only `SidebarDividerCover`.
@Observable @MainActor final class SidebarEdge {
    var x: CGFloat = 0
}

/// With the sidebar floating: a line of the gap's colour over the split view's divider, which lies in the last point
/// of the sidebar column in front of both columns. Never takes a click, so the edge is still dragged to resize.
private struct SidebarDividerCover: View {
    let edge: SidebarEdge
    var body: some View {
        if edge.x > 1 {
            SidebarSurface.gap.frame(width: 1).frame(maxHeight: .infinity)
                .offset(x: edge.x - 1)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }
}

/// The sidebar toggle with Glass panels on, instead of the system's: a bare glyph, as the sidebar's other icons. The
/// system's is a 36 pt glass circle whose place cannot be set, and it came out 2 pt from the panel's edge at the top
/// and at the right, a ring against the frame (and the same inside the tab strip's panel with the sidebar hidden).
private struct SidebarToggleItem: ToolbarContent {
    let placement: ToolbarItemPlacement
    let main: MainModel
    var body: some ToolbarContent {
        ToolbarItem(placement: placement) {
            Button { main.columnVisibility = main.columnVisibility == .detailOnly ? .all : .detailOnly } label: {
                Image(systemName: "sidebar.left")
            }
            .iconControl(L("Show or Hide Sidebar"), help: L("Show or Hide Sidebar") + " (⌃⌘S)")
            // In the sidebar, as far from the panel's right edge as from its top (12 pt).
            .padding(.trailing, main.columnVisibility == .detailOnly ? 0 : 4)
        }
        .sharedBackgroundVisibility(.hidden)
    }
}

/// The one window: connections in the sidebar, the connection on screen (its tabs) in the content area.
struct MainView: View {
    @Environment(MainModel.self) var main
    @Environment(ConnectionStore.self) var store
    /// Room for the traffic lights and the sidebar toggle over the content, derived from the content's left edge in
    /// the window (near zero when the sidebar is hidden). Only this result is stored, so dragging the sidebar does not
    /// redraw the window on every frame.
    @State private var detailInset: CGFloat = 0
    @State private var lockedDismissed = false
    @State private var sidebarEdge = SidebarEdge()
    /// Where the content may start with the sidebar hidden: past the traffic lights (to about 76 pt) and the system
    /// sidebar toggle the title bar shows after them (96 to 132 pt), with a gap.
    nonisolated static let hiddenSidebarClearance: CGFloat = 142

    var body: some View {
        let _ = MainStallWatch.count("window: main body")
        @Bindable var bound = main
        // Every push button that does not ask for another style is a SecondaryButtonStyle: set on each column (and on
        // the banner, and by `appSheet` on sheets), never on the split view itself, whose toolbar (the system sidebar
        // toggle) must keep the system's style.
        NavigationSplitView(columnVisibility: $bound.columnVisibility) {
            SidebarView()
                .modifier(SidebarSurface(floating: store.settings.liquidGlass, translucent: store.settings.translucentSidebar))
                .buttonStyle(SecondaryButtonStyle())
                // The column's part of the title bar (beside the traffic lights and the sidebar toggle) is top band.
                .background { TitleBarArea(titleBarOnly: true).ignoresSafeArea() }
                .toolbar(removing: store.settings.liquidGlass ? .sidebarToggle : nil)
                .toolbar {
                    if store.settings.liquidGlass && main.columnVisibility != .detailOnly {
                        // At the column's right edge. Without the spacer the column also opened only as wide as
                        // the window buttons and this item (138 pt), under its own minimum.
                        ToolbarSpacer(.flexible)
                        SidebarToggleItem(placement: .automatic, main: main)
                    }
                }
                .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 440)
        } detail: {
            detail(inset: detailInset)
                .buttonStyle(SecondaryButtonStyle())
                .environment(\.liquidGlass, store.settings.liquidGlass)
                // The band at the top of the content (the tab strip's row, in both tab layouts, or the top of an
                // empty content area): a double-click on its empty parts does the title bar's (TitleBarDoubleClick).
                // Before `ignoresSafeArea`, so it goes up with the content: after it, it sat under the title bar area.
                .background(alignment: .top) { TitleBarArea().frame(height: WorkspaceView.bandHeight) }
                .ignoresSafeArea(.container, edges: .top)
                .onGeometryChange(for: CGFloat.self) { g in
                    // With the sidebar hidden the traffic lights and the toggle sit over the content.
                    let x = g.frame(in: .global).minX
                    return x < 200 ? max(0, MainView.hiddenSidebarClearance - x) : 0
                } action: { detailInset = $0 }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { sidebarEdge.x = $0 }
                .toolbar {
                    if store.settings.liquidGlass && main.columnVisibility == .detailOnly {
                        SidebarToggleItem(placement: .navigation, main: main)
                    }
                }
        }
        .navigationTitle(windowTitle)
        .toolbar(removing: .title)
        .toolbar(removing: .sidebarToggle)
        .appSheet(item: $bound.sheet) { s in sheetView(s).environment(\.locale, Localization.locale) }
        .alert(main.confirmation?.title ?? "", isPresented: Binding(get: { main.confirmation != nil }, set: { if !$0 { main.confirmation = nil } }),
               presenting: main.confirmation) { c in
            Button(c.button, role: .destructive) { main.confirmation = nil; c.action() }
            if let s = c.secondary { Button(s.title) { main.confirmation = nil; s.action() } }
            Button("Cancel", role: .cancel) { main.confirmation = nil }
        } message: { c in Text(verbatim: c.message) }
        .overlay(alignment: .topLeading) { if store.settings.liquidGlass { SidebarDividerCover(edge: sidebarEdge) } }
        .overlay(alignment: .bottom) { bannerView }
    }

    private var windowTitle: String {
        guard let id = main.selectedConnection, let c = main.config(id) else { return "Niu" }
        return c.name.isEmpty ? c.kind.title : c.name
    }

    @ViewBuilder
    private func detail(inset: CGFloat) -> some View {
        if let id = main.selectedConnection, let ws = main.workspaces[id] {
            WorkspaceView(model: ws, leadingInset: inset).id(id)
        } else if let id = main.selectedConnection, let c = main.config(id) {
            ConnectionSummary(config: c)
        } else {
            EmptyState()
        }
    }

    // MARK: banner

    /// Errors and notices, one at a time, at the bottom of the window.
    @ViewBuilder
    private var bannerView: some View {
        if let text = bannerText {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: main.banner == nil ? "lock.trianglebadge.exclamationmark" : "info.circle")
                Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                if main.banner == nil {
                    Button("Settings…") { SettingsWindow.show(tab: 0) }.controlSize(.small)
                }
                Button { dismissBanner() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Dismiss"))
            }
            .buttonStyle(SecondaryButtonStyle())
            .padding(12)
            .glassCard(cornerRadius: 14)
            .padding(.horizontal, 14)
            .padding(.bottom, 46)   // above the tabs' bottom bars
            .frame(maxWidth: 640)
        }
    }

    private var bannerText: String? {
        if let b = main.banner { return b }
        if store.lockedSecrets > 0 && !lockedDismissed {
            return String(format: L("%d passwords cannot be opened with this Mac's key. Set the same key as on the other Mac in Settings › General."), store.lockedSecrets)
        }
        return nil
    }

    private func dismissBanner() {
        if main.banner != nil {
            main.banner = nil
            store.errors = []
        } else {
            lockedDismissed = true
        }
    }

    // MARK: sheets

    @ViewBuilder
    private func sheetView(_ s: MainSheet) -> some View {
        switch s {
        case .editor(let c, let isNew):
            ConnectionEditor(config: c, isNew: isNew, groups: main.groups,
                             onSave: { saved, connect in main.sheet = nil; main.save(saved, connect: connect) },
                             onCancel: { main.sheet = nil })
        case .password(let c):
            let missing = main.missingPasswords(c)
            PasswordPrompt(config: c, askDatabase: missing.db, askSSH: missing.ssh, note: main.store.withheldReason(c.id)) { password, ssh, _, save in
                main.sheet = nil
                main.connect(c, password: password, sshPassword: ssh, save: save)
            } onCancel: { main.sheet = nil }
        case .sshLogin(let c, let need, let account):
            PasswordPrompt(config: c, askDatabase: false, askSSH: need.password, sshAccount: account,
                           passphraseKey: need.passphraseKey, afterRefusal: true) { _, ssh, passphrase, save in
                main.sheet = nil
                main.connect(c, password: nil, sshPassword: ssh, passphrase: passphrase, save: save)
            } onCancel: { main.sheet = nil }
        case .importer:
            ImportSheet { source in
                main.sheet = nil
                // After the sheet is gone: DBeaver and Studio 3T open a file panel.
                if let source { DispatchQueue.main.async { main.importFile(source) } }
            }
        case .newGroup(let id):
            NamePrompt(title: L("New Group"), detail: L("The connection is moved into it."), text: "") { name in
                main.sheet = nil
                if let name { main.move(id, toGroup: name) }
            }
        case .backup(let b):
            BackupSheet(model: b) { main.sheet = nil }
        case .collectionCopy(let c):
            CollectionCopySheet(model: c) { main.sheet = nil }
        case .newCollection(let id, let space):
            NamePrompt(title: L("New Collection"), detail: L("An empty collection is created in the database and opened."), text: "") { name in
                main.sheet = nil
                if let name { main.createCollection(id, space: space, name: name) }
            }
        case .renameGroup(let old):
            NamePrompt(title: L("Rename Group"), detail: nil, text: old) { name in
                main.sheet = nil
                if let name { main.renameGroup(old, to: name) }
            }
        }
    }
}

// MARK: - Empty state

/// Nothing selected: the mark, one line, and the ways in.
struct EmptyState: View {
    @Environment(MainModel.self) var main

    var body: some View {
        VStack(spacing: 14) {
            AppMark(size: 84)
            Text(verbatim: "Niu").font(.largeTitle.weight(.semibold))
            Text("Databases, documents and queues, from files in a folder of yours.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            VStack(spacing: 8) {
                Button { main.newConnection() } label: { actionLabel("New Connection…", "plus") }
                    .primaryButton()
                Button { main.chooseFile() } label: { actionLabel("Open a SQLite or CSV File…", "doc") }
                Button { main.sheet = .importer } label: { actionLabel("Import…", "square.and.arrow.down") }
            }
            .controlSize(.large)
            .padding(.top, 8)
            Text("⌘N new connection · ⌘O open a file · double-click a connection to connect")
                .font(.caption).foregroundStyle(.tertiary).padding(.top, 6)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func actionLabel(_ title: LocalizedStringKey, _ icon: String) -> some View {
        Label(title, systemImage: icon).frame(width: 240)
    }
}

/// A connection that is not open: what it points at, and Connect.
struct ConnectionSummary: View {
    @Environment(MainModel.self) var main
    let config: ConnectionConfig

    var body: some View {
        VStack(spacing: 12) {
            KindBadge(kind: config.kind, size: 56)
            HStack(spacing: 8) {
                Text(verbatim: config.name.isEmpty ? config.kind.title : config.name).font(.title2.weight(.semibold))
                TagPill(tag: config.tag)
            }
            Text(verbatim: config.kind.title + " · " + config.subtitle).foregroundStyle(.secondary).textSelection(.enabled)
            if config.ssh.enabled {
                Label(String(format: L("Through SSH: %@"), config.ssh.user.isEmpty ? config.ssh.host : "\(config.ssh.user)@\(config.ssh.host)"),
                      systemImage: "lock.shield").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Edit…") { main.edit(config.id) }
                Button("Connect") { main.connect(config.id) }.primaryAction()
            }
            .controlSize(.large)
            .padding(.top, 8)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A text prompt sheet (group names).
struct NamePrompt: View {
    let title: String
    let detail: String?
    @State var text: String
    let onDone: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            if let detail { Text(verbatim: detail).font(.callout).foregroundStyle(.secondary) }
            TextField("Name", text: $text).textFieldStyle(.roundedBorder).frame(width: 320)
                .onSubmit { if !text.trimmingCharacters(in: .whitespaces).isEmpty { onDone(text) } }
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button("OK") { onDone(text) }.primaryAction()
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }
}
