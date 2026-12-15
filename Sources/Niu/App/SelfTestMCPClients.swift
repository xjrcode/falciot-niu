import Foundation

/// Checks of Settings › MCP › Client setup (MCPClients.swift). Never runs a real client and never reads the person's
/// configuration: a temporary home, and fake `claude` / `codex` executables (shell scripts in a temporary folder that
/// record their arguments, standard input and `HOME`, and keep a pretend state under that home). Every token is
/// invented.
enum SelfTestMCPClients {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("niu-mcpclients-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        toml(check)
        claudeOutput(check)
        claude(root, check)
        codex(root, check)
        locating(root, check)
        runner(root, check)
        model(root, check)
    }

    static let token = "selftest-token-0123456789abcdef0123456789abcdef"
    static let target = MCPClientTarget(name: "niu", url: "http://127.0.0.1:7398/mcp", token: token)

    // MARK: fixtures

    /// A temporary home with a `bin` folder for fake executables, and the environment that only looks there.
    struct Sandbox {
        let home: URL, bin: URL, log: URL
        var env: MCPClientEnvironment

        init(_ root: URL, _ name: String) {
            let base = root.appendingPathComponent(name, isDirectory: true)
            home = base.appendingPathComponent("home", isDirectory: true)
            bin = base.appendingPathComponent("bin", isDirectory: true)
            log = base.appendingPathComponent("calls.log")
            try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            env = MCPClientEnvironment(home: home, searchDirectories: [bin], variables: ["FAKE_LOG": log.path],
                                       loginShell: nil, runner: MCPProcessRunner(), timeout: 15,
                                       receipts: .memory())
        }

        func install(_ name: String, _ script: String) {
            let u = bin.appendingPathComponent(name)
            FileManager.default.createFile(atPath: u.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
        }

        func flag(_ name: String, _ on: Bool) {
            let u = home.appendingPathComponent(name)
            if on { FileManager.default.createFile(atPath: u.path, contents: Data()) } else { try? FileManager.default.removeItem(at: u) }
        }

        /// The recorded calls: each one's arguments, one per line, after a `--call` line.
        var calls: [[String]] {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            var out: [[String]] = []
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if line == "--call" { out.append([]) } else if !out.isEmpty, !line.isEmpty { out[out.count - 1].append(String(line)) }
            }
            return out
        }

