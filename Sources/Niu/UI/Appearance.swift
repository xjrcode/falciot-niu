import SwiftUI
import AppKit

// MARK: - Palette

/// Niu's own chrome is neutral grey, and every colour that matters is drawn by the app itself, so it does not
/// depend on the accent chosen in System Settings nor on how a system control would draw it. Colour is kept for what
/// carries meaning: connection status, environment tags, engine badges, pending changes and diffs, errors and
/// destructive actions, the teal "referenced by" mark, and typed values (`ValueColors`).
///
/// Buttons: the area's default action is the one coloured button (`Palette.action`, a fixed blue, not the system accent,
/// so it is the same in a background window and readable with any accent); every other push button a soft grey fill
/// without an outline; icon-only buttons a bare glyph with a band under the pointer. Focus rings are the system's.
///
/// Public API only: segmented choices are `SegmentedPicker`, primary buttons `PrimaryButtonStyle`, selected rows of
/// our own tables `NeutralRowView`, the sidebar draws its own selection band. Standard controls that take the system
/// accent and cannot be restyled by public API (checkboxes, switches, focus rings, text selection, the native
/// selection of the other lists, system panels) keep it.
enum Palette {
    /// Glyphs: sidebar and toolbar icons, tab icons, close crosses.
    static var icon: NSColor { .secondaryLabelColor }
    /// Text, including the active / selected item that other apps draw in the accent.
    static var text: NSColor { .labelColor }
    /// The neutral tint of every root (`.tint`, for the controls that honour it) and of the app's own marks.
    static var tint: NSColor { dynamic(0x3A3A3C, 0x636366) }
    /// The sidebar's small glyph buttons and marks (filter, +, the current connection's dot): `tint` in light mode,
    /// lighter in dark mode, where `tint` on the sidebar's panel was about 2:1.
    static var sidebarGlyph: NSColor { dynamic(0x3A3A3C, 0xC2C2C7) }
    /// The placeholder and the magnifier of the sidebar's search field, at least 4.5:1 on it.
    static var searchPrompt: NSColor { dynamic(0x5C5C61, 0xB8B8BD) }
    /// The default action's fill (`PrimaryButtonStyle`), under the pointer and pressed (darker, in both appearances).
    /// White text on it is 6.2:1 (light) and 5.1:1 (dark) at least; the fill is 5.3:1 and 3.3:1 against the window.
    static let action = dynamic(0x0B5CC7, 0x2D6BD0)
    static let actionHover = dynamic(0x0A52B3, 0x285FC4)
    static let actionPressed = dynamic(0x08469A, 0x1F4F9F)
    /// Text on `action`.
    static var onAction: NSColor { .white }
    /// A selected row or item: the light grey band, with the item's own (primary) text. Explicit, not the system's
    /// selection colours, so it is the same in a key and a background window.
    static var selection: NSColor { dynamic(0xDCDCDE, 0x46464A) }
    /// The selected tab: a band lighter than the selection, with primary text; hovering an unselected tab.
    static var selectedTab: NSColor { dynamic(0xE4E4E6, 0x3E3E42) }
    static var hoverTab: NSColor { dynamic(0xEEEEF0, 0x323236) }
    /// Segmented choices: the track, and the selected segment (its text is `text`).
    static var segmentTrack: NSColor { dynamic(0xE8E8EA, 0x2E2E31) }
    static var segmentSelected: NSColor { dynamic(0xFFFFFF, 0x636366) }
    /// An unselected segment under the pointer, and pressed.
    static let segmentHover = dynamic(0xDCDCDF, 0x3A3A3D)
    static let segmentPressed = dynamic(0xCFCFD3, 0x46464A)

    /// A colour for the light and the dark appearance.
    static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { a in isDark(a) ? .hexColor(dark) : .hexColor(light) }
    }

    static func isDark(_ a: NSAppearance) -> Bool {
        a.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua]) != nil
    }
}

/// The colours of values, the same in the Tree and the Table (and every grid); JSON and code have `JSONColors`. Strings are the primary
/// text colour (red reads as an error); the other types get calm, distinct colours. Each one is at least 4.5:1 on
/// the plain and striped rows, on the selection band and on the pending / deleted / inserted fills, light and dark
/// (checked by the self-test).
enum ValueColors {
    enum Kind: CaseIterable { case string, number, bool, null, objectId, date, key, other }

