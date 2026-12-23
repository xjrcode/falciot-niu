import Foundation
import CoreGraphics

// The Schema Map (MECHANICS.md, "Schema Map"): the tables of a database and the relations between them as a graph,
// the neighbourhood of one table, the paths between two tables and the JOINs that follow a path. Pure: tested by
// `SelfTestSchemaGraph`. The map's tab and canvas are in `UI/SchemaMapTab.swift` and `UI/SchemaMapCanvas.swift`.

/// One relation between two tables: `columns` of `from` hold the values of `refColumns` of `to`, pair by pair.
struct SchemaRelation: Hashable, Sendable, Identifiable {
    /// Where the relation comes from. Only declared foreign keys today; a relation that is guessed or drawn by hand
    /// gets its own case, so the map and the generated SQL can say which is which.
    enum Origin: String, Sendable { case declared }

    var name: String
    var from: TableRef
    var columns: [String]
    var to: TableRef
    var refColumns: [String]
    var origin: Origin = .declared
    /// The table that holds the key is a part of the one it references (an order's lines): the key is in its own
    /// primary key, or the source says the parent contains it. Among paths of one length, one through such a
    /// relation comes first.
    var owned = false

    var id: String {
        [from.id, name, columns.joined(separator: ","), to.id, refColumns.joined(separator: ",")].joined(separator: "\u{1f}")
    }
    /// The key as `table.column` of the table that holds it; a relation whose columns the source does not give (an
    /// API's navigation property without a constraint): `table · name`.
    var keyTitle: String { columns.isEmpty ? from.id + " · " + name : ForeignKey.describe(from, columns) }
    var isSelfReference: Bool { from.id == to.id }

    /// Columns that say who touched a row (`created_by`, `updatedBy`, `modified_by_id`…): nearly every table has them
    /// and they all point at the users' table, so a path through one is rarely the path that was meant.
    var isAudit: Bool {
        columns.contains { c in
            var s = c.lowercased().filter { $0 != "_" && $0 != " " }
            if s.hasSuffix("id"), s.count > 2 { s.removeLast(2) }
            return SchemaGraph.auditColumns.contains(s)
        }
    }
}

/// A table in a map with its place among the levels: 0 the focused table, negative the tables it references (drawn at
/// its left), positive the tables that reference it (at its right); the number is the distance in relations.
struct SchemaLevel: Hashable, Sendable {
    var id: String
    var level: Int
}

/// A way from one table to another: relations followed one after the other, each in its own direction.
struct SchemaPath: Hashable, Sendable, Identifiable {
    /// The table the path starts at (an index into `SchemaGraph.tables`).
    var start: Int
    var steps: [SchemaGraph.Step]
    /// What the path is ranked by: its length, plus a little for every step that is less likely the one meant.
    var cost: Double = 0

    var id: String { String(start) + ":" + steps.map { String($0.relation) + ($0.forward ? ">" : "<") }.joined(separator: ",") }
}

struct SchemaGraph: Sendable {
    /// One relation followed from one of its tables: `forward` from the table that holds the key to the one it
    /// references, otherwise the other way round.
    struct Step: Hashable, Sendable {
        var relation: Int
        var forward: Bool
    }

    private(set) var tables: [TableRef] = []
    private(set) var relations: [SchemaRelation] = []
    private var indexOf: [String: Int] = [:]
    /// Per table, the steps that leave it. A self-reference is in `loops`, not here: it leads nowhere else.
    private var adjacency: [[Step]] = []
    private var loops: [[Int]] = []
    /// Per relation, the indices of its two tables (the one that holds the key, the one it references).
    private var ends: [(from: Int, to: Int)] = []

    /// A table with more relations than this is not opened by itself when a neighbourhood grows (it would bring half
    /// the database with it), and a path through it costs a little more.
    static let hubDegree = 30
    static let auditColumns: Set<String> = ["createdby", "updatedby", "deletedby", "modifiedby", "changedby", "lastmodifiedby", "lastupdatedby",
                                            "createduser", "updateduser", "modifieduser"]

