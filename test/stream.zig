//! Replay under `just test`, or mutate with `just fuzz`.
//! Delete any step before `|` without shifting the input after it. Tree
//! schedules start with a context selector; its high bit disables scripting.
//! Bare inputs use a fixed schedule, including when the fuzzer drops `|`.

const std = @import("std");

const html = @import("html");
const testingx = @import("testingx");

const documents = @import("documents.zig");
const Tokens = @import("Tokens.zig");

const default_steps = "\x00\x49\x02\x80\xc3";

test "splitting the input preserves tokens, parse errors, documents and fragments" {
    try testingx.fuzzBytes({}, 1024, check, .{ .corpus = &.{
        "\x00\xc3\xc0\xc4\xc2|<!\u{fdd0}>\r\n\xf0\x9f\x8c",
        "\x00\x1f\x40\x83|<!DOCTYPE html PUBLIC '' 'a'><?pi data?><!--->",
        "\x00\xcc\xc0\x09\x59\x80|<x Z=1 z=2 b='&notit; &amp;&notin;' c='&#x80;'>\x00</x Z=1 b=2 />",
        "\x00\x49\x00\x82\xc0|a<b>c</b>d\x00<",
        "\x00\x00\xc0|",
        "\x01\x04\x00\x07|<b><i></b>x<![CDATA[y]]>",
        "\x00\x01\x12\x00|<!DOCTYPE html><p>One<table><tr><td>Two</table><svg><circle/></svg>",
        "\x82\x17\x00\x02|<!doctype html><table> \x00a b<tr><td><b><p>a</b>b</table>",
        "\x03\x0a\x00\x31|<template><svg viewBox='0 0'><foreignObject><textarea>\r\n&amp;",
        "\x04\x0f\x03\x20|<svg><?start name='a'>old<?end></svg><template for=a><g><![CDATA[<p>]]></template>",
        "\x05\x0b\x00\x09|<script><!--<script></script>--></script><p>\x80",
        "\x05\x0b\x00\x09|<script><!--<script>a>b-c\x00</script>-->" ++
            "<script>z</script><!--x\u{1F34A}\r\n\x00--!></1\u{FDD0}>",
        "\x06\x03\x00\x02|&amp;<b>\r\n",
        "\x07\x01\x02|<b>x",
        "\x87\x01\x02|<b>x",
        "\x80\x00\x0c|<noscript><p>x</noscript><template><template>y",
    } });
}

fn check(_: void, seed: []const u8) !void {
    errdefer std.debug.print("stream seed: \"{f}\"\n", .{std.zig.fmtString(seed)});
    const plan, const input = std.mem.cutScalar(u8, seed, '|') orelse .{ "\x00" ++ default_steps, seed };
    const steps = if (plan.len == 0) "" else plan[1..];
    for ([_]?Tokens.Schedule{ null, .{ .steps = steps } }) |schedule| {
        var pair: Tokens = try .init(input, .data, null);
        defer pair.deinit();
        pair.schedule = schedule;
        while (try pair.next() != .eof) {}
    }

    const contexts = [_]?html.Parser.Context{
        null,                   .init(.svg, "foreignObject"), .init(.html, "table"),    .init(.html, "template"),
        .init(.mathml, "math"), .init(.html, "script"),       .init(.html, "textarea"), .init(.html, "noscript"),
    };
    for (contexts[0..2]) |context| {
        var doc = try documents.parseBoth(input, context, .{});
        defer doc.deinit();
        try documents.checkLinks(&doc);

        var limited = try documents.parseBoth(input, context, .{ .max_depth = 3, .max_formatting = 1 });
        defer limited.deinit();
        try documents.checkLinks(&limited);
        try documents.checkDepth(&limited, 3);
    }

    const selector = if (plan.len == 0) 0 else plan[0];
    const context = contexts[selector % contexts.len];
    const options: html.Parser.Options = .{ .scripting = if (selector & 128 == 0) .enabled else .disabled };
    var mixed = try documents.parseScheduled(input, context, options, steps);
    defer mixed.deinit();
    try documents.checkLinks(&mixed);
}
