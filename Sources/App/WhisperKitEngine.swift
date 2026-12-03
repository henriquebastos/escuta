import ArgumentParser
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import WhisperKit

/// Transcription engine over a Whisper model through Argmax's WhisperKit (Core ML on the
/// Neural Engine), cut into utterances by Silero VAD. A preset of the Silero segmenter
/// and the WhisperKit recognizer. The `segmenter` option picks another segmenter.
///
/// Whisper is an offline model, so each channel cuts its input into utterances the way
/// `ParakeetEngine` does and transcribes each one whole. There are no volatile
/// results. With `--src` Whisper transcribes in that language and the segments carry
/// no `lang`, so the pipeline labels them with `--src`. Without it Whisper identifies
/// the language of each utterance, and the segment carries it.
struct WhisperKitEngine: UtteranceEngine {
    enum OptionKey {
        static let model = "model"
    }

    /// The largest model whose median latency from end of speech to line stays under
    /// 1 s on the corpus. The large-v3 turbo models cut WER from 2.8% to 2.0% but take
    /// 1.25 s, since their encoder alone needs 0.35 s per utterance on the Neural
    /// Engine. See docs/bench/whisperkit.md.
    static let defaultModel = "small"

    static let optionSchema: [EngineOptionSpec] = [
        EngineOptionSpec(
            key: OptionKey.model,
            kind: .choice(default: defaultModel, allowed: WhisperKitModel.all.map(\.id)),
            summary: "Whisper model of argmaxinc/whisperkit-coreml. Larger is more accurate and slower. A .en model is English only."
        ),
    ]
        // A longer utterance takes longer to decode, so the default stays at 14 s.
        + endpointingOptionSchema(maxUtterance: 14, maxUtteranceLimit: WhisperKitRecognizer.maxUtteranceSeconds)
        + segmenterOptionSchema()

    let name = EngineKind.whisperkit.rawValue
    let segmenter: any Segmenter
    let recognizer: WhisperKitRecognizer

    /// Throws a `ValidationError` when Whisper does not know the language of `source`,
    /// or when the model is English only and `source` is not English.
    init(source: Locale?, options: EngineOptions) throws {
        precondition(options.engine == .whisperkit)
        guard let model = WhisperKitModel.named(options.string(OptionKey.model)) else {
            preconditionFailure("the model option only takes catalog models")
        }
        let language: String?
        if let source {
            let tag = source.identifier(.bcp47)
            guard let code = whisperLanguageCode(for: source) else {
                throw ValidationError("Whisper cannot transcribe the language of --src \(tag).")
            }
            if model.isEnglishOnly && code != "en" {
                throw ValidationError("Whisper model \(model.id) is English only, so it cannot transcribe --src \(tag). Pick a model without .en.")
            }
            language = code
        } else {
            language = nil
        }
        segmenter = makeSegmenter(SegmenterKind(options: options), options: options)
        recognizer = WhisperKitRecognizer(model: model, language: language)
    }
}

/// A Whisper model through WhisperKit as an utterance recognizer. One WhisperKit
/// instance is loaded once and shared by the channels.
struct WhisperKitRecognizer: UtteranceRecognizer {
    /// Whisper encodes 30 s windows, so 29 s keeps every utterance inside one.
    static let maxUtteranceSeconds = 29.0

    let model: WhisperKitModel
    /// Whisper's code for the `--src` language, nil to identify it per utterance.
    let language: String?
    private let whisper: LoadOnce<WhisperRecognizer>

    init(model: WhisperKitModel, language: String?) {
        self.model = model
        self.language = language
        whisper = LoadOnce { try await loadWhisperKit(model, language: language) }
    }

    var sampleRate: Int { WhisperKit.sampleRate }

    /// The Core ML folder of the model, then its tokenizer.
    var dependencies: [any Dependency] {
        [WhisperModelFolder.model(model), WhisperModelFolder.tokenizer(model)]
    }

    /// Load and warm Whisper, so the first utterance of every channel decodes at full
    /// speed.
    func prepare() async throws {
        _ = try await whisper.value()
    }

    func channelRecognizer(channel: AudioChannel) async throws -> any ChannelRecognizer {
        WhisperChannelRecognizer(whisper: try await whisper.value(), language: language)
    }
}

