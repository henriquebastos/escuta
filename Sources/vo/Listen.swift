import ArgumentParser
import Foundation

/// Run the live capture loop: mic + speaker -> SpeechTranscriber -> TranslationSession -> Renderer.
/// When `input` is set, transcribe that file instead. Mic and speaker capture are
/// bypassed and the file feeds the same pipeline with end-to-end backpressure.
/// `engine` is nil when `--engine` was not given, so the config file's default applies.
func runListen(
    engine cliEngine: EngineSelection?,
    engineOptionAssignments: [String],
    src: String?,
    dst: String?,
    json: Bool,
    mic: Bool,
    speaker: Bool,
    speakerApps speakerAppArguments: [String] = [],
    voiceProcessing: Bool,
    selectDevice: Bool,
    input: String?,
    textFilter textFilterCommand: String? = nil,
    recordAudio: String? = nil,
    transcript: String?,
    summary: Bool = false,
    summaryOut: String? = nil,
    summaryPrompt: String? = nil,
    events: EventReporter = Events.current,
    hooks: RunHooks = .process
) async throws {
    let speakerAppTargets = try validateSpeakerApps(speakerAppArguments, speaker: speaker, fileInput: input != nil)
    let inputURL: URL?
    // `-` names stdin, as in ffmpeg, so any decoder can pipe its audio into vo.
    let stdinCarriesAudio = input == "-"
    if let input {
        // --input is mutually exclusive with the live-capture switches. Each combination
        // is rejected with its own message so the user knows which flag to drop.
        if !mic { throw ValidationError("--no-mic has no meaning with --input (mic capture is already off).") }
        if !speaker { throw ValidationError("--no-speaker has no meaning with --input (speaker capture is already off).") }
        if voiceProcessing { throw ValidationError("--voice-processing only applies to mic capture; drop it when using --input.") }
        if selectDevice { throw ValidationError("--select-device only applies to mic / speaker capture; drop it when using --input.") }
        if stdinCarriesAudio {
            try validateStandardInputAudio(isTerminal: isatty(STDIN_FILENO) != 0, isOpen: descriptorIsOpen(STDIN_FILENO))
            inputURL = nil
        } else {
            // Expand `~` so a quoted or non-shell-supplied path resolves the same way the
            // user's shell would, matching SessionLog's handling of `--transcript`.
            let resolved = (input as NSString).expandingTildeInPath
            inputURL = URL(fileURLWithPath: resolved)
        }
    } else {
        inputURL = nil
        guard mic || speaker else {
            throw ValidationError("Cannot disable both mic and speaker. Drop one of --no-mic / --no-speaker.")
        }
    }
    let recording = try AudioRecording.validate(
        recordAudio,
        channels: input != nil ? [.file] : [mic ? .mic : nil, speaker ? .speaker : nil].compactMap { $0 }
    )

    if let textFilterCommand, textFilterCommand.trimmingCharacters(in: .whitespaces).isEmpty {
        throw ValidationError("--text-filter needs a command.")
    }

    if summary {
        // Fail-fast if Apple Intelligence / Foundation Models is unavailable before capturing starts
        try Summarizer.checkAvailability()
        if let summaryOut {
            let resolvedSummary = (summaryOut as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolvedSummary, isDirectory: &isDir), isDir.boolValue {
                throw ValidationError("Cannot write summary to \(resolvedSummary): path is a directory.")
            }
            let parentDir = (resolvedSummary as NSString).deletingLastPathComponent
            let effectiveParent = parentDir.isEmpty ? "." : parentDir
            var isParentDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: effectiveParent, isDirectory: &isParentDir) || !isParentDir.boolValue {
                throw ValidationError("Cannot write summary to \(resolvedSummary): parent directory does not exist.")
            }
        }
    }

    let configFile = try EngineConfigFile.load(path: hooks.configPath ?? EngineConfigFile.userPath)
    let engineSelection = resolveEngineSelection(cli: cliEngine, configFile: configFile)
    let selection = engineSelection.selection
    let engineKind = selection.kind
    let engineOptions = try resolveEngineOptions(
        engine: engineKind,
        configFile: configFile,
        assignments: engineOptionAssignments
    )

    // Claim vo's own TCC identity before touching audio, so the Microphone / Speech
    // / Audio Recording grants attach to vo rather than the launching terminal. Done
    // after the flag combination is known valid so an invalid run errors without
    // spawning. On a release build this re-execs and never returns here; the
    // disclaimed child resumes below. On a plain `swift build` (no embedded
    // Info.plist) it is a no-op and vo keeps the terminal's identity.
    // File mode still re-execs because the Speech Recognition grant attaches to vo
    // (the file path bypasses mic / audio-recording grants but the Speech framework
    // still checks Speech Recognition).
    Responsibility.reexecAsResponsibleProcess()

    let languages = try resolveSourceLanguages(
        engine: engineKind,
        src: src,
        dst: dst,
        systemDefaultSource: systemDefaultSourceLocale()
    )
    let sourceLocales = languages.sourceLocales
    let targetLocales = languages.targetLocales
    // For multi-source mode the renderer carries dummy defaults; every finalized
    // chunk arrives with srcLang / dstLang overrides set by the reconciler. For
    // single-source mode the defaults are what JSONL uses, so pass the actual id.
    let primarySource = sourceLocales[0]
    let primaryTarget = targetLocales?[0]

    // After the re-exec, so the notices are printed once.
    var speakerApps: SpeakerApps?
    if !speakerAppTargets.isEmpty {
        if !responsibleProcessLookupAvailable {
            events.report(.warning(
                "speaker-app-lookup-unavailable",
                "This macOS cannot tell which app a helper process belongs to, so --speaker-app takes only processes whose own bundle ID is the app's or under it.",
                hint: "Helpers such as Safari's WebKit processes are missed."))
        }
        for target in speakerAppTargets where target.name == nil && !isInstalledApp(bundleID: target.bundleID) {
            events.report(.warning(
                "speaker-app-not-installed",
                "No installed app has the name or bundle ID \(target.bundleID). vo still follows the processes whose bundle ID matches it.",
                hint: "Check the name or bundle ID. vo --doctor lists the processes that play audio."))
        }
        speakerApps = SpeakerApps(targets: speakerAppTargets)
    }

    // Resolve pinned devices before any capture starts. Done after the re-exec so the
    // prompt runs once in the disclaimed child (which owns stdin), and before the
    // banner so the picker output is not mixed into the live region.
    var selectedDevices = SelectedDevices()
    if selectDevice {
        // stdout may be piped/redirected freely (the picker writes to stderr); we only
        // need stdin to answer on and stderr to show the menu.
        guard canSelectDevicesInteractively() else {
            throw ValidationError("--select-device needs a terminal for stdin (your answer) and stderr (the menu). stdout may be piped.")
        }
        selectedDevices = try selectDevicesInteractively(mic: mic, speaker: speaker)
    }

    let mode = detectRenderMode(jsonForced: json)
    let isTTY = (mode == .tty)

    let isSummaryView = isTTY && summary

    // Stream JSONL to disk as utterances finalize, so memory stays bounded for long
    // sessions. With --transcript we write straight to the user-specified path.
    // Without it, we use a temp file and decide at shutdown whether to keep or
    // discard. If the session can do neither (no --transcript AND no save prompt —
    // e.g. piped JSONL run or summary view), skip the temp file entirely so we don't
    // burn disk I/O writing bytes we know we are about to discard, and don't leave a
    // large temp behind on a SIGKILL.
    // With `--input -` stdin carries the audio, so the prompts read the terminal.
    let prompt = PromptInput.forRun(stdinCarriesAudio: stdinCarriesAudio)
    let savePolicy = transcriptSavePolicy(isTTY: isTTY, isSummaryView: isSummaryView, canPrompt: canPromptForLog(prompt), stdinCarriesAudio: stdinCarriesAudio)
    let canSaveTranscript = transcript != nil || savePolicy != .none
    let sessionLog: SessionLog? = canSaveTranscript ? try SessionLog.open(
        explicitPath: transcript,
        prompt: prompt,
        question: .forOverwrite(canPrompt: canPromptForLog(prompt), isTTY: isTTY)
    ) : nil

    // If we throw out of this function before finalizeSession runs (e.g. the pipeline
    // errors mid-stream), make sure no temp file is left behind. In explicit mode we
    // leave the user-supplied file in place. We also skip discard when resolveSessionLog
    // has flagged the temp file as preserved for manual recovery (move-target failure),
    // since that is the one case where the temp file holding the captured data is what
    // we want the user to find.
    // With the .keep policy the run's transcript is kept on this path too, since a
    // failed `--input -` run with no terminal would otherwise lose it without a word.
    // The `end` record that Vo.run writes after an error names the kept transcript.
    defer {
        if let sessionLog, let status = releaseUnresolvedSessionLog(sessionLog, keep: savePolicy == .keep) {
            FailedRunTranscript.set(TranscriptOutcome(path: sessionLog.finalPath, notice: status))
        }
    }

    // File mode is always single-channel, so suppress the [file] label the same way the
    // single-channel live modes (--no-mic / --no-speaker) suppress [mic] / [spk].
    let showChannelLabel = input == nil && mic && speaker

    let effectiveSummaryLocales = targetLocales ?? sourceLocales
    let uniqueLangNames = Set(effectiveSummaryLocales.map { Summarizer.languageDisplayName(for: $0) })
    let targetLanguageName: String? = (uniqueLangNames.count == 1) ? uniqueLangNames.first : nil
    let summarizer: Summarizer? = summary ? Summarizer(
        summaryOut: summaryOut,
        customPrompt: summaryPrompt,
        targetLanguage: targetLanguageName
    ) : nil

    // SpeechTranscriber locale checks and the speech asset download live in
    // AppleEngine.prepare(), so they run for apple only.
    let engine: any TranscriptionEngine
    switch selection {
    case .apple:
        engine = AppleEngine(sourceLocales: sourceLocales)
    case .parakeet:
        engine = ParakeetEngine(hint: languages.hint, options: engineOptions)
    case .whisperkit:
        engine = try WhisperKitEngine(source: languages.hint, options: engineOptions)
    case .external(let command):
        engine = makeExternalEngine(
            command: command,
            language: languages.hint?.identifier(.bcp47) ?? undeterminedLanguage,
            options: engineOptions
        )
    }

    // The transcript file and the rolling summary read the committed chunks.
    var transcriptSinks: [any TranscriptSink] = []
    if let sessionLog { transcriptSinks.append(sessionLog) }
    if let summarizer { transcriptSinks.append(SummarizerSink(summarizer: summarizer)) }

    let renderer = StreamRenderer(
        mode: mode,
        engineName: engine.name,
        sourceLang: primarySource.identifier(.bcp47),
        targetLang: primaryTarget?.identifier(.bcp47) ?? "",
        translationEnabled: targetLocales != nil,
        showChannelLabel: showChannelLabel,
        sinks: transcriptSinks,
        isSummaryView: isSummaryView,
        events: events
    )

    if let summarizer, isSummaryView {
        await summarizer.setOnAppendChunk { [weak renderer] chunk in
            await renderer?.appendSummaryChunk(chunk)
        }
    }

    var configuredPipeline = Pipeline(
        engine: engine,
        sourceLocales: sourceLocales,
        targetLocales: targetLocales,
        renderer: renderer,
        enableMic: mic,
        enableSpeaker: speaker,
        voiceProcessing: voiceProcessing,
        micDeviceID: selectedDevices.micDeviceID,
        speakerDeviceUID: selectedDevices.speakerDeviceUID,
        inputURL: inputURL
    )
    configuredPipeline.speakerApps = speakerApps
    if stdinCarriesAudio { configuredPipeline.rawPCMDescriptor = STDIN_FILENO }
    configuredPipeline.textFilter = textFilterCommand.map {
        TextFilter(command: $0, log: { events.report($0) }, trace: { events.report($0) })
    }
    configuredPipeline.recordAudio = recording
    configuredPipeline.events = { events.report($0) }
    if !events.wants(.level, trace: .level) {
        configuredPipeline.levelTrace = nil
    } else {
        configuredPipeline.levelTrace = { @Sendable event in events.report(event) }
    }
    let pipeline = configuredPipeline

    let deviceLabels = input == nil
        ? resolvedCaptureDeviceLabels(mic: mic, speaker: speaker, selected: selectedDevices)
        : (mic: nil, speaker: nil)
    let startedAt = Date()
    if isTTY {
        if input != nil {
            printFileBanner(
                display: inputURL.map { $0.isFileURL ? $0.path : $0.absoluteString } ?? "raw PCM from stdin",
                sourceLocales: sourceLocales,
                targetLocales: targetLocales,
                recording: recording
            )
        } else {
            printBanner(
                sourceLocales: sourceLocales,
                targetLocales: targetLocales,
                mic: mic,
                speaker: speaker,
                speakerApps: speakerAppTargets.map(\.label),
                micDevice: deviceLabels.mic,
                speakerDevice: deviceLabels.speaker,
                recording: recording
            )
        }
        if isSummaryView {
            await renderer.renderInitialSummaryView()
        }
    }
    // First record. Without a TTY the session's stderr line names the recording, which
    // the TTY banner shows instead.
    events.report(sessionEvent(
        engine: engine.name,
        engineSource: engineSelection.source,
        options: engineOptions,
        channels: input != nil ? [.file] : [mic ? .mic : nil, speaker ? .speaker : nil].compactMap { $0 },
        sourceLocales: sourceLocales,
        targetLocales: targetLocales,
        input: input,
        devices: input == nil ? deviceLabels : nil,
        speakerApps: speakerAppTargets.map(\.label),
        recording: recording,
        recordingNotice: !isTTY,
        transcript: transcript,
        textFilter: textFilterCommand
    ))

    // The drain ends the engine inputs, which lets pipeline.run() below return, and a
    // file can reach EOF on its own. The gate makes exactly one of the handler and the
    // natural completion path finalize (a double run would print the save prompt and
    // summary twice and have two readLine calls fighting over stdin).
    let finalizeGate = FinalizeGate()
    let interrupts = InterruptFilter()

    // SIGTERM drains as Ctrl-C does, so a process manager (or the re-exec launcher,
    // which forwards both) gets the last sentence and the `end` record too.
    let signalSources = hooks.installInterruptHandler { signalNumber in
            // A terminal Ctrl-C reaches vo and its re-exec launcher, which forwards
            // it, so one press arrives twice within a few milliseconds.
            guard interrupts.accept(signalNumber) else { return }
            Task {
                // Claimed before the drain, so the natural path that the drain releases
                // parks instead of finalizing, and an interrupt during the drain exits hard.
                guard await finalizeGate.claim() else {
                    // Finalization is already underway (a repeat interrupt, during the
                    // drain or at the save prompt). Abort hard but leave the temp file in
                    // place so the captured session is still recoverable.
                    await pipeline.cancel()
                    events.report(.end(.interrupted, drained: false))
                    events.finish(timeout: .seconds(1))
                    hooks.exit(130)
                    return
                }
                // Stop the audio sources before the save prompt blocks, and let the engines
                // finalize what they still hold, so the last sentence before Ctrl-C reaches
                // the transcript. Capture stopping first also means the mic is off while
                // the user reads the prompt.
                let drainStarted = ContinuousClock.now
                let drained = await pipeline.drain(timeout: Pipeline.drainTimeout)
                let drainSeconds = (ContinuousClock.now - drainStarted) / .seconds(1)
                await pipeline.cancel()
                await renderer.handle(.eof)
                await renderer.flush()
                let count = await renderer.utteranceCount
                let outcome = await finalizeSession(
                    events: events,
                    sessionLog: sessionLog,
                    savePolicy: savePolicy,
                    prompt: prompt,
                    isTTY: isTTY,
                    count: count,
                    duration: Date().timeIntervalSince(startedAt),
                    summarizer: summarizer,
                    isSummaryView: isSummaryView
                )
                events.report(.end(.interrupted, drained: drained, drainSeconds: drainSeconds, transcript: outcome.path, transcriptNotice: outcome.notice))
                events.finish()
                hooks.exit(0)
            }
    }

    var runError: Error?
    do {
        try await pipeline.run()
    } catch {
        runError = error
    }

    if await finalizeGate.claim() {
        if let runError { throw runError }
        let count = await renderer.utteranceCount
        let outcome = await finalizeSession(
            events: events,
            sessionLog: sessionLog,
            savePolicy: savePolicy,
            prompt: prompt,
            isTTY: isTTY,
            count: count,
            duration: Date().timeIntervalSince(startedAt),
            summarizer: summarizer,
            isSummaryView: isSummaryView
        )
        events.report(.end(.inputEnded, drained: true, transcript: outcome.path, transcriptNotice: outcome.notice))
        events.finish()
        withExtendedLifetime(signalSources) {}
    } else {
        // The signal handler claimed finalization and will exit the process.
        // Returning or throwing here would tear it down mid-drain or mid-prompt, so
        // report a failure the drain surfaced and park until that exit.
        if let error = errorToReportWhileParked(runError) { events.report(.failure(error)) }
        // The handler calls Foundation.exit long before one interval elapses, so
        // a long interval (rather than once per second) just avoids needless
        // wakeups while we wait. The loop reparks if the sleep is ever cancelled.
        // Only a test cancels this task, after its exit hook ran.
        let parkInterval: UInt64 = 3600 * 1_000_000_000  // 1 hour
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: parkInterval)
        }
        withExtendedLifetime(signalSources) {}
    }
}

