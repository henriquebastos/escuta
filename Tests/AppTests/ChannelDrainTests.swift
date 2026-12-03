import Foundation
import Testing
@testable import App

/// Inputs a `ChannelDrain` ended, by channel id.
private actor EndedInputs {
    private(set) var ids: [Int] = []
    func append(_ id: Int) { ids.append(id) }
}

/// The drains time out on a `ManualClock`, so a timeout comes only when a test moves
/// the clock, and a drain that waits wrongly hits the time limit.
@Suite("ChannelDrain", .timeLimit(.minutes(1)))
struct ChannelDrainTests {
    /// Ctrl-C before any channel started (an engine still preparing) has nothing to
    /// wait for.
    @Test func drainWithoutChannelsIsCompleteAtOnce() async {
        let drain = ChannelDrain()
        // The clock never moves, so a drain that waited would hit the time limit.
        #expect(await drain.drain(timeout: .seconds(5), clock: ManualClock()))
    }

    /// The drain ends every registered input and returns once every channel has ended.
    @Test func drainEndsEachInputAndWaitsForEveryChannel() async {
        let drain = ChannelDrain()
        let ended = EndedInputs()
        let mic = await drain.channelStarted(endInput: { await ended.append(0) })
        let speaker = await drain.channelStarted(endInput: { await ended.append(1) })
        // Each channel ends a little after its input does, as an engine finalizing.
        Task {
            while await ended.ids.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
            await drain.channelEnded(mic)
            try? await Task.sleep(for: .milliseconds(50))
            await drain.channelEnded(speaker)
        }
        #expect(await drain.drain(timeout: .seconds(5), clock: ManualClock()))
        #expect(await ended.ids.sorted() == [0, 1])
    }

    /// A channel that never ends cannot hold the drain past its timeout.
    @Test func drainTimesOut() async {
        let drain = ChannelDrain()
        _ = await drain.channelStarted(endInput: {})
        let clock = ManualClock()
        let started = clock.now
        let deadline: ContinuousClock.Instant = started + .milliseconds(200)
        async let drained = drain.drain(timeout: .milliseconds(200), clock: clock)
        await clock.waitForSleeper()
        #expect(clock.pendingDeadlines == [deadline])
        clock.advance(by: .milliseconds(200))
        #expect(await drained == false)
    }

    /// An input that cannot end does not stall the timeout either.
    @Test func stuckInputDoesNotStallTheTimeout() async {
        let drain = ChannelDrain()
        // The input never ends, so a drain that awaited it would hit the time limit.
        _ = await drain.channelStarted(endInput: { try? await Task.sleep(for: .seconds(3600)) })
        let clock = ManualClock()
        async let drained = drain.drain(timeout: .milliseconds(200), clock: clock)
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(200))
        #expect(await drained == false)
    }

    /// A channel that finishes starting after the drain began has its input ended at
    /// once rather than waiting for a drain that already ran.
    @Test func channelStartedDuringTheDrainEndsItsInputAtOnce() async throws {
        let drain = ChannelDrain()
        #expect(await drain.drain(timeout: .seconds(1), clock: ManualClock()))
        let ended = EndedInputs()
        let late = await drain.channelStarted(endInput: { await ended.append(7) })
        let deadline = ContinuousClock.now + .seconds(2)
        while await ended.ids.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await ended.ids == [7])
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            await drain.channelEnded(late)
        }
        #expect(await drain.drain(timeout: .seconds(5), clock: ManualClock()))
    }
}
