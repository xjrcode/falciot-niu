import Foundation
import Network
import Security

/// A blocking TCP connection with an optional TLS layer that can be started at any point
/// (from the start, or after a plain-text "switch to TLS" exchange as PostgreSQL, MySQL and
/// SQL Server do). Used from one background thread at a time.
///
/// Built on Network.framework, which adds TLS to an open connection only above a framer that
/// hasn't marked itself ready. So every connection is TCP plus `WireFramer`, and the first call
/// decides: `startTLS` puts TLS above the framer, anything else marks it ready as plain TCP. Either
/// way the framer then steps aside and the bytes go through the connection's send and receive.
/// With `connect(tlsLater: true)` the plain exchange before `startTLS` goes through the framer
/// itself, which Network.framework neither tells about the server hanging up nor slows down when
/// the reader falls behind: fine for those few bytes, not for a session (see `stayPlain`).
/// Bytes read from a server so far, for whoever shows progress while an answer arrives (read from another thread).
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int64 = 0
    func add(_ n: Int) { lock.lock(); count += Int64(n); lock.unlock() }
    var value: Int64 { lock.lock(); defer { lock.unlock() }; return count }
}

final class Socket {
    /// Counts what this socket reads (set by the driver that shows progress; nil: not counted).
    var counter: ByteCounter?
    let host: String
    let port: Int
    var timeout: TimeInterval
    /// A SOCKS5 proxy on 127.0.0.1 (`ssh -D`) to reach `host:port` through. The host goes to it as a name, so the
    /// SSH server resolves it; nothing about `host` is looked up on this Mac.
    let proxyPort: Int?
    private var readTimeout: TimeInterval
    private var connection: NWConnection?
    private var wire = Wire()
    private var buffer = [UInt8]()
    private var bufStart = 0
    private(set) var isTLS = false
    /// Through a proxy without `tlsLater`: the SOCKS exchange went through the framer, and the first read or write
    /// that isn't `startTLS` makes the rest plain TCP (as `undecided` does without a proxy).
    private var proxyUndecided = false

    init(host: String, port: Int, timeout: TimeInterval = 15, proxyPort: Int? = nil) {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.readTimeout = timeout
        self.proxyPort = proxyPort
    }

    deinit { close() }

    var isOpen: Bool { connection != nil }
    /// Only a failure known before submitting a query allows a transparent reconnect.
    var canSend: Bool { isOpen && !wire.hasFailed }

