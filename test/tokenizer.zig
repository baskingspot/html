//! The html5lib-tests tokenizer corpus, run against the public API.
//!
//! `test/html5lib-tests/tokenizer/` holds the `.test` files of
//! github.com/html5lib/html5lib-tests. Every case runs once per initial
//! state, twice: with the whole input fed at once and fed one byte at a time.
//! Both runs must produce the expected tokens and parse errors, which also
//! proves that splitting the input never changes the result.
//!
//! The tests read the corpus from the build root, so `build.zig` sets the test
//! runner's working directory.

const std = @import("std");
const json = std.json;
const stringify = json.Stringify.valueAlloc;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const unicode = std.unicode;

const html = @import("html");
const Tokenizer = html.Tokenizer;

const corpus = "test/html5lib-tests/tokenizer";
const max_file_size = 16 * 1024 * 1024;
const max_reports = 25;

/// Every file but `xmlViolation.test`, whose expectations assume the
/// "coercing an HTML DOM into an infoset" tweaks, which are not tokenizing.
const files = [_][]const u8{
    "contentModelFlags.test",       "domjs.test",         "entities.test",
    "escapeFlag.test",              "namedEntities.test", "numericEntities.test",
    "pendingSpecChanges.test",      "test1.test",         "test2.test",
    "test3.test",                   "test4.test",         "unicodeChars.test",
    "unicodeCharsProblematic.test",
};

/// Where the corpus contradicts the standard or itself, check the exact
/// errors we expect instead. Match the input, since test3.test repeats
/// descriptions for different inputs. Tokens still have to match.
const Divergence = struct {
    file: []const u8,
    input: []const u8,
    reason: []const u8,
    errors: []const []const u8 = &.{invalid_target},
    runs: u32 = 1,
};

const known_divergences = [_]Divergence{
    .{ .file = "domjs.test", .input = "<?\r", .reason = unexpected_question_mark },
    .{ .file = "domjs.test", .input = "<?\r\n", .reason = unexpected_question_mark },
    .{ .file = "domjs.test", .input = "<?\r\n\n", .reason = unexpected_question_mark },
    .{
        .file = "test3.test",
        .input = "<?\x0b",
        .errors = &.{ "control-character-in-input-stream 1:3", invalid_target },
        .reason = "puts the tokenizer error before the input stream error at the same position, " ++
            "where `<\\u000B`, `</\\u000B`, and `<!\\u000B` in the same file put it after",
    },
    piEof("<?a a", 2),
    piEof("<?b b", 2),
    piEof("<?y y", 2),
    piEof("<?z z", 2),
    piEof("<?A A", 2),
    piEof("<?B B", 2),
    piEof("<?Y Y", 2),
    piEof("<?Z Z", 1),
    piEof("<?Z Z?", 1),
};

// html5lib/html5lib-tests#202: seven inputs occur twice. These are all
// single-line ASCII inputs, so the EOF column is one past the last byte.
fn piEof(comptime input: []const u8, runs: u32) Divergence {
    return .{
        .file = "test3.test",
        .input = input,
        .reason = "places the EOF error at the end of the target instead of the end of the input",
        .errors = &.{std.fmt.comptimePrint("eof-in-processing-instruction 1:{d}", .{input.len + 1})},
        .runs = runs,
    };
}

const invalid_target = "invalid-first-character-of-processing-instruction-target 1:3";
const unexpected_question_mark = "expects unexpected-question-mark-instead-of-tag-name, " ++
    "a code the standard dropped when `<?` began opening a processing instruction";

const Feed = enum { whole, bytewise };

const Stats = struct {
    runs: u32 = 0,
    skipped: u32 = 0,
    token_failures: u32 = 0,
    error_failures: u32 = 0,
    stream_failures: u32 = 0,
    known: u32 = 0,
    seen: [known_divergences.len]u32 = @splat(0),
    stale: u32 = 0,
    reports: u32 = 0,
};

