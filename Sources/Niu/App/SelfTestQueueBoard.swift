import AppKit
import SwiftUI

/// The queue board and the queues' parent in the sidebar, offline (invented queues, `QueueBoardDemo`; no server: the
/// Redis sessions are closed before anything is sent):
/// - as data: the parent's name, the states the board filters by, the cards and what each filter keeps, the totals,
///   the bar's two parts, the job table's column widths, and the colours' contrast;
/// - the board's model: counts read queue by queue, a failing read and a slow one leaving the others alone; the
///   default reader on a closed session fails per queue without sending anything;
/// - the workspace: the parent's row opens the board's tab, a card opens its queue, the tab's auto refresh stops
///   when it leaves;
/// - the real sidebar (off screen): the queues drawn under one parent row with its chevron and count, folding it
///   takes exactly them away, a search still finds a queue by name, and the health check sees the parent's rows.
@MainActor
enum SelfTestQueueBoard {
    static func run(_ check: (Bool, String) -> Void) {
        data(check)
        colours(check)
        columns(check)
        model(check)
        workspace(check)
        sidebar(check)
    }

    private static func queue(_ name: String, _ flavor: BullFlavor, _ counts: [BullState: Int], paused: Bool = false) -> BullQueueInfo {
        BullQueueInfo(prefix: "bull", name: name, flavor: flavor, isPaused: paused, counts: counts)
    }

    static func data(_ check: (Bool, String) -> Void) {
        let mq = queue("emails-send", .bullmq, [.completed: 1_200, .failed: 3, .waiting: 4])
        let empty = queue("invoices-render", .bullmq, [:])
        let old = queue("orders-sync", .bull, [.failed: 2, .waiting: 5])
        let paused = queue("reports-nightly", .bullmq, [.paused: 4], paused: true)
        check(QueueBoard.title([]) == "Bull" && QueueBoard.title([mq, paused]) == "BullMQ" && QueueBoard.title([mq, old]) == "Bull"
              && QueueBoard.title([old]) == "Bull",
              "queue board: the parent is \"BullMQ\" only when every queue found is BullMQ, else \"Bull\"")
        check(QueueBoard.states([mq, old]) == [.active, .waiting, .waitingChildren, .prioritized, .completed, .failed, .delayed, .paused]
              && QueueBoard.states([old]) == [.active, .waiting, .completed, .failed, .delayed, .paused],
              "queue board: it filters by the states the driver counts, in the board's order (no prioritized or waiting children for Bull only)")

        // The refreshed counts replace the ones found with the queue; a queue whose read failed has none.
        let all = [mq, empty, old, paused]
        let cards = QueueBoard.cards(all, counts: [mq.id: [.completed: 1_300, .failed: 5]], errors: [old.id: "Connection timed out after 30 s"])
        check(cards.map(\.queue.name) == all.map(\.name) && cards[0].total == 1_305 && cards[0].failed == 5 && cards[1].total == 0
              && cards[2].counts == nil && cards[2].total == nil && cards[2].error != nil && cards[3].total == 4,
              "queue board: one card per queue in order, with the counts last read (else the ones found), none when the read failed")
        let failed = QueueBoard.shown(cards, filter: .failed).map(\.queue.name)
        let pausedOnly = QueueBoard.shown(cards, filter: .paused).map(\.queue.name)
        check(QueueBoard.shown(cards, filter: nil).count == 4 && failed == ["emails-send"] && pausedOnly == ["reports-nightly"]
              && QueueBoard.shown(cards, filter: .delayed).isEmpty,
              "queue board: All keeps every queue, a state only the queues with jobs in it (a queue that could not be read: All only)")
        let totals = QueueBoard.totals(cards)
        check(totals[.failed] == 5 && totals[.completed] == 1_300 && totals[.paused] == 4 && totals[.waiting] == nil,
              "queue board: the filters' totals add the queues whose counts are known")

        // The bar.
        let w: CGFloat = 300
        func seg(_ p: QueueBarPart, _ x: CGFloat) -> QueueBarSegment { QueueBarSegment(part: p, width: x) }
        let none = QueueBoard.bar([:], width: w), unknown = QueueBoard.bar(nil, width: w)
        let clean = QueueBoard.bar([.completed: 10], width: w), allBad = QueueBoard.bar([.failed: 7], width: w)
        let half = QueueBoard.bar([.completed: 50, .failed: 50], width: w)
        let speck = QueueBoard.bar([.completed: 99_999, .failed: 1], width: w)
        let mixed = QueueBoard.bar([.completed: 15, .active: 5, .waiting: 6, .delayed: 3, .paused: 1, .failed: 10], width: w)
        check(none.isEmpty && unknown.isEmpty && clean == [seg(.completed, w)] && allBad == [seg(.failed, w)]
              && half == [seg(.completed, 150), seg(.failed, 150)] && speck == [seg(.completed, w - 3), seg(.failed, 3)],
              "queue board: the bar is the grey track alone with no jobs, one colour when every job is in one state, in proportion otherwise, at least 3 pt a part")
        check(mixed == [seg(.completed, 112.5), seg(.active, 37.5), seg(.pending, 75), seg(.failed, 75)],
              "queue board: the bar goes completed (green), active (orange), pending (blue: waiting, delayed, paused…), failed (red): \(mixed.map(\.width))")
        // A job coming in: blue appears, turns orange, ends in green; the widths always fill the bar.
        let steps: [[BullState: Int]] = [[.completed: 9], [.completed: 9, .waiting: 1], [.completed: 9, .active: 1], [.completed: 10]]
        let seen = steps.map { QueueBoard.bar($0, width: w) }
        let filled = seen.allSatisfy { abs($0.reduce(0) { $0 + $1.width } - w) < 0.001 }
        check(seen.map { $0.map(\.part) } == [[.completed], [.completed, .pending], [.completed, .active], [.completed]] && filled,
              "queue board: a job that comes in shows as a blue part, then orange while it runs, then joins the green one")

        let n = QueueBoard.number(1_234_567)
        check(n.filter(\.isNumber) == "1234567" && n.count > 7 && QueueBoard.jobs(1) == L("1 Job")
              && QueueBoard.jobs(2_048) == String(format: L("%@ Jobs"), QueueBoard.number(2_048)),
              "queue board: counts are in the app's number format, thousands separated (\(n))")
    }

