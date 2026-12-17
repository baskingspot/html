//! The processing instructions a `<template for>` patches. A point uses
//! the same marker twice. A range with no end runs to the last child.

const std = @import("std");
const ArrayList = std.ArrayList;
const print = std.debug.print;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const unicode = std.unicode;

const Document = @import("Document.zig");
const Index = Document.Node.Index;

const Markers = @This();

pub const Pair = struct { start: Index, end: Index };

/// Consecutive slots verified to be siblings in that order. The parser can
/// move their parent, but adoption moves its children together, in order.
/// Other duplicates need a live tree walk (`null`).
const Run = struct {
    head: Index,
    tail: Index,

    fn advance(run: *Run, doc: *const Document) void {
        // A nested patch can still target an open patch's marker. Only
        // skip it once removed, when the parser cannot reattach it.
        while (run.head != run.tail and doc.node(run.head).parent == .none) {
            run.head = @fromBackingInt(@backingInt(run.head) + 1);
        }
    }
};

names: std.array_hash_map.String(?Run),
strings: std.heap.ArenaAllocator,
buf: ArrayList(u8),
checked: usize,

pub fn init(gpa: Allocator) Markers {
    return .{ .names = .empty, .strings = .init(gpa), .buf = .empty, .checked = 0 };
}

pub fn deinit(self: *Markers, gpa: Allocator) void {
    self.names.deinit(gpa);
    self.strings.deinit();
    self.buf.deinit(gpa);
    self.* = undefined;
}

/// Only a `<template for>` needs the index. Node slots are never reused,
/// so each lookup need only consider the nodes created since the last one.
pub fn find(self: *Markers, doc: *const Document, scope: Index, name: []const u8) Allocator.Error!?Pair {
    for (doc.nodes.items[self.checked..], self.checked..) |*node, i| {
        if (node.data != .processing_instruction or node.parent == .none) continue;
        if (!try readName(doc.gpa, node.data.processing_instruction, &self.buf)) continue;
        const id: Index = @fromBackingInt(@intCast(i));
        const single: Run = .{ .head = id, .tail = id };
        if (self.names.getPtr(self.buf.items)) |entry| {
            const run = if (entry.*) |*r| r else continue;
            run.advance(doc);
            if (doc.node(run.head).parent == .none) {
                entry.* = single;
            } else if (@backingInt(run.tail) + 1 == i and node.prev_sibling == run.tail) {
                run.tail = id;
            } else entry.* = null;
        } else {
            const key = try self.strings.allocator().dupe(u8, self.buf.items);
            try self.names.putNoClobber(doc.gpa, key, single);
        }
    }
    self.checked = doc.nodes.items.len;

    const entry = self.names.getPtr(name) orelse return null;
    const start = if (entry.*) |*run| blk: {
        run.advance(doc);
        if (!doc.isInclusiveAncestor(scope, run.head)) return null;
        break :blk run.head;
    } else try first(doc, scope, name, &self.buf) orelse return null;
    const point = mem.eql(u8, doc.node(start).data.processing_instruction.target, "marker");
    return .{ .start = start, .end = if (point) start else findEnd(doc, start) };
}

fn first(doc: *const Document, scope: Index, name: []const u8, buf: *ArrayList(u8)) Allocator.Error!?Index {
    var node = doc.node(scope).first_child;
    while (node != .none) : (node = next(doc, scope, node)) {
        const data = doc.node(node).data;
        if (data != .processing_instruction) continue;
        if (try readName(doc.gpa, data.processing_instruction, buf) and mem.eql(u8, buf.items, name)) return node;
    }
    return null;
}

fn next(doc: *const Document, scope: Index, node: Index) Index {
    const child = doc.node(node).first_child;
    if (child != .none) return child;
    var n = node;
    while (n != scope) : (n = doc.node(n).parent) {
        const sibling = doc.node(n).next_sibling;
        if (sibling != .none) return sibling;
    }
    return .none;
}

/// Only sibling targets count here, regardless of name or data.
fn findEnd(doc: *const Document, start: Index) Index {
    var depth: usize = 0;
    var sibling = doc.node(start).next_sibling;
    while (sibling != .none) : (sibling = doc.node(sibling).next_sibling) {
        const data = doc.node(sibling).data;
        if (data != .processing_instruction) continue;
        const target = data.processing_instruction.target;
        if (mem.eql(u8, target, "start")) depth += 1;
        if (mem.eql(u8, target, "end")) {
            if (depth == 0) return sibling;
            depth -= 1;
        }
    }
    return .none;
}

const space = " \t\r\n";

