# Releasing this fork

Releases belong to `henriquebastos/vo`. The fork's `release` workflow runs on pushed `v*` tags or a manual dispatch with an existing tag. Only plain `vX.Y.Z` tags are accepted. Upstream's tagpr automation remains enabled only in `k1LoW/vo`.

## Prepare a release

1. Set the version in `Sources/vo/Vo.swift` and both `CFBundleVersion` and `CFBundleShortVersionString` in `Resources/Info.plist` to the same value without the `v` prefix. Keep the fork's bundle identifier `io.github.henriquebastos.vo`.
2. Update the pinned download version in the README. Preserve the license and historical changelog.
3. On an Apple Silicon Mac with macOS 26+ and Xcode 26 or later, run `./scripts/test.sh` and `./scripts/build.sh`. Check the diff and commit the release changes to `main`.
4. Push that commit and a new version tag to the fork. Confirm that `origin` points to `henriquebastos/vo` before running these commands. For the first fork release, use the following commands only after committing the version changes.

```sh
git remote -v
git push origin main
git tag v0.15.0
git push origin v0.15.0
```

The workflow resolves the tag to a commit SHA and checks out that commit on a `macos-26` runner (macOS 26, Apple silicon, Xcode 26). It verifies that the tag still points to that commit before upload and publication. It runs tests and the signed release build, and checks the version, plist versions, architecture, signature, help and doctor output with an isolated config path. It packages `vo`, `LICENSE` and `README.md` as `vo_vVERSION_darwin_arm64.tar.gz`, verifies its `.sha256` checksum and extracted binary, and uploads both files to a draft release before publishing. No signing secrets are required for the ad-hoc signature. These binaries are not notarized.

## Retry safely

If the workflow fails, inspect the failed step in Actions. Re-run the failed job, or dispatch the `release` workflow from `main` with the same existing tag. The workflow never creates a tag. Runs for the same tag are serialized and do not cancel an active run.

An existing draft release can be retried, replacing its two assets before publication. A published release is immutable for this workflow, which refuses to replace its assets or edit it. Do not manually publish a draft while its workflow is running. If the release is already published, inspect it rather than retrying publication. If its contents need changing, make a new version and tag instead of moving or reusing the old tag.

## Changes for the next release

List here what a user of the next release must know, and move it to the release notes when you tag.

- In JSONL mode, stdout is a stream of typed records (`docs/componentization.md`, 7.2.7). Every record has `"v":1` and a `type`, a segment is `type:"segment"`, and the last record is always `end`. A reader that took every line as a segment must now read only `type == "segment"`. `--events` selects the types.
- stderr notices have the form `vo: <level>: <message> [<code>]`. The `vo trace` lines do not change.
- `--transcript` on a directory now ends with an `error` and an `end` record and exit status 1. Before, vo wrote the message to stdout and exited 0.
- A declined overwrite of the `--transcript` file now exits with status 1 and the code `transcript-exists`. Before, it exited 0. In JSONL mode the overwrite question goes to stderr.
- SIGTERM drains as Ctrl-C does, and the launcher forwards SIGINT too.
