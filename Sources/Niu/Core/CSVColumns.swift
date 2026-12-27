import Foundation

/// How the numbers of a CSV column are written: "1.234,50", "1,234.50", "+12,5", "12,50 EUR". A table holds them plain ("1234.50"),
/// so they sort, add up and chart; the file gets them back as it writes them.
struct CSVNumberStyle: Equatable, Sendable {
    var decimal: Character = "."
    /// The thousands separator, when the column writes one.
    var group: Character?
    /// "-€5", not "€-5".
    var signFirst = true
    /// Every positive number is written with its sign ("+275,00").
    var plus = false
    /// What is written around the number, spaces included: "€ " or " EUR".
    var affix = Affix()

    var isPlain: Bool { decimal == "." && group == nil && !plus && affix.isEmpty }

    struct Affix: Hashable, Sendable {
        var prefix = "", suffix = ""
        var isEmpty: Bool { prefix.isEmpty && suffix.isEmpty }

        /// Only a currency (€, US$, EUR) or a percent sign: a unit no code or name is mistaken for.
        var isCurrency: Bool {
            let p = prefix.trimmingCharacters(in: .whitespaces), s = suffix.trimmingCharacters(in: .whitespaces)
            return p.isEmpty ? Self.currency(s) || s == "%" : s.isEmpty && Self.currency(p)
        }

        private static let codes = Set(Locale.commonISOCurrencyCodes)
        private static func currency(_ t: String) -> Bool {
            if codes.contains(t) { return true }
            let symbols = t.unicodeScalars.filter { $0.properties.generalCategory == .currencySymbol }.count
            return symbols == 1 && t.count <= 3 && t.unicodeScalars.allSatisfy { $0.properties.generalCategory == .currencySymbol || ("A"..."Z").contains($0) }
        }
    }

    /// A cell's number, with its sign, apart from the text around it; nil when it has none, or when that text could
    /// change it: brackets or a sign after it (accounts write negatives so), a point or comma before it (".5").
    static func split(_ v: String) -> (number: String, affix: Affix, signFirst: Bool)? {
        guard let first = v.firstIndex(where: isDigit), let last = v.lastIndex(where: isDigit) else { return nil }
        var before = v[..<first], sign = "", signFirst = true
        if let c = before.last, c == "-" || c == "+" {
            sign = String(before.removeLast())
            signFirst = before.isEmpty
        } else if let c = before.first, c == "-" || c == "+" {
            sign = String(before.removeFirst())
        }
        let after = v[v.index(after: last)...]
        let changing: Set<Character> = ["(", ")", "[", "]", "-", "+", "\u{2212}", "\u{2013}"]
        guard !before.contains(where: changing.contains), !after.contains(where: changing.contains),
              before.last.map({ !".,'\u{2019}".contains($0) }) ?? true else { return nil }
        return (sign + v[first...last], Affix(prefix: String(before), suffix: String(after)), signFirst)
    }

    /// The characters read as a thousands separator: point, comma, apostrophes and spaces (common, no-break, narrow).
    static let groups: Set<Character> = [".", ",", "'", "\u{2019}", " ", "\u{00A0}", "\u{202F}"]
    static func isSpace(_ c: Character?) -> Bool { c == " " || c == "\u{00A0}" || c == "\u{202F}" }

    /// The plain number `v` writes, or nil when it is not one. One of `groups` may part its thousands, by threes.
    static func plain(_ v: String, decimal: Character, groups: Set<Character>) -> String? {
        var sign = "", digits = "", fraction: String?
        var run = 0, group: Character?
        for (i, c) in v.enumerated() {
            if i == 0 && (c == "-" || c == "+") { if c == "-" { sign = "-" }; continue }
            if isDigit(c) {
                if fraction != nil { fraction!.append(c) } else { digits.append(c); run += 1 }
            } else if c == decimal {
                guard fraction == nil, run > 0, group == nil || run == 3 else { return nil }
                fraction = ""
            } else if groups.contains(c) {
                guard fraction == nil, group == nil ? (1...3).contains(run) : (c == group && run == 3) else { return nil }
                group = c
                run = 0
            } else {
                return nil
            }
        }
        guard run > 0, group == nil || run == 3 else { return nil }
        guard let fraction else { return sign + digits }
        return fraction.isEmpty ? nil : sign + digits + "." + fraction
    }

