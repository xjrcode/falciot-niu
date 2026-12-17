import Foundation
import dnssd

/// A parsed `mongodb://` or `mongodb+srv://` connection string.
struct MongoURI {
    var hosts: [(host: String, port: Int)] = []
    var user: String?
    var password: String?
    var database: String?
    /// Option names lower-cased (authsource, tls, replicaset, directconnection, authmechanism...).
    var options: [String: String] = [:]
    var isSRV = false

    static func parse(_ uri: String) throws -> MongoURI {
        var out = MongoURI()
        var rest: Substring
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("mongodb+srv://") { out.isSRV = true; rest = trimmed.dropFirst(14) }
        else if trimmed.hasPrefix("mongodb://") { rest = trimmed.dropFirst(10) }
        else { throw DBError("The address must start with mongodb:// or mongodb+srv://") }

        if let q = rest.firstIndex(of: "?") {
            out.addOptions(String(rest[rest.index(after: q)...]))
            rest = rest[..<q]
        }
        // Credentials end at the last '@' (passwords may contain '@' when not encoded).
        if let at = rest.lastIndex(of: "@") {
            let cred = rest[..<at]
            rest = rest[rest.index(after: at)...]
            if let colon = cred.firstIndex(of: ":") {
                out.user = String(cred[..<colon]).removingPercentEncoding ?? String(cred[..<colon])
                let pw = String(cred[cred.index(after: colon)...])
                out.password = pw.removingPercentEncoding ?? pw
            } else {
                out.user = String(cred).removingPercentEncoding ?? String(cred)
            }
        }
        var hostPart = rest
        if let slash = rest.firstIndex(of: "/") {
            hostPart = rest[..<slash]
            let db = String(rest[rest.index(after: slash)...])
            if !db.isEmpty { out.database = db.removingPercentEncoding ?? db }
        }
        for h in hostPart.split(separator: ",") where !h.isEmpty {
            var host = String(h)
            var port = 27017
            if host.hasPrefix("[") , let close = host.firstIndex(of: "]") { // [ipv6]:port
                let inner = String(host[host.index(after: host.startIndex)..<close])
                let after = host[host.index(after: close)...]
                if after.hasPrefix(":"), let p = Int(after.dropFirst()) { port = p }
                host = inner
            } else if let colon = host.lastIndex(of: ":") {
                guard let p = Int(host[host.index(after: colon)...]) else { throw DBError("Bad port in '\(h)'") }
                port = p
                host = String(host[..<colon])
            }
            out.hosts.append((host, port))
        }
        guard !out.hosts.isEmpty else { throw DBError("The address has no host") }
        if out.isSRV && (out.hosts.count != 1 || hostPart.contains(":")) {
            throw DBError("mongodb+srv:// needs exactly one host name and no port")
        }
        return out
    }

    mutating func addOptions(_ query: String, overwrite: Bool = true) {
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard let k = kv.first else { continue }
            let key = String(k).lowercased()
            let val = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            if overwrite || options[key] == nil { options[key] = val }
        }
    }

    func flag(_ name: String) -> Bool? {
        guard let v = options[name.lowercased()] else { return nil }
        return v == "true" || v == "1"
    }

    /// The SRV hosts must live under the parent domain of the given name.
    static func srvTargetAllowed(_ target: String, for name: String) -> Bool {
        let parts = name.lowercased().split(separator: ".")
        guard parts.count >= 2 else { return false }
        let parent = parts.dropFirst().joined(separator: ".")
        let t = target.lowercased().hasSuffix(".") ? String(target.lowercased().dropLast()) : target.lowercased()
        return t.hasSuffix("." + parent)
    }
}

/// DNS SRV and TXT lookups for mongodb+srv:// addresses.
enum MongoDNS {
    private final class Box { var records: [[UInt8]] = []; var done = false; var error: Int32 = 0 }

    static func query(_ name: String, type: Int) throws -> [[UInt8]] {
        let box = Box()
        var ref: DNSServiceRef?
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        let err = DNSServiceQueryRecord(&ref, 0, 0, name, UInt16(type), UInt16(kDNSServiceClass_IN), { _, flags, _, error, _, _, _, len, data, _, ctx in
            let box = Unmanaged<Box>.fromOpaque(ctx!).takeUnretainedValue()
            if error != kDNSServiceErr_NoError { box.error = error; box.done = true; return }
            if let data = data { box.records.append(Array(UnsafeRawBufferPointer(start: data, count: Int(len)))) }
            if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 { box.done = true }
        }, ctx)
        guard err == kDNSServiceErr_NoError, let r = ref else { throw DBError("DNS lookup of \(name) failed (\(err))") }
        defer { DNSServiceRefDeallocate(r) }
        let fd = DNSServiceRefSockFD(r)
        let deadline = Date().addingTimeInterval(8)
        while !box.done && Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 500) > 0 { DNSServiceProcessResult(r) }
        }
        if box.error != 0 && box.records.isEmpty {
            if box.error == kDNSServiceErr_NoSuchRecord || box.error == kDNSServiceErr_NoSuchName { return [] }
            throw DBError("DNS lookup of \(name) failed (\(box.error))")
        }
        if !box.done && box.records.isEmpty { throw DBError("DNS lookup of \(name) timed out") }
        return box.records
    }

    static func srv(_ name: String) throws -> [(host: String, port: Int)] {
        try query(name, type: Int(kDNSServiceType_SRV)).compactMap { rec in
            guard rec.count > 7 else { return nil }
            let port = Int(rec[4]) << 8 | Int(rec[5])
            var labels: [String] = []
            var i = 6
            while i < rec.count, rec[i] != 0 {
                let n = Int(rec[i])
                guard i + 1 + n <= rec.count else { return nil }
                labels.append(String(decoding: rec[(i + 1)..<(i + 1 + n)], as: UTF8.self))
                i += 1 + n
            }
            return (labels.joined(separator: "."), port)
        }
    }

    /// Each TXT record, its character strings joined (the spec reads one record as one option string).
    static func txt(_ name: String) throws -> [String] {
        try query(name, type: Int(kDNSServiceType_TXT)).map { rec in
            var parts: [String] = []
            var i = 0
            while i < rec.count {
                let n = Int(rec[i])
                guard i + 1 + n <= rec.count else { break }
                parts.append(String(decoding: rec[(i + 1)..<(i + 1 + n)], as: UTF8.self))
                i += 1 + n
            }
            return parts.joined()
        }
    }
}

/// Where the SRV and TXT records of a `mongodb+srv://` name come from: this Mac's DNS (`MongoDNS`), also when an SSH
/// tunnel is on — ssh forwards connections, it answers no DNS questions, so only the member names found here go to the
/// SSH server, which resolves those. Tests put a resolver of their own in `override`.
struct MongoResolver: Sendable {
    var srv: @Sendable (String) throws -> [(host: String, port: Int)]
    var txt: @Sendable (String) throws -> [String]

    static let system = MongoResolver(srv: { try MongoDNS.srv($0) }, txt: { try MongoDNS.txt($0) })
    /// Tests only: used instead of `system` while set.
    static let override = LockedValue<MongoResolver?>(nil)
    static var current: MongoResolver { override.get() ?? system }
}

