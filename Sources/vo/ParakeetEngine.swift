import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreML
import FluidAudio

/// Transcription engine over FluidAudio's Parakeet TDT 0.6b v3, cut into utterances by
/// Silero VAD.
///
/// Parakeet TDT is an offline model, so each channel scores its input with Silero VAD
/// every 32 ms, cuts an utterance at a pause (or near `max-utterance`), and transcribes
/// each utterance whole. There are no volatile results. v3 does not identify the
/// language, so segments carry no `lang` and the pipeline labels them with the
/// resolved `--src` (or `und`). A `--src` hint only narrows the decoder to that
/// language's script.
struct ParakeetEngine: TranscriptionEngine {
    enum OptionKey {
        static let minSilence = "min-silence"
        static let minSilenceFloor = "min-silence-floor"
        static let silenceDecayStart = "silence-decay-start"
        static let silenceDecayEnd = "silence-decay-end"
        static let maxUtterance = "max-utterance"
        static let cutLookback = "cut-lookback"
        static let preRoll = "pre-roll"
        static let postRoll = "post-roll"
        static let vadThreshold = "vad-threshold"
    }

    /// The defaults come from the corpus bench in docs/bench/parakeet-endpointing.md.
    static let optionSchema: [EngineOptionSpec] = [
        // The brief asks for under 1 s from end of speech to the finalized line, so the
        // pause that ends a short utterance stays at half a second.
        EngineOptionSpec(
            key: OptionKey.minSilence,
            kind: .double(default: 0.5, range: sileroWindowSeconds...5),
            summary: "Seconds of pause that end an utterance while its speech is shorter than silence-decay-start."
        ),
        // Speakers who run on pause for 150 to 250 ms between sentences, so a long
        // utterance needs a shorter pause to end before the forced cut.
        EngineOptionSpec(
            key: OptionKey.minSilenceFloor,
            kind: .double(default: 0.15, range: sileroWindowSeconds...5),
            summary: "Seconds of pause that end an utterance once its speech reaches silence-decay-end."
        ),
        EngineOptionSpec(
            key: OptionKey.silenceDecayStart,
            kind: .double(default: 2, range: 0...14),
            summary: "Seconds of speech after which the pause that ends an utterance starts to shrink."
        ),
        EngineOptionSpec(
            key: OptionKey.silenceDecayEnd,
            kind: .double(default: 6, range: 0...14),
            summary: "Seconds of speech at which that pause reaches min-silence-floor, shrinking linearly from silence-decay-start."
        ),
        // Parakeet TDT v3 encodes 15 s windows, so 14 s keeps every utterance inside one.
        EngineOptionSpec(
            key: OptionKey.maxUtterance,
            kind: .double(default: 14, range: 1...14),
            summary: "Seconds of speech before an utterance is cut anyway."
        ),
        EngineOptionSpec(
            key: OptionKey.cutLookback,
            kind: .double(default: 3, range: 0...5),
            summary: "Seconds before max-utterance searched for the quietest point to put a forced cut. 0 cuts at the limit."
        ),
        EngineOptionSpec(
            key: OptionKey.preRoll,
            kind: .double(default: 0.5, range: 0...2),
            summary: "Seconds of audio kept before the detected start of speech."
        ),
        // FluidAudio's speech padding. Parakeet drops the last words of an utterance
        // that ends in the whole pause.
        EngineOptionSpec(
            key: OptionKey.postRoll,
            kind: .double(default: 0.1, range: 0...1),
            summary: "Seconds of audio kept after the start of the pause that ends an utterance."
        ),
        // The 32 ms windows read narrowband (Bluetooth HFP) speech at 0.7 to 0.85, so
        // FluidAudio's 0.85, tuned for its 256 ms noisy-OR output, misses it.
        EngineOptionSpec(
            key: OptionKey.vadThreshold,
            kind: .double(default: 0.6, range: 0.1...0.99),
            summary: "Silero speech probability that starts speech. A pause starts 0.15 below it. Lower hears quieter speech."
        ),
    ]

