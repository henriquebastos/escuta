import ArgumentParser
import Foundation
import Testing
@testable import App

private let configPath = "/tmp/escuta-test/config.json"

private func resolve(
    _ engine: EngineKind = .parakeet,
    config json: String = "{}",
    cli assignments: [String] = []
) throws -> EngineOptions {
    try resolveEngineOptions(
        engine: engine, configFile: EngineConfigFile.parse(Data(json.utf8), path: configPath), assignments: assignments)
}

private func energySettings(_ segmenter: any Segmenter) throws -> UtteranceSegmenter.Settings {
    try #require(segmenter as? EnergySegmenter).settings
}

/// Keeps every window an analyzer saw.
private final class WindowRecorder: WindowAnalyzer {
    var windows: [AnalyzedWindow] = []
    func analyze(_ window: AnalyzedWindow) { windows.append(window) }
}

/// `seconds` of samples at a constant `amplitude`, whose level is 20·log10(amplitude) dBFS.
private func level(_ amplitude: Float, seconds: Double) -> [Float] {
    [Float](repeating: amplitude, count: Int(seconds * 16000))
}

@Suite("Segmenters")
struct SegmenterTests {
    // MARK: Options

    /// Both VAD engines take the segmenter choice and the energy threshold after the
    /// endpointing options, and the defaults keep Silero.
    @Test func bothEnginesDeclareTheSegmenterOptions() throws {
        for engine in [EngineKind.parakeet, .whisperkit] {
            let keys = engine.optionSchema.map(\.key)
            #expect(Array(keys.suffix(3)) == ["vad-threshold", "segmenter", "energy-threshold"])
            let options = try resolve(engine)
            #expect(options.value("segmenter") == .string("silero"))
            #expect(options.value("energy-threshold") == .double(-40))
            #expect(SegmenterKind(options: options) == .silero)
        }
        let spec = try #require(EngineKind.parakeet.optionSchema.first { $0.key == "energy-threshold" })
        #expect(spec.constraint == "a number from -80 to -10")
        #expect(throws: ValidationError.self) { try resolve(cli: ["segmenter=fixed"]) }
        #expect(throws: ValidationError.self) { try resolve(cli: ["segmenter=energy", "energy-threshold=-5"]) }
    }

