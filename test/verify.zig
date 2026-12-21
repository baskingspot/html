const std = @import("std");

const html = @import("html");

const parseBoth = @import("documents.zig").parseBoth;
const Tokens = @import("Tokens.zig");

test "verification throughput" {
    try measure("streaming", document);
    try measure("fragment", fragment);
    try measure("tokenizer-errors", tokenizerErrors);
}

fn measure(name: []const u8, comptime check: fn () anyerror!void) !void {
    const cases = 500;
    try check();
    const start: std.Io.Timestamp = .now(std.testing.io, .awake);
    for (0..cases) |_| try check();
    const elapsed = start.durationTo(std.Io.Timestamp.now(std.testing.io, .awake));
    const rate = @divTrunc(cases * std.time.ns_per_s, elapsed.toNanoseconds());
    std.debug.print("{s}: {d} cases, {d} cases/sec\n", .{ name, cases, rate });
}

fn document() !void {
    var doc = try parseBoth("<!doctype html><p id=x>café &amp; tea\r\n<table><tr><td>two</table>", null, .{});
    doc.deinit();
}

fn fragment() !void {
    const context: html.Parser.Context = .init(.html, "table");
    var doc = try parseBoth("<tr><td class=x>one<td><b>two</b></tr>", context, .{});
    doc.deinit();
}

fn tokenizerErrors() !void {
    var pair: Tokens = try .init("<x Z=1 z=2 b='&#x80;'>\x00\r\n&unknown;</x a=1 />", .data, null);
    defer pair.deinit();
    while (try pair.next() != .eof) {}
    try std.testing.expect(pair.whole.errors.items.len != 0);
}
