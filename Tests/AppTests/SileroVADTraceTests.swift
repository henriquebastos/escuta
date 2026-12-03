import Testing
@testable import App

struct SileroVADTraceTests {
    /// The mean is over every sample of the frame, zeros included.
    @Test func rmsOfKnownFrame() {
        let frame = [Float](repeating: 0, count: 510) + [0.3, 0.4]
        #expect(vadTraceFields(start: 0, probability: 0, frame: frame) == "start=0.000 p=0.000 rms=0.02210")
        #expect(vadTraceFields(start: 0, probability: 0, frame: [0.3, 0.4]) == "start=0.000 p=0.000 rms=0.35355")
    }

    @Test func fullScaleSquareWaveIsOne() {
        let frame = (0..<512).map { $0.isMultiple(of: 2) ? Float(1) : Float(-1) }
        #expect(vadTraceFields(start: 1.024, probability: 0.97, frame: frame) == "start=1.024 p=0.970 rms=1.00000")
    }

    @Test func silenceAndEmptyFrameAreZero() {
        #expect(vadTraceFields(start: 0.032, probability: 0.012, frame: [Float](repeating: 0, count: 512)) == "start=0.032 p=0.012 rms=0.00000")
        #expect(vadTraceFields(start: 0.064, probability: 0.5, frame: []) == "start=0.064 p=0.500 rms=0.00000")
    }

    /// Readers that parse `start=` and `p=` must see them first and unchanged.
    @Test func olderFieldsKeepTheirOrderAndFormat() {
        let line = vadTraceFields(start: 12.3456, probability: 0.61849, frame: [0.1, -0.1])
        #expect(line.hasPrefix(String(format: "start=%.3f p=%.3f ", 12.3456, 0.61849)))
        #expect(line == "start=12.346 p=0.618 rms=0.10000")
    }
}
