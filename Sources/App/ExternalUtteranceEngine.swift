import ArgumentParser
@preconcurrency import AVFoundation
import Foundation

// Utterance mode of the external engine contract. With `--engine-option segmenter=NAME`,
// Escuta cuts the input itself and the command only recognizes. The command gets one framed
// record per utterance on stdin and writes one JSON answer line per utterance on stdout.
// Without `segmenter`, `external:` stays the stream engine of `ExternalEngine.swift`.

// MARK: - Options

/// Keys of an external engine's options that Escuta reads itself. `segmenter`
/// (`SegmenterOptionKey.segmenter`) selects utterance mode.
enum ExternalEngineOptionKey {
    /// Escuta passes `--mode utterance` itself in utterance mode.
    static let mode = "mode"
}

/// Escuta's options of an external engine in utterance mode, the endpointing options and
/// the segmenter registry's. Every other key passes through to the command.
let externalUtteranceOptionSchema: [EngineOptionSpec] = endpointingOptionSchema(
    maxUtterance: ExternalUtteranceRecognizer.defaultMaxUtteranceSeconds,
    maxUtteranceLimit: ExternalUtteranceRecognizer.maxUtteranceLimitSeconds
) + segmenterOptionSchema()

/// Split an external engine's options. Without `segmenter` every option passes through,
/// as before utterance mode existed. With it, `segmenter` and the endpointing keys are
/// Escuta's, checked against `externalUtteranceOptionSchema` and never passed on.
func externalEngineOptions(_ options: [PassthroughEngineOption], configPath: String) throws -> EngineOptions {
    guard options.contains(where: { $0.key == SegmenterOptionKey.segmenter }) else {
        return EngineOptions(engine: .external, resolved: [], passthrough: options)
    }
    func problem(_ reason: String, _ option: PassthroughEngineOption) -> Error {
        switch option.source {
        case .config:
            AppError.invalidConfigFile(path: configPath, reason: "engine external: \(reason)\n\(externalUtteranceOptionsHelp)")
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
        throw problem("Escuta sets --mode itself when segmenter is set.", mode)
    }
    let engineOptions = EngineOptions(engine: .external, resolved: resolved, passthrough: passthrough)
    try checkSegmenterOptions(engineOptions, configPath: configPath)
    return engineOptions
}

private var externalUtteranceOptionsHelp: String {
    let width = externalUtteranceOptionSchema.map(\.key.count).max() ?? 0
    let lines = externalUtteranceOptionSchema.map { spec in
        "  \(spec.key.padding(toLength: width, withPad: " ", startingAt: 0))  "
            + "\(spec.constraint), default \(spec.defaultValue). \(spec.summary)"
    }
    return (["Options Escuta reads from engine external when segmenter is set:"] + lines).joined(separator: "\n")
}

extension EngineOptions {
    /// The segmenter of an external engine in utterance mode, nil in stream mode.
    var externalSegmenter: SegmenterKind? {
        guard engine == .external, resolved.contains(where: { $0.spec.key == SegmenterOptionKey.segmenter }) else {
            return nil
        }
        return SegmenterKind(options: self)
    }
}

/// The engine of `--engine external:<cmd>`: the stream engine, or the utterance engine
/// when the options name a segmenter.
func makeExternalEngine(command: String, language: String, options: EngineOptions) -> any TranscriptionEngine {
    guard let kind = options.externalSegmenter else {
        return ExternalEngine(command: command, language: language, options: options.passthrough)
    }
    return ExternalUtteranceEngine(
        segmenter: makeSegmenter(kind, options: options),
        recognizer: ExternalUtteranceRecognizer(command: command, language: language, options: options.passthrough))
}

/// The Silero cache under `external`, only in utterance mode, the one mode that can use
/// it. `doctorSegmenterModelReport` then notes it as unused with `segmenter=energy`.
func doctorExternalSegmenterModelReports(_ reports: [EngineOptionsReport]) -> [ModelReport] {
    let external = reports.first { $0.engine == .external }
    guard external?.options.contains(where: { $0.spec.key == SegmenterOptionKey.segmenter }) == true else { return [] }
    return [inspectCachedModel(sileroCachedModel, engine: .external)]
}

// MARK: - Engine

/// An external engine in utterance mode, the preset of an Escuta segmenter and
/// `ExternalUtteranceRecognizer`. Its name is the stream engine's, so the JSONL
/// `engine` field does not depend on the mode.
struct ExternalUtteranceEngine: UtteranceEngine {
    /// Open schema, as in stream mode. `externalEngineOptions` reads Escuta's keys.
    static var optionSchema: [EngineOptionSpec] { [] }

    let segmenter: any Segmenter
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
    /// Where the child's stderr lines and Escuta's warnings about its stdout go.
    let log: @Sendable (Event) -> Void
    let engineName: String
    let children = ExternalEngineChildren()

    init(
        command: String,
        language: String,
        options: [PassthroughEngineOption] = [],
        log: @escaping @Sendable (Event) -> Void = { report($0) }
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
            // outlive Escuta. The session ends as for every child stopped by it.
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
    /// The segment of the answer, nil for an empty text or a line Escuta cannot read.
    case answer(TranscriptSegment?)
}

/// The command stopped because Escuta asked it to (Ctrl-C), so its session ends quietly.
private struct ExternalEngineStopped: Error {}

/// State the stdout pump and the session share.
private final class ExternalSessionState: @unchecked Sendable {
    private let lock = NSLock()
    private var readySeen = false
    private var onReady: (@Sendable () -> Void)?
    private var stdinClosed = false
    private var stdoutEndedEarly = false
    private var sent = 0
    private var received = 0
    private var strayAnswer = false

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

    /// Escuta closes stdin. True when stdout had already ended, so the command stopped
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

    /// stdout ended before Escuta closed stdin.
    var endedBeforeStdinClosed: Bool { lock.withLock { stdoutEndedEarly } }

    /// Escuta is about to send the next utterance. Returns its number from 1.
    func willSend() -> Int {
        lock.withLock {
            sent += 1
            return sent
        }
    }

    /// An answer line arrived. One that arrives while no utterance waits for its answer
    /// would shift every later text onto the wrong utterance.
    func answerArrived() {
        lock.withLock {
            if received >= sent { strayAnswer = true }
            received += 1
        }
    }

    /// The answers and the utterances so far.
    var counts: (answers: Int, utterances: Int) { lock.withLock { (received, sent) } }

    /// The counts, once an answer arrived that no utterance waited for.
    var strayCounts: (answers: Int, utterances: Int)? {
        lock.withLock { strayAnswer ? (received, sent) : nil }
    }
}

/// One channel's command. Each utterance goes to stdin as a JSON header line,
/// `{"start":S,"end":E,"samples":N}`, followed by N samples of 16 kHz mono s16le, and
/// the next answer line on stdout is its answer. Escuta sends an utterance only once the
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
    // The session task alone reads the answers.
    private var answers: AsyncStream<ExternalAnswer>.Iterator

    init(
        process: ExternalEngineProcess,
        engineName: String,
        channel: AudioChannel,
        children: ExternalEngineChildren,
        log: @escaping @Sendable (Event) -> Void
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
                log(.childLine(source: "engine", channel: channel, prefix: stderrPrefix, line: text))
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
                    state.answerArrived()
                    continuation.yield(.answer(segment))
                case .empty:
                    state.answerArrived()
                    continuation.yield(.answer(nil))
                case .malformed(let reason):
                    // Counted as the answer it was meant to be, so the answers after it
                    // stay with their utterances.
                    state.answerArrived()
                    log(.warning(
                        "engine-answer-unreadable",
                        "\(engineName) on the \(channel.rawValue) channel wrote an answer Escuta cannot read, \(reason), so its utterance has no segment: \(linePreview(line))",
                        hint: "Answer each utterance with one JSON object with a string text.",
                        channel: channel))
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
        // A command that stops while Escuta waits for speech would otherwise be noticed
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
                await process.closeStdin()
                return
            } catch {
                stop()
                await process.closeStdin()
                throw error
            }
            // A cancelled session has lost its consumer.
            if Task.isCancelled {
                stop()
                await process.closeStdin()
                return
            }
            try await finish()
        } onCancel: {
            // Signalled here, so the child gets SIGTERM even when Escuta exits before the
            // session task runs again.
            process.requestTermination()
            Task { await process.terminate(grace: ExternalEngine.terminationGrace) }
        }
    }

    func recognize(_ utterance: Utterance) async throws -> RecognizedUtterance {
        // With one utterance in flight, a stray answer is seen before the next record
        // goes out, so no later utterance gets the wrong text. One that arrives after
        // that record is caught only by the count at exit.
        if let counts = state.strayCounts {
            throw AppError.externalEngineFailed(
                engine: engineName, channel: channel, reason: tooManyAnswers(counts), stderrTail: stderrTail.lines)
        }
        let number = state.willSend()
        guard await process.write(utteranceRecord(utterance)) else {
            throw await failure(reason: "before it read utterance \(number)", closedPipe: "stdin")
        }
        guard case .answer(let segment)? = await answers.next() else {
            throw await failure(reason: "before it answered utterance \(number)", closedPipe: "stdout")
        }
        return recognizedUtterance(answer: segment, for: utterance)
    }

    /// Close stdin, wait for the command to exit, and check that it exited cleanly
    /// after its input ended with exactly one answer per utterance.
    private func finish() async throws {
        let endedEarly = state.closeStdin()
        await process.closeStdin()
        await stdoutPump.value
        let (status, stoppedHere) = await reap()
        await stderrPump.value
        if process.terminationRequested && !stoppedHere { return }
        let counts = state.counts

        var reason: String?
        if stoppedHere {
            reason = "kept running with its stdout closed " + (endedEarly ? "before its input ended" : "after its input ended")
        } else if status != 0 || endedEarly {
            reason = describeWaitStatus(status) + (endedEarly ? " before its input ended" : "")
        } else if counts.answers > counts.utterances {
            reason = tooManyAnswers(counts)
        }
        if let reason {
            throw AppError.externalEngineFailed(
                engine: engineName, channel: channel, reason: reason, stderrTail: stderrTail.lines)
        }
    }

    /// Why the command could not take or answer an utterance, after it closed
    /// `closedPipe`. Its exit is reported, and its pipes are drained.
    private func failure(reason: String, closedPipe: String) async -> Error {
        let (status, stoppedHere) = await reap()
        await stdoutPump.value
        await stderrPump.value
        if process.terminationRequested && !stoppedHere { return ExternalEngineStopped() }
        let why = stoppedHere ? "kept running with its \(closedPipe) closed" : describeWaitStatus(status)
        return AppError.externalEngineFailed(
            engine: engineName, channel: channel, reason: "\(why) \(reason)", stderrTail: stderrTail.lines)
    }

    /// Wait for the command to exit once it has stopped reading or answering. One that
    /// keeps running is stopped after `terminationGrace`, as `TextFilter` does, so the
    /// session does not wait for it forever. `stoppedHere` is true when Escuta stopped it
    /// here, which is still a failure of the command.
    private func reap() async -> (status: Int32, stoppedHere: Bool) {
        let deadline = ContinuousClock.now + ExternalEngine.terminationGrace
        while !process.hasExited, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        var stoppedHere = false
        if !process.hasExited {
            stoppedHere = !process.terminationRequested
            await process.terminate(grace: ExternalEngine.terminationGrace)
        }
        return (await process.waitForExit(), stoppedHere)
    }

    private func tooManyAnswers(_ counts: (answers: Int, utterances: Int)) -> String {
        "wrote \(counted(counts.answers, "answer")) for \(counted(counts.utterances, "utterance"))"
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
