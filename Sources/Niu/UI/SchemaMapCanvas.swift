import SwiftUI
import AppKit

/// The Schema Map's drawing: tables as boxes and relations as curves, in one view that draws only what is on screen.
///
/// A relation leaves the column that holds the key (a crow's foot: many rows) and arrives at the column it
/// references (a bar: one row). What is drawn depends on the scale: from `SchemaMapModel.detailScale` up, each table
/// with its columns; below it, its name alone, in letters that stay readable. With a path on show, the path's tables
/// and relations are drawn in the action colour; without one, the selected table's relations and the tables at their
/// other end. The rest of the map is left in grey.
/// Those lines move (`SchemaMapFlow`) unless the system asks for less motion.
struct SchemaMapCanvasView: NSViewRepresentable {
    let model: SchemaMapModel
    /// Read so that SwiftUI calls `updateNSView` when the model asks for a redraw.
    let revision: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> SchemaMapCanvas {
        let v = SchemaMapCanvas()
        v.model = model
        v.moves = !reduceMotion
        return v
    }

    func updateNSView(_ v: SchemaMapCanvas, context: Context) {
        v.model = model
        v.moves = !reduceMotion
        v.needsDisplay = true
    }
}

final class SchemaMapCanvas: NSView {
    weak var model: SchemaMapModel?

    private enum Drag {
        case none
        case pan(start: CGPoint, offset: CGPoint)
        case node(id: String, start: CGPoint, origin: CGPoint)
    }
    private var drag = Drag.none
    /// An export's view (`SchemaMapExport`): the whole map at this scale and place, whatever the tab shows, and
    /// nothing of it written back to the model.
    var fixed: (scale: CGFloat, offset: CGPoint)?
    /// The marked relations move. Off with Reduce Motion, and in an export, which is a still picture.
    var moves = false
    private let flow = SchemaMapFlow()
    private var draggingTable = false
    private var scaleNow: CGFloat { fixed?.scale ?? model?.scale ?? 1 }
    private var offsetNow: CGPoint { fixed?.offset ?? model?.offset ?? .zero }

