import Foundation

// The analyzer kind. An analyzer looks at the windows a segmenter scores and writes
// side events. It changes no audio and no cut, so adding or removing one cannot change
// a transcript.

/// One detector window of a channel's engine input.
struct AnalyzedWindow {
    /// Start of the window on the engine input timeline, in seconds.
    let start: Double
    let samples: [Float]
    /// The detector's speech probability for the window, from 0 to 1.
    let speechProbability: Double
}

/// Side analysis of one channel's windows. Called in window order by the channel's
/// session task, so it must not block.
protocol WindowAnalyzer {
    func analyze(_ window: AnalyzedWindow)
}

/// Gives each window its start on the input timeline and passes it to the analyzers.
/// Owned by one channel segmenter.
final class WindowAnalysis {
    private let sampleRate: Int
    private let analyzers: [any WindowAnalyzer]
    private var processed = 0

    init(sampleRate: Int, analyzers: [any WindowAnalyzer]) {
        self.sampleRate = sampleRate
        self.analyzers = analyzers
    }

    func record(_ samples: [Float], speechProbability: Double) {
        let window = AnalyzedWindow(
            start: Double(processed) / Double(sampleRate), samples: samples, speechProbability: speechProbability)
        for analyzer in analyzers { analyzer.analyze(window) }
        processed += samples.count
    }
}

/// `VO_TRACE_VAD=1` writes every window's speech probability and level to stderr, about
/// 31 lines a second per channel, to tune the endpointing options on real audio.
let vadTraceEnabled = ProcessInfo.processInfo.environment["VO_TRACE_VAD"] == "1"

/// Writes the `VO_TRACE_VAD` line of each window. vo-dictate reads it for its level meter.
struct VADTraceAnalyzer: WindowAnalyzer {
    let engine: String
    let channel: AudioChannel

    func analyze(_ window: AnalyzedWindow) {
        emitProgress("vo trace vad: engine=\(engine) channel=\(channel.rawValue) "
            + vadTraceFields(start: window.start, probability: window.speechProbability, frame: window.samples))
    }
}

/// The fields of one `VO_TRACE_VAD` line. `rms` comes last so that readers of the older
/// `start=` and `p=` fields keep working, and it is the linear RMS of the window the
/// detector scored, so a level meter can follow the same 32 ms windows.
func vadTraceFields(start: Double, probability: Double, frame: [Float]) -> String {
    String(format: "start=%.3f p=%.3f rms=%.5f", start, probability, windowRMS(frame))
}

/// Linear RMS of a window, from 0 to 1 for samples in that range.
func windowRMS(_ frame: [Float]) -> Float {
    (frame.reduce(0) { $0 + $1 * $1 } / Float(max(frame.count, 1))).squareRoot()
}
