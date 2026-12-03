import ArgumentParser
import Foundation

/// The name before every stderr notice. Item B renames vo to escuta, and this is the
/// one place that has to change for the notices.
let toolName = "escuta"

/// Version of the stdout record shape. A reader checks it before it reads a record.
let eventSchemaVersion = 1

// MARK: - Types and selection

/// The type of a stdout record (`docs/componentization.md`, 7.2.7).
enum EventType: String, CaseIterable, Sendable {
    case session
    case download
    case prepared
    case ready
    case capture
    case speakerApp = "speaker-app"
    case speech
    case segment
    case summary
    case warning
    case error
    case end
    case level
    case partial
    case utterance
    case vad
    case latency
    case log
    case trace

    /// What stdout carries without `--events`.
    static let defaultSelection: Set<EventType> = [
        .session, .download, .prepared, .ready, .capture, .speakerApp, .speech,
        .segment, .summary, .warning, .error, .end,
    ]

    /// Every name `--events` takes, the types and the two group names.
    static var selectionNames: [String] { ["default", "all"] + allCases.map(\.rawValue) }

    /// Parse an `--events` value. The list replaces the default. `default` and `all`
    /// name groups. `end` is always written, so it is in every selection.
    static func parseSelection(_ list: String) throws -> Set<EventType> {
        var selection: Set<EventType> = [.end]
        let names = list.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        for name in names {
            switch name {
            case "default": selection.formUnion(defaultSelection)
            case "all": selection.formUnion(allCases)
            default:
                guard let type = EventType(rawValue: name) else {
                    let shown = name.isEmpty ? "an empty name" : "\"\(name)\""
                    throw ValidationError("--events has \(shown). Valid names: \(selectionNames.joined(separator: ", ")).")
                }
                selection.insert(type)
            }
        }
        return selection
    }
}

// MARK: - Record values

/// A value of a stdout record. Sendable, so an event can cross to the writer thread.
indirect enum EventValue: Sendable, Equatable {
    case string(String)
    case int(Int)
    /// Rounded to `places` decimals, so 0.948 is not written as 0.94799999999999995.
    /// A value that is not finite is written as null.
    case number(Double, places: Int)
    case bool(Bool)
    case null
    case array([EventValue])
    case object([String: EventValue])

    /// Seconds and offsets, in milliseconds as the segment's `audio`.
    static func seconds(_ value: Double) -> EventValue { .number(value, places: 3) }

    static func optional(_ value: String?) -> EventValue { value.map { .string($0) } ?? .null }

    var jsonObject: Any {
        switch self {
        case .string(let value): return value
        case .int(let value): return value
        case .number(let value, let places):
            guard value.isFinite else { return NSNull() }
            let scaled = (value * pow(10, Double(places))).rounded()
            // Int(_:) traps beyond its range, and no time or level gets near it.
            guard abs(scaled) < 9e15 else { return NSDecimalNumber(string: String(value)) }
            return Decimal(Int(scaled)) / pow(Decimal(10), places)
        case .bool(let value): return value
        case .null: return NSNull()
        case .array(let values): return values.map(\.jsonObject)
        case .object(let fields): return fields.mapValues(\.jsonObject)
        }
    }
}

// MARK: - Event

/// The level of a stderr notice.
enum NoticeLevel: String, Sendable {
    case error
    case warning
    case info
}

/// The variable that makes stderr show a trace.
enum TraceGate: Sendable {
    /// `ESCUTA_TRACE=1`
    case trace
    /// `ESCUTA_TRACE_VAD=1`
    case vad
    /// `ESCUTA_TRACE_LEVEL=1`
    case level
    /// `ESCUTA_TRACE_REALTIME=1`
    case realtime
}

/// Which traces stderr shows.
struct TraceGates: Sendable, Equatable {
    var trace = false
    var vad = false
    var level = false
    var realtime = false

    static let none = TraceGates()

    init(trace: Bool = false, vad: Bool = false, level: Bool = false, realtime: Bool = false) {
        self.trace = trace
        self.vad = vad
        self.level = level
        self.realtime = realtime
    }

    init(environment: [String: String]) {
        self.init(
            trace: environment["ESCUTA_TRACE"] == "1",
            vad: environment["ESCUTA_TRACE_VAD"] == "1",
            level: environment["ESCUTA_TRACE_LEVEL"] == "1",
            realtime: environment["ESCUTA_TRACE_REALTIME"] == "1"
        )
    }

