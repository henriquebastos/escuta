# text-filter-words

An example text filter for Escuta, in Python 3 with the standard library only. It applies a word replacement list to each finalized segment, before Escuta translates it and writes it.

```sh
escuta --text-filter examples/text-filter-words/fix-words
FIX_WORDS=~/my-words.txt escuta --input talk.m4a --json --text-filter examples/text-filter-words/fix-words
```

## Rules

The rules come from `$FIX_WORDS`, or else from `words.txt` next to the script. Each line is `words = replacement`. A line that starts with `#` is a comment.

```
teh = the
para keet = Parakeet
uh =
```

- The words match whole words, and the match ignores case. `um` does not change `umbrella`.
- An empty replacement removes the words. The filter then removes the spaces and the comma that the words leave behind.
- When no word is left in a segment, the filter answers with an empty text, and Escuta drops the segment.

The filter writes one line to stderr when it starts, `5 rules from <path>`. Escuta shows it as `[text-filter] 5 rules from <path>`.

## Contract

Escuta starts the command once per run, with no arguments.

- stdin carries one JSON object per line, one for each finalized segment, for example `{"id":0,"channel":"mic","lang":"en-US","text":"...","audio":{"start":0.5,"end":2.1}}`. `id` counts from 0 for the whole run, across the channels. `audio` is absent when the segment has no span.
- stdout carries exactly one line for each stdin line, in the same order, `{"id":0,"text":"..."}`. Other keys are ignored. An empty text drops the segment.
- stderr carries logs.
- Escuta waits for each answer before it sends the next segment of the same channel. Flush stdout after each line.
- When stdin closes, answer the remaining lines and exit 0.

Escuta stops the run with an error when the filter exits before Escuta closes its stdin, writes a line that is not an answer, or answers with the wrong `id`.
