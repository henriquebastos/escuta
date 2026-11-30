import Foundation
@preconcurrency import AVFoundation
import FluidAudio

/// Transcription engine over FluidAudio's Parakeet TDT 0.6b v3, cut into utterances by
/// FluidAudio's Silero VAD.
///
/// Parakeet TDT is an offline model, so each channel runs VAD on its input, cuts an
/// utterance when speech ends (or at `max-utterance`), and transcribes each utterance whole. There
/// are no volatile results. v3 does not identify the language, so segments carry no
/// `lang` and the pipeline labels them with the resolved `--src` (or `und`). A `--src`
/// hint only narrows the decoder to that language's script.
struct ParakeetEngine: TranscriptionEngine {
    enum OptionKey {
        static let minSilence = "min-silence"
        static let maxUtterance = "max-utterance"
        static let preRoll = "pre-roll"
        static let vadThreshold = "vad-threshold"
    }

    static let optionSchema: [EngineOptionSpec] = [
        // The brief asks for under 1 s from end of speech to the finalized line, which
        // leaves no room for FluidAudio's 0.75 s default. The floor is one VAD frame, so
        // the one-frame compensation in fluidAudioMinSilence never goes below zero.
        // FluidAudio checks the silence once per frame, so a value takes effect as
        // ceil(value / 0.256) silent frames (docs/bench/parakeet-vs-apple.md).
        EngineOptionSpec(
            key: OptionKey.minSilence,
            kind: .double(default: 0.5, range: sileroFrameSeconds...5),
            summary: "Seconds of silence after speech that end an utterance, rounded up to whole 256 ms VAD frames."
        ),
        // Parakeet TDT v3 encodes 15 s windows, so 14 s keeps every utterance inside one.
        EngineOptionSpec(
            key: OptionKey.maxUtterance,
            kind: .double(default: 14, range: 1...14),
            summary: "Seconds of unbroken speech before an utterance is cut anyway."
        ),
        EngineOptionSpec(
            key: OptionKey.preRoll,
            kind: .double(default: 0.5, range: 0...2),
            summary: "Seconds of audio kept before the detected start of speech."
        ),
        // FluidAudio's own default. Silero's end-of-speech threshold sits 0.15 below it.
        EngineOptionSpec(
            key: OptionKey.vadThreshold,
            kind: .double(default: 0.85, range: 0.1...0.99),
            summary: "Silero speech probability that starts speech. Lower hears quieter speech."
        ),
    ]

    let name = EngineKind.parakeet.rawValue
    /// From `--src`. Passed to the decoder as a script filter when FluidAudio has one
    /// for its language.
    let hint: Locale?
    /// Actual silence after speech before VAD closes an utterance.
    let minSilenceSeconds: Double
    let segmenterSettings: UtteranceSegmenter.Settings
    let vadThreshold: Double
    private let models: ParakeetModels

    init(hint: Locale?, options: EngineOptions) {
        precondition(options.engine == .parakeet)
        self.hint = hint
        minSilenceSeconds = options.double(OptionKey.minSilence)
        var settings = UtteranceSegmenter.Settings()
        settings.maxUtteranceSeconds = options.double(OptionKey.maxUtterance)
        settings.preRollSeconds = options.double(OptionKey.preRoll)
        segmenterSettings = settings
        vadThreshold = options.double(OptionKey.vadThreshold)
        models = ParakeetModels(vadThreshold: vadThreshold)
    }

    /// Download (first run only), load and warm both models, so the first utterance of
    /// every channel decodes at full speed.
    func prepare() async throws {
        _ = try await models.loaded()
    }

