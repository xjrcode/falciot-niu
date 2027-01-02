import SwiftUI
import AppKit

// Global SQL (MECHANICS.md, "Global SQL"): the tab, its button beside the SQL button, the guide, the saved global
// queries and the thank-you note.

/// What Global SQL keeps in the settings: the guide's state and the thank-you note's counter.
struct GlobalSQLSettings: Codable, Equatable {
    /// The explanation at the top of a new tab was closed.
    var guideHidden = false
    /// Runs that read at least one database and succeeded.
    var runs = 0
    /// Make a Donation was clicked in the thank-you note: it never shows again (whether or not a donation followed).
    /// The `thanksShown` of earlier versions (the note seen once) is not read: it was not a click.
    var donateClicked = false
    /// The Global SQL button was used once: it stops glowing.
    var buttonUsed = false
    /// Each database's colour (`GlobalSQLSource.colourKey` → `SourceColour.id`): given on its first run, or chosen.
    var colours: [String: String] = [:]

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        guideHidden = (try? c.decodeIfPresent(Bool.self, forKey: .guideHidden)) ?? false
        runs = (try? c.decodeIfPresent(Int.self, forKey: .runs)) ?? 0
        donateClicked = (try? c.decodeIfPresent(Bool.self, forKey: .donateClicked)) ?? false
        buttonUsed = (try? c.decodeIfPresent(Bool.self, forKey: .buttonUsed)) ?? false
        colours = (try? c.decodeIfPresent([String: String].self, forKey: .colours)) ?? [:]
    }
}

extension SavedQueryStore {
    /// The saved Global SQL queries: a list of their own, in `global-queries.json` of the app's folder.
    static var globalFile: URL { Paths.support.appendingPathComponent("global-queries.json") }
    nonisolated(unsafe) private static var globalStore: SavedQueryStore?
    static var global: SavedQueryStore {
        if let s = globalStore { return s }
        let s = SavedQueryStore(file: globalFile)
        globalStore = s
        return s
    }
    static func flushGlobalIfOpen() { globalStore?.flush() }
}

// MARK: - Open databases

extension MainModel {
    /// Every open database of every connected connection that Global SQL can read, with its alias, in the
    /// sidebar's order.
    func globalSQLSources() -> [GlobalSQLSource] {
        var found: [(DatabaseSpace, ConnectionConfig, Bool)] = []
        for (_, ws) in connectedInOrder where ws.state == .ready {
            let open = ws.spaces.filter { $0.isOpen && $0.state == .ready && $0.kind != .redis }
            for s in open { found.append((s, ws.session.config, open.count > 1)) }
        }
        let aliases = GlobalSQLAlias.make(found.map { ($0.1.name, $0.0.name, $0.2) })
        return zip(found, aliases).map { f, a in
            GlobalSQLSource(alias: a, connectionName: f.1.name, database: f.0.name, kind: f.0.kind, tag: f.1.tag,
                            session: f.0.session, catalog: f.0.catalog, schema: f.0.kind.isAPI ? f.0.currentSchema : nil,
                            needColumns: { [weak space = f.0] in space?.fillColumns(named: $0) },
                            collections: f.0.kind == .mongo ? f.0.items.map(\.name).filter { !$0.hasPrefix("system.") } : [])
        }
    }
}

extension WorkspaceModel {
    /// A new Global SQL tab in this window (its databases come from every connected connection).
    func openGlobalSQL(main: MainModel, store: ConnectionStore, text: String = "", savedID: SavedQuery.ID? = nil) {
        let m = GlobalSQLModel(sources: { [weak main] in main?.globalSQLSources() ?? [] }, store: store)
        m.text = text.isEmpty ? m.template() : text
        m.savedQueryID = savedID
        let n = tabs.filter { if case .globalSQL = $0.content { return true }; return false }.count + 1
        let t = WorkspaceTab(title: n == 1 ? L("Global SQL") : String(format: L("Global SQL %d"), n), icon: "sparkles",
                             content: .globalSQL(m), key: UUID().uuidString)
        tabs.append(t)
        selectedTab = t.id
    }
}

// MARK: - Model

@Observable @MainActor
final class GlobalSQLModel {
    struct BlockStatus: Identifiable, Equatable {
        enum State: Equatable {
            /// The blocks whose values it uses are still being read.
            case waiting(for: [String])
            case reading(since: Date), loaded(rows: Int, bytes: Int, seconds: Double), reused(rows: Int, bytes: Int), failed(String), stopped

            /// Not read yet.
            var isPending: Bool {
                switch self {
                case .waiting, .reading: return true
                default: return false
                }
            }
        }
        var id: String { name.lowercased() }
        var name: String
        var alias: String
        var label: String
        var tag: EnvTag?
        /// Whose colour it has (`GlobalSQLSource.colourKey`).
        var colourKey = ""
        var state: State
        /// The values of other blocks it was read with.
        var used: [UsedValues] = []
    }

    /// How many values a block took from another (`GlobalSQLLinks`).
    struct UsedValues: Equatable {
        var block: String
        var count: Int
    }

    /// The final statement's state, after the blocks'.
    enum FinalState: Equatable { case waiting, running(since: Date), done(rows: Int, seconds: Double), failed }

    /// What a block was read with: the same block on the same database is not read again by Run.
    private struct Loaded: Equatable {
        var alias: String
        var connection: UUID
        var database: String
        var body: String
        var columns: [String]
        var rows: Int
        var bytes = 0
        /// The columns it returned (completion in the final statement) and their types.
        var readColumns: [String] = []
        var types: [SQLTypeClass] = []
        /// It returned nothing, not even its columns' names (`GlobalSQLRead.guessed`).
        var guessed = false
        /// The blocks whose values it uses, which of their reads it used (`version`), and how many values.
        var link: GlobalSQLLinks.Link?
        var version = 0
        var needed: [String: Int] = [:]
        var used: [UsedValues] = []

        func same(as o: Loaded) -> Bool {
            alias == o.alias && connection == o.connection && database == o.database && body == o.body && columns == o.columns && link == o.link
        }
    }

    let editor = EditorHandle()
    @ObservationIgnored let gridActions = GridActions()
    /// The Pivot and Chart views of the result.
    let summary = SummaryModel()
    var text = ""
    var result: ResultSet?
    var error: String?
    var running = false
    var elapsed: TimeInterval = 0
    var gridVersion = 0
    var blocks: [BlockStatus] = []
    var finalState: FinalState?
    /// Rows a block may return before the run stops (`GlobalSQLReader.LimitExceeded`).
    var rowLimit = 200_000
    var showSaved = false
    /// The Save sheet is open.
    var saving = false
    var savedQueryID: SavedQuery.ID?
    var showThanks = false
    var onDisk = false
    /// The final result as the Row panel and the grid show it (read-only: the rows are in the local database).
    var rows: TableTabModel?
    var showRowPanel = true
    @ObservationIgnored var rowPanelWidth: CGFloat = 280
    /// The note above the results after a sort that could not be done (as the SQL tab's).
    var note: String?
    /// The sort a click on a column title asked for: shown in the header once the result has that column.
    @ObservationIgnored private var sortAsked: (name: String, ascending: Bool)?
    /// The last run's final statement whose result shows (its note and a sort go to it), and the bodies of the
    /// blocks it read (their notes go to the WITH that has them).
    @ObservationIgnored private var ranFinal: String?
    /// The blocks each column of the result comes from (`GlobalSQLOrigins`).
    private var origins: [Set<String>] = []
    /// The source whose colours are open (its `colourKey`).
    var choosing: String?
    @ObservationIgnored private var ranBlocks: [String: String] = [:]
    /// What the joins of the last run did with its rows (`GlobalSQLJoins`), once looked at.
    var joins: GlobalSQLJoins.Report?
    /// The Joins popover is open; its warnings above the result were closed.
    var showJoins = false
    var joinWarningsHidden = false
    @ObservationIgnored private var joinsStop = LockedValue(false)
    /// The blocks and the final statement the check was of: its places are in their texts.
    @ObservationIgnored private var joinsQuery: GlobalSQLQuery?
    /// The note above the editor after Format left a part as it was.
    var formatNote: String?
    /// A session that is never connected, for the Row panel's model (it reads nothing: the rows are given to it).
    @ObservationIgnored private lazy var panelSession: DBSession = {
        var c = ConnectionConfig()
        c.name = "Global SQL"; c.kind = .sqlite; c.filePath = ":memory:"
        return DBSession(config: c)
    }()

    @ObservationIgnored let sources: () -> [GlobalSQLSource]
    @ObservationIgnored let store: ConnectionStore
    @ObservationIgnored private var local: GlobalSQLStore?
    @ObservationIgnored private var loaded: [String: Loaded] = [:]
    /// Counts the blocks read: each read's `Loaded.version`.
    @ObservationIgnored private var reads = 0
    /// What the MongoDB blocks' completion has read, by alias.
    @ObservationIgnored private var mongoAssist: [String: MongoBlockAssist] = [:]
    @ObservationIgnored private var stopFlag = LockedValue(false)
    @ObservationIgnored private var runID = 0

