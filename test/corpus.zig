//! Files at the revisions pinned in THIRD_PARTY.md, in report order.

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;

// xmlViolation.test assumes the optional coercion to an XML infoset.
const tokenizer_files = [_][]const u8{
    "contentModelFlags.test",       "domjs.test",           "entities.test",           "escapeFlag.test",
    "namedEntities.test",           "numericEntities.test", "pendingSpecChanges.test", "test1.test",
    "test2.test",                   "test3.test",           "test4.test",              "unicodeChars.test",
    "unicodeCharsProblematic.test",
};

const tree_files = [_][]const u8{
    "adoption01.dat",            "adoption02.dat",        "blocks.dat",
    "comments01.dat",            "doctype01.dat",         "domjs-unsafe.dat",
    "entities01.dat",            "entities02.dat",        "foreign-fragment.dat",
    "html5test-com.dat",         "inbody01.dat",          "isindex.dat",
    "main-element.dat",          "math.dat",              "menuitem-element.dat",
    "namespace-sensitivity.dat", "noscript01.dat",        "pending-spec-changes-plain-text-unsafe.dat",
    "pending-spec-changes.dat",  "plain-text-unsafe.dat", "processing-instructions.dat",
    "quirks01.dat",              "ruby.dat",              "scriptdata01.dat",
    "search-element.dat",        "svg.dat",               "tables01.dat",
    "template.dat",              "tests1.dat",            "tests10.dat",
    "tests11.dat",               "tests12.dat",           "tests14.dat",
    "tests15.dat",               "tests16.dat",           "tests17.dat",
    "tests18.dat",               "tests19.dat",           "tests2.dat",
    "tests20.dat",               "tests21.dat",           "tests22.dat",
    "tests23.dat",               "tests24.dat",           "tests25.dat",
    "tests26.dat",               "tests3.dat",            "tests4.dat",
    "tests5.dat",                "tests6.dat",            "tests7.dat",
    "tests8.dat",                "tests9.dat",            "tests_innerHTML_1.dat",
    "tricky01.dat",              "void-in-phrasing.dat",  "webkit01.dat",
    "webkit02.dat",
};

pub const Selection = struct {
    replay: bool = false,
    file: []const u8 = "",
    ordinal: usize = 0,

    pub fn init(a: Allocator) !Selection {
        const id = testing.environ.getAlloc(a, "HTML_TEST_CASE") catch |err| switch (err) {
            error.EnvironmentVariableMissing => return .{},
            else => return err,
        };
        errdefer std.debug.print("Invalid -Dcase={s}: expected FILE:NUMBER, starting at 1\n", .{id});
        const colon = mem.findScalar(u8, id, ':') orelse return error.InvalidCase;
        const ordinal = try std.fmt.parseUnsigned(usize, id[colon + 1 ..], 10);
        if (colon == 0 or ordinal == 0) return error.InvalidCase;
        return .{ .replay = true, .file = id[0..colon], .ordinal = ordinal };
    }

    pub fn files(self: Selection, path: []const u8, comptime suffix: []const u8) ![]const []const u8 {
        const expected = if (comptime mem.eql(u8, suffix, ".dat")) &tree_files else &tokenizer_files;
        if (self.replay) {
            for (expected, 0..) |name, i| {
                if (mem.eql(u8, name, self.file)) return expected[i..][0..1];
            }
            std.debug.print("No such case in {s}: {s}:{d}\n", .{ path, self.file, self.ordinal });
            return error.UnknownCase;
        }

        const io = testing.io;
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var seen: [expected.len]bool = @splat(false);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!mem.endsWith(u8, entry.name, suffix) or mem.eql(u8, entry.name, "xmlViolation.test")) continue;
            for (expected, &seen) |name, *found| {
                if (!mem.eql(u8, name, entry.name)) continue;
                found.* = true;
                break;
            } else {
                std.debug.print("Unexpected corpus file: {s}/{s}\n", .{ path, entry.name });
                return error.CorpusInventoryMismatch;
            }
        }
        for (expected, seen) |name, found| {
            if (found) continue;
            std.debug.print("Missing corpus file: {s}/{s}\n", .{ path, name });
            return error.CorpusInventoryMismatch;
        }
        return expected;
    }

    pub fn matches(self: Selection, ordinal: usize) bool {
        return !self.replay or self.ordinal == ordinal;
    }

    pub fn check(self: Selection, runs: u32, expected: u32) !void {
        if (!self.replay) return testing.expectEqual(expected, runs);
        if (runs == 0) {
            std.debug.print("No runnable case at {s}:{d}\n", .{ self.file, self.ordinal });
            return error.UnknownCase;
        }
    }
};
