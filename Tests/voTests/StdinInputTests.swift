import ArgumentParser
@preconcurrency import AVFoundation
import Darwin
import Foundation
import Testing
@testable import vo

/// 16-bit samples that cover both ends of the range, zero, and a tone.
private func testSamples(count: Int) -> [Int16] {
    (0..<count).map { i in
        switch i {
        case 0: return .min
        case 1: return .max
        case 2: return 0
        case 3: return -1
        default: return Int16(12000 * sin(2 * Double.pi * 440 * Double(i) / 16000))
        }
    }
}

private func littleEndianBytes(_ samples: [Int16]) -> [UInt8] {
    samples.flatMap { s -> [UInt8] in
        let v = UInt16(bitPattern: s)
        return [UInt8(v & 0xff), UInt8(v >> 8)]
    }
}

/// A scratch folder with the samples as a 16 kHz mono 16-bit WAV and as raw s16le.
private struct SampleFiles {
    let dir: URL
    let wav: URL
    let raw: URL

    init(samples: [Int16]) throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vo-stdin-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        wav = dir.appendingPathComponent("input.wav")
        raw = dir.appendingPathComponent("input.raw")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ]
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (i, s) in samples.enumerated() { buffer.int16ChannelData![0][i] = s }
        // Scoped so the file is closed (flushed) before it is read.
        do {
            let file = try AVAudioFile(forWriting: wav, settings: settings, commonFormat: .pcmFormatInt16, interleaved: false)
            try file.write(from: buffer)
        }
        try Data(littleEndianBytes(samples)).write(to: raw)
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

/// What one buffer of a source held.
private struct ReadBuffer: Equatable {
    let hostTime: Double
    let samples: [Float]
    let format: AVAudioFormat
}

private func readAll(_ source: some PullAudioSource) async throws -> [ReadBuffer] {
    var out: [ReadBuffer] = []
    while let timed = try await source.nextBuffer() {
        let b = timed.buffer
        out.append(ReadBuffer(
            hostTime: timed.hostTime,
            samples: Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))),
            format: b.format
        ))
    }
    return out
}

func makePipe() -> (read: Int32, write: Int32) {
    var fds: [Int32] = [0, 0]
    precondition(pipe(&fds) == 0)
    return (fds[0], fds[1])
}

func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
    bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
            precondition(n > 0)
            offset += n
        }
    }
}

/// `FIONREAD`, `_IOR('f', 127, int)`, a macro Swift does not import.
let fionread: UInt = 0x4004_667f

func pendingBytes(_ fd: Int32) -> Int32 {
    var count: Int32 = 0
    _ = ioctl(fd, fionread, &count)
    return count
}

final class Notices: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// Run `operation`, or return nil when it has not finished within `seconds`, so a
/// regression that hangs fails its test instead of stalling the suite.
private func withDeadline<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T? {
    let (results, sink) = AsyncStream<Result<T, any Error>?>.makeStream()
    let work = Task {
        do { sink.yield(.success(try await operation())) } catch { sink.yield(.failure(error)) }
    }
    let timer = Task {
        try? await Task.sleep(for: .seconds(seconds))
        sink.yield(nil)
    }
    var iterator = results.makeAsyncIterator()
    let first = await iterator.next() ?? nil
    timer.cancel()
    guard let first else {
        work.cancel()
        return nil
    }
    return try first.get()
}

/// Wait until `condition` holds, or `seconds` pass. Returns whether it held.
private func waitUntil(seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

/// Counts the calls of an injected read.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    /// The number of this call, from 0.
    func next() -> Int { lock.withLock { defer { count += 1 }; return count } }
    var value: Int { lock.withLock { count } }
}

