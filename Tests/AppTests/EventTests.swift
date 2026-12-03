import ArgumentParser
import Foundation
import Testing
@testable import App

/// Collects stdout records. With `gate`, each write first waits for the gate, as a
/// reader that has stopped reading.
final class RecordingEventOutput: EventOutput, @unchecked Sendable {
    private let condition = NSCondition()
    private var written: [String] = []
    private var blocked: Bool

    init(blocked: Bool = false) { self.blocked = blocked }

    func write(_ line: String) -> Bool {
        condition.lock()
        while blocked { condition.wait() }
        written.append(line)
        condition.unlock()
        return true
    }

    func unblock() {
        condition.lock()
        blocked = false
        condition.broadcast()
        condition.unlock()
    }

    var lines: [String] { condition.withLock { written } }

    var records: [[String: Any]] {
        lines.map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }

    var types: [String] { records.map { $0["type"] as! String } }
}

/// Collects stderr lines.
final class StderrLines: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [String] = []

    var write: @Sendable (String) -> Void { { line in self.lock.withLock { self.collected.append(line) } } }
    var lines: [String] { lock.withLock { collected } }
}

@Suite("Events")
struct EventTests {
    // MARK: Records

    @Test func aRecordHasTheVersionTypeTimestampAndChannel() throws {
        let event = Event(
            type: .ready,
            timestamp: Date(timeIntervalSince1970: 0),
            channel: .mic,
            fields: ["seconds": .seconds(0.12345)]
        )
        let record = try #require(JSONSerialization.jsonObject(with: Data(event.jsonLine.utf8)) as? [String: Any])
        #expect(record["v"] as? Int == 1)
        #expect(record["type"] as? String == "ready")
        #expect(record["channel"] as? String == "mic")
        #expect(record["timestamp"] as? String == formatEventTimestamp(Date(timeIntervalSince1970: 0)))
        #expect(event.jsonLine.contains("\"seconds\":0.123"))
    }

    @Test func keysAreSortedAndAChannelIsLeftOutWhenNoneApplies() {
        let event = Event(type: .warning, timestamp: Date(timeIntervalSince1970: 0), fields: ["code": "x", "message": "m"])
        let line = event.jsonLine
        #expect(!line.contains("\"channel\""))
        let code = line.range(of: "\"code\"")!.lowerBound
        let type = line.range(of: "\"type\"")!.lowerBound
        let version = line.range(of: "\"v\"")!.lowerBound
        #expect(code < type && type < version)
    }

    @Test func numbersAreRoundedAndANonFiniteOneIsNull() {
        let event = Event(type: .level, fields: [
            "rms": .number(0.123456789, places: 5),
            "start": .seconds(21.54),
            "bad": .seconds(.nan),
            "nested": .object(["list": .array([.int(1), .bool(true), .null])]),
        ])
        let line = event.jsonLine
        #expect(line.contains("\"rms\":0.12346"))
        #expect(line.contains("\"start\":21.54"))
        #expect(line.contains("\"bad\":null"))
        #expect(line.contains("\"nested\":{\"list\":[1,true,null]}"))
    }

    // MARK: Selection

    @Test func theSelectionReplacesTheDefault() throws {
        #expect(try EventType.parseSelection("default") == EventType.defaultSelection)
        #expect(try EventType.parseSelection("default,level") == EventType.defaultSelection.union([.level]))
        #expect(try EventType.parseSelection("all") == Set(EventType.allCases))
        #expect(try EventType.parseSelection("segment") == [.segment, .end])
        #expect(try EventType.parseSelection(" level , speaker-app ") == [.level, .speakerApp, .end])
    }

    @Test func theDefaultHasNoOptInType() {
        for type: EventType in [.level, .partial, .utterance, .vad, .latency, .log, .trace] {
            #expect(!EventType.defaultSelection.contains(type))
        }
        #expect(EventType.defaultSelection.contains(.end))
    }

