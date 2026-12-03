import ArgumentParser
import AVFoundation
import Foundation
import Testing
@testable import App

/// A `/bin/sh` fake engine in a fresh temp directory.
private struct ShellEngine {
    let dir: URL
    let path: String

    init(_ body: String) throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-run-events-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("engine").path
        try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
    }

    /// `seconds` of a quiet tone as 16-bit 16 kHz mono WAV.
    func wav(seconds: Double) throws -> String {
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
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = 0.1 * sin(2 * .pi * 440 * Float(i) / 16000) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        }
        return url.path
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

/// Stands in for the process: keeps the interrupt handler a run installs and records the
/// exit status instead of exiting.
private final class FakeProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (Int32) -> Void)?
    private var exitCode: Int32?

    var hooks: RunHooks {
        RunHooks(
            installInterruptHandler: { handler in
                self.lock.withLock { self.handler = handler }
                return []
            },
            // The process ends at its first exit, so a later one never happens.
            exit: { code in self.lock.withLock { if self.exitCode == nil { self.exitCode = code } } },
            configPath: "/nonexistent/escuta-run-events/config.json"
        )
    }

    func send(_ signalNumber: Int32) {
        let handler = lock.withLock { self.handler }
        handler?(signalNumber)
    }

    var installed: Bool { lock.withLock { handler != nil } }
    var exited: Int32? { lock.withLock { exitCode } }
}

