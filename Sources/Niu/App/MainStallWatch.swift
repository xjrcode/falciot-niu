import Foundation

/// Debug: how long the main thread works without a break. A run-loop observer (all common modes, menus and drags
/// included) notes the time at each point where the run loop could handle an event (before its timers, before it
/// waits, after it wakes); the time between two such points, less any time spent asleep, is one stretch of work in
/// which nothing the person does is handled. Stretches longer than `threshold` are kept with the `label` in force
/// when they ended (a symbolic name the probe or a scene sets: "open table", "scroll horizontal"…), never with data.
///
/// Two uses. Measuring (`start()`): the `--perf-probe` run and screenshot scenes keep every long stretch, the longest
/// per label, and time named sections (`section`, `count`). Recording (`record()`, from launch): only the stretches over
/// `recentThreshold` of the last `recentWindow` seconds, at most `recentLimit` of them, with when they ended — what Help
/// ▸ Copy Performance Report lists (durations and the static labels only).
@MainActor
final class MainStallWatch {
    static let shared = MainStallWatch()

    /// `cpu`: of `ms`, the time the main thread ran (the rest it waited: a lock, the system, memory paged back in).
    struct Stall { var label: String; var ms: Double; var cpu: Double = 0; var stacks: [[UInt]] = [] }

    /// What is going on, for the stalls that end while it is set.
    var label = "idle"
    /// Work done in the current stretch that names it, whatever `label` is when it ends (set by `note`, cleared then).
    private var stretchNote: String?

    /// Names the stretch now running by a piece of work done in it (a fixed symbolic name): the window's content
    /// made, which runs at launch and when the language changes, is named so in the report.
    static func note(_ what: String) { shared.stretchNote = what }
    /// Stretches longer than this (seconds) are kept.
    var threshold = 0.1
    private(set) var stalls: [Stall] = []
    /// The longest stretch per label, kept whatever its length.
    private(set) var longest: [String: Double] = [:]

    /// A stretch kept for the performance report: when it ended (absolute time), how long, its static label.
    /// `stacks`: the main thread's call stacks sampled during it (`StallSampler`), return addresses innermost first.
    struct Recent { var at: CFAbsoluteTime; var ms: Double; var cpu: Double; var label: String; var stacks: [[UInt]] = [] }
    static let recentThreshold = 0.05
    static let recentWindow: CFAbsoluteTime = 120
    static let recentLimit = 400
    private(set) var recent: [Recent] = []
    /// Measuring (the probe, scenes): stalls, longest, sections. Off when only recording.
    private(set) var measuring = false
    private var recording = false

    private var observers: [CFRunLoopObserver] = []
    private var mark = CFAbsoluteTimeGetCurrent()
    private var cpuMark = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    /// The start of the current stretch in mach time (the sampler's key for it).
    private var machMark = mach_absolute_time()

    /// Two observers: the first of all at waking (a stretch starts), the last of all before sleeping and at each new
    /// turn (a stretch ends), so the display cycle that Core Animation runs from its own observer before the run loop
    /// sleeps is counted in the stretch it belongs to.
    func start() {
        measuring = true
        install()
    }

    /// From launch: keeps the recent long stretches only (see `recent`); costs two observer calls a run-loop turn.
    func record() {
        recording = true
        install()
    }