/// One JSON line per token, with start tag attributes sorted by name,
/// and one line per parse error.
const Output = struct {
    tokens: []const []const u8,
    errors: []const []const u8,
};

test "the html5lib-tests tokenizer corpus" {
    var stats: Stats = .{};
    for (files) |file| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try a.print("{s}/{s}", .{ corpus, file });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(max_file_size));
        const root = try json.parseFromSliceLeaky(json.Value, a, bytes, .{});
        for (root.object.get("tests").?.array.items) |case| {
            try runCase(a, file, case.object, &stats);
        }
    }
    for (known_divergences, stats.seen) |known, seen| {
        if (seen == known.runs) continue;
        stats.stale += 1;
        std.debug.print("{s}: expected {d} runs of \"{f}\", found {d}\n", .{
            known.file, known.runs, std.zig.fmtString(known.input), seen,
        });
    }
    std.debug.print(
        "html5lib tokenizer: {d} runs, {d} skipped, {d} token failures, {d} error failures, " ++
            "{d} streaming differences, {d} known divergences, {d} stale divergences\n",
        .{
            stats.runs,            stats.skipped, stats.token_failures, stats.error_failures,
            stats.stream_failures, stats.known,   stats.stale,
        },
    );
    try testing.expect(stats.runs > 0);
    const failures = stats.token_failures + stats.error_failures + stats.stream_failures + stats.stale;
    if (failures != 0) return error.CorpusMismatch;
}

fn runCase(a: Allocator, file: []const u8, case: json.ObjectMap, stats: *Stats) !void {
    const description = case.get("description").?.string;
    const double_escaped = if (case.get("doubleEscaped")) |v| v.bool else false;
    const input = try decodeTestString(a, case.get("input").?.string, double_escaped) orelse {
        stats.skipped += 1; // A lone surrogate cannot be written as UTF-8.
        return;
    };
    const expected = try expectedOutput(a, case, double_escaped);
    const last_start_tag = if (case.get("lastStartTag")) |v| v.string else null;
    const default_states: []const json.Value = &.{.{ .string = "Data state" }};
    const states = if (case.get("initialStates")) |v| v.array.items else default_states;

    for (states) |state_name| {
        const state = textState(state_name.string);
        const name = state_name.string;
        errdefer std.debug.print("{s}: {s} [{s}]\n", .{ file, description, name });
        stats.runs += 1;
        const whole = try tokenize(a, input, state, last_start_tag, .whole);
        const bytewise = try tokenize(a, input, state, last_start_tag, .bytewise);
        if (!sameLines(whole.tokens, expected.tokens)) {
            stats.token_failures += 1;
            report(stats, file, description, name, "tokens", expected.tokens, whole.tokens);
        }
        const errors = for (known_divergences, 0..) |known, i| {
            if (!mem.eql(u8, known.file, file) or !mem.eql(u8, known.input, input)) continue;
            stats.seen[i] += 1;
            if (sameLines(whole.errors, expected.errors)) {
                stats.stale += 1;
                report(stats, file, description, name, "stale divergence", expected.errors, whole.errors);
                break expected.errors;
            }
            stats.known += 1;
            break known.errors;
        } else expected.errors;
        if (!sameLines(whole.errors, errors)) {
            stats.error_failures += 1;
            report(stats, file, description, name, "errors", errors, whole.errors);
        }
        if (!sameLines(whole.tokens, bytewise.tokens)) {
            stats.stream_failures += 1;
            report(stats, file, description, name, "bytewise tokens", whole.tokens, bytewise.tokens);
        } else if (!sameLines(whole.errors, bytewise.errors)) {
            stats.stream_failures += 1;
            report(stats, file, description, name, "bytewise errors", whole.errors, bytewise.errors);
        }
    }
}

