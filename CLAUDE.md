# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`vo` is a macOS 26+ Apple Silicon CLI that performs **on-device** live transcription and translation. It listens to the user's microphone and the system speaker output simultaneously, transcribes both streams with the engine picked by `--engine` (Parakeet TDT v3 through FluidAudio by default, Apple's `SpeechTranscriber`, or any command under the external engine contract), optionally translates each finalized chunk through `TranslationSession`, and prints results to STDOUT. Transcription and translation make no network calls. The one network use is the `parakeet` engine fetching its models from Hugging Face, once, in `prepare()` when they are not cached yet or were cached before vo pinned them (see Runtime requirements). What an `external:<cmd>` engine does is up to that command.

## Build / Run

```bash
swift build                            # debug build, produces .build/debug/vo
swift build -c release --arch arm64    # release
./scripts/build.sh                     # release + embeds Info.plist + ad-hoc codesign
.build/debug/vo --help                 # help
.build/debug/vo --doctor               # environment check (no TCC required)
./scripts/bench.sh [--cold]            # apple vs parakeet on generated speech, see docs/bench/
./scripts/bench.sh --sweep min-silence=0.3,0.5    # paced parakeet runs, one per option value
./scripts/bench-corpus.sh [--no-paced] [--label L] [--engine E] [--engine-option K=V]...   # endpointing and WER on docs/bench/corpus.json
```

## Test

```bash
./scripts/test.sh                      # Swift Testing suite (swift test under the hood)
```

Tests use Swift Testing (`import Testing`, `@Test`) in `Tests/voTests/`. They cover only the
TCC-free pure logic: `StreamRenderer` JSONL output (source-order commit, volatile suppression,
null-target on EOF), `VoError` messages, the default `--src` derivation, the per-engine `--src` / `--dst` rules, `detectRenderMode`, `RebindBox`, the `catchingNSException`
bridge, the `reopenBackoffDelay` schedule, `AudioInputBuffer` (backpressure and end of input),
`TranslationWorker` (batching, stall recovery, and error narrowing against a fake backend), engine
options in `EngineOptionsTests` (parsing each option type, the default / config / CLI precedence,
every config file and `--engine-option` error, the config default engine and its precedence and
checks, the empty `apple` schema, the parakeet defaults against the previous constants, and what
`--doctor` resolves per engine), the model inventory in `ModelInventoryTests` (the cache folder
states against scratch folders, the size and its formatting, the Apple asset status mapping, the
text line and JSON shape of each model, and that inspection changes nothing on disk), and
`Pipeline` file mode end to end against a scripted `FakeEngine` in `EngineTests` (seq order, audio
offsets, the file timestamp anchor, trailing segments at end of input, `src.lang` from the segment,
translation with and without `.ready`, translation lanes built only after `.ready`, the bounded file
input, non-finite offsets, an engine that ends before draining the file, cancellation, error
propagation, the Ctrl-C drain (an utterance held until end of input, the timeout, an external engine's
stdin closed midway), and the parakeet session loop with a scripted detector and recognizer), the
`ChannelDrain` in `ChannelDrainTests`, the `UtteranceSegmenter` driven by scripted per-frame speech probabilities (re-framing any chunk size,
pre-roll and post-roll, the hysteresis, the decaying pause and its floor, the best forced cut in
the lookback, open speech and a partial frame at end of input), and the model-free parts of
`ParakeetEngine` (token timings to segment span, token confidence, event order, the trace of an
utterance without text, the settings derived from the options, the Silero state reset after
silence, the pinned model revisions, the unreachable-models error), and
the external engine in `ExternalEngineTests` (the stdout line parser and `LineFramer`, command
resolution and arguments, and process tests against small `/bin/sh` fake engines covering the
arguments and PCM bytes, lines after end of input, a crash, an early clean exit, a dead child that
must not raise SIGPIPE, malformed lines, a slow start, shutdown with SIGTERM and with SIGKILL, and a
terminated stream). The
audio / Speech / Translation paths require TCC grants and macOS 26 hardware, and the Parakeet and
Silero models need a download, so they are not unit-tested. `AppleEngine` and the FluidAudio calls
in `ParakeetEngine` are covered only by the build and by `scripts/bench.sh`.

`scripts/test.sh` exists because on a Command Line Tools-only install (no full Xcode) the Swift
Testing framework and its `lib_TestingInterop` dylib are off the default search / rpath; the script
injects the needed `-F` / `-rpath` flags only when that layout is detected. Under full Xcode (CI's
`xcode-27` runner) it runs a plain `swift test`. CI lives in `.github/workflows/test.yml`.

## Runtime requirements

