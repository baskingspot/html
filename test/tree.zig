//! The web-platform-tests tree construction corpus, run against the public
//! API.
//!
//! `test/wpt-tree-construction/` holds the `.dat` files of WPT's
//! `html/syntax/parsing/resources`, whose format its `README.md` describes.
//! For each scripting mode a case allows, compare a one-shot parse with
//! a bytewise parse, then check the tree against WPT. The parser does not
//! report tree construction errors, so the tests do not compare them.
//!
//! The tests read the corpus from the build root, so `build.zig` sets the test
//! runner's working directory.

const std = @import("std");
const ArrayList = std.ArrayList;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const html = @import("html");
const Document = html.Document;
const Node = html.Node;
const Parser = html.Parser;

const suite = @import("corpus.zig");
const parseBoth = @import("documents.zig").parseBoth;

const corpus = "test/wpt-tree-construction";
const max_file_size = 16 * 1024 * 1024;
const max_reports = 25;

/// §4.10 clones the selected option's children into `selectedcontent` when
/// popping an `option`. Without DOM selectedness only this empty subtree is
/// allowed to differ. Pin the rest of each tree independently of the fixture.
const empty_selectedcontent =
    \\| <html>
    \\|   <head>
    \\|   <body>
    \\|     <select>
    \\|       <button>
    \\|         <selectedcontent>
    \\|       <option>
;

const known_divergences = [_]struct { file: []const u8, data: []const u8, tree: []const u8 }{
    .{
        .file = "webkit02.dat",
        .data = "<select><button><selectedcontent></button><option>X",
        .tree = empty_selectedcontent ++ "\n|         \"X\"",
    },
    .{
        .file = "webkit02.dat",
        .data = "<select><button><selectedcontent></button><option>x<i>i<b>ib</i>b",
        .tree = empty_selectedcontent ++ "\n" ++
            \\|         "x"
            \\|         <i>
            \\|           "i"
            \\|           <b>
            \\|             "ib"
            \\|         <b>
            \\|           "b"
        ,
    },
    .{
        .file = "webkit02.dat",
        .data = "<select><button><selectedcontent></button><option>X<option>Y",
        .tree = empty_selectedcontent ++ "\n" ++
            \\|         "X"
            \\|       <option>
            \\|         "Y"
        ,
    },
    .{
        .file = "webkit02.dat",
        .data = "<select><button><selectedcontent></button><option>X<option selected>Y",
        .tree = empty_selectedcontent ++ "\n" ++
            \\|         "X"
            \\|       <option>
            \\|         selected=""
            \\|         "Y"
        ,
    },
};

const both = [_]Parser.Scripting{ .enabled, .disabled };

const Stats = struct {
    runs: u32 = 0,
    tree_failures: u32 = 0,
    known: u32 = 0,
    stale: u32 = 0,
    hits: [known_divergences.len][both.len]u32 = @splat(@splat(0)),
    coverage_failures: u32 = 0,
    reports: u32 = 0,
};

const Case = struct {
    data: []const u8,
    /// The context element, as the corpus writes it: `td`, `svg path`.
    fragment: ?[]const u8,
    scripting: ?Parser.Scripting,
    expected: []const u8,
};

test "the web-platform-tests tree construction corpus" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var stats: Stats = .{};
    const selection: suite.Selection = try .init(a);
    for (try selection.files(corpus, ".dat")) |file| {
        const path = try a.print("{s}/{s}", .{ corpus, file });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(max_file_size));
        var cases: Cases = .{ .rest = bytes };
        var ordinal: usize = 0;
        while (cases.next()) |case| {
            ordinal += 1;
            if (!selection.matches(ordinal)) continue;
            try runCase(a, file, ordinal, case, &stats);
            if (selection.replay) break;
        }
    }
    if (!selection.replay) checkCoverage(&stats);
    std.debug.print(
        "wpt tree construction: {d} runs, {d} tree failures, " ++
            "{d} known divergences, {d} stale divergences, {d} divergence coverage failures\n",
        .{ stats.runs, stats.tree_failures, stats.known, stats.stale, stats.coverage_failures },
    );
    try selection.check(stats.runs, 3898);
    if (stats.tree_failures + stats.stale + stats.coverage_failures != 0) return error.CorpusMismatch;
}

