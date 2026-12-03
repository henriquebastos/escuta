import Foundation
import Synchronization
import Testing
@testable import App

/// What a fake backend does with one call.
private enum FakeCall: Sendable {
    /// Answer every chunk.
    case answer
    /// Answer every chunk once the test opens the gate.
    case gated
    /// Answer one chunk each time the test calls `releaseOne()`.
    case paced
    /// Never answer and never finish.
    case hang
    /// Throw without answering.
    case fail
    /// Keep yielding results for a seq nobody asked for, never answering the batch.
    case strays(Duration)
}

private struct FakeError: Error, LocalizedError {
    var errorDescription: String? { "boom" }
}

/// Everything the worker did, recorded so tests can assert on it.
private final class Recorder: Sendable {
    struct State {
        var calls: [(generation: Int, seqs: [Int])] = []
        var results: [Int: String] = [:]
        var notices: [String] = []
        var generations = 0
        var gateOpen = false
        var released = 0
        var prepares = 0
        var queued = 0
        var dropped = 0
        var resultTimes: [Int: ContinuousClock.Instant] = [:]
        var workerDone = false
        var inFlight: [Int: Int] = [:]
        var maxInFlight = 0
    }

    let state = Mutex(State())
    let clock = ManualClock()

    var calls: [(generation: Int, seqs: [Int])] { state.withLock { $0.calls } }
    var results: [Int: String] { state.withLock { $0.results } }
    var notices: [String] { state.withLock { $0.notices } }
    var gateOpen: Bool { state.withLock { $0.gateOpen } }
    /// Most calls ever open at once on a single backend. An abandoned call on a
    /// replaced backend does not count against its successor.
    var maxInFlight: Int { state.withLock { $0.maxInFlight } }

    var released: Int { state.withLock { $0.released } }
    var prepares: Int { state.withLock { $0.prepares } }
    var queued: Int { state.withLock { $0.queued } }
    var dropped: Int { state.withLock { $0.dropped } }
    var resultTimes: [Int: ContinuousClock.Instant] { state.withLock { $0.resultTimes } }

    func openGate() { state.withLock { $0.gateOpen = true } }
    func releaseOne() { state.withLock { $0.released += 1 } }
}

/// Closes one call's in-flight count exactly once. A finishing call closes it before
/// `finish`, because `AsyncThrowingStream` runs `onTermination` after it has released
/// its lock, so a worker that sees the end of the stream at once can start its next
/// call before the handler of the last one has run, which would read as two calls in
/// flight.
private final class CallSlot: Sendable {
    private let open = Mutex(true)
    private let recorder: Recorder
    private let generation: Int

    init(recorder: Recorder, generation: Int) {
        self.recorder = recorder
        self.generation = generation
    }

    func close() {
        let wasOpen = open.withLock { open in
            defer { open = false }
            return open
        }
        if wasOpen { recorder.state.withLock { $0.inFlight[generation, default: 0] -= 1 } }
    }
}

private struct FakeBackend: TranslationBackend {
    let generation: Int
    let recorder: Recorder
    let script: @Sendable (_ generation: Int, _ seqs: [Int]) -> FakeCall
    let prepareHangs: Bool

    func prepare() async throws {
        recorder.state.withLock { $0.prepares += 1 }
        if prepareHangs {
            // Stops only once the worker cancels it, which it does after giving up.
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
        }
    }

    func translate(_ batch: [TranslationItem]) -> AsyncThrowingStream<TranslationItem, Error> {
        let seqs = batch.map(\.seq)
        let generation = generation
        recorder.state.withLock { s in
            s.calls.append((generation, seqs))
            let open = s.inFlight[generation, default: 0] + 1
            s.inFlight[generation] = open
            s.maxInFlight = max(s.maxInFlight, open)
        }
        let call = script(generation, seqs)
        let recorder = recorder
        let slot = CallSlot(recorder: recorder, generation: generation)
        return AsyncThrowingStream { cont in
            cont.onTermination = { _ in slot.close() }
            Task {
                switch call {
                case .answer:
                    break
                case .gated:
                    while !recorder.gateOpen { try? await Task.sleep(for: .milliseconds(5)) }
                case .paced:
                    for (n, item) in batch.enumerated() {
                        while recorder.released <= n { try? await Task.sleep(for: .milliseconds(1)) }
                        cont.yield(TranslationItem(seq: item.seq, text: "t:\(item.text)"))
                    }
                    slot.close()
                    cont.finish()
                    return
                case .hang:
                    return
                case .fail:
                    slot.close()
                    cont.finish(throwing: FakeError())
                    return
                case .strays(let interval):
                    // This Task is not the one the worker cancels, so it watches for
                    // the stream being torn down instead.
                    while true {
                        if case .terminated = cont.yield(TranslationItem(seq: -1, text: "stray")) { return }
                        try? await Task.sleep(for: interval)
                    }
                }
                for item in batch { cont.yield(TranslationItem(seq: item.seq, text: "t:\(item.text)")) }
                slot.close()
                cont.finish()
            }
        }
    }
}

