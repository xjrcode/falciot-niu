import Foundation

/// Reads MongoDB connections exported from Studio 3T's Connection Manager (Export › To File, a `.uri` file) that the
/// person picked: connection strings, `mongodb://` or `mongodb+srv://`, one per line. A line may carry a name before
/// its string ("Orders replica: mongodb://…", or separated by a tab, "=", "|" or " - "); otherwise the name is the
/// string's `3t.connection.name` or `appName` option, else its first host. Blank lines and lines starting with "#"
/// or "//" are skipped; any other line without a connection string is reported by its number, never by its text.
///
/// What Studio 3T documents publicly is the URI export (a `.uri` file); how several connections share one file and
/// how a name is written are not documented, hence the tolerance above. A JSON file is refused with a clear message:
/// no JSON export of Studio 3T's is publicly described.
///
/// Strings are read with the app's own parser (`MongoURI.parse`). Kept: the string without its user and password
/// and without Studio 3T's own `3t.*` options and any option that carries a password or a token. The user goes to
/// the connection's user field and a password written in the string to its password field, which the store keeps
/// encrypted like one typed in the editor: whoever exported the file with passwords chose to. A string without a
/// password asks for it the first time.
enum Studio3TImport {
    static func read(_ data: Data) throws -> ConnectionImport.Result {
        guard let text = ConnectionImport.text(data), !text.contains("\u{0}") else {
            throw DBError(L("This is not a Studio 3T connection file: it is not text."))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("<") {
            throw DBError(L("This is not a Studio 3T connection file: export the connections from Studio 3T's Connection Manager as a URI file (Export › To File) and pick that file."))
        }
        var r = ConnectionImport.Result()
        var found = false
        var seen = Set<UUID>()
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            guard let start = line.range(of: "mongodb+srv://", options: .caseInsensitive) ?? line.range(of: "mongodb://", options: .caseInsensitive) else {
                r.unreadable.append(String(format: L("line %d"), i + 1))
                continue
            }
            found = true
            var uriText = String(line[start.lowerBound...])
            if let space = uriText.firstIndex(where: { $0 == " " || $0 == "\t" }) { uriText = String(uriText[..<space]) }
            uriText = uriText.trimmingCharacters(in: CharacterSet(charactersIn: "\"'<>,;"))
            // The scheme as the parser wants it (lower case).
            if let s = uriText.range(of: "://") {
                uriText = uriText[..<s.lowerBound].lowercased() + uriText[s.lowerBound...]
            }
            guard let uri = try? MongoURI.parse(uriText) else {
                r.unreadable.append(String(format: L("line %d"), i + 1))
                continue
            }
            let kept = sanitized(uriText)
            let label = name(before: String(line[..<start.lowerBound]))
            var c = ConnectionConfig()
            c.kind = .mongo
            // An option's "+" is a space (as Java's URL encoder writes one); the parser leaves it as it is.
            let named = nonEmpty(uri.options["3t.connection.name"]?.replacingOccurrences(of: "+", with: " "))
            c.name = label ?? named ?? nonEmpty(uri.options["appname"]) ?? uri.hosts[0].host
            c.options["mongo.uri"] = kept
            c.user = uri.user ?? ""
            if let p = uri.password, !p.isEmpty { c.password = p }
            c.host = uri.hosts[0].host
            c.port = uri.hosts[0].port
            c.database = uri.database ?? ""
            c.useTLS = uri.flag("tls") ?? uri.flag("ssl") ?? uri.isSRV
            c.id = ConnectionImport.stableID(.studio3T, c.name + "\u{0}" + c.user + "\u{0}" + kept)
            // The same connection twice in one file is one connection.
            guard seen.insert(c.id).inserted else { continue }
            if !c.password.isEmpty { r.passwordsImported += 1 }
            if uri.options.keys.contains(where: { $0.contains("password") }) { r.passwordsLeftOut += 1 }
            r.connections.append(c)
        }
        guard found else {
            throw DBError(L("This is not a Studio 3T connection file: it has no MongoDB connection strings (mongodb:// or mongodb+srv://)."))
        }
        return r
    }

    /// The text before a line's connection string as a name, without the separator that ends it; nil when empty.
    static func name(before prefix: String) -> String? {
        let t = prefix.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":=|\"'-–—,;")))
        return t.isEmpty ? nil : t
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }

    /// `uri` without what is not kept in the string: the user and password (everything up to the last "@" before the path
    /// and options, as `MongoURI.parse` reads it), Studio 3T's own options (`3t.*`), any option whose name holds
    /// "password", and `authMechanismProperties` when it carries a token. The other options keep their spelling.
    static func sanitized(_ uri: String) -> String {
        guard let scheme = uri.range(of: "://") else { return uri }
        var rest = String(uri[scheme.upperBound...])
        var query: String?
        if let q = rest.firstIndex(of: "?") { query = String(rest[rest.index(after: q)...]); rest = String(rest[..<q]) }
        if let at = rest.lastIndex(of: "@") { rest = String(rest[rest.index(after: at)...]) }
        var out = String(uri[..<scheme.upperBound]) + rest
        let pairs = (query ?? "").split(separator: "&").filter { pair in
            let key = (pair.split(separator: "=", maxSplits: 1).first.map(String.init) ?? "").lowercased()
            let value = (pair.split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init) ?? "")
            let decoded = (value.removingPercentEncoding ?? value).uppercased()
            if key.hasPrefix("3t.") || key.contains("password") { return false }
            if key == "authmechanismproperties" && decoded.contains("TOKEN") { return false }
            return !key.isEmpty
        }
        if !pairs.isEmpty { out += "?" + pairs.joined(separator: "&") }
        return out
    }
}