    init(sources: @escaping () -> [GlobalSQLSource], store: ConnectionStore) {
        self.sources = sources
        self.store = store
    }

    var guideHidden: Bool { store.settings.globalSQL.guideHidden }

    func hideGuide() {
        store.settings.globalSQL.guideHidden = true
        store.saveSettings()
    }

    /// A first query made of the open databases: one block per database (up to three), the final SELECT below.
    func template() -> String {
        let s = sources()
        guard s.count >= 2 else {
            return "WITH\n  a AT @first AS (\n    SELECT id, name FROM customers\n  ),\n  b AT @second AS (\n    SELECT customer_id, total FROM orders\n  )\nSELECT a.name, b.total\nFROM a JOIN b ON b.customer_id = a.id"
        }
        var lines = ["WITH"]
        let picked = Array(s.prefix(3))
        for (i, src) in picked.enumerated() {
            let d = GlobalSQLSource.dialect(src.kind)
            let body: String
            if src.kind == .mongo {
                body = "db." + MongoShell.written(src.collections.first ?? "collection") + ".find({}, { _id: 1 }).limit(50)"
            } else if src.kind == .graphql {
                body = src.graphQLSchema.flatMap(GraphQLAPI.exampleBlock) ?? "{ customers(first: 50) { nodes { id } } }"
            } else if src.kind.isAPI {
                body = Self.apiExample(src.kind, src.catalog)
            } else if src.kind == .duckdb && src.catalog.tables.isEmpty {
                body = "SELECT * FROM range(10) AS t(id)"
            } else if let t = src.catalog.tables.first(where: { !$0.isView }) {
                let table = (t.schema.map { d.quoteIdent($0) + "." } ?? "") + d.quoteIdent(t.name)
                let cols = t.columns.prefix(4).map { d.quoteIdent($0) }.joined(separator: ", ")
                body = "SELECT \(cols.isEmpty ? "*" : cols) FROM \(table)"
            } else {
                body = "SELECT * FROM my_table"
            }
            lines.append("  b\(i + 1) AT @\(src.alias) AS (\n    \(body)\n  )" + (i < picked.count - 1 ? "," : ""))
        }
        lines.append("SELECT *\nFROM b1\n-- JOIN b2 ON b2.… = b1.…")
        return lines.joined(separator: "\n")
    }

    /// The first query's block on an API (Business Central, OData, OpenAPI) that runs as written: one of the API's own
    /// tables (customers when it has one) and columns its `$metadata` gives it (the number and the name when it has
    /// them, else its first three); `GET customers` before the API's tables are read. OpenAPI takes no `$select`.
    static func apiExample(_ kind: DBKind, _ catalog: SchemaCatalog) -> String {
        let tables = catalog.tables
        let usual = ["customers", "items", "vendors", "companies"]
        guard let t = usual.lazy.compactMap({ u in tables.first { $0.name.caseInsensitiveCompare(u) == .orderedSame } }).first
                ?? tables.first(where: { !$0.columns.isEmpty }) ?? tables.first else { return "GET customers" }
        let columns = t.columns.filter { !$0.hasPrefix("@") }
        let named = ["number", "no", "displayName", "name"].compactMap { w in columns.first { $0.caseInsensitiveCompare(w) == .orderedSame } }
        let picked = named.isEmpty ? Array(columns.prefix(3)) : Array(named.prefix(2))
        guard kind != .openapi, !picked.isEmpty else { return "GET " + t.name }
        return "GET \(t.name)?$select=\(picked.joined(separator: ","))"
    }

    private func byAlias() -> [String: GlobalSQLSource] {
        var out: [String: GlobalSQLSource] = [:]
        for s in sources() where out[s.alias.lowercased()] == nil { out[s.alias.lowercased()] = s }
        return out
    }

    // MARK: running