private func waitUntil(seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

/// Start `runListen` on a file with an external engine, reporting into `output`.
private func startRun(
    engine: ShellEngine,
    input: String,
    output: RecordingEventOutput,
    process: FakeProcess,
    selection: Set<EventType> = EventType.defaultSelection,
    stderr: @escaping @Sendable (String) -> Void = { _ in }
) -> Task<Void, Error> {
    let reporter = EventReporter(output: output, selection: selection, gates: .none, stderr: stderr)
    let hooks = process.hooks
    return Task {
        try await runReportingFailure(reporter) {
            try await runListen(
                engine: .external(command: engine.path),
                engineOptionAssignments: [],
                src: nil,
                dst: nil,
                json: true,
                mic: true,
                speaker: true,
                voiceProcessing: false,
                selectDevice: false,
                input: input,
                transcript: nil,
                events: reporter,
                hooks: hooks
            )
        }
    }
}

@Suite("Run events", .serialized)
struct RunEventsTests {
    @Test func aFileRunStartsWithSessionAndEndsWithEnd() async throws {
        let engine = try ShellEngine("""
            cat > /dev/null
            echo '{"start":0.1,"end":0.5,"text":"hello"}'
            """)
        defer { engine.remove() }
        let output = RecordingEventOutput()
        let process = FakeProcess()
        let input = try engine.wav(seconds: 1)
        let run = startRun(engine: engine, input: input, output: output, process: process)
        try await run.value

        let records = output.records
        #expect(output.types.first == "session")
        #expect(output.types.last == "end")
        #expect(output.types.contains("segment"))
        let session = try #require(records.first)
        #expect(session["engine"] as? String == "external:engine")
        #expect(session["channels"] as? [String] == ["file"])
        #expect(session["input"] as? String == input)
        let end = try #require(records.last)
        #expect(end["reason"] as? String == "input-ended")
        #expect(end["drained"] as? Bool == true)
        #expect(end["drain_seconds"] == nil)
        #expect(records.allSatisfy { $0["v"] as? Int == 1 })
        #expect(process.exited == nil)
        // The channel's ready comes before any record of the channel, with the origin
        // of its timeline.
        let types = output.types
        let ready = try #require(types.firstIndex(of: "ready"))
        #expect(ready < (try #require(types.firstIndex(of: "segment"))))
        #expect(records[ready]["channel"] as? String == "file")
        #expect(records[ready]["session_start"] as? String == formatEventTimestamp(fileTimelineAnchor()))
        #expect(records.firstIndex { ($0["channel"] as? String) == "file" } == ready)
        #expect(types.contains("prepared"))
    }

    /// A plain run with no trace variable writes nothing to stderr. Every record of a
    /// healthy run reaches stdout only.
    @Test func aPlainFileRunKeepsStderrQuiet() async throws {
        let engine = try ShellEngine("""
            cat > /dev/null
            echo '{"start":0.1,"end":0.5,"text":"hello"}'
            """)
        defer { engine.remove() }
        let output = RecordingEventOutput()
        let stderr = StderrLines()
        let run = startRun(
            engine: engine, input: try engine.wav(seconds: 1), output: output, process: FakeProcess(),
            selection: Set(EventType.allCases), stderr: stderr.write)
        try await run.value
        #expect(output.types.contains("segment"))
        #expect(output.types.contains("prepared"))
        #expect(output.types.last == "end")
        #expect(stderr.lines.isEmpty, "\(stderr.lines)")
    }

    @Test func levelRecordsComeAfterTheReadyOfTheirChannel() async throws {
        let engine = try ShellEngine("""
            cat > /dev/null
            echo '{"start":0.1,"end":0.5,"text":"hello"}'
            """)
        defer { engine.remove() }
        let output = RecordingEventOutput()
        let run = startRun(
            engine: engine, input: try engine.wav(seconds: 1), output: output, process: FakeProcess(),
            selection: EventType.defaultSelection.union([.level]))
        try await run.value
        let types = output.types
        let ready = try #require(types.firstIndex(of: "ready"))
        let levels = types.indices.filter { types[$0] == "level" }
        // 1 s in 32 ms windows, the partial last one included.
        #expect(levels.count == 32)
        #expect(levels.allSatisfy { $0 > ready })
        #expect(output.records[levels[0]]["start"] as? Double == 0)
        #expect(output.records[levels[0]]["channel"] as? String == "file")
        #expect(types.last == "end")
    }

    @Test func aStartupErrorBeforeTheSessionGivesErrorThenEnd() async throws {
        let engine = try ShellEngine("cat > /dev/null")
        defer { engine.remove() }
        let output = RecordingEventOutput()
        let reporter = EventReporter(output: output, gates: .none, stderr: { _ in })
        await #expect(throws: ExitCode.validationFailure) {
            try await runReportingFailure(reporter) {
                try await runListen(
                    engine: .external(command: engine.path), engineOptionAssignments: [], src: nil, dst: nil,
                    json: true, mic: false, speaker: true, voiceProcessing: false, selectDevice: false,
                    input: try engine.wav(seconds: 1), transcript: nil, events: reporter, hooks: FakeProcess().hooks
                )
            }
        }
        #expect(output.types == ["error", "end"])
        #expect(output.records.first?["code"] as? String == "invalid-arguments")
        #expect(output.records.last?["reason"] as? String == "error")
    }

    @Test func aTranscriptPathThatIsADirectoryGivesErrorThenEnd() async throws {
        let engine = try ShellEngine("cat > /dev/null")
        defer { engine.remove() }
        let output = RecordingEventOutput()
        let reporter = EventReporter(output: output, gates: .none, stderr: { _ in })
        await #expect(throws: ExitCode.failure) {
            try await runReportingFailure(reporter) {
                try await runListen(
                    engine: .external(command: engine.path), engineOptionAssignments: [], src: nil, dst: nil,
                    json: true, mic: true, speaker: true, voiceProcessing: false, selectDevice: false,
                    input: try engine.wav(seconds: 1), transcript: engine.dir.path, events: reporter, hooks: FakeProcess().hooks
                )
            }
        }
        #expect(output.types == ["error", "end"])
        #expect(output.records.first?["code"] as? String == "transcript-path-is-directory")
    }

    @Test func aFailureAfterTheSessionGivesErrorThenEnd() async throws {
        let engine = try ShellEngine("exit 3")
        defer { engine.remove() }
        let output = RecordingEventOutput()
        let run = startRun(engine: engine, input: try engine.wav(seconds: 1), output: output, process: FakeProcess())
        await #expect(throws: ExitCode.failure) { try await run.value }
        #expect(output.types.first == "session")
        #expect(Array(output.types.suffix(2)) == ["error", "end"])
        #expect(output.records.last?["reason"] as? String == "error")
    }

    /// An engine that reads slowly, so the file is still running when the test
    /// interrupts it, until the test leaves `fast` beside it. Then it reads the rest at
    /// once, so a loaded machine does not spend the drain timeout, and answers when
    /// its stdin closes.
    private static let slowEngine = """
        DIR=$(dirname "$0")
        while [ ! -e "$DIR/fast" ] && [ "$(dd bs=3200 count=1 2>/dev/null | wc -c)" -gt 0 ]; do sleep 0.05; done
        cat > /dev/null
        echo '{"start":0.1,"end":0.5,"text":"last words"}'
        """

    @Test(arguments: [SIGINT, SIGTERM])
    func anInterruptDrainsAndEndsWithEnd(_ signalNumber: Int32) async throws {
        let engine = try ShellEngine(Self.slowEngine)
        defer { engine.remove() }
        let output = RecordingEventOutput()
        let process = FakeProcess()
        let run = startRun(engine: engine, input: try engine.wav(seconds: 60), output: output, process: process)
        #expect(await waitUntil { process.installed })
        try await Task.sleep(for: .milliseconds(500))
        FileManager.default.createFile(atPath: engine.dir.appendingPathComponent("fast").path, contents: nil)
        process.send(signalNumber)
        #expect(await waitUntil { process.exited != nil })
        run.cancel()
        _ = try? await run.value

        #expect(process.exited == 0)
        let records = output.records
        #expect(output.types.first == "session")
        #expect(output.types.last == "end")
        // The engine's answer to the closed stdin comes before the end.
        #expect(records.contains { ($0["src"] as? [String: Any])?["text"] as? String == "last words" })
        let end = try #require(records.last)
        #expect(end["reason"] as? String == "interrupted")
        #expect(end["drained"] as? Bool == true)
        #expect((end["drain_seconds"] as? Double).map { $0 >= 0 && $0 < 3 } == true)
    }

    @Test func aSecondInterruptStopsAtOnceWithEnd() async throws {
        // The engine does not answer the closed stdin, so the drain waits its timeout.
        let engine = try ShellEngine("""
            while [ "$(dd bs=3200 count=1 2>/dev/null | wc -c)" -gt 0 ]; do sleep 0.05; done
            sleep 30
            """)
        defer { engine.remove() }
        let output = RecordingEventOutput()
        let process = FakeProcess()
        let run = startRun(engine: engine, input: try engine.wav(seconds: 60), output: output, process: process)
        #expect(await waitUntil { process.installed })
        try await Task.sleep(for: .milliseconds(500))
        process.send(SIGINT)
        // The echo of the same press through the launcher does not count.
        process.send(SIGINT)
        try await Task.sleep(for: .milliseconds(500))
        #expect(process.exited == nil)
        process.send(SIGINT)
        #expect(await waitUntil(seconds: 5) { process.exited != nil })
        #expect(process.exited == 130)

        let end = try #require(output.records.last)
        #expect(output.types.filter { $0 == "end" }.count == 1)
        #expect(end["type"] as? String == "end")
        #expect(end["reason"] as? String == "interrupted")
        #expect(end["drained"] as? Bool == false)
        #expect(end["drain_seconds"] is NSNull)
        // The first interrupt's drain ends later, and stdout stays closed after end.
        #expect(await waitUntil { output.types.count >= 2 })
        try await Task.sleep(for: .seconds(3))
        #expect(output.types.last == "end")
        run.cancel()
        _ = try? await run.value
    }

    @Test func theInterruptFilterDropsOnlyTheEchoOfOnePress() {
        let filter = InterruptFilter()
        let start = ContinuousClock.now
        #expect(filter.accept(SIGINT, at: start))
        #expect(!filter.accept(SIGINT, at: start + .milliseconds(5)))
        // Another signal is not an echo.
        #expect(filter.accept(SIGTERM, at: start + .milliseconds(10)))
        #expect(filter.accept(SIGINT, at: start + .milliseconds(400)))
    }

    @Test(arguments: [SIGINT, SIGTERM])
    func repeatedPressesStillGetThrough(_ signalNumber: Int32) {
        let filter = InterruptFilter()
        let start = ContinuousClock.now
        let accepted = [0, 5, 250, 255, 500].map { filter.accept(signalNumber, at: start + .milliseconds($0)) }
        #expect(accepted == [true, false, false, false, true])
    }
}
