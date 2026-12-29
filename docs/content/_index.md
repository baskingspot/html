+++
title = "html"
+++

HTML in Zig, the way the WHATWG HTML standard parses it.

std has no HTML parser, and the Zig ones that follow the standard are GPL or stop short of it. This package implements the standard's parsing algorithm itself and checks it against the suites browsers use. Neither the tokenizer nor the parser does I/O, and both take input in any split, so a document can stream through them from a socket.

The tokenizer produces the expected tokens in all 7,045 html5lib-tests runs, including processing instructions. Twenty runs differ on parse errors, 16 only in the position of EOF. Tree construction builds the expected tree for 1,963 of the 1,967 web-platform-tests cases (3,898 runs across both scripting modes). The other four need DOM behavior beyond parsing.

- [The parser](#the-parser): `parse` and `Parser` run tree construction and return a `Document`, with the elements the markup implies.
- [The document tree](#the-document-tree): `Document` is one array of nodes linked by index. It owns the strings the parser copies.
- [The tokenizer](#the-tokenizer): `Tokenizer` is the stage before tree construction, for callers who want tokens and parse errors.
- [Conformance](#conformance): the corpora that `just test` runs, and the cases that diverge from them.
- [Limits](#limits): what a reader might expect and does not get, from encoding sniffing to serializing.

The [API reference](api/) documents every public symbol.

# Getting started

## Install

Add the package to `build.zig.zon`:

```sh
zig fetch --save https://baskingspot.dev/html/v0.1.0.tar.gz
```

Then wire the module in `build.zig`:

```zig
const html = b.dependency("html", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("html", html.module("html"));
```

html requires Zig 0.17.1 or later in the 0.17 series.

## Import it

```zig
const html = @import("html");
```

`std` has no `html` namespace, so the import name does not collide.

## Parse a document

```zig
var doc = try html.parse(gpa, "<p class=intro>Hello, <b>world</b>", .{});
defer doc.deinit();
walk(&doc, .root, 0);
```

```zig
fn walk(doc: *const html.Document, parent: html.Node.Index, depth: u32) void {
    var children = doc.children(parent);
    while (children.next()) |child| {
        switch (doc.node(child).data) {
            .element => |element| std.debug.print("{d} <{s}>\n", .{ depth, element.name }),
            .text => |text| std.debug.print("{d} {s}\n", .{ depth, text.items }),
            else => {},
        }
        walk(doc, child, depth + 1);
    }
}
```

That prints `html`, `head`, `body`, `p`, `Hello, `, `b`, and `world`: the parser adds the elements the markup implies, as browsers do.

`parse` and `parseFragment` read the input directly. The returned document owns its strings, so you can reuse or free the input as soon as the call returns.

`parse` can return `error.OutOfMemory` or, with an [input limit](#limits), `error.InputTooLarge`. Malformed markup is not an error; the standard says how to recover, and the parser recovers the same way.

## Stream the input

A `Parser` takes bytes as they arrive, in any split, and returns the document at the end:

```zig
var parser: html.Parser = try .init(gpa, .{});
defer parser.deinit();
try parser.feed("<ul><li>one<li>t");
try parser.feed("wo</ul>");
var doc = try parser.finish();
defer doc.deinit();
```

Splitting the input never changes the tree. The corpus tests check that by feeding every case one byte at a time. You can reuse the input buffer as soon as `feed` returns.

## Parse a fragment

`parseFragment` parses markup as the contents of an element, the way `innerHTML` does:

```zig
var fragment = try html.parseFragment(gpa, "<td>cell", .init(.html, "tr"), .{});
defer fragment.deinit();
```

The context element sets the insertion mode and the namespace. Pass its exact local name: `tr` for an HTML table row, `foreignObject` for the SVG element. The parser does not change the case of a context name. The fragment's nodes are the children of `.root`.

## Take tokens

The tokenizer runs on its own when the tree is not wanted:

```zig
var tokenizer: html.Tokenizer = .init(gpa, .{ .errors = .collect });
defer tokenizer.deinit();
try tokenizer.feed("<p class=intro>Hello");
tokenizer.finish();
while (try tokenizer.nextWithSpan()) |spanned| {
    const token = spanned.token;
    switch (token) {
        .start_tag => |tag| {
            const span = spanned.span.?;
            std.debug.print("<{s}> at {d}..{d}\n", .{ tag.name, span.start, span.end });
        },
        .text => |text| std.debug.print("{s}\n", .{text}),
        .eof => break,
        else => {},
    }
}
```

`next` and `nextWithSpan` return null when the tokenizer needs more input. Break on `eof`: every later call returns `eof` again. A token's slices stay valid until the next call or until you free the tokenizer. A feed boundary can split text across multiple `text` tokens. Read adjacent runs as one string.

`nextWithSpan` returns each token with a `Span` in bytes of the fed stream: `start` is inclusive, `end` is exclusive, and offsets count raw bytes before UTF-8 decoding or CR/CRLF conversion. A start or end tag, comment, doctype, or processing instruction spans from its `<` through its final `>`. A comment or doctype that EOF closes spans to the end of the input; an unfinished tag or processing instruction produces no token. A token's span covers its markup, not its decoded payload, so an empty comment such as `<!---->` still has a non-empty span. `text` has no span because character references and newline conversion change its bytes. `eof` has an empty span at the end of the input.

# The parser

Tree construction applies the standard's rules to the tokenizer's tokens and builds the tree:

- The elements the markup implies. `html`, `head`, and `body` appear even when the markup omits them.
- Misnested formatting. The adoption agency repairs `<b>one<i>two</b>three</i>` the way browsers do.
- Tables and foster parenting. Content between `<table>` and its cells moves in front of the table, as the standard requires.
- `template` elements. An ordinary template holds a separate fragment in `Element.template_contents`. A matching `<template for="x">` instead inserts its contents at `<?marker name="x">` or replaces the range between `<?start name="x">` and `<?end>`. Without a matching marker in scope, the template stays in the tree.
- Foreign content. SVG and MathML elements keep their namespace and the case of their names, such as `foreignObject`.
- Quirks mode. The DOCTYPE decides `Document.mode`, and the mode decides a few layout-adjacent rules in the tree.

`Parser.Options.scripting` decides one thing: whether `noscript` holds raw text, as in a browser with scripting enabled, or markup. It defaults to `.enabled`.

`Parser.finish` transfers the tree to the caller. You can free the parser immediately and keep using the `Document`. Keep the allocator alive until you have called `deinit` on both. `doc.deinit()` frees the tree and its strings, so nodes and text slices must not outlive it.

If `feed`, `next`, or `finish` returns `error.OutOfMemory`, call `deinit` on the parser or tokenizer. To try again, start from the beginning with a new instance. The failed operation may have consumed input.

# The document tree

A `Document` is one array of nodes. A node refers to its parent, children, and siblings by `Node.Index`. The parser stores strings in the document's arena, except for known tag names, which are static.

- `.root` is the document, or the fragment for `parseFragment`.
- `.none` is the null index.
- `doc.node(index)` returns a node; `doc.children(parent)` returns an iterator with `next()`.
- `doc.element(index)` returns an `Element` when the node is one.

An `Element` carries its namespace, its local name, its `Tag` (the parser's enum of the tags it treats specially, or `.other`), and its attributes. An attribute carries its namespace, its local name, and its value, so `xlink:href` is name `href` in the XLink namespace. `element.attribute("class")` looks up an HTML attribute by name.

A text node holds an `ArrayList(u8)`. The parser appends text to the preceding text node when it can. Removing template markers can leave separate text nodes next to each other.

Keep indices across `doc.create` calls. Growing the array can invalidate pointers from `node`, `nodeMut`, and `element`. `create` stores slices without copying their contents. Use `doc.dupe` to copy a string into the document and `doc.arena.allocator()` for other storage such as attribute arrays.

To move a subtree, call `remove` before `append` or `insertBefore`. The new parent must be outside the subtree. Pass a child of the new parent as `before`, or `.none` to append. Removing a node leaves its index valid until `doc.deinit()`.

# The tokenizer

`Tokenizer` is the tokenizer of §13.2.5, with the public API the parser uses:

- `feed` appends bytes. They are copied, so the caller may reuse the buffer.
- `finish` marks the end of the input.
- `next` returns the next token, or null when it needs more input.

`Token` is the standard's union: `doctype`, `start_tag`, `end_tag`, `comment`, `processing_instruction`, `text`, and `eof`. Character tokens arrive in runs as `text`.

Set `.errors = .collect` to record parse errors in `tokenizer.errors`. A `ParseError` carries the standard's code, the line, and the column, both counted from one. Columns count UTF-16 code units, as browsers and html5lib-tests do, so a code point above U+FFFF takes two. You can read and clear the list after any call to `next`. An error can arrive before the token it concerns, even when `next` returns null.

`Parser` chooses the tokenizer's state from the tree. When using `Tokenizer` alone, you supply that context. For example, after an HTML `<title>` start tag, call `tokenizer.setState(.rcdata)` before calling `next` again. Otherwise `<b>` inside the title becomes a tag instead of text. The tokenizer remembers the last start tag automatically. Use `setLastStartTag` only to seed or override that name, in ASCII lowercase.

# Conformance

`just test` runs the parser against the corpora browsers use. It feeds each input whole and one byte at a time and compares the results.

- The tokenizer corpus is `test/html5lib-tests/tokenizer/`, vendored at a pinned commit. Each case runs in every initial state it specifies, except for four inputs with lone surrogates that UTF-8 cannot represent.
- The tree construction corpus is `test/wpt-tree-construction/`, vendored from web-platform-tests. Each case runs with scripting enabled and disabled unless it specifies one mode.
- `xmlViolation.test` is excluded. Its expectations assume the "coercing an HTML DOM into an infoset" tweaks, which are not tokenizing.

For an unfinished processing instruction such as `<?a a`, the tokenizer reports `eof_in_processing_instruction` at the end of input (column 6). [Sixteen tests](https://github.com/html5lib/html5lib-tests/issues/202) put that error at the end of the target (column 4). Three other tests expect a retired error code for `<?`, and one expects two errors at the same position in the opposite order.

Full runs check the file lists, run counts, and identities of skipped and divergent cases. Each entry in `known_divergences` in `test/tokenizer.zig` or `test/tree.zig` specifies the exact result the parser should produce instead. The test fails if that result changes, even if it now matches the corpus.

# Limits

`parse`, `parseFragment`, `Parser.init`, `Parser.initFragment`, and `Tokenizer.init` accept `max_input_bytes`. The default (`null`) allows any input size. Zero allows only empty input. The limit counts raw bytes before UTF-8 decoding or newline conversion and excludes the fragment context.

Whole parses return `error.InputTooLarge` before allocating. When streaming, `feed` counts all bytes accepted so far, even those already consumed. If the next chunk would exceed the limit, `feed` returns `error.InputTooLarge` without accepting any of it. You can retry with a smaller chunk or finish the accepted prefix.

Input size does not predict tree size. To cap allocations separately, pass a bounded allocator to the parser or tokenizer. For example, given a writable byte slice `storage`:

```zig
var buffer: std.heap.FixedBufferAllocator = .init(storage);
var doc = try html.parse(buffer.allocator(), bytes, .{ .max_input_bytes = 1024 * 1024 });
defer doc.deinit();
```

Keep `buffer` and `storage` alive until you free the document. Exhausting the buffer returns `error.OutOfMemory`, as does exhausting the node indices in `Document.create`. Neither budget limits execution time.

Two more options of the parser keep small input from costing quadratic time or memory. Both are off by default, since they change the tree of a document that goes past them:

```zig
var doc = try html.parse(gpa, bytes, .{ .max_depth = 512, .max_formatting = 32 });
defer doc.deinit();
```

`max_depth` caps how many elements nest in each other, at least 2. An element that would go deeper follows its parent instead, as in browsers, which stop near 512. Then a recursive walk like the one above has a bounded depth. A `template` counts as one level above its contents; one at the limit keeps only their text. An end tag also closes nothing further than `max_depth` open elements away.

`max_formatting` caps how many formatting elements, such as `<b>` and `<font>`, the parser reopens when a block closes them early. Without it, 43 KB of 2,000 different unclosed `<font>` tags and 2,000 paragraphs make four million nodes. The limit applies within each table cell, caption, template, and object, and the oldest elements are dropped first.

Without `max_depth`, use an explicit stack instead of the recursive walk above for deeply nested trees.

What a reader might expect and does not get:

- Encoding sniffing. Input is UTF-8. A byte order mark is an ordinary character.
- Serializing a tree back to HTML.
- Tree construction parse errors. The tokenizer reports its own; the parser reports none.
- What only a browser needs: scripts, custom elements, declarative shadow roots, the sanitizer, form association, and the `selectedcontent` cloning that §4.10 asks of the parser.
