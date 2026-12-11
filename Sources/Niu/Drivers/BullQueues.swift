import Foundation

/// Which job-queue library wrote a queue into Redis.
enum BullFlavor: String { case bull = "Bull", bullmq = "BullMQ" }

/// The states a job can be in; the raw value is the Redis key suffix.
enum BullState: String, CaseIterable, Identifiable {
    case waiting = "wait", active, delayed, prioritized, waitingChildren = "waiting-children", completed, failed, paused

    var id: String { rawValue }

    var title: String {
        switch self {
        case .waiting: return "Waiting"
        case .active: return "Active"
        case .delayed: return "Delayed"
        case .prioritized: return "Prioritized"
        case .waitingChildren: return "Waiting children"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .paused: return "Paused"
        }
    }

    var isList: Bool { self == .waiting || self == .active || self == .paused }

    /// States each library keeps in Redis.
    static func states(for flavor: BullFlavor) -> [BullState] {
        flavor == .bullmq ? allCases : [.waiting, .active, .delayed, .completed, .failed, .paused]
    }
}

struct BullQueueInfo: Identifiable, Hashable {
    var prefix: String
    var name: String
    var flavor: BullFlavor
    var isPaused: Bool
    var counts: [BullState: Int]
    var id: String { prefix + ":" + name }
    /// "bull:emails:" - every key of the queue starts with this.
    var base: String { prefix + ":" + name + ":" }
}

struct BullJob: Identifiable, Hashable {
    var id: String
    var name: String
    var data: String
    var opts: String
    var progress: String
    var attemptsMade: Int
    var timestamp: Int64
    var processedOn: Int64?
    var finishedOn: Int64?
    var delay: Int64
    var priority: Int
    var failedReason: String?
    var stacktrace: [String]
    var returnValue: String?
    var parent: String?
    var state: BullState?
    var logs: [String]
}

/// Reads and changes Bull (v3/v4) and BullMQ (v5) queues stored in Redis. Every change
/// runs as one Lua script so workers never see a half-done move.
final class BullService: @unchecked Sendable {   // @unchecked: its RedisDriver is used only inside DBSession.perform, on that queue
    let redis: RedisDriver

    init(redis: RedisDriver) { self.redis = redis }

    private static let suffixes: Set<String> = ["id", "meta", "meta-paused", "wait", "active", "paused", "delayed",
                                                "completed", "failed", "prioritized", "waiting-children", "events", "marker"]

    // MARK: reading

    enum KeyKind: Equatable { case own(String), logs, job }

    /// What key `key` says about a queue under `prefix`: one of the queue's own keys (`<prefix>:<queue>:wait`), a job's
    /// logs (`<prefix>:<queue>:<id>:logs`), or a numbered job (`<prefix>:<queue>:<digits>`). Pure: tested.
    static func queueKey(_ key: String, prefix: String) -> (name: String, kind: KeyKind)? {
        guard key.hasPrefix(prefix + ":") else { return nil }
        let parts = key.dropFirst(prefix.count + 1).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts[0].isEmpty else { return nil }
        let name = String(parts[0])
        if parts.count == 2 {
            let last = String(parts[1])
            if suffixes.contains(last) { return (name, .own(last)) }
            if !last.isEmpty && last.allSatisfy(\.isASCII) && last.allSatisfy(\.isNumber) { return (name, .job) }
            return nil
        }
        if parts.count == 3 && parts[2] == "logs" && !parts[1].isEmpty { return (name, .logs) }
        return nil
    }

    /// `s` with the SCAN pattern's special characters escaped (a prefix such as `{bull}` is matched as written).
    static func globEscaped(_ s: String) -> String {
        var out = ""
        for c in s { if "*?[]\\".contains(c) { out.append("\\") }; out.append(c) }
        return out
    }

    /// The queues under `prefixes`, read-only (SCAN, TYPE, HMGET, EXISTS and the state counts). Every key under a prefix
    /// is looked at, a SCAN page at a time, and only queue names are kept: a queue is known by one of its own keys
    /// (`meta`, `id`, `wait`, `completed`…), by a job's logs (`<prefix>:<queue>:<job>:logs`), or by a numbered job hash
    /// (`<prefix>:<queue>:<n>`, checked with TYPE once per queue): a queue whose jobs were all removed from its lists,
    /// or that keeps no `meta`, still shows.
    /// Self-tests only: runs first in `discoverQueues` (to slow it down or make it fail).
    static let testHook = LockedValue<(@Sendable () throws -> Void)?>(nil)

