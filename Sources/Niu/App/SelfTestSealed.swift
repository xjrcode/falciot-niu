import Foundation
import CryptoKit
import Darwin

/// Sealed values: a value this Mac's key does not open is never used as if it were the secret itself (never sent to
/// a server, never sealed again as if it were plain text), and the key derivation stays what it is.
enum SelfTestSealed {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        let savedProfile = Paths.profile, savedSeparate = SecretStore.separate
        defer {
            Paths.profile = savedProfile
            SecretStore.separate = savedSeparate
            if let k = try? SecretKey.load() { try? SecretStore.use(key: k) } else { SecretStore.forget() }
        }
        let root = dir.appendingPathComponent("sealed", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        fixedVector(check)
        lockedNeverSent(root, check)
    }

    /// The key derivation (PBKDF2-SHA256 with the salt `niu.secrets.v1`, then HKDF) and the sealing of a value, pinned
    /// to fixed outputs: a change to the salt, the iterations, the HKDF labels, the nonce or the prefix fails here,
    /// because every saved secret would stop opening.
    static let vectorKey = "fixed-vector-key-QWERT-12345"
    static let vectorSealed = "enc:niu:v1:S1wSNQ0vt8owP/IFa25X7/biTX94updT/Nw4xf8vRbjX4L9qkKPLtqM="
    static let vectorEntry = "A8HUMhQH/cVbLm0+jaiLlGQcYVC71Mwsahn6UthmO31mXr6IzgYnzxGO2iITr2FvGI02mQdZ5J6HOAGdQ9mXd+xbHg=="

    private static func fixedVector(_ check: (Bool, String) -> Void) {
        check(SecretStore.keySalt == Data("niu.secrets.v1".utf8) && SecretStore.iterations == 600_000 && SecretStore.inlinePrefix == "enc:niu:v1:",
              "sealed vector: salt, iterations and prefix")
        guard let k = try? SecretStore.derivedKeys(vectorKey) else { check(false, "sealed vector: the key derives"); return }
        let sealed = (try? SecretStore.sealInline("vector-pw-ç1", slot: "password", with: k)) ?? ""
        check(sealed == vectorSealed, "sealed vector: the value seals to the pinned text (\(sealed))")
        check(SecretStore.openInline(vectorSealed, with: k) == "vector-pw-ç1", "sealed vector: the pinned text opens")
        let entry = (try? AES.GCM.seal(SecretStore.encoded(.init(values: ["password": "vector-pw-ç1"])), using: k.enc).combined)?.base64EncodedString() ?? ""
        let pinned = Data(base64Encoded: vectorEntry).flatMap { SecretStore.openEntry($0, with: k) }
        check(pinned == .init(values: ["password": "vector-pw-ç1"]) && Data(base64Encoded: entry).flatMap({ SecretStore.openEntry($0, with: k) }) == pinned,
              "sealed vector: the pinned .secrets file opens, and a new one opens the same")
        let other = try? SecretStore.derivedKeys("fixed-vector-key-QWERT-12346")
        check(SecretStore.openInline(vectorSealed, with: other) == nil, "sealed vector: another key does not open it")
    }