    let name = EngineKind.parakeet.rawValue
    /// From `--src`. Passed to the decoder as a script filter when FluidAudio has one
    /// for its language.
    let hint: Locale?
    let segmenterSettings: UtteranceSegmenter.Settings
    private let models = ParakeetModels()

    init(hint: Locale?, options: EngineOptions) {
        precondition(options.engine == .parakeet)
        self.hint = hint
        var settings = UtteranceSegmenter.Settings()
        settings.frameSize = SileroWindowModel.windowSize
        settings.minSilenceSeconds = options.double(OptionKey.minSilence)
        settings.minSilenceFloorSeconds = options.double(OptionKey.minSilenceFloor)
        settings.silenceDecayStartSeconds = options.double(OptionKey.silenceDecayStart)
        settings.silenceDecayEndSeconds = options.double(OptionKey.silenceDecayEnd)
        settings.maxUtteranceSeconds = options.double(OptionKey.maxUtterance)
        settings.cutLookbackSeconds = options.double(OptionKey.cutLookback)
        settings.preRollSeconds = options.double(OptionKey.preRoll)
        settings.postRollSeconds = options.double(OptionKey.postRoll)
        let threshold = options.double(OptionKey.vadThreshold)
        settings.speechThreshold = threshold
        // Silero's own hysteresis offset.
        settings.silenceThreshold = max(0.01, threshold - 0.15)
        segmenterSettings = settings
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
        let segmenterSettings = segmenterSettings
        let models = models
        let name = name
        return AsyncThrowingStream { events in
            let session = Task {
                do {
                    let loaded = try await models.loaded()
                    let detector = SileroSpeechDetector(
                        model: loaded.vad,
                        silenceThreshold: segmenterSettings.silenceThreshold,
                        trace: vadTraceEnabled ? { emitProgress("vo trace vad: engine=\(name) channel=\(channel.rawValue) \($0)") } : nil
                    )
                    let recognizer = ParakeetRecognizer(models: loaded.asr, language: language)
                    try await runUtteranceSession(
                        input: input,
                        events: events,
                        settings: segmenterSettings,
                        detect: { try await detector.probability($0) },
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

/// `VO_TRACE_VAD=1` writes every Silero window's speech probability to stderr, about 31
/// lines a second per channel, to tune the endpointing options on real audio.
private let vadTraceEnabled = ProcessInfo.processInfo.environment["VO_TRACE_VAD"] == "1"

/// The Hugging Face commits vo loads its models from, keyed by repository. FluidAudio
/// fetches `main` by default, so an upstream push would silently change transcription
/// and endpointing, which docs/bench calibrated against. The Silero entry also covers
/// the 32 ms model vo loads from that repository. Moving a revision is a model change
/// that needs the bench rerun.
let parakeetModelRevisions: [String: String] = [
    Repo.parakeetV3.remotePath: "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe",
    Repo.vad.remotePath: "b419383c55c110e2c9271fa6ee0ea83d03c70d96",
]

/// The cache folders a parakeet run loads from, for `vo --doctor`. The required files
/// are the ones FluidAudio checks before it loads, plus the 32 ms Silero model vo loads
/// itself. `ModelHub` also requires the 256 ms one in the same folder.
let parakeetCachedModels: [CachedModelSpec] = [
    CachedModelSpec(
        name: "Parakeet TDT 0.6b v3",
        format: "Core ML, int8 encoder",
        directory: MLModelConfigurationUtils.defaultModelsDirectory(for: .parakeetV3),
        requiredEntries: ModelNames.ASR.requiredModelsV3().union([ModelNames.ASR.vocabularyFile]),
        pinnedRevision: parakeetModelRevisions[Repo.parakeetV3.remotePath]
    ),
    CachedModelSpec(
        name: "Silero VAD v6.0, 32 ms windows",
        format: "Core ML",
        directory: MLModelConfigurationUtils.defaultModelsDirectory(for: .vad),
        requiredEntries: ModelNames.VAD.requiredModels.union([SileroWindowModel.fileName]),
        pinnedRevision: parakeetModelRevisions[Repo.vad.remotePath]
    ),
]

/// The loaded Parakeet and Silero models, shared by every channel of a run. Loading
/// happens once even when callers race.
private actor ParakeetModels {
    struct Loaded: Sendable {
        let asr: AsrModels
        let vad: SileroWindowModel
    }

    private var loading: Task<Loaded, Error>?

    func loaded() async throws -> Loaded {
        if let loading { return try await loading.value }
        let task = Task { try await Self.load() }
        loading = task
        return try await task.value
    }

    private static func load() async throws -> Loaded {
        // FluidAudio's debug builds mirror every log line, transcript text included, to
        // stderr. Warnings and errors are enough next to vo's own notices.
        AppLogger.minimumLevel = .warning
        ModelRegistry.revisionOverrides.merge(parakeetModelRevisions) { _, pinned in pinned }
        let notice = DownloadNotice()
        let asr: AsrModels
        let vad: SileroWindowModel
        do {
            asr = try await AsrModels.downloadAndLoad(version: .v3, progressHandler: notice.handler)
            vad = try await SileroWindowModel.load(progressHandler: notice.handler)
        } catch {
            throw parakeetModelLoadError(error)
        }

        // CoreML pays a one-time cost on each model's first prediction. Paying it here,
        // before any capture, keeps it off the first utterance. The models are shared,
        // so every channel's manager benefits.
        let manager = AsrManager(models: asr)
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        _ = try await manager.transcribe(
            [Float](repeating: 0, count: VadManager.sampleRate), decoderState: &state)
        _ = try await vad.probability(
            of: [Float](repeating: 0, count: SileroWindowModel.windowSize), state: SileroWindowModel.State())
        return Loaded(asr: asr, vad: vad)
    }
}

/// A network failure while fetching the models gets a message that says an online run
/// is needed. FluidAudio throws the bare `URLError`, and a cache from before the pinned
/// revisions also needs one online run to be checked against it.
func parakeetModelLoadError(_ error: Error) -> Error {
    guard let urlError = error as? URLError else { return error }
    return VoError.parakeetModelsUnreachable(underlying: urlError)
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

/// Silero VAD v6 over one 32 ms window per call, shared by every channel.
///
/// FluidAudio's `VadManager` drives only the 256 ms model, whose output is the noisy-OR
/// of its eight 32 ms windows. A 256 ms frame then reads as speech when any 32 ms of it
/// does, so pauses under about half a second vanish and natural speech runs into the
/// forced cut (docs/bench/parakeet-endpointing.md). The 32 ms model from the same
/// repository keeps them. `VadManager` pads every chunk to 4096 samples, so it cannot
/// feed this model, and vo calls Core ML directly. The actor serializes predictions on
/// the shared model, as `VadManager` does.
private actor SileroWindowModel {
    static let fileName = "silero-vad-unified-v6.0.0.mlmodelc"
    static let windowSize = 512
    static let contextSize = 64
    static let stateSize = 128

    /// One channel's recurrent state and the tail of its previous window, which the
    /// model reads before the new one.
    struct State: Sendable {
        var hidden = [Float](repeating: 0, count: stateSize)
        var cell = [Float](repeating: 0, count: stateSize)
        var context = [Float](repeating: 0, count: contextSize)
    }

    private let model: MLModel

    private init(model: MLModel) {
        self.model = model
    }

    static func load(progressHandler: ProgressHandler?) async throws -> SileroWindowModel {
        // The model is tiny, so it runs on the CPU and leaves the Neural Engine to
        // Parakeet. FluidAudio downloads it next to its own Silero file the first time.
        let models = try await ModelHub.loadModels(
            .vad,
            modelNames: [fileName],
            directory: MLModelConfigurationUtils.defaultModelsDirectory(),
            computeUnits: .cpuOnly,
            progressHandler: progressHandler
        )
        guard let model = models[fileName] else { throw VadError.modelLoadingFailed }
        return SileroWindowModel(model: model)
    }

    /// Speech probability of `window` and the state for the next window. A short last
    /// window is padded by repeating its last sample, as `VadManager` pads a short chunk.
    func probability(of window: [Float], state: State) throws -> (Double, State) {
        var samples = Array(window.prefix(Self.windowSize))
        if samples.count < Self.windowSize {
            samples += [Float](repeating: samples.last ?? 0, count: Self.windowSize - samples.count)
        }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "audio_input": try Self.multiArray(state.context + samples),
            "hidden_state": try Self.multiArray(state.hidden),
            "cell_state": try Self.multiArray(state.cell),
        ]))
        let next = State(
            hidden: try Self.floats(output, "new_hidden_state", count: Self.stateSize),
            cell: try Self.floats(output, "new_cell_state", count: Self.stateSize),
            context: Array(samples.suffix(Self.contextSize))
        )
        return (Double(try Self.floats(output, "vad_output", count: 1)[0]), next)
    }

    private static func multiArray(_ values: [Float]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: values.count)], dataType: .float32)
        let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
        values.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: values.count) }
        return array
    }

    private static func floats(_ output: MLFeatureProvider, _ name: String, count: Int) throws -> [Float] {
        guard let array = output.featureValue(for: name)?.multiArrayValue,
              array.dataType == .float32, array.count >= count
        else {
            throw VadError.modelProcessingFailed("no \(name) output")
        }
        let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: pointer, count: count))
    }
}

