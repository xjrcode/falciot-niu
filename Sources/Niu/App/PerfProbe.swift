import AppKit

/// `--perf-probe`: the person's own connections, opened read-only (see `ReadOnlyRun`) to measure what they feel:
/// opening a table or collection, scrolling its grid both ways, the row panel, switching a collection's views. The
/// plan comes in NIU_PROBE_PLAN, steps separated by ";", each "kind|connection|object":
/// - `table|OMS 2|orders`: a table of the connection named "OMS 2" (any engine);
/// - `mongo|*|events`: a collection of that name in a MongoDB connection (the first one that has it; "*" or a name);
/// - `redis|cache|`: the Keys view of a Redis connection;
/// - `bigquery|*|`: one table of a BigQuery connection, the first of 50 MB or less by its metadata (free); opening it
///   runs the query job the app runs (billed), at most `ReadOnlyRun.bigQueryJobs` in the whole run.
/// Connection and object names are matched without case; a name that does not match is reported "not found" and no
/// other names are listed. Prints `probe: …` lines with timings, counts, column types and value sizes, never a value
/// or a name the plan did not give. The window stays behind the others; the run quits when the plan is done.
@MainActor
enum PerfProbe {
    private static var app: AppDelegate!
    private static var plan: [[String]] = []
    private static var failures = 0
    private static var started = Date()
    private static var dialogOwnersAtStart: [String: Int]?
    /// The app's preferences at the start, compared at the end (the person's own app shares them and may write them
    /// meanwhile, a moved window for one: a difference is reported, not assumed to be the probe's).
    private static var defaultsAtStart: NSDictionary = [:]
    private static func defaultsNow() -> NSDictionary {
        (Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]) as NSDictionary
    }

    static func out(_ s: String) { print("probe: \(s)") }

    static func start(app: AppDelegate) {
        setvbuf(stdout, nil, _IOLBF, 0)
        self.app = app
        started = Date()
        app.window?.orderBack(nil)
        MainStallWatch.shared.start()
        dialogOwnersAtStart = systemDialogOwners()
        defaultsAtStart = defaultsNow()
        plan = (ProcessInfo.processInfo.environment["NIU_PROBE_PLAN"] ?? "").split(separator: ";").map {
            $0.split(separator: "|", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
        }
        let kinds = Dictionary(grouping: app.store.connections, by: { $0.kind.rawValue }).mapValues(\.count)
        out("profile: \(app.store.connections.count) connections (\(kinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { next(0) } }
    }

    // MARK: plan

    private static func next(_ i: Int) {
        guard i < plan.count else { return finish() }
        let step = plan[i] + ["", "", ""]
        let done = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { next(i + 1) } } }
        out("— step \(i + 1): \(step[0]) \(step[1]) \(step[2])")
        switch step[0] {
        case "table": openObject(kind: nil, connection: step[1], object: step[2], done: done)
        case "mongo": openObject(kind: .mongo, connection: step[1], object: step[2], done: done)
        case "bigquery": openObject(kind: .bigquery, connection: step[1], object: step[2], done: done)
        case "redis": openRedis(connection: step[1], done: done)
        default: out("unknown step"); done()
        }
    }

    private static func finish() {
        let blocked = ReadOnlyRun.blocked, refused = ReadOnlyRun.refused
        out("writes blocked: \(blocked.isEmpty ? "none" : blocked.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", "))")
        out("commands refused: \(refused.isEmpty ? "none" : refused.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", "))")
        let jobs = ReadOnlyRun.bigQueryJobsSent
        if !jobs.isEmpty { out("bigquery query jobs: \(jobs.count), scanned \(jobs.map { $0 < 0 ? "?" : bytes($0) }.joined(separator: ", "))") }
        let now = defaultsNow()
        let keys = Set((defaultsAtStart.allKeys + now.allKeys).compactMap { $0 as? String })
        let changed = keys.filter { !((defaultsAtStart[$0] as AnyObject?)?.isEqual(now[$0]) ?? (now[$0] == nil)) }.count
        out("app preferences: \(changed == 0 ? "unchanged" : "\(changed) of \(keys.count) keys differ") (\(keys.count) keys)")
        let stalls = MainStallWatch.shared.stalls
        out("main-thread stalls over 100 ms: \(stalls.count)")
        for s in stalls.sorted(by: { $0.ms > $1.ms }).prefix(40) { out(String(format: "  stall %.0f ms (main thread running %.0f ms of it) — %@", s.ms, s.cpu, s.label)) }
        out("done in \(Int(Date().timeIntervalSince(started))) s, \(failures) failed")
        for id in app.main.workspaces.keys { app.main.disconnect(id) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(failures == 0 ? 0 : 1) }
    }

    // MARK: helpers

    /// Polls `ready` every 50 ms; `timeout` seconds without it: `late` instead (a system dialog is looked for too).
    private static func wait(_ what: String, _ timeout: Double, _ ready: @escaping () -> Bool, late: @escaping () -> Void = {}, _ then: @escaping () -> Void) {
        let end = Date().addingTimeInterval(timeout)
        func poll() {
            if ready() { return then() }
            if let owner = newSystemDialog() {
                out("ABANDONED: a system window appeared (\(owner)) while waiting for \(what); not answered")
                failures += 1
                return late()
            }
            if Date() > end { out("TIMEOUT waiting for \(what) (\(Int(timeout)) s)"); failures += 1; return late() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { poll() } }
        }
        poll()
    }

    /// Owners of on-screen windows of the system's dialog processes (names only, never contents).
    private nonisolated static let dialogProcesses: Set<String> = ["SecurityAgent", "UserNotificationCenter", "CoreServicesUIAgent", "universalAccessAuthWarn",
                                                       "coreautha", "LocalAuthenticationRemoteService", "Problem Reporter", "loginwindow"]
    /// Windows on screen per dialog process (owner names only, never contents).
    private nonisolated static func systemDialogOwners() -> [String: Int] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [:] }
        var n: [String: Int] = [:]
        for w in list { if let o = w[kCGWindowOwnerName as String] as? String, dialogProcesses.contains(o) { n[o, default: 0] += 1 } }
        return n
    }
    /// A dialog process with more windows than at the start (one already up when the run began does not count).
    /// Looked for every 0.25 s off the main thread (reading the window list on it took a few ms each 50 ms poll, and
    /// counted in the very stalls being measured); this reads the last answer.
    private static func newSystemDialog() -> String? {
        startDialogWatch()
        return dialogSeen.get()
    }
    private nonisolated static let dialogSeen = LockedValue<String?>(nil)
    private static var dialogTimer: DispatchSourceTimer?
    private static func startDialogWatch() {
        guard dialogTimer == nil else { return }
        if dialogOwnersAtStart == nil { dialogOwnersAtStart = systemDialogOwners() }   // a scene: from its first wait
        let start = dialogOwnersAtStart ?? [:]
        dialogTimer = makeDialogTimer(start)
    }
    /// Nonisolated so its handler is too: it runs on the timer's own queue.
    private nonisolated static func makeDialogTimer(_ start: [String: Int]) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "niu.probe.dialogs", qos: .utility))
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler {
            let now = systemDialogOwners()
            if let owner = now.first(where: { $0.value > (start[$0.key] ?? 0) })?.key { dialogSeen.update { $0 = $0 ?? owner } }
        }
        t.resume()
        return t
    }

    /// The app's memory as the system counts it against it (physical footprint).
    nonisolated static func footprint() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return r == KERN_SUCCESS ? bytes(Int64(info.phys_footprint)) : "?"
    }

    nonisolated static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .binary) }

    private static func stats(_ ms: [Double]) -> String {
        let s = ms.sorted()
        guard !s.isEmpty else { return "no steps" }
        return String(format: "%d steps, median %.1f ms, p95 %.1f ms, max %.1f ms, over 16.7 ms: %d", s.count, s[s.count / 2],
                      s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last ?? 0, s.filter { $0 > 16.7 }.count)
    }

    /// The connections a plan's name stands for: "*" every one of the kind; otherwise the one named so (case
    /// ignored), or else the only one whose name contains it. Several containing it: none (reported, not listed).
    private static func connection(_ name: String, kind: DBKind?) -> [ConnectionConfig] {
        let all = app.store.connections.filter { kind == nil || $0.kind == kind }
        if name == "*" || name.isEmpty { return all }
        let exact = all.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if !exact.isEmpty { return exact }
        let containing = all.filter { $0.name.range(of: name, options: .caseInsensitive) != nil }
        if containing.count > 1 {
            // The databases the person named are production ones: the only one of them tagged so, if there is one.
            let prod = containing.filter { $0.tag == .production }
            out("\(containing.count) connections contain the name; \(prod.count == 1 ? "the one tagged production chosen" : "none chosen")")
            return prod.count == 1 ? prod : []
        }
        return containing
    }

    /// A host on the local network (private or link-local address, .local name): connecting to it from this build
    /// makes the system ask for the Local Network permission, a dialog the probe must not cause.
    private static func isLocalNetwork(_ c: ConnectionConfig) -> Bool {
        let h = (c.ssh.enabled ? c.ssh.host : c.host).lowercased()
        if h.isEmpty || h.hasSuffix(".local") { return !h.isEmpty }
        // The addresses the name stands for (a lookup sends nothing to the host itself).
        var hints = addrinfo(), res: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(h, nil, &hints, &res) == 0, let first = res else { return false }
        defer { freeaddrinfo(first) }
        var p = first as UnsafeMutablePointer<addrinfo>?
        while let a = p {
            if a.pointee.ai_family == AF_INET, let sa = a.pointee.ai_addr {
                let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                let b0 = ip >> 24, b1 = (ip >> 16) & 0xff
                if b0 == 10 || (b0 == 172 && (16...31).contains(b1)) || (b0 == 192 && b1 == 168) || (b0 == 169 && b1 == 254) { return true }
            } else if a.pointee.ai_family == AF_INET6, let sa = a.pointee.ai_addr {
                let first2 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { ($0.pointee.sin6_addr.__u6_addr.__u6_addr8.0, $0.pointee.sin6_addr.__u6_addr.__u6_addr8.1) }
                if first2.0 == 0xfe && (first2.1 & 0xc0) == 0x80 { return true }   // link-local
                if (first2.0 & 0xfe) == 0xfc { return true }                        // unique local
            }
            p = a.pointee.ai_next
        }
        return false
    }

    /// Connects as a click on the connection does; `then` with its workspace once it is ready and its objects listed.
    private static func connect(_ c: ConnectionConfig, label: String, _ then: @escaping (WorkspaceModel?) -> Void) {
        // Only where it was seen to happen (a MongoDB step of the first run): a database reached through a VPN has
        // a private address too and asks nothing (OMS 2 connected without a dialog).
        if [.mongo, .redis].contains(c.kind), isLocalNetwork(c), ProcessInfo.processInfo.environment["NIU_PROBE_LAN"] == nil {
            out("SKIPPED \(label): the host is on the local network (the system would ask for the Local Network permission)")
            failures += 1
            return then(nil)
        }
        let watch = MainStallWatch.shared
        watch.label = "\(label): connect"
        let t0 = Date()
        app.main.connect(c.id)
        if app.main.sheet != nil {
            out("ABANDONED \(label): the connection asks for a password; not answered")
            failures += 1
            app.main.sheet = nil
            return then(nil)
        }
        wait("\(label) to connect", 60, {
            guard let ws = app.main.workspaces[c.id] else { return false }
            if case .failed = ws.state { return true }
            return ws.state == .ready && !ws.openSpaces.isEmpty && !ws.loadingItems && ws.openSpaces.allSatisfy { $0.state != .connecting }
        }, late: { then(nil) }) {
            guard let ws = app.main.workspaces[c.id] else { return then(nil) }
            if case .failed(let e) = ws.state {
                out("\(label): connection failed (message of \(e.count) characters, not printed)")
                failures += 1
                return then(nil)
            }
            out(String(format: "%@: connected and listed in %.2f s (%d objects in %d open databases); longest main-thread stretch %.0f ms",
                       label, Date().timeIntervalSince(t0), ws.items.count, ws.openSpaces.count, watch.worst("\(label): connect")))
            then(ws)
        }
    }

    // MARK: tables and collections

    private static func openObject(kind: DBKind?, connection name: String, object: String, done: @escaping () -> Void) {
        let candidates = connection(name, kind: kind)
        let label = kind == nil ? "table" : (kind == .mongo ? "collection" : "bigquery")
        guard !candidates.isEmpty else { out("\(label): connection not found"); failures += 1; return done() }
        tryCandidates(candidates, 0, kind: kind, object: object, label: label, done: done)
    }

    private static func tryCandidates(_ cs: [ConnectionConfig], _ i: Int, kind: DBKind?, object: String, label: String, done: @escaping () -> Void) {
        guard i < cs.count else { out("\(label): object not found"); failures += 1; return done() }
        let c = cs[i]
        connect(c, label: label) { ws in
            guard let ws else { return tryCandidates(cs, i + 1, kind: kind, object: object, label: label, done: done) }
            findObject(ws, object, kind: kind) { found in
                guard let (space, table) = found else {
                    app.main.disconnect(c.id)
                    return tryCandidates(cs, i + 1, kind: kind, object: object, label: label, done: done)
                }
                open(ws, c, space, table, label: label, done: done)
            }
        }
    }

    /// The object by name in the open databases; for MongoDB also in the others (opened to list them, at most 12).
    /// BigQuery with no name: the first table of 50 MB or less by its metadata.
    private static func findObject(_ ws: WorkspaceModel, _ name: String, kind: DBKind?, _ then: @escaping ((DatabaseSpace, TableRef)?) -> Void) {
        func inOpen() -> (DatabaseSpace, TableRef)? {
            for s in ws.openSpaces { if let t = s.items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return (s, t) } }
            return nil
        }
        if kind == .bigquery && name.isEmpty { return smallBigQueryTable(ws, then) }
        if let f = inOpen() { return then(f) }
        guard kind == .mongo else { return then(nil) }
        let others = ws.databases.filter { d in !ws.openSpaces.contains { $0.name == d } }.prefix(12)
        func step(_ k: Int) {
            if let f = inOpen() { return then(f) }
            guard k < others.count else { return then(nil) }
            _ = ws.openDatabase(others[others.startIndex + k], focus: false)
            wait("a database to list", 30, { !ws.loadingItems }, late: { then(nil) }) { step(k + 1) }
        }
        step(0)
    }

    private static func smallBigQueryTable(_ ws: WorkspaceModel, _ then: @escaping ((DatabaseSpace, TableRef)?) -> Void) {
        let tables = ws.openSpaces.flatMap { s in s.items.filter { $0.kind == .table }.map { (s, $0) } }.prefix(30)
        Task { @MainActor in
            for (s, t) in tables {
                guard case .sql(let d as BigQueryDriver) = s.session.backend else { break }
                let size = try? await s.session.perform { try d.tableSize(t) }
                if let b = size?.bytes, b <= 50 * 1024 * 1024, (size?.rows ?? 0) > 0 {
                    out("bigquery: a table of \(bytes(b)) by its metadata, \(size?.rows ?? -1) rows")
                    return then((s, t))
                }
            }
            out("bigquery: no table of 50 MB or less with rows among the first \(tables.count)")
            then(nil)
        }
    }

    private static func open(_ ws: WorkspaceModel, _ c: ConnectionConfig, _ s: DatabaseSpace, _ t: TableRef, label: String, done: @escaping () -> Void) {
        let watch = MainStallWatch.shared
        watch.reset()
        watch.label = "\(label): open"
        let key = s.key(c.kind == .mongo ? "coll:\(t.name)" : "table:\(t.id)")
        let t0 = Date()
        app.main.sidebarSelection = .item(c.id, key)
        app.main.select(.item(c.id, key))
        guard let tab = ws.tabs.first(where: { $0.key == key }) else { out("\(label): no tab opened"); failures += 1; return done() }
        switch tab.content {
        case .table(let m):
            wait("\(label) page", 90, { m.pageStarted == nil && !m.grid.rows.isEmpty || m.error != nil }, late: done) {
                out(String(format: "%@: page on screen %.2f s after the click; longest main-thread stretch while opening %.0f ms",
                           label, Date().timeIntervalSince(t0), watch.worst("\(label): open")))
                shape(m.grid, label: label)
                settle { measureGrid(label: label) { measureRowPanel(m, label: label) { app.main.disconnect(c.id); done() } } }
            }
        case .mongoCollection(let m):
            wait("\(label) documents", 90, { !m.running && !m.docs.isEmpty }, late: done) {
                out(String(format: "%@: documents on screen %.2f s after the click (%d documents); longest main-thread stretch while opening %.0f ms",
                           label, Date().timeIntervalSince(t0), m.docs.count, watch.worst("\(label): open")))
                // Sizes and shape off the main thread, under a label of their own (the probe's work, not the app's).
                watch.label = "probe: measuring documents"
                let docs = m.docs
                Task { @MainActor in
                    let report = await offMain { DocShape.report(docs) }
                    for line in report { out("\(label): \(line)") }
                    out("\(label): memory with the documents loaded \(footprint())")
                    watch.label = "\(label): idle after open"
                    settle { switchViews(m, label: label) { app.main.disconnect(c.id); done() } }
                }
            }
        default:
            out("\(label): opened something else"); done()
        }
    }

    /// Lets the screen settle (a second of idle) before measuring.
    private static func settle(_ then: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated { then() } }
    }

    /// Column count, type mix, value lengths in bytes (never values or names).
    private static func shape(_ g: GridData, label: String) {
        var types: [String: Int] = [:]
        for c in g.columns { types[c.typeName.lowercased().split(separator: "(").first.map(String.init) ?? "?", default: 0] += 1 }
        var lengths: [Int] = [], colMax: [Int] = Array(repeating: 0, count: g.columns.count)
        for r in g.rows { for (i, v) in r.enumerated() { let n = v?.utf8.count ?? 0; lengths.append(n); if i < colMax.count { colMax[i] = max(colMax[i], n) } } }
        lengths.sort()
        let typeText = types.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        out("\(label): \(g.rows.count) rows × \(g.columns.count) columns; types: \(typeText)")
        if !lengths.isEmpty {
            out("\(label): value bytes median \(lengths[lengths.count / 2]), p95 \(lengths[Int(Double(lengths.count) * 0.95)]), max \(lengths.last ?? 0); columns with a value over 300 bytes: \(colMax.filter { $0 > 300 }.count), over 4 KB: \(colMax.filter { $0 > 4096 }.count)")
            out("\(label): column max bytes (in column order): \(colMax.map(String.init).joined(separator: " "))")
        }
    }

    // MARK: grid scrolling

    private static func visibleGrid() -> GridTableView? {
        var found: [GridTableView] = []
        func walk(_ v: NSView) { if let t = v as? GridTableView, !t.isHiddenOrHasHiddenAncestor { found.append(t) }; v.subviews.forEach(walk) }
        if let c = app.window?.contentView { walk(c) }
        return found.max { $0.visibleRect.width * $0.visibleRect.height < $1.visibleRect.width * $1.visibleRect.height }
    }

    /// One scroll step per turn of the run loop (as a trackpad's scroll arrives), each timed from the scroll to the
    /// drawn window; after each, the cells in view that are missing are counted (what the person sees pop in).
    static func scrollSteps(_ clip: NSClipView, _ points: [NSPoint], label: String, check: (() -> (missing: Int, checked: Int))? = nil,
                            _ then: @escaping ([Double], Int, Int) -> Void) {
        var ms: [Double] = [], missing = 0, checked = 0
        let w = clip.window
        MainStallWatch.shared.label = label
        func step(_ k: Int) {
            guard k < points.count else { return then(ms, missing, checked) }
            let t = CFAbsoluteTimeGetCurrent()
            clip.scroll(to: points[k])
            clip.enclosingScrollView?.reflectScrolledClipView(clip)
            w?.contentView?.layoutSubtreeIfNeeded()
            w?.displayIfNeeded()
            ms.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            if let r = check?() { missing += r.missing; checked += r.checked }
            DispatchQueue.main.async { MainActor.assumeIsolated { step(k + 1) } }
        }
        step(0)
    }

    static func missingCells(_ table: NSTableView) -> (missing: Int, checked: Int) {
        let vis = table.visibleRect
        let rows = table.rows(in: vis)
        var missing = 0, checked = 0
        for c in table.columnIndexes(in: vis) {
            for r in rows.location..<(rows.location + rows.length) {
                checked += 1
                if table.view(atColumn: c, row: r, makeIfNecessary: false) == nil { missing += 1 }
            }
        }
        return (missing, checked)
    }

    private static func measureGrid(label: String, _ then: @escaping @MainActor () -> Void) {
        guard let table = visibleGrid(), let scroll = table.enclosingScrollView else { out("\(label): no grid on screen"); failures += 1; return then() }
        let clip = scroll.contentView
        let doc = table.frame.size, view = clip.bounds.size
        out("\(label): grid \(table.numberOfColumns) columns × \(table.numberOfRows) rows, document \(Int(doc.width))×\(Int(doc.height)) pt, view \(Int(view.width))×\(Int(view.height)) pt")
        let maxX = max(0, doc.width - view.width), maxY = max(0, doc.height - view.height)
        var h: [NSPoint] = [], x: CGFloat = 0
        while x < maxX { x = min(maxX, x + 60); h.append(NSPoint(x: x, y: 0)) }
        while x > 0 { x = max(0, x - 60); h.append(NSPoint(x: x, y: 0)) }
        var v: [NSPoint] = [], y: CGFloat = 0
        while y < maxY { y = min(maxY, y + table.rowHeight * 3); v.append(NSPoint(x: 0, y: y)) }
        while y > 0 { y = max(0, y - table.rowHeight * 3); v.append(NSPoint(x: 0, y: y)) }
        let check = { missingCells(table) }
        scrollSteps(clip, h, label: "\(label): scroll horizontal", check: check) { ms, miss, n in
            out("\(label): horizontal \(stats(ms)); cells in view missing after a step: \(miss) of \(n)")
            scrollSteps(clip, v, label: "\(label): scroll vertical", check: check) { ms, miss, n in
                out("\(label): vertical \(stats(ms)); cells in view missing after a step: \(miss) of \(n)")
                clip.scroll(to: .zero); scroll.reflectScrolledClipView(clip)
                then()
            }
        }
    }

    // MARK: row panel

    private static func measureRowPanel(_ m: TableTabModel, label: String, _ then: @escaping () -> Void) {
        guard let table = visibleGrid(), table.numberOfRows > 2 else { return then() }
        let watch = MainStallWatch.shared
        m.showDetail = true
        var selectMs: [Double] = []
        watch.clearSections()
        func select(_ r: Int, _ next: @escaping () -> Void) {
            watch.label = "\(label): select a row"
            let t = CFAbsoluteTimeGetCurrent()
            MainStallWatch.section("probe: select (in all)") {
                table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
                MainStallWatch.section("probe: layout") { app.window?.contentView?.layoutSubtreeIfNeeded() }
                MainStallWatch.section("probe: display") { app.window?.displayIfNeeded() }
            }
            selectMs.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { next() } }
        }
        // NIU_PROBE_SELECTS: more selections (for a sampler); 4 by default.
        let count = max(4, Int(ProcessInfo.processInfo.environment["NIU_PROBE_SELECTS"] ?? "") ?? 4)
        func selections(_ k: Int, _ done: @escaping () -> Void) {
            guard k < count else { return done() }
            select([0, 1, 2][k % 3]) { selections(k + 1, done) }
        }
        selections(0) {
            for line in watch.sectionReport().prefix(8) { out("    " + line) }
            watch.clearSections()
            out("\(label): selecting a row (panel filled) \(stats(selectMs)); longest main-thread stretch \(String(format: "%.0f", watch.worst("\(label): select"))) ms")
            guard let panel = rowPanelScroll(besides: table) else { out("\(label): row panel scroll view not found"); return then() }
            let clip = panel.contentView
            let doc = panel.documentView?.frame.size ?? .zero, view = clip.bounds.size
            out("\(label): row panel document \(Int(doc.width))×\(Int(doc.height)) pt, view \(Int(view.width))×\(Int(view.height)) pt")
            var pts: [NSPoint] = [], y: CGFloat = 0
            let maxY = max(0, doc.height - view.height)
            while y < maxY { y = min(maxY, y + 40); pts.append(NSPoint(x: 0, y: y)) }
            while y > 0 { y = max(0, y - 40); pts.append(NSPoint(x: 0, y: y)) }
            scrollSteps(clip, pts, label: "\(label): row panel scroll") { ms, _, _ in
                // The panel's height may grow as its lazy rows are made: the second pass is the steady one.
                out("\(label): row panel scroll (40 pt steps) \(stats(ms)); longest main-thread stretch \(String(format: "%.0f", watch.worst("\(label): row panel"))) ms")
                then()
            }
        }
    }

    /// The scroll view of the row panel: right of the grid, not the grid's, the tallest content.
    private static func rowPanelScroll(besides table: NSTableView) -> NSScrollView? {
        guard let content = app.window?.contentView, let gridScroll = table.enclosingScrollView else { return nil }
        let gridFrame = gridScroll.convert(gridScroll.bounds, to: nil)
        var found: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, s !== gridScroll, !s.isHiddenOrHasHiddenAncestor {
                let f = s.convert(s.bounds, to: nil)
                if f.minX >= gridFrame.maxX - 2, !(s.documentView is NSTableView) { found.append(s) }
            }
            v.subviews.forEach(walk)
        }
        walk(content)
        return found.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    // MARK: MongoDB views

    static func switchViews(_ m: MongoCollectionModel, label: String, _ then: @escaping () -> Void) {
        let watch = MainStallWatch.shared
        let order: [DocViewMode] = [.json, .tree, .table, .json, .table, .tree]
        out("\(label): memory before switching views \(footprint())")
        func step(_ k: Int) {
            guard k < order.count else { return then() }
            let mode = order[k], from = m.viewMode
            let name = "\(label): \(from.rawValue) → \(mode.rawValue)"
            watch.label = name
            watch.clearSections()
            // `app` is set only in a probe run; a screenshot scene also calls this (no sidebar line then).
            let o = (app as AppDelegate?)?.main.sidebarOutline?()
            let before = o.map { "\($0.numberOfRows) rows, frame \(Int($0.frame.width))×\(Int($0.frame.height)), visible \(Int($0.visibleRect.minY))+\(Int($0.visibleRect.height))" } ?? "none"
            let t0 = Date()
            m.viewMode = mode
            // Shown: the switch's first frame drawn; settled: no main-thread stretch over 50 ms for a second.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let first = Date().timeIntervalSince(t0)
                    var quietSince = Date()
                    var lastCount = watch.stalls.count
                    wait(name, 60, {
                        if watch.stalls.count != lastCount { lastCount = watch.stalls.count; quietSince = Date() }
                        return Date().timeIntervalSince(quietSince) > 1.0 && !(m.json.building)
                    }, late: then) {
                        out(String(format: "%@: first frame after %.0f ms, settled after %.2f s; longest main-thread stretch %.0f ms; memory %@",
                                   name, first * 1000, Date().timeIntervalSince(t0) - 1.0, watch.worst(name), footprint()))
                        for line in watch.sectionReport().filter({ !$0.hasPrefix("sidebar:") }).prefix(6) { out("    " + line) }
                        // The sidebar's bodies evaluated during the switch (it reads nothing a switch changes).
                        let side = watch.sections.filter { $0.key.hasPrefix("sidebar:") }.sorted { $0.key < $1.key }
                        let after = o.map { "\($0.numberOfRows) rows, frame \(Int($0.frame.width))×\(Int($0.frame.height)), visible \(Int($0.visibleRect.minY))+\(Int($0.visibleRect.height))" } ?? "none"
                        out("    sidebar outline: before \(before); after \(after)")
                        out("    sidebar bodies: " + (side.isEmpty ? "none" : side.map { "\($0.key.dropFirst(9)) \($0.value.count)×" }.joined(separator: ", ")))
                        watch.clearSections()
                        step(k + 1)
                    }
                }
            }
        }
        step(0)
    }

    // MARK: Redis

    private static func openRedis(connection name: String, done: @escaping () -> Void) {
        let cs = connection(name, kind: .redis)
        guard let c = cs.first else { out("redis: connection not found"); failures += 1; return done() }
        connect(c, label: "redis") { ws in
            guard let ws, let s = ws.openSpaces.first else { return done() }
            let watch = MainStallWatch.shared
            watch.label = "redis: keys"
            let key = s.key("redis:keys"), t0 = Date()
            app.main.select(.item(c.id, key))
            guard let tab = ws.tabs.first(where: { $0.key == key }), case .redisKeys(let m) = tab.content else {
                out("redis: no keys tab"); failures += 1; return done()
            }
            wait("redis keys", 60, { !m.scanning && !m.keys.isEmpty }, late: done) {
                out(String(format: "redis: first keys on screen %.2f s after the click (%d keys listed); longest main-thread stretch %.0f ms",
                           Date().timeIntervalSince(t0), m.keys.count, watch.worst("redis: keys")))
                app.main.disconnect(c.id)
                done()
            }
        }
    }
}

