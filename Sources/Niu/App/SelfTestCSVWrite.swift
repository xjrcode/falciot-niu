import AppKit

/// A change to a CSV table reaches its file in the same operation (`CSVDriver`), with invented files in a temporary
/// folder of the run's throwaway profile:
/// - a table tab's edits, inserted and deleted rows, saved: the file has them;
/// - a file already in canonical form is written back byte for byte (each delimiter, no header row, CRLF, a byte order
///   mark, Latin-1, quoted values), and an edit undone gives the original bytes back;
/// - Latin-1 stays Latin-1, and a value it cannot hold fails with the character named, table and file unchanged;
/// - numbers keep their writing ("12.50", "007"): such columns are text;
/// - the query tab's statements (outside and inside a transaction, a rollback), truncate and structure edits;
/// - a file changed on disk: refused, nothing changed; Overwrite writes it; Reload reads it again; and the window's
///   save offers both;
/// - a read-only file: refused, the table tab's edits still pending; permissions kept on a write;
/// - a folder: only the edited table's file is written.
enum SelfTestCSVWrite {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let names = CSVParser.uniqueNames(["Code", "code_2", "CODE", "Code", "code_2", "", "column6"], width: 7)
        check(names == ["Code", "code_2", "CODE_3", "Code_4", "code_2_2", "column6", "column6_2"],
              "CSV: duplicate headers skip occupied suffixes, preserving case and generated names")
        let dir = root.appendingPathComponent("csv-write", isDirectory: true)
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func file(_ name: String, _ bytes: Data) -> URL {
            let u = dir.appendingPathComponent(name)
            try? bytes.write(to: u)
            return u
        }
        func bytes(_ u: URL) -> Data { (try? Data(contentsOf: u)) ?? Data() }
        func text(_ u: URL) -> String { String(decoding: bytes(u), as: UTF8.self) }
        func driver(_ u: URL, header: Bool = true) -> CSVDriver? {
            var c = ConnectionConfig()
            c.kind = .csv; c.filePath = u.path
            if !header { c.options["csv.header"] = "no" }
            let d = CSVDriver(config: c)
            return (try? d.connect()) != nil ? d : nil
        }
        func commit(_ d: CSVDriver, _ stmts: [String]) -> String? { PendingApply.run(d, kind: .csv, statements: stmts).error }
        func cells(_ d: CSVDriver, _ sql: String) -> [String] { ((try? d.query(sql))?.rows ?? []).map { $0.map { $0 ?? "∅" }.joined(separator: "|") } }

        // 1. Canonical files come back byte for byte, untouched and after an edit and its undoing.
        let canonical: [(String, Data, Bool)] = [
            ("comma.csv", Data("id,name,city\n1,Laia Vidal,Girona\n2,Oriol Mas,Reus\n".utf8), true),
            ("semicolon.csv", Data("id;name;price\n1;Laia Vidal;12.50\n2;\"Mas; Oriol\";3.00\n".utf8), true),
            ("tabs.tsv", Data("id\tname\tcity\n1\tLaia Vidal\tGirona\n2\tOriol Mas\tReus\n".utf8), true),
            ("pipes.csv", Data("id|name|city\n1|Laia Vidal|Girona\n2|Oriol Mas|Reus\n".utf8), true),
            ("noheader.csv", Data("1,Laia Vidal,Girona\n2,Oriol Mas,Reus\n".utf8), false),
            ("crlf.csv", Data("id,name,city\r\n1,Laia Vidal,Girona\r\n2,Oriol Mas,Reus\r\n".utf8), true),
            ("bom.csv", Data([0xEF, 0xBB, 0xBF]) + Data("id,name,city\n1,Laia Vidal,Girona\n2,Oriol Mas,Reus\n".utf8), true),
            ("latin1.csv", "id,name,city\n1,Laia Vidal,Lleó\n2,Oriol Mas,Reus\n".data(using: .isoLatin1)!, true),
            ("quoted.csv", Data("id,note,code\n1,\"a, b\",007\n2,\"she said \"\"hi\"\"\",+5\n3,\"two\nlines\",1e3\n4,  spaced  ,\n5,,0\n".utf8), true),
            ("nofinal.csv", Data("id,name\n1,Laia Vidal\n2,Oriol Mas".utf8), true),
            ("single.csv", Data("name\nLaia Vidal\n\"\"\nOriol Mas\n".utf8), true),
        ]
        for (name, original, header) in canonical {
            let u = file(name, original)
            guard let d = driver(u, header: header), let t = d.files.first(where: { $0.value.lastPathComponent == name })?.key else {
                check(false, "csv write: \(name) opens"); continue
            }
            check((try? d.render(t)) == original, "csv write: \(name) written back byte for byte (\((try? d.render(t)).map { String(decoding: $0, as: UTF8.self).debugDescription } ?? "nothing"))")
            let col = (try? d.columns(of: TableRef(schema: nil, name: t)))?.map(\.name) ?? []
            guard col.count >= 2 else { continue }
            let c = d.dialect.quoteIdent(col[1]), tq = d.dialect.quoteIdent(t)
            let before = cells(d, "SELECT \(c) FROM \(tq) WHERE rowid = 1").first ?? ""
            let e1 = commit(d, ["UPDATE \(tq) SET \(c) = 'Nora Pons' WHERE rowid = 1"])
            let changed = bytes(u)
            let e2 = commit(d, ["UPDATE \(tq) SET \(c) = \(before == "∅" ? "NULL" : d.dialect.literal(before)) WHERE rowid = 1"])
            check(e1 == nil && e2 == nil && changed != original && changed.range(of: Data("Nora Pons".utf8)) != nil && bytes(u) == original,
                  "csv write: \(name): an edit saved reaches the file, and undone gives the original bytes back (\(e1 ?? e2 ?? "ok"))")
        }

