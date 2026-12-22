# Cleanup on real dictation, 21 December 2026

Cleanup was evaluated on the owner's own recent dictations, on their Mac, with
Gemma 4 E2B. The transcripts never left the Mac and none are quoted here.

## What changed

- The instructions are fixed text, decoded once and kept. Each dictation is then
  used as the draft of its own answer: up to 64 words are checked per decode.
  The output was identical to one-token-at-a-time decoding on every transcript
  compared (30), and to a rerun with unrelated prompts in between (12).
- Each edit is checked on its own. A rejected edit no longer discards the rest.
- Certain repairs (numbers, hesitations, split names, a misheard "Can you") are
  made in code before the model reads the text.
- Cleanup may add 0.8 s plus 1 ms per character, 2 s at most. Finished sections
  are kept when time runs out.

## Results

M5, 16 GB, optimised build, other work running (load average 12 to 50).

| Words | Dictations | Median | p90 |
|---|---|---|---|
| Up to 10 | 81 | 71 ms | 92 ms |
| 11 to 40 | 148 | 129 ms | 260 ms |
| 41 to 100 | 79 | 282 ms | 591 ms |
| 101 to 200 | 11 | 598 ms | 1,238 ms |
| Over 200 | 9 | 2,855 ms | 3,021 ms (evaluation limit 3 s) |

Plain decoding of the same model took 386 ms at the median on a 30-transcript
sample where the draft method, at 16 words per decode, took 139 ms.

- Known recognition errors: 27 of 36 repaired (this set was used for tuning).
- The last 199 transcripts were not looked at before the final run. 68 changed.
  Read by hand, one had a wrong word and a few had debatable punctuation.
- Repository fixtures: 40 of 44 on the final code.

The checks above were tightened during review (figures, apostrophes, question
marks, joined words, single letters), so the 68 of 199 and 27 of 36 figures are
from before that. On 22 December, 60 of 170 recent dictations changed with the
tightened checks, a debug build and a 138 ms median. Reading those changes found
one fault, a spoken year split into two numbers, which was then fixed. That
sample overlaps the earlier ones, so it isn't independent evidence.

## Limits

- Judged by reading, not by a second annotator.
- Resident memory was 1.0 to 3.1 GB while loaded.
- Not measured on an 8 GB Mac or an M1.
- Qwen 3.5 2B was slower (345 ms median) and added punctuation. LFM 2.5 1.2B and
  Qwen 3.5 0.8B did not produce usable runs, so they are not ruled out.
