@preconcurrency import AVFoundation
import Darwin
import Foundation
import Testing
@testable import App

// MARK: - Helpers

private func line(_ text: String) -> Data { Data(text.utf8) }

private func segment(_ parsed: ExternalEngineLine) -> TranscriptSegment? {
    if case .segment(let segment) = parsed { return segment }
    return nil
}

private func isReady(_ parsed: ExternalEngineLine) -> Bool {
    if case .ready = parsed { return true }
    return false
}

private func isEmpty(_ parsed: ExternalEngineLine) -> Bool {
    if case .empty = parsed { return true }
    return false
}

private func malformedReason(_ parsed: ExternalEngineLine) -> String? {
    if case .malformed(let reason) = parsed { return reason }
    return nil
}

/// A temp directory holding one `/bin/sh` fake engine. The script body can use `$DIR`
/// for the directory, to leave files behind for the test to read.
private struct FakeEngineScript {
    let dir: URL
    let path: String

    init(_ body: String) throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-external-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("fake-engine").path
        let script = "#!/bin/sh\nDIR='\(dir.path)'\n\(body)\n"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
    }

    func read(_ name: String) throws -> String {
        try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    func data(_ name: String) throws -> Data {
        try Data(contentsOf: dir.appendingPathComponent(name))
    }

    /// Wait for the script to leave `name` behind.
    func waitFor(_ name: String, seconds: Double = 30) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if let text = try? read(name), text.hasSuffix("\n") { return text }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    func remove() {
        try? FileManager.default.removeItem(at: dir)
    }
}

/// Log lines an engine wrote, in order.
private final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