@Suite("Raw PCM on stdin (--input -)")
struct RawPCMSourceTests {
    /// The same samples as raw s16le and in a 16-bit WAV reach the engine as the same
    /// buffers: format, chunking, values and timeline. So `--input -` and the converted
    /// WAV give the same transcript.
    @Test func matchesAWAVOfTheSameSamples() async throws {
        let files = try SampleFiles(samples: testSamples(count: 4096 * 2 + 1000))
        defer { files.remove() }
        let fromWAV = try await readAll(try FileSource(url: files.wav))

        let fd = open(files.raw.path, O_RDONLY)
        defer { close(fd) }
        let fromRaw = try await readAll(try RawPCMSource(fileDescriptor: fd))

        #expect(fromRaw.map(\.samples.count) == [4096, 4096, 1000])
        #expect(fromRaw == fromWAV)
        let hostTimes: [Double] = [0, 4096 / 16000.0, 8192 / 16000.0]
        #expect(fromRaw.map(\.hostTime) == hostTimes)
        #expect(fromRaw[0].samples.prefix(4) == [-1, Float(32767) / 32768, 0, Float(-1) / 32768])
    }

    /// A call reads one chunk and no more, so a full engine input, which stops the
    /// calls, stops the reads and leaves the rest in the pipe for the writer to wait on.
    @Test func readsOneChunkPerCall() async throws {
        let (r, w) = makePipe()
        defer { close(r); close(w) }
        writeAll(w, littleEndianBytes(testSamples(count: 300)))
        let source = try RawPCMSource(fileDescriptor: r, chunkFrames: 100)

        let first = try await source.nextBuffer()
        #expect(first?.buffer.frameLength == 100)
        #expect(pendingBytes(r) == 400)
    }

    /// A short read waits for the rest of the chunk, as a pipe delivers bytes in
    /// pieces, and the end of the input returns what is left.
    @Test func fillsAChunkAcrossReadsAndEndsAtEOF() async throws {
        let (r, w) = makePipe()
        defer { close(r) }
        let samples = testSamples(count: 150)
        let bytes = littleEndianBytes(samples)
        let source = try RawPCMSource(fileDescriptor: r, chunkFrames: 100)
        // Byte 51 splits sample 25 across the two reads.
        let writer = Task.detached {
            writeAll(w, Array(bytes[0..<51]))
            try? await Task.sleep(for: .milliseconds(50))
            writeAll(w, Array(bytes[51...]))
            close(w)
        }
        let buffers = try await readAll(source)
        await writer.value
        #expect(buffers.map(\.samples.count) == [100, 50])
        #expect(buffers.flatMap(\.samples) == samples.map { Float($0) / 32768 })
    }

    /// A non-blocking stdin gives EAGAIN when it has no bytes. The read waits in poll
    /// and tries again, and the pieces still make whole samples.
    @Test func nonBlockingStdinWrittenInPieces() async throws {
        let (r, w) = makePipe()
        #expect(fcntl(r, F_SETFL, fcntl(r, F_GETFL) | O_NONBLOCK) == 0)
        let samples = testSamples(count: 250)
        let bytes = littleEndianBytes(samples)
        // Every other read fails with EAGAIN, as when another reader of the same pipe
        // took the bytes that poll saw.
        let calls = CallCounter()
        let source = try RawPCMSource(fileDescriptor: r, chunkFrames: 100, read: { fd, buffer, count in
            if calls.next() % 2 == 0 {
                errno = EAGAIN
                return -1
            }
            return Darwin.read(fd, buffer, count)
        })
        // A source that fails closes the read end, so the writer must not die of SIGPIPE.
        _ = fcntl(w, F_SETNOSIGPIPE, 1)
        let writer = Task.detached {
            pieces: for range in [0..<51, 51..<52, 52..<301, 301..<500] {
                let piece = Array(bytes[range])
                let written = piece.withUnsafeBytes { write(w, $0.baseAddress!, $0.count) }
                guard written == piece.count else { break pieces }
                try? await Task.sleep(for: .milliseconds(20))
            }
            close(w)
        }
        let outcome: Result<[ReadBuffer]?, any Error>
        do { outcome = .success(try await withDeadline(seconds: 10) { try await readAll(source) }) }
        catch { outcome = .failure(error) }
        close(r)
        await writer.value
        let buffers = try #require(try outcome.get())
        #expect(buffers.map(\.samples.count) == [100, 100, 50])
        #expect(buffers.flatMap(\.samples) == samples.map { Float($0) / 32768 })
        #expect(calls.value > 4)
    }

