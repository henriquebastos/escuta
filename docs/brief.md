# Brief: pluggable transcription engines for vo

> Escuta was named vo when this brief was written. The external engine contract below uses the current name. The other sections are records and keep the old name.

Fork of [k1LoW/vo](https://github.com/k1LoW/vo) at `ea12481` (v0.11.0). Owner: Henrique Bastos. macOS only, Apple Silicon only.

## Why

`vo` already solves the hard macOS parts: microphone through AVAudioEngine, system audio through a global Core Audio process tap, follows the default devices, re-execs so TCC grants attach to `vo`, echo cancellation, two channels (`mic`, `speaker`) as JSONL. Its one engine is Apple `SpeechTranscriber`. In a live test (2026-11-29) Apple's engine was fine on clean audio but weak on degraded audio and silent on speech outside its single locale. Henrique gets better results from Parakeet TDT 0.6b v3 (Handy, NexQ) and wants Whisper too, both on the Mac's Neural Engine.

Goal: the capture stays as it is; the engine becomes a choice.

## Target

Four built-in engines and one external example:

| `--engine` | Runtime | Notes |
|---|---|---|
| `apple` (default) | SpeechAnalyzer / SpeechTranscriber | Current code path. Keep volatile results, locale handling, `--dst` translation. |
| `parakeet` | [FluidAudio](https://github.com/FluidInference/FluidAudio) Parakeet TDT 0.6b v3, CoreML on the ANE | Multilingual (25 EU languages, incl. pt). Offline per utterance: cut with FluidAudio's Silero VAD, transcribe each utterance. The English-only EOU streaming model is a later option. |
| `whisperkit` | [WhisperKit](https://github.com/argmaxinc/WhisperKit), CoreML | Model selectable (`--model`). Multilingual with language detection. |
| `external:<cmd>` | Any binary | Contract below. Example engine in Rust with [transcribe-rs](https://github.com/cjpais/transcribe-rs), the smallest model that proves the pipe (Whisper tiny/base or Moonshine). |

Keep the output format of the current `vo` unchanged: same JSONL (`seq`, `channel`, `timestamp`, `audio.start/end`, `src.lang`, `src.text`, `src.confidence`), same TTY view, same `--transcript`. Add `engine` to each record. Confidence is optional and engine-scoped; do not fabricate it.

## External engine contract (first version)

One child process per channel, spawned by Escuta with the command from `--engine external:<cmd>` plus `--channel mic|speaker|file` (`file` in `--input` mode) and `--lang <bcp47>` (`und` without `--src`). `<cmd>` is an executable path (`~` expanded) or a name looked up in `PATH`, checked before capture starts. Each `--engine-option key=value`, and each key of the config file's `engines.external` section, follows as `--key value`, config keys first in key order, then CLI keys.

- stdin: raw PCM, 16 kHz, mono, little-endian Int16, continuous. Escuta converts with AVAudioConverter.
- stdout: one JSON object per line, finalized segments only: `{"start": s, "end": s, "text": "...", "lang": "pt-BR", "confidence": 0.0-1.0}` (`lang` and `confidence` optional). Times are seconds from the first sample written.
- The engine may print `{"ready":true}` once its model is loaded, an optional and backward compatible handshake. Escuta starts its translation warm-up then. An engine that never prints it still works.
- stderr: logs. Escuta forwards each line to its own stderr as `[engine <channel>] <line>`, never to stdout.
- Exit non-zero on fatal error; Escuta ends that channel with an error naming the status and the last stderr lines, which ends the run. An exit before Escuta closed stdin is reported the same way, even with status 0.
- Escuta closes stdin at the end of an `--input` file and reads stdout to the end. On Ctrl-C it sends SIGTERM to each child's process group and SIGKILL after 2 s.

Escuta skips a stdout line that is not a JSON object with a string `text`, with one warning on stderr. It takes `lang` only when the engine reports it, normalized to BCP-47, and a `confidence` scalar becomes both `src.confidence.mean` and `.min`. Missing times omit `audio`. The JSONL `engine` field is `external:<basename of cmd>`.

### Utterance mode

`--engine-option segmenter=silero` selects utterance mode. Escuta then cuts the input with its own segmenter and the command only recognizes. Without `segmenter`, the command is a stream engine as above, so the change is backward compatible.

- Options. `segmenter` is reserved and never passed on. With it, the endpointing keys (`min-silence`, `max-utterance` and the others of the built-in engines) are also Escuta's. Escuta checks their ranges and does not pass them on. `max-utterance` takes 1 to 29 s, default 14. `mode` is reserved, because Escuta sets it. Without `segmenter`, every key passes through as before.
- The command line is `<cmd> --channel C --lang L --mode utterance [--key value]...`.
- On stdin, each utterance is one JSON header line `{"start":S,"end":E,"samples":N}`, then exactly N samples of 16 kHz mono s16le (2N bytes). S and E are seconds on the input timeline, as `audio.start` and `audio.end`. stdin closes at the end of the input and on the drain.
- On stdout, `{"ready":true}` stays optional. Then comes exactly one JSON line per utterance, in order. Each line is `{"text":...}`, with optional `lang`, `confidence`, `start` and `end` (absolute seconds on the same timeline). Without `start` and `end`, Escuta uses the header's span. An empty text gives no segment. A line that is not such an object is that utterance's answer, with no segment and one warning.
- Escuta may send the next utterance before the answer to the previous one comes. A missing or extra answer is an error that names the exit status or the answer count, and the last stderr lines. A command that stops reading or answering but keeps running is stopped after 2 s.

Keep it this simple until a second external engine needs more.

## Quality and latency requirements

- End of speech to finalized line: under 1 s for `parakeet` on an M-series Mac for a 5 s utterance. Measure and report per engine (`--doctor` or a `--bench <wav>` flag).
- Do not drop the first utterance after start. Warm the model before opening the audio.
- Language: `parakeet` and `whisperkit` detect language per utterance; `--src` becomes a hint for them, a requirement only for `apple`.
- Keep the TCC-free unit tests green; add tests for the external protocol (framing, EOF, bad JSON) with a fake engine script.

## Lessons from the live test, now requirements

1. AirPods: when any app opens their microphone, the output falls to HFP at 16-24 kHz and the tap records that degraded signal. `--doctor` should warn when the output device is Bluetooth and its nominal rate is below 32 kHz. Recommend built-in or USB mic for input and AirPods for output only.
2. Echo: a microphone hears the speakers and both channels transcribe the same words. `--voice-processing` or muting the speaker (the tap captures pre-volume) fixes it. Document; consider a dedup of near-identical mic/speaker segments within 2 s as an option.
3. Upstream issue #59: a pinned input (`--select-device`) stays silent after a Bluetooth route change because the engine is never restarted. Fix in the fork and offer upstream.
4. The global tap (`CATapDescription(stereoGlobalTapButExcludeProcesses: [])`) captures every process. Add `--exclude-pid` so a player used for tests does not land in the `speaker` channel.

## References

- NexQ Parakeet pipeline over ONNX Runtime: `~/.cache/checkouts/github.com/naxhq/NexQ/src-tauri/src/stt/ort_streaming.rs` (VAD + offline Parakeet per utterance, int8 model at `~/Library/Application Support/com.nexq.app/models/parakeet_tdt/`).
- Handy uses `transcribe-rs` (Parakeet over `ort` on CPU, Whisper over whisper.cpp with Metal). Rust reference for the external engine.
- VoiceInk (`Beingpax/VoiceInk`) uses FluidAudio streaming and whisper.cpp in Swift; see `Transcription/FluidAudio/Streaming/`.
- Research notes behind this brief were kept in a temporary directory and are summarised here; the session that produced them lives in Henrique's Mirror vault (`ia-fronteira`).

## Consumers

The first consumer is a "silent advisor": a script tails the `--transcript` JSONL, waits for 2 s of quiet, sends the new lines to a Claude session with a negotiation system prompt, and rewrites a Markdown board. It lives outside this repository. Nothing in `vo` should know about it; the JSONL file is the whole interface.

## Order of work

1. Engine abstraction in `Pipeline.swift`: a protocol that takes the per-channel `AsyncStream<AVAudioPCMBuffer>` and yields finalized segments; move the Apple path behind it. No behaviour change; tests green.
2. `parakeet` with FluidAudio (VAD + TDT v3). Bench against `apple` on the same WAV.
3. `whisperkit`.
4. `external:` protocol, fake-engine tests, Rust example engine in `examples/engine-rs/`.
5. Fixes from the lessons list (#59, `--exclude-pid`, Bluetooth warning).
6. README and `--doctor` updates; `scripts/build.sh` keeps embedding Info.plist and signing.

Conventions: follow `CLAUDE.md` in this repository. Small commits, one concern each. Keep the upstream remote (`upstream`) and prefer changes that can go back as pull requests.
