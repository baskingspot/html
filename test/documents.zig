const std = @import("std");
const testing = std.testing;

const html = @import("html");
const Document = html.Document;
const Index = Document.Node.Index;
const Parser = html.Parser;

const Schedule = @import("Tokens.zig").Schedule;

/// Compare the actual trees before WPT sorts attributes and prints text
/// without escaping it. Return the one-shot parse for the caller to inspect.
pub fn parseBoth(input: []const u8, context: ?Parser.Context, options: Parser.Options) !Document {
    return parseScheduled(input, context, options, null);
}

pub fn parseScheduled(
    input: []const u8,
    context: ?Parser.Context,
    options: Parser.Options,
    steps: ?[]const u8,
) !Document {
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
    if (steps) |bytes_to_feed| {
        var schedule: Schedule = .{ .steps = bytes_to_feed };
        var rest = input;
        while (try schedule.feed(&parser, &rest)) |_| {}
    } else {
        for (0..input.len) |i| try parser.feed(input[i..][0..1]);
    }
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

/// Walk the forest once, independently of the streaming comparison. Fragment
/// contexts and removed subtrees can be detached. Non-root fragments, though,
/// must be reached exactly once through an HTML template.
pub fn checkLinks(doc: *const Document) !void {
    const nodes = doc.nodes.items;
    const seen = try testing.allocator.alloc(bool, nodes.len);
    defer testing.allocator.free(seen);
    @memset(seen, false);
    const queue = try testing.allocator.alloc(Index, nodes.len);
    defer testing.allocator.free(queue);
    var end: usize = 0;
    for (nodes, 0..) |node, i| {
        if (i == 0 or node.data == .fragment) try testing.expectEqual(Index.none, node.parent);
        if (i != 0) try testing.expect(node.data != .document);
        if (node.parent != .none) continue;
        try testing.expect(node.prev_sibling == .none and node.next_sibling == .none);
        if (i != 0 and node.data == .fragment) continue;
        seen[i] = true;
        queue[end] = @fromBackingInt(@intCast(i));
        end += 1;
    }

    var start: usize = 0;
    while (start < end) : (start += 1) {
        const parent = queue[start];
        const node = doc.node(parent);
        switch (node.data) {
            .element => |e| {
                if (e.namespace == .html and e.tag == .template) {
                    try testing.expect(node.first_child == .none);
                    const i = @backingInt(e.template_contents);
                    try testing.expect(i < nodes.len and !seen[i] and nodes[i].data == .fragment);
                    seen[i] = true;
                    queue[end] = e.template_contents;
                    end += 1;
                } else try testing.expect(e.template_contents == .none);
            },
            .document, .fragment => {},
            else => try testing.expect(node.first_child == .none),
        }
        var prev: Index = .none;
        var child = node.first_child;
        while (child != .none) {
            const i = @backingInt(child);
            try testing.expect(i < nodes.len and !seen[i]);
            try testing.expectEqual(parent, nodes[i].parent);
            try testing.expectEqual(prev, nodes[i].prev_sibling);
            seen[i] = true;
            queue[end] = child;
            end += 1;
            prev = child;
            child = nodes[i].next_sibling;
        }
        try testing.expectEqual(prev, node.last_child);
    }
    try testing.expectEqual(nodes.len, end);
}

/// No element is more than `max` levels down, a template's contents included.
pub fn checkDepth(doc: *const Document, max: usize) !void {
    return checkDepthIn(doc, .root, max);
}

fn checkDepthIn(doc: *const Document, parent: Index, left: usize) !void {
    var children = doc.children(parent);
    while (children.next()) |child| {
        const e = doc.element(child) orelse continue;
        try testing.expect(left > 0);
        try checkDepthIn(doc, if (e.template_contents != .none) e.template_contents else child, left - 1);
    }
}
