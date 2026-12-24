import AppKit
import QuartzCore

/// What one grid cell shows: its text and how it looks, the staged-change colour behind it, and its marks. Worked out
/// by the grid's coordinator (`DataGrid.Coordinator.content`) and shown either by the row (`GridRowView`, every cell)
/// or by a cell view of its own (`GridCell`, only the cell under the pointer that has marks and the cell being edited).
@MainActor
struct GridCellContent: Equatable {
    var text = ""
    var font: NSFont = CodeFont.grid
    var color: NSColor = .labelColor
    var alignment: NSTextAlignment = .left
    /// Shown, in its own font and colour, when `text` is empty (the empty string).
    var placeholder: NSAttributedString?
    /// A staged change's colour behind the cell (deleted, inserted, edited), or nil.
    var fill: NSColor?
    /// A bar at the cell's left edge: the colour of where its column comes from, or nil.
    var bar: NSColor?
    static let barWidth: CGFloat = 3
    /// The column has the foreign-key arrow / the "referenced by" mark / a value list (room is kept in every cell)…
    var hasOut = false, hasIn = false, hasChoice = false
    /// …and this cell shows it.
    var showOut = false, showIn = false, showChoice = false
    /// Whether a double-click or a click in the selected row types into the cell.
    var editable = false

    var leadingInset: CGFloat { Self.leadingInset(hasIn: hasIn) }
    var trailingInset: CGFloat { Self.trailingInset(hasOut: hasOut) }
    var choiceInset: CGFloat { Self.choiceInset(hasChoice: hasChoice) }

    /// Where a cell's text starts and ends: past the "referenced by" mark (left), before the foreign-key arrow and the
    /// value list's chevron (right). The column widths count the same room (`markRoom`).
    static func leadingInset(hasIn: Bool) -> CGFloat { hasIn ? 23 : 5 }
    static func trailingInset(hasOut: Bool) -> CGFloat { hasOut ? 20 : 4 }
    static func choiceInset(hasChoice: Bool) -> CGFloat { hasChoice ? 14 : 0 }

    /// The width a column's marks take from its text, beyond a plain cell's insets: what its width must add so its
    /// values fit as they would without them.
    static func markRoom(hasIn: Bool, hasOut: Bool, hasChoice: Bool) -> CGFloat {
        leadingInset(hasIn: hasIn) - leadingInset(hasIn: false) + trailingInset(hasOut: hasOut) - trailingInset(hasOut: false)
            + choiceInset(hasChoice: hasChoice)
    }
    var hasMarks: Bool { showOut || showIn || showChoice }

    func shows(_ mark: GridMark) -> Bool {
        switch mark {
        case .out: return showOut
        case .incoming: return showIn
        case .chevron: return showChoice
        }
    }

    /// Where the text goes in a cell of `size`: also where the field goes while editing (2 pt wider each side).
    func textFrame(_ size: NSSize) -> NSRect {
        let h = GridCell.fieldHeight(font)
        return NSRect(x: leadingInset, y: ((size.height - h) / 2).rounded(),
                      width: max(0, size.width - leadingInset - trailingInset - choiceInset), height: h)
    }

    /// A mark's button frame in a cell of `size` (a borderless button centres its image in it).
    func markFrame(_ mark: GridMark, _ size: NSSize) -> NSRect {
        switch mark {
        case .chevron: return NSRect(x: size.width - trailingInset - choiceInset + 1, y: 0, width: 13, height: size.height)
        case .out: return NSRect(x: size.width - 3 - 15, y: 0, width: 15, height: size.height)
        case .incoming: return NSRect(x: 4, y: 0, width: 15, height: size.height)
        }
    }

    /// The text as drawn and its attributes (the placeholder's own when the text is empty).
    var shown: (string: String, font: NSFont, color: NSColor) {
        guard text.isEmpty, let p = placeholder, p.length > 0 else { return (text, font, color) }
        let attrs = p.attributes(at: 0, effectiveRange: nil)
        return (p.string, attrs[.font] as? NSFont ?? font, attrs[.foregroundColor] as? NSColor ?? color)
    }
}

