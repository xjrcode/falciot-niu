import FalciotDates
import Foundation

typealias DateHint = FalciotDates.DateHint

extension DateHint {
    /// The second a MongoDB ObjectId was made, from its 24 hex digits (its first four bytes: seconds since 1970).
    static func objectId(_ hex: String) -> Moment? {
        let u = Array(hex.utf8)
        guard u.count == 24, u.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) || ($0 >= 65 && $0 <= 70) }),
              let seconds = UInt32(String(decoding: u.prefix(8), as: UTF8.self), radix: 16) else { return nil }
        return Moment(ms: Int64(seconds) * 1000, zoned: true)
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
}
