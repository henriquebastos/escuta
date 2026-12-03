# Escuta

Escuta started as a fork of [k1LoW/vo](https://github.com/k1LoW/vo) (MIT).

Escuta is an on-device live transcription and translation CLI for macOS 26+.

https://github.com/user-attachments/assets/6c11b6bc-395f-4593-8eca-856c4e7fbc93

## Features

- Live transcription on-device with NVIDIA Parakeet TDT 0.6b v3 on the Neural Engine (models fetched once), or Apple's [`SpeechTranscriber`](https://developer.apple.com/documentation/speech/speechtranscriber)
- Choice of transcription engine via `--engine`. NVIDIA Parakeet TDT 0.6b v3 (default), Apple's `SpeechTranscriber`, OpenAI Whisper through WhisperKit on the Neural Engine (models fetched once), or your own command
- Live translation via [`TranslationSession`](https://developer.apple.com/documentation/translation/translationsession) (on-device)
- Bidirectional / multi-locale interpretation via comma-separated `--src` / `--dst` (e.g. `--engine apple --src en-US,ja-JP --dst ja-JP,en-US` in one process)
- Mic and system speaker captured as separate channels
- Speaker channel narrowed to one or more apps via `--speaker-app`, with their helper processes (checked with Chrome, Safari and Zoom; Teams is not verified yet)
- On-disk audio file as input via `--input` (any format `AVAudioFile` reads), runs as fast as the analyzer can keep up
- Raw 16 kHz mono PCM on stdin via `--input -`, so any format ffmpeg decodes can go into Escuta through a pipe
- Recording of the audio each channel feeds the engine as WAV via `--record-audio`, to transcribe it again with `--input`
- Strict source-order output, even when translations arrive out of order
- `Ctrl-C` finalizes the utterance in progress before exiting
- TTY and JSONL output modes (auto-detected)
- Wall-clock timestamps and audio time range per chunk
- Transcription confidence per chunk (mean + min) in JSONL output
- Optional voice processing (echo cancellation + noise reduction)
- On-device summarization via Apple Intelligence Foundation Models ([`SystemLanguageModel`](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel)) with `--summary`
- Environment diagnostics via `--doctor`

## Install

Escuta requires **macOS 26 or later and Apple Silicon (arm64)**. Intel Macs are not supported.

### From source

On an Apple Silicon Mac with macOS 26+ and Xcode 26 or later, build the signed release binary and install it as `~/.local/bin/escuta`.

```sh
./scripts/install.sh
```

`scripts/install.sh` runs `scripts/build.sh` and copies the signed binary to `${PREFIX:-~/.local}/bin/escuta`. Programs that run Escuta, such as Prosa, use that installed path. The binary in `.build/release` is for development only, and it changes with every build.

### Release binaries

This fork publishes releases at [henriquebastos/escuta releases](https://github.com/henriquebastos/escuta/releases). Releases up to v0.15.0 name the binary `vo` and use the `VO_*` environment variables. No release with the name `escuta` is out yet, so install from source until then. Until the GitHub repository is renamed, the releases up to v0.15.0 are at [henriquebastos/vo releases](https://github.com/henriquebastos/vo/releases). Each release archive holds the binary, `LICENSE` and `README.md`, and has a `.sha256` checksum next to it.

The release binary is **ad-hoc signed, not notarized by Apple**. Gatekeeper may block a quarantined download. Only if you trust the release, remove the quarantine attribute from the binary, and only when it exists.

```sh
if xattr -p com.apple.quarantine "$HOME/.local/bin/escuta" >/dev/null 2>&1; then
  xattr -d com.apple.quarantine "$HOME/.local/bin/escuta"
fi
```

### PATH and first run

Add `~/.local/bin` to your `PATH`. For the default macOS zsh, put this line in `~/.zshrc` and open a new terminal, or run it in the current terminal.

```sh
export PATH="$HOME/.local/bin:$PATH"
escuta --version
escuta --doctor
```

macOS asks for the permissions needed by the selected engine and channels, including Microphone, Speech Recognition and Audio Recording. Ad-hoc signatures change between builds, so permissions may prompt again after an update. This fork uses `io.github.henriquebastos.escuta`, a separate permission identity from upstream and from the earlier `io.github.henriquebastos.vo`.

Maintainers can follow [Releasing this fork](docs/releases.md).

## Usage

```console
$ escuta                                  # Listen to mic + speaker, transcribe only
$ escuta --src en-US --dst ja-JP          # Transcribe and translate
$ escuta --no-speaker                     # Mic only
$ escuta --no-mic --src en-US --dst ja-JP # Speaker only, with translation
$ escuta --input meeting.m4a              # Transcribe an on-disk audio file instead
$ escuta --summary                        # Transcribe and generate on-device summary at exit
$ escuta --summary min.md                 # Save summary directly to Markdown
$ escuta --summary min.md --summary-prompt "Extract decisions, action items, and key discussion points." # Meeting minutes
$ escuta --select-device                  # Pick & pin the mic / speaker at startup
$ escuta --json | jq                      # JSONL output for piping
$ escuta --engine apple                   # Transcribe with Apple's SpeechTranscriber instead
$ escuta --engine whisperkit              # Transcribe with Whisper through WhisperKit
$ escuta --engine external:my-engine      # Transcribe with your own command
$ escuta --doctor                         # Environment diagnostics
```

Escuta opens the mic and system audio simultaneously, transcribes each channel with the selected engine (Parakeet TDT 0.6b v3 by default), optionally translates each finalized chunk with `TranslationSession`, and prints results as you speak. Press `Ctrl-C` to stop and see a summary.

On `Ctrl-C`, Escuta stops capture and lets the engine finalize the utterance in progress, so the last sentence still reaches the output and the transcript. It waits up to 3 s for that line and its translation, then finishes as usual. A second `Ctrl-C` exits at once, and an unsaved transcript stays in its temp file under `TMPDIR`.

### TTY output

```
escuta 0.6.0 — listening on mic + speaker (en-US → ja-JP)
  mic      MacBook Pro Microphone  (default)
  speaker  External Headphones     [pinned]

08:34:56 [mic]  How are you doing?
                元気ですか？
08:34:58 [spk]  I'm fine, thanks.
                元気だよ、ありがとう。
```

Under the header, one line per active channel shows the device it is capturing from. A dim note reads `(default)` when the channel follows the system default device (and rebinds automatically if that default changes), or `[pinned]` when `--select-device` locked the channel to a specific device.

The `[mic]` / `[spk]` label is shown only when both channels are active; with `--no-mic` or `--no-speaker` it is omitted and the timestamp alone marks each line. The timestamp shares the channel's tint (amber for mic, teal for speaker), so a single glance tells you which side just spoke.

Translation lines are shown in dim text under the source. Pairs are emitted in source order, so a slow translation holds back subsequent pairs to keep the output coherent.

### JSONL output

`--json` forces JSONL. When STDOUT is not a TTY, JSONL is selected automatically.

stdout then carries one JSON record per line. Every record has `"v":1` and a `type`. A finalized chunk is a `segment`:

```jsonl
{"audio":{"end":1.582,"start":0.124},"channel":"mic","dst":{"lang":"ja-JP","text":"ねえ、ティム。"},"engine":"parakeet","seq":0,"src":{"confidence":{"mean":0.83,"min":0.62},"lang":"en-US","text":"Hey, Tim."},"timestamp":"2026-06-10T08:34:56.234+09:00","type":"segment","v":1}
```

The first record is `session`, which says how the run is set up, and the last record is always `end`, with `reason` `input-ended`, `interrupted` or `error`. A stdout without `end` means that Escuta crashed. Between them come `download`, `prepared`, `ready`, `capture`, `speaker-app`, `speech`, `segment`, `summary`, `warning` and `error` records. `--events` selects the types, for example `--events segment` for segments only, or `--events default,level` to add the level of each 32 ms window. The opt-in types are `level`, `partial` (`apple` previews), `utterance`, `vad`, `latency`, `log` (the stderr lines of an external engine or text filter) and `trace`. A reader should read only the types it knows, and only `type == "segment"` for the transcript. The keys are sorted. The full contract and the codes of the `warning` and `error` records are in [docs/componentization.md](docs/componentization.md#727-the-event-contract).

stderr stays the human view. A notice is one line, `escuta: <level>: <message> [<code>]`. The `--transcript` file keeps the segment records only. SIGTERM ends a run as Ctrl-C does, with the last segments and the `end` record.

`dst` is present only when `--dst` is given. `seq` is monotonic across both channels. `engine` names the transcription engine that produced the line (see Transcription engines). `audio.start` / `audio.end` come from the engine's segment times (`SpeechTranscriber.Result.range` for `apple`, token timings for `parakeet`, word timings for `whisperkit`).

`src.confidence` reports the transcription's per-chunk confidence, with `mean` weighted across the chunk and `min` taken from its least-confident run (for `parakeet`, the mean and lowest token probability, for `whisperkit`, the mean and lowest word probability). This is acoustic confidence rather than a correctness guarantee, so a low `min` is a useful cue that a chunk is worth re-listening to. There is no counterpart for `dst`, because the translation framework exposes no quality score. The object is omitted only when no confidence value is available.

### Live interpretation with `say`

`escuta --json` emits each finalized translation as soon as it is ready, so piping `dst.text` into `say` turns Escuta into an on-device live interpreter. No network, no API key.

```console
$ escuta --engine apple --src ja-JP --dst en-US --no-speaker --json \
    | jq -r --unbuffered '.dst.text // empty' \
    | while read -r line; do say -v Samantha "$line"; done
```

`jq --unbuffered` flushes each line as it arrives, so `say` speaks each chunk the moment Escuta finalizes it. `say -v '?'` lists installed voices.

### Device selection

By default Escuta captures from the system default microphone and output device and follows them. If the default input or output changes mid-session (you switch output, or plug in headphones), Escuta rebuilds that channel on the new default and keeps going instead of stopping. A device that is not ready yet is retried with a backoff for several minutes, since a Bluetooth headset can stay busy for seconds while it switches between its playback and headset profiles.

`--select-device` instead prompts you to pick the mic and speaker device at startup and pins the choice, so a later system-default change is ignored and the chosen device stays in use. The picker writes its menu to stderr and reads your choice from stdin, so `escuta --select-device --json > out.jsonl` keeps stdout pure JSONL while you select. It needs a terminal for stdin and stderr, so it errors out when stdin is piped.

A pinned device that is unplugged mid-session goes quiet rather than rebuilding, so re-run Escuta to pick a new one. The startup banner shows which device each channel is using, with a `(default)` or `[pinned]` note.

### Capturing one app

`--speaker-app APP` makes the speaker channel capture only that app's audio instead of the whole system output, so a notification sound or a video in another app does not reach the transcript. Repeat it for more apps. Their audio is mixed into the one speaker channel, and the JSONL `channel` stays `speaker`.

```console
$ escuta --no-mic --speaker-app "Google Chrome"
$ escuta --speaker-app zoom.us --speaker-app Safari
$ escuta --speaker-app com.google.Chrome
```

`APP` is an app name or a bundle ID. Escuta finds a name among the apps in `/Applications`, `/System/Applications` and `~/Applications` (and one level of folders in them, such as `Utilities`), without regard to case. A name is the app's display name or its `.app` file name without the extension. The bundle ID of an installed app has priority over a name. A name that more than one app has is an error that lists those apps, so give the bundle ID of the one you want. The banner and `escuta --doctor` show the bundle ID of a name, for example `zoom.us (us.zoom.xos)`. A value that is neither gives a warning, and the channel waits for a process with that bundle ID.

Chrome, Safari and Zoom (`escuta --speaker-app zoom.us`) were checked live. Zoom plays call audio from its main process. Teams is not verified yet, and another meeting app can play its call audio from a process that these rules do not find. Run `escuta --doctor --speaker-app <app>` during the app's test sound first (see `LIVE.md`).

An app often plays through a helper process rather than its own. Chrome plays through `com.google.Chrome.helper`, and Safari through a WebKit process named `com.apple.WebKit.GPU`, which every WebKit app has. Escuta takes a process when its own bundle ID is the given ID or under it, or when macOS charges it to the app (its responsible process), so Chrome's helpers and Safari's WebKit processes count and Mail's do not. `escuta --doctor` lists every process that has opened audio, with its bundle ID and its app, and `escuta --doctor --speaker-app APP` shows which processes a run would take now.

If the app plays nothing yet, the speaker channel waits for it, with one notice on stderr. When the app starts a new audio process, Escuta adds it to the live tap with no gap in the audio, and says so on stderr. macOS lets only a Escuta with its own permissions change a live tap, so a build that runs under the terminal's permissions (a plain `swift build`) rebuilds the tap instead.

It has these limits.

- Matching a helper to its app uses a private macOS call. If a macOS release removes it, Escuta says so at startup and takes only processes whose own bundle ID matches, which misses Safari's WebKit processes.
- A rebuild takes about 0.2 to 0.5 s. Audio that a new process plays in that time is lost, and the other processes of the apps are silent for that long. The released Escuta rebuilds only when macOS refuses the live change.
- A process started from a terminal (`say`, `afplay`) has no bundle ID and belongs to the terminal app, so `--speaker-app` with the terminal's bundle ID takes every sound from that terminal.
- `--select-device` still picks the output device, but with `--speaker-app` the device only clocks the capture. The app's audio is also taken when the app plays on another output device (checked with Zoom on the built-in speakers while AirPods clocked the capture).
- `--speaker-app` needs the speaker channel, so it cannot go with `--no-speaker` or `--input`.

### Voice processing

`--voice-processing` turns on Apple's voice IO (echo cancellation + noise reduction + AGC). Useful when running mic + speaker on the same physical device without headphones. The trade-off is that the macOS audio session enters communication mode, which lowers system speaker volume while Escuta is running. Off by default.

### Transcribing from a file

`--input PATH` reads an on-disk audio file and feeds it through the same engine + `TranslationSession` pipeline as live capture. Any format `AVAudioFile` accepts works (wav, m4a, mp3, caf, aiff, and so on). Processing is bounded by what the analyzer can do per chunk rather than by the file's playback length, so a long recording finishes in a fraction of its runtime on Apple Silicon.

```console
$ escuta --input meeting.m4a --src en-US --dst ja-JP > meeting.jsonl
```

Mic and speaker capture are bypassed in this mode. `--input` is mutually exclusive with `--no-mic`, `--no-speaker`, `--voice-processing`, and `--select-device`; passing any of those alongside `--input` errors out with a message naming the conflict. `audio.start` / `audio.end` in the JSONL line up with the file's own timecode, so a downstream consumer (e.g. an SRT writer) can use them as the playback timeline directly.

File reads are paced by the analyzer's drain rate via a bounded internal buffer, so memory stays small even for multi-hour files. A mid-stream read failure (truncated, corrupt, or disconnected-volume file) exits with an error naming the path, rather than silently producing a partial transcript.

### Transcribing from a pipe

`--input -` reads raw audio from stdin until the end of the input. The audio must be 16 kHz, mono, signed 16-bit little-endian samples (s16le), with no header. Use ffmpeg to convert any format that it reads:

```console
$ ffmpeg -nostdin -i meeting.mkv -f s16le -ac 1 -ar 16000 - | escuta --input - > meeting.jsonl
```

`-nostdin` stops ffmpeg from reading keys from the terminal. Escuta does not check the format, because raw PCM has no header. Audio at a different rate, with two channels, or in a different sample format gives a bad transcript, not an error.

The run is the same as `--input` with a file. The channel is `file`, `audio.start` and `audio.end` count from the first sample, the same flags are rejected, and Escuta reads from the pipe only as fast as the engine takes the audio. A WAV of the same samples gives the same JSONL. Escuta rejects `--input -` when stdin is a terminal or is closed.

The save prompt and the overwrite prompt read your answer from the terminal (`/dev/tty`), because stdin carries the audio. When there is no terminal to ask, Escuta keeps the transcript in its temporary file and writes the path on stderr. It does this also when the run stops with an error. Ctrl-C ends the input at once and transcribes the audio that Escuta has already read. Audio still in the pipe is not read.

### Level for a meter

Set `ESCUTA_TRACE_LEVEL=1` to get the audio level of each channel on stderr, with every engine. A program such as a dictation HUD can read it to draw a level meter. Escuta writes one line for every 32 ms window of the audio that it feeds the engine:

```text
escuta trace level: engine=parakeet channel=mic start=12.320 rms=0.02134
```

`start` is the start of the window in seconds, on the same timeline as `audio.start` in the JSONL. `rms` is the linear RMS level, from 0 to 1. The lines go to stderr, so the JSONL on stdout does not change. To get the level on stdout instead, as `level` records, run with `--json --events default,level`. If the reader falls behind, Escuta drops the oldest level records, never a segment. Live, the lines start after the engine has loaded its models. The audio captured while it loads then comes as a burst of lines with earlier `start` values.

### Recording the engine input

`--record-audio DIR` saves the audio that each channel feeds the engine, one WAV per channel. A live run writes `DIR/mic.wav` and `DIR/speaker.wav`, and a run with `--input` writes `DIR/file.wav`. Escuta creates `DIR` when it is missing.

```console
$ escuta --record-audio ~/rec/standup --transcript ~/rec/standup.jsonl
$ escuta --input ~/rec/standup/mic.wav --engine whisperkit > again.jsonl
```

- Each file is 16-bit PCM WAV at the engine input rate, mono for every engine (16 kHz for `parakeet`, `whisperkit` and `external:`).
- The file holds the samples after the resampler. It includes the silence that aligns the channel to the session start and the silence that fills the gap of a device switch. Sample 0 is the session start, so `escuta --input DIR/mic.wav` gives the same `audio.start` and `audio.end` as the live run. Use it to try another engine or other engine options on the same audio.
- Escuta writes the WAV header after each buffer, so the file is valid after Ctrl-C, after the end of the input, after an error, and after a crash.
- Escuta never overwrites a file. If `DIR/mic.wav` (or another file of the run) exists, the run stops at once with an error that names the file.
- If the engine never gets any audio (it failed to load, or the `--input` file did not open), Escuta removes the empty file. If a write fails (for example, the disk is full), Escuta prints one line on stderr, stops the recording, and continues the transcription.
- Escuta writes nothing about the recording to stdout. The TTY banner names the files. Without a TTY, one line on stderr names them.

### Bidirectional translation

With `--engine apple`, `--src` and `--dst` accept comma-separated locale lists, position-paired. Each `--src` entry runs its own `SpeechTranscriber` in parallel, and the matching `--dst` entry is the translation target for that source.

```console
$ escuta --engine apple --src en-US,ja-JP --dst ja-JP,en-US
```

The command above turns Escuta into a single bidirectional interpreter. English speech becomes Japanese output, and Japanese speech becomes English output, all from one process.

For each utterance, Escuta listens with every `--src` transcriber in parallel, waits up to 300 ms after the first finalized candidate so slower locales can contribute, and emits the candidate with the highest `src.confidence.mean`. Its translation is routed to the position-paired `--dst`. `seq` is assigned at decision time, so the renderer's strict source-order guarantee still holds. A late candidate that overlaps an already-emitted utterance is dropped so the same utterance is never doubled.

A same-language pair such as `--dst ja-JP,ja-JP` short-circuits the Translation framework (which rejects same-language pairs as unsupported) and passes the source text through as `dst.text`. The TTY view skips the redundant translation line in that case, while JSONL keeps `dst` present so consumers see a stable schema.

The single-locale form (`--src en-US --dst ja-JP`) takes a fast path with no buffering and no timer, so its behaviour and latency match earlier releases.

```console
$ escuta --engine apple --src en-US,ja-JP --dst ja-JP,ja-JP   # English in to ja, Japanese in passthrough
$ escuta --engine apple --src en-US,ja-JP                     # transcribe-only, language auto-picked per utterance
```

Several `--src` locales are an `apple` feature. The `parakeet`, `whisperkit` and `external` engines take one `--src` locale at most.

### Transcription engines

`--engine` picks the engine that turns speech into text. Capture, translation, and output work the same with each.

| Engine | Runs | Languages | In-progress preview |
|--------|------|-----------|---------------------|
| `parakeet` (default) | NVIDIA Parakeet TDT 0.6b v3 through FluidAudio, on-device on the Neural Engine | 25 European languages, `--src` optional | No |
| `apple` | Apple's `SpeechTranscriber`, on-device | Each `--src` locale, which must be in `SpeechTranscriber.supportedLocales` | Yes |
| `whisperkit` | OpenAI Whisper through WhisperKit, on-device on the Neural Engine | About 100 languages, `--src` optional | No |
| `external:<cmd>` | Your command, one process per channel | Whatever the command handles | No |

Without `--engine`, Escuta uses `defaults.engine` from the config file (see Engine options), and `parakeet` when that is not set either. Every JSONL line names its engine in `engine`.

#### Choosing an engine

- **`parakeet`**, the default, for English and the other European languages that Parakeet TDT 0.6b v3 covers. The 25 languages are Bulgarian, Croatian, Czech, Danish, Dutch, English, Estonian, Finnish, French, German, Greek, Hungarian, Italian, Latvian, Lithuanian, Maltese, Polish, Portuguese, Romanian, Slovak, Slovenian, Spanish, Swedish, Russian and Ukrainian (listed in [NVIDIA's model card](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) and in [FluidAudio's Core ML conversion](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml)). In the project's benchmark it shows a line about 0.6 s after speech ends, where `apple` takes about 1.1 s. On the project's natural-speech corpus (English and Brazilian Portuguese, with noise and Bluetooth-quality audio) its word error rate was 1.4%. It downloads its models from Hugging Face once (see Models).
- **`apple`** for Japanese, Korean, Mandarin and Cantonese, which Parakeet does not cover, and when no model should come from Hugging Face. The speech model comes from Apple, and macOS manages it. It is also the engine for several `--src` locales with the best match per line, and for the in-progress preview. `escuta --doctor` lists the locales `SpeechTranscriber` supports on your Mac.
- **`whisperkit`** for the about 100 languages Whisper covers, built in and on the Neural Engine, with the language of each line detected when `--src` is not given. The default model `small` had a word error rate of 2.8% on the project's corpus, with a line about 1.0 s after speech ends at the median. `--engine-option model=large-v3-v20240930_turbo_632MB` brought it to 2.0% (1.9% for the larger `large-v3-v20240930_turbo`) at about 1.25 s ([docs/bench/whisperkit.md](docs/bench/whisperkit.md)). It downloads the chosen model into the Hugging Face Hub cache once (see Models).
- **`external:<cmd>`** for any other model, or for a language that no built-in engine covers. The command owns its model (see External engines). The example engine in `examples/engine-rs` runs Parakeet on the CPU or, with `--engine-option asr=whisper`, Whisper large-v3-turbo through whisper.cpp. Whisper covers about 100 languages and detects the language of each utterance when `--src` is not given. In the project's corpus it had a word error rate of 2.2% at about 1.0 s after speech ends ([docs/bench/whisper-vs-parakeet.md](docs/bench/whisper-vs-parakeet.md)).

`escuta --doctor` shows each engine's models under Models. It tells you if they are installed, where they are and how much disk they use. Add `--src` to see the Apple speech model of other locales, for example `escuta --doctor --src ja-JP,en-US`.

#### Parakeet

```console
$ escuta --engine parakeet                           # any of its languages, src.lang is und
$ escuta --engine parakeet --src pt-BR --dst en-US   # label as pt-BR and translate to English
$ escuta --engine parakeet --input meeting.m4a       # transcribe a file
```

`parakeet` runs NVIDIA's [Parakeet TDT 0.6b v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) through [FluidAudio](https://github.com/FluidInference/FluidAudio) and Core ML. Silero VAD cuts each channel's audio into utterances at pauses, and each utterance is transcribed whole. A line appears once its utterance ends, so the live view shows no in-progress fragment.

The model transcribes the 25 European languages it was trained on, whatever `--src` says, and it does not report which language it heard. So `--src` follows different rules than with `apple`.

- `--src` is optional and takes one locale. It becomes `src.lang` on every line. For most European languages it also narrows the decoder to that language's script, which keeps out tokens of another alphabet but does not pick between languages that share one.
- Without `--src`, `src.lang` is `und` (undetermined).
- `--dst` needs an explicit `--src`, the language to translate from. Translation uses the same on-device `TranslationSession` as `apple`.

In the project's benchmark on an Apple M3 Pro, the median time from end of speech to finalized line was 0.54 to 0.59 s for `parakeet` and 1.08 to 1.12 s for `apple` on the same generated speech. On natural speech `parakeet` took 0.61 s at the median and 0.86 s at the 90th percentile. See [docs/bench/parakeet-vs-apple.md](docs/bench/parakeet-vs-apple.md) and [docs/bench/parakeet-endpointing.md](docs/bench/parakeet-endpointing.md).

The first run downloads the models (see Models). It does not need the Speech Recognition permission.

#### WhisperKit

```console
$ escuta --engine whisperkit                                   # Whisper identifies the language of each line
$ escuta --engine whisperkit --src pt-BR --dst en-US           # transcribe Portuguese, translate to English
$ escuta --engine whisperkit --engine-option model=large-v3-v20240930_turbo_632MB   # more accurate, slower
```

`whisperkit` runs an OpenAI [Whisper](https://github.com/openai/whisper) model through Argmax's [WhisperKit](https://github.com/argmaxinc/WhisperKit) and Core ML. As with `parakeet`, Silero VAD cuts each channel's audio into utterances at pauses, and each utterance is transcribed whole, so the live view shows no in-progress fragment. The endpointing options are the same.

- `--src` is optional and takes one locale, whose language Whisper must know. Whisper transcribes in that language, and `src.lang` is the `--src` locale.
- Without `--src`, Whisper identifies the language of each utterance, and `src.lang` is that language (for example `en` or `pt`). It can change from line to line.
- `--dst` needs an explicit `--src`, the language to translate from.
- An English-only model (a `model` that ends in `.en`) accepts only an English `--src`.

The `model` option picks a folder of [argmaxinc/whisperkit-coreml](https://huggingface.co/argmaxinc/whisperkit-coreml). The choices are `tiny`, `tiny.en`, `base`, `base.en`, `small` (default), `small.en`, `medium`, `medium.en`, `large-v3`, `large-v3_947MB`, `large-v3_turbo`, `large-v3_turbo_954MB`, `large-v3-v20240930`, `large-v3-v20240930_547MB`, `large-v3-v20240930_626MB`, `large-v3-v20240930_turbo` and `large-v3-v20240930_turbo_632MB`. `large-v3-v20240930` is OpenAI's large-v3 turbo, and a size suffix marks a compressed variant.

In the project's benchmark on an Apple M3 Pro, the median time from end of speech to finalized line was 0.99 s with `small` (WER 2.8%) and 1.25 s with `large-v3-v20240930_turbo_632MB` (WER 2.0%), against 0.65 s for `parakeet` (WER 1.4%) on the same speech. See [docs/bench/whisperkit.md](docs/bench/whisperkit.md).

The first run downloads the model (see Models). It does not need the Speech Recognition permission.

#### Engine options

An engine can take options. Set one for a run with `--engine-option key=value` (repeatable, the last value of a key wins), or for every run in the config file. `escuta --doctor` lists each engine's options with the value in effect and where it came from.

The config file is `$ESCUTA_CONFIG` when set, otherwise `$XDG_CONFIG_HOME/escuta/config.json`, and `~/.config/escuta/config.json` without either. A missing file is fine, and Escuta never creates it.

```json
{
  "defaults": {"engine": "parakeet"},
  "engines": {
    "parakeet": {"min-silence": 0.4}
  }
}
```

`defaults.engine` takes any `--engine` value, `external:<cmd>` included, and applies when `--engine` is not given. An option value comes from the engine's built-in default, then the config file, then `--engine-option`, and each later layer wins. An unknown engine or key, or a value of the wrong type or out of range, stops the run with an error that lists the valid options.

`apple` has no options. The `parakeet` options tune where utterances are cut. `whisperkit` takes the same options, with `max-utterance` up to 29, plus `model` (see WhisperKit). Times are in seconds.

| Key | Default | Range | Meaning |
|-----|---------|-------|---------|
| `min-silence` | 0.5 | 0.032 to 5 | Pause that ends an utterance while its speech is shorter than `silence-decay-start` |
| `min-silence-floor` | 0.15 | 0.032 to 5 | Pause that ends an utterance once its speech reaches `silence-decay-end` |
| `silence-decay-start` | 2 | 0 to 14 | Speech after which the required pause starts to shrink |
| `silence-decay-end` | 6 | 0 to 14 | Speech at which the required pause reaches `min-silence-floor`, shrinking linearly from `silence-decay-start` |
| `max-utterance` | 14 | 1 to 14 | Speech before an utterance is cut anyway |
| `cut-lookback` | 3 | 0 to 5 | Span before `max-utterance` searched for the best point for that cut. 0 cuts at the limit |
| `pre-roll` | 0.5 | 0 to 2 | Audio kept before the detected start of speech |
| `post-roll` | 0.1 | 0 to 1 | Audio kept after the start of the pause that ends an utterance |
| `vad-threshold` | 0.6 | 0.1 to 0.99 | Silero speech probability (not a time) that starts speech with `segmenter=silero`. A pause starts 0.15 below it. Lower hears quieter speech |
| `segmenter` | `silero` | `silero`, `energy` | What decides that a 32 ms window is speech (see Segmenters) |
| `energy-threshold` | -40 | -80 to -10 | Level in dBFS of a window that starts speech with `segmenter=energy`. A pause starts 3 dB below it |

[docs/bench/parakeet-endpointing.md](docs/bench/parakeet-endpointing.md) explains how the defaults were chosen.

`external` accepts any key and passes it to its command (see External engines). The one exception is `segmenter`, which selects utterance mode, and with it the endpointing keys above, which Escuta then reads itself.

#### Segmenters

`parakeet` and `whisperkit` cut the input into utterances before they transcribe it, and so does `external:<cmd>` in utterance mode. The `segmenter` option picks what scores each 32 ms window. The endpointing options above apply to both segmenters.

- **`silero`** (the default) uses the Silero VAD model, which tells speech from noise.
- **`energy`** compares the level of the window with `energy-threshold`. It needs no model, so Escuta does not download or load Silero. It cannot tell speech from other sound of the same level, and the right threshold depends on the input gain. On the project's corpus it cut more sentences in the middle, and the word error rate of `parakeet` went from 1.4% to 2.1% ([docs/bench/segmenters.md](docs/bench/segmenters.md)).

```console
$ escuta --engine-option segmenter=energy --engine-option energy-threshold=-45
```

Each segmenter has its own threshold option. Escuta refuses the threshold of the segmenter that the run does not use, such as `energy-threshold` with `silero`. A config file that sets `energy-threshold` must also set `"segmenter": "energy"`. With both in the file, `--engine-option segmenter=silero` still picks Silero for one run.

To find a threshold for your input, run Escuta with `ESCUTA_TRACE_LEVEL=1` and read the `rms=` values on stderr while you speak and while you are silent. The level in dBFS is 20·log10(rms), so `rms=0.01000` is -40 dBFS. Put the threshold between the two levels.

#### External engines

`--engine external:<cmd>` runs a transcriber you provide. `<cmd>` is a path (`~` is expanded) or a name looked up in `PATH`. Escuta checks that it exists and is executable before capture starts, then starts it once per channel.

```
<cmd> --channel mic|speaker|file --lang <bcp47|und> [--key value]...
```

- `--channel` is `file` with `--input`. `--lang` is the `--src` locale, or `und` without one. Each engine option, from `--engine-option key=value` or the config file's `engines.external` section, follows as `--key value`. `channel` and `lang` are reserved.
- stdin carries the audio as raw PCM, 16 kHz, mono, signed 16-bit little-endian, continuous.
- stdout carries one JSON object per line, one per finalized segment, for example `{"start":0.0,"end":2.28,"text":"Hello.","lang":"en-US","confidence":0.92}`. Only `text` is required. Times are seconds from the first sample on stdin, and Escuta maps them to the session timeline. A `confidence` from 0 to 1 becomes both `src.confidence.mean` and `min`. A line that is not such an object is skipped with a warning on stderr.
- An optional `{"ready":true}` line, once the model is loaded, tells Escuta to start its translation warm-up. An engine that never writes it still works.
- stderr is for logs. Escuta forwards each line to its own stderr as `[engine <channel>] <line>`.
- When the input ends (the end of an `--input` file, or Ctrl-C), Escuta closes stdin. The command should finalize what it holds, write its last lines, and exit 0. A non-zero exit, or any exit before Escuta closed stdin, ends the run with an error showing the exit status and the last stderr lines. A command still running when Escuta stops gets SIGTERM, then SIGKILL 2 s later.

The JSONL `engine` field is `external:<basename of cmd>`, so it does not depend on where the command is installed. The full contract is in [CLAUDE.md](CLAUDE.md#external-engine-contract).

##### Utterance mode

With `--engine-option segmenter=silero` or `segmenter=energy`, Escuta cuts the audio with that segmenter, as for `parakeet` (see Segmenters), and the command only recognizes each utterance. Escuta starts it with `--mode utterance` added. The endpointing options in the table above and `energy-threshold` then apply, and Escuta does not pass them to the command. `max-utterance` takes up to 29 s, with a default of 14 s.

- stdin carries one record per utterance. A record is a JSON header line, such as `{"start":1.5,"end":4.2,"samples":43200}`, then exactly that many samples of 16 kHz mono s16le. The times are seconds on the session timeline.
- stdout carries exactly one JSON line per utterance, in order, such as `{"text":"Hello.","start":1.6,"end":3.9}`. `lang`, `confidence`, `start` and `end` are optional. Without times, the segment gets the header's span. `{"text":""}` gives no segment.
- A missing or extra answer ends the run with an error. Escuta reports an extra answer before it sends the next utterance, so no later utterance gets the wrong text. A command that stops reading or answering but keeps running is stopped after 2 s.
- With `segmenter` in the config file, there is no `--engine-option` that turns utterance mode off. Use `ESCUTA_CONFIG` to point to another config file for a stream-mode run.

```console
$ escuta --engine external:/path/to/engine-rs/target/release/engine-rs --engine-option segmenter=silero --src en-US
```

On the project's corpus, engine-rs with Parakeet had a word error rate of 2.7% in utterance mode and 4.4% in stream mode ([docs/bench/external-utterance.md](docs/bench/external-utterance.md)).

[examples/engine-rs](examples/engine-rs) is a reference engine in Rust. It runs Parakeet TDT 0.6b v3 (int8 ONNX) on the CPU through transcribe-rs, or, with `--engine-option asr=whisper`, Whisper through whisper.cpp on the Neural Engine and the GPU. Its README covers the build and the model download.

```console
$ escuta --engine external:/path/to/engine-rs/target/release/engine-rs --src en-US
$ escuta --engine external:/path/to/engine-rs/target/release/engine-rs --engine-option asr=whisper --src pt-BR
```

### Text filter

`--text-filter <cmd>` passes every finalized segment through a command you provide, before translation and output. The command can fix words, or drop a segment. The fix reaches the translation, the JSONL, the transcript file and the summary. `<cmd>` is a path (`~` is expanded) or a name looked up in `PATH`, with no arguments. Escuta checks it before capture starts, then starts it once for the whole run.

- stdin carries one JSON object per line, one per segment, for example `{"id":0,"channel":"mic","lang":"en-US","text":"Hello.","audio":{"start":0,"end":2.28}}`. `id` counts from 0 across the channels. `audio` is absent when the segment has no span.
- stdout must carry exactly one line per stdin line, in the same order, for example `{"id":0,"text":"Hello!"}`. An empty `text` drops the segment, and `seq` stays contiguous. Flush stdout after each line, because Escuta waits for the answer before it sends the next segment of the same channel. While a channel waits for an answer, its live preview does not change, so a slow filter also freezes the live line.
- stderr is for logs. Escuta forwards each line to its own stderr as `[text-filter] <line>`.
- When the input ends (the end of an `--input` file, or Ctrl-C), Escuta closes stdin after the last segment. The command should answer the remaining lines and exit 0. A non-zero exit, an exit before Escuta closed stdin, a line that is not an answer, or a wrong `id` ends the run with an error showing the last stderr lines. A command still running when Escuta stops gets SIGTERM, then SIGKILL 2 s later. At Ctrl-C the engine and the filter share one 3 s limit to finish the last segments.
- `src.confidence` stays the engine's confidence for the words it heard.

[examples/text-filter-words](examples/text-filter-words) applies a word replacement list.

```console
$ escuta --text-filter examples/text-filter-words/fix-words
$ escuta --text-filter /bin/cat   # answers every segment unchanged
```

### Flags

| Flag | Default | Description |
|------|---------|-------------|
| `--engine` | `parakeet` | Transcription engine, `apple`, `parakeet`, `whisperkit`, or `external:<cmd>` (see Transcription engines). Without it, `defaults.engine` from the config file applies |
| `--engine-option <key=value>` | (none) | Set an option of the selected engine, such as `segmenter=energy`. Repeatable, overrides the config file (see Engine options). With `external:<cmd>`, `segmenter` selects utterance mode (see Utterance mode) |
| `--src` | system locale (`apple`), `und` (others) | Source locale(s), BCP-47. Comma-separated for auto-detect (e.g. `en-US,ja-JP`); each entry must be in `SpeechTranscriber.supportedLocales`. `parakeet`, `whisperkit` and `external` take one optional locale |
| `--dst` | (none) | Target locale(s), BCP-47. Comma-separated and position-paired with `--src` (e.g. `--src en-US,ja-JP --dst ja-JP,en-US` for bidirectional interpretation). Omit to skip translation |
| `--no-mic` | (off, mic on) | Disable microphone capture |
| `--no-speaker` | (off, speaker on) | Disable system audio capture |
| `--speaker-app <app>` | (none, whole system output) | Capture only this app's audio, with its helper processes, on the speaker channel. Takes an app name or a bundle ID. Repeatable (see Capturing one app) |
| `--select-device` | off | Interactively pick (and pin) the mic / speaker device at startup. Needs a terminal |
| `--voice-processing` | off | Apply echo cancellation on mic input |
| `--input <path>` | (none) | Transcribe an on-disk audio file instead of live mic / speaker. `-` reads raw 16 kHz mono s16le PCM from stdin (see Transcribing from a pipe). Mutually exclusive with `--no-mic` / `--no-speaker` / `--voice-processing` / `--select-device` |
| `--text-filter <cmd>` | (none) | Pass every finalized segment through `<cmd>` before translation and output. It can change or drop the text (see Text filter) |
| `--record-audio <dir>` | (none) | Save the audio each channel feeds the engine as `<dir>/mic.wav`, `<dir>/speaker.wav`, or `<dir>/file.wav` with `--input`. 16-bit PCM mono WAV at the engine input rate. Never overwrites a file (see Recording the engine input) |
| `--json` | | Force JSONL output |
| `--events <list>` | `default` | The record types of the JSONL output, comma-separated (see JSONL output) |
| `--transcript <path>` | (none; prompts at exit in TTY) | Stream the segment records as JSONL to `<path>` incrementally. Skips the interactive save prompt |
| `--summary [path]` | (none) | Generate on-device AI summary at exit using Apple Intelligence Foundation Models. Optionally save to `<path>` (Markdown) |
| `--summary-prompt <prompt>` | (none) | Custom prompt or instructions for the AI summary |
| `--doctor` | | Print full environment diagnostics and exit |

`ESCUTA_TRACE_LEVEL=1` in the environment writes the level of each channel to stderr (see Level for a meter).

`escuta --doctor` lists supported locales, installed speech models, each engine's models with their status, location and size, available translation languages, audio input devices, and the processes that have opened audio with their bundle IDs. Run it first if something behaves unexpectedly.

## Requirements

- macOS 26+
- Apple Silicon (Neural Engine)
- TCC permissions: Microphone, Speech Recognition (`apple` engine only), and Audio Recording (speaker capture is on by default; disable it with `--no-speaker`)
- `--engine parakeet` (the default): about 470 MB of disk for its models, and network access on the first run (see Models)
- `--engine whisperkit`: 140 MB to 1.5 GB of disk for the chosen Whisper model (464 MB for the default `small`), and network access on the first run (see Models)
- `--engine external:<cmd>`: whatever the command needs. With `--engine-option segmenter=silero`, also Silero VAD (about 2 MB) and network access on the first run (see Models)

### Permissions attach to Escuta, not your terminal

A bare CLI normally hands its TCC prompts to the **terminal emulator** that launched it, which means every other command you run in that terminal would then share the Microphone / Audio Recording grants. Escuta avoids that: on startup it re-execs itself as its own TCC responsible process, so the prompts and the grants attach to **Escuta** (shown as `escuta` under System Settings > Privacy & Security), not to Terminal.app / iTerm2.

> [!IMPORTANT]
> Because the released binary is ad-hoc signed, its signature changes with every release, so macOS re-prompts for permissions after each Escuta update. Granting again attaches to the same Escuta entry (it does not pile up duplicates). A stable code signature removes the re-prompt entirely; build with `ESCUTA_CODESIGN_IDENTITY` set (see Build) if you want grants to persist across rebuilds.

This relies on a private macOS API and only applies to the released / `scripts/build.sh` binary (which embeds the required usage descriptions). A plain `swift build` binary has no embedded `Info.plist`, so it falls back to the terminal's identity. If the re-exec fails for any reason, Escuta logs a notice to stderr and continues rather than refusing to start.

## Models

Escuta runs entirely on-device, so the speech and translation models for your languages must be present locally.

- **Speech model** (`--engine apple` only, per `--src`): downloaded automatically on first run. Escuta prints `Downloading speech model <locale>…` to stderr and blocks until it finishes, so the first launch takes a few extra seconds.
- **Parakeet models** (`--engine parakeet`, the default): Parakeet TDT 0.6b v3 and Silero VAD, about 470 MB, downloaded from Hugging Face on first use. Escuta prints `Downloading Silero VAD and Parakeet TDT v3…` to stderr and caches them in `~/Library/Application Support/FluidAudio/Models`. Both are pinned to fixed Hugging Face commits, so an upstream change cannot alter the transcription. A cache left by an earlier Escuta or another FluidAudio app needs one online run to be checked against those commits. Offline, that run exits with a message saying so. After it, runs make no network request. The cache is shared with other FluidAudio apps, and one that does not pin the same commits may replace the files, after which Escuta needs another online run. The first run of each new Escuta build also compiles the models for the Neural Engine, which takes about 16 s on an M3 Pro.
- **Silero VAD for external engines** (`--engine external:<cmd>` with `segmenter=silero` only): the Parakeet engine's Silero VAD file, from the same cache and at the same pinned commit. Escuta downloads it on first use and prints `Downloading Silero VAD…` to stderr. A cache from before the pin needs one online run. The command's own model is up to the command.
- **Whisper models** (`--engine whisperkit` only): the chosen Whisper model, its tokenizer from `openai/whisper-<size>`, and Silero VAD, downloaded from Hugging Face on first use. Escuta prints `Downloading Whisper <model> and Whisper tokenizer openai/whisper-<size>…` to stderr, with `Silero VAD` first when it is missing too. It keeps the Whisper model and the tokenizer in the standard Hugging Face Hub cache (`$HF_HUB_CACHE`, else `$HF_HOME/hub`, else `$XDG_CACHE_HOME/huggingface/hub`, else `~/.cache/huggingface/hub`), in the layout the `huggingface_hub` Python library uses, so other tools that ask for the same repository and commit share one copy. Every file is pinned to a fixed commit and checked against its published checksum when it is downloaded. Silero VAD is the Parakeet engine's file, in the FluidAudio cache. Once the files are cached, runs make no network request. `HF_HUB_OFFLINE=1` forbids downloads, and `HF_ENDPOINT` selects a mirror. The first run of each new Escuta build also compiles the model for the Neural Engine, which takes about 22 s for `small` and about 190 s for a large-v3 turbo model on an M3 Pro.
- **Translation model** (`--src` → `--dst`): cannot be downloaded by Escuta. macOS only installs translation languages through a system UI, so install the pair yourself via **System Settings > General > Language & Region > Translation Languages**, then re-run. If the pair is missing, Escuta exits at startup with instructions instead of failing on every line.

Run `escuta --doctor` to see which speech models are installed, whether the Parakeet models are cached and checked against their pinned commits, and which translation languages are available on this device. It only reads, so it never downloads a model.

> [!NOTE]
> Downloading a translation language in System Settings does **not** auto-download the matching speech model, and vice versa. They are separate assets.

## Troubleshooting

Run `escuta --doctor` first. It reports the macOS version, which speech models are installed, the available translation languages, and the audio input devices, and most setup problems surface there.

**Nothing is transcribed.** Check the TCC permissions. Escuta needs Microphone, Speech Recognition, and (unless `--no-speaker`) Audio Recording. If you denied any, enable them under System Settings > Privacy & Security, then restart Escuta. Also confirm the grants reached Escuta itself. The signed `scripts/build.sh`, `scripts/install.sh` and release binaries claim Escuta's own TCC identity, so the grants attach to the Escuta entry; a plain `swift build` binary has no embedded usage descriptions and runs under the launching terminal's identity instead, so its grants attach to your terminal app, which is easy to overlook. Prefer the signed binary. Finally, make sure `--src` matches the spoken language; on the first run for a locale Escuta blocks while it downloads the speech model (a `Downloading speech model <locale>…` line on stderr).

**The speaker side transcribes nothing while the mic works.** Look at the startup banner. The `speaker` line names the output device Escuta is capturing from, and Escuta only hears audio that actually plays through that device. If an app (a meeting client, for instance) is set to output to a different device than the one shown, its audio never reaches Escuta. Point the app's output at the same device, or pin the right one with `--select-device`. Restarting Escuta alone does not help when the system default never changed, because Escuta re-reads that same default on each launch.

**`--speaker-app` transcribes nothing.** Run `escuta --doctor --speaker-app <app>` while the app plays. If it says that no installed app has the name, use the bundle ID. If it lists no pid, the app plays through a process that neither carries the app's bundle ID nor is charged to the app. Look for the process with `●` in the `out` column and pass its bundle ID instead.

**A device disappears mid-session and that channel goes quiet.** An unpinned channel follows the system default and rebuilds on the new one automatically. A channel pinned with `--select-device` does not follow, so an unplugged pinned device stays silent. Re-run Escuta to pick another.

**The mic keeps re-transcribing what the speakers play.** That is acoustic feedback between the speaker and the mic. Use headphones, drop one side with `--no-mic` / `--no-speaker`, or enable `--voice-processing` (echo cancellation, at the cost of lower system volume).

**Output is JSONL when you expected the live view, or the reverse.** Escuta prints the ANSI live view only when STDOUT is a TTY and emits JSONL otherwise, so piping or redirecting switches it to JSONL. Pass `--json` to force JSONL explicitly. The startup banner and the per-channel device lines appear only in the TTY view.

**`--engine parakeet` exits saying it could not reach Hugging Face.** The Parakeet models are not cached yet, or the cache has not been checked against the pinned commits (see Models). Run `escuta --engine parakeet` once with network access. Later runs work offline.

**`--engine whisperkit` exits saying it could not reach Hugging Face.** The Whisper model is not cached yet, or the Silero VAD cache has not been checked against the pinned commit (see Models). Run `escuta --engine whisperkit` once with network access. Later runs work offline.

**`--engine external:<cmd>` with `segmenter=silero` exits saying it could not reach Hugging Face.** Silero VAD is not cached yet, or its cache has not been checked against the pinned commit (see Models). Run the same command once with network access. Later runs work offline.

**Translation is missing or shows `[translation failed]`.** A missing or unsupported `--src → --dst` model is caught at startup, where Escuta exits with install instructions rather than running. Install the pair via System Settings > General > Language & Region > Translation Languages (see Models), then re-run. A `[translation failed: <error>]` line is a different case. It is a runtime failure of that one chunk's translation, with the cause in the message, while the rest of the session keeps going. Transcription itself works without `--dst`.

## Build

```console
$ swift build                 # debug build
$ ./scripts/build.sh          # release + embed Info.plist + ad-hoc codesign
```

For a signature stable across rebuilds (so permission grants persist across Escuta updates instead of re-prompting), pass a signing identity:

```console
$ ESCUTA_CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/build.sh
```

A self-signed code-signing certificate created in Keychain Access works too; any identity with a stable designated requirement keeps the cdhash steady so macOS stops re-prompting after each build.

## License

[MIT License](LICENSE)
