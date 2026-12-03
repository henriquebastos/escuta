import Foundation
@preconcurrency import AVFoundation
import CoreAudio
import Darwin
import Translation

/// Monotonic sequence counter shared across channels.
actor SeqCounter {
    private var n = 0
    func next() -> Int {
        defer { n += 1 }
        return n
    }
}

/// Wrapper that lets us pass MicCapture/SpeakerCapture stop closures across actor
/// boundaries without making the capture classes themselves Sendable. They are owned
/// strictly by their channel Task and the registry is only ever invoked from a
/// serialized actor context (or from `runChannel`'s own defer), so this is safe.
struct AsyncStopper: @unchecked Sendable {
    let action: () async -> Void
}

/// A started live capture with its buffers and its stopper. Unchecked because `stop`
/// closes over a capture class. It runs exactly once, from whichever of the device-change
/// path and the shutdown path takes it from the channel's `RebindBox`.
struct LiveCapture: @unchecked Sendable {
    let stream: AsyncStream<TimedBuffer>
    let stop: () async -> Void
}

/// `TranslationBackend` over a `TranslationSession`. `@unchecked Sendable` because the
/// session is a non-Sendable class; `TranslationWorker` keeps at most one call in
/// flight per session, and an abandoned (stalled) session is never called again.
struct SessionTranslationBackend: TranslationBackend, @unchecked Sendable {
    let session: TranslationSession

    init(source: Locale.Language, target: Locale.Language) {
        session = TranslationSession(installedSource: source, target: target)
    }

    func prepare() async throws {
        try await session.prepareTranslation()
    }

    func translate(_ batch: [TranslationItem]) -> AsyncThrowingStream<TranslationItem, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    // A lone chunk, the common live case, keeps using the single-string
                    // call, so batching only changes behaviour while catching up.
                    if batch.count == 1 {
                        let response = try await session.translate(batch[0].text)
                        cont.yield(TranslationItem(seq: batch[0].seq, text: response.targetText))
                    } else {
                        let requests = batch.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.seq)) }
                        for try await response in session.translate(batch: requests) {
                            guard let id = response.clientIdentifier, let seq = Int(id) else { continue }
                            cont.yield(TranslationItem(seq: seq, text: response.targetText))
                        }
                    }
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}

/// Holds per-channel "stop the audio source" closures so the SIGINT handler can
/// stop capture before blocking on the save prompt. Without this the OS keeps
/// pulling mic/speaker frames while the user is deciding where to save the log.
actor StopRegistry {
    private var stoppers: [AsyncStopper] = []
    private var stopped: Bool = false

    /// Register a stopper. If `stopAll()` has already run, the stopper is invoked
    /// immediately instead of being stored — otherwise a channel that finished
    /// starting its audio source after SIGINT would leave that source running
    /// while the save prompt blocks.
    func register(_ stopper: AsyncStopper) async {
        if stopped {
            await stopper.action()
            return
        }
        stoppers.append(stopper)
    }

    /// Run every registered stopper exactly once, in registration order. Subsequent
    /// `register` calls invoke the stopper inline; subsequent `stopAll` calls are no-ops.
    func stopAll() async {
        stopped = true
        let pending = stoppers
        stoppers.removeAll()
        for s in pending { await s.action() }
    }
}

/// Ends every running channel's engine input on Ctrl-C and reports when the channels
/// have drained, so the speech an engine still holds (an utterance not yet cut, a
/// volatile tail, a child's buffered audio) is finalized the way it is at file EOF
/// instead of being lost.
actor ChannelDrain {
    private var draining = false
    private var nextChannelID = 0
    private var running: Set<Int> = []
    private var inputEnders: [Int: @Sendable () async -> Void] = [:]
    private var nextWaiterID = 0
    private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]

    /// Register a channel whose engine session is running, with how to end its input.
    /// Once a drain has begun, the input ends at once, so a channel that finished
    /// starting after Ctrl-C does not hold the drain until its timeout.
    func channelStarted(endInput: @escaping @Sendable () async -> Void) -> Int {
        let id = nextChannelID
        nextChannelID += 1
        running.insert(id)
        if draining {
            Task { await endInput() }
        } else {
            inputEnders[id] = endInput
        }
        return id
    }

    /// The channel has forwarded its last event and its translations have landed.
    func channelEnded(_ id: Int) {
        running.remove(id)
        inputEnders[id] = nil
        guard running.isEmpty else { return }
        let all = waiters.values
        waiters.removeAll()
        for waiter in all { waiter.resume(returning: true) }
    }

    /// End every channel's input, then wait until every channel has ended or `timeout`
    /// has passed. True when they all ended. The inputs end in their own tasks, so one
    /// that cannot end (a capture stuck in a reopen backoff) cannot stall the timeout.
    func drain(timeout: Duration) async -> Bool {
        if !draining {
            draining = true
            for endInput in inputEnders.values { Task { await endInput() } }
            inputEnders.removeAll()
        }
        if running.isEmpty { return true }
        let id = nextWaiterID
        nextWaiterID += 1
        let timer = Task {
            try? await Task.sleep(for: timeout)
            self.expire(id)
        }
        let drained = await withCheckedContinuation { waiters[id] = $0 }
        timer.cancel()
        return drained
    }

    private func expire(_ id: Int) {
        waiters.removeValue(forKey: id)?.resume(returning: false)
    }
}

/// Why a live channel rebuilds its capture.
enum CaptureChange: Sendable, Equatable {
    /// The system default device changed.
    case device
    /// A `--speaker-app` app started an audio process that the live speaker tap refused.
    case speakerApps
}

/// Coordinates a channel's device-follow rebind between the device-change callback
/// (which fires on the main queue, where DefaultDeviceChangeListener installs it) and
/// the feeder task that pulls audio buffers.
/// The lock is the only shared state; the capture objects stay owned by their channel.
final class RebindBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requestedChange: CaptureChange?
    private var stopped = false
    private var current: (() async -> Void)?

    /// Record the active capture's stopper, replacing the previous one across rebinds.
    /// Returns false, leaving the caller to stop the just-started capture itself, when:
    ///   - the channel is shutting down (`stopCurrent` already ran and would not see a
    ///     capture registered after it, which would resume capture during the save prompt), or
    ///   - a rebind was already requested before this capture registered. A device-change
    ///     can fire in the window between `cap.start()` and `setCurrent`, when there is no
    ///     stopper to take yet; `requestRebindAndTakeStopper` then returns nil and only
    ///     records the change. Rejecting here makes the caller stop the capture so the
    ///     feeder sees the ended stream and rebuilds, instead of the request being lost.
    func setCurrent(_ stop: @escaping () async -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, requestedChange == nil else { return false }
        current = stop
        return true
    }

    /// Device-change callback entry. Atomically marks a rebind wanted and takes the
    /// active capture's stopper so the caller stops it exactly once. Returns nil when the
    /// channel is already shutting down (stopCurrent took the stopper), so the
    /// device-change path (main queue) and the shutdown path (stop registry) never stop
    /// the same capture concurrently. The capture classes have no internal locking, so a
    /// concurrent double stop would be a data race. A device change pending with a
    /// speaker-app change keeps its own notice, since the rebuild covers both.
    func requestRebindAndTakeStopper(for change: CaptureChange = .device) -> (() async -> Void)? {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return nil }
        if requestedChange != .device { requestedChange = change }
        let stop = current
        current = nil
        return stop
    }

    /// Feeder check after a capture's stream ends: the change it ended for (rebuild the
    /// capture), or nil if the channel is shutting down.
    func takeRebindRequest() -> CaptureChange? {
        lock.lock(); defer { lock.unlock() }
        guard let change = requestedChange, !stopped else { return nil }
        requestedChange = nil
        return change
    }

    /// Stop the active capture and mark the channel stopped so no rebind races shutdown.
    func stopCurrent() async {
        await takeForShutdown()?()
    }

    /// Synchronous locked section, kept out of the async caller so the lock is never
    /// held across a suspension point.
    private func takeForShutdown() -> (() async -> Void)? {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        let stop = current
        current = nil
        return stop
    }
}