    static var environment: TraceGates {
        TraceGates(environment: ProcessInfo.processInfo.environment)
    }

    func shows(_ gate: TraceGate) -> Bool {
        switch gate {
        case .trace: trace
        case .vad: vad
        case .level: level
        case .realtime: realtime
        }
    }
}

/// One stderr line of an event.
enum StderrLine: Sendable, Equatable {
    /// `vo: <level>: <message> [<code>]`.
    case notice(NoticeLevel, String, code: String)
    /// A `escuta trace` line, shown only when its variable is set. Kept byte for byte,
    /// because the bench scripts and vo-dictate parse it.
    case trace(TraceGate, String)
    /// A child process's own stderr line with its prefix.
    case child(String)

    func rendered(gates: TraceGates) -> String? {
        switch self {
        case .notice(let level, let message, let code):
            return "\(toolName): \(level.rawValue): \(singleLine(message)) [\(code)]"
        case .trace(let gate, let line):
            return gates.shows(gate) ? line : nil
        case .child(let line):
            return line
        }
    }
}

/// One report. stdout writes it as a record when its type is selected, and stderr
/// writes its lines.
struct Event: Sendable {
    let type: EventType
    var timestamp: Date = Date()
    var channel: AudioChannel? = nil
    var fields: [String: EventValue] = [:]
    var stderr: [StderrLine] = []

    /// The stdout record. The keys are sorted, so a run gives the same bytes each time.
    var jsonLine: String {
        var object = fields.mapValues(\.jsonObject)
        object["v"] = eventSchemaVersion
        object["type"] = type.rawValue
        object["timestamp"] = formatEventTimestamp(timestamp)
        if let channel { object["channel"] = channel.rawValue }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8)
        else {
            // Every value comes from EventValue, which JSONSerialization always takes.
            preconditionFailure("event \(type.rawValue) has a value JSON cannot hold")
        }
        return line
    }
}

nonisolated(unsafe) private let eventTimestampFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = .current
    return formatter
}()

/// Local time with its offset, as the segments have it, so TTY and JSONL show the same
/// wall clock. `ISO8601DateFormatter.string(from:)` is thread-safe.
func formatEventTimestamp(_ date: Date) -> String {
    eventTimestampFormatter.string(from: date)
}

// MARK: - Common events

extension Event {
    /// The text of its stderr lines, without the notice prefix, level and code. Tests
    /// read it.
    var text: String {
        stderr.map { line in
            switch line {
            case .notice(_, let message, _): message
            case .trace(_, let line): line
            case .child(let line): line
            }
        }.joined(separator: "\n")
    }

    static func warning(_ code: String, _ message: String, hint: String? = nil, channel: AudioChannel? = nil) -> Event {
        var fields: [String: EventValue] = ["code": .string(code), "message": .string(message)]
        if let hint { fields["hint"] = .string(hint) }
        return Event(type: .warning, channel: channel, fields: fields, stderr: [.notice(.warning, message, code: code)])
    }
}

// MARK: - Lifecycle events

extension Event {
    /// A dependency fetch starts. Its stderr line is the one notice of a download.
    static func downloadStarted(_ names: [String]) -> Event {
        Event(
            type: .download,
            fields: ["state": "start", "dependencies": .array(names.map { .string($0) })],
            stderr: [.notice(.info, "Downloading \(spokenList(names))… (first run only)", code: "download")]
        )
    }

    static func downloadEnded(_ names: [String], seconds: Double) -> Event {
        Event(type: .download, fields: [
            "state": "end", "dependencies": .array(names.map { .string($0) }), "seconds": .seconds(seconds),
        ])
    }

    static func prepared(engine: String, seconds: Double) -> Event {
        Event(
            type: .prepared,
            fields: ["engine": .string(engine), "seconds": .seconds(seconds)],
            stderr: [.trace(.trace, String(format: "escuta trace: engine=%@ prepare=%.3f", engine, seconds))]
        )
    }

