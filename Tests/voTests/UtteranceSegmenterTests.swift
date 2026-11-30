import Foundation
import Testing
@testable import vo

/// Samples whose value is their absolute index, so an utterance's samples prove which
/// stretch of the input it carries.
private func ramp(_ range: Range<Int>) -> [Float] {
    range.map(Float.init)
}

/// Detector that returns a scripted boundary for the n-th frame (0-based) and records
/// the size of every frame it was shown.
private final class ScriptedDetector {
    var script: [Int: SpeechBoundary]
    private(set) var frameSizes: [Int] = []

    init(_ script: [Int: SpeechBoundary] = [:]) {
        self.script = script
    }

    func detect(_ frame: [Float]) -> SpeechBoundary? {
        defer { frameSizes.append(frame.count) }
        return script[frameSizes.count]
    }
}

/// Feed `total` ramp samples in chunks of `chunkSize`, then finish.
private func segment(
    total: Int,
    chunkSize: Int,
    detector: ScriptedDetector,
    settings: UtteranceSegmenter.Settings = .init()
) async -> [Utterance] {
    var segmenter = UtteranceSegmenter(settings: settings)
    var utterances: [Utterance] = []
    var offset = 0
    while offset < total {
        let end = min(offset + chunkSize, total)
        utterances += await segmenter.append(ramp(offset..<end)) { detector.detect($0) }
        offset = end
    }
    utterances += await segmenter.finish { detector.detect($0) }
    return utterances
}

@Suite("UtteranceSegmenter")
struct UtteranceSegmenterTests {
    /// Whatever the chunk size, the detector sees whole 4096-sample frames, and only the
    /// last one at end of input may be short.
    @Test(arguments: [1, 1000, 3000, 4095, 4097, 10000])
    func reframesAnyChunkSizeToDetectorFrames(chunkSize: Int) async {
        let detector = ScriptedDetector()
        let total = 4096 * 5 + 1234
        _ = await segment(total: total, chunkSize: chunkSize, detector: detector)
        #expect(detector.frameSizes == [4096, 4096, 4096, 4096, 4096, 1234])
    }

    /// A start and an end boundary cut one utterance with exactly the samples between
    /// them, absolute times in seconds, and the decision point at the end of the frame
    /// that reported the end.
    @Test(arguments: [777, 4096, 5000])
    func cutsUtteranceBetweenBoundaries(chunkSize: Int) async throws {
        let detector = ScriptedDetector([
            2: .start(sample: 2 * 4096 - 1600),
            6: .end(sample: 5 * 4096 + 1600),
        ])
        let utterances = await segment(total: 4096 * 8, chunkSize: chunkSize, detector: detector)
        try #require(utterances.count == 1)
        let u = utterances[0]
        #expect(u.cut == .silence)
        #expect(u.startSample == 2 * 4096 - 1600)
        #expect(u.endSample == 5 * 4096 + 1600)
        #expect(u.samples == ramp(u.startSample..<u.endSample))
        #expect(u.decidedAtSample == 7 * 4096)
        #expect(u.start == Double(2 * 4096 - 1600) / 16000)
        #expect(u.end == Double(5 * 4096 + 1600) / 16000)
        #expect(u.decidedAt == Double(7 * 4096) / 16000)
    }

    /// A start boundary that points further back than the pre-roll keeps is clamped to
    /// the oldest retained sample instead of reading audio that is gone.
    @Test func startBeyondPreRollIsClamped() async throws {
        let detector = ScriptedDetector([
            10: .start(sample: 0),
            12: .end(sample: 12 * 4096),
        ])
        let utterances = await segment(total: 4096 * 14, chunkSize: 4096, detector: detector)
        try #require(utterances.count == 1)
        let oldestRetained = 10 * 4096 - 8000
        #expect(utterances[0].startSample == oldestRetained)
        #expect(utterances[0].samples == ramp(oldestRetained..<(12 * 4096)))
    }

    /// Speech still open when the input ends is flushed as a final utterance that runs
    /// to the last sample, including a partial last frame.
    @Test(arguments: [1000, 4096, 6000])
    func flushesOpenSpeechAtEndOfInput(chunkSize: Int) async throws {
        let detector = ScriptedDetector([1: .start(sample: 4096 - 1600)])
        let total = 4096 * 3 + 1000
        let utterances = await segment(total: total, chunkSize: chunkSize, detector: detector)
        try #require(utterances.count == 1)
        let u = utterances[0]
        #expect(u.cut == .endOfInput)
        #expect(u.startSample == 4096 - 1600)
        #expect(u.endSample == total)
        #expect(u.decidedAtSample == total)
        #expect(u.samples == ramp(u.startSample..<total))
    }