    /// `energy-threshold` set at or after the layer that chose silero changes nothing,
    /// so it is refused, from the command line as a ValidationError and from the file as
    /// a config file error.
    @Test func refusesTheEnergyThresholdWithSilero() throws {
        do {
            _ = try resolve(cli: ["energy-threshold=-35"])
            Issue.record("energy-threshold with the default segmenter resolved")
        } catch let error as ValidationError {
            #expect(error.message == "--engine-option energy-threshold=-35: energy-threshold applies only to "
                + "segmenter=energy, and the segmenter is silero (default).")
        }
        #expect(throws: ValidationError.self) { try resolve(cli: ["segmenter=energy", "energy-threshold=-35", "segmenter=silero"]) }
        #expect(throws: ValidationError.self) {
            try resolve(config: #"{"engines": {"parakeet": {"segmenter": "silero"}}}"#, cli: ["energy-threshold=-35"])
        }
        do {
            _ = try resolve(config: #"{"engines": {"parakeet": {"energy-threshold": -35}}}"#)
            Issue.record("energy-threshold in the file with the default segmenter resolved")
        } catch let error as AppError {
            #expect(error.description.contains(configPath))
            #expect(error.description.contains("engine parakeet: energy-threshold applies only to segmenter=energy, "
                + "and the segmenter is silero (default)."))
        }
    }

    /// The same rule for `vad-threshold`, the threshold of Silero.
    @Test func refusesTheVadThresholdWithEnergy() throws {
        #expect(throws: ValidationError.self) { try resolve(cli: ["segmenter=energy", "vad-threshold=0.5"]) }
        #expect(throws: AppError.self) {
            try resolve(config: #"{"engines": {"parakeet": {"segmenter": "energy", "vad-threshold": 0.5}}}"#)
        }
        #expect(throws: ValidationError.self) {
            try resolve(.whisperkit, config: #"{"engines": {"whisperkit": {"segmenter": "energy"}}}"#, cli: ["vad-threshold=0.5"])
        }
    }

    /// A later layer that picks the other segmenter overrides the earlier threshold, so a
    /// config file can keep its energy settings and a run can still pick silero.
    @Test func aLaterSegmenterChoiceLeavesAnEarlierThreshold() throws {
        let energyConfig = #"{"engines": {"parakeet": {"segmenter": "energy", "energy-threshold": -35}}}"#
        let silero = try resolve(config: energyConfig, cli: ["segmenter=silero"])
        #expect(SegmenterKind(options: silero) == .silero)
        let sileroConfig = #"{"engines": {"parakeet": {"vad-threshold": 0.5}}}"#
        let energy = try resolve(config: sileroConfig, cli: ["segmenter=energy"])
        #expect(SegmenterKind(options: energy) == .energy)
        let both = try resolve(cli: ["segmenter=energy", "energy-threshold=-35"])
        #expect(both.double("energy-threshold") == -35)
        #expect(try resolve(config: energyConfig).double("energy-threshold") == -35)
    }

    /// `--doctor` lists the new options with their values and sources, and reports a
    /// refused threshold as the engine's error.
    @Test func doctorListsTheSegmenterOptions() throws {
        let file = try EngineConfigFile.parse(Data("{}".utf8), path: configPath)
        let reports = engineOptionsReports(
            configFile: file, selected: .parakeet, assignments: ["segmenter=energy", "energy-threshold=-45"])
        let parakeet = try #require(reports.first { $0.engine == .parakeet })
        let shown = parakeet.options.map { "\($0.spec.key)=\($0.value) \($0.source.rawValue)" }
        #expect(shown.contains("segmenter=energy cli"))
        #expect(shown.contains("energy-threshold=-45 cli"))
        let whisper = try #require(reports.first { $0.engine == .whisperkit })
        #expect(whisper.options.map(\.spec.key).contains("energy-threshold"))

        let refused = engineOptionsReports(configFile: file, selected: .parakeet, assignments: ["energy-threshold=-45"])
        #expect(refused.first { $0.engine == .parakeet }?.error?.contains("applies only to segmenter=energy") == true)
    }

    /// A threshold set in a later layer than the choice of its own segmenter is used,
    /// so the command line can tune the energy segmenter a config file picks.
    @Test func aLaterLayerTunesTheChosenSegmenter() throws {
        let options = try resolve(
            config: #"{"engines": {"parakeet": {"segmenter": "energy"}}}"#, cli: ["energy-threshold=-35"])
        #expect(SegmenterKind(options: options) == .energy)
        #expect(options.double("energy-threshold") == -35)
        let settings = try energySettings(makeSegmenter(SegmenterKind(options: options), options: options))
        #expect(abs(settings.speechThreshold - 0.65) < 1e-12)
    }

    /// With energy a run neither checks nor downloads Silero, so doctor does not say that
    /// the next run downloads it. The other engine and the other models keep their notes.
    @Test func doctorSileroNoteFollowsTheSegmenter() throws {
        let file = try EngineConfigFile.parse(Data("{}".utf8), path: configPath)
        let reports = engineOptionsReports(configFile: file, selected: .parakeet, assignments: ["segmenter=energy"])
        func missing(_ engine: EngineKind, _ name: String) -> ModelReport {
            var report = ModelReport(engine: engine, name: name, format: "Core ML", status: .notInstalled)
            report.note = "The next run downloads it."
            return report
        }
        let parakeetSilero = doctorSegmenterModelReport(missing(.parakeet, sileroCachedModel.name), reports: reports)
        #expect(parakeetSilero.note == "Not used with segmenter=energy.")
        #expect(parakeetSilero.status == .notInstalled)
        let whisperSilero = doctorSegmenterModelReport(missing(.whisperkit, sileroCachedModel.name), reports: reports)
        #expect(whisperSilero.note == "The next run downloads it.")
        let asr = doctorSegmenterModelReport(missing(.parakeet, parakeetCachedModel.name), reports: reports)
        #expect(asr.note == "The next run downloads it.")
        #expect(doctorSegmenter(reports, engine: .parakeet) == .energy)
        #expect(doctorSegmenter(reports, engine: .whisperkit) == .silero)

        let refused = engineOptionsReports(configFile: file, selected: .parakeet, assignments: ["energy-threshold=-45"])
        #expect(doctorSegmenter(refused, engine: .parakeet) == .silero)
    }

    // MARK: Registry

    /// The registry builds the segmenter the option names, each with the endpointing
    /// options, and the presets take it.
    @Test func makeSegmenterBuildsTheSelectedKind() throws {
        let options = try resolve(cli: ["min-silence=0.3", "max-utterance=10"])
        let silero = try sileroSettings(makeSegmenter(.silero, options: options))
        #expect(silero.minSilenceSeconds == 0.3)
        #expect(silero.maxUtteranceSeconds == 10)
        #expect(silero.speechThreshold == 0.6)

        let energyOptions = try resolve(cli: ["segmenter=energy", "min-silence=0.3", "max-utterance=10"])
        let energy = try energySettings(makeSegmenter(.energy, options: energyOptions))
        #expect(energy.minSilenceSeconds == 0.3)
        #expect(energy.maxUtteranceSeconds == 10)
        #expect(energy.frameSize == 512)

        #expect(ParakeetEngine(hint: nil, options: energyOptions).segmenter is EnergySegmenter)
        #expect(ParakeetEngine(hint: nil, options: options).segmenter is SileroSegmenter)
        let whisperOptions = try resolve(.whisperkit, cli: ["segmenter=energy"])
        #expect(try WhisperKitEngine(source: nil, options: whisperOptions).segmenter is EnergySegmenter)
    }

    /// With the energy segmenter a run needs no Silero model, so it neither checks nor
    /// downloads one.
    @Test func dependenciesFollowTheSegmenter() throws {
        let energy = try resolve(cli: ["segmenter=energy"])
        #expect(makeSegmenter(.energy, options: energy).dependencies.isEmpty)
        #expect(ParakeetEngine(hint: nil, options: energy).dependencies.map(\.name) == ["Parakeet TDT v3"])
        let whisper = try WhisperKitEngine(source: nil, options: resolve(.whisperkit, cli: ["segmenter=energy"]))
        #expect(whisper.dependencies.map(\.name) == ["Whisper small", "Whisper tokenizer openai/whisper-small"])
        let silero = try resolve()
        #expect(ParakeetEngine(hint: nil, options: silero).dependencies.map(\.name) == ["Silero VAD", "Parakeet TDT v3"])
    }

    // MARK: Energy

    /// The score is the level on a 0 to 1 scale from -100 to 0 dBFS.
    @Test func energyScoreMapsTheLevel() {
        #expect(energyScore(decibels: -100) == 0)
        #expect(energyScore(decibels: -40) == 0.6)
        #expect(energyScore(decibels: 0) == 1)
        #expect(energyScore(decibels: -130) == 0)
        #expect(energyScore(decibels: 6) == 1)
        #expect(energyScore(of: [Float](repeating: 0, count: 512)) == 0)
        #expect(abs(windowDecibels(level(0.1, seconds: 0.032)) - -20) < 1e-6)
        #expect(abs(energyScore(of: level(0.01, seconds: 0.032)) - 0.6) < 1e-6)
        // The RMS, so the sign of a sample does not matter.
        #expect(abs(windowDecibels([0.1, -0.1, 0.1, -0.1]) - -20) < 1e-6)
    }

    /// Speech starts at the threshold, and a pause starts 3 dB below it.
    @Test func energyThresholdsComeFromTheOption() throws {
        let settings = try energySettings(makeSegmenter(.energy, options: resolve(cli: ["segmenter=energy", "energy-threshold=-30"])))
        #expect(abs(settings.speechThreshold - 0.7) < 1e-12)
        #expect(abs(settings.silenceThreshold - 0.67) < 1e-12)
        #expect(EnergySegmenter.hysteresisDecibels == 3)
    }

    /// The energy segmenter cuts at a pause in the level and keeps the endpointing:
    /// pre-roll before the first loud window, post-roll after the pause starts, and
    /// the last utterance at end of input. Its analyzers see the energy score.
    @Test func energySegmenterCutsOnTheLevel() async throws {
        let options = try resolve(cli: ["segmenter=energy", "energy-threshold=-40"])
        let segmenter = makeSegmenter(.energy, options: options)
        try await segmenter.prepare()
        let recorder = WindowRecorder()
        var channel = try await segmenter.channelSegmenter(analyzers: [recorder])

        // -60 dBFS is quiet, -20 dBFS is speech, -42 dBFS is between the thresholds.
        var input = level(0.001, seconds: 1.024)
        input += level(0.1, seconds: 1.024)
        input += level(0.008, seconds: 0.512)
        input += level(0.1, seconds: 0.512)
        input += level(0.001, seconds: 1.024)
        input += level(0.1, seconds: 0.512)
        var utterances = try await channel.append(input)
        utterances += try await channel.finish()

        #expect(utterances.count == 2)
        let first = try #require(utterances.first)
        // Pre-roll 0.5 s before the first loud window at 1.024 s.
        #expect(abs(first.start - 0.524) < 1e-9)
        // The -42 dBFS stretch did not start a pause, so the pause starts at 3.072 s, and
        // the utterance keeps 0.1 s of it.
        #expect(abs(first.end - 3.172) < 1e-9)
        #expect(first.cut == .silence)
        let last = try #require(utterances.last)
        #expect(last.cut == .endOfInput)
        #expect(abs(last.end - 4.608) < 1e-9)

        #expect(recorder.windows.count == 144)
        #expect(abs(recorder.windows[0].speechProbability - 0.4) < 1e-6)
        #expect(abs(recorder.windows[32].speechProbability - 0.8) < 1e-6)
        #expect(recorder.windows[32].start == 1.024)
    }

    /// A partial last frame is scored on its own samples. Padded to 512 samples, the
    /// 100 samples at -34 dBFS here would score -41 dBFS and open no utterance.
    @Test func energyScoresAPartialLastFrameOnItsSamples() async throws {
        let options = try resolve(cli: ["segmenter=energy", "energy-threshold=-40"])
        let recorder = WindowRecorder()
        var channel = try await makeSegmenter(.energy, options: options).channelSegmenter(analyzers: [recorder])

        var utterances = try await channel.append(level(0.001, seconds: 1.024) + [Float](repeating: 0.02, count: 100))
        #expect(utterances.isEmpty)
        utterances += try await channel.finish()

        #expect(recorder.windows.count == 33)
        #expect(abs(recorder.windows[32].speechProbability - energyScore(decibels: 20 * log10(0.02))) < 1e-6)
        let last = try #require(utterances.first)
        #expect(utterances.count == 1)
        #expect(last.cut == .endOfInput)
        #expect(last.endSample == 32 * 512 + 100)
        #expect(last.startSample == 32 * 512 - 8000)
    }

    /// Speech that runs to `max-utterance` without a pause is cut at the quietest window
    /// of the lookback, here one at -30 dBFS in speech at -20 dBFS. A quieter window
    /// before the lookback does not count.
    @Test func energyForcedCutPicksTheQuietestWindow() async throws {
        let options = try resolve(cli: ["segmenter=energy", "energy-threshold=-40", "max-utterance=1", "cut-lookback=0.5"])
        var channel = try await makeSegmenter(.energy, options: options).channelSegmenter(analyzers: [])

        var windows = [Float](repeating: 0.1, count: 40)
        windows[5] = 0.018  // -35 dBFS, before the lookback
        windows[20] = 0.0316  // -30 dBFS, the quietest window of the lookback
        windows[22] = 0.056  // -25 dBFS
        let input = windows.flatMap { [Float](repeating: $0, count: 512) }
        let utterances = try await channel.append(input)

        let cut = try #require(utterances.first)
        #expect(cut.cut == .maxLength)
        #expect(cut.startSample == 0)
        #expect(cut.endSample == 20 * 512 + 256)
    }
}
