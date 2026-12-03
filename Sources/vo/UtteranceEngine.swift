import Foundation
@preconcurrency import AVFoundation

// An utterance engine is two components behind the `TranscriptionEngine` seam: a
// segmenter that cuts the input into utterances, and an utterance recognizer that
// turns each utterance into text. `parakeet` and `whisperkit` are presets of this kind,
// the Silero segmenter with their own recognizer, and so is `external:` in utterance
// mode, with a recognizer that runs the command. `apple` and `external:` in stream mode
// are stream engines, which cut the input themselves, so they implement
// `TranscriptionEngine` directly.

// MARK: - Segmenter

/// Cuts one channel's engine input into utterances. A `Segmenter` makes one per
/// channel, and that channel's session task owns it.
protocol ChannelSegmenter {
    /// Feed mono samples. Returns the utterances that this input closed.
    mutating func append(_ samples: [Float]) async throws -> [Utterance]
    /// The input ended. Returns the utterance that was still open, if any.
    mutating func finish() async throws -> [Utterance]
    /// The utterances opened since the last call, for the `speech` records.
    mutating func takeOpenings() -> [UtteranceOpening]
}

extension ChannelSegmenter {
    /// A segmenter that does not report its openings gives only the ends.
    mutating func takeOpenings() -> [UtteranceOpening] { [] }
}

/// The segmenter kind. It holds what the channels share, such as a loaded VAD model,
/// and makes one `ChannelSegmenter` per channel.
protocol Segmenter: Sendable {
    /// Sample rate of the mono Float32 input it cuts.
    var sampleRate: Int { get }
    /// What it needs before it loads, such as its model files.
    var dependencies: [any Dependency] { get }
    /// Load the models from disk. Called once per run, after the dependencies and
    /// before any session.
    func prepare() async throws
    /// One channel's segmenter. `analyzers` see every window it scores.
    func channelSegmenter(analyzers: [any WindowAnalyzer]) async throws -> any ChannelSegmenter
}

/// `UtteranceSegmenter` driven by a detector that scores fixed windows, with the window
/// analyzers on the side. Silero is the detector of a run, and tests script one.
struct DetectorSegmenter: ChannelSegmenter {
    private var segmenter: UtteranceSegmenter
    private let detect: UtteranceSegmenter.Detect

    init(
        settings: UtteranceSegmenter.Settings = .init(),
        analyzers: [any WindowAnalyzer] = [],
        detect: @escaping UtteranceSegmenter.Detect
    ) {
        segmenter = UtteranceSegmenter(settings: settings)
        if analyzers.isEmpty {
            self.detect = detect
        } else {
            let analysis = WindowAnalysis(sampleRate: settings.sampleRate, analyzers: analyzers)
            self.detect = { window in
                let probability = try await detect(window)
                analysis.record(window, speechProbability: probability)
                return probability
            }
        }
    }

    mutating func append(_ samples: [Float]) async throws -> [Utterance] {
        try await segmenter.append(samples, detect: detect)
    }

    mutating func finish() async throws -> [Utterance] {
        try await segmenter.finish(detect: detect)
    }

    mutating func takeOpenings() -> [UtteranceOpening] {
        segmenter.takeOpenings()
    }
}

// MARK: - Utterance recognizer

/// Recognizes the utterances of one channel. An `UtteranceRecognizer` makes one per
/// channel, and that channel's session task owns it.
protocol ChannelRecognizer {
    func recognize(_ utterance: Utterance) async throws -> RecognizedUtterance
    /// Runs one channel's session around `body`, which reads `input` and calls
    /// `recognize` for each utterance. `ready` is called once, when the recognizer can
    /// take utterances. A recognizer that runs outside vo uses this to report its own
    /// readiness, to end `input` when it stops early, and to check how it ended.
    func withSession(
        input: PCMInput,
        ready: @escaping @Sendable () -> Void,
        _ body: () async throws -> Void
    ) async throws
}

extension ChannelRecognizer {
    /// A recognizer whose models are loaded and warm when its session starts is ready
    /// at once, and has nothing to check at the end.
    func withSession(
        input: PCMInput,
        ready: @escaping @Sendable () -> Void,
        _ body: () async throws -> Void
    ) async throws {
        ready()
        try await body()
    }
}

/// The utterance recognizer kind. It takes one whole utterance at a time and needs a
/// segmenter in front of it. It holds what the channels share, such as loaded models.
protocol UtteranceRecognizer: Sendable {
    /// Sample rate of the mono Float32 utterances it takes.
    var sampleRate: Int { get }
    /// What it needs before it loads, such as its model files.
    var dependencies: [any Dependency] { get }
    /// Load and warm the models from disk. Called once per run, after the dependencies
    /// and before any session.
    func prepare() async throws
    func channelRecognizer(channel: AudioChannel) async throws -> any ChannelRecognizer
}

