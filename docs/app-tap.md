# A speaker source for one app

Status: design record of `--speaker-app` (merged into `main`, released in v0.15.0). Sections 1 to 3 are the investigation and the throwaway prototype on branch `app-tap`. Section 4 is the design as built, section 5 the live check of the built version, section 7.1 the probe that made the tap follow its processes live, and section 8 an upstream issue draft that is not planned. Escuta was named vo when this record was written. Section 4 uses the current names, and the other sections keep the old ones.

The question is whether vo can transcribe the audio of one app, for example a meeting app or a browser, instead of the whole system output, and how vo should expose that.

The short answer is yes. A Core Audio tap of the app's own process objects isolates its audio cleanly. vo must find those processes itself, because the app's audio usually comes from a helper process, and the matching that macOS 26 offers in `CATapDescription` is not safe enough. The existing device-follow rebind can rebuild the tap when the app's process set changes, and the rebuild cost was hidden in every test.

## 1 Environment and method

- macOS 26.6.2 (25G83), Apple Silicon, Swift 6.4. Debug build only, under the terminal's TCC identity (Herdr), which already has the Audio Recording grant. Every tap delivered audio, so the grant applied. I did not see the screen, but a pending TCC prompt would give silent buffers, and no run was silent.
- All test audio was public. `say` generated two clips, `chrome.wav` (voice Samantha, "This is the Chrome browser speaking. Apples and oranges grow in the orchard. The quick brown fox jumps over the lazy dog.") and `other.wav` (voice Daniel, "Here is a different voice from another app. Mountains rivers and seven blue bicycles."). A local HTML page played each one in a loop.
- Chrome ran as separate instances with temporary profiles (`open -na "Google Chrome" --args --user-data-dir=/tmp/... --autoplay-policy=no-user-gesture-required`), so the user's own Chrome was not touched. launchd started them, so their responsibility is the same as a normal Chrome launch. Safari was not running before the test. It opened the local page in the background and was quit with SIGTERM afterwards.
- Two probes under `/tmp/vo-app-tap` (removed after the work). `probe` lists `kAudioHardwarePropertyProcessObjectList` with pid, bundle ID, parent pid, responsible pid and path, and `IsRunning`, `IsRunningOutput`, `IsRunningInput`. Its watch mode adds property listeners and also polls every 50 ms. `tapprobe` builds a process tap and an aggregate as `SpeakerCapture` does and prints the RMS every 0.25 s.
- Not tested. Teams (not installed), Music (playing a file in Music adds it to the library).
- Zoom was tested later by Henrique with the v0.15.0 release binary, in Zoom's test meeting (<https://zoom.us/test>) with AirPods as the default output. See the Zoom row in 2a. `vo --no-mic --speaker-app us.zoom.xos` tapped pids 35376, 36870, 38699, 39952 and 40283, got its first buffer 0.058 s after the tap started, transcribed the speaker test tone as "Mm." and the played-back microphone test as "Hello.", with `est_live` 0.594 s.

## 2 Findings about process objects

### 2a Which process plays the audio

| Source | Process that outputs audio | `kAudioProcessPropertyBundleID` | Parent pid | Responsible pid |
|---|---|---|---|---|
| Chrome 158, `<audio>` in a page | `Google Chrome Helper (Aperitif)`, Chrome's audio service | `com.google.Chrome.helper` | Chrome main | Chrome main |
| Safari 26 | `com.apple.WebKit.GPU` XPC service | `com.apple.WebKit.GPU` | 1 (launchd) | Safari |
| WKWebView in a CLI tool | `com.apple.WebKit.GPU` | `com.apple.WebKit.GPU` | 1 | the terminal (`herdr-core`) |
| `afplay`, `say` from a terminal | `/usr/bin/afplay`, `/usr/bin/say` | empty | the shell | the terminal (`dev.herdr.core`) |
| Zoom 6.7.7, test meeting | the app's main process, `zoom.us` | `us.zoom.xos` | 1 (launchd) | itself |

Consequences for matching.

