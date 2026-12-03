@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import App

// The component seams: the segmenter and the utterance recognizer behind an utterance
// engine, the window analyzers, and the transcript sinks behind the renderer.

/// Engine-format buffer of `frames` samples of silence.
private func chunk(frames: Int, rate: Double = 16000) throws -> PCMChunk {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    memset(buffer.floatChannelData![0], 0, frames * MemoryLayout<Float>.size)
    return PCMChunk(buffer: buffer)
}

/// What the fake components did, in order.
private actor CallLog {
    private(set) var calls: [String] = []
    func record(_ call: String) { calls.append(call) }
}

/// A dependency that records its check and fetch. `present` nil makes the check throw.
final class FakeDependency: Dependency, @unchecked Sendable {
    struct Unavailable: Error {}

    let name: String
    private let lock = NSLock()
    private var present: Bool?
    private let fetchError: Error?
    private let record: @Sendable (String) -> Void

    init(_ name: String, present: Bool?, fetchError: Error? = nil, record: @escaping @Sendable (String) -> Void = { _ in }) {
        self.name = name
        self.present = present
        self.fetchError = fetchError
        self.record = record
    }

    func check() async throws -> Bool {
        record("check \(name)")
        guard let present = lock.withLock({ present }) else { throw Unavailable() }
        return present
    }

    func fetch() async throws {
        record("fetch \(name)")
        if let fetchError { throw fetchError }
        lock.withLock { present = true }
    }
}

/// Collects what `record` closures report, in order.
final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func callAsFunction(_ entry: String) { lock.withLock { entries.append(entry) } }
    var all: [String] { lock.withLock { entries } }
}

private struct FakeSegmenter: Segmenter {
    let log: CallLog
    var sampleRate = 16000

    var dependencies: [any Dependency] { [FakeDependency("segmenter model", present: true)] }
    func prepare() async throws { await log.record("segmenter.prepare") }

    /// Every input sample is speech, so the input ends as one utterance.
    func channelSegmenter(analyzers: [any WindowAnalyzer]) async throws -> any ChannelSegmenter {
        await log.record("segmenter.channel")
        return DetectorSegmenter(analyzers: analyzers) { _ in 1 }
    }
}

private struct FakeRecognizer: UtteranceRecognizer {
    let log: CallLog
    var sampleRate = 16000

    var dependencies: [any Dependency] { [FakeDependency("recognizer model", present: true)] }
    func prepare() async throws { await log.record("recognizer.prepare") }

    func channelRecognizer(channel: AudioChannel) async throws -> any ChannelRecognizer {
        await log.record("recognizer.channel")
        return Answer()
    }

    struct Answer: ChannelRecognizer {
        func recognize(_ utterance: Utterance) async throws -> RecognizedUtterance {
            RecognizedUtterance(text: "\(utterance.samples.count) samples", tokens: [])
        }
    }
}

private struct FakeUtteranceEngine: UtteranceEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let name = "fake"
    var segmenter: any Segmenter
    var recognizer: FakeRecognizer

    init(log: CallLog, segmenterRate: Int = 16000, recognizerRate: Int = 16000) {
        segmenter = FakeSegmenter(log: log, sampleRate: segmenterRate)
        recognizer = FakeRecognizer(log: log, sampleRate: recognizerRate)
    }
}

/// The settings of a segmenter that must be the Silero one.
func sileroSettings(_ segmenter: any Segmenter) throws -> UtteranceSegmenter.Settings {
    try #require(segmenter as? SileroSegmenter).settings
}

/// Keeps every window an analyzer saw.
private final class RecordingAnalyzer: WindowAnalyzer {
    var windows: [AnalyzedWindow] = []
    func analyze(_ window: AnalyzedWindow) { windows.append(window) }
}

/// Keeps every committed chunk a sink got.
private final class RecordingSink: TranscriptSink, @unchecked Sendable {
    let needsRecord: Bool
    private let lock = NSLock()
    private var chunks: [CommittedChunk] = []

    init(needsRecord: Bool) {
        self.needsRecord = needsRecord
    }

    func commit(_ chunk: CommittedChunk) {
        lock.withLock { chunks.append(chunk) }
    }

    var committed: [CommittedChunk] { lock.withLock { chunks } }
}

private let timing = ChunkTiming(timestamp: Date(timeIntervalSince1970: 0), audioStart: 1, audioEnd: 2)

