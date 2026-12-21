import AppKit
import FalciotDates
import SwiftUI

/// The Row panel's fields are drawn cheaply (`FieldSummary`: SwiftUI text and shapes, no AppKit view), and only the
/// field the pointer rests on, the one being edited (focused, with typed text not staged, or with its list open) and
/// the one last clicked or reached with Tab have the real editor (`FieldEditor`: a text field, menus, buttons, the
/// code editor). With a real editor for every field (about 50 on a wide table), each field coming into view while the
/// panel scrolled added AppKit views to the window, and the window then went over every view it holds for the regions
/// it can be dragged by, in the frame (stack samples of the `window-perf` scene, on screen: half the scroll's frames
/// late, some by 100–400 ms).
@MainActor @Observable
final class RowPanelLive {
    /// The field the pointer rests on (after `rest`, never while the panel scrolls).
    private(set) var hovered: Int?
    /// The field last clicked, focused or reached with Tab: stays live until another one is.
    var pinned: Int?
    /// Fields with typed text not staged, and fields with their value list open.
    private(set) var drafts: Set<Int> = []
    private(set) var busy: Set<Int> = []
    /// What a field made live from its summary does first (consumed by its editor).
    private(set) var activation: (index: Int, kind: FieldActivation)?
    /// A field to bring into view and focus (`focusRequest` counts the requests).
    private(set) var focusTarget: (index: Int, text: Bool)?
    private(set) var focusRequest = 0

    @ObservationIgnored private var pending: Int?
    /// The last one made (the self-test drives a panel's fields through it, as clicks and the pointer do).
    @ObservationIgnored static weak var lastMade: RowPanelLive?
    init() { Self.lastMade = self }
    /// How long the pointer rests on a field before it gets its editor: a pointer crossing the panel makes none.
    static let rest: TimeInterval = 0.08

    func isLive(_ i: Int) -> Bool { i == hovered || i == pinned || drafts.contains(i) || busy.contains(i) }

    func hover(_ i: Int, inside: Bool) {
        guard inside else { if pending == i { pending = nil }; return }
        pending = i
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rest) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pending == i, self.hovered != i, !ScrollPerf.rowPanel.scrolling else { return }
                self.hovered = i
            }
        }
    }

    func setDraft(_ i: Int, _ on: Bool) {
        if on, !drafts.contains(i) { drafts.insert(i) } else if !on, drafts.contains(i) { drafts.remove(i) }
    }

    func setBusy(_ i: Int, _ on: Bool) {
        if on, !busy.contains(i) { busy.insert(i) } else if !on, busy.contains(i) { busy.remove(i) }
    }

    /// Makes field `i` live (a click on its summary, VoiceOver, Tab) and asks for it to be shown and, for a text,
    /// focused.
    func activate(_ i: Int, _ kind: FieldActivation) {
        pinned = i
        activation = kind == .look ? nil : (i, kind)
        focusTarget = (i, kind == .typeText || kind == .typeOverBadge)
        focusRequest += 1
    }

    func activationDone(_ i: Int) { if activation?.index == i { activation = nil } }

    /// Another row (or set of rows): no field is live.
    func reset() {
        hovered = nil; pinned = nil; pending = nil
        if !drafts.isEmpty { drafts = [] }
        if !busy.isEmpty { busy = [] }
        activation = nil
    }
}

/// What a field made live from its summary does first.
enum FieldActivation: Equatable {
    /// Nothing: the editor is shown.
    case look
    /// Its text field takes the focus.
    case typeText
    /// NULL or DEFAULT: typing a value in place of the badge.
    case typeOverBadge
    /// Its value list opens.
    case openChoices
}

/// A field's summary or, while it is live, its editor (`RowPanelLive`). The pointer resting on it makes it live.
struct LiveField<Summary: View, Editor: View>: View {
    let index: Int
    let live: RowPanelLive
    @ViewBuilder let summary: () -> Summary
    @ViewBuilder let editor: () -> Editor

    var body: some View {
        Group {
            if live.isLive(index) { editor() } else { summary() }
        }
        .onHover { live.hover(index, inside: $0) }
    }
}

