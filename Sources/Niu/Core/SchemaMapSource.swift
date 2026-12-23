import Foundation
import FalciotBusinessCentral

/// Where a Schema Map's relations and columns come from: a SQL database's catalog, or the metadata an API connection
/// already holds (a Business Central or OData `$metadata`, a GraphQL schema). The tables are the ones the sidebar lists.
struct SchemaMapSource: Sendable {
    /// What a source knows of the relations: the keys, which of them join a row to the row it is a part of
    /// (`SchemaRelation.owned`, by `ForeignKey.id`), and whether a key without columns is a relation (`bare`: an
    /// API's navigation property that names no property).
    struct Keys: Sendable {
        var keys: [ForeignKey] = []
        var owned: Set<String> = []
        var bare = false
    }

    /// Every relation of the database (`schema`: the one on screen, for the engines that read one at a time).
    var keys: @Sendable (_ schema: String?) throws -> Keys
    var columns: @Sendable (TableRef) throws -> [ColumnDef]
    /// The dialect a path's SELECT is written in; nil where there is no SQL to write (an API).
    var dialect: SQLDialect?

    static func sql(_ d: SQLDriver, kind: DBKind) -> SchemaMapSource {
        SchemaMapSource(keys: { Keys(keys: try ForeignKeyCatalog.loadAll(d, kind: kind, schema: $0)) }, columns: { try d.columns(of: $0) }, dialect: d.dialect)
    }

    /// `database`: the API family the tables belong to (`DatabaseSpace.name`).
    static func api(_ d: BusinessCentralDriver, database: String) -> SchemaMapSource {
        SchemaMapSource(keys: { _ in try d.allRelations(database) }, columns: { try d.columns(database, $0.name) }, dialect: nil)
    }

    /// Whether a connection of this kind has a map: the SQL engines whose foreign keys are read, and the APIs whose
    /// metadata says how their tables are related (an OpenAPI document does not).
    static func available(_ kind: DBKind, sql: Bool, api: Bool) -> Bool {
        if sql { return ForeignKeyCatalog.supported(kind) }
        return api && (kind == .businesscentral || kind == .odata || kind == .graphql)
    }
}

extension BusinessCentralDriver {
    /// Every relation of an API family, from the metadata already read for its tables: nothing is asked of the server
    /// that listing the tables did not ask.
    func allRelations(_ database: String) throws -> SchemaMapSource.Keys {
        if openAPI != nil { return SchemaMapSource.Keys() }
        if let graph { return SchemaMapSource.Keys(keys: try graph.allForeignKeys()) }
        let f = family(database)
        return Self.relations(in: try catalog(f), webServices: f.isWebServices)
    }

    /// The relations a `$metadata` declares between its entity sets (each type's first set), for the map. More than
    /// a table tab's keys (`foreignKeys(_:_:)`), which are only the ones a row can be followed by:
    ///
    /// - a single-valued navigation property: this set references the target's, on the properties its
    ///   `ReferentialConstraint` names (or `<navigation>Id`, as the standard API names them); when it names none, a
    ///   relation without columns;
    /// - a collection with a constraint: as OData defines it, `Property` is this type's and `ReferencedProperty` the
    ///   target's. When `Property` is this type's own key (and the other is not the target's), this type is the one
    ///   referenced: the target's rows hold its key, so the relation goes from the target to here;
    /// - a collection without a constraint (an order's lines): the target references this set. When a relation from
    ///   the target to here is already known it is that one; otherwise a relation without columns.
    ///
    /// Owned (`SchemaRelation.owned`): a relation whose columns are part of its own table's key (a line's document
    /// number), and the relations to a type that contains the table (`ContainsTarget`) when none of them is so marked.
    /// Pure: tested.
    static func relations(in c: CSDL, webServices: Bool) -> SchemaMapSource.Keys {
        let targets = c.targets(webServices: webServices)
        var setOf: [String: String] = [:]
        for t in targets where setOf[t.type] == nil { setOf[t.type] = t.name }
        var keyOf: [String: Set<String>] = [:]
        func table(_ n: String) -> TableRef { TableRef(schema: nil, name: n, kind: .table) }
        var out = SchemaMapSource.Keys(bare: true)
        var seen = Set<String>()
        func add(_ name: String, _ from: String, _ columns: [String], _ to: String, _ refColumns: [String]) {
            let fk = ForeignKey(name: name, table: table(from), columns: columns, refTable: table(to), refColumns: refColumns)
            // The same columns to the same table twice (two navigation properties over one key) are one relation.
            let pair = [from, to, columns.isEmpty ? name : columns.joined(separator: ","), refColumns.joined(separator: ",")].joined(separator: "\u{1f}")
            if seen.insert(pair).inserted { out.keys.append(fk) }
        }
        /// Collections that name no property: `child` rows belong to, or are listed by, `parent`.
        var lists: [(parent: String, child: String, name: String, contains: Bool)] = []
        for t in targets {
            guard let type = c.entityType(t.type) else { continue }
            keyOf[t.name] = Set(type.key)
            let mine = Set(type.properties.map(\.name))
            for n in type.navigation {
                let element = CSDL.elementType(n.type)
                guard let other = setOf[element], let otherType = c.entityType(element) else { continue }
                if n.isSingle {
                    if let l = link(type, n, catalog: c) { add(n.name, t.name, l.columns, other, l.refColumns) }
                    else { add(n.name, t.name, [], other, []) }
                } else if n.constraints.isEmpty {
                    lists.append((t.name, other, n.name, n.containsTarget))
                } else {
                    let own = n.constraints.map(\.property), theirs = n.constraints.map(\.referencedProperty)
                    let known = Set(otherType.properties.map(\.name))
                    guard own.allSatisfy(mine.contains), theirs.allSatisfy(known.contains) else { continue }
                    if Set(own) == Set(type.key), Set(theirs) != Set(otherType.key) { add(n.name, other, theirs, t.name, own) }
                    else { add(n.name, t.name, own, other, theirs) }
                }
            }
        }
        for fk in out.keys where !fk.columns.isEmpty {
            if let key = keyOf[fk.table.name], key.count > fk.columns.count, fk.columns.allSatisfy(key.contains) { out.owned.insert(fk.id) }
        }
        for l in lists where l.parent != l.child {
            let known = out.keys.filter { $0.table.name == l.child && $0.refTable.name == l.parent }
            if known.isEmpty {
                add(l.name, l.child, [], l.parent, [])
                if l.contains, let fk = out.keys.last { out.owned.insert(fk.id) }
            } else if l.contains, !known.contains(where: { out.owned.contains($0.id) }) {
                for fk in known { out.owned.insert(fk.id) }
            }
        }
        return out
    }
}

extension GraphQLAPI {
    /// The relations between a schema's tables: each `<field>.id` column whose type a table lists. Unlike a table
    /// tab's keys, the type need not be readable by id: the map draws the relation, it does not follow it. Pure:
    /// tested.
    static func foreignKeys(_ c: Catalog) -> [ForeignKey] {
        var out: [ForeignKey] = []
        for t in c.tables {
            for col in c.columns[t.name] ?? [] {
                guard let ref = col.ref, let target = c.tableOf[ref] else { continue }
                out.append(ForeignKey(name: col.path[0], table: TableRef(schema: nil, name: t.name, kind: .table), columns: [col.name],
                                      refTable: TableRef(schema: nil, name: target, kind: .table), refColumns: ["id"]))
            }
        }
        return out
    }
}
