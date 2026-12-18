import SwiftUI

/// Every SF Symbol a sidebar row shows as its icon, with the ink it draws: the one table of the sidebar's symbols.
///
/// A symbol's nominal size says little about the ink it draws: at one font size the widest symbol's ink is well over
/// twice the narrowest's. Every symbol is drawn at the density's one size (`SidebarDensity.iconHeight`) and its ink is
/// centred in the icon slot, which is as wide as the median of these ink widths (`medianInkWidth`,
/// `SidebarDensity.iconWidth`): a narrower symbol has more space on both sides, and one that would be wider is drawn
/// smaller, exactly as wide as the slot (`fontSize`, `SidebarSymbolIcon`).
///
/// `ink` is measured, not nominal: SwiftUI's `Image(systemName:)` at `.system(size: 100)` drawn by `ImageRenderer` at
/// 4x, the box of its pixels at least half opaque, in points per point of font size: the ink's width and height, and
/// the space between the ink's right edge and the image's own trailing edge. The self-test draws every case through
/// `SidebarSymbolIcon` at every density and fails if its ink is not the width the table gives or not centred in the
/// slot, so a system update that redraws a symbol is caught; a symbol added to the sidebar needs a case here (the rows
/// take a `SidebarSymbol`).
enum SidebarSymbol: String, CaseIterable, Sendable {
    case table = "tablecells"
    case view = "rectangle.on.rectangle.dashed"
    case materializedView = "rectangle.on.rectangle"
    case document = "doc.text"
    case function = "function"
    case gear = "gearshape"
    case sum = "sum"
    case number = "number"
    case list = "list.bullet"
    case tray = "tray.full"
    case paused = "pause.circle"
    case key = "key"
    case bookmark = "bookmark"
    case database = "cylinder"
    case openDatabase = "cylinder.fill"
    case databases = "cylinder.split.1x2"
    case folder = "folder"
    case people = "person.2"
    case slots = "point.3.connected.trianglepath.dotted"
    case history = "clock.arrow.circlepath"
    case code = "chevron.left.forwardslash.chevron.right"
    case terminal = "terminal"
    case warning = "exclamationmark.triangle"
    case schemas = "square.stack.3d.up"
    /// The Bull parent of a Redis database's queues (it opens the board of every queue).
    case queues = "rectangle.stack"

    struct Ink {
        let width: CGFloat
        let height: CGFloat
        let trailing: CGFloat
    }

    /// The measured ink, per point of font size (see the type's comment).
    var ink: Ink {
        switch self {
        case .table, .terminal: return Ink(width: 1.15, height: 0.9, trailing: 0.1275)
        case .view, .materializedView: return Ink(width: 1.215, height: 0.99, trailing: 0.125)
        case .document: return Ink(width: 0.8225, height: 1.0475, trailing: 0.125)
        case .function: return Ink(width: 1.3025, height: 0.7225, trailing: 0.1275)
        case .gear: return Ink(width: 1.045, height: 1.0425, trailing: 0.0875)
        case .sum: return Ink(width: 0.565, height: 0.9, trailing: 0.125)
        case .number: return Ink(width: 0.875, height: 0.95, trailing: 0.1275)
        case .list: return Ink(width: 0.9825, height: 0.7125, trailing: 0.1275)
        case .tray: return Ink(width: 1.15, height: 0.835, trailing: 0.1275)
        case .paused: return Ink(width: 0.995, height: 0.995, trailing: 0.09)
        case .key: return Ink(width: 0.6525, height: 1.2175, trailing: 0.1275)
        case .bookmark: return Ink(width: 0.6575, height: 1.0475, trailing: 0.1825)
        case .database, .openDatabase, .databases: return Ink(width: 0.84, height: 1.0275, trailing: 0.125)
        case .folder: return Ink(width: 1.1075, height: 0.8925, trailing: 0.1275)
        case .people: return Ink(width: 1.36, height: 0.905, trailing: 0.125)
        case .slots: return Ink(width: 1.0425, height: 0.85, trailing: 0.1275)
        case .history: return Ink(width: 1.0825, height: 0.995, trailing: 0.0875)
        case .code: return Ink(width: 1.3675, height: 0.9225, trailing: 0.1275)
        case .warning: return Ink(width: 1.0225, height: 0.9275, trailing: 0.1025)
        case .schemas: return Ink(width: 0.9975, height: 1.08, trailing: 0.125)
        case .queues: return Ink(width: 1.0225, height: 1.08, trailing: 0.125)
        }
    }

    /// The size the symbol is drawn at: the density's symbol size, or smaller for a symbol whose ink would be wider
    /// than the icon slot (the median ink width): none is drawn wider than the slot.
    func fontSize(_ d: SidebarDensity) -> CGFloat { min(d.iconHeight, d.iconWidth / ink.width) }

    /// The median of the symbols' ink widths, per point of font size: the icon slot's width (`SidebarDensity.iconWidth`).
    static let medianInkWidth: CGFloat = {
        let widths = allCases.map(\.ink.width).sorted()
        let mid = widths.count / 2
        return widths.count % 2 == 1 ? widths[mid] : (widths[mid - 1] + widths[mid]) / 2
    }()
}

/// A sidebar row's symbol, at the density's one symbol size (`iconHeight`), its ink centred in the icon slot
/// (`iconWidth`, the median ink width): a symbol narrower than the slot has the same space on both sides; one that
/// would be wider is drawn smaller, as wide as the slot (`SidebarSymbol.fontSize`).
struct SidebarSymbolIcon: View {
    @Environment(\.sidebarDensity) private var density
    let symbol: SidebarSymbol

    init(_ symbol: SidebarSymbol) { self.symbol = symbol }

    var body: some View {
        let size = symbol.fontSize(density)
        let slot = density.iconWidth
        // The image's own margins are not even: set its ink's right edge where a centred ink ends.
        Image(systemName: symbol.rawValue)
            .font(.system(size: size))
            .frame(width: slot, alignment: .trailing)
            .offset(x: symbol.ink.trailing * size + (symbol.ink.width * size - slot) / 2)
    }
}