    @Test(arguments: ["nope", "segment,nope", "", "segment,,end"])
    func anUnknownNameListsTheValidNames(_ list: String) {
        #expect {
            try EventType.parseSelection(list)
        } throws: { error in
            let message = (error as? ValidationError)?.message ?? ""
            return message.contains("Valid names: default, all, session,") && message.contains("trace")
        }
    }

    @Test func theFlagIsCheckedWhenTheArgumentsAreParsed() throws {
        #expect(try CLI.parse(["--events", "default,level"]).events == "default,level")
        #expect(try CLI.parse([]).events == nil)
        #expect(throws: (any Error).self) { try CLI.parse(["--events", "segments"]) }
    }

    // MARK: Stderr

    @Test func aNoticeIsOneLineWithItsLevelAndCode() {
        let line = StderrLine.notice(.warning, "first\n  second", code: "some-code").rendered(gates: .none)
        #expect(line == "escuta: warning: first second [some-code]")
    }

    @Test func aTraceShowsOnlyWithItsVariable() {
        let trace = StderrLine.trace(.vad, "escuta trace vad: x")
        #expect(trace.rendered(gates: .none) == nil)
        #expect(trace.rendered(gates: TraceGates(trace: true)) == nil)
        #expect(trace.rendered(gates: TraceGates(vad: true)) == "escuta trace vad: x")
        #expect(StderrLine.child("[engine mic] hi").rendered(gates: .none) == "[engine mic] hi")
    }

    @Test func theReporterWritesStderrWithAndWithoutStdout() {
        for output in [nil, RecordingEventOutput()] as [RecordingEventOutput?] {
            let stderr = StderrLines()
            let reporter = EventReporter(output: output, gates: .none, holdsUntilSession: false, stderr: stderr.write)
            reporter.report(.warning("a-code", "Something happened."))
            reporter.finish()
            #expect(stderr.lines == ["escuta: warning: Something happened. [a-code]"])
            #expect(output?.types ?? [] == (output == nil ? [] : ["warning"]))
        }
    }

    // MARK: Stdout order

    @Test func recordsBeforeSessionWaitForIt() {
        let output = RecordingEventOutput()
        let reporter = EventReporter(output: output, gates: .none, stderr: { _ in })
        reporter.report(.warning("early", "Early."))
        reporter.finish()
        #expect(output.lines.isEmpty)
        reporter.report(Event(type: .session))
        reporter.report(Event(type: .end))
        reporter.finish()
        #expect(output.types == ["session", "warning", "end"])
    }

    @Test func aSelectionWithoutSessionHoldsNothing() {
        let output = RecordingEventOutput()
        let reporter = EventReporter(output: output, selection: [.segment, .level], gates: .none, stderr: { _ in })
        reporter.report(Event(type: .session))
        reporter.report(Event(type: .segment))
        reporter.report(Event(type: .level))
        reporter.finish()
        #expect(output.types == ["segment", "level"])
        reporter.report(Event(type: .end))
        reporter.finish()
        #expect(output.types == ["segment", "level", "end"])
    }

    @Test func aStartupErrorOpensStdoutAfterTheHeldRecords() {
        let output = RecordingEventOutput()
        let reporter = EventReporter(output: output, gates: .none, stderr: { _ in })
        reporter.report(.warning("early", "Early."))
        reporter.report(Event(type: .error))
        reporter.report(Event(type: .end))
        reporter.finish()
        #expect(output.types == ["warning", "error", "end"])
    }

    @Test func endIsLastAndAlwaysSelected() {
        let output = RecordingEventOutput()
        let stderr = StderrLines()
        let reporter = EventReporter(output: output, selection: [.segment], gates: .none, holdsUntilSession: false, stderr: stderr.write)
        reporter.report(Event(type: .session))
        reporter.report(Event(type: .segment))
        reporter.report(Event(type: .end))
        reporter.report(Event(type: .segment))
        reporter.report(.warning("late", "Late."))
        reporter.finish()
        #expect(output.types == ["segment", "end"])
        // stderr is the human view, and it still gets what comes after end.
        #expect(stderr.lines == ["escuta: warning: Late. [late]"])
    }

    @Test func recordsKeepTheOrderOfTheReports() {
        let output = RecordingEventOutput()
        // Room for every level, so the test sees the order and no drop.
        let reporter = EventReporter(output: output, selection: Set(EventType.allCases), gates: .none, holdsUntilSession: false, levelCapacity: 500, stderr: { _ in })
        for index in 0..<500 {
            reporter.report(Event(type: index % 3 == 0 ? .level : .segment, fields: ["i": .int(index)]))
        }
        reporter.finish()
        #expect(output.records.map { $0["i"] as! Int } == Array(0..<500))
    }

    // MARK: Level bound

    @Test func aStalledReaderDropsTheOldestLevelsAndNothingElse() async throws {
        let output = RecordingEventOutput(blocked: true)
        let reporter = EventReporter(output: output, selection: Set(EventType.allCases), gates: .none, holdsUntilSession: false, levelCapacity: 8, stderr: { _ in })
        let started = ContinuousClock.now
        for index in 0..<1000 {
            reporter.report(Event(type: .level, fields: ["i": .int(index)]))
            if index % 100 == 50 { reporter.report(Event(type: .segment, fields: ["i": .int(index)])) }
        }
        // The reports did not wait for the reader.
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(reporter.finish(timeout: .milliseconds(50)) == false)

        output.unblock()
        #expect(reporter.finish(timeout: .seconds(10)))
        let records = output.records
        let segments = records.filter { $0["type"] as! String == "segment" }.map { $0["i"] as! Int }
        let levels = records.filter { $0["type"] as! String == "level" }.map { $0["i"] as! Int }
        #expect(segments == [50, 150, 250, 350, 450, 550, 650, 750, 850, 950])
        // At most the capacity is queued, plus the one the writer held when it stalled.
        #expect(levels.count <= 9)
        #expect(levels.suffix(8) == Array(992..<1000))
        #expect(reporter.levelsDropped == 1000 - levels.count)
    }
}

