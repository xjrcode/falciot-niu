import SwiftUI
import AppKit

/// `sidebar-icons`: rows of the sidebar's outline drawn by the sidebar's own parts (`sidebarIndent`, its label style,
/// `ConnectionRow`, the icons the sidebar gives each kind of row) with invented names, in a window of their own with
/// the sidebar material, at the density of NIU_SCREENSHOT_SIDEBAR_DENSITY (and `--appearance`). No connection or
/// server: for measuring and comparing the space around every icon the sidebar uses.
/// - default: one row per icon, all on one level and each with a (closed) chevron, in `SidebarIconScene.rows` order;
/// - NIU_SIDEBAR_ICONS=tree: a connection's tree as a PostgreSQL connection shows it (database, Tables folder and
///   tables, Sequences, Enum Types, a closed database, Databases, Roles, Replication Slots, Saved Queries).
extension ScreenshotRunner {
    static func sidebarIconsWindow() -> NSWindow {
        let env = ProcessInfo.processInfo.environment
        let density = env["NIU_SCREENSHOT_SIDEBAR_DENSITY"].flatMap(SidebarDensity.init(rawValue:)) ?? .comfortable
        let tree = env["NIU_SIDEBAR_ICONS"] == "tree"
        let rows = tree ? SidebarIconScene.tree : SidebarIconScene.rows
        let height = CGFloat(rows.count) * (density == .comfortable ? 32 : density == .cosy ? 24 : 21) + 40
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Sidebar icons"
        let material = NSVisualEffectView()
        material.material = .sidebar
        material.blendingMode = .behindWindow
        material.state = .followsWindowActiveState
        let host = NSHostingView(rootView: SidebarIconScene(rows: rows, density: density).frame(width: 320, height: height))
        host.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(host)
        NSLayoutConstraint.activate([host.leadingAnchor.constraint(equalTo: material.leadingAnchor),
                                     host.trailingAnchor.constraint(equalTo: material.trailingAnchor),
                                     host.topAnchor.constraint(equalTo: material.topAnchor),
                                     host.bottomAnchor.constraint(equalTo: material.bottomAnchor)])
        w.contentView = material
        w.center()
        if AppDelegate.screenshotBehind { w.orderBack(nil) } else { w.orderFront(nil) }
        return w
    }
}

/// The rows of the `sidebar-icons` scene.
struct SidebarIconScene: View {
    enum Icon {
        case badge(DBKind)
        case object(SidebarObjectKind)
        case symbol(SidebarSymbol, Style)
        case spinner
        /// The schema switcher's row: its icon and name, not a `Label`.
        case schema
    }
    enum Style { case icon, grey, warning }

    struct Row: Identifiable {
        let id: Int
        let level: Int
        let open: Bool?
        let title: String
        let icon: Icon
    }

    private static func make(_ list: [(Int, Bool?, String, Icon)]) -> [Row] {
        list.enumerated().map { Row(id: $0.offset, level: $0.element.0, open: $0.element.1, title: $0.element.2, icon: $0.element.3) }
    }

    /// Every icon the sidebar uses, one row each, on one level with a closed chevron.
    static let rows: [Row] = make([
        (2, false, "Shop", .badge(.postgres)),
        (2, false, "shop", .symbol(.openDatabase, .icon)),
        (2, false, "crm", .symbol(.database, .icon)),
        (2, false, "Databases", .symbol(.databases, .grey)),
        (2, false, "archive", .symbol(.database, .grey)),
        (2, false, "Tables", .symbol(.folder, .grey)),
    ] + SidebarObjectKind.allCases.map { (2, false, $0.rawValue, .object($0)) } + [
        (2, false, "Roles", .symbol(.people, .icon)),
        (2, false, "Replication Slots", .symbol(.slots, .icon)),
        (2, false, "Shell", .symbol(.code, .icon)),
        (2, false, "Console", .symbol(.terminal, .icon)),
        (2, false, "Bull", .symbol(.queues, .icon)),
        (2, false, "Could not connect", .symbol(.warning, .warning)),
        (2, false, "public", .schema),
        (2, false, "Loading…", .spinner),
    ])

    /// A PostgreSQL connection's tree, as the sidebar shows it with two databases open.
    static let tree: [Row] = make([
        (1, true, "Shop", .badge(.postgres)),
        (2, true, "shop", .symbol(.openDatabase, .icon)),
        (3, true, "Tables", .symbol(.folder, .grey)),
        (4, nil, "customers", .object(.table)),
        (4, nil, "orders", .object(.table)),
        (3, nil, "Sequences", .object(.sequences)),
        (3, nil, "Enum Types", .object(.enumTypes)),
        (2, false, "crm", .symbol(.database, .icon)),
        (2, false, "Databases", .symbol(.databases, .grey)),
        (2, nil, "Roles", .symbol(.people, .icon)),
        (2, nil, "Replication Slots", .symbol(.slots, .icon)),
        (2, nil, "Saved Queries", .object(.savedQueries)),
    ])

    let rows: [Row]
    let density: SidebarDensity

    var body: some View {
        List {
            ForEach(rows) { r in
                SidebarIconSceneRow(row: r)
                    .sidebarIndent(level: r.level)
                    .environment(\.sidebarDisclosure, r.open.map { SidebarDisclosureState(open: $0, toggle: {}) })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .sidebarDensityRow()
            }
        }
        .sidebarDensity(density)
        .scrollContentBackground(.hidden)
    }
}

private struct SidebarIconSceneRow: View {
    @Environment(\.sidebarDensity) private var density
    let row: SidebarIconScene.Row

    var body: some View { content(row) }

    @ViewBuilder private func content(_ r: SidebarIconScene.Row) -> some View {
        switch r.icon {
        case .badge(let kind):
            var c = ConnectionConfig()
            let _ = { c.name = r.title; c.kind = kind; c.tag = .staging }()
            ConnectionRow(config: c, workspace: nil)
        case .schema:
            HStack(spacing: density.iconGap) {
                SidebarIconSlot { SidebarSymbolIcon(.schemas).foregroundStyle(Color.secondary) }
                Text(verbatim: r.title)
            }
        case .spinner:
            Label { Text(verbatim: r.title).foregroundStyle(.secondary) } icon: { ProgressView().controlSize(.mini) }
        case .object(let k):
            Label { Text(verbatim: r.title) } icon: { Image.object(k) }
        case .symbol(let symbol, let style):
            Label { Text(verbatim: r.title) } icon: { SidebarSymbolIcon(symbol).foregroundStyle(shape(style)) }
        }
    }

    private func shape(_ s: SidebarIconScene.Style) -> AnyShapeStyle {
        switch s {
        case .icon: return AnyShapeStyle(Color.paletteIcon)
        case .grey: return density.secondaryIcon
        case .warning: return AnyShapeStyle(Color.orange)
        }
    }
}
