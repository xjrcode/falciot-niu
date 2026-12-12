import AppKit
import SwiftUI

/// SwiftUI texts in the window's locale: the same translation `L` gives, and looked up in the bundle's cached table.
/// With a locale other than the current one, SwiftUI reads and parses Localizable.strings again for every text it
/// resolves (about 3 ms a text, measured): a window full of labels then stalls on every update.
enum SelfTestLocalization {
    static let keys = ["Select a row to see all its fields", "Find a field or value", "Format", "Compact", "Row",
                       "Clear the search", "Choose a value", "Click to type a value"]

    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        func width<V: View>(_ v: V) -> CGFloat { NSHostingView(rootView: v.fixedSize()).fittingSize.width }
        let key = keys[0]
        let resolved = Localization.language.isEmpty ? (Bundle.main.preferredLocalizations.first ?? "en") : Localization.language
        let expected = width(Text(verbatim: L(key)))
        let shown = width(Text(LocalizedStringKey(key)).environment(\.locale, Localization.locale))
        check(abs(shown - expected) < 0.5, "strings: a SwiftUI text in the window's locale shows what L() gives (\(resolved); \(shown) pt, L() \(expected) pt)")

        // The cost of a text, over 10 panels of 8 texts each.
        let t0 = CACurrentMediaTime()
        for i in 0..<10 {
            let v = VStack { ForEach(keys, id: \.self) { Text(LocalizedStringKey($0)) }; Text(verbatim: "\(i)") }
                .environment(\.locale, Localization.locale)
            _ = NSHostingView(rootView: v).fittingSize
        }
        let ms = (CACurrentMediaTime() - t0) * 1000 / Double(10 * keys.count)
        check(ms < 1.0, String(format: "strings: a SwiftUI text costs under 1 ms in the window's locale (%.2f ms, language %@)", ms, resolved))

        // A language other than the bundle's own (chosen in Settings during the run): still the right translation.
        let saved = Localization.language
        let other = ["es", "ca"].first { $0 != (Bundle.main.preferredLocalizations.first ?? "en") } ?? "es"
        Localization.use(other)
        let otherExpected = width(Text(verbatim: L(key)))
        let otherShown = width(Text(LocalizedStringKey(key)).environment(\.locale, Localization.locale))
        Localization.use(saved)
        check(abs(otherShown - otherExpected) < 0.5 && L(key) != key,
              "strings: another language chosen during the run shows its own translation (\(other); \(otherShown) pt, L() \(otherExpected) pt)")
    }
}