- macOS 26+ (uses `SpeechTranscriber`, `SpeechAnalyzer`, `TranslationSession`, all macOS 26 only). FluidAudio 0.18.5 is pinned in `Package.swift` with no traits, so only its ASR and VAD are built.
- Apple Silicon (Neural Engine)
- TCC permissions granted on first run: Microphone, Speech Recognition, and (unless `--no-speaker` is passed) Audio Recording. The speaker channel uses a Core Audio process tap, **not** ScreenCaptureKit, so it needs only the Audio Recording grant, never Screen Recording. When launched from Terminal.app, the grants attach to Terminal.app rather than `vo` itself unless `vo` is properly bundled and signed. `--engine parakeet` does not use the Speech framework, so it never needs the Speech Recognition grant.
- On-device models. `Pipeline.run()` resolves both before any channel starts, once, since both channels share `--src` (the speech model through `engine.prepare()`, which for `apple` is `AppleEngine.prepare()`). The speech model for `--src` downloads headlessly via `AssetInventory.downloadAndInstall()` on first run, with a one-line `Downloading speech model…` notice on **stderr** (so JSONL on stdout stays clean). The translation model for `--src → --dst` **cannot** be downloaded headlessly (the Translation framework only downloads via a UI sheet a CLI can't present), so `ensureTranslationModel` checks `LanguageAvailability.status` up front and fails fast with `VoError.translationModelNotInstalled` (install via System Settings) or `.unsupportedTranslationPair`, rather than letting every chunk surface `[translation failed]`.
- An external engine (`--engine external:<cmd>`) needs only what its command needs. vo checks in `prepare()` that the command exists and is executable. `examples/engine-rs` is the reference engine. Its default recognizer is Parakeet TDT v3 int8 ONNX on the CPU through transcribe-rs, and `--engine-option asr=whisper` switches it to Whisper through whisper.cpp (whisper-rs 0.16), with the encoder on the Neural Engine through Core ML and the decoder on the GPU through Metal. `whisper-model` picks the Whisper model (`large-v3-turbo-q5_0` by default). With `--lang und` Whisper detects the language of each utterance and reports it as `lang`. Build it with `cargo build --release` (whisper.cpp needs `cmake`) and fetch its model with `target/release/engine-rs --fetch-model` (Parakeet, about 670 MB) or `--fetch-model --asr whisper [--whisper-model NAME]` (large-v3-turbo-q5_0 and its Core ML encoder, about 1.8 GB unpacked, compiled for the Neural Engine once). Both come from a pinned revision with SHA-256 checks into the Hugging Face Hub cache (`$HF_HUB_CACHE`, else `$HF_HOME/hub`, else `~/.cache/huggingface/hub`) so every checkout shares one copy. A run never downloads. `docs/bench/whisper-vs-parakeet.md` compares the two recognizers (`scripts/bench-corpus.sh --engine` runs any engine on the corpus).
- Parakeet models (`parakeet`, the default engine). `ParakeetEngine.prepare()` downloads Parakeet TDT 0.6b v3 (`FluidInference/parakeet-tdt-0.6b-v3-coreml`, FluidAudio's default int8 encoder) and Silero VAD (`FluidInference/silero-vad-coreml`, the 32 ms `silero-vad-unified-v6.0.0` model, which FluidAudio's `ModelHub` fetches next to its own 256 ms file) from Hugging Face the first time, with a one-line `Downloading Parakeet TDT v3 and Silero VAD models…` notice on **stderr**. This is vo's only network use, and it happens once, before any capture. The models are cached in `~/Library/Application Support/FluidAudio/Models` (about 470 MB), and a cached, complete model is loaded without touching the network. FluidAudio does re-download a model whose cache it finds corrupt. Both repositories are pinned to a Hugging Face commit (`parakeetModelRevisions` in `ParakeetEngine.swift`, applied through FluidAudio's `ModelRegistry.revisionOverrides`), `parakeet-tdt-0.6b-v3-coreml` at `7dd20fe6b1797d35f5e3307e8b1732d9a178edfe` and `silero-vad-coreml` at `b419383c55c110e2c9271fa6ee0ea83d03c70d96` (which also holds the 32 ms model), the files `main` held when the bench in `docs/bench/` ran. Moving a revision changes the model, so rerun the bench with it. FluidAudio records the revision of a pinned cache in a `.fluidaudio-revision` file in each repository folder, and a cache counts as warm only when that file matches. A cache without it (from a vo before the pin, or another FluidAudio app) needs one online run, which lists the pinned commit, hashes the cached files against it, writes the marker, and downloads only files that differ. Offline, that run fails with `VoError.parakeetModelsUnreachable`, which says one online run is needed. After it, a warm run makes no network request (checked with the registry pointed at a closed port and `lsof -i` sampling). The cache is shared, and an unpinned FluidAudio consumer (an older vo included) treats the marker as a revision change, deletes the folder and downloads `main` again, after which the pinned vo needs its online check again. CoreML also compiles the models for the Neural Engine on the first run of each binary (about 16 s on an M3 Pro, cached in `~/Library/Caches/<identifier>/com.apple.e5rt.e5bundlecache`), so the first run of every new release build is slow. `prepare()` also runs one warm-up decode, so a warm start takes about 0.2 s and the first utterance is not slowed. FluidAudio's own logging is lowered to warnings, because its debug builds mirror every line, transcript text included, to stderr.

## CLI surface

Flat command (no subcommands). `--doctor` is the only "different mode"; everything else configures the live listen loop.

```
vo [--engine apple|parakeet|external:CMD] [--engine-option KEY=VALUE]...
   [--src LOCALE] [--dst LOCALE] [--no-mic] [--no-speaker]
   [--voice-processing] [--select-device] [--input PATH]
   [--transcript PATH] [--summary [PATH]]
   [--summary-prompt PROMPT]
   [--doctor] [--json]
```

- `--src` defaults to the first of `Locale.preferredLanguages` at the current region (`systemDefaultSourceLocale()` in `Locales.swift`), never `Locale.current`, whose language Foundation resolves against the bundle localizations and so reads `ja` in the release binary (its embedded Info.plist develops in `ja`). Must be in `SpeechTranscriber.supportedLocales` (all regional, no bare `en` / `ja`). Unsupported values produce a helpful error suggesting matching regional variants. These are the `apple` rules. `resolveSourceLanguages` in `Listen.swift` applies each engine's rules and needs to know whether `--src` was given, so `Vo.src` stays nil until then. The `parakeet` rules follow, and `external` follows them too, passing the locale (or `und`) to its command as `--lang`.
  - Parakeet TDT v3 does **not** identify the language. It transcribes the 25 European languages it was trained on, whatever `--src` says, and its segments never carry a detected `lang`.
  - An explicit `--src` is one locale. It is never checked against `SpeechTranscriber`. It becomes the `src.lang` label of every segment. If its language has a FluidAudio `Language` case (Latin, Cyrillic or Greek script European languages), it is also passed to the decoder as a hint. The hint only filters tokens by script, so `es` and `en` decode the same (`fr` also blocks some English function words). A language without a case (`ja`) gets no hint.
  - Without `--src` the label is `und` (BCP-47 undetermined) and there is no hint.
  - More than one `--src` locale is rejected.
  - `--dst` requires an explicit `--src`, the language to translate from.
