import Foundation
import Testing
@testable import App

/// Records how many sends have returned, so a test can tell whether `send` suspended.
private actor SendCount {
    private(set) var value = 0
    func increment() { value += 1 }
}

@Suite("Audio input buffer")
struct AudioInputBufferTests {
    /// File mode relies on `send` suspending at capacity so reads cannot outrun the
    /// consumer, which is what keeps memory bounded on long files.
    @Test func boundedSendSuspendsAtCapacityUntilConsumed() async {
        let buffer = AudioInputBuffer<Int>(capacity: 2)
        let sent = SendCount()
        let producer = Task {
            for i in 0..<3 {
                await buffer.send(i)
                await sent.increment()
            }
        }
        // Give the producer ample time to fill the buffer and park on the third send.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await sent.value == 2)

        #expect(await buffer.next() == 0)
        await producer.value
        #expect(await sent.value == 3)
        #expect(await buffer.next() == 1)
        #expect(await buffer.next() == 2)
    }

    /// Live capture must never block the resampler, so an unbounded buffer accepts
    /// every send without a consumer.
    @Test func unboundedSendNeverSuspends() async {
        let buffer = AudioInputBuffer<Int>(capacity: nil)
        for i in 0..<100 { await buffer.send(i) }
        await buffer.finish()
        var received: [Int] = []
        for await i in buffer { received.append(i) }
        #expect(received == Array(0..<100))
    }

    /// Everything sent before finish() still reaches the consumer, so the tail of a
    /// file is transcribed rather than dropped at EOF.
    @Test func finishDeliversQueuedItemsThenEnds() async {
        let buffer = AudioInputBuffer<Int>(capacity: 4)
        await buffer.send(1)
        await buffer.send(2)
        await buffer.finish()
        await buffer.send(3)
        var received: [Int] = []
        for await i in buffer { received.append(i) }
        #expect(received == [1, 2])
    }

    /// A consumer parked on an empty buffer wakes with the end of the sequence.
    @Test func finishWakesAWaitingConsumer() async {
        let buffer = AudioInputBuffer<Int>(capacity: 1)
        let consumer = Task { await buffer.next() }
        try? await Task.sleep(for: .milliseconds(50))
        await buffer.finish()
        #expect(await consumer.value == nil)
    }

    /// `send` tells whether its item can still reach the consumer: taken at once,
    /// queued, or let in by a take, but not dropped by `finish()` before or during the
    /// wait. `--record-audio` records only the items that return true.
    @Test func sendReportsWhetherTheItemReachesTheConsumer() async {
        let buffer = AudioInputBuffer<Int>(capacity: 1)
        let consumer = Task { await buffer.next() }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await buffer.send(0))
        #expect(await consumer.value == 0)

        #expect(await buffer.send(1))
        let admitted = Task { await buffer.send(2) }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await buffer.next() == 1)
        #expect(await admitted.value)

        let dropped = Task { await buffer.send(3) }
        try? await Task.sleep(for: .milliseconds(50))
        await buffer.finish()
        #expect(await dropped.value == false)
        #expect(await buffer.send(4) == false)
        #expect(await buffer.next() == 2)
        #expect(await buffer.next() == nil)
    }
}
