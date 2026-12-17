# Borrow one-shot input

`parse` and `parseFragment` know the lifetime of the whole input. Reading it
directly should save the copy into `Tokenizer.feed` and let the tokenizer
start with EOF known. On the 15,526,743-byte spec, peak live bytes requested
by `parse` fell from 121,219,729 to 97,929,487. The document kept the same
97,778,480 bytes. These are local measurements, not performance claims.

`Tokenizer` reads a slice. In a one-shot parse it points at the caller's
bytes until `finish` returns. In a stream it points at the tokenizer's own
buffer, updated on every `feed`. This costs a slice and a store per feed.
Keeping two paths through the state machine would cost more to maintain.

## Memory and checks

Compared `b79a79a` with the change on the six pinned pages, both as documents
and as HTML `div` fragments. A wrapper around `std.heap.smp_allocator` counted
successful allocations and tracked live bytes through resize, remap and free,
excluding the caller's input. In all 12 cases the one-shot parse saved one
allocation and exactly the input buffer's capacity at peak. No change after
`finish` and parser cleanup. Each tree, including document mode, all node
slots and links, agreed with the streaming API given one chunk. In the WPT
and fuzz tests, overwrite the one-shot input before comparing it with a
bytewise parse. A borrowed text node in a negative control failed that check.

| Page           | Peak bytes saved per parse |
| -------------- | -------------------------: |
| github-zig     |                    419,718 |
| hackernews     |                     53,001 |
| mdn-elements   |                    343,793 |
| nested-divs    |                     75,128 |
| whatwg-spec    |                 23,290,242 |
| wikipedia-html |                    763,710 |

Reserving the exact input length instead would still copy and touch the
whole page. It reduced requested bytes without reducing peak RSS. With
borrowing, the median peak RSS of the document and fragment timing runs
below fell from 109,284 to 94,244 KiB. Untouched capacity counts towards
the allocator's byte total but need not be resident.

## Local timings

Zig 0.17.1 ReleaseFast on an x86_64 Linux orb. Built before timing. Each
sample used a fresh process on CPU 3. Read files outside the timed region;
time parsing and deinitializing with `std.heap.smp_allocator`. The tables
give benchstat's sec/op rows. The two one-shot drivers agree on direction
but differ on effect size.

`zig build bench-install`, counts checked before timing, 12 rounds alternating
which binary ran first, `--count=1 --benchtime=450ms`:

```
                     │     old      │                 new                 │
                     │    sec/op    │   sec/op     vs base                │
Parse/github-zig       2.343m ±  3%   2.198m ± 3%   -6.22% (p=0.000 n=12)
Parse/hackernews       558.3µ ±  7%   508.6µ ± 3%   -8.89% (p=0.000 n=12)
Parse/mdn-elements     2.388m ±  8%   2.221m ± 3%   -6.98% (p=0.000 n=12)
Parse/nested-divs      1.734m ± 10%   1.555m ± 9%  -10.34% (p=0.001 n=12)
Parse/whatwg-spec      234.6m ±  1%   217.3m ± 2%   -7.36% (p=0.000 n=12)
Parse/wikipedia-html   6.033m ±  5%   5.579m ± 6%   -7.52% (p=0.000 n=12)
geomean                4.441m         4.090m        -7.90%
```

Separate driver, 12 alternating rounds, files in lexical order, document then
fragment. Double the batch size until it takes at least 3 ms, then size a new
batch for 50 ms with at least one iteration. No meter or tree comparison in
the timed processes. Measured process peak RSS with `/usr/bin/time`.

```
                                          │     old     │                new                 │
                                          │   sec/op    │   sec/op     vs base               │
doc/bench/corpus-gen/github-zig.html        2.265m ± 2%   2.197m ± 5%  -2.97% (p=0.028 n=12)
frag/bench/corpus-gen/github-zig.html       2.272m ± 2%   2.187m ± 7%  -3.76% (p=0.024 n=12)
doc/bench/corpus-gen/hackernews.html        532.7µ ± 1%   513.3µ ± 1%  -3.64% (p=0.003 n=12)
frag/bench/corpus-gen/hackernews.html       532.0µ ± 5%   513.6µ ± 7%       ~ (p=0.052 n=12)
doc/bench/corpus-gen/mdn-elements.html      2.322m ± 2%   2.246m ± 1%  -3.27% (p=0.003 n=12)
frag/bench/corpus-gen/mdn-elements.html     2.320m ± 2%   2.238m ± 3%  -3.52% (p=0.000 n=12)
doc/bench/corpus-gen/nested-divs.html       1.699m ± 1%   1.680m ± 1%  -1.11% (p=0.024 n=12)
frag/bench/corpus-gen/nested-divs.html      1.700m ± 6%   1.662m ± 3%  -2.26% (p=0.008 n=12)
doc/bench/corpus-gen/whatwg-spec.html       233.9m ± 4%   227.9m ± 2%  -2.56% (p=0.002 n=12)
frag/bench/corpus-gen/whatwg-spec.html      233.5m ± 2%   225.2m ± 5%  -3.55% (p=0.014 n=12)
doc/bench/corpus-gen/wikipedia-html.html    5.861m ± 3%   5.685m ± 1%  -3.02% (p=0.002 n=12)
frag/bench/corpus-gen/wikipedia-html.html   5.859m ± 2%   5.609m ± 1%  -4.27% (p=0.002 n=12)
geomean                                     4.323m        4.188m       -3.12%
```

## Streaming tradeoff

Feeding a byte at a time was slower. A first run found a 3.5% cost on MDN.
Retested in 15 rounds rotating three binaries, 150 ms per sample. `borrow`
is the change; `guard` also skips the call to `@memmove` on an empty tail.
The extra branch did not remove the bytewise cost. Left it out. Results for
17-byte and 4 KiB feeds were mixed. The driver checked mode and every node
against one-shot parsing before timing, ignoring only text spare capacity.

```
                       │     old     │               borrow               │               guard                │
                       │   sec/op    │   sec/op     vs base               │   sec/op     vs base               │
Feed/hackernews/1        1.578m ± 1%   1.652m ± 1%  +4.65% (p=0.001 n=15)   1.628m ± 3%  +3.13% (p=0.002 n=15)
Feed/hackernews/17       661.2µ ± 2%   668.3µ ± 1%       ~ (p=0.325 n=15)   659.9µ ± 2%       ~ (p=0.233 n=15)
Feed/hackernews/4096     529.6µ ± 1%   544.0µ ± 3%       ~ (p=0.050 n=15)   538.7µ ± 2%  +1.70% (p=0.002 n=15)
Feed/mdn-elements/1      11.54m ± 2%   11.92m ± 2%  +3.28% (p=0.000 n=15)   11.88m ± 2%  +2.93% (p=0.001 n=15)
Feed/mdn-elements/17     3.240m ± 3%   3.237m ± 2%       ~ (p=0.486 n=15)   3.198m ± 3%       ~ (p=0.161 n=15)
Feed/mdn-elements/4096   2.321m ± 1%   2.258m ± 3%  -2.73% (p=0.004 n=15)   2.271m ± 3%  -2.16% (p=0.037 n=15)
geomean                  1.906m        1.934m       +1.45%                  1.919m       +0.66%
```
