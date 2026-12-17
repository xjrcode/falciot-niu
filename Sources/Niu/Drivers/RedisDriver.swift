import Foundation

/// One Redis reply (RESP2).
indirect enum RESP {
    case simple(String)
    case error(String)
    case integer(Int64)
    case bulk(Data?)
    case array([RESP]?)

    var string: String? {
        switch self {
        case .simple(let s), .error(let s): return s
        case .integer(let i): return String(i)
        case .bulk(let d): return d.map { String(decoding: $0, as: UTF8.self) }
        case .array: return nil
        }
    }

    var int: Int64? {
        switch self {
        case .integer(let i): return i
        case .simple(let s): return Int64(s)
        case .bulk(let d): return d.flatMap { Int64(String(decoding: $0, as: UTF8.self)) }
        default: return nil
        }
    }

    var array: [RESP]? { if case .array(let a) = self { return a }; return nil }

    var isNil: Bool {
        switch self {
        case .bulk(nil), .array(nil): return true
        default: return false
        }
    }

    var isError: Bool { if case .error = self { return true }; return false }

    /// Text the way redis-cli prints it.
    var display: String { render(indent: 0) }

    private func render(indent: Int) -> String {
        switch self {
        case .simple(let s): return s
        case .error(let s): return "(error) " + s
        case .integer(let i): return "(integer) \(i)"
        case .bulk(nil), .array(nil): return "(nil)"
        case .bulk(let d?): return RESP.quote(d)
        case .array(let items?):
            if items.isEmpty { return "(empty array)" }
            let width = String(items.count).count
            var lines: [String] = []
            for (i, item) in items.enumerated() {
                let num = String(i + 1)
                let label = String(repeating: " ", count: width - num.count) + num + ") "
                // Nested arrays indent their own continuation lines.
                let body = item.render(indent: indent + label.count)
                let first = (i == 0 ? "" : String(repeating: " ", count: indent)) + label
                lines.append(first + body)
            }
            return lines.joined(separator: "\n")
        }
    }

    /// redis-cli style quoting: printable ASCII stays, the rest is escaped.
    static func quote(_ d: Data) -> String {
        var s = "\""
        if let text = String(data: d, encoding: .utf8) {
            for ch in text.unicodeScalars {
                switch ch {
                case "\\": s += "\\\\"
                case "\"": s += "\\\""
                case "\n": s += "\\n"
                case "\r": s += "\\r"
                case "\t": s += "\\t"
                default:
                    if ch.value < 0x20 || ch.value == 0x7f { s += String(format: "\\x%02x", ch.value) } else { s.unicodeScalars.append(ch) }
                }
            }
        } else {
            for b in d {
                if b >= 0x20 && b < 0x7f && b != 0x22 && b != 0x5c { s.append(Character(UnicodeScalar(b))) } else { s += String(format: "\\x%02x", b) }
            }
        }
        return s + "\""
    }
}

struct RedisKeyInfo: Hashable {
    var key: String
    var type: String
    /// -1 no expiry, -2 key missing.
    var ttlMs: Int64
}

enum RedisValue {
    case string(Data)
    case hash([(String, String)])
    case list([String])
    case set([String])
    case zset([(String, Double)])
    case stream([(id: String, fields: [(String, String)])])
    case json(String)
    case none
}

