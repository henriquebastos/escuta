import Foundation
@preconcurrency import CoreML
import FluidAudio

/// `VO_TRACE_VAD=1` writes every Silero window's speech probability and level to stderr,
/// about 31 lines a second per channel, to tune the endpointing options on real audio.
let vadTraceEnabled = ProcessInfo.processInfo.environment["VO_TRACE_VAD"] == "1"

/// The fields of one `VO_TRACE_VAD` line. `rms` comes last so that readers of the older
/// `start=` and `p=` fields keep working, and it is the linear RMS of the window Silero
/// scored, so a level meter can follow the same 32 ms windows.
func vadTraceFields(start: Double, probability: Double, frame: [Float]) -> String {
    let rms = (frame.reduce(0) { $0 + $1 * $1 } / Float(max(frame.count, 1))).squareRoot()
    return String(format: "start=%.3f p=%.3f rms=%.5f", start, probability, rms)
}

/// The Hugging Face commit of FluidInference/silero-vad-coreml that holds the 32 ms
/// model. Moving it is a model change that needs the bench rerun.
let sileroModelRevision = "b419383c55c110e2c9271fa6ee0ea83d03c70d96"

/// The Silero cache folder, for `vo --doctor`. `ModelHub` requires FluidAudio's 256 ms
/// model in the same folder as the 32 ms one vo loads. Both VAD engines load it.
let sileroCachedModel = CachedModelSpec(
    name: "Silero VAD v6.0, 32 ms windows",
    format: "Core ML",
    directory: MLModelConfigurationUtils.defaultModelsDirectory(for: .vad),
    requiredEntries: ModelNames.VAD.requiredModels.union([SileroWindowModel.fileName]),
    pinnedRevision: sileroModelRevision
)

/// Silero VAD v6 over one 32 ms window per call, shared by every channel.
///
/// FluidAudio's `VadManager` drives only the 256 ms model, whose output is the noisy-OR
/// of its eight 32 ms windows. A 256 ms frame then reads as speech when any 32 ms of it
/// does, so pauses under about half a second vanish and natural speech runs into the
/// forced cut (docs/bench/parakeet-endpointing.md). The 32 ms model from the same
/// repository keeps them. `VadManager` pads every chunk to 4096 samples, so it cannot
/// feed this model, and vo calls Core ML directly. The actor serializes predictions on
/// the shared model, as `VadManager` does.
actor SileroWindowModel {
    static let fileName = "silero-vad-unified-v6.0.0.mlmodelc"
    static let windowSize = 512
    static let contextSize = 64
    static let stateSize = 128

    /// One channel's recurrent state and the tail of its previous window, which the
    /// model reads before the new one.
    struct State: Sendable {
        var hidden = [Float](repeating: 0, count: stateSize)
        var cell = [Float](repeating: 0, count: stateSize)
        var context = [Float](repeating: 0, count: contextSize)
    }

    private let model: MLModel

    private init(model: MLModel) {
        self.model = model
    }

    static func load(progressHandler: ProgressHandler?) async throws -> SileroWindowModel {
        // The model is tiny, so it runs on the CPU and leaves the Neural Engine to the
        // speech model. FluidAudio downloads it next to its own Silero file the first time.
        let models = try await ModelHub.loadModels(
            .vad,
            modelNames: [fileName],
            directory: MLModelConfigurationUtils.defaultModelsDirectory(),
            computeUnits: .cpuOnly,
            progressHandler: progressHandler
        )
        guard let model = models[fileName] else { throw VadError.modelLoadingFailed }
        return SileroWindowModel(model: model)
    }

    /// The pinned model on its own, warmed, for an engine that loads no FluidAudio
    /// speech model. A URLError means the model could not be fetched or checked.
    static func loadPinned(downloadNotice: String) async throws -> SileroWindowModel {
        AppLogger.minimumLevel = .warning
        ModelRegistry.revisionOverrides[Repo.vad.remotePath] = sileroModelRevision
        let model = try await load(progressHandler: DownloadNotice(message: downloadNotice).handler)
        _ = try await model.probability(of: [Float](repeating: 0, count: windowSize), state: State())
        return model
    }

    /// Speech probability of `window` and the state for the next window. A short last
    /// window is padded by repeating its last sample, as `VadManager` pads a short chunk.
    func probability(of window: [Float], state: State) throws -> (Double, State) {
        var samples = Array(window.prefix(Self.windowSize))
        if samples.count < Self.windowSize {
            samples += [Float](repeating: samples.last ?? 0, count: Self.windowSize - samples.count)
        }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "audio_input": try Self.multiArray(state.context + samples),
            "hidden_state": try Self.multiArray(state.hidden),
            "cell_state": try Self.multiArray(state.cell),
        ]))
        let next = State(
            hidden: try Self.floats(output, "new_hidden_state", count: Self.stateSize),
            cell: try Self.floats(output, "new_cell_state", count: Self.stateSize),
            context: Array(samples.suffix(Self.contextSize))
        )
        return (Double(try Self.floats(output, "vad_output", count: 1)[0]), next)
    }

    private static func multiArray(_ values: [Float]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: values.count)], dataType: .float32)
        let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
        values.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: values.count) }
        return array
    }

    private static func floats(_ output: MLFeatureProvider, _ name: String, count: Int) throws -> [Float] {
        guard let array = output.featureValue(for: name)?.multiArrayValue,
              array.dataType == .float32, array.count >= count
        else {
            throw VadError.modelProcessingFailed("no \(name) output")
        }
        let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: pointer, count: count))
    }
}

