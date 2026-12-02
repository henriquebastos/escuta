import ArgumentParser
import Foundation

// The segmenter registry. An engine that cuts its input into utterances declares
// `segmenterOptionSchema` among its options and builds its segmenter with
// `makeSegmenter`. Every segmenter feeds the same `UtteranceSegmenter`, so the
// endpointing options apply to each of them. Only the detector that scores a window
// and its threshold option change.
//
// Future values: a push-to-talk cut and fixed windows. Neither has a user yet.

/// The value of the `segmenter` option.
enum SegmenterKind: String, CaseIterable, Sendable {
    /// Silero VAD v6 scores each 32 ms window. The default. It needs the Silero model.
    case silero
    /// The level of each 32 ms window against `energy-threshold`. It needs no model, but
    /// it cannot tell speech from other sound of the same level.
    case energy

    /// The kind the resolved options select. The options must come from a schema that
    /// includes `segmenterOptionSchema`.
    init(options: EngineOptions) {
        guard let kind = SegmenterKind(rawValue: options.string(SegmenterOptionKey.segmenter)) else {
            preconditionFailure("the segmenter option only takes registered segmenters")
        }
        self = kind
    }

    /// The option that sets this segmenter's detector threshold.
    var thresholdKey: String {
        switch self {
        case .silero: EndpointingOptionKey.vadThreshold
        case .energy: SegmenterOptionKey.energyThreshold
        }
    }
}

enum SegmenterOptionKey {
    static let segmenter = "segmenter"
    static let energyThreshold = "energy-threshold"
}

/// The `segmenter` option and the options of the segmenters other than Silero. Append it
/// to `endpointingOptionSchema`, which holds Silero's `vad-threshold`.
func segmenterOptionSchema() -> [EngineOptionSpec] {
    [
        EngineOptionSpec(
            key: SegmenterOptionKey.segmenter,
            kind: .choice(default: SegmenterKind.silero.rawValue, allowed: SegmenterKind.allCases.map(\.rawValue)),
            summary: "What scores each 32 ms window for the endpointing. silero is Silero VAD, energy is the window level against energy-threshold."
        ),
        EngineOptionSpec(
            key: SegmenterOptionKey.energyThreshold,
            kind: .double(default: EnergySegmenter.defaultThreshold, range: EnergySegmenter.thresholdRange),
            summary: "Level in dBFS of a 32 ms window that starts speech with segmenter=energy. A pause starts \(formatOptionNumber(EnergySegmenter.hysteresisDecibels)) dB below it."
        ),
    ]
}

/// Builds the segmenter of `kind` from an engine's resolved options. The endpointing
/// options set the cut, and the threshold option of `kind` sets the detector.
func makeSegmenter(_ kind: SegmenterKind, options: EngineOptions) -> any Segmenter {
    let settings = UtteranceSegmenter.Settings(endpointing: options)
    switch kind {
    case .silero:
        return SileroSegmenter(settings: settings)
    case .energy:
        return EnergySegmenter(settings: settings, threshold: options.double(SegmenterOptionKey.energyThreshold))
    }
}
