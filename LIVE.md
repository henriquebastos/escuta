# Live checks

Some Escuta behaviour needs real devices, TCC grants and other apps, so no unit test covers it. Do these checks by hand after a change to the area. Use only public test audio. Do not capture a real call, a message or a private recording.

## `--speaker-app`

`docs/app-tap.md` records the design and the numbers of the last check.

### 1 Two apps, one captured

1. Make two clips with different text.

   ```sh
   mkdir -p /tmp/escuta-live && cd /tmp/escuta-live
   say -v Samantha -o a.aiff "This is the Chrome browser speaking. Apples and oranges grow in the orchard."
   say -v Daniel -o b.aiff "Here is a different voice from another app. Mountains rivers and seven blue bicycles."
   afconvert -f WAVE -d LEI16@16000 a.aiff a.wav && afconvert -f WAVE -d LEI16@16000 b.aiff b.wav
   printf '<audio src="a.wav" autoplay loop></audio>' > a.html
   printf '<audio src="b.wav" autoplay loop></audio>' > b.html
   ```

2. Play `a.html` in a Chrome with a temporary profile, so your own Chrome is not touched, and `b.html` in Safari.

   ```sh
   open -na "Google Chrome" --args --user-data-dir=/tmp/escuta-live/chrome --no-first-run --autoplay-policy=no-user-gesture-required file:///tmp/escuta-live/a.html
   open -g -a Safari file:///tmp/escuta-live/b.html
   ```

3. Run `ESCUTA_TRACE=1 escuta --no-mic --src en-US --speaker-app "Google Chrome"` for 30 s. The banner must show `Google Chrome (com.google.Chrome)`. Only the Chrome text must appear. While it runs, `say "The purple elephant dances on the roof"` in the terminal must not appear.
4. Do the same with `--speaker-app com.apple.Safari`. Only the Safari text must appear.

### 2 The app starts after Escuta

1. Quit Safari.
2. Run `ESCUTA_TRACE=1 escuta --no-mic --src en-US --speaker-app Safari`. Stderr must say `no audio process of Safari (com.apple.Safari) is running yet`.
3. Open `b.html` in Safari. Stderr must say `Safari (com.apple.Safari) started audio process ... Added to the speaker tap.`, and the Safari text must appear from its first word. A plain `swift build` says `Rebuilding the speaker tap.` instead, because it runs under the terminal's permissions.

### 3 A meeting app

This check finds out which process plays a meeting app's call audio. Use only the app's own test sound or test call. No other person is needed. Zoom's test meeting plays back what you say, which is the same path as a remote participant's voice.

1. Zoom: open **Settings > Audio** and click **Test Speaker**, or join the test meeting at <https://zoom.us/test>. Teams: open **Settings > Devices** and click **Make a test call**.
2. While the test sound plays, run `escuta --doctor --speaker-app zoom.us` (Zoom) or `escuta --doctor --speaker-app "Microsoft Teams"` (Teams). The last lines must show the bundle ID of the name, `us.zoom.xos` or `com.microsoft.teams2`. In the **Audio processes** list, note the process with `●` in the `out` column, its bundle ID and its app. The last lines show which pids `--speaker-app` takes.
3. Run `ESCUTA_TRACE=1 escuta --no-mic --speaker-app zoom.us` (or `"Microsoft Teams"`) during the test. In Zoom's microphone test, say a short sentence. Zoom plays it back, and Escuta must transcribe the playback. Use headphones, so the playback cannot reach the mic.
4. Record in `docs/app-tap.md` which process played, its bundle ID and responsible app, and whether step 3 transcribed. If no pid matched in step 2, record the bundle ID of the playing process, since `--speaker-app` must then take that ID.

### 4 Clean up

Quit the temporary Chrome and Safari, and remove `/tmp/escuta-live`.
