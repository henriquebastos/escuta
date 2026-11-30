# Parakeet endpointing on natural speech

`scripts/bench-corpus.sh` produced this on 2026-11-30 with debug builds on an Apple M3 Pro, macOS 26.6.2 (25G83). The baseline is commit `b382b6d`, before adaptive endpointing. The new build is commit `27823d7` with its default options. `scripts/bench.sh` covers the clean `say` WAVs, and its results are in `parakeet-vs-apple.md`.

## Corpus

`corpus.json` lists 7 clips of ElevenLabs `eleven_v3` speech (voices Henrique IVC, Richard Castro, George, Laura and Sarah, ids in the file), 21 to 39 s each, in en-US, en-GB and pt-BR. They hold natural pauses, fillers, fast run-on speech, code-switching and a two-speaker dialogue. Two clips also come as `.noisy` (pink noise at amplitude 0.03) and `.hfp` (8 kHz band-pass 300 to 3400 Hz, like Bluetooth HFP). The reference text is the TTS prompt.

The audio is not committed. To make it again, synthesize each `text` with `eleven_v3` and the voice in its entry, convert to 16 kHz mono s16le WAV with ffmpeg (`ffmpeg -i in.mp3 -ar 16000 -ac 1 -c:a pcm_s16le <id>.wav`), build the variants as `variants` describes, and point `VO_CORPUS` at the directory. `en-dialogue` is five turns joined with 0.35 s gaps by sox. Regenerated audio will not match these numbers exactly.

## Why the 14 s cut decided everything

FluidAudio's `VadManager` runs `silero-vad-unified-256ms-v6.2.1`, which scores eight 32 ms windows and returns their noisy-OR, `1 - prod(1 - p_i)` (the end of its `model.mil`). A 256 ms frame reads as silence only when all eight windows are silent. On `pt-richard-reuniao` the 256 ms probability stayed near 1.00 through every pause, an 832 ms pause read 0.50 for one frame, and no two frames in a row fell below the end threshold, so 0.5 s of silence was never seen. `VadManager` cannot run finer: `chunkSize` is a static 4096 (`VadManager.swift:22`) and `processChunk` pads every chunk to it (`VadManager.swift:171-182`).

The same Hugging Face repository ships `silero-vad-unified-v6.0.0`, which takes 512 samples plus 64 of context and returns one probability per 32 ms window. vo loads it through `ModelHub.loadModels` and calls Core ML directly, on the CPU, at about 0.24 ms per window. Its probabilities show the real pauses. Sentence ends in `pt-richard-reuniao` are 380 to 830 ms gaps, some split by a breath that reads 0.5 to 0.72. Hesitations are 190 to 320 ms. In the fast `pt-richard-codeswitch`, sentence ends are only 160 to 260 ms. `VO_TRACE_VAD=1` dumps these probabilities for any input.

## Metrics

`scripts/bench-corpus.py` documents each metric. In short:

- WER is over the whole clip, after lowercasing, removing punctuation, dropping fillers (en: uh, um, hmm, mm, mm-hm; pt: é, tipo, né, assim, uh, hmm, mm), mapping `pra`, `pro` and `tá` to `para`, `para o` and `está`, and turning spelled numbers into digits and `%` / `por cento` into `percent`, so `doze por cento` matches `12%`.
- Empty counts utterances the VAD opened that gave no text, the sign of a false start. The baseline build does not trace them, so its column reads 0 without measuring.
- No stop is the requested proxy, segments not ending in . ? ! that the end of the file did not close. It misses most bad cuts, because Parakeet ends a cut utterance with a period anyway ("precisa de um.").
- Off-reference is the stronger proxy, segments whose last word aligns to a reference word with no punctuation after it. Any cut in the two run-on clips counts, since their prompts have almost no punctuation.
- Latency is end of speech (`audio.end`) to finalized line, paced at real time, over segments the end of the file did not force. For a forced-cut line it hides that the first words waited up to 14 s, so the wait from utterance start to cut is given too.

## Baseline against new defaults

Summed over the 11 clips (7 clean, 2 noisy, 2 HFP), 957 reference words after normalization.

| Build | WER | Segments | Forced cuts | No stop | Off-reference | Latency p50 / p90 / max (s) | Utterance start to cut p50 / p90 / max (s) |
|---|---|---|---|---|---|---|---|
| baseline `b382b6d` | 1.6% | 46 | 7 | 7 | 4 | 0.66 / 0.93 / 1.04 | 8.3 / 14.1 / 14.2 |
| new `27823d7` | 1.4% | 88 | 1 | 10 | 4 | 0.61 / 0.86 / 1.07 | 3.7 / 7.5 / 14.0 |

