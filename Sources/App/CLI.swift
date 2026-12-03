import ArgumentParser
import Foundation

@main
struct CLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "escuta",
        abstract: "On-device live transcription and translation for macOS 26+",
        version: "0.15.0"
    )

    // MARK: - Capture options

    @Option(name: .long, help: ArgumentHelp("Transcription engine. apple uses the on-device SpeechTranscriber. parakeet uses Parakeet TDT 0.6b v3 through FluidAudio and downloads its models on first use. whisperkit uses a Whisper model through WhisperKit (--engine-option model=...) and downloads it to the Hugging Face Hub cache on first use. external:<cmd> runs <cmd> once per channel, a path (~ expanded) or a name looked up in PATH, with PCM on its stdin and one JSON segment per line on its stdout. Without it, defaults.engine in the config file ($ESCUTA_CONFIG, else $XDG_CONFIG_HOME/escuta/config.json, else ~/.config/escuta/config.json) applies, else parakeet.", valueName: "apple|parakeet|whisperkit|external:<cmd>"))
    var engine: EngineSelection?

    @Option(name: .long, help: ArgumentHelp("Set an option of the selected engine. Repeatable, and overrides the config file ($ESCUTA_CONFIG, else $XDG_CONFIG_HOME/escuta/config.json, else ~/.config/escuta/config.json). `escuta --doctor` lists every engine's options.", valueName: "key=value"))
    var engineOption: [String] = []

    @Option(name: .long, help: "Source locale(s), BCP-47, comma-separated for auto-detect (e.g. en-US,ja-JP). With more than one locale every channel runs a transcriber per locale in parallel and the highest-confidence result wins per utterance. With --engine apple each locale must be supported by SpeechTranscriber, and the default is your system locale. With --engine parakeet or external:<cmd> it is one optional locale, a hint and the src.lang label (und without it), and --dst requires it. An external engine gets it as --lang. With --engine whisperkit it is one optional locale whose language Whisper must know, and Whisper transcribes in it. Without it Whisper identifies the language of each utterance.")
    var src: String?

    @Option(name: .long, help: "Target locale(s), BCP-47, comma-separated and position-paired with --src (e.g. --src en-US,ja-JP --dst ja-JP,en-US for bidirectional interpretation). Omit to skip translation.")
    var dst: String?

    @Flag(name: .long, help: "Disable microphone capture")
    var noMic: Bool = false

    @Flag(name: .long, help: "Disable system audio (speaker) capture via Core Audio process tap")
    var noSpeaker: Bool = false

    @Option(name: .long, help: ArgumentHelp("Capture only this app's audio on the speaker channel instead of the whole system output. Give the app's name (\"Google Chrome\", zoom.us) or its bundle ID (com.google.Chrome). Repeatable, and the apps share the one speaker channel. A process counts when its bundle ID is the app's or under it (com.google.Chrome.helper), or when the app is responsible for it (Safari's WebKit processes). If the app plays nothing yet, the channel waits for it. `escuta --doctor` lists the processes that play audio and their bundle IDs.", valueName: "app"))
    var speakerApp: [String] = []

    @Flag(name: .long, help: "Apply system voice processing (echo cancellation + noise reduction) on mic input. Note: this lowers system speaker volume while active.")
    var voiceProcessing: Bool = false

    @Flag(name: .long, help: "Interactively pick the mic / speaker device at startup. The picked device is pinned, so later system-default changes are ignored. Needs an interactive terminal.")
    var selectDevice: Bool = false

    @Option(name: .long, help: ArgumentHelp("Transcribe an on-disk audio file instead of live mic / speaker. Any format AVAudioFile can read (wav, m4a, mp3, caf, …). Runs as fast as the analyzer allows. - reads raw 16 kHz mono s16le PCM from stdin until EOF, for example from ffmpeg -nostdin -i meeting.m4a -f s16le -ac 1 -ar 16000 -. Mutually exclusive with --no-mic / --no-speaker / --voice-processing / --select-device.", valueName: "path|-"))
    var input: String?

    @Option(name: .long, help: ArgumentHelp("Pass every finalized segment through this command before translation and output. A path (~ expanded) or a name looked up in PATH. Escuta runs it once and writes one JSON line per segment to its stdin, {\"id\":N,\"channel\":...,\"lang\":...,\"text\":...,\"audio\":{...}}. It answers each line with one line, {\"id\":N,\"text\":...}, in order. An empty text drops the segment.", valueName: "cmd"))
    var textFilter: String?

    @Option(name: .long, help: ArgumentHelp("Record the audio each channel feeds the engine into DIR, one WAV per channel (mic.wav, speaker.wav, or file.wav with --input). 16-bit PCM mono WAV at the engine input rate, sample 0 at the session start, so `escuta --input DIR/mic.wav` gives the same audio offsets. DIR is created if missing, and an existing file is never overwritten.", valueName: "dir"))
    var recordAudio: String?

    // MARK: - Diagnostic

    @Flag(name: .long, help: "Print full environment diagnostics (system, models, devices) and exit.")
    var doctor: Bool = false

    // MARK: - Output

    @Flag(name: .long, help: "Force machine-readable JSON output. Without this, auto-detects based on whether STDOUT is a TTY.")
    var json: Bool = false

    @Option(name: .long, help: ArgumentHelp("The record types that JSONL output carries, comma-separated. The list replaces the default. default names the default types (session, download, prepared, ready, capture, speaker-app, speech, segment, summary, warning, error, end) and all names every type. The opt-in types are level, partial, utterance, vad, latency, log and trace. end is always written. For example default,level.", valueName: "list"))
    var events: String?

    @Option(name: .long, help: "Stream finalized chunks as JSONL to this path (written incrementally so you can `tail -f` it; memory stays bounded for long sessions). Skips the interactive save prompt.")
    var transcript: String?

    // MARK: - Summary (Apple Intelligence)

    @Option(
        name: .long,
        defaultAsFlag: "",
        help: "Generate an on-device AI summary at exit using Apple Intelligence Foundation Models. Optionally specify a file path to save the summary (Markdown)."
    )
    var summary: String?

    @Option(name: .long, help: "Custom prompt or instructions for the AI summary.")
    var summaryPrompt: String?

    // MARK: - Run

    func validate() throws {
        if let events { _ = try EventType.parseSelection(events) }
    }

    func run() async throws {
        if doctor {
            try await runDoctor(json: json, engine: engine, engineOptionAssignments: engineOption, src: src, speakerApps: speakerApp)
            return
        }

        // In JSONL mode stdout carries the records. The TTY view writes its own stdout,
        // and its events go to stderr only.
        let reporter = EventReporter(
            output: detectRenderMode(jsonForced: json) == .jsonl ? FileDescriptorEventOutput() : nil,
            selection: try events.map(EventType.parseSelection) ?? EventType.defaultSelection
        )
        Events.current = reporter
        try await runReportingFailure(reporter) { try await runListenWithEvents() }
    }

    private func runListenWithEvents() async throws {
        let summaryEnabled = summary != nil || summaryPrompt != nil
        let resolvedSummaryOut: String?
        if let summary, !summary.isEmpty {
            resolvedSummaryOut = summary
        } else {
            resolvedSummaryOut = nil
        }

        try await runListen(
            engine: engine,
            engineOptionAssignments: engineOption,
            src: src,
            dst: dst,
            json: json,
            mic: !noMic,
            speaker: !noSpeaker,
            speakerApps: speakerApp,
            voiceProcessing: voiceProcessing,
            selectDevice: selectDevice,
            input: input,
            textFilter: textFilter,
            recordAudio: recordAudio,
            transcript: transcript,
            summary: summaryEnabled,
            summaryOut: resolvedSummaryOut,
            summaryPrompt: summaryPrompt
        )
    }
}

/// Run `body`, and end stdout with `error`, then `end`, when it throws. Every error
/// after the arguments are parsed comes here, and the exit status stays the one
/// ArgumentParser would give it.
func runReportingFailure(_ reporter: EventReporter, _ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch {
        reporter.report(.failure(error))
        let transcript = FailedRunTranscript.take()
        reporter.report(.end(.error, drained: false, transcript: transcript.path, transcriptNotice: transcript.notice))
        reporter.finish()
        throw error is ValidationError ? ExitCode.validationFailure : ExitCode.failure
    }
}

extension EngineSelection: ExpressibleByArgument {
    init?(argument: String) {
        if argument.hasPrefix(Self.externalPrefix) {
            let command = String(argument.dropFirst(Self.externalPrefix.count))
            guard !command.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            self = .external(command: command)
            return
        }
        switch EngineKind(rawValue: argument) {
        case .apple: self = .apple
        case .parakeet: self = .parakeet
        case .whisperkit: self = .whisperkit
        case .external, nil: return nil
        }
    }

    static var allValueStrings: [String] { ["apple", "parakeet", "whisperkit", "\(externalPrefix)<cmd>"] }
}
