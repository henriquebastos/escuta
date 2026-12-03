import Foundation
@preconcurrency import AVFoundation
import Darwin

/// Transcription engine that runs a user-supplied command, one child process per
/// channel, under Escuta's external engine contract.
///
/// Escuta starts `<cmd> --channel mic|speaker|file --lang <bcp47> [--<key> <value>]...`, with
/// `--lang und` when `--src` is not given and one `--key value` per passthrough option.
/// Its stdin carries 16 kHz mono signed 16-bit little-endian PCM, continuous. The first
/// sample is time 0 of the engine input timeline, which the pipeline pads to the session
/// start (live) or the file start, so segment times need no offset. Its stdout carries
/// one JSON object per line, `{"start": s, "end": s, "text": "...", "lang": "pt-BR",
/// "confidence": 0.9}` with `lang` and `confidence` optional, and optionally one
/// `{"ready":true}` line once the model is loaded. Its stderr is logs, forwarded to Escuta's
/// stderr as `[engine <channel>] <line>`. It exits 0 after flushing once stdin closes,
/// and non-zero on a fatal error.
struct ExternalEngine: TranscriptionEngine {
    /// Open schema. Every option passes through to the command (`EngineKind.passesOptionsThrough`).
    static let optionSchema: [EngineOptionSpec] = []
    static let sampleRate = 16000.0
    /// How long a child gets to exit after SIGTERM before it gets SIGKILL.
    static let terminationGrace = Duration.seconds(2)

    /// `external:<basename of the command>`, so JSONL names which engine ran without
    /// carrying a local path.
    let name: String
    /// The text after `external:`, as typed.
    let command: String
    /// BCP-47, passed as `--lang`.
    let language: String
    let options: [PassthroughEngineOption]
    /// Where the child's stderr lines and Escuta's warnings about its stdout go.
    let log: @Sendable (Event) -> Void
    private let children = ExternalEngineChildren()

    init(
        command: String,
        language: String,
        options: [PassthroughEngineOption] = [],
        log: @escaping @Sendable (Event) -> Void = { report($0) }
    ) {
        self.command = command
        self.language = language
        self.options = options
        self.log = log
        let basename = ((command as NSString).expandingTildeInPath as NSString).lastPathComponent
        name = EngineSelection.externalPrefix + basename
    }

    func arguments(channel: AudioChannel) -> [String] {
        ["--channel", channel.rawValue, "--lang", language] + options.flatMap { ["--\($0.key)", $0.value] }
    }

    /// The command. Escuta downloads nothing for an external engine, which loads its own
    /// model after it starts, in `transcribe`.
    var dependencies: [any Dependency] { [ExternalCommand(command: command)] }

    func prepare() async throws {}

    func executablePath() throws -> String {
        try resolveExternalEngineExecutable(command)
    }

    func inputFormat() async throws -> AVAudioFormat {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Self.sampleRate, channels: 1, interleaved: true
        ) else {
            throw AppError.noCompatibleAudioFormat
        }
        return format
    }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        let name = name
        let log = log
        let children = children
        let arguments = arguments(channel: channel)
        let executable = Result { try executablePath() }
        return AsyncThrowingStream { events in
            let process: ExternalEngineProcess
            do {
                process = try ExternalEngineProcess.spawn(executable: executable.get(), arguments: arguments)
            } catch {
                events.finish(throwing: error)
                return
            }
            guard children.insert(process) else {
                // Shutdown already ran and would not see this child, which would then
                // outlive Escuta. The stream stays open, as for every child stopped by it.
                process.requestTermination()
                Task { await process.terminate(grace: ExternalEngine.terminationGrace) }
                return
            }
            let session = Task {
                await runExternalEngineSession(
                    process: process, name: name, channel: channel, input: input, events: events, log: log)
                children.remove(process)
            }
            events.onTermination = { _ in
                session.cancel()
                // Signalled here rather than in the task below, so the child gets SIGTERM
                // even when Escuta exits before that task runs.
                process.requestTermination()
                Task { await process.terminate(grace: ExternalEngine.terminationGrace) }
            }
        }
    }

    /// SIGTERM every child, SIGKILL those still running after `terminationGrace`.
    func shutdown() async {
        await children.terminateAll(grace: Self.terminationGrace)
    }
}