/// A cell's marks: the foreign-key arrow, the "referenced by" mark and the value list's chevron. Their images are made
/// once for the app (a symbol image and its configuration per cell per reuse showed in the stack samples).
@MainActor
enum GridMark: CaseIterable {
    case out, incoming, chevron

    var label: String {
        switch self {
        case .out: return L("Go to the referenced row (⌘J)")
        case .incoming: return L("Rows that reference this one (⇧⌘J)")
        case .chevron: return L("Choose a value")
        }
    }

    /// The mark's colour in a plain row (the grid's rows are never emphasised: `NeutralRowView`).
    var tint: NSColor {
        switch self {
        case .out, .chevron: return Palette.icon
        case .incoming: return .systemTeal
        }
    }

    private static var made: [GridMark: NSImage] = [:]

    var image: NSImage? {
        if let i = Self.made[self] { return i }
        let symbol: String, config: NSImage.SymbolConfiguration
        switch self {
        case .out: symbol = GridCell.outSymbol; config = .init(pointSize: 11, weight: .regular)
        case .incoming: symbol = GridCell.inSymbol; config = .init(pointSize: 11, weight: .regular)
        case .chevron: symbol = "chevron.up.chevron.down"; config = .init(pointSize: 9, weight: .semibold)
        }
        let i = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(config)
        Self.made[self] = i
        return i
    }

    /// The image's frame centred in a button frame, on whole points.
    func imageFrame(in button: NSRect) -> NSRect {
        let s = image?.size ?? .zero
        return NSRect(x: (button.midX - s.width / 2).rounded(), y: (button.midY - s.height / 2).rounded(), width: s.width, height: s.height)
    }
}

/// A cell: its row and its table column's identifier ("#" or "c<data column>").
struct GridCellKey: Hashable {
    let row: Int
    let id: String
}

/// The columns of a grid as its rows lay their cells out: identifiers and frames in table order. A new value whenever a
/// column is added, removed, moved or resized (the coordinator's `columnGeometry`), so a row knows when to lay out again.
final class GridColumnGeometry {
    let ids: [String]
    let frames: [NSRect]
    let index: [String: Int]
    init(ids: [String], frames: [NSRect]) {
        self.ids = ids
        self.frames = frames
        index = Dictionary(zip(ids, ids.indices), uniquingKeysWith: { first, _ in first })
    }
}

/// One cell as its row shows it: layers of the row's own, no view.
@MainActor
private final class GridCellParts {
    let text = CATextLayer()
    var fill: CALayer?
    var bar: CALayer?
    var marks: [GridMark: CALayer] = [:]
    /// What the layers show now (nothing is set again when nothing changed).
    var content: GridCellContent?
    var frame = NSRect.zero
    var hidden = false
    var look = ""
    var drawn: String?

    init(in parent: CALayer) {
        text.actions = GridRowView.noAnimation
        text.isWrapped = false
        text.truncationMode = .end
        parent.addSublayer(text)
    }

    func remove() {
        text.removeFromSuperlayer()
        fill?.removeFromSuperlayer()
        bar?.removeFromSuperlayer()
        marks.values.forEach { $0.removeFromSuperlayer() }
    }

    /// Keep the layers ready even under a live cell. Moving the pointer only toggles their visibility.
    func setHidden(_ hide: Bool) {
        guard let content else { return }
        hidden = hide
        text.isHidden = hide
        fill?.isHidden = hide || content.fill == nil
        // Also beside a live cell, whose own text starts past it.
        bar?.isHidden = content.bar == nil
        for (mark, layer) in marks { layer.isHidden = hide || !content.shows(mark) }
    }

