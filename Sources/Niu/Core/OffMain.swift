import Foundation

/// Runs synchronous CPU or file work off the main actor, on the global concurrent executor, as part of the caller's
/// task: its priority, and its cancellation for anything inside that checks `Task.isCancelled` (none does today).
/// Replaces `await Task.detached(priority: .userInitiated) { … }.value`, which started an unrelated task; the work
/// runs on the same pool of threads as before.
///
/// That pool is Swift's cooperative pool: one thread per core, shared by every `@concurrent` function (MCP requests,
/// the JSON view's layout, exports). Work that waits — for a child process, a semaphore, a polling loop — must not
/// run here, or it holds one of those threads for as long as it waits: use `onBlockingThread`.
@concurrent nonisolated func offMain<T: Sendable>(_ work: @Sendable () throws -> T) async rethrows -> T {
    try work()
}

/// Runs work that blocks its thread while it waits (a backup tool run to its end, `ssh -G`, a tool's `--version`) on
/// a thread of GCD's global queue, outside Swift's cooperative pool (see `offMain`), and returns its result to the
/// caller's actor. Cancelling the caller does not stop `work`: it has its own way out (`BackupCounters.cancel`, a
/// timeout of its own).
nonisolated func onBlockingThread<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async { cont.resume(with: Result(catching: work)) }
    }
}

/// `onBlockingThread` for work that does not throw.
nonisolated func onBlockingThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: work()) }
    }
}
