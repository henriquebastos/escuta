import ArgumentParser
@preconcurrency import AVFoundation
import Foundation

// Utterance mode of the external engine contract. With `--engine-option segmenter=NAME`,
// vo cuts the input itself and the command only recognizes: it gets one framed record
// per utterance on stdin and writes one JSON answer line per utterance on stdout.
// Without `segmenter`, `external:` stays the stream engine of `ExternalEngine.swift`.

// MARK: - Options

/// Keys of an external engine's options that vo reads itself.
enum ExternalEngineOptionKey {
    /// Selects utterance mode and the segmenter that runs in front of the command.
    static let segmenter = "segmenter"
    /// vo passes `--mode utterance` itself in utterance mode.
    static let mode = "mode"
}

/// The segmenters an external engine can run behind.
enum ExternalSegmenterKind: String, CaseIterable, Sendable {
    case silero
}

/// vo's options of an external engine in utterance mode: the segmenter and its
/// endpointing options. Every other key passes through to the command.
let externalUtteranceOptionSchema: [EngineOptionSpec] = [
    EngineOptionSpec(
        key: ExternalEngineOptionKey.segmenter,
        kind: .choice(default: ExternalSegmenterKind.silero.rawValue, allowed: ExternalSegmenterKind.allCases.map(\.rawValue)),
        summary: "Runs this segmenter in front of the command, which then gets one utterance at a time (--mode utterance)."
    ),
] + endpointingOptionSchema(
    maxUtterance: ExternalUtteranceRecognizer.defaultMaxUtteranceSeconds,
    maxUtteranceLimit: ExternalUtteranceRecognizer.maxUtteranceLimitSeconds)

/// Split an external engine's options. Without `segmenter` every option passes through,
/// as before utterance mode existed. With it, `segmenter` and the endpointing keys are
/// vo's, checked against `externalUtteranceOptionSchema` and never passed on.
func externalEngineOptions(_ options: [PassthroughEngineOption], configPath: String) throws -> EngineOptions {
    guard options.contains(where: { $0.key == ExternalEngineOptionKey.segmenter }) else {
        return EngineOptions(engine: .external, resolved: [], passthrough: options)
    }
    func problem(_ reason: String, _ option: PassthroughEngineOption) -> Error {
        switch option.source {
        case .config:
            VoError.invalidConfigFile(path: configPath, reason: "engine external: \(reason)\n\(externalUtteranceOptionsHelp)")
        case .cli, .default:
            ValidationError("--engine-option \(option.key)=\(option.value): \(reason)\n\(externalUtteranceOptionsHelp)")
        }
    }

    var resolved: [ResolvedEngineOption] = []
    for spec in externalUtteranceOptionSchema {
        guard let option = options.first(where: { $0.key == spec.key }) else {
            resolved.append(ResolvedEngineOption(spec: spec, value: spec.defaultValue, source: .default))
            continue
        }
        do {
            resolved.append(ResolvedEngineOption(spec: spec, value: try spec.parse(option.value), source: option.source))
        } catch {
            throw problem(error.reason, option)
        }
    }
    let passthrough = options.filter { option in !externalUtteranceOptionSchema.contains { $0.key == option.key } }
    if let mode = passthrough.first(where: { $0.key == ExternalEngineOptionKey.mode }) {
        throw problem("vo sets --mode itself when segmenter is set.", mode)
    }
    return EngineOptions(engine: .external, resolved: resolved, passthrough: passthrough)
}

private var externalUtteranceOptionsHelp: String {
    let width = externalUtteranceOptionSchema.map(\.key.count).max() ?? 0
    let lines = externalUtteranceOptionSchema.map { spec in
        "  \(spec.key.padding(toLength: width, withPad: " ", startingAt: 0))  "
            + "\(spec.constraint), default \(spec.defaultValue). \(spec.summary)"
    }
    return (["Options vo reads from engine external when segmenter is set:"] + lines).joined(separator: "\n")
}

extension EngineOptions {
    /// The segmenter of an external engine in utterance mode, nil in stream mode.
    var externalSegmenter: ExternalSegmenterKind? {
        guard engine == .external,
              let option = resolved.first(where: { $0.spec.key == ExternalEngineOptionKey.segmenter }),
              case .string(let name) = option.value
        else { return nil }
        return ExternalSegmenterKind(rawValue: name)
    }
}

