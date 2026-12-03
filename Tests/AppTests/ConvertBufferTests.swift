import AVFoundation
import Testing
@testable import App

@Suite("Buffer conversion to the engine format")
struct ConvertBufferTests {
    private let mono16k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    private func stereo(rate: Double, left: Float, right: Float, frames: AVAudioFrameCount = 4800) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) {
            buffer.floatChannelData![0][i] = left
            buffer.floatChannelData![1][i] = right
        }
        return buffer
    }

    private func meanAbs(_ buffer: AVAudioPCMBuffer) -> Float {
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        // Skips the resampler's filter warm-up at the start of the buffer.
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: n).dropFirst(n / 4)
        return samples.reduce(0) { $0 + abs($1) } / Float(samples.count)
    }

    // A speaker tap is stereo, and audio panned to one side must not be lost in the mono
    // engine input.
    @Test(arguments: [16000.0, 48000.0])
    func stereoAudioInOneChannelReachesTheMonoInput(rate: Double) throws {
        let leftOnly = try #require(convertBuffer(stereo(rate: rate, left: 0.5, right: 0), to: mono16k))
        let rightOnly = try #require(convertBuffer(stereo(rate: rate, left: 0, right: 0.5), to: mono16k))
        #expect(meanAbs(leftOnly) > 0.1)
        #expect(meanAbs(rightOnly) > 0.1)
        #expect(abs(meanAbs(leftOnly) - meanAbs(rightOnly)) < 0.01)
    }

    @Test(arguments: [16000.0, 48000.0])
    func centredStereoKeepsItsLevel(rate: Double) throws {
        let centred = try #require(convertBuffer(stereo(rate: rate, left: 0.5, right: 0.5), to: mono16k))
        #expect(meanAbs(centred) > 0.3)
    }
}
