import Foundation
@preconcurrency import AVFoundation

// The analyzer kind. An analyzer looks at audio and writes side events. It changes no
// audio and no cut, so adding or removing one cannot change a transcript. A window
// analyzer sees the windows a segmenter scores, so only the VAD engines have one. An
// input analyzer sits in front of the engine and frames the engine input itself, so it
// works with every engine.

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

/// Reports the `vad` record of each window. Its stderr line, shown with
/// `ESCUTA_TRACE_VAD=1`, is the `escuta trace vad:` line that vo-dictate reads for its level
/// meter, about 31 lines a second per channel.
struct VADTraceAnalyzer: WindowAnalyzer {
    let engine: String
    let channel: AudioChannel
    var report: @Sendable (Event) -> Void = { App.report($0) }

    func analyze(_ window: AnalyzedWindow) {
        let rms = windowRMS(window.samples)
        report(Event(
            type: .vad,
            channel: channel,
            fields: [
                "start": .seconds(window.start),
                "p": .number(window.speechProbability, places: 3),
                "rms": .number(Double(rms), places: 5),
            ],
            stderr: [.trace(.vad, "escuta trace vad: engine=\(engine) channel=\(channel.rawValue) "
                + vadTraceFields(start: window.start, probability: window.speechProbability, frame: window.samples))]
        ))
    }
}

/// The fields of one `ESCUTA_TRACE_VAD` line. `rms` comes last so that readers of the older
/// `start=` and `p=` fields keep working, and it is the linear RMS of the window the
/// detector scored, so a level meter can follow the same 32 ms windows.
func vadTraceFields(start: Double, probability: Double, frame: [Float]) -> String {
    String(format: "start=%.3f p=%.3f rms=%.5f", start, probability, windowRMS(frame))
}

/// Linear RMS of a window, from 0 to 1 for samples in that range. `ESCUTA_TRACE_VAD` and
/// `ESCUTA_TRACE_LEVEL` share it, so the two lines give the same level for the same window.
func windowRMS(_ frame: [Float]) -> Float {
    (frame.reduce(0) { $0 + $1 * $1 } / Float(max(frame.count, 1))).squareRoot()
}

// MARK: - Input analysis

/// One window of a channel's engine input, framed in front of the engine.
struct InputWindow {
    /// Start of the window on the engine input timeline, in seconds, the axis of
    /// `audio.start`.
    let start: Double
    /// Channel 0 of the window as Float samples, an integer format scaled to -1 to 1.
    let samples: [Float]
}

/// Side analysis of one channel's engine input, whatever the engine. Called in window
/// order by the channel's resampler task, never on the audio thread. It must not block,
/// because the engine input waits for it.
protocol InputAnalyzer {
    func analyze(_ window: InputWindow)
}

/// Frames the buffers fed to a channel's engine into windows of `windowSeconds` at the
/// engine input rate, and passes each window to the analyzers. Owned by one channel's
/// resampler task, which builds it only when an analyzer is on, so an off analyzer
/// frames nothing.
final class InputAnalysis {
    /// The Silero window, so that at 16 kHz a window here is the window `ESCUTA_TRACE_VAD`
    /// reports, 512 samples.
    static let windowSeconds = 0.032

    let sampleRate: Double
    let windowFrames: Int
    private let analyzers: [any InputAnalyzer]
    private var pending: [Float] = []
    private var processed = 0

    init(sampleRate: Double, analyzers: [any InputAnalyzer]) {
        precondition(sampleRate > 0)
        self.sampleRate = sampleRate
        self.analyzers = analyzers
        windowFrames = max(1, Int((Self.windowSeconds * sampleRate).rounded()))
        pending.reserveCapacity(windowFrames)
    }

    /// Frame one buffer of the engine input. A format it cannot read counts as silence,
    /// so the windows keep their place on the timeline.
    func record(_ buffer: AVAudioPCMBuffer) {
        let samples = channelZeroSamples(buffer) ?? [Float](repeating: 0, count: Int(buffer.frameLength))
        var index = 0
        while index < samples.count {
            let take = min(windowFrames - pending.count, samples.count - index)
            pending.append(contentsOf: samples[index..<(index + take)])
            index += take
            if pending.count == windowFrames { emit() }
        }
    }

    /// End of input. A partial last window is still analyzed, as the segmenter scores
    /// its partial last frame, so the level and `ESCUTA_TRACE_VAD` end on the same window.
    func finish() {
        if !pending.isEmpty { emit() }
    }

    private func emit() {
        let window = InputWindow(start: Double(processed) / sampleRate, samples: pending)
        for analyzer in analyzers { analyzer.analyze(window) }
        processed += pending.count
        pending.removeAll(keepingCapacity: true)
    }
}

/// Channel 0 of a buffer as Float samples. Engines take mono input, and the utterance
/// engines read channel 0 as well. Nil for a format other than Float32, Int16 or Int32.
private func channelZeroSamples(_ buffer: AVAudioPCMBuffer) -> [Float]? {
    let count = Int(buffer.frameLength)
    let stride = buffer.stride
    if let data = buffer.floatChannelData {
        return (0..<count).map { data[0][$0 * stride] }
    }
    if let data = buffer.int16ChannelData {
        return (0..<count).map { Float(data[0][$0 * stride]) / 32768 }
    }
    if let data = buffer.int32ChannelData {
        return (0..<count).map { Float(Double(data[0][$0 * stride]) / 2_147_483_648) }
    }
    return nil
}

/// Reports the `level` record of every 32 ms window of each channel's engine input,
/// with every engine, so a HUD can show a level meter. Its stderr line, shown with
/// `ESCUTA_TRACE_LEVEL=1`, is the `escuta trace level:` line.
struct LevelTraceAnalyzer: InputAnalyzer {
    let engine: String
    let channel: AudioChannel
    let write: @Sendable (Event) -> Void

    func analyze(_ window: InputWindow) {
        write(Event(
            type: .level,
            channel: channel,
            fields: ["start": .seconds(window.start), "rms": .number(Double(windowRMS(window.samples)), places: 5)],
            stderr: [.trace(.level, "escuta trace level: engine=\(engine) channel=\(channel.rawValue) "
                + levelTraceFields(start: window.start, frame: window.samples))]
        ))
    }
}

/// The fields of one `ESCUTA_TRACE_LEVEL` line, in the format of `ESCUTA_TRACE_VAD` without the
/// probability.
func levelTraceFields(start: Double, frame: [Float]) -> String {
    String(format: "start=%.3f rms=%.5f", start, windowRMS(frame))
}

extension Pipeline {
    /// The input analysis of one channel, or nil when no input analyzer is on. Built
    /// inside the channel's resampler task, once the engine input format is known.
    func inputAnalysisFactory(channel: AudioChannel) -> @Sendable (AVAudioFormat) -> InputAnalysis? {
        guard let levelTrace else { return { _ in nil } }
        let analyzer = LevelTraceAnalyzer(engine: engine.name, channel: channel, write: levelTrace)
        return { format in InputAnalysis(sampleRate: format.sampleRate, analyzers: [analyzer]) }
    }
}