/// Polls until `condition` holds, failing the test instead of hanging if it never does.
@discardableResult
private func waitUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition not reached in time")
    return false
}

/// Runs a worker with a short stall timeout on the recorder's manual clock, so a stall
/// happens only when the test advances the clock. `feed` pushes chunks and drives the
/// gate and the clock. The worker is awaited after the chunk stream is finished.
private func runWorker(
    maxBatch: Int = 16,
    maxStallAttempts: Int = 2,
    prepareHangs: @escaping @Sendable (_ generation: Int) -> Bool = { _ in false },
    script: @escaping @Sendable (_ generation: Int, _ seqs: [Int]) -> FakeCall,
    feed: (AsyncStream<TranslationItem>.Continuation, Recorder) async -> Void
) async -> Recorder {
    let recorder = Recorder()
    let worker = TranslationWorker(
        makeBackend: {
            let generation = recorder.state.withLock { s in
                defer { s.generations += 1 }
                return s.generations
            }
            return FakeBackend(generation: generation, recorder: recorder, script: script, prepareHangs: prepareHangs(generation))
        },
        onResult: { item in
            recorder.state.withLock { s in
                s.results[item.seq] = item.text
                s.resultTimes[item.seq] = recorder.clock.now
            }
        },
        onNotice: { message in recorder.state.withLock { $0.notices.append(message) } },
        stallTimeout: stallTimeout,
        maxBatch: maxBatch,
        maxStallAttempts: maxStallAttempts,
        clock: recorder.clock,
        probe: { probe in
            recorder.state.withLock { s in
                switch probe {
                case .queued: s.queued += 1
                case .dropped: s.dropped += 1
                }
            }
        }
    )
    let (chunks, cont) = AsyncStream<TranslationItem>.makeStream()
    let task = Task {
        await worker.run(chunks: chunks)
        recorder.state.withLock { $0.workerDone = true }
    }
    await feed(cont, recorder)
    cont.finish()
    // Awaiting task.value directly would hang the whole suite if a regression left
    // the worker stuck behind a fake that never answers.
    if await !waitUntil({ recorder.state.withLock { $0.workerDone } }) {
        task.cancel()
    }
    return recorder
}

/// The stall timeout of every worker test. Only the manual clock reaches it.
private let stallTimeout = Duration.milliseconds(100)

private func item(_ seq: Int) -> TranslationItem {
    TranslationItem(seq: seq, text: "s\(seq)")
}

@Suite("Translation worker")
struct TranslationWorkerTests {
    /// Chunks that arrive while a call is in flight go out together in the next call,
    /// never as overlapping calls.
    @Test func backlogIsSentAsOneBatch() async {
        let recorder = await runWorker(script: { _, seqs in seqs == [0] ? .gated : .answer }) { cont, recorder in
            cont.yield(item(0))
            await waitUntil { recorder.calls.count == 1 }
            for seq in 1...4 { cont.yield(item(seq)) }
            await waitUntil { recorder.queued == 5 }
            #expect(recorder.calls.count == 1)
            recorder.openGate()
            await waitUntil { recorder.results.count == 5 }
        }
        #expect(recorder.maxInFlight == 1)
        #expect(recorder.calls.map(\.seqs) == [[0], [1, 2, 3, 4]])
        #expect(recorder.results == [0: "t:s0", 1: "t:s1", 2: "t:s2", 3: "t:s3", 4: "t:s4"])
        #expect(recorder.notices.isEmpty)
    }

    /// A backlog larger than the cap is split across consecutive calls.
    @Test func batchIsCapped() async {
        let recorder = await runWorker(maxBatch: 2, script: { _, seqs in seqs == [0] ? .gated : .answer }) { cont, recorder in
            cont.yield(item(0))
            await waitUntil { recorder.calls.count == 1 }
            for seq in 1...5 { cont.yield(item(seq)) }
            await waitUntil { recorder.queued == 6 }
            recorder.openGate()
            await waitUntil { recorder.results.count == 6 }
        }
        #expect(recorder.maxInFlight == 1)
        #expect(recorder.calls.map(\.seqs) == [[0], [1, 2], [3, 4], [5]])
    }

    /// A call that stops answering is abandoned, the backend is rebuilt, and the
    /// unanswered chunk is retried on the new backend before the backlog behind it.
    @Test func stallRebuildsBackendAndRetries() async {
        let recorder = await runWorker(script: { generation, _ in generation == 0 ? .hang : .answer }) { cont, recorder in
            cont.yield(item(0))
            await waitUntil { recorder.calls.count == 1 }
            cont.yield(item(1))
            cont.yield(item(2))
            await waitUntil { recorder.queued == 3 }
            recorder.clock.advance(by: stallTimeout)
            await waitUntil { recorder.results.count == 3 }
        }
        #expect(recorder.maxInFlight == 1)
        #expect(recorder.calls.map(\.generation) == [0, 1, 1])
        #expect(recorder.calls.map(\.seqs) == [[0], [0], [1, 2]])
        #expect(recorder.results == [0: "t:s0", 1: "t:s1", 2: "t:s2"])
        #expect(recorder.notices.count == 1)
    }