    /// Run: the selection, else the statement under the cursor (`GlobalSQLParser.target`). Reads the blocks of its
    /// WITH that changed (or were never read), reuses the rest, and runs the final statements. `reloadAll`: reads
    /// every block again; `at`: the statement at that offset, whatever is selected (a sort runs the one it changed).
    func run(reloadAll: Bool = false, at offset: Int? = nil) {
        guard !running else { return }
        let text = self.text
        let open = byAlias()
        let sel = offset == nil ? editor.textView?.selectedRange() : nil
        let cursor = offset ?? editor.textView?.selectedRange().location
        let target: GlobalSQLRunTarget
        do {
            guard let t = try GlobalSQLParser.target(text, selection: sel, cursor: cursor, rules: { open[$0.lowercased()]?.rules }) else { return }
            target = t
        } catch let e as GlobalSQLError {
            fail(e.offset.map { String(format: L("Line %d: %@"), GlobalSQLParser.line(of: $0, in: text), e.message) } ?? e.message)
            return
        } catch {
            fail(error.localizedDescription); return
        }
        let q = target.query
        for b in q.sources where open[(b.alias ?? "").lowercased()] == nil {
            let names = sources().map { "@" + $0.alias }.joined(separator: ", ")
            fail(String(format: L("@%@ is not an open database. Open now: %@"), b.alias ?? "", names.isEmpty ? "—" : names))
            return
        }
        // Which blocks use another's values, and so wait for it.
        let links: [String: GlobalSQLLinks.Link]
        do {
            links = try GlobalSQLLinks.links(q, style: { open[$0.lowercased()].flatMap { GlobalSQLListStyle($0.kind) } })
        } catch {
            let at = (error as? GlobalSQLError)?.offset
            fail(at.map { String(format: L("Line %d: %@"), GlobalSQLParser.line(of: $0, in: text), error.localizedDescription) } ?? error.localizedDescription)
            return
        }
        // What each block needs: read it, or use what was read. One that uses another's values is read again when that
        // one is, or was since.
        var fresh: [String: Loaded] = [:]
        for b in q.sources {
            guard let src = open[(b.alias ?? "").lowercased()] else { continue }
            fresh[b.name.lowercased()] = Loaded(alias: src.alias, connection: src.session.config.id, database: src.database, body: b.body,
                                                columns: b.columns, rows: 0, link: links[b.name.lowercased()])
        }
        var decided: [String: Bool] = [:]
        func mustRead(_ name: String) -> Bool {
            if let d = decided[name] { return d }
            var read = true
            if !reloadAll, let old = loaded[name], let new = fresh[name], old.same(as: new) {
                read = new.link?.needs.contains { mustRead($0) || loaded[$0]?.version != old.needed[$0] } ?? false
            }
            decided[name] = read
            return read
        }
        let plan: [(block: GlobalSQLQuery.Block, source: GlobalSQLSource, read: Bool)] = q.sources.compactMap { b in
            open[(b.alias ?? "").lowercased()].map { (b, $0, mustRead(b.name.lowercased())) }
        }
        /// The blocks being read that `b` waits for, as written.
        func waits(_ b: GlobalSQLQuery.Block) -> [String] {
            let needs = links[b.name.lowercased()]?.needs ?? []
            return plan.filter { $0.read && needs.contains($0.block.name.lowercased()) }.map(\.block.name)
        }
        runID += 1
        let id = runID
        let stop = LockedValue(false)
        stopFlag = stop
        running = true
        error = nil
        forgetJoins()
        let start = Date()
        blocks = plan.map { p in
            let l = loaded[p.block.name.lowercased()]
            return BlockStatus(name: p.block.name, alias: p.source.alias, label: p.source.label, tag: p.source.tag, colourKey: p.source.colourKey,
                               state: !p.read ? .reused(rows: l?.rows ?? 0, bytes: l?.bytes ?? 0)
                                   : waits(p.block).isEmpty ? .reading(since: start) : .waiting(for: waits(p.block)),
                               used: p.read ? [] : l?.used ?? [])
        }
        giveColours(plan.map(\.source.colourKey))
        finalState = .waiting
        let limit = rowLimit
        let toRead = plan.filter(\.read)
        let sql = target.localSQL
        ranFinal = target.finals.last
        ranBlocks = Dictionary(q.sources.map { ($0.name.lowercased(), $0.body) }, uniquingKeysWith: { a, _ in a })
        Task {
            let local: GlobalSQLStore
            do { local = try self.local ?? GlobalSQLStore() } catch { fail(error.localizedDescription); return }
            self.local = local
            // Every block on its own connection, at once; one that uses others' values, as soon as those are in the
            // local database. The first one that fails ends the run there and then: the others are told to stop and
            // what they read is dropped.
            let failed: Bool = await withTaskGroup(of: (Int, Result<(GlobalSQLRead, Double), Error>).self) { group in
                var toStart = Array(toRead.indices)
                var missing = toRead.map { Set(waits($0.block).map { $0.lowercased() }) }
                var used: [Int: [UsedValues]] = [:]
                while true {
                    for i in toStart where missing[i].isEmpty {
                        toStart.removeAll { $0 == i }
                        let p = toRead[i], body = p.block.body, src = p.source
                        var uses: [GlobalSQLLinks.Use] = []
                        if let link = links[p.block.name.lowercased()] {
                            do {
                                uses = try await self.values(link, for: src, local: local)
                            } catch {
                                guard id == self.runID, !stop.get() else { group.cancelAll(); return true }
                                stop.set(true)
                                group.cancelAll()
                                self.blockFailed(p.block.name, src, error.localizedDescription, run: id)
                                return true
                            }
                            guard id == self.runID, !stop.get() else { group.cancelAll(); return true }
                            // A column used twice in the block is one list.
                            var seen = Set<String>()
                            used[i] = uses.filter { seen.insert($0.ref.key + "\u{0}" + $0.ref.column).inserted }
                                .map { UsedValues(block: $0.ref.block, count: $0.list.values.count) }
                            self.setState(p.block.name, .reading(since: Date()), used: used[i], run: id)
                        }
                        let taken = uses
                        group.addTask {
                            let t0 = Date()
                            do {
                                let r = try await GlobalSQLReader.read(body, uses: taken, on: src, limit: limit, cancelled: { stop.get() })
                                return (i, .success((r, Date().timeIntervalSince(t0))))
                            } catch {
                                return (i, .failure(error))
                            }
                        }
                    }
                    guard let (i, outcome) = await group.next() else { break }
                    guard id == self.runID, !stop.get() else { group.cancelAll(); return true }
                    let p = toRead[i]
                    do {
                        var (r, secs) = try outcome.get()
                        if r.columns.isEmpty, r.rows.isEmpty { r = self.emptyRead(p.block, p.source) }
                        let columns = try Self.columns(of: r, block: p.block)
                        let table = p.block.name, rows = r.rows
                        // Its table is dropped and filled again: until that ends it holds nothing to reuse (a load
                        // stopped or failed halfway must not count as read).
                        self.loaded[p.block.name.lowercased()] = nil
                        try await local.perform { d in
                            try GlobalSQLStore.load(d, table: table, columns: columns, rows: rows, cancelled: { stop.get() })
                            try local.spillIfLarge()
                        }
                        self.reads += 1
                        let link = links[p.block.name.lowercased()]
                        let needed = (link?.needs ?? []).map { ($0, self.loaded[$0]?.version ?? 0) }
                        self.loaded[p.block.name.lowercased()] = Loaded(alias: p.source.alias, connection: p.source.session.config.id,
                                                                        database: p.source.database, body: p.block.body,
                                                                        columns: p.block.columns, rows: rows.count, bytes: r.bytes,
                                                                        readColumns: columns.map(\.name), types: columns.map(\.type),
                                                                        guessed: r.guessed, link: link, version: self.reads,
                                                                        needed: Dictionary(needed, uniquingKeysWith: { a, _ in a }),
                                                                        used: used[i] ?? [])
                        for k in missing.indices { missing[k].remove(p.block.name.lowercased()) }
                        self.setState(p.block.name, .loaded(rows: rows.count, bytes: r.bytes, seconds: secs), run: id)
                    } catch {
                        stop.set(true)
                        group.cancelAll()
                        self.blockFailed(p.block.name, p.source, error.localizedDescription, run: id)
                        return true
                    }
                }
                return false
            }
            guard !failed, id == runID, !stop.get() else { return }
            let t1 = Date()
            finalState = .running(since: t1)
            do {
                // Read-only: a final statement can't change the blocks' tables, which later runs reuse as read.
                let finals = target.finals
                let (r, from) = try await local.perform { d in
                    _ = try d.execute("PRAGMA query_only = 1")
                    defer { _ = try? d.execute("PRAGMA query_only = 0") }
                    let rs = try d.send(sql)
                    let k = rs.lastIndex(where: { !$0.columns.isEmpty })
                    let r = k.map { rs[$0] } ?? rs.last ?? ResultSet()
                    // Which blocks each of its columns comes from.
                    let from = k.flatMap { rs.count == finals.count ? GlobalSQLOrigins.of(finals[$0], query: q, driver: d) : nil } ?? []
                    return (r, from)
                }
                guard id == runID else { return }
                result = r
                origins = from
                gridVersion += 1
                showRows(r)
                finalState = .done(rows: r.rows.count, seconds: Date().timeIntervalSince(t1))
                elapsed = Date().timeIntervalSince(start)
                onDisk = local.isOnDisk
                running = false
                QueryHistoryStore.shared.record(sql: target.history, connection: L("Global SQL"), connectionID: nil, database: "",
                                                millis: Int(elapsed * 1000), rows: r.rows.count, error: nil)
                if !toRead.isEmpty { countRun() }
                if let f = finals.last { checkJoins(f, q, local: local) }
            } catch {
                guard id == runID else { return }
                finalState = .failed
                fail(String(format: L("Final statement: %@"), error.localizedDescription))
            }
        }
    }

    // MARK: joins

    /// Looks at what the joins did, with the result already on screen; the next run stops it.
    private func checkJoins(_ final: String, _ q: GlobalSQLQuery, local: GlobalSQLStore) {
        let stop = LockedValue(false), id = runID
        joinsStop = stop
        Task {
            let report = try? await local.perform { d in GlobalSQLJoins.check(final, query: q, driver: d, stopped: { stop.get() }) }
            guard id == runID, !stop.get(), let report else { return }
            joinsQuery = q
            joins = report
        }
    }

    private func forgetJoins() {
        joinsStop.set(true)
        joins = nil
        joinsQuery = nil
        showJoins = false
        joinWarningsHidden = false
    }

    /// Where a place of the check is in the text now; nil: that statement or block changed.
    private func offset(_ p: GlobalSQLJoins.Place, in sc: GlobalSQLScript) -> Int? {
        guard let name = p.block else { return sc.statements.first { $0.final == ranFinal }.map { $0.finalStart + p.offset } }
        guard let b = joinsQuery?.blocks.first(where: { $0.name == name }) else { return nil }
        for g in sc.statements { if let now = g.blocks.first(where: { $0.name == name && $0.body == b.body }) { return now.bodyStart + p.offset } }
        return nil
    }

    /// Puts the collation that ignores case and accents in a comparison and runs again (the blocks are not read again).
    func matchKeys(_ fix: GlobalSQLJoins.Fix) {
        guard !running else { return }
        let open = byAlias()
        let sc = GlobalSQLParser.script(text, rules: { open[$0.lowercased()]?.rules })
        guard let at = offset(fix.at, in: sc), at + fix.length <= (text as NSString).length else {
            note = L("The query was not changed: the statement that gave this result is not known."); return
        }
        // The statement that ran, not the one the place is in: a local block's comparison is before it.
        let final = sc.statements.first { $0.final == ranFinal }.map(\.finalStart) ?? at
        let range = NSRange(location: at, length: fix.length)
        if !editor.replace(range, with: fix.text, action: L("Change Query")) {
            text = (text as NSString).replacingCharacters(in: range, with: fix.text)
        }
        note = nil
        run(at: fix.at.block == nil ? final : final + (fix.text as NSString).length - fix.length)
    }

    /// The check's notes, each at the table its JOIN adds.
    private func joinNotes(_ sc: GlobalSQLScript) -> [(offset: Int, text: String, warns: Bool)] {
        guard let joins else { return [] }
        var out: [(GlobalSQLJoins.Place, String, Bool)] = joins.repeats.map { ($0.place, GlobalSQLJoinText.short($0), false) }
        out += joins.sums.map { ($0.place, String(format: L("%@ counts rows more than once"), $0.expression), true) }
        out += joins.nears.map { ($0.place, String(format: L("%@ keys differ only in case or accents"), $0.count.formatted()), true) }
        return out.compactMap { p, text, warns in offset(p, in: sc).map { ($0, text, warns) } }
    }

    /// The values the uses of `link` take, from the local database (the blocks they come from are in it).
    private func values(_ link: GlobalSQLLinks.Link, for source: GlobalSQLSource, local: GlobalSQLStore) async throws -> [GlobalSQLLinks.Use] {
        let limit = GlobalSQLListStyle(source.kind)?.maxValues ?? 0
        let from = link.refs.map { ($0, self.loaded[$0.key]?.types, self.loaded[$0.key]?.guessed ?? false) }
        // A local block's columns have no type of their own, also when a block read before had its name.
        let blocks = link.needs
        return try await local.perform { d in
            try from.map { ref, types, guessed in
                let read = blocks.contains(ref.key)
                return GlobalSQLLinks.Use(ref: ref, list: try GlobalSQLLinks.list(ref, link, types: read ? types : nil, guessed: read && guessed,
                                                                                 limit: limit, driver: d))
            }
        }
    }

