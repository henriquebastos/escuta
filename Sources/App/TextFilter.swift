import Foundation
import Darwin

/// The child process of `--text-filter CMD`. One runs for the whole run, and it can
/// change or drop each finalized segment before translation and output.
///
/// Escuta writes one JSON line per segment to the command's stdin,
/// `{"id":N,"channel":"mic","lang":"en-US","text":"...","audio":{"start":S,"end":E}}`,
/// with `audio` only when the segment has a span. The command answers each line with one
/// line, `{"id":N,"text":"..."}`, in the same order. An empty text drops the segment.
/// Its stderr lines go to Escuta's stderr as `[text-filter] <line>`. Any other answer, or an
/// exit before Escuta closed its stdin, fails the run with `AppError.textFilterFailed`.
///
/// The filter answers in the order Escuta wrote, which is one order across the channels, so
/// `commit` runs in that order, one segment at a time. The caller assigns `seq` inside
/// `commit`, which keeps `seq` contiguous when a segment is dropped and keeps the commit
/// order of the renderer.
final class TextFilter: @unchecked Sendable {
    /// How long the command gets to exit after SIGTERM before it gets SIGKILL.
    static let terminationGrace = Duration.seconds(2)

    /// As typed, so an error names what the user gave.
    let command: String
    private let searchPath: String?
    private let log: @Sendable (Event) -> Void
    private let trace: @Sendable (Event) -> Void

    private let lock = NSLock()
    private var process: ExternalEngineProcess?
    private var lines: AsyncStream<Data>.Continuation?
    private var nextID = 0
    private var pending: [Pending] = []
    private var inputClosed = false
    /// Set by `shutdown()`, so a filter that never started stays stopped.
    private var stopped = false
    private var failure: AppError?
    private var ended = false
    private var endWaiters: [CheckedContinuation<Void, Never>] = []
    private let stderrTail = LineTail(capacity: 5)

    /// A segment written to the command that waits for its answer.
    private struct Pending {
        let id: Int
        let channel: AudioChannel
        let sent: ContinuousClock.Instant
        let commit: @Sendable (String) async -> Void
        /// Nil once the waiting caller was cancelled, so its answer commits nothing.
        var continuation: CheckedContinuation<Void, Error>?
    }

    init(
        command: String,
        searchPath: String? = ProcessInfo.processInfo.environment["PATH"],
        log: @escaping @Sendable (Event) -> Void = { report($0) },
        trace: @escaping @Sendable (Event) -> Void = { report($0) }
    ) {
        self.command = command
        self.searchPath = searchPath
        self.log = log
        self.trace = trace
    }

    /// Resolved as the command of `external:<cmd>` is, with errors that name the filter.
    func executablePath() throws -> String {
        do {
            return try resolveExternalEngineExecutable(command, searchPath: searchPath)
        } catch AppError.externalEngineNotFound(_, let searchedPATH) {
            throw AppError.textFilterNotFound(command: command, searchedPATH: searchedPATH)
        } catch AppError.externalEngineNotExecutable(let path) {
            throw AppError.textFilterNotExecutable(path: path)
        }
    }

    var dependency: any Dependency { TextFilterCommand(filter: self) }

    /// Start the command. Called once per run, before any segment. Throws
    /// `CancellationError` once `closeInput()` or `shutdown()` has run, since a Ctrl-C
    /// can come before the run starts the filter.
    func start() throws {
        let path = try executablePath()
        // One writer keeps stdin in the order the ids were given.
        let (stream, lines) = AsyncStream<Data>.makeStream()
        // The check and the spawn hold the lock together, so a shutdown cannot fall
        // between them and miss the process.
        let process: ExternalEngineProcess = try lock.withLock {
            if inputClosed || stopped { throw CancellationError() }
            let process: ExternalEngineProcess
            do {
                process = try ExternalEngineProcess.spawn(executable: path, arguments: [])
            } catch AppError.externalEngineStartFailed(_, let reason) {
                throw AppError.textFilterFailed(filter: command, reason: "could not start (\(reason))", stderrTail: [])
            }
            self.process = process
            self.lines = lines
            return process
        }
        Task.detached {
            for await line in stream {
                // A child that stopped reading has exited or closed stdin, which the
                // session reports.
                guard await process.write(line) else { break }
            }
            await process.closeStdin()
        }
        Task.detached { await self.runSession(process) }
    }

