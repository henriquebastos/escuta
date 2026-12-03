@preconcurrency import AVFoundation
import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import App

// The utterance mode of the external engine contract. The tests cover the options that
// select it, the stdin record and the answer mapping, and process tests against `/bin/sh`
// fakes behind a scripted segmenter.

// MARK: - Helpers

/// Cuts the input into utterances of `windowSamples` each, and the rest at end of input,
/// so tests know every utterance without a VAD model.
struct FixedWindowSegmenter: Segmenter {
    var windowSamples = 16000
    var sampleRate: Int { 16000 }
    var dependencies: [any Dependency] { [] }
    func prepare() async throws {}

    func channelSegmenter(analyzers: [any WindowAnalyzer]) async throws -> any ChannelSegmenter {
        Channel(windowSamples: windowSamples)
    }

    struct Channel: ChannelSegmenter {
        let windowSamples: Int
        var pending: [Float] = []
        var start = 0

        mutating func append(_ samples: [Float]) async throws -> [Utterance] {
            pending += samples
            var closed: [Utterance] = []
            while pending.count >= windowSamples {
                closed.append(take(windowSamples, cut: .silence))
            }
            return closed
        }

        mutating func finish() async throws -> [Utterance] {
            pending.isEmpty ? [] : [take(pending.count, cut: .endOfInput)]
        }

        private mutating func take(_ count: Int, cut: Utterance.Cut) -> Utterance {
            let samples = Array(pending.prefix(count))
            pending.removeFirst(count)
            defer { start += count }
            return Utterance(
                samples: samples, startSample: start, endSample: start + count,
                decidedAtSample: start + count, cut: cut, sampleRate: 16000)
        }
    }
}

/// A temp directory holding one `/bin/sh` fake engine, which can use `$DIR`.
private struct Script {
    let dir: URL
    let path: String