/// End-to-end pipeline that orchestrates one or more audio channels.
///
/// For each enabled channel:
///   AudioSource -> AVAudioConverter -> TranscriptionEngine -> finalized segment
///                                                          -> TranslationSession
///                                                          -> Renderer
///
/// Mic and Speaker run concurrently in a TaskGroup but share one renderer + one seq counter,
/// so the output order reflects which channel finalized first.
struct Pipeline {
    let engine: any TranscriptionEngine
    /// One or more source locales, the same list the engine was built with. The first
    /// is the source language of a segment that carries no `lang` of its own, and each
    /// entry keys its translation pair.
    let sourceLocales: [Locale]
    /// Target locales for translation, position-paired with `sourceLocales`. nil
    /// → transcribe only. When provided, length must match `sourceLocales` (Listen
    /// validates this), so the per-utterance routing `srcLocales[i] → dstLocales[i]`
    /// is a direct array lookup.
    let targetLocales: [Locale]?
    let renderer: any Renderer
    let enableMic: Bool
    let enableSpeaker: Bool
    let voiceProcessing: Bool  // apply AEC + NR + AGC on mic input
    let micDeviceID: AudioDeviceID?  // nil = follow system default input
    let speakerDeviceUID: String?    // nil = follow system default output
    /// The apps whose audio the speaker channel takes (`--speaker-app`). Nil taps the
    /// whole system output.
    var speakerApps: SpeakerApps? = nil
    /// When set, transcribe this file instead of mic / speaker. Mic and speaker flags
    /// are ignored in this mode (Listen.swift's validation rejects the combination so
    /// they're never both true here).
    let inputURL: URL?
    /// With `--input -`, file mode reads raw 16 kHz mono s16le PCM from this descriptor
    /// instead of `inputURL`.
    var rawPCMDescriptor: Int32? = nil
    /// `--record-audio`, one WAV per channel of the samples fed to the engine.
    var recordAudio: AudioRecording? = nil
    /// The open recordings, closed when `run()` ends and by `cancel()`.
    let recorders: AudioRecorders = AudioRecorders()
    /// Lets callers (notably the SIGINT handler in Listen.swift) stop every active
    /// audio source without having to wait for `run()` to unwind on its own.
    let stops: StopRegistry = StopRegistry()
    /// Ends the channels' engine inputs on Ctrl-C (`drain(timeout:)`).
    let drains: ChannelDrain = ChannelDrain()
    /// Called each time a channel builds its translation lanes. Tests use it to check
    /// that lanes wait for the engine's `.ready`, which no output reveals.
    var onTranslationLanesStarted: (@Sendable () -> Void)? = nil
    /// Opens a live channel's capture and starts it, calling `onChange` when it has to be
    /// rebuilt. Nil opens the real device. Tests pass a fake.
    var openCapture: (@Sendable (_ channel: AudioChannel, _ onChange: @escaping @Sendable (CaptureChange) -> Void) async throws -> LiveCapture)? = nil
    /// Where the pipeline reports its events (downloads, `prepared`, `ready`, `capture`,
    /// recording warnings). Tests read them to check what comes when.
    var events: @Sendable (Event) -> Void = { report($0) }
    /// `--text-filter`. Every finalized segment passes through it before `seq`,
    /// translation and output.
    var textFilter: TextFilter? = nil
    /// Where the `VO_TRACE_LEVEL` lines go, nil when it is off. Tests read them.
    /// Where the `level` records go, nil when no one reads them, so nothing is framed.
    var levelTrace: (@Sendable (Event) -> Void)? = Events.current.wants(.level, trace: .level) ? reportLevel : nil

    func run() async throws {
        let counter = SeqCounter()

        // Listen.parseLocaleList already rejects duplicate --src entries at the
        // CLI boundary, but pin the invariant here so a future caller (a test,
        // an embedding) gets a clear crash instead of subtle misrouting:
        // ChunkReconciler's candidate dictionary, `lastSeenStart`, the
        // dstLangByLocale map, and the translation lanes table are all keyed by
        // `identifier(.bcp47)`, so a duplicate would silently collapse two
        // configured pairs into one and break dedup / routing.
        precondition(
            Set(sourceLocales.map { $0.identifier(.bcp47) }).count == sourceLocales.count,
            "Pipeline requires sourceLocales to be unique by BCP-47 identifier; Listen.parseLocaleList enforces this at the CLI boundary."
        )
        if let targetLocales {
            // Listen.parseLocaleList already rejects unequal --src / --dst lengths
            // at the CLI boundary, but pin the invariant here so a future caller
            // that bypasses Listen (a test, an embedding) gets a clear crash
            // instead of a silently truncated `zip` that skips validation for
            // some pairs and later traps on `targetLocales[i]` out of bounds.
            precondition(
                sourceLocales.count == targetLocales.count,
                "Pipeline requires sourceLocales.count == targetLocales.count; Listen.parseLocaleList enforces this at the CLI boundary."
            )
        }

        // File mode runs a single channel with its own timeline origin at 0, so audio
        // offsets in the JSONL line up with the file's playback position. Live mode
        // shares one host-time origin between the mic and speaker channels.
        // Every dependency is on disk before any capture opens or any component loads.
        // A download is never recorded, and a dependency the run cannot have (a
        // translation model only System Settings installs) fails it before any download.
        try await resolveDependencies(
            engine.dependencies + translationDependencies + (textFilter.map { [$0.dependency] } ?? []),
            notify: events)

        // Opened after the dependencies, so a run that stops on one leaves no file, and
        // before any capture, so the first sample is recorded. A WAV is valid after
        // every write, so closing it here and in cancel() releases it, and removes a
        // file that never got a format because the engine got no audio.
        let events = events
        let recordings = try await recordAudio?.open(notice: {
            events(.warning("recording-stopped", $0, hint: "Free disk space, or record a shorter run. The transcription goes on."))
        }) ?? [:]
        await recorders.register(recordings.values)
        do {
            if let textFilter {
                try await runFiltered(through: textFilter, counter: counter, recordings: recordings)
            } else {
                try await runChannels(counter: counter, recordings: recordings)
            }
        } catch {
            await recorders.closeAll()
            throw error
        }
        await recorders.closeAll()
    }