/// What a run does with the process, which is its signals, its exit and its config file. Tests
/// replace it to interrupt a run without a signal and to see its exit status.
struct RunHooks: Sendable {
    /// Calls the handler with the signal number for every SIGINT and SIGTERM, and
    /// returns what has to stay alive for that.
    var installInterruptHandler: @Sendable (@escaping @Sendable (Int32) -> Void) -> [AnyObject]
    /// Ends the process. Returns only in a test.
    var exit: @Sendable (Int32) -> Void
    /// The config file, nil for the user's (`EngineConfigFile.userPath`).
    var configPath: String? = nil

    static let process = RunHooks(
        installInterruptHandler: { handler in
            [SIGINT, SIGTERM].map { signalNumber in
                let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
                source.setEventHandler { handler(signalNumber) }
                // DispatchSource needs the default disposition ignored first.
                signal(signalNumber, SIG_IGN)
                source.resume()
                return source
            }
        },
        exit: { Foundation.exit($0) }
    )
}

/// Drops the echo of one interrupt. The re-exec launcher forwards SIGINT and SIGTERM so
/// that a signal to it drains too, and a terminal Ctrl-C or a group kill (`pkill vo`,
/// where both processes are named vo) also reaches vo directly. So one interrupt can
/// arrive twice within a few milliseconds. A signal counts again only `echoWindow` after
/// the last one of the same number that counted, which is shorter than a person presses
/// twice. A rejected echo does not restart the window, so repeated presses still get
/// through.
final class InterruptFilter: @unchecked Sendable {
    static let echoWindow: Duration = .milliseconds(300)

