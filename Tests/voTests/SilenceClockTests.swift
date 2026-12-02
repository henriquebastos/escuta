import Testing
@testable import vo

@Suite("Speaker silence clock")
struct SilenceClockTests {
    private let rate = 48000.0

    @Test func noSilenceWhileRealBuffersKeepComing() {
        var clock = SilenceClock(start: 100, idle: 0.25, margin: 0.1)
        clock.delivered(hostTime: 100, seconds: 0.01, now: 100.02)
        let none = clock.silence(now: 100.2, sampleRate: rate)
        #expect(none == nil)
        clock.delivered(hostTime: 100.01, seconds: 0.01, now: 100.25)
        let stillNone = clock.silence(now: 100.45, sampleRate: rate)
        #expect(stillNone == nil)
    }

    @Test func silenceStartsWhereTheAudioEndedAndStaysBehindNow() throws {
        var clock = SilenceClock(start: 100, idle: 0.25, margin: 0.1)
        clock.delivered(hostTime: 100, seconds: 0.5, now: 100.52)
        let next = clock.silence(now: 100.8, sampleRate: rate)
        let silence = try #require(next)
        #expect(silence.hostTime == 100.5)
        #expect(abs(silence.frames - Int(0.2 * rate)) <= 1)
        #expect(clock.deliveredEnd <= 100.7)
    }

    @Test func consecutiveSilenceIsContiguousAndDoesNotDrift() throws {
        var clock = SilenceClock(start: 0, idle: 0.25, margin: 0.1)
        var end = 0.0
        var frames = 0
        // Ticks a little off the frame grid, as a dispatch timer fires.
        for tick in 3...200 {
            let now = Double(tick) * 0.1 + 0.000_013 * Double(tick % 7)
            if let silence = clock.silence(now: now, sampleRate: rate) {
                #expect(abs(silence.hostTime - end) < 1e-9)
                end = silence.hostTime + Double(silence.frames) / rate
                frames += silence.frames
            }
        }
        #expect(abs(Double(frames) / rate - end) < 1e-9)
        #expect(clock.deliveredEnd == end)
        #expect(end > 19.8 && end <= 19.9 + 0.000_013 * 6)
    }

    @Test func aSourceThatNeverPlayedGetsSilenceFromTheStart() throws {
        var clock = SilenceClock(start: 50, idle: 0.25, margin: 0.1)
        let none = clock.silence(now: 50.2, sampleRate: rate)
        #expect(none == nil)
        let next = clock.silence(now: 50.3, sampleRate: rate)
        let silence = try #require(next)
        #expect(silence.hostTime == 50)
        #expect(abs(silence.frames - Int(0.2 * rate)) <= 1)
    }

    @Test func realAudioAfterSilenceStartsAfterIt() throws {
        var clock = SilenceClock(start: 0, idle: 0.25, margin: 0.1)
        let first = clock.silence(now: 1.0, sampleRate: rate)
        #expect(first != nil)
        // A buffer whose host time is up to the margin in the past still follows the silence.
        let overlap = clock.delivered(hostTime: 0.95, seconds: 0.01, now: 1.0)
        #expect(overlap == 0)
        let none = clock.silence(now: 1.1, sampleRate: rate)
        #expect(none == nil)
    }

    @Test func aBufferOlderThanTheMarginReportsItsOverlap() throws {
        var clock = SilenceClock(start: 0, idle: 0.25, margin: 0.1)
        let first = clock.silence(now: 1.0, sampleRate: rate)
        #expect(first != nil)
        let overlap = clock.delivered(hostTime: 0.85, seconds: 0.01, now: 1.0)
        #expect(abs(overlap - 0.05) < 1e-6)
    }
}
