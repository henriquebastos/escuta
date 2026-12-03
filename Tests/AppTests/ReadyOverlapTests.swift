@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import App

/// Startup events in the order they happened, from the engine, the fake captures and
/// the pipeline's trace lines.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) { lock.withLock { events.append(event) } }
    var all: [String] { lock.withLock { events } }

    func index(of event: String) -> Int? { all.firstIndex(of: event) }
    func index(withPrefix prefix: String) -> Int? { all.firstIndex { $0.hasPrefix(prefix) } }
    func contains(prefix: String) -> Bool { index(withPrefix: prefix) != nil }
}

private let sampleRate = 16000.0
private let pcmFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

/// Poll `condition` until it holds or `seconds` pass.
private func waitUntil(seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

/// The result of `task`, or nil when it has not finished within `seconds`, so a
/// regression that hangs fails its test instead of stalling the suite.
private func result<T: Sendable>(of task: Task<T, Error>, within seconds: Double = 5) async -> Result<T, Error>? {
    let box = ResultBox<T>()
    let waiter = Task {
        do { box.set(.success(try await task.value)) } catch { box.set(.failure(error)) }
    }
    _ = await waitUntil(seconds: seconds) { box.value != nil }
    waiter.cancel()
    return box.value
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, Error>?
    func set(_ value: Result<T, Error>) { lock.withLock { stored = value } }
    var value: Result<T, Error>? { lock.withLock { stored } }
}

/// A live capture that delivers 10 ms buffers every 2 ms once opened, with contiguous
/// host times from the moment it opened. Sample n of the channel holds the value n + 1,
/// so the engine side can check that every sample arrived, once and in order, and that
/// only the pipeline's silence padding is zero.
private final class FakeCapture: @unchecked Sendable {
    static let frames = 160

    let channel: AudioChannel
    let openDelay: Duration
    let failure: (any Error & Sendable)?
    private let lock = NSLock()
    private var continuation: AsyncStream<TimedBuffer>.Continuation?
    private var delivered = 0
    private var stopped = false
    private var opened: Double?

    init(channel: AudioChannel, openDelay: Duration = .zero, failure: (any Error & Sendable)? = nil) {
        self.channel = channel
        self.openDelay = openDelay
        self.failure = failure
    }

    var deliveredBuffers: Int { lock.withLock { delivered } }
    var isStopped: Bool { lock.withLock { stopped } }
    /// Host time of the first sample.
    var openedAt: Double? { lock.withLock { opened } }
    var expectedSamples: [Float] { (0..<(deliveredBuffers * Self.frames)).map { Float($0 + 1) } }

    func open(log: EventLog) async throws -> LiveCapture {
        if openDelay > .zero { try await Task.sleep(for: openDelay) }
        if let failure {
            log.append("\(channel.rawValue) open failed")
            throw failure
        }
        let (stream, continuation) = AsyncStream<TimedBuffer>.makeStream()
        let start = hostTimeNowSeconds()
        lock.withLock {
            self.continuation = continuation
            opened = start
        }
        log.append("\(channel.rawValue) open")
        Task {
            while self.deliverNext(start: start) {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        return LiveCapture(stream: stream, stop: { self.stop(log: log) })
    }

    private func deliverNext(start: Double) -> Bool {
        lock.withLock {
            guard !stopped, let continuation else { return false }
            let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(Self.frames))!
            buffer.frameLength = AVAudioFrameCount(Self.frames)
            let first = delivered * Self.frames
            for i in 0..<Self.frames { buffer.floatChannelData![0][i] = Float(first + i + 1) }
            continuation.yield(TimedBuffer(buffer: buffer, hostTime: start + Double(first) / sampleRate))
            delivered += 1
            return true
        }
    }

    private func stop(log: EventLog) {
        let continuation: AsyncStream<TimedBuffer>.Continuation? = lock.withLock {
            stopped = true
            return self.continuation
        }
        continuation?.finish()
        log.append("\(channel.rawValue) stop")
    }
}

/// Every sample each channel's engine session received.
private final class ReceivedSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [AudioChannel: [Float]] = [:]
    func append(_ channel: AudioChannel, _ buffer: AVAudioPCMBuffer) {
        let values = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        lock.withLock { samples[channel, default: []] += values }
    }
    func of(_ channel: AudioChannel) -> [Float] { lock.withLock { samples[channel] ?? [] } }
}

/// Engine whose `prepare()` runs `prepareBody`, and whose sessions keep every sample.
private struct PreparingEngine: TranscriptionEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let name = "fake"
    /// A model that is not on disk yet.
    var missingModel: FakeDependency? = nil
    let log: EventLog
    let prepareBody: @Sendable () async throws -> Void
    let received = ReceivedSamples()

    var dependencies: [any Dependency] { missingModel.map { [$0] } ?? [] }

    func prepare() async throws {
        log.append("prepare start")
        do {
            try await prepareBody()
        } catch {
            log.append("prepare failed")
            throw error
        }
        log.append("prepare end")
    }

    func inputFormat() async throws -> AVAudioFormat { pcmFormat }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        log.append("\(channel.rawValue) transcribe")
        let received = received
        return AsyncThrowingStream { events in
            let session = Task {
                events.yield(.ready)
                for await chunk in input { received.append(channel, chunk.buffer) }
                events.finish()
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

private actor NullRenderer: Renderer {
    func handle(_ event: RenderEvent) async {}
    func flush() async {}
}

private struct PrepareFailure: Error, Equatable {}
private struct CaptureFailure: Error, Equatable {}

private func makeLivePipeline(engine: PreparingEngine, captures: [FakeCapture], log: EventLog) -> Pipeline {
    var pipeline = Pipeline(
        engine: engine,
        sourceLocales: [Locale(identifier: "en-US")],
        targetLocales: nil,
        renderer: NullRenderer(),
        enableMic: captures.contains { $0.channel == .mic },
        enableSpeaker: captures.contains { $0.channel == .speaker },
        voiceProcessing: false,
        micDeviceID: nil,
        speakerDeviceUID: nil,
        inputURL: nil
    )
    pipeline.openCapture = { channel, _ in
        try await captures.first { $0.channel == channel }!.open(log: log)
    }
    pipeline.events = { if !$0.text.isEmpty { log.append($0.text) } }
    // A drain ends when the channels end, never because a slow machine reached its timeout.
    pipeline.drainClock = ManualClock()
    return pipeline
}

private func readyLine(_ channel: AudioChannel) -> String { "escuta trace: engine=fake channel=\(channel.rawValue) ready=" }

/// The samples after the leading silence the pipeline pads from the session start to
/// the first captured sample, and how many padding samples there were.
private func splitPadding(_ samples: [Float]) -> (padding: Int, audio: [Float]) {
    let padding = samples.prefix { $0 == 0 }.count
    return (padding, Array(samples.dropFirst(padding)))
}

@Suite("Live capture opens while the engine prepares")
struct ReadyOverlapTests {
    /// With cached models the mic opens and writes its ready line while `prepare()`
    /// runs, and everything it captured before the engine was prepared reaches the
    /// engine, in order, after the silence that aligns it to the session start.
    @Test func captureDuringPrepareReachesTheEngine() async throws {
        let log = EventLog()
        let mic = FakeCapture(channel: .mic)
        let engine = PreparingEngine(log: log, prepareBody: {
            let overlapped = await waitUntil(seconds: 2) { log.contains(prefix: readyLine(.mic)) && mic.deliveredBuffers >= 5 }
            if overlapped { log.append("prepare saw capture") }
        })
        let pipeline = makeLivePipeline(engine: engine, captures: [mic], log: log)

        let run = Task { try await pipeline.run() }
        #expect(await waitUntil { engine.received.of(.mic).count > 20 * FakeCapture.frames })
        #expect(await pipeline.drain(timeout: .seconds(3)))
        guard case .success? = await result(of: run) else {
            Issue.record("run did not end after the drain")
            return
        }

        #expect(log.index(of: "prepare saw capture") != nil)
        let ready = try #require(log.index(withPrefix: readyLine(.mic)))
        let prepared = try #require(log.index(of: "prepare end"))
        #expect(ready < prepared)
        #expect(try #require(log.index(of: "mic transcribe")) > prepared)
        let (_, audio) = splitPadding(engine.received.of(.mic))
        #expect(audio == mic.expectedSamples)
    }

    /// A failed `prepare()` stops the capture it overlapped and is the error `run()`
    /// throws. No engine session starts.
    @Test func failedPrepareStopsTheCapture() async throws {
        let log = EventLog()
        let mic = FakeCapture(channel: .mic)
        let engine = PreparingEngine(log: log, prepareBody: {
            _ = await waitUntil(seconds: 2) { log.contains(prefix: readyLine(.mic)) && mic.deliveredBuffers >= 3 }
            throw PrepareFailure()
        })
        let pipeline = makeLivePipeline(engine: engine, captures: [mic], log: log)

        let outcome = await result(of: Task { try await pipeline.run() })
        guard case .failure(let error)? = outcome else {
            Issue.record("run did not fail: \(String(describing: outcome))")
            return
        }
        #expect(error as? PrepareFailure == PrepareFailure())
        let failed = try #require(log.index(of: "prepare failed"))
        #expect(try #require(log.index(of: "mic open")) < failed)
        #expect(mic.isStopped)
        #expect(try #require(log.index(of: "mic stop")) > failed)
        #expect(log.index(of: "mic transcribe") == nil)
    }

    /// A model to download is fetched, after one notice, before the mic opens, so the
    /// download is not recorded. Then the mic opens while the engine prepares, as with
    /// cached models.
    @Test func missingModelIsFetchedBeforeCaptureOpens() async throws {
        let log = EventLog()
        let mic = FakeCapture(channel: .mic)
        var engine = PreparingEngine(log: log, prepareBody: {
            _ = await waitUntil(seconds: 2) { log.contains(prefix: readyLine(.mic)) }
        })
        engine.missingModel = FakeDependency("model", present: false) { log.append($0) }
        let pipeline = makeLivePipeline(engine: engine, captures: [mic], log: log)

        let run = Task { try await pipeline.run() }
        #expect(await waitUntil { engine.received.of(.mic).count > 5 * FakeCapture.frames })
        #expect(await pipeline.drain(timeout: .seconds(3)))
        guard case .success? = await result(of: run) else {
            Issue.record("run did not end after the drain")
            return
        }

        let notice = try #require(log.index(of: "Downloading model… (first run only)"))
        let fetched = try #require(log.index(of: "fetch model"))
        let opened = try #require(log.index(of: "mic open"))
        #expect(notice < fetched)
        #expect(fetched < opened)
        #expect(opened < (try #require(log.index(of: "prepare end"))))
        let (_, audio) = splitPadding(engine.received.of(.mic))
        #expect(audio == mic.expectedSamples)
    }

    /// A failed download is the error `run()` throws, and no capture opens.
    @Test func failedFetchOpensNoCapture() async throws {
        let log = EventLog()
        let mic = FakeCapture(channel: .mic)
        var engine = PreparingEngine(log: log, prepareBody: {})
        engine.missingModel = FakeDependency("model", present: false, fetchError: PrepareFailure()) { log.append($0) }
        let pipeline = makeLivePipeline(engine: engine, captures: [mic], log: log)

        let outcome = await result(of: Task { try await pipeline.run() })
        guard case .failure(let error)? = outcome else {
            Issue.record("run did not fail: \(String(describing: outcome))")
            return
        }
        #expect(error as? PrepareFailure == PrepareFailure())
        #expect(log.index(of: "fetch model") != nil)
        #expect(log.index(of: "mic open") == nil)
        #expect(log.index(of: "prepare start") == nil)
    }

    /// When the capture cannot open, a failed `prepare()` is still the error reported,
    /// as when prepare ran before any capture. Otherwise the capture error is.
    @Test(arguments: [true, false])
    func failedPrepareIsReportedBeforeAFailedCapture(prepareFails: Bool) async throws {
        let log = EventLog()
        let mic = FakeCapture(channel: .mic, failure: CaptureFailure())
        let engine = PreparingEngine(log: log, prepareBody: {
            try await Task.sleep(for: .milliseconds(50))
            if prepareFails { throw PrepareFailure() }
        })
        let pipeline = makeLivePipeline(engine: engine, captures: [mic], log: log)

        let outcome = await result(of: Task { try await pipeline.run() })
        guard case .failure(let error)? = outcome else {
            Issue.record("run did not fail: \(String(describing: outcome))")
            return
        }
        if prepareFails {
            #expect(error as? PrepareFailure == PrepareFailure())
        } else {
            #expect(error as? CaptureFailure == CaptureFailure())
        }
    }

    /// Ctrl-C while the engine still prepares stops the mic at once, and the drain
    /// waits for the engine to transcribe what was captured before it.
    @Test func drainDuringPrepareKeepsTheCapturedAudio() async throws {
        let log = EventLog()
        let mic = FakeCapture(channel: .mic)
        let release = ResultBox<Bool>()
        let engine = PreparingEngine(log: log, prepareBody: {
            _ = await waitUntil { release.value != nil }
        })
        let pipeline = makeLivePipeline(engine: engine, captures: [mic], log: log)

        let run = Task { try await pipeline.run() }
        #expect(await waitUntil { log.contains(prefix: readyLine(.mic)) && mic.deliveredBuffers >= 10 })
        let drain = Task { await pipeline.drain(timeout: .seconds(3)) }
        #expect(await waitUntil { mic.isStopped })
        #expect(log.index(of: "prepare end") == nil)
        release.set(.success(true))

        #expect(await drain.value)
        guard case .success? = await result(of: run) else {
            Issue.record("run did not end after the drain")
            return
        }
        let (_, audio) = splitPadding(engine.received.of(.mic))
        #expect(audio.count >= 10 * FakeCapture.frames)
        #expect(audio == mic.expectedSamples)
    }

    /// Both channels open while the engine prepares and share one session origin, so
    /// each one's leading silence is the time from that origin to its first sample, and
    /// the offsets of the two channels stay comparable.
    @Test func channelsShareTheSessionOrigin() async throws {
        let log = EventLog()
        let mic = FakeCapture(channel: .mic)
        let speaker = FakeCapture(channel: .speaker, openDelay: .milliseconds(100))
        let engine = PreparingEngine(log: log, prepareBody: {
            _ = await waitUntil(seconds: 2) { log.contains(prefix: readyLine(.mic)) && log.contains(prefix: readyLine(.speaker)) }
        })
        let pipeline = makeLivePipeline(engine: engine, captures: [mic, speaker], log: log)

        let run = Task { try await pipeline.run() }
        #expect(await waitUntil {
            engine.received.of(.mic).count > 20 * FakeCapture.frames
                && engine.received.of(.speaker).count > 20 * FakeCapture.frames
        })
        #expect(await pipeline.drain(timeout: .seconds(3)))
        guard case .success? = await result(of: run) else {
            Issue.record("run did not end after the drain")
            return
        }

        #expect(try #require(log.index(withPrefix: readyLine(.speaker))) < #require(log.index(of: "prepare end")))
        let (micPadding, micAudio) = splitPadding(engine.received.of(.mic))
        let (speakerPadding, speakerAudio) = splitPadding(engine.received.of(.speaker))
        #expect(micAudio == mic.expectedSamples)
        #expect(speakerAudio == speaker.expectedSamples)
        let openGap = (try #require(speaker.openedAt) - (try #require(mic.openedAt))) * sampleRate
        #expect(abs(Double(speakerPadding - micPadding) - openGap) <= 1)
    }

    /// A speaker app that starts a new audio process rebuilds the speaker capture in the
    /// same engine session, as a device change does. The engine gets every sample of
    /// both captures in order, with silence between them for the reopen gap, and the
    /// rebuild prints no device-change notice.
    @Test func aSpeakerAppChangeRebuildsTheCaptureInTheSameSession() async throws {
        let log = EventLog()
        let first = FakeCapture(channel: .speaker)
        let second = FakeCapture(channel: .speaker)
        let engine = PreparingEngine(log: log, prepareBody: {})
        var configured = makeLivePipeline(engine: engine, captures: [first], log: log)
        let opens = ResultBox<Int>()
        configured.openCapture = { _, onChange in
            let n: Int
            if case .success(let count)? = opens.value { n = count } else { n = 0 }
            opens.set(.success(n + 1))
            guard n == 0 else { return try await second.open(log: log) }
            let capture = try await first.open(log: log)
            Task {
                _ = await waitUntil { first.deliveredBuffers >= 10 }
                onChange(.speakerApps)
            }
            return capture
        }
        let pipeline = configured

        let run = Task { try await pipeline.run() }
        #expect(await waitUntil { second.deliveredBuffers >= 10 })
        #expect(await pipeline.drain(timeout: .seconds(3)))
        guard case .success? = await result(of: run) else {
            Issue.record("run did not end after the drain")
            return
        }

        guard case .success(2)? = opens.value else {
            Issue.record("expected two opens, got \(String(describing: opens.value))")
            return
        }
        #expect(first.isStopped)
        #expect(log.all.filter { $0 == "speaker transcribe" }.count == 1)
        #expect(!log.all.contains { $0.contains("Following the new default") })
        let (_, audio) = splitPadding(engine.received.of(.speaker))
        let firstSamples = first.expectedSamples
        #expect(Array(audio.prefix(firstSamples.count)) == firstSamples)
        let rest = audio.dropFirst(firstSamples.count)
        let bridge = rest.prefix { $0 == 0 }.count
        #expect(Array(rest.dropFirst(bridge)) == second.expectedSamples)
        // The fake's host times run ahead of the wall clock, so the second capture can
        // start before the first one's last sample, and then no silence is bridged.
        let gap = (try #require(second.openedAt) - (try #require(first.openedAt)) - Double(firstSamples.count) / sampleRate) * sampleRate
        #expect(abs(Double(bridge) - max(0, gap)) <= 1)
    }
}