    private let lock = NSLock()
    private var lastAccepted: [Int32: ContinuousClock.Instant] = [:]

    func accept(_ signalNumber: Int32, at now: ContinuousClock.Instant = .now) -> Bool {
        lock.withLock {
            if let last = lastAccepted[signalNumber], now - last < Self.echoWindow { return false }
            lastAccepted[signalNumber] = now
            return true
        }
    }
}

/// The first record of a run, with what it is set up to do. It has no timeline origin, since
/// `sessionStart` is taken after the downloads, so each `ready` carries it.
func sessionEvent(
    engine: String,
    engineSource: EngineOptionSource,
    options: EngineOptions,
    channels: [AudioChannel],
    sourceLocales: [Locale],
    targetLocales: [Locale]?,
    input: String?,
    devices: (mic: CaptureDeviceLabel?, speaker: CaptureDeviceLabel?)?,
    speakerApps: [String],
    recording: AudioRecording?,
    recordingNotice: Bool,
    transcript: String?,
    textFilter: String?
) -> Event {
    var optionFields: [String: EventValue] = [:]
    for option in options.resolved {
        optionFields[option.spec.key] = .object(["value": option.value.eventValue, "source": .string(option.source.rawValue)])
    }
    for option in options.passthrough {
        optionFields[option.key] = .object(["value": .string(option.value), "source": .string(option.source.rawValue)])
    }
    var deviceFields: EventValue = .null
    if let devices {
        var object: [String: EventValue] = [:]
        if let mic = devices.mic { object["mic"] = .object(["name": .string(mic.name), "pinned": .bool(mic.pinned)]) }
        if let speaker = devices.speaker { object["speaker"] = .object(["name": .string(speaker.name), "pinned": .bool(speaker.pinned)]) }
        deviceFields = .object(object)
    }
    var recordingFields: EventValue = .null
    if let recording {
        recordingFields = .object(Dictionary(uniqueKeysWithValues: recording.channels.map {
            ($0.rawValue, EventValue.string(recording.url(for: $0).path))
        }))
    }
    let fields: [String: EventValue] = [
        "version": .string(Vo.configuration.version),
        "engine": .string(engine),
        "engine_source": .string(engineSource.rawValue),
        "options": .object(optionFields),
        "channels": .array(channels.map { .string($0.rawValue) }),
        "src": .array(sourceLocales.map { .string($0.identifier(.bcp47)) }),
        "dst": targetLocales.map { .array($0.map { .string($0.identifier(.bcp47)) }) } ?? .null,
        "input": .optional(input),
        "devices": deviceFields,
        "speaker_apps": .array(speakerApps.map { .string($0) }),
        "recording": recordingFields,
        "transcript": .optional(transcript.map { ($0 as NSString).expandingTildeInPath }),
        "text_filter": .optional(textFilter),
    ]
    var stderr: [StderrLine] = []
    if recordingNotice, let recording { stderr.append(.notice(.info, recording.bannerLine, code: "recording")) }
    return Event(type: .session, fields: fields, stderr: stderr)
}

