# Compare formatting attributes in place

With 256 nested `b` tags, each with 64 common attributes followed by a
distinct `id`, parsing took 204 ms locally. Looking up every name from
the beginning of the other list made each comparison quadratic in the
attribute count. Comparing names in pairs first cut that to 18 ms.

Formatting entries are HTML elements with unique, unnamespaced attributes.
When the names at a position differ, look up the other value by name. This
keeps attribute order immaterial without sorting or allocating. Reversed
lists can still take quadratic time, as can a long sequence of distinct
formatting entries. The third match from the end is always the earliest:
the list keeps at most three equivalent entries after the last marker.

## Checks and local timings

Compared the reconstructed formatting chain with a model that keeps each
entry with fewer than three equivalent entries following it before a
marker. Checked 8,113 fragments, including duplicate names and reordered
attributes. Tree digests matched with whole and 53-byte feeds. Allocation
counts and bytes matched for all 17 inputs.

Zig 0.17.1 ReleaseFast, x86_64 Linux orb, `zig build bench-install` at
`0ed8d09` and with the change. Alternated which binary ran first on CPU 3,
`--count=1`. These are benchstat's sec/op rows. Generated inputs start
with `<!doctype html><body>`, 12 rounds of 180 ms:

- `paired-N`: 256 nested `b` tags, attributes `a0=0` through `a63=63` for N = 64, then `id=0` through `id=255` on successive tags. `reversed-N` reverses the common attributes on every other tag.
- `distinct`: 2,048 nested `b` tags with just the distinct `id`.
- `same`: 2,048 copies of `<b a=1 b=2 c=3>`. `reorder` reverses the attributes on every other tag.
- `reconstruct`: 500 copies of `<p><b><i><u>word</p><p>next</u></i></b></p>`.
- `rich`: 500 copies of `<p><strong>Title</strong> <a href="/page" class=internal>See <i>here</i></a> <em>now</em> and <code>text</code> with <b>bold</b>.</p>`.

```
                  │     old      │                 new                 │
                  │    sec/op    │   sec/op     vs base                │
Parse/distinct       20.75m ± 2%   20.15m ± 6%        ~ (p=0.219 n=12)
Parse/paired-16     15.013m ± 1%   4.326m ± 2%  -71.18% (p=0.000 n=12)
Parse/paired-4       2.310m ± 6%   1.367m ± 2%  -40.82% (p=0.000 n=12)
Parse/paired-64     203.72m ± 5%   17.66m ± 3%  -91.33% (p=0.000 n=12)
Parse/reconstruct    814.8µ ± 6%   844.3µ ± 6%        ~ (p=0.101 n=12)
Parse/reorder        1.248m ± 3%   1.245m ± 5%        ~ (p=0.551 n=12)
Parse/reversed-16   14.905m ± 2%   8.752m ± 3%  -41.28% (p=0.000 n=12)
Parse/reversed-4     2.292m ± 2%   1.820m ± 4%  -20.58% (p=0.000 n=12)
Parse/reversed-64    209.8m ± 3%   106.2m ± 6%  -49.36% (p=0.000 n=12)
Parse/rich           1.652m ± 3%   1.708m ± 5%        ~ (p=0.319 n=12)
Parse/same           1.254m ± 3%   1.172m ± 5%   -6.57% (p=0.006 n=12)
geomean              7.072m        4.217m       -40.38%
```

Pinned inputs, 14 rounds of 500 ms:

```
                     │     old     │                 new                 │
                     │   sec/op    │    sec/op     vs base               │
Parse/github-zig       2.198m ± 2%   2.228m ±  5%       ~ (p=0.701 n=14)
Parse/hackernews       505.7µ ± 3%   517.5µ ±  7%       ~ (p=0.427 n=14)
Parse/mdn-elements     2.264m ± 7%   2.266m ± 11%       ~ (p=0.482 n=14)
Parse/nested-divs      1.578m ± 5%   1.603m ±  5%       ~ (p=0.401 n=14)
Parse/whatwg-spec      221.6m ± 4%   225.0m ±  2%       ~ (p=0.352 n=14)
Parse/wikipedia-html   5.641m ± 4%   6.033m ±  6%  +6.93% (p=0.039 n=14)
geomean                4.131m        4.225m        +2.29%
```

The apparent Wikipedia slowdown did not repeat with the same binaries,
26 rounds of 950 ms, `--filter=Parse/wikipedia`. No claim on real pages.

```
                     │     old     │              new              │
                     │   sec/op    │   sec/op     vs base          │
Parse/wikipedia-html   5.869m ± 3%   5.859m ± 4%  ~ (p=0.877 n=26)
```

## Replace entries without growing the list

The adoption agency algorithm replaces one formatting entry. Inserting
before removing the old one could still grow a full list. With 33 active
entries, the 175-byte `full` input below grew the list from 33 to 83 slots.
Keeping the bookmark relative to the first clone allows removing the old
entry before inserting its replacement. Capacity stayed at 33. `check`
reported 10 allocations and 7,094 bytes, down from 11 and 7,426. No change
in allocations on the other three inputs or clear change in time.

Checked the reconstructed order after eight passes and compared trees
before and after on 62,500 inputs. Both binaries use the paired attribute
comparison above. Same machine, 14 alternating rounds of 220 ms, no prefix:

- `full`: three copies of `<i><u><em><strong><small><big><font><tt><s><strike>` then `<code><nobr><b><p></b>`.
- `balanced`: 512 copies of `<p><strong>A <i>B</i></strong></p>`.
- `move`: 512 copies of `<object><s><b><i><u><em><strong><p><small>x</b>y</p>z</object>`.
- `stay`: 512 copies of `<object><b><p>x</b>y</object>`.

```
               │     old     │                new                 │
               │   sec/op    │   sec/op     vs base               │
Parse/balanced   510.7µ ± 9%   522.3µ ± 4%       ~ (p=0.910 n=14)
Parse/full       6.418µ ± 3%   6.265µ ± 2%       ~ (p=0.056 n=14)
Parse/move       1.293m ± 2%   1.310m ± 2%       ~ (p=0.541 n=14)
Parse/stay       498.0µ ± 2%   498.5µ ± 3%       ~ (p=0.769 n=14)
geomean          214.3µ        215.0µ       +0.30%
```