    init() {}

    /// `tables`: the tables the database lists (in the order they are offered); the tables a key names that are not
    /// among them (another schema) are added after them. A key read twice is kept once. `owned`: the ids of the keys
    /// whose table is a part of the one referenced (`SchemaRelation.owned`). `bare`: keys without columns are
    /// relations too (an API's; in a SQL catalog such a row is a broken one and is left out).
    init(tables: [TableRef], foreignKeys: [ForeignKey], owned: Set<String> = [], bare: Bool = false) {
        for t in tables { add(t) }
        var seen = Set<String>()
        for fk in foreignKeys where (bare || !fk.columns.isEmpty) && fk.columns.count == fk.refColumns.count {
            var r = SchemaRelation(name: fk.name, from: fk.table, columns: fk.columns, to: fk.refTable, refColumns: fk.refColumns)
            r.owned = owned.contains(fk.id)
            guard seen.insert(r.id).inserted else { continue }
            let a = add(fk.table), b = add(fk.refTable)
            let i = relations.count
            relations.append(r)
            ends.append((a, b))
            if a == b { loops[a].append(i); continue }
            adjacency[a].append(Step(relation: i, forward: true))
            adjacency[b].append(Step(relation: i, forward: false))
        }
    }

    @discardableResult
    private mutating func add(_ t: TableRef) -> Int {
        if let i = indexOf[t.id] { return i }
        indexOf[t.id] = tables.count
        tables.append(t)
        adjacency.append([])
        loops.append([])
        return tables.count - 1
    }

    func index(_ id: String) -> Int? { indexOf[id] }
    func table(_ id: String) -> TableRef? { indexOf[id].map { tables[$0] } }
    func steps(of table: Int) -> [Step] { adjacency[table] }
    func selfReferences(of table: Int) -> [Int] { loops[table] }
    /// The table a step leads to.
    func target(_ s: Step) -> Int { s.forward ? ends[s.relation].to : ends[s.relation].from }
    /// The table a step leaves.
    func source(_ s: Step) -> Int { s.forward ? ends[s.relation].from : ends[s.relation].to }
    /// How many relations a table takes part in (a self-reference counts once).
    func degree(_ id: String) -> Int { indexOf[id].map { adjacency[$0].count + loops[$0].count } ?? 0 }

    /// The tables one relation away, each once, in the order the relations give them.
    func neighbours(of id: String) -> [String] {
        guard let i = indexOf[id] else { return [] }
        var seen = Set<Int>(), out: [String] = []
        for s in adjacency[i] {
            let t = target(s)
            if seen.insert(t).inserted { out.append(tables[t].id) }
        }
        return out
    }

    /// The table with the most relations (the first of them): where a map opens when nobody says where.
    var mostConnected: String? {
        var best: (id: String, degree: Int)?
        for t in tables {
            let d = degree(t.id)
            if d > (best?.degree ?? 0) { best = (t.id, d) }
        }
        return best?.id ?? tables.first?.id
    }

    // MARK: neighbourhood

