import Foundation
import Darwin
import Security

/// MongoDB through SSH, `mongodb+srv://`, and TLS certificate checks.
///
/// `run` needs no server (part of `--selftest`): the connection plan (SRV and TXT through a resolver of its own, the
/// auth database, the TLS options of both forms), the certificate check with throwaway certificates made by
/// `/usr/bin/openssl`, the SOCKS client against a fake proxy, the ssh arguments and the error messages.
///
/// `live`, with `NIU_MONGO_SRV_TEST=1`: a TLS replica set reachable only from an SSH server, its member names
/// unknown to this Mac's DNS, its certificate from a CA of its own. Variables (all needed): `_SSH_CONFIG`,
/// `_KNOWN_HOSTS`, `_SSH_HOST` (a Host of that config), `_CA_FILE`, `_USER`, `_PASSWORD_FILE` (a user in admin),
/// `_MEMBERS` (host:port,… as the set names them, the first a secondary), `_REPLICA_SET`, `_SRV_NAME` (a name that
/// has no address, given SRV and TXT records by the test's resolver), `_NOMATCH_HOST` (a member's other name, not in
/// its certificate). Writes and drops the database `niu_test_rs`.
enum SelfTestMongoSRV {
    static func run(_ check: (Bool, String) -> Void) {
        let before = Localization.language
        Localization.use("en")
        defer { Localization.use(before) }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("niu-mongosrv-\(getpid())", isDirectory: true)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        plans(tmp, check)
        certificates(tmp, check)
        socks(check)
        tunnel(check)
        messages(check)
    }

    // MARK: connection plan

    private static func fail(_ body: () throws -> Void) -> String {
        do { try body(); return "" } catch { return error.localizedDescription }
    }