    static func colours(_ check: (Bool, String) -> Void) {
        let c = SelfTestJSONColors.contrast
        let light = (card: Theme.bullCardHex.light, track: Theme.bullTrackHex.light)
        let dark = (card: Theme.bullCardHex.dark, track: Theme.bullTrackHex.dark)
        // The vivid green and red on a light card are the knowing exceptions to 3:1 and 4.5:1 (see
        // `Theme.bullHealthyHex`): they only have to stay clearly apart from the card and the track.
        let vivid = [c(Theme.bullHealthyHex.light, light.card), c(Theme.bullHealthyHex.light, light.track),
                     c(Theme.bullFailedHex.light, light.card), c(Theme.bullFailedHex.light, light.track)]
        let parts = [c(Theme.bullHealthyHex.dark, dark.card), c(Theme.bullHealthyHex.dark, dark.track),
                     c(Theme.bullFailedHex.dark, dark.card), c(Theme.bullFailedHex.dark, dark.track),
                     c(Theme.bullActiveHex.light, light.card), c(Theme.bullActiveHex.light, light.track),
                     c(Theme.bullPendingHex.light, light.card), c(Theme.bullPendingHex.light, light.track),
                     c(Theme.bullActiveHex.dark, dark.card), c(Theme.bullActiveHex.dark, dark.track),
                     c(Theme.bullPendingHex.dark, dark.card), c(Theme.bullPendingHex.dark, dark.track)]
        let text = [c(Theme.bullFailedHex.dark, dark.card)]
        let f = { (v: [Double]) in v.map { String(format: "%.2f", $0) }.joined(separator: " ") }
        check(parts.allSatisfy { $0 >= 3 } && text.allSatisfy { $0 >= 4.5 }
              && vivid[0] >= 1.9 && vivid[1] >= 1.6 && vivid[2] >= 3 && vivid[3] >= 2.5,
              "queue board: the bar's parts are at least 3:1 on the card and its track (\(f(parts))), the light card's vivid green at least 1.9:1 and 1.6:1 and red 3:1 and 2.5:1 (\(f(vivid))), and the dark red \"FAILED\" text 4.5:1 (\(f(text)))")
    }

