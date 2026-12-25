import SwiftUI
import AppKit

/// The colour of a database in Global SQL: one of a short palette by name, or any other as `#RRGGBB`. Kept in the
/// settings for each connection's database (`GlobalSQLSettings.colours`).
struct SourceColour: Hashable {
    var id: String

    /// Every one reads as text on the editor and on the grid's rows, light and dark (checked by the self-test); in the
    /// order they are given out, neighbours well apart.
    static let palette: [(id: String, title: String, light: UInt32, dark: UInt32)] = [
        ("blue", "Blue", 0x1A62C6, 0x78AEF7),
        ("orange", "Orange", 0xB34700, 0xF2A25C),
        ("green", "Green", 0x1E7A3C, 0x66C988),
        ("purple", "Purple", 0x7A3FB5, 0xC09AF3),
        ("ochre", "Ochre", 0x7A5C00, 0xDBBE4A),
        ("pink", "Pink", 0xB3246B, 0xF28DBC),
        ("teal", "Teal", 0x0B7077, 0x5AC7CF),
        ("red", "Red", 0xBF2B2B, 0xF58A8A),
    ]

    /// The hex value of `#RRGGBB`, nil for a palette name or anything else.
    static func hex(_ id: String) -> UInt32? {
        guard id.count == 7, id.hasPrefix("#") else { return nil }
        return UInt32(id.dropFirst(), radix: 16)
    }

    /// A colour the settings hold; nil for one this version does not know.
    init?(_ id: String) {
        guard Self.hex(id) != nil || Self.palette.contains(where: { $0.id == id }) else { return nil }
        self.id = id
    }

    init?(_ c: NSColor) {
        guard let c = c.usingColorSpace(.sRGB) else { return nil }
        func b(_ x: CGFloat) -> UInt32 { UInt32((min(1, max(0, x)) * 255).rounded()) }
        id = String(format: "#%02X%02X%02X", b(c.redComponent), b(c.greenComponent), b(c.blueComponent))
    }

    var isCustom: Bool { id.hasPrefix("#") }
    var title: String { Self.palette.first { $0.id == id }.map { L($0.title) } ?? id }

    @MainActor private static var made: [String: NSColor] = [:]
    /// The same object every time: the grid compares colours to know what to paint again.
    @MainActor private static func colour(_ key: String, _ make: () -> NSColor) -> NSColor {
        if let c = made[key] { return c }
        let c = make()
        made[key] = c
        return c
    }

    private var pair: (light: UInt32, dark: UInt32) {
        if let h = Self.hex(id) { return (h, h) }
        return Self.palette.first { $0.id == id }.map { ($0.light, $0.dark) } ?? (0x808080, 0x808080)
    }

    /// As a mark: the bar on a column's title, the dot of a source.
    @MainActor var mark: NSColor { Self.colour(id) { Palette.dynamic(pair.light, pair.dark) } }
    /// The bar on the column's cells: lighter than its title's.
    @MainActor var soft: NSColor {
        Self.colour(id + " soft") {
            let p = pair
            return NSColor(name: nil) { a in (Palette.isDark(a) ? NSColor.hexColor(p.dark) : .hexColor(p.light)).withAlphaComponent(0.5) }
        }
    }
    /// As text (its alias in the editor): a chosen colour too close to the background is brought towards the text's.
    @MainActor var text: NSColor {
        Self.colour(id + " text") { Palette.dynamic(Self.readable(pair.light, on: 0xFFFFFF, towards: 0x000000), Self.readable(pair.dark, on: 0x1E1E1E, towards: 0xFFFFFF)) }
    }

