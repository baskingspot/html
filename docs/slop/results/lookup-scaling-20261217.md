# Repeated lookups during parsing

At 4,096 entries the wide-tag case fell from 18.52 ms to 0.50 ms, unmatched end tags from 36.28 ms to 1.36 ms and consecutive duplicate markers from 40.06 ms to 3.70 ms. Doubling from 2,048 to 4,096 roughly doubled the new times. No pinned page showed a significant timing change. These are local observations, not worst-case bounds.

## What the parser can skip

- The tokenizer scans at most 16 prior attributes before switching to a table of span indices. The first cut switched after eight; that cost an extra allocation on github-zig, mdn-elements and wikipedia-html. With 16 the pinned allocation counts and bytes match the baseline. The table grows geometrically, comparing actual names on collisions. Tags reuse the buffer but clear only the active part.
- A stray `html` or `body` tag merging into 32 or more attributes gets a separate name set for that element. Its keys borrow the document's immutable strings, not the tokenizer's scratch. At 4,096 names the driver's total requested bytes rose from 875,464 to 1,023,048 for one tag and from 1,610,537 to 1,992,401 for repeated merges. Neither index survives parser cleanup.
- Repeated misses can skip a prefix of the open stack. The bit set says which HTML tags occur there. Only a search for an unknown name among unknown tags builds a string set. A hit still requires the original scan with its own scope boundaries. Rebuilding the entire prefix after a fixed number of steps could turn a series of short successful searches into quadratic work. Instead each 32 steps from the top pay for at most 32 new entries from the bottom. The cached endpoint must still occupy its slot. Adoption and removal from the middle invalidate it explicitly.
- A run of duplicate patch markers must have consecutive node indices and be adjacent siblings in the same order when indexed. The parser can move the parent or move all its children together. It never reattaches a removed marker. Only removal advances the head, so a nested patch still sees an open marker. Checking slot numbers alone failed when a patch inserted an earlier sibling.

Ambiguous marker orders, range-end walks, repeated positive stack lookups, formatting reconstruction and adverse hash collisions can still take quadratic time. The default parser has no new limit.

## Checks

The baseline was the working tree at `8af64ee` with input budgets and the verification changes, before these lookup changes. A ReleaseSafe comparison hashed document mode and all node slots recursively, including strings, attributes, template contents and links. Both versions matched on the six pinned pages, the generated workloads below (4 KiB feeds), and 5,000 deterministic mixed cases (seed 4321, chunks of 1 to 100 bytes). Half the mixed cases included deep runs of spans and custom tags. The other tokens included form removal, adoption, tables, foreign content, templates and marker patches.

Negative controls in scratch copies: skipping the first attribute on reindex gave 34 attributes instead of 33, skipping it on merge gave 50 instead of 49, and trusting a stack depth after regrowth joined `inside` and `outside`. Removing the sibling check selected the wrong point in the marker model. The wide-tag, merge and regrowth tests also sweep allocation failures.

## Timing method

Zig 0.17.1 ReleaseFast, x86_64 Linux orb. Ran the same `parse-zig` driver before and after, comparing `check` counts first. Alternated which binary ran first each round with `--filter='^Parse'`. Generated inputs ran on CPU 2 for six rounds at `--benchtime=55ms`; the pinned corpus ran on CPU 3 for ten rounds at `--benchtime=220ms`. The two series overlapped. The following are benchstat's sec/op rows.

Generated files have no trailing newline. N is 512, 1,024, 2,048 or 4,096; numeric suffixes start at 0001 and use four digits.

- `attrs`: `<p` followed by N distinct ` aNNNN` attributes and `>`.
- `custom`: N `<x-panel>` followed by N distinct `</x-NNNN>`.
- `depth` and `scope`: N `<span>` followed by N `</x>` or `</section>` respectively.
- `markers`: N `<?marker name='a'>` followed by N `<template for=a>x</template>`. The markers precede the document element and are outside the lookup scope.
- `points`: `<body>` and N `<br>` before the `markers` input. This exercises successful patches after a long unrelated prefix. Without that prefix, consecutive replacements in the body coalesce into a single text node and the original walk is already short.
- `merge`: N `<body aNNNN>` with distinct names.
- `option`: N `<option>` as a short-stack control.