    static func isDigit(_ c: Character) -> Bool { c.asciiValue.map { $0 >= 48 && $0 <= 57 } ?? false }

    func plain(_ v: String) -> String? {
        var number = v
        if !affix.isEmpty {
            guard let s = Self.split(v), s.affix == affix else { return nil }
            number = s.number
        }
        return Self.plain(number, decimal: decimal, groups: group.map { [$0] } ?? [])
    }

    /// A plain number as the column writes it; anything else as it is.
    func styled(_ p: String) -> String {
        if isPlain { return p }
        let negative = p.hasPrefix("-")
        let parts = p.dropFirst(negative ? 1 : 0).split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(Self.isDigit) }) else { return p }
        let sign = negative ? "-" : (plus && parts.contains { $0.contains { $0 != "0" } } ? "+" : "")
        var out = signFirst ? sign + affix.prefix : affix.prefix + sign
        if let group {
            let n = parts[0].count
            for (i, c) in parts[0].enumerated() {
                if i > 0 && (n - i) % 3 == 0 { out.append(group) }
                out.append(c)
            }
        } else {
            out += parts[0]
        }
        if parts.count == 2 { out.append(decimal); out += parts[1] }
        return out + affix.suffix
    }
}

/// How the dates of a CSV column are written. The table holds them as 2025-12-14, followed by their time if any.
struct CSVDateStyle: Equatable, Sendable {
    enum Order: Sendable { case dayFirst, monthFirst }
    let order: Order
    var separator: Character = "/"
    /// "04/01/2026", not "4/1/2026".
    var padded = true
    var shortYear = false

    private static let separators: Set<Character> = ["/", "-", "."]
    private static let monthDays = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

    private struct Parts { let year: Int, month: Int, day: Int, separator: Character, padded: Bool, shortYear: Bool, time: Substring }

    private static func parts(_ v: String, _ order: Order) -> Parts? {
        let date = v.prefix { $0 != " " && $0 != "T" }
        guard let sep = date.first(where: { separators.contains($0) }) else { return nil }
        let f = date.split(separator: sep, omittingEmptySubsequences: false)
        guard f.count == 3, f.allSatisfy({ !$0.isEmpty && $0.allSatisfy(CSVNumberStyle.isDigit) }),
              f[0].count <= 2, f[1].count <= 2, f[2].count == 4 || f[2].count == 2,
              let a = Int(f[0]), let b = Int(f[1]), var year = Int(f[2]) else { return nil }
        let day = order == .dayFirst ? a : b, month = order == .dayFirst ? b : a
        guard (1...12).contains(month), (1...monthDays[month - 1]).contains(day) else { return nil }
        if f[2].count == 2 { year += year < 70 ? 2000 : 1900 }
        if month == 2 && day == 29 && !(year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) { return nil }
        return Parts(year: year, month: month, day: day, separator: sep, padded: f[0].count == 2 && f[1].count == 2,
                     shortYear: f[2].count == 2, time: v.dropFirst(date.count))
    }

    static func iso(_ v: String, _ order: Order) -> String? {
        parts(v, order).map { String(format: "%04d-%02d-%02d", $0.year, $0.month, $0.day) + $0.time }
    }

    /// As the first date of `cells` is written; unpadded when any of them is.
    static func of(_ cells: some Sequence<String>, _ order: Order) -> CSVDateStyle? {
        var style: CSVDateStyle?
        for c in cells {
            guard let p = parts(c, order) else { continue }
            if style == nil { style = CSVDateStyle(order: order, separator: p.separator, shortYear: p.shortYear) }
            if !p.padded { style?.padded = false; break }
        }
        return style
    }

    /// 2025-12-14 as the column writes it; anything else as it is.
    func styled(_ v: String) -> String {
        guard Summary.looksLikeDate(v) else { return v }
        let day = v.dropFirst(8).prefix(2), month = v.dropFirst(5).prefix(2), year = v.prefix(4)
        func short(_ s: Substring) -> Substring { !padded && s.first == "0" ? s.dropFirst() : s }
        let two = order == .dayFirst ? [short(day), short(month)] : [short(month), short(day)]
        return (two + [shortYear ? year.suffix(2) : year]).joined(separator: String(separator)) + v.dropFirst(10)
    }
}