private func int16Chunk(_ samples: [Int16]) -> PCMChunk {
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { buffer.int16ChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    return PCMChunk(buffer: buffer)
}

private func littleEndianBytes(_ samples: [Int16]) -> Data {
    samples.withUnsafeBufferPointer { Data(buffer: $0) }
}

/// Send `chunks` to `input`, then end it when `finish` is set. A live input stays open.
private func send(_ chunks: [[Int16]], to input: PCMInput, finish: Bool = true) {
    Task {
        for samples in chunks { await input.send(int16Chunk(samples)) }
        if finish { await input.finish() }
    }
}

private struct Outcome {
    var events: [EngineEvent] = []
    var error: Error?

    var texts: [String] {
        events.compactMap { if case .finalized(let segment) = $0 { segment.text } else { nil } }
    }

    var segments: [TranscriptSegment] {
        events.compactMap { if case .finalized(let segment) = $0 { segment } else { nil } }
    }

    var readyCount: Int {
        events.filter { if case .ready = $0 { true } else { false } }.count
    }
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

/// Events a background consumer has seen so far, and whether its stream has ended.
private final class Consumer: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [EngineEvent] = []
    private var ended = false
    private(set) var task: Task<Void, Never>!

    init(_ stream: AsyncThrowingStream<EngineEvent, Error>) {
        task = Task { [self] in
            do {
                for try await event in stream { lock.withLock { events.append(event) } }
            } catch {}
            lock.withLock { ended = true }
        }
    }

    var hasEnded: Bool { lock.withLock { ended } }
    var sawReady: Bool {
        lock.withLock { events.contains { if case .ready = $0 { true } else { false } } }
    }

    /// Wait for `.ready` while the stream runs. A loaded machine can take many seconds
    /// to start a shell, so a running stream gets no time limit. The wait fails once
    /// the stream has ended without `.ready`.
    func waitForReadyWhileRunning() async throws {
        while true {
            // The check comes before the read, so a ready line written before the end counts.
            let ended = hasEnded
            if sawReady { return }
            if ended { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private func processIsGone(_ pid: pid_t) -> Bool {
    kill(pid, 0) == -1 && errno == ESRCH
}

/// Poll until `pid` is gone, for at most `seconds`.
private func waitUntilGone(_ pid: pid_t, seconds: Double) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if processIsGone(pid) { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return processIsGone(pid)
}

// MARK: - Line parsing

@Suite("External engine stdout lines")
struct ExternalEngineLineTests {
    @Test func segmentWithEveryField() throws {
        let parsed = try #require(segment(parseExternalEngineLine(line(
            #"{"start":0.5,"end":1.25,"text":"hello","lang":"pt-BR","confidence":0.75}"#))))
        #expect(parsed.text == "hello")
        #expect(parsed.start == 0.5)
        #expect(parsed.end == 1.25)
        #expect(parsed.lang == "pt-BR")
        #expect(parsed.confidence?.mean == 0.75)
        #expect(parsed.confidence?.min == 0.75)
    }

    /// Only text is required. Missing fields stay nil, never filled in.
    @Test func onlyTextIsRequired() throws {
        let parsed = try #require(segment(parseExternalEngineLine(line(#"{"text":"bare"}"#))))
        #expect(parsed.start == nil)
        #expect(parsed.end == nil)
        #expect(parsed.lang == nil)
        #expect(parsed.confidence == nil)
    }

    /// Times that are not numbers (a boolean, a string) give nil offsets, and so does a
    /// confidence outside 0 to 1.
    @Test func unusableValuesBecomeNil() throws {
        let parsed = try #require(segment(parseExternalEngineLine(line(
            #"{"start":true,"end":"2","text":"x","lang":"","confidence":1.5}"#))))
        #expect(parsed.start == nil)
        #expect(parsed.end == nil)
        #expect(parsed.lang == nil)
        #expect(parsed.confidence == nil)
    }

    @Test func langIsNormalizedToBCP47() throws {
        #expect(segment(parseExternalEngineLine(line(#"{"text":"x","lang":"pt_BR"}"#)))?.lang == "pt-BR")
        #expect(segment(parseExternalEngineLine(line(#"{"text":"x","lang":"en"}"#)))?.lang == "en")
    }

    @Test func unicodeAndEscapesDecode() throws {
        let parsed = try #require(segment(parseExternalEngineLine(line(
            #"{"text":"  caf\u00e9 \"東京\" \\ tab\there 🎤 "}"#))))
        #expect(parsed.text == "café \"東京\" \\ tab\there 🎤")
    }

    @Test func readyLine() {
        #expect(isReady(parseExternalEngineLine(line(#"{"ready":true}"#))))
        #expect(isReady(parseExternalEngineLine(line(#" {"ready": true} "#))))
        #expect(malformedReason(parseExternalEngineLine(line(#"{"ready":false}"#))) == "it has no \"text\"")
        #expect(malformedReason(parseExternalEngineLine(line(#"{"ready":1}"#))) == "it has no \"text\"")
    }

    @Test func blankLinesAndEmptyTextAreNotWarnedAbout() {
        #expect(isEmpty(parseExternalEngineLine(Data())))
        #expect(isEmpty(parseExternalEngineLine(line(" \t\r"))))
        #expect(isEmpty(parseExternalEngineLine(line(#"{"start":0,"end":1,"text":"  "}"#))))
    }

    @Test func malformedLinesSayWhy() {
        #expect(malformedReason(parseExternalEngineLine(line("not json"))) == "it is not JSON")
        #expect(malformedReason(parseExternalEngineLine(line(#"{"text":"cut"#))) == "it is not JSON")
        #expect(malformedReason(parseExternalEngineLine(line("[1,2]"))) == "it is not a JSON object")
        #expect(malformedReason(parseExternalEngineLine(line(#"{"start":0,"end":1}"#))) == "it has no \"text\"")
        #expect(malformedReason(parseExternalEngineLine(line(#"{"text":5}"#))) == "its \"text\" is not a string")
    }
}

@Suite("External engine line framing")
struct LineFramerTests {
    @Test func lineSplitAcrossReadsComesOutWhole() {
        var framer = LineFramer()
        #expect(framer.append(line(#"{"text":"he"#)).isEmpty)
        #expect(framer.append(line(#"llo"}"#)).isEmpty)
        #expect(framer.append(line("\n")) == [line(#"{"text":"hello"}"#)])
        #expect(framer.finish() == nil)
    }

    @Test func severalLinesInOneRead() {
        var framer = LineFramer()
        #expect(framer.append(line("a\nb\n\nc")) == [line("a"), line("b"), Data()])
        #expect(framer.append(line("\n")) == [line("c")])
    }

    @Test func crlfEndsALine() {
        var framer = LineFramer()
        #expect(framer.append(line("a\r\nb\r")) == [line("a")])
        #expect(framer.append(line("\n")) == [line("b")])
    }

    /// A multi-byte character split between reads is rejoined before decoding.
    @Test func utf8SplitAcrossReads() {
        var framer = LineFramer()
        let bytes = Array("é\n".utf8)
        #expect(framer.append(Data(bytes[0..<1])).isEmpty)
        let lines = framer.append(Data(bytes[1...]))
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["é"])
    }

    @Test func unterminatedLastLineIsKeptAtEnd() {
        var framer = LineFramer()
        #expect(framer.append(line("a\nlast\r")) == [line("a")])
        #expect(framer.finish() == line("last"))
        #expect(framer.finish() == nil)
    }
}

// MARK: - Command and name

@Suite("External engine command")
struct ExternalEngineCommandTests {
    @Test func nameIsExternalPlusTheBasename() {
        #expect(ExternalEngine(command: "/opt/engines/engine-rs", language: "und").name == "external:engine-rs")
        #expect(ExternalEngine(command: "~/bin/whisper", language: "und").name == "external:whisper")
        #expect(ExternalEngine(command: "engine-rs", language: "und").name == "external:engine-rs")
    }

    @Test func argumentsCarryChannelLangAndOptionsInOrder() {
        let engine = ExternalEngine(
            command: "x",
            language: "pt-BR",
            options: [
                PassthroughEngineOption(key: "model", value: "/m x", source: .config),
                PassthroughEngineOption(key: "beam", value: "4", source: .cli),
            ]
        )
        #expect(engine.arguments(channel: .speaker)
            == ["--channel", "speaker", "--lang", "pt-BR", "--model", "/m x", "--beam", "4"])
        #expect(engine.arguments(channel: .file).prefix(2) == ["--channel", "file"])
    }

    @Test func pathsAreCheckedAndNamesSearchedInPATH() throws {
        let script = try FakeEngineScript("exit 0")
        defer { script.remove() }
        let dir = script.dir.path
        let plain = script.dir.appendingPathComponent("plain").path
        try "data".write(toFile: plain, atomically: true, encoding: .utf8)

        #expect(try resolveExternalEngineExecutable(script.path, searchPath: nil) == script.path)
        #expect(try resolveExternalEngineExecutable("fake-engine", searchPath: "/nonexistent:\(dir)") == script.path)

        #expect(throws: AppError.self) { try resolveExternalEngineExecutable("\(dir)/missing", searchPath: nil) }
        #expect(throws: AppError.self) { try resolveExternalEngineExecutable(dir, searchPath: nil) }
        #expect(throws: AppError.self) { try resolveExternalEngineExecutable(plain, searchPath: nil) }
        #expect(throws: AppError.self) { try resolveExternalEngineExecutable("fake-engine", searchPath: "/nonexistent") }

        func message(_ command: String, _ searchPath: String?) -> String? {
            do {
                _ = try resolveExternalEngineExecutable(command, searchPath: searchPath)
                return nil
            } catch {
                return (error as? AppError)?.description
            }
        }
        #expect(message("\(dir)/missing", nil) == "External engine \(dir)/missing does not exist.")
        #expect(message(plain, nil) == "External engine \(plain) is not an executable file (try chmod +x).")
        #expect(message("plain", dir) == "External engine \(plain) is not an executable file (try chmod +x).")
        #expect(message("nope", dir)
            == "External engine nope was not found in PATH. Give its path, as external:/path/to/nope.")
    }

    /// The command is a dependency, so a run fails on it before any capture opens.
    @Test func dependencyCheckFailsForACommandThatCannotRun() async throws {
        await #expect(throws: AppError.self) {
            try await resolveDependencies(ExternalEngine(command: "/nonexistent/engine", language: "und").dependencies)
        }
        #expect(try await resolveDependencies(ExternalEngine(command: "/bin/sh", language: "und").dependencies).isEmpty)
    }

    @Test func inputFormatIs16kMonoInt16() async throws {
        let format = try await ExternalEngine(command: "x", language: "und").inputFormat()
        #expect(format.sampleRate == 16000)
        #expect(format.channelCount == 1)
        #expect(format.commonFormat == .pcmFormatInt16)
        #expect(format.isInterleaved)
    }
}

// MARK: - Child process

@Suite("External engine process", .timeLimit(.minutes(1)))
struct ExternalEngineProcessTests {
    /// The child gets --channel, --lang and each option, and its stdin carries every
    /// sample as little-endian Int16, in order, closed at the end of input.
    @Test func argumentsAndPCMReachTheChild() async throws {
        let script = try FakeEngineScript(#"""
        printf '%s\n' "$@" > "$DIR/args"
        cat > "$DIR/stdin.raw"
        """#)
        defer { script.remove() }
        let engine = ExternalEngine(
            command: script.path,
            language: "pt-BR",
            options: [PassthroughEngineOption(key: "beam", value: "4", source: .cli)],
            log: { _ in }
        )
        let chunks: [[Int16]] = [[0, 1, -1, .max], [.min, 1234], [-4321]]
        let input = PCMInput(capacity: 8)
        send(chunks, to: input)
        let outcome = await collect(engine.transcribe(channel: .mic, input: input))

        #expect(outcome.error == nil)
        #expect(try script.read("args") == "--channel\nmic\n--lang\npt-BR\n--beam\n4\n")
        #expect(try script.data("stdin.raw") == littleEndianBytes(chunks.flatMap { $0 }))
    }

    /// Lines the child writes after stdin closes still arrive, after `.ready`, and the
    /// stream then finishes cleanly. Segment fields map onto `TranscriptSegment`.
    @Test func segmentsWrittenAfterEndOfInputArrive() async throws {
        let script = try FakeEngineScript(#"""
        echo '{"ready":true}'
        cat > /dev/null
        echo '{"start":0.5,"end":1.25,"text":" olá ","lang":"pt_BR","confidence":0.9}'
        printf '%s\r\n' '{"text":"crlf"}'
        printf '%s' '{"start":2,"end":3,"text":"unterminated"}'
        """#)
        defer { script.remove() }
        let engine = ExternalEngine(command: script.path, language: "und", log: { _ in })
        let input = PCMInput(capacity: 8)
        send([[1, 2, 3]], to: input)
        let outcome = await collect(engine.transcribe(channel: .file, input: input))

        #expect(outcome.error == nil)
        #expect(outcome.readyCount == 1)
        if case .ready = outcome.events.first {} else { Issue.record("first event is not .ready") }
        #expect(outcome.texts == ["olá", "crlf", "unterminated"])
        let first = try #require(outcome.segments.first)
        #expect(first.start == 0.5)
        #expect(first.end == 1.25)
        #expect(first.lang == "pt-BR")
        #expect(first.confidence?.mean == 0.9)
        #expect(first.confidence?.min == 0.9)
        #expect(outcome.segments[2].start == 2)
    }

    /// A non-zero exit ends the stream with an error naming the status and the last
    /// stderr lines, after the segments that came before it. Every stderr line is
    /// forwarded with the channel prefix.
    @Test func crashReportsStatusAndLastStderrLines() async throws {
        let script = try FakeEngineScript(#"""
        echo '{"text":"before"}'
        for i in 1 2 3 4 5 6 7; do echo "log $i" >&2; done
        exit 3
        """#)
        defer { script.remove() }
        let logs = LogLines()
        let engine = ExternalEngine(command: script.path, language: "und", log: { logs.append($0.text) })
        let input = PCMInput(capacity: nil)
        send([[1, 2]], to: input, finish: false)
        let outcome = await collect(engine.transcribe(channel: .speaker, input: input))

        #expect(outcome.texts == ["before"])
        let error = try #require(outcome.error as? AppError)
        guard case .externalEngineFailed(let name, let channel, let reason, let tail) = error else {
            Issue.record("unexpected error \(error)")
            return
        }
        #expect(name == "external:fake-engine")
        #expect(channel == .speaker)
        #expect(reason == "exited with status 3")
        #expect(tail == ["log 3", "log 4", "log 5", "log 6", "log 7"])
        #expect(error.description.hasPrefix("Engine external:fake-engine on the speaker channel exited with status 3.\nIts last stderr lines:\n  log 3"))
        #expect(logs.all == (1...7).map { "[engine speaker] log \($0)" })
    }

    /// A child that exits 0 while Escuta still has input for it did not finish its job.
    @Test func cleanExitBeforeTheInputEndsIsAnError() async throws {
        let script = try FakeEngineScript("exit 0")
        defer { script.remove() }
        let engine = ExternalEngine(command: script.path, language: "und", log: { _ in })
        let input = PCMInput(capacity: nil)
        send([[1]], to: input, finish: false)
        let outcome = await collect(engine.transcribe(channel: .mic, input: input))
        guard case .externalEngineFailed(_, _, let reason, let tail)? = outcome.error as? AppError else {
            Issue.record("expected externalEngineFailed, got \(String(describing: outcome.error))")
            return
        }
        #expect(reason == "exited with status 0 before its input ended")
        #expect(tail.isEmpty)
    }

    /// A child that dies while Escuta is writing a lot to its stdin fails the write with
    /// EPIPE instead of raising SIGPIPE, which would kill Escuta (and this test run).
    @Test func deadChildDoesNotRaiseSIGPIPE() async throws {
        let script = try FakeEngineScript("exec 0<&-\necho gone >&2\nsleep 0.2\nexit 1")
        defer { script.remove() }
        let engine = ExternalEngine(command: script.path, language: "und", log: { _ in })
        let input = PCMInput(capacity: 8)
        send(Array(repeating: [Int16](repeating: 7, count: 16000), count: 40), to: input)
        let outcome = await collect(engine.transcribe(channel: .file, input: input))
        guard case .externalEngineFailed(_, _, let reason, let tail)? = outcome.error as? AppError else {
            Issue.record("expected externalEngineFailed, got \(String(describing: outcome.error))")
            return
        }
        #expect(reason == "exited with status 1")
        #expect(tail == ["gone"])
    }

    /// The child's stderr lines are log records, and a skipped stdout line is a warning.
    @Test func childOutputBecomesLogAndWarningRecords() async throws {
        let script = try FakeEngineScript(#"""
        echo 'loading model' >&2
        echo 'not json'
        cat > /dev/null
        """#)
        defer { script.remove() }
        let events = EventList()
        let engine = ExternalEngine(command: script.path, language: "und", log: events.report)
        let input = PCMInput(capacity: 8)
        send([[1]], to: input)
        _ = await collect(engine.transcribe(channel: .speaker, input: input))

        let log = try #require(events.all.first { $0.type == .log })
        #expect(log.channel == .speaker)
        #expect(log.fields["source"] == "engine")
        #expect(log.fields["line"] == "loading model")
        #expect(log.stderr == [.child("[engine speaker] loading model")])
        let warning = try #require(events.all.first { $0.type == .warning })
        #expect(warning.fields["code"] == "engine-line-skipped")
        #expect(warning.channel == .speaker)
    }

    /// Malformed lines are skipped with one warning each and do not stop the engine.
    @Test func malformedLinesAreSkippedWithOneWarningEach() async throws {
        let script = try FakeEngineScript(#"""
        echo 'not json'
        echo '[1]'
        echo '{"start":1,"end":2}'
        echo '{"text":5}'
        echo ''
        echo '{"text":"ok"}'
        cat > /dev/null
        """#)
        defer { script.remove() }
        let logs = LogLines()
        let engine = ExternalEngine(command: script.path, language: "und", log: { logs.append($0.text) })
        let input = PCMInput(capacity: 8)
        send([[1]], to: input)
        let outcome = await collect(engine.transcribe(channel: .file, input: input))

        #expect(outcome.error == nil)
        #expect(outcome.texts == ["ok"])
        let warnings = logs.all
        #expect(warnings.count == 4)
        #expect(warnings.allSatisfy { $0.hasPrefix("external:fake-engine on the file channel wrote a stdout line Escuta skipped, ") })
        #expect(warnings.first == "external:fake-engine on the file channel wrote a stdout line Escuta skipped, it is not JSON: not json")
    }

    /// A child that takes a while to load before it reads stdin loses no audio, even
    /// past what the pipe buffer holds. The audio waits in the unbounded live input.
    @Test func slowStartLosesNoAudio() async throws {
        let script = try FakeEngineScript(#"""
        sleep 1
        echo '{"ready":true}'
        wc -c < /dev/stdin | tr -d ' ' > "$DIR/count"
        """#)
        defer { script.remove() }
        let engine = ExternalEngine(command: script.path, language: "und", log: { _ in })
        let input = PCMInput(capacity: nil)
        let chunks = (0..<50).map { i in [Int16](repeating: Int16(i), count: 1600) }
        send(chunks, to: input)
        let outcome = await collect(engine.transcribe(channel: .mic, input: input))

        #expect(outcome.error == nil)
        #expect(outcome.readyCount == 1)
        #expect(try script.read("count") == "\(50 * 1600 * 2)\n")
    }

    /// Shutdown sends SIGTERM to the child and whatever it started, reaps it, and
    /// leaves the stream open, because the SIGINT handler owns live shutdown.
    @Test func shutdownStopsTheChildAndLeavesTheStreamOpen() async throws {
        let script = try FakeEngineScript(#"""
        echo $$ > "$DIR/pid"
        echo '{"ready":true}'
        sleep 30 &
        echo $! > "$DIR/grandchild"
        wait
        """#)
        defer { script.remove() }
        let engine = ExternalEngine(command: script.path, language: "und", log: { _ in })
        let input = PCMInput(capacity: nil)
        send([[1, 2, 3]], to: input, finish: false)
        let consumer = Consumer(engine.transcribe(channel: .mic, input: input))
        try await consumer.waitForReadyWhileRunning()
        // The script writes its pid before its ready line.
        let pid = try #require(pid_t(try script.read("pid").trimmingCharacters(in: .newlines)))
        let grandchild = try #require(pid_t(try await script.waitFor("grandchild").trimmingCharacters(in: .newlines)))

        let started = ContinuousClock.now
        await engine.shutdown()
        // shutdown() sends SIGKILL only once the grace has passed, so a return before
        // it shows that SIGTERM stopped the child.
        #expect(ContinuousClock.now - started < ExternalEngine.terminationGrace)
        #expect(processIsGone(pid))
        #expect(try await waitUntilGone(grandchild, seconds: 2))

        try await Task.sleep(for: .milliseconds(300))
        #expect(!consumer.hasEnded)
        consumer.task.cancel()
    }

    /// A child that ignores SIGTERM gets SIGKILL after the grace period.
    @Test func shutdownKillsAChildThatIgnoresSIGTERM() async throws {
        let script = try FakeEngineScript(#"""
        trap '' TERM
        echo $$ > "$DIR/pid"
        echo '{"ready":true}'
        while :; do sleep 0.1; done
        """#)
        defer { script.remove() }
        let engine = ExternalEngine(command: script.path, language: "und", log: { _ in })
        let input = PCMInput(capacity: nil)
        let consumer = Consumer(engine.transcribe(channel: .mic, input: input))
        try await consumer.waitForReadyWhileRunning()
        // The script writes its pid before its ready line.
        let pid = try #require(pid_t(try script.read("pid").trimmingCharacters(in: .newlines)))

        // The child ignores SIGTERM forever, so only SIGKILL lets shutdown() return.
        // The deadline only catches that hang. A time limit would also count the reap,
        // which a loaded machine delays.
        let started = ContinuousClock.now
        let returned: Void? = try await withDeadline(seconds: 30) { await engine.shutdown() }
        try #require(returned != nil, "shutdown() did not return, so no SIGKILL came")
        // SIGTERM alone did not stop it, so Escuta waited the grace before the kill.
        #expect(ContinuousClock.now - started >= .seconds(1.9))
        #expect(processIsGone(pid))
        consumer.task.cancel()
    }

    /// When the consumer goes away (the pipeline ends the channel on another error) the
    /// child is stopped too.
    @Test func endingTheStreamStopsTheChild() async throws {
        let script = try FakeEngineScript(#"""
        echo $$ > "$DIR/pid"
        echo '{"ready":true}'
        cat > /dev/null
        """#)
        defer { script.remove() }
        let engine = ExternalEngine(command: script.path, language: "und", log: { _ in })
        let input = PCMInput(capacity: nil)
        let consumer = Consumer(engine.transcribe(channel: .speaker, input: input))
        try await consumer.waitForReadyWhileRunning()
        // The script writes its pid before its ready line.
        let pid = try #require(pid_t(try script.read("pid").trimmingCharacters(in: .newlines)))

        consumer.task.cancel()
        #expect(try await waitUntilGone(pid, seconds: 3))
    }
}
