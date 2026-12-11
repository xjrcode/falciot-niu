import Foundation

/// ⌃Tab / ⌃⇧Tab: tabs in the order they were last used, most recent first. Pure; tested (SelfTestTabs).
///
/// ⌃Tab starts a walk: the tabs that can be reached (`visible`), in use order, are fixed for the walk; each further
/// Tab while ⌃ is held goes one step further back (⇧ one step the other way, round the ends). Nothing changes the use
/// order during the walk; releasing ⌃ (`commit`) puts the tab reached first. Visited 1, 3, 5 (now on 5): ⌃Tab → 3,
/// Tab again → 1, release; ⌃Tab → 5. ⌃⇧Tab on its own goes to the least recently used tab.
struct TabMRU<ID: Hashable> {
    /// Most recent first. Tabs never shown are not in it; a walk takes them after the used ones, in shown order.
    private(set) var order: [ID] = []
    /// The walk's list (use order, the tab on screen first) and where it is; nil outside a walk.
    private(set) var walk: [ID]?
    private(set) var position = 0

    var walking: Bool { walk != nil }

    /// A tab was shown (selected, or its connection brought to front): it becomes the most recent. Ignored during a walk.
    mutating func touch(_ id: ID) {
        guard walk == nil else { return }
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
    }

    /// One step of a walk (+1: further back in use; -1: the other way), starting one if none is going on. `visible`:
    /// the tabs that can be reached, in the order they are shown; `current`: the tab on screen. The tab to show, or
    /// nil when there is nowhere to go.
    mutating func step(_ delta: Int, visible: [ID], current: ID?) -> ID? {
        if walk == nil {
            let reachable = Set(visible)
            let used = order.filter { reachable.contains($0) }
            let usedSet = Set(used)
            var list = used + visible.filter { !usedSet.contains($0) }
            if let c = current, let i = list.firstIndex(of: c), i > 0 { list.remove(at: i); list.insert(c, at: 0) }
            guard list.count > 1 else { return nil }
            walk = list
            position = 0
        }
        guard let list = walk, !list.isEmpty else { walk = nil; return nil }
        position = ((position + delta) % list.count + list.count) % list.count
        return list[position]
    }

    /// ⌃ released: the walk ends and the tab it reached becomes the most recent.
    mutating func commit() {
        guard let list = walk else { return }
        let reached = list.indices.contains(position) ? list[position] : nil
        walk = nil
        position = 0
        if let reached { touch(reached) }
    }

    /// Closed tabs leave the order (and a walk going on).
    mutating func keep(_ existing: Set<ID>) {
        order.removeAll { !existing.contains($0) }
        if let list = walk {
            let reached = list.indices.contains(position) ? list[position] : nil
            let kept = list.filter { existing.contains($0) }
            walk = kept.count > 1 ? kept : nil
            position = reached.flatMap { kept.firstIndex(of: $0) } ?? 0
        }
    }
}
