import Foundation

/// Runs one piece of async work at a time. A call made while a run is in progress waits for that run and shares its
/// result instead of starting another, so a slow sync can't pile up copies of itself on a slow connection.
@MainActor
final class SingleFlight {
    private var running: Task<Void, any Error>?
    /// Tells a finished run apart from a newer one started after `cancel()`, so it only clears its own slot.
    private var generation = 0

    var isRunning: Bool { running != nil }

    func run(_ work: @escaping @MainActor () async throws -> Void) async throws {
        if let running { return try await running.value }
        generation += 1
        let mine = generation
        let task = Task { @MainActor [weak self] in
            defer { if let self, self.generation == mine { self.running = nil } }
            try await work()
        }
        running = task
        try await task.value
    }

    /// Waits for the run in progress, if any, ignoring how it ended.
    func wait() async {
        if let running { _ = try? await running.value }
    }

    func cancel() {
        running?.cancel()
        running = nil
    }
}
