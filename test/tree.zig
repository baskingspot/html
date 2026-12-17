//! The web-platform-tests tree construction corpus, run against the public
//! API.
//!
//! `test/wpt-tree-construction/` holds the `.dat` files of WPT's
//! `html/syntax/parsing/resources`, whose format its `README.md` describes.
//! Every case runs in each scripting mode it allows, twice: with the whole
//! input fed at once and fed one byte at a time. Both runs must build the
//! expected tree, which also proves that splitting the input never changes
//! the result. Parse errors are not compared; the parser does not report the
//! tree construction stage's.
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

const corpus = "test/wpt-tree-construction";
const max_file_size = 16 * 1024 * 1024;
const max_reports = 25;

/// Cases whose expected tree needs more than tree construction. Each must
/// still fail, so the list cannot outlive the problem.
const known_divergences = [_]struct { file: []const u8, data: []const u8, reason: []const u8 }{
    .{
        .file = "webkit02.dat",
        .data = "<select><button><selectedcontent></button><option>X",
        .reason = selectedcontent,
    },
    .{
        .file = "webkit02.dat",
        .data = "<select><button><selectedcontent></button><option>x<i>i<b>ib</i>b",
        .reason = selectedcontent,
    },
    .{
        .file = "webkit02.dat",
        .data = "<select><button><selectedcontent></button><option>X<option>Y",
        .reason = selectedcontent,
    },
    .{
        .file = "webkit02.dat",
        .data = "<select><button><selectedcontent></button><option>X<option selected>Y",
        .reason = selectedcontent,
    },
};

const selectedcontent = "expects the selected option's children cloned into `selectedcontent`, which " ++
    "§4.10 runs when the parser pops an `option` and which needs the DOM's option selectedness";

const Feed = enum { whole, bytewise };

const Stats = struct {
    runs: u32 = 0,
    tree_failures: u32 = 0,
    stream_failures: u32 = 0,
    known: u32 = 0,
    seen: [known_divergences.len]bool = @splat(false),
    stale: u32 = 0,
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
    for (try datFiles(a)) |file| {
        const path = try a.print("{s}/{s}", .{ corpus, file });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(max_file_size));
        var cases: Cases = .{ .rest = bytes };
        while (cases.next()) |case| try runCase(a, file, case, &stats);
    }
    for (known_divergences, stats.seen) |known, seen| {
        if (seen) continue;
        stats.stale += 1;
        std.debug.print("{s}: missing divergence: {s}\n", .{ known.file, known.data });
    }
    std.debug.print(
        "wpt tree construction: {d} runs, {d} tree failures, {d} streaming differences, " ++
            "{d} known divergences, {d} stale divergences\n",
        .{ stats.runs, stats.tree_failures, stats.stream_failures, stats.known, stats.stale },
    );
    try testing.expect(stats.runs > 0);
    if (stats.tree_failures + stats.stream_failures + stats.stale != 0) return error.CorpusMismatch;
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
    try expectFragment("div", "<b x\u{e000}=a x\u{10001}=b x\u{10000}=c x=d>", expected);
}