    func discoverQueues(prefixes: [String] = ["bull"]) throws -> [BullQueueInfo] {
        try Self.testHook.get()?()
        var found: [String: (prefix: String, name: String, suffixes: Set<String>)] = [:]
        for prefix in prefixes where !prefix.isEmpty {
            var jobKeys: [String: String] = [:]   // queue id -> a numbered key to check with TYPE
            var cursor = "0"
            repeat {
                let (next, keys) = try redis.scan(cursor: cursor, match: Self.globEscaped(prefix) + ":*", count: 1000, type: nil)
                for key in keys {
                    guard let q = Self.queueKey(key, prefix: prefix) else { continue }
                    let id = prefix + ":" + q.name
                    switch q.kind {
                    case .own(let suffix): found[id, default: (prefix, q.name, [])].suffixes.insert(suffix)
                    case .logs: found[id, default: (prefix, q.name, [])].suffixes.insert("logs")
                    case .job: if found[id] == nil && jobKeys[id] == nil { jobKeys[id] = key }
                    }
                }
                cursor = next
            } while cursor != "0"
            for (id, key) in jobKeys where found[id] == nil {
                if (try? redis.command(["TYPE", key]).string) == "hash", let q = Self.queueKey(key, prefix: prefix) {
                    found[id] = (prefix, q.name, ["job"])
                }
            }
        }
        var queues: [BullQueueInfo] = []
        for (_, q) in found {
            let base = q.prefix + ":" + q.name + ":"
            let r = try redis.pipeline([["HMGET", base + "meta", "version", "opts.maxLenEvents", "paused"],
                                        ["EXISTS", base + "meta-paused"]])
            let meta = r[0].array ?? []
            let isMQ = q.suffixes.contains("events") || q.suffixes.contains("marker")
                || meta.prefix(2).contains { !$0.isNil }
                || q.suffixes.contains("prioritized") || q.suffixes.contains("waiting-children")
            let flavor: BullFlavor = isMQ ? .bullmq : .bull
            let paused = isMQ ? (meta.count > 2 && !meta[2].isNil) : (r[1].int ?? 0) == 1
            var info = BullQueueInfo(prefix: q.prefix, name: q.name, flavor: flavor, isPaused: paused, counts: [:])
            info.counts = try counts(info)
            queues.append(info)
        }
        return queues.sorted { ($0.name.lowercased(), $0.prefix) < ($1.name.lowercased(), $1.prefix) }
    }

    func counts(_ q: BullQueueInfo) throws -> [BullState: Int] {
        let states = BullState.states(for: q.flavor)
        let r = try redis.pipeline(states.map { [$0.isList ? "LLEN" : "ZCARD", q.base + $0.rawValue] })
        var out: [BullState: Int] = [:]
        for (s, v) in zip(states, r) { out[s] = Int(v.int ?? 0) }
        return out
    }

    func jobs(_ q: BullQueueInfo, state: BullState, start: Int, count: Int) throws -> [BullJob] {
        let key = q.base + state.rawValue
        let stop = String(start + max(1, count) - 1)
        let cmd: [String]
        switch state {
        case .waiting, .active, .paused: cmd = ["LRANGE", key, String(start), stop]
        case .completed, .failed: cmd = ["ZREVRANGE", key, String(start), stop]
        default: cmd = ["ZRANGE", key, String(start), stop]
        }
        let ids = try redis.command(cmd).array?.compactMap { $0.string } ?? []
        if ids.isEmpty { return [] }
        let hashes = try redis.pipeline(ids.map { ["HGETALL", q.base + $0] })
        return zip(ids, hashes).map { id, h in
            var job = Self.parseJob(id: id, flat: h.array ?? [])
            job.state = state
            return job
        }
    }

    func job(_ q: BullQueueInfo, id: String) throws -> BullJob? {
        let r = try redis.pipeline([["HGETALL", q.base + id], ["LRANGE", q.base + id + ":logs", "0", "-1"]])
        guard let flat = r[0].array, !flat.isEmpty else { return nil }
        var job = Self.parseJob(id: id, flat: flat)
        job.logs = r[1].array?.compactMap { $0.string } ?? []
        let state = try redis.command(["EVAL", Self.stateScript, "0", q.base, id]).string ?? ""
        job.state = BullState(rawValue: state)
        return job
    }

