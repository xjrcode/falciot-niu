import SwiftUI
import AppKit

/// How tightly the sidebar's outline is drawn (Settings › Appearance › Sidebar, and View › Sidebar Density). Every
/// value is here, and in MECHANICS.md / mechanics.json.
/// - Comfortable (the default): the look the sidebar always had, the system's sidebar list at the row size of System
///   Settings › Appearance › Sidebar icon size (32 pt rows at Medium on macOS 26).
/// - Cosy: the same sidebar list at its small row size (24 pt rows and smaller icons, `iconWidth`), with the
///   text at Comfortable's size. A sidebar list does not draw rows shorter than that whatever it is asked (minimum
///   row height, row insets).
/// - Compact: a plain list (no separators, the sidebar's background showing through) whose rows are as short as their
///   content, at least 20 pt: 13 pt text and icons, smaller connection badges, tags and section headers.
enum SidebarDensity: String, CaseIterable, Sendable {
    case comfortable
    case cosy
    case compact

    /// The stored value; anything unknown is Comfortable.
    init(setting: String) { self = SidebarDensity(rawValue: setting) ?? .comfortable }

    var title: String {
        switch self {
        case .comfortable: return L("Comfortable")
        case .cosy: return L("Cosy")
        case .compact: return L("Compact (density)")
        }
    }