        func clearLog() { try? FileManager.default.removeItem(at: log) }
        func read(_ path: String) -> String? { try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) }
    }

    /// A fake `claude`: `--version`, `mcp get|add-json|add|remove` on a pretend user-scope entry in `$HOME/.fake-claude-entry`.
    /// `$HOME/.fake-old` makes it 2.1.200 (no JSON on standard input); `$HOME/.fake-fail` makes every change fail with
    /// a message that repeats what it was given.
    static let fakeClaude = #"""
    #!/bin/sh
    { echo --call; for a in "$@"; do echo "$a"; done; echo "HOME=$HOME"; } >> "$FAKE_LOG"
    entry="$HOME/.fake-claude-entry"
    write_entry() {
      printf 'niu:\n  Scope: User config (available in all your projects)\n  Status: \342\234\230 Failed to connect\n  Type: http\n  URL: %s\n  Headers:\n    Authorization: %s\n\nTo remove this server, run: claude mcp remove niu -s user\n' "$1" "$2" > "$entry"
    }
    if [ "$1" = "--version" ]; then
      if [ -f "$HOME/.fake-old" ]; then echo "2.1.200 (Claude Code)"; else echo "2.1.345 (Claude Code)"; fi; exit 0
    fi
    case "$2" in
    get)
      if [ -f "$entry" ]; then cat "$entry"; exit 0; fi
      echo "No MCP server named \"$3\". Configured servers: " >&2; exit 1 ;;
    add-json)
      cat > "$HOME/.fake-claude-stdin"
      if [ -f "$HOME/.fake-fail" ]; then echo "Invalid configuration: $(cat "$HOME/.fake-claude-stdin")" >&2; exit 1; fi
      if [ -f "$entry" ]; then echo "MCP server $5 already exists in user config" >&2; exit 1; fi
      url=$(sed -n 's/.*"url":"\([^"]*\)".*/\1/p' "$HOME/.fake-claude-stdin")
      auth=$(sed -n 's/.*"Authorization":"\([^"]*\)".*/\1/p' "$HOME/.fake-claude-stdin")
      write_entry "$url" "$auth"; echo "Added http MCP server $5 to user config" ;;
    add)
      if [ -f "$HOME/.fake-fail" ]; then echo "failed: ${10}" >&2; exit 1; fi
      write_entry "$8" "${10#Authorization: }"; echo "Added HTTP MCP server $7" ;;
    remove)
      if [ -f "$HOME/.fake-fail" ]; then echo "Could not remove: permission denied" >&2; exit 1; fi
      if [ -f "$entry" ]; then rm "$entry"; echo "Removed MCP server $3 from user config"; exit 0; fi
      echo "No MCP server named \"$3\" in user scope" >&2; exit 1 ;;
    esac
    """#

    /// A fake `codex`: `mcp remove <name>` takes the `[mcp_servers.<name>]` tables out of `$HOME/.codex/config.toml`.
    static let fakeCodex = #"""
    #!/bin/sh
    { echo --call; for a in "$@"; do echo "$a"; done; echo "HOME=$HOME"; } >> "$FAKE_LOG"
    if [ -f "$HOME/.fake-fail" ]; then echo "Error: failed to load config: invalid TOML" >&2; exit 1; fi
    if [ "$1 $2" = "mcp remove" ]; then
      f="$HOME/.codex/config.toml"
      if [ -f "$f" ]; then
        awk -v n="$3" 'BEGIN{s=0} /^\[/{s=(index($0,"[mcp_servers." n "]")==1 || index($0,"[mcp_servers." n ".")==1)} !s{print}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
      fi
      echo "Removed global MCP server '$3'."
    fi
    """#

    // MARK: TOML

    private static func toml(_ check: (Bool, String) -> Void) {
        let valid = #"""
        # a comment
        model = "o4" # trailing
        n = 1_000
        hex = 0xDEAD_beef
        f = -3.5e+2
        inf_ = -inf
        when = 1979-05-27 07:32:00Z
        day = 1979-05-27
        t = 07:32:00.5
        ok = true
        list = [ 1, 2,
          3, # comment in an array
        ]
        lit = 'C:\path'
        multi = """
        one \
          two"""
        multi_lit = '''a''b'''
        "quoted key" = "a\tb\u00e9"
        a.b.c = 1

        [mcp_servers.other]
        url = "https://example.com/mcp"
        http_headers = { "X-Key" = "v", nested.deep = 2 }

        [[profiles]]
        name = "p1"
        [[profiles]]
        name = "p2"
        """#
        do {
            let d = try TOMLDocument(valid)
            let leaves = d.leaves()
            func value(_ p: [String]) -> TOMLDocument.Value? { leaves.first { $0.path == p }?.value }
            check(value(["multi"]) == .string("one two") && value(["lit"]) == .string(#"C:\path"#)
                  && value(["multi_lit"]) == .string("a''b") && value(["quoted key"]) == .string("a\tbé"),
                  "toml: basic, literal and multi-line strings read as written (escapes, line-ending backslash)")
            check(value(["a", "b", "c"]) == .integer("1") && value(["mcp_servers", "other", "http_headers", "nested", "deep"]) == .integer("2")
                  && value(["mcp_servers", "other", "http_headers", "X-Key"]) == .string("v"),
                  "toml: dotted keys and inline tables open into paths")
            check(value(["profiles", "[1]", "name"]) == .string("p2") && d.headers.count == 3,
                  "toml: arrays of tables are told apart by element")
            check(value(["when"]) == .datetime("1979-05-27 07:32:00Z") && value(["inf_"]) == .float("-inf")
                  && value(["list"]) == .array([.integer("1"), .integer("2"), .integer("3")]),
                  "toml: dates, special floats and multi-line arrays")
        } catch {
            check(false, "toml: a valid file parses (\(error.description))")
        }
        let crlf = "a = 1\r\n[t]\r\nb = \"x\"\r\n"
        check((try? TOMLDocument(crlf))?.pairs.count == 2, "toml: CRLF line breaks")
        let invalid: [(String, String)] = [
            ("a = 1\na = 2\n", "a key defined twice"), ("[t]\n[t]\n", "a table defined twice"), ("a = \"open\n", "an unclosed string"),
            ("a = nope\n", "a bare word as value"), ("a 1\n", "a missing ="), ("a = 1 b = 2\n", "two pairs on one line"),
            ("a = [1 2]\n", "an array without commas"), ("a = { b = 1, b = 2 }\n", "a key twice in an inline table"),
            ("[a\n", "an unclosed header"), ("a = \"\\q\"\n", "an invalid escape"), ("a = 01\n", "a leading zero"),
            ("a = \"x\u{01}\"\n", "a control character in a string"),
        ]
        for (text, what) in invalid {
            var line = 0
            do { _ = try TOMLDocument(text) } catch { line = error.line }
            check(line > 0, "toml: refuses \(what)")
        }
        do { _ = try TOMLDocument("x = 1\n\ny = [\n1,\n2\nz\n]\n") } catch {
            check(error.line == 6, "toml: an error names its line (\(error.description))")
        }
    }

    // MARK: Claude Code

    /// The report of `claude mcp get` as Claude Code 2.1.345 printed it (run once with HOME set to a temporary folder).
    static let realGetOutput = """
    niu:
      Scope: User config (available in all your projects)
      Status: ✘ Failed to connect
      Issue: ECONNREFUSED: Unable to connect. Is the computer able to access the url?
      Type: http
      URL: http://127.0.0.1:7398/mcp
      Headers:
        Authorization: Bearer \(token)

    To remove this server, run: claude mcp remove niu -s user
    """

    private static func claudeOutput(_ check: (Bool, String) -> Void) {
        check(ClaudeCodeClient.state(get: realGetOutput, target) == .added, "claude: get's report with this URL and token reads as added")
        let other = MCPClientTarget(name: "niu", url: target.url, token: "another-token")
        check(ClaudeCodeClient.state(get: realGetOutput, other) == .stale, "claude: another token reads as needing an update")
        let moved = MCPClientTarget(name: "niu", url: "http://127.0.0.1:7400/mcp", token: token)
        check(ClaudeCodeClient.state(get: realGetOutput, moved) == .stale, "claude: another port reads as needing an update")
        let local = realGetOutput.replacingOccurrences(of: "User config (available in all your projects)", with: "Local config (private to you in this project)")
        check(ClaudeCodeClient.state(get: local, target) == .notAdded, "claude: an entry of one project (local scope) is not this app's")
        // The header's value printed hidden: only what this app wrote tells whether it is current.
        let hidden = realGetOutput.replacingOccurrences(of: "Bearer \(token)", with: "[hidden]")
        check(ClaudeCodeClient.state(get: hidden, target) == .stale
              && ClaudeCodeClient.state(get: hidden, target, receipt: target.fingerprint) == .added
              && ClaudeCodeClient.state(get: hidden, other, receipt: target.fingerprint) == .stale
              && ClaudeCodeClient.state(get: hidden, moved, receipt: moved.fingerprint) == .stale,
              "claude: a hidden token reads as added only when this app wrote the current address and token")
        check(!target.fingerprint.contains(token) && target.fingerprint != other.fingerprint && target.fingerprint.count == 64,
              "claude: the fingerprint kept of what was written does not hold the token")
        check(ClaudeCodeClient.version("2.1.345 (Claude Code)") == [2, 1, 345] && ClaudeCodeClient.version("nothing") == nil,
              "claude: reads its version")
    }

    private static func claude(_ root: URL, _ check: (Bool, String) -> Void) {
        let box = Sandbox(root, "claude")
        let client = ClaudeCodeClient()
        check(MCPClientSetup.probe(client, target, in: box.env) == .notInstalled, "claude: no executable → not installed (and nothing run)")
        box.install("claude", fakeClaude)
        check(MCPClientSetup.look(client, target, in: box.env) == .unchecked && box.calls.isEmpty,
              "claude: when the page appears, installed → unchecked, and nothing is run")
        check(MCPClientSetup.probe(client, target, in: box.env) == .notAdded, "claude: Check Status, not there → not added")
        box.clearLog()

        let added = try? MCPClientSetup.perform(.add, client, target, in: box.env)
        let addCall = box.calls.first { $0.starts(with: ["mcp", "add-json"]) } ?? []
        check(added == .added, "claude: Add registers the server and reads it back as added")
        check(addCall.prefix(6) == ["mcp", "add-json", "--scope", "user", "niu", "-"],
              "claude: Add runs `claude mcp add-json --scope user niu -` (\(addCall.prefix(6).joined(separator: " ")))")
        check(!box.calls.joined().joined(separator: "\n").contains(token), "claude: the token is never on a command line")
        let stdin = box.read(".fake-claude-stdin") ?? ""
        check(stdin.contains("\"Authorization\":\"Bearer \(token)\"") && stdin.contains("\"url\":\"http://127.0.0.1:7398/mcp\"")
              && stdin.contains("\"type\":\"http\""), "claude: the JSON on standard input carries the URL and the header")
        check(box.calls.allSatisfy { $0.last == "HOME=" + box.home.path }, "claude: every call gets the given home as HOME")
        check(MCPClientSetup.probe(client, target, in: box.env) == .added, "claude: already added → added")
        check(box.env.receipts.load(client.id) == target.fingerprint, "claude: Add keeps the fingerprint of what it wrote")
        box.clearLog()
        check((try? MCPClientSetup.perform(.add, client, target, in: box.env)) == .added
              && box.calls.map { $0.prefix(2).joined(separator: " ") } == ["mcp get"],
              "claude: Add on an entry already there and current only reads it")

        let newToken = MCPClientTarget(name: "niu", url: target.url, token: "selftest-token-new-ffffffffffffffffffffffffffffffff")
        check(MCPClientSetup.probe(client, newToken, in: box.env) == .stale, "claude: a new token → needs update")
        box.clearLog()
        let updated = try? MCPClientSetup.perform(.update, client, newToken, in: box.env)
        let verbs = box.calls.map { $0.prefix(2).joined(separator: " ") }.filter { $0.hasPrefix("mcp ") && $0 != "mcp get" }
        check(updated == .added && verbs == ["mcp remove", "mcp add-json"], "claude: Update removes and adds again (\(verbs))")
        let staleAgain = MCPClientTarget(name: "niu", url: "http://127.0.0.1:7400/mcp", token: newToken.token)
        box.clearLog()
        let readded = try? MCPClientSetup.perform(.add, client, staleAgain, in: box.env)
        let addVerbs = box.calls.map { $0.prefix(2).joined(separator: " ") }.filter { $0.hasPrefix("mcp ") && $0 != "mcp get" }
        check(readded == .added && addVerbs == ["mcp remove", "mcp add-json"], "claude: Add on a stale entry updates it (\(addVerbs))")
        _ = try? MCPClientSetup.perform(.update, client, newToken, in: box.env)

        box.clearLog()
        let removed = try? MCPClientSetup.perform(.remove, client, newToken, in: box.env)
        check(removed == .notAdded && box.calls.contains(["mcp", "remove", "niu", "--scope", "user", "HOME=" + box.home.path]),
              "claude: Remove runs `claude mcp remove niu --scope user` and reads back not added")
        check((try? client.remove(target, executable: box.bin.appendingPathComponent("claude"), in: box.env)) != nil,
              "claude: removing what is not there is not an error")

        box.flag(".fake-fail", true)
        var message = ""
        do { _ = try MCPClientSetup.perform(.add, client, target, in: box.env) } catch { message = error.localizedDescription }
        check(message.hasPrefix(String(format: L("%@ failed: %@"), "Claude Code", "Invalid configuration:")), "claude: a failing tool's own message is shown (\(message.prefix(60))…)")
        check(!message.contains(token) && message.contains("••••••"), "claude: the token is taken out of a tool's message")
        box.flag(".fake-fail", false)

        box.flag(".fake-old", true)
        box.clearLog()
        let old = try? MCPClientSetup.perform(.add, client, target, in: box.env)
        let oldCall = box.calls.first { $0.starts(with: ["mcp", "add"]) } ?? []
        check(old == .added && oldCall.prefix(10) == ["mcp", "add", "--transport", "http", "--scope", "user", "niu", target.url, "--header",
                                                      "Authorization: Bearer \(token)"],
              "claude: before 2.1.327 Add passes the header as an argument")
        box.flag(".fake-old", false)
    }

    // MARK: Codex

    private static func codex(_ root: URL, _ check: (Bool, String) -> Void) {
        let box = Sandbox(root, "codex")
        let client = CodexClient()
        let fm = FileManager.default
        let config = box.home.appendingPathComponent(".codex/config.toml")
        let backup = URL(fileURLWithPath: config.path + ".niu-backup")
        check(MCPClientSetup.probe(client, target, in: box.env) == .notInstalled, "codex: no executable → not installed")
        box.install("codex", fakeCodex)
        check(MCPClientSetup.probe(client, target, in: box.env) == .notAdded, "codex: no config.toml → not added")
        check(MCPClientSetup.look(client, target, in: box.env) == .notAdded && box.calls.isEmpty,
              "codex: when the page appears the state is read from the file, nothing run")

        // No file yet: made with the table only, owner-only.
        check((try? MCPClientSetup.perform(.add, client, target, in: box.env)) == .added, "codex: Add with no config.toml creates it")
        let created = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        let mode = ((try? fm.attributesOfItem(atPath: config.path))?[.posixPermissions] as? NSNumber)?.intValue
        check(created == CodexConfigEdit.block(target) && mode == 0o600 && !fm.fileExists(atPath: backup.path),
              "codex: the new file holds only this app's table, 0600, no backup of nothing")
        check(box.calls.isEmpty, "codex: Add edits the file and runs nothing")

        // A file of the person's: every other byte stays.
        let mine = "# my settings\nmodel = \"o4-mini\"   # keep this comment\n\n[mcp_servers.other]\ncommand = \"npx\"\nargs = [\"-y\", \"x\"]\n\n[profiles.fast]\nmodel = \"o3\"\n"
        try? mine.write(to: config, atomically: true, encoding: .utf8)
        _ = chmod(config.path, 0o640)
        check((try? MCPClientSetup.perform(.add, client, target, in: box.env)) == .added, "codex: Add to an existing config.toml")
        let afterAdd = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        check(afterAdd == mine + "\n" + CodexConfigEdit.block(target), "codex: Add appends the table and keeps the file byte for byte")
        check((try? String(contentsOf: backup, encoding: .utf8)) == mine, "codex: the first change leaves a backup of the file as it was")
        let keptMode = ((try? fm.attributesOfItem(atPath: config.path))?[.posixPermissions] as? NSNumber)?.intValue
        check(keptMode == 0o640, "codex: the file keeps its permissions")
        check(MCPClientSetup.probe(client, target, in: box.env) == .added, "codex: already added → added")
        check(MCPClientSetup.look(client, target, in: box.env) == .added && box.calls.isEmpty, "codex: … also with nothing run")

        // Stale: another token; Update replaces the table where it is.
        let newToken = MCPClientTarget(name: "niu", url: target.url, token: "selftest-token-new-ffffffffffffffffffffffffffffffff")
        let staleText = mine.replacingOccurrences(of: "[profiles.fast]", with: CodexConfigEdit.block(target) + "\n[profiles.fast]")
        try? staleText.write(to: config, atomically: true, encoding: .utf8)
        check(MCPClientSetup.probe(client, newToken, in: box.env) == .stale, "codex: another token → needs update")
        check((try? MCPClientSetup.perform(.update, client, newToken, in: box.env)) == .added, "codex: Update brings it up to date")
        let afterUpdate = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        check(afterUpdate == mine.replacingOccurrences(of: "[profiles.fast]", with: CodexConfigEdit.block(newToken) + "\n[profiles.fast]"),
              "codex: Update rewrites the table in its place, nothing else")
        check((try? String(contentsOf: backup, encoding: .utf8)) == mine, "codex: a later change keeps the first backup")

        // Entries written by hand in other shapes: dotted keys, sub-tables, switched off.
        let shapes = "[mcp_servers]\nniu.url = \"\(target.url)\"\nniu.http_headers.authorization = \"Bearer \(token)\"\nother = { command = \"x\" }\n"
        try? shapes.write(to: config, atomically: true, encoding: .utf8)
        check(MCPClientSetup.probe(client, target, in: box.env) == .added, "codex: an entry written with dotted keys reads as added")
        check((try? MCPClientSetup.perform(.update, client, newToken, in: box.env)) == .added
              && ((try? String(contentsOf: config, encoding: .utf8)) ?? "").hasPrefix("[mcp_servers]\nother = { command = \"x\" }\n\n[mcp_servers.niu]"),
              "codex: Update takes the dotted lines out and adds the table")
        let off = CodexConfigEdit.block(target) + "enabled = false\n"
        try? off.write(to: config, atomically: true, encoding: .utf8)
        check(MCPClientSetup.probe(client, target, in: box.env) == .stale, "codex: an entry switched off reads as needing an update")
        let sub = "[mcp_servers.niu]\nurl = \"\(target.url)\"\n\n[mcp_servers.niu.http_headers]\nAuthorization = \"Bearer \(token)\"\n\n[x]\ny = 1\n"
        try? sub.write(to: config, atomically: true, encoding: .utf8)
        check(MCPClientSetup.probe(client, target, in: box.env) == .added, "codex: an entry with a [..http_headers] sub-table reads as added")

        // Remove: through `codex mcp remove`.
        try? afterAdd.write(to: config, atomically: true, encoding: .utf8)
        box.clearLog()
        check((try? MCPClientSetup.perform(.remove, client, target, in: box.env)) == .notAdded, "codex: Remove → not added")
        check(box.calls == [["mcp", "remove", "niu", "HOME=" + box.home.path]], "codex: Remove runs `codex mcp remove niu`")

        // A file that does not parse: shown, and never written.
        let broken = "model = \"o4\n[mcp_servers.niu]\n"
        try? broken.write(to: config, atomically: true, encoding: .utf8)
        try? fm.removeItem(at: backup)
        var brokenMessage = "?"
        do { _ = try TOMLDocument(broken) } catch {
            brokenMessage = String(format: L("%@ does not parse (%@). Nothing was changed; fix the file or add the entry by hand."), MCPConfigFile.display(config), error.description)
        }
        if case .failed(let m) = MCPClientSetup.probe(client, target, in: box.env) {
            check(m == brokenMessage && m.contains(String(format: L("line %d: %@"), 1, "")), "codex: a config.toml that does not parse is reported (\(m.prefix(70))…)")
        } else {
            check(false, "codex: a config.toml that does not parse is reported")
        }
        var refused = false
        do { _ = try MCPClientSetup.perform(.add, client, target, in: box.env) } catch { refused = true }
        check(refused && (try? String(contentsOf: config, encoding: .utf8)) == broken && !fm.fileExists(atPath: backup.path),
              "codex: Add refuses a file that does not parse and leaves it (and makes no backup)")

        // mcp_servers as an inline table: refused, untouched.
        let inline = "mcp_servers = { other = { command = \"x\" } }\n"
        try? inline.write(to: config, atomically: true, encoding: .utf8)
        var inlineMessage = ""
        do { _ = try MCPClientSetup.perform(.add, client, target, in: box.env) } catch { inlineMessage = error.localizedDescription }
        check(inlineMessage == L("config.toml writes mcp_servers in a form that can't be changed safely (an inline table or an array of tables). Nothing was changed; add the entry by hand.") && (try? String(contentsOf: config, encoding: .utf8)) == inline,
              "codex: mcp_servers written as an inline table is refused, untouched")

        // A failing tool.
        try? afterAdd.write(to: config, atomically: true, encoding: .utf8)
        box.flag(".fake-fail", true)
        var failure = ""
        do { _ = try MCPClientSetup.perform(.remove, client, target, in: box.env) } catch { failure = error.localizedDescription }
        check(failure == String(format: L("%@ failed: %@"), "Codex", "Error: failed to load config: invalid TOML"), "codex: a failing tool's own message is shown")
        box.flag(".fake-fail", false)

        // A config.toml that is a symbolic link (dotfiles): the file it points at is edited, the link stays.
        let real = box.home.appendingPathComponent("dotfiles/codex.toml")
        try? fm.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? mine.write(to: real, atomically: true, encoding: .utf8)
        try? fm.removeItem(at: config)
        try? fm.createSymbolicLink(at: config, withDestinationURL: real)
        _ = try? MCPClientSetup.perform(.add, client, target, in: box.env)
        let isLink = (try? fm.destinationOfSymbolicLink(atPath: config.path)) != nil
        check(isLink && (try? String(contentsOf: real, encoding: .utf8)) == mine + "\n" + CodexConfigEdit.block(target),
              "codex: through a symbolic link the target is edited and the link stays")

        // CODEX_HOME moves the file (the same one `codex mcp remove` edits).
        var moved = box.env
        moved.variables["CODEX_HOME"] = box.home.appendingPathComponent("elsewhere").path
        check(CodexClient.configFile(moved).path == box.home.appendingPathComponent("elsewhere/config.toml").path,
              "codex: CODEX_HOME is followed")
    }

    // MARK: locating and running

    private static func locating(_ root: URL, _ check: (Bool, String) -> Void) {
        var box = Sandbox(root, "locate")
        let elsewhere = box.home.appendingPathComponent("nvm/bin", isDirectory: true)
        try? FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let hidden = elsewhere.appendingPathComponent("claude")
        FileManager.default.createFile(atPath: hidden.path, contents: Data(fakeClaude.utf8), attributes: [.posixPermissions: 0o755])
        check(box.env.locate(["claude"]) == nil, "locate: not in the search folders and no login shell → not found")
        // A fake login shell: records its arguments and answers `command -v` with noise, an alias and the path.
        let shell = box.bin.appendingPathComponent("fake-shell")
        let script = "#!/bin/sh\n{ echo --call; for a in \"$@\"; do echo \"$a\"; done; } >> \"$FAKE_LOG\"\necho 'Welcome!'\necho \"alias ll='ls -l'\"\necho '\(hidden.path)'\n"
        FileManager.default.createFile(atPath: shell.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
        box.env.loginShell = shell
        check(box.env.locate(["claude"], askShell: false) == nil && box.calls.isEmpty,
              "locate: when the page appears the login shell is not asked")
        check(MCPClientSetup.look(ClaudeCodeClient(), target, in: box.env) == .notInstalled && box.calls.isEmpty,
              "locate: … so a client only the shell knows reads not installed until Check Again")
        check(box.env.locate(["claude"])?.path == hidden.path, "locate: the login shell's `command -v` is the fallback (after a click)")
        check(box.calls.first == ["-l", "-c", "command -v -- \"$1\"", "niu-locate", "claude"],
              "locate: the name goes to the shell as an argument, never into the command text")
        box.env.searchDirectories = [elsewhere]
        box.clearLog()
        check(box.env.locate(["claude"])?.path == hidden.path && box.calls.isEmpty, "locate: found in a search folder → no shell")
        let dirs = MCPClientEnvironment.standardDirectories(home: URL(fileURLWithPath: "/Users/someone"), path: "/usr/bin:/opt/homebrew/bin")
        check(dirs.map(\.path).prefix(4) == ["/Users/someone/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/Users/someone/.npm-global/bin"]
              && dirs.filter { $0.path == "/opt/homebrew/bin" }.count == 1 && dirs.last?.path == "/usr/bin",
              "locate: the usual folders first, then PATH, each once")
    }

    private static func runner(_ root: URL, _ check: (Bool, String) -> Void) {
        var box = Sandbox(root, "runner")
        box.install("slow", "#!/bin/sh\necho started\nsleep 30\n")
        box.env.timeout = 1
        let start = Date()
        let r = try? box.env.run(box.bin.appendingPathComponent("slow"), [])
        check(r?.timedOut == true && Date().timeIntervalSince(start) < 6, "runner: a tool that does not finish is stopped after its time")
        if let r { check(MCPClientSetup.toolFailure("Codex", r, target) == String(format: L("%@ did not answer in time."), "Codex"), "runner: … and said so") }
        box.install("noisy", "#!/bin/sh\nhead -c 300000 /dev/zero | tr '\\0' x >&2\necho out\nexit 4\n")
        box.env.timeout = 10
        let n = try? box.env.run(box.bin.appendingPathComponent("noisy"), [])
        check(n?.status == 4 && n?.stdout == "out\n" && (n?.stderr.count ?? 0) == 300_000, "runner: large standard error does not block")
        box.install("deaf", "#!/bin/sh\nexit 0\n")
        let deaf = try? box.env.run(box.bin.appendingPathComponent("deaf"), [], input: Data(repeating: 0x41, count: 1_000_000))
        check(deaf?.status == 0, "runner: a tool that does not read its input neither blocks nor kills the app")
        let vars = box.env.toolVariables(for: URL(fileURLWithPath: "/opt/tools/bin/claude"))
        check(vars["HOME"] == box.home.path && vars["PATH"]?.hasPrefix("/opt/tools/bin:" + box.bin.path) == true,
              "runner: HOME is the given home and PATH starts with the tool's own folder")
    }

    // MARK: the rows

    @MainActor
    private static func model(_ root: URL, _ check: (Bool, String) -> Void) {
        let demo = MCPClientsModel(mode: .demo)
        check(demo.rows.map(\.state) == [.added, .notAdded], "rows: a screenshot run shows invented states")
        demo.refresh(target)
        demo.perform(.add, "codex", target)
        check(demo.rows.map(\.state) == [.added, .notAdded] && !demo.rows.contains { $0.busy }, "rows: … and runs nothing")
        check(MCPClientsModel.demoStates("stale,notInstalled") == [.stale, .notInstalled], "rows: the demo states can be chosen")

        var box = Sandbox(root, "rows")
        box.install("claude", fakeClaude)
        // A login shell that would be noticed if it ran.
        let shell = box.bin.appendingPathComponent("fake-shell")
        FileManager.default.createFile(atPath: shell.path, contents: Data("#!/bin/sh\necho --call >> \"$FAKE_LOG\"\necho shell >> \"$FAKE_LOG\"\n".utf8),
                                       attributes: [.posixPermissions: 0o755])
        box.env.loginShell = shell
        let live = MCPClientsModel(mode: .live, environment: box.env)
        live.refresh(target)
        check(spin(15) { live.rows.allSatisfy { $0.state != .unknown } }
              && live.rows.map(\.state) == [.unchecked, .notInstalled], "rows: when the page appears every client is looked at")
        check(box.calls.isEmpty, "rows: … and nothing is run (no client tool, no login shell)")
        live.perform(.check, "claude-code", target)
        check(spin(15) { !live.rows[0].busy } && live.rows[0].state == .notAdded, "rows: Check Status runs the tool → not added")
        live.perform(.add, "claude-code", target)
        check(live.rows[0].busy, "rows: the row is busy while its tool runs")
        check(spin(15) { !live.rows[0].busy } && live.rows[0].state == .added && live.rows[0].message == nil, "rows: Add → added")
        box.flag(".fake-fail", true)
        live.perform(.remove, "claude-code", target)
        check(spin(15) { !live.rows[0].busy } && live.rows[0].message?.contains("permission denied") == true,
              "rows: a failure shows the tool's message under the row")
        check(spin(15) { live.rows[0].state == .added && !live.rows[0].busy } && live.rows[0].message?.contains("permission denied") == true,
              "rows: … and the state is read again, the message kept")
        box.flag(".fake-fail", false)
        box.clearLog()
        live.refresh(target)
        _ = spin(1) { false }
        check(box.calls.isEmpty && live.rows[1].state == .notInstalled && live.rows[0].state == .added,
              "rows: the page appearing again runs nothing and keeps what a click read for the same target")
        let other = MCPClientTarget(name: "niu", url: target.url, token: "selftest-token-other-0000000000000000000000000000")
        live.refresh(other)
        check(spin(15) { live.rows[0].state == .unchecked } && box.calls.isEmpty, "rows: … but not for a new token")
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