        // 2. The format kept on an edit: delimiter, CRLF, BOM, Latin-1, no header row.
        if let u = Optional(dir.appendingPathComponent("crlf.csv")), let d = driver(u) {
            _ = commit(d, ["UPDATE crlf SET city = 'Olot' WHERE rowid = 2"])
            check(bytes(u) == Data("id,name,city\r\n1,Laia Vidal,Girona\r\n2,Oriol Mas,Olot\r\n".utf8), "csv write: CRLF kept on an edit")
        }
        if let u = Optional(dir.appendingPathComponent("bom.csv")), let d = driver(u) {
            _ = commit(d, ["INSERT INTO bom VALUES (3, 'Nora Pons', 'Vic')"])
            check(bytes(u) == Data([0xEF, 0xBB, 0xBF]) + Data("id,name,city\n1,Laia Vidal,Girona\n2,Oriol Mas,Reus\n3,Nora Pons,Vic\n".utf8),
                  "csv write: the byte order mark kept, an inserted row at the end")
        }
        if let u = Optional(dir.appendingPathComponent("semicolon.csv")), let d = driver(u) {
            let types = (try? d.columns(of: TableRef(schema: nil, name: "semicolon")))?.map(\.type) ?? []
            _ = commit(d, ["UPDATE semicolon SET name = 'Pons; Nora' WHERE rowid = 1"])
            check(types == ["INTEGER", "TEXT", "REAL"] && bytes(u) == Data("id;name;price\n1;\"Pons; Nora\";12.50\n2;\"Mas; Oriol\";3.00\n".utf8),
                  "csv write: ; kept, a value holding it quoted, prices with two decimals a number column written as they were (types \(types))")
            _ = commit(d, ["UPDATE semicolon SET price = 7.5 WHERE id = 1", "UPDATE semicolon SET price = 2.125 WHERE id = 2"])
            check(text(u) == "id;name;price\n1;\"Pons; Nora\";7.50\n2;\"Mas; Oriol\";2.125\n",
                  "csv write: a price saved gets the column's two decimals, one with more is not rounded (\(text(u).debugDescription))")
        }
        if let d = driver(dir.appendingPathComponent("quoted.csv")) {
            let types = (try? d.columns(of: TableRef(schema: nil, name: "quoted")))?.map(\.type) ?? []
            check(types == ["INTEGER", "TEXT", "TEXT"], "csv write: 007, +5 and 1e3 make a text column, so they are written as they were (types \(types))")
        }
        let mixed = file("mixed.csv", Data("a,b,c,d\n3,4.5,4.0,12.5\n7,1,5,3.0\n".utf8))
        if let d = driver(mixed) {
            let types = (try? d.columns(of: TableRef(schema: nil, name: "mixed")))?.map(\.type) ?? []
            check(types == ["INTEGER", "NUMERIC", "TEXT", "REAL"] && (try? d.render("mixed")) == bytes(mixed),
                  "csv write: 3 and 4.5 NUMERIC, 4.0 beside 5 TEXT, 12.5 and 3.0 REAL, all written back as they were (types \(types))")
        }
        if let u = Optional(dir.appendingPathComponent("noheader.csv")), let d = driver(u, header: false) {
            _ = commit(d, ["DELETE FROM noheader WHERE rowid = 1"])
            check(bytes(u) == Data("2,Oriol Mas,Reus\n".utf8), "csv write: a file without a header row gets none, a deleted row is gone")
        }
        if let u = Optional(dir.appendingPathComponent("latin1.csv")), let d = driver(u) {
            let ok = commit(d, ["UPDATE latin1 SET city = 'Sant Feliu de Guíxols' WHERE rowid = 2"])
            check(ok == nil && bytes(u) == "id,name,city\n1,Laia Vidal,Lleó\n2,Oriol Mas,Sant Feliu de Guíxols\n".data(using: .isoLatin1)!,
                  "csv write: a Latin-1 file stays Latin-1 (\(ok ?? "ok"))")
            let before = bytes(u)
            let err = commit(d, ["UPDATE latin1 SET city = 'Preu 5 €' WHERE rowid = 1"])
            check(err?.contains("€") == true && err?.contains("Latin-1") == true && bytes(u) == before && cells(d, "SELECT city FROM latin1 WHERE rowid = 1") == ["Lleó"],
                  "csv write: a character Latin-1 lacks fails by name, file and table unchanged (\(err ?? "no error"))")
        }