    /// macOS poll does not take /dev/null. It is an empty input, not an error.
    @Test func devNullIsAnEmptyInput() async throws {
        let fd = open("/dev/null", O_RDONLY)
        defer { close(fd) }
        let source = try RawPCMSource(fileDescriptor: fd)
        let buffers = try #require(try await withDeadline(seconds: 5) { try await readAll(source) })
        #expect(buffers.isEmpty)
    }

    /// A descriptor that poll does not take, with no bytes yet, is tried again after a
    /// pause, not in a loop that holds a core.
    @Test func unpolledDescriptorWaitsBetweenRetries() async throws {
        let fd = open("/dev/null", O_RDONLY)
        defer { close(fd) }
        let calls = CallCounter()
        let source = try RawPCMSource(fileDescriptor: fd, read: { _, _, _ in
            _ = calls.next()
            errno = EAGAIN
            return -1
        })
        let reading = Task { try await source.nextBuffer() }
        try await Task.sleep(for: .milliseconds(200))
        source.stop()
        let ended: Bool? = try await withDeadline(seconds: 5) { try await reading.value == nil }
        #expect(ended == true)
        // 200 ms at one try per 10 ms is about 20 tries. A spinning loop makes far more.
        #expect(calls.value >= 2)
        #expect(calls.value < 100)
    }

    /// A `stop()` before the first read ends the input, and nothing is read.
    @Test func stopBeforeTheFirstReadReadsNothing() async throws {
        let (r, w) = makePipe()
        defer { close(r); close(w) }
        writeAll(w, littleEndianBytes(testSamples(count: 300)))
        let source = try RawPCMSource(fileDescriptor: r, chunkFrames: 100)
        source.stop()
        #expect(try await withDeadline(seconds: 5) { try await source.nextBuffer() == nil } == true)
        #expect(pendingBytes(r) == 600)
    }

    /// A second `stop()` changes nothing, so the input stays ended.
    @Test func stopTwiceStaysStopped() async throws {
        let (r, w) = makePipe()
        defer { close(r); close(w) }
        writeAll(w, littleEndianBytes(testSamples(count: 300)))
        let source = try RawPCMSource(fileDescriptor: r, chunkFrames: 100)
        #expect(try await source.nextBuffer()?.buffer.frameLength == 100)
        source.stop()
        source.stop()
        #expect(try await withDeadline(seconds: 5) { try await source.nextBuffer() == nil } == true)
        #expect(try await withDeadline(seconds: 5) { try await source.nextBuffer() == nil } == true)
        #expect(pendingBytes(r) == 400)
    }

    /// `stop()` (the Ctrl-C drain) wakes a read that waits for a writer that stays
    /// open. The bytes read before it still come out, then the input ends.
    @Test func stopWakesAWaitingRead() async throws {
        let (r, w) = makePipe()
        defer { close(r); close(w) }
        writeAll(w, littleEndianBytes(testSamples(count: 30)))
        let source = try RawPCMSource(fileDescriptor: r, chunkFrames: 100)

        let reading = Task { try await source.nextBuffer()?.buffer.frameLength }
        // The read has taken the bytes and waits for the rest of its chunk.
        #expect(await waitUntil { pendingBytes(r) == 0 })
        source.stop()
        // A read still waiting would hold the source's queue, so stop at the deadline.
        let frames = try #require(try await withDeadline(seconds: 5) { try await reading.value })
        #expect(frames == 30)
        #expect(try await source.nextBuffer() == nil)
    }

    /// An odd last byte is half a sample. It is dropped with one notice.
    @Test func dropsAHalfSampleAtEOF() async throws {
        let (r, w) = makePipe()
        defer { close(r) }
        writeAll(w, littleEndianBytes(testSamples(count: 2)) + [0x7f])
        close(w)
        let notices = Notices()
        let source = try RawPCMSource(fileDescriptor: r, chunkFrames: 100, notice: { notices.append($0) })

        #expect(try await readAll(source).map(\.samples.count) == [2])
        #expect(notices.all.count == 1)
        #expect(notices.all.first?.contains("last byte was dropped") == true)
    }