- `--engine` picks the transcription engine (`EngineKind`). Without it, `defaults.engine` in the config file applies, and without that, `parakeet` (`resolveEngineSelection` in `EngineOptions.swift`, which also reports the layer that chose it). `Vo.engine` stays nil until then. The engine is resolved first in `runListen`, because its options and its `--src` / `--dst` rules depend on it. `apple` is `AppleEngine` (SpeechAnalyzer + SpeechTranscriber, volatile previews, several `--src` locales with a per-utterance winner). `parakeet` is `ParakeetEngine` (Silero VAD cuts utterances and Parakeet TDT 0.6b v3 transcribes each one whole, so it gives no volatile previews). `external:<cmd>` is `ExternalEngine`, which runs `<cmd>` once per channel (see External engine contract below). The flag value is an `EngineSelection`, and `EngineKind` (`apple`, `parakeet`, `external`) is the family that keys config sections and `--doctor`. The engine's `name` is written as `engine` on every JSONL record. For an external engine it is `external:<basename of cmd>`, stable across machines and free of local paths. The Apple-only work (the `SpeechTranscriber` locale check, the speech asset download) lives in `AppleEngine.prepare()`, so it runs for `apple` only.
- `--engine-option KEY=VALUE` sets one option of the selected engine. It is repeatable, the last value of a key wins, and it overrides the config file. The value is parsed by the option's type, and an unknown key, a bad value or an out-of-range value is a `ValidationError` that lists the engine's options with their ranges. `apple` has no options, so any `--engine-option` with it fails with "engine apple has no options". `external` has an open schema (`EngineKind.passesOptionsThrough`). Any key is accepted as text, except an empty key, one with leading dashes, a space or `=`, and `channel` / `lang`, which vo sets itself, and each reaches its command as `--key value` (`EngineOptions.passthrough`). Config keys come first in key order, then CLI keys in the order first given. A key set in both takes its CLI value and position. `--doctor` lists them.
- Engine options come from three layers, and each later one wins. They are the code default in the engine's schema, the config file, and `--engine-option`. Each engine declares its schema as `static let optionSchema` (`TranscriptionEngine`), so `--doctor` and validation read it without building an engine (`EngineKind.optionSchema`). `resolveEngineOptions` in `EngineOptions.swift` merges the layers, and the engine receives the result (`EngineOptions`) in its initializer. Nothing is global. The options of `parakeet` are below. Its defaults are the constants it used before the options existed, so default output is unchanged.

  | Key | Type | Default | Range | Meaning |
  |---|---|---|---|---|
  | `min-silence` | number | 0.5 | 0.032 to 5 | Seconds of pause that end an utterance while its speech is shorter than `silence-decay-start`. Counted in 32 ms Silero windows. |
  | `min-silence-floor` | number | 0.15 | 0.032 to 5 | Seconds of pause that end an utterance once its speech reaches `silence-decay-end`. A floor above `min-silence` acts as `min-silence`. |
  | `silence-decay-start` | number | 2 | 0 to 14 | Seconds of speech after which the required pause starts to shrink. |
  | `silence-decay-end` | number | 6 | 0 to 14 | Seconds of speech at which the required pause reaches the floor. It shrinks linearly in between. A value below `silence-decay-start` makes the drop a step. |
  | `max-utterance` | number | 14 | 1 to 14 | Seconds of speech before a forced cut. 14 keeps each utterance inside Parakeet's 15 s window. |
  | `cut-lookback` | number | 3 | 0 to 5 | Seconds before `max-utterance` searched for the forced cut. The cut goes to the middle of the longest pause there, the latest on a tie, or else to the least speech-like window. 0 cuts at the limit. |
  | `pre-roll` | number | 0.5 | 0 to 2 | Seconds of audio kept before the first speech window of an utterance, never reaching into the previous one. |
  | `post-roll` | number | 0.1 | 0 to 1 | Seconds of audio kept after the start of the pause that ends an utterance. Parakeet drops the last words of an utterance that ends in the whole pause. |
  | `vad-threshold` | number | 0.6 | 0.1 to 0.99 | Silero speech probability of a 32 ms window that starts speech and ends a pause. A pause starts below the threshold minus 0.15 (Silero's hysteresis), so a breath inside a pause does not end it. It was 0.85 before, FluidAudio's default for its 256 ms output, which misses narrowband speech in 32 ms windows. |
- The config file is `$VO_CONFIG` when set, otherwise `${XDG_CONFIG_HOME:-~/.config}/vo/config.json` (an empty variable counts as unset). A missing file is fine and is never created. Its shape is `{"defaults": {"engine": "parakeet"}, "engines": {"parakeet": {"min-silence": 0.4}}}`. `defaults.engine` takes any `--engine` value as a string, `external:<cmd>` included, and `defaults` takes no other key. It is checked on every run. An `external` section takes any key with a string, number or boolean value, passed through as text. Other top-level keys are ignored, so a later section can be added without breaking an older vo. vo rejects malformed JSON, a `defaults` that is not an object or has an unknown key or engine, an unknown engine name, an unknown key, a value of the wrong type, and a value out of range, with a `VoError.invalidConfigFile` that names the file, the engine and the valid keys. Only the selected engine's section is checked key by key, so a mistake in another engine's section does not stop a run that does not use it. Engine names are checked on every run. The engine and its options are resolved before the TCC re-exec, so a bad one fails without spawning.
- `VO_TRACE=1` (environment) writes timing lines to **stderr**, never stdout. They cover the engine's `prepare` time, each channel's time to `.ready`, and, for `parakeet`, one line per utterance, an utterance without text included (`text=""`, the sign of a false start). The utterance line holds the cut reason, the end of speech (last token end), the silence wait (input time from end of speech to the VAD cut), the ASR wall time, and `est_live`, their sum, which is the end-of-speech-to-line latency a live session would see.
- `VO_TRACE_REALTIME=1` (environment, `--input` only) feeds the file at real time, starting when the engine is `.ready`. It writes one stderr line per segment with the wall-clock latency from end of speech (`audio.end`) to the finalized line. A segment finalized after the input ended is marked `eof=true`, since end of input, not end-of-speech detection, forced it. This is the one latency measure that works for every engine. Unset, file mode is unchanged. `scripts/bench.sh` uses both variables, and its results are in `docs/bench/parakeet-vs-apple.md`. `scripts/bench-corpus.sh` uses them too, on the natural-speech corpus in `docs/bench/corpus.json`, and its results are in `docs/bench/parakeet-endpointing.md`.
- `VO_TAP_EXCLUDE_PIDS=PID[,PID]` (environment, live speaker channel) leaves those processes out of the speaker tap. A live simulation plays the user's lines out loud through one long-lived player and excludes its pid, so the mic hears them and the speaker channel does not, as with headphones (`live-sim.py` in the advisor harness). A pid that Core Audio does not know as an audio process yet is reported on stderr and skipped.
- `VO_TRACE_VAD=1` (environment, `parakeet` only) writes every 32 ms Silero window's speech probability to stderr, about 31 lines a second per channel, to tune the endpointing options on real audio. `--engine-option KEY=VALUE` passes an option to its parakeet runs, and `--sweep KEY=V1,V2,...` replaces the full bench with one paced parakeet run per value and language. The script points `VO_CONFIG` at a missing file, so a user config never changes its numbers.
- `--dst` is optional. Without it, `vo` is transcribe-only and never calls `TranslationSession`.
- `--input PATH` transcribes an on-disk audio file (any format `AVAudioFile` can read, wav, m4a, mp3, caf, aiff, …) instead of live mic / speaker. End-to-end backpressure keeps memory bounded for long files: `FileSource` is pull-based (`nextBuffer() throws -> TimedBuffer?`), and the engine input is an `AudioInputBuffer` (`AsyncSequence` actor, capacity 8) whose `send` suspends the resampler whenever the engine has not drained. `AppleEngine` gives each per-locale analyzer input the same capacity, so the bound holds through its fan-out. So total in-flight PCM is one buffer in the resampler plus eight in the engine input plus eight per source locale inside `AppleEngine`, regardless of file duration; processing speed is whatever the analyzer can sustain, not wall-clock playback length. A mid-stream read failure rethrows as `VoError.inputFileReadFailed` via `try await resampler.value` so a corrupt / truncated / disconnected-volume file is surfaced instead of being silently treated as EOF. File mode runs as a single `.file` channel with `sessionStart = 0`, so `audio.start` / `audio.end` in the JSONL line up with the file's own timecode. `timestamp` is also anchored to the file timeline rather than wall-clock processing time. The chunk's `timestamp` is computed as `(local-TZ 1970-01-01T00:00:00) + audio.start`, so in JSONL it prints as `"1970-01-01T00:00:0X.XXX±HH:MM"` and is essentially a redundant view of `audio.start`. This keeps the schema identical to live mode (still an ISO8601 string) while making sure two runs of the same file in the same local timezone produce identical JSONL (the ISO8601 offset segment changes if `TZ` differs), and the TTY `HH:MM:SS` column reads `00:00:0X`. A missing `audio.start` (invalid range) falls back to the same anchor as `audio.start = 0` (the local-TZ epoch above), not Unix epoch 00:00Z. EOF on the file ends the engine input. For `AppleEngine` that alone does not end an analysis session, so once its fan-out has passed everything on it calls `finalizeAndFinishThroughEndOfInput()` on each analyzer. That finalizes the trailing utterance (which would otherwise stay volatile and never reach the output) and closes `transcriber.results`, so the engine's event stream ends and the channel exits naturally without SIGINT. `FileSource.nextBuffer()` returns nil once `framePosition` reaches `length` rather than calling `read`, because `AVAudioFile.read` throws at EOF and that would surface as `inputFileReadFailed`. Mutually exclusive with `--no-mic` / `--no-speaker` / `--voice-processing` / `--select-device` (each combination is rejected with its own `ValidationError`). The TCC re-exec still runs because the Speech Recognition grant attaches to vo regardless of input; the Microphone / Audio Recording grants are simply not exercised in file mode. See `FileSource` in `AudioSource.swift` and `Pipeline.runFileChannel`.
- `--voice-processing` enables AVAudioInputNode voice processing (echo cancellation + noise reduction). **Default off** because enabling it puts the OS audio session into communication mode and lowers system speaker volume. Use only when running mic + speaker on the same physical device without headphones.
- `--select-device` makes vo prompt for the mic / speaker device at startup instead of using the system defaults. It prints a numbered picker for each enabled channel (mic input from `collectInputDevices()`, speaker output from `collectOutputDevices()`), reads the choice, and **pins** the result. A pinned channel suppresses its `DefaultDeviceChangeListener` (`MicCapture` / `SpeakerCapture`), so a later system-default change is ignored and capture stays on the chosen device. An unpinned channel does the opposite. It follows the system default, and when the default changes mid-session it rebuilds the capture on the new default and keeps feeding the same engine session (the device-follow loop in `Pipeline.runChannel`, coordinated by `RebindBox`), so the session continues instead of stopping. The reopen is retried (`reopenCapture`, `maxReopenAttempts` attempts with the `reopenBackoffDelay` schedule, roughly ten minutes in total) because a Bluetooth headset switching between its playback and headset profiles leaves the device unopenable for seconds at a time, and a single refusal used to drop that channel for the rest of the session while vo still looked healthy. The first attempt runs with no delay, so an ordinary same-format switch follows as immediately as before. Only when the whole budget is spent does the channel end, naming the last error on stderr. A pinned device that disappears is not rebuilt, so that channel goes quiet until restart. `MicCapture` pins via `kAudioOutputUnitProperty_CurrentDevice` on the input node's HAL unit; `SpeakerCapture` swaps the aggregate's anchor UID. The picker writes to **stderr** and reads **stdin**, never touching stdout, so `vo --select-device --json | jq` keeps stdout pure JSONL while still selecting interactively. It is gated on `canSelectDevicesInteractively()` (stdin **and** stderr are TTYs; stdout may be piped); otherwise it fails with a `ValidationError`. The prompt runs in `Listen.swift` after the re-exec (so it happens once, in the disclaimed child that owns stdin) and before the banner. Empty input picks the default-marked device. See `DeviceSelection.swift`.
- TCC attribution: vo always re-execs itself as its own TCC responsible process (via the private `responsibility_spawnattrs_setdisclaim`) so the Microphone / Speech / Audio Recording grants attach to vo, not the launching terminal. There is no flag; it runs unconditionally in `Listen.swift` after the `mic || speaker` validation. The re-exec is gated on the embedded `Info.plist` being present (`Responsibility.hasEmbeddedInfoPlist`), so the release / `build.sh` binary claims its own identity while a plain `swift build` binary (no usage descriptions, would be killed on mic access) stays on the terminal's identity. The child is spawned with an empty signal mask and default dispositions (`POSIX_SPAWN_SETSIGMASK` / `POSIX_SPAWN_SETSIGDEF`), because the re-exec runs from async code on a dispatch worker thread whose blocked signals `posix_spawn` would otherwise pass on, leaving the child deaf to SIGTERM. The parent becomes a thin launcher that waits and forwards the child's exit status; any failure falls back to running in-process. Because the released binary is ad-hoc signed, macOS re-prompts after each release (the signing identifier stays `io.github.k1low.vo`, so it's one entry, not duplicates); a stable `VO_CODESIGN_IDENTITY` removes the re-prompt. See `Responsibility.swift`.
- `--json` forces JSONL output. Without it, auto-detects: TTY → ANSI redraw, non-TTY → JSONL.
- `--transcript PATH` streams finalized chunks as JSONL into `PATH`. Without it, vo streams the same JSONL into a temp file under `TMPDIR` and at Ctrl-C asks `Save transcript to ./vo-<stamp>.jsonl? [Y/n/<path>]`. If the chosen target (or `PATH` itself) exists, vo prompts `Overwrite? [y/N]`. Memory usage stays bounded across long sessions because nothing is buffered.
- `--summary [PATH]` generates on-device summary using Apple Intelligence Foundation Models (`SystemLanguageModel`). Feeds finalized chunks incrementally into a rolling background summarizer (`Summarizer` actor), keeping memory and context window bounded across arbitrarily long sessions and updating the summary live. If `PATH` is specified, keeps the generated Markdown file updated live and writes final summary at exit; otherwise prints to STDOUT in TTY mode. Fails fast if Foundation Models is not available.
- `--summary-prompt PROMPT` customizes the instructions passed to the Foundation Model.

## Architecture

The whole pipeline is one TaskGroup orchestrating two parallel channels (mic + speaker) that feed a single `Renderer` actor. Transcription sits behind the `TranscriptionEngine` protocol, with three engines, `AppleEngine` (SpeechAnalyzer + SpeechTranscriber), `ParakeetEngine` (FluidAudio Silero VAD + Parakeet TDT v3) and `ExternalEngine` (a child process per channel). The diagram shows the Apple engine.

```
                    AVAudioEngine.inputNode  ──► MicCapture
                                                     │
                                                     ▼
            (per-channel)  AsyncStream<TimedBuffer>  ──► AVAudioConverter (to engine.inputFormat())
                                                                       │
                                                                       ▼
                                                          PCMInput (AudioInputBuffer)
                                                                       │
                                                                       ▼
                                          TranscriptionEngine.transcribe (AppleEngine:
                                          SpeechAnalyzer + SpeechTranscriber per locale)
                                                                       │
                                                                       ▼
                                                     AsyncThrowingStream<EngineEvent>
                                                                       │
                          ┌────────────────────────────────────────────┤
                          │ .volatile                    .finalized     │
                          ▼                              ▼               │
                  RenderEvent.volatile        RenderEvent.finalized      │
                                              (seq assigned here)       │
                                                  │                     │
                                                  ▼                     │
                                          TranslationSession  ◄─────────┘
                                                  │
                                                  ▼
                                       RenderEvent.translated
                                                  │
                                                  ▼
                                          StreamRenderer (actor)
                                                  │
                                                  ▼
                                              STDOUT
```

### Engine seam

`Pipeline` owns capture, device follow, resampling (host-time silence padding, so engine input time 0 is `sessionStart` live or 0 for a file), translation, `seq`, and the mapping from `EngineEvent` to `RenderEvent`. An engine owns everything model-specific. The contract, documented on `TranscriptionEngine`:

- `optionSchema` (static) declares the engine's options, and the engine gets their effective values (`EngineOptions`) in its initializer. `AppleEngine` declares none.
- `name` is the engine's `--engine` value. `StreamRenderer` takes it once per run and writes it as `engine` on every record.
- `prepare()` runs once per run before any capture (`AppleEngine` downloads the speech asset here, and `ParakeetEngine` downloads, loads and warms its models).
- `inputFormat()` is the format the resampler converts to. Capture starts **before** `transcribe`, so audio captured during the engine's warm-up queues in `PCMInput` rather than being lost.
- `transcribe(channel:input:)` runs one session per channel and yields `.ready` once after warm-up, then `.volatile` and `.finalized(TranscriptSegment)`. The pipeline starts translation warm-up on `.ready` (or on the first event if an engine never sends it), so it does not compete with the engine's own. `.ready` never produces a `RenderEvent`.
- `TranscriptSegment.start` / `end` are seconds on the engine input timeline and become `audio.start` / `audio.end` directly. `lang` nil means the first `--src` locale. `AppleEngine` always sets it to the `ChunkReconciler` winner, which also picks the translation pair. `ParakeetEngine` always leaves it nil, so its segments get the `--src` label or `und`. `ExternalEngine` sets it only when its command reports one. A `lang` that has no translation lane is committed untranslated rather than stalling the queue.
- The live `timestamp` is taken when the pipeline receives a finalized segment. With several `--src` locales that is when the reconciled winner arrives, up to about 300 ms (the `ChunkReconciler` timeout) later than before the seam, when it was taken as the winning candidate was drained. With a single locale the difference is negligible.
- In `ParakeetEngine`, each channel's `UtteranceSegmenter` re-frames the 16 kHz input to Silero's 512-sample (32 ms) windows and gets one speech probability per window. vo runs the 32 ms Silero model through Core ML itself (`SileroWindowModel`, CPU only, one actor shared by the channels, a recurrent state per channel), because FluidAudio's `VadManager` drives only its 256 ms model, whose output is the noisy-OR of eight 32 ms windows. That model reads a 256 ms frame as speech when any 32 ms of it is, so natural pauses under about half a second vanished and the 14 s forced cut decided every boundary on real speech. The detector resets a channel's Silero state to zero after 2 s of windows below the pause threshold (`SileroStateReset`), because Silero v6.0's state damps the next onset more the longer a silence lasts, and after 10 s or more room-recorded speech scored under `vad-threshold` for up to a second and lost its first words (the official ONNX v6.0 model scores the same, so it is the model and not vo, and no 32 ms Core ML model of a later Silero exists). The segmenter owns the endpointing. A window at or above `vad-threshold` opens an utterance with `pre-roll`, a window below the threshold minus 0.15 starts a pause, and a pause ends the utterance once it lasts the required silence, which shrinks from `min-silence` to `min-silence-floor` as the utterance's speech grows from `silence-decay-start` to `silence-decay-end`. The utterance keeps `post-roll` of its pause. At `max-utterance` the cut goes to the best point in the last `cut-lookback` seconds, and a pause still running at the limit ends the utterance there and waits for speech. Each utterance is decoded whole with a fresh `TdtDecoderState`, by a per-channel `AsrManager` over the shared loaded models. The segment span comes from the token timings, and `confidence` is the mean and minimum of the per-token probabilities. Live latency from end of speech to line is in `docs/bench/parakeet-endpointing.md`.
- When the input ends, the engine finalizes trailing speech and finishes its stream. File mode always ends the input at EOF, and if an engine finishes its stream before draining the file, the pipeline closes the input so `run()` still returns. **Live input ends only on Ctrl-C.** A capture that stops on its own (the reopen budget is spent) leaves its input open, so the session does not end behind the user's back.
- Ctrl-C drains. The SIGINT handler in `Listen.swift` first claims `FinalizeGate`, then calls `Pipeline.drain(timeout:)`, which stops capture and ends each channel's engine input (`ChannelDrain`). A live channel's input ends once its resampler has fed what the capture delivered, a file channel's once the file source stops. The engines then finalize the speech they hold as at file EOF (the open parakeet utterance, the Apple volatile tail, an external engine's buffered audio, whose child sees stdin close and exits 0), and the drain waits until every channel has forwarded its last segment and its translations have landed, at most `Pipeline.drainTimeout` (3 s). Ending the inputs lets `pipeline.run()` return, and because the handler already holds the gate, the natural path parks (reporting any error the drain surfaced on stderr) and the handler is the one finalizer. Then `Pipeline.cancel()` runs `engine.shutdown()`, and the renderer's `.eof` commits any translation still pending with a null target. A second Ctrl-C, during the drain or at the save prompt, finds the gate claimed, runs `cancel()` and exits 130, leaving the temp transcript. `VO_TRACE=1` prints the drain time and whether it completed. Since the drain can time out, an engine must still stop when its stream is terminated.
- `shutdown()` (a no-op by default) runs once on Ctrl-C from `Pipeline.cancel()`, after the drain has ended or timed out. It releases what would outlive vo. `ExternalEngine` stops its children there (only one still running after the timeout is left), and leaves their streams open, since its exit is not a failure and the handler finalizes.

### External engine contract

`ExternalEngine` (`ExternalEngine.swift`) implements the contract in `docs/brief.md`, which `examples/engine-rs/README.md` restates for engine authors.

- vo resolves `<cmd>` in `prepare()`. `~` is expanded, a value with `/` is a path, and one without is searched in `PATH`. A missing or non-executable file fails before capture with `VoError.externalEngineNotFound` / `.externalEngineNotExecutable`.
- Per channel, vo spawns `<cmd> --channel mic|speaker|file --lang <bcp47|und> [--key value]...` with `posix_spawn`, in its own process group (a terminal Ctrl-C reaches only vo), with an empty signal mask, default dispositions, and no descriptor but its three pipes (`POSIX_SPAWN_CLOEXEC_DEFAULT`, so one channel's child cannot hold the other's stdin open).
- stdin gets the engine input as 16 kHz mono s16le, every sample from the first, silence padding included, so a segment's `start` / `end` (seconds from the first sample written) land on the shared timeline unchanged. Writes wait on a dispatch queue, never on the audio thread or the cooperative pool. While a slow child loads, chunks queue in the unbounded live `PCMInput`, or hold the bounded file input. The stdin fd has `F_SETNOSIGPIPE`, so a dead child fails the write with EPIPE instead of killing vo.
- stdout is framed into lines (`LineFramer`, `\n` with an optional `\r`) and parsed by `parseExternalEngineLine`. `{"ready":true}` yields `.ready` once, optional and backward compatible. A segment needs a string `text`. Finite numeric `start` / `end` are kept and anything else becomes nil, which omits `audio`. `lang` is normalized to BCP-47. A `confidence` from 0 to 1 becomes both `mean` and `min`, because one value for the segment is both, and is never made up. A line that is not a JSON object with a string `text` is skipped with one stderr warning, and a blank line or whitespace-only text is skipped silently.
- stderr lines go to vo's stderr as `[engine <channel>] <line>`, never stdout, and the last five are kept for the error report.
- The session ends once stdout and stderr reach EOF and the child is reaped. Exit 0 after vo closed stdin finishes the stream. Any other exit, including exit 0 before the input ended, throws `VoError.externalEngineFailed` with the status and the last stderr lines.
- File mode closes stdin at EOF, and the Ctrl-C drain closes it in any mode. vo then reads stdout to EOF and reaps the child. A terminated stream (another channel failed) and `shutdown()` send SIGTERM to the process group, then SIGKILL after `terminationGrace` (2 s).

### Files in `Sources/vo/`

| File | Role |
|---|---|
| `Vo.swift` | `@main` `AsyncParsableCommand`. Pure flag-parse and dispatch to either `runListen` or `runDoctor`. |
| `Listen.swift` | Entry point for the main capture loop. Sets up `StreamRenderer`, `Pipeline`, SIGINT handler, banner, exit summary. |
| `Pipeline.swift` | The TaskGroup orchestration. Spawns `runChannel(.mic, …)` and `runChannel(.speaker, …)` concurrently (or `runFileChannel` for `--input`). Each channel feeds its own engine session through the resampler, maps its `EngineEvent`s to `RenderEvent`s in `forwardEngineEvents`, and (if translating) builds its own `TranslationSession` per pair once the engine is `.ready`. `drain(timeout:)` and `ChannelDrain` end the engine inputs on Ctrl-C. **Important: `TranslationSession` is a non-Sendable class; it is constructed inside the worker through `SessionTranslationBackend`, do not hoist it.** Also contains `convertBuffer`, `VoError`, the `VO_TRACE` helpers and `RealtimePacer` (`VO_TRACE_REALTIME`). |
| `TranscriptionEngine.swift` | The engine seam: `TranscriptionEngine`, `EngineEvent`, `TranscriptSegment`, `EngineKind` / `EngineSelection`, `PCMInput` / `PCMChunk`, and `AudioInputBuffer` (async FIFO, bounded for file mode, unbounded for live capture). |
| `AppleEngine.swift` | `AppleEngine`, the SpeechAnalyzer + SpeechTranscriber engine. Speech asset download, per-locale transcriber stacks and fan-out, parallel ANE warm-up, result draining with confidence aggregation, `ChunkReconciler` (one winner per utterance across source locales), `VolatileGate` (live-region arbitration across locales), and the finalize at end of input. |
| `ParakeetEngine.swift` | `ParakeetEngine`, the FluidAudio engine. Its option schema (`optionSchema`, `OptionKey`), model download / load / warm-up shared across channels (`ParakeetModels`), the 32 ms Silero model over Core ML (`SileroWindowModel`) and its per-channel detector, the per-channel Parakeet recognizer, and the model-free `runUtteranceSession` loop plus the segment mapping (`transcriptSegment`, `tokenConfidence`) and `UtteranceTrace` that tests drive with fakes. |
| `ExternalEngine.swift` | `ExternalEngine`, the external engine contract. Command resolution (`resolveExternalEngineExecutable`), the per-channel session (stdin feed, stdout events, stderr forwarding, exit report), the stdout line parser (`parseExternalEngineLine`, `ExternalEngineLine`) and `LineFramer`, `ExternalEngineProcess` (`posix_spawn`, pipes, reaper, SIGTERM / SIGKILL) and `ExternalEngineChildren` (what `shutdown()` stops). |
| `UtteranceSegmenter.swift` | `UtteranceSegmenter`, pure. Re-frames 16 kHz mono input for the VAD, keeps an absolute sample cursor and a bounded pre-roll, and turns the per-window speech probabilities from a detector closure into `Utterance`s (samples, absolute start / end, the decision point, the cut reason), with the hysteresis, the decaying pause and the best forced cut. |
| `AudioSource.swift` | `MicCapture` (AVAudioEngine input node) and `SpeakerCapture` (Core Audio process tap: `CATapDescription` + `AudioHardwareCreateProcessTap`, mounted on a private aggregate device with an IOProc). Both expose `AsyncStream<AVAudioPCMBuffer>`. Includes the `AVAudioPCMBuffer.copy()` extension and `CoreAudioError`. |
| `Renderer.swift` | `StreamRenderer` actor + `RenderEvent` + `ChunkTiming`. Owns the strict-order commit queue, the volatile live region, the TTY rendering, the JSONL emission, the wall-clock timestamp formatting, and the wrap-aware screen-row accounting. |
| `Doctor.swift` | `runDoctor(json:engine:engineOptionAssignments:src:)`. Gathers OS info, speech model status, translation language list, input device list via the helpers below, every engine's options (`engineOptionsReports`, with each option's default, effective value and source, and the config path and whether it exists), the effective engine with its source (`default`, `config` or `cli`, the `engine` key in JSON), and every engine's models (`ModelInventory.swift`, the `models` array in JSON), then renders human text or JSON. `--engine-option` applies to the effective engine only, as in a run. `--src` picks the locales whose Apple speech asset is reported, the default `--src` without it. |
| `ModelInventory.swift` | What `--doctor` reports per model (`ModelReport`). Doctor only reads, so it never loads, downloads or changes a model. For `parakeet` it inspects each FluidAudio cache folder in `parakeetCachedModels` (`inspectCachedModel`: the required files, a `.partial` download, the `.fluidaudio-revision` marker against the pinned revision, the folder size). For `apple` it reports a locale as installed when it is in `SpeechTranscriber.installedLocales`, the check `AppleEngine` uses before it downloads, and keeps `AssetInventory.status(forModules:)` beside it, since it read `supported` for installed locales in a process that had reserved none. The framework gives no path or size. For `external` it says that the command owns its model. |
| `EngineOptions.swift` | Engine options. `EngineOptionSpec` (key, type, default, range, one-line summary) with its CLI and JSON parsing, `EngineOptionValue`, `EngineOptionSource`, `EngineOptions` (the effective values an engine gets at construction), `resolveEngineSelection` (`--engine`, `defaults.engine`, parakeet), `resolveEngineOptions` (default, config file, `--engine-option`), the config path (`engineConfigFilePath`), and `EngineConfigFile` (load, top-level and `defaults` checks, per-engine checks). |
| `Locales.swift` | `collectSpeechLocales()`, `collectTranslationLanguages()`, and the default `--src` (`systemDefaultSourceLocale()`). Pure data collection, no I/O. |
| `Devices.swift` | `collectInputDevices()`. Direct Core Audio enumeration via `AudioObjectGetPropertyData`. |
| `Responsibility.swift` | `Responsibility.reexecAsResponsibleProcess()`. Bridges the private `responsibility_spawnattrs_setdisclaim` and re-execs vo so TCC grants attach to vo rather than the terminal. Called unconditionally from `Listen.swift`, but gated on `hasEmbeddedInfoPlist()` (release builds only) and best-effort: returns and continues in-process on any failure. |
| `NSExceptionBridge.swift` | `catchingNSException(_:)`. Wraps the `VoObjC` target's `@try` shim so a Cocoa API that reports failure by raising (`AVAudioNode.installTap` on a format mismatch) becomes a Swift error instead of an abort. The shim lives in `Sources/VoObjC` because Swift cannot catch an `NSException` at all. |
| `TranslationWorker.swift` | `TranslationWorker`, which drives one `TranslationBackend` per (src → dst) pair with **exactly one call in flight**. Chunks that queue up while a call runs go out together in the next call (`translate(batch:)`, capped at `maxTranslationBatch`), so it translates one chunk at a time when keeping up and catches up in bulk when not. A call that yields no result for `translationStallTimeout` is abandoned (not awaited, since a wedged call may ignore cancellation), the session is rebuilt with a one-line stderr notice, and the unanswered chunks are retried one by one. A chunk in `maxTranslationStallAttempts` stalls, or one that throws on its own, becomes `[translation failed: …]` so the strict-order commit is never blocked for good. This replaced a fan-out of four concurrent `translate(_:)` calls on a shared session, after which a live session was seen to stop answering permanently. |
| `SessionLog.swift` | Streaming JSONL transcript file. Two modes: explicit (`--transcript <path>` writes directly there) or temp (`TMPDIR` file moved/discarded on exit). Owns the overwrite-confirm and `Save transcript?` prompts. |
| `Summarizer.swift` | On-device summarization actor using Apple Intelligence `FoundationModels` (`SystemLanguageModel`). Supports real-time rolling / incremental summarization during live capture, bounded memory & context window. |
| `SummaryPrompts.swift` | Prompt templates for Foundation Models summarization (overview, key points, takeaways, and custom prompt builders). |

