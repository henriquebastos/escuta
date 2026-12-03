import ArgumentParser
@preconcurrency import AVFoundation
import Darwin
import Foundation

/// The source of a file-mode run. It is pulled one buffer at a time, so a full engine
/// input stops the reads and memory stays bounded whatever the input length.
protocol PullAudioSource: AnyObject, Sendable {
    /// The next buffer on the input's own timeline, or nil at the end of the input and
    /// after `stop()`.
    func nextBuffer() async throws -> TimedBuffer?
    /// End the input early (the Ctrl-C drain). Safe from any thread.
    func stop()
}

extension FileSource: PullAudioSource {}

/// The source of `--input -`. It reads raw 16 kHz mono s16le PCM from a descriptor
/// (stdin in a run), the format an external engine gets on its stdin. ffmpeg converts
/// anything else to it.
///
/// Reads wait on a private dispatch queue, never on the cooperative pool, because a
/// pipe can stay empty for as long as its writer likes. `stop()` wakes a waiting read
/// through a pipe of its own, since a Ctrl-C must not wait for the writer.
final class RawPCMSource: PullAudioSource, @unchecked Sendable {
    static let sampleRate = 16000.0
    static let bytesPerSample = 2
    /// The format AVAudioFile decodes a 16-bit mono WAV to, so `--input -` and the same
    /// samples in a WAV file feed the engine the same buffers.
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    /// `read(2)`. Tests replace it to get the results a real descriptor gives rarely.
    typealias ReadFunction = @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int
    /// How long a read waits before it tries again a descriptor that poll does not take
    /// and that has no bytes yet.
    static let unpolledRetryMilliseconds: Int32 = 10

    private let fileDescriptor: Int32
    private let chunkFrames: Int
    private let notice: @Sendable (String) -> Void
    private let readBytes: ReadFunction
    private let queue = DispatchQueue(label: "raw-pcm-input")
    private let wakeRead: Int32
    private let wakeWrite: Int32
    private let lock = NSLock()
    private var stopped = false
    private var ended = false
    /// Frames returned so far. Only the read queue touches it.
    private var framesRead = 0

    /// `chunkFrames` matches `FileSource`, so both give the engine the same chunks.
    init(
        fileDescriptor: Int32 = STDIN_FILENO,
        chunkFrames: Int = 4096,
        notice: @escaping @Sendable (String) -> Void = { report(.warning("stdin-partial-sample", $0, hint: "Send whole 16-bit little-endian samples.", channel: .file)) },
        read: @escaping ReadFunction = { Darwin.read($0, $1, $2) }
    ) throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw RawPCMSourceError.wakePipe(errno: errno) }
        for fd in fds {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
        self.wakeRead = fds[0]
        self.wakeWrite = fds[1]
        self.fileDescriptor = fileDescriptor
        self.chunkFrames = chunkFrames
        self.notice = notice
        self.readBytes = read
    }

    deinit {
        close(wakeRead)
        close(wakeWrite)
    }

    func nextBuffer() async throws -> TimedBuffer? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.readChunk() })
            }
        }
    }

    func stop() {
        let first = lock.withLock {
            defer { stopped = true }
            return !stopped
        }
        // The wake pipe is never read, so every later wait also returns at once.
        if first {
            var byte: UInt8 = 1
            _ = write(wakeWrite, &byte, 1)
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// Fill one chunk, or less at the end of the input or on `stop()`. Bytes read
    /// before a stop are still returned, as they left the writer already.
    private func readChunk() throws -> TimedBuffer? {
        if ended || isStopped { return nil }
        let wanted = chunkFrames * Self.bytesPerSample
        var bytes = [UInt8](repeating: 0, count: wanted)
        var count = 0
        reading: while count < wanted {
            let polled: Bool
            switch try waitForInput() {
            case .stopped: break reading
            case .readable(let p): polled = p
            }
            let n = bytes.withUnsafeMutableBytes { readBytes(fileDescriptor, $0.baseAddress! + count, wanted - count) }
            if n > 0 {
                count += n
            } else if n == 0 {
                ended = true
                break
            } else if errno == EAGAIN, !polled {
                // poll returns at once for this descriptor, so without a pause the loop
                // would spin at full CPU until the writer sends bytes.
                waitForWake(milliseconds: Self.unpolledRetryMilliseconds)
            } else if errno == EINTR || errno == EAGAIN {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if ended, count % Self.bytesPerSample != 0 {
            notice("stdin ended inside a sample, so its last byte was dropped. --input - takes 16-bit samples.")
        }
        let frames = count / Self.bytesPerSample
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frames))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = buffer.floatChannelData![0]
        bytes.withUnsafeBytes { raw in
            for i in 0..<frames {
                let value = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                samples[i] = Float(value) / 32768
            }
        }
        let timed = TimedBuffer(buffer: buffer, hostTime: Double(framesRead) / Self.sampleRate)
        framesRead += frames
        return timed
    }

    /// `polled` is false when poll did not wait for the descriptor to be readable.
    private enum Wait { case readable(polled: Bool), stopped }

    private func waitForWake(milliseconds: Int32) {
        var wake = pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)
        _ = poll(&wake, 1, milliseconds)
    }

    private func waitForInput() throws -> Wait {
        while true {
            if isStopped { return .stopped }
            var fds = [
                pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
            ]
            let rc = poll(&fds, 2, -1)
            if rc < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if fds[1].revents != 0 { return .stopped }
            if fds[0].revents & Int16(POLLNVAL) != 0 {
                // macOS poll does not take every character device (/dev/null). A valid
                // descriptor is read without the wait, so only a stop during the read
                // waits for the writer.
                guard fcntl(fileDescriptor, F_GETFD) != -1 else { throw POSIXError(.EBADF) }
                return .readable(polled: false)
            }
            if fds[0].revents != 0 { return .readable(polled: true) }
        }
    }
}

/// Why `RawPCMSource` could not start.
enum RawPCMSourceError: Error, CustomStringConvertible {
    case wakePipe(errno: Int32)

    var description: String {
        switch self {
        case .wakePipe(let code):
            return "could not create the pipe that lets Ctrl-C stop the read (\(String(cString: strerror(code))))"
        }
    }
}

/// Whether `fd` is an open descriptor.
func descriptorIsOpen(_ fd: Int32) -> Bool {
    fcntl(fd, F_GETFD) != -1
}

/// `--input -` with stdin on a terminal would read keystrokes as audio. With stdin
/// closed, the next descriptor Escuta opens (the terminal for the prompts, a pipe) would
/// get number 0 and be read as the audio.
func validateStandardInputAudio(isTerminal: Bool, isOpen: Bool) throws {
    if !isOpen {
        throw ValidationError("--input - reads raw 16 kHz mono s16le PCM from stdin, but stdin is closed. Pipe audio into Escuta, for example: ffmpeg -nostdin -i meeting.m4a -f s16le -ac 1 -ar 16000 - | escuta --input -")
    }
    if isTerminal {
        throw ValidationError("--input - reads raw 16 kHz mono s16le PCM from stdin, but stdin is a terminal. Pipe audio into Escuta, for example: ffmpeg -nostdin -i meeting.m4a -f s16le -ac 1 -ar 16000 - | escuta --input -")
    }
}
