# Reuse the attribute lists of `html` and `body`

The parser copied the whole attribute list into the document arena on each
stray tag, even one with nothing to add. A 17,236-byte input of 1,024 body
tags, each adding one distinct attribute, left a 40,531,400-byte arena.
Growing just the two lists geometrically cut it to 287,794 bytes. This
bounds the space used by old copies. Looking up a name is still a linear
scan, so many distinct names can still take quadratic time.

## Space and correctness

`Document.arena.queryCapacity()` in bytes just after `finish`, one feed,
`std.heap.smp_allocator`. This excludes input and parser scratch, and the
separate node array. The two lists add no fields to `Node` or `Document`.
They need no flush at `finish` or separate deallocation. The pinned pages
had identical allocation counts and bytes before and after.

| Input                               |        Old |     New |
| ----------------------------------- | ---------: | ------: |
| 64 distinct body attributes         |    189,544 |  17,066 |
| 256 distinct                        |  2,049,774 |  45,990 |
| 1,024 distinct                      | 40,531,400 | 287,794 |
| 256 original, then 2,000 duplicates | 35,391,544 |  15,408 |
| 5,000 identical body tags           |  1,772,460 |     168 |
| 500 alternating pairs               | 16,034,670 | 190,992 |

The tree digests, including attribute order and all links, matched before
and after on the pinned and generated pages, whole and split every 37 bytes.
An ordered first-value-wins model agreed on 16,400 generated documents and
`html` fragments with mixed case, duplicates, templates and references.
Allocation failure injection covered both lists growing over multiple feeds.

The first attempt appended one attribute at a time and compared each name
against all earlier names in the same token. The tokenizer already did that.
For one stray tag with 1,024 attributes this took 3.152 ms vs 1.680 ms in
eight local rounds. Collecting the new attributes in token scratch first
avoids that second scan and lets all additions share one append.

## Local timings

Zig 0.17.1 ReleaseFast, x86_64 Linux orb. Built `zig build bench-install`
before timing, comparing the parser at `0de2ba1` with this change. Pinned
both binaries to CPU 3 and alternated their order each round, `--count=1`.
The tables show the sec/op rows of benchstat.

Repeated tags, 12 rounds of 250 ms. `body-N` repeats `<body xI="I">` with
I from 0 to N−1. `body-dup` repeats `<body lang=en class=main>` 5,000 times;
`html-empty` follows `<html lang=en class=main>` with 5,000 `<html>` tags.
`large-dups` puts `x0` through `x255` on a body, then repeats `<body x255=x>`
2,000 times. `alternating` repeats `<html xI y a=b><body data-x=I xI>hi`
500 times. `occasional` repeats
`<html lang=en><body class=main><body dir=rtl><html class=doc><p>test` ten times.

```
                  │     old      │                 new                  │
                  │    sec/op    │    sec/op     vs base                │
Parse/alternating    6.213m ± 2%   1.100m ±  5%  -82.30% (p=0.000 n=12)
Parse/body-0064      56.82µ ± 5%   21.97µ ±  3%  -61.34% (p=0.000 n=12)
Parse/body-0256      760.3µ ± 4%   145.4µ ±  3%  -80.88% (p=0.000 n=12)
Parse/body-1024     12.234m ± 6%   1.762m ±  3%  -85.60% (p=0.000 n=12)
Parse/body-dup       1.985m ± 3%   1.481m ± 10%  -25.41% (p=0.000 n=12)
Parse/html-empty    1047.6µ ± 5%   533.2µ ± 11%  -49.11% (p=0.000 n=12)
Parse/large-dups    14.257m ± 5%   1.872m ±  3%  -86.87% (p=0.000 n=12)
Parse/occasional     12.14µ ± 7%   11.07µ ±  5%   -8.78% (p=0.001 n=12)
geomean              1.021m        316.7µ        -68.98%
```

Wide tags, 10 rounds of 200 ms. `wide-N` adds N attributes on a single
stray body tag after `<body lang=en>`. The 64 and 256 cases cost about 3%
more. `dups` repeats a 64-attribute body tag 101 times; `many-wide` alternates
32 pairs of html and body tags, each adding 32 distinct attributes. `ordinary`
is a short page with two stray tags, each adding one class.

```
                │     old      │                 new                  │
                │    sec/op    │    sec/op     vs base                │
Parse/dups        1.906m ±  7%   1.681m ±  4%  -11.79% (p=0.000 n=10)
Parse/many-wide   3.812m ±  8%   3.338m ±  5%  -12.43% (p=0.000 n=10)
Parse/ordinary    3.040µ ±  9%   3.091µ ±  2%        ~ (p=0.436 n=10)
Parse/wide-0008   2.061µ ± 10%   2.090µ ±  4%        ~ (p=0.171 n=10)
Parse/wide-0064   14.36µ ±  1%   14.85µ ± 14%   +3.41% (p=0.001 n=10)
Parse/wide-0256   112.2µ ±  6%   116.0µ ±  3%   +3.34% (p=0.043 n=10)
Parse/wide-1024   1.753m ±  8%   1.707m ±  7%        ~ (p=0.796 n=10)
geomean           103.7µ         100.9µ         -2.64%
```

Pinned pages, 12 rounds of 450 ms. No overall change.

```
                     │     old     │                new                 │
                     │   sec/op    │   sec/op     vs base               │
Parse/github-zig       2.323m ± 4%   2.332m ± 2%       ~ (p=0.932 n=12)
Parse/hackernews       552.6µ ± 1%   552.9µ ± 2%       ~ (p=0.977 n=12)
Parse/mdn-elements     2.355m ± 1%   2.383m ± 3%       ~ (p=0.143 n=12)
Parse/nested-divs      1.749m ± 2%   1.761m ± 7%       ~ (p=0.443 n=12)
Parse/whatwg-spec      236.7m ± 3%   236.3m ± 2%       ~ (p=0.843 n=12)
Parse/wikipedia-html   6.097m ± 2%   5.974m ± 2%  -2.01% (p=0.028 n=12)
geomean                4.437m        4.438m       +0.03%
```