@Suite("Reporter lifetime")
struct ReporterLifetimeTests {
    @Test func theWriterThreadEndsAfterEnd() async {
        let output = RecordingEventOutput()
        let reporter = EventReporter(output: output, gates: .none, holdsUntilSession: false, stderr: { _ in })
        reporter.report(Event(type: .segment))
        #expect(!reporter.writerEnded)
        reporter.report(Event(type: .end))
        reporter.finish()
        let deadline = ContinuousClock.now + .seconds(5)
        while !reporter.writerEnded, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(reporter.writerEnded)
        #expect(output.types == ["segment", "end"])
    }

    @Test func aReporterWithoutEndIsReleased() {
        weak var released: EventReporter?
        do {
            let reporter = EventReporter(output: RecordingEventOutput(), gates: .none, holdsUntilSession: false, stderr: { _ in })
            reporter.report(Event(type: .segment))
            reporter.finish()
            released = reporter
        }
        #expect(released == nil)
    }

    @Test func theEndAfterAnErrorNamesTheKeptTranscriptOnce() async throws {
        let output = RecordingEventOutput()
        let reporter = EventReporter(output: output, gates: .none, holdsUntilSession: false, stderr: { _ in })
        FailedRunTranscript.set(TranscriptOutcome(path: "/tmp/kept.jsonl", notice: "Kept it at /tmp/kept.jsonl"))
        await #expect(throws: ExitCode.failure) {
            try await runReportingFailure(reporter) { throw AppError.noCompatibleAudioFormat }
        }
        #expect(output.records.last?["transcript"] as? String == "/tmp/kept.jsonl")
        #expect(FailedRunTranscript.take().path == nil)
    }

    @Test func theSummaryGoesToTheRunsReporter() async throws {
        let output = RecordingEventOutput()
        let reporter = EventReporter(output: output, gates: .none, holdsUntilSession: false, stderr: { _ in })
        let summarizer = Summarizer(responder: { _ in "# Summary" })
        await summarizer.append(Summarizer.TranscriptLine(timestamp: "10:00:00", channel: "mic", text: "Hello."))
        _ = await finalizeSession(
            events: reporter, sessionLog: nil, savePolicy: .none, prompt: .unavailable, isTTY: false,
            count: 1, duration: 1, summarizer: summarizer
        )
        reporter.report(Event(type: .end))
        reporter.finish()
        #expect(output.types == ["summary", "summary", "end"])
        #expect(output.records[0]["state"] as? String == "finalizing")
        #expect(output.records[1]["state"] as? String == "done")
        #expect(output.records[1]["content"] as? String == "# Summary")
    }
}
