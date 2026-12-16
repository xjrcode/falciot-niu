import SwiftUI
import AppKit

// MARK: - Key browser

@Observable @MainActor
final class RedisKeysModel {
    let session: DBSession
    let driver: RedisDriver
    /// Not observed: the pattern field writes it on every keystroke, and observing that would redraw the
    /// whole key list. It is only read when a scan starts.
    @ObservationIgnored var pattern = "*"
    var typeFilter = ""
    var keys: [RedisKeyInfo] = []
    var cursor = "0"
    var scanning = false
    var selected: String?
    var info: RedisKeyInfo?
    var value: RedisValue = .none
    var length = 0
    /// Bumped every time `value` is loaded, so grids and editors know to take the new value.
    private(set) var valueVersion = 0
    /// The string value as loaded (formatted when `asJSON`); the editor keeps its own copy while typing.
    private(set) var stringText = ""
    var error: String?
    var asJSON = true
    /// The selected key's Value or its Info (kept across keys).
    var keyPane: RedisKeyPane = .value
    /// The selected key's Info (made when the key is selected; read when the Info pane is shown).
    private(set) var keyInfo: TableInfoModel?

    init(session: DBSession, driver: RedisDriver) {
        self.session = session
        self.driver = driver
        scan(reset: true)
    }

    var hasMore: Bool { cursor != "0" }