/// Feed one channel's PCM to its child, report its stdout lines as events and its
/// stderr lines as logs, and end the stream by how the child exited.
private func runExternalEngineSession(
    process: ExternalEngineProcess,
    name: String,
    channel: AudioChannel,
    input: PCMInput,
    events: AsyncThrowingStream<EngineEvent, Error>.Continuation,
    log: @escaping @Sendable (Event) -> Void
) async {
    let stderrTail = LineTail(capacity: 5)
    let stderrPrefix = "[engine \(channel.rawValue)]"
    async let stderrDone: Void = process.pumpLines(from: process.stderrFD) { line in
        let text = String(decoding: line, as: UTF8.self)
        stderrTail.append(text)
        log(.childLine(source: "engine", channel: channel, prefix: stderrPrefix, line: text))
    }
    let readyOnce = OnceFlag()
    async let stdoutDone: Void = process.pumpLines(from: process.stdoutFD) { line in
        switch parseExternalEngineLine(line) {
        case .ready:
            if readyOnce.claim() { events.yield(.ready) }
        case .segment(let segment):
            events.yield(.finalized(segment))
        case .empty:
            break
        case .malformed(let reason):
            log(.warning(
                "engine-line-skipped",
                "\(name) on the \(channel.rawValue) channel wrote a stdout line Escuta skipped, \(reason): \(linePreview(line))",
                hint: "Each stdout line must be a JSON object with a string text.",
                channel: channel))
        }
    }
    let writer = Task { await feed(input, to: process) }

    // The child is done once it has closed both pipes and exited. Its last lines can
    // still be in a pipe after the exit, so the pumps are drained first.
    await stdoutDone
    await stderrDone
    let status = await process.waitForExit()
    writer.cancel()
    let inputEnded = await writer.value
    await process.closeStdin()

    // A child stopped by shutdown (Ctrl-C, once the drain has ended or timed out) leaves
    // the stream open. Its exit is not a failure to report, and the SIGINT handler
    // finalizes the session.
    // A cancelled session has lost its consumer.
    if process.terminationRequested || Task.isCancelled { return }
    if status == 0 && inputEnded {
        events.finish()
        return
    }
    var reason = describeWaitStatus(status)
    if status == 0 {
        reason += " before its input ended"
    }
    events.finish(throwing: AppError.externalEngineFailed(
        engine: name, channel: channel, reason: reason, stderrTail: stderrTail.lines))
}

/// Write the input to the child's stdin until the input ends, then close stdin so the
/// child flushes and exits. Returns false when it stopped early, because it was cancelled
/// or the child stopped reading. Each write waits on a dispatch thread, never on the audio thread or
/// the cooperative pool, and a child that is slow to start just leaves chunks queued in
/// `input`.
private func feed(_ input: PCMInput, to process: ExternalEngineProcess) async -> Bool {
    await withTaskCancellationHandler {
        for await chunk in input {
            if Task.isCancelled { return false }
            guard let bytes = int16Bytes(chunk.buffer) else { continue }
            guard await process.write(bytes) else { return false }
        }
        if Task.isCancelled { return false }
        await process.closeStdin()
        return true
    } onCancel: {
        // Live input never ends on its own, so a cancelled feed has to close it to leave
        // the loop above.
        Task { await input.finish() }
    }
}

