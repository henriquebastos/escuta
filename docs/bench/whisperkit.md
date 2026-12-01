# WhisperKit models on natural speech

`scripts/bench-corpus.sh --engine whisperkit --engine-option model=<id>` produced this on 2026-12-01 with debug builds of the `whisperkit` branch on an Apple M3 Pro, macOS 26.6.2 (25G83), WhisperKit 1.1.1, models from `argmaxinc/whisperkit-coreml` at commit `0f63a7800b00dd0226abd051b906c246e1907482`. The `parakeet` row is the same build with its default options, run in the same session. The corpus, the metrics and the endpointing are those of [parakeet-endpointing.md](parakeet-endpointing.md). Both engines cut utterances with the same Silero VAD and the same default options, and each run passes the clip's language as `--src`.

## Summary

Summed over the 11 clips (7 clean, 2 noisy, 2 HFP), 957 reference words after normalization. Latency is end of speech to finalized line, paced at real time, over the 77 lines the end of the file did not force.

| Engine and model | Size | WER | Latency min / median / p90 / max (s) | Silence wait, median (s) | ASR median / p90 (s) |
|---|---|---|---|---|---|
| parakeet | 470 MB | 1.4% | 0.24 / 0.65 / 0.98 / 1.31 | 0.41 | 0.08 / 0.24 |
| whisperkit `base` | 140 MB | 5.6% | 0.28 / 0.77 / 0.94 / 1.97 | 0.47 | 0.14 / 0.26 |
| whisperkit `small` (default) | 464 MB | 2.8% | 0.56 / 0.99 / 1.13 / 1.53 | 0.47 | 0.32 / 0.54 |
| whisperkit `large-v3-v20240930_turbo_632MB` | 616 MB | 2.0% | 0.77 / 1.25 / 1.46 / 2.19 | 0.46 | 0.59 / 0.79 |
| whisperkit `large-v3-v20240930_turbo` | 1.5 GB | 1.9% | 0.86 / 1.24 / 1.44 / 1.79 | 0.46 | 0.59 / 0.77 |

Every config gave 88 segments, no empty utterance, one forced cut (in `pt-richard-rapido`) and 4 off-reference cuts, because the segmenter decides the cuts and both engines share it. The silence wait and the ASR time come from the `VO_TRACE=1` utterance lines. The latency adds about 0.15 s to their sum for every engine, the cost of feeding the audio in real time and of the pipeline.

