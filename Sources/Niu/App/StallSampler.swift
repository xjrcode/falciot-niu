import Foundation
import Darwin
import MachO
import Synchronization

/// Where the main thread's long stretches go, for Help ▸ Copy Performance Report. A background thread looks every
/// 10 ms whether the main thread has been working without returning to its run loop for over `after` seconds
/// (`MainStallWatch` tells it when each stretch starts and when the run loop sleeps); if so it takes a sample of the
/// main thread's call stack: the thread is paused for the time it takes to copy its program counter and walk its frame
/// pointers into a buffer made beforehand (nothing is allocated, locked or looked up while it is paused), then resumed.
/// At most `perStretch` samples a stretch. The addresses are named later, on the main thread, with `dladdr`: an
/// image's file name (never its folder) and the nearest symbol, which are names of code, never data.
/// Public API only (Mach thread calls, `dladdr`).
final class StallSampler: Sendable {
    static let shared = StallSampler()

    static let after: Double = 0.04
    static let interval: useconds_t = 10_000
    static let perStretch = 12
    static let depth = 48

    /// One sample: the stretch it was taken in (its start, mach time) and its return addresses, innermost first.
    struct Sample: Sendable { var stretch: UInt64; var frames: [UInt] }

    private struct State {
        var stretchStart: UInt64 = 0
        var sleeping = true
        var taken = 0
        var samples: [Sample] = []
    }
    private let state = Mutex(State())
    private let started = Mutex(false)
    nonisolated(unsafe) private var mainPort: mach_port_t = 0
    nonisolated(unsafe) private var stackLow: UInt = 0
    nonisolated(unsafe) private var stackHigh: UInt = 0