/// MongoDB over the OP_MSG wire protocol (MongoDB 3.6 and newer). Blocking: call it from a background queue.
final class MongoDriver: @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let config: ConnectionConfig
    /// Fixed at init: the main actor reads it directly (sidebar, new shell tabs), so it must never change.
    let defaultDatabase: String
    /// The SSH tunnel's SOCKS port (`ssh -D`): every server is reached through it, by name, from the SSH server.
    let proxyPort: Int?
    private let readTimeout: TimeInterval
    private var socket: Socket?
    /// What every socket of this driver has read: the size shown while a find's answer arrives (`RunningOverlay`).
    let received = ByteCounter()
    private var requestId: Int32 = 0
    private var onSecondary = false
    private var retryPrimaryAfter = ContinuousClock.now
    /// Keep the last authenticated membership across socket failures, even with just one seed.
    private var replica: (name: String, hosts: [String])?
    private(set) var hello = BSONDocument()
    /// `host:port` of the server the last connection attempt opened (for "Through SSH, … couldn't reach …").
    private(set) var lastTarget: String?
    /// `host:port` of the server the connection is on.
    private(set) var connectedTo: String?

    /// Set by the session when the driver goes through SSH: the forwarding errors ssh reports (`SSHTunnel`).
    struct ForwardErrors {
        var clear: () -> Void
        var last: () -> String?
    }
    var forwardErrors: ForwardErrors?
    let tap = QueryTap()
    /// Set on a driver that must only read (the source of a collection copy, `MongoCollectionCopy`): every command
    /// that is not on `ReadOnlyRun.mongoCommands` (or an aggregate with `$out` / `$merge`) is refused before it is
    /// sent. Set and read on the session queue only.
    var refusesWrites = false

    init(config: ConnectionConfig, proxyPort: Int? = nil, readTimeout: TimeInterval = 300) {
        self.config = config
        self.proxyPort = proxyPort
        self.readTimeout = readTimeout
        let uri = config.opt("mongo.uri")
        if !uri.isEmpty, let u = try? MongoURI.parse(uri), let db = u.database, !db.isEmpty {
            defaultDatabase = db
        } else if !config.database.isEmpty {
            defaultDatabase = config.database
        } else {
            defaultDatabase = "test"
        }
    }

    // MARK: connection

    /// What `connect` does: the servers to try (after SRV), the sign-in, and TLS.
    struct Plan {
        var hosts: [(host: String, port: Int)]
        var user: String?
        var password: String?
        var authSource: String
        var mechanism: String?
        var tls: Bool
        /// How the certificate is checked; nil: not at all (`tlsInsecure`, "Don't check the certificate").
        var trust: TLSTrust?
        var direct: Bool
        var loadBalanced = false
        var replicaSet: String?
        /// The `mongodb+srv://` name the hosts were looked up for.
        var srvName: String?
    }

    /// TXT options a `mongodb+srv://` name may set (the spec allows no others there).
    static let txtOptions: Set<String> = ["authsource", "replicaset", "loadbalanced"]

    /// The connection's plan. Pure apart from the resolver (SRV, TXT) and reading the CA file: tested by the self-test.
    ///
    /// Fields: one host, TLS from "Use TLS", the auth database field (admin when empty). Connection string: its hosts,
    /// or for `mongodb+srv://` the SRV records `_mongodb._tcp.<name>` (each under `<name>`'s parent domain) and the
    /// options of its one TXT record, which the string's own options override; TLS on unless the string says
    /// otherwise. authSource: the string's option, else the TXT one, else the string's database when there is a user,
    /// else the auth database field, else admin. The CA file and "Don't check the certificate" of the editor apply to
    /// both forms; the string's `tlsCAFile`, `tlsInsecure`, `tlsAllowInvalidCertificates` and
    /// `tlsAllowInvalidHostnames` win over them.
    static func plan(_ config: ConnectionConfig, resolver: MongoResolver = MongoResolver.current) throws -> Plan {
        let uriText = config.opt("mongo.uri")
        let editorInsecure = config.tlsSkipVerify || config.opt("mongo.tlsInsecure") == "true"
        guard !uriText.isEmpty else {
            let user = config.user.isEmpty ? nil : config.user
            return Plan(hosts: [(config.host.isEmpty ? "127.0.0.1" : config.host, config.port == 0 ? 27017 : config.port)],
                        user: user, password: config.password,
                        authSource: config.opt("mongo.authSource", "admin"), mechanism: nil,
                        tls: config.useTLS,
                        trust: config.useTLS ? try trust(caFile: config.opt("mongo.tlsCAFile"), insecure: editorInsecure, checkName: true) : nil,
                        direct: false)
        }
        var uri = try MongoURI.parse(uriText)
        var srvName: String?
        if uri.isSRV {
            let name = uri.hosts[0].host
            srvName = name
            if uri.flag("directConnection") == true { throw DBError(L("directConnection=true can't be used with a mongodb+srv:// address.")) }
            let record = "_mongodb._tcp." + name
            let targets: [(host: String, port: Int)]
            do { targets = try resolver.srv(record) } catch {
                throw DBError(srvMessage(name, String(format: L("the DNS lookup of the SRV record %@ failed (%@)."), record, error.localizedDescription)))
            }
            guard !targets.isEmpty else { throw DBError(srvMessage(name, String(format: L("DNS has no SRV record %@."), record))) }
            uri.hosts = targets.filter { MongoURI.srvTargetAllowed($0.host, for: name) }
                .map { (host: $0.host.hasSuffix(".") ? String($0.host.dropLast()) : $0.host, port: $0.port) }
            guard !uri.hosts.isEmpty else {
                throw DBError(srvMessage(name, String(format: L("the servers its SRV record lists (%@) are outside its domain."),
                                                      targets.map { "\($0.host):\($0.port)" }.joined(separator: ", "))))
            }
            let txt: [String]
            do { txt = try resolver.txt(name) } catch {
                throw DBError(srvMessage(name, String(format: L("the DNS lookup of its TXT record failed (%@)."), error.localizedDescription)))
            }
            guard txt.count <= 1 else { throw DBError(srvMessage(name, L("DNS has more than one TXT record for it."))) }
            if let t = txt.first, !t.isEmpty {
                var fromTXT = MongoURI()
                fromTXT.addOptions(t)
                if let bad = fromTXT.options.keys.sorted().first(where: { !txtOptions.contains($0) }) {
                    throw DBError(srvMessage(name, String(format: L("its TXT record sets %@, which only the connection string may set."), bad)))
                }
                uri.addOptions(t, overwrite: false)
            }
            if uri.options["tls"] == nil && uri.options["ssl"] == nil { uri.options["tls"] = "true" }
        }
        if let a = uri.flag("tls"), let b = uri.flag("ssl"), a != b { throw DBError(L("The connection string sets tls and ssl to different values.")) }
        // Credentials typed in the form win over an empty URI part.
        let user = uri.user ?? (config.user.isEmpty ? nil : config.user)
        let password = uri.password ?? (config.password.isEmpty ? nil : config.password)
        let tls = uri.flag("tls") ?? uri.flag("ssl") ?? config.useTLS
        let insecure = uri.flag("tlsInsecure") ?? uri.flag("tlsAllowInvalidCertificates") ?? editorInsecure
        let caFile = uri.options["tlscafile"].flatMap { $0.isEmpty ? nil : $0 } ?? config.opt("mongo.tlsCAFile")
        let source = uri.options["authsource"] ?? (uri.database?.isEmpty == false && user != nil ? uri.database! : config.opt("mongo.authSource", "admin"))
        let replicaSet = uri.options["replicaset"].flatMap { $0.isEmpty ? nil : $0 }
        let balanced = uri.flag("loadBalanced") == true
        if balanced && (uri.hosts.count != 1 || uri.options["replicaset"] != nil || uri.flag("directConnection") == true
                        || (Int(uri.options["srvmaxhosts"] ?? "") ?? 0) > 0) {
            throw DBError(L("loadBalanced=true requires one host and cannot be combined with replicaSet, directConnection=true or a positive srvMaxHosts."))
        }
        return Plan(hosts: uri.hosts, user: user, password: password, authSource: source,
                    mechanism: uri.options["authmechanism"], tls: tls,
                    trust: tls ? try trust(caFile: caFile, insecure: insecure, checkName: !(uri.flag("tlsAllowInvalidHostnames") ?? false)) : nil,
                    direct: uri.flag("directConnection") ?? (!balanced && !uri.isSRV && uri.hosts.count == 1 && replicaSet == nil),
                    loadBalanced: balanced, replicaSet: replicaSet, srvName: srvName)
    }

    private static func trust(caFile: String, insecure: Bool, checkName: Bool) throws -> TLSTrust? {
        if insecure { return nil }
        let path = caFile.trimmingCharacters(in: .whitespaces)
        return TLSTrust(anchors: path.isEmpty ? nil : try TLSTrust.loadCertificates(path: path), checkName: checkName)
    }

    /// A failed `mongodb+srv://` lookup, said as such, with what to try.
    static func srvMessage(_ name: String, _ why: String) -> String {
        String(format: L("Can't find the MongoDB servers of %@: %@"), name, why) + " "
            + L("Check the name (copy it from the provider), or use a mongodb:// connection string that lists the servers. The lookup is done by this Mac, also with an SSH tunnel.")
    }

    func connect() throws {
        close()
        var p = try Self.plan(config)
        let seeds = p.hosts
        let previousPrimary = replica != nil && !onSecondary ? hello["me"]?.stringValue ?? lastTarget : nil
        if let replica, !p.direct, !p.loadBalanced, p.replicaSet == nil || p.replicaSet == replica.name {
            p.replicaSet = replica.name
            var seen = Set(p.hosts.map { "\($0.host):\($0.port)" })
            for address in replica.hosts where seen.insert(address).inserted {
                if let host = Self.hostPort(address) { p.hosts.append(host) }
            }
            // Give the other members a chance before waiting on a failed primary.
            if let i = p.hosts.firstIndex(where: { "\($0.host):\($0.port)" == lastTarget }) {
                let last = p.hosts.remove(at: i)
                p.hosts.append(last)
            }
        } else {
            replica = nil
        }
        var lastError: Error = DBError("No host to connect to")
        for h in p.hosts {
            do {
                try open(h.host, h.port, p)
                if !p.direct, !p.loadBalanced, let name = hello["setName"]?.stringValue {
                    var memberPlan = p
                    memberPlan.replicaSet = name
                    try followPrimary(memberPlan, seeds: seeds, previousPrimary: previousPrimary)
                }
                onSecondary = !p.loadBalanced && !Self.writable(hello) && hello["msg"] != .string("isdbgrid")
                try authenticate(p)
                if !p.direct, !p.loadBalanced { rememberMembers() }
                if onSecondary { retryPrimaryAfter = .now + .seconds(5) }
                socket?.setReadTimeout(readTimeout)
                return
            } catch {
                lastError = error
                close()
            }
        }
        throw lastError
    }

    private static func writable(_ role: BSONDocument) -> Bool {
        role["isWritablePrimary"] == .bool(true) || role["ismaster"] == .bool(true)
    }

    private func rememberMembers() {
        guard let name = hello["setName"]?.stringValue else { return }
        replica = (name, hello["hosts"]?.arrayValue?.compactMap(\.stringValue) ?? [])
    }

    /// Poll the member that answered during an election. Keep it for secondary reads if the
    /// primary remains unavailable. Every new socket still goes through open (SSH, TLS, set name).
    private func followPrimary(_ p: Plan, seeds: [(host: String, port: Int)], previousPrimary: String?) throws {
        let deadline = ContinuousClock.now + .seconds(12)
        var tried = Set<String>()
        var advertised: String?
        while !Self.writable(hello) {
            let primary = hello["primary"]?.stringValue
            // A seed tried during the election may have become the new primary.
            if primary != advertised {
                tried.removeAll()
                advertised = primary
            }
            // Docker and tunnels can expose a member under a different address. Try the
            // configured routes too, keeping the working secondary until a primary answers.
            var targets = seeds
            if let address = primary.flatMap(Self.hostPort) { targets.insert(address, at: 0) }
            for (host, port) in targets {
                let address = "\(host):\(port)"
                guard address != connectedTo, tried.insert(address).inserted else { continue }
                let saved = socket, savedHello = hello, savedTarget = connectedTo
                socket = nil
                if (try? open(host, port, p)) != nil, Self.writable(hello) {
                    saved?.close()
                    return
                }
                close()
                socket = saved
                hello = savedHello
                connectedTo = savedTarget
                lastTarget = savedTarget
            }
            // A stable but unreachable advertised address isn't an election. Only wait if
            // we lost a primary and the member still reports the old one or none at all.
            guard let previousPrimary, primary == nil || primary == previousPrimary,
                  ContinuousClock.now < deadline else { return }
            Thread.sleep(forTimeInterval: 0.25)
            hello = try currentRole()
        }
    }

    private func currentRole() throws -> BSONDocument {
        let command = hello["isWritablePrimary"] == nil ? "isMaster" : "hello"
        return try runRaw(BSONDocument([(command, .int32(1))]), db: "admin")
    }

    /// "host:port" or "[v6]:port" as a replica set names its members.
    static func hostPort(_ text: String) -> (String, Int)? {
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            let host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            return (host, rest.hasPrefix(":") ? Int(rest.dropFirst()) ?? 27017 : 27017)
        }
        let parts = text.split(separator: ":")
        guard let h = parts.first, !h.isEmpty, parts.count <= 2 else { return nil }
        return (String(h), parts.count == 2 ? Int(parts[1]) ?? 27017 : 27017)
    }

    private func open(_ host: String, _ port: Int, _ p: Plan) throws {
        lastTarget = "\(host):\(port)"
        let s = Socket(host: host, port: port, timeout: 15, proxyPort: proxyPort)
        s.counter = received
        // Each server's own forwarding error: one left by a server tried before must not stop this one.
        forwardErrors?.clear()
        s.proxyFailure = forwardErrors?.last
        try s.connect()
        if p.tls {
            // The server's own name, also through the tunnel: SNI and the certificate check need it.
            do { try s.startTLS(serverName: host, trust: p.trust) } catch let e as TLSHandshakeError {
                throw DBError(Self.tlsMessage(e, caFileSet: p.trust?.anchors != nil))
            }
        }
        socket = s
        connectedTo = "\(host):\(port)"
        do { try handshake(p) } catch { throw Self.helloFailed(error, host: "\(host):\(port)", tls: p.tls) }
        // Check every connection, including a primary reached by following a member's hello.
        if let expected = p.replicaSet {
            guard let actual = hello["setName"]?.stringValue else {
                throw DBError(String(format: L("%@ did not report the requested replica set %@ (replicaSet)."), "\(host):\(port)", expected))
            }
            if actual != expected {
                throw DBError(String(format: L("%@ belongs to the replica set %@, not to %@ (replicaSet)."), "\(host):\(port)", actual, expected))
            }
        }
    }

    /// A TLS failure with what to try for it.
    static func tlsMessage(_ e: TLSHandshakeError, caFileSet: Bool) -> String {
        let hint: String
        switch e.reason {
        case .certificate(.issuer):
            hint = caFileSet ? L("The CA certificate file chosen for the connection didn't sign it: check that it is the file of this server.")
                             : L("Choose the server's CA certificate file in the connection (CA certificate, or tlsCAFile= in the connection string); managed database services offer it for download.")
        case .certificate(.name):
            hint = L("Connect with a name the certificate is for, as the provider gives it; through SSH too, Niu uses that name, never 127.0.0.1.")
        case .certificate(.expired), .certificate(.notYetValid):
            hint = L("Check the date of this Mac and the dates of the server's certificate.")
        case .certificate(.other):
            hint = L("Choose the server's CA certificate file in the connection, or check the certificate's details.")
        case .proto:
            hint = L("Check that this port expects TLS; if the server doesn't use TLS, turn off Use TLS (tls=false in a connection string).")
        case .closed:
            hint = L("If the server doesn't use TLS on this port, turn off Use TLS (tls=false in a connection string).")
        case .timedOut:
            hint = ""
        }
        return e.description + (hint.isEmpty ? "" : " " + hint)
    }

    /// The first exchange failed. A server that hangs up at once on a plain connection usually wants TLS.
    static func helloFailed(_ error: Error, host: String, tls: Bool) -> Error {
        let text = (error as? DBError)?.message ?? ""
        guard !tls, text.contains("closed the connection") || text.hasPrefix("Connection lost") else { return error }
        return DBError(String(format: L("%@ closed the connection before answering (%@)."), host, error.localizedDescription) + " "
                       + L("If the server requires TLS, turn on Use TLS (tls=true in a connection string)."))
    }

    private func handshake(_ p: Plan) throws {
        var cmd = BSONDocument([
            ("hello", .int32(1)),
            ("client", .document(BSONDocument([
                ("application", .document(BSONDocument([("name", .string("Niu"))]))),
                ("driver", .document(BSONDocument([("name", .string("niu-swift")), ("version", .string("1.0"))]))),
                ("os", .document(BSONDocument([("type", .string("Darwin"))]))),
            ]))),
        ])
        if let u = p.user { cmd["saslSupportedMechs"] = .string("\(p.authSource).\(u)") }
        if p.loadBalanced {
            cmd["loadBalanced"] = .bool(true)
            hello = try runRaw(cmd, db: "admin")
            guard case .objectId? = hello["serviceId"] else {
                throw DBError(L("The server does not support loadBalanced=true."))
            }
            return
        }
        do {
            hello = try runRaw(cmd, db: "admin")
        } catch {
            // Only a server that answered (an old one without `hello`) gets isMaster; a dropped connection is said as
            // it is, not as the "Not connected" of a retry on a closed socket.
            guard socket != nil else { throw error }
            cmd.elements[0] = (key: "isMaster", value: .int32(1))
            hello = try runRaw(cmd, db: "admin")
        }
    }

    private func authenticate(_ p: Plan) throws {
        guard let user = p.user, !user.isEmpty else { return }
        let password = p.password ?? ""
        guard !user.utf8.contains(0), !password.utf8.contains(0) else {
            throw DBError("The user and password cannot contain NUL characters")
        }
        var mechs: [String] = []
        if let m = p.mechanism?.uppercased(), !m.isEmpty {
            guard m == "SCRAM-SHA-256" || m == "SCRAM-SHA-1" else { throw DBError("The \(m) sign-in method isn't supported (use SCRAM-SHA-256 or SCRAM-SHA-1)") }
            mechs = [m]
        } else if case .array(let list)? = hello["saslSupportedMechs"] {
            let names = list.compactMap { $0.stringValue }
            if names.contains("SCRAM-SHA-256") { mechs.append("SCRAM-SHA-256") }
            if names.contains("SCRAM-SHA-1") { mechs.append("SCRAM-SHA-1") }
        }
        if mechs.isEmpty { mechs = ["SCRAM-SHA-256", "SCRAM-SHA-1"] }
        var lastError: Error = DBError("Authentication failed")
        for m in mechs {
            do { try scram(m, user: user, password: password, db: p.authSource); return } catch {
                if socket == nil { throw error }
                lastError = error
            }
        }
        // The server answered and refused: a sign-in failure, said as one. A dropped connection stays what it is.
        throw DBError(Self.authMessage(user: user, authSource: p.authSource, server: lastError.localizedDescription))
    }

    static func authMessage(user: String, authSource: String, server: String) -> String {
        String(format: L("Sign-in as %@ with the auth database %@ failed: %@"), user, authSource, server) + " "
            + L("Check the user and the password, and the auth database: a user created in admin needs admin (authSource=admin).")
    }

    /// SCRAM-SHA-256 uses SASLprep for the password only. SHA-1 hashes the original bytes instead.
    static func preparedPassword(_ password: String) throws -> String {
        if password.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) { return password }
        var mapped = ""
        for u in password.unicodeScalars {
            switch u.value {
            // RFC 3454 B.1 and C.1.2, followed by compatibility normalization (RFC 4013).
            case 0xAD, 0x34F, 0x1806, 0x180B...0x180D, 0x200B...0x200D, 0x2060, 0xFE00...0xFE0F, 0xFEFF: continue
            case 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: mapped.append(" ")
            default: mapped.unicodeScalars.append(u)
            }
        }
        let text = mapped.precomposedStringWithCompatibilityMapping
        let invalid = DBError("The password contains characters not allowed by SCRAM-SHA-256")
        for u in text.unicodeScalars {
            if u.properties.isNoncharacterCodePoint || u.properties.generalCategory == .privateUse { throw invalid }
            switch u.value {
            case 0...0x1F, 0x7F...0x9F, 0x340, 0x341, 0x6DD, 0x70F, 0x180E, 0x200E...0x200F,
                 0x2028...0x202E, 0x2061...0x2063, 0x206A...0x206F, 0x2FF0...0x2FFB, 0xFFF9...0xFFFD,
                 0x1D173...0x1D17A, 0xE0001, 0xE0020...0xE007F: throw invalid
            default: break
            }
        }
        // A string with any RandALCat character must start and end with one and contain no LCat.
        let rtl = #"[\p{bc=R}\p{bc=AL}]"#
        if text.range(of: rtl, options: .regularExpression) != nil {
            guard text.range(of: #"^\#(rtl)"#, options: .regularExpression) != nil,
                  text.range(of: #"\#(rtl)$"#, options: .regularExpression) != nil,
                  text.range(of: #"\p{bc=L}"#, options: .regularExpression) == nil else { throw invalid }
        }
        return text
    }

    private func scram(_ mech: String, user: String, password: String, db: String) throws {
        let sha1 = mech == "SCRAM-SHA-1"
        let secret = sha1 ? Hashes.md5Hex(Array("\(user):mongo:\(password)".utf8)) : try Self.preparedPassword(password)
        let client = ScramClient(hash: sha1 ? .sha1 : .sha256, user: user, password: secret)
        var reply = try runRaw(BSONDocument([
            ("saslStart", .int32(1)), ("mechanism", .string(mech)),
            ("payload", .binary(0, Data(client.clientFirst().utf8))), ("autoAuthorize", .int32(1)),
            ("options", .document(BSONDocument([("skipEmptyExchange", .bool(true))]))),
        ]), db: db)
        guard let convId = reply["conversationId"], case .binary(_, let first)? = reply["payload"] else {
            throw DBError("The server sent an invalid sign-in reply")
        }
        let final = try client.clientFinal(serverFirst: String(decoding: first, as: UTF8.self))
        reply = try runRaw(BSONDocument([
            ("saslContinue", .int32(1)), ("conversationId", convId), ("payload", .binary(0, Data(final.utf8))),
        ]), db: db)
        guard case .binary(_, let serverFinal)? = reply["payload"],
              client.verify(serverFinal: String(decoding: serverFinal, as: UTF8.self)) else {
            throw DBError("The server's sign-in signature didn't match")
        }
        var rounds = 0
        while reply["done"] != .bool(true) && rounds < 3 {
            reply = try runRaw(BSONDocument([
                ("saslContinue", .int32(1)), ("conversationId", convId), ("payload", .binary(0, Data())),
            ]), db: db)
            rounds += 1
        }
        guard reply["done"] == .bool(true) else { throw DBError("The server did not finish signing in") }
    }

    func close() {
        socket?.close()
        socket = nil
        connectedTo = nil
    }

    var isConnected: Bool { socket?.isOpen == true }

    // MARK: wire protocol

    private enum FailurePolicy { case report, retryRead, warnWrite }
    private struct ReselectForRead: Error {}

    private func send(_ doc: BSONDocument, policy: FailurePolicy) throws -> BSONDocument {
        guard let s = socket else { throw DBError("Not connected") }
        requestId &+= 1
        let body = doc.encode()
        var w = ByteWriter()
        w.i32le(Int32(16 + 4 + 1 + body.count))
        w.i32le(requestId)
        w.i32le(0)
        w.i32le(2013) // OP_MSG
        w.u32le(0)    // flags
        w.u8(0)       // body section
        w.append(body)
        guard s.canSend else {
            close()
            if policy == .retryRead { throw ReselectForRead() }
            throw DBError(L("The connection was lost before the command was sent."))
        }
        do {
            try s.write(w.bytes)
            while true {
                var h = ByteReader(try s.readExactly(16))
                let len = Int(try h.i32le())
                _ = try h.i32le()
                let responseTo = try h.i32le()
                let op = try h.i32le()
                guard len >= 16, len < 64 << 20 else { throw DBError("Invalid reply length from the server") }
                let payload = try s.readExactly(len - 16)
                guard responseTo == requestId else { continue }
                return try parseReply(op: op, payload)
            }
        } catch {
            // Use the cause reported by I/O. A peer can disconnect just after the deadline.
            close()
            if policy == .retryRead, (error as? DBError)?.connectionLost == true { throw ReselectForRead() }
            if policy == .warnWrite {
                throw DBError(L("MongoDB may have applied the write. Check the data before trying again.")
                              + " " + error.localizedDescription)
            }
            throw error
        }
    }

    private func parseReply(op: Int32, _ payload: [UInt8]) throws -> BSONDocument {
        var r = ByteReader(payload)
        if op == 1 { // OP_REPLY (very old servers answering an error)
            try r.skip(20)
            return try BSONDocument.decode(r.rest())
        }
        guard op == 2013 else { throw DBError("Unexpected reply type \(op) from the server") }
        let flags = try r.u32le()
        let end = payload.count - ((flags & 1) != 0 ? 4 : 0)
        var body: BSONDocument?
        while r.pos < end {
            let kind = try r.u8()
            if kind == 0 {
                let start = r.pos
                var peek = r
                let len = Int(try peek.i32le())
                guard len >= 5, start + len <= end else { throw DBError("Invalid reply section") }
                body = try BSONDocument.decode(try r.take(len))
            } else {
                let size = Int(try r.i32le())
                guard size >= 4 else { throw DBError("Invalid reply section") }
                try r.skip(size - 4)
            }
        }
        guard let b = body else { throw DBError("The server's reply had no body") }
        return b
    }

    private func runRaw(_ cmd: BSONDocument, db: String, allowWriteErrors: Bool = false,
                        policy: FailurePolicy = .report) throws -> BSONDocument {
        var c = cmd
        c["$db"] = .string(db)
        let reply = try send(c, policy: policy)
        // A step-down can leave TCP open. Even a partially successful batch can report it.
        if Self.lostPrimary(reply) {
            close()
            if policy == .retryRead && reply["ok"]?.intValue != 1 { throw ReselectForRead() }
        }
        try Self.check(reply, allowWriteErrors: allowWriteErrors)
        return reply
    }

    static func lostPrimary(_ reply: BSONDocument) -> Bool {
        func changed(_ error: BSONDocument?) -> Bool {
            guard let code = error?["code"]?.intValue else { return false }
            return [10107, 11602, 13435, 13436, 189, 91, 11600].contains(code)
        }
        return (reply["ok"]?.intValue != 1 && changed(reply)) || changed(reply["writeConcernError"]?.documentValue)
            || reply["writeErrors"]?.arrayValue?.contains(where: { changed($0.documentValue) }) == true
    }

    /// `allowWriteErrors`: per-document write errors are left in the reply for the caller (an unordered insert reports
    /// each failed document there while the others were written).
    static func check(_ reply: BSONDocument, allowWriteErrors: Bool = false) throws {
        if (reply["ok"]?.intValue ?? 0) != 1 {
            let msg = reply["errmsg"]?.stringValue ?? "The command failed"
            let code = reply["codeName"]?.stringValue.map { " (\($0))" } ?? ""
            throw DBError(msg + code)
        }
        if !allowWriteErrors, case .array(let errs)? = reply["writeErrors"], let first = errs.first?.documentValue {
            let more = errs.count > 1 ? " (and \(errs.count - 1) more)" : ""
            throw DBError((first["errmsg"]?.stringValue ?? "Write error") + more)
        }
        if case .document(let wce)? = reply["writeConcernError"] {
            throw DBError(wce["errmsg"]?.stringValue ?? "Write concern error")
        }
    }

    // MARK: commands

    /// Inspect all stages, including those omitted from the query log.
    private static func pipelineWrites(_ cmd: BSONDocument) -> Bool {
        guard let pipeline = cmd["pipeline"]?.arrayValue else { return true }
        return pipeline.contains { stage in
            guard let d = stage.documentValue else { return true }
            return d["$out"] != nil || d["$merge"] != nil
        }
    }

    /// Only a new, independent read can move to another server after submission. A getMore
    /// belongs to the original cursor, and an aggregate may itself be a write.
    static func retryableRead(_ cmd: BSONDocument) -> Bool {
        guard cmd["txnNumber"] == nil, cmd["autocommit"] == nil else { return false }
        switch cmd.elements.first?.key {
        case "find", "count", "distinct", "listCollections", "listIndexes", "listDatabases", "collStats", "dbStats":
            return true
        case "aggregate": return !pipelineWrites(cmd)
        default: return false
        }
    }

    /// An open TCP connection can still be on the former primary. Check before submitting
    /// a write, since a lost reply would make it unsafe to send the same write again.
    private func checkPrimary(forRead: Bool) throws {
        guard let replica else { return }
        socket?.setReadTimeout(10)
        let role = try? currentRole()
        socket?.setReadTimeout(readTimeout)
        // Keep serving reads on a known secondary. Recheck a failed route on the next
        // write after a short cooldown, or immediately if the advertised primary changes.
        let sameSecondary = onSecondary && role?["secondary"] == .bool(true) && role?["primary"] == hello["primary"]
        if let role, role["setName"] == .string(replica.name),
           Self.writable(role) || (sameSecondary && (forRead || .now < retryPrimaryAfter)) {
            onSecondary = !Self.writable(role)
            hello = role
            rememberMembers()
        } else {
            try connect()
        }
        if !forRead && onSecondary {
            throw DBError(L("MongoDB has no reachable primary. The write was not sent. Check the addresses in the connection string."))
        }
    }

    /// Every command after the sign-in comes through here, and is logged (the handshake and the SCRAM exchange are not).
    func runCommand(_ cmd: BSONDocument, db: String, allowWriteErrors: Bool = false) throws -> BSONDocument {
        let name = cmd.elements.first?.key ?? ""
        if ReadOnlyRun.active || refusesWrites {
            let writes = name == "aggregate" && Self.pipelineWrites(cmd)
            try ReadOnlyRun.check(mongo: name, pipelineWrites: writes)
            if refusesWrites, let word = ReadOnlyRun.refusal(mongo: name, pipelineWrites: writes) {
                throw DBError(String(format: L("Refused: %@ would write, and this connection is only read here."), word))
            }
        }
        return try tap.record(Self.logText(cmd), database: db, summary: Self.summary) {
            if socket == nil { try connect() }
            let canRetry = replica != nil && Self.retryableRead(cmd)
            let writes = !ReadOnlyRun.mongoCommands.contains(name) || (name == "aggregate" && Self.pipelineWrites(cmd))
            if replica != nil, cmd["autocommit"] == nil, writes || (onSecondary && canRetry) {
                try checkPrimary(forRead: canRetry)
            }
            func execute(_ policy: FailurePolicy) throws -> BSONDocument {
                var c = cmd
                if onSecondary && c["$readPreference"] == nil {
                    c["$readPreference"] = .document(BSONDocument([("mode", .string("primaryPreferred"))]))
                }
                return try runRaw(c, db: db, allowWriteErrors: allowWriteErrors, policy: policy)
            }
            if writes { return try execute(.warnWrite) }
            do { return try execute(canRetry ? .retryRead : .report) }
            catch is ReselectForRead {
                try connect()
                return try execute(.report)
            }
        }
    }

    /// The command as shell text, with `pwd` masked and long arrays cut to their first 20 elements.
    static func logText(_ cmd: BSONDocument) -> String {
        func trim(_ v: BSON, depth: Int) -> BSON {
            switch v {
            case .document(let d): return .document(trimDoc(d, depth: depth + 1))
            case .array(let a):
                var out = a.prefix(20).map { trim($0, depth: depth + 1) }
                if a.count > 20 { out.append(.string("… \(a.count - 20) more")) }
                return .array(out)
            default: return v
            }
        }
        func trimDoc(_ d: BSONDocument, depth: Int) -> BSONDocument {
            guard depth < 12 else { return BSONDocument([("…", .string("…"))]) }
            var out = BSONDocument()
            for (k, v) in d.elements { out.elements.append((key: k, value: k == "pwd" ? .string(SecretMask.placeholder) : trim(v, depth: depth))) }
            return out
        }
        return MongoJSON.format(trimDoc(cmd, depth: 0), pretty: false)
    }

    private static func summary(_ r: BSONDocument) -> QueryTap.Outcome {
        if case .document(let c)? = r["cursor"] {
            return QueryTap.Outcome(rows: (c["firstBatch"]?.arrayValue ?? c["nextBatch"]?.arrayValue)?.count)
        }
        // Write errors the caller asked to receive (an unordered insert): logged as an error next to what was written.
        var failed: String?
        if case .array(let errs)? = r["writeErrors"], !errs.isEmpty {
            let first = errs.first?.documentValue?["errmsg"]?.stringValue ?? "Write error"
            failed = errs.count == 1 ? first : "\(errs.count) documents failed; first: \(first)"
        }
        if let n = r["nModified"]?.intValue ?? r["n"]?.intValue { return QueryTap.Outcome(affected: n, error: failed) }
        return QueryTap.Outcome(error: failed)
    }

    /// Reads a cursor reply and follows it with getMore until `limit` documents (0 = all).
    private func drain(_ reply: BSONDocument, db: String, coll: String, limit: Int) throws -> [BSONDocument] {
        guard case .document(let cursor)? = reply["cursor"] else { return [] }
        var docs = (cursor["firstBatch"]?.arrayValue ?? []).compactMap { $0.documentValue }
        var id = cursor["id"] ?? .int64(0)
        let collName: String = {
            if let ns = cursor["ns"]?.stringValue, let dot = ns.firstIndex(of: ".") { return String(ns[ns.index(after: dot)...]) }
            return coll
        }()
        while (id.intValue ?? 0) != 0 && (limit == 0 || docs.count < limit) {
            var more = BSONDocument([("getMore", id), ("collection", .string(collName))])
            if limit > 0 { more["batchSize"] = .int32(Int32(min(limit - docs.count, 100_000))) }
            let r = try runCommand(more, db: db)
            guard case .document(let c)? = r["cursor"] else { break }
            docs += (c["nextBatch"]?.arrayValue ?? []).compactMap { $0.documentValue }
            id = c["id"] ?? .int64(0)
        }
        if (id.intValue ?? 0) != 0 {
            _ = try? runCommand(BSONDocument([("killCursors", .string(collName)), ("cursors", .array([id]))]), db: db)
        }
        if limit > 0 && docs.count > limit { docs.removeLast(docs.count - limit) }
        return docs
    }

    private static func batch(_ limit: Int) -> BSON { .int32(Int32(limit > 0 ? min(limit, 101) : 101)) }

    /// For checks only (never set by the app): called on the session queue before listDatabases and listCollections
    /// with the command's name and database, it may wait (a slow server) or throw (a failed listing).
    static let testHook = LockedValue<(@Sendable (String, String) throws -> Void)?>(nil)

    func listDatabases() throws -> [(name: String, sizeOnDisk: Int64)] {
        try Self.testHook.get()?("listDatabases", "admin")
        func read(_ r: BSONDocument) -> [(name: String, sizeOnDisk: Int64)] {
            (r["databases"]?.arrayValue ?? []).compactMap { $0.documentValue }.compactMap { d in
                guard let n = d["name"]?.stringValue else { return nil }
                return (n, Int64(d["sizeOnDisk"]?.intValue ?? 0))
            }.sorted { $0.name < $1.name }
        }
        if let r = try? runCommand(BSONDocument([("listDatabases", .int32(1)), ("nameOnly", .bool(false))]), db: "admin") {
            return read(r)
        }
        if let r = try? runCommand(BSONDocument([("listDatabases", .int32(1)), ("nameOnly", .bool(true)),
                                                 ("authorizedDatabases", .bool(true))]), db: "admin"), !read(r).isEmpty {
            return read(r)
        }
        return [(defaultDatabase, 0)]
    }

    func listCollections(db: String) throws -> [(name: String, type: String)] {
        try Self.testHook.get()?("listCollections", db)
        let r = try runCommand(BSONDocument([("listCollections", .int32(1)), ("nameOnly", .bool(true)),
                                             ("authorizedCollections", .bool(true))]), db: db)
        let docs = try drain(r, db: db, coll: "$cmd.listCollections", limit: 0)
        let list = docs.compactMap { d -> (name: String, type: String)? in
            guard let n = d["name"]?.stringValue else { return nil }
            return (n, d["type"]?.stringValue ?? "collection")
        }
        return list.sorted { a, b in
            let sa = a.name.hasPrefix("system."), sb = b.name.hasPrefix("system.")
            if sa != sb { return !sa }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Every collection and view with its type, options and info, as listCollections gives them (backups).
    func collectionInfos(db: String) throws -> [BSONDocument] {
        let r = try runCommand(BSONDocument([("listCollections", .int32(1))]), db: db)
        return try drain(r, db: db, coll: "$cmd.listCollections", limit: 0)
    }

    /// One collection's or view's entry of listCollections (type, options, `info.uuid`), nil when there is none.
    func collectionInfo(db: String, name: String) throws -> BSONDocument? {
        let r = try runCommand(BSONDocument([("listCollections", .int32(1)),
                                             ("filter", .document(BSONDocument([("name", .string(name))])))]), db: db)
        return try drain(r, db: db, coll: "$cmd.listCollections", limit: 0).first
    }

    func find(db: String, coll: String, filter: BSONDocument, projection: BSONDocument?, sort: BSONDocument?,
              skip: Int, limit: Int) throws -> [BSONDocument] {
        let cmd = Self.findCommand(coll: coll, filter: filter, projection: projection, sort: sort, skip: skip, limit: limit)
        return try drain(try runCommand(cmd, db: db), db: db, coll: coll, limit: limit)
    }

    /// The `find` command of a page: `skip` documents passed over, at most `limit` returned (the self-test reads it).
    static func findCommand(coll: String, filter: BSONDocument, projection: BSONDocument?, sort: BSONDocument?,
                            skip: Int, limit: Int) -> BSONDocument {
        var cmd = BSONDocument([("find", .string(coll)), ("filter", .document(filter))])
        if let p = projection, !p.isEmpty { cmd["projection"] = .document(p) }
        if let s = sort, !s.isEmpty { cmd["sort"] = .document(s) }
        if skip > 0 { cmd["skip"] = .int64(Int64(skip)) }
        if limit > 0 { cmd["limit"] = .int64(Int64(limit)) }
        cmd["batchSize"] = batch(limit)
        return cmd
    }

    /// `maxTimeMS`: the server gives up (an error) after that long; nil for no limit.
    func count(db: String, coll: String, filter: BSONDocument, maxTimeMS: Int? = nil) throws -> Int {
        let pipeline: [BSON] = [
            .document(BSONDocument([("$match", .document(filter))])),
            .document(BSONDocument([("$group", .document(BSONDocument([("_id", .int32(1)), ("n", .document(BSONDocument([("$sum", .int32(1))])))])))])),
        ]
        var cmd = BSONDocument([("aggregate", .string(coll)), ("pipeline", .array(pipeline)),
                                ("cursor", .document(BSONDocument([("batchSize", Self.batch(1))])))])
        if let maxTimeMS { cmd.elements.append((key: "maxTimeMS", value: .int32(Int32(maxTimeMS)))) }
        let docs = try drain(try runCommand(cmd, db: db), db: db, coll: coll, limit: 1)
        return docs.first?["n"]?.intValue ?? 0
    }

    func estimatedCount(db: String, coll: String) throws -> Int {
        try runCommand(BSONDocument([("count", .string(coll))]), db: db)["n"]?.intValue ?? 0
    }

    func aggregate(db: String, coll: String, pipeline: [BSON], limit: Int) throws -> [BSONDocument] {
        let cmd = BSONDocument([("aggregate", .string(coll)), ("pipeline", .array(pipeline)),
                                ("cursor", .document(BSONDocument([("batchSize", Self.batch(limit))])))])
        return try drain(try runCommand(cmd, db: db), db: db, coll: coll, limit: limit)
    }

    func distinct(db: String, coll: String, key: String, filter: BSONDocument) throws -> [BSON] {
        let r = try runCommand(BSONDocument([("distinct", .string(coll)), ("key", .string(key)), ("query", .document(filter))]), db: db)
        return r["values"]?.arrayValue ?? []
    }

    /// The document with an `_id` first, created when missing.
    static func withId(_ doc: BSONDocument) -> BSONDocument {
        if doc["_id"] != nil { return doc }
        var d = doc
        d.elements.insert((key: "_id", value: .objectId(ObjectId())), at: 0)
        return d
    }

    func insert(db: String, coll: String, docs: [BSONDocument]) throws -> Int {
        guard !docs.isEmpty else { return 0 }
        let r = try runCommand(BSONDocument([("insert", .string(coll)), ("documents", .array(docs.map { .document(Self.withId($0)) })),
                                             ("ordered", .bool(true))]), db: db)
        return r["n"]?.intValue ?? 0
    }

    /// What an unordered insert did: how many documents were written, and why each of the others was not
    /// (`index` into the documents given).
    struct InsertOutcome: Sendable {
        var inserted = 0
        var failures: [(index: Int, message: String)] = []
    }

    /// Inserts with `ordered: false`: every document is tried, and each one the server refuses (a duplicate `_id`, a
    /// validation rule) comes back with its index instead of stopping the rest. Documents without `_id` get one here.
    func insertMany(db: String, coll: String, docs: [BSONDocument]) throws -> InsertOutcome {
        guard !docs.isEmpty else { return InsertOutcome() }
        let r = try runCommand(BSONDocument([("insert", .string(coll)), ("documents", .array(docs.map { .document(Self.withId($0)) })),
                                             ("ordered", .bool(false))]), db: db, allowWriteErrors: true)
        var out = InsertOutcome(inserted: r["n"]?.intValue ?? 0)
        for e in r["writeErrors"]?.arrayValue ?? [] {
            guard let d = e.documentValue else { continue }
            out.failures.append((d["index"]?.intValue ?? -1, d["errmsg"]?.stringValue ?? "Write error"))
        }
        return out
    }

    // MARK: cursors (export, Copy All)

    /// A find still open on the server, read a batch at a time.
    struct Cursor: Sendable {
        let db: String
        let collection: String
        let id: BSON
    }

    /// The first batch of a find with no limit, and the cursor for the rest (nil when that was all).
    func openFind(db: String, coll: String, filter: BSONDocument, projection: BSONDocument?, sort: BSONDocument?,
                  hint: BSONDocument? = nil, batchSize: Int) throws -> (docs: [BSONDocument], cursor: Cursor?) {
        var cmd = BSONDocument([("find", .string(coll)), ("filter", .document(filter))])
        if let p = projection, !p.isEmpty { cmd["projection"] = .document(p) }
        if let s = sort, !s.isEmpty { cmd["sort"] = .document(s) }
        if let h = hint, !h.isEmpty { cmd["hint"] = .document(h) }
        cmd["batchSize"] = .int32(Int32(batchSize))
        return try Self.batch(try runCommand(cmd, db: db), db: db, coll: coll)
    }

    func getMore(_ c: Cursor, batchSize: Int) throws -> (docs: [BSONDocument], cursor: Cursor?) {
        let r = try runCommand(BSONDocument([("getMore", c.id), ("collection", .string(c.collection)),
                                             ("batchSize", .int32(Int32(batchSize)))]), db: c.db)
        return try Self.batch(r, db: c.db, coll: c.collection)
    }

    /// Closes a cursor left open (a cancelled export); errors are ignored, the server closes idle cursors anyway.
    func killCursor(_ c: Cursor) {
        _ = try? runCommand(BSONDocument([("killCursors", .string(c.collection)), ("cursors", .array([c.id]))]), db: c.db)
    }

    private static func batch(_ r: BSONDocument, db: String, coll: String) throws -> (docs: [BSONDocument], cursor: Cursor?) {
        guard case .document(let cursor)? = r["cursor"] else { throw DBError("The server sent no cursor") }
        let docs = (cursor["firstBatch"]?.arrayValue ?? cursor["nextBatch"]?.arrayValue ?? []).compactMap { $0.documentValue }
        let id = cursor["id"] ?? .int64(0)
        guard (id.intValue ?? 0) != 0 else { return (docs, nil) }
        var name = coll
        if let ns = cursor["ns"]?.stringValue, let dot = ns.firstIndex(of: ".") { name = String(ns[ns.index(after: dot)...]) }
        return (docs, Cursor(db: db, collection: name, id: id))
    }

    func replaceOne(db: String, coll: String, id: BSON, with doc: BSONDocument) throws -> Int {
        var replacement = doc
        replacement["_id"] = nil
        let r = try update(db: db, coll: coll, filter: BSONDocument([("_id", id)]), update: .document(replacement), multi: false, upsert: false)
        return r.matched
    }

    func update(db: String, coll: String, filter: BSONDocument, update: BSON, multi: Bool, upsert: Bool) throws -> (matched: Int, modified: Int) {
        let stmt = BSONDocument([("q", .document(filter)), ("u", update), ("multi", .bool(multi)), ("upsert", .bool(upsert))])
        let r = try runCommand(BSONDocument([("update", .string(coll)), ("updates", .array([.document(stmt)]))]), db: db)
        return (r["n"]?.intValue ?? 0, r["nModified"]?.intValue ?? 0)
    }

    func delete(db: String, coll: String, filter: BSONDocument, multi: Bool) throws -> Int {
        let stmt = BSONDocument([("q", .document(filter)), ("limit", .int32(multi ? 0 : 1))])
        let r = try runCommand(BSONDocument([("delete", .string(coll)), ("deletes", .array([.document(stmt)]))]), db: db)
        return r["n"]?.intValue ?? 0
    }

    func indexes(db: String, coll: String) throws -> [BSONDocument] {
        let r = try runCommand(BSONDocument([("listIndexes", .string(coll))]), db: db)
        return try drain(r, db: db, coll: coll, limit: 0)
    }

    static func indexName(_ keys: BSONDocument) -> String {
        keys.elements.map { e in
            let k = e.key, v = e.value
            let s: String
            switch v {
            case .string(let x): s = x
            case .double(let d): s = d == d.rounded() ? String(Int(d)) : String(d)
            default: s = v.intValue.map(String.init) ?? "1"
            }
            return "\(k)_\(s)"
        }.joined(separator: "_")
    }

    func createIndex(db: String, coll: String, keys: BSONDocument, options: BSONDocument) throws {
        var spec = BSONDocument([("key", .document(keys)), ("name", options["name"] ?? .string(Self.indexName(keys)))])
        for e in options.elements where e.key != "name" && e.key != "key" { spec[e.key] = e.value }
        _ = try runCommand(BSONDocument([("createIndexes", .string(coll)), ("indexes", .array([.document(spec)]))]), db: db)
    }

    func dropIndex(db: String, coll: String, name: String) throws {
        _ = try runCommand(BSONDocument([("dropIndexes", .string(coll)), ("index", .string(name))]), db: db)
    }

    func createCollection(db: String, name: String) throws {
        _ = try runCommand(BSONDocument([("create", .string(name))]), db: db)
    }

    func dropCollection(db: String, name: String) throws {
        _ = try runCommand(BSONDocument([("drop", .string(name))]), db: db)
    }

    func dropDatabase(_ db: String) throws {
        _ = try runCommand(BSONDocument([("dropDatabase", .int32(1))]), db: db)
    }

    func collStats(db: String, coll: String) throws -> BSONDocument {
        let fields = ["count", "size", "avgObjSize", "storageSize", "freeStorageSize", "nindexes", "totalIndexSize", "totalSize",
                      "indexSizes", "capped", "max", "maxSize"]
        func pick(_ d: BSONDocument) -> BSONDocument {
            var out = BSONDocument([("ns", .string("\(db).\(coll)"))])
            for f in fields { if let v = d[f] { out[f] = v } }
            return out
        }
        let pipeline: [BSON] = [.document(BSONDocument([("$collStats", .document(BSONDocument([("storageStats", .document(BSONDocument()))])))]))]
        if let first = try? aggregate(db: db, coll: coll, pipeline: pipeline, limit: 1).first,
           case .document(let st)? = first["storageStats"] {
            return pick(st)
        }
        return pick(try runCommand(BSONDocument([("collStats", .string(coll))]), db: db))
    }

    func serverInfo() throws -> BSONDocument {
        try runCommand(BSONDocument([("buildInfo", .int32(1))]), db: "admin")
    }
}
