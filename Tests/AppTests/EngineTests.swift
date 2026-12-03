@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import App

/// What a `FakeEngine` session saw: the input's capacity, the seconds of PCM it
/// consumed before stopping, and whether it is holding its stream open afterwards.
private actor EngineObservations {
    private(set) var inputCapacity: Int?? = nil
    private(set) var seconds = 0.0
    private(set) var holdingStreamOpen = false
    func recordInputCapacity(_ capacity: Int?) { inputCapacity = capacity }
    func record(_ s: Double) { seconds = s }
    func markHoldingStreamOpen() { holdingStreamOpen = true }
}

/// Set from the engine session right before it yields `.ready` and read from the
/// pipeline's synchronous lane hook, hence a lock rather than an actor.
private final class ReadyFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() { lock.withLock { raised = true } }
    var isRaised: Bool { lock.withLock { raised } }
}

/// Each translation-lane build the pipeline reported, as whether the engine had
/// already yielded `.ready` at that moment.
private final class LaneStarts: @unchecked Sendable {
    private let lock = NSLock()
    private var afterReady: [Bool] = []
    func append(_ value: Bool) { lock.withLock { afterReady.append(value) } }
    var all: [Bool] { lock.withLock { afterReady } }
}

/// Engine with a scripted transcript. Each step's events are emitted once the session
/// has consumed `afterSeconds` of input, and `atEnd` once the input ends, so the script
/// stays tied to how much audio the pipeline actually delivered.
private struct FakeEngine: TranscriptionEngine {
    struct Step: Sendable {
        let afterSeconds: Double
        let events: [EngineEvent]
    }

    static let optionSchema: [EngineOptionSpec] = []
    let name = "fake"
    var sendsReady = true
    var steps: [Step] = []
    var atEnd: [EngineEvent] = []
    var failure: (any Error & Sendable)? = nil
    /// Stop reading the input once this much has been consumed and finish the stream,
    /// as an engine whose session ends early would. Nil reads until the input ends.
    var stopsReadingAfterSeconds: Double? = nil
    /// After stopping early, keep the stream open until its consumer terminates it
    /// instead of finishing it.
    var holdsStreamOpen = false
    /// Pause after each chunk, so a file run lasts long enough to be drained midway.
    var chunkDelay: Duration? = nil
    let observed = EngineObservations()
    let ready = ReadyFlag()

    func prepare() async throws {}