    /// A channel can take speech. `trace` is the `ESCUTA_TRACE` ready line, which a live
    /// channel writes here and a file channel when its engine is ready.
    static func ready(channel: AudioChannel, seconds: Double, sessionStart: Date, trace: String?) -> Event {
        Event(
            type: .ready,
            channel: channel,
            fields: ["seconds": .seconds(seconds), "session_start": .string(formatEventTimestamp(sessionStart))],
            stderr: trace.map { [.trace(.trace, $0)] } ?? []
        )
    }

    /// The segmenter opened or closed an utterance.
    static func speech(channel: AudioChannel, _ boundary: SpeechBoundary) -> Event {
        switch boundary {
        case .started(let start):
            return Event(type: .speech, channel: channel, fields: ["state": "start", "start": .seconds(start)])
        case .ended(let start, let end, let cut):
            return Event(type: .speech, channel: channel, fields: [
                "state": "end", "start": .seconds(start), "end": .seconds(end), "cut": .string("\(cut)"),
            ])
        }
    }

    /// A line a child process wrote to stderr. stderr shows it with its prefix.
    static func childLine(source: String, channel: AudioChannel?, prefix: String, line: String) -> Event {
        Event(
            type: .log,
            channel: channel,
            fields: ["source": .string(source), "line": .string(line)],
            stderr: [.child("\(prefix) \(line)")]
        )
    }

    /// One of the other `ESCUTA_TRACE` timings, as a `trace` record with `name`.
    static func trace(_ name: String, channel: AudioChannel? = nil, fields: [String: EventValue] = [:], line: String) -> Event {
        var fields = fields
        fields["name"] = .string(name)
        return Event(type: .trace, channel: channel, fields: fields, stderr: [.trace(.trace, line)])
    }

    /// The engine of a file run finished its warm-up. Its line is the file ready line
    /// of `ESCUTA_TRACE`, which `scripts/bench.sh` reads.
    static func engineReady(engine: String, channel: AudioChannel, seconds: Double) -> Event {
        .trace(
            "engine-ready",
            channel: channel,
            fields: ["seconds": .seconds(seconds)],
            line: String(format: "escuta trace: engine=%@ channel=%@ ready=%.3f", engine, channel.rawValue, seconds))
    }

    /// The wall-clock time from the end of a segment's speech to its line, with
    /// `ESCUTA_TRACE_REALTIME=1`.
    static func latency(engine: String, channel: AudioChannel, end: Double, latency: Double, eof: Bool, text: String) -> Event {
        Event(
            type: .latency,
            channel: channel,
            fields: ["end": .seconds(end), "latency": .seconds(latency), "eof": .bool(eof), "text": .string(text)],
            stderr: [.trace(.realtime, String(
                format: "escuta trace: engine=%@ channel=%@ realtime end=%.3f latency=%.3f eof=%@ text=%@",
                engine, channel.rawValue, end, latency, eof ? "true" : "false", text.debugDescription))]
        )
    }
}

// MARK: - Output

/// Where the stdout records go. `write` may block, and it runs on the writer thread.
protocol EventOutput: Sendable {
    /// Writes one line and its newline. False when the reader is gone, after which no
    /// more lines are written.
    func write(_ line: String) -> Bool
}

/// Writes to a file descriptor, by default stdout.
struct FileDescriptorEventOutput: EventOutput {
    let descriptor: Int32

    init(descriptor: Int32 = STDOUT_FILENO) {
        self.descriptor = descriptor
        // A reader that closed stdout (`vo --json | jq`, with jq stopped first) would
        // raise SIGPIPE, which macOS sends to the process, and kill vo in the middle
        // of its drain. With this flag the write fails with EPIPE instead.
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
    }