fn checkCoverage(stats: *Stats) void {
    for (known_divergences, stats.hits) |known, hits| {
        for (both) |scripting| {
            const count = hits[@backingInt(scripting)];
            if (count == 1) continue;
            stats.coverage_failures += 1;
            stats.reports += 1;
            if (stats.reports > max_reports) continue;
            std.debug.print("\n{s}: expected one divergence, found {d}, scripting {t}, input \"{f}\"\n", .{
                known.file, count, scripting, std.zig.fmtString(known.data),
            });
        }
    }
}

test "a described case does not hide the following cases" {
    var cases: Cases = .{ .rest = "#data\na\n#errors\n#document\n| \"a\"\n\n" ++
        "#description\nsecond\n#data\nb\n#errors\n#document\n| \"b\"\n\n" ++
        "#data\nc\n#errors\n#document\n| \"c\"\n" };
    for ([_][]const u8{ "a", "b", "c" }) |expected| {
        const case = cases.next() orelse return error.MissingCase;
        try testing.expectEqualStrings(expected, case.data);
    }
    try testing.expectEqual(null, cases.next());
}

test "WPT orders attribute names by UTF-16 code unit" {
    // U+10000 starts with 0xD800, before U+E000 in UTF-16 but after it in UTF-8.
    const expected = "| <b>\n|   x=\"d\"\n|   x\u{10000}=\"c\"\n|   x\u{10001}=\"b\"\n|   x\u{e000}=\"a\"";
    try expectTree("div", "<b x\u{e000}=a x\u{10001}=b x\u{10000}=c x=d>", expected);
}

test "the DOCTYPE sets the document mode even when the trees look alike" {
    // WPT's tree format does not distinguish limited quirks from no quirks.
    const html4 = "<!doctype html public '-//W3C//DTD HTML 4.01 Transitional//EN'";
    for ([_]struct { []const u8, Document.Mode }{
        .{ "", .quirks },
        .{ "<!doctype html>", .no_quirks },
        .{ "<!doctype html bogus>", .quirks },
        .{ "<!doctype html public 'HtMl'>", .quirks },
        .{ "<!doctype html public 'HtMl5'>", .no_quirks },
        .{ html4 ++ ">", .quirks },
        .{ html4 ++ " ''>", .quirks },
        .{ html4 ++ " 'loose.dtd'>", .limited_quirks },
        .{ "<!doctype html public '-//W3C//DTD XHTML 1.0 Frameset//EN'>", .limited_quirks },
    }) |case| {
        const input, const mode = case;
        errdefer std.debug.print("input: {s}\n", .{input});
        var doc = try parseBoth(input, null, .{});
        defer doc.deinit();
        try testing.expectEqual(mode, doc.mode);
    }
}

test "a block closes a paragraph through a span but not through a button" {
    // </p> inside the button implies an empty p. The outer p is still open.
    try expectTree("div", "<p>a<button><section></p>b</section></button>c<span><dialog>d</dialog>e",
        \\| <p>
        \\|   "a"
        \\|   <button>
        \\|     <section>
        \\|       <p>
        \\|       "b"
        \\|   "c"
        \\|   <span>
        \\| <dialog>
        \\|   "d"
        \\| "e"
    );
}

test "ignored NULLs in table text leave no empty text node" {
    try expectTree("div", "<table>\x00</table><table> \x00\t</table>", "| <table>\n| <table>\n|   \" \t\"");
}