    /// Starts the sampling thread (once), from the main thread.
    @MainActor func start() {
        let first = started.withLock { s -> Bool in defer { s = true }; return !s }
        guard first else { return }
        mainPort = mach_thread_self()
        let me = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(me))
        stackHigh = top
        stackLow = top - UInt(pthread_get_stacksize_np(me))
        let t = Thread { [self] in loop() }
        t.name = "stall sampler"
        t.qualityOfService = .utility
        t.start()
    }

    /// The main thread starts a new stretch of work (it woke up, or a new run-loop turn began).
    func stretchBegan(_ now: UInt64 = mach_absolute_time()) {
        state.withLock { s in s.stretchStart = now; s.sleeping = false; s.taken = 0 }
    }

    /// The main thread is about to sleep in its run loop.
    func sleeping() { state.withLock { $0.sleeping = true } }

    /// The samples of the stretch that started at `stretch`, taken out of the buffer; older ones are dropped.
    func take(stretch: UInt64) -> [Sample] {
        state.withLock { s in
            let mine = s.samples.filter { $0.stretch == stretch }
            s.samples.removeAll()
            return mine
        }
    }

    private func loop() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let limit = UInt64(Self.after * 1e9) * UInt64(timebase.denom) / UInt64(timebase.numer)
        let buffer = UnsafeMutablePointer<UInt>.allocate(capacity: Self.depth)
        while true {
            usleep(Self.interval)
            let now = mach_absolute_time()
            let due: UInt64? = state.withLock { s in
                guard !s.sleeping, s.stretchStart > 0, now > s.stretchStart, now - s.stretchStart > limit, s.taken < Self.perStretch else { return nil }
                s.taken += 1
                return s.stretchStart
            }
            guard let stretch = due else { continue }
            let n = walk(into: buffer)
            guard n > 0 else { continue }
            let frames = Array(UnsafeBufferPointer(start: buffer, count: n))
            state.withLock { s in
                // Only the stretch still going on (it may have ended while the sample was taken).
                if s.stretchStart == stretch { s.samples.append(Sample(stretch: stretch, frames: frames)) }
                if s.samples.count > Self.perStretch * 4 { s.samples.removeFirst(s.samples.count - Self.perStretch * 4) }
            }
        }
    }

    /// Pauses the main thread, copies its program counter and the return addresses of its frame-pointer chain into
    /// `buffer`, resumes it. Returns how many were copied.
    private func walk(into buffer: UnsafeMutablePointer<UInt>) -> Int {
        #if arch(arm64)
        guard thread_suspend(mainPort) == KERN_SUCCESS else { return 0 }
        var st = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &st) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { thread_get_state(mainPort, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &count) }
        }
        var n = 0
        if kr == KERN_SUCCESS {
            // Pointer-authentication bits off: user addresses fit in 47 bits.
            let mask: UInt = 0x0000_7FFF_FFFF_FFFF
            buffer[n] = UInt(st.__pc) & mask; n += 1
            var fp = UInt(st.__fp)
            while n < Self.depth, fp >= stackLow, fp + 16 <= stackHigh, fp & 7 == 0 {
                let p = UnsafePointer<UInt>(bitPattern: fp)!
                let next = p[0], ret = p[1] & mask
                if ret == 0 { break }
                buffer[n] = ret; n += 1
                if next <= fp { break }
                fp = next
            }
        }
        thread_resume(mainPort)
        return n
        #else
        return 0
        #endif
    }

    /// Past this offset from its symbol a frame is most likely in another function: `dladdr` knows only exported
    /// symbols, so a private function (a Swift closure, an `OUTLINED_FUNCTION_n`) is named after the nearest exported
    /// one before it. Few functions are longer than 8 KB.
    nonisolated static let farOffset: UInt = 0x2000

    /// An address named: "image symbol +0x<offset>" (the image's file name only, the offset from the symbol); when that
    /// offset is over `farOffset`, marked "(far: nearest exported symbol)" with the offset in the image, which
    /// `atos` names against the build (its id is in the report). "image +0x…" when no symbol is found. A return
    /// address points after its call, so the byte before it is looked up.
    nonisolated static func name(_ address: UInt) -> String {
        var info = Dl_info()
        guard address > 1, dladdr(UnsafeRawPointer(bitPattern: address - 1), &info) != 0 else { return "?" }
        let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
        let base = info.dli_fbase.map { UInt(bitPattern: $0) } ?? 0
        if let s = info.dli_sname, let start = info.dli_saddr {
            let off = address - UInt(bitPattern: start)
            let named = "\(image) \(String(cString: s)) +0x\(String(off, radix: 16))"
            if off <= farOffset { return named }
            return named + " (far: nearest exported symbol; image +0x\(String(address - base, radix: 16)))"
        }
        return "\(image) +0x\(String(address - base, radix: 16))"
    }

    /// A frame without its offsets: frames of one function count together.
    nonisolated static func function(_ frame: String) -> String {
        guard let r = frame.range(of: " +0x"), frame[..<r.lowerBound].contains(" ") else { return frame }
        let far = frame.contains("(far:") ? " (far)" : ""
        return String(frame[..<r.lowerBound]) + far
    }

    /// The run loop and event scaffolding every main-thread sample has: from `NSApplication run` (and `main`, `start`)
    /// down to the run loop's call into an observer, a source, a timer or the main queue.
    nonisolated static let scaffolding = ["NSApplicationMain", "-[NSApplication run]", "nextEventMatchingMask", "_nextEventMatchingEventMask",
                                          "_DPSNextEvent", "_DPSBlockUntilNextEventMatchingListInMode", "_BlockUntilNextEventMatchingListInMode",
                                          "ReceiveNextEventCommon", "RunCurrentEventLoopInMode", "CFRunLoopRunSpecific", "_CFRunLoopRunSpecificWithOptions",
                                          "__CFRunLoopRun", "__CFRunLoopDoSource0", "__CFRunLoopDoSource1", "__CFRunLoopDoSources0", "__CFRunLoopDoObservers",
                                          "__CFRunLoopDoTimers", "__CFRunLoopDoTimer", "__CFRUNLOOP_IS_", "__CFMachPortPerform", "_dispatch_main_queue_",
                                          "_dispatch_client_callout", "_dispatch_call_block_and_release", "dyld start", " start", " main",
                                          "MainActor.assumeIsolated", "_CFXNotification", "UC::DriverCore"]

    nonisolated static func isScaffolding(_ frame: String) -> Bool {
        let f = function(frame)
        return scaffolding.contains { f.contains($0) && ($0.first != " " || f.hasSuffix($0)) }
    }

    /// A sample (innermost first) without its scaffolding: the frames inside the innermost run-loop call-out, or, with
    /// none found, every frame that is not scaffolding.
    nonisolated static func work(_ sample: [String]) -> [String] {
        if let callout = sample.firstIndex(where: { $0.contains("__CFRUNLOOP_IS_") || $0.contains("_dispatch_main_queue_callback") }) {
            return Array(sample[..<callout]).filter { !isScaffolding($0) }
        }
        return sample.filter { !isScaffolding($0) }
    }

    /// The executable's build UUID (LC_UUID): names "image +0x…" offsets against the matching binary later.
    nonisolated static var ownUUID: String {
        guard let header = _dyld_get_image_header(0) else { return "?" }
        var p = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let cmd = p.load(as: load_command.self)
            if cmd.cmd == UInt32(LC_UUID) {
                let u = p.load(as: uuid_command.self).uuid
                return UUID(uuid: u).uuidString
            }
            p = p.advanced(by: Int(cmd.cmdsize))
        }
        return "?"
    }

    /// The app's own image (the executable): its file name, for "our code" frames.
    nonisolated static var ownImage: String {
        (Bundle.main.executablePath.map { ($0 as NSString).lastPathComponent }) ?? "Niu"
    }

    /// What one stretch was doing, from its samples (each innermost first): the app's own function that is innermost
    /// while still on at least half of the samples (the run loop's scaffolding left out), and on how many it is. Nil
    /// without samples or without such a function.
    nonisolated static func mostlyIn(_ samples: [[String]]) -> (function: String, samples: Int)? {
        guard !samples.isEmpty else { return nil }
        let own = ownImage + " "
        var count: [String: Int] = [:], depth: [String: Int] = [:]
        for s in samples {
            var seen: Set<String> = []
            for (i, frame) in work(s).enumerated() where frame.hasPrefix(own) {
                let f = function(frame)
                guard seen.insert(f).inserted else { continue }
                count[f, default: 0] += 1
                depth[f, default: 0] += i
            }
        }
        let common = count.filter { $0.value * 2 >= samples.count }
        guard let best = common.min(by: { Double(depth[$0.key]!) / Double($0.value) < Double(depth[$1.key]!) / Double($1.value) }) else { return nil }
        return (best.key, best.value)
    }

    /// The report's lines for the samples of `stalls` (each a list of samples, each innermost first): the frames found
    /// most often innermost (where the time was spent), the innermost frames of the app's own code, the frames found
    /// most often anywhere in a stack once the run loop's scaffolding is left out (`work`), and the most frequent
    /// innermost paths of `pathLength` frames, with counts.
    nonisolated static func lines(_ stalls: [[[String]]], top: Int = 8, frequent: Int = 25, paths: Int = 10, pathLength: Int = 6) -> [String] {
        let samples = stalls.flatMap { $0 }
        guard !samples.isEmpty else { return ["  no call stacks sampled (none of these stretches lasted over \(Int(after * 1000)) ms while sampling)"] }
        func counted(_ list: [String]) -> [(String, Int)] {
            var c: [String: Int] = [:]
            list.forEach { c[$0, default: 0] += 1 }
            return c.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        }
        var out = ["  executable build id \(ownUUID)", "  call stacks: \(samples.count) sample(s) in \(stalls.filter { !$0.isEmpty }.count) stretch(es); counts are samples (about 10 ms each)"]
        out.append("  innermost frames:")
        for (f, n) in counted(samples.compactMap(\.first)).prefix(top) { out.append("    \(n)× \(f)") }
        let own = ownImage
        let ownFrames = samples.compactMap { s in s.first { $0.hasPrefix(own + " ") } }
        if !ownFrames.isEmpty {
            out.append("  innermost frames of the app's own code:")
            for (f, n) in counted(ownFrames).prefix(top) { out.append("    \(n)× \(f)") }
        }
        let work = samples.map(Self.work)
        let inclusive = counted(work.flatMap { Array(Set($0.map(Self.function))) })
        out.append("  frames on the stack most often, by function (the run loop and event scaffolding left out):")
        if inclusive.isEmpty { out.append("    none (only scaffolding sampled: the main thread was waiting)") }
        for (f, n) in inclusive.prefix(frequent) { out.append("    \(n)× \(f)") }
        let leafPaths = counted(work.filter { !$0.isEmpty }.map { $0.prefix(pathLength).map(Self.function).joined(separator: " < ") })
        if !leafPaths.isEmpty {
            out.append("  innermost paths most often (\(pathLength) frames, innermost first):")
            for (f, n) in leafPaths.prefix(paths) { out.append("    \(n)× \(f)") }
        }
        return out
    }
}
