# engine-rs

An example external transcription engine for vo, in Rust. It runs NVIDIA Parakeet TDT 0.6b v3 (int8 ONNX) through [transcribe-rs](https://github.com/cjpais/transcribe-rs) 0.3.12 on ONNX Runtime's CPU execution provider. That is the same model family as vo's built-in `parakeet` engine, which runs a CoreML export through FluidAudio.

## Contract

vo starts one process per channel. `file` is the channel of `vo --input`.

```
engine-rs --channel mic|speaker|file --lang <bcp47> [--model <dir>]
```

- stdin carries raw PCM, 16 kHz, mono, signed 16-bit little-endian, continuous.
- stdout carries one JSON object per line, finalized segments only, for example `{"start":0.0,"end":2.28,"text":"..."}`. Times are seconds from the first sample written to stdin. The contract also allows `lang` and `confidence`, but transcribe-rs's Parakeet result has neither, so this engine never writes them.
- Once the model is loaded and warmed up, the engine writes `{"ready":true}` as its first stdout line. The line is optional in the contract. vo uses it to start its own translation warm-up only after the engine's, and an engine that never writes it still works.
- stderr carries logs.
- A fatal error exits non-zero (1). Bad usage exits 2 with a message. When stdin closes, the engine transcribes any open speech, writes its last line and exits 0.

Flags can come in any order. Unknown `--key value` pairs are logged to stderr and ignored. vo passes each `--engine-option key=value` (and each key of the config file's `engines.external` section) as `--key value`, and this engine has no options of its own yet. `--lang` is accepted but not used for decoding, because Parakeet v3 has no language input (transcribe-rs documents `ParakeetParams.language` as unused). The model transcribes its 25 European languages whatever `--lang` says.

Segmentation uses transcribe-rs's `SmoothedVad` over `EnergyVad`, with 30 ms frames, RMS threshold 0.01, 60 ms onset, 450 ms hangover, 300 ms pre-roll, and a forced cut at 14 s of speech. Each utterance is decoded whole and becomes one line. Its span comes from Parakeet's token times, offset by the utterance start.

## Build

```sh
cargo build --release   # target/release/engine-rs
cargo test              # segmentation, framing, CLI, JSON and cache path tests, no model or network needed
```

The build needs network once. The `ort` crate downloads a prebuilt static ONNX Runtime 1.24.2 for aarch64-apple-darwin (8.4 MB compressed, 85 MB unpacked) from `cdn.pyke.io` into `~/Library/Caches/ort.pyke.io`, and links it into the binary. `Cargo.toml` pins `ort` to 2.0.0-rc.12, because transcribe-rs 0.3.12 does not compile against later release candidates.

## Model

```sh
cargo run --release -- --fetch-model
```

This downloads `encoder-model.int8.onnx`, `decoder_joint-model.int8.onnx`, `nemo128.onnx` and `vocab.txt` (about 670 MB) from [istupakov/parakeet-tdt-0.6b-v3-onnx](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx) at a fixed revision into the Hugging Face Hub cache, checks their SHA-256, and prints the snapshot folder on stdout. Progress goes to stderr. The model is NVIDIA's [parakeet-tdt-0.6b-v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), licensed CC-BY-4.0, so redistributing it requires attribution to NVIDIA.

The cache is `$HF_HUB_CACHE`, else `$HF_HOME/hub`, else `$XDG_CACHE_HOME/huggingface/hub`, else `~/.cache/huggingface/hub`, the order of the Python `huggingface_hub` library, and the files land in its standard layout (`blobs/`, `snapshots/<revision>/`, `refs/`) through the [hf-hub](https://crates.io/crates/hf-hub) crate. So every checkout shares one copy, and any other tool that asks for the same repository and revision reuses it. `--fetch-model` on a complete snapshot checks the four files again (about 0.3 s on an M3 Pro) and downloads nothing. A file whose checksum does not match is downloaded again.

The engine looks for the model in `--model <dir>`, then in `$VO_ENGINE_RS_MODEL`, then in the cached snapshot of the pinned revision. A run never downloads, so with the model cached it makes no network request. A missing model is a fatal error that points to `--fetch-model`, because vo starts the mic and speaker engines together, and a 670 MB download inside each would race for the same files and hold both channels for minutes. A run checks only that the four files are present. Hashing them would add about 0.3 s per channel to a model load of about 0.5 s.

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

stderr gets one line per utterance with the cut reason, the VAD bounds, the silence the VAD waited for (`wait_ms`), the decode time (`asr_ms`) and their sum (`est_live_ms`), the end-of-speech-to-line latency a live stream would see. `lag_ms` measures the same from the wall clock, and is only meaningful when stdin is paced at real time starting once the model is ready. `ffmpeg -re` delivers audio ahead of real time and makes it read low.

## With vo

```sh
vo --engine external:/path/to/engine-rs/target/release/engine-rs
```

vo adds `--channel` and `--lang` itself, and writes the engine as `external:engine-rs` in every JSONL record.

## Known limits

- transcribe-rs's word and segment timestamp modes drop Parakeet's stand-alone space token ("at 9" becomes "at9"), and its full text removes every space before a symbol ("reaching $3.5" becomes "reaching$3.5"). The engine asks for token timestamps and joins the raw token pieces instead, which is plain SentencePiece decoding as in FluidAudio. That is also why each utterance is one line.
- The energy VAD has a fixed threshold. A noisy room can keep it in speech until the 14 s cut, and a very quiet voice can stay under it.
