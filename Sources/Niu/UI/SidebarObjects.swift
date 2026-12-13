import SwiftUI
import AppKit

/// The kinds of object the sidebar lists, each with its symbol and its colour. The symbol tells the kinds apart on
/// its own; the colour is a second cue, never the only one. Every colour is at least 3:1 against the sidebar's
/// backgrounds and its selection band, light and dark (checked by the self-test; values in mechanics.json):
/// - tables and collections blue, views purple, materialized views teal, functions and procedures orange, sequences
///   and enum types green, queues pink, Redis keys and saved queries amber, system objects grey;
/// - the rows that open a tool rather than an object (Shell, Console, Roles, Replication Slots) keep the neutral icon
///   grey of the chrome.
enum SidebarObjectKind: String, CaseIterable, Sendable {
    case table, view, materializedView, system, collection
    case function, procedure, aggregate, windowFunction
    case sequences, enumTypes, queue, pausedQueue, keys, savedQueries

    /// The symbol's name (in tabs, privileges and the sidebar).
    var symbol: String { sidebarSymbol.rawValue }

    /// The symbol, in the sidebar's table of symbols (`SidebarSymbol`, with the ink each draws).
    var sidebarSymbol: SidebarSymbol {
        switch self {
        case .table, .system: return .table
        case .view: return .view
        case .materializedView: return .materializedView
        case .collection: return .document
        case .function, .windowFunction: return .function
        case .procedure: return .gear
        case .aggregate: return .sum
        case .sequences: return .number
        case .enumTypes: return .list
        case .queue: return .tray
        case .pausedQueue: return .paused
        case .keys: return .key
        case .savedQueries: return .bookmark
        }
    }

    /// A view: a dashed rectangle over a solid one, a virtual copy of other tables (the eye read as show / hide); its
    /// shape is unlike the table's grid at 14 pt. A materialized view: the same with both outlines solid, as its rows
    /// are stored. (Chosen over a table with a badge, whose badge is a speck at 14 pt and widens the icon, and
    /// stacked rectangles, which read as layers.)
    static let viewSymbol = SidebarSymbol.view.rawValue
    static let materializedViewSymbol = SidebarSymbol.materializedView.rawValue

    /// The colour, light and dark (0xRRGGBB).
    var hex: (light: UInt32, dark: UInt32) {
        switch self {
        case .table, .collection: return (0x1C5FC4, 0x6FA8FF)
        case .view: return (0x7A3DB8, 0xC59BFF)
        case .materializedView: return (0x0A7A72, 0x4CCFC2)
        case .function, .procedure, .aggregate, .windowFunction: return (0xA35400, 0xFFAE57)
        case .sequences, .enumTypes: return (0x2E7A36, 0x78D687)
        case .queue, .pausedQueue: return (0xB02D6E, 0xFF8CC4)
        case .keys, .savedQueries: return (0x8A5F00, 0xF2C14E)
        case .system: return (0x6B6B70, 0xA3A3A8)
        }
    }

    var nsColor: NSColor { Palette.dynamic(hex.light, hex.dark) }
    var color: Color { Color(nsColor: nsColor) }

    /// A table, view or collection of a database (`mongo`: a collection rather than a table).
    static func of(_ t: TableRef, mongo: Bool = false) -> SidebarObjectKind {
        switch t.kind {
        case .system: return .system
        case .view: return t.materialized ? .materializedView : .view
        case .collection: return .collection
        case .table: return mongo ? .collection : .table
        }
    }

    static func of(_ r: RoutineRef) -> SidebarObjectKind {
        switch r.kind {
        case .function: return .function
        case .procedure: return .procedure
        case .aggregate: return .aggregate
        case .window: return .windowFunction
        }
    }

    /// The sidebar's backgrounds the colours are checked against: the list (active and background window, measured)
    /// and the selection band (`Palette.selection`), plus white and the window's dark grey.
    static let lightBackgrounds: [UInt32] = [0xFFFFFF, 0xFBFBFB, 0xF4F4F3, 0xDCDCDE]
    static let darkBackgrounds: [UInt32] = [0x1E1E1E, 0x2B2B2B, 0x353432, 0x46464A]
}

extension Image {
    /// The symbol of an object kind in its colour, as a sidebar row's icon (`SidebarSymbolIcon`).
    @MainActor static func object(_ kind: SidebarObjectKind) -> some View {
        SidebarSymbolIcon(kind.sidebarSymbol).foregroundStyle(kind.color)
    }
}

extension EnvironmentValues {
    /// Settings › Appearance › Sidebar › Group objects by type (View › Group Objects by Type): a database's objects
    /// in Tables, Views, Functions… folders (on, the default), or in one alphabetical list.
    @Entry var sidebarGroupsObjects: Bool = true
}