    /// A MongoDB or GraphQL block that returned nothing names no columns: the ones its query asks for, so that its
    /// table is there, empty, for the final statement.
    private func emptyRead(_ b: GlobalSQLQuery.Block, _ source: GlobalSQLSource) -> GlobalSQLRead {
        var names = b.columns
        if names.isEmpty {
            if source.kind == .mongo {
                names = (try? MongoShell.parse(b.body, readOnly: true)).map(MongoShell.fields) ?? []
                if names.isEmpty { names = assist(source).columns(b.body) }
            } else {
                names = GraphQLCompletion.columns(b.body, schema: source.graphQLSchema)
            }
        }
        var r = GlobalSQLRead(columns: (names.isEmpty ? ["_id"] : names).map { ($0, .text) }, rows: [])
        r.guessed = true
        return r
    }

    // MARK: colours

    /// A database's colour; nil until a query reads it for the first time.
    func colour(_ key: String) -> SourceColour? { store.settings.globalSQL.colours[key].flatMap(SourceColour.init) }

    func setColour(_ key: String, _ c: SourceColour) {
        guard store.settings.globalSQL.colours[key] != c.id else { return }
        store.settings.globalSQL.colours[key] = c.id
        store.saveSettings()
    }

    /// The databases of a run that have no colour yet get one each.
    private func giveColours(_ keys: [String]) {
        let now = store.settings.globalSQL.colours, new = SourceColour.given(keys, kept: now)
        guard new != now else { return }
        store.settings.globalSQL.colours = new
        store.saveSettings()
    }

    /// The colours of the open databases' aliases, for the editor.
    func aliasColours() -> [String: SourceColour] {
        Dictionary(sources().compactMap { s in colour(s.colourKey).map { (s.alias.lowercased(), $0) } }, uniquingKeysWith: { a, _ in a })
    }

    /// The databases the result was read from, each once, in the query's order.
    var readFrom: [BlockStatus] {
        var seen = Set<String>()
        return blocks.filter { seen.insert($0.colourKey).inserted }
    }

    /// Each result column's mark: the colour of its database; from more than one, only the words.
    func columnMarks() -> [Int: GridColumnMark] {
        var out: [Int: GridColumnMark] = [:]
        for (i, names) in origins.enumerated() {
            var seen = Set<String>()
            let from = blocks.filter { names.contains($0.name.lowercased()) && seen.insert($0.colourKey).inserted }
            guard !from.isEmpty else { continue }
            out[i] = GridColumnMark(colour: from.count == 1 ? colour(from[0].colourKey) : nil,
                                    note: String(format: L("From %@"), from.map { "@" + $0.alias }.joined(separator: ", ")))
        }
        return out
    }

    /// A block's columns as the local table gets them: renamed by the block's column list, made unique.
    private static func columns(of r: GlobalSQLRead, block: GlobalSQLQuery.Block) throws -> [(name: String, type: SQLTypeClass)] {
        var cols = r.columns
        if !block.columns.isEmpty {
            guard block.columns.count == cols.count else {
                throw DBError(String(format: L("It lists %d columns after its name but returns %d."), block.columns.count, cols.count))
            }
            for k in cols.indices { cols[k].name = block.columns[k] }
        }
        let names = CSVParser.uniqueNames(cols.map(\.name), width: cols.count)
        for k in cols.indices { cols[k].name = names[k] }
        return cols
    }

    /// A block failed: the run ends now (the blocks still reading are marked stopped and their rows dropped).
    private func blockFailed(_ name: String, _ source: GlobalSQLSource, _ message: String, run: Int) {
        guard run == runID else { return }
        setState(name, .failed(message), run: run)
        for b in blocks where b.state.isPending { setState(b.name, .stopped, run: run) }
        finalState = nil
        fail(String(format: L("%@ (@%@, %@): %@"), name, source.alias, source.label, message))
        runID += 1
    }

    /// Each block's state beside its line in the editor (the line of its `(`), and the final statement's beside its
    /// first line. Placed by the text as it is now: a block renamed or removed loses its note.
    func lineNotes(now: Date) -> [CompletingTextView.LineNote] {
        guard !blocks.isEmpty || finalState != nil else { return [] }
        let open = byAlias()
        let sc = GlobalSQLParser.script(text, rules: { open[$0.lowercased()]?.rules })
        // The WITH whose blocks ran: the one with most of them, as they were read.
        let groups = sc.statements.filter(\.holdsBlocks)
        let score = { (g: GlobalSQLQuery) in g.sources.filter { self.ranBlocks[$0.name.lowercased()] == $0.body }.count }
        guard let q = groups.max(by: { score($0) < score($1) }) ?? groups.first else { return [] }
        let grey = NSColor.secondaryLabelColor, green = NSColor.systemGreen, orange = NSColor.systemOrange
        var out: [CompletingTextView.LineNote] = []
        for b in q.blocks {
            guard let st = blocks.first(where: { $0.name.lowercased() == b.name.lowercased() }) else { continue }
            var note: (String, String, NSColor)
            switch st.state {
            case .waiting(let names):
                note = ("clock", String(format: L("waiting for %@"), names.joined(separator: ", ")), grey)
            case .reading(let since):
                note = ("hourglass", String(format: L("reading… %@"), GlobalChipText.seconds(now.timeIntervalSince(since))), grey)
            case .loaded(let n, let bytes, let secs):
                note = ("checkmark.circle.fill", String(format: L("%@ rows · %@ · %@"), n.formatted(), GlobalChipText.size(bytes),
                                                        GlobalChipText.seconds(secs)), green)
            case .reused(let n, let bytes):
                note = ("checkmark.circle", String(format: L("%@ rows · %@ · already read"), n.formatted(), GlobalChipText.size(bytes)), green)
            case .failed(let m):
                let line = m.split(separator: "\n").first.map(String.init) ?? m
                note = ("exclamationmark.triangle.fill", String(format: L("failed: %@"), line.count > 90 ? String(line.prefix(90)) + "…" : line), orange)
            case .stopped:
                note = ("stop.circle", L("stopped"), grey)
            }
            for u in st.used { note.1 += " · " + String(format: L("%@ values from %@"), u.count.formatted(), u.block) }
            out.append(CompletingTextView.LineNote(offset: b.bodyStart - 1, text: note.1, symbol: note.0, color: note.2))
        }
        if let f = finalState {
            let note: (String, String, NSColor)
            switch f {
            case .waiting: note = ("clock", L("waiting for the blocks"), grey)
            case .running(let since):
                note = ("hourglass", String(format: L("running… %@"), GlobalChipText.seconds(now.timeIntervalSince(since))), grey)
            case .done(let n, let secs):
                note = ("checkmark.circle.fill", String(format: L("%@ rows · %@"), n.formatted(), GlobalChipText.seconds(secs)), green)
            case .failed: note = ("exclamationmark.triangle.fill", L("failed"), orange)
            }
            // On the first line of the final statement that ran, not on the `)` before it.
            if let f = sc.statements.first(where: { $0.final == ranFinal }) {
                out.append(CompletingTextView.LineNote(offset: f.finalStart, text: note.1, symbol: note.0, color: note.2))
            }
        }
        // One note a line: those of the joins go on after the one its line has.
        let whole = text as NSString
        func line(_ at: Int) -> Int { whole.lineRange(for: NSRange(location: min(max(0, at), whole.length), length: 0)).location }
        for n in joinNotes(sc) {
            if let i = out.firstIndex(where: { line($0.offset) == line(n.offset) }) {
                out[i].text += " · " + n.text
                if n.warns { out[i].color = orange; out[i].symbol = "exclamationmark.triangle.fill" }
            } else {
                out.append(CompletingTextView.LineNote(offset: n.offset, text: n.text, symbol: n.warns ? "exclamationmark.triangle.fill" : "arrow.triangle.branch",
                                                       color: n.warns ? orange : grey))
            }
        }
        return out
    }

    /// The rows and bytes the blocks hold (read now or before), for the totals.
    var totals: (rows: Int, bytes: Int) {
        blocks.reduce((0, 0)) { t, b in
            switch b.state {
            case .loaded(let r, let n, _), .reused(let r, let n): return (t.0 + r, t.1 + n)
            default: return t
            }
        }
    }

    private func setState(_ name: String, _ s: BlockStatus.State, used: [UsedValues]? = nil, run: Int) {
        guard run == runID, let i = blocks.firstIndex(where: { $0.name == name }) else { return }
        blocks[i].state = s
        if let used { blocks[i].used = used }
    }

    private func fail(_ message: String) {
        error = message
        result = nil
        running = false
    }

    /// Stop: the blocks still reading are left to finish on their own connections and their rows are dropped; the
    /// final statement is interrupted.
    func stop() {
        guard running else { return }
        stopFlag.set(true)
        local?.interrupt()
        runID += 1
        running = false
        for i in blocks.indices where blocks[i].state.isPending { blocks[i].state = .stopped }
        finalState = nil
        error = L("Stopped.")
    }

