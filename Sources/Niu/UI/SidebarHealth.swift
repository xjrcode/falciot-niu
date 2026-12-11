import AppKit
import SwiftUI
import os

/// A check of the sidebar list (an `NSOutlineView` that SwiftUI fills, flat: every row of the outline is a row of the
/// list, drawn at its level by Niu, `SidebarIndent`): an open database of a connected connection always has rows
/// under it when no search is on (Keys and Console, Shell, its objects, or a spinner, an error or "No tables"), so a
/// database row drawn without its chevron, or open with no rows under it, means the drawn list no longer matches the
/// model. When that is seen, one line goes to the system log (subsystem `local.niu.app`, category `sidebar`): ids
/// and counts only, never a name, host or key. Nothing is redrawn: the list has no state of its own that could be
/// stuck (no row of it can be opened or closed by the list), so a finding is evidence for a fix, not something to heal.
/// Checked after every change of what the connected connections hold (`SidebarHealthProbe`), on rows drawn only.
@MainActor
enum SidebarHealth {
    static let log = Logger(subsystem: "local.niu.app", category: "sidebar")
    /// Reports also printed to stdout (scenes read them).
    static var echo = false
    private(set) static var reports = 0
    /// Scenes only: more rows to expect children under (a leaf row, to see a report made from the real list).
    static var testWanted: Set<SidebarSelection> = []

    /// One drawn row, as the outline view has it.
    struct DrawnRow: Equatable {
        let value: SidebarSelection?
        let expandable: Bool
        let expanded: Bool
        let children: Int
    }

    /// A database row that should have rows under it and is drawn without.
    struct Finding: Equatable {
        let connection: UUID
        let row: DrawnRow
    }

    /// The database rows of `wanted` (open databases of connected connections) drawn with no triangle, or open with no
    /// children. Rows not drawn are not judged.
    nonisolated static func findings(_ rows: [DrawnRow], wanted: Set<SidebarSelection>) -> [Finding] {
        rows.compactMap { r in
            guard let v = r.value, wanted.contains(v), case .item(let id, _) = v else { return nil }
            return !r.expandable || (r.expanded && r.children == 0) ? Finding(connection: id, row: r) : nil
        }
    }

    /// The rows the model says must have children: the header row of each open, connected database, under a
    /// connection that is open in the sidebar. None during a search (it can rightly leave a database empty).
    static func wanted(_ main: MainModel) -> Set<SidebarSelection> {
        guard main.search.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        var out = Set<SidebarSelection>()
        for (id, ws) in main.workspaces where ws.state == .ready && ws.hasSeveralDatabases && main.isOpen("c:" + id.uuidString) {
            for s in ws.openSpaces where s.state == .ready && main.isOpen("s:" + s.id.uuidString) {
                out.insert(.item(id, s.key("space")))
            }
        }
        return out
    }

    /// The rows the outline view has made (the ones drawn, or about to be), with what each stands for.
    static func drawnRows(_ o: NSOutlineView) -> [DrawnRow] {
        func anchor(_ v: NSView) -> SidebarSelection? {
            if let a = v as? RowAnchorView, let value = a.value { return value }
            for s in v.subviews { if let f = anchor(s) { return f } }
            return nil
        }
        func level(_ v: NSView) -> RowLevelView? {
            if let l = v as? RowLevelView { return l }
            for s in v.subviews { if let f = level(s) { return f } }
            return nil
        }
        // Every row is at the list's top level and says its own level and chevron. A row's children are the rows
        // after it at a deeper level; a row whose next row is not drawn is left out (it cannot be judged).
        let views = (0..<o.numberOfRows).map { o.rowView(atRow: $0, makeIfNecessary: false) }
        let levels = views.map { $0.flatMap(level) }
        return views.indices.compactMap { r -> DrawnRow? in
            guard let view = views[r], let l = levels[r] else { return nil }
            var children = 0
            var next = r + 1
            while next < views.count, let n = levels[next], n.level > l.level { children += 1; next += 1 }
            if next < views.count && views[next] == nil { return nil }
            return DrawnRow(value: anchor(view), expandable: l.disclosure != nil, expanded: l.disclosure == true, children: children)
        }
    }

    /// The rows of the list's outline view that it could open or close by itself (none: the outline is flat).
    static func expandableRows(_ o: NSOutlineView) -> Int {
        (0..<o.numberOfRows).filter { r in o.item(atRow: r).map { o.isExpandable($0) } ?? false }.count
    }

    /// Looks at the drawn sidebar once and reports what does not match. Returns the findings.
    @discardableResult
    static func check(_ main: MainModel) -> [Finding] {
        guard let o = main.sidebarOutline?() else { return [] }
        let wanted = wanted(main).union(testWanted)
        guard !wanted.isEmpty else { return [] }
        let rows = drawnRows(o)
        let found = findings(rows, wanted: wanted)
        for f in found {
            reports += 1
            let ws = main.workspaces[f.connection]
            let space = ws?.openSpaces.first { f.row.value == .item(f.connection, $0.key("space")) }
            let line = "open database drawn without its rows: connection #\(f.connection.uuidString.prefix(8)), "
                + "chevron \(f.row.expandable ? "yes" : "no"), open \(f.row.expanded ? "yes" : "no"), children \(f.row.children), "
                + "databases open \(ws?.openSpaces.count ?? 0), listed \(space?.itemsLoaded == true ? "yes" : "no"), "
                + "loading \(space?.loadingItems == true ? "yes" : "no"), objects \(space?.items.count ?? 0), queues \(space?.queues.count ?? 0), "
                + "connected \(main.workspaces.count), rows drawn \(rows.count) of \(o.numberOfRows), rows the list could fold \(expandableRows(o))"
            log.error("\(line, privacy: .public)")
            if echo { print("sidebar-health: \(line)") }
        }
        return found
    }
}

/// Checks the drawn sidebar (`SidebarHealth`) a moment after what the connected connections hold changes: their
/// state, open databases, listings, queues, sections open or closed. Observes only those, in its own small view.
@MainActor
struct SidebarHealthProbe: View {
    let main: MainModel
    @State private var generation = 0

    private var signature: String {
        var parts: [String] = [main.search.isEmpty ? "" : "search", "\(main.collapsed.count)"]
        for (id, ws) in main.workspaces.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            parts.append("\(id.uuidString.prefix(8)) \(ws.state) \(ws.openSpaces.count)")
            for s in ws.openSpaces {
                parts.append("\(s.state) \(s.itemsLoaded) \(s.loadingItems) \(s.items.count) \(s.queues.count) \(s.itemsError != nil)")
            }
        }
        return parts.joined(separator: "|")
    }

    var body: some View {
        Color.clear
            .onChange(of: signature, initial: true) { _, _ in
                generation += 1
                let g = generation
                // Once the list has laid the change out, and again after a late layout.
                for delay in [0.6, 2.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        MainActor.assumeIsolated {
                            guard g == generation else { return }
                            SidebarHealth.check(main)
                        }
                    }
                }
            }
    }
}