    static func ns(_ k: Kind) -> NSColor {
        switch k {
        case .string, .other: return .labelColor
        case .number: return Palette.dynamic(0x1A55B0, 0x86B8F4)
        case .bool: return Palette.dynamic(0x6B3FA0, 0xC9B3FF)
        case .null: return Palette.dynamic(0x5B5B60, 0xB4B4BA)
        case .objectId: return Palette.dynamic(0x0B6B66, 0x66CCC3)
        case .date: return Palette.dynamic(0x8A5300, 0xE6B868)
        case .key: return Palette.dynamic(0x45576A, 0xAEBCCB)
        }
    }

    static func color(_ k: Kind) -> Color { Color(nsColor: ns(k)) }

    /// A value changed and not saved yet, a row or document to be deleted, a row to be inserted: opaque fills, so
    /// the text on them has a known contrast.
    static var pendingFill: NSColor { Palette.dynamic(0xFFF0B3, 0x37311A) }
    static var deletedFill: NSColor { Palette.dynamic(0xFBDDDB, 0x3F2424) }
    static var insertedFill: NSColor { Palette.dynamic(0xDDF2E1, 0x1B3422) }
    /// The backgrounds the self-test checks every colour against (besides the fills above).
    static let lightBackgrounds: [UInt32] = [0xFFFFFF, 0xF4F5F5, 0xDCDCDE]
    static let darkBackgrounds: [UInt32] = [0x1E1E1E, 0x262626, 0x46464A]
}

/// A state drawn without a pointer: the `buttons` screenshot scene sets it to show every style under the pointer and
/// pressed. Nil (always, outside that scene): the state comes from the pointer and the button.
enum ButtonLook: Sendable { case hover, pressed }

extension EnvironmentValues {
    @Entry var forcedButtonLook: ButtonLook? = nil
    /// Set by `iconControl`: the button shows only a glyph, which the push-button style draws bare.
    @Entry var iconOnlyButton: Bool = false
    /// Set by `chromeSurface()`: the view is on the chrome surface, where push buttons and the filter pop-ups are drawn
    /// as keys (`SecondaryButtonStyle.keyFill`, a hairline edge) instead of the grey fill, which would sink into it.
    @Entry var onChromeSurface: Bool = false
    /// Settings › Appearance › Liquid Glass › Glass panels, handed down from the main window's columns: `chromeSurface()`
    /// then draws a band as a floating glass panel.
    @Entry var liquidGlass: Bool = false
    /// Set by `chromeSurface()` when the band is a glass panel: push buttons and the filter pop-ups are quiet
    /// translucent keys there (an opaque key would be a hole in the glass).
    @Entry var onGlass: Bool = false
}

extension View {
    /// The chrome surface (`Theme.chromeSurface`) behind the view, full width; the hairline where it meets the content
    /// is the `Divider` each band already has. It stays within the view: a colour reaches into the safe areas by
    /// default, and a tab's header would then paint over the tab strip above it.
    func chromeSurface() -> some View { modifier(ChromeSurfaceModifier()) }

    /// The hairline between a band and the content: not drawn where the bands are glass panels, which float clear
    /// of the content and need no line.
    func bandDivider() -> some View { modifier(BandDividerModifier()) }

    /// A band that is plain content without Liquid Glass (the state bars of the queue board and of a queue) and a
    /// glass panel like the others with it. Unlike `chromeSurface()`, it changes nothing while glass is off.
    func glassBand() -> some View { modifier(GlassBandModifier()) }

    /// With Liquid Glass on, the view cut at the glass panel `chromeSurface()` draws behind it (for what scrolls).
    func glassClip() -> some View { modifier(GlassClipModifier()) }
}

private struct GlassBandModifier: ViewModifier {
    @Environment(\.liquidGlass) private var glass
    func body(content: Content) -> some View {
        if glass { content.glassClip().chromeSurface() } else { content }
    }
}

/// `chromeSurface()`: the flat chrome surface, or with Liquid Glass on a floating glass panel a few points inside the
/// band's own frame. The panel is drawn behind the band, so the band keeps its size and nothing in it moves.
private struct ChromeSurfaceModifier: ViewModifier {
    @Environment(\.liquidGlass) private var glass
    func body(content: Content) -> some View {
        if glass {
            content.environment(\.onChromeSurface, true).environment(\.onGlass, true)
                .background {
                    Color.clear.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                }
        } else {
            content.background(Theme.chromeSurface, ignoresSafeAreaEdges: []).environment(\.onChromeSurface, true)
        }
    }
}

