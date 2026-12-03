import ArgumentParser
import Foundation
import Testing
import WhisperKit
@testable import App

private let configPath = "/tmp/escuta-test/config.json"

private func resolve(config json: String = "{}", cli assignments: [String] = []) throws -> EngineOptions {
    try resolveEngineOptions(
        engine: .whisperkit,
        configFile: EngineConfigFile.parse(Data(json.utf8), path: configPath),
        assignments: assignments
    )
}

private func engine(src: String? = nil, cli assignments: [String] = []) throws -> WhisperKitEngine {
    try WhisperKitEngine(source: src.map { Locale(identifier: $0) }, options: resolve(cli: assignments))
}

private func validationMessage(_ body: () throws -> Any) -> String? {
    do {
        _ = try body()
        return nil
    } catch let error as ValidationError {
        return error.message
    } catch {
        return nil
    }
}

@Suite("WhisperKit engine, model-free parts")
struct WhisperKitEngineTests {
    // MARK: Options

    @Test func modelDefaultsToTheMeasuredChoice() throws {
        let options = try resolve()
        #expect(options.string("model") == WhisperKitEngine.defaultModel)
        #expect(options.resolved.first?.source == .default)
        #expect(WhisperKitModel.named(WhisperKitEngine.defaultModel) != nil)
    }

    @Test func modelComesFromTheConfigThenTheCommandLine() throws {
        let config = #"{"engines": {"whisperkit": {"model": "small"}}}"#
        #expect(try resolve(config: config).string("model") == "small")
        let both = try resolve(config: config, cli: ["model=base.en"])
        #expect(both.string("model") == "base.en")
        #expect(both.resolved.first { $0.spec.key == "model" }?.source == .cli)
    }

    @Test func modelOutsideTheCatalogIsRejectedWithTheList() {
        let message = validationMessage { try resolve(cli: ["model=large-v9"]) }
        #expect(message?.hasPrefix("--engine-option model=large-v9: model takes one of tiny, tiny.en,") == true)
        #expect(message?.contains("large-v3-v20240930_turbo_632MB") == true)
        #expect(message?.contains("Options of engine whisperkit:") == true)

        do {
            _ = try resolve(config: #"{"engines": {"whisperkit": {"model": 3}}}"#)
            Issue.record("a number is not a model")
        } catch let error as AppError {
            #expect(error.description.contains("engine whisperkit: model takes one of tiny,"))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    /// whisperkit shares parakeet's endpointing keys and defaults, and allows longer
    /// utterances because Whisper encodes 30 s windows.
    @Test func endpointingMatchesParakeetUpToTheLongerWindow() throws {
        let keys = WhisperKitEngine.optionSchema.map(\.key)
        #expect(keys == ["model"] + ParakeetEngine.optionSchema.map(\.key))
        let whisper = try sileroSettings(engine().segmenter)
        let parakeet = try sileroSettings(ParakeetEngine(hint: nil, options: defaultEngineOptions(.parakeet)).segmenter)
        #expect(whisper.minSilenceSeconds == parakeet.minSilenceSeconds)
        #expect(whisper.maxUtteranceSeconds == 14)
        #expect(whisper.speechThreshold == parakeet.speechThreshold)
        #expect(whisper.silenceThreshold == parakeet.silenceThreshold)
        #expect(whisper.frameSize == SileroWindowModel.windowSize)

        #expect(try sileroSettings(engine(cli: ["max-utterance=25"]).segmenter).maxUtteranceSeconds == 25)
        #expect(validationMessage { try resolve(cli: ["max-utterance=30"]) }?
            .hasPrefix("--engine-option max-utterance=30: max-utterance takes a number from 1 to 29") == true)
        #expect(validationMessage {
            try resolveEngineOptions(
                engine: .parakeet, configFile: EngineConfigFile.parse(Data("{}".utf8), path: configPath),
                assignments: ["max-utterance=25"])
        } != nil)
    }

    // MARK: Models