/// A Row panel field drawn as its editor looks, without its controls: the name and type, the marks, and the value as
/// the text field, the NULL / DEFAULT badge, the value list's button or the code editor shows it, at the same height
/// (`FieldEditor.textCap`, `TallValueField.shownHeight`). A click makes the field live and does what the click would
/// have done there; VoiceOver reads it as a button with the field's name and value.
struct FieldSummary: View {
    let name: String
    let type: String
    let value: Cell
    var isDefault = false
    var mixed = false
    let editable: Bool
    var links: [GridMenuItem] = []
    /// The rows that reference this one through the column (the grid's "referenced by" mark).
    var incoming: [GridMenuItem] = []
    var choices: [ValueChoice]? = nil
    var isBoolean = false
    var hasMenu = false
    /// The value as a date (`DateHint`): a clock before the menu shows its card when the pointer rests on it.
    var moment: DateHint.Moment? = nil
    /// Show in Grid (the field's menu); nil: not offered (several rows shown).
    var showInGrid: (() -> Void)? = nil
    var heightKey: String? = nil
    let activate: (FieldActivation) -> Void

    var body: some View {
        let _ = MainStallWatch.count("row panel: field summary body")
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: name).font(.callout.weight(.medium))
                Text(verbatim: type).font(.caption).foregroundStyle(.tertiary)
                Spacer()
                FieldLinkMarks(outgoing: links, incoming: incoming)
                if let moment { DateHintMark(moment: moment) }
                if (editable && hasMenu) || showInGrid != nil {
                    FieldEditor.menuMark.frame(width: FieldEditor.menuWidth)
                }
            }
            .frame(height: FieldEditor.headerHeight)
            valueArea
        }
        .contentShape(Rectangle())
        .onTapGesture { activate(firstActivation) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(verbatim: spokenValue))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { activate(firstActivation) }
        .accessibilityActions {
            if realLinks.count == 1 { Button(L("Go to Referenced Row")) { realLinks[0].action() } }
            if realIncoming.count == 1 { Button(GridMark.incoming.label) { realIncoming[0].action() } }
        }
    }

    private var realLinks: [GridMenuItem] { FieldLinkMarks.real(links) }
    private var realIncoming: [GridMenuItem] { FieldLinkMarks.real(incoming) }

    private var hasChoices: Bool { (choices.map { !$0.isEmpty } ?? false) && editable }
    private var showsBadge: Bool { !hasChoices && (isDefault || value == nil) && !mixed }
    private var isTall: Bool { !hasChoices && !showsBadge && !mixed && TallValueField.wants(type: type, value: value) }

    private var firstActivation: FieldActivation {
        guard editable else { return .look }
        if hasChoices { return isBoolean ? .look : .openChoices }
        if showsBadge { return .typeOverBadge }
        return isTall ? .look : .typeText
    }

    private var spokenValue: String { Self.spoken(value: value, isDefault: isDefault, mixed: mixed, isBoolean: isBoolean) }

    /// What VoiceOver reads as a field's value: the value, NULL, DEFAULT, "empty string" or "Multiple values".
    static func spoken(value: Cell, isDefault: Bool, mixed: Bool, isBoolean: Bool) -> String {
        if mixed { return L("Multiple values") }
        if isDefault { return "DEFAULT" }
        guard let v = value else { return "NULL" }
        if isBoolean { return BoolColumn.display(v) ?? v }
        return v.isEmpty ? L("empty string") : v
    }

    @ViewBuilder private var valueArea: some View {
        if hasChoices {
            FieldEditor.choiceLabel(title: FieldEditor.choiceTitle(value: value, isDefault: isDefault, mixed: mixed, isBoolean: isBoolean),
                                    value: value, isDefault: isDefault, mixed: mixed)
        } else if showsBadge {
            SpecialValueBadge(kind: isDefault ? .defaultValue : .null)
        } else if isTall {
            TallValueSummary(text: value ?? "", json: TallValueField.isJSON(type: type, value: value), heightKey: heightKey, column: name)
        } else {
            textBox
        }
    }

    private var textBox: some View { Self.textBox(value: value, mixed: mixed, editable: editable) }

    /// The rounded text field's look: the text in the code font with the field's insets, up to the field's 8 lines.
    /// `selectable`: the text can be selected and copied (a read-only field's editor, `FieldEditor`, shows this).
    static func textBox(value: Cell, mixed: Bool, editable: Bool, selectable: Bool = false) -> some View {
        let v = value ?? ""
        let prompt = mixed ? L("Multiple values") : (value == "" ? L("empty string") : "")
        let empty = mixed || v.isEmpty
        let colour: Color = empty ? Color(nsColor: .placeholderTextColor) : (editable ? .primary : Color(nsColor: .disabledControlTextColor))
        return Text(verbatim: empty ? (prompt.isEmpty ? " " : prompt) : v)
            .font(Theme.tableMono)
            .foregroundStyle(colour)
            .modifier(SelectableText(on: selectable && !empty))
            .lineLimit(8)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 5).padding(.vertical, 4)
            .frame(maxHeight: FieldEditor.textCap, alignment: .top)
            .clipped()
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.18)))
    }
}

