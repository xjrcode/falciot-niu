import AppKit

/// The SQL editor's text view, with completion as you type.
///
/// Not NSTextView's own completion (`complete(_:)` and its list): that list runs a nested event loop while it is open,
/// so the main queue waits until it closes (seen in a sample of the app: `-[NSTextViewCompletionController
/// displayCompletions:…]` inside `nextEventMatchingMask`). Query results, the query log and every MCP request (which
/// reads its settings on the main actor) would stop while the list is on screen. And when it closes for any reason
/// but Return or Tab it puts the highlighted candidate into the text. So the list here is a small child window of the
/// editor's window that never takes the focus; the keys stay with the text view, which steers the list.
///
/// Typing a letter, a digit, `_` or `.` (and `$` in MongoDB, and a space before a value whose candidates are known)
/// opens it when there is something to offer; typing on narrows it. ↑ ↓ (and
/// page keys) move in it; Return or Tab put the highlighted candidate in, and so does a click; Esc closes it; ⌃Space, or
/// F5 (AppKit's `complete:` key), opens it by hand. Nothing else ever changes the text: the list never inserts on its
/// own. ⌃Space is also macOS's default shortcut for switching input sources; where that is on, F5 is the way.
final class CompletingTextView: NSTextView {
    var completer: ((String, Int) -> SQLCompletion.Result?)?
    private let popup = CompletionPopup()
    private var current: SQLCompletion.Result?
    private var changing = false
    private var typing = false
    /// For checks: how many times the list opened.
    private(set) var autoOpened = 0

    var listOpen: Bool { popup.isVisible }
    /// For checks: the candidates on screen and the highlighted one.
    var listItems: [SQLCompletion.Suggestion] { popup.isVisible ? popup.items : [] }
    var listSelection: Int { popup.selected }
    var listWindow: NSWindow? { popup.isVisible ? popup.panel : nil }

    // MARK: typing

    /// ⌘I / ⇧⌘I while the editor has the focus (true: compact). The key reaches the text view before the tab's
    /// SwiftUI shortcuts do, so the editor takes it here.
    var onFormat: ((Bool) -> Void)?

    /// The statement Run would send, drawn on a band as wide as the text (set by the editor's coordinator); nil: none.
    var statementBand: NSRange? { didSet { needsDisplay = true } }

    /// The band's rectangle in the view: the statement's lines, edge to edge of the text container.
    var statementBandRect: NSRect? {
        guard let range = statementBand, let lm = layoutManager, let tc = textContainer,
              NSMaxRange(range) <= (string as NSString).length, range.length > 0 else { return nil }
        let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var r = lm.boundingRect(forGlyphRange: glyphs, in: tc)
        r.origin.x = 2
        r.size.width = max(0, bounds.width - 4)
        r.origin.y += textContainerOrigin.y
        return r.insetBy(dx: 0, dy: -2)
    }

    /// A note drawn after the end of the line holding `offset` (Global SQL: each block's state beside its WITH line
    /// and the final SELECT's beside it): an optional SF Symbol and a short text, on a faint capsule of its colour.
    struct LineNote: Equatable {
        var offset: Int
        var text: String
        var symbol: String?
        var color: NSColor
    }

    var lineNotes: [LineNote] = [] { didSet { if lineNotes != oldValue { needsDisplay = true } } }

    /// Never shorter than what the scroll view shows: lines taken out at the end are drawn over by the text view
    /// itself, not left on the clip view's last frame until something else redraws it.
    override func setFrameSize(_ newSize: NSSize) {
        var size = newSize
        if let clip = enclosingScrollView?.contentView { size.height = max(size.height, clip.bounds.height) }
        super.setFrameSize(size)
    }

    private var clipObserver: NSObjectProtocol?

