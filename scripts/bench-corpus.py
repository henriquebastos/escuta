#!/usr/bin/env python3
"""Score the runs of scripts/bench-corpus.sh against docs/bench/corpus.json.

Usage: scripts/bench-corpus.py MANIFEST RUN_DIR...

Each RUN_DIR holds one config's outputs, <clip>.jsonl and <clip>.err from an unpaced
run under ESCUTA_TRACE=1, and optionally <clip>.paced.err from a run under ESCUTA_TRACE=1
ESCUTA_TRACE_REALTIME=1. The directory name is the config's label. Prints Markdown, a
summary per config and then one row per clip and config.

Metrics:
- WER: word error rate of all segment texts joined, against the manifest text, both
  normalized by normalize() below.
- Segments: finalized lines. Empty: utterances the VAD opened that gave no text, the
  sign of a false start on noise.
- Max len: longest audio.end - audio.start in seconds.
- Forced: utterances cut at max-utterance (cut=maxLength in the trace).
- No stop: segments whose text does not end in . ? ! or an ellipsis, not counting
  the one closed by the end of the file. A weak proxy for a mid-phrase cut, because
  Parakeet often ends a cut utterance with a period anyway.
- Off-reference: segments, again not the one closed by the end of the file, whose
  last word aligns to a reference word with no punctuation (. , ? ! … ; :) after it.
  The stronger proxy, since the TTS prompt marks every phrase end.
- Latency: end of speech to finalized line from the paced run, min / median / p90 /
  max over segments not finalized by the end of the file.
"""

import json
import os
import re
import sys
import unicodedata

# By language, because "um" is an English filler and a Portuguese article.
FILLERS = {
    "en": {"uh", "um", "hmm", "mm", "mmhm", "mhm"},
    "pt": {"uh", "hmm", "mm", "mmhm", "mhm", "é", "tipo", "né", "assim"},
}

# Colloquial spellings the TTS voiced and Parakeet writes out in full.
VARIANTS = {"pra": "para", "pro": "para o", "tá": "está"}

EN_UNITS = {
    "zero": 0, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
    "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13,
    "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18,
    "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60,
    "seventy": 70, "eighty": 80, "ninety": 90,
}
PT_UNITS = {
    "zero": 0, "dois": 2, "duas": 2, "três": 3, "quatro": 4, "cinco": 5, "seis": 6,
    "sete": 7, "oito": 8, "nove": 9, "dez": 10, "onze": 11, "doze": 12, "treze": 13,
    "catorze": 14, "quatorze": 14, "quinze": 15, "dezesseis": 16, "dezessete": 17,
    "dezoito": 18, "dezenove": 19, "vinte": 20, "trinta": 30, "quarenta": 40,
    "cinquenta": 50, "sessenta": 60, "setenta": 70, "oitenta": 80, "noventa": 90,
    "cem": 100, "cento": 100, "duzentos": 200, "duzentas": 200, "trezentos": 300,
    "quatrocentos": 400, "quinhentos": 500, "seiscentos": 600, "setecentos": 700,
    "oitocentos": 800, "novecentos": 900,
}


def words_to_digits(words):
    """Replace runs of spelled numbers with digits, so "doze" and "12" match.

    A run is number words joined by "and" / "e", with "hundred" multiplying and
    "thousand" / "mil" scaling. "one", "a", "um" and "uma" alone stay words, because
    they are far more often articles than numbers.
    """
    out = []
    i = 0
    while i < len(words):
        total, current, j, used = 0, 0, i, False
        while j < len(words):
            w = words[j]
            nxt = words[j + 1] if j + 1 < len(words) else ""
            if w in ("one", "um", "uma") and (used or nxt in ("hundred", "thousand", "mil")):
                current += 1
            elif w == "a" and nxt in ("hundred", "thousand", "mil"):
                current += 1
            elif w in EN_UNITS and w != "one":
                current += EN_UNITS[w]
            elif w in PT_UNITS:
                current += PT_UNITS[w]
            elif w == "hundred" and used:
                current = max(current, 1) * 100
            elif w in ("thousand", "mil") and (used or w == "mil"):
                total += max(current, 1) * 1000
                current = 0
            elif w in ("and", "e") and used and (nxt in EN_UNITS or nxt in PT_UNITS or nxt in ("one", "um", "uma")):
                pass
            else:
                break
            used = True
            j += 1
        if used and j > i:
            out.append(str(total + current))
            i = j
        else:
            out.append(words[i])
            i += 1
    return out


