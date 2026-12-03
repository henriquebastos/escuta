import Foundation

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