    /// `tlsLater`: the protocol talks in plain text before `startTLS` (PostgreSQL's SSLRequest,
    /// MySQL's SSL request, SQL Server's PRELOGIN).
    func connect(tlsLater: Bool = false) throws {
        close()
        guard port > 0, port < 65536, let p = NWEndpoint.Port(rawValue: UInt16(proxyPort ?? port)) else {
            throw DBError("Can't connect to \(host):\(port) (invalid port)")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = max(1, Int(timeout.rounded(.up)))
        let params = NWParameters(tls: nil, tcp: tcp)
        // Through a proxy the SOCKS exchange is plain text before anything else, as a `tlsLater` prelude.
        let w = Wire(prelude: tlsLater || proxyPort != nil)
        let framer = NWProtocolFramer.Options(definition: WireFramer.definition)
        framer[WireFramer.key] = w
        params.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        let c = NWConnection(host: NWEndpoint.Host(proxyPort == nil ? host : "127.0.0.1"), port: p, using: params)
        c.stateUpdateHandler = { w.update($0) }
        wire = w
        connection = c
        readTimeout = timeout
        c.start(queue: DispatchQueue(label: "Niu.Socket"))
        // The framer starts once TCP is connected.
        if let failure = w.waitStarted(until: Date().addingTimeInterval(timeout)) {
            close()
            if let proxyPort { throw DBError("Can't connect to the SSH tunnel on 127.0.0.1:\(proxyPort) (\(failure.reason))") }
            if case .error(.dns) = failure { throw DBError("Can't find the host \(host)") }
            throw DBError("Can't connect to \(host):\(port) (\(failure.reason))")
        }
        if proxyPort != nil {
            try socksConnect()
            proxyUndecided = !tlsLater
        }
    }

    /// Through a proxy: the reason the far end gave up on the connection, if it has said one (ssh's stderr: OpenSSH's
    /// `-D` sends no SOCKS reply at all when the SSH server can't connect, so the wait would last until the timeout).
    var proxyFailure: (() -> String?)?

    /// SOCKS5 (RFC 1928), no authentication, CONNECT with the host as a domain name (address type 3), so the
    /// proxy's far end resolves it. OpenSSH's `-D` replies once the SSH server has connected; when it can't, ssh
    /// only writes why on its stderr (`proxyFailure`).
    private func socksConnect() throws {
        let name = Array(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).utf8)
        let deadline = Date().addingTimeInterval(timeout)
        do {
            guard !name.isEmpty, name.count <= 255 else { throw DBError("the host name is empty or longer than 255 bytes") }
            try write([5, 1, 0])
            let greeting = try socksRead(2, until: deadline)
            guard greeting == [5, 0] else { throw DBError("the proxy wants an authentication it wasn't offered") }
            try write([5, 1, 0, 3, UInt8(name.count)] + name + [UInt8(port >> 8), UInt8(port & 0xff)])
            let head = try socksRead(4, until: deadline)
            guard head[0] == 5 else { throw DBError("the proxy answered something that isn't SOCKS5") }
            guard head[1] == 0 else { throw DBError(Self.socksReply(head[1])) }
            switch head[3] {
            case 1: _ = try socksRead(4 + 2, until: deadline)
            case 4: _ = try socksRead(16 + 2, until: deadline)
            case 3: _ = try socksRead(Int(try socksRead(1, until: deadline)[0]) + 2, until: deadline)
            default: throw DBError("the proxy answered an unknown address type")
            }
        } catch {
            close()
            throw DBError(String(format: L("Can't reach %@ through the SSH tunnel (%@)"), "\(host):\(port)", error.localizedDescription))
        }
    }

    /// Reads in short waits, asking `proxyFailure` between them (a read that times out leaves the connection usable).
    private func socksRead(_ count: Int, until deadline: Date) throws -> [UInt8] {
        let saved = readTimeout
        defer { readTimeout = saved }
        while true {
            readTimeout = max(0.05, min(0.2, deadline.timeIntervalSinceNow))
            do { return try readExactly(count) } catch let e as DBError where e.message == "The server didn't answer in time" {
                if let why = proxyFailure?() { throw DBError(why) }
                if Date() >= deadline { throw e }
            }
        }
    }

    private static func socksReply(_ code: UInt8) -> String {
        switch code {
        case 2: return "not allowed by the proxy"
        case 3: return "network unreachable"
        case 4: return "host unreachable"
        case 5: return "connection refused"
        case 6: return "timed out"
        default: return "SOCKS error \(code)"
        }
    }

    /// Longer waits for slow queries.
    func setReadTimeout(_ seconds: TimeInterval) { readTimeout = seconds }

    func close() {
        if let c = connection {
            connection = nil
            wire.closeHere()
            c.cancel()
        }
        buffer.removeAll(); bufStart = 0
        isTLS = false
        proxyUndecided = false
    }

    /// Goes on in plain text after a `connect(tlsLater: true)` exchange that ended without TLS.
    func stayPlain() throws {
        guard connection != nil, let framer = try wire.decide(.direct, tls: false) else { return }
        let w = wire
        framer.async {
            WireFramer.drain(framer, w)
            framer.markReady()
            framer.passThroughInput()
            framer.passThroughOutput()
        }
        if let failure = wire.waitReady(until: Date().addingTimeInterval(timeout)) {
            close()
            throw DBError("Connection lost (\(failure.reason))")
        }
    }