fn tokenize(
    a: Allocator,
    input: []const u8,
    state: Tokenizer.TextState,
    last_start_tag: ?[]const u8,
    feed: Feed,
) !Output {
    var tokenizer: Tokenizer = .init(testing.allocator, .{ .errors = .collect });
    defer tokenizer.deinit();
    tokenizer.setState(state);
    if (last_start_tag) |name| try tokenizer.setLastStartTag(name);

    var tokens: std.ArrayList([]const u8) = .empty;
    var text: std.ArrayList(u8) = .empty;
    switch (feed) {
        .whole => try tokenizer.feed(input),
        .bytewise => for (0..input.len) |i| {
            try tokenizer.feed(input[i..][0..1]);
            try testing.expectEqual(.need_input, try drain(a, &tokenizer, &tokens, &text));
        },
    }
    tokenizer.finish();
    try testing.expectEqual(.eof, try drain(a, &tokenizer, &tokens, &text));

    var errors: std.ArrayList([]const u8) = .empty;
    for (tokenizer.errors.items) |err| {
        const code = try a.dupe(u8, @tagName(err.code));
        mem.replaceScalar(u8, code, '_', '-');
        try errors.append(a, try a.print("{s} {d}:{d}", .{ code, err.line, err.column }));
    }
    return .{ .tokens = tokens.items, .errors = errors.items };
}

/// Pull tokens until the tokenizer wants input or reaches the end, writing
/// each in canonical form. Text runs are coalesced, as the corpus expects.
fn drain(
    a: Allocator,
    tokenizer: *Tokenizer,
    tokens: *std.ArrayList([]const u8),
    text: *std.ArrayList(u8),
) !enum { need_input, eof } {
    while (try tokenizer.next()) |token| {
        if (token == .text) {
            try text.appendSlice(a, token.text);
            continue;
        }
        try flushText(a, tokens, text);
        if (token == .eof) return .eof;
        try tokens.append(a, try canonicalToken(a, token));
    }
    return .need_input;
}

fn flushText(a: Allocator, tokens: *std.ArrayList([]const u8), text: *std.ArrayList(u8)) !void {
    if (text.items.len == 0) return;
    try tokens.append(a, try stringify(a, .{ "Character", text.items }, .{}));
    text.clearRetainingCapacity();
}

fn canonicalToken(a: Allocator, token: html.Token) ![]const u8 {
    return switch (token) {
        .doctype => |d| stringify(a, .{ "DOCTYPE", d.name, d.public_id, d.system_id, !d.force_quirks }, .{}),
        .start_tag => |t| canonicalStartTag(a, t.name, try a.dupe(Tokenizer.Attribute, t.attributes), t.self_closing),
        .end_tag => |t| stringify(a, .{ "EndTag", t.name }, .{}),
        .comment => |data| stringify(a, .{ "Comment", data }, .{}),
        .processing_instruction => |pi| stringify(a, .{ "ProcessingInstruction", pi.target, pi.data }, .{}),
        .text, .eof => unreachable,
    };
}

/// The corpus stores attributes in unordered JSON objects. Use a sorted
/// list for comparison so duplicate attributes would still be visible.
fn canonicalStartTag(
    a: Allocator,
    name: []const u8,
    attributes: []Tokenizer.Attribute,
    self_closing: bool,
) ![]const u8 {
    mem.sort(Tokenizer.Attribute, attributes, {}, struct {
        fn lessThan(_: void, l: Tokenizer.Attribute, r: Tokenizer.Attribute) bool {
            return mem.lessThan(u8, l.name, r.name);
        }
    }.lessThan);
    return stringify(a, .{ "StartTag", name, attributes, self_closing }, .{});
}

/// The expected tokens and errors of a case, in the same canonical form.
fn expectedOutput(a: Allocator, case: json.ObjectMap, double_escaped: bool) !Output {
    var tokens: std.ArrayList([]const u8) = .empty;
    var text: std.ArrayList(u8) = .empty;
    for (case.get("output").?.array.items) |item| {
        const parts = item.array.items;
        const kind = parts[0].string;
        if (mem.eql(u8, kind, "Character")) {
            const data = (try decodeTestString(a, parts[1].string, double_escaped)).?;
            try text.appendSlice(a, data);
            continue;
        }
        try flushText(a, &tokens, &text);
        try tokens.append(a, try expectedToken(a, kind, parts, double_escaped));
    }
    try flushText(a, &tokens, &text);

    var errors: std.ArrayList([]const u8) = .empty;
    if (case.get("errors")) |list| for (list.array.items) |err| {
        const o = err.object;
        try errors.append(a, try a.print("{s} {d}:{d}", .{
            o.get("code").?.string, o.get("line").?.integer, o.get("col").?.integer,
        }));
    };
    return .{ .tokens = tokens.items, .errors = errors.items };
}

