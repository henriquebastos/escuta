# Bench of Whisper against Parakeet in engine-rs

`examples/engine-rs` runs Parakeet TDT 0.6b v3 (int8 ONNX, CPU) or Whisper (whisper.cpp, Core ML encoder and Metal decoder). This file compares them on the corpus of `parakeet-endpointing.md`, and records why the engine runs Whisper the way it does. The runs used the release build of engine-rs at commit `6ae1236` and the debug build of vo, on an Apple M3 Pro with macOS 26.6.2 (25G83), on 2026-12-01.

## Corpus

```sh
E="external:$PWD/examples/engine-rs/target/release/engine-rs"
scripts/bench-corpus.sh --label erp-parakeet --engine "$E"
scripts/bench-corpus.sh --label whisper-turbo-q5_0 --engine "$E" --engine-option asr=whisper
scripts/bench-corpus.sh --label whisper-small-q5_1 --engine "$E" --engine-option asr=whisper --engine-option whisper-model=small-q5_1
```

All three use the engine's energy VAD, so they cut the audio in the same places (70 segments each, no forced cut). Only the recognizer differs. Summed over the 11 clips, 957 reference words:

| Recognizer | WER | WER without the 3 en-henrique-standup clips (693 words) | Paced latency min / median / p90 / max (s) | `est_live_ms` median / p90 / max |
|---|---|---|---|---|
| Parakeet int8 ONNX | 4.4% | 1.6% | 0.31 / 0.74 / 1.11 / 1.52 | 641 / 798 / 1055 |
| Whisper large-v3-turbo-q5_0 | 2.2% | 1.4% | 0.56 / 0.77 / 1.23 / 1.46 | 989 / 1046 / 1110 |
| Whisper small-q5_1 | 3.3% | 2.6% | 0.30 / 0.73 / 1.08 / 1.69 | 675 / 831 / 1170 |

Paced latency is vo's `VO_TRACE_REALTIME` measure, from a segment's `audio.end` to its line. `est_live_ms` is the engine's own trace, the 480 ms the VAD waits for a pause plus the decode time, over the 108 utterances cut by a pause. It is the better measure here, because Whisper's segment end can fall before the end of speech, which makes the paced latency read high, and Parakeet's token end can fall after it.

WER per clip:

| Clip | Parakeet | large-v3-turbo-q5_0 | small-q5_1 |
|---|---|---|---|
| en-henrique-standup | 11.4% | 4.5% | 4.5% |
| pt-richard-reuniao | 1.1% | 2.2% | 1.1% |
| pt-richard-codeswitch | 3.5% | 2.4% | 9.4% |
| en-george-pauses | 1.1% | 1.1% | 2.3% |
| pt-richard-rapido | 0.0% | 0.0% | 0.9% |
| en-laura-fast | 1.3% | 0.0% | 0.0% |
| en-dialogue | 1.6% | 1.6% | 4.9% |
| pt-richard-reuniao.noisy | 2.2% | 2.2% | 1.1% |
| en-henrique-standup.noisy | 10.2% | 2.3% | 5.7% |
| pt-richard-reuniao.hfp | 2.2% | 2.2% | 2.2% |
| en-henrique-standup.hfp | 13.6% | 5.7% | 5.7% |

Most of Parakeet's errors are in `en-henrique-standup`, where the ONNX model loops on the stutter "the, uh, the" and writes "the" ten times. Without those three clips the two are close. Whisper also leaves out fillers and false starts ("you know", "the, uh, the"), which the reference keeps after normalization, so on hesitant speech its text is cleaner but not verbatim.

## Why whisper.cpp with Core ML

transcribe-rs 0.3.12 has no ONNX Whisper. It runs Whisper only through whisper.cpp (whisper-rs 0.16, whisper.cpp 1.8.3). Decode time per utterance, median of three, with the language given, clips cut from the corpus:

| Model and backend | en 3 s | en 10 s | pt 6 s | pt 14 s |
|---|---|---|---|---|
| large-v3-turbo-q5_0, CPU only | 6.94 | | | |
| large-v3-turbo-q5_0, Metal, no flash attention | 0.97 | | | 1.30 |
| large-v3-turbo-q5_0, Metal, beam search 3 | 0.82 | | | 0.99 |
| large-v3-turbo-q5_0, Metal | 0.79 | 0.84 | 0.82 | 0.91 |
| large-v3-turbo-q8_0, Metal | 0.75 | 0.81 | 0.80 | 1.13 |
| large-v3-turbo-q5_0, Metal, language detected | 1.57 | | 1.60 | |
| large-v3-turbo-q5_0, Core ML encoder, Metal decoder | 0.49 | 0.54 | 0.52 | 0.60 |
| large-v3-turbo-q8_0, Core ML encoder, Metal decoder | 0.49 | | | 0.64 |
| small-q5_1, Metal | 0.18 | 0.26 | 0.22 | 0.56 |
| small-q5_1, Core ML encoder, Metal decoder | 0.17 | 0.21 | 0.17 | 0.31 |
| base-q5_1, Metal | 0.06 | 0.10 | 0.08 | 0.24 |

Times are in seconds. whisper.cpp encodes a full 30 s window for any utterance, so the encoder sets the floor, and running it on the Neural Engine saves about 0.3 s with large-v3-turbo. With two processes decoding at the same time, as the mic and speaker channels can, the Core ML times rose to 0.70 s (10 s) and 0.84 s (14 s). A 768-frame encoder window (`audio_ctx`) brought Metal down to 0.38 to 0.49 s, but large-v3-turbo then repeated a sentence, dropped the first words of an utterance and invented a phrase, so the engine keeps the full window.

The cost of Core ML is the encoder download (1.17 GB zipped for large-v3-turbo) and a one-time compile for the Neural Engine, 40 s to 2 min per binary, which `--fetch-model` does ahead of the first run.

## Default model

large-v3-turbo-q5_0 is the default. It has the lowest WER, and its end-of-speech-to-line latency is about 1 s (median 0.99 s, p90 1.05 s), at the target. small-q5_1 is about 0.3 s faster at a higher WER, mostly on code-switching and the dialogue. Pass `--whisper-model small-q5_1` when latency matters more. The q8_0 variant decodes about as fast with Core ML and is 300 MB larger.
