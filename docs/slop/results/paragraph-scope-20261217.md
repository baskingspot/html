# Stop the paragraph search at a block start

Every `<div>` used to search the whole stack for a `p` in button scope.
Doubling the number of nested `div` elements quadrupled the work. The
search now stops at the first HTML element in the group shared by the
two `address` rules of “in body”. On `nested-divs` it checks one element
per start tag once the first `div` is open.

## Why the search can stop

Each start tag in that group closes an in-scope `p` before pushing the
element. A new `p` does the same, so at most one `p` can be in button scope.
Any older `p` below the block must be separated from it by a scope boundary.
Popping the stack cannot expose that `p` without also popping the block.
Removing `head`, `form` or a formatting element from the middle cannot remove
a boundary. The adoption agency's inner loop only removes nodes before the
first special element, and every button-scope boundary is special. Only
formatting elements can be reconstructed, never one of these blocks.

This is a shortcut for one lookup, not a new scope boundary. The DOM alone
cannot tell us the answer: a table can separate elements on the stack even
when foster parenting made them neighbors in the tree. A cached count of
open paragraphs would need updates at every stack mutation. We kept the
scan for all other queries, so some deeply nested inputs still take
quadratic time.

An instrumented build compared the result to a full name-and-namespace
scan after every dispatch and at every paragraph query. It agreed on the
WPT corpus, 14,616 combinations of blocks, scope boundaries and end tags,
and 135,000 generated sequences (seeds 791130 through 926129). The old and
new trees also agreed on those block combinations. On the pinned pages the
full-tree digests matched whole and split every 29 bytes. `parse-zig check`
reported identical counts, allocations and bytes on both suites.

## Local timings

Zig 0.17.1 ReleaseFast on an x86_64 Linux orb. `zig build bench-install`
before timing, `taskset -c 3` and `--count=1` throughout. Alternated the
order of the two binaries each round. The old binary was built at `44ce8b4`'s
parser source, unchanged at `86f5112`. Pinned corpus, 14 rounds of 500 ms
per input. The synthetic row dominates the geometric mean. The real pages
changed little.

```
                     │      old      │                 new                 │
                     │    sec/op     │   sec/op     vs base                │
Parse/github-zig         2.297m ± 2%   2.285m ± 1%        ~ (p=0.352 n=14)
Parse/hackernews         548.0µ ± 1%   542.7µ ± 1%   -0.98% (p=0.002 n=14)
Parse/mdn-elements       2.363m ± 1%   2.338m ± 2%        ~ (p=0.069 n=14)
Parse/nested-divs      123.146m ± 0%   1.722m ± 2%  -98.60% (p=0.000 n=14)
Parse/whatwg-spec        230.7m ± 2%   228.3m ± 3%        ~ (p=0.114 n=14)
Parse/wikipedia-html     5.896m ± 1%   5.839m ± 1%   -0.96% (p=0.014 n=14)
geomean                  8.904m        4.337m       -51.29%
```

Scaling, 10 rounds of 200 ms. `div-N` repeats `<div>` N times. `block-inline`
repeats `<section><span>` 3,000 times. `deep-inline` wraps `<div>` in 8,000
spans. `mixed` repeats `<p><span>one<button><aside>` 1,500 times, then `xx`
and 1,500 copies of `</button></p>`. `paragraph` repeats
`<p><i>some text</i><div>text</div>` 2,500 times.

```
                   │      old      │                 new                  │
                   │    sec/op     │    sec/op     vs base                │
Parse/block-inline    23.068m ± 2%   1.090m ±  5%  -95.28% (p=0.000 n=10)
Parse/deep-inline      2.420m ± 8%   2.391m ±  4%        ~ (p=0.393 n=10)
Parse/div-1000        1293.9µ ± 5%   181.0µ ±  7%  -86.01% (p=0.000 n=10)
Parse/div-2000        5111.5µ ± 2%   351.2µ ± 10%  -93.13% (p=0.000 n=10)
Parse/div-4000       19931.1µ ± 1%   666.4µ ±  5%  -96.66% (p=0.000 n=10)
Parse/div-8000        78.891m ± 1%   1.392m ±  7%  -98.24% (p=0.000 n=10)
Parse/mixed            1.679m ± 3%   1.688m ±  5%        ~ (p=0.631 n=10)
Parse/paragraph        2.381m ± 1%   2.394m ±  2%        ~ (p=0.579 n=10)
geomean                6.247m        942.1µ        -84.92%
```
