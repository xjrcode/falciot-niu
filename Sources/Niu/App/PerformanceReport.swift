import AppKit

/// Help ▸ Copy Performance Report: plain text of numbers for a bug report about a slow grid. The app's version, then
/// for the front tab its engine kind, column and row counts and per column (col1…colN, never its name) a type class,
/// how the grid draws it and the displayed length of its values; then the main thread's long stretches of the last two
/// minutes (`MainStallWatch.recent`: durations and static labels). Never a table, column, connection, host, type or
/// value text: types are reduced to a fixed list of classes, everything else is counted.
enum PerformanceReport {
    /// What the report needs from the front tab (none of it text from the database but the type names, which are only
    /// classified).
    struct Tab {
        var engine: DBKind
        var columns: [ColumnInfo]
        var rows: [[Cell]]
        var outLinks: Set<Int> = []
        var inLinks: Set<Int> = []
        var choiceColumns: Set<Int> = []
        var boolColumns: Set<Int> = []
        var kindLabel: String
    }

    /// A type name reduced to a fixed class; anything not recognised is "other" (a user-defined enum or domain name
    /// is never repeated).
    static func typeClass(_ typeName: String) -> String {
        let t = typeName.lowercased().trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return "unknown" }
        if t.hasSuffix("[]") || t.hasPrefix("_") || t.hasPrefix("array") { return "array" }
        let base = t.split(whereSeparator: { "( ".contains($0) }).first.map(String.init) ?? t
        switch base {
        case "json", "jsonb": return "json"
        case "bool", "boolean", "bit": return "boolean"
        case "smallint", "integer", "int", "int2", "int4", "int8", "bigint", "tinyint", "mediumint", "serial", "bigserial",
             "smallserial", "int64", "integer64":
            return "integer"
        case "numeric", "decimal", "real", "double", "float", "float4", "float8", "money", "smallmoney", "number", "bignumeric":
            return "decimal"
        case "date", "time", "timetz", "timestamp", "timestamptz", "datetime", "datetime2", "smalldatetime", "datetimeoffset",
             "interval", "year":
            return "date/time"
        case "char", "character", "varchar", "nchar", "nvarchar", "text", "tinytext", "mediumtext", "longtext", "string",
             "citext", "name", "clob":
            return "text"
        case "uuid", "uniqueidentifier": return "uuid"
        case "bytea", "blob", "binary", "varbinary", "longblob", "mediumblob", "tinyblob", "image", "bytes": return "binary"
        case "enum", "set": return "enum"
        case "xml": return "xml"
        case "inet", "cidr", "macaddr", "macaddr8": return "network"
        case "point", "line", "lseg", "box", "path", "polygon", "circle", "geometry", "geography": return "geometric"
        case "tsvector", "tsquery": return "text search"
        default: return "other"
        }
    }

    static func build() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        // The build number (CFBundleVersion holds the version itself: Updates.swift).
        let number = info["NiuBuildNumber"] as? String ?? "?"
        return "\(version) (\(number))"
    }

    /// The report. `now`: the time the stretches are measured against (CFAbsoluteTime).
    /// `scroll`: the front grid's scrolling (`ScrollPerf.report`); `name`: how a sampled address is named
    /// (`StallSampler.name`: an image's file name and a symbol).
    @MainActor static func text(build: String, tab: Tab?, stalls: [MainStallWatch.Recent], now: CFAbsoluteTime,
                     os: String = ProcessInfo.processInfo.operatingSystemVersionString, scroll: [String] = [],
                     name: (UInt) -> String = StallSampler.name) -> String {
        var out = ["Niu performance report", "app \(build)", "macOS \(os)"]
        if let tab {
            let rows = tab.rows.count
            out.append("front tab: \(tab.kindLabel), engine \(tab.engine.rawValue), \(tab.columns.count) columns, \(rows) rows loaded")
            out.append("columns drawn with a foreign-key arrow \(tab.outLinks.count), a referenced-by mark \(tab.inLinks.count), a value-list chevron \(tab.choiceColumns.count)")
            out.append("column: type class, marks, NULL share, displayed length max / average (characters, as the grid shows them)")
            for (i, c) in tab.columns.enumerated() {
                var maxLen = 0, total = 0, values = 0, nulls = 0
                for r in tab.rows where i < r.count {
                    guard let v = r[i] else { nulls += 1; continue }
                    let n = DataGrid.Coordinator.oneLine(v).count
                    maxLen = max(maxLen, n); total += n; values += 1
                }
                var marks: [String] = []
                if tab.outLinks.contains(i) { marks.append("fk") }
                if tab.inLinks.contains(i) { marks.append("referenced") }
                if tab.choiceColumns.contains(i) { marks.append("choices") }
                if tab.boolColumns.contains(i) { marks.append("bool") }
                let nullShare = rows == 0 ? 0 : Double(nulls) / Double(rows) * 100
                out.append(String(format: "col%d: %@, %@, NULL %.0f%%, length %d / %.1f", i + 1, typeClass(c.typeName),
                                  marks.isEmpty ? "-" : marks.joined(separator: "+"), nullShare, maxLen,
                                  values == 0 ? 0 : Double(total) / Double(values)))
            }
        } else {
            out.append("front tab: none with a grid")
        }
        let recent = stalls.filter { now - $0.at <= MainStallWatch.recentWindow }
        out.append(String(format: "main thread, last %.0f s: %d stretch(es) over %.0f ms without handling input",
                          MainStallWatch.recentWindow, recent.count, MainStallWatch.recentThreshold * 1000))
        var names: [UInt: String] = [:]
        func named(_ a: UInt) -> String { if let n = names[a] { return n }; let n = name(a); names[a] = n; return n }
        for s in recent {
            var line = String(format: "  %.1f s ago: %.0f ms (%.0f ms on the CPU), %@, %d stack sample(s)", now - s.at, s.ms, s.cpu, s.label, s.stacks.count)
            // Each stretch's own: the pooled stacks below mix stretches (a launch's beside a scroll's).
            if let m = StallSampler.mostlyIn(s.stacks.map { $0.map(named) }) { line += ", mostly in \(m.function) (\(m.samples) of \(s.stacks.count))" }
            out.append(line)
        }
        if !recent.isEmpty {
            let ms = recent.map(\.ms).sorted()
            out.append(String(format: "  longest %.0f ms, median %.0f ms, total %.0f ms", ms.last ?? 0, ms[ms.count / 2], ms.reduce(0, +)))
            out += StallSampler.lines(recent.map { $0.stacks.map { $0.map(named) } })
        }
        out += scroll
        return out.joined(separator: "\n") + "\n"
    }

    /// The front tab of `ws` as the report reads it, when it shows a grid of rows.
    @MainActor static func tab(_ ws: WorkspaceModel?) -> Tab? {
        guard let ws, let content = ws.activeTab?.content else { return nil }
        let engine = ws.session.config.kind
        switch content {
        case .table(let m):
            return Tab(engine: engine, columns: m.grid.columns, rows: m.grid.rows, outLinks: m.grid.outLinks, inLinks: m.grid.inLinks,
                       choiceColumns: m.grid.choiceColumns, boolColumns: m.grid.boolColumns, kindLabel: "table")
        case .query(let m):
            guard m.results.indices.contains(m.selectedResult) else { return nil }
            let r = m.results[m.selectedResult]
            return Tab(engine: engine, columns: r.columns, rows: r.rows, kindLabel: "query result")
        default:
            return nil
        }
    }

    /// Puts the report on the pasteboard.
    @MainActor static func copy(_ ws: WorkspaceModel?) {
        let s = text(build: build(), tab: tab(ws), stalls: MainStallWatch.shared.recentStalls(), now: CFAbsoluteTimeGetCurrent(),
                     scroll: ScrollPerf.shared.report() + ScrollPerf.rowPanel.report())
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
