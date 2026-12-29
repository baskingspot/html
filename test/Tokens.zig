//! Compare whole and streamed tokens before the corpus sorts start tag
//! attributes and drops everything but the name of an end tag.

const std = @import("std");
const testing = std.testing;

const html = @import("html");
const Tokenizer = html.Tokenizer;

const Tokens = @This();

whole: Tokenizer,
split: Tokenizer,
input: []const u8,
remaining: ?[]const u8,
text: []const u8 = "",
schedule: ?Schedule = null,
drain: usize = std.math.maxInt(usize),
collected: std.ArrayList(Tokenizer.ParseError) = .empty,

/// Each byte feeds 0..63 bytes, then reads zero, one, two or all available
/// tokens. Consume the instruction even for an empty feed. At the end feed
/// the remainder and finish without waiting for `next` to return null.
pub const Schedule = struct {
    steps: []const u8,

    pub fn feed(s: *Schedule, stream: anytype, rest: *[]const u8) !?usize {
        if (s.steps.len == 0) {
            try stream.feed(rest.*);
            return null;
        }
        const step = s.steps[0];
        s.steps = s.steps[1..];
        const n = @min(step & 63, rest.len);
        try stream.feed(rest.*[0..n]);
        rest.* = rest.*[n..];
        return if (step >> 6 == 3) std.math.maxInt(usize) else step >> 6;
    }
};

pub fn init(input: []const u8, state: Tokenizer.TextState, last_start_tag: ?[]const u8) !Tokens {
    var pair: Tokens = .{
        .whole = .init(testing.allocator, .{ .errors = .collect }),
        .split = .init(testing.allocator, .{ .errors = .collect }),
        .input = input,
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
    pair.collected.deinit(testing.allocator);
    pair.* = undefined;
}

pub fn next(pair: *Tokens) !html.Token {
    const spanned = try pair.whole.nextWithSpan() orelse return error.MissingEof;
    const token = spanned.token;
    if (token == .text) {
        // Adjacent text tokens can divide a run at different places.
        try testing.expect(spanned.span == null);
        try testing.expect(token.text.len != 0);
        for (token.text) |byte| {
            if (pair.text.len == 0) {
                const actual = try pair.streamed();
                try testing.expect(actual.token == .text and actual.token.text.len != 0);
                try testing.expect(actual.span == null);
                pair.text = actual.token.text;
            }
            try testing.expectEqual(byte, pair.text[0]);
            pair.text = pair.text[1..];
        }
    } else {
        try testing.expectEqual(0, pair.text.len);
        const span = spanned.span orelse return error.MissingSpan;
        if (token != .eof) {
            try testing.expect(span.start < span.end and span.end <= pair.input.len);
            try testing.expectEqual('<', pair.input[span.start]);
            try testing.expect(span.end == pair.input.len or pair.input[span.end - 1] == '>');
        }
        try testing.expectEqualDeep(spanned, try pair.streamed());
        if (token == .eof) {
            try testing.expect(pair.remaining == null);
            if (pair.schedule != null) {
                try testing.expectEqualDeep(spanned, try pair.streamed());
                try testing.expectEqualDeep(pair.whole.errors.items, pair.collected.items);
            } else try testing.expectEqualDeep(pair.whole.errors.items, pair.split.errors.items);
        }
    }
    return token;
}

fn streamed(pair: *Tokens) !html.SpannedToken {
    while (true) {
        if (pair.drain != 0) {
            const token = try pair.split.nextWithSpan();
            if (pair.schedule != null) {
                pair.drain -= 1;
                try pair.collected.appendSlice(testing.allocator, pair.split.errors.items);
                pair.split.errors.clearRetainingCapacity();
            }
            if (token) |t| return t;
        }
        var rest = pair.remaining orelse return error.MissingEof;
        if (pair.schedule) |*s| {
            if (try s.feed(&pair.split, &rest)) |count| {
                pair.drain = count;
                pair.remaining = rest;
                continue;
            }
        } else if (rest.len != 0) {
            try pair.split.feed(rest[0..1]);
            pair.remaining = rest[1..];
            continue;
        }
        pair.split.finish();
        pair.remaining = null;
        pair.drain = std.math.maxInt(usize);
    }
}
