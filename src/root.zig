//! HTML in Zig, the way the WHATWG HTML standard parses it.
//!
//! `parse` turns UTF-8 bytes into a `Document`, and `parseFragment` parses
//! markup in the context of an element, as `innerHTML` does. `Parser` does
//! the same in chunks, so a document can stream through it. `Tokenizer` is
//! the stage before tree construction, for callers who only want tokens.
//! None of them do I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// A parsed document or fragment.
pub const Document = @import("Document.zig");
pub const Node = Document.Node;
/// The HTML parser: tree construction, §13.2.6 of the standard.
pub const Parser = @import("Parser.zig");
pub const parse = Parser.parse;
pub const parseFragment = Parser.parseFragment;
/// The HTML tokenizer, §13.2.5 of the standard.
pub const Tokenizer = @import("Tokenizer.zig");
pub const ErrorCode = Tokenizer.ErrorCode;
pub const ParseError = Tokenizer.ParseError;
pub const Span = Tokenizer.Span;
pub const SpannedToken = Tokenizer.SpannedToken;
pub const Token = Tokenizer.Token;

test {
    testing.refAllDecls(@This());
}

test "allocation failures unwind the parser, fragment and tokenizer" {
    try testing.checkAllAllocationFailures(testing.allocator, parseDocument, .{});
    try testing.checkAllAllocationFailures(testing.allocator, finishFragment, .{});
    try testing.checkAllAllocationFailures(testing.allocator, collectErrors, .{});
}

fn parseDocument(gpa: Allocator) !void {
    var doc = try parse(gpa, "<!doctype html><?pi data?><body lang=en><body class=x>" ++
        "<?start name='slot' id='1'>old<?end><template for=slot>new</template>" ++
        "<x-card title='a&amp;b'><b><i><p>one</b>two</i>" ++
        "<template><table>foster<tr><td>cell</table></template>", .{});
    defer doc.deinit();
}

fn finishFragment(gpa: Allocator) !void {
    var parser: Parser = try .initFragment(gpa, .init(.html, "template"), .{});
    defer parser.deinit();
    try parser.feed("<p title='&am");
    try parser.feed("");
    try parser.feed("p;'>caf\xc3");
    // The comment isn't allocated in the document until finish sees EOF.
    try parser.feed("\xa9</p><!--unfinished");
    var doc = try parser.finish();
    defer doc.deinit();
    var children = doc.children(.root);
    const p = children.next().?;
    try testing.expectEqualStrings("&", doc.element(p).?.attribute("title").?);
    try testing.expectEqualStrings("café", doc.node(doc.node(p).first_child).data.text.items);
    try testing.expectEqualStrings("unfinished", doc.node(children.next().?).data.comment);
}

fn collectErrors(gpa: Allocator) !void {
    var tokenizer: Tokenizer = .init(gpa, .{ .errors = .collect });
    defer tokenizer.deinit();
    try tokenizer.feed("<p a=1 a=2>&unknown;");
    tokenizer.finish();
    while ((try tokenizer.next()).? != .eof) {}
    try testing.expectEqual(2, tokenizer.errors.items.len);
}

test "a fragment owns its context and outlives the parser and input" {
    var doc = blk: {
        var encoding = "text/html".*;
        var context: Parser.Context = .init(.mathml, "annotation-xml");
        context.attributes = &.{.init("encoding", &encoding)};
        var parser: Parser = try .initFragment(testing.allocator, context, .{});
        defer parser.deinit();
        @memset(&encoding, 0);

        var input = "<x-note a=one>caf\xc3".*;
        try parser.feed(&input);
        @memset(&input, 0);
        try parser.feed("\xa9");
        break :blk try parser.finish();
    };
    defer doc.deinit();
    const child = doc.node(.root).first_child;
    const el = doc.element(child).?;
    try testing.expectEqual(Document.Namespace.html, el.namespace);
    try testing.expectEqualStrings("x-note", el.name);
    try testing.expectEqualStrings("one", el.attribute("a").?);
    try testing.expectEqualStrings("café", doc.node(doc.node(child).first_child).data.text.items);
}

test "attribute lookup skips XLink attributes with the same local name" {
    const input = "<a xlink:href='foreign' href='local'/><a xlink:href='only'/>";
    var doc = try parseFragment(testing.allocator, input, .init(.svg, "svg"), .{});
    defer doc.deinit();
    var children = doc.children(.root);
    try testing.expectEqualStrings("local", doc.element(children.next().?).?.attribute("href").?);
    try testing.expectEqual(null, doc.element(children.next().?).?.attribute("href"));
}

test "feeding more bytes preserves the last token's slices" {
    var tokenizer: Tokenizer = .init(testing.allocator, .{});
    defer tokenizer.deinit();
    var input = "<x-note title='a&amp;b'>".*;
    try tokenizer.feed(&input);
    @memset(&input, 0);
    const tag = (try tokenizer.next()).?.start_tag;
    try tokenizer.feed("text<?work data?>");
    try testing.expectEqualStrings("x-note", tag.name);
    try testing.expectEqualStrings("title", tag.attributes[0].name);
    try testing.expectEqualStrings("a&b", tag.attributes[0].value);

    try testing.expectEqualStrings("text", (try tokenizer.next()).?.text);
    const pi = (try tokenizer.next()).?.processing_instruction;
    try tokenizer.feed("&amp;");
    try testing.expectEqualStrings("work", pi.target);
    try testing.expectEqualStrings("data", pi.data);
    try testing.expectEqualStrings("&", (try tokenizer.next()).?.text);
}
