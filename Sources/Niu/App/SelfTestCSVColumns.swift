import Foundation

/// What each column of a CSV file is read as (`CSVColumnReader`), with invented files: numbers written with a decimal
/// comma, thousands separators or a plus sign, dates, the editor's settings, and every one of them written back as it was.
enum SelfTestCSVColumns {
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        func open(_ name: String, _ text: String, _ options: [String: String] = [:]) -> (driver: CSVDriver, url: URL)? {
            let u = dir.appendingPathComponent(name + ".csv")
            try? Data(text.utf8).write(to: u)
            var c = ConnectionConfig()
            c.kind = .csv; c.filePath = u.path; c.options = options
            let d = CSVDriver(config: c)
            return (try? d.connect()) != nil ? (d, u) : nil
        }
        func types(_ d: CSVDriver, _ t: String) -> [String] { (try? d.columns(of: TableRef(schema: nil, name: t)))?.map(\.type) ?? [] }
        func cells(_ d: CSVDriver, _ sql: String) -> [String] { ((try? d.query(sql))?.rows ?? []).map { $0.map { $0 ?? "∅" }.joined(separator: "|") } }
        func text(_ u: URL) -> String { String(decoding: (try? Data(contentsOf: u)) ?? Data(), as: UTF8.self) }
        func kinds(_ k: [String: CSVColumnKind], file: String = "") -> [String: String] { [CSVReadOptions.columnsOption: CSVReadOptions.json([file: k]) ?? ""] }
        /// Types and values as expected, and the file rendered back byte for byte.
        func reads(_ name: String, _ source: String, _ options: [String: String] = [:], types want: [String], rows: [String], _ what: String) {
            guard let (d, _) = open(name, source, options) else { check(false, "csv columns: \(what): opens"); return }
            let t = types(d, name), r = cells(d, "SELECT * FROM \"\(name)\""), back = (try? d.render(name)).map { String(decoding: $0, as: UTF8.self) }
            check(t == want && r == rows && back == source, "csv columns: \(what) (\(t) \(r) \(back == source ? "same file" : back.debugDescription))")
        }

        // 1. Detected.
        let bank = "Item;Day;Amount;Balance\nRent;14/12/2025;-1.346,20;615,40\nRefund;02/11/2025;+275,00;1.408,60\nWater;27/10/2025;-4,75;702,90\n"
        reads("bank", bank, types: ["TEXT", "TEXT", "REAL", "REAL"],
              rows: ["Rent|14/12/2025|-1346.2|615.4", "Refund|02/11/2025|275.0|1408.6", "Water|27/10/2025|-4.75|702.9"],
              "a bank's export: decimal comma, points for the thousands and plus signs are numbers")
        reads("english", "item,amount,units\nA,\"1,234.50\",\"1,200\"\nB,12.00,900\n", types: ["TEXT", "REAL", "INTEGER"],
              rows: ["A|1234.5|1200", "B|12.0|900"], "commas for the thousands; whole numbers follow the file's decimal point")
        reads("units", "units;price\n1.234;12,50\n900;3,00\n", types: ["INTEGER", "REAL"], rows: ["1234|12.5", "900|3.0"],
              "1.234 beside 12,50 is 1234, not 1.234")
        reads("spaces", "a;b\n1 234,5;1'234\n-12,3;900\n", types: ["REAL", "INTEGER"], rows: ["1234.5|1234", "-12.3|900"], "spaces and apostrophes for the thousands")
        reads("doubt", "a;b\n1,234;1.234.567\n2,500;1.000.000\n", types: ["TEXT", "TEXT"], rows: ["1,234|1.234.567", "2,500|1.000.000"],
              "1,234 with nothing in the file to say what it is stays text")
        reads("codes", "tel;tel2;code;zip;v\n+34600111222;600 111 222;0012;08001;0,5\n+34600333444;600 333 444;0450;43003;1,5\n",
              types: ["TEXT", "TEXT", "TEXT", "TEXT", "REAL"], rows: ["+34600111222|600 111 222|0012|08001|0.5", "+34600333444|600 333 444|0450|43003|1.5"],
              "telephones and codes stay text beside a number")
        reads("plain", "a;b\n1.234;x\n2.750;y\n", types: ["REAL", "TEXT"], rows: ["1.234|x", "2.75|y"], "a decimal point alone is one, as before")
        reads("both", "a;b;c\n12.50;3,75;1.234\n7.25;8,10;2.345\n", types: ["REAL", "REAL", "REAL"], rows: ["12.5|3.75|1.234", "7.25|8.1|2.345"],
              "a file with both: each column by its own values")