/// DOM's “update attributes from data” uses xml-stylesheet §3 and XML 1.0.
/// A duplicate or malformed pseudo-attribute invalidates the whole list.
fn readName(gpa: Allocator, pi: Document.ProcessingInstruction, name: *ArrayList(u8)) Allocator.Error!bool {
    name.clearRetainingCapacity();
    if (!mem.eql(u8, pi.target, "marker") and !mem.eql(u8, pi.target, "start")) return false;
    var others: std.array_hash_map.String(void) = .empty;
    defer others.deinit(gpa);
    var rest = mem.trimStart(u8, pi.data, space);
    while (rest.len != 0) {
        const key, const rhs = mem.cutScalar(u8, rest, '=') orelse return false;
        const attr = mem.trimEnd(u8, key, space);
        const quoted = mem.trimStart(u8, rhs, space);
        if (quoted.len == 0 or (quoted[0] != '"' and quoted[0] != '\'')) return false;
        const value, const after = mem.cutScalar(u8, quoted[1..], quoted[0]) orelse return false;
        if (mem.eql(u8, attr, "name")) {
            if (name.items.len != 0 or value.len == 0) return false;
            // Decoding a reference never makes the value longer.
            try name.ensureTotalCapacityPrecise(gpa, value.len);
            if (!validValue(value, name)) return false;
        } else {
            if (!validName(attr) or !validValue(value, null)) return false;
            if ((try others.getOrPut(gpa, attr)).found_existing) return false;
        }
        rest = mem.trimStart(u8, after, space);
        if (after.len != 0 and rest.len == after.len) return false;
    }
    return name.items.len != 0;
}

/// Decode the name. Other attributes only need validation.
fn validValue(value: []const u8, name: ?*ArrayList(u8)) bool {
    var chars = unicode.Utf8View.initUnchecked(value).iterator();
    while (chars.nextCodepoint()) |c| {
        const cp = switch (c) {
            '<' => return false,
            '&' => blk: {
                const end = mem.findScalarPos(u8, value, chars.i, ';') orelse return false;
                const decoded = reference(value[chars.i..end]) orelse return false;
                chars.i = end + 1;
                break :blk decoded;
            },
            else => c,
        };
        // XML Char, including the Legal Character constraint on CharRef.
        switch (cp) {
            9, 10, 13, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF => {},
            else => return false,
        }
        if (name) |out| {
            out.items.len += unicode.utf8Encode(cp, out.unusedCapacitySlice()) catch unreachable;
        }
    }
    return true;
}

fn reference(ref: []const u8) ?u21 {
    if (mem.eql(u8, ref, "amp")) return '&';
    if (mem.eql(u8, ref, "lt")) return '<';
    if (mem.eql(u8, ref, "gt")) return '>';
    if (mem.eql(u8, ref, "quot")) return '"';
    if (mem.eql(u8, ref, "apos")) return '\'';
    const number = mem.cutPrefix(u8, ref, "#") orelse return null;
    // parseUnsigned accepts underscores, XML does not.
    if (mem.findScalar(u8, number, '_') != null) return null;
    if (mem.cutPrefix(u8, number, "x")) |hex| return std.fmt.parseUnsigned(u21, hex, 16) catch null;
    return std.fmt.parseUnsigned(u21, number, 10) catch null;
}

fn validName(name: []const u8) bool {
    var chars = unicode.Utf8View.initUnchecked(name).iterator();
    if (!isNameStart(chars.nextCodepoint() orelse return false)) return false;
    while (chars.nextCodepoint()) |c| switch (c) {
        '-', '.', '0'...'9', 0xB7, 0x300...0x36F, 0x203F...0x2040 => {},
        else => if (!isNameStart(c)) return false,
    };
    return true;
}

fn isNameStart(cp: u21) bool {
    return switch (cp) {
        ':', 'A'...'Z', '_', 'a'...'z' => true,
        0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF => true,
        0x370...0x37D, 0x37F...0x1FFF => true,
        0x200C...0x200D, 0x2070...0x218F => true,
        0x2C00...0x2FEF, 0x3001...0xD7FF => true,
        0xF900...0xFDCF, 0xFDF0...0xFFFD => true,
        0x10000...0xEFFFF => true,
        else => false,
    };
}

fn matches(gpa: Allocator, data: []const u8, name: []const u8) Allocator.Error!bool {
    var buf: ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    return try readName(gpa, .{ .target = "marker", .data = data }, &buf) and mem.eql(u8, buf.items, name);
}

