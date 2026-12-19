import Foundation
import Darwin

/// Checks of the SSH tunnel that need no server (part of `--selftest`), and `--ssh-tunnel-check`,
/// a hidden live check against a real SSH server.
enum SelfTestSSH {
    static func run(_ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("niu-sshtest-\(getpid())", isDirectory: true)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        // 1. Argument building.
        var s = SSHTunnel.Settings(sshHost: "bastion.example.test", sshPort: 2222, sshUser: "deploy", password: "pw-Sëcret 1",
                                   targetHost: "db.internal", targetPort: 5432, localPort: 54321)
        s.knownHostsFile = nil; s.configFile = nil
        let withPw = (try? SSHTunnel.arguments(s, keyFile: nil)) ?? []
        func has(_ a: [String], _ pair: [String]) -> Bool {
            guard pair.count <= a.count else { return false }
            return (0...(a.count - pair.count)).contains { Array(a[$0..<($0 + pair.count)]) == pair }
        }
        check(has(withPw, ["-L", "127.0.0.1:54321:db.internal:5432"]) && withPw.first == "-N", "ssh: -N and the -L spec bound to loopback")
        check(has(withPw, ["-o", "ExitOnForwardFailure=yes"]) && has(withPw, ["-o", "StrictHostKeyChecking=accept-new"])
              && has(withPw, ["-o", "ServerAliveInterval=30"]) && has(withPw, ["-o", "ControlPath=none"]), "ssh: forward, host key, keepalive and no-mux options")
        check(has(withPw, ["-p", "2222"]) && has(withPw, ["-l", "deploy"]) && Array(withPw.suffix(2)) == ["--", "bastion.example.test"],
              "ssh: port, user, and the host after --")
        check(!withPw.contains { $0.contains("pw-S") } && !withPw.contains("BatchMode=yes") && has(withPw, ["-o", "NumberOfPasswordPrompts=1"]),
              "ssh with password: no password in the arguments, no BatchMode, one password try")
        check(withPw.contains { $0.hasPrefix("PreferredAuthentications=password,") }
              && !((try? SSHTunnel.arguments(s, keyFile: "/k/id")) ?? []).contains { $0.hasPrefix("PreferredAuthentications") },
              "ssh with password: password tried before agent keys, unless a key file is chosen")
        var noPw = s; noPw.password = ""; noPw.sshPort = 22; noPw.sshUser = ""
        let batch = (try? SSHTunnel.arguments(noPw, keyFile: "/k/id")) ?? []
        check(has(batch, ["-o", "BatchMode=yes"]) && !batch.contains("-p") && !batch.contains("-l")
              && has(batch, ["-i", "/k/id"]) && has(batch, ["-o", "IdentitiesOnly=yes"]),
              "ssh without password: BatchMode, port 22 and empty user left to ssh config, -i with IdentitiesOnly")
        var v6 = s; v6.targetHost = "fd00::5"
        check(((try? SSHTunnel.arguments(v6, keyFile: nil)) ?? []).contains("127.0.0.1:54321:[fd00::5]:5432"), "ssh: IPv6 database host is bracketed")
        var files = s; files.knownHostsFile = "/tmp/kh"; files.configFile = "/dev/null"
        let fa = (try? SSHTunnel.arguments(files, keyFile: nil)) ?? []
        check(Array(fa.prefix(2)) == ["-F", "/dev/null"] && has(fa, ["-o", "UserKnownHostsFile=/tmp/kh"]), "ssh: config and known_hosts files when set")
        var evil = s; evil.sshHost = "-oProxyCommand=touch /tmp/x"
        var empty = s; empty.sshHost = "  "
        var evilUser = s; evilUser.sshUser = "-oProxyCommand=x"
        check((try? SSHTunnel.arguments(evil, keyFile: nil)) == nil && (try? SSHTunnel.arguments(empty, keyFile: nil)) == nil
              && (try? SSHTunnel.arguments(evilUser, keyFile: nil)) == nil, "ssh: empty host and option-looking host/user are refused")

        // 2. The real ssh reads the arguments as meant (`ssh -G` prints the resulting config, connects nowhere).
        var g = s; g.configFile = "/dev/null"; g.knownHostsFile = tmp.appendingPathComponent("kh").path
        if let args = try? SSHTunnel.arguments(g, keyFile: nil) {
            let out = runTool(SSHTunnel.sshPath, ["-G"] + args).out.lowercased()
            let lines = Set(out.split(separator: "\n").map(String.init))
            check(lines.contains("hostname bastion.example.test") && lines.contains("port 2222") && lines.contains("user deploy")
                  && lines.contains("batchmode no") && lines.contains("exitonforwardfailure yes")
                  && lines.contains("stricthostkeychecking accept-new") && lines.contains("serveraliveinterval 30")
                  && lines.contains { $0.hasPrefix("localforward") && $0.contains("54321") && $0.contains("db.internal") && $0.contains("5432") },
                  "ssh -G agrees: host, port, user, forward and options")
        } else {
            check(false, "ssh -G agrees: host, port, user, forward and options")
        }

        // 3. Free local port.
        if let p = try? SSHTunnel.freeLocalPort() {
            let again = try? SSHTunnel.freeLocalPort()
            check((1024...65535).contains(p) && again != nil, "free local port: \(p)")
            check(!listens(p), "free local port: nobody listens on it")
        } else {
            check(false, "free local port")
        }

        // 4. Key path handling: empty, missing and bare names fall back to ssh's defaults.
        let home = tmp.appendingPathComponent("home").path
        try? fm.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        fm.createFile(atPath: home + "/.ssh/id_work", contents: Data("x".utf8))
        fm.createFile(atPath: home + "/key.pem", contents: Data("x".utf8))
        check(SSHTunnel.resolveKeyPath("", home: home) == nil && SSHTunnel.resolveKeyPath("   ", home: home) == nil, "key path: empty means ssh defaults")
        check(SSHTunnel.resolveKeyPath("~/key.pem", home: home) == home + "/key.pem", "key path: ~ is expanded")
        check(SSHTunnel.resolveKeyPath(home + "/key.pem", home: home) == home + "/key.pem", "key path: absolute path kept")
        check(SSHTunnel.resolveKeyPath("id_work", home: home) == home + "/.ssh/id_work", "key path: a bare name found in ~/.ssh is used")
        check(SSHTunnel.resolveKeyPath("Work key", home: home) == nil && SSHTunnel.resolveKeyPath("/nope/id_rsa", home: home) == nil
              && SSHTunnel.resolveKeyPath("~/.ssh", home: home) == nil, "key path: missing names, missing files and folders mean ssh defaults")

        // 5. Passphrase-protected keys are recognised (so the error can say so).
        let plain = tmp.appendingPathComponent("plain").path, enc = tmp.appendingPathComponent("enc").path
        let encPem = tmp.appendingPathComponent("encpem").path
        _ = runTool("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", plain])
        _ = runTool("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "a passphrase", "-f", enc])
        _ = runTool("/usr/bin/ssh-keygen", ["-q", "-t", "ecdsa", "-m", "PEM", "-N", "a passphrase", "-f", encPem])
        check(fm.fileExists(atPath: plain) && !SSHTunnel.keyIsEncrypted(plain), "key without passphrase: not encrypted")
        check(SSHTunnel.keyIsEncrypted(enc) && SSHTunnel.keyIsEncrypted(encPem), "key with passphrase: encrypted (OpenSSH and PEM)")

        // 6. Environment for ssh: askpass only with a password, inherited values never leak through.
        let base = ["HOME": "/h", "SSH_AUTH_SOCK": "/agent", SSHTunnel.askpassSecretVar: "old", "SSH_ASKPASS": "/old"]
        let e1 = SSHTunnel.childEnvironment(password: "pw", askpass: "/app/Niu", base: base)
        check(e1["SSH_ASKPASS"] == "/app/Niu" && e1["SSH_ASKPASS_REQUIRE"] == "force" && e1[SSHTunnel.askpassSecretVar] == "pw"
              && e1["SSH_AUTH_SOCK"] == "/agent", "environment with password: askpass forced, agent kept")
        let e2 = SSHTunnel.childEnvironment(password: "", askpass: "/app/Niu", base: base)
        check(e2["SSH_ASKPASS"] == nil && e2[SSHTunnel.askpassSecretVar] == nil && e2["SSH_AUTH_SOCK"] == "/agent", "environment without password: no askpass")

        // 7. This binary as askpass helper: answers password prompts only.
        if let me = SSHTunnel.selfExecutable {
            let env = ["PATH": "/usr/bin:/bin", SSHTunnel.askpassSecretVar: "pw with spaces ñ"]
            let r1 = runTool(me, ["deploy@bastion's password: "], env: env)
            check(r1.status == 0 && r1.out == "pw with spaces ñ\n", "askpass: prints the password for a password prompt")
            let r2 = runTool(me, ["Enter passphrase for key '/k/id': "], env: env)
            check(r2.status != 0 && r2.out.isEmpty, "askpass: refuses other prompts")

            // 8. Supervisor: ends its command on SIGTERM, and when its parent exits.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: me)
            p.arguments = [SSHTunnel.superviseFlag, String(getpid()), "--", "/bin/sleep", "60"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                let child = waitForChild(of: p.processIdentifier)
                p.terminate()
                p.waitUntilExit()
                check(child != nil && !alive(child!, within: 3), "supervisor: SIGTERM ends the command")
            } else {
                check(false, "supervisor: SIGTERM ends the command")
            }
            // A shell starts a supervisor for itself and exits; the supervised sleep must go too.
            let script = "\"$1\" \(SSHTunnel.superviseFlag) $$ -- /bin/sleep 61 >/dev/null 2>&1 & s=$!; sleep 0.8; echo $s $(/usr/bin/pgrep -P $s)"
            let r = runTool("/bin/sh", ["-c", script, "sh", me])
            let pids = r.out.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
            if pids.count == 2 {
                // The shell is gone now; the supervisor saw it and ended the sleep it had started.
                let (sup, sleeper) = (pids[0], pids[1])
                check(!alive(sleeper, within: 3) && !alive(sup, within: 1), "supervisor: parent exit ends the command")
            } else {
                check(false, "supervisor: parent exit ends the command")
            }
        }

        // 9. Sessions: which kinds tunnel.
        var c = ConnectionConfig()
        c.ssh.enabled = true; c.ssh.host = "bastion.example.test"
        c.kind = .postgres; c.host = "db.internal"; c.port = 5432
        let pg = DBSession(config: c)
        check(pg.tunnelLocalPort != nil && pg.config.host == "db.internal" && pg.config.port == 5432,
              "session: postgres with SSH gets a local port, config keeps the real address")
        c.kind = .sqlite; c.filePath = "/tmp/x.sqlite"
        check(DBSession(config: c).tunnelLocalPort == nil, "session: SQLite ignores SSH")
        c.kind = .bigquery
        check(DBSession(config: c).tunnelLocalPort == nil, "session: BigQuery ignores SSH")
        c.kind = .mongo; c.options["mongo.uri"] = "mongodb+srv://u:p@cluster.db.example.test/app?ssl=true"
        let ms = DBSession(config: c)
        check(ms.tunnelLocalPort != nil && ms.tunnelSOCKSPort != nil && ms.tunnelSOCKSPort != ms.tunnelLocalPort
              && ms.mongo?.proxyPort == ms.tunnelSOCKSPort && ms.mongo?.config.opt("mongo.uri") == c.opt("mongo.uri"),
              "session: a MongoDB connection string is tunnelled, its driver through the SOCKS port with the string as it is")
        c.options = [:]
        let mf = DBSession(config: c)
        check(mf.tunnelLocalPort != nil && mf.mongo?.proxyPort == mf.tunnelSOCKSPort && mf.mongo?.config.host == "db.internal",
              "session: MongoDB host and port are tunnelled, the driver keeps the real host (SNI, certificate)")
        c.kind = .postgres
        check(DBSession(config: c).tunnelSOCKSPort == nil && DBSession(config: c).sql != nil, "session: only MongoDB gets a SOCKS port")
        c.ssh.enabled = false; c.kind = .postgres
        check(DBSession(config: c).tunnelLocalPort == nil, "session: SSH off, no tunnel")
    }

