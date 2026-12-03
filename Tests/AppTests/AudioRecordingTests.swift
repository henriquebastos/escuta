import ArgumentParser
@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import App

private let sampleRate = 16000.0
private let floatFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

/// A fresh scratch folder, removed by the caller.
private func scratchFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("escuta-record-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A tone that never touches zero, so the first sample after the silence padding is
/// the onset.
private func toneSample(_ i: Int) -> Float {
    0.1 + 0.08 * sin(2 * .pi * 440 * Float(i) / Float(sampleRate))
}

private func floatBuffer(_ samples: [Float]) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    for (i, value) in samples.enumerated() { buffer.floatChannelData![0][i] = value }
    return buffer
}

/// Write `seconds` of the tone as 16-bit 16 kHz mono WAV and return its samples.
private func makeToneWAV(at url: URL, seconds: Double) throws -> [Int16] {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
    ]
    let samples = (0..<Int(seconds * sampleRate)).map(toneSample)
    do {
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: floatBuffer(samples))
    }
    return samples.map(int16Sample)
}

/// A parsed 16-bit PCM WAV. Parsing fails unless the header sizes match the file.
private struct WAVContents {
    let channels: Int
    let sampleRate: Int
    let samples: [Int16]

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        func u32(_ at: Int) -> UInt32 { data[at..<at + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) } }
        func u16(_ at: Int) -> UInt16 { UInt16(data[at]) | UInt16(data[at + 1]) << 8 }
        try #require(data.count >= 44)
        try #require(String(decoding: data[0..<4], as: UTF8.self) == "RIFF")
        try #require(String(decoding: data[8..<16], as: UTF8.self) == "WAVEfmt ")
        try #require(String(decoding: data[36..<40], as: UTF8.self) == "data")
        try #require(Int(u32(4)) == data.count - 8)
        try #require(Int(u32(40)) == data.count - 44)
        try #require(u16(20) == 1 && u16(34) == 16)
        channels = Int(u16(22))
        sampleRate = Int(u32(24))
        try #require(Int(u32(28)) == sampleRate * channels * 2)
        samples = stride(from: 44, to: data.count, by: 2).map { Int16(bitPattern: u16($0)) }
        // AVAudioFile, which `--input` uses, reads it as the same number of frames.
        let file = try AVAudioFile(forReading: url)
        try #require(Int(file.length) == samples.count / channels)
    }
}

/// Every sample the engine session received, per channel.
private final class ReceivedSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [AudioChannel: [Float]] = [:]
    func append(_ channel: AudioChannel, _ buffer: AVAudioPCMBuffer) {
        let values = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        lock.withLock { samples[channel, default: []] += values }
    }
    func of(_ channel: AudioChannel) -> [Float] { lock.withLock { samples[channel] ?? [] } }
}

private struct EngineFailure: Error, Equatable {}