fn expectedToken(a: Allocator, kind: []const u8, parts: []const json.Value, double_escaped: bool) ![]const u8 {
    if (mem.eql(u8, kind, "StartTag")) {
        const object = parts[2].object;
        const attributes = try a.alloc(Tokenizer.Attribute, object.count());
        for (object.keys(), object.values(), attributes) |key, value, *attr| {
            attr.* = .{
                .name = (try decodeTestString(a, key, double_escaped)).?,
                .value = (try decodeTestString(a, value.string, double_escaped)).?,
            };
        }
        const self_closing = parts.len > 3 and parts[3].bool;
        const name = (try decodeTestString(a, parts[1].string, double_escaped)).?;
        return canonicalStartTag(a, name, attributes, self_closing);
    }
    if (!double_escaped) return stringify(a, parts, .{});
    const decoded = try a.dupe(json.Value, parts);
    for (decoded[1..]) |*part| {
        if (part.* == .string) part.string = (try decodeTestString(a, part.string, true)).?;
    }
    return stringify(a, decoded, .{});
}

/// A corpus string as UTF-8. With `double_escaped`, `\uHHHH` sequences are
/// unescaped first; null means one of them is a lone surrogate.
fn decodeTestString(a: Allocator, s: []const u8, double_escaped: bool) !?[]const u8 {
    if (!double_escaped) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (!mem.startsWith(u8, s[i..], "\\u") or i + 6 > s.len) {
            try out.append(a, s[i]);
            i += 1;
            continue;
        }
        var cp: u21 = try std.fmt.parseInt(u16, s[i + 2 .. i + 6], 16);
        i += 6;
        if (cp >= 0xD800 and cp <= 0xDBFF and mem.startsWith(u8, s[i..], "\\u") and i + 6 <= s.len) {
            const low = try std.fmt.parseInt(u16, s[i + 2 .. i + 6], 16);
            if (low >= 0xDC00 and low <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
                i += 6;
            }
        }
        if (cp >= 0xD800 and cp <= 0xDFFF) return null;
        var buf: [4]u8 = undefined;
        const n = try unicode.utf8Encode(cp, &buf);
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

fn textState(name: []const u8) Tokenizer.TextState {
    const names = [_]struct { []const u8, Tokenizer.TextState }{
        .{ "Data state", .data },
        .{ "PLAINTEXT state", .plaintext },
        .{ "RCDATA state", .rcdata },
        .{ "RAWTEXT state", .rawtext },
        .{ "Script data state", .script_data },
        .{ "CDATA section state", .cdata_section },
    };
    for (names) |entry| if (mem.eql(u8, entry[0], name)) return entry[1];
    std.debug.panic("unknown initial state {s}", .{name});
}

fn sameLines(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |l, r| if (!mem.eql(u8, l, r)) return false;
    return true;
}

fn report(
    stats: *Stats,
    file: []const u8,
    description: []const u8,
    state: []const u8,
    what: []const u8,
    expected: []const []const u8,
    actual: []const []const u8,
) void {
    stats.reports += 1;
    if (stats.reports > max_reports) return;
    std.debug.print("\n{s}: {s} [{s}] {s} differ\n  expected:\n", .{ file, description, state, what });
    for (expected) |line| std.debug.print("    {s}\n", .{line});
    std.debug.print("  actual:\n", .{});
    for (actual) |line| std.debug.print("    {s}\n", .{line});
}
