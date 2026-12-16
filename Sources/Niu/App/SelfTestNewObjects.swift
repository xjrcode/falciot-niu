import Foundation

/// The statements of the sidebar's + button (`NewObject`).
enum SelfTestNewObjects {
    static func run(_ check: (Bool, String) -> Void) {
        let dialects: [SQLDialect] = [.postgres, .mysql, .sqlserver, .sqlite, .bigquery]
        // Everything offered has a statement, and it is a CREATE.
        var empty: [String] = []
        for d in dialects {
            for o in NewObject.available(d, mariadb: true) where !o.template(d, schema: "s").hasPrefix("CREATE ") {
                empty.append("\(d) \(o.rawValue)")
            }
        }
        check(empty.isEmpty, "new objects: every one offered has a CREATE statement (\(empty))")
        check(NewObject.available(.sqlite) == [.table, .view, .index, .trigger], "new objects: SQLite offers what it has")
        check(!NewObject.available(.mysql).contains(.sequence) && NewObject.available(.mysql, mariadb: true).contains(.sequence)
              && !NewObject.available(.mysql).contains(.schema), "new objects: sequences in MariaDB only, no schemas in MySQL")
        check(NewObject.available(.postgres).contains(.role) && NewObject.available(.mysql).contains(.user), "new objects: roles in PostgreSQL, users in MySQL")
        // The schema on screen goes before the names, quoted as the dialect quotes.
        check(NewObject.table.template(.postgres, schema: "app").hasPrefix("CREATE TABLE \"app\".\"new_table\" ("), "new objects: PostgreSQL table in its schema")
        check(NewObject.table.template(.sqlserver, schema: "dbo").hasPrefix("CREATE TABLE [dbo].[new_table] ("), "new objects: SQL Server table in its schema")
        check(NewObject.table.template(.mysql, schema: "app").hasPrefix("CREATE TABLE `new_table` ("), "new objects: MySQL table without a schema")
        check(NewObject.table.template(.postgres).hasPrefix("CREATE TABLE \"new_table\" ("), "new objects: no schema, no qualifier")
        check(NewObject.index.template(.postgres, schema: "app") == "CREATE INDEX \"new_index\" ON \"app\".\"table_name\" (\"column_name\");", "new objects: the index's table is qualified, not its name")
        check(!NewObject.procedure.template(.mysql).contains("DELIMITER"), "new objects: nothing needs a client-side DELIMITER")
        check(NewObject.allCases.filter(\.isServerLevel) == [.schema, .database, .role, .user], "new objects: server-level ones")
    }
}