    /// `look`: the appearance and scale the colours and the text were made for.
    func show(_ c: GridCellContent, frame f: NSRect, hidden h: Bool, look l: String, scale: CGFloat, appearance: NSAppearance, parent: CALayer) {
        guard c != content || f != frame || h != hidden || l != look else { return }
        let textChanged = c.text != content?.text || c.placeholder != content?.placeholder
        let restyle = l != look || c.font != content?.font || c.color != content?.color || c.alignment != content?.alignment
            || (textChanged && (c.placeholder != nil || content?.placeholder != nil))
        content = c; frame = f; look = l

        // The staged change's colour.
        if let color = c.fill {
            let layer = fill ?? {
                let n = CALayer()
                n.actions = GridRowView.noAnimation
                parent.insertSublayer(n, below: text)
                fill = n
                return n
            }()
            layer.frame = f
            appearance.performAsCurrentDrawingAppearance { layer.backgroundColor = color.cgColor }
        }

        if let color = c.bar {
            let layer = bar ?? {
                let n = CALayer()
                n.actions = GridRowView.noAnimation
                parent.insertSublayer(n, below: text)
                bar = n
                return n
            }()
            layer.frame = CGRect(x: f.minX, y: f.minY, width: GridCellContent.barWidth, height: f.height)
            appearance.performAsCurrentDrawingAppearance { layer.backgroundColor = color.cgColor }
        }

        // The text, as `GridCell.applyText` puts it into a cell's own layer.
        let r = c.textFrame(f.size).insetBy(dx: 2, dy: 0).offsetBy(dx: f.minX, dy: f.minY)
        let previous = text.frame
        if previous != r { text.frame = r }
        if text.contentsScale != scale { text.contentsScale = scale }
        if restyle || textChanged || previous.width != r.width {
            let shown = c.shown
            if restyle {
                text.alignmentMode = c.alignment == .right ? .right : c.alignment == .center ? .center : .left
                text.font = shown.font
                text.fontSize = shown.font.pointSize
                appearance.performAsCurrentDrawingAppearance { text.foregroundColor = shown.color.cgColor }
            }
            let s = r.width > 0 && !shown.string.isEmpty ? GridCell.fitting(shown.string, width: r.width, font: shown.font) : nil
            if s != text.string as? String {
                text.string = s
                if textChanged { ScrollPerf.shared.cellTextChanged() }
            }
            drawn = c.text
        }

        // The marks: the image as a mask over the mark's colour.
        for mark in GridMark.allCases {
            guard c.shows(mark), let image = mark.image else { continue }
            let layer = marks[mark] ?? {
                let n = CALayer()
                n.actions = GridRowView.noAnimation
                let m = CALayer()
                m.actions = GridRowView.noAnimation
                m.contents = image
                m.contentsGravity = .resize
                n.mask = m
                parent.addSublayer(n)
                marks[mark] = n
                return n
            }()
            let frame = mark.imageFrame(in: c.markFrame(mark, f.size)).offsetBy(dx: f.minX, dy: f.minY)
            layer.frame = frame
            layer.mask?.frame = CGRect(origin: .zero, size: frame.size)
            layer.mask?.contentsScale = scale
            appearance.performAsCurrentDrawingAppearance { layer.backgroundColor = mark.tint.cgColor }
        }
        setHidden(h)
    }
}

/// A grid row: the row look of every table (`NeutralRowView`), the lines between columns, and every cell of the row.
///
/// The cells are layers of the row, not views. With a view per cell (NSTableView makes one for every column of every
/// row in view, not only the columns in view: about 3,000 for 60 rows of 50 columns, plus their buttons), each step of a
/// vertical scroll went through all of them several times in AppKit: the window's drag-region walk, the layer tree, the
/// layout and the scroll's hit test (stack samples of the `window-perf` view, on screen). A cell has a view of its own
/// only while it needs a control: under the pointer with a mark (the buttons, their tooltips), or being edited (the
/// field); the row then leaves that cell to it (`live`).
///
/// Nothing here is drawn on screen either: the background is the layer's colour and the lines a shape layer, so a
/// horizontal scroll never has the row draw again (a drawn row as wide as 50 columns was drawn again tile by tile).
final class GridRowView: NeutralRowView {
    static let reuseID = NSUserInterfaceItemIdentifier("GridRow")
    static let noAnimation: [String: CAAction] = ["contents": NSNull(), "string": NSNull(), "bounds": NSNull(), "position": NSNull(),
                                                  "frame": NSNull(), "hidden": NSNull(), "foregroundColor": NSNull(), "contentsScale": NSNull(),
                                                  "font": NSNull(), "fontSize": NSNull(), "alignmentMode": NSNull(), "path": NSNull(),
                                                  "fillColor": NSNull(), "backgroundColor": NSNull(), "sublayers": NSNull(), "mask": NSNull()]