/// One channel's view of the shared Whisper instance.
private struct WhisperChannelRecognizer: ChannelRecognizer {
    let whisper: WhisperRecognizer
    let language: String?

    func recognize(_ utterance: Utterance) async throws -> RecognizedUtterance {
        try await whisper.recognize(utterance.samples, language: language)
    }
}

/// One Whisper model of argmaxinc/whisperkit-coreml that Escuta offers.
struct WhisperKitModel: Sendable, Equatable {
    /// The `model` option value, the repository folder without `openai_whisper-`.
    let id: String

    var folder: String { "openai_whisper-" + id }

    var isEnglishOnly: Bool { id.hasSuffix(".en") }

    /// The repository WhisperKit takes the tokenizer from. The Core ML folders do not
    /// hold one, and every large-v3 variant, turbo (v20240930) included, shares
    /// large-v3's.
    var tokenizer: HubRepoSnapshot {
        let base = id.hasPrefix("large-v3") ? "large-v3" : id
        return HubRepoSnapshot(repo: "openai/whisper-\(base)", revision: whisperTokenizerRevisions[base]!)
    }

    static let all: [WhisperKitModel] = [
        "tiny", "tiny.en", "base", "base.en", "small", "small.en", "medium", "medium.en",
        "large-v3", "large-v3_947MB", "large-v3_turbo", "large-v3_turbo_954MB",
        "large-v3-v20240930", "large-v3-v20240930_547MB", "large-v3-v20240930_626MB",
        "large-v3-v20240930_turbo", "large-v3-v20240930_turbo_632MB",
    ].map(WhisperKitModel.init(id:))

    static func named(_ id: String) -> WhisperKitModel? {
        all.first { $0.id == id }
    }
}

/// The Hugging Face commit Escuta loads Whisper models from. WhisperKit fetches `main`
/// and its own download takes no revision, so Escuta fetches the files itself. Moving it is
/// a model change that needs the bench rerun.
let whisperKitModelRepository = HubRepoSnapshot(
    repo: "argmaxinc/whisperkit-coreml", revision: "0f63a7800b00dd0226abd051b906c246e1907482")

/// The commit of each `openai/whisper-<base>` repository the tokenizers come from.
let whisperTokenizerRevisions: [String: String] = [
    "tiny": "169d4a4341b33bc18d8881c4b69c2e104e1cc0af",
    "tiny.en": "87c7102498dcde7456f24cfd30239ca606ed9063",
    "base": "e37978b90ca9030d5170a5c07aadb050351a65bb",
    "base.en": "911407f4214e0e1d82085af863093ec0b66f9cd6",
    "small": "973afd24965f72e36ca33b3055d56a652f456b4d",
    "small.en": "e8727524f962ee844a7319d92be39ac1bd25655a",
    "medium": "abdf7c39ab9d0397620ccaea8974cc764cd0953e",
    "medium.en": "2e98eb6279edf5095af0c8dedb36bdec0acd172b",
    "large-v3": "06f233fe06e710322aca913c1bc4249a0d71fce1",
]

/// The files WhisperKit reads to build a tokenizer.
let whisperTokenizerFiles: Set<String> = ["config.json", "tokenizer.json", "tokenizer_config.json"]

/// Whisper's code for the language of `locale`, nil when Whisper does not know it.
/// Whisper keeps a few older codes (Norwegian as `no`, Javanese as `jw`).
func whisperLanguageCode(for locale: Locale) -> String? {
    guard var code = locale.language.languageCode?.identifier.lowercased() else { return nil }
    code = ["nb": "no", "jv": "jw"][code] ?? code
    return Constants.languageCodes.contains(code) ? code : nil
}

/// The BCP-47 tag for a language code Whisper identified.
func bcp47Language(fromWhisper code: String) -> String {
    code == "jw" ? "jv" : code
}

/// The files of the three Core ML models WhisperKit loads, relative to a model folder.
let whisperModelRequiredFiles: [String] = ["MelSpectrogram", "AudioEncoder", "TextDecoder"].flatMap { name in
    ["coremldata.bin", "model.mil", "weights/weight.bin"].map { "\(name).mlmodelc/\($0)" }
}

/// A Whisper model folder holds the three Core ML models WhisperKit loads. Escuta renames a
/// folder into place only once all its files are linked, so this also catches a folder
/// another tool left half done.
func whisperModelFolderIsComplete(_ folder: URL) -> Bool {
    missingFiles(whisperModelRequiredFiles, in: folder).isEmpty
}