    /// A read error is thrown, not taken for the end of the input.
    @Test func readErrorThrows() async throws {
        let fd = open(FileManager.default.temporaryDirectory.path, O_RDONLY)
        defer { close(fd) }
        let source = try RawPCMSource(fileDescriptor: fd)
        await #expect(throws: POSIXError.self) { try await source.nextBuffer() }
    }

    @Test func rejectsATerminalOnStdin() {
        #expect(throws: (any Error).self) { try validateStandardInputAudio(isTerminal: true, isOpen: true) }
        #expect(throws: Never.self) { try validateStandardInputAudio(isTerminal: false, isOpen: true) }
    }

    /// A closed stdin is rejected, since the next descriptor vo opens would become
    /// descriptor 0 and be read as the audio.
    @Test func rejectsAClosedStdin() throws {
        let error = #expect(throws: ValidationError.self) { try validateStandardInputAudio(isTerminal: false, isOpen: false) }
        #expect(error?.message.contains("stdin is closed") == true)
        let (r, w) = makePipe()
        defer { close(r); close(w) }
        #expect(descriptorIsOpen(r))
        // A closed number could be reused by a test that runs at the same time.
        #expect(!descriptorIsOpen(-1))
    }

    /// A failure to set up the source names stdin and what failed, not a read.
    @Test func setupFailureNamesTheWakePipe() {
        let message = VoError.standardInputSetupFailed(underlying: RawPCMSourceError.wakePipe(errno: EMFILE)).description
        #expect(message.contains("stdin"))
        #expect(message.contains("pipe that lets Ctrl-C stop the read"))
        #expect(message.contains(String(cString: strerror(EMFILE))))
    }
}

/// Collects every sample its session gets and, at the end of the input, finalizes one
/// segment that spans them.
private final class SampleLog: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    func append(_ s: [Float]) { lock.withLock { samples += s } }
    var all: [Float] { lock.withLock { samples } }
}

private struct RecordingEngine: TranscriptionEngine {
    static let optionSchema: [EngineOptionSpec] = []
    let name = "recording"
    let log = SampleLog()
    /// Segments finalized every this many seconds of input, so a drain has output.
    var segmentEvery = 0.5

    func prepare() async throws {}

    func inputFormat() async throws -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        AsyncThrowingStream { events in
            let session = Task {
                events.yield(.ready)
                var seconds = 0.0
                var cut = 0.0
                for await chunk in input {
                    let b = chunk.buffer
                    log.append(Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))))
                    seconds += Double(b.frameLength) / b.format.sampleRate
                    if seconds - cut >= segmentEvery {
                        events.yield(.finalized(TranscriptSegment(text: "\(channel.rawValue) \(cut)", start: cut, end: seconds, lang: nil, confidence: nil)))
                        cut = seconds
                    }
                }
                events.yield(.finalized(TranscriptSegment(text: "end \(cut)", start: cut, end: seconds, lang: nil, confidence: nil)))
                events.finish()
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

