#!/usr/bin/env bash
# Bench Escuta's engines on the same generated speech, per engine and language:
# text per sentence, whole-file wall time, start-up times (prepare + ready), and
# live latency from a run paced at real time (ESCUTA_TRACE_REALTIME).
#
# Usage: scripts/bench.sh [--cold] [--engine-option KEY=VALUE]... [--sweep KEY=V1,V2,...]
#   --cold           remove the binary's CoreML compile cache first, so the
#                    first parakeet run pays the on-device model compile again.
#   --engine-option  pass KEY=VALUE to every parakeet run. Repeatable. apple has no
#                    options, so it never gets one.
#   --sweep          instead of the full bench, run parakeet paced at real time once
#                    per value of KEY and language, and print one table row per run.
#                    It reuses the WAVs already in the work dir and makes them only
#                    when they are missing.
# Env: BENCH_BIN (binary, default .build/debug/escuta), BENCH_DIR (work dir, default
#      /tmp/escuta-bench), BENCH_RUNS (unpaced runs per pair, default 3).
# The WAVs stay in the work dir; nothing is written to the repository. ESCUTA_CONFIG
# points at a file that does not exist, so a user config never changes the numbers.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BENCH_BIN="${BENCH_BIN:-$ROOT/.build/debug/escuta}"
WORK="${BENCH_DIR:-/tmp/escuta-bench}"
RUNS="${BENCH_RUNS:-3}"
COLD=0
PARAKEET_OPTS=()
SWEEP=""
while [ $# -gt 0 ]; do
    case "$1" in
        --cold) COLD=1 ;;
        --engine-option) PARAKEET_OPTS+=(--engine-option "$2"); shift ;;
        --sweep) SWEEP="$2"; shift ;;
        *) echo "unknown argument: $1" >&2; exit 64 ;;
    esac
    shift
done
mkdir -p "$WORK"
export ESCUTA_CONFIG="$WORK/no-config.json"
# stdout carries typed records. Only the segments count, and a record from before the
# types has none.
SEGMENTS='select((.type // "segment") == "segment")'
rm -f "$ESCUTA_CONFIG"

# Sentences per WAV. A run that finalizes more segments split a sentence, and one
# that finalizes fewer merged two.
SENTENCES=5

PAUSE="[[slnc 1500]]"

# Numbers are mixed on purpose: spelled out ("twenty five") and digits ("1999"),
# to show what each engine's output does with them. Escuta ships no text normalizer.
# The last sentence pauses mid-sentence (commas and a 350 ms gap) to show whether
# the VAD splits it.
EN_TEXT="Good morning everyone, and thank you for joining the quarterly review today. $PAUSE \
I was born in 1999 and I am twenty five years old. $PAUSE \
Our revenue grew by twelve percent, reaching three point five million dollars. $PAUSE \
Please send the final report before Friday at five thirty. $PAUSE \
When the project ends, [[slnc 350]] we will review the budget, the schedule, and the team. $PAUSE"
PT_TEXT="Bom dia a todos, e obrigado por participarem da reunião trimestral de hoje. $PAUSE \
Eu nasci em 1999 e tenho vinte e cinco anos. $PAUSE \
A nossa receita cresceu doze por cento e chegou a três vírgula cinco milhões de reais. $PAUSE \
Por favor, envie o relatório final antes de sexta-feira às cinco e meia. $PAUSE \
Quando o projeto terminar, [[slnc 350]] vamos revisar o orçamento, o cronograma e a equipe. $PAUSE"

voice_for() {
    local wanted="$1" locale="$2"
    if say -v '?' | awk '{print $1}' | grep -qx "$wanted"; then
        echo "$wanted"
    else
        say -v '?' | awk -v loc="$locale" '$0 ~ loc {print $1; exit}'
    fi
}

make_wav() {
    local lang="$1" voice="$2" text="$3"
    say -v "$voice" -o "$WORK/$lang.aiff" "$text"
    afconvert -f WAVE -d LEI16@16000 "$WORK/$lang.aiff" "$WORK/$lang.wav"
    rm -f "$WORK/$lang.aiff"
}

EN_VOICE="$(voice_for Samantha en_US)"
PT_VOICE="$(voice_for Luciana pt_BR)"
if [ -z "$SWEEP" ] || [ ! -f "$WORK/en-US.wav" ] || [ ! -f "$WORK/pt-BR.wav" ]; then
    make_wav en-US "$EN_VOICE" "$EN_TEXT"
    make_wav pt-BR "$PT_VOICE" "$PT_TEXT"
fi

if [ "$COLD" = 1 ]; then
    # Core ML keeps the compiled models under the bundle id of a binary with an
    # embedded Info.plist (scripts/build.sh), else under the executable name. grep
    # reads all of otool's output, because grep -q would exit early and, under
    # pipefail, otool's SIGPIPE would pick the wrong folder.
    if otool -l "$BENCH_BIN" | grep __info_plist >/dev/null; then
        CACHE_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ROOT/Resources/Info.plist")"
    else
        CACHE_NAME="$(basename "$BENCH_BIN")"
    fi
    rm -rf "$HOME/Library/Caches/$CACHE_NAME/com.apple.e5rt.e5bundlecache"
fi

# Prints "min median max" of the numbers on stdin, or "n/a".
stats() {
    sort -n | awk '{v[NR]=$1} END {
        if (NR == 0) { print "n/a"; exit }
        m = (NR % 2) ? v[(NR+1)/2] : (v[NR/2] + v[NR/2+1]) / 2
        printf "%.3f %.3f %.3f\n", v[1], m, v[NR]
    }'
}