    /// The tab closes: stops the run and removes the local database (and its file).
    func close() {
        stop()
        clearData()
    }

    /// Clear Data: forgets every block's rows (the next run reads them all).
    /// The Row panel's model for the final result, with the sort asked for shown in the header.
    private func showRows(_ r: ResultSet) {
        guard !r.columns.isEmpty, let d = panelSession.sql else { rows = nil; return }
        let m = TableTabModel(session: panelSession, driver: d, result: r, table: nil,
                              note: L("Read-only: a Global SQL result is not a table's rows."))
        m.grid.version = gridVersion << 24
        if let s = sortAsked, let i = r.columns.firstIndex(where: { $0.name == s.name }) {
            m.grid.sorted = GridSort(column: i, ascending: s.ascending)
        }
        rows = m
    }

    /// A click on a column title: the column goes into the final statement's ORDER BY, in the editor (one change Undo
    /// takes back), and the query runs again; the blocks are not read again. Refused, with a note, when the final
    /// statement can't be rewritten (`QueryRewrite`, as the SQL tab).
    func sort(column c: Int, ascending: Bool) {
        rows?.grid.sortToken += 1
        guard !running, let r = result, c < r.columns.count else { return }
        let open = byAlias()
        let sc = GlobalSQLParser.script(text, rules: { open[$0.lowercased()]?.rules })
        let same = sc.statements.filter { $0.final == ranFinal }
        guard same.count == 1, let q = same.first else {
            note = L("The query was not changed: the statement that gave this result is not known."); return
        }
        let range = NSRange(location: q.finalStart, length: q.final.utf16.count)
        guard NSMaxRange(range) <= (text as NSString).length, (text as NSString).substring(with: range) == q.final else {
            note = L("The query was not changed: the statement that gave this result is not known."); return
        }
        switch QueryRewrite.orderBy(q.final, column: c, names: r.columns.map(\.name), ascending: ascending, ordinal: true, dialect: .sqlite) {
        case .refused(let why): note = why
        case .rewritten(let new):
            if !editor.replace(range, with: new, action: L("Change Query")) {
                text = (text as NSString).replacingCharacters(in: range, with: new)
            }
            note = nil
            sortAsked = (r.columns[c].name, ascending)
            run(at: range.location)
        }
    }

    func clearData() {
        guard !running else { return }
        forgetJoins()
        local?.close()
        local = nil
        loaded = [:]
        onDisk = false
        rows = nil
        blocks = []
        finalState = nil
        result = nil
    }

    private func countRun() {
        var g = store.settings.globalSQL
        g.runs += 1
        let show = GlobalSQLThanks.due(runs: g.runs, donateClicked: g.donateClicked) && GlobalSQLThanks.allowed
        store.settings.globalSQL = g
        store.saveSettings()
        if show { showThanks = true }
    }

    /// Make a Donation in the thank-you note: it stops showing for good.
    func donateClicked() {
        store.settings.globalSQL.donateClicked = true
        store.saveSettings()
    }

    // MARK: completion

    /// Inside a block that runs on a database: that database's tables and columns, in its dialect. Elsewhere (the
    /// final statement, a local block): the blocks as tables, with the columns they returned when read, else the
    /// ones their SELECT names (`GlobalSQLColumns`), in SQLite.
    func complete(_ text: String, _ cursor: Int) -> SQLCompletion.Result? {
        let open = byAlias()
        if let (body, start, alias) = Self.block(at: cursor, in: text, rules: { open[$0.lowercased()]?.rules }) {
            guard let src = open[alias.lowercased()] else { return nil }
            if let r = completeValues(text, cursor, body: body, start: start, src, open) { return r }
            if src.kind == .mongo {
                guard var r = MongoShellAssist.suggest(text: body, cursor: cursor - start, catalog: assist(src).catalog) else { return nil }
                r.range.location += start
                return r
            }
            if src.kind == .graphql {
                guard var r = GraphQLCompletion.suggest(text: body, cursor: cursor - start, schema: src.graphQLSchema, mutations: false)
                else { return nil }
                r.range.location += start
                return r
            }
            if src.kind.isAPI {
                guard var r = ODataCompletion.suggest(text: body, cursor: cursor - start, catalog: src.catalog) else { return nil }
                r.range.location += start
                return r
            }
            src.needColumns?(body)
            guard var r = SQLCompletion.suggest(text: body, cursor: cursor - start, catalog: src.catalog,
                                                dialect: GlobalSQLSource.dialect(src.kind)) else { return nil }
            r.range.location += start
            return r
        }
        var plain = GlobalSQLParser.plainForCompletion(text)
        // Only the statement under the cursor is read: the others are blanked (lengths kept). In a final statement
        // the WITH before it is blanked too: read as SQL, it would declare the blocks as CTEs whose columns come from
        // their bodies, and a body like `SELECT * FROM t` names no columns here. Blanked, the blocks are the local
        // catalog's tables, with the columns `localCatalog` found.
        let q = try? GlobalSQLParser.parse(text, cursor: cursor, rules: { open[$0.lowercased()]?.rules })
        if let q {
            let u = Array(plain.utf16)
            let keepFrom = cursor >= q.finalStart ? q.finalStart : q.start
            let keepTo = min(u.count, max(cursor, q.end))
            if keepFrom <= keepTo {
                let blank = { (s: ArraySlice<UInt16>) in s.map { $0 == 10 ? UInt16(10) : UInt16(32) } }
                plain = String(decoding: blank(u[..<keepFrom]) + Array(u[keepFrom..<keepTo]) + blank(u[keepTo...]), as: UTF16.self)
            }
        }
        return SQLCompletion.suggest(text: plain, cursor: cursor, catalog: q.map { localCatalog($0, open) } ?? .empty, dialect: .sqlite)
    }

    /// Inside a block, after `IN (` (MongoDB and GraphQL: `[`): the other blocks' columns, whose values can go there.
    /// Nil anywhere else, and when what is typed starts none of them (its own database's completion goes on).
    private func completeValues(_ text: String, _ cursor: Int, body: String, start: Int, _ src: GlobalSQLSource,
                                _ open: [String: GlobalSQLSource]) -> SQLCompletion.Result? {
        guard let style = GlobalSQLListStyle(src.kind), let place = GlobalSQLLinks.place(body, cursor: cursor - start, style: style) else { return nil }
        // While the block is being typed the WITH does not parse: closed here, it does.
        let rules = { (a: String) in open[a.lowercased()]?.rules }
        let ns = text as NSString
        let closed = ns.substring(to: cursor) + "x" + (style == .mongo || style == .graphql ? "])})" : "))") + " SELECT 1"
        let whole = GlobalSQLParser.script(text, rules: rules).statements.first { q in q.blocks.contains { $0.bodyStart == start } }
        guard let q = whole ?? GlobalSQLParser.script(closed, rules: rules).statements.first(where: { q in q.blocks.contains { $0.bodyStart == start } }),
              let own = q.blocks.first(where: { $0.bodyStart == start }) else { return nil }
        let tables = GlobalSQLLinks.scan(own.body, style).own
        let others = localCatalog(q, open).tables.filter { $0.name.lowercased() != own.name.lowercased() && !tables.contains($0.name.lowercased()) }
        let quote = GlobalSQLLinks.written
        let typed = place.typed.lowercased()
        var items: [SQLCompletion.Suggestion] = []
        if let block = place.block {
            guard let t = others.first(where: { $0.name.caseInsensitiveCompare(block) == .orderedSame }) else { return nil }
            items = t.columns.filter { typed.isEmpty || $0.lowercased().contains(typed) }
                .map { SQLCompletion.Suggestion(text: quote($0), kind: .column, detail: t.name) }
        } else {
            for t in others {
                let named = typed.isEmpty || t.name.lowercased().hasPrefix(typed)
                if t.columns.isEmpty, named { items.append(SQLCompletion.Suggestion(text: quote(t.name), kind: .table, detail: L("another block"))) }
                for c in t.columns where named || c.lowercased().hasPrefix(typed) {
                    items.append(SQLCompletion.Suggestion(text: quote(t.name) + "." + quote(c), kind: .column, detail: L("another block's values")))
                }
            }
        }
        guard !items.isEmpty else { return nil }
        return SQLCompletion.Result(range: NSRange(location: start + place.start, length: (place.typed as NSString).length),
                                    items: Array(items.prefix(SQLCompletion.maxItems)), prefix: place.typed, qualified: place.block != nil)
    }

    private func assist(_ src: GlobalSQLSource) -> MongoBlockAssist {
        let key = [src.alias, src.connectionName, src.database].joined(separator: "\u{1f}").lowercased()
        // The same alias after a reconnect is a new session: the old one is closed, so its reads would fail.
        if let a = mongoAssist[key], a.session === src.session { return a }
        let a = MongoBlockAssist(session: src.session, database: src.database, editor: editor)
        mongoAssist[key] = a
        return a
    }