    private static func plans(_ tmp: URL, _ check: (Bool, String) -> Void) {
        let cluster = "cluster-name-abc123.db.example.test"
        let srvRecords: [String: [(host: String, port: Int)]] = [
            "_mongodb._tcp." + cluster: [("m1.db.example.test.", 27017), ("m2.db.example.test", 27018), ("evil.other.test", 27017)],
            "_mongodb._tcp.outside.db.example.test": [("x.other.test", 27017)],
            "_mongodb._tcp.twotxt.db.example.test": [("a.db.example.test", 27017)],
            "_mongodb._tcp.badtxt.db.example.test": [("a.db.example.test", 27017)],
        ]
        let txtRecords: [String: [String]] = [
            cluster: ["authSource=admin&replicaSet=rs-do"],
            "twotxt.db.example.test": ["authSource=admin", "replicaSet=x"],
            "badtxt.db.example.test": ["ssl=false"],
        ]
        let resolver = MongoResolver(srv: { name in
            if name.contains("broken") { throw DBError("DNS lookup of \(name) timed out") }
            return srvRecords[name] ?? []
        }, txt: { txtRecords[$0] ?? [] })
        func config(_ uri: String) -> ConnectionConfig {
            var c = ConnectionConfig(); c.kind = .mongo; c.options["mongo.uri"] = uri; return c
        }
        func plan(_ c: ConnectionConfig) -> MongoDriver.Plan? { try? MongoDriver.plan(c, resolver: resolver) }

        // DigitalOcean's shape: SRV name, database in the path, ssl=true, authSource and replicaSet from TXT.
        let doURI = "mongodb+srv://doadmin:pw@\(cluster)/production?ssl=true"
        if let p = plan(config(doURI)) {
            check(p.hosts.map { "\($0.host):\($0.port)" } == ["m1.db.example.test:27017", "m2.db.example.test:27018"],
                  "srv: the SRV targets under the name's parent domain, trailing dot dropped, the others left out (\(p.hosts.map { $0.host }))")
            check(p.authSource == "admin" && p.replicaSet == "rs-do" && p.srvName == cluster,
                  "srv: TXT authSource and replicaSet apply over the path's database (\(p.authSource), \(p.replicaSet ?? "-"))")
            check(p.tls && p.trust != nil && p.trust?.checkName == true && p.trust?.anchors == nil && !p.direct,
                  "srv: ssl=true is TLS, the certificate checked against this Mac's roots, not a direct connection")
        } else {
            check(false, "srv: DigitalOcean-shaped address planned (\(fail { _ = try MongoDriver.plan(config(doURI), resolver: resolver) }))")
        }
        let own = plan(config("mongodb+srv://u:p@\(cluster)/production?authSource=production&replicaSet=mine"))
        check(own?.authSource == "production" && own?.replicaSet == "mine", "srv: the string's own options win over TXT")
        check(plan(config("mongodb+srv://u:p@\(cluster)/"))?.tls == true && plan(config("mongodb+srv://u:p@\(cluster)/?tls=false"))?.tls == false,
              "srv: TLS on unless the string turns it off")
        let none = fail { _ = try MongoDriver.plan(config("mongodb+srv://u:p@nothing.db.example.test/"), resolver: resolver) }
        check(none.contains("Can't find the MongoDB servers of nothing.db.example.test") && none.contains("no SRV record _mongodb._tcp.nothing.db.example.test")
              && none.contains("mongodb:// connection string"), "srv: no SRV record is a DNS error naming the record, with what to try")
        let broken = fail { _ = try MongoDriver.plan(config("mongodb+srv://u:p@broken.db.example.test/"), resolver: resolver) }
        check(broken.contains("Can't find the MongoDB servers of broken.db.example.test") && broken.contains("timed out"), "srv: a failed lookup says so")
        check(fail { _ = try MongoDriver.plan(config("mongodb+srv://outside.db.example.test/"), resolver: resolver) }.contains("outside its domain"),
              "srv: servers outside the name's domain are refused")
        check(fail { _ = try MongoDriver.plan(config("mongodb+srv://twotxt.db.example.test/"), resolver: resolver) }.contains("more than one TXT record"),
              "srv: two TXT records are refused")
        check(fail { _ = try MongoDriver.plan(config("mongodb+srv://badtxt.db.example.test/"), resolver: resolver) }.contains("sets ssl"),
              "srv: a TXT option other than authSource, replicaSet and loadBalanced is refused")
        check(fail { _ = try MongoDriver.plan(config("mongodb+srv://\(cluster)/?directConnection=true"), resolver: resolver) }.contains("directConnection"),
              "srv: directConnection=true is refused")

        // Auth database: the string's option, its database when there is a user, the editor's field, admin.
        var c = config("mongodb://u:p@h1.example.test,h2.example.test/shop")
        check(plan(c)?.authSource == "shop" && plan(c)?.direct == false && plan(c)?.tls == false, "mongodb://: a user and a database -> that database signs in")
        c.options["mongo.authSource"] = "admin"
        check(plan(c)?.authSource == "shop", "mongodb://: the string's database wins over the editor's auth database")
        check(plan(config("mongodb://u:p@h1.example.test/"))?.authSource == "admin" && plan(config("mongodb://u:p@h1.example.test/shop?authSource=other"))?.authSource == "other",
              "mongodb://: no database -> admin; authSource wins")
        check(plan(config("mongodb://h1.example.test/"))?.direct == true && plan(config("mongodb://h1.example.test/?replicaSet=rs"))?.direct == false,
              "mongodb://: one host is direct unless a replica set is named")
        var f = ConnectionConfig(); f.kind = .mongo; f.host = "db.example.test"; f.port = 0; f.user = "u"; f.database = "shop"
        check(plan(f)?.authSource == "admin" && plan(f)?.hosts.first?.port == 27017 && plan(f)?.tls == false && plan(f)?.direct == false,
              "fields: auth database admin when empty (not the database field), port 27017, follows a replica set")
        f.options["mongo.authSource"] = "shop"
        check(plan(f)?.authSource == "shop", "fields: the auth database field is used")

        // TLS options, both forms.
        let caPath = tmp.appendingPathComponent("ca.pem").path
        let made = makeCertificates(tmp)
        f.useTLS = true
        check(plan(f)?.trust?.anchors == nil && plan(f)?.trust?.checkName == true, "fields + TLS: the certificate is checked (this Mac's roots, the name)")
        if made { f.options["mongo.tlsCAFile"] = caPath }
        check(made && plan(f)?.trust?.anchors?.count == 1, "fields + TLS: the CA file is read (one certificate)")
        f.options["mongo.tlsInsecure"] = "true"
        check(plan(f)?.tls == true && plan(f)?.trust == nil, "fields + TLS: Don't check the certificate turns the check off")
        f.options["mongo.tlsInsecure"] = nil; f.options["mongo.tlsCAFile"] = tmp.appendingPathComponent("missing.pem").path
        check(fail { _ = try MongoDriver.plan(f, resolver: resolver) }.contains("Can't read the CA certificate file"), "fields + TLS: a missing CA file is said")
        var u = config("mongodb://h1.example.test/?ssl=true")
        if made { u.options["mongo.tlsCAFile"] = caPath }
        check(made && plan(u)?.tls == true && plan(u)?.trust?.anchors?.count == 1, "string: ssl=true is TLS; the editor's CA file applies")
        u.options["mongo.uri"] = "mongodb://h1.example.test/?tls=true&tlsCAFile=" + tmp.appendingPathComponent("missing.pem").path
        check(fail { _ = try MongoDriver.plan(u, resolver: resolver) }.contains("missing.pem"), "string: tlsCAFile wins over the editor's")
        u.options["mongo.uri"] = "mongodb://h1.example.test/?tls=true&tlsInsecure=true"
        check(plan(u)?.trust == nil, "string: tlsInsecure turns the check off")
        u.options["mongo.uri"] = "mongodb://h1.example.test/?tls=true&tlsAllowInvalidCertificates=true"
        check(plan(u)?.trust == nil, "string: tlsAllowInvalidCertificates turns the check off")
        u.options["mongo.uri"] = "mongodb://h1.example.test/?tls=true&tlsAllowInvalidHostnames=true"
        check(plan(u)?.trust != nil && plan(u)?.trust?.checkName == false, "string: tlsAllowInvalidHostnames keeps the chain check, not the name")
        u.options["mongo.tlsInsecure"] = "true"
        u.options["mongo.uri"] = "mongodb://h1.example.test/?tls=true"
        let editorOff = plan(u)?.trust == nil
        u.options["mongo.uri"] = "mongodb://h1.example.test/?tls=true&tlsInsecure=false"
        check(editorOff && plan(u)?.trust != nil, "string: the editor's Don't check applies unless the string says tlsInsecure")
        check(fail { _ = try MongoDriver.plan(config("mongodb://h1.example.test/?tls=true&ssl=false"), resolver: resolver) }.contains("tls and ssl"),
              "string: tls and ssl that disagree are refused")
        check(MongoDriver.hostPort("m3.db.example.test:27019")! == ("m3.db.example.test", 27019) && MongoDriver.hostPort("[fd00::3]:27020")! == ("fd00::3", 27020)
              && MongoDriver.hostPort("solo")! == ("solo", 27017), "replica set member names: host:port, [v6]:port, bare host")
    }

