import Foundation

/// The person's ssh configuration, read the way ssh reads it, for two things only:
/// - the `Host` names, offered in the SSH host field (`hostAliases`);
/// - what ssh will actually use for a host (`effective`, from `ssh -G`), shown as placeholders and used to word errors
///   and to answer only the right password prompt.
/// Nothing here decides how to connect: the alias goes to ssh as typed and ssh resolves HostName, User, Port,
/// IdentityFile, ProxyJump, Match, Include… itself.
enum SSHConfigFile {
    /// `-F` file from `NIU_SSH_CONFIG` (tests and screenshots); nil means ssh's own default.
    static var override: String? { ProcessInfo.processInfo.environment["NIU_SSH_CONFIG"].flatMap { $0.isEmpty ? nil : $0 } }
    /// The file the aliases are read from: the override, or `~/.ssh/config`.
    static var path: String { override ?? NSHomeDirectory() + "/.ssh/config" }

    // MARK: Host aliases

    /// The names after `Host` in the config and the files it `Include`s, in order, without patterns (`*`, `?`,
    /// `!name`) and without names ssh can't be given as one argument (spaces, a leading `-`). `Match` blocks are not
    /// evaluated (they name no alias). Relative `Include` paths are taken from `sshDir`, as ssh does for a user
    /// config; at most 16 levels of `Include`, as in ssh.
    static func hostAliases(path: String = path, home: String = NSHomeDirectory(), sshDir: String? = nil) -> [String] {
        var out: [String] = [], seen = Set<String>(), visited = Set<String>()
        let dir = sshDir ?? home + "/.ssh"
        func read(_ file: String, depth: Int) {
            guard depth <= 16, !visited.contains(file),
                  let text = try? String(contentsOfFile: file, encoding: .utf8) else { return }
            visited.insert(file)
            for raw in text.split(whereSeparator: \.isNewline) {
                guard let (key, args) = tokens(raw) else { continue }
                switch key {
                case "host":
                    for a in args where isAlias(a) && !seen.contains(a) { seen.insert(a); out.append(a) }
                case "include":
                    for a in args {
                        let p = a.hasPrefix("~/") || a == "~" ? home + a.dropFirst() : (a.hasPrefix("/") ? a : dir + "/" + a)
                        for f in glob(p) { read(f, depth: depth + 1) }
                    }
                default: break
                }
            }
        }
        read(path, depth: 0)
        return out
    }

    static func isAlias(_ a: String) -> Bool {
        !a.isEmpty && !a.hasPrefix("-") && !a.hasPrefix("!") && !a.contains("*") && !a.contains("?")
            && !a.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
    }

    /// One config line as ssh splits it: the keyword (lowercased; `Key value`, `Key=value` and `Key = value`), then
    /// the arguments, split on blanks, `"…"` keeping blanks; an unquoted `#` starts a comment. Nil for blank lines and
    /// comments.
    static func tokens<S: StringProtocol>(_ line: S) -> (String, [String])? {
        func blank(_ c: Character) -> Bool { c == " " || c == "\t" }
        var s = Substring(line).drop(while: blank)
        guard let first = s.first, first != "#" else { return nil }
        let keyEnd = s.firstIndex { blank($0) || $0 == "=" } ?? s.endIndex
        let key = s[..<keyEnd].lowercased()
        s = s[keyEnd...].drop(while: blank)
        if s.first == "=" { s = s.dropFirst().drop(while: blank) }
        var args: [String] = []
        while let c = s.first {
            if blank(c) { s = s.dropFirst(); continue }
            if c == "#" { break }
            if c == "\"" {
                let rest = s.dropFirst()
                let end = rest.firstIndex(of: "\"") ?? rest.endIndex
                args.append(String(rest[..<end]))
                s = end == rest.endIndex ? rest[end...] : rest[rest.index(after: end)...]
                continue
            }
            let end = s.firstIndex(where: blank) ?? s.endIndex
            args.append(String(s[..<end]))
            s = s[end...]
        }
        return key.isEmpty ? nil : (key, args)
    }

    private static func glob(_ pattern: String) -> [String] {
        var g = glob_t()
        defer { globfree(&g) }
        guard Darwin.glob(pattern, 0, nil, &g) == 0 else { return [] }
        return (0..<Int(g.gl_pathc)).compactMap { g.gl_pathv[$0].map { String(cString: $0) } }
    }