/// `glassClip()`: with Liquid Glass on, what scrolls in a band is cut at the band's glass panel, which stands a few
/// points inside the band's frame (`chromeSurface()`), so tabs scrolled to an end do not run past the panel's edges.
private struct GlassClipModifier: ViewModifier {
    @Environment(\.liquidGlass) private var glass
    func body(content: Content) -> some View {
        if glass {
            content.mask { RoundedRectangle(cornerRadius: 12, style: .continuous).padding(.horizontal, 6).padding(.vertical, 3) }
        } else {
            content
        }
    }
}

private struct BandDividerModifier: ViewModifier {
    @Environment(\.liquidGlass) private var glass
    func body(content: Content) -> some View { content.opacity(glass ? 0 : 1) }
}

/// The primary button, drawn by the app: the area's default action, the one coloured button (`Palette.action`) with
/// white text, the same in a key or a background window and with any system accent (the system's prominent button
/// follows the accent and turns hollow in a background window). Darker under the pointer, darker still pressed. Disabled it takes the neutral disabled look of every push button, so it never passes for an
/// enabled one.
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { PushButtonBody(configuration: configuration, primary: true) }
}

/// Every other push button (Close, Cancel, Discard All…, Review…), drawn by the app instead of the system's bordered
/// style, whose look depends on the window being key and on the tint. Enabled: a soft opaque grey fill without an
/// outline and primary text (destructive ones red), at least 4.5:1 in every state, light and dark; darker under the
/// pointer and pressed in light mode, lighter under the pointer and darker pressed in dark mode; on the chrome surface a
/// key instead (`keyFill`, below). Icon-only buttons (`iconControl`): a bare glyph, with the fill only under the pointer or pressed. Disabled:
/// a fainter fill and grey text, clearly different (checked by the self-test). Set once at the roots of the windows;
/// buttons that ask for `.borderless`, `.plain` or the primary style keep theirs.
struct SecondaryButtonStyle: ButtonStyle {
    static let fill = Palette.dynamic(0xE8E8EB, 0x3A3A3D)
    static let hoverFill = Palette.dynamic(0xDDDDE1, 0x444448)
    static let pressedFill = Palette.dynamic(0xD0D0D5, 0x2E2E31)
    static let text = Palette.dynamic(0x1D1D1F, 0xF2F2F4)
    static let destructiveText = Palette.dynamic(0xA3221B, 0xFF9A91)
    static let disabledFill = Palette.dynamic(0xF3F3F5, 0x2A2A2C)
    /// On the chrome surface, a push button or filter pop-up is a key raised off it: white (dark: a step lighter than
    /// the surface) with a hairline edge and a faint shadow; darker under the pointer and darker still pressed in light
    /// mode, lighter under the pointer and darker (still above the surface) pressed in dark mode. Disabled: the surface's
    /// own colour inside the hairline, with the disabled text, so it reads as a slot, not a key.
    static let keyFill = Palette.dynamic(0xFFFFFF, 0x3A3A3D)
    static let keyPressedFill = Palette.dynamic(0xE4E4E8, 0x303033)
    static let keyEdge = Palette.dynamic(0xD2D2D7, 0x505054)
    static let disabledText = Palette.dynamic(0xA1A1A6, 0x6E6E73)
    /// Icon-only: the glyph, its band under the pointer and pressed, and the disabled glyph (no band).
    static let glyph = Palette.dynamic(0x55555A, 0xB8B8BE)
    static let glyphHover = Palette.dynamic(0xE8E8EB, 0x3A3A3D)
    static let glyphPressed = Palette.dynamic(0xD9D9DE, 0x48484C)
    static let glyphDisabled = Palette.dynamic(0xBDBDC2, 0x58585D)

    func makeBody(configuration: Configuration) -> some View { PushButtonBody(configuration: configuration, primary: false) }

    /// The fill of a push button or a filter pop-up that is not icon-only, on the chrome surface (a key) or elsewhere.
    static func fill(onChrome: Bool, enabled: Bool, pressed: Bool, hover: Bool) -> NSColor {
        if !enabled { return onChrome ? Theme.nsChromeSurface : disabledFill }
        // A key does not change under the pointer: only a press darkens it.
        if onChrome { return pressed ? keyPressedFill : keyFill }
        return pressed ? pressedFill : hover ? hoverFill : fill
    }
}