- The app's main process often has no audio object at all. Safari's main process never got one, and the test Chrome's main process did not either.
- A bundle ID prefix finds Chrome's helpers (`com.google.Chrome` + `.helper`), but not Zoom's (`us.zoom.CptHost` is not under `us.zoom.xos`), and never Safari's (`com.apple.WebKit.GPU`).
- The parent pid does not work for XPC services. WebKit's GPU process has parent pid 1.
- The responsible pid works for every case seen. It is Chrome for its helper and Safari for its GPU process. It also separates two apps that share an XPC service. The WKWebView tool got its own GPU process, charged to the terminal, and a second `com.apple.WebKit.GPU` process with another responsible pid appeared while Safari played. So only the responsible app tells Safari's audio from the audio of another WebKit app such as Mail.
- The responsible pid comes from `responsibility_get_pid_responsible_for_pid`, a private libsystem call. vo already resolves a private responsibility call with `dlsym` in `Responsibility.swift`, which upstream has too. The responsible app's bundle ID comes from its own audio object when it has one, else from its executable path (`proc_pidpath`, three levels up to the `.app`). Safari's bundle ID came from its executable path in the prototype. The user's Chrome runs from a code-sign clone path (`.../Google Chrome.app.bundle/Contents/MacOS/Google Chrome`), and `Bundle(path:)` on that folder also gives `com.google.Chrome`.
- A process started from a terminal has no bundle ID and is charged to the terminal. Matching the terminal's bundle ID (`dev.herdr.core` here) takes every sound that any process of that terminal plays.

### 2b How the list changes

- The process list holds every process that has opened a Core Audio client, also idle ones. At rest it had 37 objects, none running output. The user's idle Chrome had three objects. A process that only reads the list gets an object too (the probe listed itself).
- An object is added when the process opens audio, and is removed when the process exits. The object appears before the output starts, by 0.6 to 0.8 s for `afplay`, 2.0 s for `say`, 0.6 to 1.0 s for the Chrome helper and about 1 s for the WebKit GPU process.
- Object IDs are reused. Object 165 was a Chrome helper and later Safari's GPU process. Key the state by pid, not by object ID.
- A listener on `kAudioHardwarePropertyProcessObjectList` fires for each add and remove.
- A listener on `kAudioProcessPropertyIsRunningOutput` never fired on 26.6.2, while polling saw the value change. A listener on `kAudioProcessPropertyIsRunning` fired at the same instant as the polled change. Watch `IsRunning` and read `IsRunningOutput` and `IsRunningInput` when it fires.
- Reading the list and its properties needs no TCC grant.

### 2c What a process tap does

- `CATapDescription(stereoMixdownOfProcesses:)` with the matched objects isolates the app. See the transcripts in section 3.
- The macOS 26 property `CATapDescription.bundleIDs` is not usable for this. It resolves to one process object only. With `bundleIDs = ["com.google.Chrome.helper"]`, the tap read back `processes=[153]`, an idle helper of the user's Chrome, and stayed silent while the test Chrome's helper played. `com.apple.Safari` and `com.google.Chrome` gave silent taps, because no audio process carries those IDs.
- `isProcessRestoreEnabled` is on by default (a description that never set it read back `restore=true`). It adds a new process with a tapped bundle ID when a tapped process exits. After the tapped Chrome helper was killed, the tap picked up the helper of a second Chrome instance with a different responsible pid. With restore off, the tap stayed silent. For a WebKit tap, restore would pull in the GPU process of any WebKit app. vo must turn it off and follow the processes itself.
- Under the terminal's TCC identity, the process list of a live tap cannot be changed. `AudioObjectIsPropertySettable` says `kAudioTapPropertyDescription` is settable, but every set returned `'!hog'` (560492391, `kAudioDevicePermissionsError`). That includes a set of the unchanged description, a changed copy of the read-back description, a public and a private tap, a stopped aggregate and a tap without an aggregate. A process that is its own TCC responsible process can set it, with no gap (section 7.1).
- An IOProc gets no callback while no tapped process has run output since the tap started. This was so for an empty tap, a tap of an idle process, and a global tap that excluded the only two playing processes. After a tapped process exited, the tap kept delivering zero buffers. The live check in section 5 confirmed that a tap that has played keeps delivering zeros, also the global tap after the last sound, so the gap occurs only in a tap whose processes have not played yet.
- Create to start of a tap and its aggregate took 50 to 290 ms in `tapprobe` and 99 to 494 ms in vo (`speaker tap started`). The first buffer came 231 to 474 ms after the start began when the app was already playing.