    private func install() {
        guard observers.isEmpty else { return }
        mark = CFAbsoluteTimeGetCurrent()
        machMark = mach_absolute_time()
        StallSampler.shared.start()
        StallSampler.shared.stretchBegan(machMark)
        let first = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { _, _ in
            MainActor.assumeIsolated {
                let w = MainStallWatch.shared
                w.mark = CFAbsoluteTimeGetCurrent()
                w.cpuMark = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                w.machMark = mach_absolute_time()
                StallSampler.shared.stretchBegan(w.machMark)
            }
        }
        let last = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.beforeTimers.rawValue,
                                                      true, CFIndex.max) { _, activity in
            MainActor.assumeIsolated {
                MainStallWatch.shared.end()
                if activity == .beforeWaiting { StallSampler.shared.sleeping() } else { StallSampler.shared.stretchBegan(MainStallWatch.shared.machMark) }
            }
        }
        for o in [first, last].compactMap({ $0 }) { CFRunLoopAddObserver(CFRunLoopGetMain(), o, .commonModes); observers.append(o) }
    }

    /// Stops measuring; the observers stay while recording.
    func stop() {
        measuring = false
        guard !recording else { return }
        for o in observers { CFRunLoopRemoveObserver(CFRunLoopGetMain(), o, .commonModes) }
        observers = []
    }

    private func end() {
        let now = CFAbsoluteTimeGetCurrent(), cpuNow = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let ms = (now - mark) * 1000, cpu = Double(cpuNow &- cpuMark) / 1_000_000
        let stretch = machMark
        mark = now
        cpuMark = cpuNow
        machMark = mach_absolute_time()
        // The sampler only looks at stretches over 40 ms: shorter ones have no samples to take.
        let stacks = ms > StallSampler.after * 1000 ? StallSampler.shared.take(stretch: stretch).map(\.frames) : []
        let label = stretchNote.map { self.label == "idle" ? $0 : self.label + " + " + $0 } ?? self.label
        stretchNote = nil
        if recording && ms > Self.recentThreshold * 1000 { keep(Recent(at: now, ms: ms, cpu: cpu, label: label, stacks: stacks), now: now) }
        guard measuring else { return }
        if ms > (longest[label] ?? 0) { longest[label] = ms }
        if ms > threshold * 1000 { stalls.append(Stall(label: label, ms: ms, cpu: cpu, stacks: stacks)) }
    }

    /// Adds `r` to `recent`, dropping what is older than the window and the oldest beyond the limit.
    func keep(_ r: Recent, now: CFAbsoluteTime) {
        recent.append(r)
        if let first = recent.firstIndex(where: { now - $0.at <= Self.recentWindow }), first > 0 { recent.removeFirst(first) }
        else if recent.allSatisfy({ now - $0.at > Self.recentWindow }) { recent.removeAll() }
        if recent.count > Self.recentLimit { recent.removeFirst(recent.count - Self.recentLimit) }
    }

    /// Puts back what a check replaced (the self-test).
    func restoreRecent(_ r: [Recent]) { recent = r }

    /// The recent stretches still inside the window at `now`.
    func recentStalls(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> [Recent] {
        recent.filter { now - $0.at <= Self.recentWindow }
    }

    /// Forgets what was kept (a new measurement).
    func reset() { stalls = []; longest = [:]; sections = [:]; mark = CFAbsoluteTimeGetCurrent() }

    /// Time spent in named pieces of work (count, total, longest), while the watch runs: where a stretch goes.
    private(set) var sections: [String: (count: Int, total: Double, longest: Double)] = [:]
    var running: Bool { measuring && !observers.isEmpty }

    /// Runs `work`, and while the watch runs adds its time to section `name` (a fixed symbolic name).
    @discardableResult static func section<T>(_ name: @autoclosure () -> String, _ work: () throws -> T) rethrows -> T {
        guard shared.running else { return try work() }
        let t0 = CFAbsoluteTimeGetCurrent()
        defer {
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000, key = name()
            var e = shared.sections[key] ?? (0, 0, 0)
            e.count += 1; e.total += ms; e.longest = max(e.longest, ms)
            shared.sections[key] = e
        }
        return try work()
    }

    /// Counts one evaluation of a view's body under `name` (no time: what follows a body is SwiftUI's diff, not
    /// measured here), while the watch runs.
    static func count(_ name: String) {
        guard shared.running else { return }
        var e = shared.sections[name] ?? (0, 0, 0)
        e.count += 1
        shared.sections[name] = e
    }

    /// Adds `ms` to section `name` (work timed by its owner), while the watch runs.
    static func add(_ name: String, ms: Double) {
        guard shared.running else { return }
        var e = shared.sections[name] ?? (0, 0, 0)
        e.count += 1; e.total += ms; e.longest = max(e.longest, ms)
        shared.sections[name] = e
    }

    func clearSections() { sections = [:] }

    /// The sections, longest total first, as lines.
    func sectionReport() -> [String] {
        sections.sorted { $0.value.total > $1.value.total }.map {
            String(format: "%@: %d× total %.0f ms, longest %.0f ms", $0.key, $0.value.count, $0.value.total, $0.value.longest)
        }
    }

    /// The longest stretch since `reset` among the labels that start with `prefix`.
    func worst(_ prefix: String) -> Double {
        longest.filter { $0.key.hasPrefix(prefix) }.map(\.value).max() ?? 0
    }
}