    /// The blocks of `q`'s WITH as the local database's tables, for completion in its final statements.
    func localCatalog(_ q: GlobalSQLQuery, _ open: [String: GlobalSQLSource]) -> SchemaCatalog {
        var cat = SchemaCatalog()
        for b in q.blocks {
            var cols = b.columns
            if cols.isEmpty, let l = loaded[b.name.lowercased()], l.body == b.body { cols = l.readColumns }
            if cols.isEmpty {
                if let a = b.alias {
                    if let src = open[a.lowercased()], src.kind == .graphql {
                        cols = GraphQLCompletion.columns(b.body, schema: src.graphQLSchema)
                    } else if let src = open[a.lowercased()], src.kind.isAPI {
                        cols = ODataCompletion.columns(b.body, catalog: src.catalog)
                    } else if let src = open[a.lowercased()], src.kind == .mongo {
                        cols = assist(src).columns(b.body)
                    } else if let src = open[a.lowercased()] {
                        cols = GlobalSQLColumns.guess(b.body, catalog: src.catalog)
                    }
                } else {
                    cols = GlobalSQLColumns.guess(b.body, catalog: cat)
                }
            }
            cat.appendTable(SchemaCatalog.Table(schema: nil, name: b.name, isView: false, columns: cols))
        }
        return cat
    }

    /// The body of the database block the cursor is in (its text, start and alias), also while the text does not
    /// parse yet (the block being typed: from its `(` to the end of the text).
    nonisolated static func block(at cursor: Int, in text: String, rules: (String) -> GlobalSQLParser.Rules?) -> (String, Int, String)? {
        let sc = GlobalSQLParser.script(text, rules: rules)
        for q in sc.statements where q.holdsBlocks {
            for b in q.blocks where b.alias != nil && cursor >= b.bodyStart && cursor <= b.bodyStart + b.body.utf16.count {
                return (b.body, b.bodyStart, b.alias ?? "")
            }
        }
        if sc.error == nil || (sc.error?.offset ?? 0) > cursor { return nil }
        let ns = text as NSString
        guard let re = try? NSRegularExpression(pattern: #"(?i)@([A-Za-z0-9_]+)\s+AS\s*(?:NOT\s+)?(?:MATERIALIZED\s*)?\("#) else { return nil }
        let before = NSRange(location: 0, length: min(cursor, ns.length))
        guard let m = re.matches(in: text, range: before).last else { return nil }
        let start = m.range.location + m.range.length
        // A block closed before the cursor: the cursor is not in it.
        var depth = 1
        let u = Array(text.utf16)
        var k = start
        while k < min(cursor, u.count) {
            if u[k] == 40 { depth += 1 } else if u[k] == 41 { depth -= 1; if depth == 0 { return nil } }
            k += 1
        }
        return (ns.substring(from: start), start, ns.substring(with: m.range(at: 1)))
    }

    // MARK: formatting

    /// Format (⌘I) / Compact (⇧⌘I): the selection, else the statement under the cursor (`GlobalSQLFormat`), as one
    /// edit Undo takes back.
    func format(compact: Bool, indent: String) {
        guard let tv = editor.textView else { return }
        let open = byAlias()
        guard let e = GlobalSQLFormat.edit(tv.string, selection: tv.selectedRange(), rules: { open[$0.lowercased()]?.rules },
                                           compact: compact, indent: indent) else { formatNote = nil; return }
        formatNote = e.note
        if e.text != (tv.string as NSString).substring(with: e.range) { editor.replace(e.range, with: e.text) }
    }

    // MARK: saving

    /// Saves the text under `name`: over the saved query this tab came from when the name is the same, else as a new one.
    func save(name: String) throws {
        let s = SavedQueryStore.global
        if let id = savedQueryID, s.queries.contains(where: { $0.id == id && $0.name == name }) {
            try s.setSQL(id, text)
        } else {
            savedQueryID = try s.add(name: name, sql: text).id
        }
    }
}

/// The thank-you note: every 10th run (10, 20, 30…) until Make a Donation is clicked; never in self-tests,
/// screenshots or the read-only probe.
enum GlobalSQLThanks {
    static let every = 10
    /// Whether the note shows after the run that brought the count to `runs`.
    static func due(runs: Int, donateClicked: Bool) -> Bool { !donateClicked && runs > 0 && runs % every == 0 }
    static var allowed: Bool {
        !ReadOnlyRun.active && !CommandLine.arguments.contains { ["--selftest", "--screenshot"].contains($0) }
    }
    static let url = URL(string: "https://buymeacoffee.com/xjrcode")!
}

// MARK: - Button

/// Before the SQL button: shown while two or more databases are open. Until it is used once, light flows through it
/// (a slow gradient across its icon, text and border, the sparkles twinkling); after that it is a plain button with a
/// coloured icon. Reduce Motion: never animated.
struct GlobalSQLButton: View {
    let model: WorkspaceModel
    @Environment(MainModel.self) private var main
    @Environment(ConnectionStore.self) private var store

    var body: some View {
        if main.globalSQLSources().count >= 2 {
            Button {
                if !store.settings.globalSQL.buttonUsed {
                    store.settings.globalSQL.buttonUsed = true
                    store.saveSettings()
                }
                model.openGlobalSQL(main: main, store: store)
            } label: {
                GlobalSQLButtonLabel(alive: !store.settings.globalSQL.buttonUsed)
            }
            .iconControl(L("New Global SQL Tab"), help: L("One query over several open databases"))
        }
    }
}

struct GlobalSQLButtonLabel: View {
    /// Not used yet: animated.
    let alive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if alive && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { t in
                content(phase: t.date.timeIntervalSinceReferenceDate)
            }
        } else {
            content(phase: nil)
        }
    }

    /// `phase`: seconds, for the flow; nil: still.
    private func content(phase: Double?) -> some View {
        let flow: AnyShapeStyle
        let glow: Double
        if let phase {
            // The gradient slides across the button every 2.4 s; it starts and ends on the same colour, so the loop
            // has no seam. The glow breathes on the same beat.
            let x = (phase / 2.4).truncatingRemainder(dividingBy: 1) * 2 - 1
            flow = AnyShapeStyle(LinearGradient(colors: [.purple, .blue, .teal, .pink, .purple],
                                                startPoint: UnitPoint(x: x, y: 0.5), endPoint: UnitPoint(x: x + 1, y: 0.5)))
            glow = 0.25 + 0.25 * (1 + sin(phase * 2 * .pi / 2.4)) / 2
        } else {
            flow = AnyShapeStyle(GlobalSQLStyle.gradient)
            glow = 0
        }
        return HStack(spacing: 4) {
            GlobalSparkles(phase: phase).foregroundStyle(flow)
            Text("Global SQL").font(.callout.weight(.medium))
                .foregroundStyle(phase != nil ? flow : AnyShapeStyle(Color(nsColor: SecondaryButtonStyle.text)))
        }
        // As tall as the band's round buttons (31 pt), its ends round: a capsule.
        .padding(.horizontal, 12).frame(height: 31)
        .keyLook()
        .overlay(Capsule().strokeBorder(phase != nil ? flow : AnyShapeStyle(Color.clear)))
        .shadow(color: .purple.opacity(glow), radius: 4)
        .contentShape(Capsule())
        .fixedSize()
    }
}

/// The sparkles drawn as three stars, placed as the `sparkles` symbol has them (measured on it: one layer, so its
/// small stars cannot move on their own): the big one stays still, the two small ones twinkle, each on its own beat,
/// while `phase` runs.
struct GlobalSparkles: View {
    let phase: Double?
    var height: CGFloat = 13

    var body: some View {
        // The symbol's stars in a 108 × 133 box: centre and size of each.
        let k = height / 133
        ZStack {
            star(cx: 63, cy: 86, d: 91, k: k, beat: nil)
            star(cx: 23, cy: 46, d: 46, k: k, beat: 0)
            star(cx: 51, cy: 13, d: 28, k: k, beat: 0.45)
        }
        .frame(width: 108 * k, height: height)
    }

    /// A star; a small one (`beat` set) breathes in size and light on a 1.6 s beat, offset by `beat` of a turn.
    private func star(cx: CGFloat, cy: CGFloat, d: CGFloat, k: CGFloat, beat: Double?) -> some View {
        let t = beat.flatMap { b in phase.map { (1 + sin(($0 / 1.6 + b) * 2 * .pi)) / 2 } } ?? 1
        return Image(systemName: "sparkle").resizable().scaledToFit()
            .frame(width: d * k, height: d * k)
            .scaleEffect(beat == nil ? 1 : 0.55 + 0.45 * t)
            .opacity(beat == nil ? 1 : 0.35 + 0.65 * t)
            .position(x: cx * k, y: cy * k)
    }
}

