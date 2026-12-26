<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="html" height="48">
  </picture>
</h1>

HTML in Zig, the way the WHATWG HTML standard parses it.

This project is incubating. It is unstable, its API will change, and it is not ready to depend on.

std has no HTML parser, and the Zig ones that follow the standard are GPL or stop short of it. This package implements the standard's parsing algorithm itself and checks it against the suites browsers use. Neither the tokenizer nor the parser does I/O, and both take input in any split, so a document can stream through them from a socket.

The tokenizer produces the expected tokens in all 7,045 html5lib-tests runs, including processing instructions. Twenty runs differ on parse errors, 16 only in the position of EOF. Tree construction builds the expected tree for 1,963 of the 1,967 web-platform-tests cases (3,898 runs across both scripting modes). The other four need DOM behavior beyond parsing (see Not implemented).

```zig
var doc = try html.parse(gpa, "<p class=intro>Hello, <b>world</b>", .{});
defer doc.deinit();
```

For untrusted input, pass `.{ .max_input_bytes = 1024 * 1024 }` to cap a document, fragment, or tokenizer stream at 1 MiB. The default is unlimited. `error.InputTooLarge` rejects the whole input or the chunk that would exceed the total. Use a bounded allocator such as `std.heap.FixedBufferAllocator` to cap allocations separately. `.max_depth` and `.max_formatting` keep deep nesting and unclosed tags such as `<b>` from costing quadratic time and memory: with `512` and `32`, only a document past those limits gets a different tree.

## What is in it

- [The parser](https://baskingspot.dev/html/#the-parser): `parse` and `Parser` run tree construction and return a `Document`, with the elements the markup implies.
- [The document tree](https://baskingspot.dev/html/#the-document-tree): `Document` is one array of nodes linked by index. It owns the strings the parser copies.
- [The tokenizer](https://baskingspot.dev/html/#the-tokenizer): `Tokenizer` is the stage before tree construction, for callers who want tokens and parse errors.
- [Conformance](https://baskingspot.dev/html/#conformance): the corpora that `just test` runs, and the cases that diverge from them.

Not implemented:

- Encoding sniffing. Input is UTF-8; a byte order mark is an ordinary character.
- Serializing a tree back to HTML.
- Tree construction parse errors. The tokenizer reports its own.
- What only a browser needs: scripts, custom elements, declarative shadow roots, the sanitizer, form association, and the `selectedcontent` cloning that §4.10 asks of the parser.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/html
```

Add the module to your build:

```zig
const html = b.dependency("html", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("html", html.module("html"));
```

html requires Zig 0.17.1 or later in the 0.17 series.

## Documentation

- The [guide](https://baskingspot.dev/html/) covers the parser, the document tree, the tokenizer, and the corpora behind them.
- The [API reference](https://baskingspot.dev/html/api/) documents every public symbol.
- [`docs/examples/`](docs/examples/) exercises the guide's parsing examples. `just test` compiles and runs them with the module's own tests.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides the toolchain and the site tools. `just` lists the recipes, and `just ci` runs what CI runs: the tests, lint, and the site build. `just guide` serves the guide with live reload, and `just doc` builds the whole site into `zig-out/site/html/`.

`just test` runs all five suites once in Debug. To run one, use `zig build test-unit`, `zig build test-tokenizer`, `zig build test-tree`, `zig build test-examples`, or `zig build test-stream`.

Corpus failures print a replay command, for example `zig build test-tree -Dcase=tests1.dat:2` or `zig build test-tokenizer -Dcase=test1.test:1`. The number counts cases from 1 within the pinned file, before expanding initial states or scripting modes. Replay keeps both whole and bytewise feeds.

`just test` replays the streaming seeds. `just fuzz` mutates both input and call order, checking tokens, errors and trees against a whole parse. Each seed in `test/stream.zig` puts the schedule before `|` and the markup after it. To replay a failure, add the printed seed to that list and run `zig build test-stream`. Shorten either side independently. Use `just fuzz 100K` for a longer run.

Use `just fuzz` when checking the exit status. Zig 0.17.1 can report a failing input and still exit successfully. The recipe checks the report and returns an error in that case.

`just bench-compare` times this parser against Go's x/net/html and Rust's html5ever on a pinned corpus of real pages; `bench/README.md` has the method.

## License

MIT. See [`LICENSE`](LICENSE). The vendored test corpora and the generated entity table come from elsewhere; [`THIRD_PARTY.md`](THIRD_PARTY.md) lists their terms. The logo files in `docs/static/` are baskingspot marks and are not covered by it. See [`docs/static/LICENSE`](docs/static/LICENSE).

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