/// What a recognizer returned for one utterance.
struct RecognizedUtterance: Sendable {
    let text: String
    let tokens: [RecognizedToken]
    /// BCP-47 language the model identified, nil when it identifies none or was told one.
    var lang: String? = nil
}

/// One recognized token. Times are seconds from the start of the utterance.
struct RecognizedToken: Sendable {
    let start: Double
    let end: Double
    /// The decoder's probability for the token. Nil when the recognizer gives none.
    let confidence: Double?
}

// MARK: - Composition

/// A stream engine made of a segmenter and an utterance recognizer. A conforming type
/// only picks its components. The session loop, the format and the trace lines are
/// the same for every utterance engine.
protocol UtteranceEngine: TranscriptionEngine {
    associatedtype RecognizerComponent: UtteranceRecognizer
    /// An existential, because the `segmenter` option picks it at run time
    /// (`makeSegmenter`).
    var segmenter: any Segmenter { get }
    var recognizer: RecognizerComponent { get }
}

extension UtteranceEngine {
    /// The segmenter first, then the recognizer. Each loads its models once.
    func prepare() async throws {
        try await segmenter.prepare()
        try await recognizer.prepare()
    }

    /// The segmenter's, then the recognizer's.
    var dependencies: [any Dependency] {
        segmenter.dependencies + recognizer.dependencies
    }

    /// Mono Float32 at the rate both components take.
    func inputFormat() async throws -> AVAudioFormat {
        guard segmenter.sampleRate == recognizer.sampleRate,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: Double(recognizer.sampleRate),
                  channels: 1,
                  interleaved: false
              )
        else {
            throw VoError.noCompatibleAudioFormat
        }
        return format
    }

    func transcribe(channel: AudioChannel, input: PCMInput) -> AsyncThrowingStream<EngineEvent, Error> {
        let segmenter = segmenter
        let recognizer = recognizer
        let name = name
        return AsyncThrowingStream { events in
            let session = Task {
                do {
                    let analyzers: [any WindowAnalyzer] = Events.current.wants(.vad, trace: .vad) ? [VADTraceAnalyzer(engine: name, channel: channel)] : []
                    let channelSegmenter = try await segmenter.channelSegmenter(analyzers: analyzers)
                    let channelRecognizer = try await recognizer.channelRecognizer(channel: channel)
                    try await channelRecognizer.withSession(input: input, ready: { events.yield(.ready) }) {
                        try await runUtteranceSession(
                            input: input,
                            events: events,
                            segmenter: channelSegmenter,
                            recognize: { try await channelRecognizer.recognize($0) },
                            trace: Events.current.wants(.utterance, trace: .trace) ? { report($0.event(engine: name, channel: channel)) } : nil,
                            yieldsReady: false
                        )
                    }
                    events.finish()
                } catch {
                    events.finish(throwing: error)
                }
            }
            events.onTermination = { _ in session.cancel() }
        }
    }
}

/// Runs a load once, even when callers race, and gives every caller its result. The
/// components use it for their models, which `prepare()` loads and each session reads.
actor LoadOnce<Value: Sendable> {
    private let load: @Sendable () async throws -> Value
    private var loading: Task<Value, Error>?

    init(_ load: @escaping @Sendable () async throws -> Value) {
        self.load = load
    }

    func value() async throws -> Value {
        if let loading { return try await loading.value }
        let task = Task { [load] in try await load() }
        loading = task
        return try await task.value
    }
}

// MARK: - Session loop

/// Per-utterance timing written to stderr under `VO_TRACE=1`.
struct UtteranceTrace: Sendable {
    let utterance: Utterance
    /// End of speech on the input timeline. The last token's end when the recognizer
    /// gave timings, otherwise the utterance end.
    let speechEnd: Double
    let recognizeSeconds: Double
    let text: String

    /// Input time the segmenter waited after speech ended before it cut. Live, this
    /// passes in real time.
    var silenceWait: Double { utterance.decidedAt - speechEnd }
    /// End of speech to finalized line in a live session, where audio arrives in real
    /// time and the cut is followed by recognition.
    var estimatedLiveLatency: Double { silenceWait + recognizeSeconds }

    /// The `utterance` record, whose stderr line is the `VO_TRACE` line.
    func event(engine: String, channel: AudioChannel) -> Event {
        Event(
            type: .utterance,
            channel: channel,
            fields: [
                "cut": .string("\(utterance.cut)"),
                "start": .seconds(utterance.start),
                "speech_end": .seconds(speechEnd),
                "decided": .seconds(utterance.decidedAt),
                "silence_wait": .seconds(silenceWait),
                "asr": .seconds(recognizeSeconds),
                "est_live": .seconds(estimatedLiveLatency),
                "text": .string(text),
            ],
            stderr: [.trace(.trace, line(engine: engine, channel: channel))]
        )
    }

