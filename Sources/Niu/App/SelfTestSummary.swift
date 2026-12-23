import Foundation

/// The summaries behind the Pivot and Chart views (`Summary`): groups, functions, dates, order and totals.
enum SelfTestSummary {
    static func run(_ check: (Bool, String) -> Void) {
        let columns = ["id", "day", "store", "item", "qty", "price"]
        let rows: [[Cell]] = [
            ["1", "2026-01-05", "North", "Lamp", "2", "10.50"],
            ["2", "2026-01-20 10:00:00", "North", "Desk", "1", "100"],
            ["3", "2026-02-02", "South", "Lamp", "4", "10.50"],
            ["4", "2026-02-03", "South", "Lamp", "1", nil],
            ["5", "2026-04-01", nil, "Desk", "3", "n/a"],
            ["6", "2026-04-09", "North", "Lamp", "5", "9.25"],
        ]
        func d(_ s: String) -> Decimal { Decimal(string: s)! }
        func make(_ spec: SummarySpec) -> Summary { Summary.make(columns: columns, rows: rows, spec: spec) }

        check(Summary.number("-12.50") == d("-12.5") && Summary.number("1e3") == d("1000") && Summary.number("12 ") == nil
              && Summary.number("1,5") == nil && Summary.number("") == nil && Summary.number("abc") == nil && Summary.number("-") == nil,
              "summary: only plain numbers are numbers")
        check(Summary.looksLikeDate("2026-01-05") && Summary.looksLikeDate("2026-01-05T10:00:00Z") && Summary.looksLikeDate("2026-01-05 10:00")
              && !Summary.looksLikeDate("2026-01") && !Summary.looksLikeDate("2026-01-05x") && !Summary.looksLikeDate("North"),
              "summary: a date is yyyy-mm-dd, alone or with a time")
        check(SummaryDates.month.label("2026-04-09") == "2026-04" && SummaryDates.quarter.label("2026-04-09") == "2026-Q2"
              && SummaryDates.quarter.label("2026-12-31") == "2026-Q4" && SummaryDates.year.label("2026-04-09 10:00") == "2026"
              && SummaryDates.day.label("2026-04-09T10:00") == "2026-04-09" && SummaryDates.month.label("North") == "North",
              "summary: dates are grouped by year, quarter, month and day")

        let byStore = make(SummarySpec(rows: ["store"], value: "qty", function: .sum))
        check(byStore.rows.map(\.labels) == [["North"], ["South"], ["NULL"]] && byStore.rows.map(\.total) == [d("8"), d("5"), d("3")]
              && byStore.grand == d("16") && byStore.columnKeys.isEmpty && byStore.totals == [d("16")] && byStore.rows[0].values == [d("8")],
              "summary: a sum by one column, NULL last, with the grand total")

        let counted = make(SummarySpec(rows: ["store"]))
        check(counted.rows.map(\.total) == [d("3"), d("2"), d("1")] && counted.grand == d("6") && counted.valueTitle == L("Rows"),
              "summary: no value column counts the rows")

        let cross = make(SummarySpec(rows: ["store"], column: "item", value: "qty", function: .sum))
        check(cross.columnKeys == ["Desk", "Lamp"] && cross.rows[0].values == [d("1"), d("7")] && cross.rows[1].values == [nil, d("5")]
              && cross.rows[2].values == [d("3"), nil] && cross.totals == [d("4"), d("12")] && cross.rows[0].total == d("8") && cross.grand == d("16"),
              "summary: a column across gives one value per pair, empty where no row falls, and both totals")

        let monthly = make(SummarySpec(rows: ["day"], value: "qty", function: .sum, dates: .month))
        check(monthly.rows.map(\.labels) == [["2026-01"], ["2026-02"], ["2026-04"]] && monthly.rows.map(\.total) == [d("3"), d("5"), d("8")]
              && monthly.datesDown, "summary: a column of dates is grouped by month, in order")
        let quarterly = make(SummarySpec(rows: ["day"], value: "qty", function: .sum, dates: .quarter))
        check(quarterly.rows.map(\.labels) == [["2026-Q1"], ["2026-Q2"]] && quarterly.rows.map(\.total) == [d("8"), d("8")],
              "summary: … and by quarter")
        check(!byStore.datesDown && make(SummarySpec(rows: ["store"], dates: .year)).rows.count == 3, "summary: a text column is never grouped as dates")

        let average = make(SummarySpec(rows: ["item"], value: "price", function: .average))
        check(average.rows.map(\.labels) == [["Desk"], ["Lamp"]] && average.rows[0].total == d("100") && average.rows[1].total == d("30.25") / 3
              && average.skipped == 1 && average.grand == d("130.25") / 4,
              "summary: an average leaves out NULL and what is not a number, and says how many it skipped (\(average.skipped))")
        let range = make(SummarySpec(rows: ["item"], value: "price", function: .max))
        let low = make(SummarySpec(rows: ["item"], value: "price", function: .min))
        check(range.rows[1].total == d("10.5") && low.rows[1].total == d("9.25") && range.grand == d("100") && low.grand == d("9.25"),
              "summary: minimum and maximum")
        let distinct = make(SummarySpec(rows: ["store"], value: "item", function: .distinct))
        let nonNull = make(SummarySpec(rows: ["item"], value: "price", function: .count))
        check(distinct.rows.map(\.total) == [d("2"), d("1"), d("1")] && distinct.grand == d("2") && nonNull.rows.map(\.total) == [d("2"), d("3")],
              "summary: count distinct counts different values; count of a column counts its values that are not NULL")

        let byValue = make(SummarySpec(rows: ["item"], value: "qty", function: .sum, sort: .value))
        check(byValue.rows.map(\.labels) == [["Lamp"], ["Desk"]], "summary: by value, the largest first")
        let two = make(SummarySpec(rows: ["store", "item"], value: "qty", function: .sum))
        check(two.rows.map(\.labels) == [["North", "Desk"], ["North", "Lamp"], ["South", "Lamp"], ["NULL", "Desk"]] && two.rowTitles == ["store", "item"],
              "summary: two columns down, the second inside the first")
        let twoByValue = make(SummarySpec(rows: ["store", "item"], value: "qty", function: .sum, sort: .value))
        check(twoByValue.rows.map(\.labels) == [["North", "Lamp"], ["North", "Desk"], ["South", "Lamp"], ["NULL", "Desk"]],
              "summary: two columns down by value keep each first group together")

        check(Summary.before("9", "10") && Summary.before("item 2", "item 10") && Summary.before("zzz", "NULL") && !Summary.before("NULL", "a"),
              "summary: names sort with their numbers by value, NULL last")
        check(make(SummarySpec(rows: ["nope"])).rows.isEmpty && make(SummarySpec(rows: ["store"], value: "nope", function: .sum)).rows.isEmpty
              && make(SummarySpec(rows: ["store"], function: .sum)).rows.isEmpty, "summary: a spec these columns cannot serve gives nothing")
        check(SummarySpec(rows: ["store"], value: "qty", function: .sum).fits(columns) && !SummarySpec(rows: ["gone"]).fits(columns)
              && !SummarySpec().fits(columns) && !SummarySpec(rows: ["store"], function: .sum).fits(columns), "summary: a spec fits only columns that are there")

        let guess = SummarySpec.suggested(columns: columns, rows: rows)
        check(guess.rows == ["day"] && guess.value == "qty" && guess.function == .sum && guess.fits(columns),
              "summary: the first summary is by the date column, summing the first number that is not a key (\(guess.rows) \(guess.value ?? "-"))")
        let plain = SummarySpec.suggested(columns: ["id", "name", "kind"], rows: [["1", "a", "x"], ["2", "b", "x"], ["3", "c", "y"]])
        check(plain.rows == ["kind"] && plain.value == nil && plain.function == .count, "summary: without dates or measures, it counts by the column with the fewest values")

        var wide: [[Cell]] = []
        for i in 0..<(Summary.maxColumns + 5) { wide.append(["a", "k\(i)", "\(i + 1)"]) }
        let capped = Summary.make(columns: ["g", "k", "v"], rows: wide, spec: SummarySpec(rows: ["g"], column: "k", value: "v", function: .sum))
        check(capped.columnKeys.count == Summary.maxColumns && capped.columnsLeftOut == 5 && !capped.columnKeys.contains("k0") && capped.columnKeys.first == "k5",
              "summary: across, only the \(Summary.maxColumns) groups with the most are kept, and it says how many were left out")
    }
}
