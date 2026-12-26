import Foundation
import Network
import Darwin

/// Checks of the concurrency fixes (part of `--selftest`, run from `SelfTestMCP.run`). They need no database server:
/// a loopback socket that only listens stands in for Redis (a Redis connect with no password and database 0 is just
/// the TCP connect).
enum SelfTestConcurrency {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        sessionClose(check)
        tunnelGeneration(check)
        isoDates(check)
        processPipes(check)
        mcpHangUp(check)
        mcpOffMain(check)
        nestedClosures(check)
        offMainWork(check)
        blockingThread(check)
        performNoMainWait(check)
        performOrder(check)
        performBusy(check)
    }

    // MARK: onBlockingThread (blocking work off the concurrency pool)

    /// The current dispatch queue's label: a thread of Swift's cooperative pool is in a queue named "…cooperative".
    private static func queueLabel() -> String { String(cString: __dispatch_queue_get_label(nil)) }

    /// `onBlockingThread` runs its work off the main thread and outside the cooperative pool, and returns its value
    /// and its error. The same probe on `offMain` (which runs on the pool) says "cooperative": the probe tells them
    /// apart, so the first check means something.
    @MainActor
    private static func blockingThread(_ check: (Bool, String) -> Void) {
        final class Out: @unchecked Sendable { var pool = ""; var blocking = ""; var main = true; var value = 0; var threw = false; var done = false }
        let out = Out()
        Task { @MainActor in
            out.pool = await offMain { queueLabel() }
            let r = await onBlockingThread { (Thread.isMainThread, queueLabel(), 6 * 7) }
            out.main = r.0; out.blocking = r.1; out.value = r.2
            do { _ = try await onBlockingThread { () throws -> Int in throw CocoaError(.fileNoSuchFile) } } catch { out.threw = true }
            out.done = true
        }
        let done = spin(5) { out.done }
        check(done && out.pool.contains("cooperative"), "offMain runs on the cooperative pool (probe control: \(out.pool))")
        check(done && !out.main && !out.blocking.isEmpty && !out.blocking.contains("cooperative") && out.value == 42 && out.threw,
              "onBlockingThread: work runs off the main thread and off the cooperative pool, returns and throws (\(out.blocking))")
    }

    // MARK: perform does not wait for the main thread

    /// A `perform` from off the main actor (a backup, an export, an MCP request) starts and finishes while the main
    /// thread is busy: it no longer awaits the main actor to count itself as busy, nor to set `lastError`.
    @MainActor
    private static func performNoMainWait(_ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.name = "selftest no main wait"; c.kind = .sqlite
        let s = DBSession(config: c)
        defer { s.close() }
        let ran = LockedValue(false), failed = LockedValue(false)
        Task.detached {
            _ = try? await s.perform { ran.set(true) }
            do { try await s.perform { throw DBError("selftest error") } } catch { failed.set(true) }
        }
        // The main thread blocked (no run loop): nothing main-actor can run meanwhile.
        let end = Date().addingTimeInterval(3)
        while !(ran.get() && failed.get()) && Date() < end { usleep(5_000) }
        check(ran.get() && failed.get(), "perform: a call from off the main actor runs and fails while the main thread is blocked")
        check(spin(3) { s.lastError == "selftest error" && s.busy == 0 }, "perform: lastError and busy catch up once the main thread is free")
    }

    /// Calls made one after the other from the main actor run on the session queue in that order, one at a time:
    /// nothing is awaited between the call and the queueing of its work.
    @MainActor
    private static func performOrder(_ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.name = "selftest order"; c.kind = .sqlite
        let s = DBSession(config: c)
        defer { s.close() }
        let order = LockedValue<[Int]>([]), inside = LockedValue(0), most = LockedValue(0)
        let n = 50
        for i in 0..<n {
            Task { @MainActor in
                _ = try? await s.perform {
                    let now = inside.update { $0 += 1; return $0 }
                    most.update { $0 = max($0, now) }
                    if i % 7 == 0 { usleep(2_000) }
                    order.update { $0.append(i) }
                    inside.update { $0 -= 1 }
                }
            }
        }
        // Off the main actor too: a detached task's calls, awaited one by one, keep their order among themselves.
        let detached = LockedValue<[Int]>([])
        Task.detached {
            for i in 0..<20 { _ = try? await s.perform { detached.update { $0.append(i) } } }
        }
        check(spin(10) { order.get().count == n && detached.get().count == 20 } && order.get() == Array(0..<n) && detached.get() == Array(0..<20)
              && most.get() == 1, "perform: calls run in the order they were made, one at a time (\(order.get().prefix(8))…, at most \(most.get()) at once)")
    }

    /// `busy` (the sidebar's dot) is on while a main-actor call runs — already before its work starts — and back to 0
    /// after it, and after many calls from other threads that finish in any order.
    @MainActor
    private static func performBusy(_ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.name = "selftest busy"; c.kind = .sqlite
        let s = DBSession(config: c)
        defer { s.close() }
        let started = LockedValue(false), release = DispatchSemaphore(value: 0)
        let out = Outcome()
        Task { @MainActor in
            _ = try? await s.perform { started.set(true); release.wait() }
            out.done = true
        }
        let inWork = spin(5) { started.get() }
        let busyInside = s.busy
        release.signal()
        check(inWork && spin(5) { out.done } && busyInside == 1 && spin(2) { s.busy == 0 },
              "perform: busy is 1 while a main-actor call runs and 0 after it (inside \(busyInside), after \(s.busy))")
        let finished = LockedValue(0)
        for i in 0..<40 {
            Task.detached { _ = try? await s.perform { if i % 5 == 0 { usleep(1_000) } }; finished.update { $0 += 1 } }
        }
        check(spin(10) { finished.get() == 40 } && spin(2) { s.busy == 0 }, "perform: busy returns to 0 after 40 calls from other threads (\(s.busy))")

        // `slow` (the spinner): only for what takes a while, and off once it ends.
        var quick = false
        for _ in 0..<30 {
            Task { @MainActor in _ = try? await s.perform {} }
            _ = spin(0.03) { false }
            quick = quick || s.slow
        }
        _ = spin(0.6) { false }
        check(!quick && !s.slow, "perform: quick calls, one after another, never show the spinner")
        let hold = DispatchSemaphore(value: 0)
        Task { @MainActor in _ = try? await s.perform { hold.wait() } }
        let early = s.slow, shown = spin(3) { s.slow }
        hold.signal()
        check(!early && shown && spin(2) { !s.slow } && !spin(0.6) { s.slow }, "perform: a long call shows the spinner, and its end hides it")
    }

    // MARK: offMain (was Task.detached)

    /// `offMain` runs its work off the main thread, as part of the caller's task: a cancelled caller is seen inside
    /// (a detached task was not cancelled with it), and the result and a thrown error come back.
    @MainActor
    private static func offMainWork(_ check: (Bool, String) -> Void) {
        final class Out: @unchecked Sendable { var main = true; var seenCancelled = false; var value = 0; var threw = false; var done = false }
        let out = Out()
        let t = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            let r = await offMain { () -> (Bool, Bool, Int) in (Thread.isMainThread, Task.isCancelled, 6 * 7) }
            out.main = r.0; out.seenCancelled = r.1; out.value = r.2
            do { _ = try await offMain { () throws -> Int in throw CocoaError(.fileNoSuchFile) } } catch { out.threw = true }
            out.done = true
        }
        _ = t
        check(spin(5) { out.done } && !out.main && out.seenCancelled && out.value == 42 && out.threw,
              "offMain: work runs off the main thread, sees its caller's cancellation, returns and throws")
    }

    // MARK: closures inside perform

    /// A `perform` block written in main-actor code, with closures inside it that go to the standard library and
    /// Foundation. Before `work` was `sending`, each of them was main-actor isolated and trapped on the session queue
    /// (SIGTRAP, no message); a failure here is a crash of the self-test, not a FAIL line.
    @MainActor
    private static func nestedClosures(_ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.name = "selftest closures"; c.kind = .sqlite
        let s = DBSession(config: c)
        defer { s.close() }
        let out = Outcome()
        var got: (Bool, [Int], Int, Int, String)?
        Task { @MainActor in
            do {
                got = try await s.perform { () -> (Bool, [Int], Int, Int, String) in
                    let lock = NSLock()
                    var total = 0
                    [3, 1, 2].forEach { total += $0 }
                    let sorted = [3, 1, 2].sorted { $0 < $1 }.map { $0 * 2 }.filter { $0 > 0 }
                    let locked = lock.withLock { sorted.reduce(0) { $0 + $1 } }
                    let joined = ["a": 1].mapValues { $0 + 1 }.map { "\($0.key)\($0.value)" }.joined()
                    func local() -> Int { sorted.first(where: { $0 > 2 }) ?? 0 }
                    return (Thread.isMainThread, sorted, total + locked, local(), joined)
                }
            } catch { out.error = error.localizedDescription }
            out.done = true
        }
        _ = spin(5) { out.done }
        check(out.error == nil && got.map { !$0.0 && $0.1 == [2, 4, 6] && $0.2 == 18 && $0.3 == 4 && $0.4 == "a2" } == true,
              "session: closures inside a perform block (forEach, sorted, map, filter, withLock, reduce, mapValues, a local func) run on the queue")
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    @MainActor
    private final class Outcome {
        var done = false
        var error: String?
    }

    /// A loopback TCP socket that listens and never accepts: connects to it succeed (the kernel completes them).
    private static func listeningSocket() -> (fd: Int32, port: Int)? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard bound == 0, named == 0, listen(fd, 16) == 0 else { Darwin.close(fd); return nil }
        return (fd, Int(UInt16(bigEndian: addr.sin_port)))
    }

    /// Accepts on `fd` until it is closed and answers whatever each client sends with `+PONG` (the Redis driver's
    /// first exchange: a connection is made only once the server has answered).
    private static func answerPings(_ fd: Int32) {
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread {
                    var buf = [UInt8](repeating: 0, count: 512)
                    let pong = Array("+PONG\r\n".utf8)
                    while read(client, &buf, buf.count) > 0 { _ = write(client, pong, pong.count) }
                    Darwin.close(client)
                }
            }
        }
    }

    // MARK: DBSession close

    @MainActor
    private static func sessionClose(_ check: (Bool, String) -> Void) {
        guard let server = listeningSocket() else { check(false, "session: open a loopback listener"); return }
        defer { Darwin.close(server.fd) }
        answerPings(server.fd)
        var c = ConnectionConfig()
        c.name = "selftest redis"; c.kind = .redis; c.host = "127.0.0.1"; c.port = server.port

        // Control: a connect left alone installs the keep-alive timer, and close removes it.
        let plain = DBSession(config: c)
        let first = Outcome()
        Task { @MainActor in
            do { try await plain.connect() } catch { first.error = error.localizedDescription }
            first.done = true
        }
        _ = spin(5) { first.done }
        check(first.done && first.error == nil && plain.hasKeepAlive, "session: connect installs the keep-alive timer" + (first.error.map { " (\($0))" } ?? ""))
        plain.close()
        check(!plain.hasKeepAlive && plain.isClosed, "session: close removes the keep-alive timer")
        let after = Outcome()
        Task { @MainActor in
            do { _ = try await plain.perform { 1 } } catch { after.error = error.localizedDescription }
            after.done = true
        }
        check(spin(5) { after.done } && after.error != nil, "session: work queued after close is refused")
        check(plain.waitUntilClosed(deadline: .now() + 1), "session: waitUntilClosed returns once the close ran")

        // Disconnect while connecting: close() lands after the connect block ran but before connect() returned to
        // its caller (that one waits for the main actor, which this test holds). Before the fix the timer was
        // installed after that point, on a closed session.
        let racing = DBSession(config: c)
        let second = Outcome()
        Task { @MainActor in
            do { try await racing.connect() } catch { second.error = error.localizedDescription }
            second.done = true
        }
        _ = spin(5) { racing.busy > 0 }
        usleep(300_000)   // the connect block runs on the session queue meanwhile; its caller waits for main
        racing.close()
        _ = spin(5) { second.done }
        let path = second.error == nil ? "connect finished first" : "connect refused: \(second.error!)"
        check(second.done && !racing.hasKeepAlive && racing.isClosed, "session: Disconnect while connecting leaves no keep-alive timer (\(path))")
    }

    // MARK: SSH tunnel stderr

    private static func tunnelGeneration(_ check: (Bool, String) -> Void) {
        let t = SSHTunnel(settings: SSHTunnel.Settings(sshHost: "ssh.example.test", targetHost: "db", targetPort: 5432, localPort: 15432))
        let old = t.beginStderr()
        t.appendStderr("channel 1: open failed: connect failed: old run\n", generation: old)
        let new = t.beginStderr()
        t.appendStderr("channel 2: open failed: connect failed: late line of the old run\n", generation: old)
        check(t.lastForwardError() == nil, "ssh tunnel: a previous run's stderr reader can't write into the new run")
        t.appendStderr("channel 3: open failed: connect failed: new run\n", generation: new)
        check(t.lastForwardError() == "connect failed: new run", "ssh tunnel: the current run's stderr is kept")
    }

    // MARK: Mongo dates

    private static func isoDates(_ check: (Bool, String) -> Void) {
        // Expected values: what ISO8601DateFormatter (.withInternetDateTime, .withFractionalSeconds, UTC) gave.
        let expected: [(Int64, String)] = [
            (0, "1970-01-01T00:00:00.000Z"), (1, "1970-01-01T00:00:00.001Z"), (-1, "1969-12-31T23:59:59.999Z"),
            (999, "1970-01-01T00:00:00.999Z"), (-999, "1969-12-31T23:59:59.001Z"), (-1000, "1969-12-31T23:59:59.000Z"),
            (1_700_000_000_123, "2023-11-14T22:13:20.123Z"), (951_782_400_000, "2000-02-29T00:00:00.000Z"),
            (-62_167_219_200_000, "0001-01-03T00:00:00.000Z"), (-62_135_596_800_001, "0001-01-02T23:59:59.999Z"),
            (253_402_300_799_999, "9999-12-31T23:59:59.999Z"), (-12_219_292_800_000, "1582-10-15T00:00:00.000Z"),
            (-12_219_292_800_001, "1582-10-04T23:59:59.999Z"),
        ]
        let wrong = expected.filter { MongoJSON.isoString(ms: $0.0) != $0.1 }.map { "\($0.0) → \(MongoJSON.isoString(ms: $0.0) ?? "nil")" }
        check(wrong.isEmpty, "mongo: ISODate text unchanged (\(expected.count) cases)" + (wrong.isEmpty ? "" : ": " + wrong.joined(separator: ", ")))
        check(MongoJSON.isoString(ms: 253_402_300_800_000) == nil && MongoJSON.isoString(ms: -62_167_219_200_001) == nil,
              "mongo: dates outside years 0…9999 have no ISODate text")
        // The same dates from many threads at once give the same text.
        let samples = (0..<2000).map { Int64($0) * 7_919_000_003 - 6_000_000_000_000 }
        let reference = samples.map { MongoJSON.isoString(ms: $0) }
        let mismatches = LockedValue(0)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            var bad = 0
            for (i, ms) in samples.enumerated() where MongoJSON.isoString(ms: ms) != reference[i] { bad += 1 }
            if bad > 0 { mismatches.set(mismatches.get() + bad) }
        }
        check(mismatches.get() == 0, "mongo: ISODate text is the same from 8 threads at once")
    }

    // MARK: child process pipes

    private static func processPipes(_ check: (Bool, String) -> Void) {
        // 200 KB on stderr, more than a pipe holds, then a line on stdout and a failing exit: reading stdout to the
        // end first would never return. Run off the main thread with a time limit so a regression fails, not hangs.
        let result = LockedValue<String?>(nil)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { _ = try BigQueryDriver.run("/bin/sh", ["-c", "head -c 200000 /dev/zero | tr '\\0' x >&2; echo ok; exit 3"]); result.set("no error") }
            catch { result.set("\(error)") }
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 10) == .success
        let text = result.get() ?? ""
        check(finished && text.hasPrefix("gcloud failed: xxxx") && text.count > 100_000,
              "bigquery: a tool writing over 64 KB to stderr doesn't block (\(finished ? "\(text.count) characters of error" : "timed out"))")
        let out = try? BigQueryDriver.run("/bin/sh", ["-c", "echo project-x; echo warn >&2"])
        check(out == "project-x", "bigquery: a tool's stdout is still read")
    }

    // MARK: MCP

    /// The request's Task is cancelled when the client closes the connection before the answer.
    @MainActor
    private static func mcpHangUp(_ check: (Bool, String) -> Void) {
        let started = LockedValue(false), cancelled = LockedValue(false)
        let queue = DispatchQueue(label: "niu.selftest.mcp-hangup")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else { check(false, "mcp: open a loopback listener"); return }
        let ready = LockedValue(false)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.set(true) } }
        listener.newConnectionHandler = { c in
            MCPHTTPConnection(c, queue: queue, handler: { _ in
                started.set(true)
                for _ in 0..<100 {
                    if Task.isCancelled { cancelled.set(true); break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return MCPHTTPReply(status: 200)
            }).start()
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        guard spin(5, until: { ready.get() }), let port = listener.port?.rawValue else { check(false, "mcp: loopback listener ready"); return }
        let client = Socket(host: "127.0.0.1", port: Int(port), timeout: 2)
        do {
            try client.connect()
            try client.write(Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 2\r\n\r\n{}".utf8))
        } catch { check(false, "mcp: send a request (\(error))"); return }
        _ = spin(5) { started.get() }
        client.close()
        check(started.get() && spin(4, until: { cancelled.get() }), "mcp: a request is cancelled when its client hangs up")
    }

    /// The request handler answers from a snapshot, without the main actor (which this test keeps busy).
    @MainActor
    private static func mcpOffMain(_ check: (Bool, String) -> Void) {
        let token = MCPServer.newToken()
        let snap = MCPRequestHandler.Snapshot(port: 1234, token: token, connections: [], allowWrites: false, pool: MCPSessionPool())
        let body = try! JSONSerialization.data(withJSONObject: [["jsonrpc": "2.0", "id": 1, "method": "ping"],
                                                                ["jsonrpc": "2.0", "id": 2, "method": "tools/list"]])
        let req = MCPHTTPRequest(method: "POST", path: "/mcp", headers: ["host": "127.0.0.1:1234", "authorization": "Bearer " + token], body: body)
        let reply = LockedValue<MCPHTTPReply?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            reply.set(await MCPRequestHandler.respond(to: req, snap))
            done.signal()
        }
        // Blocking the main thread: a handler that needed the main actor would time out here.
        let finished = done.wait(timeout: .now() + 5) == .success
        let r = reply.get()
        let answers = r.flatMap { try? JSONSerialization.jsonObject(with: $0.body) as? [[String: Any]] } ?? []
        check(finished && r?.status == 200 && answers.count == 2, "mcp: requests are parsed and answered off the main actor")
        var bad = req
        bad.headers["authorization"] = "Bearer nope"
        let refused = LockedValue<Int?>(nil)
        let done2 = DispatchSemaphore(value: 0)
        Task.detached { refused.set(await MCPRequestHandler.respond(to: bad, snap).status); done2.signal() }
        check(done2.wait(timeout: .now() + 5) == .success && refused.get() == 401, "mcp: the snapshot's token is checked")
    }
}