/// The engine of `--engine external:<cmd>`: the stream engine, or the utterance engine
/// when the options name a segmenter.
func makeExternalEngine(command: String, language: String, options: EngineOptions) -> any TranscriptionEngine {
    switch options.externalSegmenter {
    case nil:
        return ExternalEngine(command: command, language: language, options: options.passthrough)
    case .silero:
        return ExternalUtteranceEngine(
            segmenter: SileroSegmenter(settings: UtteranceSegmenter.Settings(endpointing: options)),
            recognizer: ExternalUtteranceRecognizer(command: command, language: language, options: options.passthrough))
    }
}

// MARK: - Engine

/// An external engine in utterance mode, the preset of a vo segmenter and
/// `ExternalUtteranceRecognizer`. Its name is the stream engine's, so the JSONL
/// `engine` field does not depend on the mode.
struct ExternalUtteranceEngine<SegmenterComponent: Segmenter>: UtteranceEngine {
    /// Open schema, as in stream mode. `externalEngineOptions` reads vo's keys.
    static var optionSchema: [EngineOptionSpec] { [] }

    let segmenter: SegmenterComponent
    let recognizer: ExternalUtteranceRecognizer

    var name: String { recognizer.engineName }

    /// SIGTERM every child, SIGKILL those still running after `terminationGrace`.
    func shutdown() async {
        await recognizer.children.terminateAll(grace: ExternalEngine.terminationGrace)
    }
}

/// Runs the command once per channel and sends it each utterance in turn.
struct ExternalUtteranceRecognizer: UtteranceRecognizer {
    /// The model behind the command is unknown, so the default is that of the
    /// built-in Parakeet, and the limit that of Whisper's 30 s window.
    static let defaultMaxUtteranceSeconds = ParakeetRecognizer.maxUtteranceSeconds
    static let maxUtteranceLimitSeconds = 29.0

    /// The text after `external:`, as typed.
    let command: String
    /// BCP-47, passed as `--lang`.
    let language: String
    let options: [PassthroughEngineOption]
    /// Where the child's stderr lines and vo's warnings about its stdout go.
    let log: @Sendable (String) -> Void
    let engineName: String
    let children = ExternalEngineChildren()

    init(
        command: String,
        language: String,
        options: [PassthroughEngineOption] = [],
        log: @escaping @Sendable (String) -> Void = emitProgress
    ) {
        self.command = command
        self.language = language
        self.options = options
        self.log = log
        engineName = ExternalEngine(command: command, language: language).name
    }

    var sampleRate: Int { Int(ExternalEngine.sampleRate) }

    var dependencies: [any Dependency] { [ExternalCommand(command: command)] }

    /// The command loads its own model after it starts.
    func prepare() async throws {}

    func arguments(channel: AudioChannel) -> [String] {
        ["--channel", channel.rawValue, "--lang", language, "--mode", "utterance"]
            + options.flatMap { ["--\($0.key)", $0.value] }
    }

    func channelRecognizer(channel: AudioChannel) async throws -> any ChannelRecognizer {
        let process = try ExternalEngineProcess.spawn(
            executable: try resolveExternalEngineExecutable(command), arguments: arguments(channel: channel))
        if !children.insert(process) {
            // Shutdown already ran and would not see this child, which would then
            // outlive vo. The session ends as for every child stopped by it.
            process.requestTermination()
            Task { await process.terminate(grace: ExternalEngine.terminationGrace) }
        }
        return ExternalChannelRecognizer(
            process: process, engineName: engineName, channel: channel, children: children, log: log)
    }
}

// MARK: - One channel

/// One answer line of the command.
private enum ExternalAnswer: Sendable {
    /// The segment of the answer, nil for an empty text or a line vo cannot read.
    case answer(TranscriptSegment?)
}

/// The command stopped because vo asked it to (Ctrl-C), so its session ends quietly.
private struct ExternalEngineStopped: Error {}