### Key invariants in `StreamRenderer`

1. **Strict source-order commit.** `commitQueue` is FIFO; pairs are emitted to scrollback only when the queue head has its translation filled in. A slow translation for chunk N blocks chunks N+1, N+2 from being committed even if their translations arrive earlier. This is intentional — the JSONL/TTY readers must never see out-of-order lines. A chunk that no translation will arrive for (its `lang` has no translation lane, which `Pipeline` marks with `awaitsTranslation: false`) is committed untranslated as soon as it heads the queue, rendered as `(no translation)` with a null `dst.text`, so it never holds the queue until EOF.
2. **Live region uses physical screen rows, not logical lines.** Long source text on a narrow terminal wraps, and a naive `\e[A`-based clear leaves ghost copies of the source line. `redrawLiveRegion` counts rows via `rowsNeeded(forLine:termWidth:)` which strips ANSI escapes and counts East Asian wide chars as 2 cells. **Never assume one `writeLine` = one screen row.**
3. **JSONL mode never writes the banner or summary** (`Listen.swift` checks `isTTY`). Anything other than valid JSONL going to STDOUT in `--json` mode is a bug.
4. **Volatile updates do not reach JSONL.** Only finalized chunks are emitted. The `RenderEvent.volatile` case is a no-op in JSONL mode.
5. **Timestamps are local timezone in both TTY and JSONL.** ISO8601 output uses `+09:00`-style offset, not `Z`. The TTY `HH:MM:SS` and JSONL ISO string represent the same wall-clock instant. `TZ=UTC vo …` flips both consistently.