field() { sed -n "s/.* $1=\([0-9.]*\).*/\1/p"; }

echo "# Escuta bench $(date '+%Y-%m-%d %H:%M')"
echo
echo "- machine: $(sysctl -n machdep.cpu.brand_string), $(( $(sysctl -n hw.memsize) / 1073741824 )) GB"
echo "- macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "- binary: $BENCH_BIN"
echo "- voices: en-US $EN_VOICE, pt-BR $PT_VOICE"
for lang in en-US pt-BR; do
    echo "- $lang.wav: $(afinfo "$WORK/$lang.wav" | sed -n 's/estimated duration: \([0-9.]*\).*/\1/p') s"
done
# `${a[@]+...}` because bash 3.2 treats an empty array as unbound under set -u.
echo "- parakeet options: ${PARAKEET_OPTS[*]+${PARAKEET_OPTS[*]}}"

if [ -n "$SWEEP" ]; then
    key="${SWEEP%%=*}"
    echo
    echo "## parakeet $key sweep, paced at real time"
    echo
    echo "| $key | Lang | Segments | Split | Latency min / median / max (s) | Silence wait median (s) |"
    echo "|---|---|---|---|---|---|"
    details=""
    for lang in en-US pt-BR; do
        for value in $(echo "${SWEEP#*=}" | tr ',' ' '); do
            tag="sweep-$key-$value-$lang"
            env ESCUTA_TRACE=1 ESCUTA_TRACE_REALTIME=1 "$BENCH_BIN" --engine parakeet --src "$lang" \
                ${PARAKEET_OPTS[@]+"${PARAKEET_OPTS[@]}"} --engine-option "$key=$value" \
                --input "$WORK/$lang.wav" --json > "$WORK/$tag.jsonl" 2> "$WORK/$tag.err"
            segments=$(jq -c "$SEGMENTS" "$WORK/$tag.jsonl" | wc -l | tr -d ' ')
            latency=$(grep 'realtime' "$WORK/$tag.err" | grep 'eof=false' | field latency | stats | sed 's| | / |g')
            eof=$(grep 'realtime' "$WORK/$tag.err" | grep -c 'eof=true' || true)
            wait=$(grep 'cut=silence' "$WORK/$tag.err" | field silence_wait | stats | awk '{print $2}')
            if [ "$segments" -gt "$SENTENCES" ]; then
                split="yes, $segments for $SENTENCES sentences"
            elif [ "$segments" -lt "$SENTENCES" ]; then
                split="no, merged into $segments"
            else
                split="no"
            fi
            [ "$eof" -gt 0 ] && latency="$latency ($eof eof left out)"
            echo "| $value | $lang | $segments | $split | $latency | $wait |"
            if [ "$segments" -ne "$SENTENCES" ]; then
                details="$details
- $key=$value $lang:
$(jq -r "$SEGMENTS"' | "  - [\(.audio.start // "?")-\(.audio.end // "?")] \(.src.text)"' "$WORK/$tag.jsonl")"
            fi
        done
    done
    if [ -n "$details" ]; then
        echo
        echo "Segments of the runs that did not finalize one segment per sentence:"
        echo "$details"
    fi
    exit 0
fi

for lang in en-US pt-BR; do
    for engine in apple parakeet; do
        tag="$engine-$lang"
        echo
        echo "## $engine $lang"
        opts=()
        [ "$engine" = parakeet ] && opts=(${PARAKEET_OPTS[@]+"${PARAKEET_OPTS[@]}"})
        for run in $(seq 1 "$RUNS"); do
            /usr/bin/time -p env ESCUTA_TRACE=1 "$BENCH_BIN" --engine "$engine" --src "$lang" \
                ${opts[@]+"${opts[@]}"} --input "$WORK/$lang.wav" --json > "$WORK/$tag.$run.jsonl" 2> "$WORK/$tag.$run.err"
            wall=$(awk '/^real/ {print $2}' "$WORK/$tag.$run.err")
            prepare=$(grep 'prepare=' "$WORK/$tag.$run.err" | field prepare)
            ready=$(grep ' ready=' "$WORK/$tag.$run.err" | field ready)
            echo "- run $run: wall ${wall} s, prepare ${prepare} s, ready ${ready} s"
        done

        echo "- text:"
        jq -r "$SEGMENTS"' | "  - [\(.audio.start // "?")-\(.audio.end // "?")] \(.src.text)"' "$WORK/$tag.1.jsonl"

        env ESCUTA_TRACE=1 ESCUTA_TRACE_REALTIME=1 "$BENCH_BIN" --engine "$engine" --src "$lang" \
            ${opts[@]+"${opts[@]}"} --input "$WORK/$lang.wav" --json > "$WORK/$tag.paced.jsonl" 2> "$WORK/$tag.paced.err"
        latency=$(grep 'realtime' "$WORK/$tag.paced.err" | grep 'eof=false' | field latency | stats)
        eof=$(grep 'realtime' "$WORK/$tag.paced.err" | grep -c 'eof=true' || true)
        echo "- paced latency, end of speech to line (min median max): $latency s ($eof eof segment(s) left out)"
        if [ "$engine" = parakeet ]; then
            # Only utterances cut by silence, matching the eof exclusion above.
            wait=$(grep 'cut=silence' "$WORK/$tag.paced.err" | field silence_wait | stats)
            asr=$(grep 'cut=silence' "$WORK/$tag.paced.err" | field asr | stats)
            est=$(grep 'cut=silence' "$WORK/$tag.paced.err" | field est_live | stats)
            echo "- parakeet breakdown (min median max): silence wait $wait s, ASR $asr s, estimate $est s"
        fi
    done
done
