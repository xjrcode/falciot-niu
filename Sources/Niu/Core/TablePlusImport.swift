import Foundation

/// Reads the connections TablePlus keeps on this Mac (two property lists in its own folder), without changing
/// them. Passwords are not in those files (that app keeps them in the Keychain) and are not imported: each
/// connection asks for its password the first time.
///
/// What is known about the files comes from looking at their keys on one Mac; a key that is missing or of another
/// type is skipped, never guessed.
enum TablePlusImport {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.tinyapp.TablePlus/Data", isDirectory: true)
    }
    static var available: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("Connections.plist").path) }

    struct Result {
        var connections: [ConnectionConfig] = []
        /// Driver names this app has no driver for, with how many connections use each.
        var unsupported: [String: Int] = [:]
        var overSSH = 0
    }

    static let kinds: [String: DBKind] = [
        "PostgreSQL": .postgres, "MySQL": .mysql, "MariaDB": .mariadb, "MicrosoftSQLServer": .sqlserver,
        "SQLite": .sqlite, "BigQuery": .bigquery, "Redis": .redis, "Mongo": .mongo, "MongoDB": .mongo,
    ]

    static func read(from folder: URL = TablePlusImport.folder) throws -> Result {
        func list(_ name: String) throws -> [[String: Any]] {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            return (try PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]]) ?? []
        }
        var groups: [String: String] = [:]
        for g in (try? list("ConnectionGroups.plist")) ?? [] {
            if let id = g["ID"] as? String, let name = g["Name"] as? String { groups[id] = name }
        }
        var r = Result()
        for d in try list("Connections.plist") {
            func s(_ k: String) -> String { (d[k] as? String) ?? "" }
            func flag(_ k: String) -> Bool { (d[k] as? Int ?? 0) != 0 || (d[k] as? Bool ?? false) }
            let driver = s("Driver")
            guard let kind = kinds[driver] else { r.unsupported[driver, default: 0] += 1; continue }
            var c = ConnectionConfig()
            c.id = UUID(uuidString: s("ID")) ?? UUID()
            c.name = s("ConnectionName")
            c.kind = kind
            c.group = groups[s("GroupID")] ?? ""
            c.tag = EnvTag(rawValue: s("Enviroment")) ?? .local
            if kind.isFileBased { c.filePath = s("DatabasePath"); c.host = "" } else {
                c.host = s("DatabaseHost").isEmpty ? "127.0.0.1" : s("DatabaseHost")
                c.port = Int(s("DatabasePort")) ?? kind.defaultPort
                c.user = s("DatabaseUser")
                c.database = s("DatabaseName")
            }
            c.useTLS = (d["tLSMode"] as? Int ?? 0) != 0
            if flag("isOverSSH") {
                r.overSSH += 1
                c.ssh = SSHConfig(enabled: true, host: s("ServerAddress"), port: Int(s("ServerPort")) ?? 22, user: s("ServerUser"),
                                  password: "", useKey: flag("isUsePrivateKey"), keyPath: s("ServerPrivateKeyName"))
            }
            r.connections.append(c)
        }
        return r
    }
}