/// How a column is written in its file.
struct CSVColumnFormat: Equatable, Sendable {
    struct Original: Equatable, Sendable { let value: String, text: String }
    /// Every value had this many decimals ("84.80"): written with them again (`CSVParser.fixed`).
    var decimals: Int?
    var number = CSVNumberStyle()
    var date: CSVDateStyle?
    /// Columns read as the person chose: the cells this format would write another way ("007"), by row id. They go
    /// back as they were while their value is the same.
    var originals: [Int64: Original] = [:]

    func text(_ value: String, row: Int64? = nil) -> String {
        if let date, row.flatMap({ originals[$0] })?.value != value { return date.styled(value) }
        guard let row, let o = originals[row] else { return number.styled(CSVParser.fixed(value, decimals)) }
        if o.value == value { return o.text }
        // Changed: with the text its own cell had ("10 USD" in a column of euros stays in dollars).
        var style = number
        if let own = CSVNumberStyle.split(o.text.trimmingCharacters(in: .whitespaces)) { style.affix = own.affix }
        return style.styled(CSVParser.fixed(value, decimals))
    }
}

/// What a column is read as, chosen in the connection editor (`csv.columns`).
enum CSVColumnKind: String, CaseIterable, Sendable {
    case detect, text, number, dayFirst, monthFirst
}

/// The separators and the columns' kinds of a CSV connection.
struct CSVReadOptions: Equatable, Sendable {
    static let decimalOption = "csv.decimal", thousandsOption = "csv.thousands", columnsOption = "csv.columns"

    enum Group: Equatable, Sendable {
        case detect, none, point, comma, space, apostrophe

        func allows(_ c: Character) -> Bool {
            switch self {
            case .detect: return true
            case .none: return false
            case .point: return c == "."
            case .comma: return c == ","
            case .space: return CSVNumberStyle.isSpace(c)
            case .apostrophe: return c == "'" || c == "\u{2019}"
            }
        }

        /// The separator to write, when the setting names one.
        var character: Character? {
            switch self {
            case .detect, .none: return nil
            case .point: return "."
            case .comma: return ","
            case .space: return " "
            case .apostrophe: return "'"
            }
        }
    }

    /// nil: found from the file.
    var decimal: Character?
    var group = Group.detect
    /// File name ("" when the connection is one file, so that choosing next month's file keeps them) → column → kind.
    var columns: [String: [String: CSVColumnKind]] = [:]

    init(_ options: [String: String] = [:]) {
        switch options[Self.decimalOption] ?? "" {
        case ",": decimal = ","
        case ".": decimal = "."
        default: break
        }
        switch options[Self.thousandsOption] ?? "" {
        case "none": group = .none
        case ".": group = .point
        case ",": group = .comma
        case "space": group = .space
        case "'": group = .apostrophe
        default: break
        }
        // One character cannot be both. A point or a comma for the thousands leaves the other for the decimals.
        if decimal != nil && group.character == decimal { group = .none }
        if decimal == nil && group == .point { decimal = "," }
        if decimal == nil && group == .comma { decimal = "." }
        columns = Self.kinds(options[Self.columnsOption] ?? "")
    }

    func groups(besides decimal: Character) -> Set<Character> { CSVNumberStyle.groups.filter { $0 != decimal && group.allows($0) } }

    static func kinds(_ json: String) -> [String: [String: CSVColumnKind]] {
        guard let all = try? JSONDecoder().decode([String: [String: String]].self, from: Data(json.utf8)) else { return [:] }
        return all.mapValues { $0.compactMapValues(CSVColumnKind.init(rawValue:)) }
    }

    /// nil when every column is detected.
    static func json(_ kinds: [String: [String: CSVColumnKind]]) -> String? {
        let said = kinds.mapValues { $0.filter { $0.value != .detect }.mapValues(\.rawValue) }.filter { !$0.value.isEmpty }
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard !said.isEmpty, let d = try? e.encode(said) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }
}

