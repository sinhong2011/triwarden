import XCTest

@MainActor
final class SingleFlightTests: XCTestCase {
    private struct Boom: Error {}

    /// Calls made while a run is in progress share it instead of starting their own.
    func testOverlappingCallsShareOneRun() async throws {
        let flight = SingleFlight()
        var runs = 0
        let gate = AsyncStream<Void>.makeStream()
        let work: @MainActor () async throws -> Void = {
            runs += 1
            for await _ in gate.stream { break }
        }
        let first = Task { try await flight.run(work) }
        await Task.yield()
        XCTAssertTrue(flight.isRunning)
        let second = Task { try await flight.run(work) }
        let third = Task { try await flight.run(work) }
        await Task.yield()
        gate.continuation.yield()
        try await first.value
        try await second.value
        try await third.value
        XCTAssertEqual(runs, 1)
        XCTAssertFalse(flight.isRunning)
    }

    /// Once a run ends, the next call starts a fresh one.
    func testSequentialCallsEachRun() async throws {
        let flight = SingleFlight()
        var runs = 0
        try await flight.run { runs += 1 }
        try await flight.run { runs += 1 }
        XCTAssertEqual(runs, 2)
    }

    /// Everyone waiting on a failed run sees the error, and the failure doesn't block the next run.
    func testFailureIsSharedAndCleared() async throws {
        let flight = SingleFlight()
        let gate = AsyncStream<Void>.makeStream()
        let failing: @MainActor () async throws -> Void = {
            for await _ in gate.stream { break }
            throw Boom()
        }
        let first = Task { try await flight.run(failing) }
        await Task.yield()
        let second = Task { try await flight.run(failing) }
        await Task.yield()
        gate.continuation.yield()
        do { try await first.value; XCTFail("expected an error") } catch is Boom {}
        do { try await second.value; XCTFail("expected an error") } catch is Boom {}
        XCTAssertFalse(flight.isRunning)
        var ran = false
        try await flight.run { ran = true }
        XCTAssertTrue(ran)
    }

    func testWaitReturnsAfterRunEnds() async throws {
        let flight = SingleFlight()
        var finished = false
        let gate = AsyncStream<Void>.makeStream()
        let run = Task {
            try await flight.run {
                for await _ in gate.stream { break }
                finished = true
            }
        }
        await Task.yield()
        let waiter = Task { await flight.wait(); return finished }
        await Task.yield()
        gate.continuation.yield()
        let sawFinished = await waiter.value
        XCTAssertTrue(sawFinished)
        try await run.value
    }
}
