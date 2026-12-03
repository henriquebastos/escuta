import ArgumentParser
@preconcurrency import AVFoundation
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// `--record-audio DIR`. One WAV per channel, `DIR/<channel>.wav`, that holds the
/// samples the pipeline feeds the engine: after the resampler, with the silence that
/// aligns the channel to the session start and bridges a device rebind. Sample 0 is
/// the session start, so `escuta --input DIR/mic.wav` gives the same audio offsets.
struct AudioRecording: Sendable, Equatable {
    let directory: URL
    let channels: [AudioChannel]
    /// Tests lower it to reach the limit with a few samples.
    var maxDataBytes: UInt64 = WAVRecorder.maxDataBytes

    func url(for channel: AudioChannel) -> URL {
        directory.appendingPathComponent("\(channel.rawValue).wav", isDirectory: false)
    }

    var urls: [URL] { channels.map(url(for:)) }

    /// The TTY banner line. JSONL mode prints no banner, so stdout stays JSONL.
    var bannerLine: String {
        "recording the engine input to " + urls.map(\.path).joined(separator: ", ")
    }

    /// Check `--record-audio` before the run, and read only, because the check runs
    /// again in the child after the TCC re-exec. `DIR` may be missing, since the run
    /// creates it. A file that exists is never overwritten, because a recording is the
    /// raw input of a session that cannot be repeated.
    static func validate(_ path: String?, channels: [AudioChannel]) throws -> AudioRecording? {
        guard let path else { return nil }
        guard !path.isEmpty else { throw ValidationError("--record-audio needs a folder.") }
        let resolved = (path as NSString).expandingTildeInPath
        let directory = URL(fileURLWithPath: resolved, isDirectory: true)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            throw ValidationError("--record-audio \(directory.path) is a file. Give a folder.")
        }
        let recording = AudioRecording(directory: directory, channels: channels)
        // attributesOfItem does not follow a link, so a dangling link also counts.
        for url in recording.urls where (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
            throw ValidationError("--record-audio would overwrite \(url.path). Move it away or give another folder.")
        }
        return recording
    }

    /// Create `DIR` and one writer per channel. The pipeline calls this after the
    /// dependencies, so a run that stops on a dependency leaves no file.
    func open(notice: @escaping @Sendable (String) -> Void) async throws -> [AudioChannel: WAVRecorder] {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw AppError.audioRecordingFailed(path: directory.path, reason: error.localizedDescription)
        }
        var recorders: [AudioChannel: WAVRecorder] = [:]
        do {
            for channel in channels {
                recorders[channel] = try WAVRecorder(url: url(for: channel), maxDataBytes: maxDataBytes, notice: notice)
            }
        } catch {
            for recorder in recorders.values { await recorder.close() }
            throw error
        }
        return recorders
    }
}

/// The recorders of a run, so `Pipeline.cancel()` can close every file when Ctrl-C
/// exits before a channel ended on its own.
actor AudioRecorders {
    private var all: [WAVRecorder] = []

    func register(_ recorders: some Sequence<WAVRecorder>) {
        all.append(contentsOf: recorders)
    }

    func closeAll() async {
        for recorder in all { await recorder.close() }
    }

    /// How many files are still open. Tests read it.
    func openCount() async -> Int {
        var count = 0
        for recorder in all where await recorder.isOpen { count += 1 }
        return count
    }
}

