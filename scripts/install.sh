#!/usr/bin/env bash
# Build the signed release binary with scripts/build.sh and install it as
# ${PREFIX:-~/.local}/bin/escuta. Consumers such as Prosa run that path, so it
# changes only when this script runs. ESCUTA_CODESIGN_IDENTITY passes to build.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PREFIX="${PREFIX:-$HOME/.local}"
DEST_DIR="$PREFIX/bin"
DEST="$DEST_DIR/escuta"

"$ROOT/scripts/build.sh"

BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/escuta"
/usr/bin/codesign --verify --strict "$BIN_PATH"

mkdir -p "$DEST_DIR"
# Copy next to the target and rename, so a running escuta keeps its file and the
# kernel never sees a signed binary change in place.
TMP="$(mktemp "$DEST_DIR/.escuta.XXXXXX")"
trap 'rm -f "$TMP"' EXIT
cp "$BIN_PATH" "$TMP"
chmod 0755 "$TMP"
mv -f "$TMP" "$DEST"
trap - EXIT

/usr/bin/codesign --verify --strict "$DEST"
echo ">> installed: $DEST ($("$DEST" --version))"