/// Keeps every sample it gets, and at the end of its input reports one segment from
/// the first to the last sample that is not silence, so its offsets follow the
/// samples on the engine input timeline.
private struct OnsetEngine: TranscriptionEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let name = "fake"
    var failsAfterSeconds: Double? = nil
    var prepareFailure: EngineFailure? = nil
    let received = ReceivedSamples()

    func prepare() async throws {
        if let prepareFailure { throw prepareFailure }
    }

    func inputFormat() async throws -> AVAudioFormat { floatFormat }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        let received = received
        let failsAfterSeconds = failsAfterSeconds
        return AsyncThrowingStream { events in
            let session = Task {
                events.yield(.ready)
                for await chunk in input {
                    received.append(channel, chunk.buffer)
                    if let failsAfterSeconds, Double(received.of(channel).count) / sampleRate >= failsAfterSeconds {
                        events.finish(throwing: EngineFailure())
                        return
                    }
                }
                let samples = received.of(channel)
                if let first = samples.firstIndex(where: { abs($0) > 1e-4 }),
                   let last = samples.lastIndex(where: { abs($0) > 1e-4 }) {
                    events.yield(.finalized(TranscriptSegment(
                        text: "tone",
                        start: Double(first) / sampleRate,
                        end: Double(last + 1) / sampleRate,
                        lang: nil,
                        confidence: nil
                    )))
                }
                events.finish()
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

/// A live capture that delivers `bursts` at once when opened. Each burst's first
/// sample has the host time of the open plus its offset, so the pipeline pads the
/// time before it and between bursts with silence.
private func burstCapture(_ bursts: [(offset: Double, samples: [Float])], openedAt: OpenTime? = nil) -> LiveCapture {
    let (stream, continuation) = AsyncStream<TimedBuffer>.makeStream()
    let opened = hostTimeNowSeconds()
    openedAt?.set(opened)
    for burst in bursts {
        for start in stride(from: 0, to: burst.samples.count, by: 160) {
            let slice = Array(burst.samples[start..<min(start + 160, burst.samples.count)])
            continuation.yield(TimedBuffer(buffer: floatBuffer(slice), hostTime: opened + burst.offset + Double(start) / sampleRate))
        }
    }
    return LiveCapture(stream: stream, stop: { continuation.finish() })
}

/// The host time a `burstCapture` opened at, which its burst offsets count from.
private final class OpenTime: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: Double?
    func set(_ value: Double) { lock.withLock { opened = value } }
    var value: Double? { lock.withLock { opened } }
}

private func pipeline(
    engine: OnsetEngine,
    renderer: any Renderer,
    inputURL: URL?,
    recording: AudioRecording?,
    speaker: Bool = false,
    progress: @escaping @Sendable (String) -> Void = { _ in },
    stderr: @escaping @Sendable (String) -> Void = { _ in }
) -> Pipeline {
    var pipeline = Pipeline(
        engine: engine,
        sourceLocales: [Locale(identifier: "en-US")],
        targetLocales: nil,
        renderer: renderer,
        enableMic: inputURL == nil,
        enableSpeaker: inputURL == nil && speaker,
        voiceProcessing: false,
        micDeviceID: nil,
        speakerDeviceUID: nil,
        inputURL: inputURL
    )
    pipeline.recordAudio = recording
    pipeline.events = { event in
        if !event.text.isEmpty { progress(event.text) }
        for line in event.stderr { if let text = line.rendered(gates: .none) { stderr(text) } }
    }
    // A drain ends when the channels end, never because a slow machine reached its timeout.
    pipeline.drainClock = ManualClock()
    return pipeline
}

/// A JSONL renderer into a pipe, and a reader for what it wrote.
private struct JSONLCapture {
    let pipe = Pipe()
    let renderer: StreamRenderer

    init() {
        renderer = StreamRenderer(
            mode: .jsonl,
            engineName: "fake",
            sourceLang: "en-US",
            targetLang: "",
            translationEnabled: false,
            showChannelLabel: false,
            out: pipe.fileHandleForWriting
        )
    }

    func audioRanges() -> [[Double]] {
        try? pipe.fileHandleForWriting.close()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            let audio = object?["audio"] as? [String: Double]
            return audio.flatMap { a in a["start"].flatMap { s in a["end"].map { [s, $0] } } }
        }
    }
}

/// The result of `task`, or nil when it has not finished within `seconds`, so a
/// regression that hangs fails its test instead of stalling the suite.
private func outcome(of task: Task<Void, Error>, within seconds: Double = 10) async -> Result<Void, Error>? {
    let deadline = ContinuousClock.now + .seconds(seconds)
    let box = OutcomeBox()
    let waiter = Task {
        do { try await task.value; box.set(.success(())) } catch { box.set(.failure(error)) }
    }
    while ContinuousClock.now < deadline, box.value == nil {
        try? await Task.sleep(for: .milliseconds(5))
    }
    waiter.cancel()
    return box.value
}

/// Drops every event, for runs whose output a test does not read.
private actor NullRenderer: Renderer {
    func handle(_ event: RenderEvent) async {}
    func flush() async {}
}

/// Lines a test collects from a pipeline's stderr notices.
private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) { lock.withLock { stored.append(line) } }
    var all: [String] { lock.withLock { stored } }
}

/// Poll `condition` until it holds or `seconds` pass.
private func waitUntil(seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

private final class OutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<Void, Error>?
    func set(_ value: Result<Void, Error>) { lock.withLock { stored = value } }
    var value: Result<Void, Error>? { lock.withLock { stored } }
}

@Suite("--record-audio")
struct AudioRecordingTests {
    /// In file mode the WAV holds the samples the engine got, which are those of a
    /// 16-bit input file. The run creates the missing folder and records no other
    /// channel.
    @Test func fileModeRecordsWhatTheEngineGot() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("input.wav")
        let original = try makeToneWAV(at: input, seconds: 2)
        let folder = scratch.appendingPathComponent("rec/nested", isDirectory: true)
        let recording = try #require(try AudioRecording.validate(folder.path, channels: [.file]))
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        let engine = OnsetEngine()
        let output = JSONLCapture()
        try await pipeline(engine: engine, renderer: output.renderer, inputURL: input, recording: recording).run()