    static func columns(_ check: (Bool, String) -> Void) {
        func text(_ s: String, _ f: NSFont) -> CGFloat { (s as NSString).size(withAttributes: [.font: f]).width }
        let small = NSFont.systemFont(ofSize: 11), mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        var notes: [String] = []
        var ok = true
        // The titles of the three languages (the widest one decides).
        for titles in [["ID", "Name", "Created", "Attempts"], ["ID", "Nombre", "Creado", "Intentos"], ["ID", "Nom", "Creat", "Intents"]] {
            let w = BullJobColumns.make(titles: titles)
            let four = [w.id, w.name, w.created, w.attempts]
            let fits = w.created.ideal >= text(BullJobColumns.widestTimestamp, small) && w.id.ideal >= text("8888888", mono)
                && w.attempts.ideal >= text(titles[3], small) + BullJobColumns.headerPadding
                && w.name.ideal >= text(BullJobColumns.typicalName, NSFont.systemFont(ofSize: 12))
            let capped = four.allSatisfy { $0.max == $0.ideal && $0.min <= $0.ideal }
            let sum = four.map(\.ideal).reduce(0, +)
            ok = ok && fits && capped && sum < 420 && w.restMin >= 120
            notes.append("\(titles[3]): " + four.map { "\(Int($0.ideal))" }.joined(separator: "/") + " = \(Int(sum))")
        }
        check(ok, "bull jobs: ID, Name, Created and Attempts are as wide as their content and titles and never wider (ideal = maximum), the last column has no maximum (\(notes.joined(separator: "; ")) pt)")
    }