    func write(_ line: String) -> Bool {
        var bytes = Array((line + "\n").utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeMutableBytes { buffer in
                Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }
}

func writeStandardError(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}

// MARK: - Reporter

/// The one place that writes events. Each report reaches stdout when its type is
/// selected and stderr as its human lines, so no report goes only to stderr.
///
/// stdout has one queue for every record, so a segment keeps its commit order relative
/// to the events, and one writer thread empties it. A slow reader then delays no
/// caller. The queue keeps at most `levelCapacity` level records and drops the oldest,
/// so a stalled reader cannot hold the level without bound, while it still gets every
/// other record.
final class EventReporter: @unchecked Sendable {
    let selection: Set<EventType>
    let gates: TraceGates
    let writesStdout: Bool

    private let stderr: @Sendable (String) -> Void
    private let observer: (@Sendable (Event) -> Void)?
    private let writer: StdoutWriter?
    private let lock = NSLock()
    // Guarded by `lock`.
    private var held: [Event] = []
    private var open: Bool
    private var ended = false

    /// `output` nil reports on stderr only (the TTY view, `--doctor`, tests). With
    /// `holdsUntilSession`, records before `session` or a startup `error` wait, so
    /// `session` is the first record. `observer` sees every event, for tests.
    init(
        output: EventOutput?,
        selection: Set<EventType> = EventType.defaultSelection,
        gates: TraceGates = .environment,
        holdsUntilSession: Bool = true,
        levelCapacity: Int = 64,
        stderr: @escaping @Sendable (String) -> Void = writeStandardError,
        observer: (@Sendable (Event) -> Void)? = nil
    ) {
        self.observer = observer
        self.selection = selection.union([.end])
        self.gates = gates
        self.writesStdout = output != nil
        self.stderr = stderr
        // Only a selected `session` can open the queue, so without one nothing waits.
        self.open = !holdsUntilSession || !self.selection.contains(.session)
        self.writer = output.map { StdoutWriter(output: $0, levelCapacity: levelCapacity) }
    }

    deinit {
        writer?.close()
    }

    /// True when stdout takes records of `type`.
    func selects(_ type: EventType) -> Bool { writesStdout && selection.contains(type) }

    /// True when anyone reads an event of `type` whose stderr line is the trace behind
    /// `gate`, so a caller can skip the work of building it.
    func wants(_ type: EventType, trace gate: TraceGate) -> Bool {
        selects(type) || gates.shows(gate)
    }

    /// Level records dropped so far because the reader was behind.
    var levelsDropped: Int { writer?.droppedLevels ?? 0 }

    /// True once the writer thread has ended, after `end` or when the reporter is gone.
    var writerEnded: Bool { writer?.threadEnded ?? true }

    func report(_ event: Event) {
        observer?(event)
        for line in event.stderr {
            if let rendered = line.rendered(gates: gates) { stderr(rendered) }
        }
        guard let writer, selects(event.type) else { return }
        lock.lock()
        defer { lock.unlock() }
        // A record after `end` would break the rule that `end` is last.
        if ended { return }
        if !open {
            switch event.type {
            case .session:
                open = true
                writer.push(event)
                held.forEach(writer.push)
                held = []
            case .error, .end:
                open = true
                held.forEach(writer.push)
                held = []
                writer.push(event)
            default:
                held.append(event)
            }
        } else {
            writer.push(event)
        }
        if event.type == .end {
            ended = true
            // Nothing follows `end`, so the thread can stop once it has written it.
            writer.close()
        }
    }

    /// Waits until the writer has written every queued record. False when `timeout`
    /// passed first. Returns at once without stdout.
    @discardableResult
    func finish(timeout: Duration? = nil) -> Bool {
        writer?.finish(timeout: timeout) ?? true
    }
}

/// The stdout queue and its thread. The thread ends once it is closed and empty.
private final class StdoutWriter: @unchecked Sendable {
    private let levelCapacity: Int
    private let condition = NSCondition()
    // Guarded by `condition`.
    private var queue: [(line: String, isLevel: Bool)] = []
    private var queuedLevels = 0
    private var writing = false
    private var closed = false
    private var ended = false
    private var dropped = 0

    init(output: EventOutput, levelCapacity: Int) {
        self.levelCapacity = max(1, levelCapacity)
        // The thread holds the writer, not the reporter, so the reporter can go away
        // and close it.
        let thread = Thread { [self] in writeLoop(output) }
        thread.name = "events"
        thread.start()
    }

    var droppedLevels: Int { condition.withLock { dropped } }
    var threadEnded: Bool { condition.withLock { ended } }

    func push(_ event: Event) {
        let isLevel = event.type == .level
        let line = event.jsonLine
        condition.lock()
        defer { condition.unlock() }
        if isLevel, queuedLevels >= levelCapacity,
           let oldest = queue.firstIndex(where: { $0.isLevel }) {
            queue.remove(at: oldest)
            queuedLevels -= 1
            dropped += 1
        }
        queue.append((line, isLevel))
        if isLevel { queuedLevels += 1 }
        condition.broadcast()
    }

    func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    func finish(timeout: Duration?) -> Bool {
        let deadline = timeout.map { Date(timeIntervalSinceNow: $0 / .seconds(1)) }
        condition.lock()
        defer { condition.unlock() }
        while !queue.isEmpty || writing {
            if let deadline {
                if !condition.wait(until: deadline) { return queue.isEmpty && !writing }
            } else {
                condition.wait()
            }
        }
        return true
    }

    private func writeLoop(_ output: EventOutput) {
        var readerGone = false
        while true {
            condition.lock()
            while queue.isEmpty && !closed { condition.wait() }
            if queue.isEmpty {
                ended = true
                condition.broadcast()
                condition.unlock()
                return
            }
            let entry = queue.removeFirst()
            if entry.isLevel { queuedLevels -= 1 }
            writing = true
            condition.unlock()
            // A reader that closed stdout gets nothing more, and finish() still returns.
            if !readerGone { readerGone = !output.write(entry.line) }
            condition.lock()
            writing = false
            condition.broadcast()
            condition.unlock()
        }
    }
}

extension EventValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
}

// MARK: - The run's reporter

/// The reporter of the run. Code with no reporter of its own reports here. Until the
/// run installs its own, it reports on stderr only.
enum Events {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reporter = EventReporter(output: nil, holdsUntilSession: false)

