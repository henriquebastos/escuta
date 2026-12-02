# Segmenters on natural speech

`scripts/bench-corpus.sh --engine-option segmenter=<kind>` produced this on 2026-12-02 with debug builds of commit `4d049d5` of the `segmenter` branch on an Apple M3 Pro, macOS 26.6.2 (25G83). The engine is `parakeet` with its default options, so only the segmenter changes. The corpus, the metrics and the endpointing are those of [parakeet-endpointing.md](parakeet-endpointing.md). The script points `VO_CONFIG` at a missing file, so a user config changes no number. The hysteresis rows of the sweep came from a temporary build of the same commit that read the hysteresis from the environment. After the merge of `main` at `17ee136`, the unpaced records of both segmenters were checked again and were equal.

`silero` is Silero VAD v6.0 over 32 ms windows, the default. `energy` is the RMS level of the same 32 ms windows against `energy-threshold` (default -40 dBFS). A pause starts 3 dB below the threshold. Both feed the same `UtteranceSegmenter`, so every endpointing option applies to both.

## Summary

Summed over the 11 clips (7 clean, 2 noisy, 2 HFP), 957 reference words after normalization. Latency is end of speech to finalized line, paced at real time, over the lines the end of the file did not force (77 for silero, 73 for energy).

| Segmenter | WER | Segments | Forced | No stop | Off-reference | Latency min / median / p90 / max (s) | Silence wait, median (s) | ASR median (s) |
|---|---|---|---|---|---|---|---|---|
| silero (default) | 1.4% | 88 | 1 | 10 | 4 | 0.27 / 0.61 / 0.86 / 1.05 | 0.41 | 0.08 |
| energy, -40 dBFS | 2.1% | 84 | 0 | 11 | 6 | 0.28 / 0.55 / 0.86 / 0.98 | 0.35 | 0.08 |

Neither run gave an empty utterance.

Energy is worse on every cut metric that counts words. It cuts more often in the middle of a sentence (No stop, Off-reference) and Parakeet then loses or changes a word at the cut. In `en-henrique-standup` it cuts "the other thing is the model download" after "is", and Parakeet writes "mmm" for the hesitation that Silero dropped. Its median latency is 0.06 s lower because the level falls at the end of the last word, before Silero's probability does, so the pause starts earlier.

Energy gets no Silero model. `prepare()` took a median of 0.21 s with energy and 0.28 s with silero over the 11 paced runs of each segmenter, and a run with energy neither checks nor downloads the Silero model.

Use energy only where the Silero model is not available, and keep silero for all other inputs. Energy lost words on 3 of the 7 clean clips (`en-henrique-standup` 0.0% to 4.5%, `pt-richard-reuniao` 1.1% to 2.2%, `en-george-pauses` 1.1% to 2.3%) and gave the same WER on the 4 others. On the noisy and HFP clips it gave the same WER on 3 of 4, but it merged sentences: `pt-richard-reuniao.noisy` has 5 segments with energy and 11 with silero. The corpus has no real close-talk recording, so energy on close-talk input is not tested. Energy cannot tell speech from noise of the same level, and its threshold depends on the input gain.

The clips are synthetic speech at a normalized level, so -40 dBFS fits their level and maybe not a live microphone. To calibrate the threshold for an input, run vo with `VO_TRACE_LEVEL=1` (any engine) or `VO_TRACE_VAD=1` and read `rms=` in speech and in pauses. The level in dBFS is 20·log10(rms), so `rms=0.01000` is -40 dBFS. Put the threshold between the two levels.

## Choice of the default threshold

The `VO_TRACE_VAD` `rms` column of the silero runs gave the level of every 32 ms window. Speech windows have a median of -19 to -25 dBFS and a 10th percentile of -33 to -38 dBFS. Windows that Silero scored as silence have a median of -42 to -46 dBFS in the noisy and Portuguese clips and down to -88 dBFS in the clean ones.

The sweep below ran without pacing (`--no-paced`), so it has no latency. The hysteresis is the distance from the threshold down to the level that starts a pause.

| Threshold (dBFS) | Hysteresis (dB) | WER | Segments | Empty | Forced | No stop | Off-reference |
|---|---|---|---|---|---|---|---|
| -50 | 6 | 1.6% | 54 | 0 | 12 | 3 | 4 |
| -45 | 3 | 1.8% | 61 | 0 | 8 | 7 | 4 |
| -45 | 6 | 1.6% | 59 | 0 | 10 | 5 | 4 |
| -45 | 10 | 1.6% | 55 | 0 | 12 | 4 | 4 |
| -42 | 3 | 1.8% | 73 | 1 | 2 | 8 | 5 |
| **-40** | **3** | **2.1%** | **84** | **0** | **0** | **11** | **6** |
| -40 | 6 | 2.1% | 76 | 0 | 2 | 10 | 5 |
| -40 | 10 | 1.9% | 68 | 0 | 8 | 8 | 4 |
| -38 | 3 | 2.1% | 92 | 0 | 0 | 12 | 6 |
| -35 | 3 | 2.1% | 100 | 0 | 0 | 12 | 8 |
| -35 | 6 | 2.1% | 96 | 0 | 0 | 12 | 8 |
| -35 | 10 | 2.1% | 87 | 0 | 2 | 11 | 6 |
| -30 | 6 | 2.4% | 108 | 0 | 0 | 13 | 10 |