/// Writes one channel's engine input as a 16-bit PCM WAV.
///
/// The writes run on the actor's own serial queue, never on an audio thread or the
/// cooperative pool, and the resampler awaits each one, so at most one buffer per
/// channel waits for the disk. The header gets the data size after every write, so
/// the file is a valid WAV at any moment, after the Ctrl-C drain, after EOF, after an
/// error, and after a kill.
actor WAVRecorder {
    nonisolated let url: URL
    private let queue: DispatchSerialQueue
    private let notice: @Sendable (String) -> Void
    private var descriptor: Int32
    private var format: AVAudioFormat?
    private var dataBytes: UInt64 = 0
    private let maxDataBytes: UInt64
    private var stopped = false

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// The largest data chunk a RIFF header can describe, so about 37 hours at 16 kHz.
    static let maxDataBytes = UInt64(UInt32.max) - 36

    /// Create the file and fail when it exists, even when it appeared after the check.
    init(url: URL, maxDataBytes: UInt64 = WAVRecorder.maxDataBytes, notice: @escaping @Sendable (String) -> Void) throws {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            let code = errno
            let reason = code == EEXIST ? "the file exists" : String(cString: strerror(code))
            throw AppError.audioRecordingFailed(path: url.path, reason: reason)
        }
        self.url = url
        self.descriptor = descriptor
        self.maxDataBytes = min(maxDataBytes, Self.maxDataBytes)
        self.notice = notice
        self.queue = DispatchSerialQueue(label: "record-audio.\(url.lastPathComponent)")
    }

    /// Write the header once the engine input format is known. A file closed before
    /// this is removed, since the engine never got any audio.
    func begin(format: AVAudioFormat) {
        guard !stopped, self.format == nil else { return }
        self.format = format
        do {
            try writeAll(wavHeader(format: format, dataBytes: 0), at: 0)
        } catch {
            // Without a whole header the file is not a WAV, so it is removed as if the
            // format had never come.
            self.format = nil
            stop(after: error)
        }
    }

    /// Append one buffer of engine input.
    func write(_ chunk: PCMChunk) {
        guard !stopped, let format else { return }
        let bytes = int16Samples(chunk.buffer, channels: Int(format.channelCount))
        guard !bytes.isEmpty else { return }
        guard dataBytes + UInt64(bytes.count) <= maxDataBytes else {
            stopped = true
            notice("The recording \(url.path) reached the 4 GB limit of a WAV file and stopped. The transcription goes on.")
            return
        }
        do {
            try writeAll(bytes, at: off_t(44 + dataBytes))
            dataBytes += UInt64(bytes.count)
            try writeAll(littleEndian(UInt32(36 + dataBytes)), at: 4)
            try writeAll(littleEndian(UInt32(dataBytes)), at: 40)
        } catch {
            stop(after: error)
        }
    }

    var isOpen: Bool { descriptor >= 0 }

    /// Close the file. Idempotent, and a write after it is ignored. A file that never
    /// got its header is removed.
    func close() {
        stopped = true
        closeDescriptor()
    }

    private func closeDescriptor() {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
        if format == nil { unlink(url.path) }
    }

    private func stop(after error: Error) {
        stopped = true
        notice("The recording \(url.path) stopped (\(error.localizedDescription)). The transcription goes on.")
        closeDescriptor()
    }

    private func writeAll(_ bytes: [UInt8], at offset: off_t) throws {
        var written = 0
        while written < bytes.count {
            let result = bytes.withUnsafeBytes { raw in
                pwrite(descriptor, raw.baseAddress! + written, bytes.count - written, offset + off_t(written))
            }
            if result < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            written += result
        }
    }
}

/// The 44-byte header of a 16-bit PCM WAV.
func wavHeader(format: AVAudioFormat, dataBytes: UInt32) -> [UInt8] {
    let channels = UInt16(format.channelCount)
    let sampleRate = UInt32(format.sampleRate.rounded())
    let blockAlign = channels * 2
    var header: [UInt8] = []
    header += Array("RIFF".utf8)
    header += littleEndian(36 + dataBytes)
    header += Array("WAVE".utf8)
    header += Array("fmt ".utf8)
    header += littleEndian(UInt32(16))
    header += littleEndian(UInt16(1))
    header += littleEndian(channels)
    header += littleEndian(sampleRate)
    header += littleEndian(sampleRate * UInt32(blockAlign))
    header += littleEndian(blockAlign)
    header += littleEndian(UInt16(16))
    header += Array("data".utf8)
    header += littleEndian(dataBytes)
    return header
}

private func littleEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

/// One buffer as interleaved little-endian 16-bit samples. Float samples scale by
/// 32768, the scale AVAudioFile reads 16-bit samples back with, so a float input that
/// came from a 16-bit file is written back exactly. Values beyond full scale clip, and
/// a non-finite value becomes 0.
func int16Samples(_ buffer: AVAudioPCMBuffer, channels: Int) -> [UInt8] {
    let frames = Int(buffer.frameLength)
    let format = buffer.format
    guard frames > 0, Int(format.channelCount) == channels else { return [] }
    var out = [UInt8](repeating: 0, count: frames * channels * 2)
    out.withUnsafeMutableBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        func put(_ frame: Int, _ channel: Int, _ value: Int16) {
            samples[frame * channels + channel] = value.littleEndian
        }
        switch format.commonFormat {
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData else { return }
            for frame in 0..<frames {
                for channel in 0..<channels {
                    put(frame, channel, format.isInterleaved ? data[0][frame * channels + channel] : data[channel][frame])
                }
            }
        default:
            let floats: AVAudioPCMBuffer
            if format.commonFormat == .pcmFormatFloat32 {
                floats = buffer
            } else {
                guard let float32 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: format.channelCount, interleaved: false),
                      let converted = convertBuffer(buffer, to: float32) else { return }
                floats = converted
            }
            guard let data = floats.floatChannelData else { return }
            let interleaved = floats.format.isInterleaved
            for frame in 0..<min(frames, Int(floats.frameLength)) {
                for channel in 0..<channels {
                    put(frame, channel, int16Sample(interleaved ? data[0][frame * channels + channel] : data[channel][frame]))
                }
            }
        }
    }
    return out
}

func int16Sample(_ value: Float) -> Int16 {
    guard value.isFinite else { return 0 }
    let clipped = Swift.max(-1, Swift.min(1, value))
    return Int16(clamping: Int((clipped * 32768).rounded()))
}

/// Send one buffer to the engine input, and record it when the engine can still read
/// it. The send comes first, so a write never delays the chunk it records. A slow disk
/// slows the next send, and live audio waits in the capture stream.
func sendToEngine(_ buffer: AVAudioPCMBuffer, input: PCMInput, recorder: WAVRecorder?) async {
    let chunk = PCMChunk(buffer: buffer)
    if await input.send(chunk) { await recorder?.write(chunk) }
}