    /// A backend whose warm-up never finishes is never translated on, so no translate
    /// call overlaps the warm-up still running inside it.
    @Test func backendWithStuckWarmUpIsReplaced() async {
        let recorder = await runWorker(prepareHangs: { $0 == 0 }, script: { _, _ in .answer }) { cont, recorder in
            cont.yield(item(0))
            await waitUntil { recorder.prepares == 1 }
            recorder.clock.advance(by: stallTimeout)
            await waitUntil { recorder.results.count == 1 }
        }
        #expect(recorder.maxInFlight == 1)
        #expect(recorder.calls.map(\.generation) == [1])
        #expect(recorder.results == [0: "t:s0"])
        #expect(recorder.notices.count == 1)
    }

    /// Results that answer no pending chunk are not progress, so a backend that only
    /// emits those is still treated as stalled and replaced.
    @Test func strayResultsDoNotHoldOffTheStall() async {
        let recorder = await runWorker(script: { generation, _ in generation == 0 ? .strays(.milliseconds(5)) : .answer }) { cont, recorder in
            cont.yield(item(0))
            await waitUntil { recorder.calls.count == 1 }
            // A stray that moved the deadline after the first step would put it past
            // the second one, and the worker drops one before the second step.
            recorder.clock.advance(by: stallTimeout * 0.6)
            let seen = recorder.dropped
            await waitUntil { recorder.dropped > seen }
            recorder.clock.advance(by: stallTimeout * 0.6)
            await waitUntil { recorder.results.count == 1 }
        }
        #expect(recorder.maxInFlight == 1)
        #expect(recorder.calls.map(\.generation) == [0, 1])
        #expect(recorder.results == [0: "t:s0"])
        #expect(recorder.notices.count == 1)
    }

    /// A chunk that wedges every fresh backend is failed on its own, so the chunks
    /// behind it still get translated instead of waiting forever.
    @Test func chunkThatKeepsStallingIsFailedAlone() async {
        let recorder = await runWorker(script: { _, seqs in seqs.contains(0) ? .hang : .answer }) { cont, recorder in
            cont.yield(item(0))
            cont.yield(item(1))
            // Each step stalls a new call that holds chunk 0, until it is given up on.
            // A call without chunk 0 answers, and the clock does not move under it.
            var stalledCalls = 0
            await waitUntil {
                if recorder.results.count == 2 { return true }
                let calls = recorder.calls
                if calls.count > stalledCalls, calls.last?.seqs.contains(0) == true {
                    stalledCalls = calls.count
                    recorder.clock.advance(by: stallTimeout)
                }
                return false
            }
        }
        #expect(recorder.maxInFlight == 1)
        #expect(recorder.results[0]?.hasPrefix("[translation failed:") == true)
        #expect(recorder.results[1] == "t:s1")
    }

    /// A batch slower than the stall timeout overall is not a stall as long as each
    /// result arrives within it.
    @Test func slowButAnsweringBatchIsNotAStall() async {
        let gap = stallTimeout * 0.3
        let recorder = await runWorker(script: { _, seqs in seqs == [0] ? .gated : .paced }) { cont, recorder in
            cont.yield(item(0))
            await waitUntil { recorder.calls.count == 1 }
            for seq in 1...5 { cont.yield(item(seq)) }
            await waitUntil { recorder.queued == 6 }
            recorder.openGate()
            await waitUntil { recorder.calls.count == 2 }
            for n in 1...5 {
                recorder.clock.advance(by: gap)
                recorder.releaseOne()
                await waitUntil { recorder.results.count == 1 + n }
            }
        }
        #expect(recorder.maxInFlight == 1)
        #expect(recorder.calls.map(\.seqs) == [[0], [1, 2, 3, 4, 5]])
        #expect(recorder.notices.isEmpty)
        // The batch took longer than the timeout, so only the per-result deadline kept
        // it from being a stall.
        let times = recorder.resultTimes
        if let first = times[0], let last = times[5] {
            #expect(last - first > stallTimeout)
        } else {
            Issue.record("missing result times")
        }
    }

    /// An error thrown by a batch is narrowed down by retrying its chunks one by one,
    /// so only the chunk that really fails is marked as failed.
    @Test func batchErrorIsNarrowedToTheFailingChunk() async {
        let recorder = await runWorker(script: { _, seqs in
            if seqs == [0] { return .gated }
            return seqs.contains(2) ? .fail : .answer
        }) { cont, recorder in
            cont.yield(item(0))
            await waitUntil { recorder.calls.count == 1 }
            for seq in 1...3 { cont.yield(item(seq)) }
            await waitUntil { recorder.queued == 4 }
            recorder.openGate()
            await waitUntil { recorder.results.count == 4 }
        }
        #expect(recorder.maxInFlight == 1)
        #expect(recorder.calls.map(\.seqs) == [[0], [1, 2, 3], [1], [2], [3]])
        #expect(recorder.results[1] == "t:s1")
        #expect(recorder.results[2] == "[translation failed: boom]")
        #expect(recorder.results[3] == "t:s3")
    }
}