/// State the stdout pump and the session share.
private final class ExternalSessionState: @unchecked Sendable {
    private let lock = NSLock()
    private var readySeen = false
    private var onReady: (@Sendable () -> Void)?
    private var stdinClosed = false
    private var stdoutEndedEarly = false

    /// The command wrote `{"ready":true}`.
    func readyLine() {
        let callback: (@Sendable () -> Void)? = lock.withLock {
            guard !readySeen else { return nil }
            readySeen = true
            defer { onReady = nil }
            return onReady
        }
        callback?()
    }

    /// Call `ready` once the command has said it is ready, now if it already has.
    func whenReady(_ ready: @escaping @Sendable () -> Void) {
        let now = lock.withLock {
            if readySeen { return true }
            onReady = ready
            return false
        }
        if now { ready() }
    }

    /// vo closes stdin. True when stdout had already ended, so the command stopped
    /// before its input ended.
    func closeStdin() -> Bool {
        lock.withLock {
            stdinClosed = true
            return stdoutEndedEarly
        }
    }

    /// stdout reached end of file.
    func stdoutEnd() {
        lock.withLock { stdoutEndedEarly = !stdinClosed }
    }

    /// stdout ended before vo closed stdin.
    var endedBeforeStdinClosed: Bool { lock.withLock { stdoutEndedEarly } }
}

/// One channel's command. Each utterance goes to stdin as a JSON header line,
/// `{"start":S,"end":E,"samples":N}`, followed by N samples of 16 kHz mono s16le, and
/// the next answer line on stdout is its answer. vo sends an utterance only once the
/// previous one has its answer, which the contract allows but does not require.
private final class ExternalChannelRecognizer: ChannelRecognizer, @unchecked Sendable {
    private let process: ExternalEngineProcess
    private let engineName: String
    private let channel: AudioChannel
    private let children: ExternalEngineChildren
    private let state: ExternalSessionState
    private let stderrTail: LineTail
    private let stdoutPump: Task<Void, Never>
    private let stderrPump: Task<Void, Never>
    // The session task alone reads the answers and counts.
    private var answers: AsyncStream<ExternalAnswer>.Iterator
    private var sent = 0
    private var answered = 0