/// The samples of a mono Int16 buffer as little-endian bytes, the host order on Apple
/// Silicon.
private func int16Bytes(_ buffer: AVAudioPCMBuffer) -> Data? {
    guard buffer.frameLength > 0, let samples = buffer.int16ChannelData?[0] else { return nil }
    return Data(bytes: samples, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
}

func linePreview(_ line: Data) -> String {
    let text = String(decoding: line, as: UTF8.self)
    return text.count > 200 ? String(text.prefix(200)) + "…" : text
}

/// `waitpid` status as a phrase that follows the engine name.
func describeWaitStatus(_ status: Int32) -> String {
    let signal = status & 0x7f
    if signal == 0 {
        return "exited with status \((status >> 8) & 0xff)"
    }
    return "was killed by signal \(signal) (\(String(cString: strsignal(signal))))"
}

/// Resolve the command of `external:<cmd>`. `~` is expanded. A command with a `/` is a
/// path, relative ones resolved against the working directory. One without is looked
/// up in `searchPath`, as a shell would.
func resolveExternalEngineExecutable(_ command: String, searchPath: String?) throws -> String {
    let expanded = (command as NSString).expandingTildeInPath
    let files = FileManager.default
    func isFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return files.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    if expanded.contains("/") {
        let path = expanded.hasPrefix("/")
            ? expanded
            : (files.currentDirectoryPath as NSString).appendingPathComponent(expanded)
        guard isFile(path) else {
            throw AppError.externalEngineNotFound(command: command, searchedPATH: false)
        }
        guard files.isExecutableFile(atPath: path) else {
            throw AppError.externalEngineNotExecutable(path: path)
        }
        return path
    }

    var nonExecutable: String?
    for directory in (searchPath ?? "").split(separator: ":", omittingEmptySubsequences: false) {
        // An empty PATH entry means the working directory, as in a shell.
        let base = directory.isEmpty ? files.currentDirectoryPath : String(directory)
        let path = (base as NSString).appendingPathComponent(expanded)
        guard isFile(path) else { continue }
        if files.isExecutableFile(atPath: path) { return path }
        nonExecutable = nonExecutable ?? path
    }
    if let nonExecutable {
        throw AppError.externalEngineNotExecutable(path: nonExecutable)
    }
    throw AppError.externalEngineNotFound(command: command, searchedPATH: true)
}

// MARK: - Stdout lines

/// What one stdout line of an external engine says.
enum ExternalEngineLine {
    /// `{"ready":true}`, the optional handshake after the model is loaded.
    case ready
    case segment(TranscriptSegment)
    /// A blank line, or a segment whose text is only whitespace. Nothing to show and
    /// nothing wrong.
    case empty
    /// Not a segment. The line is skipped with a warning naming `reason`.
    case malformed(reason: String)
}

/// Parse one stdout line, without its line terminator.
///
/// `start` and `end` are taken only when they are finite numbers, otherwise they are
/// nil and the record has no `audio`. `lang` is normalized to BCP-47 and nil when the
/// engine reports none. A `confidence` scalar from 0 to 1 becomes both the mean and the
/// minimum, because one value for the whole segment is both. Anything else leaves
/// confidence nil rather than made up.
func parseExternalEngineLine(_ line: Data) -> ExternalEngineLine {
    if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return .empty }
    guard let root = try? JSONSerialization.jsonObject(with: line) else {
        return .malformed(reason: "it is not JSON")
    }
    guard let object = root as? [String: Any] else {
        return .malformed(reason: "it is not a JSON object")
    }
    guard let rawText = object["text"] else {
        if jsonBoolean(object["ready"]) == true { return .ready }
        return .malformed(reason: "it has no \"text\"")
    }
    guard let text = rawText as? String else {
        return .malformed(reason: "its \"text\" is not a string")
    }
    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedText.isEmpty else { return .empty }

    let lang = (object["lang"] as? String)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .flatMap { $0.isEmpty ? nil : Locale(identifier: $0).identifier(.bcp47) }
    let confidence = finiteJSONNumber(object["confidence"])
        .flatMap { (0...1).contains($0) ? ChunkConfidence(mean: $0, min: $0) : nil }
    return .segment(TranscriptSegment(
        text: trimmedText,
        start: finiteJSONNumber(object["start"]),
        end: finiteJSONNumber(object["end"]),
        lang: lang,
        confidence: confidence
    ))
}

/// A finite JSON number. `JSONSerialization` decodes booleans as NSNumber too, so they
/// are told apart by their CF type.
private func finiteJSONNumber(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let double = number.doubleValue
    return double.isFinite ? double : nil
}