    /// A start boundary inside the partial last frame still opens an utterance, which
    /// the end of input then closes.
    @Test func partialFinalFrameReachesTheDetector() async throws {
        let total = 4096 * 2 + 1500
        let detector = ScriptedDetector([2: .start(sample: 4096 * 2)])
        let utterances = await segment(total: total, chunkSize: 2500, detector: detector)
        #expect(detector.frameSizes.last == 1500)
        try #require(utterances.count == 1)
        #expect(utterances[0].startSample == 4096 * 2)
        #expect(utterances[0].endSample == total)
        #expect(utterances[0].samples.count == 1500)
    }

    /// Speech longer than the maximum is cut at exactly the maximum, and the next
    /// utterance starts where the previous one ended, so no audio is lost or repeated.
    @Test(arguments: [999, 4096])
    func forcesCutAtMaxLength(chunkSize: Int) async throws {
        var settings = UtteranceSegmenter.Settings()
        settings.maxUtteranceSeconds = 1.0
        let detector = ScriptedDetector([0: .start(sample: 0)])
        let total = 4096 * 10 + 100
        let utterances = await segment(total: total, chunkSize: chunkSize, detector: detector, settings: settings)
        #expect(utterances.map(\.cut) == [.maxLength, .maxLength, .endOfInput])
        #expect(utterances.map(\.startSample) == [0, 16000, 32000])
        #expect(utterances.map(\.endSample) == [16000, 32000, total])
        for u in utterances {
            #expect(u.samples == ramp(u.startSample..<u.endSample))
        }
        // Each cut is decided at the first frame boundary past the maximum.
        #expect(utterances[0].decidedAtSample == 4096 * 4)
        #expect(utterances[1].decidedAtSample == 4096 * 8)
    }

    /// The default maximum is 14 s, inside Parakeet's 15 s encoder window.
    @Test func defaultMaxLengthIsFourteenSeconds() async throws {
        let detector = ScriptedDetector([0: .start(sample: 0)])
        let utterances = await segment(total: 16000 * 15, chunkSize: 16000, detector: detector)
        #expect(utterances.first?.cut == .maxLength)
        #expect(utterances.first?.endSample == 16000 * 14)
    }

    /// An end boundary that arrives after a forced cut closes the continuation
    /// utterance, which starts at the cut.
    @Test func endAfterForcedCutClosesTheContinuation() async throws {
        var settings = UtteranceSegmenter.Settings()
        settings.maxUtteranceSeconds = 1.0
        let detector = ScriptedDetector([
            0: .start(sample: 0),
            5: .end(sample: 5 * 4096),
        ])
        let utterances = await segment(total: 4096 * 7, chunkSize: 4096, detector: detector, settings: settings)
        #expect(utterances.map(\.cut) == [.maxLength, .silence])
        #expect(utterances.map(\.startSample) == [0, 16000])
        #expect(utterances.map(\.endSample) == [16000, 5 * 4096])
    }

    /// An end with nothing open and a second start while open are ignored, and two
    /// utterances in a row keep their own samples.
    @Test func ignoresUnpairedBoundaries() async throws {
        let detector = ScriptedDetector([
            0: .end(sample: 100),
            1: .start(sample: 4096),
            2: .start(sample: 2 * 4096),
            3: .end(sample: 3 * 4096),
            5: .start(sample: 5 * 4096 - 1600),
            7: .end(sample: 7 * 4096),
        ])
        let utterances = await segment(total: 4096 * 9, chunkSize: 3333, detector: detector)
        #expect(utterances.map(\.startSample) == [4096, 5 * 4096 - 1600])
        #expect(utterances.map(\.endSample) == [3 * 4096, 7 * 4096])
        for u in utterances {
            #expect(u.samples == ramp(u.startSample..<u.endSample))
        }
    }

    /// An end boundary is clamped into the open utterance, so a detector that reports a
    /// position past the received audio cannot read beyond it.
    @Test func endBeyondCursorIsClamped() async throws {
        let detector = ScriptedDetector([
            0: .start(sample: 0),
            1: .end(sample: 99_999),
        ])
        let utterances = await segment(total: 4096 * 3, chunkSize: 4096, detector: detector)
        try #require(utterances.count == 1)
        #expect(utterances[0].endSample == 2 * 4096)
    }
}
