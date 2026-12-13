import SwiftUI

/// Every SF Symbol a sidebar row shows as its icon, with the ink it draws: the one table of the sidebar's symbols.
///
/// A symbol's nominal size says little about the ink it draws: at the same font size the Roles symbol is 1.6 times as
/// wide as the database cylinder, so with the text on a common x the visible space around each icon differed from row
/// to row. Each symbol is therefore drawn at the font size that makes its ink `SidebarDensity.iconWidth` wide (as wide
/// as the connection's badge), unless that would make it taller than `iconHeight`: a tall narrow symbol (the cylinder,
/// a key, a bookmark) stops at that height and stays narrower. Every icon's ink ends `iconGap` before the text, so
/// the space between icon and text is the same on every row; a narrower icon leaves its extra space on the chevron's
/// side (`SidebarSymbolIcon`).
///
/// `ink` is measured, not nominal: SwiftUI's `Image(systemName:)` at `.system(size: 100)` drawn by `ImageRenderer` at
/// 4x, the box of its pixels at least half opaque, in points per point of font size: the ink's width and height,
/// and the space between the ink's right edge and the image's own trailing edge. The self-test draws every case
/// through `SidebarSymbolIcon` at every density and fails if its ink is not the width (or height) and position it
/// should be, so a system update that redraws a symbol is caught; a symbol added to the sidebar needs a case here
/// (the rows take a `SidebarSymbol`, and `SidebarObjectKind.symbol` is a case's name).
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
    case code = "chevron.left.forwardslash.chevron.right"
    case terminal = "terminal"
    case warning = "exclamationmark.triangle"
    case schemas = "square.stack.3d.up"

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
        case .code: return Ink(width: 1.3675, height: 0.9225, trailing: 0.1275)
        case .warning: return Ink(width: 1.0225, height: 0.9275, trailing: 0.1025)
        case .schemas: return Ink(width: 0.9975, height: 1.08, trailing: 0.125)
        }
    }

    /// The font size that draws the symbol `iconWidth` wide, or `iconHeight` tall if that is reached first.
    func fontSize(_ d: SidebarDensity) -> CGFloat {
        min(d.iconWidth / ink.width, d.iconHeight / ink.height)
    }
}

/// A sidebar row's symbol at its size for the density (`SidebarSymbol.fontSize`), in a frame `iconWidth` wide whose
/// trailing edge is the ink's right edge: the text after it (`SidebarLabelStyle`) is then `iconGap` from the ink
/// whatever the symbol, and a narrower symbol's extra space is on the chevron's side.
struct SidebarSymbolIcon: View {
    @Environment(\.sidebarDensity) private var density
    let symbol: SidebarSymbol

    init(_ symbol: SidebarSymbol) { self.symbol = symbol }

    var body: some View {
        let size = symbol.fontSize(density)
        Image(systemName: symbol.rawValue)
            .font(.system(size: size))
            .frame(width: density.iconWidth, alignment: .trailing)
            .offset(x: symbol.ink.trailing * size)
    }
}