@Suite("Component seams")
struct ComponentTests {
    // MARK: Utterance engine

    /// The segmenter loads before the recognizer, and a session asks each for its
    /// channel part in the same order.
    @Test func utteranceEnginePreparesTheSegmenterThenTheRecognizer() async throws {
        let log = CallLog()
        let engine = FakeUtteranceEngine(log: log)
        try await engine.prepare()
        #expect(await log.calls == ["segmenter.prepare", "recognizer.prepare"])

        let input = PCMInput(capacity: nil)
        await input.finish()
        for try await _ in engine.transcribe(channel: .file, input: input) {}
        #expect(await log.calls.suffix(2) == ["segmenter.channel", "recognizer.channel"])
    }

    /// The engine needs what both components need, the segmenter's first.
    @Test func utteranceEngineDependenciesAreBothComponents() {
        let engine = FakeUtteranceEngine(log: CallLog())
        #expect(engine.dependencies.map(\.name) == ["segmenter model", "recognizer model"])
    }

    /// The presets need their models and nothing else, and the Silero model is the
    /// segmenter's.
    @Test func presetDependencies() throws {
        let parakeet = ParakeetEngine(hint: nil, options: defaultEngineOptions(.parakeet))
        #expect(parakeet.dependencies.map(\.name) == ["Silero VAD", "Parakeet TDT v3"])
        let whisper = try WhisperKitEngine(source: nil, options: defaultEngineOptions(.whisperkit))
        #expect(whisper.dependencies.map(\.name) == ["Silero VAD", "Whisper small", "Whisper tokenizer openai/whisper-small"])
        let external = ExternalEngine(command: "/bin/echo", language: "und")
        #expect(external.dependencies.map(\.name) == ["external engine /bin/echo"])
    }

    // MARK: Dependencies

    /// Every check runs before the first fetch, only the missing ones are fetched, and
    /// one notice names them all.
    @Test func resolverChecksAllThenFetchesTheMissing() async throws {
        let recorder = LineRecorder()
        let notices = LineRecorder()
        let fetched = try await resolveDependencies([
            FakeDependency("a", present: false, record: recorder.callAsFunction),
            FakeDependency("b", present: true, record: recorder.callAsFunction),
            FakeDependency("c", present: false, record: recorder.callAsFunction),
        ], notify: { if !$0.text.isEmpty { notices($0.text) } })

        #expect(fetched == ["a", "c"])
        #expect(recorder.all == ["check a", "check b", "check c", "fetch a", "fetch c"])
        #expect(notices.all == ["Downloading a and c… (first run only)"])
    }

    /// With everything present nothing is fetched and nothing is printed.
    @Test func resolverIsQuietWhenEverythingIsPresent() async throws {
        let notices = LineRecorder()
        let fetched = try await resolveDependencies(
            [FakeDependency("a", present: true), FakeDependency("b", present: true)],
            notify: { if !$0.text.isEmpty { notices($0.text) } })
        #expect(fetched.isEmpty)
        #expect(notices.all.isEmpty)
    }