/// The shape of documents without their values: sizes, field and node counts, depth, array lengths, leaf types and
/// string lengths (for an invented collection of the same shape).
enum DocShape {
    nonisolated static func report(_ docs: [BSONDocument]) -> [String] {
        var sizes: [Int] = [], nodes: [Int] = [], depths: [Int] = [], topFields: [Int] = []
        var arrays: [Int] = [], leafTypes: [String: Int] = [:], strings: [Int] = [], objectFields: [Int] = []
        func walk(_ v: BSON, _ depth: Int, _ count: inout Int, _ maxDepth: inout Int) {
            count += 1
            maxDepth = max(maxDepth, depth)
            switch v {
            case .document(let d):
                objectFields.append(d.elements.count)
                for e in d.elements { walk(e.value, depth + 1, &count, &maxDepth) }
            case .array(let a):
                arrays.append(a.count)
                for e in a { walk(e, depth + 1, &count, &maxDepth) }
            case .string(let s):
                strings.append(s.utf8.count); leafTypes["string", default: 0] += 1
            default:
                leafTypes[v.typeName, default: 0] += 1
            }
        }
        for d in docs {
            sizes.append(d.encode().count)
            topFields.append(d.elements.count)
            var n = 0, depth = 0
            walk(.document(d), 0, &n, &depth)
            nodes.append(n); depths.append(depth)
        }
        func q(_ a: [Int]) -> String {
            let s = a.sorted()
            guard !s.isEmpty else { return "none" }
            return "median \(s[s.count / 2]), p95 \(s[Int(Double(s.count) * 0.95)]), max \(s.last!), count \(s.count)"
        }
        let b = sizes.map(Int64.init).sorted()
        return [
            "document sizes median \(PerfProbe.bytes(b[b.count / 2])), max \(PerfProbe.bytes(b.last ?? 0)), total \(PerfProbe.bytes(b.reduce(0, +)))",
            "fields at the top: \(q(topFields)); nodes per document: \(q(nodes)); depth: \(q(depths))",
            "arrays (elements): \(q(arrays)); objects (fields): \(q(objectFields))",
            "leaves: \(leafTypes.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")); string bytes: \(q(strings))",
        ]
    }
}