extension View {
    /// The background of a push button or filter pop-up: its fill, and on the chrome surface the key's hairline edge,
    /// with the faint shadow of a selected segment while it is enabled and not pressed.
    func pushFill(_ fill: NSColor, radius: CGFloat, onChrome: Bool, raised: Bool, glass: GlassKey? = nil) -> some View {
        background {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            if let glass {
                // On a glass panel: a translucent key in the text's own colour, so the glass shows through it.
                shape.fill(Color.primary.opacity(glass.opacity))
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
            } else if onChrome {
                shape.fill(Color(nsColor: fill))
                    .overlay(shape.strokeBorder(Color(nsColor: SecondaryButtonStyle.keyEdge), lineWidth: 0.5))
                    .shadow(color: .black.opacity(raised ? 0.08 : 0), radius: 0.5, y: 0.5)
            } else {
                shape.fill(Color(nsColor: fill))
            }
        }
    }
}

/// A key on a glass panel: how much of the text's colour its fill takes.
enum GlassKey {
    case rest, hover, pressed, disabled
    var opacity: Double { switch self { case .rest: 0.09; case .hover: 0.14; case .pressed: 0.20; case .disabled: 0.04 } }
    init(enabled: Bool, pressed: Bool, hover: Bool) { self = !enabled ? .disabled : pressed ? .pressed : hover ? .hover : .rest }
}

/// The drawing both push-button styles share. No focus ring of its own: macOS draws its ring around the button when
/// keyboard navigation is on, as for any control (one ring, the system's).
private struct PushButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let primary: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var controlSize
    @Environment(\.iconOnlyButton) private var iconOnly
    @Environment(\.forcedButtonLook) private var forced
    @Environment(\.onChromeSurface) private var onChrome
    @Environment(\.onGlass) private var onGlass
    @State private var hovering = false

    var body: some View {
        typealias S = SecondaryButtonStyle
        let small = controlSize == .small || controlSize == .mini
        let icon = iconOnly && !primary
        let pressed = enabled && (configuration.isPressed || forced == .pressed)
        let hover = enabled && (hovering || forced == .hover)
        let fill: NSColor, text: NSColor
        if !enabled {
            fill = icon ? .clear : S.fill(onChrome: onChrome, enabled: false, pressed: false, hover: false)
            text = icon ? S.glyphDisabled : S.disabledText
        } else if primary {
            fill = pressed ? Palette.actionPressed : hover ? Palette.actionHover : Palette.action
            text = Palette.onAction
        } else if icon {
            fill = pressed ? S.glyphPressed : hover ? S.glyphHover : .clear
            text = S.glyph
        } else {
            fill = S.fill(onChrome: onChrome, enabled: true, pressed: pressed, hover: hover)
            text = configuration.role == .destructive ? S.destructiveText : S.text
        }
        return configuration.label
            .font(.system(size: small ? 11 : 13, weight: primary ? .medium : .regular))
            .foregroundStyle(Color(nsColor: text))
            .lineLimit(1)
            .padding(.horizontal, icon ? (small ? 5 : 7) : (small ? 8 : 12))
            .frame(minWidth: icon ? (small ? 22 : 26) : nil, minHeight: small ? 20 : 24)
            .pushFill(fill, radius: small ? 5 : 7, onChrome: onChrome && !icon && (!primary || !enabled), raised: enabled && !pressed,
                      glass: onGlass && !icon && (!primary || !enabled) ? GlassKey(enabled: enabled, pressed: pressed, hover: hover) : nil)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// A primary button with a menu of other ways to do it, as one control (a split button): one rounded shape in the
/// primary colours (`PrimaryButtonStyle`'s), the label on the left, a thin divider, and a chevron on the right that
/// opens the menu. Each part darkens on its own under the pointer and when pressed. Drawn by the app, as every push
/// button, not with AppKit's split button, whose look follows the system's tint and the window being key.
struct SplitActionButton<Label: View, Items: View>: View {
    let action: () -> Void
    let menuLabel: String
    @ViewBuilder let label: () -> Label
    @ViewBuilder let items: () -> Items
    @Environment(\.isEnabled) private var enabled
    @State private var menuHover = false

    init(action: @escaping () -> Void, menuLabel: String, @ViewBuilder label: @escaping () -> Label, @ViewBuilder items: @escaping () -> Items) {
        self.action = action
        self.menuLabel = menuLabel
        self.label = label
        self.items = items
    }

    private var text: Color { Color(nsColor: enabled ? Palette.onAction : SecondaryButtonStyle.disabledText) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 0) {
            Button(action: action, label: label)
                .buttonStyle(SplitPartStyle())
            Rectangle().fill(text.opacity(0.35)).frame(width: 1).padding(.vertical, 5)
            Menu(content: items) {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(text)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .padding(.horizontal, 8)
            .frame(minHeight: 24, maxHeight: .infinity)
            .background(enabled && menuHover ? Color(nsColor: Palette.actionHover) : .clear)
            .contentShape(Rectangle())
            .onHover { menuHover = $0 }
            .accessibilityLabel(Text(verbatim: menuLabel))
            .help(menuLabel)
        }
        .fixedSize()
        .background(Color(nsColor: enabled ? Palette.action : SecondaryButtonStyle.fill(onChrome: false, enabled: false, pressed: false, hover: false)), in: shape)
        .clipShape(shape)
    }
}

/// The button part of `SplitActionButton`: the label in the primary colours, darker under the pointer and pressed.
private struct SplitPartStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { SplitPartBody(configuration: configuration) }

    struct SplitPartBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        var body: some View {
            let fill: Color = !enabled ? .clear : configuration.isPressed ? Color(nsColor: Palette.actionPressed)
                : hovering ? Color(nsColor: Palette.actionHover) : .clear
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(nsColor: enabled ? Palette.onAction : SecondaryButtonStyle.disabledText))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minHeight: 24)
                .background(fill)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