    func inputFormat() async throws -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        AsyncThrowingStream { events in
            let session = Task {
                await observed.recordInputCapacity(input.capacity)
                if sendsReady {
                    ready.raise()
                    events.yield(.ready)
                }
                var seconds = 0.0
                var pending = steps[...]
                for await chunk in input {
                    seconds += Double(chunk.buffer.frameLength) / chunk.buffer.format.sampleRate
                    while let step = pending.first, seconds >= step.afterSeconds {
                        for event in step.events { events.yield(event) }
                        pending.removeFirst()
                    }
                    await observed.record(seconds)
                    if let limit = stopsReadingAfterSeconds, seconds >= limit { break }
                    if let chunkDelay { try? await Task.sleep(for: chunkDelay) }
                }
                if holdsStreamOpen {
                    await observed.markHoldingStreamOpen()
                    // Cancelled through onTermination when the consumer goes away.
                    try? await Task.sleep(for: .seconds(3600))
                }
                for event in atEnd { events.yield(event) }
                if let failure {
                    events.finish(throwing: failure)
                } else {
                    events.finish()
                }
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

private struct FakeEngineFailure: Error, Equatable {}

/// The parakeet session loop (`runUtteranceSession`) with a scripted detector and
/// recognizer in place of Silero and Parakeet. The detector reports `probabilities` by
/// frame index (0 past the end) and the recognizer answers utterances in order from
/// `answers`.
private struct ScriptedUtteranceEngine: TranscriptionEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let name = "parakeet"
    var probabilities: [Double]
    var answers: [RecognizedUtterance]
    let recognized = RecognizedUtterances()

    func prepare() async throws {}

    func inputFormat() async throws -> AVAudioFormat {
        try await ParakeetEngine(hint: nil, options: defaultEngineOptions(.parakeet)).inputFormat()
    }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        let probabilities = probabilities
        let answers = answers
        let recognized = recognized
        return AsyncThrowingStream { events in
            let session = Task {
                var frame = 0
                do {
                    try await runUtteranceSession(
                        input: input,
                        events: events,
                        segmenter: DetectorSegmenter { _ in
                            defer { frame += 1 }
                            return frame < probabilities.count ? probabilities[frame] : 0
                        },
                        recognize: { utterance in
                            let index = await recognized.append(utterance)
                            return answers[index]
                        }
                    )
                    events.finish()
                } catch {
                    events.finish(throwing: error)
                }
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

/// Every utterance the scripted recognizer was asked to transcribe, in order.
private actor RecognizedUtterances {
    private(set) var all: [Utterance] = []
    func append(_ utterance: Utterance) -> Int {
        all.append(utterance)
        return all.count - 1
    }
}

private func segment(
    _ text: String,
    start: Double?,
    end: Double?,
    lang: String? = nil,
    confidence: ChunkConfidence? = nil
) -> EngineEvent {
    .finalized(TranscriptSegment(text: text, start: start, end: end, lang: lang, confidence: confidence))
}

/// Records what the pipeline hands the renderer, for checks no JSONL output reveals.
private actor RecordingRenderer: Renderer {
    struct Finalized: Sendable {
        let source: String
        let awaitsTranslation: Bool
    }

    private(set) var events: (finalized: [Finalized], translatedSeqs: [Int]) = ([], [])

    func handle(_ event: RenderEvent) async {
        switch event {
        case .finalized(_, _, let source, _, _, _, _, let awaitsTranslation):
            events.finalized.append(Finalized(source: source, awaitsTranslation: awaitsTranslation))
        case .translated(let seq, _):
            events.translatedSeqs.append(seq)
        case .volatile, .eof:
            break
        }
    }

    func flush() async {}
}

/// Write `seconds` of a 440 Hz tone as 16-bit 16 kHz mono WAV into a fresh temp dir.
private func makeWAV(seconds: Double) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("escuta-engine-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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
    let samples = buffer.floatChannelData![0]
    for i in 0..<Int(frames) {
        samples[i] = 0.2 * sin(2 * .pi * 440 * Float(i) / 16000)
    }
    // Scoped so the file is closed (flushed) before the pipeline opens it.
    do {
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
    return url
}

/// Run `Pipeline` in file mode over a generated WAV with `engine`, rendering JSONL into
/// a pipe, and return the parsed lines plus the error `run()` threw, if any.
private func runFileMode(
    engine: some TranscriptionEngine,
    seconds: Double = 2.0,
    translateTo target: String? = nil,
    onTranslationLanesStarted: (@Sendable () -> Void)? = nil,
    events: (@Sendable (Event) -> Void)? = nil,
    drainClock: ManualClock = ManualClock(),
    duringRun: (@Sendable (Pipeline) async -> Void)? = nil
) async throws -> (lines: [[String: Any]], error: Error?) {
    let url = try makeWAV(seconds: seconds)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    let pipe = Pipe()
    let renderer = StreamRenderer(
        mode: .jsonl,
        engineName: engine.name,
        sourceLang: "en-US",
        targetLang: target ?? "",
        translationEnabled: target != nil,
        showChannelLabel: false,
        out: pipe.fileHandleForWriting
    )
    var pipeline = Pipeline(
        engine: engine,
        sourceLocales: [Locale(identifier: "en-US")],
        targetLocales: target.map { [Locale(identifier: $0)] },
        renderer: renderer,
        enableMic: false,
        enableSpeaker: false,
        voiceProcessing: false,
        micDeviceID: nil,
        speakerDeviceUID: nil,
        inputURL: url,
        onTranslationLanesStarted: onTranslationLanesStarted
    )
    if let events { pipeline.events = events }
    // A drain ends when the channels end, or when the test moves this clock past its
    // timeout, never because a slow machine reached it.
    pipeline.drainClock = drainClock
    let configured = pipeline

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
    let lines = String(decoding: data, as: UTF8.self)
        .split(separator: "\n")
        .compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    return (lines, thrown)
}

/// What `Pipeline.drain(timeout:)` returned and how long it took.
private actor DrainResult {
    struct Value: Sendable {
        let complete: Bool
        let elapsed: Duration
    }
    private(set) var value: Value?
    func record(complete: Bool, elapsed: Duration) { value = Value(complete: complete, elapsed: elapsed) }
}

/// What a file-mode run produced, in a Sendable form that can leave a Task.
private struct FileModeOutcome: Sendable {
    let texts: [String?]
    let error: (any Error)?
}

private func src(_ obj: [String: Any]) -> [String: Any]? { obj["src"] as? [String: Any] }
private func dst(_ obj: [String: Any]) -> [String: Any]? { obj["dst"] as? [String: Any] }
private func audio(_ obj: [String: Any]) -> [String: Any]? { obj["audio"] as? [String: Any] }

@Suite("Transcription engine through Pipeline file mode")
struct EngineTests {
    /// Segments become JSONL in the order the engine finalizes them, with seq assigned
    /// by the pipeline, audio offsets taken from the segment, text untouched, and the
    /// engine's name on every record.
    @Test func segmentsMapToJSONLInEngineOrder() async throws {
        let engine = FakeEngine(steps: [
            .init(afterSeconds: 0.5, events: [segment("first", start: 0.25, end: 0.75)]),
            .init(afterSeconds: 1.5, events: [segment("second", start: 1.0, end: 1.375)]),
        ])
        let (lines, error) = try await runFileMode(engine: engine)
        #expect(error == nil)
        try #require(lines.count == 2)

        #expect(lines.map { $0["seq"] as? Int } == [0, 1])
        #expect(lines.map { $0["channel"] as? String } == ["file", "file"])
        #expect(lines.map { $0["engine"] as? String } == ["fake", "fake"])
        #expect(lines.map { src($0)?["text"] as? String } == ["first", "second"])
        #expect(audio(lines[0])?["start"] as? Double == 0.25)
        #expect(audio(lines[0])?["end"] as? Double == 0.75)
        #expect(audio(lines[1])?["start"] as? Double == 1.0)
        #expect(audio(lines[1])?["end"] as? Double == 1.375)
    }

    /// File mode anchors timestamp to the local-TZ epoch plus the segment start, and a
    /// segment with no start falls back to the epoch itself with `audio` omitted.
    @Test func fileTimestampTracksSegmentStart() async throws {
        let engine = FakeEngine(steps: [
            .init(afterSeconds: 0.5, events: [segment("timed", start: 1.25, end: 1.5)]),
            .init(afterSeconds: 1.0, events: [segment("untimed", start: nil, end: nil)]),
        ])
        let (lines, _) = try await runFileMode(engine: engine)
        try #require(lines.count == 2)

        #expect((lines[0]["timestamp"] as? String)?.hasPrefix("1970-01-01T00:00:01.250") == true)
        #expect((lines[1]["timestamp"] as? String)?.hasPrefix("1970-01-01T00:00:00.000") == true)
        #expect(audio(lines[1]) == nil)
    }

    /// Segments the engine only finalizes once the input ends (trailing speech at EOF)
    /// still reach the output, and the engine saw the whole file before that.
    @Test func trailingSegmentsAtEndOfInputAreEmitted() async throws {
        let engine = FakeEngine(
            steps: [.init(afterSeconds: 0.5, events: [segment("middle", start: 0.1, end: 0.4)])],
            atEnd: [segment("tail", start: 1.5, end: 2.0)]
        )
        let (lines, error) = try await runFileMode(engine: engine, seconds: 2.0)
        #expect(error == nil)
        #expect(lines.map { src($0)?["text"] as? String } == ["middle", "tail"])
        #expect(lines.map { $0["seq"] as? Int } == [0, 1])
        #expect(abs(await engine.observed.seconds - 2.0) < 0.001)
    }

    /// `src.lang` comes from the segment when the engine sets it, and falls back to the
    /// configured source language when it does not.
    @Test func srcLangComesFromTheSegment() async throws {
        let engine = FakeEngine(steps: [
            .init(afterSeconds: 0.5, events: [
                segment("olá", start: 0.1, end: 0.4, lang: "pt-BR"),
                segment("hello", start: 0.5, end: 0.9),
            ]),
        ])
        let (lines, _) = try await runFileMode(engine: engine)
        #expect(lines.map { src($0)?["lang"] as? String } == ["pt-BR", "en-US"])
    }

    /// Confidence passes through unchanged, and a segment without it carries none.
    @Test func confidencePassesThrough() async throws {
        let engine = FakeEngine(steps: [
            .init(afterSeconds: 0.5, events: [
                segment("sure", start: 0.1, end: 0.4, confidence: ChunkConfidence(mean: 0.9, min: 0.5)),
                segment("unsure", start: 0.5, end: 0.9),
            ]),
        ])
        let (lines, _) = try await runFileMode(engine: engine)
        try #require(lines.count == 2)
        let confidence = src(lines[0])?["confidence"] as? [String: Any]
        #expect(confidence?["mean"] as? Double == 0.9)
        #expect(confidence?["min"] as? Double == 0.5)
        #expect(src(lines[1])?["confidence"] == nil)
    }

    /// Volatile previews and `.ready` never reach JSONL and never burn a seq.
    @Test func volatileAndReadyStayOutOfJSONL() async throws {
        let engine = FakeEngine(steps: [
            .init(afterSeconds: 0.25, events: [.volatile(text: "hel"), .volatile(text: "hello wor"), .ready]),
            .init(afterSeconds: 0.5, events: [segment("hello world", start: 0.0, end: 0.5)]),
            .init(afterSeconds: 0.75, events: [.volatile(text: "next")]),
        ])
        let (lines, _) = try await runFileMode(engine: engine)
        #expect(lines.count == 1)
        #expect(lines.first?["seq"] as? Int == 0)
        #expect(src(lines.first ?? [:])?["text"] as? String == "hello world")
    }

    /// Translation lanes exist whether or not the engine says `.ready`. A same-language
    /// pair is echoed without the Translation framework, so this runs without TCC.
    @Test(arguments: [true, false])
    func translationRunsWithOrWithoutReady(sendsReady: Bool) async throws {
        let engine = FakeEngine(
            sendsReady: sendsReady,
            steps: [.init(afterSeconds: 0.5, events: [segment("one", start: 0.1, end: 0.4)])],
            atEnd: [segment("two", start: 1.0, end: 1.5)]
        )
        let (lines, error) = try await runFileMode(engine: engine, translateTo: "en-US")
        #expect(error == nil)
        #expect(lines.map { dst($0)?["text"] as? String } == ["one", "two"])
        #expect(lines.map { dst($0)?["lang"] as? String } == ["en-US", "en-US"])
    }

    /// A segment in a language with no translation lane is handed to the renderer as
    /// waiting for no translation, so it cannot hold the ordered commit until EOF, while
    /// a segment in the `--src` language still goes through its lane.
    @Test func segmentWithoutTranslationLaneDoesNotAwaitTranslation() async throws {
        let engine = FakeEngine(steps: [
            .init(afterSeconds: 0.5, events: [
                segment("bonjour", start: 0.1, end: 0.4, lang: "fr-FR"),
                segment("hello", start: 0.5, end: 0.9),
            ]),
        ])
        let url = try makeWAV(seconds: 1.0)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let renderer = RecordingRenderer()
        let pipeline = Pipeline(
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
        try await pipeline.run()
        let events = await renderer.events
        #expect(events.finalized.map(\.source) == ["bonjour", "hello"])
        #expect(events.finalized.map(\.awaitsTranslation) == [false, true])
        #expect(events.translatedSeqs == [1])
    }

    /// An engine failure surfaces from `run()`, after the segments it finalized first.
    @Test func engineErrorPropagatesAfterEarlierSegments() async throws {
        let engine = FakeEngine(
            atEnd: [segment("before failure", start: 0.1, end: 0.4)],
            failure: FakeEngineFailure()
        )
        let (lines, error) = try await runFileMode(engine: engine)
        #expect(error as? FakeEngineFailure == FakeEngineFailure())
        #expect(lines.map { src($0)?["text"] as? String } == ["before failure"])
    }

    /// An engine that finishes its stream long before the file is drained still lets
    /// `run()` return. The resampler is then parked in `send` on the full input, and
    /// only closing the input wakes it.
    @Test func engineEndingBeforeInputDrainsLetsRunReturn() async throws {
        let engine = FakeEngine(
            steps: [.init(afterSeconds: 0.25, events: [segment("early", start: 0.0, end: 0.25)])],
            stopsReadingAfterSeconds: 0.5
        )
        let outcome = try await withDeadline(seconds: 10) {
            let (lines, error) = try await runFileMode(engine: engine, seconds: 10.0)
            return FileModeOutcome(texts: lines.map { src($0)?["text"] as? String }, error: error)
        }
        let finished = try #require(outcome, "run() did not return after the engine finished early")
        #expect(finished.error == nil)
        #expect(finished.texts == ["early"])
        #expect(await engine.observed.seconds < 1.0)
    }

    /// Cancelling a file-mode run whose engine is still open makes `run()` throw
    /// CancellationError, so the channel takes its error path (translators cancelled)
    /// rather than the normal end that waits for pending translations.
    @Test func cancelledRunThrowsCancellation() async throws {
        let engine = FakeEngine(stopsReadingAfterSeconds: 0.5, holdsStreamOpen: true)
        let outcome = try await withDeadline(seconds: 10) {
            let run = Task {
                let (lines, error) = try await runFileMode(engine: engine, seconds: 10.0)
                return FileModeOutcome(texts: lines.map { src($0)?["text"] as? String }, error: error)
            }
            while await !engine.observed.holdingStreamOpen {
                try await Task.sleep(for: .milliseconds(5))
            }
            run.cancel()
            return try await run.value
        }
        let finished = try #require(outcome, "run() did not return after cancellation")
        #expect(finished.error is CancellationError)
    }

    /// Ctrl-C's drain ends the input midway through the file, and the utterance the
    /// engine only finalizes at end of input still reaches the output, before the file
    /// would have run out.
    @Test func drainFinalizesTheUtteranceTheEngineHolds() async throws {
        let engine = FakeEngine(
            steps: [.init(afterSeconds: 0.25, events: [segment("first", start: 0.0, end: 0.25)])],
            atEnd: [segment("held", start: 0.5, end: 1.0)],
            chunkDelay: .milliseconds(20)
        )
        let drained = DrainResult()
        let outcome = try await withDeadline(seconds: 20) {
            let (lines, error) = try await runFileMode(engine: engine, seconds: 30.0, duringRun: { pipeline in
                while await engine.observed.seconds < 1.0 {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                let started = ContinuousClock.now
                let complete = await pipeline.drain(timeout: .seconds(3))
                await drained.record(complete: complete, elapsed: ContinuousClock.now - started)
            })
            return FileModeOutcome(texts: lines.map { src($0)?["text"] as? String }, error: error)
        }
        let finished = try #require(outcome, "run() did not return after the drain")
        #expect(finished.error == nil)
        #expect(finished.texts == ["first", "held"])
        let result = try #require(await drained.value)
        #expect(result.complete)
        // The input that was queued when the drain began is still fed, about 2.5 s.
        #expect(await engine.observed.seconds < 10.0)
    }

    /// An engine that does not finish its stream when the input ends cannot hold Ctrl-C
    /// past the drain timeout.
    @Test func drainGivesUpAfterItsTimeout() async throws {
        let engine = FakeEngine(stopsReadingAfterSeconds: 0.5, holdsStreamOpen: true)
        let drained = DrainResult()
        let clock = ManualClock()
        let outcome = try await withDeadline(seconds: 10) {
            let run = Task {
                _ = try await runFileMode(engine: engine, seconds: 10.0, drainClock: clock, duringRun: { pipeline in
                    while await !engine.observed.holdingStreamOpen {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    let started = clock.now
                    let deadline: ContinuousClock.Instant = started + .milliseconds(300)
                    async let complete = pipeline.drain(timeout: .milliseconds(300))
                    await clock.waitForSleeper()
                    #expect(clock.pendingDeadlines == [deadline])
                    clock.advance(by: .milliseconds(300))
                    await drained.record(complete: await complete, elapsed: clock.now - started)
                })
            }
            while await drained.value == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            run.cancel()
            _ = try? await run.value
            return await drained.value
        }
        let returned = try #require(outcome, "the drain did not return")
        let result = try #require(returned)
        #expect(!result.complete)
    }

    /// An external engine is drained through its normal end of input: its stdin closes
    /// midway through the file, and the line it writes after that arrives. The fake
    /// reads at about ten times real time, so the whole file would take seconds.
    @Test(.timeLimit(.minutes(1))) func drainClosesAnExternalEngineStdin() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-drain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake-engine").path
        try #"""
        #!/bin/sh
        DIR="$(dirname "$0")"
        echo '{"ready":true}'
        total=0
        while :; do
          dd bs=16000 count=1 of="$DIR/chunk" 2>/dev/null
          size=$(wc -c < "$DIR/chunk")
          [ "$size" -gt 0 ] || break
          total=$((total + size))
          echo "$total" > "$DIR/progress"
          sleep 0.05
        done
        echo "$total" > "$DIR/total"
        echo '{"start":0.5,"end":1,"text":"after stdin closed"}'
        """#.write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)

        let engine = ExternalEngine(command: script, language: "und", log: { _ in })
        let drained = DrainResult()
        let progress = dir.appendingPathComponent("progress")
        let seconds = 30.0
        let (drainStarts, drainStart) = AsyncStream<Void>.makeStream()
        let running = Task {
            // A setup that throws never runs duringRun, and the test waits on this.
            defer { drainStart.finish() }
            let (lines, error) = try await runFileMode(engine: engine, seconds: seconds, duringRun: { pipeline in
                // A loaded machine can take many seconds to start the shell, so its
                // first read gets no time limit. A run that fails cancels the wait.
                while !FileManager.default.fileExists(atPath: progress.path), !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                drainStart.finish()
                let started = ContinuousClock.now
                let complete = await pipeline.drain(timeout: .seconds(3))
                await drained.record(complete: complete, elapsed: ContinuousClock.now - started)
            })
            return FileModeOutcome(texts: lines.map { src($0)?["text"] as? String }, error: error)
        }
        // The deadline starts with the drain, so the shell's start is not in it.
        for await _ in drainStarts {}
        let outcome = try await withDeadline(seconds: 20) { try await running.value }
        let finished = try #require(outcome, "run() did not return after the drain")
        #expect(finished.error == nil)
        #expect(finished.texts == ["after stdin closed"])
        let result = try #require(await drained.value)
        #expect(result.complete)
        let total = try #require(Int(try String(contentsOf: dir.appendingPathComponent("total"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(total > 0)
        #expect(total < Int(seconds * 16000 * 2) / 2)
    }

    /// An external engine in utterance mode gets Escuta's utterances in file mode, and an
    /// answer without a span takes its utterance's span on the file timeline.
    @Test func externalUtteranceModeInFileMode() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-ext-utterance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake-engine").path
        try #"""
        #!/bin/sh
        DIR="$(dirname "$0")"
        echo '{"ready":true}'
        n=0
        while IFS= read -r header; do
          n=$((n + 1))
          samples=$(printf '%s' "$header" | sed 's/.*"samples":\([0-9]*\).*/\1/')
          dd bs=1 count=$((samples * 2)) of=/dev/null 2>/dev/null
          echo "{\"text\":\"u$n\"}"
        done
        """#.write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)

        let engine = ExternalUtteranceEngine(
            segmenter: FixedWindowSegmenter(),
            recognizer: ExternalUtteranceRecognizer(command: script, language: "und", log: { _ in }))
        let (lines, error) = try await runFileMode(engine: engine, seconds: 2.5)
        #expect(error == nil)
        #expect(lines.map { src($0)?["text"] as? String } == ["u1", "u2", "u3"])
        #expect(lines.map { $0["engine"] as? String } == Array(repeating: "external:fake-engine", count: 3))
        #expect(lines.map { audio($0)?["start"] as? Double } == [0, 1, 2])
        #expect(lines.map { audio($0)?["end"] as? Double } == [1, 2, 2.5])
    }

    /// The Ctrl-C drain ends an utterance-mode session midway through the file: the
    /// open utterance is sent and answered, then stdin closes and the command exits.
    @Test(.timeLimit(.minutes(1))) func drainClosesAnExternalUtteranceEngineStdin() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-ext-utterance-drain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake-engine").path
        try #"""
        #!/bin/sh
        DIR="$(dirname "$0")"
        n=0
        while IFS= read -r header; do
          n=$((n + 1))
          samples=$(printf '%s' "$header" | sed 's/.*"samples":\([0-9]*\).*/\1/')
          dd bs=1 count=$((samples * 2)) of=/dev/null 2>/dev/null
          echo "$n" > "$DIR/progress"
          sleep 0.1
          echo "{\"text\":\"u$n\"}"
        done
        echo "$n" > "$DIR/total"
        """#.write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)

        let engine = ExternalUtteranceEngine(
            segmenter: FixedWindowSegmenter(windowSamples: 4000),
            recognizer: ExternalUtteranceRecognizer(command: script, language: "und", log: { _ in }))
        let drained = DrainResult()
        let progress = dir.appendingPathComponent("progress")
        let (drainStarts, drainStart) = AsyncStream<Void>.makeStream()
        let running = Task {
            // A setup that throws never runs duringRun, and the test waits on this.
            defer { drainStart.finish() }
            let (lines, error) = try await runFileMode(engine: engine, seconds: 30, duringRun: { pipeline in
                // A loaded machine can take many seconds to start the shell, so its
                // first answer gets no time limit. A run that fails cancels the wait.
                while !FileManager.default.fileExists(atPath: progress.path), !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                drainStart.finish()
                let started = ContinuousClock.now
                let complete = await pipeline.drain(timeout: .seconds(3))
                await drained.record(complete: complete, elapsed: ContinuousClock.now - started)
            })
            return FileModeOutcome(texts: lines.map { src($0)?["text"] as? String }, error: error)
        }
        // The deadline starts with the drain, so the shell's start is not in it.
        for await _ in drainStarts {}
        let outcome = try await withDeadline(seconds: 20) { try await running.value }
        let finished = try #require(outcome, "run() did not return after the drain")
        #expect(finished.error == nil)
        let result = try #require(await drained.value)
        #expect(result.complete)
        let total = try #require(Int(try String(contentsOf: dir.appendingPathComponent("total"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(total >= 1)
        #expect(total < 120)
        #expect(finished.texts == (1...total).map { "u\($0)" })
    }

    /// File mode feeds the engine through a bounded input, which is what keeps memory
    /// flat however long the file is.
    @Test func fileInputIsBounded() async throws {
        let engine = FakeEngine()
        _ = try await runFileMode(engine: engine)
        #expect(await engine.observed.inputCapacity == .some(8))
    }

    /// A speech boundary becomes a `speech` record of the channel, and only that.
    @Test func speechBoundariesBecomeSpeechRecords() async throws {
        let engine = FakeEngine(steps: [
            .init(afterSeconds: 0.5, events: [.speech(.started(start: 0.1))]),
            .init(afterSeconds: 1.0, events: [.speech(.ended(start: 0.1, end: 0.9, cut: .silence)), segment("one", start: 0.2, end: 0.8)]),
        ])
        let events = EventList()
        let (lines, error) = try await runFileMode(engine: engine, events: events.report)
        #expect(error == nil)
        #expect(lines.count == 1)
        let records = events.all.filter { $0.type == .speech || $0.type == .ready }
        #expect(records.map(\.type) == [.ready, .speech, .speech])
        #expect(records.allSatisfy { $0.channel == .file })
        #expect(records[1].fields == ["state": "start", "start": .seconds(0.1)])
        #expect(records[2].fields == ["state": "end", "start": .seconds(0.1), "end": .seconds(0.9), "cut": "silence"])
    }

    /// Translation lanes are built once the engine says `.ready`, not alongside its
    /// warm-up, and only once per channel.
    @Test func translationLanesWaitForReady() async throws {
        let engine = FakeEngine(
            steps: [.init(afterSeconds: 0.5, events: [segment("one", start: 0.1, end: 0.4)])]
        )
        let starts = LaneStarts()
        let ready = engine.ready
        let (lines, error) = try await runFileMode(
            engine: engine,
            translateTo: "en-US",
            onTranslationLanesStarted: { starts.append(ready.isRaised) }
        )
        #expect(error == nil)
        #expect(lines.map { dst($0)?["text"] as? String } == ["one"])
        #expect(starts.all == [true])
    }

    /// A non-finite segment offset never reaches the renderer: `audio` is omitted and
    /// the timestamp falls back to the anchor, exactly as for a missing offset.
    @Test func nonFiniteOffsetsOmitAudio() async throws {
        let engine = FakeEngine(steps: [
            .init(afterSeconds: 0.5, events: [
                segment("infinite start", start: .infinity, end: 1.0),
                segment("nan end", start: 0.5, end: .nan),
            ]),
        ])
        let (lines, error) = try await runFileMode(engine: engine)
        #expect(error == nil)
        try #require(lines.count == 2)
        #expect(audio(lines[0]) == nil)
        #expect(audio(lines[1]) == nil)
        #expect((lines[0]["timestamp"] as? String)?.hasPrefix("1970-01-01T00:00:00.000") == true)
        #expect((lines[1]["timestamp"] as? String)?.hasPrefix("1970-01-01T00:00:00.500") == true)
    }

    /// The parakeet session maps each recognized utterance onto the file timeline:
    /// token timings narrow it to the speech inside, an utterance without timings keeps
    /// the VAD bounds and no confidence, an empty transcript burns no seq, speech open at
    /// the end of the file is still transcribed, and `lang` falls back to the label.
    @Test func parakeetSessionMapsUtterancesToSegments() async throws {
        // 512-sample frames. Each pause is the default 0.5 s, 16 frames. An utterance
        // keeps the first 0.1 s of its pause, and the next one's 0.5 s pre-roll reaches
        // back to the start of the file or to the end of the previous utterance.
        let speech = { (frames: Int) in [Double](repeating: 1, count: frames) }
        let pause = { (frames: Int) in [Double](repeating: 0, count: frames) }
        let engine = ScriptedUtteranceEngine(
            probabilities: pause(3) + speech(20) + pause(16) + speech(3) + pause(16) + speech(5),
            answers: [
                RecognizedUtterance(text: " first ", tokens: [
                    RecognizedToken(start: 0.25, end: 0.5, confidence: 0.9),
                    RecognizedToken(start: 0.5, end: 0.625, confidence: 0.7),
                ]),
                RecognizedUtterance(text: "", tokens: []),
                RecognizedUtterance(text: "tail", tokens: []),
            ]
        )
        let (lines, error) = try await runFileMode(engine: engine, seconds: 2.0)
        #expect(error == nil)
        try #require(lines.count == 2)

        let utterances = await engine.recognized.all
        #expect(utterances.map(\.cut) == [.silence, .silence, .endOfInput])
        #expect(utterances.last?.endSample == 32000)

        #expect(lines.map { $0["seq"] as? Int } == [0, 1])
        #expect(lines.map { src($0)?["text"] as? String } == ["first", "tail"])
        #expect(lines.map { src($0)?["lang"] as? String } == ["en-US", "en-US"])
        #expect(lines.map { $0["engine"] as? String } == ["parakeet", "parakeet"])

        let startSamples: [Int] = [0, 23 * 512 + 1600, 42 * 512 + 1600]
        #expect(utterances.map(\.startSample) == startSamples)
        #expect(abs((audio(lines[0])?["start"] as? Double ?? 0) - 0.25) < 0.001)
        #expect(abs((audio(lines[0])?["end"] as? Double ?? 0) - 0.625) < 0.001)
        let confidence = src(lines[0])?["confidence"] as? [String: Any]
        #expect(confidence?["mean"] as? Double == 0.8)
        #expect(confidence?["min"] as? Double == 0.7)

        #expect(abs((audio(lines[1])?["start"] as? Double ?? 0) - Double(42 * 512 + 1600) / 16000) < 0.001)
        #expect(abs((audio(lines[1])?["end"] as? Double ?? 0) - 2.0) < 0.001)
        #expect(src(lines[1])?["confidence"] == nil)
    }
}