    func inputFormat() async throws -> AVAudioFormat {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(VadManager.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw VoError.noCompatibleAudioFormat
        }
        return format
    }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        let language = hint.flatMap { $0.language.languageCode }.flatMap { Language(rawValue: $0.identifier) }
        let minSilenceSeconds = minSilenceSeconds
        let segmenterSettings = segmenterSettings
        let models = models
        let name = name
        return AsyncThrowingStream { events in
            let session = Task {
                do {
                    let loaded = try await models.loaded()
                    let detector = SileroSpeechDetector(vad: loaded.vad, minSilenceSeconds: minSilenceSeconds)
                    let recognizer = ParakeetRecognizer(models: loaded.asr, language: language)
                    try await runUtteranceSession(
                        input: input,
                        events: events,
                        settings: segmenterSettings,
                        detect: { try await detector.detect($0) },
                        recognize: { try await recognizer.recognize($0) },
                        trace: traceEnabled ? { emitTrace($0.line(engine: name, channel: channel)) } : nil
                    )
                    events.finish()
                } catch {
                    events.finish(throwing: error)
                }
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

/// The loaded Parakeet and Silero models, shared by every channel of a run. Loading
/// happens once even when callers race.
private actor ParakeetModels {
    struct Loaded: Sendable {
        let asr: AsrModels
        let vad: VadManager
    }

    private let vadThreshold: Double
    private var loading: Task<Loaded, Error>?

    init(vadThreshold: Double) {
        self.vadThreshold = vadThreshold
    }

    func loaded() async throws -> Loaded {
        if let loading { return try await loading.value }
        let task = Task { [vadThreshold] in try await Self.load(vadThreshold: vadThreshold) }
        loading = task
        return try await task.value
    }

    private static func load(vadThreshold: Double) async throws -> Loaded {
        // FluidAudio's debug builds mirror every log line, transcript text included, to
        // stderr. Warnings and errors are enough next to vo's own notices.
        AppLogger.minimumLevel = .warning
        let notice = DownloadNotice()
        let asr = try await AsrModels.downloadAndLoad(version: .v3, progressHandler: notice.handler)
        // The threshold goes on the manager because the per-call override in
        // VadSegmentationConfig derives it from a negative threshold, which FluidAudio
        // asserts stays at or below silenceThresholdForSplit (0.3 by default).
        let vad = try await VadManager(
            config: VadConfig(defaultThreshold: Float(vadThreshold)), progressHandler: notice.handler)

        // CoreML pays a one-time cost on each model's first prediction. Paying it here,
        // before any capture, keeps it off the first utterance. The models are shared,
        // so every channel's manager benefits.
        let manager = AsrManager(models: asr)
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        _ = try await manager.transcribe(
            [Float](repeating: 0, count: VadManager.sampleRate), decoderState: &state)
        _ = try await vad.processStreamingChunk(
            [Float](repeating: 0, count: VadManager.chunkSize), state: await vad.makeStreamState())
        return Loaded(asr: asr, vad: vad)
    }
}

/// Prints one line the first time FluidAudio reports that it is fetching a model. A
/// cached model reports only its compile phase, so warm runs stay quiet.
private final class DownloadNotice: @unchecked Sendable {
    private let lock = NSLock()
    private var announced = false

    var handler: ProgressHandler {
        { [self] progress in
            switch progress.phase {
            case .listing:
                announce()
            case .downloading(_, let totalFiles) where totalFiles > 0:
                announce()
            default:
                break
            }
        }
    }

    private func announce() {
        let first = lock.withLock {
            defer { announced = true }
            return !announced
        }
        if first {
            emitProgress("Downloading Parakeet TDT v3 and Silero VAD models… (first run only)")
        }
    }
}

/// Silero VAD over FluidAudio's streaming state machine, one per channel. Owned by one
/// session task.
private final class SileroSpeechDetector {
    private let vad: VadManager
    private let config: VadSegmentationConfig
    private var state = VadStreamState.initial()

    init(vad: VadManager, minSilenceSeconds: Double) {
        self.vad = vad
        config = VadSegmentationConfig(
            minSilenceDuration: fluidAudioMinSilence(forSilence: minSilenceSeconds, frameSeconds: sileroFrameSeconds))
    }

    func detect(_ frame: [Float]) async throws -> SpeechBoundary? {
        let result = try await vad.processStreamingChunk(frame, state: state, config: config)
        state = result.state
        guard let event = result.event else { return nil }
        switch event.kind {
        case .speechStart: return .start(sample: event.sampleIndex)
        case .speechEnd: return .end(sample: event.sampleIndex)
        }
    }
}

/// Length of one Silero VAD frame.
let sileroFrameSeconds = Double(VadManager.chunkSize) / Double(VadManager.sampleRate)

/// The `minSilenceDuration` that makes FluidAudio end speech after `seconds` of actual
/// silence. Its streaming state machine starts the silence clock at the end of the first
/// silent frame, not its start (VadManager+Streaming.swift:62-72 in 0.18.5), so passing
/// `seconds` unchanged waits one frame longer than asked.
func fluidAudioMinSilence(forSilence seconds: Double, frameSeconds: Double) -> Double {
    max(0, seconds - frameSeconds)
}

/// Parakeet transcription for one channel. Each channel has its own manager over the
/// shared models, the way FluidAudio's own parallel long-form path clones its manager.
private final class ParakeetRecognizer {
    private let manager: AsrManager
    private let language: Language?

    init(models: AsrModels, language: Language?) {
        manager = AsrManager(models: models)
        self.language = language
    }

    func recognize(_ utterance: Utterance) async throws -> RecognizedUtterance {
        var samples = utterance.samples
        // FluidAudio rejects audio under 0.3 s. Only a forced cut or end of input can
        // leave one that short, and trailing silence does not change its text.
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: utterance.sampleRate)
        if samples.count < minimum {
            samples += [Float](repeating: 0, count: minimum - samples.count)
        }
        // A fresh state per utterance. A carried one would start this utterance from the
        // previous one's last token, and its reset is not public.
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &state, language: language)
        return RecognizedUtterance(
            text: result.text,
            tokens: (result.tokenTimings ?? []).map {
                RecognizedToken(start: $0.startTime, end: $0.endTime, confidence: Double($0.confidence))
            }
        )
    }
}

// MARK: - Model-free session

/// What a recognizer returned for one utterance.
struct RecognizedUtterance: Sendable {
    let text: String
    let tokens: [RecognizedToken]
}

/// One recognized token. Times are seconds from the start of the utterance.
struct RecognizedToken: Sendable {
    let start: Double
    let end: Double
    /// The decoder's probability for the token.
    let confidence: Double
}

/// Per-utterance timing written to stderr under `VO_TRACE=1`.
struct UtteranceTrace: Sendable {
    let utterance: Utterance
    /// End of speech on the input timeline. The last token's end when the recognizer
    /// gave timings, otherwise the utterance end.
    let speechEnd: Double
    let recognizeSeconds: Double
    let text: String

