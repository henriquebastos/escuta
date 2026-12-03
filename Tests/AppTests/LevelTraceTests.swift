@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import App

/// Lines written from several tasks, in order.
private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// Every window an input analyzer saw.
private final class CollectingInputAnalyzer: InputAnalyzer {
    var windows: [InputWindow] = []
    func analyze(_ window: InputWindow) { windows.append(window) }
}

/// The `ESCUTA_TRACE_VAD` fields of every window a segmenter scored, as `VADTraceAnalyzer`
/// formats them.
private final class CollectingVADFields: WindowAnalyzer, @unchecked Sendable {
    private let lock = NSLock()
    private var fields: [String] = []
    func analyze(_ window: AnalyzedWindow) {
        let line = vadTraceFields(start: window.start, probability: window.speechProbability, frame: window.samples)
        lock.withLock { fields.append(line) }
    }
    var all: [String] { lock.withLock { fields } }
}

/// Every sample the engine session received.
private final class ReceivedSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var capacity: Int?? = nil
    func append(_ buffer: AVAudioPCMBuffer) {
        let values = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        lock.withLock { samples += values }
    }
    func recordCapacity(_ value: Int?) { lock.withLock { capacity = value } }
    var all: [Float] { lock.withLock { samples } }
    var inputCapacity: Int?? { lock.withLock { capacity } }
}

/// How many times a fake capture opened, and the host time of the first one.
private final class OpenCount: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = 0
    private var firstStart = 0.0
    func open(start: Double) -> (index: Int, firstStart: Double) {
        lock.withLock {
            if opened == 0 { firstStart = start }
            opened += 1
            return (opened - 1, firstStart)
        }
    }
    var count: Int { lock.withLock { opened } }
}

