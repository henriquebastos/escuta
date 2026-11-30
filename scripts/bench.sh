#!/usr/bin/env bash
# Bench vo's engines on the same generated speech, per engine and language:
# text per sentence, whole-file wall time, start-up times (prepare + ready), and
# live latency from a run paced at real time (VO_TRACE_REALTIME).
#
# Usage: scripts/bench.sh [--cold]
#   --cold  remove the debug binary's CoreML compile cache first, so the first
#           parakeet run pays the on-device model compile again.
# Env: VO (binary, default .build/debug/vo), VO_BENCH_DIR (work dir, default
#      /tmp/vo-bench), VO_BENCH_RUNS (unpaced runs per pair, default 3).
# The WAVs stay in the work dir; nothing is written to the repository.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VO="${VO:-$ROOT/.build/debug/vo}"
WORK="${VO_BENCH_DIR:-/tmp/vo-bench}"
RUNS="${VO_BENCH_RUNS:-3}"
COLD=0
[ "${1:-}" = "--cold" ] && COLD=1
mkdir -p "$WORK"

PAUSE="[[slnc 1500]]"

# Numbers are mixed on purpose: spelled out ("twenty five") and digits ("1999"),
# to show what each engine's output does with them. vo ships no text normalizer.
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
make_wav en-US "$EN_VOICE" "$EN_TEXT"
make_wav pt-BR "$PT_VOICE" "$PT_TEXT"

if [ "$COLD" = 1 ]; then
    rm -rf "$HOME/Library/Caches/vo/com.apple.e5rt.e5bundlecache"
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

echo "# vo bench $(date '+%Y-%m-%d %H:%M')"
echo
echo "- machine: $(sysctl -n machdep.cpu.brand_string), $(( $(sysctl -n hw.memsize) / 1073741824 )) GB"
echo "- macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "- binary: $VO"
echo "- voices: en-US $EN_VOICE, pt-BR $PT_VOICE"
for lang in en-US pt-BR; do
    echo "- $lang.wav: $(afinfo "$WORK/$lang.wav" | sed -n 's/estimated duration: \([0-9.]*\).*/\1/p') s"
done

for lang in en-US pt-BR; do
    for engine in apple parakeet; do
        tag="$engine-$lang"
        echo
        echo "## $engine $lang"
        for run in $(seq 1 "$RUNS"); do
            /usr/bin/time -p env VO_TRACE=1 "$VO" --engine "$engine" --src "$lang" \
                --input "$WORK/$lang.wav" --json > "$WORK/$tag.$run.jsonl" 2> "$WORK/$tag.$run.err"
            wall=$(awk '/^real/ {print $2}' "$WORK/$tag.$run.err")
            prepare=$(grep 'prepare=' "$WORK/$tag.$run.err" | field prepare)
            ready=$(grep ' ready=' "$WORK/$tag.$run.err" | field ready)
            echo "- run $run: wall ${wall} s, prepare ${prepare} s, ready ${ready} s"
        done

        echo "- text:"
        jq -r '"  - [\(.audio.start // "?")-\(.audio.end // "?")] \(.src.text)"' "$WORK/$tag.1.jsonl"

        env VO_TRACE=1 VO_TRACE_REALTIME=1 "$VO" --engine "$engine" --src "$lang" \
            --input "$WORK/$lang.wav" --json > "$WORK/$tag.paced.jsonl" 2> "$WORK/$tag.paced.err"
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
