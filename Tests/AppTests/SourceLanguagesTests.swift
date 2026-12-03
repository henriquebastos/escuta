import ArgumentParser
import Foundation
import Testing
@testable import App

private func resolve(_ engine: EngineKind, src: String?, dst: String? = nil) throws -> SourceLanguages {
    try resolveSourceLanguages(engine: engine, src: src, dst: dst, systemDefaultSource: "en-BR")
}

private func ids(_ locales: [Locale]?) -> [String]? {
    locales?.map { $0.identifier(.bcp47) }
}

/// The ValidationError message `body` throws, or nil when it throws something else
/// or nothing.
private func validationMessage(_ body: () throws -> SourceLanguages) -> String? {
    do {
        _ = try body()
        return nil
    } catch let error as ValidationError {
        return error.message
    } catch {
        return nil
    }
}

@Suite("Engine-specific --src / --dst rules")
struct SourceLanguagesTests {
    // MARK: apple

    @Test func appleWithoutSrcUsesTheSystemDefault() throws {
        let languages = try resolve(.apple, src: nil)
        #expect(ids(languages.sourceLocales) == ["en-BR"])
        #expect(languages.targetLocales == nil)
        #expect(languages.hint == nil)
    }

    @Test func appleTakesEveryExplicitSrcAsARequirement() throws {
        let languages = try resolve(.apple, src: "en-US, ja-JP", dst: "ja-JP,en-US")
        #expect(ids(languages.sourceLocales) == ["en-US", "ja-JP"])
        #expect(ids(languages.targetLocales) == ["ja-JP", "en-US"])
        #expect(languages.hint == nil)
    }

    /// --dst pairs with the default --src when --src is omitted, as before.
    @Test func appleDstPairsWithTheDefaultSrc() throws {
        let languages = try resolve(.apple, src: nil, dst: "ja-JP")
        #expect(ids(languages.sourceLocales) == ["en-BR"])
        #expect(ids(languages.targetLocales) == ["ja-JP"])
    }

    @Test func appleRejectsADstCountMismatch() {
        let message = validationMessage { try resolve(.apple, src: "en-US", dst: "ja-JP,fr-FR") }
        #expect(message?.contains("same number of locales") == true)
    }

    @Test func appleRejectsDuplicateAndEmptySrc() {
        #expect(validationMessage { try resolve(.apple, src: "en-US,en-US") }?.contains("duplicate") == true)
        #expect(validationMessage { try resolve(.apple, src: "en-US,") }?.contains("empty") == true)
    }

    // MARK: parakeet

    /// An explicit --src is both the hint and the src.lang label, and it is not checked
    /// against SpeechTranscriber (pl-PL is not one of its locales).
    @Test func parakeetExplicitSrcIsHintAndLabel() throws {
        let languages = try resolve(.parakeet, src: "pl-PL")
        #expect(ids(languages.sourceLocales) == ["pl-PL"])
        #expect(languages.hint?.identifier(.bcp47) == "pl-PL")
        #expect(languages.targetLocales == nil)
    }

    /// Without --src there is no hint and the label is "und", never the system default.
    @Test func parakeetWithoutSrcIsUndetermined() throws {
        let languages = try resolve(.parakeet, src: nil)
        #expect(ids(languages.sourceLocales) == ["und"])
        #expect(languages.hint == nil)
        #expect(languages.targetLocales == nil)
    }

    @Test func parakeetRejectsMoreThanOneSrc() {
        let message = validationMessage { try resolve(.parakeet, src: "en-US,pt-BR") }
        #expect(message?.contains("takes one --src locale (got 2)") == true)
    }

    @Test func parakeetDstNeedsAnExplicitSrc() {
        let message = validationMessage { try resolve(.parakeet, src: nil, dst: "en-US") }
        #expect(message?.contains("needs an explicit --src") == true)
    }

    @Test func parakeetDstPairsWithTheExplicitSrc() throws {
        let languages = try resolve(.parakeet, src: "pt-BR", dst: "en-US")
        #expect(ids(languages.sourceLocales) == ["pt-BR"])
        #expect(ids(languages.targetLocales) == ["en-US"])
        #expect(languages.hint?.identifier(.bcp47) == "pt-BR")
    }

    @Test func parakeetRejectsADstCountMismatch() {
        let message = validationMessage { try resolve(.parakeet, src: "pt-BR", dst: "en-US,ja-JP") }
        #expect(message?.contains("same number of locales") == true)
    }

    // MARK: whisperkit

    /// whisperkit follows the parakeet rules. Its message says --src is the language
    /// Whisper transcribes in, not only a hint.
    @Test func whisperKitSrcIsAnOptionalSingleLocale() throws {
        let explicit = try resolve(.whisperkit, src: "pt-BR", dst: "en-US")
        #expect(explicit.hint?.identifier(.bcp47) == "pt-BR")
        #expect(ids(explicit.targetLocales) == ["en-US"])
        let undetermined = try resolve(.whisperkit, src: nil)
        #expect(ids(undetermined.sourceLocales) == ["und"])
        #expect(undetermined.hint == nil)
        #expect(validationMessage { try resolve(.whisperkit, src: "en-US,pt-BR") }
            == "--engine whisperkit takes one --src locale (got 2). It does not require a language, so --src is the language Whisper transcribes in and the src.lang label.")
        #expect(validationMessage { try resolve(.whisperkit, src: nil, dst: "en-US") }
            == "--dst with --engine whisperkit needs an explicit --src, the language to translate from.")
    }

    // MARK: external

    /// external follows the parakeet rules, with its own name in the messages.
    @Test func externalSrcIsAnOptionalSingleLocale() throws {
        let explicit = try resolve(.external, src: "pt-BR", dst: "en-US")
        #expect(explicit.hint?.identifier(.bcp47) == "pt-BR")
        #expect(ids(explicit.targetLocales) == ["en-US"])
        let undetermined = try resolve(.external, src: nil)
        #expect(ids(undetermined.sourceLocales) == ["und"])
        #expect(undetermined.hint == nil)
        #expect(validationMessage { try resolve(.external, src: "en-US,pt-BR") }?
            .hasPrefix("--engine external takes one --src locale (got 2).") == true)
        #expect(validationMessage { try resolve(.external, src: nil, dst: "en-US") }
            == "--dst with --engine external needs an explicit --src, the language to translate from.")
    }

    // MARK: CLI

    /// CLI keeps --src and --engine nil when they are not given, so the rules can tell
    /// an explicit --src from the default and the config file can choose the engine.
    @Test func srcIsNilUnlessGiven() throws {
        #expect(try CLI.parse([]).src == nil)
        #expect(try CLI.parse(["--src", "pt-BR"]).src == "pt-BR")
        #expect(try CLI.parse([]).engine == nil)
        #expect(try CLI.parse(["--engine", "parakeet"]).engine == .parakeet)
        #expect(try CLI.parse(["--engine", "whisperkit"]).engine == .whisperkit)
    }

    /// external:<cmd> keeps the command as typed. A bare external, or one with no
    /// command, is refused by the parser.
    @Test func externalEngineTakesItsCommandAfterTheColon() throws {
        #expect(try CLI.parse(["--engine", "external:~/bin/engine-rs"]).engine == .external(command: "~/bin/engine-rs"))
        #expect(try CLI.parse(["--engine", "external:engine-rs"]).engine?.kind == .external)
        #expect(throws: (any Error).self) { try CLI.parse(["--engine", "external"]) }
        #expect(throws: (any Error).self) { try CLI.parse(["--engine", "external:"]) }
        #expect(throws: (any Error).self) { try CLI.parse(["--engine", "whisper"]) }
    }
}
