import AVFoundation
import Testing
@testable import App

@Suite("Speaker silence clock")
struct SilenceClockTests {
    private let rate = 48000.0

    @Test func noSilenceWhileRealBuffersKeepComing() {
        var clock = SilenceClock(start: 100, idle: 0.25, margin: 0.1)
        clock.admit(hostTime: 100, frames: 480, sampleRate: rate, now: 100.02)
        let none = clock.silence(now: 100.2, sampleRate: rate)
        #expect(none == nil)
        clock.admit(hostTime: 100.01, frames: 480, sampleRate: rate, now: 100.25)
        let stillNone = clock.silence(now: 100.45, sampleRate: rate)
        #expect(stillNone == nil)
    }

    @Test func silenceStartsWhereTheAudioEndedAndStaysBehindNow() throws {
        var clock = SilenceClock(start: 100, idle: 0.25, margin: 0.1)
        clock.admit(hostTime: 100, frames: 24000, sampleRate: rate, now: 100.52)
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
        let admission = clock.admit(hostTime: 0.95, frames: 480, sampleRate: rate, now: 1.0)
        #expect(admission == .init(dropFrames: 0, hostTime: 0.95))
        let none = clock.silence(now: 1.1, sampleRate: rate)
        #expect(none == nil)
    }

    @Test func aBufferOlderThanTheMarginLosesTheFramesTheSilenceCovered() throws {
        var clock = SilenceClock(start: 0, idle: 0.25, margin: 0.1)
        let first = clock.silence(now: 1.0, sampleRate: rate)
        #expect(first?.frames == 43200)
        let next = clock.admit(hostTime: 0.85, frames: 4800, sampleRate: rate, now: 1.0)
        let admission = try #require(next)
        #expect(admission.dropFrames == 2400)
        #expect(admission.hostTime == 0.9)
        #expect(abs(clock.deliveredEnd - 0.95) < 1e-9)
    }

    @Test func aBufferInsideTheSilenceIsDropped() {
        var clock = SilenceClock(start: 0, idle: 0.25, margin: 0.1)
        _ = clock.silence(now: 1.0, sampleRate: rate)
        let admission = clock.admit(hostTime: 0.8, frames: 480, sampleRate: rate, now: 1.0)
        #expect(admission == nil)
        #expect(abs(clock.deliveredEnd - 0.9) < 1e-9)
    }

    @Test func anOverlapOfTwoRealBuffersIsLeftToTheResampler() {
        var clock = SilenceClock(start: 0, idle: 0.25, margin: 0.1)
        clock.admit(hostTime: 0, frames: 4800, sampleRate: rate, now: 0.1)
        let admission = clock.admit(hostTime: 0.05, frames: 4800, sampleRate: rate, now: 0.2)
        #expect(admission == .init(dropFrames: 0, hostTime: 0.05))
    }

    /// Feeds the capture's buffers through the resampler's rule (a buffer before the fed
    /// end moves to it, a gap is filled) and checks that the fed timeline stays on host
    /// time after an overlap. Before the overlap was dropped, the late buffer moved the
    /// fed end 0.05 s ahead of host time, and every later buffer stayed that much late.
    @Test func afterAnOverlapTheTimelineStaysContiguousAndOnHostTime() throws {
        var clock = SilenceClock(start: 0, idle: 0.25, margin: 0.1)
        var fedEnd = 0.0
        var shifts: [Double] = []
        func feed(_ hostTime: Double, _ frames: Int) {
            let h = max(hostTime, fedEnd)
            shifts.append(h - hostTime)
            fedEnd = h + Double(frames) / rate
        }
        func real(_ hostTime: Double, _ frames: Int, now: Double) {
            guard let a = clock.admit(hostTime: hostTime, frames: frames, sampleRate: rate, now: now) else { return }
            feed(a.hostTime, frames - a.dropFrames)
        }
        func tick(_ now: Double) {
            if let s = clock.silence(now: now, sampleRate: rate) { feed(s.hostTime, s.frames) }
        }

        real(0, 24000, now: 0.5)
        tick(1.0)
        real(0.85, 4800, now: 1.0)
        #expect(abs(fedEnd - 0.95) < 1e-9)
        tick(1.3)
        tick(1.6)
        real(1.55, 4800, now: 1.6)
        tick(2.0)
        tick(2.4)
        real(2.5, 4800, now: 2.6)
        #expect(abs(fedEnd - 2.6) < 1e-9)
        #expect(abs(fedEnd - clock.deliveredEnd) < 1e-9)
        #expect(shifts.allSatisfy { abs($0) < 1e-9 })
    }

    @Test func longSilenceIsSplitIntoOneSecondBuffers() {
        let chunks = silenceChunks(frames: 120_000, sampleRate: rate)
        #expect(chunks.map(\.offset) == [0, 48000, 96000])
        #expect(chunks.map(\.frames) == [48000, 48000, 24000])
        #expect(silenceChunks(frames: 4800, sampleRate: rate).map(\.frames) == [4800])
        #expect(silenceChunks(frames: 0, sampleRate: rate).isEmpty)
    }

    @Test func droppingLeadingFramesKeepsTheRestOfEveryChannel() throws {
        let planar = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false))
        let interleaved = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true))
        for format in [planar, interleaved] {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 10))
            buffer.frameLength = 10
            let lists = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            for (b, list) in lists.enumerated() {
                let values = list.mData!.assumingMemoryBound(to: Float.self)
                for i in 0..<(Int(list.mDataByteSize) / 4) { values[i] = Float(b * 1000 + i) }
            }
            let rest = try #require(buffer.droppingLeadingFrames(4))
            #expect(rest.frameLength == 6)
            let samplesPerFrame = format.isInterleaved ? 2 : 1
            for (b, list) in UnsafeMutableAudioBufferListPointer(rest.mutableAudioBufferList).enumerated() {
                let values = list.mData!.assumingMemoryBound(to: Float.self)
                for i in 0..<(6 * samplesPerFrame) {
                    #expect(values[i] == Float(b * 1000 + 4 * samplesPerFrame + i))
                }
            }
            #expect(buffer.droppingLeadingFrames(10) == nil)
        }
    }
}
