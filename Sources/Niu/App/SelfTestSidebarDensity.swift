import AppKit
import SwiftUI

/// The sidebar's density (`SidebarDensity`). Offline:
/// - the setting: saved and read back, missing (an older settings file) or unknown, Comfortable; a value of the wrong
///   type keeps the default and is named;
/// - the rows: a list of 120 rows like the sidebar's (an icon and a name) in an off-screen window, at each density
///   the way the sidebar draws it; the table row height of each, and how many rows fit in 1400 pt. Comfortable is the
///   system's sidebar row (its height follows System Settings, so it is printed, not fixed), Cosy the small sidebar row,
///   Compact 20–22 pt; each shorter than the one before;
/// - the rows' icon slot: at each density, rows of every kind of icon (a connection's badge, a folder, a database's
///   cylinder, a table, Roles' wider symbol, a spinner), with and without a chevron, drawn by the rows' own label style
///   in the sidebar list: every icon ending on the same x and every text starting on the same x, `iconGap` after it;
/// - the symbols' ink (`SidebarSymbol`): every object kind's symbol is in the table; every symbol of the table drawn
///   as a row draws it (`SidebarSymbolIcon`) at each density, rasterised: its ink `iconWidth` wide (or, a tall one,
///   `iconHeight` tall and no wider), its right edge on the slot's trailing edge, within 0.5 pt; the badge likewise.
enum SelfTestSidebarDensity {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        // The alphabetical list (Group objects by type off), kept sorted with the listing: as Finder sorts, digits as
        // numbers, a routine and a table of the same name both kept (routine first, by id).
        var r = RoutineRef(name: "b2"); r.arguments = "integer"
        let flat = FlatObject.sorted(items: [TableRef(name: "b10"), TableRef(name: "b2", kind: .view), TableRef(name: "A")],
                                     routines: [r]).map(\.id)
        check(flat.map { $0.hasPrefix("r:") ? "r" : String($0.dropFirst(2)) } == ["A", "r", "b2", "b10"]
              && flat.count == 4, "sidebar: the alphabetical list is sorted once with the listing (A, b2 routine, b2, b10)")
        var s = AppSettings()
        s.sidebarDensity = "compact"
        let enc = JSONEncoder()
        let back = (try? enc.encode(s)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        let old = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"theme":"dark"}"#.utf8))
        let dec = JSONDecoder(), invalid = AppSettings.InvalidFields()
        dec.userInfo[AppSettings.invalidFieldsKey] = invalid
        let wrong = try? dec.decode(AppSettings.self, from: Data(#"{"sidebarDensity":3,"theme":"dark"}"#.utf8))
        check(back?.sidebarDensity == "compact" && SidebarDensity(setting: back?.sidebarDensity ?? "") == .compact
              && old?.sidebarDensity == "comfortable" && SidebarDensity(setting: "huge") == .comfortable
              && wrong?.sidebarDensity == "comfortable" && wrong?.theme == "dark" && invalid.names == ["sidebarDensity"],
              "sidebar density: the setting is saved and read back; missing or unknown is Comfortable; a wrong type keeps the default and is named")

        // Group objects by type: on by default and in an older file, saved off and read back.
        var g = AppSettings()
        g.sidebarGroupObjects = false
        let gBack = (try? enc.encode(g)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        check(AppSettings().sidebarGroupObjects && old?.sidebarGroupObjects == true && gBack?.sidebarGroupObjects == false,
              "sidebar: Group objects by type is on by default and in an older settings file, and saved off is read back off")
        objectKinds(check)
        for d in SidebarDensity.allCases { iconSlots(d, check); symbolInk(d, check) }

        var heights: [SidebarDensity: CGFloat] = [:]
        var fits: [SidebarDensity: Int] = [:]
        for d in SidebarDensity.allCases {
            let (h, fit) = measure(d)
            heights[d] = h
            fits[d] = fit
        }
        let c = heights[.comfortable] ?? 0, y = heights[.cosy] ?? 0, k = heights[.compact] ?? 0
        print("INFO sidebar density: row height comfortable \(c) pt, cosy \(y) pt, compact \(k) pt; rows in 1400 pt: "
              + SidebarDensity.allCases.map { "\($0.rawValue) \(fits[$0] ?? 0)" }.joined(separator: ", "))
        check(k >= 20 && k <= 22 && y > k && c >= y && (fits[.compact] ?? 0) > (fits[.cosy] ?? 0) && (fits[.cosy] ?? 0) >= (fits[.comfortable] ?? 0),
              "sidebar density: Compact rows are 20–22 pt (\(k)), Cosy's taller (\(y)), Comfortable's at least as tall (\(c)); more rows fit in 1400 pt at each step")
        check(SidebarDensity.comfortable.fontSize(systemRowSize: .medium) == nil
              && SidebarDensity.cosy.fontSize(systemRowSize: .medium) == 13 && SidebarDensity.cosy.fontSize(systemRowSize: .large) == 15
              && SidebarDensity.compact.fontSize(systemRowSize: .medium) == 13,
              "sidebar density: Cosy's text is Comfortable's size (13 pt at the system's Medium sidebar size), only its rows are shorter; Compact's 13 pt")
    }

    /// Where each probe row's icon ends and text starts, by row.
    @MainActor private final class SlotProbe {
        var icon: [Int: CGFloat] = [:]
        var text: [Int: CGFloat] = [:]
    }

    /// The icon slot at density `d` (see the type's comment): one level, six kinds of icon, half the rows with a chevron.
    @MainActor
    static func iconSlots(_ d: SidebarDensity, _ check: (Bool, String) -> Void) {
        let probe = SlotProbe()
        let icons: [(String, AnyView)] = [
            ("badge", AnyView(KindBadge(kind: .postgres, size: d.iconWidth))),
            ("folder", AnyView(SidebarSymbolIcon(.folder).foregroundStyle(d.secondaryIcon))),
            ("cylinder", AnyView(SidebarSymbolIcon(.database).foregroundStyle(Color.paletteIcon))),
            ("table", AnyView(Image.object(.table))),
            ("roles", AnyView(SidebarSymbolIcon(.people).foregroundStyle(Color.paletteIcon))),
            ("spinner", AnyView(ProgressView().controlSize(.mini))),
        ]
        let rows = (0..<icons.count * 2).map { i in (i, icons[i / 2].1, i % 2 == 0) }
        let list = List {
            ForEach(rows, id: \.0) { row in
                Label {
                    Text(verbatim: "row \(row.0)")
                        .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).minX }) { probe.text[row.0] = $0 }
                } icon: {
                    row.1.onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).maxX }) { probe.icon[row.0] = $0 }
                }
                .sidebarIndent(level: 2)
                .environment(\.sidebarDisclosure, row.2 ? SidebarDisclosureState(open: false, toggle: {}) : nil)
                .sidebarDensityRow()
            }
        }
        .sidebarDensity(d)
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: list.frame(width: 300, height: 600))
        w.contentView = host
        w.orderBack(nil)
        defer { w.orderOut(nil); w.close() }
        let end = Date().addingTimeInterval(3)
        while Date() < end && (probe.text.count < rows.count || probe.icon.count < rows.count) {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
        }
        let texts = rows.compactMap { probe.text[$0.0] }, ends = rows.compactMap { probe.icon[$0.0] }
        let textSpread = (texts.max() ?? 0) - (texts.min() ?? 0), endSpread = (ends.max() ?? 0) - (ends.min() ?? 0)
        let gap = (texts.first ?? 0) - (ends.first ?? 0)
        let named = icons.indices.map { k in "\(icons[k].0) \(probe.text[k * 2].map { String(format: "%.1f", $0) } ?? "-")" }
        print("INFO sidebar icon slot, \(d.rawValue): text starts \(named.joined(separator: ", ")); icon ends spread \(endSpread) pt")
        check(texts.count == rows.count && ends.count == rows.count && textSpread < 0.5 && endSpread < 0.5 && abs(gap - d.iconGap) < 0.5,
              "sidebar icon slot, \(d.rawValue): on one level every kind of icon (badge, folder, cylinder, table, Roles, spinner), with or without a chevron, ends on the same x (spread \(endSpread) pt) and its text starts on the same x (spread \(textSpread) pt), \(d.iconGap) pt after it (\(gap))")
    }

    /// The ink box of `view` drawn at 4x, in points from its own top left: left, right, top, bottom.
    @MainActor
    static func inkBox<V: View>(_ view: V) -> (size: CGSize, ink: CGRect)? {
        let r = ImageRenderer(content: view)
        r.scale = 4
        guard let cg = r.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
              cg.bitsPerPixel == 32 else { return nil }
        // The alpha byte of each pixel (premultiplied RGBA or ARGB, by the image's own layout).
        let alphaFirst = [CGImageAlphaInfo.premultipliedFirst, .first, .noneSkipFirst].contains(cg.alphaInfo)
        let little = cg.bitmapInfo.contains(.byteOrder32Little)
        let offset = (alphaFirst != little) ? 0 : 3
        var l = cg.width, rr = -1, t = cg.height, b = -1
        for y in 0..<cg.height {
            for x in 0..<cg.width where bytes[y * cg.bytesPerRow + x * 4 + offset] > 127 {
                l = min(l, x); rr = max(rr, x); t = min(t, y); b = max(b, y)
            }
        }
        guard rr >= l else { return nil }
        let size = CGSize(width: CGFloat(cg.width) / 4, height: CGFloat(cg.height) / 4)
        return (size, CGRect(x: CGFloat(l) / 4, y: CGFloat(t) / 4, width: CGFloat(rr + 1 - l) / 4, height: CGFloat(b + 1 - t) / 4))
    }

    /// Every symbol of `SidebarSymbol` (and the badge) as a row draws it at density `d`: the ink's width or height, and
    /// its right edge on the slot's trailing edge (see the type's comment).
    @MainActor
    static func symbolInk(_ d: SidebarDensity, _ check: (Bool, String) -> Void) {
        if d == .comfortable {
            let missing = SidebarObjectKind.allCases.filter { SidebarSymbol(rawValue: $0.symbol) == nil }
            check(missing.isEmpty, "sidebar symbols: every object kind's symbol is in the table of the sidebar's symbols (missing: \(missing.map(\.rawValue)))")
        }
        let pad: CGFloat = 6
        var bad: [String] = [], rows: [String] = []
        for symbol in SidebarSymbol.allCases {
            let view = SidebarSymbolIcon(symbol).foregroundStyle(Color.black).padding(pad).environment(\.sidebarDensity, d)
            guard let (size, ink) = inkBox(view) else { bad.append("\(symbol.rawValue) not drawn"); continue }
            let tall = d.iconWidth / symbol.ink.width > d.iconHeight / symbol.ink.height
            let right = ink.maxX - (size.width - pad)
            let sizeOK = tall ? abs(ink.height - d.iconHeight) <= 0.5 && ink.width <= d.iconWidth + 0.5 : abs(ink.width - d.iconWidth) <= 0.5
            let fmt = { (v: CGFloat) in String(format: "%.2f", v) }
            rows.append("\(symbol.rawValue) \(fmt(ink.width))x\(fmt(ink.height))\(tall ? " (height)" : "") right \(fmt(right))")
            if !sizeOK || abs(right) > 0.5 { bad.append("\(symbol.rawValue) \(fmt(ink.width))x\(fmt(ink.height)), right edge \(fmt(right))") }
        }
        if let (size, ink) = inkBox(KindBadge(kind: .postgres, size: d.iconWidth).padding(pad)) {
            if abs(ink.width - d.iconWidth) > 0.5 || abs(ink.maxX - (size.width - pad)) > 0.5 { bad.append("badge \(ink.width) wide") }
        } else {
            bad.append("badge not drawn")
        }
        print("INFO sidebar symbols, \(d.rawValue) (ink w x h, right edge from the slot's): \(rows.joined(separator: "; "))")
        check(bad.isEmpty, "sidebar symbols, \(d.rawValue): every symbol's ink is \(d.iconWidth) pt wide (or, a tall one, \(d.iconHeight) pt tall and no wider) and ends on the slot's trailing edge, within 0.5 pt, and the badge is \(d.iconWidth) pt (off: \(bad))")
    }

    /// The height most rows have, and how many rows fit in 1400 pt from the top.
    /// Each kind of object: its symbol exists, views and materialized views are told apart from tables by shape, and
    /// the colour is at least 3:1 on the sidebar's backgrounds and selection band, light and dark.
    @MainActor
    static func objectKinds(_ check: (Bool, String) -> Void) {
        let missing = SidebarObjectKind.allCases.filter { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) == nil }
        check(missing.isEmpty, "sidebar objects: every kind's symbol exists (\(missing.map(\.rawValue)))")
        let shapes = Set([SidebarObjectKind.table, .view, .materializedView].map(\.symbol))
        check(shapes.count == 3 && !SidebarObjectKind.viewSymbol.contains("eye"), "sidebar objects: table, view and materialized view have three shapes, none an eye")
        var mv = TableRef(schema: "public", name: "daily", kind: .view)
        mv.materialized = true
        check(SidebarObjectKind.of(mv) == .materializedView && SidebarObjectKind.of(TableRef(name: "v", kind: .view)) == .view
              && SidebarObjectKind.of(TableRef(name: "c"), mongo: true) == .collection && mv == TableRef(schema: "public", name: "daily", kind: .view),
              "sidebar objects: a materialized view is its own kind, and the same object as the view ref of its name")
        var worst = (99.0, "")
        for k in SidebarObjectKind.allCases {
            for (c, backs, name) in [(k.hex.light, SidebarObjectKind.lightBackgrounds, "light"), (k.hex.dark, SidebarObjectKind.darkBackgrounds, "dark")] {
                for b in backs {
                    let r = SelfTestJSONColors.contrast(c, b)
                    if r < worst.0 { worst = (r, "\(k.rawValue) \(name) on #\(String(b, radix: 16))") }
                }
            }
        }
        check(worst.0 >= 3, "sidebar objects: every kind's colour is at least 3:1 on the sidebar and its selection band, light and dark (worst \(String(format: "%.2f", worst.0)), \(worst.1))")
    }

    @MainActor
    private static func measure(_ d: SidebarDensity) -> (CGFloat, Int) {
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 1400), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let list = List {
            ForEach(0..<120, id: \.self) { i in
                Label { Text(verbatim: "table_\(i)") } icon: { Image(systemName: "tablecells").foregroundStyle(Color.paletteIcon) }
                    .sidebarDensityRow()
            }
        }
        .sidebarDensity(d)
        let host = NSHostingView(rootView: list.frame(width: 300, height: 1400))
        w.contentView = host
        w.orderBack(nil)
        defer { w.orderOut(nil); w.close() }
        let end = Date().addingTimeInterval(3)
        var table: NSTableView?
        while Date() < end {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
            table = find(host)
            if let t = table, t.numberOfRows >= 120, t.rowView(atRow: 10, makeIfNecessary: false) != nil { break }
        }
        guard let t = table else { return (0, 0) }
        var count: [CGFloat: Int] = [:]
        var sum: CGFloat = 0, fit = 0
        for r in 0..<t.numberOfRows {
            let h = t.rect(ofRow: r).height
            if t.rowView(atRow: r, makeIfNecessary: false) != nil { count[h, default: 0] += 1 }
            if sum + h <= 1400 { sum += h; fit += 1 }
        }
        return (count.max { $0.value < $1.value }?.key ?? 0, fit)
    }

    @MainActor
    private static func find(_ v: NSView) -> NSTableView? {
        if let t = v as? NSTableView { return t }
        for s in v.subviews { if let t = find(s) { return t } }
        return nil
    }
}