/// Decides what each column of a file is, and turns its cells into the values the table holds.
///
/// A detected column is a number only when every value in it is written back as it was. "1,234" alone may be 1.234 or
/// 1234, so it takes another column of the file that leaves no doubt ("12,50"), or the setting; without one it stays
/// text. A column the person chose is read as they said, and the cells that do not read so stay as they are.
struct CSVColumnReader {
    struct Column: Equatable, Sendable {
        var type = "TEXT"
        var format = CSVColumnFormat()
        /// The cells are not the table's values: they go through `value(_:)`.
        var converted = false
        /// Chosen by the person: any text around a number is let through, and the cells written another way are kept.
        var chosen = false
        var groups: Set<Character> = []

        func value(_ cell: String) -> String {
            guard converted else { return cell }
            if let d = format.date { return CSVDateStyle.iso(cell, d.order) ?? cell }
            if chosen {
                return CSVNumberStyle.split(cell).flatMap { CSVNumberStyle.plain($0.number, decimal: format.number.decimal, groups: groups) } ?? cell
            }
            return format.number.plain(cell) ?? cell
        }
    }

    /// What a column's own cells allow, under one decimal separator.
    private struct Candidate {
        var style: CSVNumberStyle
        /// Some value has decimals.
        var decimals = false
        /// Whole numbers with no separator at all.
        var bare = false
        /// No value reaches 1000, so whether the column parts its thousands cannot be told.
        var small = true
    }

    static func read(_ rows: [[String]], names: [String], options: CSVReadOptions, kinds: [String: CSVColumnKind]) -> [Column] {
        let candidates = names.indices.map { i in
            (kinds[names[i]] ?? .detect) == .detect ? Self.candidates(rows, i, options) : []
        }
        // The file's decimal separator: the setting, or what the columns with no other reading agree on.
        let sure = Set(candidates.filter { $0.count == 1 && $0[0].decimals }.map { $0[0].style.decimal })
        let decimal = options.decimal ?? (sure.count == 1 ? sure.first : nil)
        let group = options.group.character ?? candidates.joined()
            .first { $0.decimals && $0.style.decimal == decimal && $0.style.group != nil }?.style.group
        return names.indices.map { i in
            switch kinds[names[i]] ?? .detect {
            case .text: return Column()
            case .number: return chosenNumber(rows, i, options, decimal, group)
            case .dayFirst: return date(rows, i, .dayFirst)
            case .monthFirst: return date(rows, i, .monthFirst)
            case .detect: return detected(rows, i, candidates[i], options, decimal, group)
            }
        }
    }

    private static func cells(_ rows: [[String]], _ i: Int) -> some Sequence<String> {
        rows.lazy.compactMap { i < $0.count && !$0[i].isEmpty ? $0[i] : nil }
    }

    private static func candidates(_ rows: [[String]], _ i: Int, _ options: CSVReadOptions) -> [Candidate] {
        // The characters beside the digits: a text column ends here, nearly always at its first value.
        // The same currency beside every value is no text; any other word may be part of a code.
        var affix = CSVNumberStyle.Affix(), signFirst = true, seen = false
        var marks = Set<Character>(), plus = false, minus = false
        for v in cells(rows, i) {
            if !seen, let s = CSVNumberStyle.split(v) {
                if !s.affix.isEmpty && !s.affix.isCurrency { return [] }
                affix = s.affix
            }
            seen = true
            var v = v
            if !affix.isEmpty {
                guard let s = CSVNumberStyle.split(v), s.affix == affix else { return [] }
                v = s.number
                if !s.signFirst { signFirst = false }
            }
            var first = true
            for c in v {
                defer { first = false }
                if CSVNumberStyle.isDigit(c) { continue }
                if first && c == "+" { plus = true } else if first && c == "-" { minus = true }
                else if CSVNumberStyle.groups.contains(c) { marks.insert(c) } else { return [] }
            }
            if marks.count > 2 { return [] }
        }
        if marks.isEmpty && !plus && affix.isEmpty { return [] }   // whole numbers: nothing to tell
        return ([".", ","] as [Character]).compactMap { d in
            if let set = options.decimal, set != d { return nil }
            let others = marks.subtracting([d])
            guard others.count <= 1, others.allSatisfy(options.group.allows) else { return nil }
            var c = Candidate(style: CSVNumberStyle(decimal: d, group: others.first, signFirst: signFirst, plus: plus, affix: affix),
                              decimals: marks.contains(d), bare: marks.isEmpty && !affix.isEmpty)
            // "+34600111222" is a telephone; an amount has decimals, or negative values beside it.
            if plus && !minus && !c.decimals && affix.isEmpty { return nil }
            for v in cells(rows, i) {
                guard let p = c.style.plain(v), c.style.styled(p) == v else { return nil }
                let whole = p.prefix { $0 != "." }.drop { $0 == "-" }
                if whole.count > 1 && whole.first == "0" { return nil }   // "0.500" is no 500
                if whole.count > 3 { c.small = false }
            }
            return c
        }
    }