Per clip, segments and forced cuts, baseline then new:

| Clip | Segments | Forced | Max len (s) | WER |
|---|---|---|---|---|
| en-henrique-standup | 5 → 9 | 0 → 0 | 10.4 → 8.7 | 1.1% → 0.0% |
| pt-richard-reuniao | 3 → 10 | 2 → 0 | 13.8 → 9.2 | 1.1% → 1.1% |
| pt-richard-codeswitch | 2 → 4 | 1 → 0 | 13.3 → 7.8 | 4.7% → 4.7% |
| en-george-pauses | 6 → 8 | 0 → 0 | 9.1 → 5.4 | 4.5% → 1.1% |
| pt-richard-rapido | 3 → 3 | 2 → 1 | 13.9 → 13.8 | 0.0% → 0.0% |
| en-laura-fast | 2 → 3 | 1 → 0 | 13.8 → 8.7 | 0.0% → 0.0% |
| en-dialogue | 4 → 6 | 0 → 0 | 11.8 → 4.9 | 1.6% → 1.6% |
| pt-richard-reuniao.noisy | 5 → 11 | 0 → 0 | 10.3 → 6.9 | 1.1% → 1.1% |
| en-henrique-standup.noisy | 6 → 11 | 0 → 0 | 10.3 → 7.8 | 1.1% → 1.1% |
| pt-richard-reuniao.hfp | 5 → 11 | 1 → 0 | 13.9 → 6.8 | 1.1% → 1.1% |
| en-henrique-standup.hfp | 5 → 12 | 0 → 0 | 10.4 → 7.7 | 1.1% → 3.4% |

On `pt-richard-reuniao` the baseline gave 0-13.76, 14-27.84 and 28.16-36.64 and cut "precisa de um. / Processo". The new build ends all 10 lines at a sentence or comma. The one forced cut left is in `pt-richard-rapido`, a run-on with no pause, and it fell at a sentence end ("outro projeto. / Então"). The HFP standup lost "you know" and split "and uh / That's it", which accounts for its 3.4%.

The clean `say` WAVs (`scripts/bench.sh --sweep vad-threshold=0.6`) still give 5 segments for 5 sentences with no split, at a paced latency of 0.35 / 0.59 / 0.73 s (en-US) and 0.44 / 0.54 / 0.61 s (pt-BR), against 0.57 / 0.68 / 0.71 s and 0.65 / 0.68 / 0.77 s before.

## How the defaults were chosen

Unpaced runs, one option changed at a time from the defaults unless the row says otherwise. The new defaults are the `d26` row.

| Config | WER | Segments | Empty | Max len (s) | Forced | No stop | Off-reference |
|---|---|---|---|---|---|---|---|
| decay 3 → 10 s, no post-roll (first version) | 2.2% | 83 | 0 | 13.8 | 3 | 10 | 3 |
| decay 3 → 10 s | 1.6% | 83 | 0 | 13.8 | 3 | 9 | 3 |
| no decay (floor 0.5) | 1.7% | 77 | 0 | 13.8 | 4 | 9 | 3 |
| decay 4 → 12 s | 1.7% | 78 | 0 | 13.8 | 4 | 9 | 3 |
| decay 2 → 8 s | 1.4% | 88 | 0 | 13.8 | 2 | 10 | 4 |
| **d26, decay 2 → 6 s** | 1.4% | 88 | 0 | 13.8 | 1 | 10 | 4 |
| d26, floor 0.1 | 1.6% | 92 | 0 | 10.0 | 0 | 11 | 5 |
| d26, floor 0.2 | 1.4% | 86 | 0 | 13.8 | 2 | 11 | 3 |
| decay 3 → 10 s, min-silence 0.4 | 1.6% | 94 | 0 | 13.8 | 3 | 16 | 3 |
| decay 3 → 10 s, min-silence 0.6 | 1.7% | 67 | 0 | 13.8 | 3 | 7 | 3 |
| d26, vad-threshold 0.55 | 1.4% | 87 | 0 | 13.8 | 1 | 8 | 4 |
| d26, vad-threshold 0.65 | 1.3% | 92 | 0 | 9.2 | 0 | 11 | 7 |
| decay 3 → 10 s, vad-threshold 0.7 | 2.5% | 88 | 2 | 13.8 | 1 | 12 | 5 |
| d26, vad-threshold 0.85 | 6.7% | 96 | 1 | 8.4 | 0 | 16 | 10 |
| d26, max-utterance 12 | 1.4% | 88 | 0 | 11.6 | 1 | 10 | 4 |
| d26, max-utterance 10 | 1.4% | 90 | 0 | 9.2 | 3 | 10 | 6 |
| d26, cut-lookback 0 | 1.4% | 88 | 0 | 13.8 | 1 | 10 | 4 |
| d26, max-utterance 8, cut-lookback 0 | 1.6% | 92 | 0 | 7.9 | 9 | 10 | 7 |
| d26, max-utterance 8, cut-lookback 3 | 1.9% | 93 | 0 | 7.8 | 10 | 10 | 8 |
| d26, post-roll 0 | 1.3% | 88 | 0 | 13.8 | 1 | 10 | 4 |
| d26, post-roll 0.2 | 1.5% | 88 | 0 | 13.8 | 1 | 10 | 4 |