/// A blocking Redis client speaking RESP2 over `Socket`.
final class RedisDriver: @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let config: ConnectionConfig
    private(set) var currentDB: Int
    private var socket: Socket?
    private let lock = NSRecursiveLock()
    let tap = QueryTap()

    init(config: ConnectionConfig) {
        self.config = config
        currentDB = Int(config.database.trimmingCharacters(in: .whitespaces)) ?? 0
    }

    deinit { close() }

    func connect() throws {
        lock.lock(); defer { lock.unlock() }
        socket?.close()
        let s = Socket(host: config.host.isEmpty ? "127.0.0.1" : config.host,
                       port: config.port == 0 ? 6379 : config.port)
        try s.connect()
        // The certificate is checked unless the connection says not to (`tlsSkipVerify`).
        if config.useTLS { try s.startTLS(serverName: config.tlsServerName, trust: config.tlsTrust) }
        socket = s
        do {
            if !config.password.isEmpty {
                if config.user.isEmpty { try command(["AUTH", config.password]) }
                else { try command(["AUTH", config.user, config.password]) }
            }
            if currentDB != 0 { try command(["SELECT", String(currentDB)]) }
        } catch {
            close()
            throw error
        }
        // The first exchange, so a connection the server drops is not shown as made: without a password nothing
        // had been sent yet. An error reply still shows the server answers (a user not allowed to PING), except
        // NOAUTH: the server wants a password.
        do {
            let r = try roundTrip([[Data("PING".utf8)]])[0]
            if case .error(let msg) = r, msg.hasPrefix("NOAUTH") { throw DBError(msg) }
        } catch {
            close()
            throw Self.helloFailed(error, tls: config.useTLS)
        }
    }

    /// The first exchange failed. A server that hangs up at once on a plain connection usually wants TLS.
    static func helloFailed(_ error: Error, tls: Bool) -> Error {
        let text = (error as? DBError)?.message ?? ""
        guard !tls, text.contains("closed the connection") || text.hasPrefix("Connection lost") else { return error }
        return DBError(text + ". " + L("If the server requires TLS, turn on Use TLS in the connection."))
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        socket?.close()
        socket = nil
    }

    // MARK: wire

    private static func encode(_ args: [Data], into w: inout [UInt8]) {
        w.append(contentsOf: Array("*\(args.count)\r\n".utf8))
        for a in args {
            w.append(contentsOf: Array("$\(a.count)\r\n".utf8))
            w.append(contentsOf: a)
            w.append(13); w.append(10)
        }
    }

    private func readReply(_ s: Socket) throws -> RESP {
        let line = try s.readLine()
        guard let kind = line.first else { throw DBError("Empty reply from Redis") }
        let text = String(decoding: line.dropFirst(), as: UTF8.self)
        switch kind {
        case UInt8(ascii: "+"): return .simple(text)
        case UInt8(ascii: "-"): return .error(text)
        case UInt8(ascii: ":"): return .integer(Int64(text) ?? 0)
        case UInt8(ascii: "$"):
            let n = Int(text) ?? -1
            if n < 0 { return .bulk(nil) }
            let body = try s.readExactly(n + 2)
            return .bulk(Data(body[0..<n]))
        case UInt8(ascii: "*"):
            let n = Int(text) ?? -1
            if n < 0 { return .array(nil) }
            var items: [RESP] = []
            items.reserveCapacity(n)
            for _ in 0..<n { items.append(try readReply(s)) }
            return .array(items)
        default:
            throw DBError("Unexpected reply from Redis: \(String(decoding: line, as: UTF8.self))")
        }
    }

    /// Sends commands and reads their replies; a broken connection is closed so the
    /// next call reconnects. Logged as one entry per round trip (a pipeline: one line per command).
    private func roundTrip(_ cmds: [[Data]]) throws -> [RESP] {
        for c in cmds { try ReadOnlyRun.check(redis: c) }
        lock.lock(); defer { lock.unlock() }
        return try tap.record(Self.logText(cmds), database: "db\(currentDB)", summary: Self.summary) { try exchange(cmds) }
    }

    private static func logText(_ cmds: [[Data]]) -> String {
        var lines: [String] = []
        for c in cmds.prefix(200) {
            let args = SecretMask.redis(c.map { String(decoding: $0.prefix(2000), as: UTF8.self) })
            lines.append(args.map { a in a.isEmpty || a.contains(where: { $0 == " " || $0 == "\"" || $0.isNewline }) ? RESP.quote(Data(a.utf8)) : a }.joined(separator: " "))
        }
        if cmds.count > 200 { lines.append("… \(cmds.count - 200) more commands") }
        return lines.joined(separator: "\n")
    }

    private static func summary(_ replies: [RESP]) -> QueryTap.Outcome {
        if let e = replies.first(where: \.isError) { return QueryTap.Outcome(error: e.string) }
        guard replies.count == 1 else { return QueryTap.Outcome() }
        switch replies[0] {
        case .array(let a?): return QueryTap.Outcome(rows: a.count)
        case .integer(let n): return QueryTap.Outcome(affected: Int(n))
        default: return QueryTap.Outcome()
        }
    }

    private func exchange(_ cmds: [[Data]]) throws -> [RESP] {
        if socket == nil || socket?.isOpen == false { try connect() }
        guard let s = socket else { throw DBError("Not connected") }
        var out = [UInt8]()
        for c in cmds { Self.encode(c, into: &out) }
        do {
            try s.write(out)
            var replies: [RESP] = []
            replies.reserveCapacity(cmds.count)
            for _ in cmds { replies.append(try readReply(s)) }
            return replies
        } catch {
            s.close()
            socket = nil
            throw error
        }
    }

    @discardableResult
    func command(_ args: [String]) throws -> RESP {
        try command(data: args.map { Data($0.utf8) })
    }

    @discardableResult
    func command(data args: [Data]) throws -> RESP {
        guard !args.isEmpty else { throw DBError("Empty command") }
        let r = try roundTrip([args])[0]
        if case .error(let msg) = r { throw DBError(msg) }
        if let name = args.first.map({ String(decoding: $0, as: UTF8.self).uppercased() }), name == "SELECT",
           args.count > 1, let db = Int(String(decoding: args[1], as: UTF8.self)) {
            currentDB = db
        }
        return r
    }

    func pipeline(_ cmds: [[String]]) throws -> [RESP] {
        if cmds.isEmpty { return [] }
        var all: [RESP] = []
        // Keep each batch bounded so huge pipelines don't hold everything in memory at once.
        var i = 0
        while i < cmds.count {
            let batch = Array(cmds[i..<min(cmds.count, i + 1000)])
            all.append(contentsOf: try roundTrip(batch.map { $0.map { Data($0.utf8) } }))
            i += 1000
        }
        return all
    }

    // MARK: helpers

    func select(_ db: Int) throws {
        try command(["SELECT", String(db)])
        currentDB = db
    }

    func databases() throws -> [(index: Int, keys: Int)] {
        var count = 16
        if let r = try? command(["CONFIG", "GET", "databases"]), let a = r.array, a.count >= 2, let n = a[1].int, n > 0 {
            count = Int(n)
        }
        var keys: [Int: Int] = [:]
        if let info = try? command(["INFO", "keyspace"]).string {
            for line in info.split(whereSeparator: \.isNewline) where line.hasPrefix("db") {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, let idx = Int(parts[0].dropFirst(2)) else { continue }
                for kv in parts[1].split(separator: ",") where kv.hasPrefix("keys=") {
                    keys[idx] = Int(kv.dropFirst(5)) ?? 0
                }
                count = max(count, idx + 1)
            }
        }
        return (0..<count).map { ($0, keys[$0] ?? 0) }
    }

    func scan(cursor: String, match: String, count: Int, type: String?) throws -> (next: String, keys: [String]) {
        var args = ["SCAN", cursor]
        if !match.isEmpty && match != "*" { args += ["MATCH", match] }
        args += ["COUNT", String(max(1, count))]
        if let t = type, !t.isEmpty { args += ["TYPE", t] }
        let r = try command(args)
        guard let a = r.array, a.count == 2 else { throw DBError("Unexpected SCAN reply") }
        return (a[0].string ?? "0", a[1].array?.compactMap { $0.string } ?? [])
    }

    func scanAll(match: String, limit: Int, type: String?) throws -> [String] {
        var cursor = "0"
        var seen = Set<String>()
        var out: [String] = []
        repeat {
            let (next, keys) = try scan(cursor: cursor, match: match, count: 1000, type: type)
            for k in keys where seen.insert(k).inserted {
                out.append(k)
                if out.count >= limit { return out }
            }
            cursor = next
        } while cursor != "0"
        return out
    }

    func keyInfo(_ keys: [String]) throws -> [RedisKeyInfo] {
        var cmds: [[String]] = []
        cmds.reserveCapacity(keys.count * 2)
        for k in keys { cmds.append(["TYPE", k]); cmds.append(["PTTL", k]) }
        let r = try pipeline(cmds)
        return keys.enumerated().map { i, k in
            RedisKeyInfo(key: k, type: r[2 * i].string ?? "none", ttlMs: r[2 * i + 1].int ?? -2)
        }
    }

    func loadValue(key: String, type: String, limit: Int = 1000) throws -> RedisValue {
        switch type {
        case "string":
            guard case .bulk(let d) = try command(["GET", key]) else { return .none }
            return d.map { .string($0) } ?? .none
        case "hash":
            var pairs: [(String, String)] = []
            try scanCollection("HSCAN", key: key, limit: limit, stride: 2) { items in
                var i = 0
                while i + 1 < items.count { pairs.append((items[i].string ?? "", items[i + 1].string ?? "")); i += 2 }
                return pairs.count
            }
            return .hash(pairs)
        case "list":
            let a = try command(["LRANGE", key, "0", String(limit - 1)]).array ?? []
            return .list(a.map { $0.string ?? "" })
        case "set":
            var members: [String] = []
            try scanCollection("SSCAN", key: key, limit: limit) { items in
                members.append(contentsOf: items.map { $0.string ?? "" })
                return members.count
            }
            return .set(members)
        case "zset":
            let a = try command(["ZRANGE", key, "0", String(limit - 1), "WITHSCORES"]).array ?? []
            var out: [(String, Double)] = []
            var i = 0
            while i + 1 < a.count { out.append((a[i].string ?? "", Double(a[i + 1].string ?? "") ?? 0)); i += 2 }
            return .zset(out)
        case "stream":
            let a = try command(["XREVRANGE", key, "+", "-", "COUNT", String(min(limit, 200))]).array ?? []
            let entries: [(id: String, fields: [(String, String)])] = a.compactMap { e in
                guard let parts = e.array, parts.count == 2 else { return nil }
                let flat = parts[1].array ?? []
                var fields: [(String, String)] = []
                var i = 0
                while i + 1 < flat.count { fields.append((flat[i].string ?? "", flat[i + 1].string ?? "")); i += 2 }
                return (parts[0].string ?? "", fields)
            }
            return .stream(entries)
        case "ReJSON-RL":
            return .json(try command(["JSON.GET", key]).string ?? "null")
        default:
            return .none
        }
    }

    /// HSCAN/SSCAN until the cursor wraps or `limit` items were collected.
    private func scanCollection(_ cmd: String, key: String, limit: Int, stride: Int = 1, take: ([RESP]) -> Int) throws {
        var count = 0
        var cursor = "0"
        guard limit > 0 else { return }
        repeat {
            let r = try command([cmd, key, cursor, "COUNT", "500"])
            guard let a = r.array, a.count == 2, let items = a[1].array else { throw DBError("Unexpected \(cmd) reply") }
            cursor = a[0].string ?? "0"
            // COUNT is a hint. Small collections can come back in full on the first scan.
            let n = min(items.count / stride, limit - count) * stride
            count = take(n == items.count ? items : Array(items.prefix(n)))
            if count >= limit { return }
        } while cursor != "0"
    }

    func length(key: String, type: String) throws -> Int {
        let cmd: String
        switch type {
        case "string": cmd = "STRLEN"
        case "hash": cmd = "HLEN"
        case "list": cmd = "LLEN"
        case "set": cmd = "SCARD"
        case "zset": cmd = "ZCARD"
        case "stream": cmd = "XLEN"
        default: return 0
        }
        return Int(try command([cmd, key]).int ?? 0)
    }

    /// Splits a typed command line like redis-cli does: spaces separate arguments,
    /// "double quotes" understand \n \r \t \b \a \\ \" \xHH, 'single quotes' only \'.
    static func parseCommandLine(_ line: String) -> [Data] {
        var args: [Data] = []
        let chars = Array(line.unicodeScalars)
        var i = 0
        func hexVal(_ c: UnicodeScalar) -> UInt8? { UInt8(String(c), radix: 16) }
        while i < chars.count {
            while i < chars.count, chars[i] == " " || chars[i] == "\t" || chars[i] == "\n" || chars[i] == "\r" { i += 1 }
            if i >= chars.count { break }
            var bytes = [UInt8]()
            var inDouble = false, inSingle = false
            func add(_ c: UnicodeScalar) { bytes.append(contentsOf: Array(String(c).utf8)) }
            while i < chars.count {
                let c = chars[i]
                if inDouble {
                    if c == "\\", i + 3 < chars.count, chars[i + 1] == "x", let h = hexVal(chars[i + 2]), let l = hexVal(chars[i + 3]) {
                        bytes.append(h << 4 | l); i += 4; continue
                    } else if c == "\\", i + 1 < chars.count {
                        let n = chars[i + 1]
                        switch n {
                        case "n": bytes.append(10)
                        case "r": bytes.append(13)
                        case "t": bytes.append(9)
                        case "b": bytes.append(8)
                        case "a": bytes.append(7)
                        default: add(n)
                        }
                        i += 2; continue
                    } else if c == "\"" {
                        inDouble = false; i += 1
                        if i < chars.count, chars[i] != " " && chars[i] != "\t" { /* lenient: keep reading */ }
                        continue
                    }
                    add(c); i += 1
                } else if inSingle {
                    if c == "\\", i + 1 < chars.count, chars[i + 1] == "'" { add("'"); i += 2; continue }
                    if c == "'" { inSingle = false; i += 1; continue }
                    add(c); i += 1
                } else {
                    if c == " " || c == "\t" || c == "\n" || c == "\r" { break }
                    if c == "\"" { inDouble = true; i += 1; continue }
                    if c == "'" { inSingle = true; i += 1; continue }
                    add(c); i += 1
                }
            }
            args.append(Data(bytes))
        }
        return args
    }
}