private func jsonBoolean(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

/// Splits a byte stream into lines at `\n`, dropping a `\r` before it. Bytes after the
/// last `\n` wait for the next read, so a line split across reads comes out whole.
struct LineFramer {
    private var pending = Data()

    mutating func append(_ bytes: Data) -> [Data] {
        pending.append(bytes)
        var lines: [Data] = []
        var start = pending.startIndex
        while let newline = pending[start...].firstIndex(of: 0x0A) {
            lines.append(Self.droppingCR(pending[start..<newline]))
            start = pending.index(after: newline)
        }
        pending.removeSubrange(pending.startIndex..<start)
        return lines
    }

    /// The unterminated last line at end of stream, if any.
    mutating func finish() -> Data? {
        defer { pending = Data() }
        return pending.isEmpty ? nil : Self.droppingCR(pending[...])
    }

    private static func droppingCR(_ line: Data.SubSequence) -> Data {
        Data(line.last == 0x0D ? line.dropLast() : line)
    }
}

// MARK: - Child process

/// One running engine command with its three pipes. Thread-safe.
final class ExternalEngineProcess: @unchecked Sendable {
    let pid: pid_t
    let stdoutFD: Int32
    let stderrFD: Int32
    private let stdinFD: Int32
    /// Serializes stdin writes and the close, off the cooperative pool, since a write
    /// blocks while the pipe is full.
    private let stdinQueue = DispatchQueue(label: "external-engine.stdin")
    private var stdinOpen = true

    private let lock = NSLock()
    private var waitStatus: Int32?
    private var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    private var terminating = false

    private init(pid: pid_t, stdinFD: Int32, stdoutFD: Int32, stderrFD: Int32) {
        self.pid = pid
        self.stdinFD = stdinFD
        self.stdoutFD = stdoutFD
        self.stderrFD = stderrFD
    }

    /// Start `executable` with `arguments`.
    ///
    /// The child gets a clean signal mask and default dispositions, because Escuta runs this
    /// from a dispatch worker with signals blocked and ignores SIGINT itself. It runs in
    /// its own process group, so a terminal Ctrl-C reaches only Escuta, which then stops the
    /// child through `terminate`, and a group signal also reaches whatever the command
    /// started. It inherits no descriptor but its three pipes, so one channel's child
    /// cannot hold another channel's stdin open.
    static func spawn(executable: String, arguments: [String]) throws -> ExternalEngineProcess {
        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        func closeAll() {
            for fd in stdinPipe + stdoutPipe + stderrPipe where fd >= 0 { close(fd) }
        }
        guard pipe(&stdinPipe) == 0, pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
            let reason = String(cString: strerror(errno))
            closeAll()
            throw AppError.externalEngineStartFailed(path: executable, reason: reason)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setpgroup(&attr, 0)
        posix_spawnattr_setflags(&attr, Int16(
            POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { for entry in argv { free(entry) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, environ)

        for fd in [stdinPipe[0], stdoutPipe[1], stderrPipe[1]] { close(fd) }
        guard rc == 0 else {
            for fd in [stdinPipe[1], stdoutPipe[0], stderrPipe[0]] { close(fd) }
            throw AppError.externalEngineStartFailed(path: executable, reason: String(cString: strerror(rc)))
        }
        // A child that dies while Escuta writes its stdin would otherwise raise SIGPIPE,
        // which kills Escuta. The write fails with EPIPE instead, and the exit is reported.
        _ = fcntl(stdinPipe[1], F_SETNOSIGPIPE, 1)
        for fd in [stdinPipe[1], stdoutPipe[0], stderrPipe[0]] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        let process = ExternalEngineProcess(
            pid: pid, stdinFD: stdinPipe[1], stdoutFD: stdoutPipe[0], stderrFD: stderrPipe[0])
        process.startReaper()
        return process
    }

    private func startReaper() {
        DispatchQueue.global().async { [self] in
            var status: Int32 = 0
            var reaped: pid_t
            repeat {
                reaped = waitpid(pid, &status, 0)
            } while reaped == -1 && errno == EINTR
            if reaped == -1 {
                // Not our child any more, so its status is unknown. Report a failure
                // rather than a clean exit.
                status = 0xff << 8
            }
            let waiters = lock.withLock {
                waitStatus = status
                defer { exitWaiters.removeAll() }
                return exitWaiters
            }
            for waiter in waiters { waiter.resume(returning: status) }
        }
    }

    /// The `waitpid` status once the child has exited and been reaped.
    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let status: Int32? = lock.withLock {
                if let waitStatus { return waitStatus }
                exitWaiters.append(continuation)
                return nil
            }
            if let status { continuation.resume(returning: status) }
        }
    }

    var hasExited: Bool { lock.withLock { waitStatus != nil } }

    /// Escuta asked the child to stop, so its exit is not a failure.
    var terminationRequested: Bool { lock.withLock { terminating } }

    /// Mark the child as stopping and send SIGTERM to its process group. Returns at once.
    func requestTermination() {
        let signal = lock.withLock {
            terminating = true
            // A reaped pid can be reused, so it is never signalled.
            return waitStatus == nil
        }
        if signal { killpg(pid, SIGTERM) }
    }

    /// SIGTERM, then SIGKILL if the child is still running after `grace`. Returns once
    /// it has been reaped.
    func terminate(grace: Duration) async {
        requestTermination()
        let deadline = ContinuousClock.now + grace
        while !hasExited, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if !hasExited { killpg(pid, SIGKILL) }
        _ = await waitForExit()
    }

    /// Write all of `bytes` to the child's stdin. False when the child no longer reads
    /// it or stdin is closed.
    func write(_ bytes: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            stdinQueue.async { [self] in
                continuation.resume(returning: stdinOpen && writeAll(bytes))
            }
        }
    }

    private func writeAll(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(stdinFD, base + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    /// Close stdin, which tells the child the input has ended. Idempotent.
    func closeStdin() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stdinQueue.async { [self] in
                if stdinOpen {
                    close(stdinFD)
                    stdinOpen = false
                }
                continuation.resume()
            }
        }
    }

    /// Read `fd` to end of file on a dispatch thread, handing each line to `onLine` in
    /// order, then close it.
    func pumpLines(from fd: Int32, _ onLine: @escaping @Sendable (Data) -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                var framer = LineFramer()
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = read(fd, &buffer, buffer.count)
                    if count > 0 {
                        for line in framer.append(Data(buffer[0..<count])) { onLine(line) }
                    } else if count < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                if let last = framer.finish() { onLine(last) }
                close(fd)
                continuation.resume()
            }
        }
    }
}