    private static func detected(_ rows: [[String]], _ i: Int, _ found: [Candidate], _ options: CSVReadOptions,
                                 _ decimal: Character?, _ group: Character?) -> Column {
        func number(_ c: Candidate) -> Column {
            let t = c.style.isPlain ? CSVParser.inferType(rows, column: i)
                : CSVParser.inferType(rows.map { i < $0.count && !$0[i].isEmpty ? [c.style.plain($0[i]) ?? $0[i]] : [] }, column: 0)
            guard t.type != "TEXT" else { return Column() }
            var style = c.style
            if c.decimals && c.small && style.group == nil && style.decimal == decimal { style.group = group }
            return Column(type: t.type, format: CSVColumnFormat(decimals: t.decimals, number: style), converted: !c.style.isPlain)
        }
        if found.isEmpty {
            // Whole numbers, or text. With a decimal comma set, "12.50" is text.
            let t = CSVParser.inferType(rows, column: i)
            return t.type == "INTEGER" || options.decimal != "," ? Column(type: t.type, format: CSVColumnFormat(decimals: t.decimals)) : Column()
        }
        if let c = found.first(where: { $0.bare && $0.style.decimal == decimal }) ?? found.first(where: \.bare) { return number(c) }
        guard let decimal else {
            // The file does not say: only what cannot be read another way, and a plain number as ever.
            return (found.count == 1 && found[0].decimals ? found[0] : found.first { $0.style.isPlain && $0.decimals }).map(number) ?? Column()
        }
        guard let c = found.first(where: { $0.style.decimal == decimal }) else { return Column() }
        // Only spaces between whole numbers: telephones are written so too.
        if !c.decimals && c.style.affix.isEmpty && CSVNumberStyle.isSpace(c.style.group) && options.group != .space { return Column() }
        return number(c)
    }

    private static func chosenNumber(_ rows: [[String]], _ i: Int, _ options: CSVReadOptions, _ decimal: Character?, _ group: Character?) -> Column {
        func read(_ d: Character) -> [(cell: String, plain: String, affix: CSVNumberStyle.Affix, signFirst: Bool)] {
            if let set = options.decimal, set != d { return [] }
            let groups = options.groups(besides: d)
            return cells(rows, i).compactMap { cell in
                guard let s = CSVNumberStyle.split(cell.trimmingCharacters(in: .whitespaces)),
                      let plain = CSVNumberStyle.plain(s.number, decimal: d, groups: groups) else { return nil }
                return (s.number, plain, s.affix, s.signFirst)
            }
        }
        // The separator that reads more of the values; the file's when both read as many.
        let point = read("."), comma = read(",")
        let d: Character = options.decimal ?? (point.count == comma.count ? (decimal ?? ".") : (point.count > comma.count ? "." : ","))
        let values = d == "." ? point : comma
        guard !values.isEmpty else { return Column() }
        var style = CSVNumberStyle(decimal: d)
        let positive = values.filter { !$0.plain.hasPrefix("-") && $0.plain.contains { $0 != "0" && $0 != "." } }
        style.plus = !positive.isEmpty && positive.allSatisfy { $0.cell.hasPrefix("+") }
        style.group = values.lazy.compactMap { v in v.cell.first { $0 != d && CSVNumberStyle.groups.contains($0) } }.first
        if style.group == nil, group != d, values.contains(where: { $0.plain.contains(".") }),
           !values.contains(where: { $0.plain.prefix { $0 != "." }.drop { $0 == "-" }.count > 3 }) {
            style.group = group
        }
        // The text most values have goes with the new ones; each of the others keeps its own.
        let around = Dictionary(values.map { ($0.affix, 1) }, uniquingKeysWith: +)
        style.affix = values.lazy.map(\.affix).max { around[$0, default: 0] < around[$1, default: 0] } ?? CSVNumberStyle.Affix()
        style.signFirst = !values.contains { $0.affix == style.affix && !$0.signFirst }
        // "007" counts as 7 for the type; its cell is kept as it was.
        let t = CSVParser.inferType(values.map { v in
            let sign = v.plain.hasPrefix("-") ? "-" : "", digits = v.plain.dropFirst(sign.count)
            let whole = digits.prefix { $0 != "." }, short = whole.drop { $0 == "0" }
            return [sign + (short.isEmpty ? "0" : short) + digits.dropFirst(whole.count)]
        }, column: 0)
        return Column(type: t.type == "TEXT" ? "NUMERIC" : t.type, format: CSVColumnFormat(decimals: t.decimals, number: style),
                      converted: true, chosen: true, groups: options.groups(besides: d))
    }