    /// A dependency the run cannot have fails the run before any download.
    @Test func resolverFailsBeforeAnyFetch() async {
        let recorder = LineRecorder()
        let notices = LineRecorder()
        await #expect(throws: FakeDependency.Unavailable.self) {
            try await resolveDependencies([
                FakeDependency("model", present: false, record: recorder.callAsFunction),
                FakeDependency("translation", present: nil, record: recorder.callAsFunction),
            ], notify: { if !$0.text.isEmpty { notices($0.text) } })
        }
        #expect(recorder.all == ["check model", "check translation"])
        #expect(notices.all.isEmpty)
    }

    /// A network failure names the dependency and asks for one online run. Any other
    /// failure is reported as it is.
    @Test func resolverNamesTheDependencyThatIsUnreachable() async {
        do {
            try await resolveDependencies(
                [FakeDependency("Parakeet TDT v3", present: false, fetchError: URLError(.notConnectedToInternet))],
                notify: { _ in })
            Issue.record("the fetch did not fail")
        } catch AppError.dependencyUnreachable(let name, _) {
            #expect(name == "Parakeet TDT v3")
        } catch {
            Issue.record("expected dependencyUnreachable, got \(error)")
        }
        await #expect(throws: FakeDependency.Unavailable.self) {
            try await resolveDependencies(
                [FakeDependency("x", present: false, fetchError: FakeDependency.Unavailable())],
                notify: { _ in })
        }
    }

    /// Two components that need the same dependency get it checked and fetched once.
    @Test func resolverFetchesASharedDependencyOnce() async throws {
        let recorder = LineRecorder()
        let shared = FakeDependency("Silero VAD", present: false, record: recorder.callAsFunction)
        try await resolveDependencies([shared, shared], notify: { _ in })
        #expect(recorder.all == ["check Silero VAD", "fetch Silero VAD"])
    }

    @Test func spokenListJoinsNames() {
        #expect(spokenList([]) == "")
        #expect(spokenList(["a"]) == "a")
        #expect(spokenList(["a", "b"]) == "a and b")
        #expect(spokenList(["a", "b", "c"]) == "a, b and c")
    }

    /// The input format is mono Float32 at the rate both components take, and two
    /// different rates are an error rather than a silent resample.
    @Test func utteranceEngineInputFormatNeedsOneRate() async throws {
        let format = try await FakeUtteranceEngine(log: CallLog()).inputFormat()
        #expect(format.sampleRate == 16000)
        #expect(format.channelCount == 1)
        #expect(format.commonFormat == .pcmFormatFloat32)

        await #expect(throws: AppError.self) {
            try await FakeUtteranceEngine(log: CallLog(), segmenterRate: 8000).inputFormat()
        }
    }

    /// The session cuts with the segmenter and recognizes with the recognizer.
    @Test func utteranceEngineSessionRunsBothComponents() async throws {
        let engine = FakeUtteranceEngine(log: CallLog())
        let input = PCMInput(capacity: nil)
        await input.send(try chunk(frames: 8000))
        await input.send(try chunk(frames: 8000))
        await input.finish()

        var texts: [String] = []
        var ready = 0
        for try await event in engine.transcribe(channel: .file, input: input) {
            switch event {
            case .ready: ready += 1
            case .volatile: Issue.record("an utterance engine gives no volatile text")
            case .finalized(let segment): texts.append(segment.text)
            case .speech: break
            }
        }
        #expect(ready == 1)
        #expect(texts == ["16000 samples"])
    }

    /// The session reports each utterance's start and end before its segment, and a
    /// start decided with a forced cut after the end it decided.
    @Test func speechBoundariesComeBeforeTheirSegments() async throws {
        var settings = UtteranceSegmenter.Settings()
        settings.sampleRate = 100
        settings.frameSize = 10
        settings.preRollSeconds = 0
        settings.postRollSeconds = 0
        settings.maxUtteranceSeconds = 1
        settings.cutLookbackSeconds = 0
        settings.minSilenceSeconds = 0.2
        settings.minSilenceFloorSeconds = 0.2
        // 1.5 s of speech, then silence: a forced cut at 1 s and a silence cut.
        let script: [Double] = Array(repeating: 1, count: 15) + Array(repeating: 0, count: 5)
        final class Index: @unchecked Sendable { var next = 0 }
        let index = Index()
        let segmenter = DetectorSegmenter(settings: settings) { _ in
            defer { index.next += 1 }
            return index.next < script.count ? script[index.next] : 0
        }
        let input = PCMInput(capacity: nil)
        await input.send(try chunk(frames: 200, rate: 100))
        await input.finish()
        let (stream, continuation) = AsyncThrowingStream<EngineEvent, Error>.makeStream()
        try await runUtteranceSession(input: input, events: continuation, segmenter: segmenter, recognize: { utterance in
            RecognizedUtterance(text: "\(utterance.startSample)", tokens: [])
        })
        continuation.finish()
        var kinds: [String] = []
        for try await event in stream {
            switch event {
            case .ready: kinds.append("ready")
            case .speech(.started(let start)): kinds.append("start \(start)")
            case .speech(.ended(let start, let end, let cut)): kinds.append("end \(start)-\(end) \(cut)")
            case .finalized(let segment): kinds.append("text \(segment.text)")
            case .volatile: kinds.append("volatile")
            }
        }
        #expect(kinds == [
            "ready", "start 0.0", "end 0.0-1.0 maxLength", "text 0", "start 1.0", "end 1.0-1.5 silence", "text 100",
        ])
    }

    /// A pre-roll as long as the limit makes the segmenter open and force-cut an
    /// utterance in one frame. Its start still comes before its end.
    @Test func aLongPreRollKeepsEachStartBeforeItsEnd() async throws {
        var settings = UtteranceSegmenter.Settings()
        settings.sampleRate = 100
        settings.frameSize = 10
        settings.preRollSeconds = 2
        settings.postRollSeconds = 0
        settings.maxUtteranceSeconds = 1
        settings.cutLookbackSeconds = 0
        settings.minSilenceSeconds = 0.2
        settings.minSilenceFloorSeconds = 0.2
        // 3 s of silence fills the pre-roll, then 1.5 s of speech and silence.
        let script: [Double] = Array(repeating: 0, count: 30) + Array(repeating: 1, count: 15) + Array(repeating: 0, count: 5)
        final class Index: @unchecked Sendable { var next = 0 }
        let index = Index()
        let segmenter = DetectorSegmenter(settings: settings) { _ in
            defer { index.next += 1 }
            return index.next < script.count ? script[index.next] : 0
        }
        let input = PCMInput(capacity: nil)
        await input.send(try chunk(frames: 500, rate: 100))
        await input.finish()
        let (stream, continuation) = AsyncThrowingStream<EngineEvent, Error>.makeStream()
        try await runUtteranceSession(input: input, events: continuation, segmenter: segmenter, recognize: { _ in
            RecognizedUtterance(text: "", tokens: [])
        })
        continuation.finish()
        var boundaries: [(started: Bool, start: Double)] = []
        for try await event in stream {
            switch event {
            case .speech(.started(let start)): boundaries.append((true, start))
            case .speech(.ended(let start, _, _)): boundaries.append((false, start))
            default: break
            }
        }
        #expect(boundaries.count >= 4)
        #expect(boundaries.map(\.started) == Array([true, false].repeated(boundaries.count / 2)))
        for pair in stride(from: 0, to: boundaries.count - 1, by: 2) {
            #expect(boundaries[pair].start == boundaries[pair + 1].start)
        }
    }

    /// Both presets are utterance engines made of the Silero segmenter, and their
    /// recognizers set the endpointing limit.
    @Test func presetsComposeTheSileroSegmenter() throws {
        let parakeet = ParakeetEngine(hint: nil, options: defaultEngineOptions(.parakeet))
        #expect(parakeet.segmenter.sampleRate == parakeet.recognizer.sampleRate)
        #expect(try sileroSettings(parakeet.segmenter).frameSize == SileroWindowModel.windowSize)

        let whisper = try WhisperKitEngine(source: nil, options: defaultEngineOptions(.whisperkit))
        #expect(whisper.segmenter.sampleRate == whisper.recognizer.sampleRate)

        let limit = { (schema: [EngineOptionSpec]) -> Double? in
            guard case .double(_, let range)? = schema.first(where: { $0.key == "max-utterance" })?.kind else { return nil }
            return range.upperBound
        }
        #expect(limit(ParakeetEngine.optionSchema) == ParakeetRecognizer.maxUtteranceSeconds)
        #expect(limit(WhisperKitEngine.optionSchema) == WhisperKitRecognizer.maxUtteranceSeconds)
    }

    // MARK: Analyzers

    /// Analyzers see every scored window in order, with its start on the input timeline,
    /// its probability and its samples, the short last window included. They change no
    /// cut.
    @Test func analyzersSeeEveryWindowAndChangeNoCut() async throws {
        let probabilities: [Double] = [0, 0.9, 0.9, 0.9, 0.1, 0.1, 0.9, 0.9]
        func script() -> UtteranceSegmenter.Detect {
            var index = 0
            return { _ in
                defer { index += 1 }
                return index < probabilities.count ? probabilities[index] : 0
            }
        }
        let samples = [Float](repeating: 0.5, count: 512 * 7 + 100)
        let settings = UtteranceSegmenter.Settings()

        var plain = DetectorSegmenter(settings: settings, detect: script())
        let analyzer = RecordingAnalyzer()
        var analyzed = DetectorSegmenter(settings: settings, analyzers: [analyzer], detect: script())

        var withoutAnalyzer: [Utterance] = []
        var withAnalyzer: [Utterance] = []
        for part in stride(from: 0, to: samples.count, by: 700) {
            let piece = Array(samples[part..<min(part + 700, samples.count)])
            withoutAnalyzer += try await plain.append(piece)
            withAnalyzer += try await analyzed.append(piece)
        }
        withoutAnalyzer += try await plain.finish()
        withAnalyzer += try await analyzed.finish()

        #expect(withAnalyzer.map(\.startSample) == withoutAnalyzer.map(\.startSample))
        #expect(withAnalyzer.map(\.endSample) == withoutAnalyzer.map(\.endSample))
        #expect(withAnalyzer.map(\.cut) == withoutAnalyzer.map(\.cut))
        #expect(!withAnalyzer.isEmpty)

        #expect(analyzer.windows.count == 8)
        #expect(analyzer.windows.map(\.speechProbability) == probabilities)
        for (index, window) in analyzer.windows.enumerated() {
            #expect(abs(window.start - Double(index * 512) / 16000) < 1e-9)
        }
        #expect(analyzer.windows.dropLast().allSatisfy { $0.samples.count == 512 })
        #expect(analyzer.windows.last?.samples.count == 100)
    }

    // MARK: Loading

    /// Racing callers share one load and its result.
    @Test func loadOnceLoadsOnce() async throws {
        let log = CallLog()
        let once = LoadOnce<Int> {
            await log.record("load")
            try await Task.sleep(for: .milliseconds(20))
            return 42
        }
        let values = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 { group.addTask { try await once.value() } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(values == [Int](repeating: 42, count: 8))
        #expect(await log.calls == ["load"])
    }

    // MARK: Sinks

    /// Sinks get the chunks in commit order, which a late translation holds back, with
    /// the translation and the same JSONL record as stdout.
    @Test func sinksGetChunksInCommitOrder() async throws {
        let sink = RecordingSink(needsRecord: true)
        let pipe = Pipe()
        let renderer = StreamRenderer(
            mode: .jsonl,
            engineName: "test-engine",
            sourceLang: "en-US",
            targetLang: "ja-JP",
            translationEnabled: true,
            out: pipe.fileHandleForWriting,
            sinks: [sink]
        )
        await renderer.handle(.finalized(channel: .mic, seq: 0, source: "first", timing: timing, confidence: nil))
        await renderer.handle(.finalized(channel: .speaker, seq: 1, source: "second", timing: timing, confidence: nil))
        await renderer.handle(.translated(seq: 1, target: "二"))
        #expect(sink.committed.isEmpty)
        await renderer.handle(.translated(seq: 0, target: "一"))
        await renderer.flush()
        try pipe.fileHandleForWriting.close()
        let stdout = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init)

        #expect(sink.committed.map(\.seq) == [0, 1])
        #expect(sink.committed.map(\.channel) == [.mic, .speaker])
        #expect(sink.committed.map(\.target) == ["一", "二"])
        #expect(sink.committed.compactMap(\.record) == stdout)
    }

    /// In TTY mode a chunk is serialized only for a sink that reads the record.
    @Test func recordOnlyForSinksThatReadIt() async throws {
        let sink = RecordingSink(needsRecord: false)
        let pipe = Pipe()
        let renderer = StreamRenderer(
            mode: .tty,
            engineName: "test-engine",
            sourceLang: "en-US",
            targetLang: "",
            translationEnabled: false,
            out: pipe.fileHandleForWriting,
            sinks: [sink]
        )
        await renderer.handle(.finalized(channel: .mic, seq: 0, source: "only", timing: timing, confidence: nil))
        await renderer.flush()
        try pipe.fileHandleForWriting.close()

        #expect(sink.committed.map(\.source) == ["only"])
        #expect(sink.committed.first?.record == nil)
        #expect(sink.committed.first?.target == nil)
    }

    /// The summary sink feeds every committed chunk to the summarizer, and its flush
    /// waits for them.
    @Test func summarizerSinkFeedsTheSummarizer() async {
        let summarizer = Summarizer(summaryOut: nil, customPrompt: nil)
        let sink = SummarizerSink(summarizer: summarizer)
        for seq in 0..<3 {
            sink.commit(CommittedChunk(seq: seq, channel: .mic, timestamp: Date(), source: "line \(seq)", target: nil, record: nil))
        }
        await sink.flush()
        #expect(await summarizer.utteranceCount == 3)
    }

    /// The summary reads a translation only when it adds something.
    @Test func summaryTextKeepsADifferentTranslation() {
        #expect(summaryText(source: "hello", target: "こんにちは") == "hello (こんにちは)")
        #expect(summaryText(source: "hello", target: "hello") == "hello")
        #expect(summaryText(source: "hello", target: "") == "hello")
        #expect(summaryText(source: "hello", target: nil) == "hello")
    }
}

private extension Array {
    func repeated(_ count: Int) -> [Element] { (0..<count).flatMap { _ in self } }
}