    /// Run the channels with the filter started first and ended after them. A filter
    /// that fails while no segment waits still fails the run at once.
    private func runFiltered(
        through textFilter: TextFilter, counter: SeqCounter, recordings: [AudioChannel: WAVRecorder]
    ) async throws {
        try textFilter.start()
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        try await self.runChannels(counter: counter, recordings: recordings)
                    } catch {
                        // The other task waits for the filter to end, and a filter
                        // waits on its stdin, so a channel error has to stop it.
                        await textFilter.shutdown()
                        throw error
                    }
                    try await textFilter.finish()
                }
                group.addTask { try await textFilter.waitUntilEnded() }
                for try await _ in group {}
            }
        } catch {
            await textFilter.shutdown()
            throw error
        }
    }

    private func runChannels(counter: SeqCounter, recordings: [AudioChannel: WAVRecorder]) async throws {
        if inputURL != nil || rawPCMDescriptor != nil {
            try await prepareRun()
            try await runFileChannel(counter: counter, sessionStart: 0, recorder: recordings[.file])
            await renderer.handle(.eof)
            await renderer.flush()
            return
        }

        // With the dependencies on disk, capture opens while the models load, since each
        // takes about 0.2 s or more and the user can speak as soon as the mic is open. The
        // channels queue what they capture until the engine is prepared.
        //
        // sessionStart is the shared origin for both channels' audio offsets, on the
        // host-time clock the captured buffers carry. It is taken just before any capture
        // opens, after any download, so the resampler can align each channel's engine
        // input to this one instant and the leading silence it pads covers only the
        // capture open.
        let sessionStart = hostTimeNowSeconds()
        let sessionStartDate = Date()
        let preparation = Task { try await prepareRun() }
        defer { preparation.cancel() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            if enableMic {
                group.addTask {
                    try await self.runChannel(channel: .mic, counter: counter, sessionStart: sessionStart, sessionStartDate: sessionStartDate, preparation: preparation, recorder: recordings[.mic])
                }
            }
            if enableSpeaker {
                group.addTask {
                    try await self.runChannel(channel: .speaker, counter: counter, sessionStart: sessionStart, sessionStartDate: sessionStartDate, preparation: preparation, recorder: recordings[.speaker])
                }
            }
            for try await _ in group {}
        }

        await renderer.handle(.eof)
        await renderer.flush()
    }

    /// The translation model of every pair. It cannot be fetched headlessly, so its
    /// check fails fast with install instructions rather than letting every chunk
    /// surface a failure.
    private var translationDependencies: [any Dependency] {
        guard let targetLocales else { return [] }
        return zip(sourceLocales, targetLocales).map { TranslationModel(source: $0, target: $1) }
    }

    /// Load the engine once, from disk, before any engine session. Both channels share
    /// it, so doing this here instead of per channel loads each model once.
    private func prepareRun() async throws {
        let prepareStarted = ContinuousClock.now
        try await engine.prepare()
        events(.prepared(engine: engine.name, seconds: (ContinuousClock.now - prepareStarted) / .seconds(1)))
    }

    /// How long Ctrl-C waits for the engines to finalize the speech they hold. Parakeet
    /// decodes a held utterance in about 0.2 s, and the last chunk's translation takes
    /// about as long again, so 3 s covers a slower engine (a CPU external engine on a
    /// long utterance) while Ctrl-C still feels immediate. An engine that needs longer
    /// is likely wedged, and the caller then stops it with `cancel()`.
    static let drainTimeout = Duration.seconds(3)

    /// Stop every audio source, end each channel's engine input so the engine finalizes
    /// its trailing speech as at file EOF, and wait for the channels to forward it and
    /// for its translations to land. True when every channel ended within `timeout`.
    /// Ending the input lets `run()` return, so the caller has to own finalization
    /// before calling this (Listen.swift claims its FinalizeGate first).
    func drain(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        await stops.stopAll()
        let drained = await drains.drain(timeout: timeout)
        // The filter's input closes only after the last segment, so a channel that is
        // still running leaves it to `cancel()`.
        guard let textFilter, drained else { return drained }
        textFilter.closeInput()
        return await textFilter.waitForEnd(timeout: deadline - .now)
    }

    /// Stop every registered audio source, then let the engine release what would
    /// outlive vo (an external engine's child processes). Idempotent. Runs after
    /// `drain(timeout:)`, or alone on a repeat Ctrl-C that exits at once.
    func cancel() async {
        await stops.stopAll()
        async let filterStopped: Void? = textFilter?.shutdown()
        await engine.shutdown()
        _ = await filterStopped
        await recorders.closeAll()
    }

    // MARK: - Per-channel

    private func runChannel(
        channel: AudioChannel,
        counter: SeqCounter,
        sessionStart: Double,
        sessionStartDate: Date,
        preparation: Task<Void, Error>,
        recorder: WAVRecorder?
    ) async throws {
        let channelStarted = ContinuousClock.now

        // Start audio capture and the resampler BEFORE the engine warms up so any
        // speech the user produces during the ANE compile window lands in `input`
        // instead of being lost. Without this ordering the ~1.5 s warm-up would
        // silently drop the first words of a session. With cached models capture also
        // starts before `preparation` ends (see `run()`), and the capture stream holds
        // the device-format buffers until the engine's input format is known.
        //
        // An unpinned channel follows the system default device: if the default
        // changes mid-session, the capture is rebuilt on the new default and keeps
        // feeding the same engine session, so the session continues instead of stopping.
        // A pinned (--select-device) channel installs no device-change listener, so
        // makeCapture below runs exactly once.
        let rebind = RebindBox()
        let openCapture = self.openCapture ?? { channel, onChange in
            try await self.openDeviceCapture(channel: channel, onChange: onChange)
        }

        @Sendable func makeCapture() async throws -> AsyncStream<TimedBuffer> {
            // Route device-loss stopping through the box so stop runs exactly once even
            // when a device-change event (main queue) races shutdown (stop registry): the
            // box hands the stopper to whichever path takes it first, the other gets nil.
            // This also avoids capturing the capture, so onChange cannot retain-cycle it.
            let onChange: @Sendable (CaptureChange) -> Void = { [weak rebind] change in
                guard let stop = rebind?.requestRebindAndTakeStopper(for: change) else { return }
                Task { await stop() }
            }
            let capture = try await openCapture(channel, onChange)
            // If shutdown already started, stop the capture we just built rather
            // than registering it (the box would otherwise hold a running capture).
            if !rebind.setCurrent(capture.stop) { await capture.stop() }
            return capture.stream
        }

        // The box always stops whichever capture is currently active, across rebinds.
        let stopper: () async -> Void = { await rebind.stopCurrent() }

        // First capture; a failure here propagates as a normal start error. A failed
        // preparation is reported first, as it was when it ran before any capture.
        let firstStream: AsyncStream<TimedBuffer>
        do {
            firstStream = try await makeCapture()
        } catch {
            try await preparation.value
            throw error
        }

        // Register the per-channel stopper so a SIGINT-triggered cancel() halts
        // capture before any save prompt blocks the main task.
        await stops.register(AsyncStopper(action: stopper))

        // Every sample from here on reaches the engine, so this is when the channel is
        // ready for speech, whether or not the engine is prepared yet.
        let readySeconds = (ContinuousClock.now - channelStarted) / .seconds(1)
        events(Event(type: .capture, channel: channel, fields: ["state": "opened"]))
        events(.ready(
            channel: channel,
            seconds: readySeconds,
            sessionStart: sessionStartDate,
            trace: String(format: "vo trace: engine=%@ channel=%@ ready=%.3f", engine.name, channel.rawValue, readySeconds)))

        let inputFormat = Task {
            try await preparation.value
            return try await engine.inputFormat()
        }

        // Unbounded: device callbacks already pace live capture, and the queue has to
        // absorb everything captured while the engine warms up.
        let input = PCMInput(capacity: nil)
        let resampler = makeResampler(
            channel: channel,
            sessionStart: sessionStart,
            inputFormat: inputFormat,
            firstStream: firstStream,
            rebind: rebind,
            input: input,
            recorder: recorder,
            makeCapture: makeCapture
        )

        // The drain stops capture first, so the resampler ends once it has fed what the
        // capture delivered, and only then does the input end. A drain during
        // preparation still feeds what was captured, once the input format is known.
        let drainID = await drains.channelStarted(endInput: {
            await resampler.value
            await input.finish()
        })

        let lanes = TranslationLanes(make: makeTranslationLanes)
        do {
            // A failed preparation stops the capture below, so the mic does not stay on.
            _ = try await inputFormat.value
            try Task.checkCancellation()
            try await forwardEngineEvents(
                engine.transcribe(channel: channel, input: input),
                channel: channel,
                counter: counter,
                lanes: lanes,
                timestampFor: { _ in Date() }
            )
            // A cancelled consumer sees the event stream end rather than throw, so take
            // the catch path here instead of waiting on in-flight translations.
            try Task.checkCancellation()
        } catch {
            resampler.cancel()
            await input.finish()
            lanes.cancel()
            await stopper()
            await drains.channelEnded(drainID)
            throw error
        }

        resampler.cancel()
        await input.finish()
        await stopper()
        await lanes.finish()
        await drains.channelEnded(drainID)
    }

    /// Open and start the real device of a live channel.
    private func openDeviceCapture(
        channel: AudioChannel,
        onChange: @escaping @Sendable (CaptureChange) -> Void
    ) async throws -> LiveCapture {
        switch channel {
        case .mic:
            let cap = MicCapture(voiceProcessing: voiceProcessing, deviceID: micDeviceID)
            cap.onDeviceLost = { onChange(.device) }
            try cap.start()
            return LiveCapture(stream: cap.stream, stop: { cap.stop() })
        case .speaker:
            let cap = SpeakerCapture(outputDeviceUID: speakerDeviceUID, speakerApps: speakerApps)
            cap.onDeviceLost = { onChange(.device) }
            cap.onSpeakerAppsChanged = { onChange(.speakerApps) }
            try await cap.start()
            return LiveCapture(stream: cap.stream, stop: { await cap.stop() })
        case .file:
            // runFileChannel is the file-mode entry; runChannel is never called with .file.
            fatalError("runChannel does not handle .file; use runFileChannel")
        }
    }

    /// Map one channel's engine events onto the renderer and the translation lanes.
    /// `seq` is assigned here, when a segment is forwarded, so the renderer's
    /// source-order commit follows the order segments leave the engines.
    ///
    /// `timestampFor` returns the wall-clock instant a finalized segment represents.
    /// Live mode passes `_ in Date()` (now); file mode passes
    /// `start in localEpoch + start` so timestamp tracks the file's own timeline.
    private func forwardEngineEvents(
        _ events: AsyncThrowingStream<EngineEvent, Error>,
        channel: AudioChannel,
        counter: SeqCounter,
        lanes: TranslationLanes,
        timestampFor: (Double?) -> Date,
        pacer: RealtimePacer? = nil
    ) async throws {
        let configuredSourceLang = sourceLocales[0].identifier(.bcp47)
        var dstLangByLocale: [String: String] = [:]
        if let targetLocales {
            for (i, src) in sourceLocales.enumerated() {
                dstLangByLocale[src.identifier(.bcp47)] = targetLocales[i].identifier(.bcp47)
            }
        }

        let sessionStarted = ContinuousClock.now
        for try await event in events {
            // A speech boundary is only a record. It comes before the segment, so it
            // must not start the translation or the pacer early.
            if case .speech(let boundary) = event {
                self.events(.speech(channel: channel, boundary))
                continue
            }
            // Translation warm-up waits for the engine's own warm-up, so the two do not
            // compete at startup. An engine that never says `.ready` still gets its
            // lanes before the first segment needs one.
            lanes.start()
            pacer?.engineReady()
            switch event {
            case .ready:
                // A live channel wrote its ready line when its capture started, since
                // audio queues from then on. A file has no capture, so its ready line is
                // the engine's.
                if channel == .file {
                    let seconds = (ContinuousClock.now - sessionStarted) / .seconds(1)
                    self.events(.trace(
                        "engine-ready",
                        channel: channel,
                        fields: ["seconds": .seconds(seconds)],
                        line: String(format: "vo trace: engine=%@ channel=%@ ready=%.3f", engine.name, channel.rawValue, seconds)))
                }
                continue
            case .speech:
                continue
            case .volatile(let text):
                await renderer.handle(.volatile(channel: channel, text: text))
            case .finalized(let segment):
                let srcLang = segment.lang ?? configuredSourceLang
                // The renderer formats offsets through Int(_:), which traps on a
                // non-finite value, so no engine's offset reaches it unguarded.
                let start = segment.start.flatMap { $0.isFinite ? $0 : nil }
                let end = segment.end.flatMap { $0.isFinite ? $0 : nil }
                if let pacer, let end, let (latency, eof) = pacer.latency(segmentEnd: end) {
                    self.events(Event(
                        type: .latency,
                        channel: channel,
                        fields: ["end": .seconds(end), "latency": .seconds(latency), "eof": .bool(eof), "text": .string(segment.text)],
                        stderr: [.trace(.realtime, String(format: "vo trace: engine=%@ channel=%@ realtime end=%.3f latency=%.3f eof=%@ text=%@", engine.name, channel.rawValue, end, latency, eof ? "true" : "false", segment.text.debugDescription))]
                    ))
                }
                // With --dst set, a segment in a language that has no lane (an engine
                // that reports a language other than --src) never gets a translation.
                // Waiting for one would hold the ordered commit, and every later chunk,
                // until EOF, so the renderer commits it untranslated instead.
                let lane = lanes.lane(forSource: srcLang)
                let renderer = renderer
                let timing = ChunkTiming(timestamp: timestampFor(start), audioStart: start, audioEnd: end)
                let dstLang = dstLangByLocale[srcLang]
                let confidence = segment.confidence
                // seq is assigned at commit, so a segment the text filter drops leaves no
                // gap, and the filter's one answer order sets the order across channels.
                let commit: @Sendable (String) async -> Void = { text in
                    let seq = await counter.next()
                    await renderer.handle(.finalized(
                        channel: channel,
                        seq: seq,
                        source: text,
                        timing: timing,
                        confidence: confidence,
                        srcLangOverride: srcLang,
                        dstLangOverride: dstLang,
                        awaitsTranslation: lane != nil
                    ))
                    lane?.builder.yield(TranslationItem(seq: seq, text: text))
                }
                if let textFilter {
                    try await textFilter.filter(
                        TextFilterSegment(channel: channel, lang: srcLang, text: segment.text, start: start, end: end),
                        commit: commit)
                } else {
                    await commit(segment.text)
                }
            }
        }
    }

    /// One translator + matching chunk-feeder per (src → dst) pair, keyed by the
    /// source locale's BCP-47 identifier. Empty when `targetLocales` is nil
    /// (transcribe-only).
    fileprivate struct TranslationLane: Sendable {
        let translator: Task<Void, Never>
        let builder: AsyncStream<TranslationItem>.Continuation
    }

    /// A channel's translation lanes, built on first use so translation warm-up starts
    /// once the engine is ready rather than alongside its warm-up. Owned by one channel
    /// task and never shared across tasks.
    fileprivate final class TranslationLanes {
        private let make: () -> [String: TranslationLane]
        private var lanes: [String: TranslationLane]?

        init(make: @escaping () -> [String: TranslationLane]) {
            self.make = make
        }

        /// Build the lanes if they do not exist yet. Idempotent.
        func start() {
            if lanes == nil { lanes = make() }
        }

        func lane(forSource lang: String) -> TranslationLane? {
            lanes?[lang]
        }

        /// Close the feeders and wait for every pending translation to land.
        func finish() async {
            guard let lanes else { return }
            for lane in lanes.values { lane.builder.finish() }
            for lane in lanes.values { await lane.translator.value }
        }

        /// Close the feeders and abandon pending translations (error path).
        func cancel() {
            guard let lanes else { return }
            for lane in lanes.values { lane.builder.finish() }
            for lane in lanes.values { lane.translator.cancel() }
        }
    }

    private func makeTranslationLanes() -> [String: TranslationLane] {
        guard let targetLocales else { return [:] }
        onTranslationLanesStarted?()
        var m: [String: TranslationLane] = [:]
        for (i, src) in sourceLocales.enumerated() {
            let dst = targetLocales[i]
            let (chunkSeq, builder) = AsyncStream<TranslationItem>.makeStream()
            let translator = makeTranslator(source: src, target: dst, chunkSeq: chunkSeq)
            m[src.identifier(.bcp47)] = TranslationLane(translator: translator, builder: builder)
        }
        return m
    }

    /// Resample + device-follow task: pull from the active capture, convert to the
    /// engine's input format, and push into the engine input. When the capture's
    /// stream ends because the default device changed, rebuild on the new default
    /// and keep feeding the same input. Captured buffers wait in the capture stream,
    /// in the device format, until `inputFormat` resolves after the engine is prepared,
    /// and then in `input` while the engine warms up; it drains them once its session
    /// starts. A failed `inputFormat` feeds nothing, and the channel stops the capture.
    private func makeResampler(
        channel: AudioChannel,
        sessionStart: Double,
        inputFormat: Task<AVAudioFormat, Error>,
        firstStream: AsyncStream<TimedBuffer>,
        rebind: RebindBox,
        input: PCMInput,
        recorder: WAVRecorder?,
        makeCapture: @escaping @Sendable () async throws -> AsyncStream<TimedBuffer>
    ) -> Task<Void, Never> {
        let events = events
        let makeAnalysis = inputAnalysisFactory(channel: channel)
        return Task.detached {
            guard let inputFormat = try? await inputFormat.value else { return }
            let analysis = makeAnalysis(inputFormat)
            await recorder?.begin(format: inputFormat)
            var stream = firstStream
            // Host time up to which audio (real plus bridging silence) has been fed to the
            // engine. nil until the first buffer, when sessionStart is the baseline so
            // engine input time 0 maps onto it. Keeps the engine's sample timeline aligned
            // with the shared host-time axis.
            var fedEndHostTime: Double? = nil
            while true {
                for await timed in stream {
                    let reference = fedEndHostTime ?? sessionStart
                    // Clamp to the fed marker so it stays monotonic. A buffer that fell back
                    // to `hostTimeNowSeconds()` (callback time) can report a host time later
                    // than the next buffer's valid platform timestamp; without the clamp that
                    // next buffer would push the marker backwards and the iteration after it
                    // would inject spurious silence and drift the timeline. With all-valid
                    // timestamps h is already >= reference, so this is a no-op there.
                    let h = max(timed.hostTime, reference)
                    // Bridge the span since the last fed audio with silence so the engine
                    // timeline tracks host time. The initial offset from sessionStart, a
                    // device-rebind reopen gap, and a hole left by a failed convert all
                    // collapse to "fill [fedEnd, h) with silence". A near-zero span rounds
                    // to no samples and is skipped, so a contiguous stream injects nothing.
                    await feedSilence(seconds: h - reference, format: inputFormat) { silence in
                        analysis?.record(silence)
                        await sendToEngine(silence, input: input, recorder: recorder)
                    }
                    // Advance the fed position past h only by audio actually fed. If the
                    // convert fails, the hole stays open and the next buffer bridges it with
                    // silence above, rather than silently shifting later offsets. The
                    // pre-conversion duration in seconds is resampling-invariant, so it is
                    // the right amount to advance this host-time marker by.
                    if let converted = convertBuffer(timed.buffer, to: inputFormat) {
                        analysis?.record(converted)
                        await sendToEngine(converted, input: input, recorder: recorder)
                        fedEndHostTime = h + Double(timed.buffer.frameLength) / timed.buffer.format.sampleRate
                    } else {
                        fedEndHostTime = h
                    }
                }
                // A cancelled task is shutting down, so do not start a new capture even
                // if a device-change request raced in. The request alone is not enough:
                // the catch-path cleanup calls resampler.cancel() before the box is
                // marked stopped, leaving a window where a request would still be pending.
                guard !Task.isCancelled, let change = rebind.takeRebindRequest() else { break }
                // The new stream's first buffer bridges the reopen gap from
                // fedEndHostTime automatically, so no extra state is needed here.
                guard let reopened = await reopenCapture(channel: channel, change: change, events: events, makeCapture: makeCapture) else { break }
                stream = reopened
            }
            analysis?.finish()
            // Leave `input` open when capture stops. Ending it lets pipeline.run() return
            // once every channel has, so a spent reopen budget would end the session on
            // its own while vo still looks live. Only the Ctrl-C drain ends it, after the
            // SIGINT handler has claimed finalization in Listen.swift.
        }
    }

    /// Translation worker for one (src → dst) locale pair. The caller spawns one of
    /// these per pair in the source-locale list and routes each finalized segment's
    /// text to the worker matching its source language.
    ///
    /// Same-language pair (e.g. `--src ja-JP --dst ja-JP`, useful when one direction
    /// of a bidirectional setup should pass through untranslated) bypasses the
    /// TranslationSession entirely and echoes source text as target. The Translation
    /// framework rejects identity pairs as unsupported, so we must not call it.
    ///
    /// TranslationSession is non-Sendable so each one is created inside the worker,
    /// through `makeBackend`, rather than hoisted here.
    private func makeTranslator(source: Locale, target: Locale, chunkSeq: AsyncStream<TranslationItem>) -> Task<Void, Never> {
        let renderer = renderer
        if isSameLanguage(source, target) {
            return Task {
                for await item in chunkSeq {
                    await renderer.handle(.translated(seq: item.seq, target: item.text))
                }
            }
        }
        let sourceLang = source.language
        let targetLang = target.language
        let worker = TranslationWorker(
            makeBackend: { SessionTranslationBackend(source: sourceLang, target: targetLang) },
            onResult: { await renderer.handle(.translated(seq: $0.seq, target: $0.text)) },
            onNotice: { report(.warning("translation-stalled", $0)) }
        )
        return Task { await worker.run(chunks: chunkSeq) }
    }

    // MARK: - File channel

    /// Drive the same engine + TranslationSession pipeline from an on-disk audio file
    /// rather than a live capture. Differences from runChannel:
    ///   - single source, no device-follow / RebindBox machinery
    ///   - sessionStart is 0, so audio offsets in JSONL line up with the file's playback
    ///     position (the first buffer's hostTime is also 0; the resampler injects no
    ///     leading silence)
    ///   - end-to-end backpressure via a pull-based source (`FileSource`, or
    ///     `RawPCMSource` for `--input -`) plus a bounded `PCMInput`. A push stream
    ///     would let memory grow with file duration when the disk feeds audio faster
    ///     than the engine drains it.
    ///   - the engine input ends when the file hits EOF, which makes the engine finalize
    ///     its trailing speech and finish its event stream, so this function returns
    ///     without external cancel.
    ///     A mid-stream read failure surfaces as a thrown VoError.inputFileReadFailed
    ///     via `try await resampler.value` at the end, instead of the silent truncation
    ///     a `break`-on-error feeder would produce.
    private func runFileChannel(
        counter: SeqCounter,
        sessionStart: Double,
        recorder: WAVRecorder?
    ) async throws {
        let inputFormat = try await engine.inputFormat()

        let source: any PullAudioSource
        let readFailed: @Sendable (Error) -> VoError
        if let rawPCMDescriptor {
            do {
                source = try RawPCMSource(fileDescriptor: rawPCMDescriptor)
            } catch {
                throw VoError.standardInputSetupFailed(underlying: error)
            }
            readFailed = { VoError.standardInputReadFailed(underlying: $0) }
        } else if let inputURL {
            do {
                source = try FileSource(url: inputURL)
            } catch {
                throw VoError.inputFileOpenFailed(url: inputURL, underlying: error)
            }
            readFailed = { VoError.inputFileReadFailed(url: inputURL, underlying: $0) }
        } else {
            preconditionFailure("file mode needs inputURL or rawPCMDescriptor")
        }
        // The file is open and nothing is fed yet, so every record of the channel comes
        // after this one. The engine's warm-up has its own `engine-ready` trace.
        events(.ready(channel: .file, seconds: 0, sessionStart: fileTimelineAnchor(), trace: nil))
        // After the file opens, so a wrong path leaves no file to block the next run.
        await recorder?.begin(format: inputFormat)

        // Register the stopper before any read so a SIGINT that races startup still
        // halts the feeder (StopRegistry invokes stoppers inline once stopAll has run).
        let stopper: () async -> Void = { source.stop() }
        await stops.register(AsyncStopper(action: stopper))

        // Capacity 8 is enough to absorb short producer / consumer rate mismatches
        // without ever holding more than a fraction of a second of PCM in memory:
        // 4096 frames per chunk × 8 ≈ 32 K frames, ~0.67 s at the typical 48 kHz
        // analyzer format and well under 1 MB for any mono / stereo float32 input.
        let input = PCMInput(capacity: 8)

        // Resampler: pull one buffer at a time from the file, bridge gaps with silence
        // exactly like runChannel does for live capture, and send into the bounded
        // input. `send` suspends when the input is full, so file reads are paced by
        // the engine's drain rate end-to-end. A read failure rethrows as
        // VoError.inputFileReadFailed; either way the input is finished, so the engine
        // has consumed everything before it finalizes.
        let pacer = realtimeTraceEnabled ? RealtimePacer() : nil
        let makeAnalysis = inputAnalysisFactory(channel: .file)
        let resampler: Task<Void, Error> = Task.detached {
            let analysis = makeAnalysis(inputFormat)
            var fedEndHostTime: Double? = nil
            while !Task.isCancelled {
                let timed: TimedBuffer?
                do {
                    timed = try await source.nextBuffer()
                } catch {
                    analysis?.finish()
                    await input.finish()
                    throw readFailed(error)
                }
                guard let timed else { break }
                let reference = fedEndHostTime ?? sessionStart
                let h = max(timed.hostTime, reference)
                await feedSilence(seconds: h - reference, format: inputFormat) { silence in
                    analysis?.record(silence)
                    await sendToEngine(silence, input: input, recorder: recorder)
                }
                if let converted = convertBuffer(timed.buffer, to: inputFormat) {
                    let bufferEnd = h + Double(timed.buffer.frameLength) / timed.buffer.format.sampleRate
                    await pacer?.waitToFeed(audioEnd: bufferEnd)
                    analysis?.record(converted)
                    await sendToEngine(converted, input: input, recorder: recorder)
                    fedEndHostTime = bufferEnd
                } else {
                    fedEndHostTime = h
                }
            }
            pacer?.markInputEnded()
            analysis?.finish()
            await input.finish()
        }

        // In file mode, anchor timestamp to a "local-TZ epoch" (wall-clock
        // 1970-01-01T00:00:00 in the renderer's local timezone) plus
        // audio.start, so timestamp and audio.* are two views of the same
        // file position rather than two independent axes. ISO8601 with
        // local TZ then prints "1970-01-01T00:00:0X.XXX±HH:MM". Compute
        // the anchor by asking Calendar for the UTC instant whose local
        // clock reads 1970-01-01T00:00:00 in the captured TZ. Reusing
        // `secondsFromGMT(for: Date(timeIntervalSince1970: 0))` would
        // mix the offset at the Unix epoch instant with a different
        // anchor instant, which can disagree under historical/DST rules
        // and shift the rendered date away from 1970-01-01. The Calendar
        // round-trip stays consistent against the same TZ database the
        // formatter uses. Computed once outside the loop so a mid-run TZ
        // change cannot drift the anchor.
        let localEpoch = fileTimelineAnchor()

        // Stopping the source ends the input through the resampler, after the buffer it
        // is feeding, as at EOF.
        let drainID = await drains.channelStarted(endInput: { source.stop() })

        let lanes = TranslationLanes(make: makeTranslationLanes)
        do {
            try await forwardEngineEvents(
                engine.transcribe(channel: .file, input: input),
                channel: .file,
                counter: counter,
                lanes: lanes,
                // A missing audio.start (invalid range) falls back to the same anchor
                // as audio.start = 0 (the local-TZ epoch), not Unix epoch 00:00Z.
                timestampFor: { start in localEpoch.addingTimeInterval(start ?? 0) },
                pacer: pacer
            )
            // See runChannel for why a cancelled channel must throw here.
            try Task.checkCancellation()
        } catch {
            resampler.cancel()
            // Close the bounded input so a resampler suspended in `send` (input full at
            // the moment the engine failed) is unblocked. Without this, cancel alone
            // leaves the CheckedContinuation unresumed and the resampler task strands,
            // leaking its frame and the buffered AVAudioPCMBuffers.
            await input.finish()
            lanes.cancel()
            await stopper()
            await drains.channelEnded(drainID)
            throw error
        }

        await stopper()
        // An engine may finish its stream before draining the input. Stopping the file
        // source does not wake a resampler parked in `send` on the full input, so close
        // the input too or `resampler.value` below never returns. A no-op when the
        // input already ended.
        await input.finish()
        await lanes.finish()
        await drains.channelEnded(drainID)
        // The engine usually finished because the input ended. If the input ended on a
        // read failure, that failure is still pending on the resampler's value; rethrow
        // it here so a corrupt / truncated file does not surface as a clean exit.
        try await resampler.value
    }

}