    /// The sidebar list's own row size; nil keeps the system's. (Compact's plain list draws its rows taller at the
    /// small size, so it keeps the system's: its rows follow their content.)
    var rowSize: SidebarRowSize? { self == .cosy ? .small : nil }
    /// Compact only: the shortest row and the shortest section header the plain list may draw.
    var minRowHeight: CGFloat? { self == .compact ? 20 : nil }
    var minHeaderHeight: CGFloat? { self == .compact ? 22 : nil }
    /// The space above and below a row's content: Compact 2 pt (the plain list's own is 4 pt); Cosy 2.5 pt, so its rows
    /// stay the small row size with Comfortable's larger text; Comfortable the list's own.
    var rowInset: CGFloat? {
        switch self {
        case .comfortable: return nil
        case .cosy: return 2.5
        case .compact: return 2
        }
    }
    /// The size of a row's text: Comfortable the list's own (13 pt at the system's Medium sidebar size); Cosy the
    /// same size as Comfortable (the small rows alone would make it 11 pt: only the row height shrinks); Compact
    /// `compactFontSize` (icons follow it).
    func fontSize(systemRowSize: SidebarRowSize) -> CGFloat? {
        switch self {
        case .comfortable: return nil
        case .cosy: return Self.textSize(systemRowSize)
        case .compact: return Self.compactFontSize
        }
    }
    /// The sidebar list's text at each of the system's sidebar sizes (System Settings › Appearance › Sidebar icon
    /// size). Medium measured (13 pt, the same as Comfortable's rows in the pictures); Small and Large are the
    /// system font's small and large sizes, not measured.
    static func textSize(_ size: SidebarRowSize) -> CGFloat {
        switch size {
        case .small: return 11
        case .large: return 15
        default: return 13
        }
    }
    static let compactFontSize: CGFloat = 13
    /// The environment tag pill: text size and vertical padding.
    var tagFont: CGFloat { self == .comfortable ? 10 : 9 }
    var tagPadding: CGFloat { self == .comfortable ? 1.5 : 0.5 }
    /// Section headers (Connected, Local, …): their dot.
    var headerDot: CGFloat { self == .comfortable ? 6 : 5 }
    /// Grey icons (folders, closed databases): the plain list tints a hierarchical grey with the accent colour, so it
    /// gets the grey itself.
    var secondaryIcon: AnyShapeStyle { plain ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(.secondary) }
    /// A plain list instead of the sidebar list.
    var plain: Bool { self == .compact }
    /// Every density draws the outline itself: every row is a row of the list (the list knows of no nesting, so the
    /// outline view under it has nothing it could open or close by itself: a diff of the system's outline collapsed
    /// items on its own, scrolled rows away and could crash), indented by its level (`indentStep` a level), with its own
    /// chevron in a slot just before its icon (`chevronSlot` wide, empty for a row with nothing under it, so the icons
    /// of a level line up). Section headers are level 0, a connection 1, what it holds 2, and so on.
    /// Comfortable and Cosy keep the look of the system's sidebar outline they had (measured on its pictures): 12.5 pt
    /// a level, the connections' chevrons in the section header's dot column, and the header's chevron at its
    /// trailing end, shown while the pointer is over it or the section is closed. Compact: 10 pt a level, the header's
    /// chevron first.
    var indentStep: CGFloat { plain ? 10 : 12.5 }
    var chevronSlot: CGFloat { 10 }
    /// The chevron's size, and the space between the chevron slot and the row's icon slot: `iconGap` plus 1, the first letter's
    /// own margin, so that an open chevron's ink (which fills its slot) is as far from a slot-wide icon as the text's
    /// ink is (measured 7 pt each side); a closed chevron's ink is narrower and about 2.5 pt further.
    var chevronSize: CGFloat { plain ? 9 : 10 }
    var chevronGap: CGFloat { iconGap + 1 }
    /// Every row's icon (a badge, a symbol, a spinner) is centred in a slot this wide after the chevron slot, with as
    /// much space before the slot as after it: the slot starts `chevronGap` after the chevron slot and the row's text
    /// `iconGap` after the slot, so on one level every row's text starts on the same x. The slot is as wide as the
    /// median ink width of the sidebar's symbols (`SidebarSymbol.medianInkWidth`) at the one size they are all drawn
    /// at (`iconHeight`), to the nearest half point: a narrower symbol has more space on both sides, the same on each,
    /// and one that would be wider is drawn smaller, as wide as the slot (`SidebarSymbol.fontSize`). The owner's rule (2026-12-14).
    var iconWidth: CGFloat { (SidebarSymbol.medianInkWidth * iconHeight * 2).rounded() / 2 }
    var iconHeight: CGFloat {
        switch self {
        case .comfortable: return 17
        case .cosy: return 15
        case .compact: return 13
        }
    }
    var iconGap: CGFloat { 6 }
    /// The level drawn flush with the row's leading inset: Compact its headers (with their chevron), the others the
    /// connections (their headers have no chevron there).
    var firstLevel: Int { plain ? 0 : 1 }
    /// The header's chevron before its dot (Compact) or at its trailing end (the others).
    var headerChevronLeading: Bool { plain }
    /// The row's content from the list's left and right edges (the selection band is 10 pt in): Compact's plain list
    /// adds its own 8 pt; the sidebar list (Comfortable, Cosy) its own, so -3 puts a connection's chevron and
    /// badge where the system's outline had them (measured on its stills; a section header's dot is 1 pt further in).
    var rowLeading: CGFloat { plain ? 14 : -3 }
    /// Section headers (Connected, Local, …): their text.
    var headerFont: CGFloat { 11 }
    /// The text of a window that is not the active app's key window: the system's sidebar list (Comfortable, Cosy)
    /// dims its labels then; Compact's plain list does not, so it is given the same dimmed colours. Measured on the
    /// sidebar list's own rows in the pictures, read in their Display P3 space and converted to sRGB: primary text
    /// light #8D8C8C on #F4F4F3, dark #747371 on #353432; secondary and tertiary text (section headers, counts) both
    /// light #A7A6A6, dark #5A5957.
    static let inactiveText = Palette.dynamic(0x8D8C8C, 0x747371)
    static let inactiveSecondaryText = Palette.dynamic(0xA7A6A6, 0x5A5957)
}

extension EnvironmentValues {
    @Entry var sidebarDensity: SidebarDensity = .comfortable
    /// The size of a row's text at this density (nil: the list's own), set on each row's content (`sidebarDensityRow`):
    /// the system's sidebar list gives its rows the font of its row size, whatever the list's environment says.
    @Entry var sidebarTextSize: CGFloat? = nil
}

extension View {
    /// The sidebar list at `density`: its style, row size, shortest rows and text size (Comfortable keeps what it
    /// gets), and the density for the rows' own parts.
    @ViewBuilder func sidebarDensity(_ density: SidebarDensity) -> some View {
        if density.plain {
            self.listStyle(.plain)
                .scrollContentBackground(.hidden)
                .modifier(SidebarDensityModifier(density: density))
        } else {
            self.listStyle(.sidebar)
                .modifier(SidebarDensityModifier(density: density))
        }
    }

