# A speaker source for one app

Status: investigation and throwaway prototype on branch `app-tap` (from main 5da44af). Not for merge as is.

The question is whether vo can transcribe the audio of one app, for example a meeting app or a browser, instead of the whole system output, and how vo should expose that.

The short answer is yes. A Core Audio tap of the app's own process objects isolates its audio cleanly. vo must find those processes itself, because the app's audio usually comes from a helper process, and the matching that macOS 26 offers in `CATapDescription` is not safe enough. The existing device-follow rebind can rebuild the tap when the app's process set changes, and the rebuild cost was hidden in every test.

## 1 Environment and method

- macOS 26.6.2 (25G83), Apple Silicon, Swift 6.4. Debug build only, under the terminal's TCC identity (Herdr), which already has the Audio Recording grant. Every tap delivered audio, so the grant applied. I did not see the screen, but a pending TCC prompt would give silent buffers, and no run was silent.
- All test audio was public. `say` generated two clips, `chrome.wav` (voice Samantha, "This is the Chrome browser speaking. Apples and oranges grow in the orchard. The quick brown fox jumps over the lazy dog.") and `other.wav` (voice Daniel, "Here is a different voice from another app. Mountains rivers and seven blue bicycles."). A local HTML page played each one in a loop.
- Chrome ran as separate instances with temporary profiles (`open -na "Google Chrome" --args --user-data-dir=/tmp/... --autoplay-policy=no-user-gesture-required`), so the user's own Chrome was not touched. launchd started them, so their responsibility is the same as a normal Chrome launch. Safari was not running before the test. It opened the local page in the background and was quit with SIGTERM afterwards.
- Two probes under `/tmp/vo-app-tap` (removed after the work). `probe` lists `kAudioHardwarePropertyProcessObjectList` with pid, bundle ID, parent pid, responsible pid and path, and `IsRunning`, `IsRunningOutput`, `IsRunningInput`. Its watch mode adds property listeners and also polls every 50 ms. `tapprobe` builds a process tap and an aggregate as `SpeakerCapture` does and prints the RMS every 0.25 s.
- Not tested. Zoom (a call is private content, and its test speaker needs UI clicks), Teams (not installed), Music (playing a file in Music adds it to the library).

## 2 Findings about process objects

### 2a Which process plays the audio

| Source | Process that outputs audio | `kAudioProcessPropertyBundleID` | Parent pid | Responsible pid |
|---|---|---|---|---|
| Chrome 158, `<audio>` in a page | `Google Chrome Helper (Aperitif)`, Chrome's audio service | `com.google.Chrome.helper` | Chrome main | Chrome main |
| Safari 26 | `com.apple.WebKit.GPU` XPC service | `com.apple.WebKit.GPU` | 1 (launchd) | Safari |
| WKWebView in a CLI tool | `com.apple.WebKit.GPU` | `com.apple.WebKit.GPU` | 1 | the terminal (`herdr-core`) |
| `afplay`, `say` from a terminal | `/usr/bin/afplay`, `/usr/bin/say` | empty | the shell | the terminal (`dev.herdr.core`) |
| Zoom (not tested) | expected in `zoom.us` or a helper app | helpers are `us.zoom.CptHost`, `us.zoom.aomhost`, `us.zoom.caphost`, `us.zoom.airhost`, the app is `us.zoom.xos` | | |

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
- The process list of a live tap cannot be changed from vo. `AudioObjectIsPropertySettable` says `kAudioTapPropertyDescription` is settable, but every set returned `'!hog'` (560492391, `kAudioDevicePermissionsError`). That includes a set of the unchanged description, a changed copy of the read-back description, a public and a private tap, a stopped aggregate and a tap without an aggregate. A change needs a new tap and aggregate. It is not known whether a signed binary with its own TCC identity (the release vo) may set it.
- An IOProc gets no callback while no tapped process has run output since the tap started. This was so for an empty tap, a tap of an idle process, and a global tap that excluded the only two playing processes. After a tapped process exited, the tap kept delivering zero buffers.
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

## 4 Proposal

### 4a Interface

