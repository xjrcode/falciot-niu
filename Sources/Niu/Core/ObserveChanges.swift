import Foundation
import Observation

/// Calls `changed` with what `read` returns, now (unless `now` is false) and again after each change of what it read:
/// in a main-actor task after the change, with the newest value, several changes before it runs reported once. Stops when
/// `read` returns nil (its object is gone). What `$property.sink` did for an `ObservableObject`.
@MainActor
func observeChanges<T>(_ read: @escaping @MainActor @Sendable () -> T?, now: Bool = true,
                       changed: @escaping @MainActor @Sendable (T) -> Void) {
    let value = withObservationTracking { read() } onChange: {
        Task { @MainActor in observeChanges(read, changed: changed) }
    }
    if now, let value { changed(value) }
}
