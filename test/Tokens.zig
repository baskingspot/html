//! Compare whole and bytewise tokens before the corpus sorts start tag
//! attributes and drops everything but the name of an end tag.

const std = @import("std");
const testing = std.testing;

const html = @import("html");
const Tokenizer = html.Tokenizer;

const Tokens = @This();

whole: Tokenizer,
split: Tokenizer,
remaining: ?[]const u8,
text: []const u8 = "",

pub fn init(input: []const u8, state: Tokenizer.TextState, last_start_tag: ?[]const u8) !Tokens {
    var pair: Tokens = .{
        .whole = .init(testing.allocator, .{ .errors = .collect }),
        .split = .init(testing.allocator, .{ .errors = .collect }),
        .remaining = input,
    };
    errdefer pair.deinit();
    for ([_]*Tokenizer{ &pair.whole, &pair.split }) |tokenizer| {
        tokenizer.setState(state);
        if (last_start_tag) |name| try tokenizer.setLastStartTag(name);
    }
    try pair.whole.feed(input);
    pair.whole.finish();
    return pair;
}

pub fn deinit(pair: *Tokens) void {
    pair.whole.deinit();
    pair.split.deinit();
    pair.* = undefined;
}

pub fn next(pair: *Tokens) !html.Token {
    const token = try pair.whole.next() orelse return error.MissingEof;
    if (token == .text) {
        // Adjacent text tokens can divide a run at different places.
        try testing.expect(token.text.len != 0);
        for (token.text) |byte| {
            if (pair.text.len == 0) {
                const actual = try pair.bytewise();
                try testing.expect(actual == .text and actual.text.len != 0);
                pair.text = actual.text;
            }
            try testing.expectEqual(byte, pair.text[0]);
            pair.text = pair.text[1..];
        }
    } else {
        try testing.expectEqual(0, pair.text.len);
        try testing.expectEqualDeep(token, try pair.bytewise());
        if (token == .eof) {
            try testing.expect(pair.remaining == null);
            try testing.expectEqualDeep(pair.whole.errors.items, pair.split.errors.items);
        }
    }
    return token;
}

fn bytewise(pair: *Tokens) !html.Token {
    while (true) {
        if (try pair.split.next()) |token| return token;
        const rest = pair.remaining orelse return error.MissingEof;
        if (rest.len == 0) {
            pair.split.finish();
            pair.remaining = null;
        } else {
            try pair.split.feed(rest[0..1]);
            pair.remaining = rest[1..];
        }
    }
}
