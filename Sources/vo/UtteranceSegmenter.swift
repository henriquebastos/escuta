import Foundation

/// The segmenter opened an utterance.
struct UtteranceOpening: Sendable, Equatable {
    /// Absolute start, pre-roll included, as the utterance will have it.
    let startSample: Int
    /// Input position when the segmenter decided.
    let decidedAtSample: Int
    let sampleRate: Int

    var start: Double { Double(startSample) / Double(sampleRate) }
}

/// One stretch of speech cut from the input, ready for an offline recognizer.
struct Utterance: Sendable {
    enum Cut: Equatable, Sendable {
        /// A pause after speech lasted long enough.
        case silence
        /// Speech ran for the maximum utterance length without a long enough pause.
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
    /// span from the end of speech to here is how long the cut waited.
    let decidedAtSample: Int
    let cut: Cut
    let sampleRate: Int

    var start: Double { Double(startSample) / Double(sampleRate) }
    var end: Double { Double(endSample) / Double(sampleRate) }
    var decidedAt: Double { Double(decidedAtSample) / Double(sampleRate) }
}

/// Cuts a mono PCM stream into utterances from per-frame speech probabilities.
///
/// The detector scores fixed-size frames (Silero VAD scores 512 samples at 16 kHz), so
/// input of any chunk size is re-framed here. The detector is passed in as a closure
/// so this stays free of any model and tests can script the probabilities.
///
/// Natural speech rarely pauses for long, and the pauses get shorter as a speaker runs
/// on. So the pause that ends an utterance shrinks as the utterance grows, from
/// `minSilenceSeconds` to `minSilenceFloorSeconds`, and a cut forced by the maximum
/// length goes to the quietest point of the last few seconds instead of the limit.
struct UtteranceSegmenter {
    struct Settings: Sendable {
        var sampleRate = 16000
        /// Samples per detector call, one Silero VAD window.
        var frameSize = 512
        /// Audio kept before the first speech frame of an utterance. Silero needs a few
        /// windows to rise, so the word onset sits slightly before that frame.
        var preRollSeconds = 0.5
        /// Audio kept after the start of the pause that ends an utterance. Parakeet drops
        /// the last words of an utterance that trails off into half a second of silence,
        /// and the rest of the pause is only the cut waiting.
        var postRollSeconds = 0.1
        /// Longest utterance before a forced cut. Parakeet TDT v3 encodes 15 s windows,
        /// so 14 s keeps every utterance inside one window.
        var maxUtteranceSeconds = 14.0
        /// A frame at or above this probability is speech. It opens an utterance and
        /// ends a pause.
        var speechThreshold = 0.6
        /// A frame below this probability starts a pause. Frames between the two
        /// thresholds keep the current state, so a breath in a pause does not end it.
        var silenceThreshold = 0.45
        /// The pause that ends an utterance whose speech is still short.
        var minSilenceSeconds = 0.5
        /// The pause that ends an utterance once its speech reaches `silenceDecayEndSeconds`.
        var minSilenceFloorSeconds = 0.15
        /// Speech length at which the required pause starts to shrink.
        var silenceDecayStartSeconds = 2.0
        /// Speech length at which the required pause reaches the floor. The pause
        /// shrinks linearly in between.
        var silenceDecayEndSeconds = 6.0
        /// How far back from the maximum length a forced cut looks for a pause or, failing
        /// that, the least speech-like frame. Zero cuts at the limit itself.
        var cutLookbackSeconds = 3.0

        /// The pause in seconds that ends an utterance after `speech` seconds of it.
        func requiredSilenceSeconds(afterSpeech speech: Double) -> Double {
            let floor = min(minSilenceFloorSeconds, minSilenceSeconds)
            let decayEnd = max(silenceDecayEndSeconds, silenceDecayStartSeconds)
            if speech <= silenceDecayStartSeconds { return minSilenceSeconds }
            if speech >= decayEnd { return floor }
            let progress = (speech - silenceDecayStartSeconds) / (decayEnd - silenceDecayStartSeconds)
            return minSilenceSeconds + (floor - minSilenceSeconds) * progress
        }
    }

    /// Speech probability of one frame, from 0 to 1.
    typealias Detect = ([Float]) async throws -> Double

    let settings: Settings
    private let preRollSamples: Int
    private let postRollSamples: Int
    private let maxUtteranceSamples: Int
    private let cutLookbackSamples: Int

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
    /// Where the open utterance's speech began, for the pause decay. A forced cut
    /// restarts it at the cut.
    private var speechStart = 0
    /// Start of the current pause, nil while speech goes on.
    private var pauseStart: Int?
    /// Probabilities of the open utterance's frames since `frameStart`, for a forced cut.
    private var probabilities: [Double] = []
    private var frameStart = 0
    /// Utterances opened since the last `takeOpenings()`.
    private var openings: [UtteranceOpening] = []

