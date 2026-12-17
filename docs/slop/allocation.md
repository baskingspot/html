# Allocation

## What a `Document` owns

- `nodes`: one `ArrayList(Node)` on the gpa. Nodes link by `Node.Index`
  (`u32`), so the array grows and moves without pointers to fix up.
- `arena`: an `ArenaAllocator` on the gpa holding every string the tree keeps:
  `.other` element names, attribute arrays and their strings, comments,
  doctype fields, processing instructions, and text.
  Names of known tags point at the static `@tagName(tag)` and take nothing.

`Document.deinit` frees both. `parse` returns the document by value, so the
caller owns them.

The node array is deliberately not in the arena. An arena grows only its newest
allocation in place, and strings land between node appends, so every resize
of an arena-backed array would leave a dead copy behind; on whatwg-spec,
333,000 elements, that is megabytes.

## What parsing owns

Scratch on the gpa, freed by `Parser.deinit`, so the document holds only the
tree:

- Parser: the open elements, active formatting elements, template modes,
  attribute scratch, and pending table text. Deep stack searches summarize
  HTML tags in a bit set. A search for an unknown tag can also index the
  document-owned names in that prefix. Only a `<template for>` lookup
  builds the marker index. Its decoded names live in a separate scratch
  arena, so returning a document does not keep them. See
  `results/marker-lookup-20261217.md`.
- Tokenizer: the input buffer and one `ArrayList` per kind of token data. Each
  is cleared with `clearRetainingCapacity` per token, so allocation stops once
  they are warm. Tags with over 16 attributes use a reusable hash table of
  span indices, not slices into the moving byte buffer. A token's slices
  borrow the buffers until the next `next`.
  `feed` copies the caller's bytes and slides the unconsumed tail to the front.
  `parse` and `parseFragment` instead give `finish` a read-only view of the
  caller's bytes. They leave the tokenizer's input buffer empty. See
  `results/one-shot-input-20261217.md`.

## Attributes

An element starts with an exact-size slice and one allocation for all its
attribute strings. Formatting clones share both. Only `html` and `body` can
gain attributes later, from stray start tags. The first time a tag adds an
attribute, `mergeAttributes` moves that element's slice into a growing list
in the document arena. The parser keeps the two lists' capacities so the
next merge can append instead of copying the slice again. No other node
needs the space for a capacity. Merging into 32 or more attributes builds
a parser-owned name set for that element. See `results/attribute-merge-20261217.md`
and `results/lookup-scaling-20261217.md`.

## Text

A text node is an `ArrayList(u8)` in the arena, because adjacent text appends
to it. A new node gets exactly its length; appends grow geometrically, and
`ArrayList` tries the arena's in-place remap first. A plain slice regrown on
each append would be quadratic when other arena allocations interleave, as
foster-parented text does. Processing table text in runs avoids growing most
of those nodes in the first place. Measurements: `results/text-capacity-20261030.md`
and `results/table-text-20261217.md`.

## Known costs

- `Document.remove` unlinks a node; its slot and strings stay until `deinit`.
  Fine for parse-then-read; a long-lived, mutation-heavy DOM would grow.
- There is no leaky variant like toml's `parseFromSliceLeaky`. A caller's arena
  would still need a separate allocator for the node array, for the reason
  above.
- Text nodes that grow keep their growth slack.