    // MARK: TLS

    /// Starts TLS on the open connection. `verify` false accepts any certificate
    /// (self-signed servers, Docker images...); true is `TLSTrust()` (this Mac's roots, host name checked); `trust`
    /// says how to check when given. The name checked and sent (SNI) is `serverName`, else `host` (the real host
    /// even through a proxy). `framing` is for protocols that carry the handshake inside their own packets (SQL
    /// Server); TLS then stays at 1.2, as they expect. A failed handshake throws `TLSHandshakeError`.
    func startTLS(serverName: String? = nil, verify: Bool = false, trust: TLSTrust? = nil, framing: TLSFraming? = nil) throws {
        guard connection != nil else { throw DBError("Not connected") }
        proxyUndecided = false
        let framer: NWProtocolFramer.Instance
        do {
            guard bufStart == buffer.count, let f = try wire.decide(framing == nil ? .direct : .handshake, tls: true, framing: framing) else {
                throw DBError("The server sent unencrypted data before TLS started")
            }
            framer = f
        } catch {
            close()
            throw error
        }
        let name = serverName ?? host
        let options = Self.tlsOptions(name, trust: trust ?? (verify ? TLSTrust() : nil), legacy: framing != nil, wire: wire)
        let w = wire
        framer.async {
            if WireFramer.drain(framer, w) { framer.markFailed(error: .posix(.EBADMSG)); return }
            do { try framer.prependApplicationProtocol(options: options) } catch {
                framer.markFailed(error: .posix(.EPROTO))
                return
            }
            framer.markReady()
            if framing == nil { framer.passThroughInput(); framer.passThroughOutput() }
        }
        if let failure = wire.waitReady(until: Date().addingTimeInterval(timeout)) {
            let injected = wire.hasInput
            let refused = wire.certificateProblem
            close()
            if injected { throw DBError("The server sent unencrypted data before TLS started") }
            throw TLSHandshakeError(host: name, reason: refused.map { .certificate($0) } ?? failure.handshakeReason)
        }
        isTLS = true
    }

    private static func tlsOptions(_ name: String, trust: TLSTrust?, legacy: Bool, wire: Wire) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let sec = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        if legacy {
            sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
            sec_protocol_options_set_tls_resumption_enabled(sec, false)
        }
        sec_protocol_options_set_tls_server_name(sec, name)
        if let trust {
            // Our own check (see TLSTrust), so a refusal says which check failed.
            sec_protocol_options_set_verify_block(sec, { _, secTrust, complete in
                let problem = trust.evaluate(sec_trust_copy_ref(secTrust).takeRetainedValue(), host: name)
                if let problem { wire.refuse(problem) }
                complete(problem == nil)
            }, .global())
        } else {
            sec_protocol_options_set_verify_block(sec, { _, _, complete in complete(true) }, .global())
        }
        return options
    }

    // MARK: public IO

    func write(_ data: Data) throws {
        guard let c = connection else { throw DBError("Connection lost while sending (not connected)") }
        try decidePlain()
        try wire.write(data, on: c, until: Date().addingTimeInterval(timeout))
    }

    func write(_ bytes: [UInt8]) throws { try write(Data(bytes)) }

    /// The first read or write without `startTLS` (and without `tlsLater`) makes it plain TCP.
    private func decidePlain() throws {
        if wire.isUndecided {
            try stayPlain()
        } else if proxyUndecided {
            proxyUndecided = false
            try stayPlain()
        }
    }

    private func fill() throws {
        try decidePlain()
        if bufStart > 0 && bufStart == buffer.count { buffer.removeAll(keepingCapacity: true); bufStart = 0 }
        let chunk = try wire.take(from: connection, until: Date().addingTimeInterval(readTimeout))
        counter?.add(chunk.count)
        buffer.append(contentsOf: chunk)
    }

    func readExactly(_ count: Int) throws -> [UInt8] {
        if count == 0 { return [] }
        while buffer.count - bufStart < count { try fill() }
        let out = Array(buffer[bufStart..<(bufStart + count)])
        bufStart += count
        if bufStart > 1 << 20 { buffer.removeFirst(bufStart); bufStart = 0 }
        return out
    }

    func readByte() throws -> UInt8 { try readExactly(1)[0] }

    /// Reads up to a CRLF line ending (used by Redis), without the CRLF.
    func readLine() throws -> [UInt8] {
        var scanFrom = bufStart
        while true {
            var i = scanFrom
            while i + 1 < buffer.count {
                if buffer[i] == 13 && buffer[i + 1] == 10 {
                    let line = Array(buffer[bufStart..<i])
                    bufStart = i + 2
                    return line
                }
                i += 1
            }
            let consumedBefore = bufStart
            scanFrom = max(bufStart, buffer.count - 1)
            try fill()
            // fill() may compact the buffer; keep the scan position relative to the data.
            if bufStart != consumedBefore { scanFrom = bufStart }
        }
    }

    /// Reads past TLS: SQL Server's login-only encryption, once the login has gone out.
    func readPlain(_ count: Int) throws -> [UInt8] { try readExactly(count) }

    /// Writes past TLS, straight to TCP: SQL Server's login-only encryption, once the login has gone out.
    func writePlain(_ data: Data) throws {
        guard let c = connection else { throw DBError("Connection lost while sending (not connected)") }
        try decidePlain()
        try wire.writePlain(data, on: c, until: Date().addingTimeInterval(timeout))
    }
}