def normalize(text, lang):
    text = unicodedata.normalize("NFC", text.lower())
    text = re.sub(r"(\d)[.,](\d)", r"\1\2", text)  # 3,5 and 3.5 alike
    text = text.replace("%", " percent ")
    # "ninety-nine" is two number words, but "back-off" and "sexta-feira" are one word.
    text = re.sub(r"\b(twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)-", r"\1 ", text)
    text = text.replace("-", "")
    # Punctuation becomes a "|" token, so a number run never spans two phrases.
    text = re.sub(r"[^\w\s']", " | ", text)
    text = text.replace("'", "")
    text = re.sub(r"\bpor cento\b", "percent", text)
    fillers = FILLERS[lang.split("-")[0]]
    words = []
    for word in text.split():
        words += VARIANTS.get(word, word).split()
    words = [w for w in words if w not in fillers]
    return [w for w in words_to_digits(words) if w != "|"]


def reference_words(text, lang):
    """The normalized reference and, per word, whether punctuation follows it there."""
    marked = normalize(re.sub(r"[.,?!…;:]+", " PHRASEBREAK ", text), lang)
    words, breaks = [], []
    for word in marked:
        if word == "phrasebreak":
            if breaks:
                breaks[-1] = True
        else:
            words.append(word)
            breaks.append(False)
    return words, breaks


def align(ref, hyp):
    """Word errors, and for each hyp word the ref word it matched or replaced, or None."""
    cost = [[0] * (len(hyp) + 1) for _ in range(len(ref) + 1)]
    for i in range(len(ref) + 1):
        cost[i][0] = i
    for j in range(len(hyp) + 1):
        cost[0][j] = j
    for i in range(1, len(ref) + 1):
        for j in range(1, len(hyp) + 1):
            cost[i][j] = min(cost[i - 1][j] + 1, cost[i][j - 1] + 1,
                             cost[i - 1][j - 1] + (ref[i - 1] != hyp[j - 1]))
    mapping = [None] * len(hyp)
    i, j = len(ref), len(hyp)
    while i > 0 and j > 0:
        if cost[i][j] == cost[i - 1][j - 1] + (ref[i - 1] != hyp[j - 1]):
            mapping[j - 1] = i - 1
            i, j = i - 1, j - 1
        elif cost[i][j] == cost[i][j - 1] + 1:
            j -= 1
        else:
            i -= 1
    return cost[-1][-1], mapping


TRACE = re.compile(r"escuta trace: .* cut=(\w+) .* text=(\".*\")$")
REALTIME = re.compile(r"realtime end=\S+ latency=(\S+) eof=(\w+)")


