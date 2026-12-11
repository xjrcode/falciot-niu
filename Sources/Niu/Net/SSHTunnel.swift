import Foundation
import Darwin

/// A local port forward made by the system's own `/usr/bin/ssh`, run as a child process:
///
///     ssh -N -L 127.0.0.1:<local port>:<db host>:<db port> [-l user] [-p port] -- <ssh host>
///
/// Using the real ssh (instead of an SSH library) means the person's `~/.ssh/config` (aliases,
/// ProxyJump, IdentityFile, UseKeychain...), their agent, their known_hosts and their keys work
/// exactly as they do in Terminal.
///
/// Process layout, so ssh never outlives the app, even if the app crashes or is killed:
///
///     Niu (app) ── Niu --ssh-supervise <app pid> -- /usr/bin/ssh ... ── ssh
///
/// The supervisor is this same binary started with a hidden flag (see `runHiddenMode`). It watches
/// the app's pid with kqueue (`EVFILT_PROC`/`NOTE_EXIT`), which the kernel fires however the app
/// ends (quit, crash, SIGKILL), and then terminates ssh. Closing the session sends SIGTERM to the
/// supervisor, which passes it on to ssh. Only a SIGKILL of the supervisor itself would leave ssh
/// behind.
///
/// Blocking: `start` waits for the tunnel; call it from a background queue.
final class SSHTunnel: @unchecked Sendable {   // mutable state (process, stderr text and generation) is under `lock`
    struct Settings: Equatable {
        var sshHost: String
        var sshPort: Int = 22
        var sshUser: String = ""
        /// Empty: no password; with no passphrase either, ssh runs in BatchMode (agent and keys only).
        var password: String = ""
        /// For a private key protected by a passphrase; typed when ssh needed it, never saved.
        var passphrase: String = ""
        /// Raw value from the connection; resolved with `resolveKeyPath`.
        var keyPath: String = ""
        var useKey: Bool = false
        var targetHost: String
        var targetPort: Int
        var localPort: Int
        /// `-D 127.0.0.1:<port>`: a SOCKS5 proxy in the same ssh (MongoDB). A host named in a SOCKS request is
        /// resolved and reached by the SSH server, so the driver reaches every replica-set member by its own name.
        var socksPort: Int? = nil
        /// `-o UserKnownHostsFile=`: from `NIU_SSH_KNOWN_HOSTS` (tests), otherwise ssh's default.
        var knownHostsFile: String? = ProcessInfo.processInfo.environment["NIU_SSH_KNOWN_HOSTS"].flatMap { $0.isEmpty ? nil : $0 }
        /// `-F`: from `NIU_SSH_CONFIG` (tests), otherwise the person's own ssh config.
        var configFile: String? = ProcessInfo.processInfo.environment["NIU_SSH_CONFIG"].flatMap { $0.isEmpty ? nil : $0 }
    }

    static let sshPath = "/usr/bin/ssh"
    /// Environment variable that carries the password to the askpass helper (see `childEnvironment`).
    static let askpassSecretVar = "NIU_SSH_ASKPASS_SECRET"
    /// The key passphrase, for "Enter passphrase for key" prompts only.
    static let askpassPassphraseVar = "NIU_SSH_ASKPASS_PASSPHRASE"
    /// `user@host` of the SSH server: the password answers only prompts for it (never a ProxyJump hop's).
    static let askpassAccountVar = "NIU_SSH_ASKPASS_ACCOUNT"
    static let superviseFlag = "--ssh-supervise"

    let settings: Settings
    var localPort: Int { settings.localPort }

    private let lock = NSLock()
    private var process: Process?
    private var stderrText = ""
    /// Which run `stderrText` belongs to. Each `start` bumps it; a reader left over from an earlier run (ssh's
    /// stderr can still be draining after a restart) carries its own number and is ignored. Both under `lock`.
    private var stderrGeneration = 0

    init(settings: Settings) {
        self.settings = settings
    }

    deinit { stop(wait: false) }