/// How a protocol carries the TLS handshake inside its own packets (SQL Server's PRELOGIN): each
/// packet is a `headerLength`-byte header, from which `packetLength` reads the whole packet's
/// length, then records; `wrap` turns one flight of records into the packets to send.
/// `plainAfterFirstWrite` is SQL Server's login-only encryption: TLS covers the first write after
/// the handshake (the login), then both sides go back to plain text on the same connection.
struct TLSFraming: Sendable {
    let headerLength: Int
    let packetLength: @Sendable ([UInt8]) -> Int
    let wrap: @Sendable ([UInt8]) -> [UInt8]
    var plainAfterFirstWrite = false
}

private enum Failure {
    case error(NWError), closedByServer, closedHere, timedOut

    var reason: String {
        switch self {
        case .error(.posix(let code)): return String(cString: strerror(code.rawValue))
        case .error(.dns(let code)): return "DNS error \(code)"
        case .error(.tls(let status)): return "TLS error \(status)"
        case .error(let e): return e.debugDescription
        case .closedByServer: return "the server closed the connection"
        case .closedHere: return "the connection is closed"
        case .timedOut: return "timed out"
        }
    }

    /// What a failed handshake was, when our own certificate check didn't refuse (that is said before this).
    var handshakeReason: TLSHandshakeError.Reason {
        switch self {
        case .error(.tls(let status)):
            switch status {
            case errSSLPeerProtocolVersion: return .proto("\(status), no TLS 1.2 or newer")
            case errSSLBadCert, errSSLXCertChainInvalid, errSSLUnknownRootCert, errSSLNoRootCert, errSSLPeerUnknownCA, errSecNotTrusted:
                return .certificate(.issuer)
            case errSSLCertExpired: return .certificate(.expired)
            case errSSLCertNotYetValid: return .certificate(.notYetValid)
            case errSSLHostNameMismatch: return .certificate(.name(certificateNames: [], host: "?"))
            case errSSLClosedGraceful, errSSLClosedAbort, errSSLClosedNoNotify: return .closed("TLS \(status)")
            default: return .proto("\(status)")
            }
        case .timedOut: return .timedOut
        default: return .closed(reason)
        }
    }

