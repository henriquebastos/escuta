import ArgumentParser
import Foundation

// The segmenter registry. An engine that cuts its input into utterances declares
// `segmenterOptionSchema` among its options and builds its segmenter with
// `makeSegmenter`. Every segmenter feeds the same `UtteranceSegmenter`, so the
// endpointing options apply to each of them. Only the detector that scores a window
// and its threshold option change.
//
// A push-to-talk cut and fixed windows are possible future values. Neither has a user yet.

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

/// Rejects the threshold option of a segmenter that the run does not use, since it would
/// change nothing. The rejection applies only when the threshold comes from the same
/// layer as the segmenter choice or a later one. A config file can then keep
/// `energy-threshold` next to `"segmenter": "energy"`, and `--engine-option
/// segmenter=silero` still runs. A no-op for options without a `segmenter` key.
func checkSegmenterOptions(_ options: EngineOptions, configPath: String) throws {
    guard let choice = options.resolved.first(where: { $0.spec.key == SegmenterOptionKey.segmenter }),
          case .string(let name) = choice.value,
          let kind = SegmenterKind(rawValue: name)
    else { return }
    for other in SegmenterKind.allCases where other != kind {
        guard let threshold = options.resolved.first(where: { $0.spec.key == other.thresholdKey }),
              threshold.source != .default,
              threshold.source.rank >= choice.source.rank
        else { continue }
        let reason = "\(threshold.spec.key) applies only to segmenter=\(other.rawValue), "
            + "and the segmenter is \(kind.rawValue) (\(choice.source.rawValue))."
        switch threshold.source {
        case .cli:
            throw ValidationError("--engine-option \(threshold.spec.key)=\(threshold.value): \(reason)")
        case .config, .default:
            throw AppError.invalidConfigFile(
                path: configPath, reason: "engine \(options.engine.rawValue): \(reason)")
        }
    }
}

/// The `segmenter` option of `engine` as a run would resolve it, for doctor. Silero
/// stands in when the options do not resolve, as with an unknown key.
func doctorSegmenter(_ reports: [EngineOptionsReport], engine: EngineKind) -> SegmenterKind {
    let option = reports.first { $0.engine == engine }?.options.first { $0.spec.key == SegmenterOptionKey.segmenter }
    if case .string(let name)? = option?.value, let kind = SegmenterKind(rawValue: name) { return kind }
    return .silero
}

/// A model report as the effective segmenter of its engine makes it true. With energy a
/// run neither checks, downloads nor loads Silero, so its note must not promise a
/// download.
func doctorSegmenterModelReport(_ report: ModelReport, reports: [EngineOptionsReport]) -> ModelReport {
    guard report.name == sileroCachedModel.name, doctorSegmenter(reports, engine: report.engine) == .energy else {
        return report
    }
    var report = report
    report.note = "Not used with segmenter=energy."
    return report
}

extension EngineOptionSource {
    /// Later layers override earlier ones.
    fileprivate var rank: Int {
        switch self {
        case .default: 0
        case .config: 1
        case .cli: 2
        }
    }
}