/// `textSelection(.enabled)` when `on` (the modifier takes a type, not a Bool).
struct SelectableText: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.textSelection(.enabled) } else { content }
    }
}

/// A tall field (JSON, long text) as the code editor shows it: coloured as it colours JSON, at the height the editor
/// takes (`TallValueField.shownHeight`), the bar of a JSON field and the grip kept in their places.
struct TallValueSummary: View {
    let text: String
    let json: Bool
    let heightKey: String?
    let column: String
    /// The text drawn: enough to fill the tallest field (the editor scrolls the rest).
    static let shownLimit = 8000

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if json { Color.clear.frame(height: TallValueField.barHeight) }
            TallValueText(string: Self.attributed(text, json: json))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 6 + 5).padding(.vertical, 6)
                .frame(height: TallValueField.shownHeight(text: text, heightKey: heightKey, column: column), alignment: .top)
                .clipped()
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.18)))
            Capsule().fill(Color.primary.opacity(0.15)).frame(width: 34, height: 4)
                .frame(maxWidth: .infinity).frame(height: 8)
        }
    }

    /// The text as drawn, coloured as JSON when it is; kept for the rows seen last (its colours are dynamic, so one
    /// string serves both appearances).
    static func attributed(_ text: String, json: Bool) -> NSAttributedString {
        let shown = text.utf16.count > shownLimit ? String(text.prefix(shownLimit)) : text
        let key = ((json ? "j" : "t") + shown) as NSString
        if let s = cache.object(forKey: key) { return s }
        let s = NSMutableAttributedString(string: shown, attributes: [.font: Theme.nsTableMono, .foregroundColor: NSColor.labelColor])
        if json {
            for sp in JSONHighlight.spans(shown) where NSMaxRange(sp.range) <= s.length {
                s.addAttribute(.foregroundColor, value: JSONColors.color(sp.kind), range: sp.range)
            }
        }
        cache.setObject(s, forKey: key)
        return s
    }

    private static let cache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 400
        return c
    }()
}

/// A tall field's text drawn by AppKit. As SwiftUI's `Text` it was resolved again, run by coloured run, each time a
/// row was selected: most of a selection's time in a table of JSON columns (`table-perf`, "selecting a row with the
/// panel open"). Clicks pass through to the field around it.
struct TallValueText: NSViewRepresentable {
    let string: NSAttributedString

    func makeNSView(context: Context) -> TallTextView { TallTextView() }
    func updateNSView(_ v: TallTextView, context: Context) { v.string = string }
}

