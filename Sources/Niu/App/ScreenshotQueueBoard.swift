import AppKit

/// Invented Bull and BullMQ queues for the board's pictures and checks: no server. Twenty queues in mixed states:
/// some empty, some with failed jobs, two paused, two of Bull (so the sidebar's parent is "Bull"), one whose counts
/// cannot be read ("search-reindex", in the pictures), and one name too long for its card.
enum QueueBoardDemo {
    typealias Q = (name: String, flavor: BullFlavor, paused: Bool, counts: [BullState: Int])

    nonisolated static let queues: [Q] = [
        ("audit-archive", .bullmq, false, [:]),
        ("cache-warmup", .bullmq, false, [.completed: 96]),
        ("emails-digest", .bullmq, false, [.waiting: 14, .active: 2, .completed: 8_420]),
        ("emails-send", .bullmq, false, [.waiting: 37, .active: 4, .delayed: 6, .completed: 12_480, .failed: 3]),
        ("exports-csv", .bullmq, true, [:]),
        ("images-resize", .bull, false, [.active: 1, .completed: 2_310, .failed: 41]),
        ("images-thumbnails", .bullmq, false, [.waiting: 1_204, .active: 8, .completed: 56_002, .failed: 12, .prioritized: 30]),
        ("imports-csv", .bullmq, false, [:]),
        ("invoices-render", .bullmq, false, [.waiting: 3, .completed: 1_930, .failed: 27, .waitingChildren: 5]),
        ("invoices-reminders", .bullmq, false, [.delayed: 240, .completed: 3_118]),
        ("notifications-push-high-priority-eu-west", .bullmq, false, [.waiting: 52, .active: 6, .completed: 248_917, .failed: 1]),
        ("notifications-sms", .bullmq, false, [.completed: 702, .failed: 702]),
        ("orders-export", .bull, false, [.waiting: 2, .completed: 15_337]),
        ("orders-sync", .bullmq, false, [.failed: 9]),
        ("payments-reconcile", .bullmq, false, [.delayed: 1, .completed: 365]),
        ("reports-nightly", .bullmq, false, [.active: 1, .completed: 731, .failed: 4]),
        ("reports-weekly", .bullmq, true, [.paused: 12, .completed: 104]),
        ("search-reindex", .bullmq, false, [.waiting: 9, .completed: 4_410]),
        ("sessions-cleanup", .bullmq, false, [.completed: 20_160]),
        ("webhooks-deliver", .bullmq, false, [.waiting: 88, .active: 12, .delayed: 30, .completed: 91_544, .failed: 412]),
    ]

    /// The queue whose counts fail to read in the pictures, and why.
    nonisolated static let unreadable = "search-reindex"
    nonisolated static let unreadableError = "Connection timed out after 30 s"

    /// The queues as discovery would give them (every state the flavor keeps, 0 where none).
    nonisolated static func infos(prefix: String = "bull") -> [BullQueueInfo] {
        queues.map { q in
            var counts: [BullState: Int] = [:]
            for s in BullState.states(for: q.flavor) { counts[s] = q.counts[s] ?? 0 }
            return BullQueueInfo(prefix: prefix, name: q.name, flavor: q.flavor, isPaused: q.paused, counts: counts)
        }
    }

    /// Failed jobs of `emails-send` for the job table's picture: short ids and names, long reasons.
    nonisolated static func failedJobs() -> [BullJob] {
        let reasons = [
            "Connection timed out after 30 s while waiting for the mail relay at smtp.example.test:587 (attempt 3 of 3); the job is not retried because its attempts are used up",
            "Recipient address rejected: mailbox unavailable for user-7731@example.test (550 5.1.1); the address is marked as bouncing and later sends to it are skipped",
            "Template \"welcome-v2\" not found in the templates folder: was it renamed? Expected one of welcome-v1, welcome-v3, digest, reminder",
            "Rate limit reached: 120 messages per minute for this sender; the next attempt starts after the window resets",
        ]
        let names = ["send-welcome", "default", "send-welcome", "send-receipt", "default", "send-password-reset"]
        return (0..<14).map { i in
            BullJob(id: String(48_211 - i * 37), name: names[i % names.count], data: "{\"to\":\"user-\(7700 + i)@example.test\"}",
                    opts: "{\"attempts\":3}", progress: "0", attemptsMade: 3 - i % 3, timestamp: 1_765_700_000_000 - Int64(i) * 61_000,
                    processedOn: nil, finishedOn: nil, delay: 0, priority: 0, failedReason: reasons[i % reasons.count],
                    stacktrace: [], returnValue: nil, parent: nil, state: .failed, logs: [])
        }
    }
}

