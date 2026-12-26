# Nesting and formatting limits

`max_depth` and `max_formatting` are for callers with untrusted input who can accept a different tree past the limits. `max_formatting` is separate because depth alone still allows 512 clones per paragraph.

## What they bound

ReleaseSafe on a shared Linux x86_64 orb, one parse each. 20 openings, 28 later tags, and 7 prefixes made 3,920 patterns of N openings followed by N later tags. A pattern counts here when N = 8,000 took over 25 ms and over 9 times N = 2,000. 109 did without limits. The slowest at 512 and 32 are linear to within noise.

| Pattern, N = 8,000                 | No limits | 512 and 32 |
| ---------------------------------- | --------: | ---------: |
| `<ul><li>` then `</body>x`         |    891 ms |      30 ms |
| `<ruby><rtc>` then `<form></form>` |    660 ms |      44 ms |
| `<math><mi>` then `</nobr>`        |    339 ms |      11 ms |

`<p>`, 2,000 different `<font color>` tags, then 2,000 `<p>x`: 423 ms and 328 MB without limits, 2.7 ms and 0.7 MB with them.

An ordinary 195 KB newsletter took 2.2 ms before the change, after it, and with the limits set, with the same bytes allocated.

## What was tried and dropped

- Only flattening the finished tree. It is simpler and keeps every text in order, but parsing still walks deep stacks and parents.
- Moving text at the limit out with elements, as Blink does. Text adds no level, so it stays in its element.
- A limit of 1. Everything after `html` would become a child of the document, where text is not allowed.

## Checks

360,000 random documents and fragments with limits from 2 to 9 and 0 to 3: none exceeded its depth, none without a template or frameset lost text, and limits that a document does not reach left its tree as it was.
