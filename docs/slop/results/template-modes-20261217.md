# Use the template insertion modes to count open templates

The parser searched the stack of open elements for an HTML `template` on
each form tag, even when it had never seen a template. It already keeps one
insertion mode per open template, plus one for an HTML template fragment
context. The form rules count the context. An end tag cannot close it.
Using those counts took a document with 1,500 forms nested 4,000 levels deep
from 17.28 ms to 1.85 ms locally. Popping elements and resetting the
insertion mode can still walk the stack.

## Checks

In a separate ReleaseSafe build, count open templates by namespace and name
at each query and before and after each dispatch. Check the count and the
fragment adjustment against the mode stack. This agreed on the WPT corpus
and 120,000 generated sequences in all 21 modes. Also compared trees for
13,824 combinations of document or fragment, opening tags, content and end
tags, with splits including bytewise. Digests on the pinned and generated
pages matched whole and split every 31 bytes. The allocation counts and bytes
were unchanged.

Reserve the formatting marker and mode before opening a template. Previously
a failed insertion could leave a marker or mode without its element. Failing
each allocation of a template start tag in seven contexts checked the stack
lengths and insertion mode, including the temporary `head` in `after head`.

## Local timings

Zig 0.17.1 ReleaseFast on an x86_64 Linux orb. Built `zig build bench-install`
before timing, comparing the parser at `154fdc6` with this change. Alternated
the binaries on CPU 3, `--count=1` per round. The tables are the sec/op rows
from benchstat.

Generated pages, 12 rounds of 225 ms:

- `deep-forms`: 4,000 `<div>` then 1,500 `<form><label>x</label></form>`.
- `deep-ignore`: 4,000 `<div>` then 2,000 `</template>`.
- `forms`: 1,000 `<form><input></form>`.
- `many-templates`: 1,000 `<template><p>x</p><form></form></template>`.
- `nest`: 3,000 `<template>`.
- `tables`: 500 `<template><table><form><tr><td><template>x</template>y</table></template>`.
- `truncated`: 2,000 `<div>` then 1,000 `<template><p>x`.

```
                     │      old      │                 new                 │
                     │    sec/op     │   sec/op     vs base                │
Parse/deep-forms        17.280m ± 3%   1.846m ± 9%  -89.32% (p=0.000 n=12)
Parse/deep-ignore      10943.4µ ± 2%   966.3µ ± 3%  -91.17% (p=0.000 n=12)
Parse/forms              473.1µ ± 3%   490.4µ ± 3%   +3.65% (p=0.007 n=12)
Parse/many-templates     1.065m ± 6%   1.054m ± 3%        ~ (p=0.378 n=12)
Parse/nest               706.7µ ± 2%   696.3µ ± 3%        ~ (p=0.443 n=12)
Parse/tables            1006.5µ ± 5%   992.6µ ± 2%        ~ (p=0.347 n=12)
Parse/truncated         3456.8µ ± 1%   881.4µ ± 6%  -74.50% (p=0.000 n=12)
geomean                  2.180m        920.9µ       -57.76%
```

The flat forms case was slower in the short run. A follow-up of 18 rounds
at 450 ms could not distinguish the difference from noise.

```
            │     old     │              new              │
            │   sec/op    │   sec/op     vs base          │
Parse/forms   484.3µ ± 3%   493.5µ ± 8%  ~ (p=0.118 n=18)
```

Pinned pages, 12 rounds of 450 ms:

```
                     │     old      │                new                 │
                     │    sec/op    │   sec/op     vs base               │
Parse/github-zig       2.324m ±  2%   2.334m ± 1%       ~ (p=0.887 n=12)
Parse/hackernews       550.8µ ±  7%   558.4µ ± 2%       ~ (p=0.478 n=12)
Parse/mdn-elements     2.370m ± 12%   2.421m ± 3%       ~ (p=0.630 n=12)
Parse/nested-divs      1.773m ±  2%   1.757m ± 2%       ~ (p=0.977 n=12)
Parse/whatwg-spec      236.2m ±  2%   239.7m ± 7%       ~ (p=0.198 n=12)
Parse/wikipedia-html   6.112m ±  3%   6.124m ± 3%       ~ (p=0.932 n=12)
geomean                4.450m         4.485m       +0.80%
```