/// The Translation framework's model for one pair. The framework only downloads via a
/// UI confirmation sheet, which a CLI cannot present, so an uninstalled pair would
/// otherwise fail silently on every chunk. The check fails fast with install
/// instructions instead.
struct TranslationModel: Dependency {
    let source: Locale
    let target: Locale

    var name: String { "translation model \(source.identifier(.bcp47)) to \(target.identifier(.bcp47))" }

    /// Same-language pairs (e.g. `ja-JP → ja-JP` in a bidi setup) are a no-op
    /// passthrough handled in `makeTranslator`; `LanguageAvailability.status`
    /// reports them as `.unsupported`, which would otherwise abort startup.
    func check() async throws -> Bool {
        if isSameLanguage(source, target) { return true }
        let status = await LanguageAvailability().status(from: source.language, to: target.language)
        switch status {
        case .installed:
            return true
        case .supported:
            throw VoError.translationModelNotInstalled(source: source, target: target)
        case .unsupported:
            throw VoError.unsupportedTranslationPair(source: source, target: target)
        @unknown default:
            // A status we don't recognize is not a confirmed install, so fail fast
            // rather than letting an unverified pair reach the per-chunk translate path.
            throw VoError.translationModelNotInstalled(source: source, target: target)
        }
    }
}

/// How many times a channel tries to reopen its capture after the default device changed
/// before it gives up and ends. With the backoff below this spans roughly ten minutes,
/// which covers a headset that stays busy for a good part of a meeting while still
/// terminating rather than retrying forever.
let maxReopenAttempts = 120
private let reopenBackoffBase = Duration.milliseconds(250)
private let reopenBackoffCap = Duration.seconds(5)