/// The entries of `files` with nothing at their path under `folder`. A link whose blob
/// is gone counts as missing.
func missingFiles(_ files: [String], in folder: URL) -> [String] {
    files.filter { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
}

// MARK: - Doctor

/// The Whisper model and its tokenizer as `escuta --doctor` reports them, from the pinned
/// snapshots in the Hub cache at `hub`. It only reads, so it never downloads.
func whisperKitModelReports(model: WhisperKitModel, hub: URL) -> [ModelReport] {
    [
        hubFolderReport(
            name: "Whisper \(model.id)",
            format: "Core ML, \(whisperKitModelRepository.repo)",
            snapshot: whisperKitModelRepository,
            folder: model.folder,
            requiredFiles: whisperModelRequiredFiles,
            hub: hub
        ),
        hubFolderReport(
            name: "Whisper tokenizer",
            format: "JSON, \(model.tokenizer.repo)",
            snapshot: model.tokenizer,
            folder: "",
            requiredFiles: whisperTokenizerFiles.sorted(),
            hub: hub
        ),
    ]
}

/// One folder of a pinned snapshot. A run downloads into the pinned commit only, so a
/// copy at another commit is reported as the cached revision of a model that is not
/// installed. Its identical files are reused from the blobs when the run downloads.
func hubFolderReport(
    name: String,
    format: String,
    snapshot: HubRepoSnapshot,
    folder: String,
    requiredFiles: [String],
    hub: URL
) -> ModelReport {
    let pinned = snapshot.directory(hub: hub)
    let directory = folder.isEmpty ? pinned : pinned.appendingPathComponent(folder, isDirectory: true)
    var report = ModelReport(
        engine: .whisperkit, name: name, format: format, status: .notInstalled,
        path: directory.path, pinnedRevision: snapshot.revision)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        let snapshots = pinned.deletingLastPathComponent()
        let others = (try? FileManager.default.contentsOfDirectory(atPath: snapshots.path)) ?? []
        report.cachedRevision = others.sorted().first { revision in
            let other = snapshots.appendingPathComponent(revision, isDirectory: true)
            return missingFiles(requiredFiles, in: folder.isEmpty ? other : other.appendingPathComponent(folder)).isEmpty
        }
        report.note = "The next run downloads it."
        return report
    }
    report.cachedRevision = snapshot.revision
    report.sizeBytes = resolvedDirectorySize(at: directory)
    report.missing = missingFiles(requiredFiles, in: directory)
    if report.missing.isEmpty {
        report.status = .installed
    } else {
        report.status = .incomplete
        report.note = "The next run downloads the missing files."
    }
    return report
}

/// The `model` option of `whisperkit` as a run would resolve it, for doctor. The default
/// model stands in when the options do not resolve.
func doctorWhisperKitModel(_ reports: [EngineOptionsReport]) -> WhisperKitModel {
    let option = reports.first { $0.engine == .whisperkit }?.options.first { $0.spec.key == WhisperKitEngine.OptionKey.model }
    if case .string(let id)? = option?.value, let model = WhisperKitModel.named(id) { return model }
    return WhisperKitModel.named(WhisperKitEngine.defaultModel)!
}

/// One pinned folder of the Hub cache that Whisper loads from: the Core ML model or
/// its tokenizer.
struct WhisperModelFolder: Dependency {
    let name: String
    let snapshot: HubRepoSnapshot
    let folder: String
    let include: @Sendable (HubFile) -> Bool
    let isComplete: @Sendable (URL) -> Bool

    static func model(_ model: WhisperKitModel) -> WhisperModelFolder {
        WhisperModelFolder(
            name: "Whisper \(model.id)",
            snapshot: whisperKitModelRepository,
            folder: model.folder,
            // Some folders also hold the uncompiled .mlpackage, which WhisperKit does
            // not read.
            include: { !$0.path.contains(".mlpackage/") },
            isComplete: whisperModelFolderIsComplete
        )
    }