```text
                   │     before     │                after                │
                   │     sec/op     │    sec/op     vs base               │
Parse/attrs-1024      1324.1µ ±  8%   121.7µ ± 14%  -90.81% (p=0.002 n=6)
Parse/attrs-2048      4776.9µ ± 13%   251.4µ ±  7%  -94.74% (p=0.002 n=6)
Parse/attrs-4096     18519.2µ ± 16%   496.0µ ± 11%  -97.32% (p=0.002 n=6)
Parse/attrs-512       330.73µ ± 15%   38.91µ ± 12%  -88.24% (p=0.002 n=6)
Parse/custom-1024     2440.7µ ± 16%   390.1µ ± 11%  -84.02% (p=0.002 n=6)
Parse/custom-2048     8918.7µ ± 15%   777.2µ ±  3%  -91.29% (p=0.002 n=6)
Parse/custom-4096     35.191m ± 14%   1.560m ± 16%  -95.57% (p=0.002 n=6)
Parse/custom-512       611.3µ ± 17%   204.5µ ± 17%  -66.55% (p=0.002 n=6)
Parse/depth-1024      2415.5µ ± 18%   348.0µ ± 27%  -85.59% (p=0.002 n=6)
Parse/depth-2048      9192.8µ ± 12%   692.8µ ± 17%  -92.46% (p=0.002 n=6)
Parse/depth-4096      36.278m ± 15%   1.363m ± 18%  -96.24% (p=0.002 n=6)
Parse/depth-512        604.6µ ± 18%   173.2µ ± 17%  -71.34% (p=0.002 n=6)
Parse/markers-1024    2893.9µ ± 18%   901.4µ ± 26%  -68.85% (p=0.002 n=6)
Parse/markers-2048    10.729m ± 17%   1.797m ± 14%  -83.25% (p=0.002 n=6)
Parse/markers-4096    40.056m ± 15%   3.697m ± 23%  -90.77% (p=0.002 n=6)
Parse/markers-512      767.4µ ± 17%   414.1µ ± 13%  -46.04% (p=0.002 n=6)
Parse/merge-1024      1382.3µ ± 17%   217.5µ ± 11%  -84.26% (p=0.002 n=6)
Parse/merge-2048      4902.5µ ± 16%   444.7µ ± 14%  -90.93% (p=0.002 n=6)
Parse/merge-4096     18955.1µ ± 13%   949.6µ ± 14%  -94.99% (p=0.002 n=6)
Parse/merge-512        377.3µ ± 14%   103.1µ ± 24%  -72.68% (p=0.002 n=6)
Parse/option-1024      152.2µ ± 21%   135.2µ ± 16%        ~ (p=0.699 n=6)
Parse/option-2048      294.4µ ± 16%   264.6µ ± 17%        ~ (p=0.699 n=6)
Parse/option-4096      561.4µ ± 15%   525.9µ ± 15%        ~ (p=0.180 n=6)
Parse/option-512       79.71µ ± 13%   72.73µ ± 22%        ~ (p=0.699 n=6)
Parse/points-1024     6015.2µ ± 14%   885.7µ ± 19%  -85.28% (p=0.002 n=6)
Parse/points-2048     22.030m ± 17%   1.805m ± 42%  -91.80% (p=0.002 n=6)
Parse/points-4096     83.264m ± 17%   3.493m ± 22%  -95.80% (p=0.002 n=6)
Parse/points-512      1442.4µ ± 17%   419.6µ ± 21%  -70.91% (p=0.002 n=6)
Parse/scope-1024      2321.8µ ± 17%   303.6µ ± 14%  -86.92% (p=0.002 n=6)
Parse/scope-2048      8846.2µ ± 18%   612.5µ ± 27%  -93.08% (p=0.002 n=6)
Parse/scope-4096      34.138m ± 19%   1.182m ± 18%  -96.54% (p=0.002 n=6)
Parse/scope-512        491.8µ ± 17%   153.1µ ± 15%  -68.88% (p=0.002 n=6)
geomean                3.084m         450.4µ        -85.40%
```

```text
                     │    before    │                after                │
                     │    sec/op    │    sec/op     vs base               │
Parse/github-zig       1.953m ±  7%   1.916m ± 15%       ~ (p=0.481 n=10)
Parse/hackernews       437.5µ ±  8%   424.7µ ±  9%       ~ (p=0.280 n=10)
Parse/mdn-elements     1.962m ±  9%   1.930m ±  7%       ~ (p=0.739 n=10)
Parse/nested-divs      1.416m ±  9%   1.423m ± 20%       ~ (p=1.000 n=10)
Parse/whatwg-spec      200.7m ± 12%   196.9m ± 20%       ~ (p=0.247 n=10)
Parse/wikipedia-html   4.958m ±  6%   4.792m ± 21%       ~ (p=0.089 n=10)
geomean                3.649m         3.581m        -1.88%
```