    /// The scroll view grown taller (its split dragged): the text view grows with it (`setFrameSize`).
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let o = clipObserver { NotificationCenter.default.removeObserver(o); clipObserver = nil }
        guard let clip = enclosingScrollView?.contentView else { return }
        clip.postsFrameChangedNotifications = true
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let clip = self.enclosingScrollView?.contentView, self.frame.height < clip.bounds.height else { return }
                self.setFrameSize(self.frame.size)
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawLineNotes(dirtyRect)
    }

    private func drawLineNotes(_ dirty: NSRect) {
        guard !lineNotes.isEmpty, let lm = layoutManager, let tc = textContainer else { return }
        let length = (string as NSString).length
        guard length > 0 else { return }
        let size = max(9, (font?.pointSize ?? 13) - 2)
        let textFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        for n in lineNotes {
            let ch = min(max(0, n.offset), length - 1)
            let glyph = lm.glyphIndexForCharacter(at: ch)
            guard glyph < lm.numberOfGlyphs else { continue }
            let used = lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            let line = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let text = NSAttributedString(string: n.text, attributes: [.font: textFont, .foregroundColor: n.color])
            let ts = text.size()
            var image: NSImage?
            if let name = n.symbol {
                let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
                    .applying(NSImage.SymbolConfiguration(hierarchicalColor: n.color))
                image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
            }
            let imageWidth = image.map { $0.size.width + 4 } ?? 0
            let h = min(line.height, ts.height + 4)
            let x = textContainerOrigin.x + used.maxX + 16
            let y = textContainerOrigin.y + line.minY + (line.height - h) / 2
            let pill = NSRect(x: x, y: y, width: imageWidth + ts.width + 14, height: h)
            guard pill.intersects(dirty) else { continue }
            n.color.withAlphaComponent(0.13).setFill()
            NSBezierPath(roundedRect: pill, xRadius: h / 2, yRadius: h / 2).fill()
            if let image {
                let r = NSRect(x: x + 7, y: y + (h - image.size.height) / 2, width: image.size.width, height: image.size.height)
                image.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            text.draw(at: NSPoint(x: x + 7 + imageWidth, y: y + (h - ts.height) / 2))
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let r = statementBandRect, r.intersects(rect) else { return }
        Theme.nsStatementBand.setFill()
        NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if let onFormat, window?.firstResponder === self, event.keyCode == 34, mods == .command || mods == [.command, .shift] {
            onFormat(mods.contains(.shift))
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if completer != nil, event.keyCode == 49, mods == .control {   // ⌃Space
            refresh(open: true, byHand: true)
            return
        }
        guard popup.isVisible else { return super.keyDown(with: event) }
        switch (event.keyCode, mods.isEmpty) {
        case (125, true): popup.move(1)                              // ↓
        case (126, true): popup.move(-1)                             // ↑
        case (121, true): popup.move(popup.pageSize)                 // page down
        case (116, true): popup.move(-popup.pageSize)                // page up
        case (53, true): close()                                     // Esc
        case (36, true), (76, true), (48, true):                     // Return, Enter, Tab
            // The candidate chosen goes in. One already typed in full (offered first, beside longer ones that contain
            // it) only closes the list: the key is taken, as a choice, and adds no new line or indent.
            if popup.items.indices.contains(popup.selected) {
                accept(popup.selected)
            } else {
                close()
                super.keyDown(with: event)
            }
        case (123, _), (124, _), (115, _), (119, _):                 // ← → home end: the cursor leaves the word
            close()
            super.keyDown(with: event)
        default:
            if !mods.isEmpty && mods != .shift { close() }           // ⌘↩, ⌘A…: not typing
            super.keyDown(with: event)
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        typing = true
        super.insertText(string, replacementRange: replacementRange)
        typing = false
        guard !changing, completer != nil, !hasMarkedText() else { return }
        let typed = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        if typed.unicodeScalars.count == 1, let ch = typed.unicodeScalars.first,
           ch == "." || ch == "_" || CharacterSet.alphanumerics.contains(ch) {
            refresh(open: true)
        } else if ["$", " ", "'", "\"", "(", "[", "?", "&", "=", ","].contains(typed), let r = completer?(self.string, selectedRange().location),
                  typed == "$" ? r.prefix.hasSuffix("$") : ["?", "&", "=", ","].contains(typed) ? r.odata : r.values {
            // An operator of MongoDB starts with a dollar; after `paid = ` or `createdAt: ` what the column can be is known;
            // after `getCollection(` or `use ` the names it takes.
            refresh(open: true)
        } else {
            close()
        }
    }

    override func didChangeText() {
        super.didChangeText()
        // Deleting while the list is open widens it (or closes it when the word is gone).
        if popup.isVisible, !changing, !typing { refresh(open: false) }
    }

    /// AppKit's `complete:` keys (F5, ⌥Esc): open the list by hand.
    override func complete(_ sender: Any?) {
        guard completer != nil else { return super.complete(sender) }
        refresh(open: true, byHand: true)
    }

    override func mouseDown(with event: NSEvent) {
        close()
        super.mouseDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        close()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { close() }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let w = window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(windowLostKey), name: NSWindow.didResignKeyNotification, object: w)
    }

    @objc private func windowLostKey() { close() }

    /// What the completer knows has grown (a collection's fields arrived): the list is looked at again, and opened
    /// if the cursor is still where typing last asked for it and found nothing.
    func completionDataChanged() {
        guard let window, window.firstResponder === self, selectedRange().length == 0 else { return }
        if popup.isVisible { refresh(open: false) } else if askedAt == selectedRange().location { refresh(open: true) }
    }

    /// Where typing last asked for the list (UTF-16), whether or not it opened.
    private var askedAt: Int?

    // MARK: the list

    /// Recomputes the candidates at the cursor. `open`: may show the list (else only updates or closes it); `byHand`:
    /// also with no word started yet.
    private func refresh(open: Bool, byHand: Bool = false) {
        if open { askedAt = selectedRange().location }
        guard let completer, let window, window.firstResponder === self, selectedRange().length == 0,
              let r = completer(string, selectedRange().location), !r.items.isEmpty,
              byHand || !r.prefix.isEmpty || r.qualified || r.values || popup.isVisible else { return close() }
        // Nothing left to complete: the only candidate is exactly what is typed.
        if !byHand, r.items.count == 1, r.items[0].text.caseInsensitiveCompare(r.prefix) == .orderedSame { return close() }
        guard open || popup.isVisible else { return }
        current = r
        let anchor = firstRect(forCharacterRange: NSRange(location: r.range.location, length: 0), actualRange: nil)
        if !popup.isVisible { autoOpened += 1 }
        popup.onChoose = { [weak self] i in self?.accept(i) }
        popup.show(r.items, under: anchor, in: window, font: font ?? CodeFont.ns(.code),
                   exactFirst: !r.prefix.isEmpty && r.items[0].text.caseInsensitiveCompare(r.prefix) == .orderedSame)
        placed = anchor
        followLine(3)
    }

    /// The line the list was placed under. A find's field that grows by a line is laid out again after the list is
    /// placed, and its text moves: the place is looked at again a few times.
    private var placed = NSRect.zero
    private var following = 0

    private func followLine(_ tries: Int) {
        following += 1
        let id = following
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, id == self.following, self.popup.isVisible, let c = self.current, let window = self.window else { return }
            let anchor = self.firstRect(forCharacterRange: NSRange(location: c.range.location, length: 0), actualRange: nil)
            if anchor != self.placed {
                self.placed = anchor
                self.popup.show(self.popup.items, under: anchor, in: window, font: self.font ?? CodeFont.ns(.code))
            }
            if tries > 1 { self.followLine(tries - 1) }
        }
    }

    func close() {
        current = nil
        popup.hide()
    }

    private func accept(_ i: Int) {
        guard let c = current, popup.items.indices.contains(i) else { return close() }
        let word = popup.items[i].text, back = popup.items[i].caretBack
        close()
        let len = (string as NSString).length
        guard c.range.location != NSNotFound, NSMaxRange(c.range) <= len else { return }
        changing = true
        insertText(word, replacementRange: c.range)
        changing = false
        guard back > 0 else { return }
        // The cursor goes inside what was put in, and the values known for that place are offered at once.
        setSelectedRange(NSRange(location: max(0, selectedRange().location - back), length: 0))
        if let r = completer?(string, selectedRange().location), r.values || r.prefix.isEmpty { refresh(open: true, byHand: true) }
    }
}

/// The candidates' window: borderless, never key, attached to the editor's window so it moves with it.
@MainActor
final class CompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private(set) var items: [SQLCompletion.Suggestion] = []
    private(set) var selected = 0
    var onChoose: ((Int) -> Void)?
    let pageSize = 8
    private let visibleRows = 10
    private let rowHeight: CGFloat = 20
    private var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private(set) lazy var panel: NSPanel = {
        let p = PopupPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .popUpMenu
        p.hidesOnDeactivate = false   // the editor closes it when its window stops being key
        p.isReleasedWhenClosed = false
        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 8
        effect.layer?.masksToBounds = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: effect.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -4),
        ])
        p.contentView = effect
        return p
    }()

    private lazy var table: NSTableView = {
        let t = ClickTable()
        t.onClick = { [weak self] r in
            guard let self, self.items.indices.contains(r) else { return }
            self.onChoose?(r)
        }
        t.addTableColumn(NSTableColumn(identifier: .init("c")))
        t.headerView = nil
        t.rowHeight = rowHeight
        t.intercellSpacing = NSSize(width: 0, height: 0)
        t.backgroundColor = .clear
        t.style = .plain
        t.selectionHighlightStyle = .regular
        t.focusRingType = .none
        t.dataSource = self
        t.delegate = self
        return t
    }()

    private lazy var scroll: NSScrollView = {
        let s = NSScrollView()
        s.documentView = table
        return s
    }()

    var isVisible: Bool { panel.isVisible && panel.parent != nil }

    /// `exactFirst`: the first item is what is typed, in full: it is selected, whatever was selected before.
    func show(_ items: [SQLCompletion.Suggestion], under anchor: NSRect, in window: NSWindow, font: NSFont, exactFirst: Bool = false) {
        let keep = self.items.indices.contains(selected) ? self.items[selected] : nil
        self.items = items
        self.font = font
        selected = exactFirst ? 0 : keep.flatMap { k in items.firstIndex(of: k) } ?? 0
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        table.scrollRowToVisible(selected)

        let textWidth = items.prefix(200).map { width(of: $0) }.max() ?? 200
        let w = min(560, max(240, textWidth + 64))
        let h = CGFloat(min(items.count, visibleRows)) * rowHeight + 8
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? .infinite
        var origin = NSPoint(x: anchor.minX - 26, y: anchor.minY - h - 3)
        if origin.y < screen.minY { origin.y = anchor.maxY + 3 }          // no room below: above the line
        origin.x = min(max(origin.x, screen.minX), screen.maxX - w)
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: w, height: h)), display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    func hide() {
        guard panel.parent != nil || panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        items = []
        // The table forgets its rows too: a layout still pending would ask for one that is no longer there.
        table.reloadData()
        selected = 0
    }

    func move(_ by: Int) {
        guard !items.isEmpty else { return }
        selected = min(max(0, selected + by), items.count - 1)
        table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        table.scrollRowToVisible(selected)
    }

    private func width(of s: SQLCompletion.Suggestion) -> CGFloat {
        let a = (s.shown as NSString).size(withAttributes: [.font: font]).width
        let b = s.detail.isEmpty ? 0 : (s.detail as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width + 16
        return a + b
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if table.selectedRow >= 0 { selected = table.selectedRow }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { RoundedRow() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: CompletionRow.id, owner: nil) as? CompletionRow) ?? CompletionRow()
        cell.set(items[row], font: font)
        return cell
    }
}