test "formatting reconstruction keeps the last three matches regardless of attribute order" {
    // The first b drops out. The one with y=3 belongs to a different set.
    const input = "<p><b x=1 y=2><b x=1 y=3><b y=2 x=1><b x=1 y=2><b y=2 x=1></p>z";
    var doc = try parseBoth(input, .init(.html, "div"), .{});
    defer doc.deinit();

    const xy: []const Document.Attribute = &.{ .init("x", "1"), .init("y", "2") };
    const yx: []const Document.Attribute = &.{ .init("y", "2"), .init("x", "1") };
    var node = doc.node(.root).last_child;
    for ([_][]const Document.Attribute{ &.{ .init("x", "1"), .init("y", "3") }, yx, xy, yx }) |attributes| {
        try testing.expectEqualDeep(attributes, doc.element(node).?.attributes);
        node = doc.node(node).first_child;
    }
    try testing.expectEqualStrings("z", doc.node(node).data.text.items);
}

test "the adoption bookmark stays after the first clone when earlier entries disappear" {
    // Eight blocks exhaust the outer loop, leaving b active. The first pass
    // cloned s, em and u, then removed i. Closing the section exposes their
    // order when the text reconstructs the remaining formatting elements.
    const input = "<section><b><i><u><em><s><div><div><div><div><div><div><div><div></b></section>z";
    var doc = try parseBoth(input, .init(.html, "div"), .{});
    defer doc.deinit();
    var node = doc.node(.root).last_child;
    for ([_]Document.Tag{ .u, .em, .s, .b }) |tag| {
        try testing.expectEqual(tag, doc.element(node).?.tag);
        node = doc.node(node).first_child;
    }
    try testing.expectEqualStrings("z", doc.node(node).data.text.items);
}

test "a template fragment keeps its context after closing an inner template" {
    try expectTree("template", "</template><template><tr><td>first</template><form><form>last",
        \\| <template>
        \\|   content
        \\|     <tr>
        \\|       <td>
        \\|         "first"
        \\| <form>
        \\|   <form>
        \\|     "last"
    );
}

test "only mixed table text reconstructs formatting and moves before the table" {
    const start = "<b><i></b><table>";
    const tree = "| <b>\n|   <i>\n";
    try expectTree("div", start ++ " \x00\t</table>", tree ++ "| <table>\n|   \" \t\"");
    try expectTree("div", start ++ " \x00a b\t</table>", tree ++ "| <i>\n|   \" a b\t\"\n| <table>");

    // After the cell closes, the template is the current node in table mode.
    const template = "<template><td></td><b><i></b>";
    const content = "| <template>\n|   content\n|     <td>\n|     <b>\n|       <i>\n";
    try expectTree("div", template ++ " </template>", content ++ "|     \" \"");
    try expectTree("div", template ++ " a</template>", content ++ "|     <i>\n|       \" a\"");
}

test "CDATA uses the current node after reconstructing formatting elements" {
    // The first character after </b> reopens the HTML i inside foreignObject.
    try expectTree("svg foreignObject", "<b><i></b>x<![CDATA[y]]>",
        \\| <b>
        \\|   <i>
        \\| <i>
        \\|   "x"
        \\|   <!-- [CDATA[y]] -->
    );
    try expectTree("svg foreignObject", "<b><i></b><![CDATA[y]]>",
        \\| <b>
        \\|   <i>
        \\| <i>
        \\|   "y"
    );
}

test "a template in the body can patch the head in a document but not a fragment" {
    const input = "<head><?marker name='a&#38;b'></head><body><template for='a&amp;b'><meta></template>";
    try expectTree(null, input,
        \\| <html>
        \\|   <head>
        \\|     <meta>
        \\|   <body>
    );
    try expectTree("html", input,
        \\| <head>
        \\|   <?marker name='a&#38;b'?>
        \\| <body>
        \\|   <template>
        \\|     for="a&b"
        \\|     content
        \\|       <meta>
    );
}

test "only a valid shadowrootmode takes precedence over for" {
    try expectTree("div", "<?marker name='p'><template for=p shadowrootmode=OPEN>A</template>" ++
        "<template for=p shadowrootmode=bad>B</template>",
        \\| "B"
        \\| <template>
        \\|   for="p"
        \\|   shadowrootmode="OPEN"
        \\|   content
        \\|     "A"
    );
}