    /// A loopback listener that accepts one connection and keeps what it receives (up to 64 KB, 1.5 s).
    final class Recorder: @unchecked Sendable {
        let fd: Int32, port: Int
        private let lock = NSLock()
        private var bytes = Data(), accepted = false
        init?() {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            guard bound == 0, named == 0, listen(fd, 4) == 0 else { Darwin.close(fd); return nil }
            self.fd = fd
            self.port = Int(UInt16(bigEndian: addr.sin_port))
            let me = self
            DispatchQueue.global().async { me.serve() }
        }
        private func serve() {
            let c = accept(fd, nil, nil)
            guard c >= 0 else { return }
            lock.withLock { accepted = true }
            var tv = timeval(tv_sec: 1, tv_usec: 500_000)
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = recv(c, &buf, buf.count, 0)
                if n <= 0 { break }
                lock.withLock { bytes.append(contentsOf: buf[0..<n]) }
                if lock.withLock({ bytes.count }) > 65_536 { break }
            }
            Darwin.close(c)
        }
        var received: Data { lock.withLock { bytes } }
        var wasConnected: Bool { lock.withLock { accepted } }
        func stop() { Darwin.close(fd) }
    }

    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    @MainActor private final class Outcome { var done = false; var error: String? }

    /// Connecting with what `config` holds; the error text, or nil when it connected.
    @MainActor
    static func connectError(_ config: ConnectionConfig) -> (done: Bool, error: String?) {
        let s = DBSession(config: config)
        let out = Outcome()
        Task { @MainActor in
            do { try await s.connect() } catch { out.error = error.localizedDescription }
            out.done = true
        }
        _ = spin(8) { out.done }
        s.close()
        return (out.done, out.error)
    }

    /// A password saved with another Mac's key, and a value sealed in a format this build does not open.
    @MainActor
    private static func lockedNeverSent(_ root: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let profile = root.appendingPathComponent("locked", isDirectory: true)
        try? fm.createDirectory(at: profile, withIntermediateDirectories: true)
        Paths.profile = profile
        SecretStore.forget()
        try? SecretKey.save("sealed-test-key-one-AAAAA-11111")
        let store = ConnectionStore()
        store.setSeparateSecrets(false)
        guard let rec = Recorder() else { check(false, "sealed: open a loopback listener"); return }
        defer { rec.stop() }
        var c = ConnectionConfig()
        c.name = "Locked redis"; c.kind = .redis; c.host = "127.0.0.1"; c.port = rec.port; c.password = "redis-pw-locked-1"
        store.upsert(c)
        // Another Mac's key: the value in the file stays sealed.
        try? SecretKey.save("sealed-test-key-two-BBBBB-22222")
        SecretStore.forget()
        let other = ConnectionStore()
        guard let loaded = other.connections.first(where: { $0.id == c.id }) else { check(false, "sealed: the connection loads"); return }
        check(other.lockedSecrets > 0 && loaded.password != c.password && SecretStore.isSealed(loaded.password),
              "sealed: a password of another key loads as locked (\(other.lockedSecrets))")
        let r = connectError(loaded)
        let sent = rec.received
        let leaked = sent.range(of: Data("enc:".utf8)) != nil
        check(r.done && r.error != nil && !leaked && !rec.wasConnected,
              "sealed: a locked password is never sent; the connection is refused before any socket opens (error: \(r.error ?? "none"), connected: \(rec.wasConnected), sent \(sent.count) bytes)")
        check(r.error != nil && r.error == Secrets.unopenedMessage(loaded), "sealed: the refusal says the key does not open it (\(r.error ?? "none"))")
        check(Secrets.unopenedAsMissing(loaded).password.isEmpty && Secrets.unopenedAsMissing(c).password == c.password,
              "sealed: in the window, a locked password reads as missing, so it is asked for")

        // A value with the shape of a sealed value but a tag this build does not open: locked, never plain text.
        let file = other.folder.appendingPathComponent("shaped.yaml")
        let shaped = "enc:otherword:v1:QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo="
        try? "type: connection.niu\nschema_version: '1.0'\nid: \(UUID().uuidString)\nname: Shaped\nkind: redis\nhost: 127.0.0.1\nport: \(rec.port)\npassword: \(shaped)\n"
            .write(to: file, atomically: true, encoding: .utf8)
        let before = try? Data(contentsOf: file)
        let third = ConnectionStore()
        let s = third.connections.first { $0.name == "Shaped" }
        check(s?.password == shaped && third.lockedSecrets > other.lockedSecrets && (try? Data(contentsOf: file)) == before,
              "sealed: another tag of the same shape is locked, kept as it is, and its file not rewritten")
        if let s {
            third.upsert(s)
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check(text.contains(shaped) && !text.contains(SecretStore.inlinePrefix), "sealed: saving keeps it as it is (never sealed again as plain text)")
            check(connectError(s).error != nil && rec.received.range(of: Data("enc:".utf8)) == nil, "sealed: it is never sent either")
        }
    }
}
