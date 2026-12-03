# Componentization of the vo pipeline

> Escuta was named vo when this document was written. Section 7.2.7, the event contract, except its checks, uses the current names. The other sections and the checks of 7.2.7 are records and keep the old names. In them, `vo` is now `escuta`, `VO_*` is `ESCUTA_*`, `vo trace` is `escuta trace`, `vo:` is `escuta:`, `/tmp/vo-*` is `/tmp/escuta-*`, `VoError` is `AppError`, and `Sources/vo` is `Sources/App`.

Status: revision 5. Henrique approved option C on 2026-12-01, and phase 1 is implemented (section 7.1), with the dependencies resolved before anything else (section 7.1.1). Phases 2 to 4 are not started. Branch `componentization`, from `main` at `f3ce6b1`.

## 1 Summary

Henrique's question: vo is a chain of stages (capture, treatment, analysis, processing, transcription, and more), and today only one of them can change. ffmpeg seems to get its flexibility from an organization of components. Is that true, and does it apply to vo?

Short answers:

1. The intuition is correct about ffmpeg, with one correction. ffmpeg is flexible because of four things: a small set of component kinds, one data type at each boundary that carries its own time, format negotiation between neighbours, and a registry by name with a text syntax for the graph. All of it runs **in one process**. ffmpeg does not get its flexibility from pipes between processes. It uses pipes only at the edges (`-i -`, `-f s16le -`).
2. ffmpeg stops where vo starts to be hard. Its `whisper` filter keeps the VAD inside the filter as an option, and it can send text out only as frame metadata or to a file (section 3.6). The graph carries media, not text events.
3. vo already has most of the internal seams, but only for its tests. There are protocols for the engine, the translation backend and the renderer, and a replaceable capture for tests. The wiring between them is fixed in `Pipeline.runChannel`, and the user can select only the engine.
4. The most important fixed point is that VAD and segmentation are inside the `parakeet` and `whisperkit` engines. So `apple` and `external:` cannot use them, the level meter exists only for those two engines, and `examples/engine-rs` has its own energy VAD.

5. ffmpeg cannot replace vo, and it can replace only some parts at the edges. It has no capture of the system audio, no device follow, no echo cancellation and no calibrated endpointing, and its graph has no text side. Its real value for vo is file decoding and audio treatment (denoise, filters). Those are where vo would reinvent something if it wrote them itself (section 8).

Recommendation: follow the ffmpeg model. Make an in-process graph of typed components, with a fixed default chain, and open process boundaries only at the edges where a grant or a guarantee does not need to cross. Do it in phases. Phase 1 changes no behaviour (section 7).

## 2 Scope

In scope: what the stages of vo are, which of them can change, how ffmpeg (and GStreamer) organize the same problem, and a direction with phases.

Out of scope: any change in vo-dictate. Henrique decided to keep one `transcribe` stage there and to do nothing about this separation now (vo-dictate `docs/architecture.md`, 5.7 H6). This document does not reopen that decision.

## 3 What ffmpeg does

Evidence: the headers of FFmpeg 9.0.2 in `/opt/homebrew/opt/ffmpeg/include` and `man ffmpeg-filters` on this machine.

### 3.1 Component kinds

ffmpeg has a small number of kinds. Each kind has one fixed interface, and each component is one value of that interface:

| Kind | Library | Interface | Examples |
|---|---|---|---|
| Protocol | libavformat | `URLProtocol` | file, pipe, http |
| Input device | libavdevice | an input format | `avfoundation` (macOS mic and camera) |
| Demuxer, muxer | libavformat | input or output format | wav, mp4, `s16le` raw PCM |
| Decoder, encoder | libavcodec | `AVCodec` (`avcodec_send_packet`, `avcodec_receive_frame`) | pcm, aac, opus |
| Filter | libavfilter | `AVFilter` with input and output pads (`avfilter.h:215`, `inputs` at 235, `nb_inputs` at 282) | `aresample`, `afftdn`, `arnndn`, `silencedetect`, `astats`, `asplit`, `amix`, `whisper` |

A new codec or filter does not change the program that uses it. It adds one more value of a known interface.

### 3.2 One data type at each boundary, and the time travels with it

Compressed data moves as `AVPacket`, and raw data moves as `AVFrame`. An `AVFrame` carries `pts` and `time_base` (`libavutil/frame.h:568, 583`). So any filter can drop, delay, cut or merge frames, and the time stays correct downstream. No stage needs a shared clock from outside.

### 3.3 Negotiation

Each filter declares the formats it accepts. When the graph is configured (`avfilter_graph_config`, `avfilter.h:701`), ffmpeg inserts conversions where neighbours do not agree. The user does not wire the resampler by hand.

### 3.4 Registry and text syntax

Each component has a name (`avfilter_get_by_name`, `avfilter.h:468`; `avcodec_find_decoder_by_name`, `codec.h:232`). A graph is text (`avfilter_graph_parse_ptr`, `avfilter.h:784`), for example `-af "highpass=f=200,afftdn,aresample=16000"`. The CLI is a thin layer over the libraries.

### 3.5 One process

All the components run in one process and share memory. Pipes are an edge: `-i -` reads from stdin, `-f s16le -` writes raw PCM to stdout. Inside the graph, nothing is a process. This is the important correction to the intuition. The flexibility comes from the contracts, not from a process per stage.

### 3.6 Where ffmpeg stops

FFmpeg 8 added a `whisper` filter (whisper.cpp). Its manual shows two things:

1. The VAD is an option of the `whisper` filter (`vad_model`, `vad_threshold`, `vad_min_silence_duration`), not a separate filter. The cut depends on the recognizer (`queue`), so ffmpeg keeps them together.
2. The text leaves the graph as frame metadata (`lavfi.whisper.text`) or through `destination` to a file or URL. The graph has no data type for a text event.

The manual's example for live microphone transcription is one line: `ffmpeg -f pulse -i default -af 'highpass=f=200,lowpass=f=3000,whisper=...:vad_model=...' -f null -`. The audio side is flexible. The text side is not.

### 3.7 GStreamer and the stop order

GStreamer is the other well-known media framework, and it is closer to vo for live work. It has the same ideas: elements with pads, capabilities ("caps") on each pad that describe the media and are negotiated between peers, and a text syntax in `gst-launch-1.0` (`filesrc location=music.mp3 ! mpegaudioparse ! mpg123audiodec ! audioconvert ! audioresample ! pulsesink`).

It also has a typed event that flows downstream with the data: EOS. The design documentation says:

- A source typically emits EOS when it has finished sending data. The application can also send it.
- Each element forwards EOS downstream. An element can flush its queued data before it forwards EOS, and an element with several inputs can wait for EOS on all of them.
- Each sink posts an EOS message. A bin collects the EOS messages of all its sinks before it posts its own, so the application gets one EOS message when every sink is done.

`gst-launch-1.0 -e` (`--eos-on-shutdown`) sends EOS into the sources on Ctrl-C. Without it, Ctrl-C stops the pipeline at once, and the manual warns that an mp4 file is then unreadable.

This is vo's Ctrl-C drain, one to one: close the capture, let each engine finalize the speech it holds ("flush its queued data"), and wait until every channel has forwarded its last segment. In GStreamer, that guarantee belongs to the event protocol and to the bin, not to each element. In vo it belongs to `Pipeline.drain`. A component model for vo must keep it in the runner (section 5.4) and give each stage only one duty: finish what it holds when its input ends.

### 3.8 Verdict on the intuition

Correct: ffmpeg is organized as components, and that is the source of its flexibility.

To correct: the components are in-process libraries with typed boundaries. Processes and pipes are only at the edges. For transcription, ffmpeg itself keeps VAD and recognizer together and has no good place for text.

## 4 vo today

This section describes vo at `f3ce6b1`, before phase 1.

### 4.1 The stages

| # | Stage | What it does | Code | Data out | Can the user change it? |
|---|---|---|---|---|---|
| 1 | Capture | Opens the mic, the speaker process tap, or a file. Follows the default device and reopens it with a backoff. | `MicCapture`, `SpeakerCapture`, `FileSource` (`AudioSource.swift`); `RebindBox`, `reopenCapture` (`Pipeline.swift`) | `TimedBuffer`: PCM in the device format plus host time | Only which channels (`--no-mic`, `--no-speaker`, `--input`, `--select-device`) |
| 2 | Treatment | Echo cancellation, noise reduction, gain | `MicCapture` with `voiceProcessing` (AVAudioEngine) | same | On or off, mic only (`--voice-processing`) |
| 3 | Timeline and resampling | Pads silence from `sessionStart`, bridges rebind gaps, converts to the engine format | `makeResampler`, `feedSilence`, `convertBuffer` (`Pipeline.swift`) | `PCMChunk` in `engine.inputFormat()` | No. The engine selects the format |
| 4 | Buffer | Backpressure for files, no bound for live | `AudioInputBuffer` (`TranscriptionEngine.swift`) | same | No |
| 5 | Analysis | Silero probability per 32 ms window, state reset, RMS level (trace only) | `SileroVAD.swift` | probability per window | No. Only inside `parakeet` and `whisperkit` |
| 6 | Segmentation | Cuts utterances: hysteresis, decaying pause, forced cut | `UtteranceSegmenter.swift`, `Endpointing.swift` | `Utterance` | Options only (`--engine-option`), inside the two engines |
| 7 | Recognition | Text, time span, confidence | `AppleEngine`, `ParakeetRecognizer`, `WhisperRecognizer`, `ExternalEngine` | `EngineEvent` | **Yes**: `--engine` |
| 8 | Reconciliation | Selects one locale per utterance | `ChunkReconciler` (`AppleEngine.swift:315`) | `EngineEvent` | No. `apple` only |
| 9 | Sequencing | `seq`, `timestamp`, default `lang` | `forwardEngineEvents` (`Pipeline.swift`) | `RenderEvent` | No |
| 10 | Translation | One worker per language pair | `TranslationWorker`, `SessionTranslationBackend` | `.translated` | Only on or off (`--dst`). Apple Translation only |
| 11 | Ordered commit | Strict source order | `StreamRenderer` commit queue | committed pair | No |
| 12 | Sinks | TTY, JSONL on stdout, transcript file, summary | `StreamRenderer`, `SessionLog`, `Summarizer` | output | Flags only. The sinks are fields of `StreamRenderer` (`Renderer.swift:90-91`) |

Cross-cutting, owned by the run: the TCC re-exec (`Responsibility.swift`), the shared clock (`sessionStart`), the stop order and the drain (`StopRegistry`, `ChannelDrain`, `FinalizeGate`), and the `VO_TRACE` lines.

### 4.2 Seams that exist already

vo already has internal contracts that look like ffmpeg kinds:

- `TranscriptionEngine` (`TranscriptionEngine.swift`) is the recognizer kind. `inputFormat()` is a simple form of format negotiation.
- `TranslationBackend` (`TranslationWorker.swift:13`) is a text filter kind. Tests use a fake.
- `Renderer` (`Renderer.swift:47`) is a sink kind.
- `Pipeline.openCapture` (`LiveCapture`) is a source kind. Tests use a fake.
- `UtteranceSegmenter` takes its detector as a closure, so it is already independent of Silero.
- `runUtteranceSession` (`ParakeetEngine.swift:278`) is the shared VAD loop of two engines.

So the components exist. What is missing is the composition. The tests can replace four stages. The user can replace one.

### 4.3 What is fixed, with the effect