enum GlobalSQLStyle {
    static let gradient = LinearGradient(colors: [.purple, .blue, .teal], startPoint: .topLeading, endPoint: .bottomTrailing)
}

// MARK: - View

struct GlobalSQLTabView: View {
    @Bindable var model: GlobalSQLModel
    let title: String
    @State private var saveName = ""
    @State private var saveError: String?

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: title, subtitle: L("One query over several open databases")) {
                if model.running {
                    ProgressView().controlSize(.small)
                    Button { model.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                        .help("Stop the run (the rows read so far are dropped)")
                }
                Menu {
                    ForEach([10_000, 100_000, 200_000, 1_000_000], id: \.self) { n in
                        Button { model.rowLimit = n } label: {
                            if n == model.rowLimit { Label(n.formatted(), systemImage: "checkmark") } else { Text(verbatim: n.formatted()) }
                        }
                    }
                } label: {
                    Label(String(format: L("%@ rows per block"), model.rowLimit.formatted()), systemImage: "line.3.horizontal.decrease")
                }
                .menuStyle(.button).buttonStyle(.borderless).fixedSize()
                .help("The most rows a block may return")
                Button { model.showSaved.toggle() } label: { Image(systemName: "bookmark") }
                    .iconControl(L("Saved Global Queries"), help: L("Show or hide the saved Global SQL queries"))
                // ⌘I / ⇧⌘I are the editor's own keys (CompletingTextView.onFormat), as in the SQL tab.
                Button { model.format(compact: false, indent: FormatPrefs.indent()) } label: { Label("Format", systemImage: "text.alignleft") }
                    .help("Format the selection or the statement under the cursor, each block in its database's SQL (⌘I; ⇧⌘I: on one line)")
                Button {
                    saveName = SavedQueryStore.global.queries.first { $0.id == model.savedQueryID }?.name ?? ""
                    saveError = nil
                    model.saving = true
                } label: { Label("Save Query…", systemImage: "bookmark.circle") }
                    .help("Save this Global SQL query under a name")
                // Run, with the other ways to run in its menu. ⌘↩ is the window's shortcut, so it runs wherever the
                // focus is in the tab (the editor's own ⌘↩ is not relied on).
                SplitActionButton(action: { model.run() }, menuLabel: L("Other ways to run")) {
                    Label("Run", systemImage: "play.fill")
                } items: {
                    Button("Run Again on Every Source") { model.clearData(); model.run() }
                }
                .help("Run the selection or the statement under the cursor: read the blocks that changed, reuse the rows of the others, then run the final statement (⌘↩)")
                .disabled(model.running)
                Button("") { model.run() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                    .disabled(model.running)
            }
            Divider()
            if !model.guideHidden { GlobalSQLGuide(model: model); Divider() }
            if let n = model.formatNote {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(verbatim: n).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 0)
                    Button { model.formatNote = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                        .iconControl(L("Dismiss"))
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                Divider()
            }
            SidePaneSplit(edge: .trailing, width: 300, minWidth: 240, maxWidth: 560, showSide: model.showSaved) {
                GlobalSavedList(model: model)
            } main: {
                VSplitView {
                    // While it runs, the notes beside the blocks count the seconds.
                    TimelineView(.periodic(from: .now, by: model.running ? 0.2 : 60)) { t in
                        CodeEditor(text: $model.text, language: .sql, handle: model.editor, onRun: { model.run() },
                                   completion: { model.complete($0, $1) },
                                   onFormat: { model.format(compact: $0, indent: FormatPrefs.indent()) },
                                   globalSQL: true, aliasColours: model.aliasColours(), lineNotes: model.lineNotes(now: t.date))
                    }
                    .frame(minHeight: 140, idealHeight: 260)
                    results.frame(minHeight: 160)
                }
            }
        }
        .appSheet(isPresented: $model.saving) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Save Global SQL Query").font(.headline)
                TextField("Name", text: $saveName).frame(width: 320)
                if let e = saveError { Text(verbatim: e).font(.callout).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel") { model.saving = false }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        do { try model.save(name: saveName.trimmingCharacters(in: .whitespaces)); model.saving = false }
                        catch { saveError = error.localizedDescription }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saveName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
            .environment(\.locale, Localization.locale)
        }
        .appSheet(isPresented: $model.showThanks) {
            GlobalSQLThanksSheet(close: { model.showThanks = false }, donate: { model.donateClicked() })
        }
    }

    private func marked(_ d: GridData) -> GridData {
        var d = d
        d.columnMarks = model.columnMarks()
        return d
    }

    private var results: some View {
        VStack(spacing: 0) {
            if let e = model.error {
                ErrorBanner(text: e) { model.error = nil }
                Spacer()
            } else if let r = model.result, !r.columns.isEmpty {
                if let n = model.note {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                        Text(verbatim: n).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        Spacer(minLength: 0)
                        Button { model.note = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                            .iconControl(L("Dismiss"))
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    Divider()
                }
                if let j = model.joins, j.warnings > 0, !model.joinWarningsHidden {
                    GlobalSQLJoinWarnings(model: model, report: j)
                    Divider()
                }
                let ed = model.rows
                if model.summary.view != .grid {
                    SummaryPane(model: model.summary, data: ed?.grid ?? GridData(columns: r.columns, rows: r.rows, version: model.gridVersion),
                                widthKey: "summary|globalsql|\(ObjectIdentifier(model).hashValue)", actions: model.gridActions,
                                drill: SummaryDrill(dialect: .sqlite))
                } else {
                GlobalSQLReadFrom(model: model)
                Divider()
                SidePaneSplit(edge: .trailing, width: model.rowPanelWidth, minWidth: 200, maxWidth: 560,
                              showSide: model.showRowPanel && ed != nil, keepsSide: true, onResize: { model.rowPanelWidth = $0 }) {
                    if let ed { RowDetail(model: ed, shown: model.showRowPanel).id(ObjectIdentifier(ed)) }
                } main: {
                    DataGrid(data: marked(ed?.grid ?? GridData(columns: r.columns, rows: r.rows, version: model.gridVersion,
                                                               numberColumns: GridData.numberColumns(r.columns, dialect: .sqlite))),
                             selectableCells: true, selection: ed?.selection,
                             callbacks: GridCallbacks(onSelect: { ed?.selection = $0 },
                                                      onSort: { c, asc in model.sort(column: c, ascending: asc) }),
                             actions: model.gridActions)
                        .widths("globalsql|\(ObjectIdentifier(model).hashValue)", persist: false)
                }
                }
            } else if model.result != nil {
                Text("The final statement returned no rows.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 6) {
                    Text("Results show here").foregroundStyle(.tertiary)
                    Text(verbatim: L("⌘↩ runs the statement under the cursor, reading its WITH's blocks")).font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            BottomBar {
                if let r = model.result, !r.columns.isEmpty {
                    if model.error == nil { ResultViewPicker(model: model.summary) }
                    Text(verbatim: String(format: L("%d rows"), r.rows.count)).foregroundStyle(.secondary)
                }
                if case .done = model.finalState {
                    let t = model.totals
                    Text(verbatim: String(format: L("Total: %@ rows read · %@ · %@"), t.rows.formatted(),
                                          GlobalChipText.size(t.bytes), GlobalChipText.seconds(model.elapsed)))
                        .foregroundStyle(.secondary).monospacedDigit()
                        .help("Rows read from the databases, the size of their values, and the whole run's time")
                }
                if model.onDisk {
                    Label("On disk", systemImage: "internaldrive").foregroundStyle(.secondary)
                        .help("The rows read grew past 256 MB and were moved to a temporary file, removed when the tab closes")
                }
                if let j = model.joins, j.joins > 0 {
                    Button { model.showJoins.toggle() } label: { Label("Joins", systemImage: "arrow.triangle.branch") }
                        .help("How many rows each row matched in the JOINs, and the keys that did not match only for their case or accents")
                        .appPopover(isPresented: $model.showJoins) { GlobalSQLJoinList(model: model, report: j) }
                }
                Spacer()
                if !model.blocks.isEmpty && !model.running {
                    Button("Forget Data") { model.clearData() }.help("Forget the rows read (the next run reads every block)")
                }
                ElapsedText(seconds: model.elapsed)
                if model.result.map({ !$0.columns.isEmpty }) == true, model.summary.view == .grid {
                    Button { model.showRowPanel.toggle() } label: { Image(systemName: "sidebar.right") }.iconControl(L("Row detail"))
                        .accessibilityAddTraits(model.showRowPanel ? .isSelected : [])
                }
            }
        }
    }
}

enum GlobalChipText {
    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
    static func seconds(_ s: Double) -> String {
        s < 1 ? String(format: "%d ms", Int((s * 1000).rounded())) : s < 10 ? String(format: "%.2f s", s) : String(format: "%.1f s", s)
    }
}

/// Above the result: the databases it was read from, each in the colour its columns have. A click on one chooses it.
private struct GlobalSQLReadFrom: View {
    let model: GlobalSQLModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text(verbatim: L("Read from")).foregroundStyle(.secondary)
                ForEach(model.readFrom) { b in chip(b) }
            }
            .font(.callout)
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
        .chromeSurface()
    }

    private func chip(_ b: GlobalSQLModel.BlockStatus) -> some View {
        let c = model.colour(b.colourKey)
        let ns = c?.mark ?? .secondaryLabelColor
        return Button { model.choosing = b.colourKey } label: {
            HStack(spacing: 6) {
                Circle().fill(Color(nsColor: ns)).frame(width: 9, height: 9)
                Text(verbatim: "@" + b.alias).font(.callout.monospaced())
                Text(verbatim: b.label).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(Color(nsColor: ns).opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(nsColor: ns).opacity(0.7)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(L("Choose the colour of this database's columns"))
        .accessibilityLabel(Text(verbatim: "@" + b.alias + ", " + b.label + (c.map { ", " + $0.title } ?? "")))
        .popover(isPresented: Binding(get: { model.choosing == b.colourKey }, set: { if !$0, model.choosing == b.colourKey { model.choosing = nil } }), arrowEdge: .bottom) {
            SourceColourChoice(title: "@" + b.alias, now: c, choose: { [weak model] in model?.setColour(b.colourKey, $0) }, done: { model.choosing = nil })
        }
    }
}

/// The palette, and the system's colour panel for any other colour.
struct SourceColourChoice: View {
    let title: String
    let now: SourceColour?
    let choose: (SourceColour) -> Void
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: String(format: L("Colour of %@"), title)).font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 8), count: 4), spacing: 8) {
                ForEach(SourceColour.palette.compactMap { SourceColour($0.id) }, id: \.id) { c in
                    Button { choose(c); done() } label: {
                        Circle().fill(Color(nsColor: c.mark)).frame(width: 22, height: 22)
                            .padding(3)
                            .overlay(Circle().strokeBorder(c == now ? Color.primary : .clear, lineWidth: 2))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain).help(c.title)
                    .accessibilityLabel(Text(verbatim: c.title)).accessibilityAddTraits(c == now ? .isSelected : [])
                }
            }
            Button {
                done()
                SourceColourPanel.shared.open(now, change: choose)
            } label: { Text(verbatim: L("Other colour…")) }
        }
        .padding(14)
        .environment(\.locale, Localization.locale)
    }
}