test "a patch finds the first marker in tree order, outside plain template contents" {
    try expectTree("div", "<template><?marker name='p'></template><i>A<?marker name='p'>B</i>" ++
        "<?marker name='p'><template for=p>X</template>",
        \\| <template>
        \\|   content
        \\|     <?marker name='p'?>
        \\| <i>
        \\|   "AX"
        \\|   "B"
        \\| <?marker name='p'?>
    );
}

test "a patch can insert an earlier marker or detach a marker's parent" {
    try expectTree("div", "<?marker name='before'><?marker name='x'>" ++
        "<template for=before><?marker name='&#x78;'></template><template for=x><i></i></template>",
        \\| <i>
        \\| <?marker name='x'?>
    );
    try expectTree("div", "<?start name='r'><i><?marker name='x'></i><?end>" ++
        "<template for=r>A</template><template for=x>B</template><?marker name='r'><template for=r>C</template>",
        \\| "A"
        \\| <template>
        \\|   for="x"
        \\|   content
        \\|     "B"
        \\| "C"
    );
}

test "range patches count sibling starts, and extend to the last child without an end" {
    const range = "A<?start name='p'><i><?end></i><?start>old<?end>";
    try expectTree("div", range ++ "<?end>B<template for=p>X</template>", "| \"A\"\n| \"X\"\n| \"B\"");
    try expectTree("div", range ++ "B<template for=p>X</template>", "| \"A\"\n| \"X\"");
    // Only the end tag removes the markers. EOF pops the template.
    try expectTree("div", "<?start name='p'>old<?end><template for=p>X", "| <?start name='p'?>\n| \"X\"\n| <?end ?>");
}

test "a patch appends when a nested template removes its marker" {
    try expectTree("div", "<?marker name='p'>Z<template for=p>A<template for=p>B</template>C</template>",
        \\| "AB"
        \\| "ZC"
    );
    // Only the next patch after the removal advances to the second marker.
    try expectTree("div", "<?marker name='p'><?marker name='p'>Z" ++
        "<template for=p>A<template for=p>B</template>C</template><template for=p>D</template>",
        \\| "ABD"
        \\| "ZC"
    );
}

test "a patch uses the target namespace until the template closes" {
    // The p cannot break out of an SVG patch, so it leaves g open. A patch
    // targeting desc parses HTML because desc is an integration point.
    try expectTree("div", "<svg><?marker name='s'><desc><?marker name='d'></desc></svg>" ++
        "<template for=s><![CDATA[<x>]]><g><p><clippath/></template><template for=d><b>ok</template>after",
        \\| <svg svg>
        \\|   "<x>"
        \\|   <svg g>
        \\|     <svg clipPath>
        \\|   <svg desc>
        \\|     <b>
        \\|       "ok"
        \\| "after"
    );
    // MathML text integration points cannot be patch targets.
    try expectTree("math mi", "<?marker name='x'><template for=x>no</template>",
        \\| <?marker name='x'?>
        \\| <template>
        \\|   for="x"
        \\|   content
        \\|     "no"
    );
}

fn expectTree(context: ?[]const u8, data: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const case: Case = .{ .data = data, .fragment = context, .scripting = null, .expected = expected };
    try testing.expectEqualStrings(expected, try build(arena.allocator(), case, .enabled));
}

/// The cases of one `.dat` file. A case starts at a `#data` or
/// `#description` line after a blank line, since a text node in a tree dump
/// can hold blank lines of its own.
const Cases = struct {
    rest: []const u8,

    fn next(self: *Cases) ?Case {
        if (self.rest.len == 0) return null;
        const bytes = self.rest;
        var end = bytes.len;
        for ([_][]const u8{ "\n\n#data\n", "\n\n#description\n" }) |sep| {
            end = mem.find(u8, bytes[0..end], sep) orelse end;
        }
        self.rest = if (end == bytes.len) "" else bytes[end + 2 ..];
        return parseCase(bytes[0..end]);
    }
};