1. **The wiring.** `Pipeline.runChannel` always runs capture, resampler, engine, sequencing, translation, renderer. There is no place for a stage between them.
2. **VAD and segmentation are inside two engines.** `ParakeetEngine.transcribe` and `WhisperKitEngine.transcribe` each build a `SileroSpeechDetector` and call `runUtteranceSession` (`ParakeetEngine.swift:55-85`, `WhisperKitEngine.swift:92-121`). Effects:
   - `examples/engine-rs` has its own energy VAD with a fixed threshold, which its README lists as a limit (`examples/engine-rs/README.md:31, 125`).
   - The level line exists only with `parakeet` and `whisperkit` (`ParakeetEngine.swift:67`, `WhisperKitEngine.swift:104`). This is the request "the level with every engine" in vo-dictate `architecture.md` section 12.
3. **Treatment is one switch.** Voice processing is on or off for the mic. There is no gain, high-pass or denoise for the speaker channel, and no way to add one.
4. **The text side is fixed.** Translation is Apple Translation or nothing. There is no text filter (word fixes, a local LLM pass) between recognition and the sinks.
5. **The sinks are fields of the renderer.** `StreamRenderer` holds `SessionLog` and `Summarizer`. A new sink means a change in the renderer.
6. **No audio edges.** vo cannot read PCM from stdin (no `--input -`), and it cannot give its captured audio to another program (no capture-only output).

## 5 A model for vo

### 5.1 Component kinds

| Kind | In → out | Members today | Possible members |
|---|---|---|---|
| Source | → audio | mic, speaker, file | stdin PCM (added in phase 3, see 7.2.4) |
| Audio filter | audio → audio | voice processing (mic), resampler (implicit) | gain, high-pass, denoise, channel mix |
| Analyzer | audio → audio, plus side events | Silero probability, RMS (trace) | level for every engine |
| Segmenter | audio → utterances | Silero or energy VAD + `UtteranceSegmenter` | fixed windows, push-to-talk cut |
| Recognizer | see 5.3 | apple, parakeet, whisperkit, external | external per utterance |
| Text filter | segments → segments | `ChunkReconciler`, translation | word fixes, external JSONL filter |
| Sink | segments → output | TTY, JSONL, transcript, summary | external command |

### 5.2 Boundary types

These are vo's `AVFrame`. Each type carries its own time, as `pts` does in ffmpeg:

