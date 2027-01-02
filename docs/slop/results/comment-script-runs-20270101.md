# Read comments and escaped script text in runs

`commentBody`, `bogusComment`, `scriptEscaped`, and `scriptDoubleEscaped`
stepped one code point at a time. Ordinary `text` already called `takeRun`.
Each state now takes a run first: `commentBody` only in `.comment`
(stops at `<` and `-`), `bogusComment` (stops at `>`), and the two script
functions only in `.script_data_escaped` and `.script_data_double_escaped`
(stops at `-` and `<`).

`>` is ordinary text in the escaped and double-escaped states
(§13.2.5.20, §13.2.5.27); only the dash-dash states track it
(§13.2.5.22, §13.2.5.29). The run starts only when the state is the base
one, so dash, dash-dash, and less-than transitions stay unchanged.
`takeRun` stops at CR, NULL, controls, noncharacters, and invalid or
incomplete UTF-8, and updates line and UTF-16 column like `advance`, so
spans and error positions do not change.

## Checks

- Hosted CI on `0b33b1e`: 7045 html5lib tokenizer runs, 3898 WPT tree runs,
  example tests, streaming seeds, and the tokenizer unit tests passed.
- New unit tests in `src/Tokenizer.zig` check comment and bogus comment
  data, spans and parse-error lines/columns across whole and chunked feeds,
  including NUL, CRLF, control and noncharacter input and a 4-byte code
  point. They also check escaped and double-escaped script text, end tag
  spans, EOF errors, and the `>`, `-->`, `<script>` state controls.
- `comments and bogus comments keep data, spans, and error positions in
  runs` and `escaped script runs keep text, end tag spans, and error
  positions` use chunks of the whole input, 1, 2, 5, and 7 bytes.
- `comment and escaped script states read ordinary text in one step` is
  white-box: one `step` must consume a 72-byte run in `.comment`,
  `.bogus_comment`, `.script_data_escaped`, and
  `.script_data_double_escaped`. It advances one byte per step on the
  parent.
- Whole-document digests (mode, node count, element names, attributes,
  text, comments, doctypes, processing instructions) matched between the
  parent and new binaries on all five timing inputs.

## Local timings

Zig 0.17.1 ReleaseFast, aarch64 Linux. Built a small driver against
`src/root.zig` at parent `8e0dfa2` and at `0b33b1e`, using the same driver
source. Each row parses one generated document with `html.parse` and
`std.heap.smp_allocator`, with `deinit` inside the timed loop. One warmup,
then 5 batches of 10 parses; each binary ran in three alternating rounds;
the table shows medians of the three per-batch best nanoseconds per parse.
The driver lives in `/tmp` scratch and is not committed.

Inputs (generated, byte counts as measured):

- `comments-20x200`: 20 comments, each `<!--` + 200 lines of 55 bytes +
  `-->`, 220,140 bytes.
- `bogus-20-long`: 20 bogus comments, each `<!` + 18,000 bytes + `>`,
  360,060 bytes.
- `script-escaped`: `<script><!--` + 246,000 bytes of plain script text +
  `--></script>`, 246,024 bytes.
- `script-double`: `<script><!-- <script>` + 247,000 bytes of plain script
  text + `--></script>`, 247,033 bytes.
- `short-comments`: 21,143 lines of `<!--short-->`, 274,859 bytes.

```
case             parent ns/parse   new ns/parse   speedup
comments-20x200      2,628,037         269,683      9.7x
bogus-20-long        4,092,617         426,940      9.6x
script-escaped       3,047,746         351,471      8.7x
script-double        3,069,670         352,591      8.7x
short-comments       3,996,287       2,969,014      1.3x
```

Raw per-round ns/parse, parent then new:

```
comments-20x200: P 2628620 2624282 2628037   N 265131 285610 269683
bogus-20-long:   P 4086467 4092617 4106971   N 425360 426940 430498
script-escaped:  P 3089608 3047746 3046770   N 350952 351471 351616
script-double:   P 3067550 3104425 3069670   N 352591 353083 351691
short-comments:  P 3988346 3996287 4014777   N 2961502 2969014 3046439
```

## Tried and dropped

Kept the issue's shape: runs only in the four base states, no new state
or field. Extending runs into the dash or less-than states did not fit
because those states track `>` and `<`; each branch already consumes one
character. Adding `>` to the script escaped stop set would have been
wrong: it is ordinary text in the escaped state and only the dash-dash
state returns to script data. The parent corpus and hosted runs showed no
tree changes on ordinary documents.