    init(_ body: String) throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-ext-utterance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("fake-engine").path
        try "#!/bin/sh\nDIR='\(dir.path)'\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
    }

    func read(_ name: String) throws -> String {
        try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    func data(_ name: String) throws -> Data {
        try Data(contentsOf: dir.appendingPathComponent(name))
    }

    func waitFor(_ name: String, seconds: Double = 30) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if let text = try? read(name), text.hasSuffix("\n") { return text }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    /// Wait for the script to leave `name` behind until `ended` is set. A loaded machine
    /// can take many seconds to start a shell, so a running session gets no time limit.
    /// The wait fails once the session has ended without the file.
    func waitFor(_ name: String, until ended: EndFlag) async throws -> String {
        while true {
            // The check comes before the read, so a file written before the end counts.
            let isEnded = ended.isSet
            if let text = try? read(name), text.hasSuffix("\n") { return text }
            if isEnded { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: dir)
    }
}

/// Shell that reads one record (header line, then its samples) per loop. `$n` is the
/// record number from 1, `$header` its header line and `$DIR/record` its PCM bytes.
/// `answer` is the shell that answers it.
private func recordLoop(_ answer: String) -> String {
    #"""
    n=0
    while IFS= read -r header; do
      n=$((n + 1))
      samples=$(printf '%s' "$header" | sed 's/.*"samples":\([0-9]*\).*/\1/')
      dd bs=1 count=$((samples * 2)) of="$DIR/record" 2>/dev/null
      printf '%s\n' "$header" >> "$DIR/headers"
      cat "$DIR/record" >> "$DIR/stdin.raw"
    """# + "\n" + answer + "\ndone"
}

private final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

private func floatChunk(_ samples: [Float]) -> PCMChunk {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    return PCMChunk(buffer: buffer)
}

private func send(_ chunks: [[Float]], to input: PCMInput, finish: Bool = true) {
    Task {
        for samples in chunks { await input.send(floatChunk(samples)) }
        if finish { await input.finish() }
    }
}

private struct Outcome {
    var events: [EngineEvent] = []
    var error: Error?

    var segments: [TranscriptSegment] {
        events.compactMap { if case .finalized(let segment) = $0 { segment } else { nil } }
    }

    var texts: [String] { segments.map(\.text) }

    var readyCount: Int {
        events.filter { if case .ready = $0 { true } else { false } }.count
    }

    var failureReason: String? {
        guard case .externalEngineFailed(_, _, let reason, _)? = error as? AppError else { return nil }
        return reason
    }
}

/// Wait for `session`, and cancel it when the test is cancelled by its time limit, so a
/// hang fails the test instead of blocking the run.
private func waitForOutcome(of session: Task<Outcome, Never>) async -> Outcome {
    await withTaskCancellationHandler { await session.value } onCancel: { session.cancel() }
}

private func collect(_ stream: AsyncThrowingStream<EngineEvent, Error>) async -> Outcome {
    var outcome = Outcome()
    do {
        for try await event in stream { outcome.events.append(event) }
    } catch {
        outcome.error = error
    }
    return outcome
}

private func engine(
    _ script: Script,
    language: String = "und",
    options: [PassthroughEngineOption] = [],
    windowSamples: Int = 16000,
    log: @escaping @Sendable (Event) -> Void = { _ in }
) -> ExternalUtteranceEngine {
    ExternalUtteranceEngine(
        segmenter: FixedWindowSegmenter(windowSamples: windowSamples),
        recognizer: ExternalUtteranceRecognizer(command: script.path, language: language, options: options, log: log))
}

private func processIsGone(_ pid: pid_t) -> Bool {
    kill(pid, 0) == -1 && errno == ESRCH
}

private func waitUntilGone(_ pid: pid_t, seconds: Double) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if processIsGone(pid) { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return processIsGone(pid)
}

private func options(_ pairs: [(String, String)], source: EngineOptionSource = .cli) -> [PassthroughEngineOption] {
    pairs.map { PassthroughEngineOption(key: $0.0, value: $0.1, source: source) }
}

private func resolve(config: String? = nil, _ assignments: [String]) throws -> EngineOptions {
    let file = try EngineConfigFile.parse(Data((config ?? "{}").utf8), path: "/tmp/escuta-test-config.json")
    return try resolveEngineOptions(engine: .external, configFile: file, assignments: assignments)
}

// MARK: - Options

@Suite("External engine utterance mode options")
struct ExternalUtteranceOptionsTests {
    /// Without a segmenter every key passes through, the endpointing keys and `mode`
    /// included, as before utterance mode existed.
    @Test func withoutASegmenterEverythingPassesThrough() throws {
        let resolved = try resolve(["min-silence=0.4", "mode=fast", "beam=4"])
        #expect(resolved.resolved.isEmpty)
        #expect(resolved.externalSegmenter == nil)
        #expect(resolved.passthrough.map(\.key) == ["min-silence", "mode", "beam"])
        #expect(makeExternalEngine(command: "/bin/sh", language: "und", options: resolved) is ExternalEngine)
    }

    /// With a segmenter, it and the endpointing keys are Escuta's, parsed by type, and only
    /// the other keys reach the command.
    @Test func aSegmenterMakesTheEndpointingKeysVos() throws {
        let resolved = try resolve(["segmenter=silero", "min-silence=0.4", "beam=4", "asr=whisper"])
        #expect(resolved.externalSegmenter == .silero)
        #expect(resolved.passthrough.map(\.key) == ["beam", "asr"])
        #expect(resolved.double(EndpointingOptionKey.minSilence) == 0.4)
        #expect(resolved.double(EndpointingOptionKey.maxUtterance) == 14)
        let sources = Dictionary(uniqueKeysWithValues: resolved.resolved.map { ($0.spec.key, $0.source) })
        #expect(sources["segmenter"] == .cli)
        #expect(sources["min-silence"] == .cli)
        #expect(sources["post-roll"] == .default)

        let engine = try #require(
            makeExternalEngine(command: "/bin/sh", language: "en-US", options: resolved)
                as? ExternalUtteranceEngine)
        #expect((engine.segmenter as? SileroSegmenter)?.settings.minSilenceSeconds == 0.4)
        #expect(engine.name == "external:sh")
        #expect(engine.dependencies.map(\.name) == ["Silero VAD", "external engine /bin/sh"])
        #expect(engine.recognizer.arguments(channel: .speaker)
            == ["--channel", "speaker", "--lang", "en-US", "--mode", "utterance", "--beam", "4", "--asr", "whisper"])
    }

    /// The config file can select utterance mode and set the endpointing, and the CLI
    /// still wins.
    @Test func theConfigFileCanSelectUtteranceMode() throws {
        let config = #"{"engines":{"external":{"segmenter":"silero","min-silence":0.3,"pre-roll":1,"asr":"whisper"}}}"#
        let resolved = try resolve(config: config, ["pre-roll=0.25"])
        #expect(resolved.externalSegmenter == .silero)
        #expect(resolved.double(EndpointingOptionKey.minSilence) == 0.3)
        #expect(resolved.double(EndpointingOptionKey.preRoll) == 0.25)
        #expect(resolved.passthrough == options([("asr", "whisper")], source: .config))
    }

    /// A value out of range, an unknown segmenter and `mode` fail with the options Escuta
    /// reads, from the CLI as a usage error and from the file as a config error.
    @Test func badValuesAreRefused() throws {
        func cliMessage(_ assignments: [String]) -> String? {
            do {
                _ = try resolve(assignments)
                return nil
            } catch let error as ValidationError {
                return error.message
            } catch {
                return "\(error)"
            }
        }
        let range = try #require(cliMessage(["segmenter=silero", "max-utterance=40"]))
        #expect(range.hasPrefix("--engine-option max-utterance=40: max-utterance takes a number from 1 to 29, got 40."))
        #expect(range.contains("Options Escuta reads from engine external when segmenter is set:"))
        #expect(cliMessage(["segmenter=webrtc"])?.hasPrefix(
            "--engine-option segmenter=webrtc: segmenter takes one of silero, energy, got \"webrtc\".") == true)
        #expect(cliMessage(["segmenter=silero", "mode=stream"])?.hasPrefix(
            "--engine-option mode=stream: Escuta sets --mode itself when segmenter is set.") == true)
        #expect(cliMessage(["segmenter=silero", "max-utterance=29", "cut-lookback=5"]) == nil)

        #expect(throws: AppError.self) {
            _ = try resolve(config: #"{"engines":{"external":{"segmenter":"silero","vad-threshold":2}}}"#, [])
        }
    }

    /// The config file's `external` section is read as text, so a number given as a
    /// string is accepted, and `mode` beside `segmenter` there is a config error.
    @Test func theConfigFileIsCheckedAsText() throws {
        let quoted = try resolve(config: #"{"engines":{"external":{"segmenter":"silero","min-silence":"0.4"}}}"#, [])
        #expect(quoted.double(EndpointingOptionKey.minSilence) == 0.4)

        do {
            _ = try resolve(config: #"{"engines":{"external":{"segmenter":"silero","mode":"stream"}}}"#, [])
            Issue.record("mode beside segmenter in the config file was accepted")
        } catch AppError.invalidConfigFile(let path, let reason) {
            #expect(path == "/tmp/escuta-test-config.json")
            #expect(reason.hasPrefix("engine external: Escuta sets --mode itself when segmenter is set."))
        }
    }

    /// `--doctor` reports Escuta's options apart from the ones that pass through.
    @Test func doctorReportsBothKinds() throws {
        let file = try EngineConfigFile.parse(Data("{}".utf8), path: "/tmp/escuta-test-config.json")
        let reports = engineOptionsReports(
            configFile: file, selected: .external, assignments: ["segmenter=silero", "beam=4"])
        let external = try #require(reports.first { $0.engine == .external })
        #expect(external.error == nil)
        #expect(external.options.map(\.spec.key) == externalUtteranceOptionSchema.map(\.key))
        #expect(external.options.contains { $0.spec.key == "segmenter" && $0.source == .cli })
        #expect(external.passthrough.map(\.key) == ["beam"])
    }

    /// The energy segmenter of the registry works for external too. It needs no Silero
    /// model, and the threshold of the unused segmenter is refused.
    @Test func theEnergySegmenterNeedsNoSilero() throws {
        let resolved = try resolve(["segmenter=energy", "energy-threshold=-45", "min-silence=0.3", "beam=4"])
        #expect(resolved.externalSegmenter == .energy)
        #expect(resolved.passthrough.map(\.key) == ["beam"])
        let engine = try #require(
            makeExternalEngine(command: "/bin/sh", language: "und", options: resolved) as? ExternalUtteranceEngine)
        let segmenter = try #require(engine.segmenter as? EnergySegmenter)
        #expect(segmenter.settings.minSilenceSeconds == 0.3)
        #expect(segmenter.settings.speechThreshold == energyScore(decibels: -45))
        #expect(engine.dependencies.map(\.name) == ["external engine /bin/sh"])

        #expect(throws: ValidationError.self) { _ = try resolve(["segmenter=energy", "vad-threshold=0.5"]) }
        #expect(throws: ValidationError.self) { _ = try resolve(["segmenter=silero", "energy-threshold=-45"]) }
    }

    /// `--doctor` lists the Silero cache under external only in utterance mode, and notes
    /// it as unused with the energy segmenter.
    @Test func doctorListsSileroInUtteranceModeOnly() throws {
        let file = try EngineConfigFile.parse(Data("{}".utf8), path: "/tmp/escuta-test-config.json")
        func externalSilero(_ assignments: [String]) -> [ModelReport] {
            let reports = engineOptionsReports(configFile: file, selected: .external, assignments: assignments)
            return doctorExternalSegmenterModelReports(reports).map { doctorSegmenterModelReport($0, reports: reports) }
        }
        #expect(externalSilero(["beam=4"]).isEmpty)
        let silero = externalSilero(["segmenter=silero"])
        #expect(silero.map(\.engine) == [.external])
        #expect(silero.map(\.name) == [sileroCachedModel.name])
        #expect(silero.first?.note != "Not used with segmenter=energy.")
        #expect(externalSilero(["segmenter=energy"]).first?.note == "Not used with segmenter=energy.")
    }
}

// MARK: - Records and answers

@Suite("External engine utterance records")
struct ExternalUtteranceRecordTests {
    /// The header carries the span on the input timeline and the sample count, then the
    /// samples follow as clamped little-endian Int16.
    @Test func recordIsAHeaderLineAndTheSamples() throws {
        let utterance = Utterance(
            samples: [0, 0.5, -0.5, 1, -1, 2, .nan], startSample: 24000, endSample: 24007,
            decidedAtSample: 24007, cut: .silence, sampleRate: 16000)
        let record = utteranceRecord(utterance)
        let newline = try #require(record.firstIndex(of: 0x0A))
        let header = try #require(
            try JSONSerialization.jsonObject(with: record[..<newline]) as? [String: Any])
        #expect(header["start"] as? Double == 1.5)
        #expect(header["end"] as? Double == 24007.0 / 16000)
        #expect(header["samples"] as? Int == 7)
        let expected: [Int16] = [0, 16384, -16384, 32767, -32768, 32767, 0]
        let expectedBytes: Data = expected.withUnsafeBufferPointer { Data(buffer: $0) }
        #expect(Data(record[record.index(after: newline)...]) == expectedBytes)
    }

    /// An answer's span is absolute, a bound it leaves out is the header's, and its one
    /// confidence is both mean and minimum.
    @Test func answersMapOntoTheTimeline() throws {
        let utterance = Utterance(
            samples: [Float](repeating: 0, count: 32000), startSample: 16000, endSample: 48000,
            decidedAtSample: 50000, cut: .silence, sampleRate: 16000)
        func segment(_ answer: TranscriptSegment?) -> TranscriptSegment? {
            transcriptSegment(for: utterance, recognized: recognizedUtterance(answer: answer, for: utterance))
        }
        let full = try #require(segment(TranscriptSegment(
            text: "hi", start: 1.25, end: 2.5, lang: "pt-BR", confidence: ChunkConfidence(mean: 0.8, min: 0.8))))
        #expect(full.start == 1.25)
        #expect(full.end == 2.5)
        #expect(full.lang == "pt-BR")
        #expect(full.confidence?.mean == 0.8)
        #expect(full.confidence?.min == 0.8)

        let bare = try #require(segment(TranscriptSegment(text: "hi", start: nil, end: nil, lang: nil, confidence: nil)))
        #expect(bare.start == 1)
        #expect(bare.end == 3)
        #expect(bare.confidence?.mean == nil)

        let half = try #require(segment(TranscriptSegment(text: "hi", start: 1.5, end: nil, lang: nil, confidence: nil)))
        #expect(half.start == 1.5)
        #expect(half.end == 3)

        #expect(segment(nil) == nil)
    }
}

// MARK: - Process

@Suite("External engine utterance process", .timeLimit(.minutes(1)))
struct ExternalUtteranceProcessTests {
    /// The command gets `--mode utterance` with the options, and each utterance as one
    /// header line and exactly its samples. Answers without a span get the header's.
    @Test func argumentsAndRecordsReachTheChild() async throws {
        let script = try Script(#"printf '%s\n' "$@" > "$DIR/args""# + "\n" + recordLoop(#"echo "{\"text\":\"u$n\"}""#))
        defer { script.remove() }
        let input = PCMInput(capacity: 8)
        let samples: [Float] = (0..<40).map { Float($0 - 20) / 20 }
        send([Array(samples[0..<25]), Array(samples[25...])], to: input)
        let outcome = await collect(engine(
            script, language: "pt-BR", options: options([("beam", "4")]), windowSamples: 16
        ).transcribe(channel: .mic, input: input))

        #expect(outcome.error == nil)
        #expect(try script.read("args") == "--channel\nmic\n--lang\npt-BR\n--mode\nutterance\n--beam\n4\n")
        #expect(try script.read("headers") == """
            {"start":0.0,"end":0.001,"samples":16}
            {"start":0.001,"end":0.002,"samples":16}
            {"start":0.002,"end":0.0025,"samples":8}

            """)
        let pcm = samples.map { Int16(max(-32768, min(32767, ($0 * 32768).rounded()))) }
        #expect(try script.data("stdin.raw") == pcm.withUnsafeBufferPointer { Data(buffer: $0) })
        #expect(outcome.texts == ["u1", "u2", "u3"])
        #expect(outcome.segments.map(\.start) == [0, 0.001, 0.002])
        #expect(outcome.segments.map(\.end) == [0.001, 0.002, 0.0025])
    }

    /// `.ready` comes from the command's ready line, once, and an answer's fields map
    /// onto the segment. An empty text answers its utterance with no segment.
    @Test func readyAndAnswerFieldsComeFromTheCommand() async throws {
        let script = try Script(#"echo '{"ready":true}'"# + "\n" + recordLoop(#"""
          case $n in
            1) echo '{"text":" olá ","start":0.25,"end":0.75,"lang":"pt_BR","confidence":0.9}' ;;
            2) echo '{"text":""}' ;;
            *) echo '{"ready":true}'; echo; echo '{"text":"three"}' ;;
          esac
        """#))
        defer { script.remove() }
        let input = PCMInput(capacity: 8)
        send([[Float](repeating: 0.1, count: 40000)], to: input)
        let outcome = await collect(engine(script).transcribe(channel: .file, input: input))

        #expect(outcome.error == nil)
        #expect(outcome.readyCount == 1)
        // A speech boundary is Escuta's own and may come first. Of the command's events,
        // .ready is first.
        let fromCommand = outcome.events.filter { if case .speech = $0 { false } else { true } }
        if case .ready = fromCommand.first {} else { Issue.record("first event is not .ready") }
        #expect(outcome.texts == ["olá", "three"])
        let first = try #require(outcome.segments.first)
        #expect(first.start == 0.25)
        #expect(first.end == 0.75)
        #expect(first.lang == "pt-BR")
        #expect(first.confidence?.mean == 0.9)
        #expect(first.confidence?.min == 0.9)
        #expect(outcome.segments[1].start == 2)
        #expect(outcome.segments[1].end == 2.5)
    }

    /// A command that never says it is ready gives no `.ready`, so the pipeline waits
    /// for the first segment as in stream mode.
    @Test func noReadyLineGivesNoReady() async throws {
        let script = try Script(recordLoop(#"echo '{"text":"x"}'"#))
        defer { script.remove() }
        let input = PCMInput(capacity: 8)
        send([[Float](repeating: 0.1, count: 100)], to: input)
        let outcome = await collect(engine(script).transcribe(channel: .file, input: input))
        #expect(outcome.error == nil)
        #expect(outcome.readyCount == 0)
        #expect(outcome.texts == ["x"])
    }

    /// A command that exits without answering an utterance fails the session with its
    /// status and last stderr lines.
    @Test func aMissingAnswerIsAnError() async throws {
        let script = try Script(#"""
        IFS= read -r header
        echo "read $header" >&2
        exit 0
        """#)
        defer { script.remove() }
        let logs = LogLines()
        let input = PCMInput(capacity: 8)
        send([[Float](repeating: 0.1, count: 16000)], to: input)
        let outcome = await collect(engine(script, log: { logs.append($0.text) }).transcribe(channel: .speaker, input: input))
        #expect(outcome.texts.isEmpty)
        let error = try #require(outcome.error as? AppError)
        guard case .externalEngineFailed(let name, let channel, let reason, let tail) = error else {
            Issue.record("unexpected error \(error)")
            return
        }
        #expect(name == "external:fake-engine")
        #expect(channel == .speaker)
        #expect(reason.hasPrefix("exited with status 0 before it"))
        #expect(reason.hasSuffix("utterance 1"))
        #expect(tail.count == 1)
        #expect(logs.all.first?.hasPrefix("[engine speaker] read {\"start\":0.0") == true)
    }

    /// An answer too many at exit is an error that counts both.
    @Test func anExtraAnswerIsAnError() async throws {
        let script = try Script(recordLoop(#"echo '{"text":"a"}'; echo '{"text":"b"}'"#))
        defer { script.remove() }
        let input = PCMInput(capacity: 8)
        send([[Float](repeating: 0.1, count: 16000)], to: input)
        let outcome = await collect(engine(script).transcribe(channel: .file, input: input))
        #expect(outcome.texts == ["a"])
        #expect(outcome.failureReason == "wrote 2 answers for 1 utterance")
    }

    /// An answer that arrives while no utterance waits for one fails the session before
    /// the next record goes out, so no later utterance gets the wrong text.
    @Test func aStrayAnswerFailsTheNextUtterance() async throws {
        let script = try Script(recordLoop(#"""
          echo "{\"text\":\"u$n\"}"
          if [ $n -eq 1 ]; then echo '{"text":"stray"}'; echo done > "$DIR/answered"; fi
        """#))
        defer { script.remove() }
        let input = PCMInput(capacity: 8)
        let ended = EndFlag()
        let session = Task {
            defer { ended.set() }
            return await collect(engine(script).transcribe(channel: .mic, input: input))
        }
        await input.send(floatChunk([Float](repeating: 0.1, count: 16000)))
        _ = try await script.waitFor("answered", until: ended)
        // Lets the stdout pump read the stray line before the next utterance.
        try await Task.sleep(for: .milliseconds(200))
        await input.send(floatChunk([Float](repeating: 0.1, count: 32000)))
        await input.finish()
        let outcome = await waitForOutcome(of: session)
        #expect(outcome.texts == ["u1"])
        #expect(outcome.failureReason == "wrote 2 answers for 1 utterance")
    }

    /// A session that fails closes the command's stdin, so a command that ignores
    /// SIGTERM sees the end of its input before the SIGKILL.
    @Test func aFailedSessionClosesStdin() async throws {
        let script = try Script("trap '' TERM\n" + recordLoop(#"""
          echo '{"text":"a"}'; echo '{"text":"b"}'; echo done > "$DIR/answered"
        """#) + "\necho eof > \"$DIR/eof\"")
        defer { script.remove() }
        let input = PCMInput(capacity: nil)
        let ended = EndFlag()
        let session = Task {
            defer { ended.set() }
            return await collect(engine(script).transcribe(channel: .mic, input: input))
        }
        await input.send(floatChunk([Float](repeating: 0.1, count: 16000)))
        _ = try await script.waitFor("answered", until: ended)
        try await Task.sleep(for: .milliseconds(200))
        await input.send(floatChunk([Float](repeating: 0.1, count: 16000)))
        await input.finish()
        let outcome = await waitForOutcome(of: session)
        #expect(outcome.failureReason == "wrote 2 answers for 1 utterance")
        #expect(try await script.waitFor("eof", seconds: 1.5) == "eof\n")
    }

    /// A record larger than a pipe buffer (64 KB) reaches the command whole.
    @Test func aLongRecordReachesTheChildWhole() async throws {
        let script = try Script(recordLoop(#"echo "{\"text\":\"u$n\"}""#))
        defer { script.remove() }
        let input = PCMInput(capacity: 8)
        let samples: [Float] = (0..<48000).map { Float($0 % 200 - 100) / 128 }
        send([samples], to: input)
        let outcome = await collect(engine(script, windowSamples: 48000).transcribe(channel: .file, input: input))
        #expect(outcome.error == nil)
        #expect(outcome.texts == ["u1"])
        let pcm = samples.map { Int16(($0 * 32768).rounded()) }
        #expect(try script.data("stdin.raw") == pcm.withUnsafeBufferPointer { Data(buffer: $0) })
    }

    /// A command that closes its stdin fails the next record write, and one that then
    /// keeps running is stopped after the grace period instead of holding the session.
    @Test func aClosedStdinFailsTheNextRecord() async throws {
        let script = try Script("exec 0<&-\necho closed > \"$DIR/closed\"\nwhile :; do sleep 0.1; done")
        defer { script.remove() }
        let input = PCMInput(capacity: 8)
        let ended = EndFlag()
        let session = Task {
            defer { ended.set() }
            return await collect(engine(script).transcribe(channel: .mic, input: input))
        }
        // A record written before the close would only fill the pipe buffer.
        _ = try await script.waitFor("closed", until: ended)
        await input.send(floatChunk([Float](repeating: 0.1, count: 16000)))
        let outcome = await waitForOutcome(of: session)
        #expect(outcome.failureReason == "kept running with its stdin closed before it read utterance 1")
    }

    /// A command that closes its stdout but keeps running is stopped after the grace
    /// period, so the session ends.
    @Test func aCommandThatKeepsRunningWithoutStdoutIsStopped() async throws {
        let script = try Script("exec 1>&-\nwhile :; do sleep 0.1; done")
        defer { script.remove() }
        let input = PCMInput(capacity: nil)
        let outcome = await collect(engine(script).transcribe(channel: .mic, input: input))
        #expect(outcome.failureReason == "kept running with its stdout closed before its input ended")
    }

    /// A crash while recognizing reports the status.
    @Test func aCrashReportsItsStatus() async throws {
        let script = try Script(recordLoop(#"echo boom >&2; exit 3"#))
        defer { script.remove() }
        let input = PCMInput(capacity: 8)
        send([[Float](repeating: 0.1, count: 16000)], to: input, finish: false)
        let outcome = await collect(engine(script).transcribe(channel: .mic, input: input))
        #expect(outcome.failureReason == "exited with status 3 before it answered utterance 1")
    }

    /// A command that stops while Escuta waits for speech ends the live session at once,
    /// not at the next utterance.
    @Test func anEarlyExitEndsALiveSessionAtOnce() async throws {
        let script = try Script("echo bye >&2\nexit 0")
        defer { script.remove() }
        let input = PCMInput(capacity: nil)
        let outcome = await collect(engine(script).transcribe(channel: .mic, input: input))
        #expect(outcome.failureReason == "exited with status 0 before its input ended")
    }

    /// A line Escuta cannot read is the answer it was meant to be, with a warning, so the
    /// later answers stay with their utterances.
    @Test func anUnreadableAnswerKeepsTheOrder() async throws {
        let script = try Script(recordLoop(#"""
          if [ $n -eq 1 ]; then echo 'not json'; else echo "{\"text\":\"u$n\"}"; fi
        """#))
        defer { script.remove() }
        let logs = LogLines()
        let input = PCMInput(capacity: 8)
        send([[Float](repeating: 0.1, count: 32000)], to: input)
        let outcome = await collect(engine(script, log: { logs.append($0.text) }).transcribe(channel: .file, input: input))
        #expect(outcome.error == nil)
        #expect(outcome.texts == ["u2"])
        #expect(logs.all == [
            "external:fake-engine on the file channel wrote an answer Escuta cannot read, it is not JSON, so its utterance has no segment: not json",
        ])
    }

    /// Shutdown stops the child, and the session then ends without an error.
    @Test func shutdownStopsTheChild() async throws {
        let script = try Script(#"""
        echo $$ > "$DIR/pid"
        echo '{"ready":true}'
        while :; do sleep 0.1; done
        """#)
        defer { script.remove() }
        let utteranceEngine = engine(script)
        let input = PCMInput(capacity: nil)
        send([[Float](repeating: 0.1, count: 16000)], to: input, finish: false)
        let ended = EndFlag()
        let session = Task {
            defer { ended.set() }
            return await collect(utteranceEngine.transcribe(channel: .mic, input: input))
        }
        let pid = try #require(pid_t(try await script.waitFor("pid", until: ended).trimmingCharacters(in: .newlines)))

        await utteranceEngine.shutdown()
        #expect(processIsGone(pid))
        let outcome = await waitForOutcome(of: session)
        #expect(outcome.error == nil)
    }

    /// When the consumer goes away the child is stopped too.
    @Test func endingTheStreamStopsTheChild() async throws {
        let script = try Script(#"""
        echo $$ > "$DIR/pid"
        echo '{"ready":true}'
        cat > /dev/null
        """#)
        defer { script.remove() }
        let input = PCMInput(capacity: nil)
        let stream = engine(script).transcribe(channel: .speaker, input: input)
        let ended = EndFlag()
        let consumer = Task {
            defer { ended.set() }
            for try await _ in stream {}
        }
        let pid = try #require(pid_t(try await script.waitFor("pid", until: ended).trimmingCharacters(in: .newlines)))
        consumer.cancel()
        #expect(try await waitUntilGone(pid, seconds: 3))
    }
}
