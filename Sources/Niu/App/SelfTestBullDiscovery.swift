import Foundation

/// Finding Bull / BullMQ queues in Redis, and the sidebar while it does.
/// - offline: which keys name a queue (its own keys, a job's logs, a numbered job), which do not;
/// - live (`NIU_TLS_REDIS_URL`, plain port; database 13, invented `niu-*` queues removed at the end): a queue
///   with only numbered job hashes and logs is found as well as a full one; discovery writes nothing (the database's
///   size and a sample job are the same after); a failed discovery shows in place (failed, with its message) instead of
///   leaving the queues out, and opening the database row reads them again.
enum SelfTestBullDiscovery {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        offline(check)
        if let url = ProcessInfo.processInfo.environment["NIU_TLS_REDIS_URL"] { live(url, check) }
    }

    private static func offline(_ check: (Bool, String) -> Void) {
        let cases: [(String, String?)] = [
            ("bull:mail:wait", "mail own"), ("bull:mail:meta", "mail own"), ("bull:mail:id", "mail own"),
            ("bull:mail:42", "mail job"), ("bull:mail:42:logs", "mail logs"), ("bull:mail:abc", nil),
            ("bull:mail:42:lock", nil), ("bull::wait", nil), ("other:mail:wait", nil), ("bull:mail", nil),
        ]
        let ok = cases.allSatisfy { key, want in
            let got = BullService.queueKey(key, prefix: "bull").map { q -> String in
                switch q.kind { case .own: return q.name + " own"; case .logs: return q.name + " logs"; case .job: return q.name + " job" }
            }
            return got == want
        }
        check(ok, "bull discovery: a queue is known by its own keys, a job's logs or a numbered job; other keys are not queues")
        check(BullService.queueKey("{bull}:mail:wait", prefix: "{bull}")?.name == "mail" && BullService.globEscaped("a*b[c]") == "a\\*b\\[c\\]",
              "bull discovery: custom prefixes are matched as written")
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    @MainActor
    private static func live(_ url: String, _ check: (Bool, String) -> Void) {
        guard let u = URLComponents(string: url), let host = u.host,
              let port = u.queryItems?.first(where: { $0.name == "plain" })?.value.flatMap(Int.init) else { return }
        var c = ConnectionConfig()
        c.name = "selftest bull discovery"
        c.kind = .redis; c.host = host; c.port = port; c.database = "13"
        c.password = u.password?.removingPercentEncoding ?? ""
        let seeder = RedisDriver(config: c)
        do {
            try seeder.connect()
            try seeder.select(13)
            ScreenshotRunner.unseedBull(seeder)
            try ScreenshotRunner.seedBull(seeder, jobs: 2_000)
        } catch { check(false, "bull discovery: seed the test database (\(error))"); return }
        defer { ScreenshotRunner.unseedBull(seeder); seeder.close() }
        let sizeBefore = (try? seeder.command(["DBSIZE"]))?.int
        let jobBefore = (try? seeder.command(["HGETALL", "bull:niu-thumbs:7"]))?.array?.count

        let found = (try? BullService(redis: seeder).discoverQueues(prefixes: ["bull"]))?.map(\.name).sorted() ?? []
        check(found == ScreenshotRunner.redisTestQueues.sorted(),
              "bull discovery: a queue with only numbered job hashes and their logs is found beside full ones (\(found))")
        check((try? seeder.command(["DBSIZE"]))?.int == sizeBefore && (try? seeder.command(["HGETALL", "bull:niu-thumbs:7"]))?.array?.count == jobBefore,
              "bull discovery: reading the queues changes nothing on the server")

        // In the window: a failed discovery shows where the queues go, and opening the database row reads them again.
        let failed = LockedValue(0)
        BullService.testHook.set { if failed.get() == 0 { failed.set(1); throw DBError("injected discovery failure") } }
        defer { BullService.testHook.set(nil) }
        let ws = WorkspaceModel(session: DBSession(config: c))
        ws.start()
        _ = spin(20) { ws.state != .connecting && !ws.opening && !ws.primary.loadingItems }
        guard ws.state == .ready else { check(false, "bull discovery: connect (\(ws.state))"); ws.closeAll(); return }
        let p = ws.primary
        check(SidebarSpaceStatus.of(p, in: ws) == .failed("injected discovery failure") && p.queues.isEmpty,
              "bull discovery: a failed discovery shows in place with its message, not as no queues (\(SidebarSpaceStatus.of(p, in: ws)))")
        _ = ws.openItem(p.key("space"))
        _ = spin(20) { !p.loadingItems && p.itemsError == nil && !p.queues.isEmpty }
        check(p.itemsError == nil && Set(p.queues.map(\.name)) == Set(ScreenshotRunner.redisTestQueues),
              "bull discovery: opening the database row after a failure finds the queues (\(p.queues.map(\.name)))")
        ws.closeAll()
    }
}