final class TallTextView: NSView {
    var string: NSAttributedString? {
        didSet { if string !== oldValue { needsDisplay = true } }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        // Laid out only as far as the field's height: the lines below it are not drawn.
        string?.draw(with: bounds, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// `focused(_:equals:)` when there is a binding to focus with.
struct OptionalFocus: ViewModifier {
    let focus: FocusState<Int?>.Binding?
    let index: Int
    func body(content: Content) -> some View {
        if let focus { content.focused(focus, equals: index) } else { content }
    }
}

/// Where the Row panel's fields were scrolled to (`TableTabModel.rowPanelScroll`): the row by its identity, the
/// search it was filtered by, and the vertical position.
struct RowPanelScroll: Equatable {
    var row: UUID
    var search: String
    var y: CGFloat
}

/// Put in a scroll view's content: reports the scroll view's vertical position at every move (`onMove`), and puts
/// `restoreY` back once when it first finds the scroll view. The watching is attached to the scroll view itself
/// (`Watcher`), so it goes on while a lazy stack has taken this view out, and ends with the scroll view.
struct ScrollPositionTap: NSViewRepresentable {
    var restoreY: CGFloat?
    let onMove: @MainActor (CGFloat) -> Void

    func makeNSView(context: Context) -> TapView {
        let v = TapView()
        v.restoreY = restoreY
        v.onMove = onMove
        return v
    }

    func updateNSView(_ v: TapView, context: Context) {
        v.onMove = onMove
        v.watcher?.onMove = onMove
    }

    /// Watches one scroll view's clip view for moves while the scroll view is in a window.
    @MainActor
    final class Watcher: NSObject {
        weak var scroll: NSScrollView?
        var onMove: (@MainActor (CGFloat) -> Void)?
        /// Moves while a position is being put back are not the person's.
        var restoring = false
        private static var key: UInt8 = 0

        /// The scroll view's watcher, made the first time.
        static func of(_ s: NSScrollView) -> Watcher {
            if let w = objc_getAssociatedObject(s, &key) as? Watcher { return w }
            let w = Watcher()
            w.scroll = s
            s.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(w, selector: #selector(moved(_:)), name: NSView.boundsDidChangeNotification, object: s.contentView)
            objc_setAssociatedObject(s, &key, w, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return w
        }

        @objc private func moved(_ n: Notification) {
            guard !restoring, let s = scroll, s.window != nil, s.frame.height > 0 else { return }
            onMove?(s.contentView.bounds.minY + s.contentView.contentInsets.top)
        }

        /// Scrolls to `y` (clamped), trying again for a few run-loop turns while the lazy content is still growing to
        /// reach it.
        func restore(_ y: CGFloat, tries: Int = 8) {
            guard let s = scroll else { return }
            restoring = true
            let clip = s.contentView
            let target = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: y - clip.contentInsets.top), size: clip.bounds.size)).origin
            clip.scroll(to: target)
            s.reflectScrolledClipView(clip)
            let reached = abs(clip.bounds.minY + clip.contentInsets.top - y) < 1
            if reached || tries <= 1 {
                restoring = false
                return
            }
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.restore(y, tries: tries - 1) } }
        }
    }

    final class TapView: NSView {
        var restoreY: CGFloat?
        var onMove: (@MainActor (CGFloat) -> Void)?
        private(set) weak var watcher: Watcher?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let s = enclosingScrollView else { return }
            let w = Watcher.of(s)
            w.onMove = onMove
            watcher = w
            if let y = restoreY {
                restoreY = nil
                // After this layout pass: the content has its height then.
                DispatchQueue.main.async { MainActor.assumeIsolated { w.restore(y) } }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }
}

/// A Row panel field's link marks, the grid's own (`GridMark`): the teal "referenced by" mark when rows of other tables
/// point at the value, then the grey foreign-key arrow when the value points at a row, just left of the field's value
/// menu, the same in the field's summary and its editor. One place to go: a click goes there; several: the grid's menu
/// (incoming ones under "Referenced by"). Tooltip and accessibility label as in the grid (the tooltip also names the
/// place when there is one). The items are the grid's for that cell (`TableTabModel.linkItems`): none for NULL, and
/// no "referenced by" on a new row.
/// A clock beside a Row panel field whose value is a date: the pointer resting on the clock (only there) shows the
/// date's card (`DateHintPanel`) under it, as on the grid's cell. Its place is the clock's own SwiftUI frame.
struct DateHintMark: View {
    let moment: DateHint.Moment
    @State private var spot = DateHintSpot()

    var body: some View {
        Image(systemName: "clock")
            .foregroundStyle(.secondary)
            .frame(width: FieldEditor.menuWidth, height: FieldEditor.headerHeight)
            .contentShape(Rectangle())
            .background(WindowTap { spot.window = $0 })
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { f in
                let first = spot.frame == nil
                spot.frame = f
                // The Row panel swaps a field's summary for its editor under the pointer: no hover comes then.
                if first { DispatchQueue.main.async { spot.enterIfInside(moment) } }
            }
            .onHover { inside in if inside { spot.enter(moment) } else { spot.leave() } }
            .onDisappear { spot.leave() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: DateHint.ago(moment.ms)))
    }
}

/// Where a `DateHintMark` is on screen, and the owner its card is shown for.
@MainActor
final class DateHintSpot {
    weak var window: NSWindow?
    /// The clock's frame in the window's content (SwiftUI's global space: from the top left).
    var frame: CGRect?

    var screenRect: NSRect? {
        guard let window, let content = window.contentView, let f = frame, f.width > 0 else { return nil }
        let y = content.isFlipped ? f.minY : content.bounds.height - f.maxY
        return window.convertToScreen(content.convert(NSRect(x: f.minX, y: y, width: f.width, height: f.height), to: nil))
    }