### Channel-pair coupling

There is no global lock between the mic and speaker channels. Each runs its own engine session (for `AppleEngine`, its own `SpeechTranscriber` and `SpeechAnalyzer` per source locale) and its own `TranslationSession`. They share only:

- The `Renderer` actor (serializes all event handling).
- A `SeqCounter` actor (gives a monotonic `seq` across both channels so output order corresponds to which channel finalized first).

This is why the mic re-capturing speaker audio (acoustic feedback) appears as duplicate `[mic]` + `[spk]` events with similar content. `--voice-processing` is the only software mitigation we have; otherwise the user is expected to use headphones or `--no-mic`.

## Output formats

### TTY (default when STDOUT is a tty)

```
vo 0.1.0 — listening on mic + speaker (en-US → ja-JP)

08:34:56 [mic]  How are you doing?
                元気ですか？
08:34:58 [spk]  I'm fine, thanks.
                元気だよ、ありがとう。
                                                        ← live region below
         [mic]  … in-progress fragment                  ← volatile, redrawn in place
```

When only one channel is active (`--no-mic` or `--no-speaker`), the `[mic]` / `[spk]` label is suppressed and source text follows the timestamp directly with a three-space gap:

```
08:34:56   How are you doing?
           元気ですか？
```

Colors (256-color palette, Terminal.app safe). Both the timestamp and the channel label use the channel's tint, so the eye reads them as one unit:

