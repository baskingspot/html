# Input budgets and verification throughput

The optional byte budget checks the slice length once for a whole parse and once per feed for a stream. The tokenizer owns the remaining budget, so the parser needs no second counter. The node array checks index exhaustion before appending.

## Why count bytes rather than depth alone

Local ReleaseFast medians in milliseconds from three `parse-zig --benchtime=100ms --count=3` samples at `8af64ee`. Each file contains one of these patterns at size N. No markup has trailing whitespace.

| Pattern                                                              |  512 | 1,024 | 2,048 |
| -------------------------------------------------------------------- | ---: | ----: | ----: |
| One `p` start tag with N distinct `a0001` through `aNNNN` attributes | 0.34 |  1.35 |  5.17 |
| N `<span>` followed by N `</x>`                                      | 0.64 |  2.66 | 10.26 |
| N `<?marker name='a'>` followed by N `<template for=a>x</template>`  | 0.81 |  3.03 | 11.65 |

A depth cap would miss both flat cases. A byte cap applies to all three but does not make the work linear or bound wall time. A bounded allocator separately limits memory. No default cutoff or per-character work counter.

## Default document parsing

Zig 0.17.1 on a shared Linux x86_64 orb. Both builds used the new benchmark driver, `8af64ee` production code versus the byte and index checks. Six rounds with alternating order on CPU 3, `TESTINGX_BENCH_FILTER='^Parse'`, `--benchtime=130ms`, pinned corpus. The `check` outputs matched including requested bytes and allocation counts. No row resolved a timing difference. The noise is large enough to hide small regressions.

```text
                     │    before    │               after                │
                     │    sec/op    │    sec/op     vs base              │
Parse/github-zig       1.928m ± 14%   1.975m ± 26%       ~ (p=0.589 n=6)
Parse/hackernews       442.4µ ± 17%   452.9µ ±  4%       ~ (p=0.310 n=6)
Parse/mdn-elements     2.080m ± 15%   2.095m ±  8%       ~ (p=0.699 n=6)
Parse/nested-divs      1.458m ± 25%   1.476m ± 30%       ~ (p=0.699 n=6)
Parse/whatwg-spec      203.1m ± 21%   203.6m ± 17%       ~ (p=1.000 n=6)
Parse/wikipedia-html   4.925m ± 12%   5.049m ± 20%       ~ (p=0.937 n=6)
geomean                3.705m         3.764m        +1.58%

                     │    before     │                after                │
                     │      B/s      │      B/s       vs base              │
Parse/github-zig       138.4Mi ± 12%   135.1Mi ± 20%       ~ (p=0.589 n=6)
Parse/hackernews       76.00Mi ± 18%   74.22Mi ±  4%       ~ (p=0.310 n=6)
Parse/mdn-elements     105.0Mi ± 17%   104.3Mi ±  7%       ~ (p=0.699 n=6)
Parse/nested-divs      32.70Mi ± 20%   32.30Mi ± 23%       ~ (p=0.699 n=6)
Parse/whatwg-spec      72.92Mi ± 18%   72.74Mi ± 21%       ~ (p=1.000 n=6)
Parse/wikipedia-html   98.60Mi ± 14%   96.22Mi ± 25%       ~ (p=0.937 n=6)
geomean                79.88Mi         78.63Mi        -1.56%
```

## Verification is a separate workload

One `just bench-verify` run in Debug, 500 cases per row after a warmup: 2,054 streaming document, 2,645 fragment and 5,088 tokenizer error comparisons per second. Each case includes fresh setup, whole and bytewise execution, comparison and cleanup. These are local baselines, not fuzzer rates. The fuzzer also checks mixed schedules and forest links.