    // MARK: ssh config (aliases, ssh -G, prompts, errors)

    static func config(_ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("niu-sshconf-\(getpid())", isDirectory: true)
        let home = tmp.appendingPathComponent("home").path, dir = home + "/.ssh"
        try? fm.createDirectory(atPath: dir + "/conf.d", withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        func write(_ path: String, _ text: String) { try? text.write(toFile: path, atomically: true, encoding: .utf8) }
        write(dir + "/config", """
        # comment
        Include conf.d/*.conf ~/.ssh/extra
        Include config
        Host alpha beta  # two names
          HostName 10.0.0.1
        Host=gamma
        Host = delta "with space" *.wild other? !neg -opt
        Match host epsilon
          User x
        Host alpha
        """)
        write(dir + "/conf.d/b.conf", "Host zeta\n")
        write(dir + "/conf.d/a.conf", "host eta\n  Include ../conf.d/a.conf\n")
        write(dir + "/extra", "HOST theta\n")
        let aliases = SSHConfigFile.hostAliases(path: dir + "/config", home: home)
        check(aliases == ["eta", "zeta", "theta", "alpha", "beta", "gamma", "delta"],
              "ssh config: Host names in order, Include (relative, ~, glob, sorted) followed once, patterns and odd names skipped (\(aliases))")
        check(SSHConfigFile.hostAliases(path: dir + "/missing", home: home).isEmpty, "ssh config: no file, no aliases")
        check(SSHConfigFile.tokens("  HostName = \"a b\" c # x")! == ("hostname", ["a b", "c"]) && SSHConfigFile.tokens("Port=22")! == ("port", ["22"])
              && SSHConfigFile.tokens("   # only a comment") == nil && SSHConfigFile.tokens("") == nil, "ssh config: lines split as ssh does")

        let e = SSHConfigFile.Effective.parse("user tunnel\nhostname 10.0.4.12\nport 2222\nidentityfile ~/.ssh/work\nproxyjump bastion\nstricthostkeychecking true\nhostkeyalias db-key\n")
        check(e.user == "tunnel" && e.hostname == "10.0.4.12" && e.port == 2222 && e.identityFiles == ["~/.ssh/work"] && e.proxyJump == "bastion"
              && e.strictHostKeyChecking == "true" && e.account == "tunnel@db-key" && !e.identitiesAreDefaults, "ssh -G: values read")
        check(SSHConfigFile.Effective.parse("identityfile ~/.ssh/id_rsa\nidentityfile ~/.ssh/id_ed25519\nproxyjump none\n").identitiesAreDefaults
              && SSHConfigFile.Effective.parse("proxyjump none\n").proxyJump == nil, "ssh -G: ssh's default keys and 'none' recognised")
        check(SSHConfigFile.effectiveArguments(host: "alpha", user: "", port: 22, configFile: nil) == ["-G", "--", "alpha"]
              && SSHConfigFile.effectiveArguments(host: "alpha", user: "u", port: 2200, configFile: "/c") == ["-F", "/c", "-G", "-l", "u", "-p", "2200", "--", "alpha"],
              "ssh -G: only what was typed is passed")
        write(dir + "/real", "Host alpha\n  HostName 10.9.8.7\n  Port 2201\n  User ops\n  ProxyJump hop\n")
        let real = try? SSHConfigFile.effective(host: "alpha", configFile: dir + "/real")
        check(real?.hostname == "10.9.8.7" && real?.port == 2201 && real?.user == "ops" && real?.proxyJump == "hop",
              "ssh -G (the real ssh) resolves an alias from the config: \(real.map { $0.account } ?? "failed")")
        write(dir + "/broken", "Host alpha\n  NoSuchOption yes\n")
        check((try? SSHConfigFile.effective(host: "alpha", configFile: dir + "/broken")) == nil, "ssh -G: a config ssh refuses is an error")

        // Arguments: the config's StrictHostKeyChecking is kept; a passphrase turns BatchMode off.
        var s = SSHTunnel.Settings(sshHost: "alpha", targetHost: "db", targetPort: 5432, localPort: 54321)
        s.knownHostsFile = nil; s.configFile = nil
        var eff = SSHConfigFile.Effective(); eff.strictHostKeyChecking = "ask"
        let ask = (try? SSHTunnel.arguments(s, keyFile: nil, effective: eff)) ?? []
        eff.strictHostKeyChecking = "true"
        let strict = (try? SSHTunnel.arguments(s, keyFile: nil, effective: eff)) ?? []
        check(ask.contains("StrictHostKeyChecking=accept-new") && !strict.contains { $0.hasPrefix("StrictHostKeyChecking") },
              "ssh: accept-new only where the config leaves host keys at ssh's default")
        check(ask.contains("BatchMode=yes") && !ask.contains("-l") && !ask.contains("-p") && !ask.contains("-i") && Array(ask.suffix(2)) == ["--", "alpha"],
              "ssh: an alias with empty user, port and key goes to ssh as typed")
        var pp = s; pp.passphrase = "x"
        let ppArgs = (try? SSHTunnel.arguments(pp, keyFile: nil)) ?? []
        check(!ppArgs.contains("BatchMode=yes") && ppArgs.contains("NumberOfPasswordPrompts=1") && !ppArgs.contains { $0.hasPrefix("PreferredAuthentications") }
              && !ppArgs.contains("x"), "ssh with a key passphrase: no BatchMode, one try, nothing secret in the arguments")
        let env = SSHTunnel.childEnvironment(password: "", passphrase: "pp", account: "u@h", askpass: "/app", base: [:])
        check(env["SSH_ASKPASS"] == "/app" && env[SSHTunnel.askpassPassphraseVar] == "pp" && env[SSHTunnel.askpassSecretVar] == nil
              && env[SSHTunnel.askpassAccountVar] == "u@h", "environment with a passphrase: askpass forced, no password")

        // Askpass: which prompt gets what.
        let a = SSHTunnel.askpassAnswer
        check(a("tunnel@10.0.0.1's password: ", "pw", "", "tunnel@10.0.0.1") == "pw" && a("(tunnel@10.0.0.1) Password: ", "pw", "", "tunnel@10.0.0.1") == "pw",
              "askpass: the password answers its own server's prompts")
        check(a("ops@jump.example's password: ", "pw", "", "tunnel@10.0.0.1") == nil, "askpass: a jump host's password prompt is refused")
        check(a("tunnel@10.0.0.10's password: ", "pw", "", "tunnel@10.0.0.1") == nil && a("xtunnel@10.0.0.1's password: ", "pw", "", "tunnel@10.0.0.1") == nil
              && a("(tunnel@10.0.0.1.jump) Password: ", "pw", "", "tunnel@10.0.0.1") == nil
              && a("TUNNEL@10.0.0.1's password: ", "pw", "", "tunnel@10.0.0.1") == "pw",
              "askpass: a hop whose account only contains the destination's (u@10.0.0.10, xu@h) is refused")
        check(a("Enter passphrase for key '/k/id': ", "pw", "pp", "tunnel@10.0.0.1") == "pp" && a("Enter passphrase for key '/k/id': ", "pw", "", "") == nil
              && a("Verification code: ", "pw", "pp", "") == nil && a("Are you sure you want to continue connecting (yes/no)? ", "pw", "pp", "") == nil,
              "askpass: the passphrase answers only key prompts; codes and questions are refused")
        if let me = SSHTunnel.selfExecutable {
            let base = ["PATH": "/usr/bin:/bin", SSHTunnel.askpassPassphraseVar: "pp ñ", SSHTunnel.askpassAccountVar: "tunnel@10.0.0.1"]
            let r1 = runTool(me, ["Enter passphrase for key '/k/id': "], env: base)
            let r2 = runTool(me, ["tunnel@10.0.0.1's password: "], env: base)
            var withPw = base; withPw[SSHTunnel.askpassSecretVar] = "pw"
            let r3 = runTool(me, ["ops@jump's password: "], env: withPw)
            let r4 = runTool(me, ["tunnel@10.0.0.1's password: "], env: withPw)
            check(r1.status == 0 && r1.out == "pp ñ\n" && r2.status != 0 && r3.status != 0 && r4.out == "pw\n",
                  "askpass (this binary): passphrase for keys, password only for the account")
        }

        // Errors: ssh's lines with the hint that applies, and when to ask for a secret.
        let enc = tmp.appendingPathComponent("enc").path
        _ = runTool("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "a passphrase", "-f", enc])
        var d = SSHTunnel.Settings(sshHost: "alpha", targetHost: "db", targetPort: 5432, localPort: 54321)
        d.configFile = "/cfg"
        var de = SSHConfigFile.Effective(); de.user = "tunnel"; de.hostname = "10.0.0.1"; de.port = 2222
        func describe(_ err: String, _ st: SSHTunnel.Settings = d, key: String? = nil, _ ef: SSHConfigFile.Effective? = nil, aliases: [String] = ["alpha"]) -> (message: String, need: SSHCredentialNeeded.Need?) {
            SSHTunnel.describeFailure(stderr: err, status: 255, settings: st, keyFile: key, effective: ef ?? de, aliases: aliases, home: home)
        }
        var unknown = d; unknown.sshHost = "typo"
        var unknownEff = de; unknownEff.hostname = "typo"
        check(describe("ssh: Could not resolve hostname typo: nodename nor servname provided, or not known", unknown, unknownEff).message
                .contains("“typo” is not a Host in the ssh config (/cfg)"), "ssh error: an unknown alias says so")
        var badName = de; badName.hostname = "db.gone.example"
        check(describe("ssh: Could not resolve hostname db.gone.example: nodename nor servname provided", d, badName).message
                .contains("gives alpha the HostName db.gone.example"), "ssh error: a HostName that doesn't resolve is named")
        var viaJump = de; viaJump.proxyJump = "hop.invalid"
        check(describe("ssh: Could not resolve hostname hop.invalid: nodename nor servname provided\nConnection closed by UNKNOWN port 65535", d, viaJump).message
                .contains("through the jump host of the ssh config (ProxyJump hop.invalid)"), "ssh error: an unreachable jump host is named")
        let jumpDenied = describe("ops@hop: Permission denied (publickey,password).\nConnection closed by UNKNOWN port 65535", d, viaJump)
        check(jumpDenied.need == nil && jumpDenied.message.contains("The jump host ops@hop refused the login"), "ssh error: a jump host's refusal is not taken for the server's")
        let pwNeeded = describe("tunnel@10.0.0.1: Permission denied (publickey,password,keyboard-interactive).")
        check(pwNeeded.need == SSHCredentialNeeded.Need(password: true, passphraseKey: nil) && pwNeeded.message.contains("asks for a password"),
              "ssh error: refused without a password in password mode -> ask for it")
        check(describe("tunnel@10.0.0.1: Permission denied (publickey).").need == nil, "ssh error: a server without password logins is not asked one")
        var keyMode = d; keyMode.useKey = true; keyMode.keyPath = enc
        check(describe("tunnel@10.0.0.1: Permission denied (publickey,password).", keyMode, key: enc).need == SSHCredentialNeeded.Need(password: false, passphraseKey: enc),
              "ssh error: refused with an encrypted key and no passphrase -> ask the passphrase")
        var cfgKey = de; cfgKey.identityFiles = ["~/.ssh/missing", enc]
        var cfgMode = d; cfgMode.useKey = true
        check(describe("tunnel@10.0.0.1: Permission denied (publickey).", cfgMode, cfgKey).need?.passphraseKey == enc,
              "ssh error: an encrypted IdentityFile of the config is found for the passphrase")
        var typed = d; typed.password = "pw"
        let wrong = describe("tunnel@10.0.0.1: Permission denied (publickey,password).", typed)
        check(wrong.need == nil && wrong.message.contains("didn't accept the SSH password"), "ssh error: a wrong password is said, not asked again")
        let changed = describe("@@@@@@@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\nOffending ED25519 key in /kh:3\nHost key for [10.0.0.1]:2222 has changed and you have requested strict checking.\nHost key verification failed.")
        check(changed.message.contains("ssh-keygen -R '[10.0.0.1]:2222'") && changed.message.contains("Offending ED25519 key in /kh:3"),
              "ssh error: a changed host key gives the ssh-keygen -R line and the offending entry")
        check(describe("No ED25519 host key is known for [10.0.0.1]:2222 and you have requested strict checking.\nHost key verification failed.").message
                .contains("StrictHostKeyChecking yes"), "ssh error: strict checking of an unknown host says what to do")
        check(describe("Connection closed by 127.0.0.1 port 22023").message.contains("PerSourcePenalties")
                && describe("kex_exchange_identification: Connection closed by remote host\nConnection closed by UNKNOWN port 65535").message.contains("PerSourcePenalties")
                && !describe("ssh: Could not resolve hostname hop.invalid: nodename nor servname provided\nConnection closed by UNKNOWN port 65535", d, viaJump).message.contains("PerSourcePenalties"),
              "ssh error: a connection dropped before the login mentions penalties and MaxStartups, only then")
    }

    /// Live, through real SSH servers, when `NIU_SSH_TEST=1`: `NIU_SSH_TEST_CONFIG` (an ssh config),
    /// `_KNOWN_HOSTS`, `_DB_URL` (postgres://user:password@host:port/db as the SSH server sees it), `_ALIAS` (a Host
    /// that logs in with a key of the config) and, each optional: `_PW_ALIAS` with `_PASSWORD_FILE` (password
    /// logins), `_ENC_ALIAS` with `_PASSPHRASE_FILE` (an encrypted IdentityFile), `_JUMP_ALIAS` (ProxyJump, password
    /// at the end), `_PWJUMP_ALIAS` (a jump host that wants a password itself).
    @MainActor
    static func live(_ check: (Bool, String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_SSH_TEST"] == "1", let cfg = env["NIU_SSH_TEST_CONFIG"], let alias = env["NIU_SSH_TEST_ALIAS"],
              let url = env["NIU_SSH_TEST_DB_URL"].flatMap(URLComponents.init(string:)), let dbHost = url.host else { return }
        setenv("NIU_SSH_CONFIG", cfg, 1)
        if let kh = env["NIU_SSH_TEST_KNOWN_HOSTS"] { setenv("NIU_SSH_KNOWN_HOSTS", kh, 1) }
        defer { unsetenv("NIU_SSH_CONFIG"); unsetenv("NIU_SSH_KNOWN_HOSTS") }
        func secret(_ key: String) -> String? {
            env[key].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func base(_ host: String) -> ConnectionConfig {
            var c = ConnectionConfig()
            c.name = "ssh live"; c.kind = .postgres; c.host = dbHost; c.port = url.port ?? 5432
            c.user = url.user ?? ""; c.password = url.password ?? ""; c.database = String(url.path.dropFirst())
            c.ssh.enabled = true; c.ssh.host = host
            return c
        }
        final class Box { var done = false; var error: Error?; var value: String? }
        /// Connects, runs SELECT 1, closes and waits for ssh to go. Nil error and "1" when it all worked.
        func attempt(_ c: ConnectionConfig) -> (error: Error?, value: String?, gone: Bool) {
            let s = DBSession(config: c)
            let box = Box()
            Task { @MainActor in
                do {
                    try await s.connect()
                    guard case .sql(let d) = s.backend else { return }
                    box.value = try await s.perform { try d.execute("SELECT 1").last?.rows.first?.first ?? nil }
                } catch { box.error = error }
                box.done = true
            }
            _ = spin(40) { box.done }
            let sup = s.tunnelSupervisorPid
            s.close()
            _ = s.waitUntilClosed(deadline: .now() + 5)
            return (box.error ?? (box.done ? nil : DBError("timed out")), box.value, sup.map { !alive($0, within: 2) } ?? true)
        }

        let plain = attempt(base(alias))
        check(plain.error == nil && plain.value == "1" && plain.gone,
              "ssh live: Host alias alone (user, port, key and password empty) -> ssh config decides" + (plain.error.map { ": \($0.localizedDescription)" } ?? ""))
        var keyMode = base(alias); keyMode.ssh.useKey = true
        let km = attempt(keyMode)
        check(km.error == nil && km.value == "1", "ssh live: key mode with no key path uses the config's IdentityFile")
        let unknown = attempt(base("niu-no-such-alias"))
        check(unknown.error?.localizedDescription.contains("is not a Host in the ssh config") == true, "ssh live: unknown alias says so")

        if let pwAlias = env["NIU_SSH_TEST_PW_ALIAS"], let pw = secret("NIU_SSH_TEST_PASSWORD_FILE") {
            let none = attempt(base(pwAlias))
            let n = none.error as? SSHCredentialNeeded
            check(n?.need.password == true && n?.account.isEmpty == false, "ssh live: password server, no password -> asks (\(n?.account ?? "no request"))")
            var withPw = base(pwAlias); withPw.ssh.password = pw
            let ok = attempt(withPw)
            check(ok.error == nil && ok.value == "1", "ssh live: password typed -> connects (user from the config)")
            var bad = base(pwAlias); bad.ssh.password = pw + "-wrong"
            let wrong = attempt(bad)
            check(!(wrong.error is SSHCredentialNeeded) && wrong.error?.localizedDescription.contains("didn't accept the SSH password") == true,
                  "ssh live: a wrong password is said, not asked again")
            if let jump = env["NIU_SSH_TEST_JUMP_ALIAS"] {
                var j = base(jump); j.ssh.password = pw
                let r = attempt(j)
                check(r.error == nil && r.value == "1", "ssh live: ProxyJump from the config, password at the SSH server" + (r.error.map { ": \($0.localizedDescription)" } ?? ""))
            }
            if let pwJump = env["NIU_SSH_TEST_PWJUMP_ALIAS"] {
                var j = base(pwJump); j.ssh.password = pw
                let r = attempt(j)
                check(r.error != nil && !(r.error is SSHCredentialNeeded) && r.error?.localizedDescription.contains("The jump host") == true,
                      "ssh live: the SSH password is never typed to a jump host that asks for one")
            }
        }
        if let encAlias = env["NIU_SSH_TEST_ENC_ALIAS"], let pass = secret("NIU_SSH_TEST_PASSPHRASE_FILE") {
            var k = base(encAlias); k.ssh.useKey = true
            let none = attempt(k)
            let n = none.error as? SSHCredentialNeeded
            check(n?.need.passphraseKey != nil && n?.need.password == false, "ssh live: encrypted IdentityFile, no passphrase -> asks for it")
            k.ssh.passphrase = pass
            let ok = attempt(k)
            check(ok.error == nil && ok.value == "1", "ssh live: passphrase typed -> connects" + (ok.error.map { ": \($0.localizedDescription)" } ?? ""))
        }
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    // MARK: helpers

    @discardableResult
    private static func runTool(_ path: String, _ args: [String], env: [String: String]? = nil) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let env { p.environment = env }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static func waitForChild(of pid: pid_t) -> pid_t? {
        for _ in 0..<100 {
            if let c = runTool("/usr/bin/pgrep", ["-P", String(pid)]).out.split(separator: "\n").first.flatMap({ pid_t($0) }) { return c }
            usleep(30_000)
        }
        return nil
    }

    /// True if the process still exists after `within` seconds.
    private static func alive(_ pid: pid_t, within seconds: Double) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if kill(pid, 0) != 0 && errno == ESRCH { return false }
            usleep(50_000)
        }
        return !(kill(pid, 0) != 0 && errno == ESRCH)
    }

    // MARK: live check

    /// `--ssh-tunnel-check`: opens a session through an SSH tunnel using the real `DBSession`, runs a
    /// query, closes it and checks ssh is gone. Everything comes from environment variables:
    ///   NIU_TC_KIND (postgres), _HOST, _PORT, _USER, _PASSWORD, _DATABASE, _MONGO_URI, _TLS=1, _AUTH_SOURCE,
    ///   _TLS_CA_FILE, _TLS_INSECURE (MongoDB's options of the same names),
    ///   _SSH_HOST, _SSH_PORT, _SSH_USER, _SSH_PASSWORD, _SSH_PASSPHRASE, _SSH_KEY, _QUERY (SELECT 1),
    ///   _HOLD=1 (after the query print "HOLDING" and wait to be killed).
    /// Also honoured by the tunnel itself: NIU_SSH_KNOWN_HOSTS, NIU_SSH_CONFIG.
    /// Exit code 0 when everything worked.
    static func liveCheck() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        Task.detached {
            let code = await live()
            fflush(stdout)
            exit(code)
        }
        dispatchMain()
    }

    private static func live() async -> Int32 {
        let env = ProcessInfo.processInfo.environment
        func v(_ k: String, _ d: String = "") -> String { env["NIU_TC_" + k].flatMap { $0.isEmpty ? nil : $0 } ?? d }
        var c = ConnectionConfig()
        c.name = "tunnel check"
        c.kind = DBKind(rawValue: v("KIND", "postgres")) ?? .postgres
        c.host = v("HOST", "127.0.0.1")
        c.port = Int(v("PORT")) ?? c.kind.defaultPort
        c.user = v("USER"); c.password = v("PASSWORD"); c.database = v("DATABASE")
        if !v("MONGO_URI").isEmpty { c.options["mongo.uri"] = v("MONGO_URI") }
        c.useTLS = v("TLS") == "1"
        for (key, opt) in [("AUTH_SOURCE", "mongo.authSource"), ("TLS_CA_FILE", "mongo.tlsCAFile"), ("TLS_INSECURE", "mongo.tlsInsecure")] where !v(key).isEmpty {
            c.options[opt] = v(key)
        }
        c.ssh.enabled = true
        c.ssh.host = v("SSH_HOST"); c.ssh.port = Int(v("SSH_PORT")) ?? 22; c.ssh.user = v("SSH_USER")
        c.ssh.password = v("SSH_PASSWORD"); c.ssh.passphrase = v("SSH_PASSPHRASE")
        c.ssh.keyPath = v("SSH_KEY"); c.ssh.useKey = !c.ssh.keyPath.isEmpty

        let session = DBSession(config: c)
        let port = session.tunnelLocalPort
        print("local port: \(port.map(String.init) ?? "none")")
        let t0 = Date()
        do {
            try await session.connect()
        } catch {
            if let n = error as? SSHCredentialNeeded {
                print("NEEDS" + (n.need.password ? " password" : "") + (n.need.passphraseKey.map { " passphrase:\($0)" } ?? "") + " for \(n.account)")
            }
            print(String(format: "CONNECT FAILED after %.1f s: ", Date().timeIntervalSince(t0)) + error.localizedDescription)
            session.close()
            usleep(500_000)
            let listening = port.map(listens) ?? false
            print("after failure, local port still listening: \(listening)")
            return listening ? 3 : 1
        }
        print(String(format: "connected through the tunnel in %.1f s", Date().timeIntervalSince(t0)))
        let sup = session.tunnelSupervisorPid
        print("supervisor pid: \(sup.map(String.init) ?? "none")")

        let query = v("QUERY", "SELECT 1")
        do {
            switch session.backend {
            case .sql(let d):
                let sets = try await session.perform { try d.execute(query) }
                guard let rs = sets.last else { throw DBError("no result") }
                print("query: \(query)")
                print("columns: " + rs.columns.map(\.name).joined(separator: " | "))
                for row in rs.rows.prefix(10) { print("row: " + row.map { $0 ?? "NULL" }.joined(separator: " | ")) }
            case .redis(let d):
                let r = try await session.perform { try d.command(["PING"]) }
                print("redis PING: \(r.string ?? "?")")
            case .mongo(let d):
                let (info, on, primary) = try await session.perform { (try d.serverInfo(), d.connectedTo ?? "?", d.hello["isWritablePrimary"] == .bool(true)) }
                print("mongo version: \(info["version"].map { "\($0)" } ?? "?")")
                print("mongo server: \(on)\(primary ? " (primary)" : "")")
            case .api(let d):
                let n = try await session.perform { try d.companies().count }
                print("business central companies: \(n)")
            }
        } catch {
            print("QUERY FAILED: \(error.localizedDescription)")
            session.close()
            return 1
        }

        if v("HOLD") == "1" {
            print("HOLDING")
            while true { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        }

        session.close()
        var gone = false
        for _ in 0..<60 {
            usleep(50_000)
            if let sup, kill(sup, 0) == 0 { continue }
            if let port, listens(port) { continue }
            gone = true
            break
        }
        print("after close: supervisor gone and local port closed: \(gone)")
        return gone ? 0 : 2
    }

    private static func listens(_ port: Int) -> Bool {
        let s = Socket(host: "127.0.0.1", port: port, timeout: 1)
        do { try s.connect(); s.close(); return true } catch { return false }
    }
}