- mic timestamp + `[mic]` label: 130 (amber)
- speaker timestamp + `[spk]` label: 24 (teal)
- Translation 244 (gray, sits behind source)
- In-progress volatile fragment text: 244 (same dim as translation, so it reads as "not committed yet")
- `(translating…)`, `(no translation)`, `… ` volatile leader: 240 (darker gray)

### JSONL (`--json` or non-TTY)

One JSON object per finalized chunk. `engine` names the transcription engine. `dst` is present only when `--dst` was supplied. The `--transcript` file (or the temp session file) gets the same lines.

```jsonl
{"seq":0,"engine":"parakeet","channel":"mic","timestamp":"2026-06-10T08:34:56.234+09:00","audio":{"start":0.124,"end":1.582},"src":{"lang":"en-US","text":"Hey, Tim.","confidence":{"mean":0.83,"min":0.62}},"dst":{"lang":"ja-JP","text":"ねえ、ティム。"}}
```

`audio.start` / `audio.end` are offsets in seconds on a **shared session timeline** whose origin (`sessionStart`, a host-time instant taken once before either channel starts) is common to both channels, so mic and speaker chunks are directly comparable. Segment times (for `AppleEngine`, each `SpeechTranscriber.Result.range`) are relative to the samples fed to that channel's engine session, so the resampler aligns the engine input timeline to the shared axis using the host time each captured buffer carries (`AVAudioTime` for mic, the IOProc `AudioTimeStamp` for speaker). It pads the first buffer with silence equal to `firstSampleHostTime - sessionStart`, so analyzer time 0 lands on `sessionStart` and the chunk `range` becomes the offset directly. The `audio` object is **omitted** when the range is invalid or non-finite, because vo does not backfill an approximation, mirroring how a nil `confidence` is dropped rather than zero-filled. A consumer that needs a timecode for every chunk (e.g. an SRT writer) reconstructs the missing one from `timestamp` (always present) and neighbouring chunks, the same way it resolves channel overlap. A device-follow rebind keeps the same analyzer; because `range` advances with fed samples and not wall-clock, the reopen gap (no samples are fed while the new default device opens) is bridged with an equal span of silence (`makeSilentBuffer`), sized from the buffer host times, so offsets after the rebind stay aligned across channels rather than drifting earlier by the gap. The residual error is bounded by the buffers' host-time precision (sub-millisecond) plus the two devices' independent clock drift (ppm), not by the gap length. `seq` is monotonic across channels. `src.lang` echoes the BCP-47 form of `--src` (so `--src en` would give `"lang":"en"`, not `"en-US"`).