extension EngineOptionValue {
    var eventValue: EventValue {
        switch self {
        case .double(let value): .number(value, places: 6)
        case .int(let value): .int(value)
        case .bool(let value): .bool(value)
        case .string(let value): .string(value)
        }
    }
}

/// One-shot gate so the SIGINT handler and the natural completion path cannot both
/// run finalizeSession.
private actor FinalizeGate {
    private var claimed = false

    /// Returns `true` exactly once; every later call returns `false`.
    func claim() -> Bool {
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Where the transcript ended up, for the `end` record, and the stderr line that says
/// so when no other view does.
struct TranscriptOutcome {
    var path: String?
    var notice: String?
}

/// The transcript of a run that ended with an error, kept for the `end` record.
enum FailedRunTranscript {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var outcome = TranscriptOutcome()

    static func set(_ value: TranscriptOutcome) { lock.withLock { outcome = value } }
    /// Clears it, so a later run in the same process (a test) starts without one.
    static func take() -> TranscriptOutcome {
        lock.withLock {
            defer { outcome = TranscriptOutcome() }
            return outcome
        }
    }
}

/// Close the session log, run save/discard logic, then print the exit summary.
/// Called from both the signal handler and the natural-completion path.
func finalizeSession(
    events: EventReporter,
    sessionLog: SessionLog?,
    savePolicy: TranscriptSavePolicy,
    prompt: PromptInput,
    isTTY: Bool,
    count: Int,
    duration: TimeInterval,
    summarizer: Summarizer?,
    isSummaryView: Bool = false
) async -> TranscriptOutcome {
    var outcome = TranscriptOutcome()
    if let sessionLog {
        // The policy gates the save prompt on isTTY (renderer mode), not just on
        // canPromptForLog(). In isSummaryView it never prompts on STDOUT, to preserve
        // the clean live summary view.
        let status = resolveSessionLog(
            sessionLog: sessionLog,
            canPrompt: savePolicy == .ask,
            prompt: prompt,
            keepUnasked: savePolicy == .keep
        )
        outcome.path = sessionLog.finalPath
        if savePolicy == .keep, let status {
            outcome.notice = status
        } else if isTTY && !isSummaryView {
            if let status { print(status) }
        } else if let status, sessionLog.isExplicit {
            outcome.notice = status
        }
    }
    if isTTY && summarizer == nil {
        printSummary(count: count, duration: duration)
    }

    // Finalize AI summarization if enabled
    if let summarizer {
        let totalCount = await summarizer.utteranceCount
        if count == 0 && totalCount == 0 {
            if isTTY {
                print("\u{001B}[38;5;244m(No utterances captured; skipping summary)\u{001B}[0m")
                printSummary(count: count, duration: duration)
            }
            return outcome
        }

        let notice = "Finalizing summary with Apple Intelligence..."
        if isTTY {
            print("\n\u{001B}[38;5;244m\(notice)\u{001B}[0m")
        }
        events.report(Event(
            type: .summary,
            fields: ["state": "finalizing"],
            stderr: isTTY ? [] : [.notice(.info, notice, code: "summary-finalizing")]
        ))

        do {
            let summaryMarkdown = try await summarizer.finalize()

            let summaryOut = summarizer.summaryOut
            let resolved = summaryOut.map { ($0 as NSString).expandingTildeInPath }
            if isTTY {
                print("\n\u{001B}[1;36mvo\u{001B}[0m \u{001B}[1m• Final Summary (Apple Intelligence)\u{001B}[0m")
                print("\u{001B}[38;5;240m" + String(repeating: "─", count: 70) + "\u{001B}[0m\n")
                print(summaryMarkdown)
                print("\n\u{001B}[38;5;240m" + String(repeating: "─", count: 70) + "\u{001B}[0m")
                printSummary(count: count, duration: duration)
                if let resolved { print("Saved summary: \(resolved)") }
            }
            // With a summary file the record names it, and without one it carries the
            // Markdown, as the JSONL summary line did before.
            var fields: [String: EventValue] = ["state": "done"]
            if let resolved { fields["path"] = .string(resolved) } else { fields["content"] = .string(summaryMarkdown) }
            events.report(Event(
                type: .summary,
                fields: fields,
                stderr: !isTTY && resolved != nil ? [.notice(.info, "Saved summary: \(resolved!)", code: "summary-saved")] : []
            ))
        } catch {
            let errorMsg = (error as? VoError)?.description ?? "Failed to generate summary: \(error.localizedDescription)"
            if isTTY {
                print("\u{001B}[31m\(errorMsg)\u{001B}[0m")
            }
            var event = Event.warning("summary-failed", errorMsg)
            if isTTY { event.stderr = [] }
            events.report(event)
        }
    }
    return outcome
}

// MARK: - Banner / Summary

private func printBanner(
    sourceLocales: [Locale],
    targetLocales: [Locale]?,
    mic: Bool,
    speaker: Bool,
    speakerApps: [String],
    micDevice: CaptureDeviceLabel?,
    speakerDevice: CaptureDeviceLabel?,
    recording: AudioRecording?
) {
    let channels = [mic ? "mic" : nil, speaker ? "speaker" : nil]
        .compactMap { $0 }
        .joined(separator: " + ")
    let langs = bannerLanguagePair(sourceLocales: sourceLocales, targetLocales: targetLocales)
    let version = Vo.configuration.version
    print("vo \(version) — listening on \(channels) (\(langs))")

    // Show which device each active channel is capturing from at startup. The channel
    // label uses the channel's tint (matching the live output); the pinned/default note
    // is dim so it reads as metadata. The label column aligns to "speaker" when both
    // channels are shown.
    let labelWidth = (mic && speaker) ? "speaker".count : 0
    func deviceLine(_ channel: AudioChannel, _ device: CaptureDeviceLabel) {
        let label = (channel == .mic) ? "mic" : "speaker"
        let padded = label.padding(toLength: max(labelWidth, label.count), withPad: " ", startingAt: 0)
        let note = device.pinned ? "[pinned]" : "(default)"
        // With speaker apps the output device only clocks the tap, so the apps lead.
        let source = channel == .speaker && !speakerApps.isEmpty
            ? "\(speakerApps.joined(separator: ", ")), clocked by \(device.name)"
            : device.name
        print("  \(ansi256(channel.tint256, padded))  \(source) \(ansi256(244, note))")
    }
    if mic, let micDevice { deviceLine(.mic, micDevice) }
    if speaker, let speakerDevice { deviceLine(.speaker, speakerDevice) }
    if let recording { print("  \(ansi256(244, recording.bannerLine))") }

    print("")
}

private func printFileBanner(
    display: String,
    sourceLocales: [Locale],
    targetLocales: [Locale]?,
    recording: AudioRecording?
) {
    let langs = bannerLanguagePair(sourceLocales: sourceLocales, targetLocales: targetLocales)
    let version = Vo.configuration.version
    print("vo \(version) — transcribing \(display) (\(langs))")
    if let recording { print("  \(ansi256(244, recording.bannerLine))") }
    print("")
}

/// Render the locale list pair shown in the banner. Single-locale collapses to the
/// familiar "en-US" / "en-US → ja-JP" forms; multi-locale uses a comma-separated
/// list of normalized BCP-47 identifiers on each side (so `en_US` shows as
/// `en-US`, surrounding whitespace already stripped by `parseLocaleList`), which
/// may differ slightly from the exact text the user typed.
private func bannerLanguagePair(sourceLocales: [Locale], targetLocales: [Locale]?) -> String {
    let srcStr = sourceLocales.map { $0.identifier(.bcp47) }.joined(separator: ",")
    if let targetLocales {
        let dstStr = targetLocales.map { $0.identifier(.bcp47) }.joined(separator: ",")
        return "\(srcStr) → \(dstStr)"
    }
    return srcStr
}

/// Source and target languages of a run, resolved from `--engine`, `--src` and `--dst`.
struct SourceLanguages {
    /// Non-empty. The first entry labels `src.lang` when a segment carries no language
    /// of its own, and each entry pairs with `targetLocales` by position. `apple` runs
    /// one transcriber per entry and requires each to be a SpeechTranscriber locale.
    let sourceLocales: [Locale]
    let targetLocales: [Locale]?
    /// Language suggested to an engine that does not require one. Nil for
    /// `apple`, which takes `sourceLocales` as requirements instead.
    let hint: Locale?
}

/// BCP-47 "undetermined", the `src.lang` label of an engine that does not require a
/// language when the user named none.
let undeterminedLanguage = "und"

/// Apply the engine's `--src` / `--dst` rules. `src` is nil when `--src` was not given,
/// in which case `apple` falls back to `systemDefaultSource`. Locales are not checked
/// against any engine's supported list here. `AppleEngine.prepare()` does that for
/// `apple`, `WhisperKitEngine` checks its language against Whisper's, and `parakeet`
/// and `external` take `--src` only as a hint and a label.
func resolveSourceLanguages(
    engine: EngineKind,
    src: String?,
    dst: String?,
    systemDefaultSource: String
) throws -> SourceLanguages {
    let sourceLocales: [Locale]
    let hint: Locale?
    switch engine {
    case .apple:
        sourceLocales = try parseLocaleList(src ?? systemDefaultSource, flag: "--src")
        hint = nil
    case .parakeet, .whisperkit, .external:
        if let src {
            let parsed = try parseLocaleList(src, flag: "--src")
            guard parsed.count == 1 else {
                let role = engine == .whisperkit
                    ? "the language Whisper transcribes in and the src.lang label"
                    : "only a hint and the src.lang label"
                throw ValidationError("--engine \(engine.rawValue) takes one --src locale (got \(parsed.count)). It does not require a language, so --src is \(role).")
            }
            sourceLocales = parsed
            hint = parsed[0]
        } else {
            // Translating needs a known source language for the pair, and these
            // engines only learn one from --src.
            if dst != nil {
                throw ValidationError("--dst with --engine \(engine.rawValue) needs an explicit --src, the language to translate from.")
            }
            sourceLocales = [Locale(identifier: undeterminedLanguage)]
            hint = nil
        }
    }

    let targetLocales: [Locale]?
    if let dst {
        let parsed = try parseLocaleList(dst, flag: "--dst")
        guard parsed.count == sourceLocales.count else {
            throw ValidationError("--dst must have the same number of locales as --src (got \(sourceLocales.count) source, \(parsed.count) target).")
        }
        targetLocales = parsed
    } else {
        targetLocales = nil
    }
    return SourceLanguages(sourceLocales: sourceLocales, targetLocales: targetLocales, hint: hint)
}

/// Split a comma-separated locale list flag value into trimmed Locale instances.
/// Empty list, empty entries, and duplicate locales each produce a ValidationError
/// naming the flag. Duplicates are rejected because ChunkReconciler keys per-region
/// candidates and TranslationLane keys translator pipes by `identifier(.bcp47)`,
/// so a repeat would either lock the reconciler into always waiting its 300ms
/// timeout (count stays under nLocales because two transcribers share one slot)
/// or silently overwrite a translator lane. Newlines are trimmed alongside spaces
/// so `--src "$(cat list.txt)"`-style usage does not leak a trailing newline into
/// the SpeechTranscriber locale lookup later.
private func parseLocaleList(_ raw: String, flag: String) throws -> [Locale] {
    let parts = raw.split(separator: ",", omittingEmptySubsequences: false).map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else {
        throw ValidationError("\(flag) cannot be empty or contain empty entries.")
    }
    let locales = parts.map { Locale(identifier: $0) }
    var seen: Set<String> = []
    for locale in locales {
        let id = locale.identifier(.bcp47)
        if !seen.insert(id).inserted {
            throw ValidationError("\(flag) contains duplicate locale \(id).")
        }
    }
    return locales
}

/// Wrap a string in a 256-color foreground SGR escape. Matches the renderer's palette.
private func ansi256(_ code: Int, _ s: String) -> String {
    "\u{001B}[38;5;\(code)m\(s)\u{001B}[0m"
}

private func printSummary(count: Int, duration: TimeInterval) {
    let mins = Int(duration) / 60
    let secs = Int(duration) % 60
    print("")
    print("\(count) utterances in \(mins)m \(secs)s")
}

/// The run error that the park path after a Ctrl-C reports. vo stopping the run is not
/// a failure, and it reaches the run as `CancellationError` (a text filter stopped after
/// the drain timed out resumes the segment that waited with it).
func errorToReportWhileParked(_ error: Error?) -> Error? {
    guard let error, !(error is CancellationError) else { return nil }
    return error
}