/// Run file mode with either `inputURL` or `rawPCMDescriptor`, and return the JSONL
/// records and what the engine got.
private func runPipeline(
    inputURL: URL? = nil,
    rawPCMDescriptor: Int32? = nil,
    recording: AudioRecording? = nil,
    duringRun: (@Sendable (Pipeline) async -> Void)? = nil
) async throws -> (lines: [[String: Any]], samples: [Float], error: Error?) {
    let engine = RecordingEngine()
    let pipe = Pipe()
    let renderer = StreamRenderer(
        mode: .jsonl,
        engineName: engine.name,
        sourceLang: "en-US",
        targetLang: "",
        translationEnabled: false,
        showChannelLabel: false,
        out: pipe.fileHandleForWriting
    )
    var pipeline = Pipeline(
        engine: engine,
        sourceLocales: [Locale(identifier: "en-US")],
        targetLocales: nil,
        renderer: renderer,
        enableMic: false,
        enableSpeaker: false,
        voiceProcessing: false,
        micDeviceID: nil,
        speakerDeviceUID: nil,
        inputURL: inputURL
    )
    pipeline.rawPCMDescriptor = rawPCMDescriptor
    pipeline.recordAudio = recording
    pipeline.progress = { _ in }
    let running = pipeline
    let concurrent = duringRun.map { action in Task { await action(running) } }
    var thrown: Error?
    do {
        try await running.run()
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
        .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    return (lines, engine.log.all, thrown)
}

@Suite("Pipeline file mode with raw PCM on stdin")
struct StdinPipelineTests {
    /// `--input -` is file mode: the `file` channel, the file timeline and its
    /// timestamps, the end of input ending the run, and the same records and samples
    /// as the WAV of the same samples.
    @Test func sameRecordsAndSamplesAsTheWAV() async throws {
        let files = try SampleFiles(samples: testSamples(count: 16000 + 777))
        defer { files.remove() }
        let fromWAV = try await runPipeline(inputURL: files.wav)
        let fd = open(files.raw.path, O_RDONLY)
        defer { close(fd) }
        let fromRaw = try await runPipeline(rawPCMDescriptor: fd)

        #expect(fromRaw.error == nil)
        let sampleCount: Int = 16000 + 777
        #expect(fromRaw.samples.count == sampleCount)
        #expect(fromRaw.samples == fromWAV.samples)
        #expect(fromRaw.lines.count == 3)
        #expect(fromRaw.lines.allSatisfy { $0["channel"] as? String == "file" })
        #expect(fromRaw.lines.first?["timestamp"] as? String == fromWAV.lines.first?["timestamp"] as? String)
        #expect((fromRaw.lines as NSArray).isEqual(to: fromWAV.lines))
    }

    /// `--record-audio` with `--input -` records the engine input as `file.wav`, as
    /// with a file.
    @Test func recordsStdinAsTheFileChannel() async throws {
        let files = try SampleFiles(samples: testSamples(count: 5000))
        defer { files.remove() }
        let fd = open(files.raw.path, O_RDONLY)
        defer { close(fd) }
        let folder = files.dir.appendingPathComponent("rec", isDirectory: true)
        let recording = AudioRecording(directory: folder, channels: [.file])
        let result = try await runPipeline(rawPCMDescriptor: fd, recording: recording)

        #expect(result.error == nil)
        let recorded = try AVAudioFile(forReading: recording.url(for: .file))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: recorded.processingFormat, frameCapacity: 6000))
        try recorded.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        #expect(samples == result.samples)
        #expect(samples.count == 5000)
    }

    /// The Ctrl-C drain ends a stdin whose writer is still open, and the engine
    /// finalizes what it holds.
    @Test func drainEndsAnOpenStdin() async throws {
        let (r, w) = makePipe()
        defer { close(r); close(w) }
        // Detached, since 32000 bytes can fill the pipe before the run reads it.
        let writer = Task.detached { writeAll(w, littleEndianBytes(testSamples(count: 16000))) }

        let outcome = try await withDeadline(seconds: 10) {
            let result = try await runPipeline(rawPCMDescriptor: r) { pipeline in
                // The source has read every byte and waits for the rest of its chunk.
                await writer.value
                _ = await waitUntil { pendingBytes(r) == 0 }
                _ = await pipeline.drain(timeout: .seconds(3))
            }
            return (result.lines.compactMap { ($0["src"] as? [String: Any])?["text"] as? String }, result.samples.count, result.error == nil)
        }
        let (texts, samples, clean) = try #require(outcome)
        #expect(clean)
        #expect(samples == 16000)
        // 16000 samples are three 4096-frame chunks and 3712 frames that wait for the
        // rest of their chunk until the drain stops the read.
        #expect(texts.last == "end 0.512")
    }

    /// A read failure ends the run with an error that names stdin.
    @Test func readFailureNamesStdin() async throws {
        let fd = open(FileManager.default.temporaryDirectory.path, O_RDONLY)
        defer { close(fd) }
        let result = try await runPipeline(rawPCMDescriptor: fd)
        let error = try #require(result.error as? VoError)
        guard case .standardInputReadFailed = error else {
            Issue.record("expected standardInputReadFailed, got \(error)")
            return
        }
        #expect(error.description.contains("stdin"))
    }
}