    // A view draws past its bounds unless it says otherwise (macOS 14 on): a map panned or zoomed would paint over
    // the tab's header, its bar and the window's title bar.
    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        clipsToBounds = true
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override func layout() {
        super.layout()
        guard let m = model, fixed == nil else { return }
        m.viewSize = bounds.size
        m.fitIfPending()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A tab taken off the window loses its layers' animations: they are made anew when it is back.
        flow.clear()
        if window != nil { wantsLayer = true; needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// The layers follow whatever is about to be drawn: every change of the map asks for a drawing.
    override func viewWillDraw() {
        super.viewWillDraw()
        guard moves, fixed == nil, window != nil, let layer, let m = model else { flow.clear(); return }
        var colour = Palette.action.cgColor, ground = NSColor.textBackgroundColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            colour = Palette.action.cgColor
            ground = NSColor.textBackgroundColor.cgColor
        }
        flow.update(on: layer, mark: mark(m), scene: scene(m), offset: offsetNow, scale: scaleNow, backing: window?.backingScaleFactor ?? 2, colour: colour, ground: ground) { [weak self] in
            self?.needsDisplay = true
        }
    }

    /// What is marked on the map: the path on show, or the selected table.
    private func mark(_ m: SchemaMapModel) -> String? {
        if let p = m.shownPath { return "path " + p.id }
        guard let s = m.selection, m.positions[s] != nil else { return nil }
        return "table " + s
    }

    private func scene(_ m: SchemaMapModel) -> SchemaMapFlow.Scene {
        let nodes = nodes(m), detail = scaleNow >= SchemaMapModel.detailScale
        var lines: [SchemaMapFlow.Line] = []
        func curve(_ i: Int) -> SchemaCurve? {
            let r = m.graph.relations[i]
            guard let a = nodes[r.from.id], let b = nodes[r.to.id] else { return nil }
            return ends(r, from: a, to: b, detail: detail).curve
        }
        if let p = m.shownPath {
            for (k, s) in p.steps.enumerated() {
                guard let c = curve(s.relation) else { continue }
                lines.append(.init(curve: s.forward ? c : c.reversed, step: k))
            }
        } else if let id = m.selection {
            for (i, r) in m.graph.relations.enumerated() where r.from.id == id || r.to.id == id {
                guard let c = curve(i) else { continue }
                lines.append(.init(curve: c, step: 0))
            }
        }
        let thin = max(scaleNow, 0.6)
        return .init(lines: lines, tables: m.visible.compactMap { nodes[$0]?.frame }, lineWidth: (m.shownPath == nil ? 1.7 : 2.2) / thin, dot: (m.shownPath == nil ? 7.5 : 8.5) / thin,
                     moving: draggingTable, dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }

    // MARK: geometry

    private func world(_ p: CGPoint) -> CGPoint {
        guard model != nil else { return p }
        return CGPoint(x: (p.x - offsetNow.x) / scaleNow, y: (p.y - offsetNow.y) / scaleNow)
    }

    /// The table under a point of the map, the one drawn last first.
    private func node(at w: CGPoint) -> String? {
        guard let m = model else { return nil }
        for id in m.visible.reversed() { if let f = m.frame(of: id), f.contains(w) { return id } }
        return nil
    }

    /// The "+N" mark of a table with relations off the map, at the right of its title.
    private func badge(_ frame: CGRect, count: Int) -> CGRect {
        let w: CGFloat = count > 99 ? 38 : (count > 9 ? 32 : 26)
        return CGRect(x: frame.maxX - w - 6, y: frame.minY + (SchemaLayout.headerHeight - 18) / 2, width: w, height: 18)
    }

    // MARK: drawing

    private struct Node {
        var frame: CGRect
        var rows: [SchemaNodeRow]
        var hidden: Int
    }

    private func nodes(_ m: SchemaMapModel) -> [String: Node] {
        var nodes: [String: Node] = [:]
        for id in m.visible {
            guard let p = m.positions[id] else { continue }
            // Too small for columns: the name alone, in a box as tall as a name.
            let rows = m.compact ? [] : m.rows(of: id)
            let height = m.compact ? SchemaLayout.headerHeight : SchemaLayout.nodeHeight(rows: rows.count)
            nodes[id] = Node(frame: CGRect(x: p.x, y: p.y, width: SchemaLayout.nodeWidth, height: height),
                             rows: rows, hidden: m.hiddenCount(of: id))
        }
        return nodes
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        guard let m = model, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let scale = scaleNow
        let ids = m.visible
        let nodes = nodes(m)
        let path = m.shownPath
        let pathRelations = Set(path?.steps.map(\.relation) ?? [])
        let pathTables = Set(path.map { m.graph.tables(on: $0).map { m.graph.tables[$0].id } } ?? [])
        let selected = path == nil ? m.selection.flatMap { nodes[$0] == nil ? nil : $0 } : nil
        /// The tables that keep their colours: every one while nothing is marked.
        var lit: Set<String>?
        if path != nil { lit = pathTables } else if let selected {
            var near: Set<String> = [selected]
            for r in m.graph.relations {
                if r.from.id == selected { near.insert(r.to.id) } else if r.to.id == selected { near.insert(r.from.id) }
            }
            lit = near
        }
        let detail = scale >= SchemaMapModel.detailScale
        let view = CGRect(origin: world(.zero), size: CGSize(width: bounds.width / scale, height: bounds.height / scale)).insetBy(dx: -80, dy: -80)

        ctx.saveGState()
        ctx.clip(to: bounds)
        ctx.translateBy(x: offsetNow.x, y: offsetNow.y)
        ctx.scaleBy(x: scale, y: scale)

        // Relations under the tables: the plain ones first; on top of them the path's or, with no path on show, the
        // selected table's, so that they can be told from the rest where many cross.
        // Lines that are drawing themselves (`SchemaMapFlow`) are plain until they are done.
        let drawing = flow.drawing
        for pass in 0..<2 {
            for (i, r) in m.graph.relations.enumerated() {
                let onPath = pathRelations.contains(i)
                let ofSelected = selected != nil && (r.from.id == selected || r.to.id == selected)
                guard (onPath || ofSelected) == (pass == 1), let a = nodes[r.from.id], let b = nodes[r.to.id] else { continue }
                guard view.intersects(a.frame.union(b.frame)) else { continue }
                let plain = NSColor.secondaryLabelColor.withAlphaComponent(lit == nil ? 0.75 : 0.22)
                let colour: NSColor = (onPath || ofSelected) && !drawing ? Palette.action : plain
                colour.setStroke()
                let line = NSBezierPath()
                line.lineWidth = (onPath ? 2.2 : (ofSelected ? 1.7 : 1.1)) / max(scale, 0.6)
                line.lineCapStyle = .round
                relation(line, r, from: a, to: b, detail: detail)
                line.stroke()
            }
        }

        // Names alone are all drawn at one size: the one the lowest table has room for.
        let nameRoom = nodes.values.map(\.frame.height).min() ?? SchemaLayout.headerHeight
        for id in ids {
            guard let n = nodes[id], view.intersects(n.frame) else { continue }
            let dimmed = lit.map { !$0.contains(id) } ?? false
            ctx.saveGState()
            if dimmed {
                // The background first: a table seen through would show the lines that pass under it.
                NSColor.textBackgroundColor.setFill()
                NSBezierPath(roundedRect: n.frame, xRadius: 7, yRadius: 7).fill()
                ctx.setAlpha(0.35)
            }
            table(id, n, m: m, detail: detail, scale: scale, onPath: pathTables.contains(id), dimmed: dimmed, nameRoom: nameRoom)
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    /// Where a relation meets a table: at the row of `column` when the table shows it, else at its title.
    private func anchor(_ n: Node, column: String, detail: Bool) -> CGFloat {
        if detail, let i = n.rows.firstIndex(where: { $0.name == column && !$0.more }) {
            return n.frame.minY + SchemaLayout.headerHeight + 3 + (CGFloat(i) + 0.5) * SchemaLayout.rowHeight
        }
        return detail && !n.rows.isEmpty ? n.frame.minY + SchemaLayout.headerHeight / 2 : n.frame.midY
    }

    private func relation(_ line: NSBezierPath, _ r: SchemaRelation, from a: Node, to b: Node, detail: Bool) {
        let e = ends(r, from: a, to: b, detail: detail)
        line.move(to: e.curve.start)
        line.curve(to: e.curve.end, controlPoint1: e.curve.control1, controlPoint2: e.curve.control2)
        crowFoot(line, at: e.curve.start, outward: e.out)
        bar(line, at: e.curve.end, outward: e.in)
    }

    /// A relation's curve, from the key's column to the one it references, and the side of each table it is at
    /// (1: the right).
    private func ends(_ r: SchemaRelation, from a: Node, to b: Node, detail: Bool) -> (curve: SchemaCurve, out: CGFloat, in: CGFloat) {
        let ya = anchor(a, column: r.columns.first ?? "", detail: detail)
        if r.isSelfReference {
            // A loop at the table's right: from the key's column back to the column it references.
            let yb = anchor(a, column: r.refColumns.first ?? "", detail: detail) + (detail && !a.rows.isEmpty ? 0 : 10)
            let x = a.frame.maxX
            return (SchemaCurve(start: CGPoint(x: x, y: ya), control1: CGPoint(x: x + 46, y: ya), control2: CGPoint(x: x + 46, y: yb), end: CGPoint(x: x, y: yb)), 1, 1)
        }
        let yb = anchor(b, column: r.refColumns.first ?? "", detail: detail)
        let gap: CGFloat = 24
        var start: CGPoint, end: CGPoint, sa: CGFloat, sb: CGFloat
        if a.frame.maxX + gap <= b.frame.minX {
            start = CGPoint(x: a.frame.maxX, y: ya); end = CGPoint(x: b.frame.minX, y: yb); sa = 1; sb = -1
        } else if b.frame.maxX + gap <= a.frame.minX {
            start = CGPoint(x: a.frame.minX, y: ya); end = CGPoint(x: b.frame.maxX, y: yb); sa = -1; sb = 1
        } else {
            // One above the other: both from the right side.
            start = CGPoint(x: a.frame.maxX, y: ya); end = CGPoint(x: b.frame.maxX, y: yb); sa = 1; sb = 1
        }
        let reach = sa == sb ? 60 : max(36, abs(end.x - start.x) / 2)
        return (SchemaCurve(start: start, control1: CGPoint(x: start.x + sa * reach, y: start.y), control2: CGPoint(x: end.x + sb * reach, y: end.y), end: end), sa, sb)
    }

    /// The "many" end: three short lines fanning into the table.
    private func crowFoot(_ line: NSBezierPath, at p: CGPoint, outward s: CGFloat) {
        let tip = CGPoint(x: p.x + s * 11, y: p.y)
        for dy in [-5.5, 5.5] as [CGFloat] {
            line.move(to: tip)
            line.line(to: CGPoint(x: p.x, y: p.y + dy))
        }
    }

    /// The "one" end: a short bar across the line.
    private func bar(_ line: NSBezierPath, at p: CGPoint, outward s: CGFloat) {
        line.move(to: CGPoint(x: p.x + s * 8, y: p.y - 5.5))
        line.line(to: CGPoint(x: p.x + s * 8, y: p.y + 5.5))
    }

    private func table(_ id: String, _ n: Node, m: SchemaMapModel, detail: Bool, scale: CGFloat, onPath: Bool, dimmed: Bool, nameRoom: CGFloat) {
        let f = n.frame
        let body = NSBezierPath(roundedRect: f, xRadius: 7, yRadius: 7)
        NSColor.controlBackgroundColor.setFill()
        body.fill()
        let isFocus = !m.whole && id == m.focus
        let header = detail && !n.rows.isEmpty ? CGRect(x: f.minX, y: f.minY, width: f.width, height: SchemaLayout.headerHeight) : f
        NSGraphicsContext.saveGraphicsState()
        body.addClip()
        (isFocus && !dimmed ? Palette.selection : Palette.hoverTab).setFill()
        header.fill()
        NSGraphicsContext.restoreGraphicsState()

        let selected = id == m.selection
        (onPath || selected ? Palette.action : (isFocus ? NSColor.secondaryLabelColor : NSColor.separatorColor)).setStroke()
        body.lineWidth = (onPath || selected ? 2 : 1) / max(scale, 0.6)
        body.stroke()

        let title = m.title(id)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        if !detail || n.rows.isEmpty {
            // The name alone, in letters that stay readable when the map is small.
            para.alignment = .center
            let size = min(max(12.5, 11 / scale), max(nameRoom * 0.6, 12.5))
            let font = NSFont.systemFont(ofSize: size, weight: .semibold)
            let h = font.ascender - font.descender
            let room = n.hidden > 0 && detail ? badge(f, count: n.hidden).width + 8 : 0
            (title as NSString).draw(in: CGRect(x: f.minX + 8, y: f.midY - h / 2, width: f.width - 16 - room, height: h + 1),
                                     withAttributes: [.font: font, .foregroundColor: Palette.text, .paragraphStyle: para])
        } else {
            let font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
            let h = font.ascender - font.descender
            let room = n.hidden > 0 ? badge(f, count: n.hidden).width + 8 : 0
            (title as NSString).draw(in: CGRect(x: f.minX + 10, y: f.minY + (SchemaLayout.headerHeight - h) / 2, width: f.width - 20 - room, height: h + 1),
                                     withAttributes: [.font: font, .foregroundColor: Palette.text, .paragraphStyle: para])
            rows(n, dimmed: dimmed)
        }
        if n.hidden > 0, detail || n.rows.isEmpty { hiddenMark(badge(f, count: n.hidden), n.hidden, grey: dimmed) }
    }

    private func rows(_ n: Node, dimmed: Bool) {
        let f = n.frame
        let nameFont = NSFont.systemFont(ofSize: 11.5)
        let typeFont = NSFont.systemFont(ofSize: 10)
        let tagFont = NSFont.systemFont(ofSize: 8.5, weight: .bold)
        let tail = NSMutableParagraphStyle()
        tail.lineBreakMode = .byTruncatingTail
        let right = NSMutableParagraphStyle()
        right.lineBreakMode = .byTruncatingTail
        right.alignment = .right
        var y = f.minY + SchemaLayout.headerHeight + 3
        for r in n.rows {
            let line = CGRect(x: f.minX, y: y, width: f.width, height: SchemaLayout.rowHeight)
            if r.more {
                (r.name as NSString).draw(in: line.insetBy(dx: 10, dy: 3), withAttributes: [.font: typeFont, .foregroundColor: NSColor.secondaryLabelColor])
            } else {
                let tag = r.primary ? "PK" : (r.foreign ? "FK" : "")
                if !tag.isEmpty {
                    (tag as NSString).draw(at: CGPoint(x: f.minX + 9, y: y + 4.5),
                                           withAttributes: [.font: tagFont, .foregroundColor: r.primary && !dimmed ? ValueColors.ns(.key) : NSColor.secondaryLabelColor])
                }
                let typeWidth: CGFloat = r.type.isEmpty ? 0 : min(84, f.width * 0.36)
                (r.name as NSString).draw(in: CGRect(x: f.minX + 30, y: y + 2.5, width: f.width - 38 - typeWidth - (typeWidth > 0 ? 6 : 0), height: 15),
                                          withAttributes: [.font: nameFont, .foregroundColor: Palette.text, .paragraphStyle: tail])
                if typeWidth > 0 {
                    (r.type.lowercased() as NSString).draw(in: CGRect(x: f.maxX - 8 - typeWidth, y: y + 4, width: typeWidth, height: 13),
                                                           withAttributes: [.font: typeFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: right])
                }
            }
            y += SchemaLayout.rowHeight
        }
    }

    private func hiddenMark(_ r: CGRect, _ count: Int, grey: Bool) {
        let pill = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        (grey ? NSColor.secondaryLabelColor : Palette.tint).setFill()
        pill.fill()
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let h = font.ascender - font.descender
        ("+" + String(min(count, 999)) as NSString).draw(in: CGRect(x: r.minX, y: r.midY - h / 2, width: r.width, height: h + 1),
                                                         withAttributes: [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: para])
    }

    // MARK: pointer

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        guard let m = model else { return }
        let p = convert(e.locationInWindow, from: nil)
        let w = world(p)
        guard let id = node(at: w), let f = m.frame(of: id) else {
            m.selection = nil
            drag = .pan(start: p, offset: m.offset)
            return
        }
        let hidden = m.hiddenCount(of: id)
        if hidden > 0, m.scale >= SchemaMapModel.detailScale || m.compact || m.rows(of: id).isEmpty, badge(f, count: hidden).contains(w) {
            m.expand(id)
            return
        }
        m.selection = id
        if e.clickCount == 2 { m.open(id); return }
        drag = .node(id: id, start: p, origin: f.origin)
    }

    override func mouseDragged(with e: NSEvent) {
        guard let m = model else { return }
        let p = convert(e.locationInWindow, from: nil)
        switch drag {
        case .none: break
        case .pan(let start, let offset):
            m.offset = CGPoint(x: offset.x + p.x - start.x, y: offset.y + p.y - start.y)
            needsDisplay = true
        case .node(let id, let start, let origin):
            draggingTable = true
            m.move(id, to: CGPoint(x: origin.x + (p.x - start.x) / m.scale, y: origin.y + (p.y - start.y) / m.scale))
            needsDisplay = true
        }
    }

    override func mouseUp(with e: NSEvent) {
        drag = .none
        if draggingTable { draggingTable = false; needsDisplay = true }
    }

    override func scrollWheel(with e: NSEvent) {
        guard let m = model else { return }
        if e.modifierFlags.contains(.command) {
            m.zoom(by: exp(e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 0.01 : 0.08)), at: convert(e.locationInWindow, from: nil))
        } else {
            let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
            m.offset = CGPoint(x: m.offset.x + e.scrollingDeltaX * k, y: m.offset.y + e.scrollingDeltaY * k)
        }
        needsDisplay = true
    }

    override func magnify(with e: NSEvent) {
        model?.zoom(by: 1 + e.magnification, at: convert(e.locationInWindow, from: nil))
        needsDisplay = true
    }

    // MARK: menu

    override func menu(for e: NSEvent) -> NSMenu? {
        guard let m = model else { return nil }
        guard let id = node(at: world(convert(e.locationInWindow, from: nil))) else { return nil }
        m.selection = id
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, enabled: Bool = true) {
            let i = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            i.target = self
            i.representedObject = id
            menu.addItem(i)
        }
        item(L("Open Table"), #selector(openTable(_:)))
        item(L("Focus on This Table"), #selector(focusTable(_:)), enabled: m.whole || id != m.focus)
        item(L("Show Related Tables"), #selector(expandTable(_:)), enabled: !m.graph.hidden(of: id, visible: Set(m.visible)).isEmpty)
        item(L("Hide from the Map"), #selector(hideTable(_:)), enabled: m.whole || id != m.focus)
        menu.addItem(.separator())
        item(L("Find Path from Here"), #selector(pathFrom(_:)))
        item(L("Find Path to Here"), #selector(pathTo(_:)))
        menu.addItem(.separator())
        item(L("Copy Name"), #selector(copyName(_:)))
        return menu
    }

    private func id(_ sender: Any?) -> String? { (sender as? NSMenuItem)?.representedObject as? String }

    @objc private func openTable(_ s: Any?) { if let id = id(s) { model?.open(id) } }
    @objc private func focusTable(_ s: Any?) { if let id = id(s) { model?.setFocus(id) } }
    @objc private func expandTable(_ s: Any?) { if let id = id(s) { model?.expand(id) } }
    @objc private func hideTable(_ s: Any?) { if let id = id(s) { model?.hide(id) } }
    @objc private func pathFrom(_ s: Any?) { if let id = id(s) { model?.setPath(from: id) } }
    @objc private func pathTo(_ s: Any?) { if let id = id(s) { model?.setPath(to: id) } }
    @objc private func copyName(_ s: Any?) { if let id = id(s), let m = model { copyToPasteboard(m.graph.table(id)?.name ?? id) } }
}