        reads("money", "a;b;c;d;e\n1.346,20 EUR;-€5;12,5 %;1 200 EUR;3,00 €\n702,90 EUR;€7;3,0 %;15 EUR;-4,50 €\n",
              types: ["REAL", "INTEGER", "REAL", "INTEGER", "REAL"], rows: ["1346.2|-5|12.5|1200|3.0", "702.9|7|3.0|15|-4.5"],
              "a currency or a percent sign beside every value is let through")
        reads("nomoney", "a;b;c;d\n12 EUR;3 kg;(5,00 €);A1\n10 USD;4 kg;7,00 €;A2\n", types: ["TEXT", "TEXT", "TEXT", "TEXT"],
              rows: ["12 EUR|3 kg|(5,00 €)|A1", "10 USD|4 kg|7,00 €|A2"], "two currencies, other words, brackets and codes stay text")

        // 2. Edits are written the column's way.
        if let (d, u) = open("edits", bank) {
            _ = try? d.execute("UPDATE edits SET Amount = 2500.5 WHERE Item = 'Refund'")
            _ = try? d.execute("UPDATE edits SET Balance = -1234567 WHERE Item = 'Water'")
            check(text(u) == "Item;Day;Amount;Balance\nRent;14/12/2025;-1.346,20;615,40\nRefund;02/11/2025;+2.500,50;1.408,60\nWater;27/10/2025;-4,75;-1.234.567,00\n",
                  "csv columns: numbers saved get the column's comma, points, decimals and sign (\(text(u).debugDescription))")
            _ = try? d.execute("ALTER TABLE edits RENAME COLUMN Amount TO Total")
            _ = try? d.execute("BEGIN; ALTER TABLE edits DROP COLUMN Day; INSERT INTO edits VALUES ('Books', -20, 10); COMMIT")
            check(text(u) == "Item;Total;Balance\nRent;-1.346,20;615,40\nRefund;+2.500,50;1.408,60\nWater;-4,75;-1.234.567,00\nBooks;-20,00;10,00\n",
                  "csv columns: a renamed column and those after a removed one keep how they are written (\(text(u).debugDescription))")
            check(cells(d, "SELECT round(sum(Total), 2) FROM edits") == ["1129.55"], "csv columns: the amounts add up (\(cells(d, "SELECT sum(Total) FROM edits")))")
            _ = try? d.execute("BEGIN; ALTER TABLE edits RENAME COLUMN Total TO Lost; ROLLBACK")
            _ = try? d.execute("DELETE FROM edits WHERE Item = 'Books'")
            check(text(u) == "Item;Total;Balance\nRent;-1.346,20;615,40\nRefund;+2.500,50;1.408,60\nWater;-4,75;-1.234.567,00\n",
                  "csv columns: a rename rolled back changes nothing (\(text(u).debugDescription))")
        }

        // 3. The separators set.
        reads("setcomma", "a;b\n1,234;1.234.567\n2,750;1.000.000\n", [CSVReadOptions.decimalOption: ","], types: ["REAL", "INTEGER"],
              rows: ["1.234|1234567", "2.75|1000000"], "with the decimal comma set, 1,234 is 1.234 and 1.234.567 whole")
        reads("setpoint", "a;b\n1,234;12,5\n2,500;3,5\n", [CSVReadOptions.decimalOption: "."], types: ["INTEGER", "TEXT"],
              rows: ["1234|12,5", "2500|3,5"], "with the decimal point set, 1,234 is 1234 and 12,5 text")
        reads("setgroup", "a\n1.234\n2.500\n", [CSVReadOptions.thousandsOption: "."], types: ["INTEGER"], rows: ["1234", "2500"],
              "points set for the thousands leave the comma for the decimals")
        reads("nogroup", "a;b\n1.234,5;1,5\n2,5;2,5\n", [CSVReadOptions.thousandsOption: "none"], types: ["TEXT", "REAL"], rows: ["1.234,5|1.5", "2,5|2.5"],
              "no thousands separator: 1.234,5 is text")
        reads("nopoint", "a;b\n12.50;7\n3.10;8\n", [CSVReadOptions.decimalOption: ","], types: ["TEXT", "INTEGER"], rows: ["12.50|7", "3.10|8"],
              "with the decimal comma set, 12.50 is text and whole numbers still numbers")
        let clash = CSVReadOptions([CSVReadOptions.decimalOption: ",", CSVReadOptions.thousandsOption: ","])
        check(clash.decimal == "," && clash.group == .none, "csv columns: one character for both is the decimals")

