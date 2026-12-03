# Bench of the external engine in utterance mode

`examples/engine-rs` can run in two modes. In stream mode, it cuts the PCM stream with its own energy VAD. In utterance mode (`--engine-option segmenter=silero`), vo cuts the audio with the Silero VAD segmenter of its built-in `parakeet` engine, and engine-rs recognizes each utterance whole. This file compares the two modes with vo's built-in `parakeet` engine on the corpus of `parakeet-endpointing.md`.

The runs used the debug build of vo and the release build of engine-rs at commit `726f83d`, with the Parakeet recognizer of engine-rs (Parakeet TDT 0.6b v3, int8 ONNX, CPU). The machine was an Apple M3 Pro with macOS 26.6.2 (25G83), on 2026-12-02.

## Commands

```sh
E="external:$PWD/examples/engine-rs/target/release/engine-rs"
scripts/bench-corpus.sh --label parakeet
scripts/bench-corpus.sh --label erp-stream --engine "$E"
scripts/bench-corpus.sh --label erp-utterance --engine "$E" --engine-option segmenter=silero
```

## Result

Summed over the 11 clips, 957 reference words:

| Config | WER | WER without the 3 en-henrique-standup clips (693 words) | Segments | Forced cuts | Paced latency min / median / p90 / max (s) |
|---|---|---|---|---|---|
| `parakeet` (built-in, Core ML) | 1.4% | 1.3% | 88 | 1 | 0.36 / 0.73 / 1.02 / 1.32 |
| engine-rs, stream mode | 4.4% | 1.6% | 70 | 0 | 0.34 / 0.80 / 1.31 / 2.54 |
| engine-rs, utterance mode | 2.7% | 1.2% | 88 | 1 | 0.53 / 0.84 / 1.11 / 1.93 |

Paced latency is vo's `VO_TRACE_REALTIME` measure, from a segment's `audio.end` to its line. In stream mode, the WER and the segments are the same as in `whisper-vs-parakeet.md`, measured a day earlier. The paced latency read higher this time (median 0.80 s against 0.74 s, maximum 2.54 s against 1.52 s), so the latency of one run has noise of that size.

End of speech to line, from the traces of the paced runs, over the utterances cut by a pause:

| Config | Utterances | Silence wait median (s) | Recognition median / p90 (s) | Estimated live latency median / p90 / max (s) |
|---|---|---|---|---|
| `parakeet` | 76 | 0.41 | 0.13 / 0.39 | 0.58 / 0.85 / 1.11 |
| engine-rs, utterance mode | 76 | 0.50 | 0.21 / 0.41 | 0.69 / 1.00 / 1.78 |
| engine-rs, stream mode | 54 | 0.48 | 0.22 / 0.63 | 0.70 / 0.94 / 1.14 |

For `parakeet` and utterance mode, the numbers come from vo's `VO_TRACE=1` utterance line (`silence_wait`, `asr`, `est_live`). In utterance mode, `asr` is the time from the write of the record to its answer line. For stream mode, they come from the engine's own stderr line (`wait_ms`, `asr_ms`, `est_live_ms`).

## Findings

1. **The cuts are vo's.** Utterance mode gives the same 88 segments and the same forced cut as `parakeet`. The segment spans differ by up to about 0.4 s, because each model gives its own token times inside the same utterance. Stream mode gives 70 segments, and its longest lines reach 14 s.
2. **The WER improves.** Utterance mode has 2.7% against 4.4% in stream mode. Without the `en-henrique-standup` clips, it has 1.2%, as good as `parakeet`. All three `en-henrique-standup` clips keep most of the difference. The ONNX model loops on the stutter "the, uh, the" and writes "the" ten times, in both modes. The built-in Core ML model does not loop.
3. **The pipe costs little.** The median decode time that engine-rs reports for the 88 records is 0.20 s, and vo measures 0.21 s from the write of a record to its answer. So the framing and the pipe add about 10 ms.
4. **The latency follows the recognizer.** Utterance mode is about 0.11 s slower than `parakeet` at the median. About 0.08 s of it is the decode on the CPU (0.21 s against 0.13 s). The rest is the silence wait, which is longer by about 0.09 s at the median. The cuts are the same, so this comes from where each model puts the end of speech in its token times. Against stream mode, the estimated latency is the same at the median. The paced maximum is lower (1.93 s against 2.54 s), but the stream mode maximum also changed between two runs (see Result).
5. **More lines end without punctuation.** The "No stop" count of the bench is 18 for utterance mode and 10 for `parakeet`. The cuts are the same, so this comes from the ONNX model.

## Limits

- Generated speech, one machine, one run per config.
- Only the Parakeet recognizer of engine-rs was measured. Whisper in utterance mode was not run.
- The first record of an unpaced run waits for the engine to load its model, so its `asr` in the unpaced trace includes the load. The paced runs start after the engine's ready line, so the numbers above do not include it.