    /// Input time the segmenter waited after speech ended before it cut. Live, this
    /// passes in real time.
    var silenceWait: Double { utterance.decidedAt - speechEnd }
    /// End of speech to finalized line in a live session, where audio arrives in real
    /// time and the cut is followed by recognition.
    var estimatedLiveLatency: Double { silenceWait + recognizeSeconds }

    func line(engine: String, channel: AudioChannel) -> String {
        func f(_ x: Double) -> String { String(format: "%.3f", x) }
        return "vo trace: engine=\(engine) channel=\(channel.rawValue) cut=\(utterance.cut) "
            + "start=\(f(utterance.start)) speech_end=\(f(speechEnd)) decided=\(f(utterance.decidedAt)) "
            + "silence_wait=\(f(silenceWait)) asr=\(f(recognizeSeconds)) est_live=\(f(estimatedLiveLatency)) "
            + "text=\(text.debugDescription)"
    }
}

/// Drive one channel: yield `.ready`, cut the input into utterances, recognize each one
/// and yield it as a finalized segment, then at end of input flush trailing speech.
/// Kept apart from FluidAudio so tests can run it with a scripted detector and recognizer.
func runUtteranceSession(
    input: PCMInput,
    events: AsyncThrowingStream<EngineEvent, Error>.Continuation,
    settings: UtteranceSegmenter.Settings = .init(),
    detect: UtteranceSegmenter.Detect,
    recognize: (Utterance) async throws -> RecognizedUtterance,
    trace: ((UtteranceTrace) -> Void)? = nil
) async throws {
    // Models are loaded and warm by the time a session starts (prepare).
    events.yield(.ready)
    var segmenter = UtteranceSegmenter(settings: settings)

    func emit(_ utterances: [Utterance]) async throws {
        for utterance in utterances {
            let started = ContinuousClock.now
            let recognized = try await recognize(utterance)
            let elapsed = ContinuousClock.now - started
            guard let segment = transcriptSegment(for: utterance, recognized: recognized) else { continue }
            events.yield(.finalized(segment))
            if let trace {
                trace(UtteranceTrace(
                    utterance: utterance,
                    speechEnd: segment.end ?? utterance.end,
                    recognizeSeconds: elapsed / .seconds(1),
                    text: segment.text
                ))
            }
        }
    }

    try await withTaskCancellationHandler {
        for await chunk in input {
            if Task.isCancelled { break }
            try await emit(segmenter.append(monoSamples(chunk.buffer), detect: detect))
        }
    } onCancel: {
        // Live input never ends on its own, so a cancelled session has to close it to
        // leave the loop above.
        Task { await input.finish() }
    }
    if Task.isCancelled { return }
    try await emit(segmenter.finish(detect: detect))
}

/// Map a recognized utterance onto the input timeline. Token timings give the span of
/// actual speech, clamped into the utterance; without them the utterance bounds stand
/// in. Returns nil for an utterance with no text.
func transcriptSegment(for utterance: Utterance, recognized: RecognizedUtterance) -> TranscriptSegment? {
    let text = recognized.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }

    var start = utterance.start
    var end = utterance.end
    if let first = recognized.tokens.map(\.start).min(), let last = recognized.tokens.map(\.end).max() {
        start = min(max(utterance.start + first, utterance.start), utterance.end)
        end = min(max(utterance.start + last, start), utterance.end)
    }
    return TranscriptSegment(
        text: text,
        start: start,
        end: end,
        lang: nil,
        confidence: tokenConfidence(recognized.tokens.map(\.confidence))
    )
}

/// Mean and minimum of per-token probabilities, rounded to three decimals like the
/// Apple path. Nil without tokens, so no confidence is made up.
func tokenConfidence(_ values: [Double]) -> ChunkConfidence? {
    guard let lowest = values.min() else { return nil }
    let round3 = { (x: Double) in (x * 1000).rounded() / 1000 }
    return ChunkConfidence(mean: round3(values.reduce(0, +) / Double(values.count)), min: round3(lowest))
}

/// Channel 0 of an engine-format buffer as a sample array.
private func monoSamples(_ buffer: AVAudioPCMBuffer) -> [Float] {
    guard let data = buffer.floatChannelData else { return [] }
    return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
}