    /// The focused table and the tables at most `hops` relations from it, breadth first, with their level
    /// (`SchemaLevel`). A table reached both ways is on the side it was first reached from: the referenced side
    /// first. A hub (`hubDegree`) other than the focus is shown but not opened. At most `cap` tables: `truncated`.
    func neighbourhood(of focus: String, hops: Int, cap: Int = 150) -> (levels: [SchemaLevel], truncated: Bool) {
        guard let f = indexOf[focus] else { return ([], false) }
        var level: [Int: Int] = [f: 0]
        var order = [f]
        var queue = [f], head = 0
        var truncated = false
        while head < queue.count {
            let u = queue[head]; head += 1
            let lu = level[u] ?? 0
            guard abs(lu) < hops else { continue }
            if u != f, adjacency[u].count > Self.hubDegree { continue }
            // The referenced side first, then by name: the same map every time.
            let next = adjacency[u].sorted { a, b in
                if a.forward != b.forward { return a.forward }
                return tables[target(a)].id.localizedStandardCompare(tables[target(b)].id) == .orderedAscending
            }
            for s in next {
                let v = target(s)
                guard level[v] == nil else { continue }
                if order.count >= cap { truncated = true; break }
                let sign = lu == 0 ? (s.forward ? -1 : 1) : (lu < 0 ? -1 : 1)
                level[v] = sign * (abs(lu) + 1)
                order.append(v)
                queue.append(v)
            }
        }
        return (order.map { SchemaLevel(id: tables[$0].id, level: level[$0] ?? 0) }, truncated)
    }

    /// The whole database in layers: a table that references no other is on level 1 and every other one a level
    /// past the furthest table it references, so that every key points to the left (a key that closes a cycle is
    /// the exception). `loose`: the tables with no relation to another. At most `cap` tables, the related ones
    /// first: `truncated`.
    func layers(cap: Int = 300) -> (levels: [SchemaLevel], loose: [String], truncated: Bool) {
        let n = tables.count
        let referenced = adjacency.map { steps in steps.filter(\.forward).map { target($0) } }
        // -1: not seen; -2: being worked out (a key back to it closes a cycle and is left out).
        var depth = [Int](repeating: -1, count: n)
        for root in 0..<n where depth[root] == -1 {
            var stack: [(table: Int, next: Int)] = [(root, 0)]
            depth[root] = -2
            while let top = stack.last {
                let out = referenced[top.table]
                if top.next < out.count {
                    stack[stack.count - 1].next += 1
                    let v = out[top.next]
                    if depth[v] == -1 { depth[v] = -2; stack.append((v, 0)) }
                } else {
                    depth[top.table] = out.reduce(0) { max($0, depth[$1] >= 0 ? depth[$1] + 1 : 0) }
                    stack.removeLast()
                }
            }
        }
        var levels: [SchemaLevel] = [], loose: [String] = []
        for i in 0..<n where !adjacency[i].isEmpty && levels.count < cap { levels.append(SchemaLevel(id: tables[i].id, level: depth[i] + 1)) }
        for i in 0..<n where adjacency[i].isEmpty && levels.count + loose.count < cap { loose.append(tables[i].id) }
        // A table whose referenced tables were all cut would stand alone in a far column: the cut is by list order,
        // so it only happens past the cap, and the map says it is not whole.
        return (levels, loose, levels.count + loose.count < n)
    }

    /// The neighbours of `id` that `visible` does not have: the "+N" a table shows while some of its relations are
    /// off the map.
    func hidden(of id: String, visible: Set<String>) -> [String] { neighbours(of: id).filter { !visible.contains($0) } }

    // MARK: paths

    /// The tables a path can reach from `id`: those at most `maxDepth` relations away, in either direction (the
    /// limit of `paths`). Find Path offers these.
    func reachable(from id: String, maxDepth: Int = 6) -> Set<String> {
        guard let s = indexOf[id] else { return [] }
        var dist = [s: 0]
        var queue = [s], head = 0
        while head < queue.count {
            let u = queue[head]; head += 1
            guard let d = dist[u], d < maxDepth else { continue }
            for st in adjacency[u] {
                let v = target(st)
                if dist[v] == nil { dist[v] = d + 1; queue.append(v) }
            }
        }
        return Set(dist.keys.filter { $0 != s }.map { tables[$0].id })
    }

    /// The table indices a path goes through, its start first.
    func tables(on p: SchemaPath) -> [Int] {
        var out = [p.start]
        for s in p.steps { out.append(target(s)) }
        return out
    }

