# html bench

Parse benchmarks: this package against the HTML parsers Go and Rust programs use, over one pinned corpus of real pages.

These are local numbers, for iterating. They are not claims: a number that gets quoted in the README needs a run on dedicated hardware, as `baskingspot/compress/bench` does on the EC2 fleet.

## Arms

Each arm reads every `.html` file in `bench/corpus-gen/` from the repository root. The comparison uses one row per document in the Go benchmark format: `BenchmarkParse/<document>`, the iterations, ns/op, and MB/s. With `check` each arm prints each document's node counts and one parse's allocations.

| Arm    | Program                                  | Library                                                                                      | What a row times                                                                                                                    |
| ------ | ---------------------------------------- | -------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| `zig`  | `bench/zig/parse.zig`, `zig build bench` | this package                                                                                 | `html.parse` from the bytes into a `Document`, then `deinit`, with `std.heap.smp_allocator`. testingx sizes the loop.               |
| `go`   | `bench/go`                               | `golang.org/x/net/html` v0.62.0, pinned in `go.sum`                                          | `html.Parse` from a `bytes.Reader`, garbage collection included. Go's `testing.Benchmark` sizes the loop.                           |
| `rust` | `bench/rust`                             | `scraper` 0.29.0, which is html5ever 0.40.1 building an ego-tree DOM, pinned in `Cargo.lock` | `String::from_utf8_lossy` (scraper takes `&str`), `Html::parse_document`, and dropping the tree. The loop is sized the way Go's is. |

scraper stands for Rust because html5ever is the only Rust parser that implements the standard's tree construction, and scraper is how Rust programs use it; `markup5ever_rcdom` calls itself a test-only DOM. All three arms parse with scripting enabled, their default.

scraper's default `errors` feature collects parse errors in the tree's `Html` object, including during timing. The Rust arm's global allocator counts allocations for `check`. Outside `check`, each allocation pays one relaxed atomic load for that.

## Equivalence

`just bench-compare` runs every arm's `check` first. It stops before timing if the counts of elements, attributes, text nodes, text bytes, or comments differ. The allocation columns are not compared; each language counts differently.

Even with valid UTF-8 and matching counts, attributes and tree structure can differ. For example, Go leaves a bare `xmlns` on `<svg>` in no namespace, while Zig assigns it the XMLNS namespace. Both count one attribute.

x/net/html refuses documents nested deeper than 512 elements. The check accepts that specific error only for Go on `nested-divs`. Zig and Rust must still agree on that document. Go prints a `# SKIP` comment instead of a timing row. Compare individual rows: Go's geometric mean covers a different set of documents.

## Corpus

`bench/corpus/sources.tsv` lists the pages and `bench/corpus/SHA256SUMS` pins their bytes; neither the pages nor their copyright are ours, so only the hashes are committed. `just bench-corpus` fetches each page into the gitignored `bench/corpus-gen/` and fails on any difference. Each URL is a Wayback Machine `id_` capture, which serves the original bytes and does not change.

| Document         | Size     | Shape                                                                  |
| ---------------- | -------- | ---------------------------------------------------------------------- |
| `github-zig`     | 273 KiB  | a GitHub repository page: attribute-heavy markup, inline SVG           |
| `hackernews`     | 34 KiB   | Hacker News: table layout, short text                                  |
| `mdn-elements`   | 224 KiB  | an MDN reference page: prose, lists, many comments                     |
| `wikipedia-html` | 497 KiB  | a Wikipedia article: prose, tables, references                         |
| `whatwg-spec`    | 14.8 MiB | the HTML standard on one page: long prose, about 333,000 elements      |
| `nested-divs`    | 49 KiB   | generated: 10,000 nested `div` elements to test paragraph scope lookup |

## Method

`just bench-compare [ROUNDS]` (default 10) builds the three arms, checks equivalence, then runs the requested number of rounds. Choose a positive integer. Each round runs each arm once, in rotating order, so drift on the machine lands on every arm alike. The recipe pins all timings to the last CPU in the process's Linux affinity mask with `taskset` and sets `GOMAXPROCS=1` for Go. `benchstat` then compares the arms' rows with the Zig arm as the base. Everything lands in `zig-out/bench-compare/`: the raw output, the check tables, and `benchstat.txt`.

`just bench` runs the Zig arm alone. Include the parent benchmark in testingx's filter: `just bench --count=10 --filter=Parse/wikipedia`. Only this recipe honors `TESTINGX_BENCH_*` settings. The comparison needs all the rows in Go benchmark format.

Three more Zig rows time the same pages, including setup and cleanup. `Stream` feeds 4 KiB chunks to `Parser`, `Fragment` parses in an HTML `div` context, and `TokenizerErrors` feeds the whole page to a standalone tokenizer and collects errors through EOF without tree construction. `just bench-compare` selects only `Parse`.

For Zig allocation counts, run `just bench check`. The driver rejects `--benchmem` and `-m` because testingx counts only allocations through `b.allocator`. Timed parses use `std.heap.smp_allocator` directly so each iteration frees its tree.

## Verification throughput

`just bench-verify` runs separately from the parse benchmarks. It uses Debug and the test allocator, needs no corpus download, and reports cases/sec for three fixed inputs in `test/verify.zig`: a streaming document, a fragment in a `table` context, and malformed markup that triggers tokenizer errors.

Each row warms up once, then times 500 complete cases. One case sets up both parses, feeds the same input whole and byte by byte, compares the trees or the tokens and collected errors through EOF, and frees both results. A mismatch fails the run. Repeat the command on the same machine and compare each row with itself across revisions.