    static var current: EventReporter {
        get { lock.withLock { reporter } }
        set { lock.withLock { reporter = newValue } }
    }
}

/// Report to the run's reporter.
func report(_ event: Event) {
    Events.current.report(event)
}

// MARK: - Errors and the end

/// What an `error` record and its stderr line say about an error.
struct ErrorReport: Sendable, Equatable {
    let code: String
    let message: String
    var hint: String? = nil
    /// The last stderr lines of a child process that failed.
    var childStderr: [String] = []
}

/// An error that names its own code and advice.
protocol ReportableError: Error {
    var errorReport: ErrorReport { get }
}

func errorReport(for error: Error) -> ErrorReport {
    switch error {
    case let reportable as ReportableError:
        return reportable.errorReport
    case let validation as ValidationError:
        return ErrorReport(code: "invalid-arguments", message: validation.message, hint: "Run vo --help.")
    default:
        return ErrorReport(code: "unexpected-error", message: describeError(error))
    }
}

/// Why the run ended.
enum EndReason: String, Sendable {
    case inputEnded = "input-ended"
    case interrupted
    case error
}

extension Event {
    static func failure(_ error: Error) -> Event {
        failure(errorReport(for: error))
    }

    static func failure(_ report: ErrorReport) -> Event {
        var fields: [String: EventValue] = ["code": .string(report.code), "message": .string(report.message)]
        if let hint = report.hint { fields["hint"] = .string(hint) }
        if !report.childStderr.isEmpty { fields["stderr"] = .array(report.childStderr.map { .string($0) }) }
        let line = [report.message, report.hint].compactMap { $0 }.joined(separator: " ")
        return Event(type: .error, fields: fields, stderr: [.notice(.error, line, code: report.code)])
    }

    /// `drainSeconds` is set when a drain ran to its end or its timeout, and nil after a
    /// second interrupt. `transcript` is where the transcript was saved or kept, and
    /// `transcriptNotice` the stderr line that says so when no other view shows it.
    static func end(
        _ reason: EndReason,
        drained: Bool,
        drainSeconds: Double? = nil,
        transcript: String? = nil,
        transcriptNotice: String? = nil
    ) -> Event {
        var fields: [String: EventValue] = [
            "reason": .string(reason.rawValue),
            "drained": .bool(drained),
            "transcript": .optional(transcript),
        ]
        var stderr: [StderrLine] = []
        if let transcriptNotice { stderr.append(.notice(.info, transcriptNotice, code: "transcript")) }
        if reason == .interrupted {
            fields["drain_seconds"] = drainSeconds.map { .seconds($0) } ?? .null
            if let drainSeconds {
                stderr.append(.trace(.trace, String(format: "escuta trace: drain=%.3f complete=%@", drainSeconds, drained ? "true" : "false")))
            }
        }
        return Event(type: .end, fields: fields, stderr: stderr)
    }
}