    var readMessage: String {
        switch self {
        case .closedByServer: return "The server closed the connection"
        case .error(.tls(let status)) where [errSSLClosedGraceful, errSSLClosedAbort, errSSLClosedNoNotify].contains(status):
            return "The server closed the connection"
        case .error(.tls(let status)): return "TLS read failed (\(status))"
        default: return "Connection lost (\(reason))"
        }
    }
}

/// What the caller's thread, the connection's queue and the framer share; `cond` guards every var.
private final class Wire: @unchecked Sendable {
    /// undecided: nothing sent yet. prelude: plain text through the framer (`tlsLater`).
    /// direct: through the connection, the framer passing everything (plain TCP or TLS).
    /// handshake: the framer (un)wraps TLS records in the protocol's packets. kept: TLS done,
    /// the framer still in the path for `plainAfterFirstWrite`. bypass: after that write, the
    /// input is plain again and comes through the framer.
    enum Mode { case undecided, prelude, direct, handshake, kept, bypass }

    let cond = NSCondition()
    private var mode: Mode
    private var framer: NWProtocolFramer.Instance?
    private var framing: TLSFraming?
    private var inbox = [UInt8]()
    private var receiving = false
    private var ready = false
    private var failure: Failure?
    private var outgoing = [UInt8]()
    private var flushPending = false
    private var issued = 0, done = 0
    /// Why our certificate check refused the server's (set from the TLS verify block).
    private var refused: TLSTrust.Problem?

    init(prelude: Bool = false) { mode = prelude ? .prelude : .undecided }

    func refuse(_ p: TLSTrust.Problem) { locked { refused = p } }
    var certificateProblem: TLSTrust.Problem? { locked { refused } }

    func locked<T>(_ body: () throws -> T) rethrows -> T { cond.lock(); defer { cond.unlock() }; return try body() }

    var currentMode: Mode { locked { mode } }
    var isUndecided: Bool { locked { mode == .undecided } }
    var hasInput: Bool { locked { !inbox.isEmpty } }
    var hasFailed: Bool { locked { failure != nil } }
    var handshakeFraming: TLSFraming? { locked { framing } }

    // MARK: connection and framer events

    func update(_ state: NWConnection.State) {
        locked {
            switch state {
            case .ready:
                ready = true
                if mode == .handshake {
                    if framing?.plainAfterFirstWrite == true { mode = .kept } else {
                        mode = .direct
                        if let f = framer { f.async { f.passThroughInput(); f.passThroughOutput() } }
                    }
                }
            // TLS and connect errors come as "waiting"; a blocking caller can't wait for a better network.
            case .waiting(let e), .failed(let e): failure = failure ?? .error(e)
            case .cancelled: failure = failure ?? .closedHere
            default: break
            }
            cond.broadcast()
        }
    }

    func framerStarted(_ f: NWProtocolFramer.Instance) { locked { framer = f; cond.broadcast() } }

    func closeHere() { locked { failure = failure ?? .closedHere; framer = nil; cond.broadcast() } }

    func accept(_ bytes: [UInt8]) { locked { inbox.append(contentsOf: bytes); cond.broadcast() } }

    /// Called by the framer as TLS writes: after the first write, the input is plain again.
    func wroteThroughTLS() { locked { if mode == .kept { mode = .bypass } } }

    func queueOutgoing(_ bytes: UnsafeMutableRawBufferPointer) -> Bool {
        locked {
            outgoing.append(contentsOf: bytes)
            defer { flushPending = true }
            return !flushPending
        }
    }

    func takeOutgoing() -> [UInt8] { locked { defer { outgoing.removeAll(); flushPending = false }; return outgoing } }

    // MARK: caller side

    func waitStarted(until deadline: Date) -> Failure? {
        locked {
            while framer == nil && failure == nil { if !cond.wait(until: deadline) { break } }
            return framer != nil && failure == nil ? nil : failure ?? .timedOut
        }
    }