    /// The coordinator, for the cells' accessibility actions.
    weak var grid: DataGrid.Coordinator?
    /// The row it shows.
    private(set) var row = -1
    /// The row it was last filled for (checks).
    var filledRow: Int { row }
    private let lines = CAShapeLayer()
    private var geometry: GridColumnGeometry?
    /// The row's cells by column (in the order of `geometry`), each made when first needed (`cell(_:)`): a row of a
    /// wide result shows a few dozen of its hundreds, and making them all was most of a vertical scroll step in a
    /// 300-column table (`table-perf`, "erp").
    private var contents: [GridCellContent?] = []

    private func cell(_ i: Int) -> GridCellContent {
        if let c = contents[i] { return c }
        guard let g = geometry, i < g.ids.count else { return GridCellContent() }
        let c = grid?.content(row: row, id: g.ids[i]) ?? GridCellContent()
        contents[i] = c
        return c
    }
    private var parts: [String: GridCellParts] = [:]
    /// Columns whose cell has a view of its own just now (see the class comment): the row does not show them.
    private(set) var live: Set<String> = []

    /// The layers of the cells and the lines: in a layer-hosting view of their own (sublayers added to the row's own
    /// layer, which AppKit manages, were covered or dropped: no lines, and no text in a selected row).
    private let host = GridCellsHost()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        lines.actions = Self.noAnimation
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        host.layer?.addSublayer(lines)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    /// The row's background (its stripe or the selection) is also the colour of the cells' host, a layer of ours over
    /// the whole row: AppKit puts a background layer of its own in a row view's layer, over the row's own colour, and
    /// leaves it with the colour of the row the view showed before it was used again (seen on screen: two rows of one
    /// colour side by side after a scroll). What shows is then always the colour set here, whatever that layer holds.
    override func updateLayer() { paint() }