/// The list's table: a click chooses at once, also the first click in a window that is not key (the list never is),
/// without the table's own tracking of the mouse.
private final class ClickTable: NSTableView {
    var onClick: ((Int) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        let r = row(at: convert(event.locationInWindow, from: nil))
        if r >= 0 { onClick?(r) }
    }
}

/// The highlighted row as a rounded capsule inside the list's margins, as menus draw it.
private final class RoundedRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        Palette.selection.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
    // Neutral highlight (Palette): never emphasised, so the badge keeps its kind colour and the text stays primary.
    override var isEmphasized: Bool { get { false } set {} }
}

/// A borderless panel that never becomes key: the text view keeps the keys.
private final class PopupPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// One candidate: a letter for its kind, the text, and where it comes from (the table of a column, a table's schema).
private final class CompletionRow: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("completion")
    private let badge = NSTextField(labelWithString: "")
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        badge.font = .systemFont(ofSize: 9.5, weight: .bold)
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 3
        name.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingHead
        detail.alignment = .right
        for v in [badge, name, detail] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 15),
            badge.heightAnchor.constraint(equalToConstant: 14),
            name.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 7),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 12),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            detail.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var color = NSColor.systemBlue

    /// On the highlighted row everything turns to the selection's text colour.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { paint() }
    }

    private func paint() {
        let on = backgroundStyle == .emphasized
        badge.textColor = on ? .alternateSelectedControlTextColor : color
        badge.layer?.backgroundColor = (on ? NSColor.white.withAlphaComponent(0.22) : color.withAlphaComponent(0.16)).cgColor
        detail.textColor = on ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
    }

    func set(_ s: SQLCompletion.Suggestion, font: NSFont) {
        name.stringValue = s.shown
        name.font = font
        detail.stringValue = s.detail
        let (letter, color): (String, NSColor) = switch s.kind {
        case .column: ("C", .systemBlue)
        case .alias: ("A", .systemTeal)
        case .table: ("T", .systemGreen)
        case .view: ("V", .systemPurple)
        case .schema: ("S", .systemOrange)
        case .keyword: ("K", .systemGray)
        case .function: ("F", .systemPink)
        case .value: ("V", .systemPurple)
        }
        badge.stringValue = s.badge.isEmpty ? letter : s.badge
        self.color = s.kind == .keyword && !s.badge.isEmpty ? .systemIndigo : color
        paint()
    }
}