    init(
        process: ExternalEngineProcess,
        engineName: String,
        channel: AudioChannel,
        children: ExternalEngineChildren,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.process = process
        self.engineName = engineName
        self.channel = channel
        self.children = children
        let (stream, continuation) = AsyncStream.makeStream(of: ExternalAnswer.self)
        answers = stream.makeAsyncIterator()

        let stderrTail = LineTail(capacity: 5)
        self.stderrTail = stderrTail
        let stderrPrefix = "[engine \(channel.rawValue)]"
        stderrPump = Task {
            await process.pumpLines(from: process.stderrFD) { line in
                let text = String(decoding: line, as: UTF8.self)
                stderrTail.append(text)
                log("\(stderrPrefix) \(text)")
            }
        }
        let state = ExternalSessionState()
        self.state = state
        stdoutPump = Task {
            await process.pumpLines(from: process.stdoutFD) { line in
                // A blank line is not a JSON line, so it answers nothing.
                if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return }
                switch parseExternalEngineLine(line) {
                case .ready:
                    state.readyLine()
                case .segment(let segment):
                    continuation.yield(.answer(segment))
                case .empty:
                    continuation.yield(.answer(nil))
                case .malformed(let reason):
                    // Counted as the answer it was meant to be, so the answers after it
                    // stay with their utterances.
                    log("vo: \(engineName) on the \(channel.rawValue) channel wrote an answer vo cannot read, \(reason), so its utterance has no segment: \(linePreview(line))")
                    continuation.yield(.answer(nil))
                }
            }
            continuation.finish()
            state.stdoutEnd()
        }
    }

    func withSession(
        input: PCMInput,
        ready: @escaping @Sendable () -> Void,
        _ body: () async throws -> Void
    ) async throws {
        state.whenReady(ready)
        // A command that stops while vo waits for speech would otherwise be noticed
        // only at the next utterance. Ending the input ends the session now.
        let watcher = Task { [stdoutPump, state] in
            await stdoutPump.value
            if state.endedBeforeStdinClosed { await input.finish() }
        }
        defer {
            watcher.cancel()
            children.remove(process)
        }
        let process = process
        try await withTaskCancellationHandler {
            do {
                try await body()
            } catch is ExternalEngineStopped {
                return
            } catch {
                stop()
                throw error
            }
            // A cancelled session has lost its consumer.
            if Task.isCancelled {
                stop()
                return
            }
            try await finish()
        } onCancel: {
            // Signalled here, so the child gets SIGTERM even when vo exits before the
            // session task runs again.
            process.requestTermination()
            Task { await process.terminate(grace: ExternalEngine.terminationGrace) }
        }
    }

    func recognize(_ utterance: Utterance) async throws -> RecognizedUtterance {
        sent += 1
        guard await process.write(utteranceRecord(utterance)) else {
            throw await failure(reason: "before it read utterance \(sent)")
        }
        guard case .answer(let segment)? = await answers.next() else {
            throw await failure(reason: "before it answered utterance \(sent)")
        }
        answered += 1
        return recognizedUtterance(answer: segment, for: utterance)
    }

    /// Close stdin, wait for the command to exit, and check that it exited cleanly
    /// after its input ended with exactly one answer per utterance.
    private func finish() async throws {
        let endedEarly = state.closeStdin()
        await process.closeStdin()
        await stdoutPump.value
        await stderrPump.value
        let status = await process.waitForExit()
        if process.terminationRequested { return }
        var extra = 0
        while await answers.next() != nil { extra += 1 }

        var reason: String?
        if status != 0 || endedEarly {
            reason = describeWaitStatus(status) + (endedEarly ? " before its input ended" : "")
        } else if extra > 0 {
            reason = "wrote \(counted(answered + extra, "answer")) for \(counted(sent, "utterance"))"
        }
        if let reason {
            throw VoError.externalEngineFailed(
                engine: engineName, channel: channel, reason: reason, stderrTail: stderrTail.lines)
        }
    }

    /// Why the command could not take or answer an utterance. It has stopped, so its
    /// pipes are drained and its exit is reported.
    private func failure(reason: String) async -> Error {
        await stdoutPump.value
        await stderrPump.value
        let status = await process.waitForExit()
        if process.terminationRequested { return ExternalEngineStopped() }
        return VoError.externalEngineFailed(
            engine: engineName, channel: channel, reason: "\(describeWaitStatus(status)) \(reason)",
            stderrTail: stderrTail.lines)
    }

    private func stop() {
        process.requestTermination()
        let process = process
        Task { await process.terminate(grace: ExternalEngine.terminationGrace) }
    }
}

private func counted(_ count: Int, _ noun: String) -> String {
    "\(count) \(noun)\(count == 1 ? "" : "s")"
}

// MARK: - Records

/// The stdin record of one utterance: `{"start":S,"end":E,"samples":N}\n`, then N samples
/// of mono s16le. S and E are seconds on the engine input timeline.
func utteranceRecord(_ utterance: Utterance) -> Data {
    let samples = utterance.samples
    var record = Data("{\"start\":\(utterance.start),\"end\":\(utterance.end),\"samples\":\(samples.count)}\n".utf8)
    var pcm = [Int16](repeating: 0, count: samples.count)
    for (index, sample) in samples.enumerated() where sample.isFinite {
        pcm[index] = Int16(max(-32768, min(32767, (sample * 32768).rounded())))
    }
    pcm.withUnsafeBytes { record.append(contentsOf: $0) }
    return record
}

/// An answer as the recognized utterance of the session loop. The answer's span is
/// absolute, and a bound it leaves out is the utterance's.
func recognizedUtterance(answer: TranscriptSegment?, for utterance: Utterance) -> RecognizedUtterance {
    guard let answer else { return RecognizedUtterance(text: "", tokens: []) }
    let start = answer.start ?? utterance.start
    let end = answer.end ?? utterance.end
    return RecognizedUtterance(
        text: answer.text,
        tokens: [RecognizedToken(
            start: start - utterance.start, end: end - utterance.start, confidence: answer.confidence?.mean)],
        lang: answer.lang
    )
}
