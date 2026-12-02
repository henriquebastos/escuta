# text-filter-words

An example text filter for vo, in Python 3 with the standard library only. It applies a word replacement list to each finalized segment, before vo translates it and writes it.

```sh
vo --text-filter examples/text-filter-words/fix-words
VO_WORDS=~/my-words.txt vo --input talk.m4a --json --text-filter examples/text-filter-words/fix-words
```

## Rules

The rules come from `$VO_WORDS`, or else from `words.txt` next to the script. Each line is `words = replacement`. A line that starts with `#` is a comment.

```
teh = the
para keet = Parakeet
uh =
```

- The words match whole words, and the match ignores case. `um` does not change `umbrella`.
- An empty replacement removes the words. The filter then removes the spaces and the comma that the words leave behind.
- When no word is left in a segment, the filter answers with an empty text, and vo drops the segment.

The filter writes one line to stderr when it starts, `5 rules from <path>`. vo shows it as `[text-filter] 5 rules from <path>`.

## Contract

vo starts the command once per run, with no arguments.

- stdin carries one JSON object per line, one for each finalized segment, for example `{"id":0,"channel":"mic","lang":"en-US","text":"...","audio":{"start":0.5,"end":2.1}}`. `id` counts from 0 for the whole run, across the channels. `audio` is absent when the segment has no span.
- stdout carries exactly one line for each stdin line, in the same order, `{"id":0,"text":"..."}`. Other keys are ignored. An empty text drops the segment.
- stderr carries logs.
- vo waits for each answer before it sends the next segment of the same channel. Flush stdout after each line.
- When stdin closes, answer the remaining lines and exit 0.

vo stops the run with an error when the filter exits before vo closes its stdin, writes a line that is not an answer, or answers with the wrong `id`.