/// Length of one Silero VAD window.
let sileroWindowSeconds = Double(SileroWindowModel.windowSize) / Double(VadManager.sampleRate)

/// When a channel's Silero state goes back to zero.
///
/// Silero VAD v6.0 carries its recurrent state through silence, and the longer the
/// silence the more that state damps the next onset. After 29 s of silence or room
/// noise, the first half second of moderate room-recorded speech scores 0.01 to 0.4
/// instead of 0.7, under `vad-threshold`, so the first words of the utterance were
/// lost. The official ONNX v6.0 model scores the same, so this is the model and not
/// vo's state handling. v6.2 damps less, but no 32 ms Core ML model of it exists. A
/// fresh state after a short silence scores the onset as one after a second of
/// silence does, the case the endpointing was calibrated on, since no pause in the
/// corpus reaches two seconds (docs/bench/parakeet-endpointing.md).
struct SileroStateReset {
    /// Windows below `silenceThreshold` in a row that reset the state. Two seconds is
    /// longer than any default pause inside an utterance and short enough that no
    /// damping shows yet.
    static let quietWindows = 62

    let silenceThreshold: Double
    private var quietRun = 0

    init(silenceThreshold: Double) {
        self.silenceThreshold = silenceThreshold
    }

    /// Whether the state should reset after a window scored `probability`. A long
    /// silence resets it every `quietWindows` windows.
    mutating func shouldReset(after probability: Double) -> Bool {
        guard probability < silenceThreshold else {
            quietRun = 0
            return false
        }
        quietRun += 1
        guard quietRun >= Self.quietWindows else { return false }
        quietRun = 0
        return true
    }
}

/// One channel's speech detector over the shared Silero model. Owned by one session task.
final class SileroSpeechDetector {
    private let model: SileroWindowModel
    private var state = SileroWindowModel.State()
    private var reset: SileroStateReset
    private let trace: ((String) -> Void)?
    private var processed = 0

    init(model: SileroWindowModel, silenceThreshold: Double, trace: ((String) -> Void)?) {
        self.model = model
        self.reset = SileroStateReset(silenceThreshold: silenceThreshold)
        self.trace = trace
    }

    func probability(_ frame: [Float]) async throws -> Double {
        let (probability, next) = try await model.probability(of: frame, state: state)
        state = next
        if reset.shouldReset(after: probability) {
            // The context is audio, not memory, so the next window still reads it.
            state = SileroWindowModel.State(context: next.context)
        }
        if let trace {
            trace(vadTraceFields(start: Double(processed) / Double(VadManager.sampleRate), probability: probability, frame: frame))
        }
        processed += frame.count
        return probability
    }
}
