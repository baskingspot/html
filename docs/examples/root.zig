//! Tests for the guide's parsing examples.

const std = @import("std");
const testing = std.testing;

const html = @import("html");

/// The first element with this name, in document order.
fn find(doc: *const html.Document, parent: html.Node.Index, name: []const u8) ?html.Node.Index {
    var children = doc.children(parent);
    while (children.next()) |child| {
        if (doc.element(child)) |element| {
            if (std.mem.eql(u8, element.name, name)) return child;
        }
        if (find(doc, child, name)) |found| return found;
    }
    return null;
}

test "parse a document" {
    const gpa = testing.allocator;
    var doc = try html.parse(gpa, "<p class=intro>Hello, <b>world</b>", .{});
    defer doc.deinit();

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);

    var children = doc.children(.root);
    while (children.next()) |child| {
        switch (doc.node(child).data) {
            .element => |element| try names.append(gpa, element.name),
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 1), names.items.len);
    try testing.expectEqualStrings("html", names.items[0]);
    try testing.expect(find(&doc, .root, "head") != null);
    try testing.expect(find(&doc, .root, "b") != null);
}

test "stream the input" {
    const gpa = testing.allocator;
    var parser: html.Parser = try .init(gpa, .{});
    defer parser.deinit();
    try parser.feed("<ul><li>one<li>t");
    try parser.feed("wo</ul>");
    var doc = try parser.finish();
    defer doc.deinit();

    const ul = find(&doc, .root, "ul").?;
    const first = doc.node(ul).first_child;
    try testing.expect(doc.element(first) != null);
    try testing.expect(doc.node(first).first_child != .none);
}

test "parse a fragment" {
    const gpa = testing.allocator;
    var fragment = try html.parseFragment(gpa, "<td>cell", .init(.html, "tr"), .{});
    defer fragment.deinit();

    var children = fragment.children(.root);
    const cell = children.next().?;
    try testing.expectEqualStrings("td", fragment.element(cell).?.name);
    try testing.expect(children.next() == null);
}

test "take tokens" {
    const gpa = testing.allocator;
    const input = "<p class=intro>Hello";
    var tokenizer: html.Tokenizer = .init(gpa, .{ .errors = .collect });
    defer tokenizer.deinit();
    try tokenizer.feed(input);
    tokenizer.finish();

    var tags: u32 = 0;
    var text: u32 = 0;
    while (try tokenizer.nextWithSpan()) |spanned| {
        const token = spanned.token;
        switch (token) {
            .start_tag => |tag| {
                tags += 1;
                const span = spanned.span.?;
                try testing.expectEqualStrings("<p class=intro>", input[span.start..span.end]);
                try testing.expectEqualStrings("p", tag.name);
            },
            .text => {
                text += 1;
                try testing.expect(spanned.span == null);
            },
            .eof => break,
            else => {},
        }
    }
    try testing.expectEqual(@as(u32, 1), tags);
    try testing.expectEqual(@as(u32, 1), text);
}

test "the caller sets the text state and the tokenizer remembers the start tag" {
    var tokenizer: html.Tokenizer = .init(testing.allocator, .{});
    defer tokenizer.deinit();
    try tokenizer.feed("<TITLE><b></title><p>");
    tokenizer.finish();

    try testing.expectEqualStrings("title", (try tokenizer.next()).?.start_tag.name);
    tokenizer.setState(.rcdata);
    try testing.expectEqualStrings("<b>", (try tokenizer.next()).?.text);
    try testing.expectEqualStrings("title", (try tokenizer.next()).?.end_tag.name);
    try testing.expectEqualStrings("p", (try tokenizer.next()).?.start_tag.name);
    try testing.expectEqual(.eof, try tokenizer.next());
}

test "scripting decides noscript" {
    const gpa = testing.allocator;

    var markup = try html.parse(gpa, "<noscript><p>x</p></noscript>", .{ .scripting = .disabled });
    defer markup.deinit();
    try testing.expect(find(&markup, .root, "p") != null);

    var raw = try html.parse(gpa, "<noscript><p>x</p></noscript>", .{ .scripting = .enabled });
    defer raw.deinit();
    try testing.expect(find(&raw, .root, "p") == null);
}