One word is about 0.1% of WER, so WER differences under 0.3% are noise.

- `vad-threshold` 0.6. The 32 ms windows read HFP speech at 0.7 to 0.85, so 0.85 (FluidAudio's value for its 256 ms output) missed most of it, 45.5% WER on `en-henrique-standup.hfp` and 12.0% on `pt-richard-reuniao.hfp`, and 0.7 opened 2 empty utterances on HFP. 0.55, 0.6 and 0.65 gave 0 empty utterances on every noisy and HFP clip, and on the two noisy clips 0.6 gave 11 and 11 segments against 11 and 13 at 0.85, so the lower threshold adds no false starts on the pink-noise clips. 0.5 merged breaths into speech (73 segments). 0.6 sits in the middle of the flat range.
- `min-silence` 0.5, kept. It holds short utterances together, and it is what the brief's 1 s budget allows. 0.4 split far more often without a stop (16), and 0.6 merged.
- `silence-decay-start` 2 and `silence-decay-end` 6. Decaying earlier caught the 160 to 260 ms sentence ends of fast speech, and cut forced cuts from 4 (no decay) to 1. 2 → 8 was close, 2 → 6 cut one more forced cut.
- `min-silence-floor` 0.15. 0.1 removed the last forced cut but split more off the reference (5). 0.2 brought forced cuts back (2).
- `max-utterance` 14, kept. Lower values only add forced cuts (3 at 10 s, 9 at 8 s) once the pause decays, and every one is a guess.
- `cut-lookback` 3. It changes nothing at 14 s on this corpus, because only one forced cut is left. At 8 s it moved cuts to phrase ends ("the keynote. / And they thought I was the speaker" instead of "they thought I was. / the speaker", "outro projeto. / Então" instead of "bora marcar. / essa conversa"), though the off-reference proxy cannot see it on run-on prompts.
- `post-roll` 0.1. Closing an utterance at the decision point kept the whole required pause in it, and Parakeet dropped trailing words ("I did." in `en-dialogue`), 2.2% against 1.6% WER. Any value from 0 to 0.3 fixed it. 0.1 is FluidAudio's speech padding.
- `pre-roll` 0.5, kept.

## Negotiation recording

`/tmp/vo-negotiation/them.wav` (217 s, en and pt-BR, not in the corpus) used to open with a 13.6 s forced line ending "Base would be", followed by "Let me see". The new build cuts it at its sentence ends (0-6.88, 7.08-12.52, 12.88-19.28 "Base would be let me see, three hundred K, with a fifteen percent target bonus, and options."), gives 32 lines, no forced cut and no empty utterance. One line still ends inside a sentence at a pause ("que a matriz aprovou. / Pela taxa do dia da contratação").

## Onset after a long silence

In a live simulation (`/tmp/vo-advisor-run/sim3-full/mic.wav`, 233 s, the user's lines played from laptop speakers into a Yeti mic and separated by long silences) most lines lost their first 1 to 2 s. "What about the non compete" vanished and "I'll review the written offer and come back to you next week" became "Back to you next week." The replay corpus never showed it, because no pause in it reaches 2 s (its longest run of windows below the pause threshold is 1.66 s, in `en-henrique-standup.hfp`).

Silero v6.0 carries its recurrent state through silence, and the longer the silence the more it damps the next onset. On `keep1c.wav` (1 s of room noise, then "My current setup is a different structure…") the first speech windows score about 0.7. The same audio after 29 s of digital zeros (`pre-zero.wav`) or of room noise from the same mic (`pre-noise.wav`) scores far lower, under `vad-threshold` for most of a second. vo's Core ML calls match the official ONNX v6.0 model (onnxruntime, 64 samples of context, zero initial state), and FluidAudio's `VadManager` handles the state and context the same way, so it is the model and not vo. The ONNX v6.2.1 model damps much less after zeros, but some after noise, and there is no 32 ms Core ML model of it. With the ONNX v6.0 model, an onset after up to about 8 s of silence still crossed 0.6 within 0.1 s, though it scored lower the longer the silence, and after about 12 s it stayed under 0.6.

Mean probability of the first 16 windows (0.5 s) from the speech onset, and how many of them reach 0.6:

| File | vo before | vo after | ONNX v6.0 | ONNX v6.0, reset | ONNX v6.2.1 |
|---|---|---|---|---|---|
| keep1c | 0.67 (14) | 0.67 (14) | 0.66 (14) | 0.66 (14) | 0.87 (15) |
| pre-zero | 0.38 (0) | 0.69 (14) | 0.32 (0) | 0.69 (14) | 0.85 (15) |
| pre-noise | 0.01 (0) | 0.69 (14) | 0.02 (0) | 0.69 (14) | 0.45 (4) |

The fix resets a channel's Silero state (hidden and cell, not the 64 samples of audio context) after 62 windows in a row (about 2 s) below the pause threshold, and again every 62 windows while the silence lasts (`SileroStateReset`). Any reset interval from 0.5 to 4 s restored the onset with the ONNX model. 2 s is longer than any default pause inside an utterance, so the reset never fires mid-utterance with the default options, and short enough that the state carries about as much silence as after the longest corpus pause (1.7 s), the case the threshold was calibrated on. A reset adds no false start. 29 s of room noise peaked at 0.09 and 29 s of zeros at 0.04, both with no utterance. A lower start threshold after silence was the other option, but the onset scored 0.01 after room noise, so no threshold would have caught it.

First words, before and after:

| File | Before | After |
|---|---|---|
| keep1c | My current setup is a different structure… | unchanged |
| pre-zero | setup is a different structure… | My current setup is a different structure… |
| pre-noise | is a different structure… | My current setup is a different structure… |

On `sim3-full/mic.wav`, the 9 lines of speaker You in the script:

| Script | Before | After |
|---|---|---|
| I'd like to understand the structure first is the three hundred in dollars or reais and per year | And per year? | I'd like to understand the structure first. Is the three hundred in dollars or reais? / And per year? |
| my current setup is a different structure so the number wouldn't compare I'd rather see your full written proposal first | is a different structure… / I'd rather see your full written proposal first. | My current setup is a different structure… / I'd rather see your full written proposal first. |
| e se o dólar subir | dólares subir. | E se o dólar subir? |
| qual taxa exatamente e de que dia | Exatamente. | Qual taxa exatamente e de que via? |
| what's the strike and the fully diluted share count | And the fully diluted share count. | What's the strike and the fully diluted share count? |
| earlier you said three hundred now two fifteen which is it | Now 2.15. / Which is it? | Earlier you said three hundred, now two fifteen. Which is it? |
| what about the non compete | (nothing) | What about the non compete? |
| is the non compete paid during those twelve months | During three years. | Is the non-compete paid during those 12 months? |
| I'll review the written offer and come back to you next week | (nothing) | I'll review the written offer and come back to you next week. |

These runs used debug builds of `17fe804` (before) and `e88b7ec` (after) on 2026-11-30. On the corpus the reset never fires, and `scripts/bench-corpus.sh` gave the same text and the same `audio` spans on every clip, unpaced and paced, so WER 1.4%, 88 segments, 0 empty, 1 forced cut, 10 no stop and 4 off-reference are unchanged. Paced latency read 0.30 / 0.61 / 0.86 / 1.05 s (min / median / p90 / max) before and 0.25 / 0.60 / 0.86 / 1.05 s after, the same within run-to-run noise.

## Limits

- Generated speech, one machine, one run per config. The TTS pauses are cleaner than a meeting's, and none reaches the 2 s that resets the Silero state, so the corpus does not cover speech after a long silence. The recordings in the section above do.
- The decay trades longer phrases for more lines. With the same WER, lines are about twice as many and half as long, and a few end at a hesitation ("and uh / That's it").
- The Silero file came from the Hugging Face `main` branch, unpinned, like the rest of FluidAudio's models. vo now pins `silero-vad-coreml` to `b419383c55c110e2c9271fa6ee0ea83d03c70d96` and `parakeet-tdt-0.6b-v3-coreml` to `7dd20fe6b1797d35f5e3307e8b1732d9a178edfe`, the commits whose files these runs used.