/// Delay before reopen attempt `attempt`, counted from 0 for the attempt that runs as soon
/// as the device change is seen. Doubles per failure up to `reopenBackoffCap`, so a device
/// that comes back immediately is picked up immediately, and one that is contended (a
/// conferencing app holding the headset profile) is not hammered for minutes.
func reopenBackoffDelay(attempt: Int) -> Duration {
    guard attempt > 0 else { return .zero }
    // Cap the shift before it is applied, not the product: 1 << 120 is undefined,
    // and the capped delay is reached long before the exponent gets large anyway.
    let doublings = min(attempt - 1, 16)
    let delay = reopenBackoffBase * (1 << doublings)
    return min(delay, reopenBackoffCap)
}

/// Rebuild a channel's capture after `change`, retrying while the device refuses to
/// open. A Bluetooth profile switch leaves the device unopenable (or reporting a format
/// that would make the tap install fail) for seconds at a time, and giving up on the
/// first refusal silently drops that channel for the rest of the session while vo still
/// looks healthy. Returns nil when the channel should end.
func reopenCapture(
    channel: AudioChannel,
    change: CaptureChange,
    events: @Sendable (Event) -> Void,
    maxAttempts: Int = maxReopenAttempts,
    backoff: (Int) -> Duration = reopenBackoffDelay(attempt:),
    makeCapture: @escaping @Sendable () async throws -> AsyncStream<TimedBuffer>
) async -> AsyncStream<TimedBuffer>? {
    let notices = ReopenNotices(channel: channel, change: change)
    let changeName = change == .device ? "device" : "speaker-app"
    var lastError: Error?
    for attempt in 0..<maxAttempts {
        let delay = backoff(attempt)
        if delay > .zero {
            do { try await Task.sleep(for: delay) } catch { return nil }
        }
        if Task.isCancelled { return nil }
        // One stderr notice per outage, not per attempt, so a long retry streak does
        // not bury the transcript's own stderr output. The record comes every attempt.
        events(Event(
            type: .capture,
            channel: channel,
            fields: ["state": "reopening", "change": .string(changeName), "attempt": .int(attempt + 1)],
            stderr: attempt == 1 ? [.notice(.warning, notices.retrying, code: "capture-reopening")] : []
        ))
        do {
            let stream = try await makeCapture()
            let notice = attempt == 0 ? notices.reopened : notices.back
            events(Event(
                type: .capture,
                channel: channel,
                fields: ["state": "opened", "change": .string(changeName), "attempt": .int(attempt + 1)],
                stderr: notice.map { [.notice(.info, $0, code: "capture-reopened")] } ?? []
            ))
            return stream
        } catch is CancellationError {
            return nil
        } catch {
            lastError = error
        }
    }
    // Flattened because a VoError description spans several lines, and this notice shares
    // stderr with a JSONL consumer's own logging, where one event has to stay one line.
    let reason = lastError.map { singleLine(describeError($0)) }
    events(Event(
        type: .capture,
        channel: channel,
        fields: ["state": "lost", "change": .string(changeName), "reason": .optional(reason)],
        stderr: [.notice(.warning, notices.gaveUp(reason: reason.map { " (\($0))" } ?? ""), code: "capture-lost")]
    ))
    return nil
}

