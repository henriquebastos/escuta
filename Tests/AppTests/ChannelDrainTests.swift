import Foundation
import Testing
@testable import App

/// Inputs a `ChannelDrain` ended, by channel id.
private actor EndedInputs {
    private(set) var ids: [Int] = []
    func append(_ id: Int) { ids.append(id) }
}

/// How late a 200 ms drain timeout may return. A drain that ignored its timeout would
/// wait forever, or 30 s for the stuck input, so the bound only has to stay under that.
/// Other suites block test-pool threads in `posix_spawn`, whose first exec of a freshly
/// written fake engine can take seconds under load, and in one run right after a build
/// that delayed both timeout tests to 2.47 s.
private let drainTimeoutBound = Duration.seconds(10)

@Suite("ChannelDrain")
struct ChannelDrainTests {
    /// Ctrl-C before any channel started (an engine still preparing) has nothing to
    /// wait for.
    @Test func drainWithoutChannelsIsCompleteAtOnce() async {
        let drain = ChannelDrain()
        let started = ContinuousClock.now
        #expect(await drain.drain(timeout: .seconds(5)))
        #expect(ContinuousClock.now - started < .seconds(1))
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
        #expect(await drain.drain(timeout: .seconds(5)))
        #expect(await ended.ids.sorted() == [0, 1])
    }

    /// A channel that never ends cannot hold the drain past its timeout.
    @Test func drainTimesOut() async {
        let drain = ChannelDrain()
        _ = await drain.channelStarted(endInput: {})
        let started = ContinuousClock.now
        #expect(await drain.drain(timeout: .milliseconds(200)) == false)
        let elapsed = ContinuousClock.now - started
        #expect(elapsed >= .milliseconds(200))
        #expect(elapsed < drainTimeoutBound)
    }

    /// An input that cannot end does not stall the timeout either.
    @Test func stuckInputDoesNotStallTheTimeout() async {
        let drain = ChannelDrain()
        _ = await drain.channelStarted(endInput: { try? await Task.sleep(for: .seconds(30)) })
        let started = ContinuousClock.now
        #expect(await drain.drain(timeout: .milliseconds(200)) == false)
        #expect(ContinuousClock.now - started < drainTimeoutBound)
    }

    /// A channel that finishes starting after the drain began has its input ended at
    /// once rather than waiting for a drain that already ran.
    @Test func channelStartedDuringTheDrainEndsItsInputAtOnce() async throws {
        let drain = ChannelDrain()
        #expect(await drain.drain(timeout: .seconds(1)))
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
        #expect(await drain.drain(timeout: .seconds(5)))
    }
}