        let wav = try WAVContents(url: folder.appendingPathComponent("file.wav"))
        #expect(wav.channels == 1 && wav.sampleRate == 16000)
        let got = engine.received.of(.file)
        #expect(got.count == original.count)
        #expect(wav.samples == got.map(int16Sample))
        #expect(wav.samples == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["file.wav"])
    }

    /// A live recording starts at the session start, with the silence the pipeline
    /// pads before the first captured sample and over a gap in the capture. So the
    /// engine finds the same offsets when `--input` replays the WAV.
    @Test func replayingTheRecordingGivesTheSameOffsets() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let recording = try #require(try AudioRecording.validate(scratch.path, channels: [.mic]))

        let first = (0..<8000).map(toneSample)
        let second = (0..<4800).map(toneSample)
        let liveEngine = OnsetEngine()
        let live = JSONLCapture()
        var livePipeline = pipeline(engine: liveEngine, renderer: live.renderer, inputURL: nil, recording: recording)
        let openedAt = OpenTime()
        livePipeline.openCapture = { _, _ in burstCapture([(0.3, first), (1.1, second)], openedAt: openedAt) }
        let runStarted = hostTimeNowSeconds()
        let run = Task { [livePipeline] in try await livePipeline.run() }
        let deadline = ContinuousClock.now + .seconds(10)
        while liveEngine.received.of(.mic).count < Int(1.1 * sampleRate) + second.count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await livePipeline.drain(timeout: .seconds(3)))
        guard case .success? = await outcome(of: run) else {
            Issue.record("the live run did not end after the drain")
            return
        }

        let wavURL = scratch.appendingPathComponent("mic.wav")
        let wav = try WAVContents(url: wavURL)
        let got = liveEngine.received.of(.mic)
        #expect(wav.samples == got.map(int16Sample))
        // The padding runs from sessionStart to the first sample, 0.3 s after the
        // capture opened. sessionStart is taken after run() starts and before the
        // capture opens, and a loaded machine can put time between the two.
        let padding = wav.samples.prefix { $0 == 0 }.count
        let opened = try #require(openedAt.value)
        let shortest = Int(0.3 * sampleRate) - 1
        let longest = Int(((opened - runStarted) + 0.3) * sampleRate) + 1
        #expect(padding >= shortest && padding <= longest, "padding \(padding) outside \(shortest)...\(longest)")
        let liveRanges = live.audioRanges()
        #expect(liveRanges.count == 1)

        let replay = JSONLCapture()
        try await pipeline(engine: OnsetEngine(), renderer: replay.renderer, inputURL: wavURL, recording: nil).run()
        #expect(replay.audioRanges() == liveRanges)
    }

    /// An engine that fails midway leaves a valid WAV that starts with what it got.
    @Test func failedEngineLeavesAValidWAV() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("input.wav")
        _ = try makeToneWAV(at: input, seconds: 3)
        let folder = scratch.appendingPathComponent("rec", isDirectory: true)
        let recording = try AudioRecording.validate(folder.path, channels: [.file])

        let engine = OnsetEngine(failsAfterSeconds: 0.5)
        let run = Task {
            try await pipeline(engine: engine, renderer: NullRenderer(), inputURL: input, recording: recording).run()
        }
        guard case .failure(let error)? = await outcome(of: run) else {
            Issue.record("the run did not fail")
            return
        }
        #expect(error as? EngineFailure == EngineFailure())
        let wav = try WAVContents(url: folder.appendingPathComponent("file.wav"))
        let got = engine.received.of(.file).map(int16Sample)
        #expect(wav.samples.count >= got.count)
        #expect(Array(wav.samples.prefix(got.count)) == got)
    }

    /// A run that never gets an engine input format fed the engine nothing, so it
    /// leaves no file.
    @Test func failedPrepareLeavesNoFile() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("input.wav")
        _ = try makeToneWAV(at: input, seconds: 0.5)
        let folder = scratch.appendingPathComponent("rec", isDirectory: true)
        let recording = try AudioRecording.validate(folder.path, channels: [.file])

        let engine = OnsetEngine(prepareFailure: EngineFailure())
        await #expect(throws: EngineFailure.self) {
            try await pipeline(engine: engine, renderer: NullRenderer(), inputURL: input, recording: recording).run()
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    /// The header holds the data size after every write, so the file is a valid WAV
    /// before it is closed, and a write after the close changes nothing.
    @Test func headerIsCompleteAfterEveryWrite() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("mic.wav")
        let recorder = try WAVRecorder(url: url, notice: { _ in })
        await recorder.begin(format: floatFormat)
        #expect(try WAVContents(url: url).samples.isEmpty)
        await recorder.write(PCMChunk(buffer: floatBuffer([0.5, -0.5])))
        #expect(try WAVContents(url: url).samples == [16384, -16384])
        await recorder.write(PCMChunk(buffer: floatBuffer([0.25])))
        #expect(try WAVContents(url: url).samples == [16384, -16384, 8192])
        await recorder.close()
        await recorder.write(PCMChunk(buffer: floatBuffer([0.25])))
        #expect(try WAVContents(url: url).samples == [16384, -16384, 8192])
    }

    /// A recorder closed before it knew the format leaves no empty, invalid file.
    @Test func closeBeforeBeginRemovesTheFile() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("mic.wav")
        let recorder = try WAVRecorder(url: url, notice: { _ in })
        #expect(FileManager.default.fileExists(atPath: url.path))
        await recorder.close()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// A file that appears after the check is not overwritten either.
    @Test func recorderNeverOverwrites() throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("mic.wav")
        try Data("keep".utf8).write(to: url)
        #expect(throws: (any Error).self) { _ = try WAVRecorder(url: url, notice: { _ in }) }
        do {
            _ = try WAVRecorder(url: url, notice: { _ in })
        } catch {
            #expect("\(error)".contains(url.path))
        }
        #expect(try Data(contentsOf: url) == Data("keep".utf8))
    }

    /// Floats scale by 32768 and clip at full scale, a non-finite value is silence, and
    /// 16-bit input passes through.
    @Test func samplesBecome16Bit() throws {
        let floats: [Float] = [1.0, -1.0, 2.0, -2.0, 0.5, .nan, .infinity]
        let expected: [Int16] = [32767, -32768, 32767, -32768, 16384, 0, 0]
        #expect(floats.map(int16Sample) == expected)
        let int16Format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: int16Format, frameCapacity: 3))
        buffer.frameLength = 3
        for (i, value) in [Int16(-3), 0, 12345].enumerated() { buffer.int16ChannelData![0][i] = value }
        let bytes = int16Samples(buffer, channels: 1)
        #expect(bytes == [0xFD, 0xFF, 0x00, 0x00, 0x39, 0x30])
    }

    /// A wrong `--input` path fails before the header, so it leaves no file that would
    /// block the corrected run.
    @Test func missingInputLeavesNoFile() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = scratch.appendingPathComponent("rec", isDirectory: true)
        let recording = try AudioRecording.validate(folder.path, channels: [.file])
        let missing = scratch.appendingPathComponent("missing.wav")
        await #expect(throws: AppError.self) {
            try await pipeline(engine: OnsetEngine(), renderer: NullRenderer(), inputURL: missing, recording: recording).run()
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    /// At the size limit the recording stops with one notice and keeps what it has,
    /// and the engine still gets every sample.
    @Test func sizeLimitStopsTheRecordingButNotTheRun() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("input.wav")
        let original = try makeToneWAV(at: input, seconds: 2)
        let folder = scratch.appendingPathComponent("rec", isDirectory: true)
        var recording = try #require(try AudioRecording.validate(folder.path, channels: [.file]))
        recording.maxDataBytes = 8000 * 2

        let engine = OnsetEngine()
        let output = JSONLCapture()
        let notices = Lines()
        try await pipeline(engine: engine, renderer: output.renderer, inputURL: input, recording: recording, stderr: { notices.append($0) }).run()

        #expect(engine.received.of(.file).count == original.count)
        #expect(output.audioRanges().count == 1)
        let wav = try WAVContents(url: folder.appendingPathComponent("file.wav"))
        #expect(!wav.samples.isEmpty && wav.samples.count <= 8000)
        #expect(wav.samples == Array(original.prefix(wav.samples.count)))
        let path = folder.appendingPathComponent("file.wav").path
        #expect(notices.all == [
            "escuta: warning: The recording \(path) reached the 4 GB limit of a WAV file and stopped. The transcription goes on. [recording-stopped]",
        ])
    }

    /// A live run with both channels writes one file per channel, each with the
    /// samples of its own engine session.
    @Test func liveRunRecordsEachChannel() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let recording = try AudioRecording.validate(scratch.path, channels: [.mic, .speaker])

        let engine = OnsetEngine()
        var live = pipeline(engine: engine, renderer: NullRenderer(), inputURL: nil, recording: recording, speaker: true)
        live.openCapture = { channel, _ in
            channel == .mic
                ? burstCapture([(0.1, (0..<3200).map(toneSample))])
                : burstCapture([(0.4, (0..<1600).map { -toneSample($0) })])
        }
        let run = Task { [live] in try await live.run() }
        #expect(await waitUntil { engine.received.of(.mic).count >= 4800 && engine.received.of(.speaker).count >= 8000 })
        #expect(await live.drain(timeout: .seconds(3)))
        guard case .success? = await outcome(of: run) else {
            Issue.record("the live run did not end after the drain")
            return
        }
        for channel in [AudioChannel.mic, .speaker] {
            let wav = try WAVContents(url: scratch.appendingPathComponent("\(channel.rawValue).wav"))
            #expect(wav.samples == engine.received.of(channel).map(int16Sample))
        }
        let mic = try WAVContents(url: scratch.appendingPathComponent("mic.wav")).samples
        let speaker = try WAVContents(url: scratch.appendingPathComponent("speaker.wav")).samples
        #expect(mic.contains { $0 > 0 } && !mic.contains { $0 < 0 })
        #expect(speaker.contains { $0 < 0 } && !speaker.contains { $0 > 0 })
    }

    /// Ctrl-C can exit before a live channel ends, so `cancel()` closes the files.
    @Test func cancelClosesTheRecordings() async throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let recording = try AudioRecording.validate(scratch.path, channels: [.mic])

        let engine = OnsetEngine()
        var live = pipeline(engine: engine, renderer: NullRenderer(), inputURL: nil, recording: recording)
        live.openCapture = { _, _ in burstCapture([(0, (0..<1600).map(toneSample))]) }
        let run = Task { [live] in try await live.run() }
        #expect(await waitUntil { engine.received.of(.mic).count >= 1600 })
        #expect(await live.recorders.openCount() == 1)
        await live.cancel()
        #expect(await live.recorders.openCount() == 0)
        run.cancel()
        _ = await outcome(of: run)
        #expect(try WAVContents(url: scratch.appendingPathComponent("mic.wav")).samples.count >= 1600)
    }

    /// A link to nothing is still a file of that name, and opening it would follow it.
    @Test func danglingLinkIsRejected() throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let link = scratch.appendingPathComponent("file.wav")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: scratch.appendingPathComponent("nowhere.wav").path)
        do {
            _ = try AudioRecording.validate(scratch.path, channels: [.file])
            Issue.record("a dangling file.wav link was accepted")
        } catch let error as ValidationError {
            #expect(error.message.contains(link.path))
        }
    }

    @Test func existingTargetIsRejectedByName() throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let speaker = scratch.appendingPathComponent("speaker.wav")
        try Data().write(to: speaker)
        do {
            _ = try AudioRecording.validate(scratch.path, channels: [.mic, .speaker])
            Issue.record("an existing speaker.wav was accepted")
        } catch let error as ValidationError {
            #expect(error.message.contains(speaker.path))
        }
        // Only the channels of the run count.
        #expect(try AudioRecording.validate(scratch.path, channels: [.mic])?.urls == [scratch.appendingPathComponent("mic.wav")])
    }

    @Test func folderThatIsAFileIsRejected() throws {
        let scratch = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = scratch.appendingPathComponent("notes.txt")
        try Data().write(to: file)
        #expect(throws: ValidationError.self) { _ = try AudioRecording.validate(file.path, channels: [.file]) }
        #expect(throws: ValidationError.self) { _ = try AudioRecording.validate("", channels: [.file]) }
        #expect(try AudioRecording.validate(nil, channels: [.file]) == nil)
    }

    @Test func bannerNamesTheFiles() throws {
        let recording = AudioRecording(directory: URL(fileURLWithPath: "/tmp/rec", isDirectory: true), channels: [.mic, .speaker])
        #expect(recording.bannerLine == "recording the engine input to /tmp/rec/mic.wav, /tmp/rec/speaker.wav")
    }
}
