import Foundation

/// Screenshot scene of a Redis key's Info pane, on the test server of `NIU_TLS_REDIS_URL` (its plain port,
/// database 13): three invented keys named `niu:demo:*`, made for the picture and deleted before the process
/// exits. The table and collection Info pictures are `table-info`, `table-info-count` (ScreenshotStructure) and
/// `mongo-info` (ScreenshotMongo).
extension ScreenshotRunner {
    static let redisInfoViews: Set<String> = ["redis-key-info", "bull-queue-info"]
    nonisolated static let redisInfoKeys = ["niu:demo:cart:1042", "niu:demo:recent", "niu:demo:session:7f3a"]

    static func redisKeyInfoScene(app: AppDelegate, view: String = "redis-key-info") {
        if view == "bull-queue-info" { bullQueueInfoScene(app: app); return }
        let env = ProcessInfo.processInfo.environment
        guard let text = env["NIU_TLS_REDIS_URL"], let u = URLComponents(string: text), let host = u.host,
              let port = u.queryItems?.first(where: { $0.name == "plain" })?.value.flatMap(Int.init) else {
            print("screenshot: redis-key-info needs NIU_TLS_REDIS_URL"); return
        }
        var c = ConnectionConfig()
        c.kind = .redis; c.name = "Sessions (Redis)"; c.tag = .staging
        c.host = host; c.port = port; c.database = "13"
        c.options["screenshot.keys"] = "1"
        let password = u.password?.removingPercentEncoding ?? ""
        var seed = c
        seed.password = password
        let d = RedisDriver(config: seed)
        let keys = redisInfoKeys
        do {
            try d.connect()
            try d.select(13)
            _ = try d.command(["DEL"] + keys)
            _ = try d.command(["HSET", keys[0], "sku:TS-104", "2", "sku:MG-220", "1", "sku:NB-018", "3", "currency", "EUR", "updated", "2026-12-10T18:22:04Z"])
            _ = try d.command(["EXPIRE", keys[0], "172800"])
            _ = try d.command(["RPUSH", keys[1]] + (1...40).map { "product:\(1000 + $0 * 7)" })
            _ = try d.command(["SET", keys[2], "{\"user\":\"demo-7f3a\",\"locale\":\"ca\"}", "EX", "3600"])
        } catch {}
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            _ = try? d.select(13)
            _ = try? d.command(["DEL"] + keys)
            d.close()
        }
        app.store.upsert(c)
        app.main.resort()
        app.main.connect(c, password: password, sshPassword: nil, save: false)
        app.main.sidebarSelection = .connection(c.id)
        let main = app.main
        after({ main.workspaces[c.id].map { ws in
            if case .redisKeys(let m)? = ws.activeTab?.content { return !m.scanning && m.keys.contains { $0.key == keys[0] } }
            return false
        } ?? false }) {
            guard let ws = main.workspaces[c.id], case .redisKeys(let m)? = ws.activeTab?.content else { return }
            m.select(keys[0])
            m.keyPane = .info
            m.keyInfo?.load()
        }
    }

    /// `bull-queue-info`: an invented BullMQ queue `niu-demo-mail` in database 13 of the same server (meta, id,
    /// 12 waiting, 1 active, 30 completed and 3 failed jobs with their hashes, an events stream), its tab open and the
    /// queue information popover shown. Every key is deleted before the process exits.
    static func bullQueueInfoScene(app: AppDelegate) {
        let env = ProcessInfo.processInfo.environment
        guard let text = env["NIU_TLS_REDIS_URL"], let u = URLComponents(string: text), let host = u.host,
              let port = u.queryItems?.first(where: { $0.name == "plain" })?.value.flatMap(Int.init) else {
            print("screenshot: bull-queue-info needs NIU_TLS_REDIS_URL"); return
        }
        var c = ConnectionConfig()
        c.kind = .redis; c.name = "Jobs (Redis)"; c.tag = .staging
        c.host = host; c.port = port; c.database = "13"
        let password = u.password?.removingPercentEncoding ?? ""
        var seed = c
        seed.password = password
        let d = RedisDriver(config: seed)
        let base = "bull:niu-demo-mail"
        var keys = ["meta", "id", "wait", "active", "completed", "failed", "events"].map { base + ":" + $0 }
        keys += (1...46).map { "\(base):\($0)" }
        do {
            try d.connect()
            try d.select(13)
            _ = try d.command(["DEL"] + keys)
            _ = try d.command(["HSET", base + ":meta", "opts.maxLenEvents", "10000", "version", "bullmq:5.12.0"])
            _ = try d.command(["SET", base + ":id", "46"])
            for i in 1...46 {
                _ = try d.command(["HSET", "\(base):\(i)", "name", "welcome", "data", "{\"to\":\"customer-\(1000 + i)@example.com\"}",
                                   "opts", "{\"attempts\":3}", "timestamp", String(1_765_400_000_000 + i * 1000)])
            }
            _ = try d.command(["RPUSH", base + ":wait"] + (35...46).map(String.init))
            _ = try d.command(["RPUSH", base + ":active", "34"])
            _ = try d.command(["ZADD", base + ":completed"] + (1...30).flatMap { [String($0), String($0)] })
            _ = try d.command(["ZADD", base + ":failed"] + (31...33).flatMap { [String($0), String($0)] })
            _ = try d.command(["XADD", base + ":events", "*", "event", "added", "jobId", "46"])
        } catch {}
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            _ = try? d.select(13)
            _ = try? d.command(["DEL"] + keys)
            d.close()
        }
        app.store.upsert(c)
        app.main.resort()
        app.main.connect(c, password: password, sshPassword: nil, save: false)
        app.main.sidebarSelection = .connection(c.id)
        let main = app.main
        after({ main.workspaces[c.id]?.space.queues.contains { $0.name == "niu-demo-mail" } ?? false }) {
            guard let ws = main.workspaces[c.id], let q = ws.space.queues.first(where: { $0.name == "niu-demo-mail" }) else { return }
            let key = ws.space.key("queue:\(q.id)")
            main.sidebarSelection = .item(c.id, key)
            main.openItem(c.id, key)
            after({ if case .queue(let m)? = ws.activeTab?.content { return !m.loading && !m.jobs.isEmpty }; return false }) {
                NotificationCenter.default.post(name: BullQueueView.openInfo, object: nil)
            }
        }
    }
}