fn parseCase(chunk: []const u8) Case {
    const data_start = mem.find(u8, chunk, "#data\n").? + "#data\n".len;
    const after_data = chunk[data_start..];
    const data_len = if (mem.startsWith(u8, after_data, "#errors\n"))
        0
    else
        mem.find(u8, after_data, "\n#errors\n").?;
    const headers_start = data_start + data_len;
    const document = mem.findPos(u8, chunk, headers_start, "\n#document\n").?;

    var case: Case = .{
        .data = after_data[0..data_len],
        .fragment = null,
        .scripting = null,
        .expected = mem.trimEnd(u8, chunk[document + "\n#document\n".len ..], "\n"),
    };
    var lines = mem.splitScalar(u8, chunk[headers_start..document], '\n');
    while (lines.next()) |header| {
        if (mem.eql(u8, header, "#document-fragment")) case.fragment = lines.next().?;
        if (mem.eql(u8, header, "#script-off")) case.scripting = .disabled;
        if (mem.eql(u8, header, "#script-on")) case.scripting = .enabled;
    }
    return case;
}

fn runCase(a: Allocator, file: []const u8, ordinal: usize, case: Case, stats: *Stats) !void {
    const modes: []const Parser.Scripting = if (case.scripting) |s| &.{s} else &both;
    for (modes) |scripting| {
        stats.runs += 1;
        errdefer std.debug.print("scripting {t}, input \"{f}\"\nreplay: zig build test-tree -Dcase={s}:{d}\n", .{
            scripting, std.zig.fmtString(case.data), file, ordinal,
        });
        const tree = try build(a, case, scripting);
        const matches = mem.eql(u8, tree, case.expected);
        if (knownDivergence(file, case)) |i| {
            stats.hits[i][@backingInt(scripting)] += 1;
            const pinned = known_divergences[i].tree;
            if (matches) {
                stats.stale += 1;
                report(stats, file, ordinal, case, scripting, "stale divergence (matches WPT)", pinned, tree);
            } else if (!mem.eql(u8, pinned, tree)) {
                stats.tree_failures += 1;
                report(stats, file, ordinal, case, scripting, "changed divergence", pinned, tree);
            } else {
                stats.known += 1;
            }
        } else if (!matches) {
            stats.tree_failures += 1;
            report(stats, file, ordinal, case, scripting, "tree mismatch", case.expected, tree);
        }
    }
}

fn knownDivergence(file: []const u8, case: Case) ?usize {
    if (case.fragment != null) return null;
    for (known_divergences, 0..) |known, i| {
        if (mem.eql(u8, known.file, file) and mem.eql(u8, known.data, case.data)) return i;
    }
    return null;
}

fn report(
    stats: *Stats,
    file: []const u8,
    ordinal: usize,
    case: Case,
    scripting: Parser.Scripting,
    what: []const u8,
    expected: []const u8,
    actual: []const u8,
) void {
    stats.reports += 1;
    if (stats.reports > max_reports) return;
    std.debug.print(
        "\n{s}:{d}: {s}, scripting {t}, fragment {?s}\ninput: \"{f}\"\n" ++
            "replay: zig build test-tree -Dcase={s}:{d}\n",
        .{ file, ordinal, what, scripting, case.fragment, std.zig.fmtString(case.data), file, ordinal },
    );
    var left = mem.splitScalar(u8, expected, '\n');
    var right = mem.splitScalar(u8, actual, '\n');
    var number: usize = 1;
    while (true) : (number += 1) {
        const want = left.next();
        const got = right.next();
        if (want == null and got == null) return;
        if (want != null and got != null and mem.eql(u8, want.?, got.?)) continue;
        std.debug.print("first differing line {d}:\nexpected: {s}\nactual:   {s}\n", .{
            number, want orelse "<EOF>", got orelse "<EOF>",
        });
        return;
    }
}