/// The short explanation at the top of the tab, with the open databases' aliases.
private struct GlobalSQLGuide: View {
    let model: GlobalSQLModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles").font(.title3).foregroundStyle(GlobalSQLStyle.gradient)
            VStack(alignment: .leading, spacing: 5) {
                Text("Each WITH block runs on the database after AT @, in that database's own SQL (MongoDB: a find or aggregate that returns flat documents). Its rows become a table named after the block in a local SQLite database, where the final SELECT runs: join a CSV with MySQL and PostgreSQL as if they were one database.")
                    .font(.callout).lineLimit(1...4)
                Text("Blocks only read. Run runs the selection or the statement under the cursor; statements after a WITH, each ended by ;, share its blocks. It reads only the blocks that changed and reuses the rows of the others; Run Again on Every Source, in the menu beside it, reads them all again.")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1...3)
                Text("To read only the rows that match another block, give a block its values: WHERE id IN (signups.user_id), or { $in: [signups.user_id] } in MongoDB. It waits for that block and its database filters by them.")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1...3)
                let s = model.sources()
                if !s.isEmpty {
                    HStack(spacing: 6) {
                        Text("Open databases:").font(.caption).foregroundStyle(.secondary)
                        ForEach(s, id: \.alias) { src in
                            Text(verbatim: "@" + src.alias).font(.caption.monospaced())
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                                .help(src.label)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            Button { model.hideGuide() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Hide this explanation"))
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

/// The saved Global SQL queries: a list of their own, apart from each connection's saved queries.
private struct GlobalSavedList: View {
    let model: GlobalSQLModel
    private var store: SavedQueryStore { SavedQueryStore.global }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Saved Global Queries").font(.headline)
                Spacer()
                Button { model.showSaved = false } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Hide this pane"))
            }
            .padding(10)
            Divider()
            let list = store.list()
            if list.isEmpty {
                Text("Save Query… keeps this tab's text here.").font(.callout).foregroundStyle(.secondary).padding(12)
                Spacer()
            } else {
                List(list) { q in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: q.name).fontWeight(q.id == model.savedQueryID ? .bold : .regular)
                        Text(verbatim: q.sql.replacingOccurrences(of: "\n", with: " ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.text = q.sql; model.savedQueryID = q.id }
                    .contextMenu {
                        Button("Open") { model.text = q.sql; model.savedQueryID = q.id }
                        Divider()
                        Button("Delete", role: .destructive) {
                            store.delete(q.id)
                            if model.savedQueryID == q.id { model.savedQueryID = nil }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }
}

/// Shown every 10th run that read databases (`GlobalSQLThanks.due`), until Make a Donation is clicked.
private struct GlobalSQLThanksSheet: View {
    let close: () -> Void
    let donate: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkles").font(.system(size: 34)).foregroundStyle(GlobalSQLStyle.gradient)
            Text("An advanced feature of great value").font(.title3.weight(.semibold))
            Text("Global SQL joins databases of different kinds in one query, something few tools do. Niu is free and made by one person: if it saves you time, a donation helps it keep growing.")
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(width: 360)
            HStack {
                Button("Not Now") { close() }.keyboardShortcut(.cancelAction)
                Button("Make a Donation") { donate(); NSWorkspace.shared.open(GlobalSQLThanks.url); close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .environment(\.locale, Localization.locale)
    }
}

/// The completion catalog of a MongoDB block in Global SQL: its database's collections and each collection's fields
/// (from a sample of its newest documents), read once each in the background the first time the cursor needs them,
/// as the MongoDB shell's own catalog does.
@MainActor
final class MongoBlockAssist {
    let session: DBSession
    private let database: String
    private weak var editor: EditorHandle?
    private var collectionNames: [String: [String]] = [:]
    private var fieldSamples: [String: [MongoCompletion.Field]] = [:]
    private var reading: Set<String> = []

    init(session: DBSession, database: String, editor: EditorHandle) {
        self.session = session
        self.database = database
        self.editor = editor
    }

    var catalog: MongoShellAssist.Catalog {
        MongoShellAssist.Catalog(
            databases: { [] },
            collections: { [weak self] d in self?.collections(d) ?? [] },
            fields: { [weak self] d, c in self?.fields(d, c) ?? [] })
    }

    /// The columns of a `db.<collection>.find(…)` block: the top-level fields of the collection's sample (a
    /// projection or an aggregate's stages are not read; the block's columns are known once it has run).
    func columns(_ body: String) -> [String] {
        let pattern = #"db\s*\.\s*(?:getCollection\(\s*['"]([^'"]+)['"]\s*\)|([A-Za-z_$][\w$]*))\s*\.\s*find\b"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)) else { return [] }
        let ns = body as NSString
        let coll = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ns.substring(with: m.range(at: 2))
        var seen = Set<String>()
        return fields(nil, coll).map(\.path).filter { !$0.contains(".") && seen.insert($0).inserted }
    }

    private var current: String {
        if !database.isEmpty { return database }
        if case .mongo(let d) = session.backend { return d.defaultDatabase }
        return ""
    }

    private func collections(_ name: String?) -> [String] {
        let target = name ?? current
        if let n = collectionNames[target] { return n }
        read("c:" + target) { d in try d.listCollections(db: target).map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
            done: { [weak self] in self?.collectionNames[target] = $0 }
        return []
    }

    private func fields(_ name: String?, _ coll: String) -> [MongoCompletion.Field] {
        let target = name ?? current, key = target + "\u{0}" + coll
        if let f = fieldSamples[key] { return f }
        read("f:" + key) { d in
            try d.find(db: target, coll: coll, filter: BSONDocument(), projection: nil,
                       sort: BSONDocument([("_id", .int32(-1))]), skip: 0, limit: MongoShellModel.sampleSize)
        } done: { [weak self] docs in self?.fieldSamples[key] = MongoCompletion.fields(docs) }
        return []
    }

    /// A read that fails is not tried again (no request at every key typed); the list offers what it has.
    private func read<T: Sendable>(_ what: String, _ work: @escaping @Sendable (MongoDriver) throws -> T, done: @escaping (T) -> Void) {
        guard !reading.contains(what), case .mongo(let d) = session.backend else { return }
        reading.insert(what)
        Task {
            let value = try? await session.perform(origin: .app) { try work(d) }
            if let value { done(value) }
            (editor?.textView as? CompletingTextView)?.completionDataChanged()
        }
    }
}