/// The row view of Niu's own tables and outlines (the document tree, the data grid): the selection is the
/// grey band of `Palette.selection` drawn by this class, and the row never takes the emphasised style, so the cells
/// keep their own text colours, focused or not, whatever the system accent. Only this subclass is changed; AppKit's
/// and SwiftUI's own row views are left as they are.
class NeutralRowView: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        Palette.selection.setFill()
        bounds.fill()
    }
}

extension Color {
    static var paletteIcon: Color { Color(nsColor: Palette.icon) }
    static var paletteText: Color { Color(nsColor: Palette.text) }
    static var paletteTint: Color { Color(nsColor: Palette.tint) }
    static var paletteSelection: Color { Color(nsColor: Palette.selection) }
    static var paletteSelectedTab: Color { Color(nsColor: Palette.selectedTab) }
    static var paletteHoverTab: Color { Color(nsColor: Palette.hoverTab) }
}


// MARK: - The mark

/// The app's mark: the app's own icon as the system draws it (from Resources/AppIcon.icon, compiled into the bundle by
/// build-app.sh), so it follows the real icon in light, dark and tinted appearances. The system's icon has its tile
/// inside a margin (824 of 1024 px): it is drawn larger so the tile is `size`.
struct AppMark: View {
    var size: CGFloat

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: size * 1024 / 824, height: size * 1024 / 824)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension NSColor {
    /// A colour from 0xRRGGBB, in sRGB.
    static func hexColor(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

// MARK: - Liquid Glass

extension View {
    func glassCard(cornerRadius: CGFloat) -> some View {
        glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
    }

    @ViewBuilder
    /// A tab of the strip: the selected one a solid band with a hairline edge, an unselected one under the pointer a
    /// fainter band, the others the bar itself (Palette, the same in a key or a background window).
    func tabChip(active: Bool, hovering: Bool = false) -> some View {
        background(active ? Color.paletteSelectedTab : hovering ? Color.paletteHoverTab : Color.clear, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(active ? 0.14 : 0.06), lineWidth: 0.5))
    }

    /// The area's one primary button (Find, Save Changes, Apply All): `PrimaryButtonStyle`.
    func primaryButton() -> some View { buttonStyle(PrimaryButtonStyle()) }

    /// A pop-up that shows a value (a menu-style Picker, or a borderless Menu whose label is the current choice): its
    /// title in the label colour. macOS draws the title of such a pop-up in the tint while its window is key (a
    /// background window draws it in the label colour), and the neutral tint every root gets (`appChrome`) is too faint
    /// for text: #636366 on the dark card, #3A3A3C in light.
    func valuePopUp() -> some View { tint(Color.primary) }

    /// A sheet's or a form's default button: Return triggers it, and it is drawn as the primary button.
    func primaryAction() -> some View { keyboardShortcut(.defaultAction).buttonStyle(PrimaryButtonStyle()) }

    /// What the root of every window, sheet and popover gets: the interface language, the neutral tint and the app's
    /// push-button style. A sheet or popover does not take these from the view that presents it (its buttons came
    /// out as the system's, dim grey in dark mode), so each one is presented through `appSheet` / `appPopover`.
    func appChrome() -> some View {
        environment(\.locale, Localization.locale)
            .tint(Color.paletteTint)   // neutral chrome (Palette)
            .buttonStyle(SecondaryButtonStyle())   // every push button that does not ask for another style
    }

    /// `sheet(item:)` with the app's chrome on its content (see `appChrome`).
    func appSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        sheet(item: item) { content($0).appChrome() }
    }

    /// `sheet(isPresented:)` with the app's chrome on its content.
    func appSheet<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented) { content().appChrome() }
    }

    /// `popover(isPresented:arrowEdge:)` with the app's chrome on its content.
    func appPopover<Content: View>(isPresented: Binding<Bool>, arrowEdge: Edge = .top, @ViewBuilder content: @escaping () -> Content) -> some View {
        popover(isPresented: isPresented, arrowEdge: arrowEdge) { content().appChrome() }
    }

    /// An icon-only control: `label` (localized) is the name VoiceOver reads instead of the symbol's, and the tooltip
    /// unless `help` gives a longer one (with the shortcut, say). A push button under it is drawn as a bare glyph
    /// (`SecondaryButtonStyle`); one that asks for `.borderless` or `.plain` keeps that.
    func iconControl(_ label: String, help: String? = nil) -> some View {
        self.help(help ?? label).accessibilityLabel(Text(verbatim: label)).environment(\.iconOnlyButton, true)
    }
}

