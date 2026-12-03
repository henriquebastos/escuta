#!/usr/bin/env bash
# Bench an engine on the realistic corpus in docs/bench/corpus.json: WER, segments,
# forced and mid-phrase cuts, and live latency per clip.
#
# Usage: scripts/bench-corpus.sh [--label NAME] [--no-paced] [--engine ENGINE] [--engine-option KEY=VALUE]...
#   --label          name of this config, and of its output directory (default "default").
#   --no-paced       skip the runs paced at real time, so no latency, about 10x faster.
#   --engine         the --engine value of every run (default parakeet). Empty, Forced,
#                    No stop and Off-reference come from the utterance trace of the
#                    engines that cut with Silero VAD (parakeet, whisperkit), so they
#                    read 0 for another engine, which gets WER, segments and latency.
#   --engine-option  pass KEY=VALUE to every run. Repeatable.
# Env: BENCH_BIN (binary, default .build/debug/escuta), BENCH_CORPUS (the audio, default
#      /tmp/escuta-corpus), BENCH_DIR (work dir, default /tmp/escuta-bench-corpus).
#
# Each clip runs once unpaced under ESCUTA_TRACE=1, for the text and the cuts, and once
# under ESCUTA_TRACE=1 ESCUTA_TRACE_REALTIME=1, for latency. Outputs go to
# $BENCH_DIR/<label>/, never to the repository. The report covers this label. To
# compare configs, pass several label directories to the helper:
#   scripts/bench-corpus.py docs/bench/corpus.json /tmp/escuta-bench-corpus/{a,b}
# The audio is not committed. docs/bench/parakeet-endpointing.md says how to make it
# (it says VO_CORPUS, now BENCH_CORPUS).
# ESCUTA_CONFIG points at a file that does not exist, so a user config never changes the
# numbers.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BENCH_BIN="${BENCH_BIN:-$ROOT/.build/debug/escuta}"
CORPUS="${BENCH_CORPUS:-/tmp/escuta-corpus}"
WORK="${BENCH_DIR:-/tmp/escuta-bench-corpus}"
MANIFEST="$ROOT/docs/bench/corpus.json"
LABEL=default
PACED=1
ENGINE=parakeet
OPTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --label) LABEL="$2"; shift ;;
        --no-paced) PACED=0 ;;
        --engine) ENGINE="$2"; shift ;;
        --engine-option) OPTS+=(--engine-option "$2"); shift ;;
        *) echo "unknown argument: $1" >&2; exit 64 ;;
    esac
    shift
done
OUT="$WORK/$LABEL"
mkdir -p "$OUT"
export ESCUTA_CONFIG="$WORK/no-config.json"
rm -f "$ESCUTA_CONFIG"

# "<file id> <lang>" for every clip and every variant of a clip.
clips() {
    jq -r '.clips[] | "\(.id) \(.lang)"' "$MANIFEST"
    jq -r '. as $m | .variants | to_entries[] | select(.key != "applied_to") | .key as $v
        | $m.variants.applied_to[] as $id | $m.clips[] | select(.id == $id) | "\(.id).\($v) \(.lang)"' "$MANIFEST"
}

# Without any clip the report would be empty, which reads like a run with no output.
found=0
while read -r clip _; do
    if [ -f "$CORPUS/$clip.wav" ]; then found=1; fi
done < <(clips)
if [ "$found" = 0 ]; then
    echo "bench-corpus: no clip of $MANIFEST is in $CORPUS. Set BENCH_CORPUS to the folder of the WAV files." >&2
    exit 1
fi

echo "- $LABEL: binary $BENCH_BIN, engine $ENGINE, options: ${OPTS[*]+${OPTS[*]}}" >&2
clips | while read -r clip lang; do
    wav="$CORPUS/$clip.wav"
    if [ ! -f "$wav" ]; then
        echo "  missing $wav, skipped" >&2
        continue
    fi
    echo "  $clip" >&2
    # `${a[@]+...}` because bash 3.2 treats an empty array as unbound under set -u.
    env ESCUTA_TRACE=1 "$BENCH_BIN" --engine "$ENGINE" --src "$lang" ${OPTS[@]+"${OPTS[@]}"} \
        --input "$wav" --json > "$OUT/$clip.jsonl" 2> "$OUT/$clip.err" < /dev/null
    if [ "$PACED" = 1 ]; then
        env ESCUTA_TRACE=1 ESCUTA_TRACE_REALTIME=1 "$BENCH_BIN" --engine "$ENGINE" --src "$lang" ${OPTS[@]+"${OPTS[@]}"} \
            --input "$wav" --json > "$OUT/$clip.paced.jsonl" 2> "$OUT/$clip.paced.err" < /dev/null
    fi
done

python3 "$ROOT/scripts/bench-corpus.py" "$MANIFEST" "$OUT"
