import Foundation

/// Keys of the endpointing options, shared by the engines that cut utterances with
/// Silero VAD and `UtteranceSegmenter`.
enum EndpointingOptionKey {
    static let minSilence = "min-silence"
    static let minSilenceFloor = "min-silence-floor"
    static let silenceDecayStart = "silence-decay-start"
    static let silenceDecayEnd = "silence-decay-end"
    static let maxUtterance = "max-utterance"
    static let cutLookback = "cut-lookback"
    static let preRoll = "pre-roll"
    static let postRoll = "post-roll"
    static let vadThreshold = "vad-threshold"
}

/// The endpointing options of an engine that cuts utterances with Silero VAD. The
/// defaults come from the corpus bench in docs/bench/parakeet-endpointing.md. The
/// longest utterance depends on the model's input window, so each engine sets its
/// default and its limit.
func endpointingOptionSchema(maxUtterance: Double, maxUtteranceLimit: Double) -> [EngineOptionSpec] {
    typealias Key = EndpointingOptionKey
    return [
        // The brief asks for under 1 s from end of speech to the finalized line, so the
        // pause that ends a short utterance stays at half a second.
        EngineOptionSpec(
            key: Key.minSilence,
            kind: .double(default: 0.5, range: sileroWindowSeconds...5),
            summary: "Seconds of pause that end an utterance while its speech is shorter than silence-decay-start."
        ),
        // Speakers who run on pause for 150 to 250 ms between sentences, so a long
        // utterance needs a shorter pause to end before the forced cut.
        EngineOptionSpec(
            key: Key.minSilenceFloor,
            kind: .double(default: 0.15, range: sileroWindowSeconds...5),
            summary: "Seconds of pause that end an utterance once its speech reaches silence-decay-end."
        ),
        EngineOptionSpec(
            key: Key.silenceDecayStart,
            kind: .double(default: 2, range: 0...14),
            summary: "Seconds of speech after which the pause that ends an utterance starts to shrink."
        ),
        EngineOptionSpec(
            key: Key.silenceDecayEnd,
            kind: .double(default: 6, range: 0...14),
            summary: "Seconds of speech at which that pause reaches min-silence-floor, shrinking linearly from silence-decay-start."
        ),
        EngineOptionSpec(
            key: Key.maxUtterance,
            kind: .double(default: maxUtterance, range: 1...maxUtteranceLimit),
            summary: "Seconds of speech before an utterance is cut anyway."
        ),
        EngineOptionSpec(
            key: Key.cutLookback,
            kind: .double(default: 3, range: 0...5),
            summary: "Seconds before max-utterance searched for the quietest point to put a forced cut. 0 cuts at the limit."
        ),
        EngineOptionSpec(
            key: Key.preRoll,
            kind: .double(default: 0.5, range: 0...2),
            summary: "Seconds of audio kept before the detected start of speech."
        ),
        // FluidAudio's speech padding. Parakeet drops the last words of an utterance
        // that ends in the whole pause.
        EngineOptionSpec(
            key: Key.postRoll,
            kind: .double(default: 0.1, range: 0...1),
            summary: "Seconds of audio kept after the start of the pause that ends an utterance."
        ),
        // The 32 ms windows read narrowband (Bluetooth HFP) speech at 0.7 to 0.85, so
        // FluidAudio's 0.85, tuned for its 256 ms noisy-OR output, misses it.
        EngineOptionSpec(
            key: Key.vadThreshold,
            kind: .double(default: 0.6, range: 0.1...0.99),
            summary: "Silero speech probability that starts speech with segmenter=silero. A pause starts 0.15 below it. Lower hears quieter speech."
        ),
    ]
}

extension UtteranceSegmenter.Settings {
    /// The segmenter settings from an engine's resolved endpointing options.
    init(endpointing options: EngineOptions) {
        typealias Key = EndpointingOptionKey
        self.init()
        frameSize = SileroWindowModel.windowSize
        minSilenceSeconds = options.double(Key.minSilence)
        minSilenceFloorSeconds = options.double(Key.minSilenceFloor)
        silenceDecayStartSeconds = options.double(Key.silenceDecayStart)
        silenceDecayEndSeconds = options.double(Key.silenceDecayEnd)
        maxUtteranceSeconds = options.double(Key.maxUtterance)
        cutLookbackSeconds = options.double(Key.cutLookback)
        preRollSeconds = options.double(Key.preRoll)
        postRollSeconds = options.double(Key.postRoll)
        let threshold = options.double(Key.vadThreshold)
        speechThreshold = threshold
        // Silero's own hysteresis offset.
        silenceThreshold = max(0.01, threshold - 0.15)
    }
}
