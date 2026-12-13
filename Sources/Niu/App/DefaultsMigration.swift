import Foundation

/// The app's identifier was `local.niu.app` until the first signed release and is `xjrcode.niu` since. Its files never
/// depended on it (they live in `Application Support/Niu`), but the saved preferences do: macOS keeps them per
/// identifier. Once, on the first ordinary launch under the new identifier, the old preferences are copied over, so
/// nobody loses their theme, font or window sizes. The old ones are left where they were.
enum DefaultsMigration {
    static let oldIdentifier = "local.niu.app"
    static let doneKey = "preferencesCopiedFromOldIdentifier"

    /// The keys to copy: those of `old` that `current` does not have yet. What is already set wins.
    static func missing(from old: [String: Any], in current: [String: Any]) -> [String: Any] {
        old.filter { current[$0.key] == nil }
    }

    /// Runs before anything reads a preference. Never in a test, demo or separate-profile run (any `--flag`), and
    /// never in a copy that runs outside a bundle or still has the old identifier.
    static func run(arguments: [String] = CommandLine.arguments) {
        guard !arguments.dropFirst().contains(where: { $0.hasPrefix("--") }) else { return }
        guard let id = Bundle.main.bundleIdentifier, id != oldIdentifier else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        let old = defaults.persistentDomain(forName: oldIdentifier) ?? [:]
        let current = defaults.persistentDomain(forName: id) ?? [:]
        for (key, value) in missing(from: old, in: current) { defaults.set(value, forKey: key) }
        defaults.set(true, forKey: doneKey)
    }
}