    // MARK: certificates

    /// A CA, a server certificate for m1/m2.db.example.test valid 800 days, one valid 10 years, and another CA, in
    /// `tmp`; `ca.pem` is the CA. False if openssl isn't there.
    @discardableResult
    private static func makeCertificates(_ tmp: URL) -> Bool {
        let d = tmp.path
        if FileManager.default.fileExists(atPath: d + "/ca.pem") { return true }
        func ssl(_ args: [String]) -> Bool { run("/usr/bin/openssl", args, in: d) == 0 }
        try? "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n".write(toFile: d + "/ca.ext", atomically: true, encoding: .utf8)
        try? "basicConstraints=CA:FALSE\nsubjectAltName=DNS:m1.db.example.test,DNS:*.rs.example.test,IP:10.1.2.3\n".write(toFile: d + "/leaf.ext", atomically: true, encoding: .utf8)
        var ok = true
        for ca in ["ca", "other"] {
            ok = ok && ssl(["req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", "\(ca).key", "-out", "\(ca).csr", "-subj", "/CN=Niu selftest \(ca)"])
            ok = ok && ssl(["x509", "-req", "-in", "\(ca).csr", "-signkey", "\(ca).key", "-out", "\(ca).pem", "-days", "3650", "-extfile", "ca.ext"])
        }
        for (leaf, days) in [("leaf", "800"), ("long", "3650")] {
            ok = ok && ssl(["req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", "\(leaf).key", "-out", "\(leaf).csr", "-subj", "/CN=m1.db.example.test"])
            ok = ok && ssl(["x509", "-req", "-in", "\(leaf).csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial", "-out", "\(leaf).pem",
                            "-days", days, "-extfile", "leaf.ext"])
        }
        return ok
    }