    /// The relations between two tables, in either direction: `limit` paths at most, the cheapest first.
    ///
    /// Paths are simple (no table twice) and at most `maxDepth` relations long. The shortest length is found first
    /// (breadth first from the target); then every path of that length is listed, then of one more, up to `extra`
    /// more, stopping once there are enough. Two relations between the same two tables make two paths. The search
    /// gives up after `budget` steps on a graph too tangled to list (`truncated`: there may be more).
    func paths(from: String, to: String, extra: Int = 2, maxDepth: Int = 6, limit: Int = 12, budget: Int = 200_000)
        -> (paths: [SchemaPath], truncated: Bool) {
        guard let s = indexOf[from], let t = indexOf[to], s != t else { return ([], false) }
        // Distance to the target, for pruning: a step that cannot arrive in the relations left is not taken.
        var dist = [Int](repeating: Int.max, count: tables.count)
        dist[t] = 0
        var queue = [t], head = 0
        while head < queue.count {
            let u = queue[head]; head += 1
            for st in adjacency[u] {
                let v = target(st)
                if dist[v] == Int.max { dist[v] = dist[u] + 1; queue.append(v) }
            }
        }
        guard dist[s] <= maxDepth else { return ([], false) }

        var found: [SchemaPath] = []
        var spent = 0
        var truncated = false
        let enough = limit * 8
        var visited = [Bool](repeating: false, count: tables.count)
        var stack: [Step] = []

        func walk(_ u: Int, _ left: Int) {
            if truncated { return }
            if u == t {
                if left == 0 { found.append(SchemaPath(start: s, steps: stack)) }
                return
            }
            guard left > 0 else { return }
            for st in adjacency[u] {
                let v = target(st)
                guard !visited[v], dist[v] <= left - 1 else { continue }
                spent += 1
                if spent > budget || found.count >= enough { truncated = true; return }
                visited[v] = true
                stack.append(st)
                walk(v, left - 1)
                stack.removeLast()
                visited[v] = false
            }
        }

        for length in dist[s]...min(dist[s] + extra, maxDepth) {
            visited[s] = true
            walk(s, length)
            visited[s] = false
            if truncated || found.count >= limit { break }
        }
        for i in found.indices { found[i].cost = cost(found[i]) }
        found.sort { a, b in a.cost != b.cost ? a.cost < b.cost : describe(a) < describe(b) }
        if found.count > limit { truncated = true }
        return (Array(found.prefix(limit)), truncated)
    }

    /// A path's length, adjusted so that among paths of one length the one most likely meant comes first:
    /// - half a relation more for every audit column on the way (`SchemaRelation.isAudit`), a quarter for every hub;
    /// - more for every table the path only turns round at: reached by a key and left by another table's key to it
    ///   (orders → salespeople ← items). The two tables merely share a value there, and the more tables point at it
    ///   the less it says (0.2, plus 0.04 per table that references it, up to 20). Going through a table that holds
    ///   both keys (orders ← lines → items) costs nothing: that table is what joins them;
    /// - 0.3 less for every relation to the table a row is a part of (`SchemaRelation.owned`).
    func cost(_ p: SchemaPath) -> Double {
        var c = Double(p.steps.count)
        for s in p.steps {
            if relations[s.relation].isAudit { c += 0.5 }
            if relations[s.relation].owned { c -= 0.3 }
        }
        for i in tables(on: p).dropFirst().dropLast() where adjacency[i].count > Self.hubDegree { c += 0.25 }
        for (a, b) in zip(p.steps, p.steps.dropFirst()) where a.forward && !b.forward {
            let referencing = adjacency[target(a)].reduce(0) { $0 + ($1.forward ? 0 : 1) }
            c += 0.2 + 0.04 * Double(min(referencing, 20))
        }
        return c
    }

    /// The key each step of a path follows, as `table.column` of the table that holds it (`orders.customer_id`; a
    /// composite key: `shipments.(order_id, line_no)`).
    func keys(of p: SchemaPath) -> [String] { p.steps.map { relations[$0.relation].keyTitle } }