A low threshold or a wide hysteresis keeps the room tone above the pause level, so no pause starts and the forced cut at `max-utterance` decides the boundaries. The WER is low there because Parakeet sees long utterances, but a forced cut costs latency on live input. A high threshold splits sentences at every quiet syllable. -40 dBFS with 3 dB is the lowest setting with no forced cut on the corpus, so it is the default. The noisy clips show the limit. Their noise floor is about -42 to -46 dBFS, near the pause level of -43 dBFS, and `pt-richard-reuniao.noisy` gets 5 segments with energy against 11 with silero.

The threshold range is -80 to -10 dBFS. The hysteresis is fixed at 3 dB. It is not an option.

## `VO_TRACE_VAD` with energy

The trace line keeps its format. `p=` is the energy score of the window, its level mapped linearly from -100 to 0 dBFS onto 0 to 1 (`energyScore` in `EnergySegmenter.swift`). So `p=0.600` is -40 dBFS, the default threshold. `rms=` is the same linear RMS as with silero. The segmenter compares the score with the score of the threshold, so the trace shows the number that decided each cut.

## Silero unchanged

With `segmenter=silero`, explicit or by default, the `--no-paced` records of all 11 clips (88 records) are equal, as JSON objects, to those of a build of `main` at `b70de30`. The `VO_TRACE=1` utterance lines are equal too, except for the wall-clock fields, and the `VO_TRACE_VAD` lines of `en-dialogue` are byte for byte equal.

## Per clip

Paced runs.

| Clip | Segmenter | WER | Segments | Max len (s) | Forced | No stop | Off-reference | Latency min / median / p90 / max (s) |
|---|---|---|---|---|---|---|---|---|
| en-henrique-standup | silero | 0.0% | 9 | 8.7 | 0 | 2 | 0 | 0.55 / 0.66 / 0.97 / 1.02 |
| en-henrique-standup | energy | 4.5% | 11 | 7.7 | 0 | 3 | 0 | 0.32 / 0.71 / 0.92 / 0.98 |
| pt-richard-reuniao | silero | 1.1% | 10 | 9.2 | 0 | 0 | 0 | 0.43 / 0.53 / 0.83 / 0.94 |
| pt-richard-reuniao | energy | 2.2% | 8 | 6.9 | 0 | 0 | 0 | 0.32 / 0.46 / 0.51 / 0.86 |
| pt-richard-codeswitch | silero | 4.7% | 4 | 7.8 | 0 | 0 | 0 | 0.35 / 0.41 / 0.48 / 0.48 |
| pt-richard-codeswitch | energy | 4.7% | 3 | 13.0 | 0 | 0 | 0 | 0.31 / 0.52 / 0.72 / 0.72 |
| en-george-pauses | silero | 1.1% | 8 | 5.4 | 0 | 2 | 0 | 0.32 / 0.60 / 0.61 / 0.75 |
| en-george-pauses | energy | 2.3% | 9 | 4.8 | 0 | 3 | 0 | 0.40 / 0.53 / 0.77 / 0.85 |
| pt-richard-rapido | silero | 0.0% | 3 | 13.8 | 1 | 0 | 2 | 0.46 / 0.54 / 0.61 / 0.61 |
| pt-richard-rapido | energy | 0.0% | 5 | 8.4 | 0 | 0 | 4 | 0.42 / 0.45 / 0.58 / 0.58 |
| en-laura-fast | silero | 0.0% | 3 | 8.7 | 0 | 0 | 2 | 0.39 / 0.49 / 0.58 / 0.58 |
| en-laura-fast | energy | 0.0% | 3 | 8.6 | 0 | 0 | 2 | 0.47 / 0.51 / 0.55 / 0.55 |
| en-dialogue | silero | 1.6% | 6 | 4.9 | 0 | 0 | 0 | 0.38 / 0.65 / 0.81 / 0.81 |
| en-dialogue | energy | 1.6% | 6 | 4.9 | 0 | 0 | 0 | 0.33 / 0.63 / 0.81 / 0.81 |
| pt-richard-reuniao.noisy | silero | 1.1% | 11 | 6.9 | 0 | 0 | 0 | 0.40 / 0.51 / 0.83 / 0.86 |
| pt-richard-reuniao.noisy | energy | 1.1% | 5 | 10.4 | 0 | 0 | 0 | 0.28 / 0.42 / 0.49 / 0.49 |
| en-henrique-standup.noisy | silero | 1.1% | 11 | 7.8 | 0 | 3 | 0 | 0.27 / 0.68 / 0.92 / 1.05 |
| en-henrique-standup.noisy | energy | 2.3% | 11 | 7.8 | 0 | 2 | 0 | 0.42 / 0.64 / 0.92 / 0.98 |
| pt-richard-reuniao.hfp | silero | 1.1% | 11 | 6.8 | 0 | 0 | 0 | 0.28 / 0.69 / 0.79 / 0.86 |
| pt-richard-reuniao.hfp | energy | 1.1% | 11 | 6.9 | 0 | 0 | 0 | 0.46 / 0.52 / 0.60 / 0.77 |
| en-henrique-standup.hfp | silero | 3.4% | 12 | 7.7 | 0 | 3 | 0 | 0.38 / 0.71 / 0.99 / 1.01 |
| en-henrique-standup.hfp | energy | 3.4% | 12 | 7.7 | 0 | 3 | 0 | 0.41 / 0.72 / 0.92 / 0.97 |

## Reproduce

```bash
./scripts/bench-corpus.sh --label silero --engine-option segmenter=silero
./scripts/bench-corpus.sh --label energy --engine-option segmenter=energy
./scripts/bench-corpus.sh --no-paced --label e-35 --engine-option segmenter=energy --engine-option energy-threshold=-35
```

The hysteresis rows came from a temporary build that read the hysteresis from the environment. That build is not in the branch.