`small` is the default because it is the largest model whose median stays under the 1 s target. The large-v3 turbo models (OpenAI's `large-v3-v20240930`, 4 decoder layers) cut WER by a third, but their encoder takes 0.35 s per utterance whatever its length, since Whisper always encodes a 30 s window. `large-v3-v20240930_626MB` is slower still, with 0.60 s in the encoder. The quantized `_632MB` turbo matches the full one in speed and in WER.

## Per clip

| Clip | Config | WER | Segments | Empty | Max len (s) | Forced | No stop | Off-reference | Latency min / median / p90 / max (s) |
|---|---|---|---|---|---|---|---|---|---|
| en-henrique-standup | parakeet | 0.0% | 9 | 0 | 8.7 | 0 | 2 | 0 | 0.54 / 0.67 / 1.00 / 1.03 |
| en-henrique-standup | small | 3.4% | 9 | 0 | 8.8 | 0 | 1 | 0 | 0.87 / 1.00 / 1.09 / 1.09 |
| en-henrique-standup | turbo_632MB | 4.5% | 9 | 0 | 8.5 | 0 | 1 | 0 | 1.13 / 1.33 / 1.38 / 1.38 |
| pt-richard-reuniao | parakeet | 1.1% | 10 | 0 | 9.2 | 0 | 0 | 0 | 0.45 / 0.54 / 0.87 / 0.90 |
| pt-richard-reuniao | small | 1.1% | 10 | 0 | 9.1 | 0 | 2 | 0 | 0.65 / 1.00 / 1.21 / 1.26 |
| pt-richard-reuniao | turbo_632MB | 1.1% | 10 | 0 | 8.7 | 0 | 1 | 0 | 0.85 / 1.25 / 1.34 / 1.54 |
| pt-richard-codeswitch | parakeet | 4.7% | 4 | 0 | 7.8 | 0 | 0 | 0 | 0.41 / 0.41 / 0.53 / 0.53 |
| pt-richard-codeswitch | small | 9.4% | 4 | 0 | 7.7 | 0 | 0 | 0 | 1.03 / 1.04 / 1.40 / 1.40 |
| pt-richard-codeswitch | turbo_632MB | 3.5% | 4 | 0 | 7.3 | 0 | 0 | 0 | 1.19 / 1.23 / 1.67 / 1.67 |
| en-george-pauses | parakeet | 1.1% | 8 | 0 | 5.4 | 0 | 2 | 0 | 0.41 / 0.61 / 0.75 / 0.79 |
| en-george-pauses | small | 1.1% | 8 | 0 | 5.8 | 0 | 1 | 0 | 0.56 / 1.03 / 1.06 / 1.13 |
| en-george-pauses | turbo_632MB | 1.1% | 8 | 0 | 5.4 | 0 | 2 | 0 | 0.82 / 1.31 / 1.46 / 1.50 |
| pt-richard-rapido | parakeet | 0.0% | 3 | 0 | 13.8 | 1 | 0 | 2 | 0.43 / 0.47 / 0.52 / 0.52 |
| pt-richard-rapido | small | 0.9% | 3 | 0 | 13.6 | 1 | 0 | 2 | 1.12 / 1.32 / 1.53 / 1.53 |
| pt-richard-rapido | turbo_632MB | 0.0% | 3 | 0 | 13.4 | 1 | 0 | 2 | 1.35 / 1.77 / 2.19 / 2.19 |
| en-laura-fast | parakeet | 0.0% | 3 | 0 | 8.7 | 0 | 0 | 2 | 0.35 / 0.43 / 0.51 / 0.51 |
| en-laura-fast | small | 0.0% | 3 | 0 | 8.6 | 0 | 0 | 2 | 0.90 / 0.99 / 1.09 / 1.09 |
| en-laura-fast | turbo_632MB | 0.0% | 3 | 0 | 8.5 | 0 | 0 | 2 | 1.23 / 1.27 / 1.31 / 1.31 |
| en-dialogue | parakeet | 1.6% | 6 | 0 | 4.9 | 0 | 0 | 0 | 0.38 / 0.68 / 0.83 / 0.83 |
| en-dialogue | small | 4.9% | 6 | 0 | 4.8 | 0 | 0 | 0 | 0.85 / 1.08 / 1.40 / 1.40 |
| en-dialogue | turbo_632MB | 1.6% | 6 | 0 | 4.7 | 0 | 0 | 0 | 1.18 / 1.33 / 1.75 / 1.75 |
| pt-richard-reuniao.noisy | parakeet | 1.1% | 11 | 0 | 6.9 | 0 | 0 | 0 | 0.40 / 0.62 / 0.86 / 0.98 |
| pt-richard-reuniao.noisy | small | 1.1% | 11 | 0 | 7.0 | 0 | 1 | 0 | 0.77 / 0.95 / 1.05 / 1.20 |
| pt-richard-reuniao.noisy | turbo_632MB | 2.2% | 11 | 0 | 6.6 | 0 | 1 | 0 | 0.95 / 1.21 / 1.46 / 1.84 |
| en-henrique-standup.noisy | parakeet | 1.1% | 11 | 0 | 7.8 | 0 | 3 | 0 | 0.26 / 0.78 / 1.07 / 1.08 |
| en-henrique-standup.noisy | small | 4.5% | 11 | 0 | 7.9 | 0 | 1 | 0 | 0.69 / 0.86 / 1.06 / 1.10 |
| en-henrique-standup.noisy | turbo_632MB | 2.3% | 11 | 0 | 7.6 | 0 | 2 | 0 | 0.77 / 1.18 / 1.35 / 1.44 |
| pt-richard-reuniao.hfp | parakeet | 1.1% | 11 | 0 | 6.8 | 0 | 0 | 0 | 0.24 / 0.67 / 0.79 / 0.84 |
| pt-richard-reuniao.hfp | small | 1.1% | 11 | 0 | 6.9 | 0 | 0 | 0 | 0.65 / 0.88 / 1.09 / 1.18 |
| pt-richard-reuniao.hfp | turbo_632MB | 1.1% | 11 | 0 | 6.6 | 0 | 0 | 0 | 0.93 / 1.11 / 1.40 / 1.48 |
| en-henrique-standup.hfp | parakeet | 3.4% | 12 | 0 | 7.7 | 0 | 3 | 0 | 0.52 / 0.71 / 1.11 / 1.31 |
| en-henrique-standup.hfp | small | 4.5% | 12 | 0 | 7.9 | 0 | 2 | 0 | 0.67 / 0.95 / 1.05 / 1.07 |
| en-henrique-standup.hfp | turbo_632MB | 4.5% | 12 | 0 | 7.5 | 0 | 2 | 0 | 0.96 / 1.24 / 1.35 / 1.39 |

## Where the time goes

WhisperKit's own timings for `en-henrique-standup`, unpaced, one utterance at a time.

| Model | Encoder per utterance (s) | Whole decode, 1.2 s to 9.1 s of speech (s) |
|---|---|---|
| `base` | 0.016 | 0.06 to 0.16 |
| `small` | 0.055 | 0.16 to 0.38 |
| `large-v3-v20240930_turbo_632MB` | 0.35 | 0.45 to 0.65 |
| `large-v3-v20240930_626MB` | 0.60 | 0.70 to 0.95 |

Word timestamps add 0.01 to 0.03 s. The rest is the decoder, about 12 ms per token for the turbo model. With the turbo encoder on the GPU instead of the Neural Engine it took 1.3 s, and the decoder on the GPU added 0.15 to 0.45 s, so vo keeps WhisperKit's default of the Neural Engine for both.

## Start-up

Each new vo binary compiles the models for the Neural Engine on its first run (as with Parakeet). `prepare` took about 22 s for `small`, 8 s for `base` and about 190 s for either large-v3 turbo model. After that a warm `prepare` takes 1 to 2.7 s. The first run also downloads the model.

With every model cached, a run with `HF_ENDPOINT` and FluidAudio's `REGISTRY_URL` pointed at a closed port wrote the same lines, and `lsof -i` sampled every 0.5 s never showed a socket of the process.

## Caveats

- Generated speech, one machine, one run per config, as in [parakeet-endpointing.md](parakeet-endpointing.md).
- The endpointing defaults were tuned for Parakeet. Whisper's word timings end about 0.06 s earlier than Parakeet's token timings, so its silence wait reads slightly longer.
- WhisperKit 1.1.1 does not compute a no-speech probability, so a false start on noise would reach the output as whatever Whisper writes for it. The corpus has no empty utterance with either engine.