    /// `c` mixed with `end` as little as gives 4.5:1 on `ground`.
    static func readable(_ c: UInt32, on ground: UInt32, towards end: UInt32) -> UInt32 {
        for step in 0...10 {
            let t = Double(step) / 10
            var out: UInt32 = 0
            for shift in [16, 8, 0] as [UInt32] {
                let a = Double((c >> shift) & 0xFF), b = Double((end >> shift) & 0xFF)
                out |= UInt32((a + (b - a) * t).rounded()) << shift
            }
            if contrast(out, ground) >= 4.5 { return out }
        }
        return end
    }

    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func light(_ v: UInt32) -> Double {
            func part(_ s: UInt32) -> Double {
                let x = Double((v >> s) & 0xFF) / 255
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * part(16) + 0.7152 * part(8) + 0.0722 * part(0)
        }
        let x = light(a), y = light(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Colours for the sources of a query that have none yet: ones no other source of it has, the least used of all
    /// (`kept`: every source's) first, in the palette's order.
    static func given(_ keys: [String], kept: [String: String]) -> [String: String] {
        var all = kept
        for k in keys where SourceColour(all[k] ?? "") == nil {
            let here = Set(keys.compactMap { all[$0] })
            let uses = Dictionary(grouping: all.values, by: { $0 }).mapValues(\.count)
            let free = palette.map(\.id).filter { !here.contains($0) }
            let from = free.isEmpty ? palette.map(\.id) : free
            all[k] = from.enumerated().min { (uses[$0.element, default: 0], $0.offset) < (uses[$1.element, default: 0], $1.offset) }?.element
        }
        return all
    }
}

/// The colours of the pivot's cells by value (Colours by value): a tint that grows with the value, from nothing at
/// zero, in another hue below zero. Few steps, each made once: the grid compares colours to know what to paint again.
@MainActor
enum HeatColours {
    static let steps = 24

    /// `share`: the value over the largest of its kind, -1…1. Nil at (or next to) zero.
    static func fill(_ share: Double) -> NSColor? {
        let step = Int((min(1, abs(share)) * Double(steps)).rounded())
        guard share.isFinite, step > 0 else { return nil }
        return (share < 0 ? below : above)[step - 1]
    }

    private static let above = made(0x0B5CC7, 0x4D8DF0), below = made(0xC4420B, 0xF08A4B)
    private static func made(_ light: UInt32, _ dark: UInt32) -> [NSColor] {
        (1...steps).map { s in
            let t = CGFloat(s) / CGFloat(steps)
            return NSColor(name: nil) { a in
                Palette.isDark(a) ? NSColor.hexColor(dark).withAlphaComponent(0.46 * t) : NSColor.hexColor(light).withAlphaComponent(0.34 * t)
            }
        }
    }
}

/// The colours of a chart's series, or of a pie's slices: as many as a chart ever draws (`SummaryPlot.maxSeries`, a
/// pie's `limit`), each apart from all the others and neighbours also with red-green colour blindness, light and dark
/// (checked by the self-test). Charts' own are seven and start again. In order: the first ones go to the first series.
@MainActor
enum SeriesColours {
    nonisolated static let palette: [(light: UInt32, dark: UInt32)] = [
        (0x2A5BCA, 0x2478D1),   // blue
        (0xE47114, 0xFA8D42),   // orange
        (0x2BC8BE, 0x00EEEA),   // teal
        (0xCC5F93, 0xEF7AB8),   // pink
        (0xDCB43C, 0xF5D439),   // yellow
        (0x957EF9, 0xA17AF1),   // violet
        (0x329F3E, 0x57CC6D),   // green
        (0xB91B32, 0xE6444B),   // red
        (0x3091B1, 0x57AEDC),   // sky
        (0x703500, 0x975A18),   // brown
        (0x773D84, 0xFDBDEE),   // plum
        (0x646A00, 0x8E9300),   // olive
    ]
    static let all: [Color] = palette.map { Color(nsColor: Palette.dynamic($0.light, $0.dark)) }

    /// The text over each: black or white, whichever stands out more.
    static let inks: [Color] = palette.map { Color(nsColor: Palette.dynamic(ink($0.light), ink($0.dark))) }
    nonisolated static func ink(_ c: UInt32) -> UInt32 {
        SourceColour.contrast(c, 0x000000) > SourceColour.contrast(c, 0xFFFFFF) ? 0x000000 : 0xFFFFFF
    }

    /// The colours of `n` series, in order.
    static func first(_ n: Int) -> [Color] { (0..<max(1, n)).map { all[$0 % all.count] } }
}

/// The system's colour panel for a source's own colour. The app holds what the panel changes, not the popover it was
/// opened from: a click on the panel closes the popover.
@MainActor
final class SourceColourPanel: NSObject {
    static let shared = SourceColourPanel()
    private var change: ((SourceColour) -> Void)?

    func open(_ now: SourceColour?, change: @escaping (SourceColour) -> Void) {
        let p = NSColorPanel.shared
        // Nothing hears of the colour it opens with.
        self.change = nil
        p.setTarget(self)
        p.setAction(#selector(picked(_:)))
        p.showsAlpha = false
        // Once the pointer lets go of a colour, not at every one it passes over: each is saved in the settings.
        p.isContinuous = false
        if let now { p.color = now.mark }
        self.change = change
        p.makeKeyAndOrderFront(nil)
    }

    @objc private func picked(_ p: NSColorPanel) {
        guard let c = SourceColour(p.color) else { return }
        change?(c)
    }
}