/// The stderr notices of a capture rebuild. A speaker-app rebuild has already been
/// announced with the app that caused it, so its success says nothing more.
struct ReopenNotices {
    let channel: AudioChannel
    let change: CaptureChange

    var reopened: String? {
        switch change {
        case .device: "The \(channel.deviceDescription) changed. Following the new default."
        case .speakerApps: nil
        }
    }

    var back: String {
        switch change {
        case .device: "The \(channel.deviceDescription) is back. Following the new default."
        case .speakerApps: "The speaker tap is rebuilt."
        }
    }

    var retrying: String {
        switch change {
        case .device: "The \(channel.deviceDescription) changed but the new default could not be opened yet. Retrying…"
        case .speakerApps: "The speaker tap could not be rebuilt yet. Retrying…"
        }
    }

    func gaveUp(reason: String) -> String {
        switch change {
        case .device: "The \(channel.deviceDescription) could not be reopened after \(maxReopenAttempts) attempts\(reason). Stopping this channel."
        case .speakerApps: "The speaker tap could not be rebuilt after \(maxReopenAttempts) attempts\(reason). Stopping this channel."
        }
    }
}

/// Render an `Error` for the user. `VoError` and `CoreAudioError` carry their actionable
/// text in `description` and conform to no error protocol Foundation knows about, so
/// `localizedDescription` would flatten exactly the reason we want to show into NSError's
/// "The operation couldn't be completed." Mirrors `describe` in `SessionLog.swift`.
func describeError(_ error: Error) -> String {
    switch error {
    case let e as VoError: return e.description
    case let e as CoreAudioError: return e.description
    default: return error.localizedDescription
    }
}

@Sendable private func reportLevel(_ event: Event) { report(event) }

/// The wall clock that file mode puts at offset 0: local 1970-01-01T00:00:00, so two
/// runs of a file in the same time zone give the same timestamps.
func fileTimelineAnchor() -> Date {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = .current
    return cal.date(from: DateComponents(year: 1970, month: 1, day: 1)) ?? Date(timeIntervalSince1970: 0)
}

