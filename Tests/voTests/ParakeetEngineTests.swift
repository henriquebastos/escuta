@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import Testing
@testable import vo

private func utterance(startSample: Int, endSample: Int, cut: Utterance.Cut = .silence) -> Utterance {
    Utterance(
        samples: [Float](repeating: 0, count: endSample - startSample),
        startSample: startSample,
        endSample: endSample,
        decidedAtSample: endSample + 8000,
        cut: cut,
        sampleRate: 16000
    )
}

/// Engine-format buffer of `frames` samples of silence.
private func chunk(frames: Int) throws -> PCMChunk {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    memset(buffer.floatChannelData![0], 0, frames * MemoryLayout<Float>.size)
    return PCMChunk(buffer: buffer)
}

/// The event kinds a session yielded, in order.
private enum Kind: Equatable {
    case ready
    case volatile
    case finalized(String)
}

@Suite("Parakeet engine without the model")
struct ParakeetEngineTests {
    /// Parakeet takes 16 kHz mono Float32, the format Silero and Parakeet expect, so
    /// the pipeline's resampler does the conversion.
    @Test func inputFormatIs16kMonoFloat() async throws {
        let engine = ParakeetEngine(hint: nil, options: defaultEngineOptions(.parakeet))
        let format = try await engine.inputFormat()
        #expect(format.sampleRate == 16000)
        #expect(format.channelCount == 1)
        #expect(format.commonFormat == .pcmFormatFloat32)
        #expect(engine.name == "parakeet")
    }