extension ScreenshotRunner {
    /// `queue-board`: an invented Redis connection, connected without a server (its session is closed: nothing is
    /// sent anywhere), with the twenty `QueueBoardDemo` queues; the sidebar's Bull row is selected (open, its queues
    /// under it) and its board shown. `NIU_BULL_FILTER=<state raw value>` chooses that filter (e.g. `failed`).
    /// `bull-jobs`: the same connection with the `emails-send` queue's tab on its failed jobs (invented, with long
    /// reasons); prints the job table's column widths (`bull-jobs: columns …`). Use with NIU_SCREENSHOT_WIDTH.
    static let bullViews: Set<String> = ["queue-board", "bull-jobs"]

    static func bullScene(app: AppDelegate, view: String) {
        let (c, ws) = offlineRedis(main: app.main, store: app.store, name: "Jobs", queues: QueueBoardDemo.infos())
        let s = ws.space
        let main = app.main
        main.selectedConnection = c.id
        if view == "queue-board" {
            let filter = ProcessInfo.processInfo.environment["NIU_BULL_FILTER"].flatMap(BullState.init(rawValue:))
            ws.openQueueBoard(in: s, read: demoReader)
            if case .queueBoard(let m)? = ws.activeTab?.content { m.filter = filter }
            main.sidebarSelection = .item(c.id, s.key(WorkspaceModel.queueBoardKey))
            return
        }
        guard var q = s.queues.first(where: { $0.name == "emails-send" }), let d = s.session.redis else { return }
        let jobs = QueueBoardDemo.failedJobs()
        q.counts[.failed] = jobs.count   // the pager and the Failed tab agree with the rows shown
        let m = BullQueueModel(session: s.session, driver: d, queue: q, load: false)
        m.jobs = jobs
        ws.tabs.append(WorkspaceTab(title: q.name, icon: SidebarObjectKind.queue.symbol, content: .queue(m), key: "queue:\(q.id)", spaceID: s.id))
        ws.selectedTab = ws.tabs.last?.id
        main.sidebarSelection = .item(c.id, s.key("queue:\(q.id)"))
        // Auto refresh stays ticked, but its timer would read through the closed session and show "The connection
        // was closed.": stopped (and any such error cleared) while the picture is taken.
        Task { @MainActor in
            for _ in 0..<60 { m.pauseAutoRefresh(); m.error = nil; try? await Task.sleep(for: .milliseconds(250)) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            MainActor.assumeIsolated {
                let roots = NSApp.windows.compactMap { $0.contentView?.superview ?? $0.contentView }
                var tables: [NSTableView] = []
                @MainActor func walk(_ v: NSView) { if let t = v as? NSTableView { tables.append(t) }; v.subviews.forEach(walk) }
                roots.forEach(walk)
                let want = BullJobColumns.current
                if !tables.contains(where: { $0.tableColumns.count == 5 }) { print("bull-jobs: no job table (\(tables.map(\.tableColumns.count)))") }
                for t in tables where t.tableColumns.count == 5 {
                    let widths = t.tableColumns.map { Int($0.width.rounded()) }
                    let fixed = [want.id.ideal, want.name.ideal, want.created.ideal, want.attempts.ideal].map { Int($0.rounded()) }
                    let used = widths.reduce(0, +) + 4 * Int(t.intercellSpacing.width)
                    print("bull-jobs: columns \(widths) (ideal \(fixed)), the first four at their ideal: \(Array(widths.prefix(4)) == fixed), "
                          + "table \(Int(t.bounds.width)) pt, columns and gaps \(used) pt (the rest is the table style's insets)")
                }
            }
        }
    }

    /// The demo queues' counts, as if read: a moment later, and one queue fails with a timeout.
    static let demoReader: @MainActor (BullQueueInfo) async throws -> [BullState: Int] = { q in
        try await Task.sleep(for: .milliseconds(60))
        if q.name == QueueBoardDemo.unreadable { throw DBError(QueueBoardDemo.unreadableError) }
        return q.counts
    }

    /// An invented Redis connection shown as connected, with `queues` in its database and no server: its session is
    /// closed before anything could be sent (every read through it fails at once), its workspace is set ready by hand.
    @discardableResult
    static func offlineRedis(main: MainModel, store: ConnectionStore, name: String, queues: [BullQueueInfo],
                             tag: EnvTag = .staging) -> (ConnectionConfig, WorkspaceModel) {
        var c = ConnectionConfig()
        c.kind = .redis; c.name = name; c.tag = tag
        c.host = "127.0.0.1"; c.port = 1
        store.upsert(c)
        main.resort()
        let session = DBSession(config: c)
        session.close()
        let ws = WorkspaceModel(session: session)
        ws.state = .ready
        let s = ws.primary
        s.rename("db0")
        s.isOpen = true
        s.queues = queues
        s.itemsLoaded = true
        ws.focusedSpaceID = s.id
        main.adopt(ws, c.id)
        return (c, ws)
    }
}