    /// Leaves `undecided` or `prelude` for `next`. Nil if that's done already and it isn't for TLS.
    func decide(_ next: Mode, tls: Bool, framing f: TLSFraming? = nil) throws -> NWProtocolFramer.Instance? {
        try locked {
            if let failure { throw DBError(failure.readMessage) }
            guard mode == .undecided || mode == .prelude, let framer else {
                if tls { throw DBError("TLS can only start before any other data") }
                return nil
            }
            // Plain bytes after the "go ahead" and before the handshake can only be an injection.
            if tls && !inbox.isEmpty { throw DBError("The server sent unencrypted data before TLS started") }
            mode = next
            framing = f
            return framer
        }
    }

    func waitReady(until deadline: Date) -> Failure? {
        locked {
            while !ready && failure == nil { if !cond.wait(until: deadline) { break } }
            return ready && failure == nil ? nil : failure ?? .timedOut
        }
    }

    func take(from c: NWConnection?, until deadline: Date) throws -> [UInt8] {
        cond.lock()
        while inbox.isEmpty {
            if let f = failure { cond.unlock(); throw DBError(f.readMessage, connectionLost: true) }
            if let c, !receiving, mode == .direct || mode == .kept {
                receiving = true
                cond.unlock()
                c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, end, error in
                    self.received(data, end, error)
                }
                cond.lock()
                continue
            }
            if !cond.wait(until: deadline) && inbox.isEmpty && failure == nil {
                cond.unlock()
                throw DBError("The server didn't answer in time")
            }
        }
        let out = inbox
        inbox.removeAll()
        cond.unlock()
        return out
    }

    private func received(_ data: Data?, _ end: Bool, _ error: NWError?) {
        locked {
            receiving = false
            if let data { inbox.append(contentsOf: data) }
            if let error { failure = failure ?? .error(error) } else if end { failure = failure ?? .closedByServer }
            cond.broadcast()
        }
    }

    func write(_ data: Data, on c: NWConnection, until deadline: Date) throws {
        if currentMode == .prelude { return try writeThroughFramer(data, until: deadline) }
        let ticket = try issue()
        c.send(content: data, completion: .contentProcessed { error in
            self.locked {
                self.done += 1
                if let error { self.failure = self.failure ?? .error(error) }
                self.cond.broadcast()
            }
        })
        try waitWritten(ticket, until: deadline)
    }

    func writePlain(_ data: Data, on c: NWConnection, until deadline: Date) throws {
        let pastTLS = locked { mode == .kept || mode == .bypass }
        try pastTLS ? writeThroughFramer(data, until: deadline) : write(data, on: c, until: deadline)
    }

    func writeThroughFramer(_ data: Data, until deadline: Date) throws {
        let ticket = try issue()
        guard let f = locked({ framer }) else { throw DBError("Connection lost while sending (not connected)") }
        f.async {
            f.writeOutput(data: data)
            self.locked { self.done += 1; self.cond.broadcast() }
        }
        try waitWritten(ticket, until: deadline)
    }

    private func issue() throws -> Int {
        try locked {
            if let f = failure { throw DBError("Connection lost while sending (\(f.reason))", connectionLost: true) }
            issued += 1
            return issued
        }
    }

    private func waitWritten(_ ticket: Int, until deadline: Date) throws {
        try locked {
            while done < ticket && failure == nil {
                if !cond.wait(until: deadline) && done < ticket { throw DBError("Connection lost while sending (timed out)") }
            }
            if done < ticket, let f = failure { throw DBError("Connection lost while sending (\(f.reason))", connectionLost: true) }
        }
    }
}

/// Sits right above TCP. Plain text before TLS goes through it (`tlsLater`); with TLS above, it
/// steps aside, except for SQL Server: it (un)wraps the handshake records in the protocol's
/// packets and, for login-only encryption, stays to hand over the plain input that follows.
private final class WireFramer: NWProtocolFramerImplementation {
    static let label = "Niu"
    static let definition = NWProtocolFramer.Definition(implementation: WireFramer.self)
    static let key = "wire"
    private let wire: Wire

