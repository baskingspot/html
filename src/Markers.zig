//! The processing instructions a `<template for>` patches. A point uses
//! the same marker twice. A range with no end runs to the last child.

const std = @import("std");
const print = std.debug.print;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const Utf8View = std.unicode.Utf8View;

const Document = @import("Document.zig");
const Index = Document.Node.Index;

const Markers = @This();

start: Index,
end: Index,

/// Find markers in tree order. A template's contents are a separate tree,
/// and earlier patches can have removed or reordered nodes.
pub fn find(doc: *const Document, scope: Index, name: []const u8) Allocator.Error!?Markers {
    var node = doc.node(scope).first_child;
    while (node != .none) : (node = next(doc, scope, node)) {
        const data = doc.node(node).data;
        if (data != .processing_instruction) continue;
        const pi = data.processing_instruction;
        const point = mem.eql(u8, pi.target, "marker");
        if (!point and !mem.eql(u8, pi.target, "start")) continue;
        if (try matches(doc.gpa, pi.data, name)) {
            return .{ .start = node, .end = if (point) node else findEnd(doc, node) };
        }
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
fn matches(gpa: Allocator, data: []const u8, name: []const u8) Allocator.Error!bool {
    var others: std.array_hash_map.String(void) = .empty;
    defer others.deinit(gpa);
    var matched = false;
    var rest = mem.trimStart(u8, data, space);
    while (rest.len != 0) {
        const key, const rhs = mem.cutScalar(u8, rest, '=') orelse return false;
        const attr = mem.trimEnd(u8, key, space);
        const quoted = mem.trimStart(u8, rhs, space);
        if (quoted.len == 0 or (quoted[0] != '"' and quoted[0] != '\'')) return false;
        const value, const after = mem.cutScalar(u8, quoted[1..], quoted[0]) orelse return false;
        if (mem.eql(u8, attr, "name")) {
            if (matched or !validValue(value, name)) return false;
            matched = true;
        } else {
            if (!validName(attr) or !validValue(value, null)) return false;
            if ((try others.getOrPut(gpa, attr)).found_existing) return false;
        }
        rest = mem.trimStart(u8, after, space);
        if (after.len != 0 and rest.len == after.len) return false;
    }
    return matched;
}

/// Both strings come from the tokenizer as UTF-8. Compare the name as we
/// decode references. Other attributes only need validation.
fn validValue(value: []const u8, name: ?[]const u8) bool {
    var chars = Utf8View.initUnchecked(value).iterator();
    var expected = Utf8View.initUnchecked(name orelse "").iterator();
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
        if (name != null and expected.nextCodepoint() != cp) return false;
    }
    return expected.nextCodepoint() == null;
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
    var chars = Utf8View.initUnchecked(name).iterator();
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
