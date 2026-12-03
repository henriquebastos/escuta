import Foundation
import Synchronization
@testable import App

/// Run `operation`, returning nil when it has not finished within `seconds`, so a
/// regression that hangs fails its test instead of stalling the suite. A hung
/// operation is left running.
func withDeadline<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T? {
    let (results, sink) = AsyncStream<Result<T, any Error>?>.makeStream()
    let work = Task {
        do {
            sink.yield(.success(try await operation()))
        } catch {
            sink.yield(.failure(error))
        }
    }
    let timer = Task {
        try? await Task.sleep(for: .seconds(seconds))
        sink.yield(nil)
    }
    var iterator = results.makeAsyncIterator()
    let first = await iterator.next() ?? nil
    timer.cancel()
    guard let first else {
        work.cancel()
        return nil
    }
    return try first.get()
}

/// Set once a session, a consumer or a filter has ended.
final class EndFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// A `DeadlineClock` that moves only when the test calls `advance(by:)`, so a deadline
/// is reached because the test says so and never because the machine is slow. A
/// cancelled sleeper ends at once, so a test cannot hang on it.
final class ManualClock: DeadlineClock {
    private struct Sleeper {
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: ContinuousClock.Instant = .now
        var sleepers: [UUID: Sleeper] = [:]
        var cancelled: Set<UUID> = []
    }

    private let state = Mutex(State())

    var now: ContinuousClock.Instant { state.withLock { $0.now } }

    /// The deadlines of the sleepers still waiting, earliest first.
    var pendingDeadlines: [ContinuousClock.Instant] {
        state.withLock { $0.sleepers.values.map(\.deadline).sorted() }
    }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = state.withLock { s in
                    if s.cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if deadline <= s.now { return .success(()) }
                    s.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            let sleeper: Sleeper? = state.withLock { s in
                if let sleeper = s.sleepers.removeValue(forKey: id) { return sleeper }
                s.cancelled.insert(id)
                return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Move the clock forward and wake every sleeper whose deadline it reached.
    func advance(by duration: Duration) {
        let due: [Sleeper] = state.withLock { s in
            s.now += duration
            let now = s.now
            let ids = s.sleepers.filter { $0.value.deadline <= now }.map(\.key)
            return ids.compactMap { s.sleepers.removeValue(forKey: $0) }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Wait until some task sleeps on this clock, so a test advances it only once the
    /// deadline exists.
    func waitForSleeper() async {
        while pendingDeadlines.isEmpty, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}
