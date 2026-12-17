import Foundation

/// What the sidebar's + button offers to create on a SQL connection: each opens a query tab with a statement to fill
/// in and run. Nothing is run by choosing one.
enum NewObject: String, CaseIterable, Identifiable {
    case table = "New Table", view = "New View", index = "New Index", function = "New Function",
         procedure = "New Procedure", trigger = "New Trigger", sequence = "New Sequence",
         schema = "New Schema", database = "New Database", role = "New Role", user = "New User"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .table: return "tablecells"
        case .view: return "eye"
        case .index: return "list.bullet.indent"
        case .function, .procedure: return "function"
        case .trigger: return "bolt"
        case .sequence: return "number"
        case .schema: return "square.stack.3d.up"
        case .database: return "cylinder"
        case .role, .user: return "person"
        }
    }

    /// Server-level things (after a divider in the menu).
    var isServerLevel: Bool { self == .schema || self == .database || self == .role || self == .user }

    /// What the dialect has, in the menu's order. `mariadb`: sequences exist there and not in MySQL.
    static func available(_ d: SQLDialect, mariadb: Bool = false) -> [NewObject] {
        switch d {
        case .postgres: return [.table, .view, .index, .function, .procedure, .trigger, .sequence, .schema, .database, .role]
        case .mysql: return [.table, .view, .index, .function, .procedure, .trigger] + (mariadb ? [.sequence] : []) + [.database, .user]
        case .sqlserver: return [.table, .view, .index, .function, .procedure, .trigger, .sequence, .schema, .database, .user]
        case .sqlite: return [.table, .view, .index, .trigger]
        case .bigquery: return [.table, .view, .function, .procedure, .schema]
        }
    }

    /// The statement to fill in, in `d`. `schema`: the one on screen, written before the names where the dialect
    /// has schemas (nil or empty: unqualified).
    func template(_ d: SQLDialect, schema: String? = nil) -> String {
        func q(_ name: String) -> String {
            guard let s = schema, !s.isEmpty, d != .mysql, d != .sqlite else { return d.quoteIdent(name) }
            return d.quoteIdent(s) + "." + d.quoteIdent(name)
        }
        let i = d.quoteIdent
        switch (self, d) {
        case (.table, .postgres):
            return "CREATE TABLE \(q("new_table")) (\n    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,\n    name text NOT NULL,\n    created_at timestamptz NOT NULL DEFAULT now()\n);"
        case (.table, .mysql):
            return "CREATE TABLE \(q("new_table")) (\n    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,\n    name VARCHAR(255) NOT NULL,\n    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP\n);"
        case (.table, .sqlserver):
            return "CREATE TABLE \(q("new_table")) (\n    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,\n    name NVARCHAR(255) NOT NULL,\n    created_at DATETIME2 NOT NULL DEFAULT SYSUTCDATETIME()\n);"
        case (.table, .sqlite):
            return "CREATE TABLE \(q("new_table")) (\n    id INTEGER PRIMARY KEY,\n    name TEXT NOT NULL,\n    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);"
        case (.table, .bigquery):
            return "CREATE TABLE \(q("new_table")) (\n    id INT64 NOT NULL,\n    name STRING NOT NULL,\n    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP()\n);"

        case (.view, .sqlserver):
            return "CREATE VIEW \(q("new_view")) AS\nSELECT 1 AS \(i("value"));"
        case (.view, .postgres), (.view, .bigquery):
            return "CREATE OR REPLACE VIEW \(q("new_view")) AS\nSELECT 1 AS \(i("value"));"
        case (.view, _):
            return "CREATE VIEW \(q("new_view")) AS\nSELECT 1 AS \(i("value"));"

        case (.index, .sqlite):
            // SQLite: the schema goes before the index's name, not the table's.
            return "CREATE INDEX \(q("new_index")) ON \(i("table_name")) (\(i("column_name")));"
        case (.index, _):
            return "CREATE INDEX \(i("new_index")) ON \(q("table_name")) (\(i("column_name")));"

        case (.function, .postgres):
            return "CREATE OR REPLACE FUNCTION \(q("new_function"))(a integer, b integer)\nRETURNS integer\nLANGUAGE sql\nIMMUTABLE\nAS $$\n    SELECT a + b;\n$$;"
        case (.function, .mysql):
            return "CREATE FUNCTION \(q("new_function"))(a INT, b INT)\nRETURNS INT\nDETERMINISTIC\nRETURN a + b;"
        case (.function, .sqlserver):
            return "CREATE FUNCTION \(q("new_function"))(@a INT, @b INT)\nRETURNS INT\nAS\nBEGIN\n    RETURN @a + @b;\nEND;"
        case (.function, .bigquery):
            return "CREATE OR REPLACE FUNCTION \(q("new_function"))(a INT64, b INT64)\nRETURNS INT64\nAS (a + b);"

        case (.procedure, .postgres):
            return "CREATE OR REPLACE PROCEDURE \(q("new_procedure"))(p_id bigint)\nLANGUAGE plpgsql\nAS $$\nBEGIN\n    -- statements\nEND;\n$$;"
        case (.procedure, .mysql):
            // One statement as its body: nothing here needs a DELIMITER (a client-side command).
            return "CREATE PROCEDURE \(q("new_procedure"))(IN p_id BIGINT)\nSELECT p_id;"
        case (.procedure, .sqlserver):
            return "CREATE PROCEDURE \(q("new_procedure"))\n    @id BIGINT\nAS\nBEGIN\n    SET NOCOUNT ON;\n    SELECT @id;\nEND;"
        case (.procedure, .bigquery):
            return "CREATE OR REPLACE PROCEDURE \(q("new_procedure"))(p_id INT64)\nBEGIN\n    SELECT p_id;\nEND;"

        case (.trigger, .postgres):
            return "CREATE TRIGGER \(i("new_trigger"))\nBEFORE UPDATE ON \(q("table_name"))\nFOR EACH ROW\nEXECUTE FUNCTION \(q("function_name"))();"
        case (.trigger, .mysql):
            return "CREATE TRIGGER \(q("new_trigger"))\nBEFORE UPDATE ON \(q("table_name"))\nFOR EACH ROW\nSET NEW.\(i("updated_at")) = CURRENT_TIMESTAMP;"
        case (.trigger, .sqlserver):
            return "CREATE TRIGGER \(q("new_trigger"))\nON \(q("table_name"))\nAFTER UPDATE\nAS\nBEGIN\n    SET NOCOUNT ON;\n    -- statements\nEND;"
        case (.trigger, .sqlite):
            return "CREATE TRIGGER \(q("new_trigger"))\nAFTER UPDATE ON \(i("table_name"))\nFOR EACH ROW\nBEGIN\n    UPDATE \(i("table_name")) SET \(i("updated_at")) = CURRENT_TIMESTAMP WHERE rowid = NEW.rowid;\nEND;"

        case (.sequence, .sqlserver):
            return "CREATE SEQUENCE \(q("new_sequence")) AS BIGINT START WITH 1 INCREMENT BY 1;"
        case (.sequence, _):
            return "CREATE SEQUENCE \(q("new_sequence")) START WITH 1 INCREMENT BY 1;"

        case (.schema, _):
            return "CREATE SCHEMA \(i("new_schema"));"
        case (.database, .mysql):
            return "CREATE DATABASE \(i("new_database")) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
        case (.database, _):
            return "CREATE DATABASE \(i("new_database"));"

        case (.role, _):
            return "CREATE ROLE \(i("new_role")) LOGIN PASSWORD 'change-me';\n-- GRANT CONNECT ON DATABASE database_name TO \(i("new_role"));"
        case (.user, .mysql):
            return "CREATE USER 'new_user'@'%' IDENTIFIED BY 'change-me';\n-- GRANT SELECT ON database_name.* TO 'new_user'@'%';"
        case (.user, _):
            return "CREATE LOGIN \(i("new_user")) WITH PASSWORD = 'Change-me-1';\nCREATE USER \(i("new_user")) FOR LOGIN \(i("new_user"));"

        default:
            return ""
        }
    }
}