`src.confidence` carries the chunk's transcription confidence, aggregated from the per-run `transcriptionConfidence` attribute (requested unconditionally via `attributeOptions`). `mean` is weighted by run length and `min` is the worst run, both rounded to three decimals. It is **acoustic per-character confidence, not word correctness** (a fully wrong transcription can still score a high mean while its `min` dips), so `min` is the more actionable "re-listen here" signal. The whole `confidence` object is omitted only when no run carried a value. There is no confidence for `dst`. The Translation framework exposes no quality score, so `src.confidence` is the pipeline's only quality signal. Confidence never appears in TTY output, only JSONL/transcript.

## Distribution plan (not yet implemented)

- Ship as a bare Mach-O binary, **ad-hoc signed** (not Developer ID). `scripts/build.sh` embeds `Resources/Info.plist` into `__TEXT,__info_plist` via linker, then `codesign -s -` with `Resources/vo.entitlements`.
- Distribute via a personal Homebrew tap (`k1LoW/homebrew-tap`) as a Formula. Homebrew's `formula_installer.rb` has no quarantine code path, but macOS still applies `com.apple.quarantine` to the downloaded tarball at the network-stack / LaunchServices layer regardless of HTTP client, and `tar -x` carries the attribute over to the staged binary. The Formula's `install` step therefore runs `xattr -cr bin/"vo"` to strip it before Gatekeeper inspects the ad-hoc-signed binary. Users install with `brew install k1LoW/tap/vo`. The proper long-term fix is Developer ID signing + `notarytool`, which would remove the need for the strip; we defer that until vo's audience justifies the $99/year + CI work.
- `.app` bundle is **not** required for ad-hoc signing or for TCC; embedding Info.plist into the Mach-O is sufficient.

## Style notes

- All Swift comments are in English (per `~/.claude/CLAUDE.md` global rule).
- Source comments explain "why" only — no narration of what the code does.
- Punctuation rule for prose: avoid em dash (`—`), and avoid `:` / `-` as sentence connectors. They are allowed inside code, YAML keys, URLs, and command flags.