    static func parseJob(id: String, flat: [RESP]) -> BullJob {
        var f: [String: String] = [:]
        var i = 0
        while i + 1 < flat.count { f[flat[i].string ?? ""] = flat[i + 1].string ?? ""; i += 2 }
        func i64(_ k: String) -> Int64? { f[k].flatMap { Int64($0) ?? Double($0).map { Int64($0) } } }
        var trace: [String] = []
        if let st = f["stacktrace"], let d = st.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: d) as? [Any] {
            trace = arr.map { "\($0)" }
        }
        let failed = f["failedReason"].flatMap { $0.isEmpty ? nil : $0 }
        return BullJob(id: id,
                       name: flat.isEmpty ? "(missing)" : (f["name"] ?? "__default__"),
                       data: f["data"] ?? "",
                       opts: f["opts"] ?? "{}",
                       progress: f["progress"] ?? "0",
                       attemptsMade: Int(f["atm"] ?? f["attemptsMade"] ?? "0") ?? 0,
                       timestamp: i64("timestamp") ?? 0,
                       processedOn: i64("processedOn"),
                       finishedOn: i64("finishedOn"),
                       delay: i64("delay") ?? 0,
                       priority: Int(i64("priority") ?? 0),
                       failedReason: failed,
                       stacktrace: trace,
                       returnValue: f["returnvalue"],
                       parent: f["parentKey"],
                       state: nil,
                       logs: [])
    }

    // MARK: changing

    private func run(_ script: String, _ q: BullQueueInfo, _ args: [String]) throws -> RESP {
        try redis.command(["EVAL", Self.common + script, "0", q.base, q.flavor == .bullmq ? "mq" : "bull", Self.nowMs()] + args)
    }

    private static func nowMs() -> String { String(Int64(Date().timeIntervalSince1970 * 1000)) }

    func retry(_ q: BullQueueInfo, ids: [String]) throws {
        guard !ids.isEmpty else { return }
        _ = try run(Self.retryScript, q, ids)
    }

    func retryAllFailed(_ q: BullQueueInfo) throws -> Int {
        var total = 0
        while true {
            let ids = try redis.command(["ZRANGE", q.base + "failed", "0", "999"]).array?.compactMap { $0.string } ?? []
            if ids.isEmpty { break }
            let moved = Int(try run(Self.retryScript, q, ids).int ?? 0)
            total += moved
            if moved == 0 { break }
        }
        return total
    }

    func promote(_ q: BullQueueInfo, ids: [String]) throws {
        guard !ids.isEmpty else { return }
        _ = try run(Self.promoteScript, q, ids)
    }

    func remove(_ q: BullQueueInfo, ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let locked = try run(Self.removeScript, q, ids).int ?? 0
        if locked > 0 { throw DBError("\(locked) job(s) are being processed right now and were left in place") }
    }

    func clean(_ q: BullQueueInfo, state: BullState, olderThanMs: Int64?) throws -> Int {
        if state == .active { throw DBError("Active jobs are being processed and can't be cleaned") }
        let cutoff = olderThanMs.map { String(Int64(Date().timeIntervalSince1970 * 1000) - $0) } ?? "-1"
        return Int(try run(Self.cleanScript, q, [state.rawValue, state.isList ? "list" : "zset", cutoff]).int ?? 0)
    }

    func pause(_ q: BullQueueInfo) throws { _ = try run(Self.pauseScript, q, ["paused"]) }
    func resume(_ q: BullQueueInfo) throws { _ = try run(Self.pauseScript, q, ["resumed"]) }

    func add(_ q: BullQueueInfo, name: String, dataJSON: String, delayMs: Int64, priority: Int, attempts: Int) throws -> String {
        let data = dataJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : dataJSON
        guard let d = data.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) != nil else {
            throw DBError("The job data isn't valid JSON")
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var opts: [String: Any] = ["attempts": max(1, attempts), "delay": max(0, delayMs)]
        if priority > 0 { opts["priority"] = priority }
        if q.flavor == .bull { opts["timestamp"] = now }
        let optsJSON = String(decoding: try JSONSerialization.data(withJSONObject: opts, options: [.sortedKeys]), as: UTF8.self)
        let r = try redis.command(["EVAL", Self.common + Self.addScript, "0", q.base, q.flavor == .bullmq ? "mq" : "bull",
                                   String(now), name.isEmpty ? "__default__" : name, data, optsJSON,
                                   String(max(0, delayMs)), String(max(0, priority))])
        return r.string ?? ""
    }

    func updateData(_ q: BullQueueInfo, id: String, dataJSON: String) throws {
        guard let d = dataJSON.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) != nil else {
            throw DBError("The job data isn't valid JSON")
        }
        let r = try redis.command(["EVAL", "if redis.call('EXISTS', KEYS[1]) == 1 then redis.call('HSET', KEYS[1], 'data', ARGV[1]) return 1 end return 0",
                                   "1", q.base + id, dataJSON])
        if r.int != 1 { throw DBError("Job \(id) no longer exists") }
    }

    // MARK: Lua

    /// Shared prelude: ARGV[1] base key, ARGV[2] "mq"/"bull", ARGV[3] now (ms); job args from ARGV[4].
    private static let common = """
    local r = redis.call
    local base, mq, now = ARGV[1], ARGV[2] == 'mq', tonumber(ARGV[3])
    local function isPaused()
      if mq then return r('HEXISTS', base .. 'meta', 'paused') == 1 end
      return r('EXISTS', base .. 'meta-paused') == 1
    end
    local function maxEvents() return tonumber(r('HGET', base .. 'meta', 'opts.maxLenEvents')) or 10000 end
    local function event(...) if mq then r('XADD', base .. 'events', 'MAXLEN', '~', maxEvents(), '*', ...) end end
    local function pushCmdFor(jk)
      local ok, o = pcall(cjson.decode, r('HGET', jk, 'opts') or '{}')
      if ok and type(o) == 'table' and o.lifo then return 'RPUSH' end
      return 'LPUSH'
    end
    -- Puts a job where workers take it from, the way each library does.
    local function enqueue(id, pushCmd)
      local jk = base .. id
      local paused = isPaused()
      local target = paused and (base .. 'paused') or (base .. 'wait')
      local prio = tonumber(r('HGET', jk, 'priority')) or 0
      if mq then
        if prio > 0 then
          local c = r('INCR', base .. 'pc')
          r('ZADD', base .. 'prioritized', prio * 0x100000000 + c % 0x100000000, id)
        else
          r(pushCmd, target, id)
        end
        if not paused then r('ZADD', base .. 'marker', 0, '0') end
      else
        if prio > 0 then
          r('ZADD', base .. 'priority', prio, id)
          local count = r('ZCOUNT', base .. 'priority', 0, prio)
          local at = r('LINDEX', target, r('LLEN', target) - (count - 1))
          if at then r('LINSERT', target, 'BEFORE', at, id) else r('RPUSH', target, id) end
        else
          r(pushCmd, target, id)
        end
      end
    end

    """

    /// failed/completed -> waiting. Returns how many moved.
    private static let retryScript = """
    local moved = 0
    for i = 4, #ARGV do
      local id = ARGV[i]
      local jk = base .. id
      if r('EXISTS', jk) == 1 and r('EXISTS', jk .. ':lock') == 0 then
        local prev
        if r('ZREM', base .. 'failed', id) == 1 then prev = 'failed'
        elseif r('ZREM', base .. 'completed', id) == 1 then prev = 'completed' end
        if prev then
          r('HDEL', jk, 'finishedOn', 'processedOn', prev == 'failed' and 'failedReason' or 'returnvalue')
          if not mq then r('HSET', jk, 'retriedOn', now) end
          enqueue(id, pushCmdFor(jk))
          event('event', 'waiting', 'jobId', id, 'prev', prev)
          moved = moved + 1
        end
      end
    end
    return moved
    """

    /// delayed -> waiting now.
    private static let promoteScript = """
    local moved = 0
    for i = 4, #ARGV do
      local id = ARGV[i]
      if r('ZREM', base .. 'delayed', id) == 1 then
        enqueue(id, 'LPUSH')
        r('HSET', base .. id, 'delay', 0)
        event('event', 'waiting', 'jobId', id, 'prev', 'delayed')
        moved = moved + 1
      end
    end
    return moved
    """

    private static let removeJobFn = """
    local function removeJob(id)
      local jk = base .. id
      for _, s in ipairs({'wait', 'paused', 'active'}) do r('LREM', base .. s, 0, id) end
      for _, s in ipairs({'delayed', 'prioritized', 'completed', 'failed', 'waiting-children', 'priority'}) do
        r('ZREM', base .. s, id)
      end
      r('DEL', jk, jk .. ':logs', jk .. ':dependencies', jk .. ':processed', jk .. ':failed', jk .. ':unsuccessful')
      event('event', 'removed', 'jobId', id, 'prev', 'unknown')
    end

    """

    /// Returns how many jobs were skipped because a worker holds their lock.
    private static let removeScript = removeJobFn + """
    local locked = 0
    for i = 4, #ARGV do
      local id = ARGV[i]
      if r('EXISTS', base .. id .. ':lock') == 1 then locked = locked + 1 else removeJob(id) end
    end
    return locked
    """

    /// ARGV[4] state, ARGV[5] list|zset, ARGV[6] cutoff ms (-1 = everything).
    private static let cleanScript = removeJobFn + """
    local key, kind, cutoff = base .. ARGV[4], ARGV[5], tonumber(ARGV[6])
    local ids
    if kind == 'list' then ids = r('LRANGE', key, 0, -1)
    elseif cutoff >= 0 and (ARGV[4] == 'completed' or ARGV[4] == 'failed') then ids = r('ZRANGEBYSCORE', key, '-inf', cutoff)
    else ids = r('ZRANGE', key, 0, -1) end
    local n = 0
    for _, id in ipairs(ids) do
      local old = true
      if cutoff >= 0 then
        local ts = tonumber(r('HGET', base .. id, 'finishedOn') or r('HGET', base .. id, 'timestamp') or '0') or 0
        old = ts <= cutoff
      end
      if old and r('EXISTS', base .. id .. ':lock') == 0 then removeJob(id) n = n + 1 end
    end
    return n
    """

    /// ARGV[4] 'paused' or 'resumed'.
    private static let pauseScript = """
    local pausing = ARGV[4] == 'paused'
    local from = base .. (pausing and 'wait' or 'paused')
    local to = base .. (pausing and 'paused' or 'wait')
    local hasJobs = r('EXISTS', from) == 1
    if hasJobs then r('RENAME', from, to) end
    if mq then
      if pausing then
        r('HSET', base .. 'meta', 'paused', 1)
        r('DEL', base .. 'marker')
      else
        r('HDEL', base .. 'meta', 'paused')
        if hasJobs or r('ZCARD', base .. 'prioritized') > 0 then
          r('ZADD', base .. 'marker', 0, '0')
        else
          local nxt = r('ZRANGE', base .. 'delayed', 0, 0, 'WITHSCORES')
          if nxt[2] then r('ZADD', base .. 'marker', tonumber(nxt[2]) / 0x1000, '1') end
        end
      end
      event('event', ARGV[4])
    else
      if pausing then r('SET', base .. 'meta-paused', 1) r('HSET', base .. 'meta', 'paused', 1)
      else r('DEL', base .. 'meta-paused') r('HDEL', base .. 'meta', 'paused') end
      r('PUBLISH', base .. ARGV[4], ARGV[4])
    end
    return 1
    """

    /// ARGV[4] name, [5] data, [6] opts, [7] delay, [8] priority. Returns the new job id.
    private static let addScript = """
    local name, data, opts, delay, prio = ARGV[4], ARGV[5], ARGV[6], tonumber(ARGV[7]), tonumber(ARGV[8])
    local counter = r('INCR', base .. 'id')
    local id = tostring(counter)
    local jk = base .. id
    r('HMSET', jk, 'name', name, 'data', data, 'opts', opts, 'timestamp', now, 'delay', delay, 'priority', prio)
    event('event', 'added', 'jobId', id, 'name', name)
    if delay > 0 then
      local at = now + delay
      local score
      if mq then
        local minS, maxS = at * 0x1000, (at + 1) * 0x1000 - 1
        score = minS
        local last = r('ZREVRANGEBYSCORE', base .. 'delayed', maxS, minS, 'WITHSCORES', 'LIMIT', 0, 1)
        if last[2] then
          local cur = tonumber(last[2])
          if cur >= maxS then score = maxS else score = cur + 1 end
        end
      else
        score = at * 0x1000 + bit.band(counter, 0xfff)
      end
      r('ZADD', base .. 'delayed', score, id)
      if mq then
        event('event', 'delayed', 'jobId', id, 'delay', at)
        local nxt = r('ZRANGE', base .. 'delayed', 0, 0, 'WITHSCORES')
        if nxt[2] then r('ZADD', base .. 'marker', tonumber(nxt[2]) / 0x1000, '1') end
      else
        r('PUBLISH', base .. 'delayed', at)
      end
    else
      enqueue(id, 'LPUSH')
      event('event', 'waiting', 'jobId', id)
    end
    return id
    """

    /// ARGV[1] base, ARGV[2] job id -> state name or ''.
    private static let stateScript = """
    local r, base, id = redis.call, ARGV[1], ARGV[2]
    for _, s in ipairs({'completed', 'failed', 'delayed', 'prioritized', 'waiting-children'}) do
      if r('ZSCORE', base .. s, id) then return s end
    end
    for _, s in ipairs({'active', 'wait', 'paused'}) do
      local ok, pos = pcall(r, 'LPOS', base .. s, id)
      if ok and pos then return s end
      if not ok then
        for _, v in ipairs(r('LRANGE', base .. s, 0, -1)) do if v == id then return s end end
      end
    end
    return ''
    """
}