    /// True while the supervisor (and so ssh) runs.
    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return process?.isRunning == true
    }

    /// Pid of the supervisor process (ssh is its only child); nil when not running.
    var supervisorPid: pid_t? {
        lock.lock(); defer { lock.unlock() }
        guard let p = process, p.isRunning else { return nil }
        return p.processIdentifier
    }

    // MARK: arguments

    /// The SSH host, trimmed, once the fields that reach ssh's command line are known to be safe there.
    static func validated(_ s: Settings) throws -> String {
        func bad(_ v: String) -> Bool {
            v.hasPrefix("-") || v.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
        }
        let host = s.sshHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { throw DBError("SSH tunnel: the SSH host is empty") }
        guard !bad(host) else { throw DBError("SSH tunnel: the SSH host \"\(host)\" isn't valid") }
        guard !bad(s.sshUser) else { throw DBError("SSH tunnel: the SSH user \"\(s.sshUser)\" isn't valid") }
        guard !bad(s.targetHost), !s.targetHost.isEmpty else { throw DBError("SSH tunnel: the database host \"\(s.targetHost)\" isn't valid") }
        guard (1...65535).contains(s.localPort), (1...65535).contains(s.targetPort), s.socksPort.map({ (1...65535).contains($0) && $0 != s.localPort }) ?? true else {
            throw DBError("SSH tunnel: invalid port")
        }
        return host
    }

    /// The ssh command line (without the ssh path). Pure: tested by the self-test. `effective` is what `ssh -G`
    /// says for the host; only its StrictHostKeyChecking is used here (nil: as if the config left it at `ask`).
    static func arguments(_ s: Settings, keyFile: String?, effective: SSHConfigFile.Effective? = nil) throws -> [String] {
        let host = try validated(s)

        // An IPv6 literal must be bracketed inside the -L spec.
        let target = s.targetHost.contains(":") && !s.targetHost.hasPrefix("[") ? "[\(s.targetHost)]" : s.targetHost
        var a = ["-N",
                 "-L", "127.0.0.1:\(s.localPort):\(target):\(s.targetPort)"]
        // Dynamic forward: the same kind of channel as -L (direct-tcpip), so it asks nothing more of the server.
        if let socks = s.socksPort { a += ["-D", "127.0.0.1:\(socks)"] }
        a += [// Fail at once (instead of running without the forward) if a local port can't be bound.
              "-o", "ExitOnForwardFailure=yes",
              // Notice a dead server; ssh exits after ServerAliveCountMax (default 3) missed answers.
              "-o", "ServerAliveInterval=30",
              "-o", "ConnectTimeout=15",
              // Always a connection of our own: reusing a ControlMaster from the person's config
              // would hand the forward to a process we don't own (it would outlive the session).
              "-o", "ControlMaster=no",
              "-o", "ControlPath=none"]
        // The first connection to a host that isn't in known_hosts yet is accepted and recorded (nobody can answer
        // the yes/no question here); a host whose key CHANGED since it was recorded is refused, as in Terminal. Only
        // when the config leaves it at ssh's `ask`: a `yes`, `no` or `accept-new` the person set for the host stays.
        if (effective?.strictHostKeyChecking ?? "ask") == "ask" { a += ["-o", "StrictHostKeyChecking=accept-new"] }
        if s.password.isEmpty && s.passphrase.isEmpty {
            // No one can type anything: never prompt, fail instead.
            a += ["-o", "BatchMode=yes"]
        } else {
            // The password and the passphrase go through SSH_ASKPASS; a wrong one fails after one try, not three.
            a += ["-o", "NumberOfPasswordPrompts=1"]
            if keyFile == nil && !s.password.isEmpty {
                // A password was given and no key: try it first. Otherwise ssh offers every key in the
                // agent first and servers stop at MaxAuthTries ("Too many authentication failures")
                // before the password is tried. Only the order changes: every method stays allowed, and
                // servers that need a key AND a password still get both (ssh picks among the methods
                // the server says can continue).
                a += ["-o", "PreferredAuthentications=password,keyboard-interactive,publickey,gssapi-with-mic,hostbased"]
            }
        }
        if let k = keyFile {
            // Only this key (and the agent's copy of it): with many keys in the agent the server
            // may otherwise give up ("Too many authentication failures") before reaching it.
            a += ["-i", k, "-o", "IdentitiesOnly=yes"]
        }
        if let kh = s.knownHostsFile { a += ["-o", "UserKnownHostsFile=\(kh)"] }
        if let cf = s.configFile { a = ["-F", cf] + a }
        if !s.sshUser.isEmpty { a += ["-l", s.sshUser] }
        // 22 (and 0) are left to ssh so a `Port` in the person's ssh config for that host still applies.
        if s.sshPort != 22 && s.sshPort > 0 { a += ["-p", String(s.sshPort)] }
        a += ["--", host]
        return a
    }

    /// The private key to pass with `-i`, or nil to let ssh use the agent and ~/.ssh defaults.
    /// Imported connections may carry a bare key name or a path that doesn't exist here: those
    /// fall back to the defaults. A bare name that exists in ~/.ssh is used.
    static func resolveKeyPath(_ raw: String, home: String = NSHomeDirectory()) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        var candidates: [String] = []
        if t == "~" || t.hasPrefix("~/") {
            candidates.append(home + t.dropFirst())
        } else if t.hasPrefix("/") {
            candidates.append(t)
        } else if !t.contains("/") {
            candidates.append(home + "/.ssh/" + t)
        }
        var isDir: ObjCBool = false
        for c in candidates where FileManager.default.fileExists(atPath: c, isDirectory: &isDir) && !isDir.boolValue {
            return c
        }
        return nil
    }

    /// True when the private key file is protected by a passphrase (OpenSSH or PEM format).
    static func keyIsEncrypted(_ path: String) -> Bool {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        if text.contains("ENCRYPTED") { return true }   // PEM: "Proc-Type: 4,ENCRYPTED" / "BEGIN ENCRYPTED PRIVATE KEY"
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----", end = "-----END OPENSSH PRIVATE KEY-----"
        guard let b = text.range(of: begin), let e = text.range(of: end) else { return false }
        let body = text[b.upperBound..<e.lowerBound].components(separatedBy: .whitespacesAndNewlines).joined()
        guard let data = Data(base64Encoded: body) else { return false }
        // "openssh-key-v1\0", then a length-prefixed cipher name: "none" when not encrypted.
        let magic = Array("openssh-key-v1".utf8) + [0]
        let bytes = [UInt8](data)
        guard bytes.count > magic.count + 4, Array(bytes[0..<magic.count]) == magic else { return false }
        var r = ByteReader(Array(bytes[magic.count...]))
        guard let n = try? r.u32be(), let name = try? r.take(Int(n)) else { return false }
        return String(decoding: name, as: UTF8.self) != "none"
    }

    /// A loopback port nobody listens on right now (the kernel picks it).
    static func freeLocalPort() throws -> Int {
        let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { throw DBError("SSH tunnel: can't open a socket") }
        defer { Darwin.close(s) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { throw DBError("SSH tunnel: no free local port (\(String(cString: strerror(errno))))") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
        }
        guard got == 0 else { throw DBError("SSH tunnel: no free local port") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    /// ssh's stderr without the noise: the "Permanently added" notice and the @@@ banner.
    static func cleanStderr(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") && !$0.hasPrefix("@@@") && !$0.hasPrefix("debug")
        }
        return lines.suffix(12).joined(separator: "\n")
    }

    /// The executable to run as SSH_ASKPASS and as supervisor: this very binary.
    static var selfExecutable: String? {
        Bundle.main.executablePath ?? CommandLine.arguments.first.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    }

    // MARK: start / stop

    /// Starts ssh and waits until the local port accepts connections (or ssh gives up).
    func start(timeout: TimeInterval = 30) throws {
        stop(wait: true)
        let keyFile = settings.useKey ? Self.resolveKeyPath(settings.keyPath) : nil
        let host = try Self.validated(settings)
        guard let me = Self.selfExecutable else { throw DBError("SSH tunnel: can't find the app's own executable") }
        guard FileManager.default.isExecutableFile(atPath: Self.sshPath) else { throw DBError("SSH tunnel: \(Self.sshPath) isn't available") }
        // What ssh will use for the host, its config resolved by ssh itself: it words the errors, keeps a
        // StrictHostKeyChecking set in the config, and names the account the password is for.
        let effective: SSHConfigFile.Effective
        do {
            effective = try SSHConfigFile.effective(host: host, user: settings.sshUser, port: settings.sshPort, configFile: settings.configFile)
        } catch {
            throw DBError("SSH tunnel to \(settings.sshHost) failed: \(error.localizedDescription)")
        }
        let args = try Self.arguments(settings, keyFile: keyFile, effective: effective)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: me)
        p.arguments = [Self.superviseFlag, String(getpid()), "--", Self.sshPath] + args
        p.environment = Self.childEnvironment(password: settings.password, passphrase: settings.passphrase,
                                              account: effective.account, askpass: me)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        p.standardError = errPipe

        let done = DispatchSemaphore(value: 0)
        let generation = beginStderr()
        let reader = errPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                let d = reader.availableData
                if d.isEmpty { break }
                self?.appendStderr(String(decoding: d, as: UTF8.self), generation: generation)
            }
            try? reader.close()
            done.signal()
        }

        do { try p.run() } catch {
            throw DBError("SSH tunnel: can't start ssh (\(error.localizedDescription))")
        }
        lock.lock(); process = p; lock.unlock()

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if !p.isRunning {
                _ = done.wait(timeout: .now() + 2)
                lock.lock(); process = nil; let text = stderrText; lock.unlock()
                let failure = Self.describeFailure(stderr: text, status: p.terminationStatus, settings: settings, keyFile: keyFile,
                                                   effective: effective, aliases: SSHConfigFile.hostAliases(path: settings.configFile ?? SSHConfigFile.path))
                if let need = failure.need {
                    throw SSHCredentialNeeded(need: need, account: effective.account, message: failure.message)
                }
                throw DBError(failure.message)
            }
            if portAccepts() { return }
            if Date() > deadline {
                stop(wait: true)
                _ = done.wait(timeout: .now() + 1)
                lock.lock(); let text = stderrText; lock.unlock()
                let detail = Self.cleanStderr(text)
                throw DBError("SSH tunnel to \(settings.sshHost) didn't open in \(Int(timeout)) s" + (detail.isEmpty ? "" : ":\n" + detail))
            }
            usleep(100_000)
        }
    }

    /// Starts a new run's stderr: clears the text and returns the run's number for `appendStderr`.
    func beginStderr() -> Int {
        lock.lock(); defer { lock.unlock() }
        stderrGeneration += 1
        stderrText = ""
        return stderrGeneration
    }

    /// Adds ssh output read by the reader of run `generation`; dropped if a newer run has started since.
    func appendStderr(_ text: String, generation: Int) {
        lock.lock(); defer { lock.unlock() }
        guard generation == stderrGeneration else { return }
        stderrText += text
        if stderrText.count > 16_000 { stderrText = String(stderrText.suffix(8_000)) }
    }

    /// Forgets the forwarding errors seen so far, so the next `lastForwardError` belongs to what runs next (a
    /// connection made again over the same ssh).
    func clearForwardErrors() {
        lock.lock(); defer { lock.unlock() }
        stderrText = stderrText.split(whereSeparator: \.isNewline).filter { !$0.contains("open failed") }.joined(separator: "\n")
    }

    /// The last forwarding error ssh reported while running, e.g. "channel 2: open failed: connect
    /// failed: Name does not resolve" when the SSH server can't reach the database host. The driver
    /// only sees the connection being closed, so this tells the real reason.
    func lastForwardError() -> String? {
        lock.lock(); let text = stderrText; lock.unlock()
        return Self.forwardError(in: text)
    }

    /// Pure: tested by the self-test.
    static func forwardError(in text: String) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).last(where: { $0.contains("open failed") }) else { return nil }
        // "channel 2: open failed: connect failed: X" -> "connect failed: X"
        let s = String(line)
        if let r = s.range(of: "open failed: ") { return String(s[r.upperBound...]) }
        return s
    }

    /// Terminates ssh (through its supervisor). `wait` waits up to 3 s for it to be gone.
    func stop(wait: Bool = true) {
        lock.lock()
        let p = process
        process = nil
        lock.unlock()
        guard let p, p.isRunning else { return }
        p.terminate()
        guard wait else { return }
        let until = Date().addingTimeInterval(3)
        while p.isRunning && Date() < until { usleep(20_000) }
    }

    /// The local end is up once something accepts on it. ssh only listens after authenticating,
    /// so this also means the login worked. On the -L port the probe opens (and at once closes) one forwarded
    /// connection to the database, which some servers note as an aborted connection; with a SOCKS port (bound in
    /// the same step) that one is probed instead, which forwards nothing.
    private func portAccepts() -> Bool {
        let s = Socket(host: "127.0.0.1", port: settings.socksPort ?? settings.localPort, timeout: 1)
        do { try s.connect(); s.close(); return true } catch { return false }
    }

    /// The error to show when ssh exits before the tunnel is up: ssh's own lines, the hint that applies, and, when
    /// ssh refused the login for want of a secret nobody gave, which one to ask for. Pure: tested by the self-test.
    /// `effective` is `ssh -G`'s view of the host; `aliases`, the Host names of the config.
    static func describeFailure(stderr raw: String, status: Int32, settings: Settings, keyFile: String?,
                                effective e: SSHConfigFile.Effective?, aliases: [String], home: String = NSHomeDirectory())
        -> (message: String, need: SSHCredentialNeeded.Need?) {
        let lines = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        func first(after marker: String, upTo end: Character) -> String? {
            guard let l = lines.first(where: { $0.contains(marker) }), let r = l.range(of: marker) else { return nil }
            let rest = l[r.upperBound...]
            return String(rest.prefix { $0 != end })
        }
        var text = cleanStderr(raw)
        var hints: [String] = []
        var need: SSHCredentialNeeded.Need?
        let host = settings.sshHost.trimmingCharacters(in: .whitespaces)
        let jump = e?.proxyJump.map { "ProxyJump \($0)" } ?? e?.proxyCommand.map { "ProxyCommand \($0)" }

        if raw.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            // ssh names the host as known_hosts has it ("[127.0.0.1]:2222" for another port), maybe a jump host.
            let named = first(after: "Host key for ", upTo: " ")
            let port = e?.port ?? (settings.sshPort > 0 ? settings.sshPort : 22)
            let keyHost = e?.hostKeyAlias ?? e?.hostname ?? host
            let target = named ?? (port != 22 ? "[\(keyHost)]:\(port)" : keyHost)
            text = "The host key of \(target) has changed since it was recorded in known_hosts, so ssh refused to connect. "
                + "If the change is expected, remove the old key with: ssh-keygen -R '\(target)'"
            if let off = lines.first(where: { $0.hasPrefix("Offending") && $0.contains(" key in ") }) { text += "\n" + off }
        }
        if text.isEmpty { text = "ssh exited with code \(status)" }
        if raw.contains("you have requested strict checking") && !raw.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            hints.append("The ssh config asks for strict host key checking (StrictHostKeyChecking yes) and that host isn't in known_hosts yet: "
                         + "connect once with ssh in Terminal to record its key.")
        }

        if let unresolved = first(after: "Could not resolve hostname ", upTo: ":") {
            if let jump, unresolved.caseInsensitiveCompare(e?.hostname ?? host) != .orderedSame {
                hints.append("“\(unresolved)” is on the way to the SSH server, through the jump host of the ssh config (\(jump)), and this Mac can't resolve it: check that jump host.")
            } else if unresolved == host && !aliases.contains(host) {
                hints.append("“\(host)” is not a Host in the ssh config (\(settings.configFile ?? "~/.ssh/config")) and this Mac can't resolve it as a name: check the spelling, or add a Host entry for it.")
            } else if unresolved != host {
                hints.append("The ssh config gives \(host) the HostName \(unresolved), which this Mac can't resolve.")
            }
        }

        // "user@host: Permission denied (publickey,password)." — for the SSH server itself, or for a jump host.
        let deniedLine = lines.last { $0.contains("Permission denied") || $0.contains("Too many authentication failures") }
        let login = e.map { $0.user + "@" + $0.hostname }
        let deniedHere = deniedLine.map { l in login.map { l.hasPrefix($0 + ":") } ?? true } ?? false
        if let deniedLine, !deniedHere {
            let who = deniedLine.split(separator: ":").first.map(String.init) ?? "the jump host"
            hints.append("The jump host \(who) refused the login. Niu types the SSH password only for the SSH server itself; "
                         + "the jump host needs a key or the agent (check `ssh \(host)` in Terminal).")
        } else if let deniedLine {
            let methods: Set<String> = {
                guard let o = deniedLine.firstIndex(of: "("), let c = deniedLine.lastIndex(of: ")"), o < c else { return [] }
                return Set(deniedLine[deniedLine.index(after: o)..<c].split(separator: ",").map(String.init))
            }()
            let passwordOK = methods.isEmpty || methods.contains("password") || methods.contains("keyboard-interactive")
            let keyOK = methods.isEmpty || methods.contains("publickey")
            var n = SSHCredentialNeeded.Need()
            if !settings.useKey && settings.password.isEmpty && passwordOK { n.password = true }
            let encrypted = keyOK ? encryptedKey(keyFile: keyFile, effective: e, home: home) : nil
            if settings.passphrase.isEmpty, let k = encrypted { n.passphraseKey = k }
            if n.password { hints.append("The SSH server asks for a password and none was given.") }
            if let k = n.passphraseKey {
                hints.append("The key \(k) is protected by a passphrase and none was given. Type it when asked, or add the key to "
                             + "the agent (ssh-add --apple-use-keychain \(k)).")
            }
            if !settings.passphrase.isEmpty, let k = encrypted ?? keyFile {
                hints.append("The passphrase didn't open \(k), or the server didn't accept that key.")
            }
            if n.password || n.passphraseKey != nil {
                need = n
            } else {
                if !settings.password.isEmpty {
                    hints.append("The SSH server didn't accept the SSH password" + (keyFile == nil ? " (nor any key ssh offered)." : " or the key."))
                }
                if settings.useKey && keyFile == nil && !settings.keyPath.isEmpty {
                    hints.append("The key file \"\(settings.keyPath)\" wasn't found, so ssh tried the agent and the keys of the ssh config.")
                }
            }
        }
        if let jump, hints.isEmpty,
           ["UNKNOWN port 65535", "stdio forwarding failed", "kex_exchange_identification", "Connection closed by", "Connection timed out", "Connection refused"]
            .contains(where: raw.contains) {
            hints.append("The connection goes through a jump host (\(jump) in the ssh config): the lines above may come from that hop.")
        }
        // Dropped before any login line: OpenSSH 9.8+ servers refuse an address for a while after failed logins
        // (PerSourcePenalties), and MaxStartups drops connections when many are opening at once.
        let dropped = { (l: String) in l.hasPrefix("Connection closed by") || l.hasPrefix("Connection reset by") || l.hasPrefix("kex_exchange_identification:") }
        if lines.contains(where: dropped) && lines.allSatisfy({ dropped($0) || $0.hasPrefix("Warning:") }) {
            hints.append("The SSH server closed the connection before the login. Servers with OpenSSH 9.8 or later turn an address away "
                         + "for a while after failed logins (PerSourcePenalties), and MaxStartups drops connections when many open at once: "
                         + "wait a moment and connect again.")
        }
        if raw.contains("Address already in use") {
            hints.append("The local port \(settings.localPort) was taken meanwhile: close and reopen the connection.")
        }
        return ("SSH tunnel to \(settings.sshHost) failed: " + text + (hints.isEmpty ? "" : "\n" + hints.joined(separator: "\n")), need)
    }

    /// The passphrase-protected key ssh would have used: the chosen key file, or else the first IdentityFile of the
    /// ssh config that exists here and is encrypted.
    static func encryptedKey(keyFile: String?, effective e: SSHConfigFile.Effective?, home: String) -> String? {
        if let keyFile { return keyIsEncrypted(keyFile) ? keyFile : nil }
        for f in e?.identityFiles ?? [] {
            let path = f.hasPrefix("~/") ? home + f.dropFirst() : f
            if FileManager.default.fileExists(atPath: path) && keyIsEncrypted(path) { return path }
        }
        return nil
    }

    /// Environment for the supervisor and ssh: the app's own (SSH_AUTH_SOCK, HOME... so the agent and
    /// ~/.ssh work), plus, with a password, the askpass set-up.
    ///
    /// Why SSH_ASKPASS: ssh reads passwords only from a terminal or from an askpass program. With
    /// SSH_ASKPASS_REQUIRE=force it always runs the program, and the program is this same binary,
    /// which (seeing `askpassSecretVar` in its environment) prints the password and exits. ssh starts
    /// the askpass program with the prompt as its only argument, so the mode is chosen by that
    /// environment variable rather than by a command-line flag. The password therefore never appears
    /// in any argument list (visible to every user through `ps`) and is never written to disk; it lives
    /// only in the environment of the supervisor, ssh and the askpass child, which only the same user
    /// (and root) can read.
    static func childEnvironment(password: String, passphrase: String = "", account: String = "", askpass: String,
                                 base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        for k in [askpassSecretVar, askpassPassphraseVar, askpassAccountVar, "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE"] { env.removeValue(forKey: k) }
        if !password.isEmpty || !passphrase.isEmpty {
            env["SSH_ASKPASS"] = askpass
            env["SSH_ASKPASS_REQUIRE"] = "force"
            if !password.isEmpty { env[askpassSecretVar] = password }
            if !passphrase.isEmpty { env[askpassPassphraseVar] = passphrase }
            if !account.isEmpty { env[askpassAccountVar] = account }
        }
        return env
    }

    // MARK: hidden modes of the binary

    /// Called first thing in main.swift. Returns an exit code when this process was started as the
    /// tunnel supervisor or as ssh's askpass helper; nil for a normal launch.
    static func runHiddenMode() -> Int32? {
        let args = CommandLine.arguments
        if args.count >= 2 && args[1] == superviseFlag {
            return supervise(args)
        }
        let env = ProcessInfo.processInfo.environment
        if env[askpassSecretVar] != nil || env[askpassPassphraseVar] != nil, args.count <= 2 {
            guard let answer = askpassAnswer(prompt: args.count == 2 ? args[1] : "", password: env[askpassSecretVar] ?? "",
                                             passphrase: env[askpassPassphraseVar] ?? "", account: env[askpassAccountVar] ?? "") else { return 1 }
            FileHandle.standardOutput.write(Data((answer + "\n").utf8))
            return 0
        }
        return nil
    }

    /// What to answer ssh's question, or nil to refuse it. A key passphrase answers only "Enter passphrase for key"
    /// (it opens a file here, it never leaves the Mac). The password answers only password prompts, and when the
    /// account is known only those that name it ("user@host's password:"), so a ProxyJump hop never gets it.
    /// Anything else (a one-time code, a yes/no question, a PIN) is refused.
    static func askpassAnswer(prompt: String, password: String, passphrase: String, account: String) -> String? {
        let p = prompt.lowercased()
        if p.contains("passphrase") { return passphrase.isEmpty ? nil : passphrase }
        guard p.contains("password"), !password.isEmpty else { return nil }
        guard account.isEmpty || namesAccount(p, account) else { return nil }
        return password
    }

    /// Whether the prompt names `account` as a whole ("user@host's password:", "(user@host) Password:"), not as
    /// part of another one: "u@10.0.0.10" or "xu@h" must not pass for "u@10.0.0.1" or "u@h" (a ProxyJump hop's
    /// prompt would get the destination's password).
    static func namesAccount(_ prompt: String, _ account: String) -> Bool {
        let p = prompt.lowercased(), a = account.lowercased()
        guard !a.isEmpty else { return false }
        var from = p.startIndex
        while from < p.endIndex, let r = p.range(of: a, range: from..<p.endIndex) {
            let before: Character? = r.lowerBound == p.startIndex ? nil : p[p.index(before: r.lowerBound)]
            let after: Character? = r.upperBound == p.endIndex ? nil : p[r.upperBound]
            let startOK = before.map { $0 == "(" || $0.isWhitespace } ?? true
            let endOK = after.map { $0 == "'" || $0 == ")" || $0 == ":" || $0.isWhitespace } ?? true
            if startOK && endOK { return true }
            from = p.index(after: r.lowerBound)
        }
        return false
    }

    /// `--ssh-supervise <parent pid> -- <command...>`: runs the command and kills it when the parent
    /// exits (however it exits) or when this process gets SIGTERM/SIGINT/SIGHUP.
    private static func supervise(_ args: [String]) -> Int32 {
        guard args.count >= 5, let parent = pid_t(args[2]), args[3] == "--" else { return 2 }
        let command = Array(args[4...])

        let kq = kqueue()
        guard kq >= 0 else { return 2 }
        for sig in [SIGTERM, SIGINT, SIGHUP] { signal(sig, SIG_IGN) }
        var changes = [
            kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD), fflags: NOTE_EXIT, data: 0, udata: nil),
            kevent(ident: UInt(SIGTERM), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil),
            kevent(ident: UInt(SIGINT), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil),
            kevent(ident: UInt(SIGHUP), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil),
        ]
        // Registering fails (ESRCH) if the parent is already gone; reparenting to launchd shows the same.
        if kevent(kq, &changes, Int32(changes.count), nil, 0, nil) < 0 || getppid() != parent { return 3 }

        guard let child = spawn(command) else { return 4 }
        var watch = kevent(ident: UInt(child), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD), fflags: NOTE_EXIT, data: 0, udata: nil)
        _ = kevent(kq, &watch, 1, nil, 0, nil)   // if ssh already exited this fails; waitpid below still sees it

        while true {
            var status: Int32 = 0
            if waitpid(child, &status, WNOHANG) == child { return exitCode(status) }
            var ev = kevent()
            var oneSecond = timespec(tv_sec: 1, tv_nsec: 0)
            let n = kevent(kq, nil, 0, &ev, 1, &oneSecond)
            guard n > 0 else { continue }
            if ev.filter == Int16(EVFILT_PROC) && ev.ident == UInt(child) { continue }   // reaped at the top
            // Parent gone or asked to stop: end the command and whatever it started (it leads its own process
            // group, see `spawn`), give it 2 s, then force it.
            signalGroup(child, SIGTERM)
            for _ in 0..<100 {
                if waitpid(child, &status, WNOHANG) == child { signalGroup(child, SIGKILL); return 0 }
                usleep(20_000)
            }
            signalGroup(child, SIGKILL)
            waitpid(child, &status, 0)
            return 0
        }
    }

    /// Signals the command's process group: its children too (a shell script's, ProxyJump's second ssh). `spawn`
    /// starts it in a session of its own, so the group's id is the command's pid, and that id is not reused while
    /// any process of the group is alive.
    private static func signalGroup(_ child: pid_t, _ sig: Int32) {
        if kill(-child, sig) != 0 { kill(child, sig) }
    }

    /// posix_spawn with only stdin/stdout/stderr inherited (no app sockets leak into ssh), default
    /// signal handling, and a session of its own (no controlling terminal: ssh can't prompt on a tty).
    private static func spawn(_ command: [String]) -> pid_t? {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        var all: sigset_t = ~0, none: sigset_t = 0
        posix_spawnattr_setsigdefault(&attr, &all)
        posix_spawnattr_setsigmask(&attr, &none)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in 0...2 { posix_spawn_file_actions_addinherit_np(&actions, fd) }

        var argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, command[0], &actions, &attr, &argv, environ)
        if rc != 0 {
            FileHandle.standardError.write(Data("can't start \(command[0]): \(String(cString: strerror(rc)))\n".utf8))
            return nil
        }
        return pid
    }

    private static func exitCode(_ status: Int32) -> Int32 {
        let sig = status & 0x7f
        return sig == 0 ? (status >> 8) & 0xff : 128 + sig
    }
}

/// ssh refused the login and a secret nobody gave may be what it needs: the window asks for it and connects again.
/// Anywhere else (Test, MCP) it is an error like any other, `message` saying what to do.
struct SSHCredentialNeeded: LocalizedError {
    struct Need: Equatable {
        /// The SSH password (password or keyboard-interactive).
        var password = false
        /// The passphrase of this key.
        var passphraseKey: String?
    }
    let need: Need
    /// `user@host` ssh logs in as (from `ssh -G`), for the prompt.
    let account: String
    let message: String
    var errorDescription: String? { message }
}
