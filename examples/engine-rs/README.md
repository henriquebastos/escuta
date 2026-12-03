# engine-rs

An example external transcription engine for Escuta, in Rust. It has two recognizers.

- `parakeet`, the default, runs NVIDIA Parakeet TDT 0.6b v3 (int8 ONNX) through [transcribe-rs](https://github.com/cjpais/transcribe-rs) 0.3.12 on ONNX Runtime's CPU execution provider. That is the same model family as Escuta's built-in `parakeet` engine, which runs a CoreML export through FluidAudio.
- `whisper` runs OpenAI Whisper through [whisper.cpp](https://github.com/ggml-org/whisper.cpp) 1.8.3 and its [whisper-rs](https://crates.io/crates/whisper-rs) 0.16 binding. On macOS the encoder runs on the Neural Engine through Core ML, and the decoder on the GPU through Metal.

## Contract

Escuta starts one process per channel. `file` is the channel of `escuta --input`.

```
engine-rs --channel mic|speaker|file --lang <bcp47> [--mode stream|utterance]
          [--asr parakeet|whisper] [--whisper-model <name>] [--model <path>]
```

The engine has two modes. Stream mode is the default, and the engine cuts the audio itself. In utterance mode, Escuta cuts the audio and the engine only recognizes it (see Utterance mode).

- stdin carries raw PCM, 16 kHz, mono, signed 16-bit little-endian, continuous.
- stdout carries one JSON object per line, finalized segments only, for example `{"start":0.0,"end":2.28,"text":"..."}`. Times are seconds from the first sample written to stdin. The contract also allows `lang` and `confidence`. Whisper writes `lang` when it detected the language (see Language). Neither recognizer writes `confidence`.
- Once the model is loaded and warmed up, the engine writes `{"ready":true}` as its first stdout line. The line is optional in the contract. Escuta uses it to start its own translation warm-up only after the engine's, and an engine that never writes it still works.
- stderr carries logs. whisper.cpp and ggml log every load step, so only their warnings and errors reach stderr.
- A fatal error exits non-zero (1). Bad usage exits 2 with a message. When stdin closes, the engine transcribes any open speech, writes its last line and exits 0.

Flags can come in any order, as `--key value` or `--key=value`. Unknown `--key value` pairs are logged to stderr and ignored. Escuta passes each `--engine-option key=value` (and each key of the config file's `engines.external` section) as `--key value`, so `asr`, `whisper-model` and `model` work as engine options.

| Option | Default | Meaning |
|---|---|---|
| `--mode` | `stream` | How stdin is framed, `stream` or `utterance`. Escuta passes `--mode utterance` itself when `--engine-option segmenter=silero` is set. |
| `--asr` | `parakeet` | The recognizer, `parakeet` or `whisper`. |
| `--whisper-model` | `large-v3-turbo-q5_0` | The Whisper model, one of `base`, `base-q5_1`, `small`, `small-q5_1`, `large-v3-turbo`, `large-v3-turbo-q8_0` and `large-v3-turbo-q5_0`. It is checked with `--asr parakeet` too, but not used, so a config file can name one and a run can still switch to Parakeet. |
| `--model` | the cache | Parakeet's model folder, or Whisper's GGML model file. See Model. |

In stream mode, segmentation is the same for both recognizers. It uses transcribe-rs's `SmoothedVad` over `EnergyVad`, with 30 ms frames, RMS threshold 0.01, 60 ms onset, 450 ms hangover, 300 ms pre-roll, and a forced cut at 14 s of speech. Each utterance is decoded whole and becomes one line. Its span comes from Parakeet's token times or Whisper's segment times, offset by the utterance start.

## Utterance mode

With `escuta --engine external:<engine-rs> --engine-option segmenter=silero`, Escuta cuts the audio with its own Silero VAD segmenter, the one of its built-in `parakeet` engine, and starts the engine with `--mode utterance`. The energy VAD then does not run.

- stdin carries one record per utterance. A record is a JSON header line, `{"start":S,"end":E,"samples":N}`, then exactly N samples of 16 kHz mono s16le (2N bytes). S and E are seconds on Escuta's input timeline.
- stdout carries exactly one JSON line per record, in order, after the optional `{"ready":true}` line. The engine recognizes each record whole with the selected `--asr`. The line is `{"start":...,"end":...,"text":"..."}`, with `lang` when Whisper detected it. Its times are absolute, on the same timeline as S and E. When the recognizer heard nothing, the line is `{"text":""}`, and Escuta writes no segment for it.
- Escuta can send the next record before the engine answers the previous one. The engine reads the records in order, so the answers stay in order.
- When stdin closes between two records, the engine exits 0. When stdin closes inside a record, or a header is not valid, the engine exits 1.

Escuta checks the endpointing options (`min-silence`, `max-utterance` and the others) and does not pass them on. Every other option passes to the engine as before. No option name of the engine collides with Escuta's. `mode` is reserved in utterance mode, because Escuta sets `--mode` itself. `docs/bench/external-utterance.md` compares the two modes on Escuta's corpus.

## Language

Parakeet v3 has no language input (transcribe-rs documents `ParakeetParams.language` as unused), so `--lang` is accepted but not used. The model transcribes its 25 European languages whatever `--lang` says.

Whisper takes the primary subtag of `--lang` as its language, so `pt-BR` decodes as `pt`. With `--lang und`, which Escuta passes when `--src` is not given, Whisper detects the language of each utterance, and each line carries it, for example `"lang":"pt"`. Escuta then labels the segment with it. Detection runs the encoder once more, so it doubles the decode time (about 1 s per utterance instead of 0.5 s with large-v3-turbo). A language Whisper does not know is logged and detected the same way.

## Build

```sh
cargo build --release   # target/release/engine-rs
cargo test              # segmentation, framing, utterance records, CLI, JSON, language and cache tests, no model or network needed
```

The build needs network once. The `ort` crate downloads a prebuilt static ONNX Runtime 1.24.2 for aarch64-apple-darwin (8.4 MB compressed, 85 MB unpacked) from `cdn.pyke.io` into `~/Library/Caches/ort.pyke.io`, and links it into the binary. `Cargo.toml` pins `ort` to 2.0.0-rc.12, because transcribe-rs 0.3.12 does not compile against later release candidates. whisper-rs builds whisper.cpp from source with CMake, so `cmake` must be installed (`brew install cmake`). That adds about 40 s to a clean build on an M3 Pro.

## Model

```sh
cargo run --release -- --fetch-model                                    # Parakeet
cargo run --release -- --fetch-model --asr whisper                      # Whisper large-v3-turbo-q5_0
cargo run --release -- --fetch-model --asr whisper --whisper-model small-q5_1
```

`--fetch-model` downloads the chosen model at a fixed revision into the Hugging Face Hub cache, checks the SHA-256 of each file, and prints the path a run uses on stdout. Progress goes to stderr.

- Parakeet is `encoder-model.int8.onnx`, `decoder_joint-model.int8.onnx`, `nemo128.onnx` and `vocab.txt` (about 670 MB) from [istupakov/parakeet-tdt-0.6b-v3-onnx](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx). The printed path is the snapshot folder. The model is NVIDIA's [parakeet-tdt-0.6b-v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), licensed CC-BY-4.0, so redistributing it requires attribution to NVIDIA.
- Whisper is one GGML file and the zipped Core ML encoder of its size from [ggerganov/whisper.cpp](https://huggingface.co/ggerganov/whisper.cpp). The printed path is the model file. The default large-v3-turbo-q5_0 is 574 MB, and its encoder is 1.17 GB zipped and 1.2 GB unpacked. The encoder is unpacked into the snapshot folder next to the model file, where whisper.cpp looks for it (`ggml-large-v3-turbo-encoder.mlmodelc` for every large-v3-turbo variant), and the archive is then deleted. Then `--fetch-model` loads the model once, because Core ML compiles the encoder for the Neural Engine on the first load by each binary (40 s to 2 min for large-v3-turbo on an M3 Pro) and caches the result, so the first run starts in about a second. The models are OpenAI's, licensed MIT.

The cache is `$HF_HUB_CACHE`, else `$HF_HOME/hub`, else `$XDG_CACHE_HOME/huggingface/hub`, else `~/.cache/huggingface/hub`, the order of the Python `huggingface_hub` library, and the files land in its standard layout (`blobs/`, `snapshots/<revision>/`, `refs/`) through the [hf-hub](https://crates.io/crates/hf-hub) crate. So every checkout shares one copy, and any other tool that asks for the same repository and revision reuses it. `--fetch-model` on a complete cache checks the files again (about 0.3 s for Parakeet) and downloads nothing. A file whose checksum does not match is downloaded again. An unpacked encoder folder counts as complete, because it appears only by a rename after its checked archive was unpacked.

The engine looks for the model in `--model <path>`, then in `$ENGINE_RS_MODEL` (Parakeet) or `$ENGINE_RS_WHISPER_MODEL` (Whisper), then in the cached snapshot of the pinned revision. A run never downloads, so with the model cached it makes no network request. A missing model is a fatal error that names the `--fetch-model` command to run, because Escuta starts the mic and speaker engines together, and a large download inside each would race for the same files and hold both channels for minutes. A run checks only that the files are present. Hashing them would add about 0.3 s per channel for Parakeet. A Whisper model without its Core ML encoder still runs, with the encoder on the GPU, and the engine logs that.

## Try it

```sh
say -v Samantha -o /tmp/x.wav --data-format=LEI16@16000 \
  "The meeting starts at nine tomorrow morning. [[slnc 1500]] Please bring the quarterly report and your laptop. [[slnc 1500]] We will finish before lunch if everyone is on time."
ffmpeg -v error -i /tmp/x.wav -f s16le -ac 1 -ar 16000 - | cargo run --release -- --channel mic --lang en-US
```

Expected stdout, from a run on an M3 Pro:

```
{"ready":true}
{"start":0.0,"end":2.28,"text":"The meeting starts at 9 tomorrow morning."}
{"start":3.6,"end":6.52,"text":"Please bring the quarterly report and your laptop."}
{"start":7.8,"end":10.64,"text":"We will finish before lunch if everyone is on time."}
```

With `--asr whisper`, and with `--lang und` so Whisper detects the language:

```sh
ffmpeg -v error -i /tmp/x.wav -f s16le -ac 1 -ar 16000 - | cargo run --release -- --channel mic --lang und --asr whisper
```

```
{"ready":true}
{"start":0.0,"end":2.02,"text":"The meeting starts at 9 tomorrow morning.","lang":"en"}
{"start":3.6,"end":6.1,"text":"Please bring the quarterly report and your laptop.","lang":"en"}
{"start":7.8,"end":10.64,"text":"We will finish before lunch if everyone is on time.","lang":"en"}
```

stderr gets one line per utterance with the cut reason, the VAD bounds, the silence the VAD waited for (`wait_ms`), the decode time (`asr_ms`) and their sum (`est_live_ms`), the end-of-speech-to-line latency a live stream would see. `lag_ms` measures the same from the wall clock, and is only meaningful when stdin is paced at real time starting once the model is ready. `ffmpeg -re` delivers audio ahead of real time and makes it read low. On this example, `wait_ms` is 480 for each pause, and `asr_ms` is about 110 to 130 for Parakeet, 500 for Whisper large-v3-turbo-q5_0 with `--lang en-US`, and 980 with `--lang und`.

In utterance mode, the stderr line of each record has its span, its sample count, whether the recognizer heard anything (`heard`), and the decode time (`asr_ms`). Escuta writes the cut and the silence wait in its own `ESCUTA_TRACE=1` lines.

## With Escuta

```sh
escuta --engine external:/path/to/engine-rs/target/release/engine-rs
escuta --engine external:/path/to/engine-rs/target/release/engine-rs --engine-option asr=whisper
```

Escuta adds `--channel` and `--lang` itself, and writes the engine as `external:engine-rs` in every JSONL record. To let Escuta cut the utterances with its Silero VAD, add `--engine-option segmenter=silero` (see Utterance mode). To make Whisper the default, put the options in Escuta's config file, `{"engines": {"external": {"asr": "whisper", "whisper-model": "large-v3-turbo-q5_0"}}}`. `escuta --doctor` lists them.

## Whisper on Apple Silicon

transcribe-rs 0.3.12 runs Whisper only through whisper.cpp (its `whisper-cpp` and `whisper-metal` features over whisper-rs 0.16). Its ONNX models are Canary, Cohere, GigaAM, Moonshine, Parakeet and SenseVoice, without Whisper. Its `WhisperEngine` fixes beam search at 3 and keeps the whisper.cpp state private, so the detected language cannot be read. The engine therefore calls whisper-rs directly, with greedy decoding (beam search costs 4 to 9% more per utterance here).

whisper.cpp encodes a whole 30 s window for every utterance, so the encoder sets the floor. Decode time of large-v3-turbo-q5_0 per utterance on an M3 Pro, median of three, with the language given:

| Backend | 3 s | 10 s | 14 s |
|---|---|---|---|
| CPU only | 6.9 s | | |
| Metal, no flash attention | 0.97 s | | 1.30 s |
| Metal | 0.79 s | 0.84 s | 0.91 s |
| Core ML encoder on the Neural Engine, Metal decoder | 0.49 s | 0.54 s | 0.60 s |

So the engine builds whisper.cpp with Metal and Core ML, and turns flash attention on. A shorter encoder window (`audio_ctx` 768) halved the Metal time, but large-v3-turbo then repeated a sentence and dropped words, so the engine keeps the full window. small-q5_1 takes 0.17 to 0.31 s with Core ML. `docs/bench/whisper-vs-parakeet.md` compares the recognizers on Escuta's corpus.

## Known limits

- transcribe-rs's word and segment timestamp modes drop Parakeet's stand-alone space token ("at 9" becomes "at9"), and its full text removes every space before a symbol ("reaching $3.5" becomes "reaching$3.5"). The engine asks for token timestamps and joins the raw token pieces instead, which is plain SentencePiece decoding as in FluidAudio. That is also why each utterance is one line.
- Whisper splits an utterance at its own timestamps, often inside a sentence, so the engine joins the pieces into one line too. Its segment times are coarse, and the end of a line can fall before the end of speech the VAD heard (by 0.14 and 0.2 s in Try it).
- In stream mode, the energy VAD has a fixed threshold. A noisy room can keep it in speech until the 14 s cut, and a very quiet voice can stay under it. Utterance mode uses Escuta's Silero VAD instead.
- With large-v3-turbo, `est_live_ms` is about 1 s (0.48 s of pause plus 0.5 s of decode). small-q5_1 is about 0.3 s faster at a higher error rate.
- Two channels that decode at the same time share the Neural Engine and the GPU, and each decode takes about 30% longer.
