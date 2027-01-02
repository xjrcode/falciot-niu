import Foundation
import Sparkle

/// Updates (Updates.swift, MECHANICS.md "Updates"): when the updater may run, what Sparkle compares, and the bundle
/// build-app.sh made. No network: nothing here starts the updater.
enum SelfTestUpdates {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        // A real-looking key: 32 bytes in base64.
        let key = Data(repeating: 7, count: 32).base64EncodedString()
        let feed = "https://github.com/xjrcode/falciot-niu/releases/latest/download/appcast.xml"
        let info: [String: Any] = ["SUPublicEDKey": key, "SUFeedURL": feed]

        // When it runs.
        check(UpdatePolicy.off(arguments: ["Niu"], info: info) == nil
              && UpdatePolicy.off(arguments: ["Niu", "-ApplePersistenceIgnoreState", "YES"], info: info) == nil,
              "updates: a normal launch with a key and a feed starts the updater")
        let modes: [[String]] = [["--selftest"], ["--screenshot", "/tmp/x.png"], ["--ui-demo", "about"], ["--perf-probe"],
                                 ["--ssh-tunnel-check"], ["--profile", "/tmp/p"]]
        check(modes.allSatisfy { UpdatePolicy.off(arguments: ["Niu"] + $0, info: info) == .testRun($0[0]) },
              "updates: never in --selftest, --screenshot, --ui-demo, --perf-probe, --ssh-tunnel-check or with --profile")
        var testBuild = info
        testBuild["NiuUpdateTest"] = true
        check(UpdatePolicy.off(arguments: ["Niu", "--profile", "/tmp/p"], info: testBuild) == nil
              && UpdatePolicy.off(arguments: ["Niu", "--profile", "/tmp/p", "--selftest"], info: testBuild) == .testRun("--selftest"),
              "updates: an update-test build runs them with a throwaway --profile, and still never in a self-test")
        check(UpdatePolicy.off(arguments: ["Niu", "x", "--profile"], info: info) == .testRun("--profile")
              && UpdatePolicy.off(arguments: ["--profile"], info: info) == nil,
              "updates: flags are looked for in the arguments, not in the program's path")
        let placeholder = "PLACEHOLDER: no update key yet (see MECHANICS.md, Updates)"
        check(UpdatePolicy.off(arguments: ["Niu"], info: ["SUFeedURL": feed]) == .noKey
              && UpdatePolicy.off(arguments: ["Niu"], info: ["SUFeedURL": feed, "SUPublicEDKey": placeholder]) == .noKey
              && UpdatePolicy.off(arguments: ["Niu"], info: ["SUFeedURL": feed, "SUPublicEDKey": Data(count: 31).base64EncodedString()]) == .noKey
              && UpdatePolicy.off(arguments: ["Niu"], info: ["SUPublicEDKey": key]) == .noFeed,
              "updates: off without a valid public key (none, the placeholder, 31 bytes) or without a feed")
        check(AppUpdater.shared.off != nil, "updates: this self-test did not start the updater")

        // What Sparkle compares: CFBundleVersion against sparkle:version, both the marketing version.
        let cases: [(feed: String, installed: String, offered: Bool, what: String)] = [
            ("1.2.0", "1.2.0", false, "a rebuild of the installed version (same version, higher build)"),
            ("1.3.0", "1.2.0", true, "a new version"),
            ("1.10.0", "1.9.0", true, "1.10.0 over 1.9.0 (numbers, not text)"),
            ("1.2.0", "1.3.0", false, "an older version"),
            ("0.3", "0.2", true, "0.3 over 0.2"),
            ("2.0", "1.12.4", true, "a new major version"),
        ]
        for c in cases {
            check(UpdatePolicy.isOffered(feedVersion: c.feed, installedVersion: c.installed) == c.offered,
                  "updates: \(c.what) is \(c.offered ? "" : "not ")offered (feed \(c.feed), installed \(c.installed))")
        }

        // The bundle build-app.sh made (the self-test runs from it in `make test`).
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app" else {
            check(true, "updates: not run from an app bundle, its Info.plist checks skipped")
            return
        }
        let plist = bundle.infoDictionary ?? [:]
        let version = plist["CFBundleShortVersionString"] as? String
        check(version != nil && plist["CFBundleVersion"] as? String == version && (plist["NiuBuildNumber"] as? String)?.isEmpty == false,
              "updates: CFBundleVersion is the version (\(version ?? "-")), the build number is NiuBuildNumber (\(plist["NiuBuildNumber"] as? String ?? "-"))")
        let feedURL = URL(string: plist["SUFeedURL"] as? String ?? "")
        // Each architecture has its own feed (build-app.sh).
        #if arch(arm64)
        let feedFile = "appcast.xml"
        #else
        let feedFile = "appcast-x86_64.xml"
        #endif
        check(plist["NiuUpdateTest"] != nil || (feedURL?.scheme == "https" && feedURL?.host == "github.com"
                                                && feedURL?.path.hasSuffix("/releases/latest/download/\(feedFile)") == true),
              "updates: the feed is the latest GitHub release's \(feedFile) (\(feedURL?.absoluteString ?? "none"))")
        check(plist["SUEnableSystemProfiling"] as? Bool == false && plist["SUVerifyUpdateBeforeExtraction"] as? Bool == true
              && plist["SUEnableAutomaticChecks"] == nil,
              "updates: no system profile, archives verified before extraction, Sparkle asks before checking automatically")
        let bundleKey = plist["SUPublicEDKey"] as? String
        check(bundleKey.map(UpdatePolicy.isPublicKey) ?? true, "updates: the public key is absent (updates off) or a valid ed25519 key")
        let fw = bundle.privateFrameworksURL?.appendingPathComponent("Sparkle.framework")
        let sparkle = fw.flatMap { Bundle(url: $0) }
        let languages = sparkle?.localizations ?? []
        check(sparkle != nil && ["ca", "es"].allSatisfy(languages.contains) && languages.contains("Base"),
              "updates: Sparkle.framework is embedded with its Catalan, Spanish and English (Base) texts")
        let xpc = fw.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Versions/Current/XPCServices").path) } ?? true
        check(!xpc, "updates: Sparkle's XPC services are left out (Niu is not sandboxed)")
    }
}