    /// `orders → customers`, with the key's columns when two paths go through the same tables:
    /// `orders (billing_customer_id) → customers`.
    func describe(_ p: SchemaPath, columns: Bool = true) -> String {
        var out = tables[p.start].id
        for s in p.steps {
            let r = relations[s.relation]
            let cols = columns ? " (" + (r.columns.isEmpty ? r.name : r.columns.joined(separator: ", ")) + ")" : ""
            out += s.forward ? cols + " → " + tables[target(s)].id : " ← " + tables[target(s)].id + cols
        }
        return out
    }
}

// MARK: - JOINs

enum SchemaJoin {
    /// Words an alias must not be (the short ones a table's initials can make).
    private static let reserved: Set<String> = ["as", "at", "by", "do", "go", "if", "in", "is", "no", "of", "on", "or", "to", "all", "and", "any",
                                                "asc", "end", "for", "key", "not", "set", "top", "use", "add"]

    /// One alias per table of the path, in its order: the initials of the table's words (`order_items` → `oi`), with
    /// a number when two tables give the same or the initials are a keyword.
    static func aliases(_ names: [String]) -> [String] {
        var used = Set<String>(), out: [String] = []
        for n in names {
            let words = n.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            var base = String(words.compactMap { $0.first }.filter { $0.isLetter && $0.isASCII }).lowercased()
            if base.isEmpty { base = "t" }
            base = String(base.prefix(4))
            var a = base, k = 1
            while used.contains(a) || reserved.contains(a) { k += 1; a = base + String(k) }
            used.insert(a)
            out.append(a)
        }
        return out
    }

    /// `SELECT * FROM a JOIN b ON …` following `path`, in `dialect`. A key of several columns joins on all of them.
    /// A step that follows a key whose column may be NULL (`nullable`) is a LEFT JOIN, and so is every step after
    /// it: the rows without the reference stay in the result.
    static func sql(_ path: SchemaPath, in g: SchemaGraph, dialect d: SQLDialect, nullable: (TableRef, String) -> Bool = { _, _ in false }) -> String {
        let tables = g.tables(on: path).map { g.tables[$0] }
        let alias = aliases(tables.map(\.name))
        var lines = ["SELECT *", "FROM " + d.qualified(tables[0]) + " " + alias[0]]
        var left = false
        for (i, s) in path.steps.enumerated() {
            let r = g.relations[s.relation]
            let here = alias[i], there = alias[i + 1]
            if s.forward, r.columns.contains(where: { nullable(r.from, $0) }) { left = true }
            let on = zip(r.columns, r.refColumns).map { col, ref in
                s.forward ? there + "." + d.quoteIdent(ref) + " = " + here + "." + d.quoteIdent(col)
                          : there + "." + d.quoteIdent(col) + " = " + here + "." + d.quoteIdent(ref)
            }
            lines.append((left ? "LEFT JOIN " : "JOIN ") + d.qualified(tables[i + 1]) + " " + there + " ON " + on.joined(separator: " AND "))
        }
        return lines.joined(separator: "\n") + ";"
    }
}

// MARK: - Layout

/// Where the tables of a map go: one column of tables per level, the focused table in the middle, the tables it
/// references at its left and the tables that reference it at its right. Sizes are in the map's own points.
enum SchemaLayout {
    static let nodeWidth: CGFloat = 230
    static let headerHeight: CGFloat = 30
    static let rowHeight: CGFloat = 20
    static let columnGap: CGFloat = 120
    static let rowGap: CGFloat = 26
    /// A level taller than this is folded into several columns side by side.
    static let maxColumnHeight: CGFloat = 1500

    static func nodeHeight(rows: Int) -> CGFloat { headerHeight + CGFloat(rows) * rowHeight + (rows > 0 ? 6 : 0) }

