import Foundation
@preconcurrency import AVFoundation

/// One finalized utterance from a transcription engine.
struct TranscriptSegment: Sendable {
    let text: String
    /// Start offset in seconds on the engine input timeline. The pipeline pads that
    /// timeline so its origin is the session start (live) or the file start (file mode),
    /// which makes this the JSONL `audio.start` directly. Nil when the engine has no
    /// usable time for the segment, in which case `audio` is omitted.
    let start: Double?
    /// End offset in seconds on the same timeline as `start`.
    let end: Double?
    /// BCP-47 language of the segment. Nil means the configured source language.
    let lang: String?
    let confidence: ChunkConfidence?
}

enum EngineEvent: Sendable {
    /// Warm-up is done. Yielded exactly once, before any `.volatile` / `.finalized`.
    /// The pipeline starts translation warm-up here so it does not compete with the
    /// engine's own; it never produces a RenderEvent.
    case ready
    /// In-progress text for the channel's live region. Never reaches JSONL.
    case volatile(text: String)
    case finalized(TranscriptSegment)
    /// The segmenter of an utterance engine opened or closed an utterance. It produces
    /// a `speech` record and nothing else.
    case speech(SpeechBoundary)
}

/// An utterance's start or end, in seconds on the engine input timeline.
enum SpeechBoundary: Sendable, Equatable {
    case started(start: Double)
    case ended(start: Double, end: Double, cut: Utterance.Cut)
}

/// A speech-to-text backend behind the capture pipeline.
///
/// The pipeline first resolves `dependencies`, fetching the missing ones, then calls
/// `prepare()` once per run, then per channel asks for `inputFormat()` and calls
/// `transcribe`. Live capture starts after the dependencies and before `prepare()`, so
/// audio captured while the engine loads or warms up queues instead of being lost. An engine therefore
/// does its slow per-session warm-up inside `transcribe`, not before it.
///
/// `transcribe` runs one session per channel. It consumes `input` and, once `input`
/// ends, finalizes any trailing speech and finishes the returned stream. File mode
/// ends its input at EOF, and Ctrl-C ends every input (`Pipeline.drain(timeout:)`), so
/// the speech an engine holds then still reaches the transcript. The drain is bounded
/// and the SIGINT handler then exits the process, so an engine must not rely on its
/// stream being read to the end and must stop when the stream is terminated by its
/// consumer.
protocol TranscriptionEngine: Sendable {
    /// The options a user can set for this engine. Static so `--doctor` and option
    /// validation can read it without building an engine. The engine receives the
    /// effective values when it is constructed.
    static var optionSchema: [EngineOptionSpec] { get }
    /// Written as `engine` on every finalized JSONL record.
    var name: String { get }
    /// What the engine needs before it loads. The pipeline checks and fetches them
    /// before any capture opens, so a first-run download is never recorded.
    var dependencies: [any Dependency] { get }
    /// Load and warm the models, from disk only. Called once per run, after the
    /// dependencies and before any engine session. Live capture may already be running.
    func prepare() async throws
    /// The PCM format the pipeline resamples captured audio to before feeding it.
    func inputFormat() async throws -> AVAudioFormat
    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error>
    /// Release what outlives the process's own exit, such as child processes. Called
    /// on Ctrl-C after the drain has ended or timed out, and before the process exits.
    /// A session stopped this way leaves its stream open, because shutdown belongs to
    /// the SIGINT handler.
    func shutdown() async
}

extension TranscriptionEngine {
    func shutdown() async {}
    var dependencies: [any Dependency] { [] }
}

/// Engine families, keyed by the name a config file section and `--doctor` use. The
/// raw value is also the `--engine` value and the engine's `name`, except for
/// `external`, which takes its command as `external:<cmd>` (`EngineSelection`).
enum EngineKind: String, CaseIterable, Sendable {
    case apple
    case parakeet
    case whisperkit
    case external
}