    func scan(reset: Bool) {
        if reset { cursor = "0"; keys = [] }
        let d = driver
        let match = pattern.isEmpty ? "*" : pattern
        let type = typeFilter.isEmpty ? nil : typeFilter
        let start = cursor
        scanning = true
        Task {
            defer { scanning = false }
            do {
                let (found, next) = try await session.perform { () -> ([RedisKeyInfo], String) in
                    var collected: [String] = [], cur = start
                    repeat {
                        let r = try d.scan(cursor: cur, match: match, count: 1000, type: type)
                        collected += r.keys
                        cur = r.next
                    } while cur != "0" && collected.count < 500
                    let infos = try d.keyInfo(Array(Set(collected)).sorted())
                    return (infos, cur)
                }
                let existing = Set(keys.map(\.key))
                keys += found.filter { !existing.contains($0.key) }
                cursor = next
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    func select(_ key: String?) {
        selected = key
        guard let key, let i = keys.first(where: { $0.key == key }) else { value = .none; info = nil; keyInfo = nil; return }
        info = i
        keyInfo = Self.infoModel(session: session, driver: driver, key: key)
        load(i)
    }

    /// One key's Info: type, length, MEMORY USAGE, TTL, encoding and idle time (read-only commands).
    static func infoModel(session: DBSession, driver: RedisDriver, key: String) -> TableInfoModel {
        let read: @MainActor () async throws -> TableInfo = {
            try await session.perform { TableInfoReader.redis(try driver.keyFacts(key)) }
        }
        return TableInfoModel(read: read, count: nil)
    }

    func load(_ i: RedisKeyInfo) {
        let d = driver
        Task {
            do {
                let (v, n, fresh) = try await session.perform { () -> (RedisValue, Int, RedisKeyInfo?) in
                    let fresh = try d.keyInfo([i.key]).first
                    let type = fresh?.type ?? i.type
                    return (try d.loadValue(key: i.key, type: type), (try? d.length(key: i.key, type: type)) ?? 0, fresh)
                }
                guard selected == i.key else { return }
                if let fresh { info = fresh }
                value = v
                length = n
                valueVersion += 1
                if case .string(let data) = v {
                    let s = String(data: data, encoding: .utf8) ?? "0x" + [UInt8](data).hex
                    stringText = asJSON ? prettyJSONIfPossible(s) : s
                } else if case .json(let s) = v {
                    stringText = prettyJSONIfPossible(s)
                }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    func reloadSelected() {
        if let i = info { load(i) }
        if keyPane == .info { keyInfo?.load() }
    }

    /// Runs one command for the selected key, then reloads it.
    func run(_ args: [String], reloadList: Bool = false) {
        let d = driver
        Task {
            do {
                _ = try await session.perform(origin: .user) { try d.command(args) }
                if reloadList { scan(reset: true) }
                reloadSelected()
            } catch { self.error = error.localizedDescription }
        }
    }

    func saveString(_ edited: String) {
        guard let k = selected else { return }
        var text = edited
        if asJSON, let d = text.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d),
           let compact = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]),
           let s = String(data: compact, encoding: .utf8) { text = s }
        if info?.type == "ReJSON-RL" { run(["JSON.SET", k, "$", text]) } else { run(["SET", k, text, "KEEPTTL"]) }
    }

    func delete() {
        guard let k = selected else { return }
        let d = driver
        Task {
            do {
                _ = try await session.perform(origin: .user) { try d.command(["DEL", k]) }
                keys.removeAll { $0.key == k }
                select(nil)
            } catch { self.error = error.localizedDescription }
        }
    }

    func rename(to newName: String) {
        guard let k = selected, !newName.isEmpty, newName != k else { return }
        let d = driver
        Task {
            do {
                _ = try await session.perform(origin: .user) { try d.command(["RENAME", k, newName]) }
                if let i = keys.firstIndex(where: { $0.key == k }) { keys[i].key = newName }
                select(newName)
            } catch { self.error = error.localizedDescription }
        }
    }

    func setTTL(_ seconds: Int?) {
        guard let k = selected else { return }
        if let s = seconds, s > 0 { run(["EXPIRE", k, String(s)]) } else { run(["PERSIST", k]) }
    }

    func create(key: String, type: String, field: String, value: String) {
        var cmd: [String]
        switch type {
        case "hash": cmd = ["HSET", key, field.isEmpty ? "field" : field, value]
        case "list": cmd = ["RPUSH", key, value]
        case "set": cmd = ["SADD", key, value]
        case "zset": cmd = ["ZADD", key, field.isEmpty ? "0" : field, value]
        case "stream": cmd = ["XADD", key, "*", field.isEmpty ? "field" : field, value]
        default: cmd = ["SET", key, value]
        }
        let d = driver, command = cmd
        Task {
            do {
                _ = try await session.perform(origin: .user) { try d.command(command) }
                let info = try await session.perform { try d.keyInfo([key]) }
                keys.removeAll { $0.key == key }
                keys.insert(contentsOf: info, at: 0)
                select(key)
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct RedisKeysView: View {
    @Bindable var model: RedisKeysModel
    @State private var showNew = false

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: L("Keys"), subtitle: model.session.config.name) {
                Button { showNew = true } label: { Label("New Key", systemImage: "plus") }
            }
            Divider()
            split
        }
        .appSheet(isPresented: $showNew) { NewRedisKeySheet { key, type, field, value in model.create(key: key, type: type, field: field, value: value) }.environment(\.locale, Localization.locale) }
    }

    private var split: some View {
        SidePaneSplit(edge: .leading, width: 340, minWidth: 240, maxWidth: 640) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    TextField("", text: Binding(get: { model.pattern }, set: { model.pattern = $0 }), prompt: Text("Pattern, e.g. user:*"))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.scan(reset: true) }
                    Picker("", selection: $model.typeFilter) {
                        Text("All types").tag("")
                        ForEach(["string", "hash", "list", "set", "zset", "stream"], id: \.self) { Text(verbatim: $0).tag($0) }
                    }.valuePopUp()
                    .labelsHidden().frame(width: 100)
                    .onChange(of: model.typeFilter) { _, _ in model.scan(reset: true) }
                }
                .controlSize(.small)
                .padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
                List(selection: Binding(get: { model.selected }, set: { model.select($0) })) {
                    ForEach(model.keys, id: \.key) { k in
                        HStack(spacing: 6) {
                            Text(shortType(k.type))
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .frame(width: 34)
                                .padding(.vertical, 1)
                                .background(Theme.redisTypeColor(k.type), in: RoundedRectangle(cornerRadius: 3))
                            Text(verbatim: k.key).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if k.ttlMs > 0 { Text(verbatim: ttlText(k.ttlMs)).font(.system(size: 10)).foregroundStyle(.orange) }
                        }
                        .tag(k.key)
                    }
                }
                .listStyle(.plain)
                Divider()
                BottomBar {
                    Button { model.scan(reset: true) } label: { Image(systemName: "arrow.clockwise") }.iconControl(L("Scan again"))
                    if model.scanning { ProgressView().controlSize(.mini) }
                    Spacer()
                    Text(verbatim: String(format: L("%d keys"), model.keys.count)).foregroundStyle(.secondary)
                    if model.hasMore { Button("Load More") { model.scan(reset: false) } }
                }
            }
        } main: {
            VStack(spacing: 0) {
                if let e = model.error { ErrorBanner(text: e) { model.error = nil } }
                if let info = model.info {
                    RedisValueEditor(model: model, info: info)
                } else {
                    Text("Select a key").foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func shortType(_ t: String) -> String {
        switch t { case "string": return "STR"; case "hash": return "HASH"; case "list": return "LIST"; case "set": return "SET"
        case "zset": return "ZSET"; case "stream": return "STRM"; case "ReJSON-RL": return "JSON"; default: return String(t.prefix(4)).uppercased() }
    }
}

func ttlText(_ ms: Int64) -> String {
    let s = ms / 1000
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

struct RedisValueEditor: View {
    let model: RedisKeysModel
    let info: RedisKeyInfo

    var body: some View {
        VStack(spacing: 0) {
            RedisKeyHeader(model: model, info: info)
            Divider()
            if model.keyPane == .info, let i = model.keyInfo {
                TableInfoPanel(model: i)
            } else {
                valuePane
            }
        }
    }

    @ViewBuilder private var valuePane: some View {
        VStack(spacing: 0) {
            switch model.value {
            case .string, .json:
                RedisStringEditor(model: model)
            case .hash(let pairs):
                pairTable(columns: [L("field"), L("value")], rows: pairs.map { [$0.0, $0.1] }) { row in
                    model.run(["HDEL", info.key, row[0] ?? ""])
                } onEdit: { row, col, v in
                    if col == 1 { model.run(["HSET", info.key, row[0] ?? "", v ?? ""]) }
                    else if let nv = v { model.run(["EVAL", "local v=redis.call('HGET',KEYS[1],ARGV[1]) redis.call('HDEL',KEYS[1],ARGV[1]) return redis.call('HSET',KEYS[1],ARGV[2],v)", "1", info.key, row[0] ?? "", nv]) }
                }
                RedisAddRow(fieldPrompt: L("field"), valuePrompt: L("value")) { f, v in model.run(["HSET", info.key, f, v]) }
            case .list(let items):
                pairTable(columns: [L("index"), L("value")], rows: items.enumerated().map { [String($0.offset), $0.element] }, numbers: [0]) { row in
                    model.run(["EVAL", "redis.call('LSET',KEYS[1],ARGV[1],'__niu_deleted__') return redis.call('LREM',KEYS[1],1,'__niu_deleted__')", "1", info.key, row[0] ?? "0"])
                } onEdit: { row, col, v in
                    if col == 1 { model.run(["LSET", info.key, row[0] ?? "0", v ?? ""]) }
                }
                RedisAddRow(fieldPrompt: nil, valuePrompt: L("value (appended to the end)")) { _, v in model.run(["RPUSH", info.key, v]) }
            case .set(let members):
                pairTable(columns: [L("member")], rows: members.map { [$0] }) { row in
                    model.run(["SREM", info.key, row[0] ?? ""])
                } onEdit: { row, _, v in
                    if let nv = v { model.run(["EVAL", "redis.call('SREM',KEYS[1],ARGV[1]) return redis.call('SADD',KEYS[1],ARGV[2])", "1", info.key, row[0] ?? "", nv]) }
                }
                RedisAddRow(fieldPrompt: nil, valuePrompt: L("member")) { _, v in model.run(["SADD", info.key, v]) }
            case .zset(let pairs):
                pairTable(columns: [L("member"), L("score")], rows: pairs.map { [$0.0, String($0.1)] }, numbers: [1]) { row in
                    model.run(["ZREM", info.key, row[0] ?? ""])
                } onEdit: { row, col, v in
                    if col == 1 { model.run(["ZADD", info.key, v ?? "0", row[0] ?? ""]) }
                }
                RedisAddRow(fieldPrompt: L("score"), valuePrompt: L("member")) { f, v in model.run(["ZADD", info.key, f.isEmpty ? "0" : f, v]) }
            case .stream(let entries):
                pairTable(columns: ["id", L("fields")], rows: entries.map { e in [e.id, e.fields.map { "\($0.0)=\($0.1)" }.joined(separator: "  ")] }) { row in
                    model.run(["XDEL", info.key, row[0] ?? ""])
                } onEdit: { _, _, _ in }
                RedisAddRow(fieldPrompt: L("field"), valuePrompt: L("value (new entry)")) { f, v in model.run(["XADD", info.key, "*", f.isEmpty ? "field" : f, v]) }
            case .none:
                Text("This key no longer exists").foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// `numbers`: the columns that always hold numbers (a list's indexes, a sorted set's scores), aligned as Settings
    /// says (`GridData.numberColumns`).
    private func pairTable(columns: [String], rows: [[String]], numbers: Set<Int> = [], onDelete: @escaping ([Cell]) -> Void,
                           onEdit: @escaping ([Cell], Int, Cell) -> Void) -> some View {
        let cells: [[Cell]] = rows.map { $0.map { Optional($0) } }
        var g = GridData(columns: columns.map { ColumnInfo(name: $0) }, rows: cells)
        g.numberColumns = numbers
        g.version = model.valueVersion
        g.rowSet = model.valueVersion   // read again: an edit typed for the old rows commits nothing
        return DataGrid(data: g, editable: true, callbacks: GridCallbacks(
            onEdit: { r, c, v in if r < cells.count { onEdit(cells[r], c, v) } },
            onDeleteRows: { idx in for r in idx where r < cells.count { onDelete(cells[r]) } }))
    }
}

/// Type, name (rename), size and TTL of the selected key. The two fields are local state of this view, so
/// typing in them redraws only this header, not the value grid under it.
private struct RedisKeyHeader: View {
    let model: RedisKeysModel
    let info: RedisKeyInfo
    @State private var renameText = ""
    @State private var ttlTextField = ""
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(info.type.uppercased()).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.redisTypeColor(info.type), in: RoundedRectangle(cornerRadius: 3))
                TextField("", text: $renameText, prompt: Text("Key")).font(.system(size: 15, weight: .semibold, design: .monospaced)).textFieldStyle(.plain)
                    .onSubmit { model.rename(to: renameText) }
                Spacer()
                SegmentedPicker(selection: Binding(get: { model.keyPane }, set: { model.keyPane = $0 }),
                                options: RedisKeyPane.allCases.map { ($0, L($0.rawValue)) })
                Button { model.reloadSelected() } label: { Image(systemName: "arrow.clockwise") }.iconControl(L("Reload"))
                Button { confirmDelete = true } label: { Image(systemName: "trash") }.iconControl(L("Delete key"))
            }
            HStack(spacing: 12) {
                Text(verbatim: String(format: L("Size: %d"), model.length)).font(.callout).foregroundStyle(.secondary)
                Text(verbatim: String(format: L("TTL: %@"), info.ttlMs > 0 ? ttlText(info.ttlMs) : L("none"))).font(.callout).foregroundStyle(.secondary)
                TextField("", text: $ttlTextField, prompt: Text("seconds")).textFieldStyle(.roundedBorder).frame(width: 80).controlSize(.small)
                Button("Set TTL") { model.setTTL(Int(ttlTextField)) }
                Button("Persist") { model.setTTL(nil) }.disabled(info.ttlMs <= 0)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .onAppear { renameText = info.key }
        .onChange(of: info.key) { _, k in renameText = k }
        .alert(String(format: L("Delete %@?"), info.key), isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { model.delete() }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// The string (or JSON) value of a key. The text being edited is local state, so typing redraws only
/// this editor, not the key list; it takes the loaded value again whenever the key is (re)loaded.
private struct RedisStringEditor: View {
    @Bindable var model: RedisKeysModel
    @State private var text = ""

    var body: some View {
        VStack(spacing: 0) {
            CodeEditor(text: $text, language: .json)
            Divider()
            BottomBar {
                Toggle("Format JSON", isOn: $model.asJSON).toggleStyle(.checkbox)
                    .onChange(of: model.asJSON) { _, _ in model.reloadSelected() }
                Spacer()
                Button("Reload") { model.reloadSelected() }
                Button("Save") { model.saveString(text) }.primaryButton()
            }
        }
        .onChange(of: model.valueVersion, initial: true) { _, _ in text = model.stringText }
    }
}

/// The "add" row under a collection value. Its fields are local state, so typing in them does not
/// rebuild the value grid above.
private struct RedisAddRow: View {
    let fieldPrompt: String?
    let valuePrompt: String
    let action: (_ field: String, _ value: String) -> Void
    @State private var newField = ""
    @State private var newValue = ""

    var body: some View {
        HStack(spacing: 6) {
            if let fieldPrompt { TextField("", text: $newField, prompt: Text(verbatim: fieldPrompt)).textFieldStyle(.roundedBorder).frame(width: 140) }
            TextField("", text: $newValue, prompt: Text(verbatim: valuePrompt)).textFieldStyle(.roundedBorder)
            Button("Add") { action(newField, newValue); newField = ""; newValue = "" }.disabled(newValue.isEmpty)
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct NewRedisKeySheet: View {
    var onCreate: (String, String, String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var type = "string"
    @State private var field = ""
    @State private var value = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New key").font(.headline)
            Form {
                TextField("Key", text: $key)
                Picker("Type", selection: $type) {
                    ForEach(["string", "hash", "list", "set", "zset", "stream"], id: \.self) { Text(verbatim: $0) }
                }.valuePopUp()
                if ["hash", "zset", "stream"].contains(type) {
                    TextField(type == "zset" ? L("Score") : L("Field"), text: $field)
                }
                TextField(type == "zset" ? L("Member") : L("Value"), text: $value, axis: .vertical).lineLimit(3...8)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { onCreate(key, type, field, value); dismiss() }.primaryAction().disabled(key.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 420)
    }
}

// MARK: - Console

@Observable @MainActor
final class RedisConsoleModel {
    let session: DBSession
    let driver: RedisDriver
    var input = ""
    var output: [(id: UUID, command: String, reply: String, ok: Bool)] = []
    @ObservationIgnored private var history: [String] = []
    /// The database index of the console's section: a `SELECT` typed here is undone after its reply, so the section's
    /// other tabs stay on theirs (open the other database from the sidebar to work in it). Nil: none.
    @ObservationIgnored var homeDB: Int?

    init(session: DBSession, driver: RedisDriver) {
        self.session = session
        self.driver = driver
    }

    func run() {
        let line = input.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        input = ""
        history.append(line)
        let args = RedisDriver.parseCommandLine(line)
        guard !args.isEmpty else { return }
        let d = driver, home = homeDB
        Task {
            do {
                let (r, left) = try await session.perform(origin: .user) { () throws -> (RESP, Int?) in
                    let r = try d.command(data: args)
                    guard let home, d.currentDB != home else { return (r, nil) }
                    let other = d.currentDB
                    try? d.select(home)
                    return (r, other)
                }
                var reply = r.display
                if let left, let home {
                    reply += "\n" + String(format: L("This console stays on db%d: open db%d from the sidebar to work in it."), home, left)
                }
                output.append((UUID(), line, reply, true))
            } catch {
                output.append((UUID(), line, L("(error)") + " " + error.localizedDescription, false))
            }
        }
    }
}

struct RedisConsoleView: View {
    @Bindable var model: RedisConsoleModel

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: L("Console"), subtitle: model.session.config.name) {
                Button("Clear") { model.output = [] }.disabled(model.output.isEmpty)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(model.output, id: \.id) { e in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "> " + e.command).font(Theme.codeMono).foregroundStyle(.secondary)
                                Text(verbatim: e.reply).font(Theme.codeMono).foregroundStyle(e.ok ? Color.primary : Color.red).textSelection(.enabled)
                            }
                            .id(e.id)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.output.count) { _, _ in if let l = model.output.last { proxy.scrollTo(l.id, anchor: .bottom) } }
            }
            .background(Color(nsColor: .textBackgroundColor))
            Divider()
            HStack {
                Text(verbatim: ">").font(Theme.codeMono).foregroundStyle(.secondary)
                TextField("", text: $model.input, prompt: Text(verbatim: "PING, GET key, HGETALL key, SCAN 0 MATCH user:* …"))
                    .textFieldStyle(.plain).font(Theme.codeMono)
                    .onSubmit { model.run() }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
    }
}

/// The selected key's two panes.
enum RedisKeyPane: String, CaseIterable { case value = "Value", info = "Info" }