test "a block closes a paragraph through a span but not through a button" {
    // </p> inside the button implies an empty p. The outer p is still open.
    try expectFragment("div", "<p>a<button><section></p>b</section></button>c<span><dialog>d</dialog>e",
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
    try expectFragment("div", "<table>\x00</table><table> \x00\t</table>", "| <table>\n| <table>\n|   \" \t\"");
}

test "only mixed table text reconstructs formatting and moves before the table" {
    const start = "<b><i></b><table>";
    const tree = "| <b>\n|   <i>\n";
    try expectFragment("div", start ++ " \x00\t</table>", tree ++ "| <table>\n|   \" \t\"");
    try expectFragment("div", start ++ " \x00a b\t</table>", tree ++ "| <i>\n|   \" a b\t\"\n| <table>");

    // After the cell closes, the template is the current node in table mode.
    const template = "<template><td></td><b><i></b>";
    const content = "| <template>\n|   content\n|     <td>\n|     <b>\n|       <i>\n";
    try expectFragment("div", template ++ " </template>", content ++ "|     \" \"");
    try expectFragment("div", template ++ " a</template>", content ++ "|     <i>\n|       \" a\"");
}

test "CDATA uses the current node after reconstructing formatting elements" {
    // The first character after </b> reopens the HTML i inside foreignObject.
    try expectFragment("svg foreignObject", "<b><i></b>x<![CDATA[y]]>",
        \\| <b>
        \\|   <i>
        \\| <i>
        \\|   "x"
        \\|   <!-- [CDATA[y]] -->
    );
    try expectFragment("svg foreignObject", "<b><i></b><![CDATA[y]]>",
        \\| <b>
        \\|   <i>
        \\| <i>
        \\|   "y"
    );
}

fn expectFragment(context: []const u8, data: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const case: Case = .{ .data = data, .fragment = context, .scripting = null, .expected = expected };
    for ([_]Feed{ .whole, .bytewise }) |feed| {
        const actual = try build(arena.allocator(), case, .enabled, feed);
        try testing.expectEqualStrings(expected, actual.tree);
    }
}

/// Every `.dat` file in the corpus, sorted so reports come in a stable order.
fn datFiles(a: Allocator) ![]const []const u8 {
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, corpus, .{ .iterate = true });
    defer dir.close(io);
    var names: ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (mem.endsWith(u8, entry.name, ".dat")) try names.append(a, try a.dupe(u8, entry.name));
    }
    mem.sort([]const u8, names.items, {}, lessThan);
    return names.items;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return mem.lessThan(u8, x, y);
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

fn runCase(a: Allocator, file: []const u8, case: Case, stats: *Stats) !void {
    const both = [_]Parser.Scripting{ .enabled, .disabled };
    const modes: []const Parser.Scripting = if (case.scripting) |s| &.{s} else &both;
    const diverges = for (known_divergences, 0..) |known, i| {
        if (case.fragment == null and mem.eql(u8, known.file, file) and mem.eql(u8, known.data, case.data)) {
            stats.seen[i] = true;
            break true;
        }
    } else false;
    for (modes) |scripting| {
        stats.runs += 1;
        errdefer std.debug.print("{s}: scripting {t}\n#data\n{s}\n", .{ file, scripting, case.data });
        const whole = try build(a, case, scripting, .whole);
        const bytewise = try build(a, case, scripting, .bytewise);
        const matches = mem.eql(u8, whole.tree, case.expected);
        if (diverges) {
            if (matches) {
                stats.stale += 1;
                report(stats, file, case, scripting, "stale divergence", whole.tree);
            } else {
                stats.known += 1;
            }
        } else if (!matches) {
            stats.tree_failures += 1;
            report(stats, file, case, scripting, "tree", whole.tree);
        }
        if (!mem.eql(u8, whole.tree, bytewise.tree)) {
            stats.stream_failures += 1;
            report(stats, file, case, scripting, "bytewise", bytewise.tree);
        }
        try testing.expectEqual(whole.mode, bytewise.mode);
    }
}

fn report(
    stats: *Stats,
    file: []const u8,
    case: Case,
    scripting: Parser.Scripting,
    what: []const u8,
    actual: []const u8,
) void {
    stats.reports += 1;
    if (stats.reports > max_reports) return;
    std.debug.print(
        "\n{s}: {s} mismatch, scripting {t}, fragment {?s}\n#data\n{s}\n#expected\n{s}\n#actual\n{s}\n",
        .{ file, what, scripting, case.fragment, case.data, case.expected, actual },
    );
}

const Output = struct { tree: []const u8, mode: Document.Mode };

/// Parse the case and dump the tree the way the corpus writes it.
fn build(a: Allocator, case: Case, scripting: Parser.Scripting, feed: Feed) !Output {
    const options: Parser.Options = .{ .scripting = scripting };
    var parser: Parser = if (case.fragment) |context|
        try .initFragment(testing.allocator, parseContext(context), options)
    else
        try .init(testing.allocator, options);
    defer parser.deinit();
    switch (feed) {
        .whole => try parser.feed(case.data),
        .bytewise => for (0..case.data.len) |i| try parser.feed(case.data[i..][0..1]),
    }
    var doc = try parser.finish();
    defer doc.deinit();
    const root = std.meta.activeTag(doc.node(.root).data);
    try testing.expect(if (case.fragment != null) root == .fragment else root == .document);

    var out: ArrayList(u8) = .empty;
    try dump(a, &doc, .root, 0, &out);
    return .{ .tree = mem.trimEnd(u8, out.items, "\n"), .mode = doc.mode };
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