/// Length of one Silero VAD window.
let sileroWindowSeconds = Double(SileroWindowModel.windowSize) / Double(VadManager.sampleRate)

/// When a channel's Silero state goes back to zero.
///
/// Silero VAD v6.0 carries its recurrent state through silence, and the longer the
/// silence the more that state damps the next onset. After 29 s of silence or room
/// noise, the first half second of moderate room-recorded speech scores 0.01 to 0.4
/// instead of 0.7, under `vad-threshold`, so the first words of the utterance were
/// lost. The official ONNX v6.0 model scores the same, so this is the model and not
/// vo's state handling. v6.2 damps less, but no 32 ms Core ML model of it exists. A
/// fresh state after a short silence scores the onset as one after a second of
/// silence does, the case the endpointing was calibrated on, since no pause in the
/// corpus reaches two seconds (docs/bench/parakeet-endpointing.md).
struct SileroStateReset {
    /// Windows below `silenceThreshold` in a row that reset the state. Two seconds is
    /// longer than any default pause inside an utterance and short enough that no
    /// damping shows yet.
    static let quietWindows = 62

    let silenceThreshold: Double
    private var quietRun = 0

    init(silenceThreshold: Double) {
        self.silenceThreshold = silenceThreshold
    }

    /// Whether the state should reset after a window scored `probability`. A long
    /// silence resets it every `quietWindows` windows.
    mutating func shouldReset(after probability: Double) -> Bool {
        guard probability < silenceThreshold else {
            quietRun = 0
            return false
        }
        quietRun += 1
        guard quietRun >= Self.quietWindows else { return false }
        quietRun = 0
        return true
    }
}