    private static func date(_ rows: [[String]], _ i: Int, _ order: CSVDateStyle.Order) -> Column {
        guard let style = CSVDateStyle.of(cells(rows, i), order) else { return Column() }
        return Column(type: "DATE", format: CSVColumnFormat(date: style), converted: true, chosen: true)
    }
}

/// The columns of a CSV connection's file as the editor shows them: each with its first value and how it is read.
struct CSVFilePreview: Equatable, Sendable {
    struct Column: Equatable, Sendable, Identifiable {
        let id: Int
        let name: String
        /// Its first value, as the file has it and as the table holds it.
        let sample: String, value: String
        /// What Detect makes of it; nil when only the start of the file was read, which cannot tell.
        let detectsNumber: Bool?
    }
    /// A folder's files; empty when the connection is one file.
    var files: [String] = []
    /// The file shown, as `CSVReadOptions.columns` names it ("" when the connection is one file).
    var file = ""
    var columns: [Column] = []

    /// Read up to here: enough to show; a longer file is read whole when connecting.
    static let limit = 4_000_000

    /// nil when there is no file to read at the path. `file`: the one wanted of a folder.
    static func read(_ config: ConnectionConfig, file wanted: String) -> CSVFilePreview? {
        let path = (config.filePath as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        var out = CSVFilePreview()
        var url = URL(fileURLWithPath: path)
        if isDir.boolValue {
            guard let files = try? CSVDriver.files(inFolder: path), let first = files.first else { return nil }
            url = files.first { $0.lastPathComponent == wanted } ?? first
            out.files = files.map(\.lastPathComponent)
            out.file = url.lastPathComponent
        }
        guard (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard var data = try? h.read(upToCount: limit + 1) else { return nil }
        let whole = data.count <= limit
        if !whole { data = data.prefix(data.lastIndex(of: 0x0A).map { $0 + 1 } ?? limit) }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        var rows = CSVParser.parse(text, delimiter: CSVParser.delimiter(config.opt("csv.delimiter", "auto"), text, fileExtension: url.pathExtension))
        guard !rows.isEmpty else { return nil }
        let width = rows.map(\.count).max() ?? 0
        let header = config.opt("csv.header", "yes") != "no" ? rows.removeFirst() : []
        let names = CSVParser.uniqueNames(header, width: width), options = CSVReadOptions(config.options)
        let detected = CSVColumnReader.read(rows, names: names, options: options, kinds: [:])
        let read = CSVColumnReader.read(rows, names: names, options: options, kinds: options.columns[out.file] ?? [:])
        out.columns = names.indices.map { i in
            let sample = rows.lazy.compactMap { i < $0.count && !$0[i].isEmpty ? $0[i] : nil }.first ?? ""
            return Column(id: i, name: names[i], sample: String(sample.prefix(80)), value: String(read[i].value(sample).prefix(80)),
                          detectsNumber: whole ? detected[i].type != "TEXT" : nil)
        }
        return out
    }
}