- `--speaker-app BUNDLE_ID`, repeatable. The speaker channel then mixes only the audio of those apps. One tap mixes all given apps into the one speaker channel.
- Matching. A process belongs to an app when its bundle ID or its responsible app's bundle ID is the given ID or a dot-separated child of it (`com.google.Chrome` takes `com.google.Chrome.helper`, never `com.google.Chromium`). vo's own pid never matches. vo never uses `CATapDescription.bundleIDs` or process restore.
- Not running or not playing yet. Wait and follow. vo starts with an empty tap, writes one stderr notice (`vo: waiting for com.google.Chrome to play audio`), and rebuilds when a matching process appears. A meeting app often starts after vo. If no installed app has the bundle ID (`LSCopyApplicationURLsForBundleIdentifier`), vo warns once, because the ID is probably a typo, but does not fail, since a CLI tool or an unbundled helper can still match through its responsible app.
- Rebuild rule. Rebuild only when a matching pid is added. An exited process only goes silent in the tap. The notice says that the app's audio processes changed, not the device.
- `--speaker-pid PID` is not recommended for the first version. Pids are short-lived and the one current user, the test harness, already has `VO_TAP_EXCLUDE_PIDS`. It can come later as "this pid and every process it is responsible for".
- `--doctor` lists the audio processes, with pid, bundle ID, responsible app and bundle ID, and running output or input, and marks the ones that each `--speaker-app` would match. In JSON this is an `audioProcesses` array. This is how a user finds the bundle ID to pass.
- `VO_TAP_EXCLUDE_PIDS` keeps its meaning, never in the speaker channel. With `--speaker-app`, vo removes those pids from the matched set.
- `--select-device` picks the output device that anchors the aggregate, so with `--speaker-app` it picks only the clock. A process tap without a `deviceUID` takes the app's output on any device. This is from the API documentation and was not tested with two devices. `CATapDescription(processes:deviceUID:stream:)` could restrict the tap to one device, but nobody asked for that.
- `--no-speaker` with `--speaker-app`, and `--input` with `--speaker-app`, are `ValidationError`s, as for the other capture flags.
- Two-channel runs stay mic plus speaker. The mic still hears the app when it plays out loud, as today.
- The JSONL `channel` stays `speaker`, so vo-dictate and other readers keep working, and the TTY label stays `[spk]`. The banner names the apps (`listening on mic + com.google.Chrome`). A per-app field in each record, or one channel per app, can come later if someone needs it. One channel per app means new `AudioChannel` cases and one tap per app.
- A config key such as `defaults.speaker-app` is not needed in the first version.

### 4b Upstream

k1LoW/vo could accept it. The flag is opt-in, the default output does not change, the feature uses the process-tap API that vo already depends on (macOS 26 only), and upstream already resolves a private responsibility call with `dlsym`. Two things can stop it. The responsible-pid lookup is a second private call, and the maintainer may want app selection in an interactive picker like `--select-device`. Open an issue upstream with this document's findings before writing the pull request. `VO_TAP_EXCLUDE_PIDS` exists only in this fork, so the upstream version must not depend on it.

### 4c Risks

- The responsible-pid call is private. If Apple removes it, helper matching by app stops, and only the bundle ID prefix is left (Chrome still works, Safari and probably Zoom do not). vo must then say so in `--doctor` and in a notice, not go silent.
- Audio that starts less than about 0.3 s after its process object appears is lost until the tap is rebuilt. The objects seen here appeared 0.6 to 2 s before their output. Building the new tap before stopping the old one would remove the gap for processes that keep playing, but the resampler would then see overlapping buffers from two taps, so that needs a switch at the new tap's first buffer.
- The engine gets no samples while no tapped process runs output. The resampler bridges the gap with silence when the next buffer comes, so offsets stay right, but an utterance whose app stops its output stream right at the end of speech stays open until the next sound from that app, or until Ctrl-C. The global tap has the same behaviour when the whole system is silent (a global tap that excluded the only playing processes got no callback). A silence clock in the resampler, which feeds silence when no buffer came for some hundred milliseconds, fixes both. It is a separate change.
- Matching by the terminal's bundle ID takes every sound from that terminal, also from other sessions in it. This is visible in `--doctor`, but it can surprise.
- Meeting apps were not tested. Zoom, Teams and Google Meet in a browser can play call audio from a process that the rules here do not expect.
- Process taps of other apps need the same Audio Recording grant as today. No new TCC grant was seen, but the release build was not tested.

### 4d Open questions

1. Can a signed vo with its own TCC identity set `kAudioTapPropertyDescription` on a live tap? If yes, a process change needs no rebuild and no gap.
2. Which process plays the call audio in Zoom and in Teams, and does the responsible app find it? This needs a test call that Henrique runs.
3. Does an app tap hear the app's output on a device other than the aggregate's anchor, for example a Bluetooth headset while the default output is the built-in speaker?
4. Should `--speaker-app` also accept an app name (`Google Chrome`) and resolve it to a bundle ID through LaunchServices?
5. Is the JSONL `channel` value `speaker` right for Henrique's readers, or do they want the app named in each record?

### 4e Cost of a production version

About 1 to 1.5 days of agent work, plus one manual session with Henrique for a meeting app.

| Part | Size | Unit tests without TCC |
|---|---|---|
| Process listing, matching, add-only rebuild decision, notices (`AppTap.swift`) | about 250 lines | Matching with recorded process shapes (Chrome helper, WebKit GPU per app, Zoom helper, terminal tools, dot boundary, own pid), the rebuild decision (added pid yes, removed pid no, idle process), the `VO_TAP_EXCLUDE_PIDS` subtraction |
| `--speaker-app` flag, validation, banner, `SpeakerCapture` and `Pipeline` plumbing | about 80 lines | Flag parsing and every rejected combination (`--no-speaker`, `--input`, an empty ID) |
| `--doctor` text and JSON | about 100 lines | The JSON shape and the match marks from a fake process list |
| Rebind on a process change in a live session | reuse | `ReadyOverlapTests`-style test with a fake `LiveCapture` whose `onDeviceLost` fires, checking that the session continues and offsets stay aligned |
| CLAUDE.md, README, this document trimmed to the findings | | |

The Core Audio calls (the list, the responsible pid, the tap) stay covered only by a manual check, as for the current speaker tap. The silence clock is a separate change of about half a day with its own resampler tests.
