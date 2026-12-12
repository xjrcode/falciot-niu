import Foundation
import Network

// Minimal HTTP/1.1 for the local MCP server: one request per connection (`Connection: close`), no chunked bodies.
// Enough for JSON-RPC calls from a local client.

struct MCPHTTPRequest {
    var method = ""
    var path = ""
    /// Lower-cased names.
    var headers: [String: String] = [:]
    var body = Data()
}

struct MCPHTTPReply {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    static func json(_ value: Any, status: Int = 200) -> MCPHTTPReply {
        let d = (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return MCPHTTPReply(status: status, headers: ["Content-Type": "application/json"], body: d)
    }

    var data: Data {
        let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                      405: "Method Not Allowed", 413: "Payload Too Large", 503: "Service Unavailable"][status] ?? "Error"
        var h = headers
        h["Content-Length"] = String(body.count)
        h["Connection"] = "close"
        let head = "HTTP/1.1 \(status) \(reason)\r\n" + h.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
        return Data(head.utf8) + body
    }
}

/// Who may talk to the server, decided before any JSON is read. Pure, so the self-test can check every case.
enum MCPGate {
    /// nil: let the request through. Otherwise the answer to send instead.
    static func check(method: String, path: String, headers: [String: String], port: Int, token: String) -> MCPHTTPReply? {
        guard path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) == "/mcp" else {
            return MCPHTTPReply(status: 404)
        }
        // DNS rebinding: a page on evil.example resolving to 127.0.0.1 still sends its own Host.
        let local = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard local.contains((headers["host"] ?? "").lowercased()) else { return MCPHTTPReply(status: 403) }
        // A browser page always says where it comes from; only this server's own origin is accepted.
        if let o = headers["origin"], !local.contains(where: { o.lowercased() == "http://" + $0 }) { return MCPHTTPReply(status: 403) }
        guard !token.isEmpty, sameBytes(headers["authorization"] ?? "", "Bearer " + token) else {
            return MCPHTTPReply(status: 401, headers: ["WWW-Authenticate": "Bearer"])
        }
        // No SSE stream is offered: GET (and anything else) is not allowed.
        guard method == "POST" else { return MCPHTTPReply(status: 405, headers: ["Allow": "POST"]) }
        return nil
    }

    /// Comparison whose time does not depend on where the strings differ.
    static func sameBytes(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff = UInt8(x.count == y.count ? 0 : 1)
        for i in 0..<max(x.count, y.count) { diff |= (i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0) }
        return diff == 0
    }
}

/// One client connection: reads one request, answers it, closes.
///
/// `@unchecked Sendable` is sound by queue confinement: the mutable state (`buffer`, `task`) is only touched on
/// `queue`. NWConnection delivers its receive and state callbacks on the queue given to `start(queue:)`, which is
/// `queue`, and the request Task hops back to `queue` before replying. `conn`, `queue` and `handler` never change and
/// are safe to use from any thread (`handler` is @Sendable).
final class MCPHTTPConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let queue: DispatchQueue
    private let handler: @Sendable (MCPHTTPRequest) async -> MCPHTTPReply
    /// Checked as soon as the headers are in, before any of the body is read: a request without the token is answered
    /// (and the connection closed) after at most `maxHeaderBytes`, never after a body of up to `maxBytes`.
    private let gate: (@Sendable (MCPHTTPRequest) -> MCPHTTPReply?)?
    private var gated = false
    private var buffer = Data()
    /// The request being answered; cancelled when the connection ends first (the client went away).
    private var task: Task<Void, Never>?
    static let maxBytes = 16 * 1024 * 1024
    /// The most read before the end of the headers; past it the request is refused.
    static let maxHeaderBytes = 64 * 1024

    init(_ c: NWConnection, queue: DispatchQueue, gate: (@Sendable (MCPHTTPRequest) -> MCPHTTPReply?)? = nil,
         handler: @escaping @Sendable (MCPHTTPRequest) async -> MCPHTTPReply) {
        conn = c; self.queue = queue; self.gate = gate; self.handler = handler
    }

    func start() {
        conn.stateUpdateHandler = { [self] state in
            switch state {
            case .failed: conn.cancel()
            case .cancelled:
                task?.cancel(); task = nil
                conn.stateUpdateHandler = nil   // the handler holds `self`: let both go
            default: break
            }
        }
        conn.start(queue: queue)
        read()
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, done, error in
            if let data { buffer.append(data) }
            if !gated, let head = Self.head(buffer) {
                gated = true
                if let refused = gate?(head) { return reply(refused) }
            }
            if buffer.count > Self.maxBytes { return reply(MCPHTTPReply(status: 413)) }
            switch Self.parse(buffer) {
            case .request(let r):
                let handler = self.handler
                task = Task { [self] in
                    let out = await handler(r)
                    self.queue.async { self.reply(out) }
                }
                watchForHangUp()
            case .invalid: reply(MCPHTTPReply(status: 400))
            case .incomplete:
                if done || error != nil { conn.cancel() } else { read() }
            }
        }
    }

    /// While the request runs, notices the client closing its end (or the connection failing) and cancels the
    /// request's Task. A client that only half-closes (shuts down writing but still reads) is treated as gone too;
    /// MCP clients keep the connection open until the answer arrives. Cancelling stops what has not started yet
    /// (further calls of a batch, a tool still waiting for its connection to open); a query already running on a
    /// session queue finishes, and its answer is dropped.
    private func watchForHangUp() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, done, error in
            if done || error != nil { task?.cancel(); return }
            if data != nil { watchForHangUp() }   // bytes after the request: ignored, keep watching
        }
    }

    private func reply(_ r: MCPHTTPReply) {
        conn.send(content: r.data, completion: .contentProcessed { [conn] _ in conn.cancel() })
    }

    enum Parsed { case incomplete, invalid, request(MCPHTTPRequest) }

    /// The request line and headers alone (no body), once they have all arrived and read correctly.
    static func head(_ buffer: Data) -> MCPHTTPRequest? {
        guard let split = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var headOnly = Data(buffer[buffer.startIndex..<split.upperBound])
        // Parsed as a request without a body: its Content-Length is checked later, with the body.
        guard let text = String(data: headOnly, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n").filter { !$0.lowercased().hasPrefix("content-length:") }
        headOnly = Data(lines.joined(separator: "\r\n").utf8)
        if case .request(let r) = parse(headOnly) { return r }
        return nil
    }

    static func parse(_ buffer: Data) -> Parsed {
        guard let split = buffer.range(of: Data("\r\n\r\n".utf8)) else { return buffer.count > maxHeaderBytes ? .invalid : .incomplete }
        guard let head = String(data: buffer[buffer.startIndex..<split.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { return .invalid }
        var req = MCPHTTPRequest(method: String(first[0]).uppercased(), path: String(first[1]))
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { return .invalid }
            let name = l[..<c].trimmingCharacters(in: .whitespaces).lowercased()
            // Two Host or Authorization headers: refuse rather than pick one.
            if req.headers[name] != nil, ["host", "origin", "authorization", "content-length"].contains(name) { return .invalid }
            req.headers[name] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        if req.headers["transfer-encoding"] != nil { return .invalid }
        let length = Int(req.headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= maxBytes else { return .invalid }
        let have = buffer.distance(from: split.upperBound, to: buffer.endIndex)
        guard have >= length else { return .incomplete }
        req.body = Data(buffer[split.upperBound..<buffer.index(split.upperBound, offsetBy: length)])
        return .request(req)
    }
}
