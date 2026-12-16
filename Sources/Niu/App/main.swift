import AppKit
import SwiftUI

/// Command-line options:
///   --screenshot <file.png>   draw about 120 frames, save the window as PNG and quit
///   --selftest                check storage, secrets and import in a folder of its own, then quit
///   --profile <folder>        keep settings, key and connections in that folder
///   --screenshot-view welcome|workspace   which window to photograph (default workspace)
///   --screencapture / --cachedisplay       how: the screen's own pixels (the default when the process may record
///                             the screen) or the window drawn by AppKit
struct LaunchOptions {
    var screenshotPath: String?
    var screenshotView = "workspace"

    init(_ args: [String]) {
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--screenshot" where i + 1 < args.count: screenshotPath = args[i + 1]; i += 1
            case "--screenshot-view" where i + 1 < args.count: screenshotView = args[i + 1]; i += 1
            default: break
            }
            i += 1
        }
    }
}

// Hidden modes, before anything else: ssh's askpass helper and the ssh tunnel supervisor (see SSHTunnel).
if let code = SSHTunnel.runHiddenMode() { exit(code) }
// Hidden: `--ssh-tunnel-check` opens a tunnelled connection described by env vars (see SelfTestSSH).
if CommandLine.arguments.contains("--ssh-tunnel-check") { SelfTestSSH.liveCheck() }
if CommandLine.arguments.contains("--cards-demo") { exit(MainActor.assumeIsolated { CardsDemo.run(CommandLine.arguments) }) }
if CommandLine.arguments.contains("--selftest") { exit(MainActor.assumeIsolated { SelfTest.run() }) }

MainActor.assumeIsolated {
    let options = LaunchOptions(CommandLine.arguments)
    DefaultsMigration.run()
    let app = NSApplication.shared
    let delegate = AppDelegate(options: options)
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