        // 3. The query tab: a statement alone, a transaction, a rollback; truncate; structure edits.
        let q = file("query.csv", Data("id,name\n1,Laia Vidal\n2,Oriol Mas\n".utf8))
        if let d = driver(q) {
            _ = try? d.execute("UPDATE query SET name = 'Nora Pons' WHERE id = 1")
            check(text(q) == "id,name\n1,Nora Pons\n2,Oriol Mas\n", "csv write: a statement run alone (query tab) reaches the file")
            _ = try? d.execute("BEGIN; INSERT INTO query VALUES (3, 'Pau Riera'); COMMIT")
            check(text(q) == "id,name\n1,Nora Pons\n2,Oriol Mas\n3,Pau Riera\n", "csv write: a transaction typed in a query tab reaches the file at COMMIT")
            _ = try? d.execute("BEGIN; DELETE FROM query WHERE id = 3; ROLLBACK")
            check(text(q) == "id,name\n1,Nora Pons\n2,Oriol Mas\n3,Pau Riera\n" && cells(d, "SELECT count(*) FROM query") == ["3"],
                  "csv write: a transaction rolled back leaves the file as it was")
            _ = try? d.execute("ALTER TABLE query ADD COLUMN city TEXT")
            check(text(q) == "id,name,city\n1,Nora Pons,\n2,Oriol Mas,\n3,Pau Riera,\n", "csv write: a column added (Structure) is in the header row")
            _ = try? d.execute("ALTER TABLE query RENAME COLUMN name TO member")
            check(text(q).hasPrefix("id,member,city\n"), "csv write: a column renamed (Structure) is renamed in the header row")
            _ = try? d.execute("DELETE FROM query")
            check(text(q) == "id,member,city\n", "csv write: truncate leaves the header row alone")
            _ = try? d.execute("SELECT * FROM query")
            check(text(q) == "id,member,city\n", "csv write: a read writes nothing")
        }