    @Test func modelIdsResolveToRepositoryFoldersAndTokenizers() throws {
        let turbo = try #require(WhisperKitModel.named("large-v3-v20240930_turbo_632MB"))
        #expect(turbo.folder == "openai_whisper-large-v3-v20240930_turbo_632MB")
        #expect(turbo.tokenizer == HubRepoSnapshot(
            repo: "openai/whisper-large-v3", revision: "06f233fe06e710322aca913c1bc4249a0d71fce1"))
        #expect(!turbo.isEnglishOnly)

        let tinyEn = try #require(WhisperKitModel.named("tiny.en"))
        #expect(tinyEn.folder == "openai_whisper-tiny.en")
        #expect(tinyEn.tokenizer.repo == "openai/whisper-tiny.en")
        #expect(tinyEn.isEnglishOnly)

        #expect(WhisperKitModel.named("large-v2") == nil)
    }

    /// Every revision is a full commit, so no upstream push changes a model or a
    /// tokenizer. Reading `tokenizer` traps when a model has no pinned tokenizer.
    @Test func everyModelIsPinned() {
        func isCommit(_ revision: String) -> Bool {
            revision.count == 40 && revision.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        }
        #expect(whisperKitModelRepository.repo == "argmaxinc/whisperkit-coreml")
        #expect(isCommit(whisperKitModelRepository.revision))
        for model in WhisperKitModel.all {
            #expect(isCommit(model.tokenizer.revision), "\(model.id)")
        }
        #expect(Set(WhisperKitModel.all.map(\.id)).count == WhisperKitModel.all.count)
    }

    // MARK: Language

    @Test func srcBecomesWhispersLanguageCode() throws {
        #expect(whisperLanguageCode(for: Locale(identifier: "pt-BR")) == "pt")
        #expect(whisperLanguageCode(for: Locale(identifier: "en-US")) == "en")
        #expect(whisperLanguageCode(for: Locale(identifier: "ja-JP")) == "ja")
        #expect(whisperLanguageCode(for: Locale(identifier: "nb-NO")) == "no")
        #expect(whisperLanguageCode(for: Locale(identifier: "jv")) == "jw")
        #expect(whisperLanguageCode(for: Locale(identifier: "tlh")) == nil)
        #expect(bcp47Language(fromWhisper: "jw") == "jv")
        #expect(bcp47Language(fromWhisper: "pt") == "pt")

        #expect(try engine(src: "pt-BR").recognizer.language == "pt")
        #expect(try engine().recognizer.language == nil)
    }

    @Test func srcWhisperCannotTranscribeIsRejected() {
        #expect(validationMessage { try engine(src: "tlh") }
            == "Whisper cannot transcribe the language of --src tlh.")
        #expect(validationMessage { try engine(src: "pt-BR", cli: ["model=tiny.en"]) }
            == "Whisper model tiny.en is English only, so it cannot transcribe --src pt-BR. Pick a model without .en.")
        #expect(validationMessage { try engine(src: "en-GB", cli: ["model=tiny.en"]) } == nil)
    }

    // MARK: Decoding and results

    @Test func decodingDecodesOneWindowWithWordTimings() {
        let forced = whisperDecodingOptions(language: "pt")
        #expect(forced.language == "pt")
        #expect(!forced.detectLanguage)
        #expect(forced.withoutTimestamps)
        #expect(forced.wordTimestamps)
        #expect(forced.windowClipTime == 0)
        #expect(forced.temperature == 0)
        #expect(forced.skipSpecialTokens)

        let detected = whisperDecodingOptions(language: nil)
        #expect(detected.language == nil)
        #expect(detected.detectLanguage)
    }

    /// Words become tokens with WhisperKit's probability, so the segment span and
    /// confidence come from them. The identified language is reported in BCP-47.
    @Test func wordsGiveTheSpanConfidenceAndLanguage() throws {
        let words = [
            WordTiming(word: " Olá", tokens: [1], start: 0.62, end: 0.9, probability: 0.95),
            WordTiming(word: " mundo.", tokens: [2, 3], start: 0.9, end: 1.4, probability: 0.55),
        ]
        let recognized = recognizedUtterance(text: " Olá mundo.", words: words, identifiedLanguage: "pt")
        #expect(recognized.lang == "pt")
        let utterance = Utterance(
            samples: [], startSample: 16000, endSample: 48000, decidedAtSample: 56000, cut: .silence, sampleRate: 16000)
        let segment = try #require(transcriptSegment(for: utterance, recognized: recognized))
        #expect(segment.text == "Olá mundo.")
        #expect(abs(segment.start! - 1.62) < 1e-6)
        #expect(abs(segment.end! - 2.4) < 1e-6)
        #expect(segment.lang == "pt")
        #expect(segment.confidence?.mean == 0.75)
        #expect(segment.confidence?.min == 0.55)
    }

    /// Without word timings there is no confidence and the utterance bounds stand in,
    /// and a language Whisper was told is not reported.
    @Test func noWordsMeansNoConfidence() throws {
        let recognized = recognizedUtterance(text: "Hi.", words: [], identifiedLanguage: nil)
        let utterance = Utterance(
            samples: [], startSample: 0, endSample: 8000, decidedAtSample: 16000, cut: .silence, sampleRate: 16000)
        let segment = try #require(transcriptSegment(for: utterance, recognized: recognized))
        #expect(segment.confidence == nil)
        #expect(segment.lang == nil)
        #expect(segment.start == 0)
        #expect(segment.end == 0.5)
    }

    @Test func modelFolderIsCompleteOnlyWithAllThreeModels() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("escuta-whisper-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            for file in ["coremldata.bin", "model.mil", "weights/weight.bin"] {
                let url = folder.appendingPathComponent("\(name).mlmodelc/\(file)")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
            }
        }
        #expect(whisperModelFolderIsComplete(folder))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("TextDecoder.mlmodelc/weights/weight.bin"))
        #expect(!whisperModelFolderIsComplete(folder))
    }
}
