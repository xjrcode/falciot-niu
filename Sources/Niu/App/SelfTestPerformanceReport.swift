import Foundation

/// Help ▸ Copy Performance Report (`PerformanceReport`), offline: a fixture front tab with recognisable column names,
/// a user-defined type name and values, and long stretches of the main thread. The report has the numbers (columns,
/// rows, per column its class, marks, NULL share and lengths; the stretches of the last two minutes) and none of the
/// fixture's text; with call stacks sampled in the stretches and the grid's scrolling, those too, numbers and code
/// names only. The recent stretches are kept for two minutes and at most `recentLimit` of them.
enum SelfTestPerformanceReport {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        let secrets = ["customer_email_secret", "zebra_private_status", "Wonderland Clinic", "alice.liddell@example.org",
                       "Rabbit Hole 42", "orders_of_the_queen", "marmalade-token-77", "cheshire.example.net"]
        let columns = [ColumnInfo(name: "customer_email_secret", typeName: "character varying(80)"),
                       ColumnInfo(name: "orders_of_the_queen", typeName: "zebra_private_status"),
                       ColumnInfo(name: "cheshire.example.net", typeName: "jsonb"),
                       ColumnInfo(name: "marmalade-token-77", typeName: "integer[]")]
        let rows: [[Cell]] = [
            ["alice.liddell@example.org", "Rabbit Hole 42", #"{"clinic": "Wonderland Clinic"}"#, nil],
            [nil, "Rabbit Hole 42", nil, "{1,2}"],
            ["Wonderland Clinic", nil, nil, nil],
        ]
        let tab = PerformanceReport.Tab(engine: .postgres, columns: columns, rows: rows, outLinks: [1], inLinks: [0],
                                        choiceColumns: [1], kindLabel: "table")
        let now: CFAbsoluteTime = 1_000_000
        let stalls = [MainStallWatch.Recent(at: now - 300, ms: 900, cpu: 800, label: "idle"),
                      MainStallWatch.Recent(at: now - 30, ms: 120, cpu: 100, label: "idle"),
                      MainStallWatch.Recent(at: now - 5, ms: 260, cpu: 250, label: "idle")]
        let text = PerformanceReport.text(build: "0.2 (2)", tab: tab, stalls: stalls, now: now, os: "Version 26.0")
        let leaked = secrets.filter { text.localizedCaseInsensitiveContains($0) }
        check(leaked.isEmpty, "performance report: no table, column, type, host or value text of the fixture (\(leaked.count) found)")
        check(text.contains("app 0.2 (2)") && text.contains("engine postgres, 4 columns, 3 rows loaded")
              && text.contains("col1: text, referenced, NULL 33%, length 25 / 21.0")
              && text.contains("col2: other, fk+choices, NULL 33%, length 14 / 14.0")
              && text.contains("col3: json, -, NULL 67%") && text.contains("col4: array, -, NULL 67%, length 5 / 5.0"),
              "performance report: the front tab's counts, and per column (col1…) its type class, marks, NULL share and lengths")
        check(text.contains("2 stretch(es) over 50 ms") && text.contains("5.0 s ago: 260 ms") && text.contains("30.0 s ago: 120 ms")
              && !text.contains("900 ms") && text.contains("longest 260 ms"),
              "performance report: the main thread's long stretches of the last two minutes only, with how long ago")
        check(PerformanceReport.text(build: "1", tab: nil, stalls: [], now: now).contains("front tab: none with a grid"),
              "performance report: without a grid it says so")

        // Call stacks sampled in the long stretches, and the grid's scrolling: aggregated frames (image and symbol,
        // through a fixture namer) and numbers only.
        let fixtureNames: [UInt: String] = [0x1000: "NiuFixture fixtureLeaf", 0x2000: "SwiftUI fixtureMiddle", 0x3000: "AppKit fixtureRoot"]
        let sampled = [MainStallWatch.Recent(at: now - 4, ms: 140, cpu: 130, label: "idle", stacks: [[0x1000, 0x2000, 0x3000], [0x1000, 0x3000]]),
                       MainStallWatch.Recent(at: now - 3, ms: 90, cpu: 80, label: "idle", stacks: [[0x2000, 0x3000]])]
        let events = (0..<40).map { ScrollPerf.Event(at: Double($0) / 120, axis: $0 < 20 ? .horizontal : .vertical, ms: $0 == 7 ? 40 : 0.4) }
        let frames = (0..<30).map { ScrollPerf.Frame(at: Double($0) / 60, axis: .horizontal, ms: $0 == 3 ? 50 : 16.7) }
        let scroll = ScrollPerf.lines(events: events, frames: frames, seconds: 0.5, rowViews: 12, cellTexts: 900, selections: 0,
                                      inView: (rows: 59, columns: 15), refresh: 120)
        let withStacks = PerformanceReport.text(build: "0.2 (2)", tab: tab, stalls: sampled, now: now, os: "Version 26.0", scroll: scroll,
                                                name: { fixtureNames[$0] ?? "?" })
        check(secrets.allSatisfy { !withStacks.localizedCaseInsensitiveContains($0) }
              && withStacks.contains("140 ms") && withStacks.contains("2 stack sample(s)")
              && withStacks.contains("NiuFixture fixtureLeaf") && withStacks.contains("SwiftUI fixtureMiddle")
              && withStacks.contains("grid scrolling") && withStacks.contains("horizontal:") && withStacks.contains("vertical:")
              && withStacks.contains("in view 59 rows × 15 columns"),
              "performance report: the sampled call stacks (image and symbol, counted) and the grid's scrolling (per axis, rows × columns in view), still no fixture text")
        // The frames most often: the run loop and event scaffolding left out (from NSApplication run down to the
        // run loop's call-out), counted by function (offsets dropped, far ones marked), and the innermost paths.
        let scaffold = ["CoreFoundation __CFRunLoopRun +0x48c", "HIToolbox ReceiveNextEventCommon +0x1ec", "AppKit _DPSNextEvent +0x240",
                        "AppKit -[NSApplication run] +0x18c", "Niu main +0xc0", "dyld start +0x19fc"]
        let commit = ["QuartzCore CA::Layer::display_if_needed(CA::Transaction*) +0x314", "QuartzCore CA::Transaction::commit() +0x294",
                      "CoreFoundation __CFRUNLOOP_IS_CALLING_OUT_TO_AN_OBSERVER_CALLBACK_FUNCTION__ +0x24"] + scaffold
        let own = ["Niu GridCell.applyText() +0x1a0",
                   "Niu OUTLINED_FUNCTION_83 +0x9c40 (far: nearest exported symbol; image +0x123456)",
                   "CoreFoundation __CFRUNLOOP_IS_CALLING_OUT_TO_A_SOURCE0_PERFORM_FUNCTION__ +0x1c"] + scaffold
        let idle = ["libsystem_kernel.dylib mach_msg2_trap +0x8", "CoreFoundation __CFRunLoopServiceMachPort +0xa0"] + scaffold
        let lines = StallSampler.lines([[commit, commit, own, idle]])
        let frequentAt = lines.firstIndex { $0.contains("frames on the stack most often") } ?? lines.count
        let frequent = lines[frequentAt...]
        check(frequent.contains("    2× QuartzCore CA::Layer::display_if_needed(CA::Transaction*)")
              && frequent.contains("    1× Niu OUTLINED_FUNCTION_83 (far)")
              && !frequent.contains { $0.contains("NSApplication run") || $0.contains("__CFRunLoopRun") || $0.contains("__CFRUNLOOP_IS_")
                                      || $0.contains("_DPSNextEvent") || $0.hasSuffix(" main") || $0.contains("+0x") }
              && lines.contains("    2× QuartzCore CA::Layer::display_if_needed(CA::Transaction*) < QuartzCore CA::Transaction::commit()")
              && lines.contains("    1× Niu GridCell.applyText() < Niu OUTLINED_FUNCTION_83 (far)")
              && lines.contains { $0.contains("innermost paths most often (6 frames") },
              "performance report: frequent frames and innermost paths leave the run loop's scaffolding out, count by function and mark far symbols (\(lines.suffix(8)))")

        // Each stretch's own attribution: the app's function innermost while on at least half of its samples (the
        // pooled stacks mix a launch's stretch with a scroll's).
        let block = "CoreFoundation __CFRUNLOOP_IS_CALLING_OUT_TO_A_BLOCK__ +0x1c"
        let made = ["AppKit -[NSWindow setFrame:display:] +0x10", "Niu AppDelegate.setMainContent() +0x43c", "Niu AppDelegate.showMain() +0x30", block] + scaffold
        let body = ["AppKit -[NSView layoutSubtreeIfNeeded] +0x10", "Niu MainView.body.getter +0x20", "Niu AppDelegate.setMainContent() +0x2a0",
                    "Niu AppDelegate.showMain() +0x30", block] + scaffold
        let mostly = StallSampler.mostlyIn([body, made, made, idle])
        check(mostly?.function == "Niu AppDelegate.setMainContent()" && mostly?.samples == 3 && StallSampler.mostlyIn([idle, idle]) == nil,
              "performance report: a stretch is attributed to the app's innermost function on at least half its samples (\(mostly.map { "\($0.function), \($0.samples)" } ?? "none"))")

        // The real namer gives image basenames only, never a folder.
        let named = Thread.callStackReturnAddresses.prefix(6).map { StallSampler.name($0.uintValue) }
        check(!named.isEmpty && named.allSatisfy { !$0.contains("/") } && named.contains { $0 != "?" } && named.contains { $0.contains(" +0x") },
              "performance report: a sampled frame is named by its image's file name and symbol, never a path (\(named.count) frames)")

        // The recent stretches: older than the window dropped, at most the limit kept.
        let w = MainStallWatch.shared
        let before = w.recent
        for i in 0..<(MainStallWatch.recentLimit + 50) {
            w.keep(MainStallWatch.Recent(at: now + Double(i) * 0.1, ms: 60, cpu: 50, label: "idle"), now: now + Double(i) * 0.1)
        }
        let last = now + Double(MainStallWatch.recentLimit + 49) * 0.1
        check(w.recent.count == MainStallWatch.recentLimit, "performance report: at most \(MainStallWatch.recentLimit) recent stretches are kept")
        w.keep(MainStallWatch.Recent(at: last + 500, ms: 70, cpu: 60, label: "idle"), now: last + 500)
        check(w.recent.count == 1 && w.recentStalls(now: last + 500).count == 1 && w.recentStalls(now: last + 700).isEmpty,
              "performance report: stretches older than two minutes are dropped")
        w.restoreRecent(before)
    }
}
