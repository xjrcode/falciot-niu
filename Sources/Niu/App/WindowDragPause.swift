import AppKit

/// While a scroll is going on in the main window, the window is not movable; it is movable again 0.15 s after the last
/// scroll event.
///
/// Why: the window's content reaches under the title bar, so after every frame in which views under it change (the
/// sidebar's list recycling its rows) AppKit works out again which part of the window drags it, walking every view of
/// the sidebar. Measured on screen (window-perf scene, sidebar of about 190 rows, 60 Hz): 6 to 9 frames late of about
/// 90 in each one-second scroll with a movable window, 0 to 3 with a window that is not. Nobody drags a window while
/// scrolling in it, so nothing is lost. Should AppKit stop skipping that work for a window that is not movable, the
/// scroll is as it was before and nothing else changes.
@MainActor
enum WindowDragPause {
    static let delay: TimeInterval = 0.15
    private static var monitor: Any?
    private static var resume: DispatchWorkItem?
    private static weak var paused: NSWindow?

    /// Scroll events of the app's windows reach `scrolled` (only the main window is paused).
    static func install(main: @escaping @MainActor () -> NSWindow?) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            let number = e.windowNumber
            MainActor.assumeIsolated { if let w = main(), w.windowNumber == number { scrolled(in: w) } }
            return e
        }
    }

    /// A scroll event went to `window`.
    static func scrolled(in window: NSWindow) {
        if paused !== window {
            end()
            guard window.isMovable else { return }   // not ours to give back
            window.isMovable = false
            paused = window
        }
        resume?.cancel()
        let item = DispatchWorkItem { MainActor.assumeIsolated { end() } }
        resume = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Whether a window is paused right now (for the checks).
    static var isPaused: Bool { paused != nil }

    private static func end() {
        resume?.cancel(); resume = nil
        paused?.isMovable = true
        paused = nil
    }
}
