import Foundation

/// What hovering a date says, wherever a date is shown (a table's cell, a document's field): how long ago or in how
/// long it is, the moment in UTC, in the Mac's time zone, and as a timestamp.
///
/// A text is a date when it is one whole: `2024-05-01`, `2024-05-01 10:00:00`, `2024-05-01T10:00:00.123Z`, with a
/// zone (`Z`, `+02`, `+02:00`, `+0200`) or without. Read by hand, not with a formatter: a grid asks this of many
/// cells, and the databases write these few forms.
@MainActor
enum DateHint {
    struct Moment: Equatable {
        /// Milliseconds since 1970, UTC.
        let ms: Int64
        /// The text said its zone. Without one (a date alone, a `timestamp without time zone`) it is read as UTC.
        let zoned: Bool
    }

    static func parse(_ text: String) -> Moment? {
        let u = Array(text.utf8)
        guard u.count >= 10, u.count <= 40, u[4] == 45, u[7] == 45 else { return nil }
        func number(_ from: Int, _ count: Int) -> Int? {
            guard from + count <= u.count else { return nil }
            var n = 0
            for c in u[from ..< from + count] {
                guard c >= 48, c <= 57 else { return nil }
                n = n * 10 + Int(c - 48)
            }
            return n
        }
        guard let y = number(0, 4), let mo = number(5, 2), let d = number(8, 2), y >= 1, (1...12).contains(mo) else { return nil }
        let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard d >= 1, d <= lengths[mo - 1] else { return nil }
        var h = 0, mi = 0, s = 0, milli = 0, at = 10, zoned = false, offset = 0
        if at < u.count {
            guard u[at] == 84 || u[at] == 32, let hh = number(at + 1, 2), at + 3 < u.count, u[at + 3] == 58,
                  let mm = number(at + 4, 2), hh < 24, mm < 60 else { return nil }
            h = hh; mi = mm; at += 6
            if at < u.count, u[at] == 58 {
                guard let ss = number(at + 1, 2), ss < 61 else { return nil }
                s = min(ss, 59); at += 3
                if at < u.count, u[at] == 46 || u[at] == 44 {
                    at += 1
                    var digits = 0
                    while at < u.count, u[at] >= 48, u[at] <= 57 {
                        if digits < 3 { milli = milli * 10 + Int(u[at] - 48) }
                        digits += 1; at += 1
                    }
                    guard digits > 0 else { return nil }
                    if digits == 1 { milli *= 100 } else if digits == 2 { milli *= 10 }
                }
            }
            if at + 1 < u.count, u[at] == 32, u[at + 1] == 43 || u[at + 1] == 45 { at += 1 }
            if at < u.count {
                if u[at] == 90 || u[at] == 122 {
                    zoned = true; at += 1
                } else if u[at] == 43 || u[at] == 45 {
                    let sign = u[at] == 45 ? -1 : 1
                    guard let oh = number(at + 1, 2), oh <= 15 else { return nil }
                    at += 3
                    var om = 0
                    if at < u.count, u[at] == 58 { at += 1 }
                    if at < u.count {
                        guard let m = number(at, 2), m < 60 else { return nil }
                        om = m; at += 2
                    }
                    zoned = true; offset = sign * (oh * 60 + om)
                }
                guard at == u.count else { return nil }
            }
        }
        // Days since 1970 (the days-from-civil arithmetic, proleptic Gregorian).
        let yy = mo <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let seconds = Int64(days) * 86_400 + Int64(h * 3600 + mi * 60 + s) - Int64(offset * 60)
        return Moment(ms: seconds * 1000 + Int64(milli), zoned: zoned)
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Localization.locale
        f.unitsStyle = .full
        f.dateTimeStyle = .named   // "now", "yesterday"
        return f
    }()

    /// "3 years ago", "in 2 days": in the app's language.
    static func ago(_ ms: Int64, now: Date = Date()) -> String {
        relative.localizedString(for: Date(timeIntervalSince1970: Double(ms) / 1000), relativeTo: now)
    }

    /// The hint of a moment. `zoned` false adds that the value had no zone and was read as UTC.
    static func tip(_ ms: Int64, zoned: Bool = true, now: Date = Date(), zone: TimeZone = .current) -> String {
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        let local = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: zone).format(d)
        let s = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
        var out = ago(ms, now: now)
            + "\nUTC  " + (MongoJSON.isoString(ms: ms) ?? "?")
            + "\n" + zone.identifier + "  " + local
            + "\nTimestamp  " + String(s) + " s  ·  " + String(ms) + " ms"
        if !zoned { out += "\n" + L("The value has no time zone: read as UTC.") }
        return out
    }

    /// The hint of a text that is a date; nil when it is not one.
    static func tip(text: String) -> String? {
        parse(text).map { tip($0.ms, zoned: $0.zoned) }
    }
}