## 3 Prototype

Commit 5e87092 on `app-tap`. It adds `Sources/vo/AppTap.swift` and a few lines in `SpeakerCapture`.

- `VO_SPEAKER_APP=BUNDLE_ID[,BUNDLE_ID]` (an environment variable, to keep the prototype out of the flag plumbing) makes the speaker tap a `stereoMixdownOfProcesses` tap with process restore off.
- A process matches when its bundle ID or its responsible app's bundle ID equals a given ID or is a dot-separated child of it. vo's own pid never matches. `audioProcess(_:belongsTo:)` and `appTapPIDs` are pure, and `Tests/voTests/AppTapTests.swift` covers them (7 tests, the full suite of 313 passes).
- `AppProcessSetListener` listens to the process list and compares the matched pid set. When it differs, it calls `onDeviceLost`, so the existing `RebindBox` and `reopenCapture` path rebuilds the capture, and the new `SpeakerCapture` reads the new set. The engine session continues, and the resampler fills the gap with silence by host time, as for a device switch. No new mechanism was needed.
- With no matching process the tap is empty and waits. The first matching process rebuilds it.

### 3a Isolation

Chrome looped `chrome.wav` and Safari looped `other.wav` at the same time, out loud. `vo --no-mic --json --src en-US`, parakeet.

| Run | Segments | Content |
|---|---|---|
| `VO_SPEAKER_APP=com.google.Chrome` (40 s) | 6 | Only the Chrome text, for example "The quick brown fox jumps over the lazy dog. This is the chrome browser speaking. Apples and oranges grow in the orchard." No Safari word. |
| `VO_SPEAKER_APP=com.apple.Safari` (45 s) | 9 | Only the Safari text, "Here is a different voice from another app, mountains rivers and seven blue bicycles." No Chrome word. |
| Global tap (25 s) | 2 | Both voices mixed and garbled, for example "Apples and oranges grow in the orchard from another. This is the Chrome browser speaker." |
| Chrome tap while the terminal ran `say -v Fred "The purple elephant dances on the roof"` | 5 | Only the Chrome text. No "elephant". |

The Chrome tap matched four pids, the test helper and three idle processes of the user's own Chrome. That is correct for `--speaker-app com.google.Chrome`, which means every Chrome window.

### 3b Rebuild when the process set changes

| Event | vo trace | Comment |
|---|---|---|
| Chrome's audio helper killed | set changed, new tap started in 129 ms | No playing process, so no audio lost. |
| Chrome starts a new audio helper (reloaded tab) | tap started in 265 ms, first buffer 984 ms after the change | The probe saw the helper start output 1.02 s after its object appeared, so the first buffer came when the audio started. The rebuild cost was hidden. |
| `afplay chrome.wav` from the terminal, `VO_SPEAKER_APP=dev.herdr.core` | tap started in 115 ms, first buffer 400 ms after the change | The first word was kept ("This is the Chrome browser speaking, ..."). |
| `afplay` exits | tap started in 99 ms | The last utterance was cut 0.19 s after `afplay` ended, from the file's own trailing silence. |

The rebuild gap for a matched process that keeps playing was not measured directly. From the numbers above it is about 0.3 to 0.5 s (stop, start, first buffer).

Prototype defects that a production version must fix.

- The rebind prints "the system audio output device changed. Following the new default." for a process change.
- It rebuilds also when a matched process exits, which only cuts the audio of the others. Only an added pid needs a rebuild.
- It rebuilds for idle processes that will never play.

## 4 Design as built