- **AudioFrame**: PCM, format, and the position on the session timeline. `PCMChunk` is close, but today the position is implicit (the count of samples fed). An audio filter can delay the audio (Apple's Sound Isolation reports 58 ms and 94 ms, section 8.5). So a filter must declare its latency, and the runner must subtract it, or `audio.start` moves later on one channel and the mic and speaker times no longer compare.
- **Utterance**: samples, absolute start and end, cut reason. It exists (`UtteranceSegmenter.swift:4`).
- **Segment event**: `EngineEvent` and `TranscriptSegment`. They exist.
- **Side event**: level, VAD probability, trace. Today these are stderr lines.

### 5.3 Two kinds of recognizer

This is the main design point, and ffmpeg's `whisper` filter shows it (section 3.6):

- An **utterance recognizer** takes one utterance and returns text. Parakeet and Whisper are this kind. They need a segmenter in front of them.
- A **stream recognizer** takes the continuous stream and does its own segmentation. `apple` is this kind (SpeechAnalyzer cuts and gives volatile results). `external:` is this kind today.

If the segmenter is a separate stage, then `parakeet` and `whisperkit` become utterance recognizers behind the shared segmenter, and an external command can choose a mode: stream (the current contract) or utterance (vo cuts, and the command only recognizes). A stream recognizer can still have an analyzer in front of it, so the level meter works with every engine.

### 5.4 What the runner keeps

The vo-dictate criterion (`architecture.md` 10.1) applies here as well. The runner keeps a responsibility for a grant, for live state, or for a guarantee across stages:

| Stays in the runner | Reason |
|---|---|
| The TCC re-exec and the capture devices | Grant |
| `sessionStart` and the alignment of the timelines | Guarantee: mic and speaker times can be compared |
| Device follow and reopen | Live state (Core Audio listeners) |
| The stop order and the drain (close capture, end inputs, wait, then `shutdown`) | Guarantee |
| `seq` and the ordered commit | Guarantee: JSONL never out of order |

Everything else can become a component.

## 6 Where processes fit

| Option | Description | For | Against |
|---|---|---|---|
| A: in-process graph | Stage protocols in Swift, a registry by name, a default chain. Flags select a component per kind. | One grant, one clock, the drain stays a guarantee, no copies, the tests stay as they are | A new component needs Swift and a build, except at the edges |
| B: process per stage | `vo capture \| vo segment \| engine \| vo render` | Any language for any stage | Raw PCM loses the host time. Mic and speaker are two streams, so the graph is not a line. Side events need another channel. `SIGTERM` to the process group kills the transcriber before it drains. A capture command needs its own grant unless it is the vo binary. |
| C: A plus edges (recommended) | The graph of A. Process boundaries only where a stage is a natural edge: the external recognizer (exists), stdin source, raw audio out, an external text filter, an external sink. | The flexibility of B where it is useful. The guarantees of A stay in one place. This is the ffmpeg model (section 3.5). | More design for the edge contracts |

## 7 Recommendation and phases

Recommended: option C, in phases. Each phase can stop the work, and each phase has a check that can fail.

| Phase | Content | Behaviour change | Check |
|---|---|---|---|
| 0 | This document and Henrique's decision | None | Review |
| 1 | Internal seams: a `Segmenter` stage and an `UtteranceRecognizer` protocol; `parakeet` and `whisperkit` become recognizers behind the shared segmenter; an `Analyzer` stage for the VAD probability and the level; sinks out of `StreamRenderer` behind a sink protocol | None | The full test suite, and `scripts/bench-corpus.sh` with the same WER and endpointing numbers as `main` |
| 2 | First user results from phase 1: the level line with every engine, a selectable segmenter, and an utterance mode for external engines | New options only. Defaults stay the same | New tests for each option. engine-rs runs in utterance mode on the corpus |
| 3 | Edges: `--input -` for raw PCM on stdin (so that ffmpeg decodes any format into vo, section 8.3), raw audio out, an external text filter (JSONL in, JSONL out) | New flags only | Process tests with `/bin/sh` fakes, as in `ExternalEngineTests` |
| 4 | Graph text syntax, as in `-af` | New flag | Only if two real uses need a wiring that flags cannot express |

Phase 4 is probably never necessary. The flexibility comes from phases 1 to 3.

### 7.1 Phase 1 result

What changed:

| Kind | Protocol | Members |
|---|---|---|
| Segmenter | `Segmenter`, one `ChannelSegmenter` per channel (`UtteranceEngine.swift`) | `SileroSegmenter` (`SileroVAD.swift`). `DetectorSegmenter` runs `UtteranceSegmenter` with any window detector, Silero in a run and a scripted one in tests |
| Utterance recognizer | `UtteranceRecognizer`, one `ChannelRecognizer` per channel | `ParakeetRecognizer`, `WhisperKitRecognizer` |
| Utterance engine | `UtteranceEngine`, a `TranscriptionEngine` made of one segmenter and one recognizer | `ParakeetEngine` and `WhisperKitEngine`, now presets that only pick their components |
| Analyzer | `WindowAnalyzer` (`Analysis.swift`) | `VADTraceAnalyzer`, the `VO_TRACE_VAD` line, which was inside `SileroSpeechDetector` |
| Sink | `TranscriptSink` (`Sinks.swift`) | `SessionLog`, `SummarizerSink`. `StreamRenderer` keeps the ordered commit and the terminal view, and passes each committed chunk to its sinks |
| Dependency | `Dependency` (`Dependencies.swift`), with `check()` and `fetch()` | `SileroModel`, `ParakeetModel`, `WhisperModelFolder` (the model and its tokenizer), `SpeechAsset` (`apple`), `ExternalCommand`, `TranslationModel`. A component and an engine list theirs in `dependencies` |

`apple` and `external:` stay stream engines behind `TranscriptionEngine`. The flags, the options, the config file, the stdout output and the `--doctor` output did not change. The download notice and the download errors changed (section 7.1.1).

#### 7.1.1 Dependencies first

Henrique asked that a run make sure every dependency exists before anything else. Before, each component downloaded and loaded its model in one call (`AsrModels.downloadAndLoad`, `ModelHub.loadModels`). Only the component knew when a download started, so the engine had to give the Silero segmenter its download notice and its network error.

Now the runner resolves the dependencies first (`resolveDependencies`):

1. It checks every dependency of the run: the engine's and one translation model per `--src → --dst` pair. A check only reads. A dependency the run cannot have (an unsupported locale, a translation model that only System Settings installs, a command that cannot run) fails its check, so the run stops before any download.
2. If some are missing, it prints one notice that names them, such as `Downloading Silero VAD and Parakeet TDT v3… (first run only)`, and fetches them in order. A network failure is `VoError.dependencyUnreachable`, which names the dependency.
3. Then capture opens and the components load from disk, at the same time.

What changed for the user:

- The notice text. It names the missing dependencies, and there is one notice for all of them. `whisperkit` no longer prints the cache path in it.
- The download errors. `parakeetModelsUnreachable`, `whisperKitModelsUnreachable` and `whisperKitModelsUnavailable` became `dependencyUnreachable` and `dependencyUnavailable`, with the dependency's name.
- After a download, capture now opens while the models load, as on a run with cached models. Before, it opened only after the load. The download itself is still never recorded.
- With `--dst`, the translation model is checked before capture opens and before any download. Before, it was checked during capture, after the speech models.

Limits:

- FluidAudio downloads again a cache that it finds corrupt when it loads it. That rare download happens during the load, with capture open and without the notice.
- The notice comes before the fetch. If the Hub cache already holds the blobs of a missing Whisper folder, or a FluidAudio cache only needs its revision check, the notice says "Downloading" for a fetch that downloads little or nothing.
- `--doctor` reports from the same cache inspections as the checks (`inspectCachedModel`, the Hub folder checks), but it still builds its own list of models. It does not read the engines' `dependencies`.

Decisions made while building it:

- **Components know nothing of downloads.** A component names its dependencies and loads from disk (section 7.1.1). The first version passed the download notice and the error mapping from the preset to the Silero segmenter, and the dependency kind replaced that.
- **The segmenter prepares first.** This was already the order of `whisperkit`. For `parakeet`, Silero now loads before Parakeet. The dependencies follow the same order.
- **One sample rate, checked.** An utterance engine whose segmenter and recognizer take different rates fails with `VoError.noCompatibleAudioFormat`. It does not resample in between. This is the smallest form of format negotiation (section 3.3).
- **The analyzer sees the segmenter's windows.** A stream engine has no segmenter, so the level line with every engine (phase 2) needs its own framing in front of the engine.

Checks:

- The test suite: 306 tests pass. They are the tests of `main`, with call sites changed where a type moved, and new tests for the components, the sinks, the dependency resolver and the pipeline order. The old tests of the download errors and of capture after a download were rewritten for the new behaviour. Deliberate faults in the new code each made a new test fail: the prepare order, the probability an analyzer sees, a record built for a sink that does not read it, a fetch before every check, a shared dependency fetched twice, and the dependencies resolved after capture opens.
- `scripts/bench-corpus.sh --no-paced` on the 11 corpus files with `parakeet` and `whisperkit`, `main` against phase 1. The JSONL records are equal (compared as JSON objects, because `JSONSerialization` does not keep the key order between processes). The trace lines are equal except the measured times (`asr`, `est_live`, `prepare`, `ready`). Both give WER 1.4 % (`parakeet`) and 2.8 % (`whisperkit`), 88 segments, 1 forced cut.
- `VO_TRACE_VAD=1` on `en-dialogue` with both engines: the 727 lines are byte for byte the same.
- `--transcript` on `en-dialogue`: stdout and the transcript file are equal to `main` and to each other.
- Recognition time from the trace (`asr`), median over the 88 utterances: `parakeet` 0.059 s on `main` and 0.049 s after, `whisperkit` 0.287 s and 0.244 s. Phase 1 adds no measurable cost.
- The bench comparison was run again after the dependency change, with a new `main` build: the records and the traces are still equal.
- Real downloads. With the Parakeet and Silero folders moved aside, a `parakeet` run printed `Downloading Silero VAD and Parakeet TDT v3… (first run only)`, downloaded both, and wrote the same records as `main`. The downloaded folders were equal to the moved ones, the revision markers included, and the original folders were put back. With an empty `HF_HUB_CACHE`, `whisperkit` with `model=tiny` downloaded the model and the tokenizer after one notice, and the next run printed nothing. With `HF_ENDPOINT` at a closed port the run failed with `Could not download Whisper tiny: Could not connect to the server.`, and with `HF_HUB_OFFLINE=1` with `dependencyUnavailable`.

Not checked:

- The paced runs (`VO_TRACE_REALTIME=1`). The silence wait is the same, and the recognition time did not grow, so `est_live` cannot grow by more than the noise. The paced runs were not repeated.
- Live capture with mic and speaker. Phase 1 changed nothing in capture, the resampler or the drain, but no live session was run.
- `--summary` end to end. Apple Intelligence is off on this machine. `SummarizerSink` has a unit test against a real `Summarizer` without the model.
- `apple` end to end. Its download moved into `SpeechAsset`, but this machine reports no supported speech locale, so the asset check and fetch did not run. `external:` was checked by its tests only.
- A FluidAudio cache without its revision marker, the online check described in `CLAUDE.md`. It goes through the same `ModelHub.download` path as the real download above.

### 7.2 Phase 2 and 3 results

#### 7.2.1 Level with every engine

Before, the level was only in `VO_TRACE_VAD`, which only the VAD engines (`parakeet` and `whisperkit`) write. vo-dictate draws its level meter from that line, so it had no meter with `apple` or `external:`.

What changed:

- `VO_TRACE_LEVEL=1` writes one stderr line per 32 ms window of each channel's engine input, with every engine. The line is `vo trace level: engine=<name> channel=<channel> start=%.3f rms=%.5f`. `start` is on the engine input timeline, the axis of `audio.start`. `rms` is the linear RMS from 0 to 1.
- A new analyzer kind, the input analyzer (`InputAnalyzer`, `InputAnalysis`, `LevelTraceAnalyzer` in `Analysis.swift`), sits in front of the engine. The window analyzer of phase 1 stays as it was. It sees only the windows that a segmenter scores.
- The pipeline computes the level, not the engine. Each channel's resampler task passes every buffer that it sends to the engine to its `InputAnalysis`, the silence padding included. The hooks in `Pipeline.swift` are the `levelTrace` property and one `InputAnalysis` per resampler, fed where the resampler sends.
- `windowRMS` is the level of both lines. `vadTraceFields` calls it, and `VO_TRACE_VAD` stays byte for byte the same.

Decisions:

- **The window is 32 ms at the engine input rate, rounded to whole samples.** It is 512 samples at 16 kHz (the Silero window), 1536 at 48 kHz, and 1411 at 44.1 kHz. `start` counts samples, so a rounded window does not make it drift.
- **The partial last window gets a line.** At end of input the segmenter scores its partial last frame, and `VO_TRACE_VAD` writes a line for it. The level does the same, so at 16 kHz both kinds of line end on the same window.
- **An integer input is scaled to -1 to 1.** `external:` takes s16le, so its level divides by 32768. Then the level of every engine has one scale. A format other than Float32, Int16 or Int32 counts as silence, so the windows keep their place on the timeline. No engine uses such a format today.
- **Channel 0 only.** Every engine takes mono, and the utterance engines also read channel 0.
- **The resampler task writes the line before it sends the buffer.** The resampler task is not the audio thread. The capture callbacks only add buffers to their stream, so a slow stderr reader cannot block the audio thread. A slow stderr reader can slow the resampler, as a slow reader of `VO_TRACE_VAD` slows the engine session. Live, the capture `AsyncStream` then grows, as it does with `VO_TRACE_VAD`. In file mode the input keeps its bound of 8, and with `VO_TRACE_REALTIME` the line comes after the pacer wait, so it keeps real time.
- **The lines follow what the resampler sends.** In file mode, an engine that stops reading early never gets the buffers that the bounded input still holds, but those buffers already have their lines. So the last lines can cover audio that the engine did not get.
- **Off means no work.** With `VO_TRACE_LEVEL` unset, no channel builds an `InputAnalysis`, so nothing is framed or computed.
- **The level line has no probability.** A HUD that wants `p` still sets `VO_TRACE_VAD`, which works only with the VAD engines.

Checks:

- The test suite. 380 tests pass. `LevelTraceTests` adds 13 tests (15 cases). They cover the framing at 16, 24, 44.1 and 48 kHz with odd buffer sizes, the partial last window, the integer scale, a Float64 input that counts as silence, a 2-channel interleaved input, and file mode with a fake engine. In file mode, the lines are exactly the windows of the samples that the engine received, and the input keeps its bound of 8. The tests also cover live mode with a fake capture, where the first lines are the silence padding, a device-follow rebind, where the lines cover the silence that bridges the reopen gap, and an `/bin/sh` external engine, whose s16le level is within 0.0005 of the Float tone. One more test uses the real `DetectorSegmenter` with a scripted detector. On 3.02 s of a rising tone, the 95 level lines have the `start` and the `rms` of the 95 `VO_TRACE_VAD` windows.
- Deliberate faults. `InputAnalysis.finish()` dropped the partial last window, and six of the new tests failed. The live resampler analyzed only the first padding, not the silence of a reopen gap, and only the rebind test failed. Channel 0 read without the stride made the interleaved test fail, and an unreadable format with no samples made the Float64 test fail.
- `parakeet` on two corpus files, with `VO_TRACE_VAD=1 VO_TRACE_LEVEL=1`. `en-henrique-standup` gave 1220 lines of each kind, and `en-dialogue` gave 727. Every pair has the same `channel`, `start` and `rms`. The `VO_TRACE_VAD` lines are byte for byte the lines of a `main` build. The JSONL records are equal to `main` (compared as JSON objects).
- `external:` with a `/bin/sh` fake on `en-dialogue` gave 727 level lines with the `start` and `rms` of the `parakeet` VAD lines. The file is 16-bit, so the s16le input loses nothing.
- Cost: after one run that compiled the Core ML models, three file runs of `en-henrique-standup` with the level and three without it each took 1.0 to 1.1 s.

Not checked:

- Live capture with a real mic or speaker. The live resampler hook has a test with a fake capture only.
- `apple` end to end. This machine reports no supported speech locale. Its input format comes from `bestAvailableAudioFormat`, and the level frames any rate.

What vo-dictate has to change to use the line:

1. Set `VO_TRACE_LEVEL=1` in `VoRunner` when `onLevel` is set. Today it sets `VO_TRACE_VAD=1`, which gives no line with `apple` or `external:`.
2. Parse `vo trace level:` in `VoLevel.parse`. The line has `rms=` and no `p=`, so `VoLevel.probability` and the `p` of the `level` event must become optional. `LevelMeter.target(for:)` already uses `rms` first.
3. Do not set both variables, or each window gives two `level` events. If the HUD also wants `p`, keep `VO_TRACE_VAD` for `p` and read the `rms` from one of the two lines only.
4. Expect a burst at the start of a live run. The lines start after `prepare()`, and the audio captured during `prepare()` then comes at once, with earlier `start` values. A cold Core ML compile can make the burst 20 s long. The meter can skip the lines whose `start` is far behind the newest one.
5. Update the comment on `VoRunner.onLevel` that says only `parakeet` reports a level.

Section 10, question 3 was open here. Section 7.2.7 closes it, and the level is now also a `level` event on stdout.

#### 7.2.2 Selectable segmenter

`parakeet` and `whisperkit` take two new options:

- `segmenter` takes `silero` (the default) or `energy`.
- `energy-threshold` is the level in dBFS of a 32 ms window that starts speech with `energy`. The default is -40, the range -80 to -10. A pause starts 3 dB below it.

`energy` is `EnergySegmenter` (`EnergySegmenter.swift`). It scores each 32 ms window by its RMS level and feeds the same `DetectorSegmenter` and `UtteranceSegmenter` as Silero, so every endpointing option applies to it. It loads no model and has no dependency, so a run with it neither checks, downloads nor loads Silero.

The registry is in `Segmenters.swift`. It has `SegmenterKind`, `segmenterOptionSchema()` and `makeSegmenter(_:options:)`. An utterance engine appends the schema to its options and builds its segmenter with `makeSegmenter`. `UtteranceEngine.segmenter` is now `any Segmenter`, because the option picks the type at run time. A future value, such as a push-to-talk cut or fixed windows, is a new case, a new schema entry if it has a threshold, and a new branch in `makeSegmenter`.

Results on the corpus with `parakeet` (`docs/bench/segmenters.md`):

| Segmenter | WER | Segments | Forced | Off-reference | Latency median / p90 (s) |
|---|---|---|---|---|---|
| silero | 1.4% | 88 | 1 | 4 | 0.61 / 0.86 |
| energy | 2.1% | 84 | 0 | 6 | 0.55 / 0.86 |

Energy cuts more sentences in the middle, and that costs words. It is not a replacement for Silero. It is the option for a run without the Silero model. It lost words on 3 of the 7 clean clips and merged sentences on a noisy clip. The corpus has no real close-talk recording, so close-talk input is not tested.

Decisions made while building it:

- **A threshold for the other segmenter is an error.** `energy-threshold` with `silero`, or `vad-threshold` with `energy`, changes nothing, so vo refuses it. From `--engine-option` it is a `ValidationError`, and from the file a config file error. The check applies only when the threshold comes from the same layer as the segmenter choice or a later one (`checkSegmenterOptions`). A config file can keep `"segmenter": "energy"` with its threshold, and `--engine-option segmenter=silero` still runs.
- **The energy score keeps the probability scale.** The level maps linearly from -100 to 0 dBFS onto 0 to 1 (`energyScore`). `UtteranceSegmenter` compares scores and finds the forced cut at the least speech-like window, so the same code works for both. `VO_TRACE_VAD` keeps its line format, and `p=` is this score with `energy`.
- **The hysteresis is fixed at 3 dB.** 6 and 10 dB kept the pink noise of the noisy clips above the pause level, so pauses there went unseen and forced cuts decided the boundaries. It is not an option, because one threshold option is enough to tune.
- **The default threshold is -40 dBFS.** It is the lowest threshold with no forced cut on the corpus. Lower values merge sentences, higher values split more of them.
- **The new options come after the endpointing options** in the schema, the config file checks and `--doctor`.
- **Doctor follows the effective segmenter.** For an engine whose `segmenter` is `energy`, the Silero row says that the folder is not used, instead of a download that the next run will not do.

Checks:

- 14 tests are new in `SegmenterTests`. They cover the options of both engines, the refused thresholds from each layer, a later layer that overrides the choice or tunes the chosen segmenter, `--doctor` and its Silero note, the registry, the dependencies of each segmenter, the energy score and thresholds, a cut on a scripted level, a partial last frame and a forced cut. Deliberate faults made them fail. `EnergySegmenter` listing `SileroModel` as a dependency failed `dependenciesFollowTheSegmenter`. A doctor that keeps the download note failed the Silero note test. An RMS divided by 512 for a partial frame, a score that saturates at -40 dBFS and a check that also refuses the chosen segmenter's threshold each failed their new test.
- `scripts/bench-corpus.sh --no-paced` with `segmenter=silero`, explicit and by default, gives 88 records of the 11 clips equal to `main` as JSON objects. The trace lines are equal except the measured times, and the `VO_TRACE_VAD` lines of `en-dialogue` are byte for byte equal.
- The bench with `segmenter=energy`, paced and not paced, and a sweep of the threshold and the hysteresis.

Not checked:

- `whisperkit` with `energy` on the corpus. It uses the same segmenter code, and a unit test checks that it builds an `EnergySegmenter`.
- Live capture. The segmenter sees the same engine input in a live run, but no live session was run.
- A run with the Silero model missing. The test shows that `energy` lists no dependency, and `resolveDependencies` checks only listed ones.

#### 7.2.3 Utterance mode for external engines

This answers open question 10.1 with the first option: one framed record per utterance on stdin.

What changed for the user:

- `--engine external:<cmd> --engine-option segmenter=silero` (or `segmenter=energy`) selects utterance mode. vo cuts the input with that segmenter of the registry (section 7.2.2) and starts `<cmd> --channel C --lang L --mode utterance [--key value]...` once per channel. Without `segmenter`, `external:` is the stream engine as before.
- In utterance mode, the nine endpointing keys, `segmenter` and `energy-threshold` are vo's options. vo checks their ranges and the threshold of the unused segmenter (`checkSegmenterOptions`), and does not pass them on. `max-utterance` takes 1 to 29 s, default 14. `mode` is reserved. `--doctor` lists vo's options apart from the ones that pass through.
- stdin carries one record per utterance, a header line `{"start":S,"end":E,"samples":N}` and then N samples of 16 kHz mono s16le. stdout carries one answer line per utterance, in order. An answer without `start` and `end` gets the utterance's span, and an empty text gives no segment. A missing or extra answer is `VoError.externalEngineFailed`.
- `examples/engine-rs` answers with `--mode utterance`. It skips its energy VAD and recognizes each record whole with the selected `asr`. Stream mode stays its default.

Structure:

- `ExternalUtteranceEngine` is an `UtteranceEngine` preset of the segmenter that `makeSegmenter` builds and `ExternalUtteranceRecognizer` (`ExternalUtteranceEngine.swift`). Its option schema is `endpointingOptionSchema` (14 s, up to 29 s) plus `segmenterOptionSchema()`. `--doctor` lists the Silero cache under `external` only in utterance mode (`doctorExternalSegmenterModelReports`), with the note of `doctorSegmenterModelReport` for `energy`. It reuses `ExternalEngineProcess` and `parseExternalEngineLine`. The stream path did not change, and its tests pass unchanged.
- The utterance recognizer kind got two hooks. `channelRecognizer(channel:)` gets the channel, because the command line names it. `ChannelRecognizer.withSession(input:ready:_:)` runs around the session. Its default yields `.ready` at once, so `parakeet` and `whisperkit` behave as before. The external recognizer uses it to report the command's ready line, to end the input when the command stops early, and to check the exit and the answer count.
- `RecognizedToken.confidence` became optional, because an answer can give a span without a confidence.
- `EngineOptions` stays one type. For `external`, `resolved` holds vo's options in utterance mode and is empty in stream mode, and `passthrough` holds the rest.

Decisions made while building it:

- **One utterance in flight.** vo sends an utterance only after the previous one has its answer. The contract allows more, and engine-rs reads in order, so vo can pipeline later without a contract change. The session loop already waits for each recognition, as for the built-in engines, and the pipe adds about 10 ms. Pipelining stays a possible later step. It is not done now, because the gain is near zero. With one utterance in flight, vo also sees a stray answer before it sends the next record.
- **`.ready` comes from the command.** A preset that yields `.ready` at once would start the translation warm-up and the paced bench clock while the command still loads its model.
- **A line vo cannot read is an answer.** It gives no segment and one warning, so the answers after it stay with their utterances. A blank line and a second ready line are not answers.
- **An extra answer fails the session at the next utterance.** vo counts the records and the answers. An answer that arrives while no utterance waits for one is reported before the next record goes out, so no later utterance gets the text of the one before it. An extra answer that arrives after that record is caught only by the count at exit.
- **Every end closes stdin.** The normal end, an error, a stop and a cancel all close the command's stdin, as stream mode does.
- **A command that keeps running is stopped.** When a write fails, an answer is missing, or stdout ends, vo waits `terminationGrace` (2 s) for the exit, as `TextFilter` does. A command still running then gets SIGTERM and SIGKILL, and the error says that it kept running with its stdin or stdout closed. A command that keeps stdout open and never answers still holds the session, as in stream mode, since vo sets no time limit on a recognition.
- **A stopped command ends the live session at once.** When stdout ends before vo closed stdin, vo ends the input. Otherwise a command that dies during silence would be reported only at the next utterance.
- **A child stopped by vo ends its stream.** On `shutdown()` the session ends without an error and the stream finishes. Stream mode leaves its stream open. The SIGINT handler owns finalization in both cases.
- **`max-utterance` up to 29 s.** vo does not know the model behind the command. 29 s is the `whisperkit` limit, inside Whisper's 30 s window, and the default 14 s is Parakeet's.
- **Config values are text first.** The config file's `external` section is read as passthrough text, then vo's keys are parsed from that text. So `"min-silence": "0.4"` is accepted as well as `0.4`.
- **No CLI switch back to stream mode.** When the config file sets `segmenter`, no `--engine-option` turns utterance mode off. The README says to point `VO_CONFIG` at another file. A `segmenter=none` value would cost a reserved value for one case.
- **Option names of engine-rs.** engine-rs takes `channel`, `lang`, `mode`, `asr`, `whisper-model` and `model`. None of them collides with `segmenter` or an endpointing key.

Checks:

- The test suite. After the merge of the segmenter registry, 467 tests pass, and 27 of them are new. They cover the options from the CLI and the config file (values given as text, `mode` in the file, the `energy` segmenter and the refused threshold), the `--doctor` Silero entry, the record and the answer mapping, process tests against `/bin/sh` fakes behind a fixed-window segmenter, and `Pipeline` in file mode and through the Ctrl-C drain. The process tests cover arguments and records, a record larger than the pipe buffer, `.ready`, a missing answer, an extra answer at exit and a stray one mid-session, a crash, an early exit, a write that fails with EPIPE, a command that keeps running with stdout closed, an unreadable answer, stdin closed after a failure, shutdown and a terminated stream.
- Deliberate faults, each of which failed its test. Without the watcher that ends the input when stdout ends early, the early-exit test hit its one-minute time limit. Without the stray-answer check, the second utterance got the stray text. Without the stdin close on the error path, a command that ignores SIGTERM did not see the end of its input. Without the grace in `reap`, the EPIPE and closed-stdout tests hit their time limit. With `makeExternalEngine` always building Silero, the `energy` test failed.
- engine-rs: 43 cargo tests pass, 10 of them new (record framing across reads, broken framing and a header over 4096 bytes, one answer per record, the empty answer, an empty record that never reaches the recognizer, joined pieces, the span fallback, `--mode`). The header cap and the empty record each failed their test without the fix.
- `scripts/bench-corpus.sh` on the 11 corpus files (`docs/bench/external-utterance.md`). engine-rs with Parakeet ONNX had WER 4.4% in stream mode and 2.7% in utterance mode, and the built-in `parakeet` had 1.4%. Utterance mode gives the same 88 segments as `parakeet`. The median end-of-speech-to-line latency, estimated from the traces, was 0.58 s for `parakeet`, 0.69 s for utterance mode and 0.70 s for stream mode.

Not checked:

- A live session. Utterance mode uses the same capture, resampler and drain as the other engines, and the drain was checked in file mode.
- Whisper in utterance mode on the corpus. Its path in engine-rs is the same function as Parakeet's, and the cargo tests cover it with a fake recognizer.
- The `energy` segmenter with an external engine on the corpus. A unit test checks that it builds the `EnergySegmenter` with the threshold and needs no Silero model. The cut is the same code as for `parakeet`.

#### 7.2.4 Raw PCM on stdin

`--input -` reads raw 16 kHz mono s16le PCM from stdin until the end of the input. It is the input edge of section 8.3. ffmpeg decodes any format, and vo reads its output through a pipe.

```console
$ ffmpeg -nostdin -i meeting.mkv -f s16le -ac 1 -ar 16000 - | vo --input -
```

What changed:

- `RawPCMSource` (`RawPCMSource.swift`) reads the samples from a descriptor. `runFileChannel` reads it or `FileSource` through one protocol, `PullAudioSource`. So `--input -` is file mode with no other path. It has the `file` channel, `sessionStart` 0, the file timestamp anchor, the flag exclusions, the bounded engine input, the end of the input, `VO_TRACE_REALTIME` and the Ctrl-C drain.
- The save prompt and the overwrite prompt read their answer from a `PromptInput` (`PromptInput.swift`). With `--input -` it is `/dev/tty`.
- A read error is `VoError.standardInputReadFailed`. A failure to create the wake pipe is `VoError.standardInputSetupFailed`.

Decisions:

- **The same buffers as a WAV.** `RawPCMSource` gives Float32 buffers of 4096 frames, with each sample as `Int16 / 32768`, as `FileSource` gives for a 16-bit WAV. So the engine gets the same input, and the JSONL is the same.
- **One chunk per call.** The source reads only when the resampler asks for the next buffer. While the engine input is full, vo does not read, and the writer waits on the pipe. Memory stays bounded as with a file.
- **A wake pipe for the drain.** A read waits in `poll` on stdin and on a private pipe. `stop()` writes one byte to that pipe, so the Ctrl-C drain ends a read whose writer stays open. The drain calls `stop()` more than once, and only the first call acts. The bytes read before the stop are fed to the engine. The bytes still in the pipe are not read, as the drain of a file stops at the current chunk.
- **The prompts read the terminal.** stdin carries the audio, so a prompt that read stdin would read audio or get its end. The prompts open `/dev/tty`. With no controlling terminal, a TTY run keeps the temp transcript and writes its path on stderr, also when the run stops with an error. Before, a run that could not prompt discarded it, and with `--input -` that would lose the transcript with no message.
- **A terminal or a closed stdin is an error.** On a terminal, vo would take the keys for audio. With stdin closed, the next descriptor that vo opens (the terminal for the prompts, the wake pipe) would get number 0 and be read as audio. The error gives the ffmpeg example.
- **A descriptor that poll does not take.** macOS poll does not take `/dev/null`, so vo reads such a descriptor without the wait. When it has no bytes yet (EAGAIN), vo tries again after 10 ms, so the loop does not hold a core.
- **Half a sample at the end is dropped**, with one notice on stderr.
- **`--record-audio` records stdin as `file.wav`**, as for a file. The recording channels come from `--input`, not from the file path.
- **No format check.** Raw PCM has no header, so vo cannot see a wrong rate, channel count or sample format. Such audio gives a bad transcript. Other formats on stdin are out of scope. ffmpeg converts them.
- **The TCC re-exec keeps stdin.** `Responsibility.swift` calls `posix_spawn` with no file actions, so the child inherits descriptors 0, 1 and 2. The launcher only waits for the child and never reads stdin. With the release build, the launcher and its child had the same stdin pipe, and the child read it.

Checks:

- The test suite has 492 tests after the merges with segmenter and ext-utterance, 25 of them new (`StdinInputTests.swift`, `PromptInputTests.swift`). They cover the source against a WAV of the same samples, one chunk per call, a chunk filled across short reads with a sample split between them, a non-blocking stdin with EAGAIN, `/dev/null`, the 10 ms pause, `stop()` during a read, before the first read and twice, a half sample, a read error, a terminal or a closed stdin, the setup error, file mode end to end against the WAV, the drain of an open stdin, the read error through the pipeline, `--record-audio` of stdin as `file.wav`, the prompts, and the transcript kept after a failed run. The two tests of a stop during a read wait until the pipe is empty, not for a fixed time. `replayingTheRecordingGivesTheSameOffsets` (record-audio) fails in some full runs on `main` too, also without these tests.
- Deliberate faults, one at a time. Each fault made the tests in its row fail.

  | Fault | Failed tests |
  |---|---|
  | `stop()` without the write to the wake pipe | `stopWakesAWaitingRead`, `drainEndsAnOpenStdin` |
  | EAGAIN after poll thrown, not retried | `nonBlockingStdinWrittenInPieces` |
  | A short read ends the chunk | `fillsAChunkAcrossReadsAndEndsAtEOF`, `nonBlockingStdinWrittenInPieces`, `dropsAHalfSampleAtEOF` |
  | POLLNVAL taken as a bad descriptor | `devNullIsAnEmptyInput`, `unpolledDescriptorWaitsBetweenRetries` |
  | No pause after EAGAIN on an unpolled descriptor | `unpolledDescriptorWaitsBetweenRetries` |
  | `stop()` lost before the first read | `stopBeforeTheFirstReadReadsNothing`, `stopWakesAWaitingRead`, `unpolledDescriptorWaitsBetweenRetries` |
  | A second `stop()` undoes the first | `stopTwiceStaysStopped`, `drainEndsAnOpenStdin` (the drain stops the source twice) |
  | A closed stdin accepted | `rejectsAClosedStdin` |
  | The setup error without its cause | `setupFailureNamesTheWakePipe` |
  | A failed run discards the transcript under `.keep` | `keepsTheTranscriptOfAFailedRun` |
- The corpus with `parakeet`. For each of the 11 WAV files and the 6 MP3 files, `ffmpeg … -f s16le -ac 1 -ar 16000 - | vo --input -` wrote the same JSONL as `vo --input` on the 16 kHz mono WAV that ffmpeg made from the same file, compared as JSON objects. The release build from `scripts/build.sh` gave the same JSONL through its re-exec.
- `VO_TRACE_REALTIME=1` on `en-laura-fast` gave the same segments and `eof` marks as the WAV, and latencies within 0.06 s.
- With Ctrl-C and the writer still open, the drain took 0.075 s, and the engine finalized the open utterance with `cut=endOfInput`.
- Under a pseudo-terminal (`script`), the save answer came from the terminal while stdin carried the audio. With `setsid` and no controlling terminal, the run kept the temp file and wrote its path on stderr. A terminal on stdin gave the error.

Not checked:

- Ctrl-C from a real terminal on a pipeline. The test sent SIGINT to vo only, and the shell did not send it to ffmpeg as well.
- Engines other than `parakeet` on stdin. They get the same buffers through the same path.
- A failed `--input -` run that had segments before the error, with no terminal. The manual run failed at its first read and had no transcript to keep. The unit test covers the transcript with content.
- The mapping of a failed `pipe()` to `standardInputSetupFailed`. A test cannot make `pipe()` fail without a risk to the other tests, so only the message is tested.
- `--input -` with `--dst`, `--summary` or `--transcript`. None of them depends on the source.

#### 7.2.5 Recording the engine input

This answers open question 10.2. Raw audio out is a flag of the normal run, `--record-audio DIR`, and not a `vo capture` subcommand. vo stays a flat command, and the recording uses the grant, the capture and the drain of the run.

What it does:

- Each channel writes one WAV. A live run writes `DIR/mic.wav` and `DIR/speaker.wav`, and a run with `--input` writes `DIR/file.wav`. vo creates `DIR` when it is missing.
- The file holds the samples that the resampler sends to the engine input, so it includes the silence padding from `sessionStart` and the silence that bridges a device rebind. Sample 0 is `sessionStart`, and `vo --input DIR/mic.wav` gives the same `audio.start` and `audio.end`.
- The format is 16-bit PCM WAV at the engine input rate, with the channel count of the engine input. Every engine takes mono.
- A file that exists is never overwritten. The check runs before the TCC re-exec and is a `ValidationError` that names the file.
- Nothing goes to stdout. The TTY banner names the files. Without a TTY, one stderr line names them.

Where it sits:

- `AudioRecording.swift` holds the new code. The hooks in the other files are small:
  - `Pipeline` has two new fields, `recordAudio` (the folder and the channels) and `recorders` (the open files).
  - `Pipeline.run()` opens the files after the dependencies. The rest of the old `run()` moved into `runChannels`, which `run()` wraps in a `do`/`catch` that closes every file on success and on error. `cancel()` also closes every file.
  - `runChannel` and `runFileChannel` take the channel's `WAVRecorder` and pass it to their resampler. Each resampler calls `begin` when it knows the engine input format and sends every chunk through `sendToEngine`. `runFileChannel` calls `begin` after the input file opens.
  - `AudioInputBuffer.send` returns whether the chunk can still reach the engine.
  - `Vo.swift` has the flag. `Listen.swift` has the check, the banner line and the stderr line, and passes the recording to the pipeline.
- The recorder is a side output of the resampler, the last audio stage before the engine. In the terms of section 5.1 it is an audio sink. It is not a component behind a protocol, because it has one member and no option (section 9, cost against value).

Decisions:

- **`--input` is allowed.** The cost is one more channel name. It lets a test check the resampler and the replay without a microphone.
- **An existing file stops the run, with a `ValidationError` that names it.** A recording is the raw input of a session that cannot be repeated. A numbered name or a time stamp folder would hide the mistake, and a prompt does not work in JSONL mode. The files are also opened with `O_EXCL`, so a file that appears after the check is not overwritten either (`VoError.audioRecordingFailed`).
- **The files open after the dependencies and before any capture.** A run that stops on a dependency leaves no file, and the first captured sample is recorded.
- **The header is complete after every write.** `WAVRecorder` writes the data with `pwrite` and then the two sizes in the header. So the file is valid after the drain, EOF, an error and a kill, and closing it only releases the descriptor. The cost is two 4-byte writes per buffer.
- **Writes run on the recorder's own serial queue.** `WAVRecorder` is an actor with a `DispatchSerialQueue` executor, so a blocking write never runs on an audio thread or on the cooperative pool. The resampler sends a chunk to the engine first and then awaits the write. So a write never delays the chunk it records, and at most one buffer per channel waits for the disk. A slow disk slows the next send, and live audio waits in the capture stream, as it does while the engine prepares.
- **What "fed" means.** `AudioInputBuffer.send` now returns false when `finish()` dropped the chunk, and such a chunk is not recorded. A chunk that is in the queue when an engine stops reading early is recorded, so the file can be up to eight chunks longer than what such an engine read.
- **A file without a whole header is removed.** The header needs the sample rate, and the rate is known only after `prepare()`. If `prepare()` fails, or Ctrl-C ends a file run during `prepare()`, vo removes the empty file instead of leaving an invalid one. A file run writes the header only after the input file opens, so a wrong `--input` path leaves no file that would block the corrected run. A failed header write also removes the file.
- **A write failure does not stop the transcription.** vo prints one line on stderr and stops that recording. The 4 GB limit of a WAV file (about 37 hours at 16 kHz) does the same.
- **Float samples scale by 32768.** AVAudioFile reads 16-bit samples back with the same scale, so a float input that came from a 16-bit file is written back exactly. Values beyond full scale clip, and a value that is not finite becomes 0.

Checks:

- The new tests are in `AudioRecordingTests`. In file mode with a fake engine, the WAV holds the samples that the engine got (and those of the 16-bit input file). A live run with a fake capture that starts 0.3 s after `sessionStart` and has a 0.3 s gap records the silence, and the same engine on the WAV with `--input` gives the same offsets. A failed engine leaves a valid WAV, and a failed `prepare()` or a missing input file leaves no file. The size limit (lowered for the test) stops the recording with one notice while the engine still gets every sample. A live run with fake mic and speaker captures writes each channel's samples to its own file. `cancel()` closes the files. The header is complete after every write, and neither an existing file nor a dangling link is overwritten. `AudioInputBufferTests` checks the result of `send`.
- Deliberate faults, each of which failed its test:
  - The live resampler sent its silence padding without recording it. `replayingTheRecordingGivesTheSameOffsets` failed on the samples, the padding length and the replay offsets.
  - `begin` before the input file opens (`missingInputLeavesNoFile`).
  - The size check against the fixed limit instead of the recorder's (`sizeLimitStopsTheRecordingButNotTheRun`).
  - `cancel()` without closing the files (`cancelClosesTheRecordings`).
  - The existence check with `fileExists`, which follows a link (`danglingLinkIsRejected`).
  - The speaker channel given the mic recorder (`liveRunRecordsEachChannel`).
- With the debug build, `parakeet` ran on `en-dialogue.wav` and on `en-george-pauses.mp3` (resampled from 44.1 kHz), then again with `--input` on the recorded `file.wav`. The records have the same `audio` and the same text. With an `external:` command that copies its stdin, the data of `file.wav` is byte for byte the bytes the command got. Ctrl-C during a paced file run left a valid WAV of 8.448 s, and the last segment ended at 8.436 s. A second run into the same folder failed with the `ValidationError`.

Not checked:

- A live run. The microphone and Audio Recording grants were not used. The live path is covered by the fake capture test only.
- `apple`. Its input format comes from `SpeechAnalyzer` and was not seen on this machine.
- A full disk, a failed header write, and the real 4 GB limit.

#### 7.2.6 External text filter

`--text-filter CMD` adds the external text filter of phase 3, a process edge of option C (section 6). The command runs once for the whole run and sees every finalized segment after the engine, before `seq`, translation and output. So a fix reaches the translation, the JSONL, the transcript and the summary. `TextFilter.swift` holds it. `Vo.swift` and `Listen.swift` have small hooks. `Pipeline.swift` changes more. With a filter, `run()` calls `runFiltered`, which runs `runChannels` (the split of 7.2.5) beside the filter, and `seq` moved from the arrival of a segment into the `commit` closure.

The contract:

- stdin gets one line per segment, `{"id":N,"channel":"mic","lang":"en-US","text":"...","audio":{"start":S,"end":E}}`. `id` counts for the whole run. `audio` is left out when the segment has no span.
- stdout must give exactly one line per input line, in the same order, `{"id":N,"text":"..."}`. An empty text drops the segment.
- stderr lines go to vo's stderr as `[text-filter] <line>`.
- A crash, an early exit, a malformed line or a wrong id fails the run with `VoError.textFilterFailed`, which names the filter and gives its last stderr lines. There is no pass-through.
- At end of input and at Ctrl-C, vo closes stdin after the last segment, waits for the answers within the drain timeout, and reaps the command. `shutdown()` sends SIGTERM, then SIGKILL.
- The filter and the engine share the one 3 s drain timeout (`Pipeline.drainTimeout`). A slow filter can use up the time the engine needs at Ctrl-C. The filter gets no timeout of its own, to keep one limit for the user to wait.

Decisions made while building it:

- **`seq` is assigned at commit.** The pipeline passes a `commit` closure to the filter, and the closure takes the next `seq`. The filter's session runs the closures one at a time in answer order, which is the order vo wrote the lines. So a dropped segment leaves no gap, and the renderer gets the chunks of both channels in `seq` order. Without a filter, the closure runs at once, as before.
- **A channel waits for each answer.** It reads its next engine event only after the answer, so its translation lanes are still open when the answer comes. A slow filter delays that channel, and the engine events wait in the engine's stream. The two channels still overlap.
- **One writer task** keeps stdin in id order, because the channels submit at the same time.
- **A failure with no segment waiting fails the run at once.** `runFiltered` waits on the filter beside the channels. Without that, a filter that died between two segments would fail the run only at the next segment or at the end.
- **A cancelled caller stops waiting.** Its answer still arrives in order and commits nothing. Without that, a wedged filter could hold a run that another channel failed.
- **The filter reuses the external engine's process code.** `ExternalEngineProcess` is unchanged. `LineTail` and `linePreview` lost `private`, and that is the only change to `ExternalEngine.swift`. The command resolves through `resolveExternalEngineExecutable`, and its errors become `textFilterNotFound` and `textFilterNotExecutable`.
- **The command gets no arguments.** The contract gives it none, and vo sends the language and the channel on each line.
- **The answer text is trimmed**, and a text of whitespace only drops the segment, as for an external engine's segment.
- **`timestamp` and `src.confidence` do not change.** The live `timestamp` is taken when the segment arrives, before the filter. The confidence stays the engine's, for the words it heard. The `VO_TRACE_REALTIME` line also measures the engine's segment, before the filter.
- **A command that closes stdout but keeps running** is stopped after 2 s. It fails the run if a segment still waited or vo had not closed its stdin.
- **The drain closes the filter only when every channel drained.** If a channel is still running at the timeout, the last segment has not come, so `cancel()` stops the filter instead.
- **A channel error stops the filter.** `runFiltered` waits for the filter beside the channels, and a filter waits on its stdin. So an engine or capture error runs `shutdown()` before it is rethrown. Without that, the run hung.
- **A Ctrl-C before the filter starts keeps it stopped.** The drain returns at once when no process started, and `start()` then throws `CancellationError`.
- **The park path does not report a `CancellationError`.** A segment that waited when `cancel()` stopped the filter resumes with it, and that is not a failure.
- **`.eof` and the flush stay inside `runChannels`**, as in the record-audio split of `run()`. Every answer is committed before a channel returns, so the filter still finishes after the last chunk.

Checks:

- The test suite: 426 tests after the merge with record-audio. `TextFilterTests` adds 29 tests. They cover the lines, the answer parser, the command resolution, process tests with `/bin/sh` and `sed` fakes, the example filter (it needs `python3`), `Pipeline` file mode with a fake engine, and the park path. Deliberate faults each made a new test fail.
  - With `seq` taken before the filter, `fixesReachEveryOutputAndDropsLeaveNoSeqGap` saw `seq` 0 and 2.
  - Without the wait on the filter beside the channels, `filterDeathFailsTheRunWhileNoSegmentWaits` hung until its deadline.
  - Without `shutdown()` on a channel error, `engineFailureStopsTheFilter` hung until its deadline.
  - With `waitForEnd` polling when no process started, `drainBeforeTheRunKeepsTheFilterStopped` and `filterDoesNotStartAfterCloseOrShutdown` waited the whole 3 s.
  - With `start()` ignoring `closeInput()` and `shutdown()`, `filterDoesNotStartAfterCloseOrShutdown` saw both calls return with no error.
  - With the park path reporting every error, `cancellationIsNotReported` failed.
- `vo --engine parakeet --input en-dialogue.wav --text-filter examples/text-filter-words/fix-words` with three rules. One name changed, one segment was dropped, and `seq` ran from 0 to 4. `VO_TRACE=1` wrote one `text-filter` line per segment, each under 2 ms. `--text-filter /bin/cat` gave the records unchanged, and a missing command failed before the run with `Text filter nope-filter was not found in PATH`.

Not checked:

- Live capture with mic and speaker. The tests submit from two channels at the same time to the filter itself, and the file mode tests run the pipeline with one channel.
- Ctrl-C on a real run. The drain and `cancel()` were tested through `Pipeline` in file mode.
- `--summary` with a filter. The summary reads the same committed chunks as the transcript sink, which a test checks.

#### 7.2.7 The event contract

This closes question 3 of section 10. Henrique approved the contract on 2026-12-02 (item A). The side events become a JSONL stream on stdout, beside the segments. stderr stays the human view. `Events.swift` holds the event types, the selection and the one reporter that writes both streams.

##### Stdout

- In JSONL mode (`--json`, or a stdout that is not a TTY), every record on stdout is one JSON object on one line, with `"v":1` and a `"type"`. The TTY view does not change.
- Every record has `timestamp`, a local ISO 8601 time as on a segment, and `channel` when the event belongs to one channel (`mic`, `speaker` or `file`).
- A segment keeps all its fields (`seq`, `engine`, `channel`, `timestamp`, `audio`, `src`, `dst`) and gets `v` and `type:"segment"`. Its `timestamp` is the segment's own, as before.
- The `--transcript` file (and the temporary transcript) keeps segments only. Each line is the segment record of stdout, with `v` and `type`.
- In JSONL mode, stdout always ends with an `end` record. This is true at the end of the input, after the Ctrl-C or SIGTERM drain, after a second Ctrl-C, and after an error that comes after the arguments are parsed (`error`, then `end`). A stdout without `end` means that Escuta crashed or was killed with SIGKILL. An argument that ArgumentParser rejects (an unknown flag, a bad `--events` list) stops Escuta before any record.
- The keys of a record are sorted, so the same run gives the same bytes. A reader must not depend on the key order.

##### Selection

`--events LIST` selects the types that stdout carries. `LIST` is a comma-separated list of type names, and it replaces the default list. `default` names the default types and `all` names every type, so `--events default,level` adds the level to the default. An unknown name is an argument error that lists the valid names. `end` is always written, whatever the list says. The selection does not change stderr or the transcript file.

##### Types

Default types:

| Type | When | Fields |
|---|---|---|
| `session` | First record. | `version`, `engine`, `engine_source` (`default`, `config` or `cli`), `options` (each effective engine option as `{"value":V,"source":S}`, by key), `channels`, `src` (list of BCP-47), `dst` (list or null), `input` (a path, `-` or null), `devices` (live only, `{"mic":{"name":N,"pinned":B},...}`), `speaker_apps` (labels), `recording` (path by channel, or null), `transcript` (the `--transcript` path or null), `text_filter` (the command or null). |
| `download` | A dependency fetch starts or ends. | `state` (`start` or `end`), `dependencies` (names), `seconds` (on `end`). A failed fetch gives no `end`, and an `error` follows. |
| `prepared` | The engine's `prepare()` ended. | `engine`, `seconds`. |
| `ready` | A channel can take speech. | `channel`, `seconds`, `session_start`. Live, it comes when the channel's first capture started, and `seconds` is the time to open it. In file mode, it comes when the input is open and before any audio is fed, with `seconds` 0. The engine's warm-up in file mode is the `trace` record `engine-ready`. |
| `capture` | A live capture opened, is about to try a reopen, or is lost. A reopen gives one `reopening` per attempt. | `channel`, `state` (`opened`, `reopening` or `lost`), `change` (`device` or `speaker-app`, not on the first `opened`), `attempt` (from 1, on `reopening` and on an `opened` after a reopen), `reason` (on `lost`). |
| `speaker-app` | The `--speaker-app` tap waits, takes processes, or is rebuilt. | `state` (`waiting`, `tapped` or `rebuilding`), `apps` (labels), `pids`, `seconds` (on a `tapped` at the start of a tap or after a live update). |
| `speech` | The segmenter opened or ended an utterance (`parakeet`, `whisperkit`, and an external engine in utterance mode). An `end` comes before the utterance's segment, and the records keep the order in which the segmenter decided. A forced cut in speech gives the `end` of one utterance, then the `start` of the next. | `channel`, `state` (`start` or `end`), `start` (the utterance start, pre-roll included), `end` and `cut` (`silence`, `maxLength` or `endOfInput`) on `end`. |
| `segment` | A finalized segment, in commit order. | As above. |
| `summary` | With `--summary`, before `end`. | `state` (`finalizing` or `done`), `content` (the Markdown, on `done` when no summary file is given), `path` (the summary file, on `done`). |
| `warning` | A problem that does not stop the run. | `code`, `message`, `hint` (when there is advice), `channel` (when it applies). |
| `error` | The run stops with an error. | `code`, `message`, `hint`, `stderr` (the last stderr lines of a child process that failed, when there are any). |
| `end` | Always the last record. | `reason` (`input-ended`, `interrupted` or `error`), `drained` (true when every channel finalized what it held), `drain_seconds` (on `interrupted`, null after a second Ctrl-C), `transcript` (the path where the transcript was saved or kept, or null). |

Opt-in types:

| Type | When | Fields |
|---|---|---|
| `level` | Every 32 ms window of each channel's engine input. | `channel`, `start` (seconds on the engine input timeline, the axis of `audio.start`), `rms` (linear, 0 to 1). `p` is reserved for a speech probability, and no record has it now. |
| `partial` | An `apple` volatile preview. | `channel`, `text`. |
| `utterance` | The per-utterance trace of the VAD engines. | `channel`, `cut`, `start`, `speech_end`, `decided`, `silence_wait`, `asr`, `est_live`, `text` (empty for an utterance without text). |
| `vad` | Every 32 ms window that a segmenter scores. | `channel`, `start`, `p`, `rms`. |
| `latency` | With `ESCUTA_TRACE_REALTIME=1`, per segment. | `channel`, `end`, `latency`, `eof`, `text`. |
| `log` | A line that a child process wrote to stderr. | `source` (`engine` or `text-filter`), `channel` (engine only), `line`. |
| `trace` | The other `ESCUTA_TRACE` timings. | `name`, then the fields of that trace. They are `engine-ready` (`seconds`, file mode), `speaker-app-update-failed` (`status`), `speaker-app-first-buffer` (`seconds`, `since_change`), `speaker-silence-overlap` (`dropped`), `text-filter` (`id`, `channel`, `seconds`, `dropped`). |

##### Order and flushing

- One queue holds every stdout record, so a segment keeps the renderer's commit order relative to the events. One writer thread empties the queue.
- `session` is first. It is written before the dependency check, so a cold run streams its `download` records. It has no timeline origin, because `sessionStart` is taken after the downloads. Each `ready` carries the origin as `session_start`, with the same value on every channel, and it comes before any `level`, `speech` or `segment` record of its channel. In file mode `session_start` is the file anchor, local 1970-01-01T00:00:00.
- A `warning` that comes before `session` (a failed re-exec, a `--speaker-app` notice) waits in the queue until `session` or a startup `error` is written. stderr gets it at once.
- `level` records are bounded. When the queue holds 64 of them, the oldest one is dropped. Other records are never dropped. So a slow reader cannot stall the capture or the drain with the level, and it still gets every segment.
- The reporter is flushed on every exit path. These are the end of the input, the drain, a second Ctrl-C (exit 130), a startup error and the park path. The flush after a second Ctrl-C waits at most 1 s. A reader that is that far behind can then lose records, `end` included, and the last line can be cut in the middle.

##### Stderr

- One reporter makes each event once. stdout renders it when it is selected, stderr renders it as one human line, and the transcript file keeps the segments. No report goes only to stderr. A test reads the sources and allows a direct stderr write only in the reporter, the device picker, the save and overwrite question, and the re-exec launcher.
- stderr stays on in JSONL mode. It is the human view.
- A notice is `escuta: <level>: <message> [<code>]`, with level `error`, `warning` or `info`. The prefix `escuta` is one constant (`toolName`).
- A trace keeps its `escuta trace` line byte for byte, and the `ESCUTA_TRACE*` variables select which traces stderr shows. `ESCUTA_TRACE=1` shows `prepared`, `ready`, `utterance`, `trace` and the drain line of `end`. `ESCUTA_TRACE_VAD=1` shows `vad`, `ESCUTA_TRACE_LEVEL=1` shows `level`, and `ESCUTA_TRACE_REALTIME=1` shows `latency`. The bench scripts and vo-dictate still read these lines.
- A child's stderr line keeps its prefix, `[engine <channel>] <line>` or `[text-filter] <line>`, because it is the child's text and not an Escuta notice.
- Only humans use the device picker of `--select-device` and the save and overwrite prompts. They stay outside the events. In JSONL mode the overwrite question goes to stderr, also when stdout is a terminal (`--json`), because stdout carries the records.
- The re-exec launcher is a thin parent. Its child owns stdout and writes every record. The parent forwards SIGINT, SIGTERM and SIGQUIT to the child, so a SIGINT or SIGTERM to either process drains. A terminal Ctrl-C or a group kill then reaches the child twice within a few milliseconds, so the child ignores a signal that comes less than 300 ms after the last accepted one of the same number (`InterruptFilter`). A rejected signal does not restart the 300 ms. If the parent loses track of its child, it says so on stderr only. That is the one notice that is not an event, because the child may still write to stdout.

##### Signals

SIGTERM drains as Ctrl-C does. The first SIGINT or SIGTERM stops the capture, lets the engines finalize what they hold within `Pipeline.drainTimeout`, and writes `end` with reason `interrupted`. A second one stops at once with exit 130, and still writes `end` with `drained` false.

##### Codes

Each `warning` and `error` record has a stable code, and each stderr notice ends with it. The advice that the old error messages gave is now in `hint`.

| Code | Level | Cause | Fix |
|---|---|---|---|
| `invalid-arguments` | error | A flag value or a combination of flags is not valid. | Read the message, and run `escuta --help`. |
| `invalid-config-file` | error | The config file has malformed JSON, an unknown engine or key, or a value of the wrong type or out of range. | Correct the file that the message names. `escuta --doctor` lists the options. |
| `unsupported-speech-locale` | error | `--engine apple` does not support a `--src` locale. | Use one of the regional variants in the message, or one that `escuta --doctor` lists. |
| `translation-model-not-installed` | error | The translation model for the pair is not installed, and a CLI cannot download it. | Install it in System Settings > General > Language & Region > Translation Languages. |
| `unsupported-translation-pair` | error | The device cannot translate between the two languages. | Pick a pair that `escuta --doctor` lists. |
| `dependency-unreachable` | error | A model download failed on the network. | Run Escuta once online. Later runs need no network. |
| `dependency-unavailable` | error | A model download failed for another reason. | Read the reason, and run again. |
| `no-compatible-audio-format` | error | The engine and the device have no common audio format. | Use another device or engine. |
| `audio-device-not-ready` | error | The device reports an unusable format, often while a Bluetooth headset changes profile. | Run again in a moment. |
| `audio-tap-install-failed` | error | Escuta could not start the capture of a device. | Read the reason. Check the device and the permissions. |
| `core-audio-failed` | error | A Core Audio call failed (the speaker tap, its device). | Read the status in the message. Check the Audio Recording permission. |
| `input-file-open-failed` | error | `--input` names a file that Escuta cannot open or decode. | Check the path and the format. |
| `input-file-read-failed` | error | The input file became unreadable during the run. | Check the file and its volume. |
| `stdin-read-failed` | error | Reading the raw PCM of `--input -` failed. | Check the program that writes to stdin. |
| `stdin-setup-failed` | error | Escuta could not prepare to read stdin. | Run again. |
| `external-engine-not-found` | error | The command of `external:` does not exist or is not in `PATH`. | Give its path. |
| `external-engine-not-executable` | error | The command of `external:` is not executable. | `chmod +x` it. |
| `external-engine-start-failed` | error | Escuta could not start the command. | Read the reason. |
| `external-engine-failed` | error | The command crashed, exited early, or broke the contract. | Read its last stderr lines in `stderr`. |
| `text-filter-not-found` | error | The `--text-filter` command does not exist or is not in `PATH`. | Give its path. |
| `text-filter-not-executable` | error | The `--text-filter` command is not executable. | `chmod +x` it. |
| `text-filter-failed` | error | The filter crashed, exited early, or gave a bad answer. | Read its last stderr lines in `stderr`. |
| `transcript-path-is-directory` | error | `--transcript` names a directory. | Give a file path. |
| `transcript-create-failed` | error | Escuta could not create the `--transcript` file. | Check that its folder exists and is writable. |
| `transcript-exists` | error | The `--transcript` file exists, and the answer to the overwrite question was no. | Answer y, or give another path. |
| `audio-recording-failed` | error | `--record-audio` could not create its folder or a file. | Check the folder and its permissions. |
| `foundation-model-unavailable` | error | `--summary` needs Apple Intelligence, and it is not available. | Turn it on in System Settings > Apple Intelligence & Siri. |
| `summarization-failed` | error | Apple Intelligence failed to write the summary. Escuta reports it as `summary-failed`. | Read the reason. |
| `unexpected-error` | error | Any other error. | Read the message. |
| `reexec-failed` | warning | Escuta could not re-exec itself as its own TCC responsible process. | None needed. The grants attach to the terminal app instead. |
| `speaker-app-lookup-unavailable` | warning | This macOS cannot tell which app a helper process belongs to. | None. Only processes with the app's own bundle ID are tapped. |
| `speaker-app-not-installed` | warning | A `--speaker-app` value names no installed app. | Check the name or bundle ID. Escuta still follows matching processes. |
| `voice-processing-unavailable` | warning | `--voice-processing` could not be turned on. | None. The mic runs without echo cancellation. |
| `tap-exclude-pid-unknown` | warning | A pid in `ESCUTA_TAP_EXCLUDE_PIDS` has no audio process yet. | Start the player before Escuta. |
| `recording-stopped` | warning | A `--record-audio` file reached the 4 GB WAV limit, or a write failed. The transcription goes on. | Free disk space, or record a shorter run. |
| `stdin-partial-sample` | warning | stdin ended inside a 16-bit sample. | Send whole s16le samples. |
| `translation-stalled` | warning | The translation made no progress, so Escuta restarts its session. | None, unless it repeats. |
| `summary-chunk-failed` | warning | Apple Intelligence failed on a part of the summary, so that part is skipped. | None. |
| `summary-failed` | warning | The final summary failed. | Read the reason. The transcript is not affected. |
| `engine-line-skipped` | warning | An external engine wrote a stdout line that is not a segment. | Fix the engine's output. |
| `engine-answer-unreadable` | warning | An external engine in utterance mode wrote an answer Escuta cannot read. That utterance has no segment. | Fix the engine's output. |

These codes appear only in the human stderr line of other types:

| Code | Level | Type and state |
|---|---|---|
| `download` | info | `download` `start` |
| `capture-reopening` | warning | `capture` `reopening` at attempt 2, after the first attempt failed. Escuta retries for about ten minutes. |
| `capture-reopened` | info | `capture` `opened` after a reopen |
| `capture-lost` | warning | `capture` `lost`. The channel stops, and only a restart brings it back. |
| `speaker-app-waiting` | info | `speaker-app` `waiting` |
| `speaker-app-added` | info | `speaker-app` `tapped` after a live update |
| `speaker-app-rebuilding` | info | `speaker-app` `rebuilding` |
| `recording` | info | `session`, without a TTY, when `--record-audio` is set |
| `summary-finalizing` | info | `summary` `finalizing`, without a TTY |
| `summary-saved` | info | `summary` `done` with a path, without a TTY |
| `transcript` | info | `end`, when the transcript was kept or saved and the TTY view does not show it |
| `launcher-lost-child` | warning | None. The re-exec launcher lost its child, so the exit status is unknown. stderr only. |

##### How it is built

- `Events.swift` holds the contract. `CLI.run` installs one `EventReporter` as `Events.current`, and `runListen` also passes it to the renderer, the pipeline, the text filter and the summary. A component that has no reporter of its own reports to `Events.current`, and its tests pass a closure that keeps the events.
- The renderer reports segments in commit order through the same reporter, and the transcript file gets the same line. The renderer never waits for the run's reporter, so a slow reader cannot hold the actor.
- stdout gets `F_SETNOSIGPIPE`, so a reader that closed it makes the write fail and the drain still ends. Blocking SIGPIPE in the writer thread did not help, because macOS sends it to the process. The flag is on the open file description, so it stays set for the other processes that share Escuta's stdout, as in `{ escuta --json; cmd; } | head`.
- `UtteranceSegmenter` keeps the utterances it opens, and the utterance session yields `EngineEvent.speech` with each cut, in the order the segmenter decided. The pipeline makes `speech` records of them, and they start neither the translation nor the pacer.
- A file channel is `ready` when its input opens, so its `ready` comes before its `level` records. The engine's warm-up line of file mode is the `engine-ready` trace.
- `RunHooks` holds the signal handler, the exit and the config path, so tests run `runListen` end to end, interrupt it without a signal and read its exit status.

##### Checks

- The tests cover the records and the selection, the hold until `session` (and no hold when `session` is not selected), nothing after `end`, the level cap with a stalled reader, the writer thread, a closed stdout, the error codes and hints, the warnings, the lifecycle, speaker-app, speech and trace records, the echo filter, the overwrite question, and `runListen` end to end with `/bin/sh` engines (`session` first, `ready` before the channel's records, `end` last after the end of the input, an error, SIGINT, SIGTERM and a second interrupt). A scan of the sources allows no other stderr writer and no undocumented code.
- Each fix and invariant was broken on purpose once, and its test failed.
- Tests pin the `prepare`, file `ready`, drain and realtime lines byte for byte. Other tests already pinned the vad, level, utterance and speaker-app lines.
- `parakeet` on `en-dialogue` with `VO_TRACE=1 VO_TRACE_VAD=1 VO_TRACE_LEVEL=1`. The 727 `vo trace vad:` and 727 `vo trace level:` lines are byte for byte those of `main`, the `vo trace:` lines differ only in their timings, and the segments are those of `main` as JSON objects, with `v` and `type` added.
- `scripts/bench-corpus.sh --no-paced` on two clips and `scripts/bench.sh --sweep min-silence=0.5` ran with the new output and counted the segments only.
- The release build (`scripts/build.sh`) with the re-exec, on `--input` with `VO_TRACE_REALTIME=1`. SIGTERM and SIGINT to the launcher, and SIGTERM to the process group, each drained in about 0.15 s and ended with `end`, reason `interrupted`, `drained` true, and exit 0. `vo --json | head -c 50` exits 0 instead of dying of SIGPIPE.

##### Not checked

- Live capture with a real mic or speaker, and so the `capture` and `speaker-app` records of a real device change or app. Their tests use fakes.
- The `apple` engine and its `partial` records end to end. The renderer test covers the record.
- The `latency` record from a run in a test, because `VO_TRACE_REALTIME` is read once per process. A test pins the record and its line, and the bench run above covers the run.
- The `speaker-silence-overlap` trace, which needs a live speaker tap.
- `--summary` end to end, because it needs Apple Intelligence. A test feeds `finalizeSession` a summarizer with a scripted responder.
- `--doctor` is out of scope and still prints its own report.

## 8 What ffmpeg can replace

The question: can ffmpeg replace vo or a part of it, so that vo does not reinvent something that already exists?

Evidence: FFmpeg 9.0.2 from Homebrew on this machine (`ffmpeg -devices`, `ffmpeg -h demuxer=avfoundation`, `ffmpeg -buildconf`, `man ffmpeg-filters`).

### 8.1 Stage by stage

| Stage of vo | In ffmpeg | Verdict |
|---|---|---|
| Mic capture | `-f avfoundation`. It has no echo cancellation. Its options select a device by index at the start and do not follow the default device. The TCC grant goes to the process that runs ffmpeg. | Does not replace |
| System audio | None. `avfoundation` has no capture of the output, and ffmpeg has no Core Audio process tap. A loopback driver such as BlackHole would be necessary. | Does not replace |
| File input | Yes. It reads more formats than `AVAudioFile` (opus, webm, video containers, network streams). | **Complements** (8.3) |
| Resampling | `aresample`. `AVAudioConverter` does the same in-process. | Nothing to gain |
| Treatment | `afftdn`, `arnndn`, `highpass`, `lowpass`, normalization. vo has only voice processing on or off. | **Risk of reinvention** (8.3) |
| Analysis and level | `astats`, `ebur128`, `silencedetect` (energy). No Silero as a separate filter. | Partial |
| Segmentation | Only inside the `whisper` filter, with whisper.cpp's parameters. vo's endpointing has the decaying pause, the forced cut with lookback and the Silero state reset, calibrated in `docs/bench/`. | Does not replace |
| Recognition | The `whisper` filter (whisper.cpp). No Parakeet, no Apple. The Homebrew build does not have it (`-buildconf` has no `--enable-whisper`). | One more engine, not a replacement |
| Translation, ordered commit, JSONL, transcript, summary | None. The graph carries media only. Text leaves it as frame metadata or through a file. | Does not replace |

### 8.2 Where ffmpeg does not fit

- **Live capture through ffmpeg.** Raw PCM through a pipe loses the host time that aligns mic and speaker. The capture stops following the default device. The TCC grant goes to ffmpeg or to the terminal, not to vo.
- **Linking the ffmpeg libraries into vo.** The Homebrew build has `--enable-gpl`, and vo is MIT (`LICENSE`). vo would need its own LGPL build, and the Swift package would become much more complex. ffmpeg as a separate process has no licence problem.

### 8.3 Where ffmpeg fits

vo already uses ffmpeg at the edges: the bench corpus was converted with it (`docs/bench/corpus.json:2`), and `examples/engine-rs/README.md:70` pipes PCM from it.

- **Input.** With `--input -` (phase 3), any format that ffmpeg reads reaches vo with no new code: `ffmpeg -nostdin -i meeting.mkv -f s16le -ar 16000 -ac 1 - | vo --input -`. vo does not need to extend `FileSource`.
- **Treatment of files and bench.** To test whether `afftdn` or `highpass` improves the WER, an ffmpeg pipe in front of vo is sufficient.
- **Design reference.** The model of section 3, not the code.

### 8.4 Effect on this proposal

The real risk of reinvention is audio treatment. If phase 2 or 3 needs filters, use this order:

1. ffmpeg as an edge, for files and for the bench.
2. Apple Audio Units in-process for live audio (`AVAudioUnitEQ`, `AUSoundIsolation`). Section 8.5 shows that they are as good as the ffmpeg filters on the corpus.
3. A filter written in vo, only when 1 and 2 are not sufficient.

But section 8.5 also shows that no treatment improved the WER of Parakeet on the corpus. So treatment is not a reason to start phase 2. It becomes a reason only when a real recording shows a problem that a filter fixes.

Capture, segmentation and the text side do not exist in ffmpeg. To make components of them is not reinvention.

### 8.5 Measurement: audio treatment on the bench corpus

Question: are the Apple Audio Units good enough for speech, compared with the ffmpeg filters, and does any treatment help Parakeet?

Method:

- The 11 files of `docs/bench/corpus.json` in `/tmp/vo-corpus` (7 clips, plus the `noisy` and `hfp` variants of two clips).
- Each file was treated offline, then transcribed by `scripts/bench-corpus.sh --no-paced` with vo 0.14.0, `--engine parakeet` and the default options.
- Apple: a small Swift program that runs the file through `AVAudioEngine` in offline manual rendering mode with one unit. `apple-hpf` is `AVAudioUnitEQ` with one high-pass band at 100 Hz. `apple-iso` and `apple-iso-hq` are `AUSoundIsolation` (`kAudioUnitSubType_AUSoundIsolation`, macOS 13+) at 100 % wet, with the sound type `Voice` and `HighQualityVoice` (macOS 15+).
- ffmpeg 9.0.2: `ff-afftdn` is `-af afftdn` with its defaults, `ff-hpf` is `-af highpass=f=100`.

Result over the whole corpus (about 90 words per clip, so one word is about 1.1 % in a clip):

| Config | WER | Segments | Empty | Forced cuts |
|---|---|---|---|---|
| base (no treatment) | 1.4 % | 88 | 0 | 1 |
| apple-hpf | 1.4 % | 92 | 0 | 0 |
| apple-iso | 2.1 % | 90 | 0 | 2 |
| apple-iso-hq | 1.8 % | 94 | 0 | 0 |
| ff-afftdn | 1.9 % | 88 | 0 | 0 |
| ff-hpf | 1.5 % | 92 | 0 | 0 |

The corpus `noisy` variant has quiet pink noise (amplitude 0.03), and Parakeet already transcribes it at 1.1 % without treatment. So two harder variants were made with the same recipe (ffmpeg `anoisesrc=color=pink`, `amix` with `normalize=0`) at amplitude 0.1 and 0.2. `ff-afftdn` used `nr=20:nf=-30` for this test.

| Clip | Pink noise | base | apple-hpf | apple-iso-hq | ff-afftdn |
|---|---|---|---|---|---|
| en-henrique-standup | 0.1 | 2.3 % | 1.1 % | 3.4 % | 1.1 % |
| en-henrique-standup | 0.2 | 0.0 % | 1.1 % | 4.5 % | 1.1 % |
| pt-richard-reuniao | 0.1 | 1.1 % | 1.1 % | 1.1 % | 1.1 % |
| pt-richard-reuniao | 0.2 | 1.1 % | 1.1 % | 1.1 % | 1.1 % |

Findings:

1. **Apple against ffmpeg.** The Apple high-pass and the ffmpeg high-pass give the same result, within one word. The Apple units are a usable in-process equivalent of the simple ffmpeg filters.
2. **Sound Isolation does not help Parakeet.** `apple-iso` has the worst WER in the first table, and `apple-iso-hq` the worst in the second, by one to four words in the English clip. A voice-isolation model changes the voice itself, and Parakeet seems to prefer the original voice with noise.
3. **No treatment helps on this corpus.** All differences are within one word, except Sound Isolation. Parakeet is robust to stationary pink noise even at amplitude 0.2.
4. **Cost.** `AUSoundIsolation` with `HighQualityVoice` ran 40 s of audio in 0.65 s (about 60 times real time). It reports a latency of 58 ms (`Voice`) and 94 ms (`HighQualityVoice`). The EQ reports none.

Limits: the speech is synthetic (ElevenLabs), and the noise is stationary and mixed digitally. Babble, music, keyboard noise, room echo and real Bluetooth audio were not tested. Only Parakeet was tested. Whisper and Apple's `SpeechTranscriber` can react differently. Voice processing (`AUVoiceProcessingIO`) was not tested, because it works only on a live device, not offline. The program and the treated files are in `/tmp/vo-comp-verify` and are not kept.

## 9 Risks

- **Upstream.** `main` is 109 commits ahead of `upstream/main` (`k1LoW/vo`). Phase 1 moves code between files, so it makes pull requests to upstream harder. Henrique accepted this on 2026-12-01: the componentization comes first, and upstream is not a constraint for it. This overrides the preference in `docs/brief.md` (Conventions) for this work.
- **Latency.** Each boundary adds a hop. Phase 1 must show no change in `est_live` in `docs/bench/`.
- **Apple.** `AppleEngine` does its own segmentation and fans out to several locales. It stays a stream recognizer. A segmenter in front of it is not a goal.
- **Cost against value.** By the criterion in 5.4, do not make a component that nobody will change. Phase 2 must have a user for each new option before it starts.

## 10 Open questions

1. The utterance mode of the external contract. Options: one framed record per utterance on stdin (a JSON header line, then the PCM bytes), or the current PCM stream plus a control line on another descriptor. Both keep one process per channel, because a model load per utterance is too slow. Decided: one framed record per utterance (section 7.2.3).
2. Raw audio out: a `vo capture` subcommand of the same binary (same grant) or an output flag of the normal run. Answered in 7.2.5: an output flag, `--record-audio DIR`.
3. The side events: stay stderr trace lines (vo-dictate reads them today), or become a JSONL stream on a separate descriptor. Decided: a JSONL stream of typed events on stdout, beside the segments, and stderr stays the human view (section 7.2.7).

## 11 Sources

- vo code at `f3ce6b1`: `Sources/vo/*.swift`, `docs/brief.md`, `examples/engine-rs/README.md`.
- FFmpeg 9.0.2 headers in `/opt/homebrew/opt/ffmpeg/include` (`libavfilter/avfilter.h`, `libavfilter/buffersrc.h`, `libavfilter/buffersink.h`, `libavcodec/avcodec.h`, `libavcodec/codec.h`, `libavutil/frame.h`), `ffmpeg -filters`, `ffmpeg -devices`, `ffmpeg -h demuxer=avfoundation`, `ffmpeg -buildconf`, and `man ffmpeg-filters` (section `whisper`).
- vo-dictate `docs/architecture.md` (branch `vo-dictate-architecture`), sections 5.7, 10.1 and 12.
- GStreamer documentation (not installed on this machine): "Events" design page (`gstreamer.freedesktop.org/documentation/additional/design/events.html`, section EOS), "Messages" design page (`.../additional/design/messages.html`, `GST_MESSAGE_EOS`), "Pads and capabilities" (`.../application-development/basics/pads.html`), and the `gst-launch-1.0` manual (`.../tools/gst-launch.html`, `-e`). Read on 2026-12-01.
- macOS SDK headers: `AudioToolbox.framework/Headers/AUComponent.h` (`kAudioUnitSubType_AUSoundIsolation`, `'vois'`) and `AudioUnitParameters.h` (`kAUSoundIsolationParam_*`, `kAUSoundIsolationSoundType_*`).