test "marker names use XML pseudo-attributes and references" {
    const gpa = testing.allocator;
    try testing.expect(try matches(gpa, "α-2='' name \t= 'a&amp;b&#x1F34A;&#33;' NAME='x'", "a&b🍊!"));
    try testing.expect(try matches(gpa, "name=\"&lt;&gt;&quot;&apos;&#38;lt;\"", "<>\"'&lt;"));
    for ([_][]const u8{
        "name=x",
        "name='x' junk",
        "name='x'a=''",
        "name='x' name='x'",
        "a='' name='x' a=''",
        "name='x' 1a='y'",
        "name='x'\x0ca='y'",
        "name='x' b='<'",
        "name='x' b='&copy;'",
        "name='x' b='&#xD800;'",
        "name='x' b='&#0;'",
        "name='&#1_20;'",
        "name='&#4294967416;'",
    }) |bad| {
        errdefer print("marker data: {s}\n", .{bad});
        try testing.expect(!try matches(gpa, bad, "x"));
    }
}

test "lazy marker lookup agrees with current tree order and sibling ranges" {
    const Model = struct {
        const x = "name='x'";
        const y = "name='y'";

        fn pi(doc: *Document, target: []const u8, data: []const u8) !Index {
            return doc.create(.{ .processing_instruction = .{ .target = target, .data = data } });
        }

        // Consume each nested range from the same sibling iterator.
        fn close(doc: *const Document, it: *Document.Children) Index {
            while (it.next()) |id| {
                const data = doc.node(id).data;
                if (data != .processing_instruction) continue;
                const target = data.processing_instruction.target;
                if (mem.eql(u8, target, "end")) return id;
                if (mem.eql(u8, target, "start")) _ = close(doc, it);
            }
            return .none;
        }

        fn walk(doc: *const Document, scope: Index, attr: []const u8) ?Pair {
            var it = doc.children(scope);
            while (it.next()) |id| {
                const data = doc.node(id).data;
                if (data != .processing_instruction) {
                    if (walk(doc, id, attr)) |pair| return pair;
                    continue;
                }
                const instruction = data.processing_instruction;
                if (!mem.eql(u8, instruction.data, attr)) continue;
                if (mem.eql(u8, instruction.target, "marker")) return .{ .start = id, .end = id };
                if (mem.eql(u8, instruction.target, "start")) return .{ .start = id, .end = close(doc, &it) };
            }
            return null;
        }

        fn check(doc: *const Document, markers: *Markers, scopes: []const Index) !void {
            for (scopes) |scope| {
                try testing.expectEqual(walk(doc, scope, x), try markers.find(doc, scope, "x"));
                try testing.expectEqual(walk(doc, scope, y), try markers.find(doc, scope, "y"));
            }
        }
    };

    var doc: Document = try .init(testing.allocator, .fragment);
    defer doc.deinit();
    var markers: Markers = .init(testing.allocator);
    defer markers.deinit(testing.allocator);
    const a = try doc.create(.{ .element = .init(.html, "div", .div, &.{}) });
    const b = try doc.create(.{ .element = .init(.html, "div", .div, &.{}) });
    const scopes = [_]Index{ .root, a, b };
    doc.append(.root, b);
    doc.append(b, a);
    const head = try Model.pi(&doc, "marker", Model.x);
    doc.append(a, head);
    const middle = try Model.pi(&doc, "marker", Model.x);
    doc.append(a, middle);
    doc.append(a, try Model.pi(&doc, "marker", Model.x));
    try Model.check(&doc, &markers, &scopes);
    doc.insertBefore(a, try doc.create(.{ .comment = "patch" }), head);
    try Model.check(&doc, &markers, &scopes);
    doc.remove(head);
    doc.remove(a);
    doc.append(.root, a);
    try Model.check(&doc, &markers, &scopes);
    doc.remove(middle);
    doc.remove(a);
    doc.append(b, a);
    try Model.check(&doc, &markers, &scopes);

    const start = try Model.pi(&doc, "start", Model.x);
    doc.insertBefore(b, start, a);
    const inner = try Model.pi(&doc, "start", Model.y);
    doc.append(b, inner);
    doc.append(b, try Model.pi(&doc, "end", ""));
    try Model.check(&doc, &markers, &scopes);
    const end = try Model.pi(&doc, "end", "");
    doc.append(b, end);
    try Model.check(&doc, &markers, &scopes);

    doc.remove(a);
    doc.insertBefore(.root, a, b);
    try Model.check(&doc, &markers, &scopes);
    doc.remove(a);
    doc.insertBefore(b, a, end);
    doc.append(a, try Model.pi(&doc, "end", ""));
    doc.remove(end);
    try Model.check(&doc, &markers, &scopes);
    doc.remove(a);
    doc.remove(start);
    doc.remove(inner);
    try Model.check(&doc, &markers, &scopes);
    const later = try Model.pi(&doc, "marker", Model.y);
    doc.append(b, later);
    try Model.check(&doc, &markers, &scopes);
    // Consecutive slots alone do not imply tree order.
    doc.insertBefore(b, try Model.pi(&doc, "marker", Model.y), later);
    try Model.check(&doc, &markers, &scopes);
}
