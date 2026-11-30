# Bench of parakeet against apple

This is the evidence for step 2 of `docs/brief.md`. `scripts/bench.sh --cold` produced it on 2026-11-29 with the debug build at commit `3815869`. Run the script again to reproduce it. It writes its WAVs and raw outputs to `/tmp/vo-bench`, outside the repository.

## Setup

| Item | Value |
|---|---|
| Machine | MacBook Pro, Apple M3 Pro, 18 GB |
| OS | macOS 26.6.2 (25G83) |
| vo | 0.11.0, debug build (`swift build`) |
| apple | SpeechAnalyzer + SpeechTranscriber as shipped with macOS 25G83, on-device assets for en-US and pt-BR |
| parakeet | FluidAudio 0.18.5. Parakeet TDT 0.6b v3 CoreML (`FluidInference/parakeet-tdt-0.6b-v3-coreml`, FluidAudio's default int8 encoder) and Silero VAD v6.2.1 (`FluidInference/silero-vad-coreml`, `silero-vad-unified-256ms-v6.2.1`). FluidAudio fetched both from the Hugging Face `main` branch, unpinned, so these are the files as of 2026-11-29. vo now pins them to those commits (`7dd20fe6b1797d35f5e3307e8b1732d9a178edfe` and `b419383c55c110e2c9271fa6ee0ea83d03c70d96`) |
| Parakeet settings | 0.5 s minimum silence, 14 s maximum utterance, 0.5 s pre-roll, VAD threshold 0.85 (FluidAudio default) |
| en-US audio | `say -v Samantha`, 5 sentences, 1.5 s pauses, 28.0 s |
| pt-BR audio | `say -v Luciana`, 5 sentences, 1.5 s pauses, 34.3 s |

Both WAVs are 16 kHz mono Int16. The texts mix spelled-out numbers ("twenty five", "três vírgula cinco") with digits ("1999"). vo ships no text normalizer, because NemoTextProcessing is excluded. Any digits in the output therefore come from the engine itself. The last sentence of each file pauses inside the sentence, at commas and in one 350 ms gap, to show whether the VAD splits it.

## How latency is measured

File mode runs faster than real time, so its wall time says nothing about live latency. Two traces cover it.

- `VO_TRACE_REALTIME=1` feeds the file at real time. It starts when the engine is ready and paces each buffer to the moment a live capture would deliver it. For every finalized segment it traces `latency = (now − origin) − audio.end`, which is wall-clock end of speech to finalized line. The same number works for both engines. A segment finalized after the input ended is marked `eof` and left out, because end of input forced it, not end-of-speech detection.
- `VO_TRACE=1` breaks parakeet down per utterance. It traces the end of speech (the last token's end), the silence wait (input time from end of speech to the VAD cut) and the ASR wall time. Their sum is the estimated live latency, a cross-check on the paced number.

The paced number leaves out the capture path itself (device buffer and HAL delivery, a few tens of ms at most), which live mode adds on top for both engines.

## Results

Latency is end of speech to finalized line, paced at real time, as min / median / max over the segments that end-of-speech detection finalized.

| Engine | Lang | Segments | Latency (s) | Parakeet silence wait (s) | Parakeet ASR wall (s) | Parakeet estimate (s) | Whole-file wall, warm (s) |
|---|---|---|---|---|---|---|---|
| apple | en-US | 5 of 5 sentences | 1.037 / 1.118 / 1.253 | | | | 0.39 to 0.40 |
| parakeet | en-US | 5 of 5 sentences | 0.623 / 0.709 / 0.752 | 0.500 / 0.580 / 0.612 | 0.077 / 0.122 / 0.149 | 0.611 / 0.702 / 0.739 | 0.49 to 0.51 |
| apple | pt-BR | 3 for 5 sentences | 0.938 / 1.081 / 1.223 (2 segments, 1 eof left out) | | | | 0.28 |
| parakeet | pt-BR | 5 of 5 sentences | 0.645 / 0.679 / 0.760 | 0.500 / 0.512 / 0.596 | 0.131 / 0.144 / 0.160 | 0.631 / 0.669 / 0.756 | 0.51 to 0.52 |

Parakeet meets the brief's target of under 1 s for a 5 s utterance on this machine. Its utterances ran 3.4 to 6.2 s, and the worst one took 0.76 s. The paced number and the trace estimate agree within 20 ms.

Unpaced, ASR takes about 45 ms per utterance. Paced, it takes 0.08 to 0.16 s, because the Neural Engine idles between utterances. The paced figure is the one that applies live.

### Text per sentence

The text is from the first unpaced run. The times are `audio.start` to `audio.end` in seconds. Parakeet takes them from token timings, and apple from the transcriber's range.

**en-US**

| # | apple | parakeet |
|---|---|---|
| 1 | [0-4.2] Good morning, everyone, and thank you for joining the quarterly review today. | [0-4.0] Good morning everyone, and thank you for joining the quarterly review today. |
| 2 | [4.8-9.72] I was born in 1999 and I am 25 years old. | [5.532-9.372] I was born in 1999 and I am 25 years old. |
| 3 | [9.96-15.48] Our revenue grew by 12%, reaching $3.5 million. | [10.908-15.548] Our revenue grew by 12%, reaching $3.5 million. |
| 4 | [16.14-20.28] Please send the final report before Friday at 5.30. | [16.796-20.236] Please send the final report before Friday at 5 30. |
| 5 | [20.88-26.16] When the project ends, we will review the budget, the schedule, and the team. | [21.66-26.3] When the project ends, we will review the budget, the schedule, and the team. |

**pt-BR**

| # | apple | parakeet |
|---|---|---|
| 1+2 | [0-11.94] Bom dia a todos e obrigado por participarem da reunião trimestral de hoje. Eu nasci em 1999 e tenho 25 anos | |
| 1 | | [0-5.12] Bom dia a todos, e obrigado por participar da reunião ou trimestral de hoje. |
| 2 | | [6.556-11.276] Eu nasci em 1999 e tenho 25 anos. |
| 3+4 | [12.24-25.98] A nossa receita cresceu 12 por cento e chegou a 3,5 milhões de reais. Por favor envie um relatório final antes de sexta-feira às 5h30. | |
| 3 | | [12.7-18.86] A nossa receita cresceu 12% e chegou a 3,5 milhões de reais. |
| 4 | | [20.38-25.58] Por favor, envie o relatório final antes de sexta-feira às 5h30. |
| 5 | [26.16-34.252] quando o projeto terminar vamos revisar o orçamento ou cronograma e a equipe. | [26.94-32.78] Quando o projeto terminar, vamos revisar o orçamento, o cronograma e a equipe. |

### Observations

- Both engines turn spoken numbers into digits on their own ("25", "12%", "$3.5 million", "3,5 milhões", "5h30"). Parakeet writes "five thirty" as "5 30", and apple writes it as "5.30".
- In pt-BR, apple ends a segment only at every second 1.5 s pause, so two sentences share each line and the last one ran to end of file. Parakeet cut each sentence.
- Parakeet makes errors in pt-BR sentence 1 ("participar", "reunião ou trimestral"). Apple makes errors in pt-BR sentences 4 and 5 ("um relatório", "orçamento ou cronograma") and drops the punctuation and capital of sentence 5.
- No engine split the last sentence at its commas or its 350 ms pause. The `say` audio has clean, steady pauses, so the split rate on real speech is still unverified. The operator's live test will check it.

### Start-up

`prepare` is `engine.prepare()`. `ready` is the time from the start of the channel's session to the engine's `.ready`.

| Engine | Case | prepare (s) | ready (s) |
|---|---|---|---|
| apple | first run of the bench | 0.073 | 0.067 |
| apple | warm | 0.052 to 0.054 | 0.027 to 0.037 |
| parakeet | first run ever, models downloaded (13 s test file, separate run) | 56.7 | 0.007 |
| parakeet | cold, CoreML compile cache removed (`--cold`) | 16.2 | 0.007 |
| parakeet | warm | 0.186 to 0.203 | 0.006 to 0.007 |

Parakeet does all its loading and warm-up in `prepare`, before capture starts, so its `ready` is immediate. The cold case recurs whenever the CoreML compile cache does not match the binary. That happens on the first run of each new release build (16.0 s measured for the signed release binary), because the cache sits under the binary's identity in `~/Library/Caches/<identifier>/com.apple.e5rt.e5bundlecache`.

### Memory and disk

| What | Value |
|---|---|
| Model cache | `~/Library/Application Support/FluidAudio/Models`, 471 MB (470 MB Parakeet v3, 1 MB Silero VAD) |
| CoreML compile cache | about 37 MB per binary identity under `~/Library/Caches/` |
| Peak RSS, parakeet, file mode, warm | 92 to 94 MB |
| Peak RSS, parakeet, first run with download and compile | 557 MB |
| Peak RSS, parakeet, live mic + speaker, 12 s idle | 97 MB |

Each channel has its own `AsrManager` over one shared set of loaded models, the way FluidAudio's own parallel long-form path clones its manager. The second channel therefore costs almost nothing. The live figure comes from a run with no speech, so it does not include a second channel decoding at the same time. Decode buffers are a few MB, and the model weights are not duplicated.

## Baseline before the silence fix

The first run passed the 0.5 s minimum silence to FluidAudio unchanged. FluidAudio's streaming state machine starts its silence clock after the first silent 256 ms frame (`VadManager+Streaming.swift:62-72`), so it waited about 0.77 s of real silence. Commit `3815869` passes one frame less. That run used an earlier four-sentence version of the WAVs (21.8 s en-US, 27.1 s pt-BR) with the same voices.

| Engine | Lang | Latency (s) | Silence wait (s) | ASR wall (s) |
|---|---|---|---|---|
| apple | en-US | 1.019 / 1.075 / 1.258 | | |
| parakeet | en-US | 0.882 / 0.988 / 1.016 | 0.756 / 0.850 / 0.868 | 0.106 / 0.125 / 0.146 |
| apple | pt-BR | 0.940 (1 segment, 1 eof left out) | | |
| parakeet | pt-BR | 0.877 / 0.903 / 0.978 | 0.756 / 0.778 / 0.852 | 0.104 / 0.111 / 0.115 |

The text was the same as in the results above.

## min-silence sweep

`scripts/bench.sh --sweep min-silence=0.256,0.3,0.4,0.5,0.7` produced this on 2026-11-30 with the debug build at commit `7a90a36`, on the same machine and the same WAVs as above. Each row is one parakeet run paced at real time (`VO_TRACE_REALTIME=1`) with `--engine-option min-silence=<value>` and no other option changed. Latency is end of speech to finalized line, as above. The silence wait is the median over the utterances cut by silence.

| min-silence (s) | Lang | Segments | Split | Latency min / median / max (s) | Silence wait median (s) |
|---|---|---|---|---|---|
| 0.256 | en-US | 5 | no | 0.316 / 0.422 / 0.465 | 0.324 |
| 0.3 | en-US | 5 | no | 0.573 / 0.674 / 0.723 | 0.580 |
| 0.4 | en-US | 5 | no | 0.578 / 0.674 / 0.730 | 0.580 |
| 0.5 | en-US | 5 | no | 0.566 / 0.681 / 0.714 | 0.580 |
| 0.7 | en-US | 5 | no | 0.865 / 0.962 / 0.984 | 0.836 |
| 0.256 | pt-BR | 5 | no | 0.362 / 0.398 / 0.439 | 0.256 |
| 0.3 | pt-BR | 5 | no | 0.616 / 0.646 / 0.690 | 0.512 |
| 0.4 | pt-BR | 5 | no | 0.601 / 0.628 / 0.714 | 0.512 |
| 0.5 | pt-BR | 5 | no | 0.648 / 0.676 / 0.768 | 0.512 |
| 0.7 | pt-BR | 5 | no | 0.899 / 0.940 / 1.003 | 0.768 |

### Observations

- The VAD decides once per 256 ms frame, so `min-silence` takes effect in whole frames. FluidAudio starts the silence clock at the end of the first silent frame and checks it once per frame after that, so a value of `x` seconds cuts after `ceil(x / 0.256)` silent frames. Every value from just above 0.256 up to 0.512 cuts after two frames. That is why 0.3, 0.4 and 0.5 cut every utterance at the same sample, and their latencies differ only by ASR wall-time noise. 0.7 needs three frames and adds about 0.26 s.
- 0.256, a single silent frame, is the only value below the default that changes anything. It cut 0.26 s earlier on every utterance, gave a median latency of about 0.4 s, and finalized the same text with the same `audio` spans as 0.5. It did not split the last sentence at its commas or its 350 ms pause.
- No value split a sentence or merged two. The `say` audio has clean, steady pauses, so this says little about natural speech, which can pause inside a sentence for longer than one frame. A single-frame setting would split there.
- The default stays at 0.5 s. 0.256 is the faster candidate on this audio, but changing the default needs evidence of its split rate on real speech, which the operator's live test will give.