    static func tokenizer(_ model: WhisperKitModel) -> WhisperModelFolder {
        WhisperModelFolder(
            name: "Whisper tokenizer \(model.tokenizer.repo)",
            snapshot: model.tokenizer,
            folder: "",
            include: { whisperTokenizerFiles.contains($0.path) },
            isComplete: { root in
                whisperTokenizerFiles.allSatisfy {
                    FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
                }
            }
        )
    }

    /// Where the folder is in the Hub cache `hub`.
    func directory(hub: URL) -> URL {
        let root = snapshot.directory(hub: hub)
        return folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
    }

    /// The check `HubDownloader` makes before it lists anything, so a complete folder
    /// is used without any request.
    func check() async throws -> Bool {
        isComplete(directory(hub: HubDownloader().hub))
    }

    func fetch() async throws {
        do {
            _ = try await HubDownloader().folder(snapshot, folder: folder, include: include, isComplete: isComplete, notice: {})
        } catch HubDownloadError.unreachable(let error) {
            throw error
        } catch let error as HubDownloadError {
            throw AppError.dependencyUnavailable(name: name, reason: error.description)
        }
    }
}

/// Load and warm Whisper and its tokenizer from the folders `WhisperModelFolder` filled.
private func loadWhisperKit(_ model: WhisperKitModel, language: String?) async throws -> WhisperRecognizer {
    let hub = HubDownloader().hub
    let folder = WhisperModelFolder.model(model).directory(hub: hub)
    let tokenizer = WhisperModelFolder.tokenizer(model).directory(hub: hub)

    // verbose false turns WhisperKit's logging off, which would otherwise print
    // transcript text.
    let kit = try await WhisperKit(WhisperKitConfig(
        modelFolder: folder.path,
        tokenizerFolder: tokenizer,
        verbose: false,
        logLevel: .none,
        load: true,
        download: false
    ))
    let whisper = WhisperRecognizer(kit: kit)
    // Core ML pays a one-time cost on each model's first prediction, and language
    // identification runs one more decoder pass. Paying both here keeps them off the
    // first utterance.
    _ = try await whisper.recognize([Float](repeating: 0, count: WhisperKit.sampleRate), language: language)
    return whisper
}

/// Whisper transcription of one utterance at a time.
///
/// Unchecked because WhisperKit is a non-Sendable class. It is safe to share, as
/// WhisperKit itself runs concurrent transcriptions on one instance
/// (`transcribeWithOptions`), each with its own decoder state.
final class WhisperRecognizer: @unchecked Sendable {
    private let kit: WhisperKit

    init(kit: WhisperKit) {
        self.kit = kit
    }

    func recognize(_ samples: [Float], language: String?) async throws -> RecognizedUtterance {
        let options = whisperDecodingOptions(language: language)
        let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        return recognizedUtterance(
            text: results.map(\.text).joined(separator: " "),
            words: results.flatMap(\.allWords),
            identifiedLanguage: language == nil ? results.first?.language : nil
        )
    }
}

/// How Escuta asks WhisperKit to decode one utterance.
func whisperDecodingOptions(language: String?) -> DecodingOptions {
    DecodingOptions(
        task: .transcribe,
        language: language,
        temperature: 0,
        usePrefillPrompt: true,
        detectLanguage: language == nil,
        skipSpecialTokens: true,
        // The utterance is one stretch of speech, so one window decodes it. Timestamp
        // tokens would only let WhisperKit decode the tail of the window again.
        withoutTimestamps: true,
        // Word timings give the span of actual speech and a probability per word.
        wordTimestamps: true,
        // WhisperKit clips the last second of a window against hallucinations at the
        // end of a long file, which would drop an utterance shorter than that.
        windowClipTime: 0,
        chunkingStrategy: ChunkingStrategy.none
    )
}

/// Map WhisperKit's result onto what the utterance session needs. Each word becomes one
/// token whose confidence is WhisperKit's word probability, the geometric mean of the
/// word's token probabilities. Without word timings no confidence is given.
/// `identifiedLanguage` is Whisper's code for the language it identified, nil when it
/// was told the language.
func recognizedUtterance(text: String, words: [WordTiming], identifiedLanguage: String?) -> RecognizedUtterance {
    RecognizedUtterance(
        text: text,
        tokens: words.map {
            RecognizedToken(start: Double($0.start), end: Double($0.end), confidence: Double($0.probability))
        },
        lang: identifiedLanguage.map(bcp47Language(fromWhisper:))
    )
}