/// The `--engine` value.
enum EngineSelection: Sendable, Equatable {
    case apple
    case parakeet
    case whisperkit
    /// `external:<cmd>`. The command is kept as typed; `ExternalEngine` expands `~` and
    /// searches `PATH` when it is prepared.
    case external(command: String)

    static let externalPrefix = "external:"

    var kind: EngineKind {
        switch self {
        case .apple: .apple
        case .parakeet: .parakeet
        case .whisperkit: .whisperkit
        case .external: .external
        }
    }

    /// The `--engine` value that selects this engine, with the command as typed.
    var flagValue: String {
        switch self {
        case .apple, .parakeet, .whisperkit: kind.rawValue
        case .external(let command): Self.externalPrefix + command
        }
    }
}

/// Per-channel PCM feed from the pipeline's resampler to an engine, already converted
/// to the engine's `inputFormat()`.
typealias PCMInput = AudioInputBuffer<PCMChunk>

/// One buffer of engine-format PCM. AVAudioPCMBuffer is not Sendable, and Swift 6
/// region checking rejects an actor queue of bare buffers even under a
/// `@preconcurrency` import. Unchecked is sound here because the pipeline never touches
/// a buffer after sending it and engines only read it.
struct PCMChunk: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

/// Async FIFO between an audio producer and its consumer. With a capacity, `send`
/// suspends while the buffer is full, so a producer with no wall-clock pacing (file
/// mode) cannot race ahead of the consumer and memory stays bounded however long the
/// file is. Without a capacity it never suspends, which suits live capture: device
/// callbacks already pace it, and blocking the resampler there would delay a
/// device-follow rebind behind a slow consumer.
///
/// Items already queued are still delivered after `finish()`, so a consumer drains
/// everything the producer sent before it sees the end.
actor AudioInputBuffer<Element: Sendable> {
    /// nil = unbounded. Exposed so a consumer that fans out to further buffers can
    /// give them the same bound and keep backpressure (or its absence) end to end.
    nonisolated let capacity: Int?
    private var items: [Element] = []
    private var takeWaiters: [CheckedContinuation<Element?, Never>] = []
    private var sendWaiters: [(Element, CheckedContinuation<Bool, Never>)] = []
    private var finished = false

    init(capacity: Int?) {
        if let capacity { precondition(capacity > 0) }
        self.capacity = capacity
    }

    /// Append an item; suspends until there is room (or finish() is called). False when
    /// the buffer was finished first, so the item never reaches the consumer. The
    /// `--record-audio` writer records only what the consumer can still read.
    @discardableResult
    func send(_ item: Element) async -> Bool {
        if finished { return false }
        if let waiter = takeWaiters.first {
            takeWaiters.removeFirst()
            waiter.resume(returning: item)
            return true
        }
        guard let capacity, items.count >= capacity else {
            items.append(item)
            return true
        }
        return await withCheckedContinuation { cont in
            sendWaiters.append((item, cont))
        }
    }

    /// Pop the next item; suspends until one is available, or returns nil after finish().
    func next() async -> Element? {
        if let item = items.first {
            items.removeFirst()
            // Free one capacity slot for the oldest waiting sender.
            if !sendWaiters.isEmpty {
                let (queued, cont) = sendWaiters.removeFirst()
                items.append(queued)
                cont.resume(returning: true)
            }
            return item
        }
        if finished { return nil }
        return await withCheckedContinuation { cont in
            takeWaiters.append(cont)
        }
    }

    /// Mark the buffer closed. Pending takers wake with nil; pending senders wake
    /// without their items being delivered (the consumer is gone, so the items
    /// would be lost regardless). Idempotent.
    func finish() {
        if finished { return }
        finished = true
        for waiter in takeWaiters { waiter.resume(returning: nil) }
        takeWaiters.removeAll()
        for (_, cont) in sendWaiters { cont.resume(returning: false) }
        sendWaiters.removeAll()
    }
}

extension AudioInputBuffer: AsyncSequence {
    nonisolated func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(buffer: self)
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        let buffer: AudioInputBuffer<Element>
        func next() async -> Element? {
            await buffer.next()
        }
    }
}