    /// Write `segment` to the command and wait for its answer. When the answer has text,
    /// `commit` gets it before this returns, in the order the segments were written.
    /// A dropped segment returns without calling `commit`. Throws the filter's failure.
    func filter(_ segment: TextFilterSegment, commit: @escaping @Sendable (String) async -> Void) async throws {
        let ticket = Ticket()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let refusal: Error? = lock.withLock {
                    if let failure { return failure }
                    if ticket.cancelled { return CancellationError() }
                    // Closed input or an ended filter only happen while Escuta shuts down.
                    guard let lines, !inputClosed, !ended else { return CancellationError() }
                    let id = nextID
                    nextID += 1
                    ticket.id = id
                    pending.append(Pending(
                        id: id, channel: segment.channel, sent: .now, commit: commit, continuation: continuation))
                    lines.yield(textFilterInputLine(id: id, segment: segment))
                    return nil
                }
                if let refusal { continuation.resume(throwing: refusal) }
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
                ticket.cancelled = true
                guard let id = ticket.id, let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
                defer { pending[index].continuation = nil }
                return pending[index].continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    /// No segment follows. The command's stdin closes once the writer has written every
    /// line, so the command answers the last ones and exits. Idempotent.
    func closeInput() {
        let lines: AsyncStream<Data>.Continuation? = lock.withLock {
            inputClosed = true
            return self.lines
        }
        lines?.finish()
    }

    /// Close the input and wait until the command has exited. Throws its failure.
    func finish() async throws {
        closeInput()
        try await waitUntilEnded()
    }

    /// Wait until the command has exited and its session has ended. Throws its failure
    /// as soon as there is one, so a run can fail while no segment waits.
    func waitUntilEnded() async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock {
                if ended || failure != nil { return true }
                endWaiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
        if let failure = lock.withLock({ failure }) { throw failure }
    }

    /// True when the command ended within `timeout`, or never started. For the Ctrl-C
    /// drain.
    func waitForEnd(timeout: Duration, clock: any DeadlineClock = ContinuousDeadlineClock()) async -> Bool {
        if lock.withLock({ process == nil }) { return true }
        let deadline = clock.now + timeout
        // A cancelled caller stops at once, since a test clock may never reach the deadline.
        while clock.now < deadline, !Task.isCancelled {
            if lock.withLock({ ended }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return lock.withLock { ended }
    }

    /// SIGTERM the command, then SIGKILL after `terminationGrace`, and return once it is
    /// reaped. A segment that still waits gets `CancellationError`. Idempotent.
    func shutdown() async {
        let process: ExternalEngineProcess? = lock.withLock {
            stopped = true
            return self.process
        }
        guard let process else { return }
        await process.terminate(grace: Self.terminationGrace)
        _ = await waitForEnd(timeout: Self.terminationGrace)
    }

    // MARK: - Session

    private func runSession(_ process: ExternalEngineProcess) async {
        let stderrTail = stderrTail
        let log = log
        async let stderrDone: Void = process.pumpLines(from: process.stderrFD) { line in
            let text = String(decoding: line, as: UTF8.self)
            stderrTail.append(text)
            log(.childLine(source: "text-filter", channel: nil, prefix: "[text-filter]", line: text))
        }
        let (replies, replySink) = AsyncStream<Data>.makeStream()
        @Sendable func pumpStdout() async {
            await process.pumpLines(from: process.stdoutFD) { replySink.yield($0) }
            replySink.finish()
        }
        async let stdoutDone: Void = pumpStdout()

        for await line in replies {
            if lock.withLock({ failure != nil }) { continue }
            await handleAnswer(line, process: process)
        }
        await stdoutDone

        // A command that closed stdout but keeps running is stopped, so the run does not
        // wait for it forever.
        var stoppedByVo = false
        let deadline = ContinuousClock.now + Self.terminationGrace
        while !process.hasExited, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if !process.hasExited {
            stoppedByVo = !process.terminationRequested
            await process.terminate(grace: Self.terminationGrace)
        }
        let status = await process.waitForExit()
        await stderrDone

        let (inputClosed, firstUnanswered) = lock.withLock { (self.inputClosed, pending.first?.id) }
        if process.terminationRequested && !stoppedByVo {
            // Escuta stopped it (shutdown, or a failure already reported).
            end(throwing: nil)
        } else if stoppedByVo && (!inputClosed || firstUnanswered != nil) {
            end(throwing: filterFailure("closed its stdout before its input ended"))
        } else if !stoppedByVo && status != 0 {
            end(throwing: filterFailure(describeWaitStatus(status)))
        } else if !inputClosed {
            end(throwing: filterFailure("\(describeWaitStatus(status)) before its input ended"))
        } else if let firstUnanswered {
            end(throwing: filterFailure("\(describeWaitStatus(status)) before it answered segment id \(firstUnanswered)"))
        } else {
            end(throwing: nil)
        }
    }

    /// Match one stdout line to the oldest waiting segment and commit it.
    private func handleAnswer(_ line: Data, process: ExternalEngineProcess) async {
        let id: Int
        let text: String
        switch parseTextFilterAnswer(line) {
        case .answer(let answeredID, let answeredText):
            id = answeredID
            text = answeredText
        case .malformed(let reason):
            fail(filterFailure("wrote a stdout line that is not an answer, \(reason): \(linePreview(line))"), process: process)
            return
        }

        let taken: Result<Pending, AppError> = lock.withLock {
            guard let head = pending.first else {
                return .failure(filterFailure("answered id \(id) while no segment waited for an answer"))
            }
            guard head.id == id else {
                return .failure(filterFailure("answered id \(id) where Escuta expected id \(head.id)"))
            }
            return .success(pending.removeFirst())
        }
        let entry: Pending
        switch taken {
        case .success(let head): entry = head
        case .failure(let error):
            fail(error, process: process)
            return
        }

        let seconds = (ContinuousClock.now - entry.sent) / .seconds(1)
        trace(.trace(
            "text-filter",
            channel: entry.channel,
            fields: ["id": .int(entry.id), "seconds": .seconds(seconds), "dropped": .bool(text.isEmpty)],
            line: String(
                format: "escuta trace: text-filter id=%d channel=%@ time=%.3f dropped=%@",
                entry.id, entry.channel.rawValue, seconds, text.isEmpty ? "true" : "false")))
        guard let continuation = entry.continuation else { return }
        if !text.isEmpty { await entry.commit(text) }
        continuation.resume()
    }

    private func filterFailure(_ reason: String) -> AppError {
        .textFilterFailed(filter: command, reason: reason, stderrTail: stderrTail.lines)
    }

    /// Record the first failure, fail every waiting segment, and stop the command.
    private func fail(_ error: AppError, process: ExternalEngineProcess) {
        end(throwing: error, markEnded: false)
        process.requestTermination()
        Task { await process.terminate(grace: Self.terminationGrace) }
    }

    /// Fail or cancel every waiting segment and wake the waiters. `markEnded` is false
    /// for a failure seen while the command still runs, which ends once it is reaped.
    private func end(throwing error: AppError?, markEnded: Bool = true) {
        let (waiting, waiters, outcome): ([Pending], [CheckedContinuation<Void, Never>], Error) = lock.withLock {
            if failure == nil, let error { failure = error }
            if markEnded { ended = true }
            let waiting = pending
            pending.removeAll()
            let waiters = endWaiters
            endWaiters.removeAll()
            return (waiting, waiters, failure ?? CancellationError())
        }
        for entry in waiting { entry.continuation?.resume(throwing: outcome) }
        for waiter in waiters { waiter.resume() }
    }
}

/// The id a waiting `filter` call got, for its cancellation handler. Guarded by the
/// filter's lock.
private final class Ticket: @unchecked Sendable {
    var id: Int?
    var cancelled = false
}

/// What the filter reads about one segment.
struct TextFilterSegment: Sendable {
    let channel: AudioChannel
    /// BCP-47, the `src.lang` the record gets.
    let lang: String
    let text: String
    /// Seconds on the session timeline. Both or neither, as in the record's `audio`.
    let start: Double?
    let end: Double?
}

/// One stdin line, with its `\n`. Keys come in a fixed order for readers that match text,
/// and the offsets are rounded to milliseconds as in the JSONL record.
func textFilterInputLine(id: Int, segment: TextFilterSegment) -> Data {
    var line = "{\"id\":\(id),\"channel\":\(jsonString(segment.channel.rawValue))"
    line += ",\"lang\":\(jsonString(segment.lang)),\"text\":\(jsonString(segment.text))"
    if let start = segment.start, let end = segment.end, start.isFinite, end.isFinite {
        line += ",\"audio\":{\"start\":\(milliseconds(start)),\"end\":\(milliseconds(end))}"
    }
    line += "}\n"
    return Data(line.utf8)
}

private func jsonString(_ value: String) -> String {
    let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
}

private func milliseconds(_ seconds: Double) -> String {
    "\(Decimal(Int((seconds * 1000).rounded())) / 1000)"
}

/// What one stdout line of the filter says.
enum TextFilterAnswer: Equatable {
    /// `text` without surrounding whitespace. Empty drops the segment.
    case answer(id: Int, text: String)
    case malformed(reason: String)
}

/// Parse one stdout line, without its line terminator.
func parseTextFilterAnswer(_ line: Data) -> TextFilterAnswer {
    guard let root = try? JSONSerialization.jsonObject(with: line) else {
        return .malformed(reason: "it is not JSON")
    }
    guard let object = root as? [String: Any] else {
        return .malformed(reason: "it is not a JSON object")
    }
    guard let rawID = object["id"] else {
        return .malformed(reason: "it has no \"id\"")
    }
    guard let number = rawID as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          number.doubleValue.rounded() == number.doubleValue, abs(number.doubleValue) < 1e15
    else {
        return .malformed(reason: "its \"id\" is not an integer")
    }
    guard let rawText = object["text"] else {
        return .malformed(reason: "it has no \"text\"")
    }
    guard let text = rawText as? String else {
        return .malformed(reason: "its \"text\" is not a string")
    }
    return .answer(id: Int(number.doubleValue), text: text.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// The filter command. A run fails before any capture when it cannot run.
struct TextFilterCommand: Dependency {
    let filter: TextFilter

    var name: String { "text filter \(filter.command)" }

    func check() async throws -> Bool {
        _ = try filter.executablePath()
        return true
    }
}