The proposal of the investigation was approved as is, with the silence clock as its own change. The code is in `Sources/App/SpeakerApps.swift`, `SpeakerCapture` in `AudioSource.swift`, `Sources/App/SilenceClock.swift` and `Doctor.swift`.

- `--speaker-app APP`, repeatable. `APP` is a bundle ID or, since question 4, an app name. One tap mixes every given app into the one speaker channel. The JSONL schema does not change, and `channel` stays `speaker`. The TTY banner names the apps on the speaker line (`speaker  com.apple.Safari, clocked by MacBook Pro Speakers (default)`).
- Matching (`speakerApp(of:in:)`). A process matches when its own bundle ID or its responsible process's bundle ID is the ID or a dot-child of it. `com.google.Chrome` takes `com.google.Chrome.helper` and never `com.google.ChromeX`. The responsible pid comes from `responsibility_get_pid_responsible_for_pid` through `dlsym`. Without that symbol Escuta matches by the own bundle ID only, and says so once on stderr at startup and in `--doctor`. Escuta's own pid and the `ESCUTA_TAP_EXCLUDE_PIDS` pids never match.
- The tap. `CATapDescription(stereoMixdownOfProcesses:)` of the matched objects, with `isProcessRestoreEnabled = false`. Escuta never sets `bundleIDs`.
- Wait and follow. With no match the tap starts empty, and the first such tap of a run prints `escuta: no audio process of APP is running yet. The speaker channel waits for one.` `SpeakerAppProcessListener` listens to `kAudioHardwarePropertyProcessObjectList` and compares pids, not object IDs. Only a matching pid that the tap lacks changes it (`speakerAppPIDsToAdd`). A pid that left changes nothing.
- Live update (section 7.1). Escuta sets a new description on the live tap, with the same UUID, every tapped process and the new ones (`updateSpeakerAppTap`), and prints `escuta: APP started audio process PID. Added to the speaker tap.` The listener then keeps watching for the next process. Escuta never sets a description read back from the tap, because its `processes` follow the `bundleIDs` that Core Audio fills in.
- Rebuild fallback. When the set fails (`kAudioDevicePermissionsError` under a terminal's identity, so in every plain `swift build`), Escuta prints `escuta: APP started audio process PID. Rebuilding the speaker tap.` and rebuilds the capture.
- The rebuild goes through the device-follow path. `RebindBox` now carries why it rebuilds (`CaptureChange.device` or `.speakerApps`), and `reopenCapture` prints the device notices only for a device change. A device change pending with a speaker-app change keeps the device notice.
- A bundle ID that LaunchServices does not know (`LSCopyApplicationURLsForBundleIdentifier`) gives a warning, not an error. `--speaker-app` with `--no-speaker` or with `--input`, and a malformed ID, are `ValidationError`s.
- `--select-device` still picks the output device, which then clocks the aggregate. The tap also takes an app that plays on another device (open question 3, answered).
- `--doctor` lists every process with a Core Audio object, playing ones first, with pid, output and input, bundle ID and responsible app. `--doctor --speaker-app ID` adds, per ID, whether an app with it is installed and the pids a run would tap now. JSON has the `audioProcesses` object (`responsibleLookup`, `processes`, and `speakerApps` when given).
- `ESCUTA_TRACE=1` adds `escuta trace: speaker-app pids=... start=S` for each tap, `pids=... update=S` for each live update, `update failed status=N` before a rebuild, and `escuta trace: speaker-app first-buffer=S since-change=S` for the first buffer of a tap.
- The silence clock (`SilenceClock`, `SilenceFeeder`). When a speaker tap has delivered nothing for 0.25 s, the capture delivers silence from where the audio ended up to 0.1 s behind now, every 0.1 s, in whole frames. A real buffer that starts inside silence already delivered loses the frames the silence covered and starts where the silence ended, so the speaker timeline stays on host time. `ESCUTA_TRACE=1` reports it as `speaker silence overlap dropped=N` (frames). Before this rule the resampler moved such a buffer later, and the speaker timeline stayed that much behind the mic for the rest of the session. No overlap appeared in the live check. The clock applies to the global tap too. Mic and file input do not change.

## 5 Live check of the built version

Debug build of the `speaker-app` branch, macOS 26.6.2, the same clips and browsers as in section 1. No TCC prompt was seen, and every tap delivered audio.

| Check | Result |
|---|---|
| `--speaker-app com.google.Chrome`, Chrome and Safari playing, terminal `say "The purple elephant dances on the roof"` at 20 s (40 s) | 6 segments, only the Chrome text. No Safari word, no "elephant". The tap took pids 38718, 67148, 80442, 80445 (the test Chrome's helper and three idle processes of the user's Chrome). |
| `--speaker-app com.apple.Safari` (25 s) | 5 segments, only the Safari text. Two Safari WebKit GPU processes matched, and the WebKit GPU process of `com.apple.SoftwareUpdateNotificationManager` did not. |
| Wait and follow. Safari quit, vo started, Safari opened at 8.0 s | The waiting notice at 0.2 s. Safari started two processes, at 9.5 s and 11.3 s, and each rebuilt the tap (start 0.21 s and 0.23 s). The first buffer came 0.49 s after the second change, and every loop of the Safari text was transcribed from 12.0 s. |
| Rebuild while an app keeps playing. Safari playing, `--speaker-app com.apple.Safari --speaker-app com.google.Chrome`, Chrome opened at 12.0 s | Chrome's new helper rebuilt the tap at 13.8 s. Its first buffer came 0.36 s after the change, so Safari lost about 0.36 s, bridged with silence. Both apps were then transcribed, mixed. |
| Tap start and first buffer | `start=` 0.18 to 0.53 s, first buffer 0.22 to 0.58 s after the start began. The slowest were the first tap of a run. A rebuild while the app played gave its first buffer 0.24 to 0.36 s after the change. |
| Silence clock. `--speaker-app dev.herdr.core`, `afplay` of a clip with 39 ms of trailing silence, and an idle helper that opened a Core Audio client 50 ms after the clip ended, so the tap was rebuilt onto processes that do not play | Without the clock the last utterance came at Ctrl-C, 14.4 s after the clip ended. With it, 0.47 s after. |
| The same clip without the idle helper, with `--speaker-app` and with the global tap, with and without the clock | The last utterance came 0.2 to 0.3 s after the clip ended in all four runs, because a tap that has played keeps delivering zeros. |
| File mode, `--input` of a three-sentence clip, before and after the silence clock | The same three segments with the same times and confidences. The raw bytes differ between any two runs, also of one binary, because the JSONL key order varies per process, so the check compares the records with sorted keys. |
| `--doctor` | 41 processes listed, the two playing ones first. That count included doctor's own process, which a later commit leaves out. `--speaker-app com.example.Missing` gave the not-installed warning. |
| Validation | `--no-speaker`, `--input` and `"com apple"` each gave their `ValidationError`. |

## 6 Risks

- The responsible-pid call is private. If Apple removes it, helper matching by app stops, and only the bundle ID rule is left (Chrome still works, Safari and probably Zoom do not). vo then says so at startup and in `--doctor`.
- The live update needs vo to be its own TCC responsible process. The release build is, after its re-exec. If the re-exec fails, or for a plain `swift build`, vo falls back to the rebuild. Then audio that a new process plays during the rebuild (0.2 to 0.5 s) is lost, and the other processes of the apps go silent for that long. A rebuild requested while `prepare()` still runs waits for it, so with a cold Core ML cache the first 9 s of a new app were lost in the live check of section 7.1.
- A set of `kAudioTapPropertyDescription` makes coreaudiod check the Audio Recording grant itself. If macOS must ask, the prompt waits on screen. vo sets it only on a tap that it has already created and started, so the grant is settled before the first set.
- Matching the terminal's bundle ID takes every sound from that terminal, also from other sessions in it. In the live check another session's process rebuilt the tap once.
- Teams is not tested yet. `LIVE.md` has the manual check with its test call.
- The live update was checked with a debug vo signed with its own test identity, not with the release build. The release build differs only in its bundle ID and optimization.

## 7 Open questions

1. Can a signed vo with its own TCC identity set `kAudioTapPropertyDescription` on a live tap? If yes, a process change needs no rebuild and no gap.

   Answered, yes. vo now updates the live tap and rebuilds only when the set fails (section 4).

   Method. A probe (`/tmp/vo-tap-live/probe`, removed after the work) with an embedded Info.plist (`NSAudioCaptureUsageDescription`, its own bundle ID) and an ad-hoc signature with vo's entitlements, as `scripts/build.sh` does. `--disclaim` re-execs it as its own TCC responsible process, as vo does. Without it the probe runs under the terminal's identity (Herdr), as a plain `swift build` of vo does. Two temporary Chromes played `say` clips in a loop, A only in the left channel and B only in the right. Each variant tapped A's audio helper, then set the tap to A and B. Before the set the right channel had an RMS of 0. "Taken" means that its RMS was above 0 after the set. The gap is the longest time between two IOProc calls across the set. One IO cycle is 10.7 ms.

   | Identity | Private tap | Muted | How the description was set | Aggregate | OSStatus | Taken | Gap |
   |---|---|---|---|---|---|---|---|
   | terminal | yes, no | no, yes | new description, same UUID | running | `'!hog'` | no | 10.7 ms |
   | terminal | yes, no | no, yes | new description, same UUID | stopped, set, started | `'!hog'` | no | 10.7 ms |
   | terminal | yes, no | no, yes | read back, `processes` changed | running, stopped | `'!hog'` | no | 10.7 ms |
   | terminal | yes, no | no, yes | new description, new UUID | running, stopped | `'!hog'` | no | 10.7 ms |
   | own | yes, no | no, yes | new description, same UUID | running, stopped | 0 | yes (RMS 0.10 to 0.13) | 10.7 ms |
   | own | yes, no | no, yes | read back, `processes` changed | running, stopped | 0 | yes, plus an idle process of another Chrome | 10.7 ms |
   | own | yes, no | no, yes | new description, new UUID | running, stopped | 0 | yes | 10.7 ms |
   | own | yes | no | an empty tap, then a new description with B | running | 0 | yes, first IOProc call 0.13 s after the set | none before (no calls) |
   | terminal, own | yes | no | a second tap added to the aggregate (`kAudioAggregateDevicePropertyTapList`) | running | 0 | yes, as a second stream | 67 to 96 ms, one sample time jump |
   | terminal, own | yes | no | a second tap added to the aggregate (`kAudioAggregateDevicePropertyComposition`) | running | 0 | yes, as a second stream | 85 to 96 ms, one sample time jump |

   Each row with two values in a column stands for every combination of them (24 variants per identity). A description read back from the tap is not reliable. After a set of B alone, it read back `processes=[A]` with `bundleIDs=["com.google.Chrome.helper"]`, while the audio was B's. Setting a read-back description resolves those bundle IDs again and took an idle process of Henrique's Chrome. StableBar (<https://github.com/stablebox/StableBar/pull/899>) also sets a new description with the same UUID to follow an app's processes. The aggregate tap list works under either identity, but it adds a stream per tap, which `SpeakerCapture` would have to mix, and the aggregate restarts its IO with a gap. So vo uses the description.

   Live check, debug vo signed with its own test identity (`io.github.henriquebastos.vo-taplive`), `--no-mic --speaker-app com.google.Chrome`, parakeet.

   | Check | Result |
   |---|---|
   | A plays, B opened at 10 s | `Added to the speaker tap.`, `update=0.094` s, no rebuild. Every loop of A's text was transcribed whole across the update. |
   | Only idle Chrome processes tapped, B opened at 10 s (the waiting case) | `update=0.073` s. The first buffer came 11.5 s after the tap started, when B began to play, and B's first loop was transcribed whole, from its first word. |
   | The same with a plain `swift build` (terminal identity) | `update failed status=560492391`, `Rebuilding the speaker tap.`, then a rebuild. The rebuild waited for `prepare()` (20 s, cold Core ML cache), so B's first 9 s were lost. |

   The mixed run (A and B together) also showed that vo's resampler converts the stereo tap to mono without `downmix`, so it takes only the left channel. B's right-only clip was not heard until B played in both channels. The conversion now sets `downmix`, so every channel of a stereo source reaches the engine (`convertBuffer` in `Pipeline.swift`, `ConvertBufferTests`).
2. Which process plays the call audio in Teams, and does the responsible app find it? `LIVE.md` step 3. Zoom is answered. Its main process `us.zoom.xos` plays the call audio, and its helpers (`us.zoom.caphost`, `us.zoom.ZoomClips`, a `com.apple.WebKit.GPU` charged to Zoom) match through the responsible app too.
3. Does an app tap hear the app's output on a device other than the aggregate's clock device, for example a Bluetooth headset while the default output is the built-in speaker? Yes. With AirPods as the default output (the clock) and Zoom's speaker set to the MacBook Pro Speakers, the v0.15.0 release transcribed Zoom's played-back microphone test as "Hello, hello, hello.", with `est_live` 0.593 s.
4. Should `--speaker-app` also accept an app name (`Google Chrome`) and resolve it to a bundle ID through LaunchServices?

   Answered, yes. vo does not link AppKit, so it reads the bundles in `/Applications`, `/System/Applications` and `~/Applications` (and one level of subfolders) with `Bundle(url:)`. A name is the display name, the bundle name or the `.app` file name, with case ignored. The bundle ID of an installed app wins over a name, so every value that worked before keeps its meaning. A name of two apps is a `ValidationError` that lists them, and a value that matches nothing waits as before. The banner and `--doctor` show `zoom.us (us.zoom.xos)`. `/Applications/Safari.app` is a link with the `hidden` flag into the Safari cryptex, so the scan must not skip hidden files. Teams is not installed here, so its name was checked only in the tests.
5. Do Henrique's readers want the app named in each JSONL record, or one channel per app?

## 8 Draft issue for k1LoW/vo

Not planned. Henrique does not plan to propose `--speaker-app` to k1LoW/vo, so the draft is kept only as a summary of the design.

> **Title:** Capture one app's audio on the speaker channel (`--speaker-app`)
>
> **Motivation.** The speaker channel taps the whole system output. During a meeting that also takes notification sounds, a video in another tab, or a `say` from a terminal, and they end up in the transcript. I would like to transcribe only the meeting app, or only the browser.
>
> **Design.** A repeatable `--speaker-app BUNDLE_ID` makes the speaker tap a `CATapDescription(stereoMixdownOfProcesses:)` of that app's audio processes, mixed into the one speaker channel, so the JSONL schema does not change. The app usually plays through a helper, so a process counts when its own bundle ID is the ID or under it (`com.google.Chrome.helper`), or when the app is its responsible process (Safari plays through `com.apple.WebKit.GPU`, which every WebKit app has, and only the responsible process tells Safari's from Mail's). `CATapDescription.bundleIDs` cannot do this. On macOS 26.6 it resolved to one process only, and process restore, which is on by default, re-added a new process with the same bundle ID from another app. vo watches `kAudioHardwarePropertyProcessObjectList` instead, waits when the app plays nothing yet, and rebuilds the tap through the existing device-follow rebind when the app starts a new audio process (0.2 to 0.5 s). Setting `kAudioTapPropertyDescription` on a live tap returned `kAudioDevicePermissionsError`, so a rebuild was the only way I found. `vo --doctor` lists the processes that have opened audio, with their bundle IDs and apps. A branch with the change, its tests and the measurements is ready.
>
> **The private call.** The responsible process comes from `responsibility_get_pid_responsible_for_pid`, resolved with `dlsym`, as `Responsibility.swift` does for the disclaim call. Without the symbol vo falls back to the bundle ID rule and says so.
>
> **Question.** Do you want this in vo? If yes, would you prefer the flag as described, or app selection in the `--select-device` picker as well?