/// Parse the case and dump the tree the way the corpus writes it.
fn build(a: Allocator, case: Case, scripting: Parser.Scripting) ![]const u8 {
    const context = if (case.fragment) |name| parseContext(name) else null;
    var doc = try parseBoth(case.data, context, .{ .scripting = scripting });
    defer doc.deinit();

    var out: ArrayList(u8) = .empty;
    try dump(a, &doc, .root, 0, &out);
    return mem.trimEnd(u8, out.items, "\n");
}

fn parseContext(context: []const u8) Parser.Context {
    if (mem.startsWith(u8, context, "svg ")) return .init(.svg, context[4..]);
    if (mem.startsWith(u8, context, "math ")) return .init(.mathml, context[5..]);
    return .init(.html, context);
}

fn dump(a: Allocator, doc: *const Document, parent: Node.Index, depth: u32, out: *ArrayList(u8)) !void {
    var prev: Node.Index = .none;
    var it = doc.children(parent);
    while (it.next()) |child| {
        const node = doc.node(child);
        try testing.expectEqual(parent, node.parent);
        try testing.expectEqual(prev, node.prev_sibling);
        prev = child;
        try line(a, out, depth);
        switch (node.data) {
            .document, .fragment => unreachable,
            .doctype => |d| {
                try out.print(a, "<!DOCTYPE {s}", .{d.name});
                if (d.public_id.len != 0 or d.system_id.len != 0) {
                    try out.print(a, " \"{s}\" \"{s}\"", .{ d.public_id, d.system_id });
                }
                try out.appendSlice(a, ">\n");
            },
            .element => |*e| {
                try out.print(a, "<{s}{s}>\n", .{ namespacePrefix(e.namespace), e.name });
                try dumpAttributes(a, e, depth + 1, out);
                if (e.template_contents != .none) {
                    try testing.expect(doc.node(e.template_contents).data == .fragment);
                    try testing.expectEqual(Node.Index.none, node.first_child);
                    try line(a, out, depth + 1);
                    try out.appendSlice(a, "content\n");
                    try dump(a, doc, e.template_contents, depth + 2, out);
                }
                try dump(a, doc, child, depth + 1, out);
            },
            .text => |t| try out.print(a, "\"{s}\"\n", .{t.items}),
            .comment => |c| try out.print(a, "<!-- {s} -->\n", .{c}),
            .processing_instruction => |pi| try out.print(a, "<?{s} {s}?>\n", .{ pi.target, pi.data }),
        }
    }
    try testing.expectEqual(prev, doc.node(parent).last_child);
}

fn line(a: Allocator, out: *ArrayList(u8), depth: u32) !void {
    try out.appendSlice(a, "| ");
    try out.appendNTimes(a, ' ', depth * 2);
}

fn namespacePrefix(namespace: Document.Namespace) []const u8 {
    return switch (namespace) {
        .html => "",
        .svg => "svg ",
        .mathml => "math ",
    };
}

fn dumpAttributes(a: Allocator, e: *const Document.Element, depth: u32, out: *ArrayList(u8)) !void {
    const Named = struct { name: []const u8, value: []const u8, key: []const u16 };
    const sorted = try a.alloc(Named, e.attributes.len);
    for (e.attributes, sorted) |attr, *named| {
        const prefix = switch (attr.namespace) {
            .none => "",
            .xlink => "xlink ",
            .xml => "xml ",
            .xmlns => "xmlns ",
        };
        const name = try a.print("{s}{s}", .{ prefix, attr.name });
        const key = try std.unicode.utf8ToUtf16LeAlloc(a, name);
        for (key) |*unit| unit.* = mem.littleToNative(u16, unit.*);
        named.* = .{ .name = name, .value = attr.value, .key = key };
    }
    mem.sort(Named, sorted, {}, struct {
        fn lessThan(_: void, x: Named, y: Named) bool {
            return mem.lessThan(u16, x.key, y.key);
        }
    }.lessThan);
    for (sorted) |named| {
        try line(a, out, depth);
        try out.print(a, "{s}=\"{s}\"\n", .{ named.name, named.value });
    }
}