    init(framer: NWProtocolFramer.Instance) { wire = framer.options[Self.key] as? Wire ?? Wire() }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        wire.framerStarted(framer)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        Self.pump(framer, wire)
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        guard wire.currentMode == .handshake, let framing = wire.handshakeFraming else {
            try? framer.writeOutputNoCopy(length: messageLength)
            wire.wroteThroughTLS()
            return
        }
        var first = false
        _ = framer.parseOutput(minimumIncompleteLength: messageLength, maximumLength: messageLength) { buf, _ in
            guard let buf else { return 0 }
            first = wire.queueOutgoing(buf)
            return buf.count
        }
        // TLS writes a flight of records in one go: send it whole, as one message, once it's all here.
        if first {
            let wire = self.wire
            framer.async {
                let out = wire.takeOutgoing()
                if !out.isEmpty { framer.writeOutput(data: framing.wrap(out)) }
            }
        }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}

    /// Moves what the framer holds into `Wire` before it steps aside: Network.framework drops
    /// input that arrived before pass-through. True if there was any.
    @discardableResult
    static func drain(_ framer: NWProtocolFramer.Instance, _ wire: Wire) -> Bool {
        var any = false
        while true {
            var chunk: [UInt8]?
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { buf, _ in
                guard let buf, !buf.isEmpty else { return 0 }
                chunk = Array(buf)
                return buf.count
            }
            guard let chunk else { return any }
            wire.accept(chunk)
            any = true
        }
    }

    static func pump(_ framer: NWProtocolFramer.Instance, _ wire: Wire) {
        while true {
            switch wire.currentMode {
            case .prelude, .bypass:
                var chunk: [UInt8]?
                _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { buf, _ in
                    guard let buf, !buf.isEmpty else { return 0 }
                    chunk = Array(buf)
                    return buf.count
                }
                guard let chunk else { return }
                wire.accept(chunk)
            case .handshake:
                guard let framing = wire.handshakeFraming else { return }
                var header: [UInt8]?
                _ = framer.parseInput(minimumIncompleteLength: framing.headerLength, maximumLength: framing.headerLength) { buf, _ in
                    guard let buf, buf.count >= framing.headerLength else { return 0 }
                    header = Array(buf.prefix(framing.headerLength))
                    return framing.headerLength
                }
                guard let header else { return }
                let body = framing.packetLength(header) - framing.headerLength
                if body < 0 { framer.markFailed(error: .posix(.EBADMSG)); return }
                if body > 0 && !framer.deliverInputNoCopy(length: body, message: NWProtocolFramer.Message(instance: framer), isComplete: false) { return }
            case .kept:
                var available = 0
                _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { buf, _ in
                    available = buf?.count ?? 0
                    return 0
                }
                if available == 0 { return }
                if !framer.deliverInputNoCopy(length: available, message: NWProtocolFramer.Message(instance: framer), isComplete: false) { return }
            case .undecided, .direct:
                return
            }
        }
    }
}

// MARK: - Byte helpers shared by the wire protocols