    /// A row of the sidebar's outline at the density in the environment: no separator lines in the plain list.
    func sidebarDensityRow() -> some View { modifier(SidebarDensityRow()) }
}

private struct SidebarDensityModifier: ViewModifier {
    let density: SidebarDensity
    @Environment(\.sidebarRowSize) private var systemRowSize
    @Environment(\.defaultMinListRowHeight) private var systemMinRowHeight
    @Environment(\.defaultMinListHeaderHeight) private var systemMinHeaderHeight
    @Environment(\.appearsActive) private var active

    func body(content: Content) -> some View {
        content
            .environment(\.sidebarDensity, density)
            .environment(\.sidebarRowSize, density.rowSize ?? systemRowSize)
            .environment(\.defaultMinListRowHeight, density.minRowHeight ?? systemMinRowHeight)
            .environment(\.defaultMinListHeaderHeight, density.minHeaderHeight ?? systemMinHeaderHeight)
            .environment(\.sidebarTextSize, density.fontSize(systemRowSize: systemRowSize))
            .modifier(InactiveText(plain: density.plain, active: active))
    }
}

/// The sidebar's tertiary text (counts, group captions). In Compact's plain list, while the window is not active, the
/// dimmed grey of the system's sidebar list: a `.tertiary` under the three-level style `InactiveText` sets is drawn
/// from its primary level instead (measured #D9D8D8, against the sidebar list's #A7A6A6).
struct SidebarTertiary: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        environment.sidebarDensity.plain && !environment.appearsActive
            ? AnyShapeStyle(Color(nsColor: SidebarDensity.inactiveSecondaryText)) : AnyShapeStyle(.tertiary)
    }
}

extension ShapeStyle where Self == SidebarTertiary {
    static var sidebarTertiary: SidebarTertiary { SidebarTertiary() }
}

/// The plain list's text dims like the sidebar list's in a window that is not active: its primary, secondary and
/// tertiary text colours; icons, badges and tags keep their colours, as there. Only then: any
/// foreground style set on the sidebar list, even `.primary`, stops the system's own dimming of its labels.
/// The branch depends on the density only (a change of the window's state must not make a new list).
private struct InactiveText: ViewModifier {
    let plain: Bool
    let active: Bool
    func body(content: Content) -> some View {
        if plain {
            let dim = AnyShapeStyle(Color(nsColor: SidebarDensity.inactiveSecondaryText))
            content.foregroundStyle(active ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(nsColor: SidebarDensity.inactiveText)),
                                    active ? AnyShapeStyle(.secondary) : dim,
                                    active ? AnyShapeStyle(.tertiary) : dim)
        } else {
            content
        }
    }
}

private struct SidebarDensityRow: ViewModifier {
    @Environment(\.sidebarDensity) private var density
    @Environment(\.sidebarTextSize) private var textSize
    func body(content: Content) -> some View {
        let _ = MainStallWatch.count("sidebar: density modifier")
        if density.plain {
            content
                .font(textSize.map { .system(size: $0) })
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: density.rowInset ?? 0, leading: density.rowLeading,
                                          bottom: density.rowInset ?? 0, trailing: density.rowLeading))
        } else {
            content
                .font(textSize.map { .system(size: $0) })
                .listRowSeparator(.hidden)
                .listRowInsets(.vertical, density.rowInset)
                .listRowInsets(.horizontal, density.rowLeading)
        }
    }
}

// MARK: - The sidebar's own outline

/// The chevron of the row it is set on: whether what is under the row is shown, and what a click on the chevron does.
struct SidebarDisclosureState {
    let open: Bool
    let toggle: @MainActor () -> Void
}

extension EnvironmentValues {
    @Entry var sidebarDisclosure: SidebarDisclosureState? = nil
    /// How many levels a row is drawn above the one its path gives (a table listed without its folder during a
    /// search still knows the folder it is in).
    @Entry var sidebarLevelOffset: Int = 0
}

/// A branch of the sidebar's outline: the label row, with its own chevron, and when open the rows under it, as rows
/// of the list (no system disclosure group: see `SidebarDensity.indentStep`).
struct SidebarDisclosure<Label: View, Content: View>: View {
    let open: Bool
    let toggle: @MainActor () -> Void
    @ViewBuilder var content: () -> Content
    @ViewBuilder var label: () -> Label