    /// Runs the main run loop for up to `seconds`, until `done`.
    private static func pump(_ seconds: Double, until done: @MainActor () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { break }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    static func model(_ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        let main = MainModel(store: store)
        let (c, ws) = ScreenshotRunner.offlineRedis(main: main, store: store, name: "selftest queue board", queues: QueueBoardDemo.infos())
        defer { main.disconnect(c.id); store.remove(c) }
        let s = ws.space
        // A failing read and a slow one: the others' counts arrive meanwhile.
        let read: @MainActor (BullQueueInfo) async throws -> [BullState: Int] = { q in
            if q.name == "orders-sync" { throw DBError("Connection timed out after 30 s") }
            if q.name == "reports-nightly" { try await Task.sleep(for: .milliseconds(1_500)); return [.completed: 999] }
            return [.completed: q.name.count]
        }
        let slowID = s.queues.first { $0.name == "reports-nightly" }?.id ?? ""
        let m = QueueBoardModel(space: s, read: read)
        m.refresh()
        pump(0.6) { m.reading == [slowID] }
        let cards = m.cards
        let quick = cards.filter { $0.queue.name != "orders-sync" && $0.queue.name != "reports-nightly" }
        let slow = cards.first { $0.queue.name == "reports-nightly" }
        let broken = cards.first { $0.queue.name == "orders-sync" }
        check(m.reading == [slowID] && quick.allSatisfy { $0.counts == [.completed: $0.queue.name.count] }
              && broken?.counts == nil && broken?.error == "Connection timed out after 30 s" && slow?.counts?[.completed] == 731,
              "queue board: each queue's counts arrive on their own; a failing one shows its error, a slow one keeps its counts until its read comes back (\(m.reading.count) still reading)")
        pump(3) { !m.loading }
        check(!m.loading && m.cards.first { $0.queue.name == "reports-nightly" }?.counts == [.completed: 999],
              "queue board: the slow queue's counts arrive in the end")
        check(m.space.queues.first { $0.name == "reports-nightly" }?.counts == [.completed: 999],
              "queue board: the counts the board reads reach the sidebar's rows of the queues")

        // The default reader on a closed session: every queue fails at once, nothing is sent.
        let real = QueueBoardModel(space: s)
        // Auto refresh is on by default; its timer runs only while the board is on screen, and the choice survives.
        let fresh = real.autoRefresh && !real.isPolling
        real.resumeAutoRefresh()
        let onScreen = real.isPolling
        real.pauseAutoRefresh()
        let offScreen = real.autoRefresh && !real.isPolling
        real.setAutoRefresh(false); real.resumeAutoRefresh()
        let off = !real.autoRefresh && !real.isPolling
        real.setAutoRefresh(true); real.pauseAutoRefresh()
        check(fresh && onScreen && offScreen && off,
              "queue board: Auto refresh is on by default, polls only while the board is on screen, and stays off once turned off")
        real.refresh()
        pump(3) { !real.loading }
        check(!real.loading && real.cards.allSatisfy { $0.counts == nil && $0.error != nil },
              "queue board: the counts are read through the database's session (closed here: each queue fails on its own, with its message)")
    }

    static func workspace(_ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        let main = MainModel(store: store)
        let (c, ws) = ScreenshotRunner.offlineRedis(main: main, store: store, name: "selftest bull workspace", queues: QueueBoardDemo.infos())
        defer { main.disconnect(c.id); store.remove(c) }
        let s = ws.space
        let key = s.key(WorkspaceModel.queueBoardKey)
        let read: @MainActor (BullQueueInfo) async throws -> [BullState: Int] = { $0.counts }
        ws.openQueueBoard(in: s, read: read)
        guard case .queueBoard(let board)? = ws.activeTab?.content else { check(false, "queue board: the board's tab opens"); return }
        let tabs = ws.tabs.count
        let reopened = ws.openItem(key)
        check(ws.rowExists(key) && reopened && ws.tabs.count == tabs && ws.activeTab?.key == key && ws.activeTab?.title == "Bull",
              "queue board: the parent's row stands for the board's tab (one per database, titled \"Bull\" here)")
        if let q = s.queues.first(where: { $0.name == "emails-send" }) {
            board.open?(q)
            check(ws.activeTab?.key == s.key("queue:\(q.id)"), "queue board: a card opens its queue's tab, as its sidebar row does")
            ws.tabs.removeAll { if case .queue = $0.content { return true }; return false }
        }
        board.setAutoRefresh(true)
        ws.tabs.removeAll { $0.key == key }
        check(!board.autoRefresh, "queue board: the board's auto refresh stops when its tab leaves")
        s.queues = []
        check(!ws.rowExists(key) && !ws.openItem(key), "queue board: no queues, no parent row and no board")
    }

    static func sidebar(_ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        let main = MainModel(store: store)
        main.screenshot = false
        let queues = QueueBoardDemo.infos()
        let (c, ws) = ScreenshotRunner.offlineRedis(main: main, store: store, name: "selftest bull sidebar", queues: queues)
        defer { main.disconnect(c.id); store.remove(c) }
        let s = ws.space
        let w = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 320, height: 1400), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SidebarView().environment(store).environment(main).frame(width: 320, height: 1400))
        w.contentView = host
        w.orderBack(nil)
        defer { w.orderOut(nil); w.close() }
        func settle(_ seconds: Double) {
            pump(seconds)
            host.layoutSubtreeIfNeeded()
        }
        let parent = SidebarSelection.item(c.id, s.key(WorkspaceModel.queueBoardKey))
        let rows = queues.map { SidebarSelection.item(c.id, s.key("queue:\($0.id)")) }
        /// The parent's row as drawn (its chevron and the rows under it), and the selectable rows in order.
        func read() -> (parent: SidebarHealth.DrawnRow?, order: [SidebarSelection]) {
            guard let o = main.sidebarOutline?() else { return (nil, []) }
            o.layoutSubtreeIfNeeded()
            for r in 0..<o.numberOfRows { _ = o.rowView(atRow: r, makeIfNecessary: true) }
            return (SidebarHealth.drawnRows(o).first { $0.value == parent }, main.sidebarRowsInOrder?() ?? [])
        }
        settle(1.5)
        let full = read()
        let at = full.order.firstIndex(of: parent)
        let under = at.map { Array(full.order.dropFirst($0 + 1).prefix(rows.count)) } ?? []
        SidebarHealth.testWanted = [parent]
        let findings = SidebarHealth.check(main)
        SidebarHealth.testWanted = []
        check(full.parent?.expandable == true && full.parent?.expanded == true && full.parent?.children == rows.count && under == rows
              && findings.isEmpty,
              "bull sidebar: the \(rows.count) queues are drawn under one parent row, open, with its chevron (\(full.parent.map { "chevron \($0.expandable), open \($0.expanded), \($0.children) under it" } ?? "not drawn"))")

        // Folding it (its key is the Queues folder's: the open state is kept as a folder's) takes exactly its queues away.
        let key = "f:\(c.id.uuidString):queues"
        main.toggle(key)
        settle(1)
        let folded = read()
        main.toggle(key)
        settle(1)
        check(folded.parent?.expandable == true && folded.parent?.expanded == false && full.order.count - folded.order.count == rows.count
              && !folded.order.contains { rows.contains($0) },
              "bull sidebar: folding the parent takes exactly its \(rows.count) queue rows away (\(full.order.count) → \(folded.order.count) rows)")

        // A search still finds a queue by name: the parent and that queue alone.
        main.search = "invoices-ren"
        settle(1)
        let found = read()
        main.search = ""
        settle(0.5)
        let invoice = rows[queues.firstIndex { $0.name == "invoices-render" } ?? 0]
        let foundAt = found.order.firstIndex(of: parent)
        check(foundAt.map { found.order.count > $0 + 1 && found.order[$0 + 1] == invoice } == true
              && found.order.filter { rows.contains($0) } == [invoice] && found.parent?.children == 1,
              "bull sidebar: a search finds a queue by name, under its parent")
    }
}