    func enter(_ moment: DateHint.Moment) {
        guard let r = screenRect else { return }
        DateHintPanel.shared.enter(self, moment, at: r)
    }

    func enterIfInside(_ moment: DateHint.Moment) {
        if let r = screenRect, r.contains(NSEvent.mouseLocation) { enter(moment) }
    }

    func leave() { DateHintPanel.shared.leave(self) }
}

/// Hands the window a SwiftUI view is in to `found`, once it is in one.
private struct WindowTap: NSViewRepresentable {
    let found: (NSWindow) -> Void

    final class TapView: NSView {
        var found: ((NSWindow) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found?(window) }
        }
    }

    func makeNSView(context: Context) -> TapView {
        let v = TapView()
        v.found = found
        return v
    }

    func updateNSView(_ v: TapView, context: Context) {
        v.found = found
        if let w = v.window { found(w) }
    }
}

struct FieldLinkMarks: View {
    let outgoing: [GridMenuItem]
    let incoming: [GridMenuItem]

    /// The items that go somewhere (no section title, no separator).
    static func real(_ items: [GridMenuItem]) -> [GridMenuItem] { items.filter { !$0.isHeader && !$0.title.isEmpty } }

    /// The marks shown, left to right.
    static func shown(outgoing: [GridMenuItem], incoming: [GridMenuItem]) -> [GridMark] {
        (real(incoming).isEmpty ? [] : [.incoming]) + (real(outgoing).isEmpty ? [] : [.out])
    }

    var body: some View {
        mark(.incoming, incoming)
        mark(.out, outgoing)
    }

    @ViewBuilder private func mark(_ m: GridMark, _ items: [GridMenuItem]) -> some View {
        let go = Self.real(items)
        if go.count == 1 {
            Button { go[0].action() } label: { image(m) }
                .buttonStyle(.borderless)
                .background(FieldLinkMarkAnchor(mark: m))
                .iconControl(m.label, help: m.label + "\n" + go[0].title)
        } else if go.count > 1 {
            // A button that pops the menu up (a SwiftUI Menu draws its label as a template: the teal would be lost).
            Button { Self.popUp(items) } label: { image(m) }
                .buttonStyle(.borderless)
                .background(FieldLinkMarkAnchor(mark: m))
                .iconControl(m.label)
        }
    }

    /// A menu of `items` under the pointer: the grid's link menu (section titles, separators, places), or a field's
    /// value menu (`FieldEditor`).
    static func popUp(_ items: [GridMenuItem]) {
        let menu = NSMenu()
        for g in items {
            if g.title.isEmpty { menu.addItem(.separator()); continue }
            let i = NSMenuItem(title: g.title, action: g.isHeader ? nil : #selector(FieldLinkMenuTarget.run(_:)), keyEquivalent: "")
            i.isEnabled = !g.isHeader
            if !g.isHeader { i.target = FieldLinkMenuTarget.shared; i.representedObject = MenuAction(g.action) }
            if let s = g.subtitle, !s.isEmpty { i.subtitle = s }
            menu.addItem(i)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private func image(_ m: GridMark) -> some View {
        Image(systemName: m == .out ? GridCell.outSymbol : GridCell.inSymbol)
            .foregroundStyle(m == .out ? Color.paletteIcon : Color(nsColor: GridMark.incoming.tint))
    }
}

/// An empty AppKit view behind a field's link mark that says which mark it is: UI checks find the marks by it (SwiftUI
/// buttons are not AppKit views). Draws nothing, takes no clicks, hidden from accessibility.
final class FieldLinkMarkAnchorView: NSView {
    var mark: GridMark = .out
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

private struct FieldLinkMarkAnchor: NSViewRepresentable {
    let mark: GridMark
    func makeNSView(context: Context) -> FieldLinkMarkAnchorView { FieldLinkMarkAnchorView() }
    func updateNSView(_ v: FieldLinkMarkAnchorView, context: Context) { v.mark = mark }
}

/// Runs a Row panel link menu's item (`FieldLinkMarks`).
final class FieldLinkMenuTarget: NSObject {
    @MainActor static let shared = FieldLinkMenuTarget()
    @MainActor @objc func run(_ sender: NSMenuItem) { (sender.representedObject as? MenuAction)?.run() }
}