    /// The top-left corner of every table. Within a level the tables are ordered by where their neighbours of the
    /// level before stand (so relations cross less), then by name. `heights`: each table's height (the default: a
    /// header alone). `neighbours`: the tables one relation away.
    static func place(_ levels: [SchemaLevel], heights: [String: CGFloat], neighbours: (String) -> [String]) -> [String: CGPoint] {
        var byLevel: [Int: [String]] = [:]
        for l in levels { byLevel[l.level, default: []].append(l.id) }
        var origin: [String: CGPoint] = [:]
        var centre: [String: CGFloat] = [:]
        func height(_ id: String) -> CGFloat { heights[id] ?? headerHeight }

        /// Stacks `ids` in columns from `x` outwards (`direction` -1 left, 1 right); returns the x where the next
        /// level starts.
        func stack(_ ids: [String], x: CGFloat, direction: CGFloat) -> CGFloat {
            var columns: [[String]] = [[]]
            var used: CGFloat = 0
            for id in ids {
                let h = height(id) + rowGap
                if used + h > maxColumnHeight, !columns[columns.count - 1].isEmpty { columns.append([]); used = 0 }
                columns[columns.count - 1].append(id)
                used += h
            }
            var cx = x
            for col in columns {
                let total = col.reduce(0) { $0 + height($1) } + rowGap * CGFloat(max(col.count - 1, 0))
                var y = -total / 2
                for id in col {
                    origin[id] = CGPoint(x: direction < 0 ? cx - nodeWidth : cx, y: y)
                    centre[id] = y + height(id) / 2
                    y += height(id) + rowGap
                }
                cx += direction * (nodeWidth + columnGap)
            }
            return cx
        }

        // The focused table in the middle; should a level 0 ever hold more, they are stacked, never one over another.
        _ = stack((byLevel[0] ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending }, x: -nodeWidth / 2, direction: 1)
        for direction in [-1, 1] {
            var x = CGFloat(direction) * (nodeWidth / 2 + columnGap)
            // The levels there are, nearest first: one left empty (its tables hidden) does not end the side.
            for level in byLevel.keys.filter({ $0 * direction > 0 }).sorted(by: { abs($0) < abs($1) }) {
                let ids = byLevel[level] ?? []
                let keyed = ids.map { id -> (id: String, at: CGFloat) in
                    let ys = neighbours(id).compactMap { centre[$0] }
                    return (id, ys.isEmpty ? 0 : ys.reduce(0, +) / CGFloat(ys.count))
                }
                let sorted = keyed.sorted { a, b in
                    a.at != b.at ? a.at < b.at : a.id.localizedStandardCompare(b.id) == .orderedAscending
                }.map(\.id)
                x = stack(sorted, x: x, direction: CGFloat(direction))
            }
        }
        return origin
    }

    static let looseGap: CGFloat = 40

    /// The whole database (`SchemaGraph.layers`): the layers left to right, and under them the tables with no
    /// relation, close under them in rows as wide as the layers (six tables at least, more when there are many).
    static func placeAll(_ levels: [SchemaLevel], loose: [String], heights: [String: CGFloat], neighbours: (String) -> [String]) -> [String: CGPoint] {
        var origin = place(levels, heights: heights, neighbours: neighbours)
        var box = CGRect.null
        for (id, p) in origin { box = box.union(CGRect(x: p.x, y: p.y, width: nodeWidth, height: heights[id] ?? headerHeight)) }
        let left = box.isNull ? 0 : box.minX
        let fitting = Int(((box.isNull ? 0 : box.width) + looseGap) / (nodeWidth + looseGap))
        let perRow = max(fitting, 6, Int((Double(loose.count) * 0.3).squareRoot().rounded(.up)))
        var y = box.isNull ? 0 : box.maxY + 2 * rowGap
        for start in stride(from: 0, to: loose.count, by: perRow) {
            let row = loose[start..<min(start + perRow, loose.count)]
            for (i, id) in row.enumerated() { origin[id] = CGPoint(x: left + CGFloat(i) * (nodeWidth + looseGap), y: y) }
            y += (row.map { heights[$0] ?? headerHeight }.max() ?? headerHeight) + rowGap
        }
        return origin
    }
}