/// Collapse a multi-line message into one line, for the stderr notices that are read as
/// one event per line. The multi-line form stays the right shape where the message is the
/// whole output (a startup failure), so it is flattened at the notice, not at the source.
func singleLine(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// Write a one-line status to stderr. Stays off stdout so it never corrupts the
/// JSONL stream a downstream reader may be consuming.
func emitProgress(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// `VO_TRACE=1` writes startup and per-utterance timing to stderr. File mode runs
/// faster than real time, so these lines are how its latency is broken down.
let traceEnabled = ProcessInfo.processInfo.environment["VO_TRACE"] == "1"

func emitTrace(_ line: String) {
    if traceEnabled { emitProgress(line) }
}

/// `VO_TRACE_REALTIME=1` feeds `--input` at real time and traces, per segment, the
/// wall-clock time from end of speech to the finalized line. This is the same live
/// latency for every engine, which the faster-than-real-time file mode cannot show.
let realtimeTraceEnabled = ProcessInfo.processInfo.environment["VO_TRACE_REALTIME"] == "1"

/// Wall clock of a paced file run. The origin is taken when the first buffer is fed,
/// after the engine is ready, so warm-up does not count as latency.
final class RealtimePacer: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false
    private var origin: ContinuousClock.Instant?
    private var inputEnded = false

    /// The engine said `.ready` (or sent its first event).
    func engineReady() {
        lock.withLock { ready = true }
    }

    /// Wait for the engine, then until the buffer ending at `audioEnd` would have been
    /// captured live. Sleeping to an absolute instant keeps drift from accumulating.
    func waitToFeed(audioEnd: Double) async {
        while !lock.withLock({ ready }) {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
        }
        let origin = lock.withLock {
            if self.origin == nil { self.origin = .now }
            return self.origin!
        }
        try? await Task.sleep(until: origin + .seconds(audioEnd), clock: .continuous)
    }

    func markInputEnded() {
        lock.withLock { inputEnded = true }
    }

    /// Seconds from `segmentEnd` on the paced timeline to now, and whether the input
    /// had already ended, in which case end of input rather than end of speech may
    /// have finalized the segment. Nil before the first buffer.
    func latency(segmentEnd: Double) -> (seconds: Double, eof: Bool)? {
        lock.withLock {
            guard let origin else { return nil }
            return ((ContinuousClock.now - origin) / .seconds(1) - segmentEnd, inputEnded)
        }
    }
}

/// Two locales share the same underlying language. Used to detect the passthrough
/// case in bidi setups (e.g. `--src en-US,ja-JP --dst ja-JP,ja-JP` where the second
/// pair is `ja-JP → ja-JP`, meaning leave the source untranslated). Compares the
/// language code only, so `ja-JP` / `ja` / `ja-Hira-JP` all match.
private func isSameLanguage(_ a: Locale, _ b: Locale) -> Bool {
    guard let lhs = a.language.languageCode, let rhs = b.language.languageCode else { return false }
    return lhs == rhs
}

/// Current host time in seconds on the mach timebase, matching the `hostTime` that captured
/// buffers carry. Serves as the shared session origin for both channels' audio offsets, and
/// as the capture layer's fallback when a platform buffer timestamp is invalid.
func hostTimeNowSeconds() -> Double {
    AVAudioTime.seconds(forHostTime: mach_absolute_time())
}

/// Longest span of bridging silence carried by a single PCM buffer. A reopen keeps a
/// channel dark for as long as `maxReopenAttempts` allows, and sizing one buffer to the
/// whole outage would turn a multi-minute one into a multi-megabyte allocation that the
/// analyzer then has to chew through in a single step before it reaches live audio.
private let silenceChunkSeconds = 1.0

/// Bridge `seconds` of silence by handing `feed` one buffer at a time, none longer than
/// `silenceChunkSeconds`. The total frame count is rounded once, up front, so splitting
/// the span cannot drift the analyzer's timeline the way per-chunk rounding would. The
/// full-length chunk is allocated once and reused across iterations, which is safe
/// because nothing mutates a buffer after it is filled.
/// A non-positive, non-finite, or unrepresentable duration feeds nothing, in which case
/// the caller leaves the timeline unadjusted for that span.
func feedSilence(
    seconds: Double,
    format: AVAudioFormat,
    _ feed: (AVAudioPCMBuffer) async -> Void
) async {
    guard seconds > 0, seconds.isFinite, format.sampleRate > 0 else { return }
    let totalFrames = (seconds * format.sampleRate).rounded()
    guard totalFrames >= 1, totalFrames <= Double(AVAudioFrameCount.max) else { return }

    var remaining = AVAudioFrameCount(totalFrames)
    let chunkFrames = AVAudioFrameCount(max(1, (silenceChunkSeconds * format.sampleRate).rounded()))
    var fullChunk: AVAudioPCMBuffer?
    while remaining > 0 {
        let frames = min(chunkFrames, remaining)
        let buffer: AVAudioPCMBuffer?
        if frames == chunkFrames {
            if fullChunk == nil { fullChunk = makeSilentBuffer(frames: chunkFrames, format: format) }
            buffer = fullChunk
        } else {
            buffer = makeSilentBuffer(frames: frames, format: format)
        }
        guard let buffer else { return }
        await feed(buffer)
        remaining -= frames
    }
}

/// Build `frames` of silence in `format`, used to bridge a device-rebind reopen gap (and
/// the initial offset from sessionStart) so the analyzer's sample timeline stays aligned
/// with host time (the shared session axis), and for a speaker capture that went quiet.
func makeSilentBuffer(frames: AVAudioFrameCount, format: AVAudioFormat) -> AVAudioPCMBuffer? {
    guard frames >= 1 else { return nil }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
    buffer.frameLength = frames
    // AVAudioPCMBuffer does not document its allocation as zero-filled, so make the
    // silence explicit by zeroing every channel's backing store up to frameLength.
    for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
        if let data = channel.mData {
            memset(data, 0, Int(channel.mDataByteSize))
        }
    }
    return buffer
}

/// Convert one PCM buffer to the analyzer's preferred format. Handles sample-rate conversion.
func convertBuffer(_ source: AVAudioPCMBuffer, to dstFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
    let srcFormat = source.format
    if srcFormat == dstFormat {
        return source
    }
    guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else { return nil }
    // Without downmix a stereo source keeps only its left channel, so speech panned
    // right, from a speaker tap or a stereo mic or file, never reached the engine.
    converter.downmix = true

    let ratio = dstFormat.sampleRate / srcFormat.sampleRate
    let outCapacity = AVAudioFrameCount(Double(source.frameLength) * ratio + 1024)
    guard let dst = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCapacity) else { return nil }

    final class State: @unchecked Sendable { var consumed = false }
    let state = State()
    var error: NSError?
    converter.convert(to: dst, error: &error) { _, status in
        if state.consumed {
            status.pointee = .endOfStream
            return nil
        }
        state.consumed = true
        status.pointee = .haveData
        return source
    }
    return error == nil ? dst : nil
}

enum VoError: Error, CustomStringConvertible {
    case noCompatibleAudioFormat
    case unsupportedSpeechLocale(Locale, supported: [String])
    case translationModelNotInstalled(source: Locale, target: Locale)
    case unsupportedTranslationPair(source: Locale, target: Locale)
    case inputFileOpenFailed(url: URL, underlying: Error)
    case inputFileReadFailed(url: URL, underlying: Error)
    case standardInputReadFailed(underlying: Error)
    case standardInputSetupFailed(underlying: Error)
    case audioDeviceNotReady(channel: AudioChannel, format: String)
    case audioTapInstallFailed(channel: AudioChannel, underlying: Error)
    case foundationModelNotAvailable(reason: String)
    case summarizationFailed(reason: String)
    case invalidConfigFile(path: String, reason: String)
    case externalEngineNotFound(command: String, searchedPATH: Bool)
    case externalEngineNotExecutable(path: String)
    case externalEngineStartFailed(path: String, reason: String)
    case externalEngineFailed(engine: String, channel: AudioChannel, reason: String, stderrTail: [String])
    case dependencyUnreachable(name: String, underlying: Error)
    case dependencyUnavailable(name: String, reason: String)
    case textFilterNotFound(command: String, searchedPATH: Bool)
    case textFilterNotExecutable(path: String)
    case textFilterFailed(filter: String, reason: String, stderrTail: [String])
    case audioRecordingFailed(path: String, reason: String)

    var description: String {
        switch self {
        case .textFilterNotFound(let command, let searchedPATH):
            return searchedPATH
                ? "Text filter \(command) was not found in PATH. Give its path, as --text-filter /path/to/\(command)."
                : "Text filter \(command) does not exist."

        case .textFilterNotExecutable(let path):
            return "Text filter \(path) is not an executable file (try chmod +x)."

        case .textFilterFailed(let filter, let reason, let stderrTail):
            let head = "Text filter \(filter) \(reason)."
            guard !stderrTail.isEmpty else { return head + " It wrote nothing to stderr." }
            return ([head, "Its last stderr lines:"] + stderrTail.map { "  \($0)" }).joined(separator: "\n")

        case .externalEngineNotFound(let command, let searchedPATH):
            return searchedPATH
                ? "External engine \(command) was not found in PATH. Give its path, as external:/path/to/\(command)."
                : "External engine \(command) does not exist."

        case .externalEngineNotExecutable(let path):
            return "External engine \(path) is not an executable file (try chmod +x)."

        case .externalEngineStartFailed(let path, let reason):
            return "Could not start external engine \(path): \(reason)"

        case .externalEngineFailed(let engine, let channel, let reason, let stderrTail):
            let head = "Engine \(engine) on the \(channel.rawValue) channel \(reason)."
            guard !stderrTail.isEmpty else { return head + " It wrote nothing to stderr." }
            return ([head, "Its last stderr lines:"] + stderrTail.map { "  \($0)" }).joined(separator: "\n")

        case .dependencyUnreachable(let name, let underlying):
            return """
            Could not download \(name): \(underlying.localizedDescription)
            vo needs one online run to download it, or to check a cache left by an earlier vo
            against its pinned revision. Later runs need no network.
            """

        case .dependencyUnavailable(let name, let reason):
            return "Could not download \(name): \(reason)"

        case .audioRecordingFailed(let path, let reason):
            return "Could not record the engine input to \(path): \(reason)"

        case .noCompatibleAudioFormat:
            return "No audio format compatible with the transcription engine is available on this device."

        case .foundationModelNotAvailable(let reason):
            return """
            Foundation Models (Apple Intelligence) is not available: \(reason)
            Check System Settings > Apple Intelligence & Siri. (Run `vo --doctor` for diagnostics.)
            """

        case .summarizationFailed(let reason):
            return "Failed to generate summary: \(reason)"

        case .invalidConfigFile(let path, let reason):
            return "Config file \(path): \(reason)"

        case .audioDeviceNotReady(let channel, let format):
            return """
            The \(channel.deviceDescription) is not ready yet (it reports \(format)).
            It is probably still switching format, which Bluetooth headsets do when they
            move between their playback and headset profiles. Retry in a moment.
            """

        case .audioTapInstallFailed(let channel, let underlying):
            return "Could not start capturing from the \(channel.deviceDescription): \(underlying.localizedDescription)"

        case .inputFileOpenFailed(let url, let underlying):
            let path = url.isFileURL ? url.path : url.absoluteString
            return "Could not open input file \(path): \(underlying.localizedDescription)"

        case .inputFileReadFailed(let url, let underlying):
            let path = url.isFileURL ? url.path : url.absoluteString
            return "Read failure on input file \(path) (the file may be corrupt or truncated, or the volume may have disconnected): \(underlying.localizedDescription)"

        case .standardInputReadFailed(let underlying):
            return "Could not read raw PCM from stdin (--input -): \(underlying.localizedDescription)"

        case .standardInputSetupFailed(let underlying):
            return "Could not start reading stdin (--input -): \(underlying)"

        case .translationModelNotInstalled(let s, let t):
            return """
            Translation model for \(s.identifier(.bcp47)) → \(t.identifier(.bcp47)) is not installed.
            macOS does not allow downloading it from a CLI, so install it once via
            System Settings > General > Language & Region > Translation Languages, then re-run.
            (Run `vo --doctor` to see translation languages available on this device.)
            """

        case .unsupportedTranslationPair(let s, let t):
            return """
            Translation from \(s.identifier(.bcp47)) to \(t.identifier(.bcp47)) is not supported on this device.
            Run `vo --doctor` to see available translation languages.
            """

        case .unsupportedSpeechLocale(let l, let supported):
            let id = l.identifier(.bcp47)
            let langCode = l.language.languageCode?.identifier ?? ""
            let nearby = supported
                .filter { $0.hasPrefix(langCode + "-") }
                .sorted()
            if !nearby.isEmpty {
                return """
                SpeechTranscriber does not support locale \(id). Try one of these regional variants:
                  \(nearby.joined(separator: ", "))
                """
            }
            return """
            SpeechTranscriber does not support locale \(id). Run `vo --doctor` to see all supported locales.
            """
        }
    }
}