/// One channel's speech detector over the shared Silero model. Owned by one session task.
private final class SileroSpeechDetector {
    private let model: SileroWindowModel
    private var state = SileroWindowModel.State()
    private var reset: SileroStateReset
    private let trace: ((String) -> Void)?
    private var processed = 0

    init(model: SileroWindowModel, silenceThreshold: Double, trace: ((String) -> Void)?) {
        self.model = model
        self.reset = SileroStateReset(silenceThreshold: silenceThreshold)
        self.trace = trace
    }

    func probability(_ frame: [Float]) async throws -> Double {
        let (probability, next) = try await model.probability(of: frame, state: state)
        state = next
        if reset.shouldReset(after: probability) {
            // The context is audio, not memory, so the next window still reads it.
            state = SileroWindowModel.State(context: next.context)
        }
        if let trace {
            trace(String(format: "start=%.3f p=%.3f", Double(processed) / Double(VadManager.sampleRate), probability))
        }
        processed += frame.count
        return probability
    }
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
            let segment = transcriptSegment(for: utterance, recognized: recognized)
            if let segment { events.yield(.finalized(segment)) }
            // An utterance without text is traced too, with empty text, because it is
            // how a false start (the VAD opening on noise) shows up.
            if let trace {
                trace(UtteranceTrace(
                    utterance: utterance,
                    speechEnd: segment?.end ?? utterance.end,
                    recognizeSeconds: elapsed / .seconds(1),
                    text: segment?.text ?? ""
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