        // 4. The columns chosen.
        let mixed = "n;d;us;t;c\n007;4/1/26;12/31/2026 10:30;5;1,5\nn/a;29/2/2027;1/2/2026;6;1.234,50\n 3 ;31/12/2026;x;7;\n"
        reads("chosen", mixed, kinds(["n": .number, "d": .dayFirst, "us": .monthFirst, "t": .text, "c": .number]),
              types: ["INTEGER", "DATE", "DATE", "TEXT", "NUMERIC"],
              rows: ["7|2026-01-04|2026-12-31 10:30|5|1.5", "n/a|29/2/2027|2026-01-02|6|1234.5", "3|2026-12-31|x|7|∅"],
              "numbers and dates as chosen, what does not read so left as it is")
        if let (d, u) = open("chosenedit", mixed, kinds(["n": .number, "d": .dayFirst, "us": .monthFirst, "c": .number])) {
            _ = try? d.execute("UPDATE chosenedit SET d = '2026-02-05', c = 2500 WHERE t = 6")
            check(text(u) == "n;d;us;t;c\n007;4/1/26;12/31/2026 10:30;5;1,5\nn/a;5/2/26;1/2/2026;6;2.500\n 3 ;31/12/2026;x;7;\n",
                  "csv columns: an edit writes its cells the column's way, the others as they were (\(text(u).debugDescription))")
            _ = try? d.execute("DELETE FROM chosenedit WHERE t = 5")
            check(text(u) == "n;d;us;t;c\nn/a;5/2/26;1/2/2026;6;2.500\n 3 ;31/12/2026;x;7;\n",
                  "csv columns: a row deleted leaves the others as they were (\(text(u).debugDescription))")
        }
        let units = "a;b\n12,50 EUR;about 3 kg\n-1.010,00 USD;(4 kg)\n7,00 EUR;5\nfree;6\n"
        reads("units2", units, kinds(["a": .number, "b": .number]), types: ["REAL", "INTEGER"],
              rows: ["12.5|3", "-1010.0|(4 kg)", "7.0|5", "free|6"], "a column chosen as Number takes the number and lets the text around it through")
        if let (d, u) = open("unitsedit", units, kinds(["a": .number, "b": .number])) {
            _ = try? d.execute("UPDATE unitsedit SET a = a * 2 WHERE rowid < 3; INSERT INTO unitsedit VALUES (1500, 8)")
            check(text(u) == "a;b\n25,00 EUR;about 3 kg\n-2.020,00 USD;(4 kg)\n7,00 EUR;5\nfree;6\n1.500,00 EUR;8\n" ,
                  "csv columns: a number changed keeps its own cell's text, a new one gets the column's (\(text(u).debugDescription))")
        }
        if let (d, u) = open("dates", bank, kinds(["Day": .dayFirst])) {
            check(cells(d, "SELECT Day FROM dates ORDER BY Day") == ["2025-10-27", "2025-11-02", "2025-12-14"], "csv columns: dates chosen sort by date")
            _ = try? d.execute("INSERT INTO dates VALUES ('Books', '2027-01-03', -20, 10)")
            check(text(u) == bank + "Books;03/01/2027;-20,00;10,00\n", "csv columns: a date added is written as the others (\(text(u).debugDescription))")
        }

        // 5. A folder's settings are by file; the editor's preview.
        let folder = dir.appendingPathComponent("columns-folder", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data("v;w\n1,5;a\n".utf8).write(to: folder.appendingPathComponent("a.csv"))
        try? Data("v;w\n1,5;b\n".utf8).write(to: folder.appendingPathComponent("b.csv"))
        var c = ConnectionConfig()
        c.kind = .csv; c.filePath = folder.path; c.options = kinds(["v": .text], file: "b.csv")
        let d = CSVDriver(config: c)
        try? d.connect()
        check(types(d, "a") == ["REAL", "TEXT"] && types(d, "b") == ["TEXT", "TEXT"], "csv columns: in a folder a column is set for its own file")
        let p = CSVFilePreview.read(c, file: "b.csv"), first = CSVFilePreview.read(c, file: "")
        check(p?.files == ["a.csv", "b.csv"] && p?.file == "b.csv" && p?.columns.map(\.name) == ["v", "w"] && p?.columns.map(\.detectsNumber) == [true, false]
              && p?.columns.first?.value == "1,5" && first?.file == "a.csv" && first?.columns.first?.value == "1.5",
              "csv columns: the editor shows each file's columns, what is detected and how the first value is held")
        c.filePath = dir.appendingPathComponent("none.csv").path
        check(CSVFilePreview.read(c, file: "") == nil, "csv columns: no file, no preview")
        check(CSVReadOptions.json(["": ["a": .detect]]) == nil && CSVReadOptions.kinds("{\"\":{\"a\":\"number\",\"b\":\"later\"}}") == ["": ["a": .number]],
              "csv columns: Detect is not saved, an unknown kind is left out")

        // 6. Time on a long file.
        let rows = (0..<100_000).map { i in ["\(i)", "Member \(i)", "\(1 + i % 900).\(100 + i % 900),\(10 + i % 90)"] }
        let start = Date()
        let read = CSVColumnReader.read(rows, names: ["id", "name", "amount"], options: CSVReadOptions(), kinds: [:])
        let took = Date().timeIntervalSince(start)
        check(read.map(\.type) == ["INTEGER", "TEXT", "REAL"] && took < 3,
              String(format: "csv columns: 100,000 rows of three columns told apart in %.2f s", took) + " (\(read.map(\.type)))")
    }
}
