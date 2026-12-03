# Releasing this fork

Releases belong to `henriquebastos/escuta`. The fork's `release` workflow runs on pushed `v*` tags or a manual dispatch with an existing tag, and only in that repository. Only plain `vX.Y.Z` tags are accepted. Upstream's tagpr automation remains enabled only in `k1LoW/vo`.

The GitHub repository is still named `henriquebastos/vo` until it is renamed. Until then the workflow does not run, so do not push a tag before the rename. After the rename, run `git remote set-url origin https://github.com/henriquebastos/escuta.git`.

## Prepare a release

1. Set the version in `Sources/App/CLI.swift` and both `CFBundleVersion` and `CFBundleShortVersionString` in `Resources/Info.plist` to the same value without the `v` prefix. Keep the fork's bundle identifier `io.github.henriquebastos.escuta`.
2. In the README, update the pinned install commands to the new version. The first release named `escuta` adds them back to the Release binaries section, with the `escuta_vX.Y.Z_darwin_arm64.tar.gz` archive, because the README has none until then. Preserve the license and historical changelog.
3. On an Apple Silicon Mac with macOS 26+ and Xcode 26 or later, run `./scripts/test.sh` and `./scripts/build.sh`. Check the diff and commit the release changes to `main`.
4. Push that commit and a new version tag to the fork. Confirm that `origin` points to `henriquebastos/escuta` before running these commands. Use the following commands only after committing the version changes, with the new version for `vX.Y.Z`.

```sh
git remote -v
git push origin main
git tag vX.Y.Z
git push origin vX.Y.Z
```

The workflow resolves the tag to a commit SHA and checks out that commit on a `macos-26` runner (macOS 26, Apple silicon, Xcode 26). It verifies that the tag still points to that commit before upload and publication. It runs tests and the signed release build, and checks the version, plist versions, architecture, signature, help and doctor output with an isolated config path. It packages `escuta`, `LICENSE` and `README.md` as `escuta_vVERSION_darwin_arm64.tar.gz`, verifies its `.sha256` checksum and extracted binary, and uploads both files to a draft release before publishing. No signing secrets are required for the ad-hoc signature. These binaries are not notarized.

## Retry safely

If the workflow fails, inspect the failed step in Actions. Re-run the failed job, or dispatch the `release` workflow from `main` with the same existing tag. The workflow never creates a tag. Runs for the same tag are serialized and do not cancel an active run.

An existing draft release can be retried, replacing its two assets before publication. A published release is immutable for this workflow, which refuses to replace its assets or edit it. Do not manually publish a draft while its workflow is running. If the release is already published, inspect it rather than retrying publication. If its contents need changing, make a new version and tag instead of moving or reusing the old tag.

## Changes for the next release

List here what a user of the next release must know, and move it to the release notes when you tag.

- In JSONL mode, stdout is a stream of typed records (`docs/componentization.md`, 7.2.7). Every record has `"v":1` and a `type`, a segment is `type:"segment"`, and the last record is always `end`. A reader that took every line as a segment must now read only `type == "segment"`. `--events` selects the types.
- stderr notices have the form `escuta: <level>: <message> [<code>]`. The trace lines keep their fields, with the new prefix (see the rename below).
- `--transcript` on a directory now ends with an `error` and an `end` record and exit status 1. Before, the program wrote the message to stdout and exited 0.
- A declined overwrite of the `--transcript` file now exits with status 1 and the code `transcript-exists`. Before, it exited 0. In JSONL mode the overwrite question goes to stderr.
- SIGTERM drains as Ctrl-C does, and the launcher forwards SIGINT too.
- vo is now Escuta. The command, its files and its variables have new names, and the old names stop working at once. There is no `vo` link and no `VO_*` alias. The JSONL records do not change, and `"v"` stays 1.
  - The binary is `escuta`, and the release archive is `escuta_vVERSION_darwin_arm64.tar.gz`. The rename is a breaking change, so the next version is a minor bump at least.
  - The environment variables are `ESCUTA_CONFIG`, `ESCUTA_TRACE`, `ESCUTA_TRACE_VAD`, `ESCUTA_TRACE_LEVEL`, `ESCUTA_TRACE_REALTIME` and `ESCUTA_TAP_EXCLUDE_PIDS`. `scripts/build.sh` reads `ESCUTA_CODESIGN_IDENTITY`.
  - The config file is `${XDG_CONFIG_HOME:-~/.config}/escuta/config.json`. Move an existing `~/.config/vo/config.json` there by hand once.
  - stderr notices start with `escuta:`, and the trace lines with `escuta trace`. The fields after the prefix do not change.
  - The temporary transcript is `escuta-<stamp>-<pid>.jsonl`, and the save prompt suggests `./escuta-<stamp>.jsonl`. Audio MIDI Setup shows the tap devices as `escuta-system-tap` and `escuta-app-tap`.
  - In `examples/`, engine-rs reads `ENGINE_RS_MODEL` and `ENGINE_RS_WHISPER_MODEL`, and fix-words reads `FIX_WORDS`. The bench scripts read `BENCH_BIN`, `BENCH_CORPUS`, `BENCH_DIR` and `BENCH_RUNS`.
  - `scripts/install.sh` builds the signed binary and installs it as `${PREFIX:-~/.local}/bin/escuta`.
- The bundle identifier is `io.github.henriquebastos.escuta`. Before the first run of the new binary, know these effects.
  - macOS asks again for Microphone, Speech Recognition and Audio Recording, because the grants belong to the bundle identifier.
  - Core ML compiles the models again on the first run, because its compile cache is under `~/Library/Caches/<bundle identifier>`. This takes about 16 s for `parakeet`, about 22 s for `whisperkit` with `small`, and about 190 s for a large-v3 turbo model. The model files in the FluidAudio and Hugging Face caches stay, so nothing downloads again.
  - The old TCC entries (`io.github.henriquebastos.vo`, `io.github.k1low.vo`) and the old caches (`~/Library/Caches/io.github.henriquebastos.vo`, `io.github.henriquebastos.vo-taplive`, `io.github.k1low.vo`, `vo` and `vo-*`) stay. Remove them only with the owner's approval (`tccutil reset`, `rm -rf`).
- The programs that run Escuta change in this order.
  1. Merge the rename. Run `scripts/install.sh`, then check `~/.local/bin/escuta --version` and one short live run, with the new permission prompts.
  2. Change Prosa in one step. It reads the `ready` and `level` records from stdout with `--events default,level`, stops setting `VO_TRACE*` and parsing trace lines, and runs `~/.local/bin/escuta`. Until Prosa changes, do not rebuild `~/me/code/vo/.build/release/vo`, which it runs now.
  3. Change vo-advisor. It reads records by `type`, sets the `ESCUTA_*` variables instead of the `VO_*` ones, and runs `~/.local/bin/escuta` by default. Its own `VO_*` names stay.
  4. Rename the GitHub repository to `henriquebastos/escuta` when the owner approves it, then set the `origin` URL (see the top of this file). Push no tag before the rename.
