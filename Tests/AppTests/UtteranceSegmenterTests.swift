import Foundation
import Testing
@testable import App

/// Samples whose value is their absolute index, so an utterance's samples prove which
/// stretch of the input it carries.
private func ramp(_ range: Range<Int>) -> [Float] {
    range.map(Float.init)
}

/// Detector that returns a scripted speech probability for the n-th frame (0-based),
/// 0 past the end of the script, and records the size of every frame it was shown.
private final class ScriptedDetector {
    let script: [Double]
    private(set) var frameSizes: [Int] = []

    init(_ script: [Double] = []) {
        self.script = script
    }

    func detect(_ frame: [Float]) -> Double {
        defer { frameSizes.append(frame.count) }
        return frameSizes.count < script.count ? script[frameSizes.count] : 0
    }
}

/// `count` frames of speech (1) or silence (0), to build scripts.
private func speech(_ count: Int) -> [Double] { Array(repeating: 1, count: count) }
private func silence(_ count: Int) -> [Double] { Array(repeating: 0, count: count) }

/// 100 samples a second in 10-sample frames, so one frame is 0.1 s and the numbers
/// below read as tenths of a second. The pause is 0.5 s (5 frames) until 2 s of
/// speech and shrinks to 0.2 s (2 frames) at 5 s.
private func tenthSettings() -> UtteranceSegmenter.Settings {
    var settings = UtteranceSegmenter.Settings()
    settings.sampleRate = 100
    settings.frameSize = 10
    settings.preRollSeconds = 0.3
    settings.postRollSeconds = 0.1
    settings.maxUtteranceSeconds = 8
    settings.speechThreshold = 0.6
    settings.silenceThreshold = 0.45
    settings.minSilenceSeconds = 0.5
    settings.minSilenceFloorSeconds = 0.2
    settings.silenceDecayStartSeconds = 2
    settings.silenceDecayEndSeconds = 5
    settings.cutLookbackSeconds = 2
    return settings
}