    /// Token timings narrow the segment to the speech inside the utterance, offset to
    /// the input timeline. The text is trimmed and the language is left to the pipeline.
    @Test func tokenTimingsSetTheSegmentSpan() throws {
        let u = utterance(startSample: 16000, endSample: 48000)
        let segment = try #require(transcriptSegment(for: u, recognized: RecognizedUtterance(
            text: "  hello world ",
            tokens: [
                RecognizedToken(start: 0.32, end: 0.4, confidence: 0.95),
                RecognizedToken(start: 0.4, end: 1.6, confidence: 0.6),
            ]
        )))
        #expect(segment.text == "hello world")
        #expect(abs((segment.start ?? 0) - 1.32) < 1e-9)
        #expect(abs((segment.end ?? 0) - 2.6) < 1e-9)
        #expect(segment.lang == nil)
        #expect(segment.confidence?.mean == 0.775)
        #expect(segment.confidence?.min == 0.6)
    }

    /// Without token timings the utterance bounds stand in and no confidence is made up.
    @Test func utteranceBoundsWithoutTokens() throws {
        let u = utterance(startSample: 8000, endSample: 24000)
        let segment = try #require(transcriptSegment(for: u, recognized: RecognizedUtterance(text: "hi", tokens: [])))
        #expect(segment.start == 0.5)
        #expect(segment.end == 1.5)
        #expect(segment.confidence == nil)
    }

    /// A token past the end of the utterance (the recognizer pads short audio) is
    /// clamped to the utterance end.
    @Test func tokenTimingsAreClampedToTheUtterance() throws {
        let u = utterance(startSample: 16000, endSample: 20000)
        let segment = try #require(transcriptSegment(for: u, recognized: RecognizedUtterance(
            text: "ok",
            tokens: [RecognizedToken(start: 0.1, end: 0.4, confidence: 0.9)]
        )))
        #expect(abs((segment.start ?? 0) - 1.1) < 1e-9)
        #expect(segment.end == 1.25)
    }

    /// Whitespace-only text yields no segment.
    @Test func emptyTextYieldsNoSegment() {
        let u = utterance(startSample: 0, endSample: 16000)
        #expect(transcriptSegment(for: u, recognized: RecognizedUtterance(text: " \n", tokens: [])) == nil)
    }

    @Test func tokenConfidenceRoundsMeanAndMin() {
        let c = tokenConfidence([0.12345, 0.98765, 0.5])
        #expect(c?.mean == 0.537)
        #expect(c?.min == 0.123)
        #expect(tokenConfidence([]) == nil)
    }

    /// The session says `.ready` before any segment, never yields volatile text, and
    /// at end of input flushes open speech before it finishes.
    @Test func sessionEventOrder() async throws {
        let input = PCMInput(capacity: nil)
        for _ in 0..<3 { await input.send(try chunk(frames: 3000)) }
        await input.finish()

        let (events, continuation) = AsyncThrowingStream<EngineEvent, Error>.makeStream()
        var traces: [UtteranceTrace] = []
        try await runUtteranceSession(
            input: input,
            events: continuation,
            detect: { _ in 1 },
            recognize: { _ in RecognizedUtterance(text: "only", tokens: []) },
            trace: { traces.append($0) }
        )
        continuation.finish()

        var kinds: [Kind] = []
        for try await event in events {
            switch event {
            case .ready: kinds.append(.ready)
            case .volatile: kinds.append(.volatile)
            case .finalized(let segment): kinds.append(.finalized(segment.text))
            }
        }
        #expect(kinds == [.ready, .finalized("only")])
        #expect(traces.count == 1)
        #expect(traces.first?.utterance.cut == .endOfInput)
        #expect(traces.first?.speechEnd == 9000.0 / 16000)
        #expect(traces.first?.silenceWait == 0)
    }

    /// An utterance that gives no text yields no segment but is still traced, with
    /// empty text, so the bench can count false starts.
    @Test func emptyUtteranceIsTracedWithoutASegment() async throws {
        let input = PCMInput(capacity: nil)
        await input.send(try chunk(frames: 2000))
        await input.finish()

        let (events, continuation) = AsyncThrowingStream<EngineEvent, Error>.makeStream()
        var traces: [UtteranceTrace] = []
        try await runUtteranceSession(
            input: input,
            events: continuation,
            detect: { _ in 1 },
            recognize: { _ in RecognizedUtterance(text: " ", tokens: []) },
            trace: { traces.append($0) }
        )
        continuation.finish()

        var finalized = 0
        for try await event in events {
            if case .finalized = event { finalized += 1 }
        }
        #expect(finalized == 0)
        #expect(traces.map(\.text) == [""])
        #expect(traces.first?.line(engine: "parakeet", channel: .mic).hasSuffix("text=\"\"") == true)
    }

    /// Trace timing: the silence wait runs from the end of speech to the cut, and the
    /// live estimate adds the recognition time.
    @Test func traceSplitsLatency() {
        let trace = UtteranceTrace(
            utterance: utterance(startSample: 0, endSample: 16000),
            speechEnd: 0.9,
            recognizeSeconds: 0.05,
            text: "x"
        )
        #expect(abs(trace.silenceWait - 0.6) < 1e-9)
        #expect(abs(trace.estimatedLiveLatency - 0.65) < 1e-9)
        #expect(trace.line(engine: "parakeet", channel: .mic).hasPrefix("vo trace: engine=parakeet channel=mic cut=silence"))
    }

    /// The segmenter frames the input in Silero windows, a pause starts 0.15 below the
    /// speech threshold as in Silero's own hysteresis, and min-silence can go down to a
    /// single window.
    @Test func settingsFollowTheSileroWindow() throws {
        let settings = ParakeetEngine(hint: nil, options: defaultEngineOptions(.parakeet)).segmenterSettings
        #expect(settings.frameSize == 512)
        #expect(settings.sampleRate == 16000)
        #expect(sileroWindowSeconds == 0.032)
        #expect(abs(settings.silenceThreshold - (settings.speechThreshold - 0.15)) < 1e-12)

        let spec = try #require(ParakeetEngine.optionSchema.first { $0.key == "min-silence" })
        guard case .double(_, let range) = spec.kind else {
            Issue.record("min-silence is not a number")
            return
        }
        #expect(range.lowerBound == sileroWindowSeconds)
    }

    /// A threshold near the bottom of its range never puts the pause threshold at or
    /// below zero, where no frame could start a pause.
    @Test func silenceThresholdStaysPositive() throws {
        var options = defaultEngineOptions(.parakeet)
        options = EngineOptions(engine: .parakeet, resolved: options.resolved.map {
            $0.spec.key == "vad-threshold" ? ResolvedEngineOption(spec: $0.spec, value: .double(0.1), source: .cli) : $0
        })
        let settings = ParakeetEngine(hint: nil, options: options).segmenterSettings
        #expect(settings.speechThreshold == 0.1)
        #expect(settings.silenceThreshold == 0.01)
    }

    /// Two seconds of windows below the pause threshold reset the Silero state, and a
    /// longer silence resets it again every two seconds.
    @Test func sileroStateResetsAfterTwoSecondsOfSilence() {
        #expect(Double(SileroStateReset.quietWindows) * sileroWindowSeconds >= 1.98)
        let quiet = [Double](repeating: 0.02, count: 3 * SileroStateReset.quietWindows)
        #expect(sileroStateResets(quiet) == [61, 123, 185])
    }

    /// A window at or above the pause threshold is not silence, so it starts the count
    /// over, and speech never resets the state.
    @Test func sileroStateResetCountsOnlyAnUnbrokenSilence() {
        let almost = [Double](repeating: 0.1, count: SileroStateReset.quietWindows - 1)
        let broken = almost + [0.45] + almost + [0.1]
        #expect(sileroStateResets(broken) == [broken.count - 1])
        let speech = [Double](repeating: 0.9, count: 4 * SileroStateReset.quietWindows)
        #expect(sileroStateResets(speech) == [])
    }

    /// The indices of the windows after which a fresh `SileroStateReset` resets the state.
    private func sileroStateResets(_ probabilities: [Double]) -> [Int] {
        var reset = SileroStateReset(silenceThreshold: 0.45)
        return probabilities.indices.filter { reset.shouldReset(after: probabilities[$0]) }
    }

    /// Both repositories vo downloads from are pinned to a full commit hash, never a
    /// branch, so FluidAudio's file URLs resolve that commit.
    @Test func modelRevisionsPinBothRepositoriesToCommits() throws {
        #expect(Set(parakeetModelRevisions.keys) == [Repo.parakeetV3.remotePath, Repo.vad.remotePath])
        for revision in parakeetModelRevisions.values {
            #expect(revision.count == 40)
            #expect(revision.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        }
        let silero = try #require(parakeetModelRevisions[Repo.vad.remotePath])
        let url = try ModelRegistry.resolveModel(
            Repo.vad.remotePath, "silero-vad-unified-v6.0.0.mlmodelc/model.mil", revision: silero)
        #expect(url.path.contains("/resolve/\(silero)/"))
    }

    /// A network failure while fetching the models becomes the error that asks for one
    /// online run. Any other failure is reported as it is.
    @Test func modelLoadNetworkFailureAsksForAnOnlineRun() {
        let offline = parakeetModelLoadError(URLError(.notConnectedToInternet))
        guard case VoError.parakeetModelsUnreachable = offline else {
            Issue.record("expected parakeetModelsUnreachable, got \(offline)")
            return
        }
        let other = parakeetModelLoadError(VoError.noCompatibleAudioFormat)
        guard case VoError.noCompatibleAudioFormat = other else {
            Issue.record("expected the error unchanged, got \(other)")
            return
        }
    }
}