    // MARK: effective values (ssh -G)

    /// What ssh will use for a host, as `ssh -G` prints it.
    struct Effective: Equatable {
        var hostname = ""
        var user = ""
        var port = 22
        var identityFiles: [String] = []
        var identitiesOnly = false
        /// nil when the host has none.
        var proxyJump: String?
        var proxyCommand: String?
        var hostKeyAlias: String?
        /// `ask` (ssh's default), `true` (yes), `false` (no/off) or `accept-new`.
        var strictHostKeyChecking = "ask"

        /// `user@host` as ssh writes it in its password prompts (`HostKeyAlias` replaces the host there).
        var account: String { user + "@" + (hostKeyAlias ?? hostname) }

        /// ssh's own list when the config names no IdentityFile.
        static let defaultIdentityNames: Set<String> = ["id_rsa", "id_ecdsa", "id_ecdsa_sk", "id_ed25519", "id_ed25519_sk",
                                                        "id_xmss", "id_dsa", "id_mldsa44_ed25519"]
        /// True when the identity files are only ssh's defaults (`~/.ssh/id_*`), i.e. the config names none.
        var identitiesAreDefaults: Bool {
            identityFiles.allSatisfy { f in f.hasPrefix("~/.ssh/") && Self.defaultIdentityNames.contains(String(f.dropFirst(7))) }
        }

        static func parse(_ text: String) -> Effective {
            var e = Effective()
            for line in text.split(whereSeparator: \.isNewline) {
                guard let sp = line.firstIndex(of: " ") else { continue }
                let key = line[..<sp].lowercased(), value = String(line[line.index(after: sp)...])
                switch key {
                case "hostname": e.hostname = value
                case "user": e.user = value
                case "port": e.port = Int(value) ?? 22
                case "identityfile": e.identityFiles.append(value)
                case "identitiesonly": e.identitiesOnly = value == "yes"
                case "proxyjump": e.proxyJump = value == "none" ? nil : value
                case "proxycommand": e.proxyCommand = value == "none" ? nil : value
                case "hostkeyalias": e.hostKeyAlias = value == "none" ? nil : value
                case "stricthostkeychecking": e.strictHostKeyChecking = value
                default: break
                }
            }
            return e
        }
    }

    /// The `ssh -G` arguments for what the person typed: the `-F` file when set, `-l` and `-p` only when given.
    static func effectiveArguments(host: String, user: String, port: Int, configFile: String?) -> [String] {
        var a: [String] = []
        if let configFile { a += ["-F", configFile] }
        a.append("-G")
        if !user.isEmpty { a += ["-l", user] }
        if port != 22 && port > 0 { a += ["-p", String(port)] }
        return a + ["--", host]
    }

    /// Runs `ssh -G` (it reads the config, evaluates `Match`, including `Match exec`, and connects nowhere). Throws
    /// ssh's own message when it refuses the config or the arguments; gives up after `timeout`. Blocks while ssh runs:
    /// from async code, call it through `onBlockingThread`.
    static func effective(host: String, user: String = "", port: Int = 22, configFile: String? = override,
                          timeout: TimeInterval = 5) throws -> Effective {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: SSHTunnel.sshPath)
        p.arguments = effectiveArguments(host: host, user: user, port: port, configFile: configFile)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        try p.run()
        let done = DispatchSemaphore(value: 0)
        let box = LockedValue<(Data, Data)>((Data(), Data()))
        DispatchQueue.global(qos: .userInitiated).async {
            let o = out.fileHandleForReading.readDataToEndOfFile()
            let e = err.fileHandleForReading.readDataToEndOfFile()
            box.set((o, e))
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            throw DBError("ssh -G \(host) didn't answer in \(Int(timeout)) s (a Match exec in the ssh config?)")
        }
        p.waitUntilExit()
        let (o, e) = box.get()
        guard p.terminationStatus == 0 else {
            let msg = SSHTunnel.cleanStderr(String(decoding: e, as: UTF8.self))
            throw DBError("ssh can't use its configuration for \(host): " + (msg.isEmpty ? "exit code \(p.terminationStatus)" : msg))
        }
        return Effective.parse(String(decoding: o, as: UTF8.self))
    }
}
