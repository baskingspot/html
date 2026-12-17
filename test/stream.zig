//! Replay under `just test`, or mutate with `just fuzz`.
//! Each seed holds the bytes the tokenizer or parser receives.

const std = @import("std");
const testing = std.testing;

const html = @import("html");
const testingx = @import("testingx");

test "splitting the input preserves tokens and parse errors" {
    try testingx.fuzzBytes({}, 1024, checkTokens, .{ .corpus = &.{
        "<!\u{fdd0}>\r\n\xf0\x9f\x8c",
        "<!DOCTYPE html PUBLIC '' 'a'><?pi data?><!--->",
        "<x Z=1 z=2 b='&notit; &amp;&notin;' c='&#x80;'>\x00</x />",
    } });
}

fn checkTokens(_: void, input: []const u8) !void {
    var whole: html.Tokenizer = .init(testing.allocator, .{ .errors = .collect });
    defer whole.deinit();
    try whole.feed(input);
    whole.finish();

    var split: html.Tokenizer = .init(testing.allocator, .{ .errors = .collect });
    defer split.deinit();
    var text: []const u8 = "";
    for (0..input.len + 1) |i| {
        if (i == input.len) split.finish() else try split.feed(input[i..][0..1]);
        while (try split.next()) |token| {
            // Adjacent text tokens can divide a run at different places.
            if (token == .text) {
                try testing.expect(token.text.len != 0);
                for (token.text) |byte| {
                    if (text.len == 0) {
                        const expected = (try whole.next()).?;
                        try testing.expect(expected == .text);
                        text = expected.text;
                    }
                    try testing.expectEqual(text[0], byte);
                    text = text[1..];
                }
                continue;
            }
            try testing.expectEqual(0, text.len);
            try testing.expectEqualDeep((try whole.next()).?, token);
            if (token == .eof) {
                try testing.expectEqual(input.len, i);
                return testing.expectEqualDeep(whole.errors.items, split.errors.items);
            }
        }
    }
    return error.MissingEof;
}

test "splitting the input preserves documents and fragments" {
    try testingx.fuzzBytes({}, 1024, checkTrees, .{ .corpus = &.{
        "<b><i></b>x<![CDATA[y]]>",
        "<!doctype html><table> \x00a b<tr><td><b><p>a</b>b</table>",
        "<template><svg viewBox='0 0'><foreignObject><textarea>\r\n&amp;",
        "<svg><?start name='a'>old<?end></svg><template for=a><g><![CDATA[<p>]]></template>",
        "<script><!--<script></script>--></script><p>\x80",
    } });
}

fn checkTrees(_: void, input: []const u8) !void {
    const contexts = [_]?html.Parser.Context{ null, .init(.svg, "foreignObject") };
    for (contexts) |context| {
        var whole = if (context) |c|
            try html.parseFragment(testing.allocator, input, c, .{})
        else
            try html.parse(testing.allocator, input, .{});
        defer whole.deinit();
        var parser = if (context) |c|
            try html.Parser.initFragment(testing.allocator, c, .{})
        else
            try html.Parser.init(testing.allocator, .{});
        defer parser.deinit();
        for (0..input.len) |i| try parser.feed(input[i..][0..1]);
        var split = try parser.finish();
        defer split.deinit();

        try testing.expectEqual(whole.mode, split.mode);
        try testing.expectEqual(whole.nodes.items.len, split.nodes.items.len);
        for (whole.nodes.items, split.nodes.items) |node, actual| {
            // Only spare capacity depends on how many appends built a text node.
            var expected = node;
            if (node.data == .text and actual.data == .text) {
                expected.data.text.capacity = actual.data.text.capacity;
            }
            try testing.expectEqualDeep(expected, actual);
        }
    }
}
