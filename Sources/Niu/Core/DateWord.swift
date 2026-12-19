import Foundation

/// The days a filter can name: `today`, `yesterday`, `tomorrow` and `now`. The editors' completion writes the date they
/// stand for; the filter bar and the query builder keep the word, so a filter saved with `today` means the day it runs.
enum DateWord: String, CaseIterable, Sendable {
    case today, yesterday, tomorrow, now

    /// What finds it: the word itself, and the Spanish and Catalan ones.
    var words: [String] {
        switch self {
        case .today: return ["today", "hoy", "avui"]
        case .yesterday: return ["yesterday", "ayer", "ahir"]
        case .tomorrow: return ["tomorrow", "mañana", "manana", "demà", "dema"]
        case .now: return ["now", "ahora", "ara"]
        }
    }

    var title: String {
        switch self {
        case .today: return L("Today")
        case .yesterday: return L("Yesterday")
        case .tomorrow: return L("Tomorrow")
        case .now: return L("Now")
        }
    }

    static func named(_ text: String) -> DateWord? {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        return allCases.first { $0.words.contains(t) }
    }

    static func matching(_ typed: String) -> [DateWord] {
        let t = typed.lowercased()
        return t.isEmpty ? allCases : allCases.filter { $0.words.contains { $0.hasPrefix(t) } }
    }

    /// The instant: a day is the moment it starts in the calendar's time zone.
    func date(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let day = calendar.startOfDay(for: now)
        switch self {
        case .today: return day
        case .yesterday: return calendar.date(byAdding: .day, value: -1, to: day) ?? day
        case .tomorrow: return calendar.date(byAdding: .day, value: 1, to: day) ?? day
        case .now: return now
        }
    }

    /// For a MongoDB date, always in UTC: `ISODate('2026-12-16T23:00:00Z')`.
    func isoDate(now: Date = Date(), calendar: Calendar = .current) -> String {
        "ISODate('" + Self.text(date(now: now, calendar: calendar), "yyyy-MM-dd'T'HH:mm:ss'Z'", TimeZone(identifier: "UTC")) + "')"
    }

    /// For a SQL column of that kind, without quotes.
    func sqlText(_ kind: SQLDateKind, dialect: SQLDialect, now: Date = Date(), calendar: Calendar = .current) -> String {
        let d = date(now: now, calendar: calendar)
        switch kind {
        case .day: return Self.text(d, "yyyy-MM-dd", calendar.timeZone)
        // SQL Server reads a `datetime` with a space by the session's language; with a T, always the same way.
        case .local: return Self.text(d, dialect == .sqlserver ? "yyyy-MM-dd'T'HH:mm:ss" : "yyyy-MM-dd HH:mm:ss", calendar.timeZone)
        case .zoned: return Self.text(d, "yyyy-MM-dd'T'HH:mm:ssxxx", calendar.timeZone)
        }
    }

    /// The word as an OData literal (bare): `2026-12-19` for an `Edm.Date`, an instant with its offset otherwise.
    func odataText(_ kind: SQLDateKind, now: Date = Date(), calendar: Calendar = .current) -> String {
        let d = date(now: now, calendar: calendar)
        return kind == .day ? Self.text(d, "yyyy-MM-dd", calendar.timeZone) : Self.text(d, "yyyy-MM-dd'T'HH:mm:ssxxx", calendar.timeZone)
    }

    private static func text(_ d: Date, _ format: String, _ zone: TimeZone?) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = zone
        f.dateFormat = format
        return f.string(from: d)
    }
}

/// How a SQL column holds a date: the day alone, a date and time as the clock says it, or an instant (with its zone).
enum SQLDateKind: Sendable, Equatable {
    case day, local, zoned

    /// A Business Central column's type label (`Date`, `DateTimeOffset`); nil: not a date.
    static func ofLabel(_ label: String) -> SQLDateKind? {
        label == "Date" ? .day : (label == "DateTimeOffset" ? .zoned : nil)
    }

    /// nil: not a date.
    static func of(_ type: String, dialect: SQLDialect) -> SQLDateKind? {
        let t = type.lowercased().trimmingCharacters(in: .whitespaces)
        if dialect == .sqlite {
            if t == "date" { return .day }
            return t.hasPrefix("datetime") || t.hasPrefix("timestamp") ? .local : nil
        }
        switch SQLTypeClass.of(t, dialect: dialect) {
        case .date: return .day
        case .timestamp:
            if t.hasPrefix("timestamptz") || t.hasSuffix("with time zone") || t.hasPrefix("datetimeoffset") { return .zoned }
            return dialect == .bigquery && t.hasPrefix("timestamp") ? .zoned : .local
        default: return nil
        }
    }
}