    /// Sets the background now. Also called straight from `configure`: a view taken from the reuse queue is not in
    /// the table yet, and `needsDisplay` set on it then was lost (checks: odd rows kept the even colour).
    private func paint() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // The colour is worked out here from the index the view was last filled for, and it is opaque. In dark mode
            // the system's second stripe is white at 5 % alpha: set as it is on the row's layer and on the cells' host,
            // over AppKit's own background layer (which keeps the colour of the row the view showed before), it added
            // up to three different shades, in bands of two or three rows (seen on screen with real tables).
            let colour = (isSelected && selectionHighlightStyle != .none ? Self.opaque(Palette.selection) : Self.stripe(row)).cgColor
            paintedRow = row
            layer.backgroundColor = colour
            host.layer?.backgroundColor = colour
            lines.fillColor = GridTableView.lineColor.cgColor
        }
    }

    /// The background of row `row` as one opaque colour, in the current drawing appearance: the system's alternating
    /// colour for its parity, laid over the first of them (the table's plain background) when it is translucent.
    static func stripe(_ row: Int) -> NSColor {
        let stripes = NSColor.alternatingContentBackgroundColors
        guard !stripes.isEmpty else { return opaque(.textBackgroundColor) }
        return opaque(stripes[max(0, row) % stripes.count])
    }

    /// `c` laid over the table's plain background: itself when it is already opaque.
    static func opaque(_ c: NSColor) -> NSColor {
        guard let top = c.usingColorSpace(.sRGB) else { return c }
        if top.alphaComponent > 0.995 { return top }
        let under = (NSColor.alternatingContentBackgroundColors.first ?? .textBackgroundColor).usingColorSpace(.sRGB)
        let base = under.flatMap { $0.alphaComponent > 0.995 ? $0 : nil } ?? NSColor.textBackgroundColor.usingColorSpace(.sRGB) ?? .black
        let a = top.alphaComponent
        return NSColor(srgbRed: top.redComponent * a + base.redComponent * (1 - a), green: top.greenComponent * a + base.greenComponent * (1 - a),
                       blue: top.blueComponent * a + base.blueComponent * (1 - a), alpha: 1)
    }

    /// The row index the background was last painted for (-1: not yet).
    private var paintedRow = -1
    override var isSelected: Bool { didSet { if isSelected != oldValue { needsDisplay = true } } }
    override var backgroundColor: NSColor { didSet { needsDisplay = true } }

    /// The row's cells: `contents` in the order of `geometry`.
    /// Very wide results keep a spare viewport on either side. Small grids stay fully rendered.
    /// `contents`: the cells, made by the caller; nil, made from the grid as they are needed.
    func configure(row r: Int, geometry g: GridColumnGeometry, contents c: [GridCellContent]? = nil, live l: Set<String>) {
        row = r
        if r != paintedRow { paint(); needsDisplay = true }
        contents = c ?? Array(repeating: nil, count: g.ids.count)
        live = l
        if g !== geometry { setGeometry(g) }
        showCells()
        setTips()
        if accessibilityKids != nil { accessibilityKids = nil }
    }

    private var tipIDs: Set<String> = []
    private weak var tipGeometry: GridColumnGeometry?
    private var dateHovers: [DateHover] = []
    /// The cells of date columns show the date's card when the pointer rests on them (`Coordinator.dateIDs`,
    /// `DateHintPanel`). The value is read when the pointer comes; set again only when the columns or which of them
    /// are dates change.
    private func setTips() {
        let ids = grid?.dateIDs ?? []
        guard ids != tipIDs || geometry !== tipGeometry else { return }
        tipIDs = ids
        tipGeometry = geometry
        for h in dateHovers { h.remove() }
        dateHovers = []
        guard let g = geometry, !ids.isEmpty else { return }
        for (i, id) in g.ids.enumerated() where ids.contains(id) && i < g.frames.count {
            dateHovers.append(DateHover(view: self, rect: g.frames[i]) { [weak self] in
                guard let self else { return nil }
                return self.grid?.dateMoment(row: self.row, id: id)
            })
        }
    }

    /// Only a new geometry can leave old layers behind. Row reuse and pointer moves keep the same columns.
    private func setGeometry(_ g: GridColumnGeometry) {
        if geometry?.ids != g.ids {
            for part in parts.values { part.remove() }
            parts.removeAll()
            rendered = 0..<0
        }
        geometry = g
        for (id, p) in parts where g.index[id] == nil { p.remove(); parts[id] = nil }
        linesPath()
    }

    /// Columns moved or were resized: the cells go where their columns are now.
    func relayout(_ g: GridColumnGeometry) {
        guard let old = geometry, g !== old else { return }
        if old.ids != g.ids {
            contents = g.ids.map { id in
                if let i = old.index[id], i < contents.count { return contents[i] }
                return nil
            }
        }
        setGeometry(g)
        showCells()
        setTips()
        accessibilityKids = nil
    }

    /// The cells the row leaves to cell views of their own.
    func setLive(_ l: Set<String>) {
        guard l != live else { return }
        for id in live.symmetricDifference(l) { parts[id]?.setHidden(l.contains(id)) }
        live = l
    }

    /// The text a column's cell shows and whether its layer has it (screenshot checks: a cell in view whose text is not
    /// rendered shows empty). Nil when the row has no such column.
    func cellState(_ id: String) -> (string: String, drawn: String?, pending: Bool)? {
        guard let i = geometry?.index[id], i < contents.count, let p = parts[id] else { return nil }
        return (cell(i).text, p.drawn, p.text.needsDisplay())
    }

    /// What is visible on the row's own layers, excluding the overlay of a live cell (checks).
    func visibleLayers(_ id: String) -> (text: String?, fill: Bool, marks: Int)? {
        guard let p = parts[id] else { return nil }
        return (p.text.isHidden ? nil : p.text.string as? String, p.fill?.isHidden == false, p.marks.values.filter { !$0.isHidden }.count)
    }

    /// How a column's cell is aligned, and how its text layer is (checks). Nil when the row has no such column.
    func cellAlignment(_ id: String) -> (content: NSTextAlignment, layer: CATextLayerAlignmentMode)? {
        guard let i = geometry?.index[id], i < contents.count, let p = parts[id] else { return nil }
        return (cell(i).alignment, p.text.alignmentMode)
    }

    /// Cells the row shows itself.
    var cellCount: Int { parts.count - live.count }

    private func linesPath() {
        guard let g = geometry else { return }
        let path = CGMutablePath()
        for f in g.frames { path.addRect(CGRect(x: f.maxX - 1, y: 0, width: 1, height: max(bounds.height, f.height))) }
        lines.path = path
    }

    private var rendered = 0..<0

    func updateViewport() {
        guard let g = geometry, g.ids.count > 72 else { return }
        showCells(scrolling: true)
    }

    private func showCells(force: Bool = false, scrolling: Bool = false) {
        guard let g = geometry, let layer = host.layer else { return }
        var range = 0..<min(contents.count, g.ids.count)
        if g.ids.count > 72, let rect = grid?.table?.visibleRect, rect.width > 0 {
            let buffer = rect.insetBy(dx: -rect.width, dy: 0)
            let start = g.frames.firstIndex { $0.maxX >= buffer.minX } ?? 0
            let end = g.frames.lastIndex { $0.minX <= buffer.maxX }.map { $0 + 1 } ?? range.upperBound
            range = range.clamped(to: start..<max(start, end))
        }
        let previous = rendered
        if scrolling && range == previous { return }
        rendered = range
        for i in previous where !range.contains(i) && i < g.ids.count {
            parts.removeValue(forKey: g.ids[i])?.remove()
        }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let appearance = effectiveAppearance
        let look = "\(appearance.name.rawValue) \(scale)"
        for i in range where !scrolling || !previous.contains(i) {
            let id = g.ids[i]
            let p = parts[id] ?? { let n = GridCellParts(in: layer); parts[id] = n; return n }()
            if force { p.look = "" }
            p.show(cell(i), frame: g.frames[i], hidden: live.contains(id), look: look, scale: scale, appearance: appearance, parent: layer)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        showCells(force: true)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        showCells(force: true)
    }

    override func layout() {
        super.layout()
        if host.frame != bounds { host.frame = bounds }
        if lines.frame != host.bounds { lines.frame = host.bounds; linesPath() }
    }

    // MARK: drawing into a context of its own

    /// The lines between columns, when the row is drawn into a context of its own (`cacheDisplay`, printing).
    override func drawBackground(in dirtyRect: NSRect) {
        MainStallWatch.section("grid: row background") { drawLines(dirtyRect) }
    }

    private func drawLines(_ dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard let g = geometry else { return }
        GridTableView.lineColor.setFill()
        for f in g.frames where f.maxX >= dirtyRect.minX && f.minX <= dirtyRect.maxX {
            NSRect(x: f.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
        }
    }

    /// Whether this drawing pass drew the cells already (after the selection).
    private var drewCells = false

    /// `cacheDisplay` does not render the layers: the cells are drawn as the layers show them, over the selection
    /// (drawn after the background, which covered them in a selected row).
    override func draw(_ dirtyRect: NSRect) {
        drewCells = false
        super.draw(dirtyRect)
        if !drewCells { drawCells(dirtyRect) }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        super.drawSelection(in: dirtyRect)
        drawCells(dirtyRect)
        drewCells = true
    }

    private func drawCells(_ dirtyRect: NSRect) {
        guard let g = geometry else { return }
        for (i, id) in g.ids.enumerated() where i < contents.count && !live.contains(id) {
            let f = g.frames[i]
            guard f.maxX >= dirtyRect.minX, f.minX <= dirtyRect.maxX else { continue }
            let c = cell(i)
            if let fill = c.fill { fill.setFill(); f.fill() }
            if let bar = c.bar { bar.setFill(); NSRect(x: f.minX, y: f.minY, width: GridCellContent.barWidth, height: f.height).fill() }
            let r = flipped(c.textFrame(f.size).insetBy(dx: 2, dy: 0), in: f)
            if r.width > 0 {
                let shown = c.shown
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                style.alignment = c.alignment
                (GridCell.fitting(shown.string, width: r.width, font: shown.font) as NSString)
                    .draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                          attributes: [.font: shown.font, .foregroundColor: shown.color, .paragraphStyle: style])
            }
            for mark in GridMark.allCases where c.shows(mark) {
                guard let image = mark.image?.withSymbolConfiguration(.init(paletteColors: [mark.tint])) else { continue }
                image.draw(in: flipped(mark.imageFrame(in: c.markFrame(mark, f.size)), in: f))
            }
        }
    }

    /// A frame in a cell (y up, as the layers and a cell view have it) in the row's flipped coordinates.
    private func flipped(_ r: NSRect, in cell: NSRect) -> NSRect {
        NSRect(x: cell.minX + r.minX, y: cell.minY + cell.height - r.maxY, width: r.width, height: r.height)
    }

    // MARK: accessibility

    private var accessibilityKids: [Any]?

    /// The cells the row shows, as accessibility elements: a cell with its value, and its marks as buttons.
    override func accessibilityChildren() -> [Any]? {
        var kids = (super.accessibilityChildren() ?? []).filter { !($0 is GridAccessibilityCell) && !($0 is GridAccessibilityMark) }
        if accessibilityKids == nil {
            var made: [Any] = []
            if let g = geometry {
                for (i, id) in g.ids.enumerated() where i < contents.count && !live.contains(id) {
                    let c = cell(i), f = g.frames[i]
                    let cell = GridAccessibilityCell()
                    cell.setAccessibilityRole(.cell)
                    cell.setAccessibilityParent(self)
                    cell.setAccessibilityFrameInParentSpace(f)
                    let text = c.text.isEmpty ? c.placeholder?.string ?? "" : c.text
                    cell.setAccessibilityValue(text)
                    cell.setAccessibilityLabel(text.isEmpty ? nil : text)
                    var marks: [Any] = []
                    for mark in GridMark.allCases where c.shows(mark) {
                        let m = GridAccessibilityMark()
                        m.press = { [weak self] in
                            guard let self, let grid = self.grid else { return false }
                            return grid.markClicked(mark, row: self.row, id: id)
                        }
                        m.setAccessibilityRole(.button)
                        m.setAccessibilityLabel(mark.label)
                        m.setAccessibilityParent(cell)
                        m.setAccessibilityFrameInParentSpace(c.markFrame(mark, f.size).offsetBy(dx: f.minX, dy: f.minY))
                        marks.append(m)
                    }
                    if !marks.isEmpty { cell.setAccessibilityChildren(marks) }
                    made.append(cell)
                }
            }
            accessibilityKids = made
        }
        kids.append(contentsOf: accessibilityKids ?? [])
        return kids
    }
}

/// A cell the row shows (`GridRowView.accessibilityChildren`).
final class GridAccessibilityCell: NSAccessibilityElement {}

/// A cell's mark as a button: pressing it does what clicking the mark does.
final class GridAccessibilityMark: NSAccessibilityElement {
    var press: (() -> Bool)?
    override func accessibilityPerformPress() -> Bool { press?() ?? false }
}

/// Holds a row's cell layers (`GridRowView`): a layer-hosting view, so AppKit leaves its sublayers alone. Not flipped,
/// like a cell view, so text sits where a cell view puts it. Takes no clicks and is not an accessibility element.
final class GridCellsHost: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        let l = CALayer()
        l.actions = GridRowView.noAnimation
        layer = l
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { nil }
}