    var body: some View {
        label().environment(\.sidebarDisclosure, SidebarDisclosureState(open: open, toggle: toggle))
        if open { content().environment(\.sidebarDisclosure, nil) }
    }
}

extension View {
    /// A row of the sidebar's outline drawn at its level: the indentation, the chevron slot (`chevron` false: none, a
    /// section header away from Compact), and a marker the health check reads (`SidebarHealth`). Selectable rows get
    /// it through `sidebarRow`.
    func sidebarIndent(level: Int, chevron: Bool = true) -> some View { modifier(SidebarIndent(level: level, chevron: chevron)) }
}

struct SidebarIndent: ViewModifier {
    /// Where open rows' chevrons were laid out (window, top-left origin), for the switch-widths scene's click check.
    @MainActor static var openChevrons: [CGRect] = []
    @Environment(\.sidebarDensity) private var density
    @Environment(\.sidebarDisclosure) private var disclosure
    @Environment(\.sidebarLevelOffset) private var offset
    let level: Int
    var chevron = true

    func body(content: Content) -> some View {
        let level = max(0, self.level + offset)
        HStack(spacing: density.chevronGap) {
            if chevron {
                Group {
                    if let d = disclosure {
                        Image(systemName: "chevron.right")
                            .font(.system(size: density.chevronSize, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(d.open ? 90 : 0))
                            .frame(width: density.chevronSlot, height: density.chevronSlot + 4)
                            // The click area reaches past the 10 pt glyph (before it, into the gap after it, and up
                            // and down the row), without moving anything: the padding taken back after the tap.
                            .padding(EdgeInsets(top: 5, leading: 7, bottom: 5, trailing: density.chevronGap - 1))
                            .contentShape(Rectangle())
                            .onTapGesture { d.toggle() }
                            .padding(EdgeInsets(top: -5, leading: -7, bottom: -5, trailing: -(density.chevronGap - 1)))
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { f in
                                if d.open { SidebarIndent.openChevrons.append(f) }
                            }
                            .accessibilityLabel(d.open ? Text("Collapse") : Text("Expand"))
                            .accessibilityAddTraits(.isButton)
                    } else {
                        Color.clear.frame(width: density.chevronSlot, height: 1)
                    }
                }
            }
            content.labelStyle(SidebarLabelStyle())
        }
        .padding(.leading, CGFloat(max(0, level - density.firstLevel)) * density.indentStep)
        .background(RowLevel(level: level, disclosure: disclosure?.open))
    }
}

/// A sidebar row's icon and text (every `Label` of a row, set by `SidebarIndent`): the icon in the density's
/// `iconWidth` slot, centred, the text `iconGap` after it. The system's sidebar label put each symbol
/// in a wider slot of its own and the connection's badge was not in one, so the space around the icons differed from
/// row to row.
struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        SidebarLabelRow(icon: configuration.icon, title: configuration.title)
    }
}

private struct SidebarLabelRow<Icon: View, Title: View>: View {
    @Environment(\.sidebarDensity) private var density
    let icon: Icon
    let title: Title

    var body: some View {
        HStack(spacing: density.iconGap) {
            SidebarIconSlot { icon }
            title
        }
    }
}

/// The icon slot of a sidebar row (`SidebarDensity.iconWidth`), for a row that is not a `Label` (a menu's label). The
/// icon is centred in the slot: a `SidebarSymbolIcon`'s ink, the badge (as wide as the slot), a spinner.
struct SidebarIconSlot<Icon: View>: View {
    @Environment(\.sidebarDensity) private var density
    @ViewBuilder var icon: () -> Icon

    var body: some View {
        icon()
            .font(.system(size: density.iconHeight))
            .frame(width: density.iconWidth)
    }
}

/// Where a row is in the outline, for `SidebarHealth` and the arrow keys (the list itself has no nesting). Draws
/// nothing.
final class RowLevelView: NSView {
    var level = 0
    /// Nil: nothing under the row; otherwise whether it is open.
    var disclosure: Bool?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

private struct RowLevel: NSViewRepresentable {
    let level: Int
    let disclosure: Bool?
    func makeNSView(context: Context) -> RowLevelView { RowLevelView() }
    func updateNSView(_ v: RowLevelView, context: Context) { v.level = level; v.disclosure = disclosure }
}
