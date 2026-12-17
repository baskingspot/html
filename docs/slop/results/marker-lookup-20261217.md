# Look up patch markers by name

Walking the tree from the beginning for each `<template for>` makes a sequence
of patches quadratic, even when no markers exist. In a local run, applying
4,096 point patches in reverse order took 348 ms with the walk and 8.2 ms
with an index. Looking up 4,096 absent names took 42 ms and 3.9 ms.

## Which lookups still need the tree

The first lookup considers every node slot so far. Later lookups consider
only new slots. A PI's data never changes during parsing, and the parser
never reattaches a removed PI. One candidate only needs a check that it is
still under the search root. Two candidates with the same name require a
walk in current tree order, even if a later patch removes one. The index
does not try to track moves, range ends, or order. The `duplicated` case
below stays quadratic.

Indexing at PI insertion did work even without a patch. Kept the lazy
version. Allocating each decoded key separately took 4,154 allocations on
`reverse-4096`. A parser-owned arena keeps that to 68, up from 35 with the
walk. The driver's total bytes requested rose from 3,340,321 to 3,814,299.
The document retains none of that scratch. Neither allocation counts nor
bytes changed for the pinned pages or for `markers-4096` without lookups.

## Checks and local timings

Compared the chosen start and end against the original live walk at each
lookup in a ReleaseSafe build. Checked whole and split parsing, including
nested patches, inserting a marker before an existing one, and detaching a
parent with a marker inside. Compared full tree digests separately.

Zig 0.17.1 ReleaseFast, x86_64 Linux orb. Built `zig build bench-install` at
`ea98b42` and with the index before timing. Checked driver counts, then
alternated which binary ran first on CPU 3 for 12 rounds, `--count=1`.
These are benchstat's sec/op rows. The generated inputs used 175 ms per
sample and began with `<!doctype html><body>`. The suffix gives the repeat
count. Numbered names start at 0 unless noted.

- `plain`: `<template><span>hello</span></template>`.
- `miss`: as above with `<template for=t>`. `miss-wrong` starts with one `<?marker name='no'>`.
- `markers`: `<?marker name='m1'>` through `<?marker name='m4096'>`.
- `stream`: `<div><?marker name='t'></div><template for=t><span>hello</span></template>`.
- `patched`: `<div><?start name='x'>old<?end><template for=x>new</template></div>`.
- `duplicated`: `<span><?marker name='a'></span>` repeated, then `<template for=a>X</template>` repeated.
- `range`: `<div><?start name='0'>old<?end></div>` with consecutive names, then `<template for=0><b>hi</b></template>` for each name in order.
- `reverse`: as for `range` with `<?marker name='0'>` in each div and templates in reverse order.

```
                      │      old       │                 new                  │
                      │     sec/op     │    sec/op     vs base                │
Parse/duplicated-4096     118.7m ±  5%   111.2m ±  1%   -6.29% (p=0.000 n=12)
Parse/markers-4096        1.917m ± 10%   1.889m ±  9%        ~ (p=0.378 n=12)
Parse/miss-4096          42.350m ±  7%   3.936m ±  4%  -90.71% (p=0.000 n=12)
Parse/miss-wrong-4096    42.179m ±  4%   3.954m ±  3%  -90.63% (p=0.000 n=12)
Parse/patched-4096        7.017m ±  7%   7.308m ±  5%        ~ (p=0.089 n=12)
Parse/plain-4096          3.260m ±  6%   3.221m ± 12%        ~ (p=0.977 n=12)
Parse/range-0512          4.043m ±  4%   1.122m ±  4%  -72.26% (p=0.000 n=12)
Parse/range-4096        270.297m ±  4%   9.223m ±  5%  -96.59% (p=0.000 n=12)
Parse/reverse-0512        6.017m ±  8%   1.001m ±  6%  -83.37% (p=0.000 n=12)
Parse/reverse-4096      347.845m ±  6%   8.185m ±  5%  -97.65% (p=0.000 n=12)
Parse/stream-0512        3456.2µ ±  2%   949.5µ ±  6%  -72.53% (p=0.000 n=12)
Parse/stream-4096       186.670m ±  2%   7.291m ±  9%  -96.09% (p=0.000 n=12)
geomean                   22.12m         4.344m        -80.36%
```

Pinned inputs, 450 ms per sample:

```
                     │     old      │                 new                 │
                     │    sec/op    │    sec/op     vs base               │
Parse/github-zig       2.409m ±  5%   2.315m ±  7%       ~ (p=0.319 n=12)
Parse/hackernews       553.0µ ±  7%   561.7µ ±  6%       ~ (p=0.977 n=12)
Parse/mdn-elements     2.394m ± 10%   2.452m ±  4%       ~ (p=1.000 n=12)
Parse/nested-divs      1.752m ±  6%   1.740m ± 10%       ~ (p=0.977 n=12)
Parse/whatwg-spec      243.1m ±  5%   241.1m ±  3%       ~ (p=0.977 n=12)
Parse/wikipedia-html   6.090m ±  4%   6.031m ±  3%       ~ (p=0.843 n=12)
geomean                4.497m         4.478m        -0.42%
```
