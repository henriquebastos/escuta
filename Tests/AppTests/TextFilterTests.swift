@preconcurrency import AVFoundation
import Darwin
import Foundation
import Testing
@testable import App

// MARK: - Helpers

/// A temp directory holding one `/bin/sh` fake filter. The script body can use `$DIR`
/// for the directory, to leave files behind for the test to read.
private struct FakeFilterScript {
    let dir: URL
    let path: String

    init(_ body: String) throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-text-filter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("fake-filter").path
        let script = "#!/bin/sh\nDIR='\(dir.path)'\n\(body)\n"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
    }

    func read(_ name: String) throws -> String {
        try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
    }

    /// Wait for the script to leave `name` behind, ending in a newline, while `filter`
    /// runs. A loaded machine can take more than 10 s to start a shell, so a running
    /// filter gets no time limit. The wait fails once the filter has ended without the
    /// file, or when it has not started.
    func waitFor(_ name: String, while filter: TextFilter) async throws -> String {
        while true {
            // The check comes before the read, so a file written before the end counts.
            let ended = await filter.waitForEnd(timeout: .zero)
            if let text = try? read(name), text.hasSuffix("\n") { return text }
            if ended { throw FilterEndedWithoutFile(name: name) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func pid(of filter: TextFilter) async throws -> pid_t {
        try #require(pid_t(try await waitFor("pid", while: filter).trimmingCharacters(in: .newlines)))
    }

    func remove() {
        try? FileManager.default.removeItem(at: dir)
    }
}

private struct FilterEndedWithoutFile: Error {
    let name: String
}

/// Wait until `run()` has started `filter`, which may also have ended by then. The run
/// starts it after in-process checks only, so the deadline only catches a run that
/// never starts it.
private func waitForStart(of filter: TextFilter, seconds: Double = 30) async throws {
    let ended = EndFlag()
    Task {
        _ = await thrownError { try await filter.waitUntilEnded() }
        ended.set()
    }
    let deadline = ContinuousClock.now + .seconds(seconds)
    // waitForEnd is true before the start and after the end, which the flag tells
    // apart, and false while the filter runs.
    while await filter.waitForEnd(timeout: .zero), !ended.isSet {
        guard ContinuousClock.now < deadline else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// A sed filter that answers every line at once. It keeps the id and the text, turns
/// "teh" into "the", and empties a text that is only "um". It copies its stdin to
/// `$DIR/in` and writes `$DIR/closed` once its stdin has ended.
private let sedFilterBody = #"""
echo $$ > "$DIR/pid"
tee "$DIR/in" | sed -l -e 's/^{"id":\([0-9]*\),.*"text":"\([^"]*\)".*$/{"id":\1,"text":"\2"}/' -e 's/teh/the/g' -e 's/"text":"um"/"text":""/'
echo closed > "$DIR/closed"
"""#

/// Lines written to a log or trace, in order.
private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// What the filter committed, with the seq each commit took.
private actor Commits {
    private(set) var all: [(seq: Int, text: String)] = []
    private let counter = SeqCounter()
    func commit(_ text: String) async {
        all.append((await counter.next(), text))
    }
    var texts: [String] { all.map(\.text) }
}

private func filterSegment(
    _ text: String,
    channel: AudioChannel = .mic,
    start: Double? = 0.5,
    end: Double? = 1.25
) -> TextFilterSegment {
    TextFilterSegment(channel: channel, lang: "en-US", text: text, start: start, end: end)
}

private func processIsGone(_ pid: pid_t) -> Bool {
    kill(pid, 0) == -1 && errno == ESRCH
}

/// The reason of a `textFilterFailed`, or nil for any other outcome.
private func failureReason(_ error: Error?) -> String? {
    guard case .textFilterFailed(_, let reason, _)? = error as? AppError else { return nil }
    return reason
}

/// The error `operation` threw, or nil.
private func thrownError(_ operation: () async throws -> Void) async -> Error? {
    do {
        try await operation()
        return nil
    } catch {
        return error
    }
}

// MARK: - Lines

@Suite("Text filter lines")
struct TextFilterLineTests {
    /// The stdin line has the contract's keys in order, JSON escapes that keep it one
    /// line, and offsets rounded to milliseconds as in the JSONL record.
    @Test func inputLineHasTheContractShape() throws {
        let segment = TextFilterSegment(
            channel: .speaker, lang: "pt-BR", text: "say \"hi\"\nnow / café 日本", start: 0.125, end: 1.58249)
        let line = String(decoding: textFilterInputLine(id: 12, segment: segment), as: UTF8.self)
        #expect(line == #"{"id":12,"channel":"speaker","lang":"pt-BR","text":"say \"hi\"\nnow / café 日本","audio":{"start":0.125,"end":1.582}}"# + "\n")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["text"] as? String == "say \"hi\"\nnow / café 日本")
    }

    /// A segment without a span has no `audio`, as its record has none.
    @Test func audioIsLeftOutWithoutASpan() {
        for (start, end) in [(nil, nil), (0.5, nil), (nil, 1.0)] as [(Double?, Double?)] {
            let line = textFilterInputLine(id: 0, segment: filterSegment("x", channel: .file, start: start, end: end))
            #expect(String(decoding: line, as: UTF8.self) == #"{"id":0,"channel":"file","lang":"en-US","text":"x"}"# + "\n")
        }
    }

    @Test func answersAreParsed() {
        #expect(parseTextFilterAnswer(Data(#"{"id":2,"text":"fixed"}"#.utf8)) == .answer(id: 2, text: "fixed"))
        #expect(parseTextFilterAnswer(Data(#"{"text":" spaced ","id":3,"extra":true}"#.utf8)) == .answer(id: 3, text: "spaced"))
        #expect(parseTextFilterAnswer(Data(#"{"id":4,"text":""}"#.utf8)) == .answer(id: 4, text: ""))
        #expect(parseTextFilterAnswer(Data(#"{"id":5,"text":"  "}"#.utf8)) == .answer(id: 5, text: ""))
    }

    @Test func malformedAnswersSayWhy() {
        func reason(_ text: String) -> String? {
            if case .malformed(let reason) = parseTextFilterAnswer(Data(text.utf8)) { return reason }
            return nil
        }
        #expect(reason("") == "it is not JSON")
        #expect(reason("not json") == "it is not JSON")
        #expect(reason("[1]") == "it is not a JSON object")
        #expect(reason(#"{"text":"x"}"#) == "it has no \"id\"")
        #expect(reason(#"{"id":"1","text":"x"}"#) == "its \"id\" is not an integer")
        #expect(reason(#"{"id":1.5,"text":"x"}"#) == "its \"id\" is not an integer")
        #expect(reason(#"{"id":true,"text":"x"}"#) == "its \"id\" is not an integer")
        #expect(reason(#"{"id":1}"#) == "it has no \"text\"")
        #expect(reason(#"{"id":1,"text":3}"#) == "its \"text\" is not a string")
    }

    /// The command is resolved as an external engine's is, with errors that name the
    /// filter and its flag.
    @Test func commandIsResolvedWithFilterErrors() throws {
        let script = try FakeFilterScript("exit 0")
        defer { script.remove() }
        let dir = script.dir.path
        let plain = script.dir.appendingPathComponent("plain").path
        try "data".write(toFile: plain, atomically: true, encoding: .utf8)

        #expect(try TextFilter(command: script.path).executablePath() == script.path)
        #expect(try TextFilter(command: "fake-filter", searchPath: "/nonexistent:\(dir)").executablePath() == script.path)

        func message(_ command: String, _ searchPath: String?) -> String? {
            do {
                _ = try TextFilter(command: command, searchPath: searchPath).executablePath()
                return nil
            } catch {
                return (error as? AppError)?.description
            }
        }
        #expect(message("\(dir)/missing", nil) == "Text filter \(dir)/missing does not exist.")
        #expect(message(plain, nil) == "Text filter \(plain) is not an executable file (try chmod +x).")
        #expect(message("nope", dir) == "Text filter nope was not found in PATH. Give its path, as --text-filter /path/to/nope.")
    }

    /// The command is a dependency, so a run fails on it before any capture opens.
    @Test func dependencyCheckFailsForACommandThatCannotRun() async throws {
        await #expect(throws: AppError.self) {
            try await resolveDependencies([TextFilter(command: "/nonexistent/filter").dependency])
        }
        #expect(try await resolveDependencies([TextFilter(command: "/bin/cat").dependency]).isEmpty)
    }

    @Test func failureMessageNamesTheFilterAndItsStderr() {
        let withTail = AppError.textFilterFailed(filter: "fix.sh", reason: "exited with status 3", stderrTail: ["a", "b"])
        #expect(withTail.description == "Text filter fix.sh exited with status 3.\nIts last stderr lines:\n  a\n  b")
        let without = AppError.textFilterFailed(filter: "fix.sh", reason: "answered id 7 where Escuta expected id 0", stderrTail: [])
        #expect(without.description == "Text filter fix.sh answered id 7 where Escuta expected id 0. It wrote nothing to stderr.")
    }
}

// MARK: - Process

@Suite("Text filter process", .timeLimit(.minutes(1)))
struct TextFilterProcessTests {
    /// The filter's stderr lines are log records, and each answer is a text-filter trace.
    @Test func filterOutputBecomesLogAndTraceRecords() async throws {
        let script = try FakeFilterScript("echo 'warming up' >&2\n" + sedFilterBody)
        defer { script.remove() }
        let events = EventList()
        let filter = TextFilter(command: script.path, log: events.report, trace: events.report)
        try filter.start()
        try await filter.filter(filterSegment("um", channel: .speaker), commit: { _ in })
        try await filter.finish()

        let log = try #require(events.all.first { $0.type == .log })
        #expect(log.channel == nil)
        #expect(log.fields["source"] == "text-filter")
        #expect(log.fields["line"] == "warming up")
        #expect(log.stderr == [.child("[text-filter] warming up")])
        let trace = try #require(events.all.first { $0.type == .trace })
        #expect(trace.channel == .speaker)
        #expect(trace.fields["name"] == "text-filter")
        #expect(trace.fields["id"] == .int(0))
        #expect(trace.fields["dropped"] == true)
    }

    /// Each segment goes out as one line with a run-wide id, the answer's text is
    /// committed, an empty answer commits nothing, and every segment has a trace line.
    @Test func rewritesAndDropsInOrder() async throws {
        let script = try FakeFilterScript(sedFilterBody)
        defer { script.remove() }
        let traces = Lines()
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { traces.append($0.text) })
        let commits = Commits()
        try filter.start()
        try await filter.filter(filterSegment("teh cat"), commit: { await commits.commit($0) })
        try await filter.filter(filterSegment("um", channel: .speaker, start: nil, end: nil), commit: { await commits.commit($0) })
        try await filter.filter(filterSegment("on teh mat"), commit: { await commits.commit($0) })
        try await filter.finish()

        #expect(await commits.texts == ["the cat", "on the mat"])
        #expect(await commits.all.map(\.seq) == [0, 1])
        #expect(try script.read("in") == [
            #"{"id":0,"channel":"mic","lang":"en-US","text":"teh cat","audio":{"start":0.5,"end":1.25}}"#,
            #"{"id":1,"channel":"speaker","lang":"en-US","text":"um"}"#,
            #"{"id":2,"channel":"mic","lang":"en-US","text":"on teh mat","audio":{"start":0.5,"end":1.25}}"#,
        ].joined(separator: "\n") + "\n")
        #expect(script.exists("closed"))
        let lines = traces.all
        #expect(lines.count == 3)
        #expect(lines[0].hasPrefix("escuta trace: text-filter id=0 channel=mic time="))
        #expect(lines[1].hasPrefix("escuta trace: text-filter id=1 channel=speaker time="))
        #expect(lines.map { $0.hasSuffix("dropped=true") } == [false, true, false])
    }

    /// Two channels that submit at the same time commit in the order the filter got
    /// their segments, one at a time, and the dropped ones leave no gap in seq.
    @Test func concurrentChannelsCommitInWriteOrderWithContiguousSeq() async throws {
        let script = try FakeFilterScript(sedFilterBody)
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        let commits = Commits()
        try filter.start()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for channel in [AudioChannel.mic, .speaker] {
                group.addTask {
                    for i in 0..<25 {
                        let text = i % 3 == 0 ? "um" : "\(channel.rawValue) \(i)"
                        try await filter.filter(filterSegment(text, channel: channel), commit: { await commits.commit($0) })
                    }
                }
            }
            try await group.waitForAll()
        }
        try await filter.finish()

        let written = try script.read("in").split(separator: "\n").map { line in
            (try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["text"] as? String
        }
        let all = await commits.all
        #expect(all.map(\.seq) == Array(0..<all.count))
        #expect(all.map(\.text) == written.compactMap { $0 }.filter { $0 != "um" })
        #expect(all.count == 32)
    }

    @Test func stderrIsForwardedWithAPrefix() async throws {
        let script = try FakeFilterScript("echo 'loading rules' >&2\n" + sedFilterBody)
        defer { script.remove() }
        let logs = Lines()
        let filter = TextFilter(command: script.path, log: { logs.append($0.text) }, trace: { _ in })
        try filter.start()
        try await filter.filter(filterSegment("x"), commit: { _ in })
        try await filter.finish()
        #expect(logs.all == ["[text-filter] loading rules"])
    }

    /// A crash fails the waiting segment with the status and the last stderr lines.
    @Test func crashReportsStatusAndLastStderrLines() async throws {
        let script = try FakeFilterScript(#"""
        read line
        for i in 1 2 3 4 5 6 7; do echo "log $i" >&2; done
        exit 3
        """#)
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let error = await thrownError { try await filter.filter(filterSegment("x"), commit: { _ in }) }
        let appError = try #require(error as? AppError)
        guard case .textFilterFailed(let name, let reason, let tail) = appError else {
            Issue.record("unexpected error \(appError)")
            return
        }
        #expect(name == script.path)
        #expect(reason == "exited with status 3")
        #expect(tail == ["log 3", "log 4", "log 5", "log 6", "log 7"])
        // A later segment gets the same failure at once.
        #expect(failureReason(await thrownError { try await filter.filter(filterSegment("y"), commit: { _ in }) }) == reason)
    }

    /// A filter that exits while no segment waits fails the run anyway.
    @Test func exitWithoutASegmentIsAFailure() async throws {
        let script = try FakeFilterScript("exit 0")
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let error = await thrownError { try await filter.waitUntilEnded() }
        #expect(failureReason(error) == "exited with status 0 before its input ended")
    }

    @Test func malformedAnswerFails() async throws {
        let script = try FakeFilterScript("read line\necho 'not json'\ncat > /dev/null")
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let error = await thrownError { try await filter.filter(filterSegment("x"), commit: { _ in }) }
        #expect(failureReason(error) == "wrote a stdout line that is not an answer, it is not JSON: not json")
        // The misbehaving filter is stopped, and its stop is not a second failure.
        #expect(failureReason(await thrownError { try await filter.waitUntilEnded() }) == failureReason(error))
    }

    @Test func wrongIdFails() async throws {
        let script = try FakeFilterScript(#"read line; echo '{"id":7,"text":"x"}'; cat > /dev/null"#)
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let error = await thrownError { try await filter.filter(filterSegment("x"), commit: { _ in }) }
        #expect(failureReason(error) == "answered id 7 where Escuta expected id 0")
    }

    @Test func answerWithoutASegmentFails() async throws {
        let script = try FakeFilterScript(#"echo '{"id":0,"text":"x"}'; cat > /dev/null"#)
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let error = await thrownError { try await filter.waitUntilEnded() }
        #expect(failureReason(error) == "answered id 0 while no segment waited for an answer")
    }

    /// A filter that reads its input to the end but leaves a segment unanswered failed.
    @Test func unansweredSegmentAtExitFails() async throws {
        let script = try FakeFilterScript(#"tee "$DIR/in" > /dev/null"#)
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let waiting = Task { try await filter.filter(filterSegment("x"), commit: { _ in }) }
        _ = try await script.waitFor("in", while: filter)
        filter.closeInput()
        let error = await thrownError { try await waiting.value }
        #expect(failureReason(error) == "exited with status 0 before it answered segment id 0")
    }

    /// A filter that closes its stdout but keeps running is stopped after the grace.
    @Test func closedStdoutWhileRunningFails() async throws {
        let script = try FakeFilterScript("exec 1>&-\nsleep 30")
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let error = await thrownError { try await filter.waitUntilEnded() }
        #expect(failureReason(error) == "closed its stdout before its input ended")
    }

    /// Shutdown sends SIGTERM, then SIGKILL to a filter that ignores it. A waiting
    /// segment is cancelled, and the stop is not a failure.
    @Test func shutdownKillsAFilterThatIgnoresSIGTERM() async throws {
        let script = try FakeFilterScript("trap '' TERM\necho $$ > \"$DIR/pid\"\nwhile :; do sleep 0.1; done")
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let pid = try await script.pid(of: filter)
        let waiting = Task { try await filter.filter(filterSegment("x"), commit: { _ in }) }

        // The filter ignores SIGTERM forever, so only SIGKILL lets shutdown() return.
        // The deadline only catches that hang. A time limit would also count the
        // reap and the end of the session, which a loaded machine delays.
        let started = ContinuousClock.now
        let returned: Void? = try await withDeadline(seconds: 30) { await filter.shutdown() }
        // Without the kill the waiting segment and the session never end either, so
        // the test stops here.
        try #require(returned != nil, "shutdown() did not return, so no SIGKILL came")
        // SIGTERM alone did not stop it, so Escuta waited the grace before the kill.
        #expect(ContinuousClock.now - started >= .seconds(1.9))
        #expect(processIsGone(pid))
        #expect(await thrownError { try await waiting.value } is CancellationError)
        #expect(await thrownError { try await filter.waitUntilEnded() } == nil)
    }

    /// The example in examples/text-filter-words follows the contract: it fixes words,
    /// drops a segment left without words, and logs on stderr.
    @Test func exampleWordFilterFollowsTheContract() async throws {
        let example = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("examples/text-filter-words/fix-words").path
        // A FIX_WORDS in the shell that runs the tests would replace the example's rules.
        let wrapper = try FakeFilterScript("unset FIX_WORDS\nexec '\(example)'")
        let logs = Lines()
        let filter = TextFilter(command: wrapper.path, log: { logs.append($0.text) }, trace: { _ in })
        let commits = Commits()
        try filter.start()
        try await filter.filter(filterSegment("Um, teh para keet model."), commit: { await commits.commit($0) })
        try await filter.filter(filterSegment("Uh."), commit: { await commits.commit($0) })
        try await filter.filter(filterSegment("An umbrella, uh, for \"vo dictate\" café"), commit: { await commits.commit($0) })
        try await filter.finish()
        #expect(await commits.texts == ["the Parakeet model.", "An umbrella, for \"vo-dictate\" café"])
        #expect(logs.all.count == 1)
        #expect(logs.all.first?.hasPrefix("[text-filter] 5 rules from ") == true)
    }

    /// A Ctrl-C before the run starts the filter costs no wait, and the filter does not
    /// start after it.
    @Test func filterDoesNotStartAfterCloseOrShutdown() async throws {
        let script = try FakeFilterScript(sedFilterBody)
        defer { script.remove() }
        let closed = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        closed.closeInput()
        let started = ContinuousClock.now
        #expect(await closed.waitForEnd(timeout: .seconds(3)))
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(throws: CancellationError.self) { try closed.start() }

        let stopped = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        await stopped.shutdown()
        #expect(throws: CancellationError.self) { try stopped.start() }

        try await Task.sleep(for: .milliseconds(300))
        #expect(!script.exists("pid"))
    }

    /// A cancelled caller stops waiting for an answer that does not come.
    @Test func cancelledCallerStopsWaiting() async throws {
        let script = try FakeFilterScript("cat > /dev/null")
        defer { script.remove() }
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        try filter.start()
        let waiting = Task { try await filter.filter(filterSegment("x"), commit: { _ in }) }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        let outcome = try await withDeadline(seconds: 3) { await thrownError { try await waiting.value } is CancellationError }
        #expect(outcome == true)
        await filter.shutdown()
    }
}

// MARK: - Pipeline

/// Engine with a scripted transcript: it yields `.ready`, reads its input (slowly when
/// `chunkDelay` is set), and finalizes `segments` once the input ends. With
/// `holdsStreamOpen` it never ends its stream. With `pauseAfter` it stops reading after
/// that many seconds of input until `resume` opens.
private struct ScriptedEngine: TranscriptionEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let name = "fake"
    var segments: [TranscriptSegment] = []
    var chunkDelay: Duration? = nil
    var holdsStreamOpen = false
    /// Thrown after `.ready`, before any input is read.
    var failure: AppError? = nil
    var pauseAfter: Double? = nil
    let resume = Gate()
    let consumed = ConsumedSeconds()

    func prepare() async throws {}

    func inputFormat() async throws -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        AsyncThrowingStream { events in
            let session = Task {
                events.yield(.ready)
                if let failure {
                    events.finish(throwing: failure)
                    return
                }
                for await chunk in input {
                    await consumed.add(Double(chunk.buffer.frameLength) / chunk.buffer.format.sampleRate)
                    if let chunkDelay { try? await Task.sleep(for: chunkDelay) }
                    if let pauseAfter, await consumed.seconds >= pauseAfter { await resume.wait() }
                    if holdsStreamOpen { break }
                }
                if holdsStreamOpen { try? await Task.sleep(for: .seconds(3600)) }
                for segment in segments { events.yield(.finalized(segment)) }
                events.finish()
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private actor ConsumedSeconds {
    private(set) var seconds = 0.0
    func add(_ s: Double) { seconds += s }
}

/// The source texts the transcript sink got, in commit order.
private final class RecordingSink: TranscriptSink, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [CommittedChunk] = []
    var needsRecord: Bool { false }
    func commit(_ chunk: CommittedChunk) { lock.withLock { chunks.append(chunk) } }
    func flush() async {}
    var sources: [String] { lock.withLock { chunks.map(\.source) } }
}

private func makeWAV(seconds: Double, in dir: URL) throws -> URL {
    let url = dir.appendingPathComponent("input.wav")
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
    ]
    let frames = AVAudioFrameCount(seconds * 16000)
    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    do {
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
    return url
}

private struct FilteredRun: Sendable {
    let lines: [[String: String]]
    let seqs: [Int]
    let sinkSources: [String]
    let error: (any Error)?
}

/// Run `Pipeline` in file mode through `filter`, with a same-language translation pair
/// so `dst` echoes the text the translation lane got, and return what reached stdout and
/// the transcript sink.
private func runFiltered(
    engine: ScriptedEngine,
    filter: TextFilter,
    script: FakeFilterScript,
    seconds: Double = 1.0,
    beforeRun: ((Pipeline) async -> Void)? = nil,
    duringRun: (@Sendable (Pipeline) async -> Void)? = nil
) async throws -> FilteredRun {
    let url = try makeWAV(seconds: seconds, in: script.dir)
    let pipe = Pipe()
    let sink = RecordingSink()
    let renderer = StreamRenderer(
        mode: .jsonl,
        engineName: engine.name,
        sourceLang: "en-US",
        targetLang: "en-US",
        translationEnabled: true,
        showChannelLabel: false,
        out: pipe.fileHandleForWriting,
        sinks: [sink]
    )
    var pipeline = Pipeline(
        engine: engine,
        sourceLocales: [Locale(identifier: "en-US")],
        targetLocales: [Locale(identifier: "en-US")],
        renderer: renderer,
        enableMic: false,
        enableSpeaker: false,
        voiceProcessing: false,
        micDeviceID: nil,
        speakerDeviceUID: nil,
        inputURL: url
    )
    pipeline.textFilter = filter
    // A drain ends when the channels end, never because a slow machine reached its timeout.
    pipeline.drainClock = ManualClock()
    let configured = pipeline
    await beforeRun?(configured)

    let concurrent = duringRun.map { action in Task { await action(configured) } }
    var thrown: Error?
    do {
        try await configured.run()
        await concurrent?.value
    } catch {
        concurrent?.cancel()
        thrown = error
        await renderer.handle(.eof)
        await renderer.flush()
    }
    try? pipe.fileHandleForWriting.close()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    try? pipe.fileHandleForReading.close()
    let objects = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap {
        (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
    }
    return FilteredRun(
        lines: objects.map { object in
            [
                "src": (object["src"] as? [String: Any])?["text"] as? String ?? "",
                "dst": (object["dst"] as? [String: Any])?["text"] as? String ?? "",
            ]
        },
        seqs: objects.compactMap { $0["seq"] as? Int },
        sinkSources: sink.sources,
        error: thrown
    )
}

@Suite("Text filter through Pipeline file mode", .timeLimit(.minutes(1)))
struct TextFilterPipelineTests {
    /// A fix reaches the JSONL, the translation and the transcript sink, and a dropped
    /// segment leaves no gap in seq.
    @Test func fixesReachEveryOutputAndDropsLeaveNoSeqGap() async throws {
        let script = try FakeFilterScript(sedFilterBody)
        defer { script.remove() }
        let engine = ScriptedEngine(segments: [
            TranscriptSegment(text: "teh one", start: 0.25, end: 0.5, lang: nil, confidence: nil),
            TranscriptSegment(text: "um", start: 0.5, end: 0.6, lang: nil, confidence: nil),
            TranscriptSegment(text: "two", start: nil, end: nil, lang: nil, confidence: nil),
        ])
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        let run = try await runFiltered(engine: engine, filter: filter, script: script)

        #expect(run.error == nil)
        #expect(run.seqs == [0, 1])
        #expect(run.lines == [["src": "the one", "dst": "the one"], ["src": "two", "dst": "two"]])
        #expect(run.sinkSources == ["the one", "two"])
        #expect(try script.read("in") == [
            #"{"id":0,"channel":"file","lang":"en-US","text":"teh one","audio":{"start":0.25,"end":0.5}}"#,
            #"{"id":1,"channel":"file","lang":"en-US","text":"um","audio":{"start":0.5,"end":0.6}}"#,
            #"{"id":2,"channel":"file","lang":"en-US","text":"two"}"#,
        ].joined(separator: "\n") + "\n")
        #expect(script.exists("closed"))
    }

    /// A filter that fails on a segment fails the run with its error.
    @Test func filterFailureFailsTheRun() async throws {
        let script = try FakeFilterScript("read line\necho 'broken rules' >&2\nexit 2")
        defer { script.remove() }
        let engine = ScriptedEngine(segments: [TranscriptSegment(text: "x", start: nil, end: nil, lang: nil, confidence: nil)])
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        let run = try await runFiltered(engine: engine, filter: filter, script: script)
        guard case .textFilterFailed(_, let reason, let tail)? = run.error as? AppError else {
            Issue.record("expected textFilterFailed, got \(String(describing: run.error))")
            return
        }
        #expect(reason == "exited with status 2")
        #expect(tail == ["broken rules"])
        #expect(run.lines.isEmpty)
    }

    /// A filter that dies while no segment waits fails the run at once, even when the
    /// engine would never end on its own.
    @Test func filterDeathFailsTheRunWhileNoSegmentWaits() async throws {
        let script = try FakeFilterScript("exit 1")
        defer { script.remove() }
        let engine = ScriptedEngine(holdsStreamOpen: true)
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        let running = Task {
            failureReason(try await runFiltered(engine: engine, filter: filter, script: script, seconds: 5).error)
        }
        try await waitForStart(of: filter)
        // The shell decides when the filter dies, and a loaded machine can take more
        // than 10 s to start it, so the deadline on run() starts at the death. The wait
        // goes through a stream, so the time limit can cancel it.
        let (ends, end) = AsyncStream<Void>.makeStream()
        Task {
            _ = await thrownError { try await filter.waitUntilEnded() }
            end.finish()
        }
        for await _ in ends {}
        let outcome = try await withDeadline(seconds: 10) { try await running.value }
        let reason = try #require(outcome, "run() did not return after the filter died")
        #expect(reason == "exited with status 1")
    }

    /// An engine error with a filter set fails the run with that error and stops the
    /// filter, which would otherwise wait on its stdin forever.
    @Test func engineFailureStopsTheFilter() async throws {
        let script = try FakeFilterScript(sedFilterBody)
        defer { script.remove() }
        let engine = ScriptedEngine(failure: .dependencyUnavailable(name: "fake", reason: "broken"))
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        let outcome = try await withDeadline(seconds: 15) {
            try await runFiltered(engine: engine, filter: filter, script: script).error
        }
        let error = try #require(outcome, "run() did not return after the engine failed")
        guard case .dependencyUnavailable(let name, _)? = error as? AppError else {
            Issue.record("expected the engine's error, got \(String(describing: error))")
            return
        }
        #expect(name == "fake")
        // The filter can die before its shell writes its pid, so ask the filter.
        #expect(await filter.waitForEnd(timeout: .zero))
    }

    /// A Ctrl-C while the dependencies resolve drains at once, and the run then does not
    /// start the filter.
    @Test func drainBeforeTheRunKeepsTheFilterStopped() async throws {
        let script = try FakeFilterScript(sedFilterBody)
        defer { script.remove() }
        let engine = ScriptedEngine(segments: [TranscriptSegment(text: "x", start: nil, end: nil, lang: nil, confidence: nil)])
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        let run = try await runFiltered(engine: engine, filter: filter, script: script, beforeRun: { pipeline in
            // The drain clock never moves, so a drain that waited would hit the time limit.
            #expect(await pipeline.drain(timeout: .seconds(3)))
        })
        #expect(run.error is CancellationError)
        #expect(run.lines.isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!script.exists("pid"))
    }

    /// Ctrl-C's drain lets the engine finalize the segment it holds, sends it through
    /// the filter, then closes the filter's stdin and waits for it to exit.
    @Test func drainClosesTheFilterAfterTheLastSegment() async throws {
        let script = try FakeFilterScript(sedFilterBody)
        defer { script.remove() }
        let engine = ScriptedEngine(
            segments: [TranscriptSegment(text: "teh held", start: 0.5, end: 1.0, lang: nil, confidence: nil)],
            chunkDelay: .milliseconds(50),
            pauseAfter: 1.0
        )
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        let drained = DrainOutcome()
        let (drainStarts, drainStart) = AsyncStream<Void>.makeStream()
        let running = Task {
            // A setup that throws never runs duringRun, and the test waits on this.
            defer { drainStart.finish() }
            return try await runFiltered(engine: engine, filter: filter, script: script, seconds: 30, duringRun: { pipeline in
                while await engine.consumed.seconds < 1.0, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                // A loaded machine can take seconds to start the shell, which would
                // spend the drain timeout before the filter reads anything. The engine
                // waits meanwhile, so the file cannot end before the drain.
                _ = try? await script.pid(of: filter)
                drainStart.finish()
                async let complete = pipeline.drain(timeout: .seconds(3))
                // The drain stops the file source at once, and the engine then reads
                // what the input still holds.
                try? await Task.sleep(for: .milliseconds(100))
                await engine.resume.open()
                await drained.record(await complete)
                await pipeline.cancel()
            })
        }
        // The deadline starts with the drain, so the shell's start is not in it.
        for await _ in drainStarts {}
        let outcome = try await withDeadline(seconds: 20) { try await running.value }
        let run = try #require(outcome, "run() did not return after the drain")
        #expect(run.error == nil)
        #expect(run.lines == [["src": "the held", "dst": "the held"]])
        #expect(await drained.complete == true)
        #expect(script.exists("closed"))
        #expect(processIsGone(try await script.pid(of: filter)))
        // The drain ended the input before the file did.
        #expect(await engine.consumed.seconds < 29)
    }

    /// Ctrl-C's cancel stops the filter with the engine.
    @Test func cancelStopsTheFilter() async throws {
        // The trap comes before the pid, so a filter that wrote its pid ignores SIGTERM.
        let script = try FakeFilterScript("trap '' TERM\necho $$ > \"$DIR/pid\"\nwhile :; do sleep 0.1; done")
        defer { script.remove() }
        let engine = ScriptedEngine(holdsStreamOpen: true)
        let filter = TextFilter(command: script.path, log: { _ in }, trace: { _ in })
        let (outcomes, outcome) = AsyncStream<String>.makeStream()
        let run = Task {
            // A setup that throws never runs duringRun, and the test waits on this.
            defer { outcome.finish() }
            return try await runFiltered(engine: engine, filter: filter, script: script, seconds: 5, duringRun: { pipeline in
                do {
                    try await waitForStart(of: filter)
                    let pid = try await script.pid(of: filter)
                    // Only SIGKILL lets cancel() return, so the deadline starts with the
                    // cancel and only catches that hang. The shell's start is not in it.
                    let returned: Void? = try await withDeadline(seconds: 30) { await pipeline.cancel() }
                    let state = returned == nil ? "cancel() did not return" : processIsGone(pid) ? "stopped" : "still running"
                    // The filter ignores SIGTERM, so a failed test stops it here.
                    if state != "stopped" { killpg(pid, SIGKILL) }
                    outcome.yield(state)
                } catch {
                    outcome.yield("no pid: \(error)")
                }
            })
        }
        var results = outcomes.makeAsyncIterator()
        let result = await results.next()
        run.cancel()
        // A filter that cancel() did not stop also keeps run() from returning.
        if result == "stopped" { _ = try? await run.value }
        #expect(result == "stopped")
    }
}

private actor DrainOutcome {
    private(set) var complete: Bool?
    func record(_ value: Bool) { complete = value }
}

@Suite("Park path after Ctrl-C")
struct ParkPathTests {
    /// Escuta stopping the run is not reported, a real failure is.
    @Test func cancellationIsNotReported() {
        #expect(errorToReportWhileParked(nil) == nil)
        #expect(errorToReportWhileParked(CancellationError()) == nil)
        let failure = AppError.textFilterFailed(filter: "f", reason: "exited with status 1", stderrTail: [])
        #expect(errorToReportWhileParked(failure) is AppError)
    }
}
