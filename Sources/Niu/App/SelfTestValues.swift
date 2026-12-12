import Foundation
import AppKit

/// Enum and boolean cells (value lists, keys, literals), the Row panel's tall fields (JSON colours, heights), the
/// completion of a compared column's values and the enum error hint. Offline.
enum SelfTestValues {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        // Booleans per engine.
        let bools: [(String, DBKind, Bool)] = [("boolean", .postgres, true), ("bool", .postgres, true), ("smallint", .postgres, false),
                                               ("tinyint(1)", .mysql, true), ("tinyint(1) unsigned", .mariadb, true), ("tinyint(4)", .mysql, false),
                                               ("bit", .sqlserver, true), ("bit(8)", .mysql, false), ("BOOLEAN", .sqlite, true), ("INTEGER", .sqlite, false)]
        let wrong = bools.filter { BoolColumn.isBoolean(type: $0.0, kind: $0.1) != $0.2 }
        check(wrong.isEmpty, "values: boolean columns per engine (PostgreSQL boolean, MySQL/MariaDB tinyint(1), SQL Server bit, SQLite BOOL…) (\(wrong.map(\.0)))")
        check(["t", "TRUE", "1", "yes"].allSatisfy { BoolColumn.truth($0) == true } && ["f", "false", "0", "off"].allSatisfy { BoolColumn.truth($0) == false }
              && BoolColumn.truth("7") == nil && BoolColumn.truth(nil) == nil, "values: stored booleans read as truths (t/1/true…), anything else is left as it is")
        check(BoolColumn.literal(true, kind: .postgres) == "t" && BoolColumn.literal(false, kind: .mysql) == "0" && BoolColumn.literal(true, kind: .sqlserver) == "1"
              && BoolColumn.display("t") == "TRUE" && BoolColumn.display("0") == "FALSE", "values: an edit writes the engine's literal; cells show TRUE / FALSE")
        // Lists.
        let b = ValueChoices.forBoolean(kind: .postgres, nullable: true, hasDefault: true)
        check(b.map(\.title) == ["TRUE", "FALSE", "NULL", "DEFAULT"] && b[0].value == "t" && b[2].value == nil,
              "values: a nullable boolean with a default lists TRUE, FALSE, NULL, DEFAULT")
        check(ValueChoices.forBoolean(kind: .mysql, nullable: false, hasDefault: false).map(\.title) == ["TRUE", "FALSE"],
              "values: NULL and DEFAULT only when valid")
        let e = ValueChoices.forEnum(["pending", "paid", "shipped", "cancelled"], nullable: true, hasDefault: false, manage: true)
        check(e.map(\.kind) == [.value, .value, .value, .value, .null, .manage] && e.last?.title == L("Manage values…"),
              "values: an enum lists its labels in order, NULL, then Manage values…")
        check(ValueChoices.filter(e, "p").map(\.title) == ["pending", "paid", "shipped", L("Manage values…")]
              && ValueChoices.filter(e, "PED").map(\.title) == ["shipped", L("Manage values…")]
              && ValueChoices.filter(e, "nu").map(\.title) == ["NULL", L("Manage values…")],
              "values: typing filters the list (prefix matches first, case ignored), Manage values… stays")
        // Keys on a boolean cell.
        let nb = ValueChoices.forBoolean(kind: .postgres, nullable: false, hasDefault: false)
        check(GridTableView.booleanPick(" ", list: b, current: "t")?.title == "FALSE" && GridTableView.booleanPick(" ", list: b, current: nil)?.title == "TRUE"
              && GridTableView.booleanPick("f", list: b, current: "t")?.title == "FALSE" && GridTableView.booleanPick("n", list: b, current: "t")?.kind == .null
              && GridTableView.booleanPick("n", list: nb, current: "t") == nil && GridTableView.booleanPick("x", list: b, current: "t") == nil,
              "values: space toggles a boolean cell, t / f / n choose (n only when NULL is valid)")
        // The grid's marks.
        var g = GridData(columns: [ColumnInfo(name: "id", typeName: "int"), ColumnInfo(name: "status", typeName: "order_status"),
                                   ColumnInfo(name: "paid", typeName: "boolean")], rows: [])
        TableTabModel.markChoices(&g, columns: [], enumLabels: ["status": ["a", "b"]], kind: .postgres)
        check(g.boolColumns == [2] && g.choiceColumns == [1, 2], "values: the grid marks the enum and boolean columns (chevron, TRUE / FALSE)")
        // JSON colours (value palette) and tall fields.
        let js = #"{"id": 7, "ok": true, "tags": ["a"], "none": null, "n": -1.5e3}"#
        let spans = JSONHighlight.spans(js).map { ((js as NSString).substring(with: $0.range), $0.kind) }
        let want: [(String, ValueColors.Kind)] = [("\"id\"", .key), ("7", .number), ("\"ok\"", .key), ("true", .bool), ("\"tags\"", .key), ("\"a\"", .string),
                                                   ("\"none\"", .key), ("null", .null), ("\"n\"", .key), ("-1.5e3", .number)]
        check(spans.count == want.count && zip(spans, want).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }, "values: JSON is coloured with the value palette (keys, strings, numbers, booleans, null)")
        check(JSONHighlight.spans(#"{"a": "x\"y", oops"#).map(\.kind) == [.key, .string], "values: invalid JSON is still coloured, not changed")
        check(TallValueField.wants(type: "jsonb", value: "{}") && TallValueField.wants(type: "text", value: String(repeating: "x", count: 121))
              && TallValueField.wants(type: "text", value: "a\nb") && !TallValueField.wants(type: "text", value: "short"),
              "values: JSON columns, JSON documents and long or multi-line text get the tall field")
        check(TallValueField.height(kept: nil, content: 0) == TallValueField.startHeight && TallValueField.height(kept: nil, content: 80) == 80
              && TallValueField.height(kept: 400, content: 300) == 300 && TallValueField.height(kept: 10, content: 300) == TallValueField.minHeight,
              "values: a tall field starts at its content (up to 150 pt), a kept height is used but never past the content")
        // Completion of compared values.
        var cat = SchemaCatalog()
        cat.defaultSchema = "public"
        cat.tables = [SchemaCatalog.Table(schema: "public", name: "orders", isView: false, columns: ["id", "status", "paid"])]
        cat.values[SchemaCatalog.valuesKey("public", "orders", "status")] = .init(labels: ["pending", "paid", "it's"])
        cat.values[SchemaCatalog.valuesKey("public", "orders", "paid")] = .init(boolean: true)
        func items(_ q: String, _ d: SQLDialect = .postgres) -> [String] {
            SQLCompletion.suggest(text: q, cursor: (q as NSString).length, catalog: cat, dialect: d)?.items.map(\.text) ?? []
        }
        check(Array(items("select * from orders where status = ").prefix(4)) == ["'pending'", "'paid'", "'it''s'", "id"],
              "values: after status = the labels come first as quoted literals, then the columns")
        check(Array(items("select * from orders o where o.status <> ").prefix(1)) == ["'pending'"] && Array(items("select * from orders where status != ").prefix(1)) == ["'pending'"],
              "values: also after <> and != and with an alias")
        check(Array(items("select * from orders where status in (").prefix(1)) == ["'pending'"] && Array(items("select * from orders where status not in ('paid', ").prefix(1)) == ["'pending'"],
              "values: inside IN ( and NOT IN (…, too")
        check(items("select * from orders where status = 'pa") == ["'paid'"] && items("select * from orders where status = 'x") == [],
              "values: inside the quotes only the matching labels")
        let inQuote = SQLCompletion.suggest(text: "select * from orders where status = 'pa'", cursor: 39, catalog: cat, dialect: .postgres)
        check(inQuote?.range == NSRange(location: 36, length: 4), "values: inside a closed literal the whole literal is replaced")
        check(Array(items("select * from orders where paid = ").prefix(2)) == ["TRUE", "FALSE"] && Array(items("select * from orders where paid = ", .sqlserver).prefix(2)) == ["1", "0"],
              "values: a boolean offers TRUE / FALSE (1 / 0 on SQL Server)")
        check(!items("select * from orders where id = ").contains("'pending'") && Array(items("select st").prefix(1)) == ["status"],
              "values: other columns and other places complete as before")
        check(SchemaLoader.columnValues(labels: nil, type: "enum('a','b')", dialect: .mysql)?.labels == ["a", "b"]
              && SchemaLoader.columnValues(labels: nil, type: "tinyint(1)", dialect: .mysql)?.boolean == true
              && SchemaLoader.columnValues(labels: "x\u{1f}y", type: nil, dialect: .postgres)?.labels == ["x", "y"]
              && SchemaLoader.columnValues(labels: nil, type: "bit", dialect: .sqlserver)?.boolean == true
              && SchemaLoader.columnValues(labels: nil, type: "int", dialect: .mysql) == nil, "values: the catalog reads each engine's enum labels and booleans")
        check(EnumErrorHint.unquoted(#"ERROR: invalid input value for enum order_status: "sent""#) == "ERROR: invalid input value for enum order_status:  "
              && !EnumErrorHint.unquoted("la sintaxis de entrada no es válida para el enum mood: «mood»").contains("«")
              && EnumErrorHint.words("ERROR: no es válida para el enum shop.mood: «mood» it's") == ["ERROR", "no", "es", "válida", "para", "el", "enum", "shop", "mood", "it", "s"]
              && !EnumErrorHint.words("invalid input syntax for type integer: “mood”").contains("mood")
              && EnumErrorHint.labelsSQL(message: "x o'k")?.contains("IN ('x', 'o', 'k')") == true && EnumErrorHint.labelsSQL(message: #""a""#) == nil,
              "values: the enum error is matched against type names outside the quoted value, in any language")
    }
}
