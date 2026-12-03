import ArgumentParser
import FluidAudio
import Foundation
import Testing
@testable import App

private let configPath = "/tmp/escuta-test/config.json"

private func configFile(_ json: String) throws -> EngineConfigFile {
    try EngineConfigFile.parse(Data(json.utf8), path: configPath)
}

/// The code defaults of `engine`, for tests that build an engine.
func defaultEngineOptions(_ engine: EngineKind) -> EngineOptions {
    EngineOptions(
        engine: engine,
        resolved: engine.optionSchema.map { ResolvedEngineOption(spec: $0, value: $0.defaultValue, source: .default) }
    )
}

private func resolve(
    _ engine: EngineKind,
    config json: String = "{}",
    cli assignments: [String] = []
) throws -> EngineOptions {
    try resolveEngineOptions(engine: engine, configFile: configFile(json), assignments: assignments)
}

/// Value and source of every option, keyed by option key.
private func effective(_ options: EngineOptions) -> [String: String] {
    Dictionary(uniqueKeysWithValues: options.resolved.map { ($0.spec.key, "\($0.value) \($0.source.rawValue)") })
}

/// The description of the AppError `body` throws, or nil when it throws something
/// else or nothing.
private func configError(_ body: () throws -> Any) -> String? {
    do {
        _ = try body()
        return nil
    } catch let error as AppError {
        return error.description
    } catch {
        return nil
    }
}

/// The ValidationError message `body` throws, or nil when it throws something else or
/// nothing.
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

private let parakeetKeys = [
    "min-silence", "min-silence-floor", "silence-decay-start", "silence-decay-end",
    "max-utterance", "cut-lookback", "pre-roll", "post-roll", "vad-threshold",
    "segmenter", "energy-threshold",
]

private func listsEveryParakeetOption(_ message: String?) -> Bool {
    guard let message else { return false }
    return parakeetKeys.allSatisfy { message.contains($0) } && message.contains("0.032 to 5")
}

private let doubleSpec = EngineOptionSpec(key: "gain", kind: .double(default: 1, range: 0.5...2), summary: "")
private let intSpec = EngineOptionSpec(key: "beams", kind: .int(default: 1, range: 1...8), summary: "")
private let boolSpec = EngineOptionSpec(key: "punctuate", kind: .bool(default: true), summary: "")
private let choiceSpec = EngineOptionSpec(
    key: "model", kind: .choice(default: "base", allowed: ["tiny", "base"]), summary: "")

private func refuses(_ body: () throws -> EngineOptionValue) -> String? {
    do {
        _ = try body()
        return nil
    } catch let problem as EngineOptionProblem {
        return problem.reason
    } catch {
        return nil
    }
}

@Suite("Engine options")
struct EngineOptionsTests {
    // MARK: Types

    @Test func doubleParsesFromTheCommandLineAndTheFile() throws {
        #expect(try doubleSpec.parse("0.75") == .double(0.75))
        #expect(try doubleSpec.parse("2") == .double(2))
        #expect(try doubleSpec.accept(json: NSNumber(value: 0.75)) == .double(0.75))
        // A JSON integer is still a number.
        #expect(try doubleSpec.accept(json: NSNumber(value: 1)) == .double(1))
        #expect(refuses { try doubleSpec.parse("fast") } == "gain takes a number from 0.5 to 2, got \"fast\".")
        #expect(refuses { try doubleSpec.parse("nan") } != nil)
        #expect(refuses { try doubleSpec.parse("3") } == "gain takes a number from 0.5 to 2, got 3.")
        #expect(refuses { try doubleSpec.accept(json: kCFBooleanTrue!) } == "gain takes a number from 0.5 to 2, got true.")
        #expect(refuses { try doubleSpec.accept(json: "1") } == "gain takes a number from 0.5 to 2, got \"1\".")
    }

    @Test func intParsesFromTheCommandLineAndTheFile() throws {
        #expect(try intSpec.parse("4") == .int(4))
        #expect(try intSpec.accept(json: NSNumber(value: 4)) == .int(4))
        #expect(refuses { try intSpec.parse("4.5") } != nil)
        #expect(refuses { try intSpec.accept(json: NSNumber(value: 4.5)) } == "beams takes an integer from 1 to 8, got 4.5.")
        #expect(refuses { try intSpec.parse("9") } == "beams takes an integer from 1 to 8, got 9.")
        #expect(refuses { try intSpec.accept(json: kCFBooleanFalse!) } != nil)
    }