/// Feed `total` ramp samples in chunks of `chunkSize`, then finish.
private func segment(
    total: Int,
    chunkSize: Int,
    detector: ScriptedDetector,
    settings: UtteranceSegmenter.Settings = tenthSettings()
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

/// Feed a whole script, one frame per entry, in chunks of `chunkSize`.
private func segment(
    _ script: [Double],
    chunkSize: Int = 10,
    settings: UtteranceSegmenter.Settings = tenthSettings()
) async -> [Utterance] {
    await segment(
        total: script.count * settings.frameSize, chunkSize: chunkSize,
        detector: ScriptedDetector(script), settings: settings)
}

private func expectRamps(_ utterances: [Utterance]) {
    for u in utterances {
        #expect(u.samples == ramp(u.startSample..<u.endSample))
    }
}

@Suite("UtteranceSegmenter")
struct UtteranceSegmenterTests {
    /// Whatever the chunk size, the detector sees whole 512-sample Silero windows, and
    /// only the last one at end of input may be short.
    @Test(arguments: [1, 300, 511, 513, 5000])
    func reframesAnyChunkSizeToDetectorFrames(chunkSize: Int) async {
        let detector = ScriptedDetector()
        _ = await segment(
            total: 512 * 5 + 123, chunkSize: chunkSize, detector: detector, settings: UtteranceSegmenter.Settings())
        #expect(detector.frameSizes == [512, 512, 512, 512, 512, 123])
    }

    /// Speech opens an utterance with the pre-roll before its first frame, and a pause
    /// of the minimum length closes it at the frame that completes the pause. The
    /// utterance keeps the post-roll of the pause, and the decision point is the end of
    /// that frame.
    @Test(arguments: [7, 10, 33])
    func pauseClosesUtteranceWithPreRoll(chunkSize: Int) async throws {
        let utterances = await segment(silence(10) + speech(10) + silence(8), chunkSize: chunkSize)
        try #require(utterances.count == 1)
        let u = utterances[0]
        #expect(u.cut == .silence)
        #expect(u.startSample == 70)
        #expect(u.endSample == 210)
        #expect(u.decidedAtSample == 250)
        #expect(u.start == 0.7)
        #expect(u.end == 2.1)
        expectRamps(utterances)
    }

    /// The pre-roll cannot reach before the first sample or into the previous utterance.
    @Test func preRollIsClampedToRetainedAudio() async throws {
        var settings = tenthSettings()
        settings.postRollSeconds = 0.4
        let utterances = await segment(silence(1) + speech(5) + silence(5) + speech(5) + silence(6), settings: settings)
        #expect(utterances.map(\.startSample) == [0, 100])
        #expect(utterances.map(\.endSample) == [100, 200])
        expectRamps(utterances)
    }

    /// A breath between the two thresholds neither starts a pause nor ends one, while a
    /// frame at the speech threshold ends it.
    @Test func hysteresisKeepsPauseThroughBreaths() async throws {
        let breath = 0.5
        // The pause runs through two breaths and closes 5 frames after it started.
        let breathy = await segment(speech(5) + silence(2) + [breath, breath] + silence(1) + speech(3))
        #expect(breathy.map(\.cut) == [.silence, .endOfInput])
        #expect(breathy.first?.decidedAtSample == 100)
        #expect(breathy.first?.endSample == 60)
        // A speech frame in the middle restarts the clock, so 4 + 4 frames never close it.
        let spoken = await segment(speech(5) + silence(4) + [0.6] + silence(4) + speech(3))
        #expect(spoken.map(\.cut) == [.endOfInput])
    }

    /// The required pause stays at the minimum until the decay starts, shrinks
    /// linearly, and stays at the floor after the decay ends.
    @Test func requiredSilenceDecaysLinearlyToTheFloor() {
        let settings = tenthSettings()
        #expect(settings.requiredSilenceSeconds(afterSpeech: 0) == 0.5)
        #expect(settings.requiredSilenceSeconds(afterSpeech: 2) == 0.5)
        #expect(abs(settings.requiredSilenceSeconds(afterSpeech: 3.5) - 0.35) < 1e-12)
        #expect(settings.requiredSilenceSeconds(afterSpeech: 5) == 0.2)
        #expect(settings.requiredSilenceSeconds(afterSpeech: 30) == 0.2)
    }

    /// A floor above the minimum, or a decay that ends before it starts, never makes
    /// the required pause longer than the minimum or divide by zero.
    @Test func requiredSilenceToleratesInvertedSettings() {
        var settings = tenthSettings()
        settings.minSilenceFloorSeconds = 1
        #expect(settings.requiredSilenceSeconds(afterSpeech: 9) == 0.5)
        settings = tenthSettings()
        settings.silenceDecayEndSeconds = 1
        #expect(settings.requiredSilenceSeconds(afterSpeech: 1.5) == 0.5)
        #expect(settings.requiredSilenceSeconds(afterSpeech: 2.5) == 0.2)
    }

    /// The same 0.3 s pause that a short utterance talks through ends a long one.
    @Test func decayLetsAShortPauseEndALongUtterance() async throws {
        let short = await segment(speech(10) + silence(3) + speech(10) + silence(5))
        #expect(short.count == 1)
        // After 3.5 s of speech the pause needs 0.35 s, which 4 frames (0.4 s) meet.
        let long = await segment(speech(35) + silence(4) + speech(5) + silence(5))
        #expect(long.map(\.cut) == [.silence, .silence])
        #expect(long.first?.decidedAtSample == 390)
        #expect(long.first?.endSample == 360)
        expectRamps(long)
    }

    /// Past the decay end, a pause of the floor length (2 frames) ends the utterance.
    @Test func floorEndsTheLongestUtterances() async throws {
        let utterances = await segment(speech(60) + silence(2) + speech(5) + silence(5))
        #expect(utterances.map(\.cut) == [.silence, .silence])
        #expect(utterances.first?.endSample == 610)
        #expect(utterances.first?.decidedAtSample == 620)
    }

    /// At the maximum length the cut goes to the middle of the longest pause in the
    /// lookback, not to the limit, and the next utterance starts at the cut, so no
    /// audio is lost or repeated.
    @Test(arguments: [10, 37])
    func forcedCutGoesToTheLongestPauseInTheLookback(chunkSize: Int) async throws {
        // No decay, so none of these pauses ends the utterance: one frame at 6.2 s, two
        // at 6.5 s, and one at 7.4 s.
        var settings = tenthSettings()
        settings.minSilenceFloorSeconds = 0.5
        var script = speech(90)
        script[62] = 0.1
        script[65] = 0.1
        script[66] = 0.2
        script[74] = 0.3
        let utterances = await segment(script, chunkSize: chunkSize, settings: settings)
        #expect(utterances.map(\.cut) == [.maxLength, .endOfInput])
        #expect(utterances.map(\.startSample) == [0, 660])
        #expect(utterances.map(\.endSample) == [660, 900])
        #expect(utterances.first?.decidedAtSample == 800)
        expectRamps(utterances)
    }

    /// Without any pause in the lookback, the cut goes to the middle of the least
    /// speech-like frame, the latest one on a tie.
    @Test func forcedCutFallsBackToTheQuietestFrame() async throws {
        // The pause at 5 s lies before the lookback, and the breaths at 6.1 s and 6.6 s
        // are not pauses.
        var script = speech(85)
        script[50] = 0.1
        script[61] = 0.5
        script[64] = 0.7
        script[66] = 0.5
        let utterances = await segment(script)
        #expect(utterances.map(\.cut) == [.maxLength, .endOfInput])
        #expect(utterances.first?.endSample == 665)
        expectRamps(utterances)
    }

    /// A lookback of zero cuts exactly at the limit, as before, and the continuation
    /// restarts the decay, so it needs the full pause again.
    @Test func zeroLookbackCutsAtTheLimit() async throws {
        var settings = tenthSettings()
        settings.cutLookbackSeconds = 0
        var script = speech(85) + silence(3) + speech(5)
        script[70] = 0
        let utterances = await segment(script, settings: settings)
        #expect(utterances.map(\.cut) == [.maxLength, .endOfInput])
        #expect(utterances.map(\.startSample) == [0, 800])
        expectRamps(utterances)
    }

    /// A pause still running when the limit arrives ends the utterance at the limit,
    /// and the next one waits for speech and gets its pre-roll from the pause.
    @Test func pauseRunningAtTheLimitEndsTheUtterance() async throws {
        let utterances = await segment(speech(79) + silence(4) + speech(5) + silence(5))
        #expect(utterances.map(\.cut) == [.maxLength, .silence])
        #expect(utterances.map(\.startSample) == [0, 800])
        #expect(utterances.map(\.endSample) == [800, 890])
        expectRamps(utterances)
    }

    /// Speech still open when the input ends is flushed as a final utterance that runs
    /// to the last sample, including a partial last frame.
    @Test(arguments: [7, 10, 60])
    func flushesOpenSpeechAtEndOfInput(chunkSize: Int) async throws {
        let detector = ScriptedDetector(silence(5) + speech(10))
        let total = 15 * 10 + 4
        let utterances = await segment(total: total, chunkSize: chunkSize, detector: detector)
        #expect(detector.frameSizes.last == 4)
        try #require(utterances.count == 1)
        let u = utterances[0]
        #expect(u.cut == .endOfInput)
        #expect(u.startSample == 20)
        #expect(u.endSample == total)
        #expect(u.decidedAtSample == total)
        expectRamps(utterances)
    }

    /// Speech in the partial last frame still opens an utterance, which the end of
    /// input then closes, with its pre-roll.
    @Test func partialFinalFrameReachesTheDetector() async throws {
        let detector = ScriptedDetector(silence(5) + speech(1))
        let utterances = await segment(total: 55, chunkSize: 25, detector: detector)
        #expect(detector.frameSizes == [10, 10, 10, 10, 10, 5])
        try #require(utterances.count == 1)
        #expect(utterances[0].startSample == 20)
        #expect(utterances[0].endSample == 55)
        expectRamps(utterances)
    }

    /// Silence alone yields nothing, however long.
    @Test func silenceYieldsNoUtterance() async {
        #expect(await segment(silence(200)).isEmpty)
    }

    /// The default maximum is 14 s, inside Parakeet's 15 s encoder window, and a forced
    /// cut never passes it.
    @Test func defaultMaxLengthIsFourteenSeconds() async throws {
        let settings = UtteranceSegmenter.Settings()
        #expect(settings.maxUtteranceSeconds == 14)
        #expect(settings.frameSize == 512)
        let frames = 16000 * 15 / 512
        let utterances = await segment(
            total: frames * 512, chunkSize: 16000, detector: ScriptedDetector(speech(frames)), settings: settings)
        #expect(utterances.first?.cut == .maxLength)
        #expect((utterances.first?.endSample ?? .max) <= 16000 * 14)
    }
}

@Suite("UtteranceSegmenter openings")
struct UtteranceOpeningTests {
    /// Feed a script frame by frame and keep the openings and the closed utterances.
    private func boundaries(_ script: [Double], settings: UtteranceSegmenter.Settings = tenthSettings()) async -> (openings: [UtteranceOpening], utterances: [Utterance]) {
        let detector = ScriptedDetector(script)
        var segmenter = UtteranceSegmenter(settings: settings)
        var openings: [UtteranceOpening] = []
        var utterances: [Utterance] = []
        let total = script.count * settings.frameSize
        var offset = 0
        while offset < total {
            utterances += await segmenter.append(ramp(offset..<(offset + settings.frameSize))) { detector.detect($0) }
            openings += segmenter.takeOpenings()
            offset += settings.frameSize
        }
        utterances += await segmenter.finish { detector.detect($0) }
        openings += segmenter.takeOpenings()
        #expect(segmenter.takeOpenings().isEmpty)
        return (openings, utterances)
    }

    @Test func anOpeningHasTheStartTheUtteranceWillHave() async {
        let (openings, utterances) = await boundaries(silence(5) + speech(10) + silence(10))
        #expect(openings.count == 1)
        #expect(openings.first?.startSample == utterances.first?.startSample)
        #expect(openings.first?.startSample == 20)
        // Decided at the end of the first speech frame.
        #expect(openings.first?.decidedAtSample == 60)
        #expect(openings.first?.start == 0.2)
    }

    @Test func aForcedCutInSpeechOpensTheNextUtteranceAtTheCut() async {
        var settings = tenthSettings()
        settings.minSilenceFloorSeconds = 0.5
        let (openings, utterances) = await boundaries(speech(90), settings: settings)
        #expect(utterances.map(\.cut) == [.maxLength, .endOfInput])
        #expect(openings.map(\.startSample) == utterances.map(\.startSample))
        // The second opening is decided with the forced cut, not before it.
        #expect(openings[1].decidedAtSample == utterances[0].decidedAtSample)
    }
}