// MARK: - Theme and language

enum AppTheme: String, CaseIterable {
    case system, light, dark

    @MainActor
    static func apply(_ name: String) {
        // Test aid: `--appearance dark|light` wins for this run.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count {
            NSApp.appearance = NSAppearance(named: args[i + 1] == "dark" ? .darkAqua : .aqua)
            return
        }
        switch AppTheme(rawValue: name) ?? .system {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

// MARK: - Shared pieces of the content area

/// The first rows of a tab: its name in large type, a line of context, and controls on the right.
struct TabHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    /// The controls' width as last laid out: the room the title leaves them.
    @State private var trailingWidth: CGFloat = 0
    static var titleStub: CGFloat { 48 }
    static var gap: CGFloat { 12 }

    var body: some View {
        // When the row is short of room the title gives way first (it truncates, down to a stub): the controls on the
        // right get their width before it, so they never overlap or run off the edge.
        // The controls are an overlay, and the title leaves them the width they took: a view's size is measured again on
        // every layout of the window (AppKit asks the hosting view for its minimum size, even for a scroll of the grid),
        // and in that pass the tab's `ViewThatFits` measured each of its choices, most of a grid scroll step and a third
        // of a row selection in a wide table (`table-perf`). An overlay is not part of its parent's size.
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                // Both can be selected and copied (a table's name is what one pastes into a query or a message).
                Text(verbatim: title).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            .frame(minWidth: Self.titleStub, alignment: .leading)
            Spacer(minLength: Self.gap)
            Color.clear.frame(width: trailingWidth, height: 1)
        }
        .frame(minHeight: 28)
        .overlay(alignment: .trailing) {
            HStack(spacing: 10) { trailing() }
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { trailingWidth = $0 }
                .padding(.leading, Self.titleStub + Self.gap)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
        .chromeSurface()
    }
}

/// The bar at the bottom of a pane: small bordered controls, secondary text.
struct BottomBar<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 8) { content() }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .chromeSurface()
    }
}

/// A notice above content (a saved change, a count): green tick, text, close.
struct NoticeBanner: View {
    let text: String
    var onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text(verbatim: text).font(.callout).textSelection(.enabled)
            Spacer()
            Button { onClose() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Dismiss"))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.green.opacity(0.08))
    }
}

func copyToPasteboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}
