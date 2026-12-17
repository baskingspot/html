const std = @import("std");
const testing = std.testing;

const html = @import("html");
const Document = html.Document;
const Parser = html.Parser;

/// Compare the actual trees before WPT sorts attributes and prints text
/// without escaping it. Return the one-shot parse for the caller to inspect.
pub fn parseBoth(input: []const u8, context: ?Parser.Context, options: Parser.Options) !Document {
    const gpa = testing.allocator;
    const bytes = try gpa.dupe(u8, input);
    defer gpa.free(bytes);
    var whole = if (context) |c|
        try html.parseFragment(gpa, bytes, c, options)
    else
        try html.parse(gpa, bytes, options);
    errdefer whole.deinit();
    // No string in the document may borrow the caller's input.
    @memset(bytes, 0xff);

    var parser: Parser = if (context) |c| try .initFragment(gpa, c, options) else try .init(gpa, options);
    defer parser.deinit();
    for (0..input.len) |i| try parser.feed(input[i..][0..1]);
    var split = try parser.finish();
    defer split.deinit();

    const root = std.meta.activeTag(whole.node(.root).data);
    try testing.expect(if (context != null) root == .fragment else root == .document);
    try testing.expectEqual(whole.mode, split.mode);
    try testing.expectEqual(whole.nodes.items.len, split.nodes.items.len);
    for (whole.nodes.items, split.nodes.items, 0..) |node, actual, i| {
        errdefer std.debug.print("node {d}\n", .{i});
        var expected = node;
        switch (node.data) {
            .element => |e| try testing.expectEqual(Document.Tag.fromName(e.name), e.tag),
            .text => |text| {
                try testing.expect(text.items.len != 0);
                // Only spare capacity depends on how many appends built a text node.
                if (actual.data == .text) expected.data.text.capacity = actual.data.text.capacity;
            },
            else => {},
        }
        try testing.expectEqualDeep(expected, actual);
    }
    return whole;
}
