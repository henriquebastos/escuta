import Foundation

/// The energy segmenter: the level of each 32 ms window against a threshold in dBFS, cut
/// by `UtteranceSegmenter` with the endpointing options. It loads no model, so it has no
/// dependency, but any sound as loud as speech opens an utterance, and the threshold
/// depends on the input gain.
struct EnergySegmenter: Segmenter {
    /// On the corpus, speech windows sit at about -20 dBFS and room tone at -42 to -90.
    /// Lower thresholds merge sentences into forced cuts, and higher ones split them
    /// (docs/bench/segmenters.md).
    static let defaultThreshold = -40.0
    static let thresholdRange: ClosedRange<Double> = -80 ... -10
    /// A pause starts this far below the threshold, so a short dip between words does
    /// not start one. The energy counterpart of Silero's 0.15. 6 and 10 dB kept the
    /// pink noise of the corpus above the pause level, and pauses there went unseen.
    static let hysteresisDecibels = 3.0

    let settings: UtteranceSegmenter.Settings

    /// `settings` carries the endpointing options. Its probability thresholds are
    /// replaced by the energy scores of `threshold` and of the pause level below it.
    init(settings: UtteranceSegmenter.Settings, threshold: Double) {
        var settings = settings
        settings.speechThreshold = energyScore(decibels: threshold)
        settings.silenceThreshold = energyScore(decibels: threshold - Self.hysteresisDecibels)
        self.settings = settings
    }

    var sampleRate: Int { settings.sampleRate }

    var dependencies: [any Dependency] { [] }

    func prepare() async throws {}

    func channelSegmenter(analyzers: [any WindowAnalyzer]) async throws -> any ChannelSegmenter {
        DetectorSegmenter(settings: settings, analyzers: analyzers) { energyScore(of: $0) }
    }
}

/// The level of `samples` in dBFS, from their RMS. Digital silence has no level, and it
/// gets the bottom of the score scale.
func windowDecibels(_ samples: [Float]) -> Double {
    let meanSquare = samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(max(samples.count, 1))
    return meanSquare > 0 ? 10 * log10(meanSquare) : -.infinity
}

/// The score `UtteranceSegmenter` and `ESCUTA_TRACE_VAD` see for a level: 0 at -100 dBFS and
/// below, 1 at 0 dBFS, linear in between. A score keeps the 0 to 1 range of a speech
/// probability, and its order is the order of the levels, so the forced cut still finds
/// the quietest window.
func energyScore(decibels: Double) -> Double {
    min(max((decibels + 100) / 100, 0), 1)
}

func energyScore(of samples: [Float]) -> Double {
    energyScore(decibels: windowDecibels(samples))
}