    @Test func boolParsesFromTheCommandLineAndTheFile() throws {
        #expect(try boolSpec.parse("true") == .bool(true))
        #expect(try boolSpec.parse("false") == .bool(false))
        #expect(try boolSpec.accept(json: kCFBooleanFalse!) == .bool(false))
        #expect(refuses { try boolSpec.parse("yes") } == "punctuate takes true or false, got \"yes\".")
        // NSNumber 1 bridges to Bool, so a number must not pass as one.
        #expect(refuses { try boolSpec.accept(json: NSNumber(value: 1)) } == "punctuate takes true or false, got 1.")
    }

    @Test func choiceParsesFromTheCommandLineAndTheFile() throws {
        #expect(try choiceSpec.parse("tiny") == .string("tiny"))
        #expect(try choiceSpec.accept(json: "base") == .string("base"))
        #expect(refuses { try choiceSpec.parse("large") } == "model takes one of tiny, base, got \"large\".")
        #expect(refuses { try choiceSpec.accept(json: NSNumber(value: 1)) } != nil)
    }

    // MARK: Layers

    @Test func codeDefaultsApplyWithoutConfigOrFlags() throws {
        let options = try resolve(.parakeet)
        #expect(effective(options) == [
            "min-silence": "0.5 default",
            "min-silence-floor": "0.15 default",
            "silence-decay-start": "2 default",
            "silence-decay-end": "6 default",
            "max-utterance": "14 default",
            "cut-lookback": "3 default",
            "pre-roll": "0.5 default",
            "post-roll": "0.1 default",
            "vad-threshold": "0.6 default",
            "segmenter": "silero default",
            "energy-threshold": "-40 default",
        ])
        #expect(options.resolved.map(\.spec.key) == parakeetKeys)
    }

    @Test func configOverridesDefaultsAndTheCommandLineOverridesBoth() throws {
        let options = try resolve(
            .parakeet,
            config: #"{"engines": {"parakeet": {"min-silence": 0.4, "pre-roll": 0.3}}}"#,
            cli: ["min-silence=0.7", "vad-threshold=0.6", "vad-threshold=0.7"]
        )
        #expect(effective(options) == [
            "min-silence": "0.7 cli",
            "min-silence-floor": "0.15 default",
            "silence-decay-start": "2 default",
            "silence-decay-end": "6 default",
            "max-utterance": "14 default",
            "cut-lookback": "3 default",
            "pre-roll": "0.3 config",
            "post-roll": "0.1 default",
            // The last of a repeated flag wins.
            "vad-threshold": "0.7 cli",
            "segmenter": "silero default",
            "energy-threshold": "-40 default",
        ])
        #expect(options.double("min-silence") == 0.7)
    }

    @Test func otherTopLevelKeysAreIgnored() throws {
        let options = try resolve(.parakeet, config: #"{"later": {"anything": 1}}"#)
        #expect(options.resolved.allSatisfy { $0.source == .default })
    }

    // MARK: Config file errors

    @Test func malformedJSONNamesTheFile() {
        let message = configError { try configFile(#"{"engines": "#) }
        #expect(message?.hasPrefix("Config file \(configPath): it is not valid JSON") == true)
        #expect(configError { try configFile("[1]") }?.contains("must be a JSON object, got an array") == true)
        #expect(configError { try configFile(#"{"engines": []}"#) }?.contains("\"engines\" must be an object") == true)
    }

    @Test func unknownEngineInFileFailsWhicheverEngineRuns() {
        for engine in EngineKind.allCases {
            let message = configError { try resolve(engine, config: #"{"engines": {"whisper": {}}}"#) }
            #expect(message == "Config file \(configPath): \"engines\" names unknown engine \"whisper\". Known engines: apple, parakeet, whisperkit, external.")
        }
    }

    @Test func unknownKeyInFileListsTheValidKeys() {
        let message = configError {
            try resolve(.parakeet, config: #"{"engines": {"parakeet": {"min-silense": 0.4}}}"#)
        }
        #expect(message?.hasPrefix("Config file \(configPath): engine parakeet has no option \"min-silense\".") == true)
        #expect(listsEveryParakeetOption(message))
    }

    @Test func wrongTypeInFileNamesTheEngineAndOption() {
        let message = configError {
            try resolve(.parakeet, config: #"{"engines": {"parakeet": {"min-silence": "0.4"}}}"#)
        }
        #expect(message?.hasPrefix(
            "Config file \(configPath): engine parakeet: min-silence takes a number from 0.032 to 5, got \"0.4\".") == true)
        #expect(listsEveryParakeetOption(message))
        #expect(configError { try resolve(.parakeet, config: #"{"engines": {"parakeet": 0.4}}"#) }?
            .contains("engine parakeet must be an object of options, got 0.4") == true)
    }

    @Test func outOfRangeInFileNamesTheRange() {
        let message = configError {
            try resolve(.parakeet, config: #"{"engines": {"parakeet": {"max-utterance": 20}}}"#)
        }
        #expect(message?.hasPrefix(
            "Config file \(configPath): engine parakeet: max-utterance takes a number from 1 to 14, got 20.") == true)
        #expect(listsEveryParakeetOption(message))
    }

    @Test func onlyTheSelectedEnginesSectionIsChecked() throws {
        let config = #"{"engines": {"apple": {"bogus": 1}, "parakeet": {"min-silence": 0.4}}}"#
        #expect(try resolve(.parakeet, config: config).double("min-silence") == 0.4)
        #expect(configError { try resolve(.apple, config: config) }
            == "Config file \(configPath): engine apple has no options.")
    }

    @Test func missingFileIsNotCreated() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("escuta-\(UUID().uuidString)")
        let path = directory.appendingPathComponent("config.json").path
        let file = try EngineConfigFile.load(path: path)
        #expect(!file.exists)
        #expect(try file.values(for: .parakeet).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func existingFileIsRead() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("escuta-\(UUID().uuidString).json").path
        try Data(#"{"engines": {"parakeet": {"pre-roll": 1}}}"#.utf8).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let file = try EngineConfigFile.load(path: path)
        #expect(file.exists)
        #expect(try file.values(for: .parakeet) == ["pre-roll": .double(1)])
    }

    @Test func directoryInPlaceOfTheFileIsAnError() {
        let path = FileManager.default.temporaryDirectory.path
        #expect(configError { try EngineConfigFile.load(path: path) } == "Config file \(path): it is a directory, not a JSON file.")
    }

    @Test func configPathFollowsEscutaConfigThenXDGThenHome() {
        let home = "/Users/someone"
        #expect(engineConfigFilePath(environment: [:], homeDirectory: home) == "/Users/someone/.config/escuta/config.json")
        #expect(engineConfigFilePath(environment: ["XDG_CONFIG_HOME": "/x"], homeDirectory: home) == "/x/escuta/config.json")
        #expect(engineConfigFilePath(
            environment: ["XDG_CONFIG_HOME": "/x", "ESCUTA_CONFIG": "/y/escuta.json"], homeDirectory: home) == "/y/escuta.json")
        // Empty counts as unset, as with ${VAR:-default}.
        #expect(engineConfigFilePath(
            environment: ["XDG_CONFIG_HOME": "", "ESCUTA_CONFIG": ""], homeDirectory: home) == "/Users/someone/.config/escuta/config.json")
    }

    // MARK: Command line errors

    @Test func assignmentWithoutEqualsIsRejected() {
        let message = validationMessage { try resolve(.parakeet, cli: ["min-silence"]) }
        #expect(message?.hasPrefix("--engine-option min-silence: expected key=value.") == true)
        #expect(listsEveryParakeetOption(message))
    }

    @Test func unknownKeyOnTheCommandLineListsTheValidKeys() {
        let message = validationMessage { try resolve(.parakeet, cli: ["min-silense=0.4"]) }
        #expect(message?.hasPrefix("--engine-option min-silense=0.4: engine parakeet has no option \"min-silense\".") == true)
        #expect(listsEveryParakeetOption(message))
    }

    @Test func wrongTypeOnTheCommandLineNamesTheRange() {
        let message = validationMessage { try resolve(.parakeet, cli: ["min-silence=short"]) }
        #expect(message?.hasPrefix(
            "--engine-option min-silence=short: min-silence takes a number from 0.032 to 5, got \"short\".") == true)
        #expect(listsEveryParakeetOption(message))
    }

    @Test func outOfRangeOnTheCommandLineNamesTheRange() {
        let message = validationMessage { try resolve(.parakeet, cli: ["min-silence=0.01"]) }
        #expect(message?.hasPrefix(
            "--engine-option min-silence=0.01: min-silence takes a number from 0.032 to 5, got 0.01.") == true)
        #expect(listsEveryParakeetOption(message))
    }

    // MARK: Default engine

    @Test func configDefaultEngineAppliesUnlessTheCommandLineSetsOne() throws {
        let file = try configFile(#"{"defaults": {"engine": "parakeet"}}"#)
        #expect(resolveEngineSelection(cli: nil, configFile: file) == (.parakeet, .config))
        #expect(resolveEngineSelection(cli: .apple, configFile: file) == (.apple, .cli))
        #expect(resolveEngineSelection(cli: nil, configFile: try configFile("{}")) == (.parakeet, .default))
        #expect(resolveEngineSelection(cli: nil, configFile: nil) == (.parakeet, .default))
    }

    @Test func configDefaultEngineTakesAnExternalCommand() throws {
        let file = try configFile(#"{"defaults": {"engine": "external:~/bin/my engine"}}"#)
        #expect(file.defaultEngine == .external(command: "~/bin/my engine"))
        #expect(resolveEngineSelection(cli: nil, configFile: file).selection.flagValue == "external:~/bin/my engine")
    }

    @Test func configDefaultEngineIsChecked() {
        func message(_ json: String) -> String? {
            configError { try configFile(json) }
        }
        let takes = "Config file \(configPath): \"defaults\": engine takes one of apple, parakeet, whisperkit, external:<cmd>, got"
        #expect(message(#"{"defaults": {"engine": "whisper"}}"#) == "\(takes) \"whisper\".")
        #expect(message(#"{"defaults": {"engine": 3}}"#) == "\(takes) 3.")
        #expect(message(#"{"defaults": {"engine": "external"}}"#) == "\(takes) \"external\".")
        #expect(message(#"{"defaults": {"engine": "external:"}}"#) == "\(takes) \"external:\".")
        #expect(message(#"{"defaults": "parakeet"}"#)
            == "Config file \(configPath): \"defaults\" must be an object, got \"parakeet\".")
        #expect(message(#"{"defaults": {"engine": "parakeet", "src": "en-US"}}"#)
            == "Config file \(configPath): \"defaults\" has no key \"src\". Known keys: engine.")
    }

    /// The engine options and the `--src` rules follow the engine the config chose, as
    /// `runListen` resolves them.
    @Test func configDefaultEngineDrivesOptionsAndSourceRules() throws {
        let file = try configFile(#"{"defaults": {"engine": "parakeet"}, "engines": {"parakeet": {"pre-roll": 0.3}}}"#)
        let engine = resolveEngineSelection(cli: nil, configFile: file).selection.kind
        let options = try resolveEngineOptions(engine: engine, configFile: file, assignments: ["min-silence=0.4"])
        #expect(effective(options)["pre-roll"] == "0.3 config")
        #expect(effective(options)["min-silence"] == "0.4 cli")
        let languages = try resolveSourceLanguages(engine: engine, src: nil, dst: nil, systemDefaultSource: "ja-JP")
        #expect(languages.sourceLocales.map { $0.identifier(.bcp47) } == ["und"])
    }

    // MARK: Doctor

    @Test func doctorAppliesFlagsToTheSelectedEngineOnly() throws {
        let file = try configFile(#"{"engines": {"parakeet": {"pre-roll": 0.3}}}"#)
        let reports = engineOptionsReports(configFile: file, selected: .apple, assignments: ["min-silence=0.4"])
        #expect(reports.map(\.engine) == [.apple, .parakeet, .whisperkit, .external])
        #expect(reports[0].error == "--engine-option min-silence=0.4: engine apple has no options.")
        #expect(reports[1].error == nil)
        #expect(reports[1].options.first { $0.spec.key == "pre-roll" }?.source == .config)
        #expect(reports[1].options.first { $0.spec.key == "min-silence" }?.source == .default)

        let selected = engineOptionsReports(configFile: file, selected: .parakeet, assignments: ["min-silence=0.4"])
        #expect(selected[1].options.first { $0.spec.key == "min-silence" }?.source == .cli)
    }

    @Test func doctorResolvesNoEngineWhenTheFileFailedToLoad() {
        let reports = engineOptionsReports(configFile: nil, selected: .parakeet, assignments: [])
        #expect(reports.allSatisfy { $0.options.isEmpty && $0.error != nil })
    }

    // MARK: external

    /// Config keys come first in key order, then CLI keys in the order first given. A
    /// key set in both takes its CLI value and position, and a repeated CLI key keeps
    /// its first position with its last value. Every value is text.
    @Test func externalPassesOptionsThroughInAStableOrder() throws {
        let options = try resolve(
            .external,
            config: #"{"engines": {"external": {"model": "/m", "beam": 4, "fast": true, "temperature": 0.5}}}"#,
            cli: ["threads=2", "beam=8", "threads=3", "empty="]
        )
        #expect(options.resolved.isEmpty)
        #expect(options.passthrough == [
            PassthroughEngineOption(key: "fast", value: "true", source: .config),
            PassthroughEngineOption(key: "model", value: "/m", source: .config),
            PassthroughEngineOption(key: "temperature", value: "0.5", source: .config),
            PassthroughEngineOption(key: "threads", value: "3", source: .cli),
            PassthroughEngineOption(key: "beam", value: "8", source: .cli),
            PassthroughEngineOption(key: "empty", value: "", source: .cli),
        ])
    }

    @Test func externalRejectsKeysItCannotPass() {
        #expect(validationMessage { try resolve(.external, cli: ["beam"]) } == "--engine-option beam: expected key=value.")
        #expect(validationMessage { try resolve(.external, cli: ["=4"]) }?.contains("the key is empty") == true)
        #expect(validationMessage { try resolve(.external, cli: ["--beam=4"]) }?.contains("without leading dashes") == true)
        #expect(validationMessage { try resolve(.external, cli: ["be am=4"]) }?.contains("contains a space") == true)
        #expect(validationMessage { try resolve(.external, cli: ["lang=en"]) }
            == "--engine-option lang=en: Escuta sets --lang itself, from the channel and --src.")
        #expect(configError { try resolve(.external, config: #"{"engines": {"external": {"channel": "mic"}}}"#) }
            == "Config file \(configPath): engine external: Escuta sets --channel itself, from the channel and --src.")
    }

    @Test func externalConfigValuesMustBeScalars() {
        #expect(configError { try resolve(.external, config: #"{"engines": {"external": {"beam": [4]}}}"#) }
            == "Config file \(configPath): engine external: beam takes a string, a number or a boolean, got an array.")
        #expect(configError { try resolve(.external, config: #"{"engines": {"external": {"beam": null}}}"#) }?
            .contains("got null") == true)
        #expect(configError { try resolve(.external, config: #"{"engines": {"external": 4}}"#) }
            == "Config file \(configPath): engine external must be an object of options, got 4.")
    }

    /// The doctor lists the passthrough options of external, with CLI options only for
    /// the selected engine.
    @Test func doctorListsExternalPassthroughOptions() throws {
        let file = try configFile(#"{"engines": {"external": {"model": "/m"}}}"#)
        let reports = engineOptionsReports(configFile: file, selected: .external, assignments: ["beam=4"])
        let external = try #require(reports.first { $0.engine == .external })
        #expect(external.error == nil)
        #expect(external.passthrough.map(\.key) == ["model", "beam"])
        #expect(external.passthrough.map(\.source) == [.config, .cli])
    }

    // MARK: Engines

    @Test func appleDeclaresNoOptions() throws {
        #expect(EngineKind.apple.optionSchema.isEmpty)
        #expect(try resolve(.apple).resolved.isEmpty)
        #expect(validationMessage { try resolve(.apple, cli: ["min-silence=0.4"]) }
            == "--engine-option min-silence=0.4: engine apple has no options.")
    }

    /// Options that predate adaptive endpointing keep their defaults, so a config file
    /// written for them still reads the same way, except vad-threshold, which now
    /// applies to 32 ms windows (docs/bench/parakeet-endpointing.md).
    @Test func parakeetDefaultsKeepThePreviousOptions() throws {
        let settings = try sileroSettings(ParakeetEngine(hint: nil, options: defaultEngineOptions(.parakeet)).segmenter)
        #expect(settings.minSilenceSeconds == 0.5)
        #expect(settings.maxUtteranceSeconds == 14)
        #expect(settings.preRollSeconds == 0.5)
        #expect(settings.speechThreshold == 0.6)
    }

    @Test func parakeetOptionsReachTheEngine() throws {
        let options = try resolve(
            .parakeet,
            cli: [
                "min-silence=0.3", "min-silence-floor=0.1", "silence-decay-start=2", "silence-decay-end=8",
                "max-utterance=10", "cut-lookback=1.5", "pre-roll=0.2", "post-roll=0.2", "vad-threshold=0.7",
            ])
        let settings = try sileroSettings(ParakeetEngine(hint: nil, options: options).segmenter)
        #expect(settings.minSilenceSeconds == 0.3)
        #expect(settings.minSilenceFloorSeconds == 0.1)
        #expect(settings.silenceDecayStartSeconds == 2)
        #expect(settings.silenceDecayEndSeconds == 8)
        #expect(settings.maxUtteranceSeconds == 10)
        #expect(settings.cutLookbackSeconds == 1.5)
        #expect(settings.preRollSeconds == 0.2)
        #expect(settings.postRollSeconds == 0.2)
        #expect(settings.speechThreshold == 0.7)
    }
}