/// The children of one engine, so shutdown can reach every channel's child.
final class ExternalEngineChildren: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [pid_t: ExternalEngineProcess] = [:]
    private var shutDown = false

    /// False once shutdown has run, in which case the caller stops the child itself.
    func insert(_ process: ExternalEngineProcess) -> Bool {
        lock.withLock {
            guard !shutDown else { return false }
            running[process.pid] = process
            return true
        }
    }

    func remove(_ process: ExternalEngineProcess) {
        _ = lock.withLock { running.removeValue(forKey: process.pid) }
    }

    /// Stop every child at once and return when all are reaped. Idempotent.
    func terminateAll(grace: Duration) async {
        let all = lock.withLock {
            shutDown = true
            return Array(running.values)
        }
        await withTaskGroup(of: Void.self) { group in
            for process in all {
                group.addTask { await process.terminate(grace: grace) }
            }
        }
    }
}

/// The last `capacity` lines of a child's stderr, for the error that reports its exit.
final class LineTail: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var buffer: [String] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    func append(_ line: String) {
        lock.withLock {
            buffer.append(line)
            if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        }
    }

    var lines: [String] { lock.withLock { buffer } }
}

/// True for the first `claim` only.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}

/// Resolve the command of `external:<cmd>` against this process's `PATH`.
func resolveExternalEngineExecutable(_ command: String) throws -> String {
    try resolveExternalEngineExecutable(command, searchPath: ProcessInfo.processInfo.environment["PATH"])
}

/// The command of an external engine. A run fails before any capture when it cannot run.
struct ExternalCommand: Dependency {
    /// The text after `external:`, as typed.
    let command: String

    var name: String { "external engine \(command)" }

    func check() async throws -> Bool {
        _ = try resolveExternalEngineExecutable(command)
        return true
    }
}
