# Changelog

All notable changes to html are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `Tokenizer.Span` and `Tokenizer.nextWithSpan` report each token's byte range in the fed stream. `start` is inclusive and `end` is exclusive, counted in bytes before UTF-8 decoding and CR/CRLF conversion. Start tags, end tags, comments, doctypes, and processing instructions have spans covering their markup; `text` has none and `eof` has an empty span at the end. `Tokenizer.next` is unchanged.

### Changed

- `Tokenizer` reads ordinary text in comments, bogus comments, and escaped script data in runs, so long comments and escaped script text parse faster. Tokens, spans, and parse errors are unchanged.

## [0.1.0] - 2026-12-28

### Changed

- Building html now requires Zig 0.17.1 or later in the 0.17 series.

### Added

- `Parser.Options.max_depth` caps how deep elements nest, as browsers do, and how far a tag looks for an open element. `Parser.Options.max_formatting` caps how many formatting elements such as `<b>` the parser reopens in each block. With both set, deep nesting and unclosed tags take linear time and memory. The default for both is unlimited.
- `Tokenizer` indexes attribute names on wide tags to detect duplicates. `Parser` avoids repeated scans when merging many `html` or `body` attributes, ignoring unmatched end tags on deep stacks, and patching consecutive markers with the same name.
- `Parser.Options.max_input_bytes` and `Tokenizer.Options.max_input_bytes` cap total input bytes for documents, fragments and token streams. `parse`, `parseFragment` and both `feed` methods can now return `error.InputTooLarge`. The default is unlimited.
- `parse` and `parseFragment` no longer allocate a second buffer for the entire input. The returned `Document` still owns its strings.
- `Parser` no longer copies attributes from end tags. `Tokenizer` still returns them and reports `end_tag_with_attributes`.
- `Parser` compares the attributes of nested formatting elements such as `<b>` in linear time when their names appear in the same order. It can repair misnested formatting without growing the list of active formatting elements to replace an entry.
- `parse`, `parseFragment`, and `Parser` implement the HTML Living Standard's tree construction. They build the same `Document` without empty text nodes for any input split, including around CDATA in SVG and MathML. They process table text in runs, parse nested `<div>` start tags in linear time, check for open templates in constant time, and use linear space to merge attributes from repeated `<html>` and `<body>` tags. They build the expected tree for 1,963 of the 1,967 web-platform-tests tree construction cases; the other 4 expect `selectedcontent` cloning, which needs the DOM. `Parser.Context` fields no longer have defaults, so callers construct with `Context.init` instead of `.{}` or a partial literal.
- `Parser` applies `<template for>` to matching `<?marker>` and `<?start>` processing instructions in documents and fragments, including SVG and MathML. It looks up unique marker names without rescanning the tree. Removing the markers can leave adjacent text nodes.
- `Document`: the parsed tree, with `node`, `element`, and `children` to walk it and `insertBefore`, `append`, and `remove` to change it. `Document.create` returns `error.OutOfMemory` when it runs out of node indices. `Document.Attribute`, `Document.Node`, and `Document.Element` fields no longer have defaults, so callers construct with `Attribute.init`, `Node.init`, or `Element.init` instead of `.{}` or a partial literal.
- `Tokenizer`: the HTML Living Standard's streaming tokenizer, with every parse error code. On 64-bit systems, input and attribute buffers can exceed 4 GiB. Splitting a UTF-8 character across feeds preserves the order of parse errors. `eof_in_processing_instruction` points to the end of the input. `Tokenizer.next` returns the text for a named reference such as `&amp;` as soon as the semicolon arrives. It produces the expected tokens in all 7,045 html5lib-tests runs. Twenty runs differ on parse errors, 16 only in the position of EOF.