    func line(engine: String, channel: AudioChannel) -> String {
        func f(_ x: Double) -> String { String(format: "%.3f", x) }
        return "vo trace: engine=\(engine) channel=\(channel.rawValue) cut=\(utterance.cut) "
            + "start=\(f(utterance.start)) speech_end=\(f(speechEnd)) decided=\(f(utterance.decidedAt)) "
            + "silence_wait=\(f(silenceWait)) asr=\(f(recognizeSeconds)) est_live=\(f(estimatedLiveLatency)) "
            + "text=\(text.debugDescription)"
    }
}

/// Drive one channel: yield `.ready`, cut the input into utterances, recognize each one
/// and yield it as a finalized segment, then at end of input flush trailing speech.
/// Free of any model, so tests can run it with a scripted segmenter and recognizer.
/// `yieldsReady` is false when the recognizer reports `.ready` itself
/// (`ChannelRecognizer.withSession`).
func runUtteranceSession(
    input: PCMInput,
    events: AsyncThrowingStream<EngineEvent, Error>.Continuation,
    segmenter: some ChannelSegmenter,
    recognize: (Utterance) async throws -> RecognizedUtterance,
    trace: ((UtteranceTrace) -> Void)? = nil,
    yieldsReady: Bool = true
) async throws {
    // Models are loaded and warm by the time a session starts (prepare).
    if yieldsReady { events.yield(.ready) }
    var segmenter = segmenter

    // An utterance's own opening has its start, and a later opening starts at or after
    // its end, so the start orders them. The decision sample does not, because a
    // pre-roll as long as the limit opens and force-cuts an utterance in one frame.
    func emit(_ utterances: [Utterance], after openings: [UtteranceOpening]) async throws {
        var openings = openings[...]
        for utterance in utterances {
            while let opening = openings.first, opening.startSample <= utterance.startSample {
                events.yield(.speech(.started(start: opening.start)))
                openings = openings.dropFirst()
            }
            events.yield(.speech(.ended(start: utterance.start, end: utterance.end, cut: utterance.cut)))
            try await transcribe(utterance)
        }
        for opening in openings { events.yield(.speech(.started(start: opening.start))) }
    }

    func transcribe(_ utterance: Utterance) async throws {
        do {
            let started = ContinuousClock.now
            let recognized = try await recognize(utterance)
            let elapsed = ContinuousClock.now - started
            let segment = transcriptSegment(for: utterance, recognized: recognized)
            if let segment { events.yield(.finalized(segment)) }
            // An utterance without text is traced too, with empty text, because it is
            // how a false start (the VAD opening on noise) shows up.
            if let trace {
                trace(UtteranceTrace(
                    utterance: utterance,
                    speechEnd: segment?.end ?? utterance.end,
                    recognizeSeconds: elapsed / .seconds(1),
                    text: segment?.text ?? ""
                ))
            }
        }
    }

    try await withTaskCancellationHandler {
        for await chunk in input {
            if Task.isCancelled { break }
            let closed = try await segmenter.append(monoSamples(chunk.buffer))
            try await emit(closed, after: segmenter.takeOpenings())
        }
    } onCancel: {
        // Live input never ends on its own, so a cancelled session has to close it to
        // leave the loop above.
        Task { await input.finish() }
    }
    if Task.isCancelled { return }
    let closed = try await segmenter.finish()
    try await emit(closed, after: segmenter.takeOpenings())
}

/// Map a recognized utterance onto the input timeline. Token timings give the span of
/// actual speech, clamped into the utterance; without them the utterance bounds stand
/// in. Returns nil for an utterance with no text.
func transcriptSegment(for utterance: Utterance, recognized: RecognizedUtterance) -> TranscriptSegment? {
    let text = recognized.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }

    var start = utterance.start
    var end = utterance.end
    if let first = recognized.tokens.map(\.start).min(), let last = recognized.tokens.map(\.end).max() {
        start = min(max(utterance.start + first, utterance.start), utterance.end)
        end = min(max(utterance.start + last, start), utterance.end)
    }
    return TranscriptSegment(
        text: text,
        start: start,
        end: end,
        lang: recognized.lang,
        confidence: tokenConfidence(recognized.tokens.compactMap(\.confidence))
    )
}

/// Mean and minimum of per-token probabilities, rounded to three decimals like the
/// Apple path. Nil without tokens, so no confidence is made up.
func tokenConfidence(_ values: [Double]) -> ChunkConfidence? {
    guard let lowest = values.min() else { return nil }
    let round3 = { (x: Double) in (x * 1000).rounded() / 1000 }
    return ChunkConfidence(mean: round3(values.reduce(0, +) / Double(values.count)), min: round3(lowest))
}

/// Channel 0 of an engine-format buffer as a sample array.
private func monoSamples(_ buffer: AVAudioPCMBuffer) -> [Float] {
    guard let data = buffer.floatChannelData else { return [] }
    return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
}