def clip_metrics(run_dir, clip, reference, lang):
    jsonl = os.path.join(run_dir, clip + ".jsonl")
    if not os.path.exists(jsonl):
        return None
    # stdout carries typed records. Only the segments count, and a run from before the
    # types has no type at all.
    records = [json.loads(l) for l in open(jsonl) if l.strip()]
    lines = [r for r in records if r.get("type", "segment") == "segment"]
    traces = []
    for line in open(os.path.join(run_dir, clip + ".err")):
        match = TRACE.search(line.rstrip("\n"))
        if match:
            try:
                text = json.loads(match.group(2))
            except json.JSONDecodeError:
                text = match.group(2)[1:-1]
            traces.append((match.group(1), text))
    spoken = [t for t in traces if t[1]]
    ref, breaks = reference_words(reference, lang)
    hyp, segment_ends = [], []
    for line in lines:
        hyp += normalize(line["src"]["text"], lang)
        segment_ends.append(len(hyp) - 1)
    errors, mapping = align(ref, hyp)
    spans = [l["audio"]["end"] - l["audio"]["start"] for l in lines if "audio" in l]
    no_stop = 0
    off_reference = 0
    # Trace lines with text follow the JSONL lines one to one in a single-channel run.
    for (cut, text), last in zip(spoken, segment_ends):
        if cut == "endOfInput":
            continue
        if not re.search(r"[.?!…][\"')\]]*$", text.strip()):
            no_stop += 1
        matched = [mapping[k] for k in range(last, -1, -1) if mapping[k] is not None]
        if matched and not breaks[matched[0]]:
            off_reference += 1
    latencies = []
    paced = os.path.join(run_dir, clip + ".paced.err")
    if os.path.exists(paced):
        for line in open(paced):
            match = REALTIME.search(line)
            if match and match.group(2) == "false":
                latencies.append(float(match.group(1)))
    return {
        "errors": errors,
        "words": len(ref),
        "segments": len(lines),
        "empty": len(traces) - len(spoken),
        "max_len": max(spans) if spans else 0.0,
        "forced": sum(1 for cut, _ in traces if cut == "maxLength"),
        "no_stop": no_stop,
        "off_reference": off_reference,
        "latencies": latencies,
    }


def latency_text(values):
    if not values:
        return "n/a"
    v = sorted(values)
    def pick(q):
        return v[min(len(v) - 1, int(round(q * (len(v) - 1))))]
    median = (v[(len(v) - 1) // 2] + v[len(v) // 2]) / 2
    return f"{v[0]:.2f} / {median:.2f} / {pick(0.9):.2f} / {v[-1]:.2f}"


def main():
    manifest = json.load(open(sys.argv[1]))
    run_dirs = sys.argv[2:]
    clips = []
    for clip in manifest["clips"]:
        clips.append((clip["id"], clip["text"], clip["lang"]))
    for variant in manifest.get("variants", {}):
        if variant == "applied_to":
            continue
        for base in manifest["variants"]["applied_to"]:
            source = next(c for c in manifest["clips"] if c["id"] == base)
            clips.append((f"{base}.{variant}", source["text"], source["lang"]))

    results = {}
    for run_dir in run_dirs:
        label = os.path.basename(os.path.normpath(run_dir))
        for clip, text, lang in clips:
            metrics = clip_metrics(run_dir, clip, text, lang)
            if metrics:
                results[(label, clip)] = metrics
    labels = [os.path.basename(os.path.normpath(d)) for d in run_dirs]

    print("| Config | WER | Segments | Empty | Max len (s) | Forced | No stop | Off-reference | Latency min / median / p90 / max (s) |")
    print("|---|---|---|---|---|---|---|---|---|")
    for label in labels:
        rows = [m for (l, _), m in results.items() if l == label]
        if not rows:
            continue
        errors = sum(m["errors"] for m in rows)
        words = sum(m["words"] for m in rows)
        print(f"| {label} | {100 * errors / words:.1f}% | {sum(m['segments'] for m in rows)} | "
              f"{sum(m['empty'] for m in rows)} | {max(m['max_len'] for m in rows):.1f} | "
              f"{sum(m['forced'] for m in rows)} | {sum(m['no_stop'] for m in rows)} | "
              f"{sum(m['off_reference'] for m in rows)} | "
              f"{latency_text([x for m in rows for x in m['latencies']])} |")
    print()
    print("| Clip | Config | WER | Segments | Empty | Max len (s) | Forced | No stop | Off-reference | Latency min / median / p90 / max (s) |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for clip, _, _ in clips:
        for label in labels:
            m = results.get((label, clip))
            if not m:
                continue
            print(f"| {clip} | {label} | {100 * m['errors'] / m['words']:.1f}% | {m['segments']} | {m['empty']} | "
                  f"{m['max_len']:.1f} | {m['forced']} | {m['no_stop']} | {m['off_reference']} | "
                  f"{latency_text(m['latencies'])} |")


if __name__ == "__main__":
    main()
