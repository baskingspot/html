# Parse table text in runs

On hackernews, the parser reserved 31,153 bytes for 3,904 bytes of text
even after sizing new text nodes exactly. The first word in a cell made a
node, the next space grew its list, and every word repeated the insertion
and formatting checks. The same thing happened in captions and templates.

`nextChars` now takes a run up to the next NULL wherever whitespace and
other characters follow the same rule apart from the frameset-ok flag.
Column groups, for example, still need a boundary at the first non-space.
`inTableText` classifies the buffer once on flush and sends mixed text to
`inBodyChars` as one run. Keeping a separate flag for the pending text also
worked, but duplicated state. The text list still grows geometrically for
streaming and for separate runs inserted before the same table.

## Capacity is not arena size

Sum of text list capacities and `doc.arena.queryCapacity()` in bytes, from
a whole-document parse. The arena reserves space in chunks. Removing all
27,249 bytes of slack in the hackernews text lists actually **increased**
arena capacity by 232 bytes. Allocation counts in `parse-zig check` stayed
the same on every input.

| Input          | Text capacity before |     After | Arena before |      After |
| -------------- | -------------------: | --------: | -----------: | ---------: |
| github-zig     |               23,797 |    23,068 |      497,646 |    497,646 |
| hackernews     |               31,153 |     3,904 |      113,778 |    114,010 |
| mdn-elements   |              130,573 |   101,473 |      321,724 |    319,690 |
| nested-divs    |                    0 |         0 |            0 |          0 |
| whatwg-spec    |            5,873,869 | 4,595,975 |   32,997,398 | 32,952,328 |
| wikipedia-html |              139,082 |   114,367 |    1,211,390 |  1,210,176 |

## Local timings

`5fb54f5` and this change, Zig 0.17.1 ReleaseFast, x86_64 Linux orb.
Built both with `zig build bench-install` before timing. Ran `parse-zig
--count=1 --benchtime=500ms` on the pinned corpus with `taskset -c 3`, 14
rounds alternating which binary ran first. Full-tree digests (mode, nodes,
links and data, ignoring list capacities) agreed for all six pages whole
and in 13-byte chunks. An independent model also checked placement of
triples of whitespace, NULLs, references and other characters in tables,
rows, cells, captions and templates, whole and split.

```
                     │     old     │                 new                 │
                     │   sec/op    │   sec/op     vs base                │
Parse/github-zig       2.321m ± 1%   2.296m ± 1%   -1.07% (p=0.039 n=14)
Parse/hackernews       590.4µ ± 4%   547.5µ ± 1%   -7.26% (p=0.000 n=14)
Parse/mdn-elements     2.658m ± 0%   2.374m ± 2%  -10.69% (p=0.000 n=14)
Parse/nested-divs      123.5m ± 1%   124.0m ± 2%        ~ (p=0.482 n=14)
Parse/whatwg-spec      237.7m ± 1%   229.8m ± 1%   -3.36% (p=0.000 n=14)
Parse/wikipedia-html   6.104m ± 1%   5.894m ± 2%   -3.44% (p=0.000 n=14)
geomean                9.313m        8.912m        -4.31%
```

Only hackernews and mdn-elements also showed a clear improvement in an
earlier 12-round trial (6.63% and 5.10% respectively). Treat the smaller
differences as inconclusive.
