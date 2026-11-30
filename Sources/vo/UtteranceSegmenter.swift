import Foundation

/// A speech boundary decided by a voice activity detector after one frame. Sample
/// indices are absolute, counted from the first sample the segmenter received.
enum SpeechBoundary: Equatable, Sendable {
    case start(sample: Int)
    case end(sample: Int)
}

/// One stretch of speech cut from the input, ready for an offline recognizer.
struct Utterance: Sendable {
    enum Cut: Equatable, Sendable {
        /// The detector reported the end of speech.
        case silence
        /// Speech ran for the maximum utterance length without a pause.
        case maxLength
        /// The input ended while speech was still open.
        case endOfInput
    }

    let samples: [Float]
    /// Absolute sample index of `samples[0]`.
    let startSample: Int
    /// Absolute sample index one past the last sample.
    let endSample: Int
    /// How many samples the segmenter had received when it closed the utterance. The
    /// span from `endSample` to here is how long the cut waited for the detector.
    let decidedAtSample: Int
    let cut: Cut
    let sampleRate: Int

    var start: Double { Double(startSample) / Double(sampleRate) }
    var end: Double { Double(endSample) / Double(sampleRate) }
    var decidedAt: Double { Double(decidedAtSample) / Double(sampleRate) }
}

/// Cuts a mono PCM stream into utterances from speech boundaries.
///
/// The detector only sees fixed-size frames (Silero VAD takes 4096 samples at 16 kHz),
/// so input of any chunk size is re-framed here. The detector is passed in as a closure
/// so this stays free of any model and tests can script the boundaries.
///
/// A start boundary may point back before the frame that triggered it (the detector pads
/// speech), so the segmenter keeps a bounded pre-roll of the audio before an utterance.
/// The minimum silence before an end boundary belongs to the detector, not to this type.
struct UtteranceSegmenter {
    struct Settings: Sendable {
        var sampleRate = 16000
        /// Samples per detector call. Matches FluidAudio's `VadManager.chunkSize`.
        var frameSize = 4096
        /// Audio kept before the current frame while no utterance is open.
        var preRollSeconds = 0.5
        /// Longest utterance before a forced cut. Parakeet TDT v3 encodes 15 s windows,
        /// so 14 s keeps every utterance inside one window.
        var maxUtteranceSeconds = 14.0
    }

    typealias Detect = ([Float]) async throws -> SpeechBoundary?

    let settings: Settings
    private let preRollSamples: Int
    private let maxUtteranceSamples: Int

    /// Samples not yet handed to the detector because they do not fill a frame.
    private var pendingFrame: [Float] = []
    /// Retained audio, `audio[0]` at absolute index `audioStart`. Covers the open
    /// utterance plus pre-roll, or only pre-roll while idle.
    private var audio: [Float] = []
    private var audioStart = 0
    /// Absolute index one past the last sample handed to the detector.
    private var cursor = 0
    /// Absolute start of the open utterance, nil while idle.
    private var openStart: Int?

    init(settings: Settings = Settings()) {
        precondition(settings.sampleRate > 0 && settings.frameSize > 0)
        self.settings = settings
        preRollSamples = max(0, Int((settings.preRollSeconds * Double(settings.sampleRate)).rounded()))
        maxUtteranceSamples = max(1, Int((settings.maxUtteranceSeconds * Double(settings.sampleRate)).rounded()))
    }

    /// Whether an utterance is open. Exposed for tests and tracing.
    var isInSpeech: Bool { openStart != nil }

    /// Feed samples and return the utterances they closed, in order.
    mutating func append(_ samples: [Float], detect: Detect) async rethrows -> [Utterance] {
        var closed: [Utterance] = []
        var index = samples.startIndex
        while index < samples.endIndex {
            let take = min(settings.frameSize - pendingFrame.count, samples.endIndex - index)
            pendingFrame.append(contentsOf: samples[index..<(index + take)])
            index += take
            if pendingFrame.count == settings.frameSize {
                let frame = pendingFrame
                pendingFrame.removeAll(keepingCapacity: true)
                closed += try await process(frame: frame, detect: detect)
            }
        }
        return closed
    }

    /// End of input. A partial last frame still goes to the detector, and speech that is
    /// still open becomes a final utterance.
    mutating func finish(detect: Detect) async rethrows -> [Utterance] {
        var closed: [Utterance] = []
        if !pendingFrame.isEmpty {
            let frame = pendingFrame
            pendingFrame.removeAll()
            closed += try await process(frame: frame, detect: detect)
        }
        if let start = openStart {
            closed.append(close(at: cursor, from: start, cut: .endOfInput))
            openStart = nil
        }
        return closed
    }

    private mutating func process(frame: [Float], detect: Detect) async rethrows -> [Utterance] {
        audio.append(contentsOf: frame)
        cursor += frame.count
        let boundary = try await detect(frame)

        var closed: [Utterance] = []
        switch boundary {
        case .start(let sample) where openStart == nil:
            openStart = min(max(sample, audioStart), cursor)
        case .end(let sample):
            if let start = openStart {
                let end = min(max(sample, start), cursor)
                closed.append(close(at: end, from: start, cut: .silence))
                openStart = nil
            }
        default:
            // A start while speech is open (the detector keeps its own state across a
            // forced cut) changes nothing.
            break
        }

        while let start = openStart, cursor - start >= maxUtteranceSamples {
            let cutAt = start + maxUtteranceSamples
            closed.append(close(at: cutAt, from: start, cut: .maxLength))
            // The detector still hears speech, so the next utterance starts right here.
            openStart = cutAt
        }

        if openStart == nil {
            trim(keepingFrom: cursor - preRollSamples)
        }
        return closed
    }

    /// Build the utterance `[start, end)` and drop retained audio before `end`.
    private mutating func close(at end: Int, from start: Int, cut: Utterance.Cut) -> Utterance {
        let lower = start - audioStart
        let upper = end - audioStart
        let utterance = Utterance(
            samples: Array(audio[lower..<upper]),
            startSample: start,
            endSample: end,
            decidedAtSample: cursor,
            cut: cut,
            sampleRate: settings.sampleRate
        )
        trim(keepingFrom: end)
        return utterance
    }

    private mutating func trim(keepingFrom absolute: Int) {
        let drop = min(max(0, absolute - audioStart), audio.count)
        guard drop > 0 else { return }
        audio.removeFirst(drop)
        audioStart += drop
    }
}