// MARK: - Reading

extension ForeignKeyCatalog {
    /// PostgreSQL: every foreign key of the database, one row per column pair (`postgresSQL` without its table).
    static let postgresAllSQL = """
        SELECT c.conname, cn.nspname, cl.relname, a.attname, fn.nspname, fl.relname, fa.attname, k.i
        FROM pg_constraint c
        JOIN pg_class cl ON cl.oid = c.conrelid JOIN pg_namespace cn ON cn.oid = cl.relnamespace
        JOIN pg_class fl ON fl.oid = c.confrelid JOIN pg_namespace fn ON fn.oid = fl.relnamespace
        CROSS JOIN LATERAL unnest(c.conkey, c.confkey) WITH ORDINALITY AS k(a, f, i)
        JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.a
        JOIN pg_attribute fa ON fa.attrelid = c.confrelid AND fa.attnum = k.f
        WHERE c.contype = 'f'
        ORDER BY cn.nspname, cl.relname, c.conname, k.i
        """

    /// MySQL and MariaDB: the keys of the database in use, and those of other databases that point into it.
    static let mysqlAllSQL = """
        SELECT CONSTRAINT_NAME, TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME, ORDINAL_POSITION
        FROM information_schema.KEY_COLUMN_USAGE
        WHERE REFERENCED_TABLE_NAME IS NOT NULL AND (TABLE_SCHEMA = DATABASE() OR REFERENCED_TABLE_SCHEMA = DATABASE())
        ORDER BY 2, 3, 1, 8
        """

    /// SQL Server: every foreign key of the database (`sqlServerSQL` without its table).
    static let sqlServerAllSQL = """
        SELECT fk.name, SCHEMA_NAME(pt.schema_id), pt.name, pc.name, SCHEMA_NAME(rt.schema_id), rt.name, rc.name, fkc.constraint_column_id
        FROM sys.foreign_keys fk
        JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
        JOIN sys.tables pt ON pt.object_id = fkc.parent_object_id
        JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
        JOIN sys.tables rt ON rt.object_id = fkc.referenced_object_id
        JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
        ORDER BY 2, 3, 1, 8
        """

    /// Every foreign key of the database in use, in one catalog query (two for SQLite), on the session queue. The
    /// tables carry the schema the sidebar gives them, as `load` does. `schema`: the BigQuery dataset (its keys are
    /// read per dataset; none without one).
    static func loadAll(_ d: SQLDriver, kind: DBKind, schema: String?) throws -> [ForeignKey] {
        guard supported(kind) else { return [] }
        switch kind {
        case .postgres:
            return assemble(try d.query(postgresAllSQL).rows)
        case .mysql, .mariadb:
            return assemble(try d.query(mysqlAllSQL).rows, localSchema: d.currentDatabase, keepSchemas: false)
        case .sqlserver:
            return assemble(try d.query(sqlServerAllSQL).rows)
        case .sqlite:
            let fkRows = try d.query(sqliteSQL).rows
            if fkRows.isEmpty { return [] }
            let names = Array(Set(fkRows.compactMap { $0.count > 3 ? $0[3] : nil }.map { $0.lowercased() }))
            return assembleSQLite(fkRows, columns: try d.query(sqliteColumnsSQL(names)).rows)
        case .bigquery:
            guard let schema, !schema.isEmpty else { return [] }
            let project = d.currentDatabase
            return assembleBigQuery(try d.query(bigQuerySQL(project: project, dataset: schema)).rows, project: project)
        case .csv, .mongo, .redis, .businesscentral, .duckdb, .steampipe, .pawrly, .openapi, .odata, .graphql:
            return []
        }
    }
}
