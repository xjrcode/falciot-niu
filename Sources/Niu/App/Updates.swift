import AppKit
import Sparkle
import os

/// Whether this process may check for updates, and what Sparkle compares. Pure, so the self-test can check it.
/// MECHANICS.md, "Updates".
enum UpdatePolicy {
    /// The flags of the app's test and automation modes: a run with any of them never starts the updater, so checks
    /// and pictures make no network connection. `--profile` is how every test and demo keeps away from the person's
    /// data; a build made for the update test (`NiuUpdateTest` in Info.plist, build-app.sh with UPDATE_TEST=1) is the
    /// one exception, so that test can run with a throwaway profile.
    static let testFlags = ["--selftest", "--screenshot", "--ui-demo", "--perf-probe", "--ssh-tunnel-check", "--profile"]

    enum Off: Equatable {
        /// The bundle carries no valid public key (built without a real Resources/sparkle-public-key.txt).
        case noKey
        /// No feed address in Info.plist.
        case noFeed
        /// A test or automation run (the flag).
        case testRun(String)
        /// Sparkle refused to start (the reason it gave).
        case failed(String)
    }

    /// Nil when the updater may start in a process with these arguments and this Info.plist.
    static func off(arguments: [String], info: [String: Any]) -> Off? {
        let updateTestBuild = info["NiuUpdateTest"] as? Bool == true
        let args = arguments.dropFirst()
        for flag in testFlags where args.contains(flag) {
            if flag == "--profile" && updateTestBuild { continue }
            return .testRun(flag)
        }
        guard let key = info["SUPublicEDKey"] as? String, isPublicKey(key) else { return .noKey }
        guard let feed = info["SUFeedURL"] as? String, let url = URL(string: feed), url.scheme != nil, url.host != nil else { return .noFeed }
        return nil
    }

    /// An ed25519 public key as Sparkle reads it: base64 of 32 bytes.
    static func isPublicKey(_ text: String) -> Bool { Data(base64Encoded: text)?.count == 32 }

    /// Whether Sparkle offers an appcast item whose `sparkle:version` is `feedVersion` to an installed app whose
    /// CFBundleVersion is `installedVersion`: its standard comparator says the item is newer. build-app.sh writes the
    /// marketing version (VERSION) into CFBundleVersion and the appcast takes `sparkle:version` from the published
    /// zip's CFBundleVersion, so only a new marketing version is newer; rebuilds of one version compare equal.
    static func isOffered(feedVersion: String, installedVersion: String) -> Bool {
        SUStandardVersionComparator().compareVersion(installedVersion, toVersion: feedVersion) == .orderedAscending
    }
}

/// The app's updater: Sparkle's standard updater and its own windows, started at launch unless `UpdatePolicy` says
/// no. Settings › General and the app menu read and change it through this object.
@MainActor
@Observable
final class AppUpdater: NSObject {
    static let shared = AppUpdater()

    /// Why updates are off in this run; nil when the updater runs.
    private(set) var off: UpdatePolicy.Off? = .testRun("not started")
    private(set) var canCheck = false
    private(set) var automaticChecks = false
    private(set) var automaticDownloads = false
    private(set) var allowsAutomaticDownloads = false

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "local.niu.app", category: "updates")

    /// Called once, when the app has finished launching.
    func start() {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["NiuBuildNumber"] as? String ?? "?"
        off = UpdatePolicy.off(arguments: CommandLine.arguments, info: info)
        guard off == nil else {
            log.notice("Niu \(version, privacy: .public) (build \(build, privacy: .public)): updates off, \(String(describing: self.off), privacy: .public)")
            return
        }
        let c = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        controller = c
        do {
            try c.updater.start()
        } catch {
            off = .failed(error.localizedDescription)
            controller = nil
            log.error("Niu \(version, privacy: .public): the updater did not start: \(error.localizedDescription, privacy: .public)")
            return
        }
        log.notice("Niu \(version, privacy: .public) (build \(build, privacy: .public)): updates on, feed \(c.updater.feedURL?.absoluteString ?? "-", privacy: .public)")
        let updater = c.updater
        // Sparkle changes these on the main thread (its permission prompt, Settings, the update window).
        let refresh: @MainActor () -> Void = { [weak self] in self?.refresh() }
        observations = [
            updater.observe(\.canCheckForUpdates) { _, _ in MainActor.assumeIsolated { refresh() } },
            updater.observe(\.automaticallyChecksForUpdates) { _, _ in MainActor.assumeIsolated { refresh() } },
            updater.observe(\.automaticallyDownloadsUpdates) { _, _ in MainActor.assumeIsolated { refresh() } },
        ]
        refresh()
    }

    private func refresh() {
        guard let u = controller?.updater else { return }
        canCheck = u.canCheckForUpdates
        automaticChecks = u.automaticallyChecksForUpdates
        automaticDownloads = u.automaticallyDownloadsUpdates
        allowsAutomaticDownloads = u.allowsAutomaticUpdates
    }

    func setAutomaticChecks(_ on: Bool) {
        controller?.updater.automaticallyChecksForUpdates = on
        refresh()
    }

    func setAutomaticDownloads(_ on: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = on
        refresh()
    }

    /// The app menu's Check for Updates…: Sparkle's own window shows the progress and the result.
    @objc func checkForUpdates(_ sender: Any?) { controller?.checkForUpdates(sender) }

    /// Why updates are off, in the interface language; nil when they are on.
    var offExplanation: String? {
        switch off {
        case nil: return nil
        case .noKey?, .noFeed?: return L("Updates are off in this copy of Niu: it was built without the key that checks them.")
        case .testRun?: return L("Updates are off in this run (a test, demo or separate profile).")
        case .failed(let why)?: return String(format: L("Updates could not start: %@"), why)
        }
    }
}

extension AppUpdater: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(checkForUpdates(_:)) else { return true }
        item.toolTip = offExplanation
        return off == nil && canCheck
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    /// A build made for the update test never relaunches itself: Sparkle relaunches without the command line, so the
    /// copy would start without its throwaway `--profile`, on the person's own data.
    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        Bundle.main.infoDictionary?["NiuUpdateTest"] as? Bool != true
    }

    // The log says what happened (Console, subsystem local.niu.app, category updates): versions and errors only.
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        log.notice("update found: \(item.displayVersionString, privacy: .public) (\(item.versionString, privacy: .public))")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        log.notice("no update: \(error.localizedDescription, privacy: .public)")
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        log.notice("update downloaded: \(item.versionString, privacy: .public)")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        log.notice("update ready, installed on quit: \(item.versionString, privacy: .public)")
        return false
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        log.notice("installing update: \(item.versionString, privacy: .public)")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        let e = error as NSError
        let inner = (e.userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription ?? "-"
        log.error("update aborted: \(e.domain, privacy: .public) \(e.code, privacy: .public): \(e.localizedDescription, privacy: .public) (\(inner, privacy: .public))")
    }
}