/// Engine that keeps every sample it is fed and yields nothing else.
private struct KeepingEngine: TranscriptionEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let name = "fake"
    let received = ReceivedSamples()

    func prepare() async throws {}
    func inputFormat() async throws -> AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)! }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        let received = received
        return AsyncThrowingStream { events in
            let session = Task {
                received.recordCapacity(input.capacity)
                events.yield(.ready)
                for await chunk in input { received.append(chunk.buffer) }
                events.finish()
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

/// Utterance engine whose segmenter is the real `DetectorSegmenter` with a scripted
/// detector, and whose window analyzer collects the `ESCUTA_TRACE_VAD` fields.
private struct VADFieldsEngine: TranscriptionEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let name = "parakeet"
    let vadFields = CollectingVADFields()

    func prepare() async throws {}
    func inputFormat() async throws -> AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)! }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        let vadFields = vadFields
        return AsyncThrowingStream { events in
            let session = Task {
                var frame = 0
                do {
                    try await runUtteranceSession(
                        input: input,
                        events: events,
                        segmenter: DetectorSegmenter(analyzers: [vadFields]) { _ in
                            defer { frame += 1 }
                            return frame % 40 < 20 ? 0.9 : 0.1
                        },
                        recognize: { _ in RecognizedUtterance(text: "", tokens: []) }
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

private actor NullRenderer: Renderer {
    func handle(_ event: RenderEvent) async {}
    func flush() async {}
}

/// A 440 Hz tone whose amplitude rises over the file, so that every window has its own
/// level.
private func toneSample(_ i: Int, of frames: Int) -> Float {
    (0.05 + 0.6 * Float(i) / Float(frames)) * sin(2 * .pi * 440 * Float(i) / 16000)
}

/// Write `frames` of `toneSample` as 32-bit float 16 kHz mono WAV into a fresh temp dir.
private func makeWAV(frames: Int) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("escuta-level-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("input.wav")
    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames { buffer.floatChannelData![0][i] = toneSample(i, of: frames) }
    do {
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
    return url
}

private func makePipeline(engine: some TranscriptionEngine, inputURL: URL?, levels: Lines?, renderer: any Renderer = NullRenderer()) -> Pipeline {
    var pipeline = Pipeline(
        engine: engine,
        sourceLocales: [Locale(identifier: "en-US")],
        targetLocales: nil,
        renderer: renderer,
        enableMic: inputURL == nil,
        enableSpeaker: false,
        voiceProcessing: false,
        micDeviceID: nil,
        speakerDeviceUID: nil,
        inputURL: inputURL
    )
    pipeline.events = { _ in }
    if let levels {
        pipeline.levelTrace = { levels.append($0.text) }
    } else {
        pipeline.levelTrace = nil
    }
    // A drain ends when the channels end, never because a slow machine reached its timeout.
    pipeline.drainClock = ManualClock()
    return pipeline
}

private func runFile(engine: some TranscriptionEngine, frames: Int, levels: Lines?, renderer: any Renderer = NullRenderer()) async throws {
    let url = try makeWAV(frames: frames)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try await makePipeline(engine: engine, inputURL: url, levels: levels, renderer: renderer).run()
}

/// The value of `key=` in a trace line.
private func field(_ key: String, in line: String) -> String? {
    line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
}

private func floatBuffer(_ samples: [Float], sampleRate: Double = 16000) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(samples.count, 1)))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    for (i, value) in samples.enumerated() { buffer.floatChannelData![0][i] = value }
    return buffer
}

/// The `ESCUTA_TRACE_LEVEL` line a window of `samples` starting at `start` must give.
private func expectedLine(engine: String, channel: String, start: Double, samples: some Collection<Float>) -> String {
    "escuta trace level: engine=\(engine) channel=\(channel) " + levelTraceFields(start: start, frame: Array(samples))
}

@Suite("Level of the engine input (ESCUTA_TRACE_LEVEL)")
struct LevelTraceTests {
    @Test func levelFieldsAreTheVADFieldsWithoutTheProbability() {
        let frames: [[Float]] = [
            [], [0.3, 0.4], [Float](repeating: 1, count: 512), [Float](repeating: 0, count: 512),
            (0..<512).map { 0.25 * sin(Float($0) / 7) },
        ]
        for frame in frames {
            let level = levelTraceFields(start: 1.024, frame: frame)
            let vad = vadTraceFields(start: 1.024, probability: 0.5, frame: frame)
            #expect(field("rms", in: level) == field("rms", in: vad))
            #expect(field("start", in: level) == field("start", in: vad))
        }
        #expect(levelTraceFields(start: 1.024, frame: [0.3, 0.4]) == "start=1.024 rms=0.35355")
    }

    /// Windows are 512 samples at 16 kHz whatever the buffer sizes, start on the input
    /// timeline, and a partial last window is analyzed at the end.
    @Test func framesBy32msAt16kAndKeepsThePartialLastWindow() {
        let samples = (0..<4042).map { Float($0) / 4042 }
        let analyzer = CollectingInputAnalyzer()
        let analysis = InputAnalysis(sampleRate: 16000, analyzers: [analyzer])
        var offset = 0
        for size in [1000, 37, 3000, 5] {
            analysis.record(floatBuffer(Array(samples[offset..<(offset + size)])))
            offset += size
        }
        #expect(analyzer.windows.count == 7)
        analysis.finish()

        #expect(analysis.windowFrames == 512)
        let starts: [Double] = (0..<8).map { Double($0 * 512) / 16000 }
        #expect(analyzer.windows.map(\.start) == starts)
        #expect(analyzer.windows.map(\.samples.count) == [512, 512, 512, 512, 512, 512, 512, 458])
        #expect(analyzer.windows.flatMap(\.samples) == samples)
    }

    @Test func noExtraWindowWhenTheInputEndsOnAWindow() {
        let analyzer = CollectingInputAnalyzer()
        let analysis = InputAnalysis(sampleRate: 16000, analyzers: [analyzer])
        analysis.record(floatBuffer([Float](repeating: 0.1, count: 1024)))
        analysis.finish()
        #expect(analyzer.windows.count == 2)
    }

    /// The window is 32 ms at the engine input rate, and its start counts samples, so a
    /// rate where 32 ms is not whole samples does not drift.
    @Test(arguments: [(48000.0, 1536), (44100.0, 1411), (24000.0, 768)])
    func framesByDurationAtOtherRates(rate: Double, frames: Int) {
        let analyzer = CollectingInputAnalyzer()
        let analysis = InputAnalysis(sampleRate: rate, analyzers: [analyzer])
        analysis.record(floatBuffer([Float](repeating: 0.1, count: frames * 100), sampleRate: rate))
        #expect(analysis.windowFrames == frames)
        #expect(analyzer.windows.count == 100)
        #expect(analyzer.windows.last?.start == Double(99 * frames) / rate)
    }

    /// Integer engine input, such as the s16le of an external engine, is scaled to -1
    /// to 1, so its rms compares with a Float engine's.
    @Test func integerInputIsScaled() {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4)!
        buffer.frameLength = 4
        for (i, value) in [Int16(16384), -16384, .min, 0].enumerated() { buffer.int16ChannelData![0][i] = value }
        let analyzer = CollectingInputAnalyzer()
        let analysis = InputAnalysis(sampleRate: 16000, analyzers: [analyzer])
        analysis.record(buffer)
        analysis.finish()
        #expect(analyzer.windows.first?.samples == [0.5, -0.5, -1, 0])

        let format32 = AVAudioFormat(commonFormat: .pcmFormatInt32, sampleRate: 16000, channels: 1, interleaved: true)!
        let buffer32 = AVAudioPCMBuffer(pcmFormat: format32, frameCapacity: 1)!
        buffer32.frameLength = 1
        buffer32.int32ChannelData![0][0] = 1 << 30
        let analyzer32 = CollectingInputAnalyzer()
        let analysis32 = InputAnalysis(sampleRate: 16000, analyzers: [analyzer32])
        analysis32.record(buffer32)
        analysis32.finish()
        #expect(analyzer32.windows.first?.samples == [0.5])
    }

    /// A format the analysis cannot read counts as silence, so its windows keep their
    /// place on the timeline.
    @Test func unreadableFormatCountsAsSilence() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat64, sampleRate: 16000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 600)!
        buffer.frameLength = 600
        let analyzer = CollectingInputAnalyzer()
        let analysis = InputAnalysis(sampleRate: 16000, analyzers: [analyzer])
        analysis.record(buffer)
        analysis.record(floatBuffer([Float](repeating: 0.5, count: 600)))
        analysis.finish()

        #expect(analyzer.windows.map(\.start) == [0, 0.032, 0.064])
        #expect(analyzer.windows.flatMap(\.samples) == [Float](repeating: 0, count: 600) + [Float](repeating: 0.5, count: 600))
    }

    /// Interleaved input with two channels gives channel 0, sample by sample.
    @Test func interleavedInputGivesChannelZero() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 2, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 600)!
        buffer.frameLength = 600
        #expect(buffer.stride == 2)
        let data = buffer.floatChannelData![0]
        for frame in 0..<600 {
            data[frame * 2] = Float(frame) / 1000
            data[frame * 2 + 1] = -1
        }
        let analyzer = CollectingInputAnalyzer()
        let analysis = InputAnalysis(sampleRate: 16000, analyzers: [analyzer])
        analysis.record(buffer)
        analysis.finish()

        #expect(analyzer.windows.map(\.samples.count) == [512, 88])
        let samples: [Float] = (0..<600).map { Float($0) / 1000 }
        #expect(analyzer.windows.flatMap(\.samples) == samples)
    }

    /// In file mode every window of the engine input gets one line, in order, with the
    /// rms of exactly the samples the engine received, and the engine input keeps its
    /// bound of 8.
    @Test func fileModeWritesTheLevelOfWhatTheEngineReceived() async throws {
        let engine = KeepingEngine()
        let levels = Lines()
        let frames = 16000 * 2 + 100
        try await runFile(engine: engine, frames: frames, levels: levels)

        let received = engine.received.all
        #expect(received.count == frames)
        let expected = stride(from: 0, to: received.count, by: 512).map { first in
            expectedLine(engine: "fake", channel: "file", start: Double(first) / 16000,
                         samples: received[first..<min(first + 512, received.count)])
        }
        #expect(levels.all == expected)
        #expect(levels.all.count == 63)
        #expect(engine.received.inputCapacity == .some(8))
    }

    /// With the level off, a channel builds no input analysis, so nothing is framed.
    @Test func noAnalysisWhenTheLevelIsOff() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let url = URL(fileURLWithPath: "/dev/null")
        let off = makePipeline(engine: KeepingEngine(), inputURL: url, levels: nil)
        #expect(off.inputAnalysisFactory(channel: .file)(format) == nil)
        let on = makePipeline(engine: KeepingEngine(), inputURL: url, levels: Lines())
        #expect(on.inputAnalysisFactory(channel: .file)(format)?.windowFrames == 512)
    }

    /// At 16 kHz the level line and the `ESCUTA_TRACE_VAD` line of the real segmenter give
    /// the same start and rms for every window, the partial last one included.
    @Test func levelEqualsTheVADTraceRMSAt16k() async throws {
        let engine = VADFieldsEngine()
        let levels = Lines()
        try await runFile(engine: engine, frames: 16000 * 3 + 300, levels: levels)

        let vad = engine.vadFields.all
        let level = levels.all
        #expect(vad.count == 95)
        #expect(level.count == vad.count)
        for (levelLine, vadLine) in zip(level, vad) {
            #expect(field("start", in: levelLine) == field("start", in: vadLine))
            #expect(field("rms", in: levelLine) == field("rms", in: vadLine))
        }
        #expect(Set(level.compactMap { field("rms", in: $0) }).count > 80)
        #expect(level.allSatisfy { $0.hasPrefix("escuta trace level: engine=parakeet channel=file start=") })
    }

    /// Live, the level covers the silence the pipeline pads from the session start, then
    /// the captured audio, and stays on the engine input timeline.
    @Test func liveLevelIncludesThePaddingAndFollowsTheEngineInput() async throws {
        let engine = KeepingEngine()
        let levels = Lines()
        var live = makePipeline(engine: engine, inputURL: nil, levels: levels)
        let captureLead = 0.2
        live.openCapture = { _, _ in
            let (stream, continuation) = AsyncStream<TimedBuffer>.makeStream()
            let start = hostTimeNowSeconds() + captureLead
            for n in 0..<50 {
                let samples = (0..<160).map { Float(0.3) * sin(Float(n * 160 + $0 + 1) / 5) }
                continuation.yield(TimedBuffer(buffer: floatBuffer(samples), hostTime: start + Double(n * 160) / 16000))
            }
            return LiveCapture(stream: stream, stop: { continuation.finish() })
        }
        let pipeline = live

        let run = Task { try await pipeline.run() }
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.received.all.count < 50 * 160, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await pipeline.drain(timeout: .seconds(3)))
        try await run.value

        let received = engine.received.all
        let padding = received.prefix { $0 == 0 }.count
        #expect(padding >= Int(captureLead * 16000))
        #expect(received.count == padding + 50 * 160)
        let expected = stride(from: 0, to: received.count, by: 512).map { first in
            expectedLine(engine: "fake", channel: "mic", start: Double(first) / 16000,
                         samples: received[first..<min(first + 512, received.count)])
        }
        #expect(levels.all == expected)
        #expect(field("rms", in: levels.all[0]) == "0.00000")
    }

    /// A device-follow rebind leaves a gap that the resampler bridges with silence. The
    /// level covers that silence too, so its lines stay the windows of the engine input.
    @Test func liveRebindGapIsInTheLevel() async throws {
        let engine = KeepingEngine()
        let levels = Lines()
        let opens = OpenCount()
        var live = makePipeline(engine: engine, inputURL: nil, levels: levels)
        let gap = 0.3
        live.openCapture = { _, onChange in
            let (stream, continuation) = AsyncStream<TimedBuffer>.makeStream()
            let (index, first) = opens.open(start: hostTimeNowSeconds() + 0.1)
            // The second capture starts `gap` after the first one's last sample.
            let start = index == 0 ? first : first + Double(20 * 160) / 16000 + gap
            for n in 0..<20 {
                let samples = (0..<160).map { Float(0.3) * sin(Float(index * 3200 + n * 160 + $0 + 1) / 5) }
                continuation.yield(TimedBuffer(buffer: floatBuffer(samples), hostTime: start + Double(n * 160) / 16000))
            }
            if index == 0 {
                Task {
                    try? await Task.sleep(for: .milliseconds(50))
                    onChange(.device)
                }
            }
            return LiveCapture(stream: stream, stop: { continuation.finish() })
        }
        let pipeline = live

        let run = Task { try await pipeline.run() }
        let deadline = ContinuousClock.now + .seconds(5)
        while opens.count < 2 || engine.received.all.filter({ $0 != 0 }).count < 40 * 160, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await pipeline.drain(timeout: .seconds(3)))
        try await run.value

        #expect(opens.count == 2)
        let received = engine.received.all
        let padding = received.prefix { $0 == 0 }.count
        let afterFirst = received.dropFirst(padding + 20 * 160)
        let bridged = afterFirst.prefix { $0 == 0 }.count
        #expect(abs(bridged - Int(gap * 16000)) <= 1)
        #expect(received.count == padding + 40 * 160 + bridged)
        let expected = stride(from: 0, to: received.count, by: 512).map { first in
            expectedLine(engine: "fake", channel: "mic", start: Double(first) / 16000,
                         samples: received[first..<min(first + 512, received.count)])
        }
        #expect(levels.all == expected)
    }

    /// An external engine gets s16le, and the level is computed on that input, scaled,
    /// with the external engine's name.
    @Test func externalEngineInFileMode() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-level-external-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake-engine").path
        try "#!/bin/sh\ncat > /dev/null\necho '{\"start\":0,\"end\":1,\"text\":\"done\"}'\n"
            .write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)

        let engine = ExternalEngine(command: script, language: "und", log: { _ in })
        try await engine.prepare()
        let levels = Lines()
        let frames = 16000 + 200
        try await runFile(engine: engine, frames: frames, levels: levels)

        let lines = levels.all
        #expect(lines.count == 32)
        #expect(lines.allSatisfy { $0.hasPrefix("escuta trace level: engine=external:fake-engine channel=file start=") })
        let starts: [String] = (0..<32).map { String(format: "%.3f", Double($0 * 512) / 16000) }
        #expect(lines.map { field("start", in: $0) } == starts)
        // Each window's rms against the Float tone it was converted from, within the
        // s16 quantization.
        for (index, line) in lines.enumerated() {
            let first = index * 512
            let tone = (first..<min(first + 512, frames)).map { toneSample($0, of: frames) }
            let rms = try #require(field("rms", in: line).flatMap(Double.init))
            #expect(abs(rms - Double(windowRMS(tone))) < 0.0005)
        }
    }
}