    private static func certificates(_ tmp: URL, _ check: (Bool, String) -> Void) {
        guard makeCertificates(tmp) else { check(false, "tls trust: /usr/bin/openssl made the test certificates"); return }
        let d = tmp.path
        func pem(_ name: String) -> [Data] { (try? TLSTrust.loadCertificates(path: d + "/" + name)) ?? [] }
        func evaluate(_ leaf: String, host: String, _ t: TLSTrust) -> TLSTrust.Problem?? {
            guard let der = pem(leaf).first, let cert = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
            var trust: SecTrust?
            guard SecTrustCreateWithCertificates([cert] as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else { return nil }
            return .some(t.evaluate(trust, host: host))
        }
        let ca = TLSTrust(anchors: pem("ca.pem"))
        check(pem("ca.pem").count == 1 && TLSTrust.pemCertificates("junk").isEmpty, "tls trust: a PEM CA file is read")
        check(evaluate("leaf.pem", host: "m1.db.example.test", ca) == .some(nil), "tls trust: signed by the CA file, right name -> accepted")
        check(evaluate("long.pem", host: "M1.DB.example.test.", ca) == .some(nil),
              "tls trust: a 10-year server certificate is accepted (no 825-day rule: that is Apple's TLS policy, not X.509)")
        check(evaluate("leaf.pem", host: "m1.db.example.test", TLSTrust()) == .some(.issuer), "tls trust: not signed by a root of this Mac -> unknown issuer")
        check(evaluate("leaf.pem", host: "m1.db.example.test", TLSTrust(anchors: pem("other.pem"))) == .some(.issuer), "tls trust: another CA file -> unknown issuer")
        if case .some(.some(.name(let names, let host))) = evaluate("leaf.pem", host: "cluster.db.example.test", ca) {
            check(names.contains("m1.db.example.test") && names.contains("10.1.2.3") && host == "cluster.db.example.test",
                  "tls trust: another name -> name mismatch, with the certificate's names (\(names))")
        } else {
            check(false, "tls trust: another name -> name mismatch")
        }
        check(evaluate("leaf.pem", host: "127.0.0.1", ca) != .some(nil) && evaluate("leaf.pem", host: "10.1.2.3", ca) == .some(nil),
              "tls trust: 127.0.0.1 doesn't match; an IP address matches its IP name")
        check(evaluate("leaf.pem", host: "anything.example.test", TLSTrust(anchors: pem("ca.pem"), checkName: false)) == .some(nil),
              "tls trust: without the name check (tlsAllowInvalidHostnames) only the chain counts")
        let n = (dns: ["*.rs.example.test", "Exact.Example.Test"], ip: ["fd00::1"])
        check(TLSTrust.nameMatches("a.rs.example.test", names: n) && !TLSTrust.nameMatches("rs.example.test", names: n)
              && !TLSTrust.nameMatches("a.b.rs.example.test", names: n) && TLSTrust.nameMatches("exact.example.test.", names: n)
              && TLSTrust.nameMatches("[fd00:0::1]", names: n) && !TLSTrust.nameMatches("fd00::2", names: n)
              && !TLSTrust.nameMatches("*.rs.example.test.evil", names: n),
              "tls trust: name rules (one-label wildcard, case, trailing dot, IPv6)")
    }

    // MARK: SOCKS

    /// One connection's worth of SOCKS5 server on 127.0.0.1: answers the greeting, keeps the request, then answers
    /// `reply` (nil: never) and echoes what follows.
    private final class FakeSOCKS: @unchecked Sendable {
        let port: Int
        private let listener: Int32
        private let lock = NSLock()
        private var got: [UInt8] = []
        var request: [UInt8] { lock.withLock { got } }

        init?(reply: UInt8?) {
            let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard s >= 0 else { return nil }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET); addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, len) == 0 && listen(s, 1) == 0 && getsockname(s, $0, &len) == 0 }
            }
            guard bound else { Darwin.close(s); return nil }
            listener = s
            port = Int(UInt16(bigEndian: addr.sin_port))
            DispatchQueue.global().async { [self] in serve(reply) }
        }

        deinit { Darwin.close(listener) }

        private func serve(_ reply: UInt8?) {
            let c = accept(listener, nil, nil)
            guard c >= 0 else { return }
            defer { Darwin.close(c) }
            func read(_ n: Int) -> [UInt8]? {
                var out = [UInt8](repeating: 0, count: n), have = 0
                while have < n {
                    let r = out.withUnsafeMutableBytes { Darwin.read(c, $0.baseAddress! + have, n - have) }
                    if r <= 0 { return nil }
                    have += r
                }
                return out
            }
            func write(_ b: [UInt8]) { _ = b.withUnsafeBytes { Darwin.write(c, $0.baseAddress, b.count) } }
            guard read(3) != nil else { return }
            write([5, 0])
            guard let head = read(5), let rest = read(Int(head[4]) + 2) else { return }
            lock.withLock { got = head + rest }
            guard let reply else { _ = read(1); return }
            write([5, reply, 0, 1, 0, 0, 0, 0, 0, 0])
            while let b = read(1) { write(b) }
        }
    }

    private static func socks(_ check: (Bool, String) -> Void) {
        if let fake = FakeSOCKS(reply: 0) {
            let s = Socket(host: "m2.db.example.test", port: 27017, timeout: 3, proxyPort: fake.port)
            do {
                try s.connect()
                try s.write(Array("ping".utf8))
                let back = try s.readExactly(4)
                let name = Array("m2.db.example.test".utf8)
                check(fake.request == [5, 1, 0, 3, UInt8(name.count)] + name + [0x69, 0x89] && back == Array("ping".utf8),
                      "socks: CONNECT with the host as a name (resolved by the far end) and its port, then plain bytes both ways")
            } catch { check(false, "socks: CONNECT through a proxy (\(error))") }
            s.close()
        } else { check(false, "socks: a fake proxy listens") }
        if let fake = FakeSOCKS(reply: nil) {
            let s = Socket(host: "gone.db.example.test", port: 27017, timeout: 10, proxyPort: fake.port)
            let start = Date()
            var calls = 0
            s.proxyFailure = { calls += 1; return calls >= 3 ? "connect failed: Name does not resolve" : nil }
            let e = fail { try s.connect() }
            let t = Date().timeIntervalSince(start)
            check(e.contains("Can't reach gone.db.example.test:27017 through the SSH tunnel (connect failed: Name does not resolve)") && t < 3,
                  "socks: no reply and a forwarding error from ssh -> fails at once with it (\(String(format: "%.2f", t)) s)")
        }
        if let fake = FakeSOCKS(reply: 5) {
            let s = Socket(host: "db.example.test", port: 27017, timeout: 3, proxyPort: fake.port)
            check(fail { try s.connect() }.contains("connection refused"), "socks: a refusal from the proxy is said")
        }
    }

    // MARK: tunnel and messages

    private static func tunnel(_ check: (Bool, String) -> Void) {
        var s = SSHTunnel.Settings(sshHost: "bastion.example.test", targetHost: "db.internal", targetPort: 27017, localPort: 54321)
        s.knownHostsFile = nil; s.configFile = nil; s.socksPort = 54322
        let a = (try? SSHTunnel.arguments(s, keyFile: nil)) ?? []
        check(a.contains("127.0.0.1:54321:db.internal:27017") && a.firstIndex(of: "-D").map { a[$0 + 1] == "127.0.0.1:54322" } == true,
              "ssh for MongoDB: the -L forward and a -D SOCKS port bound to loopback")
        let out = runOut(SSHTunnel.sshPath, ["-G", "-F", "/dev/null"] + a.filter { $0 != "-N" }).lowercased()
        check(out.contains("dynamicforward [127.0.0.1]:54322") && out.contains("localforward [127.0.0.1]:54321 [db.internal]:27017"),
              "ssh -G agrees: the -L and the dynamic forward, both on loopback")
        var same = s; same.socksPort = 54321
        check((try? SSHTunnel.arguments(same, keyFile: nil)) == nil, "ssh: the SOCKS port can't be the -L port")
        check(SSHTunnel.forwardError(in: "debug1: x\nchannel 3: open failed: connect failed: Name does not resolve\n") == "connect failed: Name does not resolve"
              && SSHTunnel.forwardError(in: "nothing") == nil, "ssh: the forwarding error is read from ssh's lines")

        var c = ConnectionConfig()
        c.kind = .mongo; c.ssh.enabled = true; c.ssh.host = "bastion.example.test"
        c.options["mongo.uri"] = "mongodb+srv://u:p@cluster.db.example.test/app"
        check(fail { _ = try BackupJob.toolTarget(DBSession(config: c), database: "app") }.contains("can't use a connection string"),
              "backup: the official tools are refused for a connection string through SSH (they would go round the tunnel)")
        c.options = [:]; c.host = "db.internal"
        let target = try? BackupJob.toolTarget(DBSession(config: c), database: "app")
        check(target?.host == "127.0.0.1" && target?.port != 27017, "backup: host and port through SSH still go to the -L port")
    }

    private static func messages(_ check: (Bool, String) -> Void) {
        let m = DBSession.forwardMessage(sshHost: "bastion", target: "cluster.db.example.test:27017", forward: "connect failed: Name does not resolve", mongo: true)
        check(m.hasPrefix("Through SSH, bastion couldn't reach cluster.db.example.test:27017: connect failed: Name does not resolve")
              && m.contains("mongodb+srv:// address names a cluster"), "message: an SSH server that can't resolve the name, first, with the cluster-name hint")
        check(!DBSession.forwardMessage(sshHost: "b", target: "h:1", forward: "connect failed: Connection refused", mongo: true).contains("resolve"),
              "message: no resolve hint for a refused connection")
        let issuer = MongoDriver.tlsMessage(TLSHandshakeError(host: "m1.example.test", reason: .certificate(.issuer)), caFileSet: false)
        check(issuer.hasPrefix("TLS handshake with m1.example.test failed: the server's certificate isn't trusted:") && issuer.contains("unknown issuer")
              && issuer.contains("CA certificate"), "message: TLS, unknown issuer, with the CA file to choose")
        let name = MongoDriver.tlsMessage(TLSHandshakeError(host: "x.example.test", reason: .certificate(.name(certificateNames: ["m1.example.test"], host: "x.example.test"))), caFileSet: true)
        check(name.contains("it is for m1.example.test, not for x.example.test (name mismatch)"), "message: TLS, name mismatch, with the names")
        let proto = MongoDriver.tlsMessage(TLSHandshakeError(host: "h", reason: .proto("-9836")), caFileSet: false)
        check(proto.contains("TLS protocol error (-9836)") && proto.contains("turn off Use TLS") && !proto.contains("certificate"),
              "message: TLS protocol failure, not a certificate one")
        let auth = MongoDriver.authMessage(user: "doadmin", authSource: "production", server: "Authentication failed. (AuthenticationFailed)")
        check(auth.hasPrefix("Sign-in as doadmin with the auth database production failed") && auth.contains("authSource=admin"), "message: sign-in failure names the auth database")
        let plain = MongoDriver.helloFailed(DBError("The server closed the connection"), host: "h:27017", tls: false).localizedDescription
        check(plain.contains("closed the connection before answering") && plain.contains("turn on Use TLS")
              && MongoDriver.helloFailed(DBError("The server closed the connection"), host: "h", tls: true).localizedDescription == "The server closed the connection",
              "message: a plain connection hung up at once suggests TLS")
        // Every message above in Spanish and Catalan too.
        for lang in ["es", "ca"] {
            Localization.use(lang)
            let t = MongoDriver.tlsMessage(TLSHandshakeError(host: "h", reason: .certificate(.issuer)), caFileSet: false)
            let a = MongoDriver.authMessage(user: "u", authSource: "admin", server: "x")
            let f = DBSession.forwardMessage(sshHost: "b", target: "h:1", forward: "Name does not resolve", mongo: true)
            let s = MongoDriver.srvMessage("c.example.test", "x")
            check(!t.contains("handshake with") && !a.contains("Sign-in as") && !f.contains("couldn't reach") && !s.contains("Can't find"),
                  "message: TLS, sign-in, SSH and SRV errors are translated (\(lang))")
        }
        Localization.use("en")
    }

    // MARK: live

    @MainActor
    static func live(_ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        func v(_ k: String) -> String? { env["NIU_MONGO_SRV_" + k].flatMap { $0.isEmpty ? nil : $0 } }
        guard env["NIU_MONGO_SRV_TEST"] == "1", let cfg = v("SSH_CONFIG"), let kh = v("KNOWN_HOSTS"), let sshHost = v("SSH_HOST"),
              let ca = v("CA_FILE"), let user = v("USER"), let members = v("MEMBERS")?.split(separator: ",").map(String.init), !members.isEmpty,
              let rs = v("REPLICA_SET"), let srvName = v("SRV_NAME"), let nomatch = v("NOMATCH_HOST"),
              let pw = v("PASSWORD_FILE").flatMap({ try? String(contentsOfFile: $0, encoding: .utf8) })?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return }
        let before = Localization.language
        Localization.use("en")
        setenv("NIU_SSH_CONFIG", cfg, 1); setenv("NIU_SSH_KNOWN_HOSTS", kh, 1)
        defer { unsetenv("NIU_SSH_CONFIG"); unsetenv("NIU_SSH_KNOWN_HOSTS"); MongoResolver.override.set(nil); Localization.use(before) }

        // The names exist only behind the SSH server: if this Mac resolved them, a success would prove nothing.
        let hosts = members.compactMap { MongoDriver.hostPort($0)?.0 }
        let resolvable = (hosts + [srvName, nomatch]).filter(resolvesHere)
        check(resolvable.isEmpty, "mongo srv live: the member names and the cluster name don't resolve on this Mac (\(resolvable))")
        let first = MongoDriver.hostPort(members[0])!
        let encoded = pw.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? pw
        let db = "niu_test_rs"

        func base() -> ConnectionConfig {
            var c = ConnectionConfig()
            c.name = "mongo srv live"; c.kind = .mongo; c.user = user; c.password = pw; c.database = db
            c.ssh.enabled = true; c.ssh.host = sshHost; c.ssh.port = 0
            return c
        }
        final class Box { var done = false; var error: Error?; var on = ""; var primary = false; var wrote = false }
        struct Outcome { var error: String?; var on: String; var primary: Bool; var wrote: Bool; var gone: Bool; var seconds: Double }
        /// Connects through the tunnel, writes a document, reads it back, drops the database, closes.
        func attempt(_ c: ConnectionConfig) -> Outcome {
            let s = DBSession(config: c)
            let box = Box()
            let start = Date()
            Task { @MainActor in
                do {
                    try await s.connect()
                    guard let d = s.mongo else { return }
                    let (on, primary, wrote) = try await s.perform { () throws -> (String, Bool, Bool) in
                        let id = BSON.objectId(ObjectId())
                        _ = try d.insert(db: db, coll: "niu_test_docs", docs: [BSONDocument([("_id", id), ("via", .string("ssh"))])])
                        let back = try d.find(db: db, coll: "niu_test_docs", filter: BSONDocument([("_id", id)]), projection: nil, sort: nil, skip: 0, limit: 1)
                        try d.dropDatabase(db)
                        return (d.connectedTo ?? "", d.hello["isWritablePrimary"] == .bool(true), back.count == 1)
                    }
                    box.on = on; box.primary = primary; box.wrote = wrote
                } catch { box.error = error }
                box.done = true
            }
            let end = Date().addingTimeInterval(60)
            while !box.done && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            let seconds = Date().timeIntervalSince(start)
            let sup = s.tunnelSupervisorPid
            s.close()
            _ = s.waitUntilClosed(deadline: .now() + 5)
            var gone = true
            if let sup { gone = false; for _ in 0..<40 { if kill(sup, 0) != 0 { gone = true; break }; usleep(50_000) } }
            return Outcome(error: box.error?.localizedDescription ?? (box.done ? nil : "timed out"), on: box.on, primary: box.primary,
                           wrote: box.wrote, gone: gone, seconds: seconds)
        }
        func ok(_ o: Outcome) -> Bool { o.error == nil && o.primary && o.wrote && o.gone && hosts.contains(where: { o.on.hasPrefix($0 + ":") }) }
        func detail(_ o: Outcome) -> String { o.error.map { ": " + $0 } ?? " (on \(o.on))" }

        // a. Fields, the first member (a secondary): followed to the primary through the tunnel; writes land there.
        var fields = base(); fields.host = first.0; fields.port = first.1; fields.useTLS = true; fields.options["mongo.tlsCAFile"] = ca
        let a = attempt(fields)
        check(ok(a) && a.on != members[0], "mongo srv live: fields, a secondary's name -> the primary through the tunnel, TLS checked with the CA file, a write lands" + detail(a))

        // a2. The collection tab through the tunnel, as the window opens it: tree view, first page, the count.
        do {
            let s = DBSession(config: fields)
            final class TabBox { var done = false; var problem: String? }
            let tb = TabBox()
            Task { @MainActor in
                do {
                    try await s.connect()
                    guard let d = s.mongo else { throw DBError("no MongoDB driver") }
                    tb.problem = await SelfTestMongoTree.collectionTab(s, d, db: db, coll: "niu_test_tree", count: 300)
                    _ = try? await s.perform { try d.dropDatabase(db) }
                } catch { tb.problem = error.localizedDescription }
                tb.done = true
            }
            let end = Date().addingTimeInterval(120)
            while !tb.done && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            s.close()
            _ = s.waitUntilClosed(deadline: .now() + 5)
            check(tb.done && tb.problem == nil, "mongo srv live: through SSH to the replica set, a collection tab opens on the tree with its documents"
                  + (tb.problem.map { ": " + $0 } ?? ""))
        }

        // b. A mongodb:// string with two members and the replica set; the CA file from the editor.
        var str = base(); str.user = ""; str.password = ""
        str.options["mongo.uri"] = "mongodb://\(user):\(encoded)@\(members.prefix(2).joined(separator: ","))/\(db)?replicaSet=\(rs)&authSource=admin&tls=true"
        str.options["mongo.tlsCAFile"] = ca
        let b = attempt(str)
        check(ok(b), "mongo srv live: mongodb:// string through SSH -> the primary, writes" + detail(b))

        // c. mongodb+srv:// as DigitalOcean gives it (database in the path, ssl=true); SRV and TXT from the test's
        //    resolver, everything else real. authSource=admin comes from TXT only.
        let txtOptions = LockedValue<[String]>(["authSource=admin&replicaSet=\(rs)"])
        let memberList = members.compactMap { MongoDriver.hostPort($0) }.map { (host: $0.0, port: $0.1) }
        MongoResolver.override.set(MongoResolver(srv: { name in name == "_mongodb._tcp." + srvName ? memberList : [] }, txt: { _ in txtOptions.get() }))
        var srv = base(); srv.user = ""; srv.password = ""
        srv.options["mongo.uri"] = "mongodb+srv://\(user):\(encoded)@\(srvName)/\(db)?ssl=true"
        srv.options["mongo.tlsCAFile"] = ca
        let c1 = attempt(srv)
        check(ok(c1), "mongo srv live: mongodb+srv:// through SSH: SRV here, members reached by name from the SSH server, TXT authSource, primary, writes" + detail(c1))
        var inURI = srv
        inURI.options["mongo.tlsCAFile"] = nil
        inURI.options["mongo.uri"] = "mongodb+srv://\(user):\(encoded)@\(srvName)/\(db)?ssl=true&tlsCAFile=" + (ca.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ca)
        let c2 = attempt(inURI)
        check(ok(c2), "mongo srv live: mongodb+srv:// with tlsCAFile in the string" + detail(c2))
        txtOptions.set([])
        let c3 = attempt(srv)
        check(c3.error?.contains("Sign-in as \(user) with the auth database \(db) failed") == true && c3.gone,
              "mongo srv live: without the TXT record the path's database signs in, and the sign-in failure says so" + detail(c3))
        txtOptions.set(["authSource=admin&replicaSet=\(rs)"])

        // d. The three kinds of failure, each said as what it is.
        var noCA = fields; noCA.options["mongo.tlsCAFile"] = nil
        let d1 = attempt(noCA)
        check(d1.error?.contains("unknown issuer") == true && d1.error?.contains("CA certificate") == true && d1.gone, "mongo srv live: no CA file -> unknown issuer" + detail(d1))
        var wrongName = fields; wrongName.host = nomatch
        let d2 = attempt(wrongName)
        check(d2.error?.contains("not for \(nomatch) (name mismatch)") == true, "mongo srv live: a name the certificate doesn't carry -> name mismatch" + detail(d2))
        var plain = fields; plain.useTLS = false
        let d3 = attempt(plain)
        check(d3.error?.contains("closed the connection before answering") == true && d3.error?.contains("turn on Use TLS") == true,
              "mongo srv live: TLS off against a TLS-only server -> says to turn TLS on" + detail(d3))
        var cluster = fields; cluster.host = srvName
        let d4 = attempt(cluster)
        check(d4.error?.hasPrefix("Through SSH, \(sshHost) couldn't reach \(srvName):\(first.1)") == true && d4.error?.contains("mongodb+srv://") == true
              && d4.seconds < 5 && d4.gone,
              "mongo srv live: the cluster name as host -> the SSH server can't resolve it, said first, at once (\(String(format: "%.1f", d4.seconds)) s)" + detail(d4))
        var badPassword = fields; badPassword.password = pw + "-wrong"
        let d5 = attempt(badPassword)
        check(d5.error?.hasPrefix("Sign-in as \(user) with the auth database admin failed") == true, "mongo srv live: a wrong password -> sign-in failure" + detail(d5))
        var srvNoCA = srv; srvNoCA.options["mongo.tlsCAFile"] = nil
        let d6 = attempt(srvNoCA)
        check(d6.error?.contains("unknown issuer") == true, "mongo srv live: mongodb+srv:// without the CA file -> unknown issuer" + detail(d6))
        MongoResolver.override.set(MongoResolver(srv: { _ in [] }, txt: { _ in [] }))
        let d7 = attempt(srv)
        check(d7.error?.contains("Can't find the MongoDB servers of \(srvName)") == true && d7.gone, "mongo srv live: no SRV records -> a DNS error" + detail(d7))
        MongoResolver.override.set(nil)
    }

    private static func resolvesHere(_ host: String) -> Bool {
        var res: UnsafeMutablePointer<addrinfo>?
        defer { if res != nil { freeaddrinfo(res) } }
        return getaddrinfo(host, nil, nil, &res) == 0
    }

    @discardableResult
    private static func run(_ path: String, _ args: [String], in dir: String) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func runOut(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
