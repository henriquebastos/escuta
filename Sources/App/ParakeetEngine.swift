import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreML
import FluidAudio

/// Transcription engine over FluidAudio's Parakeet TDT 0.6b v3, cut into utterances by
/// Silero VAD. A preset of the Silero segmenter and the Parakeet recognizer. The
/// `segmenter` option picks another segmenter.
///
/// Parakeet TDT is an offline model, so each channel scores its input with Silero VAD
/// every 32 ms, cuts an utterance at a pause (or near `max-utterance`), and transcribes
/// each utterance whole. There are no volatile results. v3 does not identify the
/// language, so segments carry no `lang` and the pipeline labels them with the
/// resolved `--src` (or `und`). A `--src` hint only narrows the decoder to that
/// language's script.
struct ParakeetEngine: UtteranceEngine {
    static let optionSchema = endpointingOptionSchema(
        maxUtterance: ParakeetRecognizer.maxUtteranceSeconds,
        maxUtteranceLimit: ParakeetRecognizer.maxUtteranceSeconds)
        + segmenterOptionSchema()

    let name = EngineKind.parakeet.rawValue
    let segmenter: any Segmenter
    let recognizer: ParakeetRecognizer

    /// `hint` is `--src`, passed to the decoder as a script filter when FluidAudio has
    /// one for its language.
    init(hint: Locale?, options: EngineOptions) {
        precondition(options.engine == .parakeet)
        segmenter = makeSegmenter(SegmenterKind(options: options), options: options)
        recognizer = ParakeetRecognizer(
            language: hint.flatMap { $0.language.languageCode }.flatMap { Language(rawValue: $0.identifier) }
        )
    }
}

/// Parakeet TDT 0.6b v3 as an utterance recognizer. The model is loaded once and shared
/// by the channels, and each channel has its own decoder.
struct ParakeetRecognizer: UtteranceRecognizer {
    /// Parakeet TDT v3 encodes 15 s windows, so 14 s keeps every utterance inside one.
    static let maxUtteranceSeconds = 14.0

    /// Passed to the decoder as a script filter.
    let language: Language?
    private let models: LoadOnce<AsrModels>

    init(language: Language?) {
        self.language = language
        models = LoadOnce { try await loadParakeetModels() }
    }

    var sampleRate: Int { VadManager.sampleRate }

    var dependencies: [any Dependency] { [ParakeetModel()] }

    /// Load and warm the model, so the first utterance of every channel decodes at full
    /// speed.
    func prepare() async throws {
        _ = try await models.value()
    }

    func channelRecognizer(channel: AudioChannel) async throws -> any ChannelRecognizer {
        ParakeetChannelRecognizer(models: try await models.value(), language: language)
    }
}

/// The Hugging Face commits Escuta loads its models from, keyed by repository. FluidAudio
/// fetches `main` by default, so an upstream push would silently change transcription
/// and endpointing, which docs/bench calibrated against. The Silero entry also covers
/// the 32 ms model Escuta loads from that repository. Moving a revision is a model change
/// that needs the bench rerun.
let parakeetModelRevisions: [String: String] = [
    Repo.parakeetV3.remotePath: "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe",
    Repo.vad.remotePath: sileroModelRevision,
]

/// The Parakeet cache folder, for `escuta --doctor`. The required files are the ones
/// FluidAudio checks before it loads.
let parakeetCachedModel = CachedModelSpec(
    name: "Parakeet TDT 0.6b v3",
    format: "Core ML, int8 encoder",
    directory: MLModelConfigurationUtils.defaultModelsDirectory(for: .parakeetV3),
    requiredEntries: ModelNames.ASR.requiredModelsV3().union([ModelNames.ASR.vocabularyFile]),
    pinnedRevision: parakeetModelRevisions[Repo.parakeetV3.remotePath]
)

/// The cache folders a parakeet run loads from, for `escuta --doctor`: the Parakeet model
/// and the Silero model of its segmenter.
let parakeetCachedModels: [CachedModelSpec] = [parakeetCachedModel, sileroCachedModel]

/// FluidAudio fetches `main` unless a revision is pinned. Its debug builds mirror every
/// log line, transcript text included, to stderr, and warnings and errors are enough
/// next to Escuta's own notices.
private func pinParakeetRevisions() {
    AppLogger.minimumLevel = .warning
    ModelRegistry.revisionOverrides.merge(parakeetModelRevisions) { _, pinned in pinned }
}

/// The Parakeet model folder at the pinned revision.
struct ParakeetModel: Dependency {
    let name = "Parakeet TDT v3"

    /// The check `escuta --doctor` makes. A warm pinned cache loads without any request.
    func check() async throws -> Bool {
        inspectCachedModel(parakeetCachedModel, engine: .parakeet).status == .installed
    }

    /// A cache from before the pin is checked against the pinned commit and gets only
    /// the files that differ.
    func fetch() async throws {
        pinParakeetRevisions()
        _ = try await AsrModels.download(version: .v3)
    }
}

/// Load and warm Parakeet from the cache `ParakeetModel` filled.
private func loadParakeetModels() async throws -> AsrModels {
    pinParakeetRevisions()
    let asr = try await AsrModels.load(from: AsrModels.defaultCacheDirectory(for: .v3), version: .v3)

    // CoreML pays a one-time cost on each model's first prediction. Paying it here,
    // before any capture, keeps it off the first utterance. The models are shared, so
    // every channel's manager benefits.
    let manager = AsrManager(models: asr)
    var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
    _ = try await manager.transcribe(
        [Float](repeating: 0, count: VadManager.sampleRate), decoderState: &state)
    return asr
}

/// Parakeet transcription for one channel. Each channel has its own manager over the
/// shared models, the way FluidAudio's own parallel long-form path clones its manager.
private final class ParakeetChannelRecognizer: ChannelRecognizer {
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