struct ByteWriter {
    var bytes = [UInt8]()
    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16le(_ v: UInt16) { bytes.append(UInt8(v & 0xff)); bytes.append(UInt8(v >> 8)) }
    mutating func u16be(_ v: UInt16) { bytes.append(UInt8(v >> 8)); bytes.append(UInt8(v & 0xff)) }
    mutating func u32le(_ v: UInt32) { for i in 0..<4 { bytes.append(UInt8((v >> (8 * UInt32(i))) & 0xff)) } }
    mutating func u32be(_ v: UInt32) { for i in (0..<4).reversed() { bytes.append(UInt8((v >> (8 * UInt32(i))) & 0xff)) } }
    mutating func u64le(_ v: UInt64) { for i in 0..<8 { bytes.append(UInt8((v >> (8 * UInt64(i))) & 0xff)) } }
    mutating func i32le(_ v: Int32) { u32le(UInt32(bitPattern: v)) }
    mutating func i32be(_ v: Int32) { u32be(UInt32(bitPattern: v)) }
    mutating func i64le(_ v: Int64) { u64le(UInt64(bitPattern: v)) }
    mutating func append(_ b: [UInt8]) { bytes.append(contentsOf: b) }
    mutating func append(_ d: Data) { bytes.append(contentsOf: d) }
    mutating func cstring(_ s: String) { bytes.append(contentsOf: Array(s.utf8)); bytes.append(0) }
}

struct ByteReader {
    let bytes: [UInt8]
    var pos = 0
    init(_ b: [UInt8]) { bytes = b }
    var remaining: Int { bytes.count - pos }
    var atEnd: Bool { pos >= bytes.count }

    mutating func u8() throws -> UInt8 {
        guard pos < bytes.count else { throw DBError("Unexpected end of data from the server") }
        defer { pos += 1 }
        return bytes[pos]
    }
    mutating func take(_ n: Int) throws -> [UInt8] {
        guard n >= 0, pos + n <= bytes.count else { throw DBError("Unexpected end of data from the server") }
        defer { pos += n }
        return Array(bytes[pos..<(pos + n)])
    }
    /// The next `n` bytes as text (UTF-8), read in place.
    mutating func string(_ n: Int) throws -> String {
        try need(n)
        defer { pos += n }
        return String(decoding: bytes[pos..<(pos + n)], as: UTF8.self)
    }
    // The numbers are read in place: a copy of their bytes for each (as `take` makes) was most of the time a wire
    // driver spent on a row.
    private func need(_ n: Int) throws {
        guard n >= 0, pos + n <= bytes.count else { throw DBError("Unexpected end of data from the server") }
    }
    mutating func skip(_ n: Int) throws { try need(n); pos += n }
    mutating func u16le() throws -> UInt16 { try need(2); defer { pos += 2 }; return UInt16(bytes[pos]) | UInt16(bytes[pos + 1]) << 8 }
    mutating func u16be() throws -> UInt16 { try need(2); defer { pos += 2 }; return UInt16(bytes[pos]) << 8 | UInt16(bytes[pos + 1]) }
    mutating func u32le() throws -> UInt32 {
        try need(4); defer { pos += 4 }
        return UInt32(bytes[pos]) | UInt32(bytes[pos + 1]) << 8 | UInt32(bytes[pos + 2]) << 16 | UInt32(bytes[pos + 3]) << 24
    }
    mutating func u32be() throws -> UInt32 {
        try need(4); defer { pos += 4 }
        return UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3])
    }
    mutating func u64le() throws -> UInt64 {
        try need(8); defer { pos += 8 }
        var v: UInt64 = 0
        for k in 0..<8 { v |= UInt64(bytes[pos + k]) << (8 * UInt64(k)) }
        return v
    }
    mutating func i16be() throws -> Int16 { Int16(bitPattern: try u16be()) }
    mutating func i32be() throws -> Int32 { Int32(bitPattern: try u32be()) }
    mutating func i32le() throws -> Int32 { Int32(bitPattern: try u32le()) }
    mutating func i64le() throws -> Int64 { Int64(bitPattern: try u64le()) }
    mutating func cstring() throws -> String {
        var end = pos
        while end < bytes.count && bytes[end] != 0 { end += 1 }
        guard end < bytes.count else { throw DBError("Unterminated string from the server") }
        let s = String(decoding: bytes[pos..<end], as: UTF8.self)
        pos = end + 1
        return s
    }
    mutating func rest() -> [UInt8] { defer { pos = bytes.count }; return Array(bytes[pos...]) }
}

extension Array where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