        // 4. Changed on disk: refused; Overwrite; Reload.
        let c = file("changed.csv", Data("id,name\n1,Laia Vidal\n".utf8))
        if let d = driver(c) {
            let theirs = Data("id,name\n1,Laia Vidal\n2,Gerard Puig\n".utf8)
            try? theirs.write(to: c)
            try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: c.path)
            let err = commit(d, ["UPDATE changed SET name = 'Nora Pons' WHERE id = 1"])
            check(err == String(format: L("%@ was changed on disk after Niu read it, so it was not written and the change was undone. Connect again to read the file as it is now."), "changed.csv") && bytes(c) == theirs && cells(d, "SELECT name FROM changed") == ["Laia Vidal"] && d.takeConflict() == "changed",
                  "csv write: a file changed on disk is not overwritten, the table is unchanged and the conflict named (\(err ?? "no error"))")
            d.allowOverwrite("changed")
            let again = commit(d, ["UPDATE changed SET name = 'Nora Pons' WHERE id = 1"])
            check(again == nil && text(c) == "id,name\n1,Nora Pons\n", "csv write: Overwrite replaces it with the table (\(again ?? "ok"))")
            try? theirs.write(to: c)
            try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: c.path)
            try? d.reload(table: "changed")
            check(cells(d, "SELECT name FROM changed ORDER BY id") == ["Laia Vidal", "Gerard Puig"], "csv write: Reload reads the file again")
            check(commit(d, ["UPDATE changed SET name = 'Pau Riera' WHERE id = 2"]) == nil && text(c) == "id,name\n1,Laia Vidal\n2,Pau Riera\n",
                  "csv write: after Reload an edit is written without a conflict")
        }

        // 5. Gone; permissions kept; a folder writes only the edited table's file.
        let g = file("gone.csv", Data("id,name\n1,Laia Vidal\n".utf8))
        if let d = driver(g) {
            try? fm.removeItem(at: g)
            let err = commit(d, ["UPDATE gone SET name = 'Nora Pons'"])
            check(err == String(format: L("%@ is no longer there, so it was not written and the change was undone."), "gone.csv") && !fm.fileExists(atPath: g.path) && cells(d, "SELECT name FROM gone") == ["Laia Vidal"],
                  "csv write: a file gone is not made again, the table is unchanged (\(err ?? "no error"))")
        }
        let p = file("private.csv", Data("id,name\n1,Laia Vidal\n".utf8))
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p.path)
        if let d = driver(p) {
            _ = commit(d, ["UPDATE private SET name = 'Nora Pons'"])
            let mode = (try? fm.attributesOfItem(atPath: p.path))?[.posixPermissions] as? NSNumber
            let leftovers = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".tmp") }
            check(text(p) == "id,name\n1,Nora Pons\n" && mode?.intValue == 0o600 && leftovers.isEmpty,
                  "csv write: the file replaced keeps its permissions (\(String(mode?.intValue ?? 0, radix: 8))), no temporary file left")
        }
        let folder = dir.appendingPathComponent("folder", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let fa = folder.appendingPathComponent("a.csv"), fb = folder.appendingPathComponent("b.csv")
        try? Data("id,name\n1,Laia Vidal\n".utf8).write(to: fa)
        try? Data("id,total\n1,12.5\n".utf8).write(to: fb)
        let bStamp = CSVFileStamp.of(fb)
        if let d = driver(folder) {
            _ = commit(d, ["UPDATE a SET name = 'Nora Pons'"])
            check(text(fa) == "id,name\n1,Nora Pons\n" && text(fb) == "id,total\n1,12.5\n" && CSVFileStamp.of(fb) == bStamp,
                  "csv write: in a folder only the edited table's file is written")
            _ = try? d.execute("CREATE TRIGGER a_log AFTER UPDATE ON a BEGIN INSERT INTO b VALUES (2, 7.5); END")
            _ = commit(d, ["UPDATE a SET name = 'Pau Riera'"])
            check(text(fa) == "id,name\n1,Pau Riera\n" && text(fb) == "id,total\n1,12.5\n2,7.5\n",
                  "csv write: rows a trigger adds to another file's table reach that file too")
        }
        let target = file("target.csv", Data("id,name\n1,Laia Vidal\n".utf8))
        let link = dir.appendingPathComponent("link.csv")
        try? fm.createSymbolicLink(at: link, withDestinationURL: target)
        if let d = driver(link) {
            _ = commit(d, ["UPDATE link SET name = 'Nora Pons'"])
            let still = (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil
            check(still && text(target) == "id,name\n1,Nora Pons\n", "csv write: a symbolic link stays one, the file it points to is written")
        }

        SelfTestCSVColumns.run(dir, check)
        tableTab(dir, check)
        window(dir, check)
    }

    /// The table tab: edits, an inserted row and a deleted one saved; a read-only file keeps them pending.
    @MainActor
    private static func tableTab(_ dir: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let u = dir.appendingPathComponent("members.csv")
        try? Data("id,name,city\n1,Laia Vidal,Girona\n2,Oriol Mas,Reus\n3,Nora Pons,Vic\n".utf8).write(to: u)
        var c = ConnectionConfig()
        c.name = "selftest csv write"; c.kind = .csv; c.filePath = u.path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "csv write: the table tab's connection"); return }
        let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: "members"))
        guard spin(30, until: { !m.loading && m.grid.rows.count == 3 }) else { check(false, "csv write: the table tab read"); return }
        m.edit(row: 0, col: 2, value: "Olot")
        m.deleteRows(IndexSet(integer: 1))
        m.addRow()
        let r = m.grid.rows.count - 1
        m.edit(row: r, col: 0, value: "4")
        m.edit(row: r, col: 1, value: "Pau Riera")
        m.edit(row: r, col: 2, value: "Tremp")
        m.commit()
        _ = spin(10, until: { !m.hasChanges && !m.loading })
        check(String(decoding: (try? Data(contentsOf: u)) ?? Data(), as: UTF8.self) == "id,name,city\n1,Laia Vidal,Olot\n3,Nora Pons,Vic\n4,Pau Riera,Tremp\n",
              "csv write: a table tab's edit, deleted row and inserted row saved reach the file (\(m.error ?? "ok"))")

        try? fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: u.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: u.path) }
        let before = (try? Data(contentsOf: u)) ?? Data()
        _ = spin(10, until: { !m.loading && m.grid.rows.count == 3 })
        m.edit(row: 0, col: 1, value: "Gerard Puig")
        m.commit()
        _ = spin(10, until: { m.error != nil })
        let still: Bool? = SelfTestBackup.wait(10) {
            let name: String?? = try? await s.perform { try d.query("SELECT name FROM members WHERE id = 1").rows.first?.first ?? nil }
            return name == "Laia Vidal"
        }
        check(m.error == String(format: L("%@ is read-only, so it was not written and the change was undone."), "members.csv") && m.hasChanges && (try? Data(contentsOf: u)) == before && still == true,
              "csv write: a read-only file: the save fails saying so, the edit stays pending, file and table unchanged (\(m.error ?? "no error"))")
        m.discardAll()
    }

    /// The window's save: a file changed on disk asks Overwrite or Reload from File.
    @MainActor
    private static func window(_ dir: URL, _ check: (Bool, String) -> Void) {
        let u = dir.appendingPathComponent("visits.csv")
        try? Data("id,city\n1,Girona\n2,Reus\n".utf8).write(to: u)
        let store = ConnectionStore()
        let main = MainModel(store: store)
        defer {
            if let c = store.connections.first(where: { $0.filePath == u.path }) { main.disconnect(c.id); store.remove(c) }
            withExtendedLifetime(main) {}
        }
        main.openFile(u)
        guard let id = store.connections.first(where: { $0.filePath == u.path })?.id,
              spin(30, until: { main.workspaces[id]?.tabs.isEmpty == false }),
              let ws = main.workspaces[id], case .table(let m)? = ws.activeTab?.content,
              spin(30, until: { !m.loading && m.grid.rows.count == 2 }) else { check(false, "csv write: the window's table tab"); return }
        func theirs(_ city: String, _ secs: TimeInterval) {
            try? Data("id,city\n1,\(city)\n2,Reus\n".utf8).write(to: u)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(secs)], ofItemAtPath: u.path)
        }
        func content() -> String { String(decoding: (try? Data(contentsOf: u)) ?? Data(), as: UTF8.self) }

        theirs("Vic", 5)
        m.edit(row: 1, col: 1, value: "Olot")
        ws.applyPending()
        _ = spin(10, until: { main.confirmation != nil })
        let ask = main.confirmation
        check(ask?.title.contains("visits.csv") == true && ask?.button == L("Overwrite") && ask?.secondary?.title == L("Reload from File") && m.hasChanges,
              "csv write: saving over a file changed on disk asks Overwrite or Reload from File, the edit still pending (\(ask?.title ?? "no question"))")
        main.confirmation = nil
        ask?.secondary?.action()
        _ = spin(10, until: { !m.hasChanges && !m.loading && m.grid.rows.first?[1] == "Vic" })
        check(!m.hasChanges && m.grid.rows.first?[1] == "Vic" && content() == "id,city\n1,Vic\n2,Reus\n",
              "csv write: Reload from File shows the file's rows and drops the edit")

        theirs("Tremp", 10)
        _ = spin(10, until: { !m.loading })
        m.edit(row: 1, col: 1, value: "Olot")
        ws.applyPending()
        _ = spin(10, until: { main.confirmation != nil })
        let again = main.confirmation
        main.confirmation = nil
        again?.action()
        _ = spin(10, until: { content().contains("Olot") && !m.hasChanges })
        check(content() == "id,city\n1,Vic\n2,Olot\n" && !m.hasChanges,
              "csv write: Overwrite writes the table with the edit over the file (\(content().debugDescription))")

        guard var c = store.connections.first(where: { $0.id == id }) else { return }
        c.options[CSVReadOptions.columnsOption] = CSVReadOptions.json(["": ["id": .text]])
        main.save(c, connect: true)
        _ = spin(30, until: { main.workspaces[id] !== ws && main.workspaces[id]?.state == .ready })
        check(main.workspaces[id] !== ws && main.workspaces[id]?.state == .ready
              && (main.workspaces[id]?.session.sql as? CSVDriver)?.readOptions.columns == ["": ["id": .text]],
              "csv write: Connect after changing how an open file is read reads it again")
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