    init(settings: Settings = Settings()) {
        precondition(settings.sampleRate > 0 && settings.frameSize > 0)
        self.settings = settings
        let rate = Double(settings.sampleRate)
        preRollSamples = max(0, Int((settings.preRollSeconds * rate).rounded()))
        postRollSamples = max(0, Int((settings.postRollSeconds * rate).rounded()))
        maxUtteranceSamples = max(1, Int((settings.maxUtteranceSeconds * rate).rounded()))
        // Below the maximum, so a forced cut always leaves a non-empty utterance.
        cutLookbackSamples = min(max(0, Int((settings.cutLookbackSeconds * rate).rounded())), maxUtteranceSamples - 1)
    }

    /// Whether an utterance is open. Exposed for tests and tracing.
    var isInSpeech: Bool { openStart != nil }

    /// The utterances opened since the last call, in order. An opening and the
    /// utterances `append` returned are ordered by their decision points, and a forced
    /// cut that goes on in speech closes one utterance before it opens the next.
    mutating func takeOpenings() -> [UtteranceOpening] {
        defer { openings = [] }
        return openings
    }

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
            closed.append(close(from: start, at: cursor, cut: .endOfInput))
            openStart = nil
        }
        return closed
    }

    private mutating func process(frame: [Float], detect: Detect) async rethrows -> [Utterance] {
        let start = cursor
        audio.append(contentsOf: frame)
        cursor += frame.count
        let probability = try await detect(frame)

        var closed: [Utterance] = []
        if openStart == nil, probability >= settings.speechThreshold {
            openStart = max(start - preRollSamples, audioStart)
            openings.append(UtteranceOpening(startSample: openStart!, decidedAtSample: cursor, sampleRate: settings.sampleRate))
            speechStart = start
            pauseStart = nil
            probabilities = []
            frameStart = start
        }
        if let open = openStart {
            probabilities.append(probability)
            if probability >= settings.speechThreshold {
                pauseStart = nil
            } else if probability < settings.silenceThreshold, pauseStart == nil {
                pauseStart = start
            }

            if let pause = pauseStart, cursor - pause >= requiredSilenceSamples(afterSpeech: pause - speechStart) {
                closed.append(close(from: open, at: min(pause + postRollSamples, cursor), cut: .silence))
                openStart = nil
            } else if cursor - open >= maxUtteranceSamples {
                closed.append(forceCut(from: open))
            }
        }

        if openStart == nil {
            trim(keepingFrom: cursor - preRollSamples)
        }
        return closed
    }

    private func requiredSilenceSamples(afterSpeech samples: Int) -> Int {
        let seconds = settings.requiredSilenceSeconds(afterSpeech: Double(samples) / Double(settings.sampleRate))
        return max(1, Int((seconds * Double(settings.sampleRate)).rounded()))
    }

    /// Close the open utterance at the best point no later than the maximum length. The
    /// longest run of pause frames in the lookback wins, the latest on a tie; without
    /// one, the least speech-like frame does. The cut goes to the middle of the winner.
    /// A pause still running at the limit ends the utterance at the limit, and the
    /// segmenter waits for speech again, so the next utterance does not start in silence.
    private mutating func forceCut(from open: Int) -> Utterance {
        let limit = open + maxUtteranceSamples
        let windowStart = limit - cutLookbackSamples
        let frameSize = settings.frameSize
        func frameBounds(_ index: Int) -> Range<Int> {
            let lower = frameStart + index * frameSize
            return lower..<min(lower + frameSize, cursor)
        }
        let candidates = probabilities.indices.filter {
            let bounds = frameBounds($0)
            return bounds.upperBound > windowStart && bounds.lowerBound < limit
        }

        var best: (first: Int, last: Int)?
        var runFirst: Int?
        for index in candidates {
            guard probabilities[index] < settings.silenceThreshold else {
                runFirst = nil
                continue
            }
            let first = runFirst ?? index
            runFirst = first
            if let current = best, current.last - current.first > index - first { continue }
            best = (first, index)
        }
        if best == nil, let quietest = candidates.min(by: {
            (probabilities[$0], -$0) < (probabilities[$1], -$1)
        }) {
            best = (quietest, quietest)
        }

        var cut = limit
        var pauseRunsOn = false
        if let best {
            pauseRunsOn = best.last == probabilities.count - 1 && probabilities[best.last] < settings.silenceThreshold
            cut = pauseRunsOn ? limit : (frameBounds(best.first).lowerBound + frameBounds(best.last).upperBound) / 2
            cut = min(max(cut, windowStart, open + 1), limit)
        }

        let utterance = close(from: open, at: cut, cut: .maxLength)
        if pauseRunsOn {
            openStart = nil
        } else {
            // The speaker is still talking, so the next utterance starts at the cut.
            openStart = cut
            openings.append(UtteranceOpening(startSample: cut, decidedAtSample: cursor, sampleRate: settings.sampleRate))
            speechStart = cut
            pauseStart = pauseStart.map { max($0, cut) }
            let dropped = probabilities.indices.prefix { frameBounds($0).upperBound <= cut }.count
            probabilities.removeFirst(dropped)
            frameStart += dropped * frameSize
        }
        return utterance
    }

    /// Build the utterance `[start, end)` and drop retained audio before `end`.
    private mutating func close(from start: Int, at end: Int, cut: Utterance.Cut) -> Utterance {
        let utterance = Utterance(
            samples: Array(audio[(start - audioStart)..<(end - audioStart)]),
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
