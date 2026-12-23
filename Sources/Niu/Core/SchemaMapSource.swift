import Foundation
import FalciotBusinessCentral

/// Where a Schema Map's relations and columns come from: a SQL database's catalog, or the metadata an API connection
/// already holds (a Business Central or OData `$metadata`, a GraphQL schema). The tables are the ones the sidebar lists.
struct SchemaMapSource: Sendable {
    /// Every relation of the database (`schema`: the one on screen, for the engines that read one at a time).
    var keys: @Sendable (_ schema: String?) throws -> [ForeignKey]
    var columns: @Sendable (TableRef) throws -> [ColumnDef]
    /// The dialect a path's SELECT is written in; nil where there is no SQL to write (an API).
    var dialect: SQLDialect?

    static func sql(_ d: SQLDriver, kind: DBKind) -> SchemaMapSource {
        SchemaMapSource(keys: { try ForeignKeyCatalog.loadAll(d, kind: kind, schema: $0) }, columns: { try d.columns(of: $0) }, dialect: d.dialect)
    }

    /// `database`: the API family the tables belong to (`DatabaseSpace.name`).
    static func api(_ d: BusinessCentralDriver, database: String) -> SchemaMapSource {
        SchemaMapSource(keys: { _ in try d.allForeignKeys(database) }, columns: { try d.columns(database, $0.name) }, dialect: nil)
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
    func allForeignKeys(_ database: String) throws -> [ForeignKey] {
        if openAPI != nil { return [] }
        if let graph { return try graph.allForeignKeys() }
        let f = family(database)
        return Self.foreignKeys(in: try catalog(f), webServices: f.isWebServices)
    }

    /// The relations a `$metadata` declares, as `foreignKeys(_:_:)` reads them for one table: each single-valued
    /// navigation property that says which property holds the target's key, to the first entity set of the target's
    /// type. Pure: tested.
    static func foreignKeys(in c: CSDL, webServices: Bool) -> [ForeignKey] {
        let targets = c.targets(webServices: webServices)
        var setOf: [String: String] = [:]
        for t in targets where setOf[t.type] == nil { setOf[t.type] = t.name }
        var out: [ForeignKey] = []
        for t in targets {
            guard let type = c.entityType(t.type) else { continue }
            for n in type.navigation {
                guard let l = link(type, n, catalog: c), let ref = setOf[CSDL.elementType(n.type)] else { continue }
                out.append(ForeignKey(name: n.name, table: TableRef(schema: nil, name: t.name, kind: .table), columns: l.columns,
                                      refTable: TableRef(schema: nil, name: ref, kind: .table), refColumns: l.refColumns))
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