extension VoError: ReportableError {
    /// The stable code, the message without advice, and the advice as `hint`, for the
    /// `error` record. `description` keeps the full text for the human views.
    var errorReport: ErrorReport {
        switch self {
        case .noCompatibleAudioFormat:
            return ErrorReport(code: "no-compatible-audio-format", message: "No audio format compatible with the transcription engine is available on this device.", hint: "Use another device or engine.")
        case .unsupportedSpeechLocale(let locale, let supported):
            let languageCode = locale.language.languageCode?.identifier ?? ""
            let nearby = supported.filter { $0.hasPrefix(languageCode + "-") }.sorted()
            return ErrorReport(
                code: "unsupported-speech-locale",
                message: "SpeechTranscriber does not support locale \(locale.identifier(.bcp47)).",
                hint: nearby.isEmpty
                    ? "Run vo --doctor to see all supported locales."
                    : "Try one of these regional variants: \(nearby.joined(separator: ", ")).")
        case .translationModelNotInstalled(let source, let target):
            return ErrorReport(
                code: "translation-model-not-installed",
                message: "Translation model for \(source.identifier(.bcp47)) → \(target.identifier(.bcp47)) is not installed.",
                hint: "macOS does not allow downloading it from a CLI. Install it once in System Settings > General > Language & Region > Translation Languages, then run vo again. vo --doctor lists the translation languages of this device.")
        case .unsupportedTranslationPair(let source, let target):
            return ErrorReport(
                code: "unsupported-translation-pair",
                message: "Translation from \(source.identifier(.bcp47)) to \(target.identifier(.bcp47)) is not supported on this device.",
                hint: "Run vo --doctor to see the available translation languages.")
        case .inputFileOpenFailed(let url, let underlying):
            return ErrorReport(code: "input-file-open-failed", message: "Could not open input file \(displayPath(url)): \(underlying.localizedDescription)", hint: "Check the path and the format.")
        case .inputFileReadFailed(let url, let underlying):
            return ErrorReport(code: "input-file-read-failed", message: "Read failure on input file \(displayPath(url)): \(underlying.localizedDescription)", hint: "The file may be corrupt or truncated, or its volume may have disconnected.")
        case .standardInputReadFailed(let underlying):
            return ErrorReport(code: "stdin-read-failed", message: "Could not read raw PCM from stdin (--input -): \(underlying.localizedDescription)", hint: "Check the program that writes to stdin.")
        case .standardInputSetupFailed(let underlying):
            return ErrorReport(code: "stdin-setup-failed", message: "Could not start reading stdin (--input -): \(underlying)", hint: "Run vo again.")
        case .audioDeviceNotReady(let channel, let format):
            return ErrorReport(
                code: "audio-device-not-ready",
                message: "The \(channel.deviceDescription) is not ready yet (it reports \(format)).",
                hint: "It is probably still switching format, which Bluetooth headsets do when they move between their playback and headset profiles. Retry in a moment.")
        case .audioTapInstallFailed(let channel, let underlying):
            return ErrorReport(code: "audio-tap-install-failed", message: "Could not start capturing from the \(channel.deviceDescription): \(underlying.localizedDescription)", hint: "Check the device and the permissions.")
        case .foundationModelNotAvailable(let reason):
            return ErrorReport(
                code: "foundation-model-unavailable",
                message: "Foundation Models (Apple Intelligence) is not available: \(reason)",
                hint: "Check System Settings > Apple Intelligence & Siri. vo --doctor shows diagnostics.")
        case .summarizationFailed(let reason):
            return ErrorReport(code: "summarization-failed", message: "Failed to generate summary: \(reason)")
        case .invalidConfigFile(let path, let reason):
            return ErrorReport(code: "invalid-config-file", message: "Config file \(path): \(reason)", hint: "Correct the file. vo --doctor lists every engine's options.")
        case .externalEngineNotFound(let command, let searchedPATH):
            return ErrorReport(
                code: "external-engine-not-found",
                message: searchedPATH ? "External engine \(command) was not found in PATH." : "External engine \(command) does not exist.",
                hint: searchedPATH ? "Give its path, as external:/path/to/\(command)." : "Check the path.")
        case .externalEngineNotExecutable(let path):
            return ErrorReport(code: "external-engine-not-executable", message: "External engine \(path) is not an executable file.", hint: "Try chmod +x.")
        case .externalEngineStartFailed(let path, let reason):
            return ErrorReport(code: "external-engine-start-failed", message: "Could not start external engine \(path): \(reason)")
        case .externalEngineFailed(let engine, let channel, let reason, let stderrTail):
            return ErrorReport(
                code: "external-engine-failed",
                message: "Engine \(engine) on the \(channel.rawValue) channel \(reason).",
                hint: stderrTail.isEmpty ? "It wrote nothing to stderr." : "Its last stderr lines are in the stderr field and on stderr.",
                childStderr: stderrTail)
        case .dependencyUnreachable(let name, let underlying):
            return ErrorReport(
                code: "dependency-unreachable",
                message: "Could not download \(name): \(underlying.localizedDescription)",
                hint: "vo needs one online run to download it, or to check a cache left by an earlier vo against its pinned revision. Later runs need no network.")
        case .dependencyUnavailable(let name, let reason):
            return ErrorReport(code: "dependency-unavailable", message: "Could not download \(name): \(reason)", hint: "Run vo again.")
        case .textFilterNotFound(let command, let searchedPATH):
            return ErrorReport(
                code: "text-filter-not-found",
                message: searchedPATH ? "Text filter \(command) was not found in PATH." : "Text filter \(command) does not exist.",
                hint: searchedPATH ? "Give its path, as --text-filter /path/to/\(command)." : "Check the path.")
        case .textFilterNotExecutable(let path):
            return ErrorReport(code: "text-filter-not-executable", message: "Text filter \(path) is not an executable file.", hint: "Try chmod +x.")
        case .textFilterFailed(let filter, let reason, let stderrTail):
            return ErrorReport(
                code: "text-filter-failed",
                message: "Text filter \(filter) \(reason).",
                hint: stderrTail.isEmpty ? "It wrote nothing to stderr." : "Its last stderr lines are in the stderr field and on stderr.",
                childStderr: stderrTail)
        case .audioRecordingFailed(let path, let reason):
            return ErrorReport(code: "audio-recording-failed", message: "Could not record the engine input to \(path): \(reason)", hint: "Check the folder and its permissions.")
        }
    }
}

private func displayPath(_ url: URL) -> String {
    url.isFileURL ? url.path : url.absoluteString
}

extension CoreAudioError: ReportableError {
    var errorReport: ErrorReport {
        ErrorReport(code: "core-audio-failed", message: description, hint: "Check the device and the Audio Recording permission.")
    }
}
