//! The HTML parser: tree construction (§13.2.6 of the WHATWG HTML standard)
//! driving the tokenizer, from bytes to a `Document`.
//!
//! Like the tokenizer it does no I/O. Feed it bytes in any split with `feed`,
//! then call `finish`, which runs the end of the input through the tree and
//! hands back the document. Splitting the input never changes the tree.
//! After `error.OutOfMemory`, call `deinit` instead of resuming the parse.
//!
//! The parser runs no scripts, so it implements the standard as if every
//! script were inert. It leaves out what only a browser needs: custom
//! elements, declarative shadow roots, the sanitizer, and form association.

const std = @import("std");
const ArrayList = std.ArrayList;
const ascii = std.ascii;
const assert = std.debug.assert;
const EnumSet = std.EnumSet;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Document = @import("Document.zig");
const Attribute = Document.Attribute;
const Element = Document.Element;
const Namespace = Document.Namespace;
const Node = Document.Node;
const Tag = Document.Tag;
const Markers = @import("Markers.zig");
const Tokenizer = @import("Tokenizer.zig");

const Parser = @This();

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    /// Whether to parse as if scripting were enabled, as it is in browsers.
    /// It decides one thing: whether `noscript` holds raw text or markup.
    scripting: Scripting = .enabled,
    /// Maximum total input bytes, excluding fragment context. Null means unlimited.
    max_input_bytes: ?usize = null,
    /// Maximum number of elements nested in each other, at least 2, which is `html` and `body`. Null means unlimited.
    /// As in browsers, an element that would go deeper follows its parent instead.
    /// Open elements further than this from the innermost one count as closed
    /// when a tag looks for them, so deep nesting takes linear time.
    /// A `template` is one level above its contents. At the limit it keeps only their text.
    max_depth: ?usize = null,
    /// Maximum number of formatting elements such as `<b>` that the parser reopens after
    /// a block closes them, counted from the innermost table cell, caption, template or object.
    /// The oldest are dropped first. Null means unlimited: n unclosed elements
    /// before n paragraphs make n² nodes.
    max_formatting: ?usize = null,
};

pub const Scripting = enum { enabled, disabled };

/// The element whose contents a fragment is parsed as, as for `innerHTML`.
pub const Context = struct {
    namespace: Namespace,
    /// The exact local name, such as `tr` in HTML or `foreignObject` in SVG.
    name: []const u8,
    attributes: []const Attribute,

    /// The context element in `namespace` with no attributes.
    pub fn init(namespace: Namespace, name: []const u8) Context {
        return .{ .namespace = namespace, .name = name, .attributes = &.{} };
    }
};

const Mode = enum {
    initial,
    before_html,
    before_head,
    in_head,
    in_head_noscript,
    after_head,
    in_body,
    text,
    in_table,
    in_table_text,
    in_caption,
    in_column_group,
    in_table_body,
    in_row,
    in_cell,
    in_template,
    after_body,
    in_frameset,
    after_frameset,
    after_after_body,
    after_after_frameset,
};

/// What a rule asks of the dispatcher once it has handled a token.
const Next = enum { done, reprocess };

const FramesetOk = enum { ok, not_ok };
const Foster = enum { off, on };
/// Whether to drop a newline that starts the next token, after `<pre>`,
/// `<listing>`, and `<textarea>`.
const Skip = enum { none, newline };
const Run = enum { parsing, finished };
const Scope = enum { default, list_item, button, table };

/// The three classes of character tokens tree construction distinguishes.
const CharClass = enum { whitespace, null, other };

const TagToken = struct {
    /// Always `Tag.fromName(name)`: a rule that renames the token updates both.
    tag: Tag,
    name: []const u8,
    attributes: []Attribute = &.{},
    self_closing: bool = false,
};

/// A token as tree construction sees it.
const Token = union(enum) {
    doctype: Tokenizer.Doctype,
    start_tag: TagToken,
    end_tag: TagToken,
    comment: []const u8,
    processing_instruction: Tokenizer.ProcessingInstruction,
    chars: Chars,
    eof,
};

const Chars = struct { class: CharClass, data: []const u8 };

/// Where to insert a node: in `parent`, before `before`, or at the end.
const Location = struct { parent: Node.Index, before: Node.Index = .none };

/// A patch lives as long as its template is open, even when the template
/// insertion mode changes. Ordinary templates have no patch.
const TemplateMode = struct { mode: Mode, patch: ?Patch };
const Patch = struct { target: Node.Index, markers: Markers.Pair, namespace: Namespace };

/// A marker in the list of active formatting elements.
const marker: Node.Index = .none;

const Names = std.array_hash_map.String(void);

const MergedAttributes = struct {
    list: ArrayList(Attribute),
    names: Names,
};

/// A negative lookup can skip the bottom of a deep stack. Positive
/// lookups still follow the rule's own scope and namespace checks.
const Prefix = struct {
    len: usize,
    last: Node.Index,
    tags: EnumSet(Tag),
    other: Names,
    indexed: usize,
};

gpa: Allocator,
scripting: Scripting,
/// `Options.max_depth` and `max_formatting`, with the largest number for null.
max_depth: usize,
max_formatting: usize,
tokenizer: Tokenizer,
doc: Document,
mode: Mode,
original_mode: Mode,
template_modes: ArrayList(TemplateMode),
patch_markers: Markers,
/// The stack of open elements; the current node is last.
open: ArrayList(Node.Index),
prefix: Prefix,
/// The list of active formatting elements, with `marker` entries.
formatting: ArrayList(Node.Index),
head: Node.Index,
form: Node.Index,
/// The fragment case's context element, which is not in the tree.
context: Node.Index,
/// The fragment case's `html` root, whose children go in the fragment.
fragment_root: Node.Index,
frameset_ok: FramesetOk,
foster: Foster,
skip: Skip,
run: Run,
/// The current start tag's attributes, which the rules adjust in place.
attributes: ArrayList(Attribute),
/// Only these two elements can gain attributes after insertion. Keep the
/// growing lists in the document arena, like text, and expose their slices.
html_attributes: MergedAttributes,
body_attributes: MergedAttributes,
/// The pending table character tokens.
pending: ArrayList(u8),

/// A parser for a whole document.
pub fn init(gpa: Allocator, options: Options) Allocator.Error!Parser {
    return initRoot(gpa, options, .document);
}

/// A parser for a fragment in `context`, as the HTML fragment parsing
/// algorithm defines it. Copies the context's name and attributes.
/// The document's root is a fragment.
pub fn initFragment(gpa: Allocator, context: Context, options: Options) Allocator.Error!Parser {
    var p = try initRoot(gpa, options, .fragment);
    errdefer p.deinit();
    const root = try p.createElement(.html, "html", .html, &.{});
    try p.open.append(gpa, root);
    p.fragment_root = root;
    p.context = try p.createElement(context.namespace, context.name, .fromName(context.name), context.attributes);
    const ctx = p.el(p.context);
    if (ctx.namespace == .html) {
        switch (ctx.tag) {
            .title, .textarea => p.tokenizer.setState(.rcdata),
            .style, .xmp, .iframe, .noembed, .noframes => p.tokenizer.setState(.rawtext),
            .script => p.tokenizer.setState(.script_data),
            .noscript => if (options.scripting == .enabled) p.tokenizer.setState(.rawtext),
            .plaintext => p.tokenizer.setState(.plaintext),
            .template => try p.template_modes.append(gpa, .{ .mode = .in_template, .patch = null }),
            .form => p.form = p.context,
            else => {},
        }
    }
    p.resetMode();
    p.updateCdata();
    return p;
}

fn initRoot(gpa: Allocator, options: Options, root: enum { document, fragment }) Allocator.Error!Parser {
    if (options.max_depth) |limit| assert(limit >= 2);
    return .{
        .gpa = gpa,
        .scripting = options.scripting,
        .max_depth = options.max_depth orelse std.math.maxInt(usize),
        .max_formatting = options.max_formatting orelse std.math.maxInt(usize),
        .tokenizer = .init(gpa, .{ .max_input_bytes = options.max_input_bytes }),
        .doc = try .init(gpa, switch (root) {
            .document => .document,
            .fragment => .fragment,
        }),
        .mode = .initial,
        .original_mode = .initial,
        .template_modes = .empty,
        .patch_markers = .init(gpa),
        .open = .empty,
        .prefix = .{ .len = 0, .last = .none, .tags = .empty, .other = .empty, .indexed = 0 },
        .formatting = .empty,
        .head = .none,
        .form = .none,
        .context = .none,
        .fragment_root = .none,
        .frameset_ok = .ok,
        .foster = .off,
        .skip = .none,
        .run = .parsing,
        .attributes = .empty,
        .html_attributes = .{ .list = .empty, .names = .empty },
        .body_attributes = .{ .list = .empty, .names = .empty },
        .pending = .empty,
    };
}

pub fn deinit(self: *Parser) void {
    const gpa = self.gpa;
    self.tokenizer.deinit();
    if (self.run == .parsing) self.doc.deinit();
    self.template_modes.deinit(gpa);
    self.patch_markers.deinit(gpa);
    self.open.deinit(gpa);
    self.prefix.other.deinit(gpa);
    self.html_attributes.names.deinit(gpa);
    self.body_attributes.names.deinit(gpa);
    self.formatting.deinit(gpa);
    self.attributes.deinit(gpa);
    self.pending.deinit(gpa);
    self.* = undefined;
}

/// Parse more of the input. The bytes are copied, so the caller may reuse them.
/// `error.InputTooLarge` rejects the entire chunk without changing the parser.
pub fn feed(self: *Parser, bytes: []const u8) Tokenizer.FeedError!void {
    assert(self.run == .parsing);
    try self.tokenizer.feed(bytes);
    while (try self.tokenizer.next()) |token| try self.process(token);
}

/// End the input and return the document, which the caller then owns and
/// frees with `Document.deinit`. Call `deinit` on the parser as well, in
/// either order. The allocator must outlive both.
pub fn finish(self: *Parser) Allocator.Error!Document {
    assert(self.run == .parsing);
    self.tokenizer.finish();
    while (true) {
        const token = (try self.tokenizer.next()).?;
        try self.process(token);
        if (token == .eof) break;
    }
    // The end (§13.2.7): pop every open element.
    self.open.clearRetainingCapacity();
    // Insertion keeps to the limit, but the adoption agency adds levels.
    if (self.max_depth != std.math.maxInt(usize)) try self.limitDepth();
    self.run = .finished;
    return self.doc;
}

/// Leave no element more than `max_depth` levels down. The elements inside
/// one that is as deep as that follow it instead, in order. Inside a
/// template they are inert, so there they go.
fn limitDepth(self: *Parser) Allocator.Error!void {
    const doc = &self.doc;
    // Contents don't link back to their template.
    var templates: ArrayList(Node.Index) = .empty;
    defer templates.deinit(self.gpa);
    var node = doc.node(.root).first_child;
    if (node == .none) return;
    var depth: usize = 1;
    while (true) {
        const contents = if (doc.element(node)) |e| e.template_contents else .none;
        const parent = if (contents != .none) contents else node;
        if (depth == self.max_depth) {
            const after = doc.node(node).next_sibling;
            var children = doc.children(parent);
            while (children.next()) |child| {
                if (doc.element(child) == null) continue;
                doc.remove(child);
                if (contents == .none) doc.insertBefore(doc.node(node).parent, child, after);
            }
        } else if (doc.node(parent).first_child != .none) {
            if (contents != .none) try templates.append(self.gpa, node);
            node = doc.node(parent).first_child;
            depth += 1;
            continue;
        }
        while (doc.node(node).next_sibling == .none) {
            node = doc.node(node).parent;
            if (node == .root) return;
            if (doc.node(node).data == .fragment) node = templates.pop().?;
            depth -= 1;
        }
        node = doc.node(node).next_sibling;
    }
}

/// Parse a whole document. The input is borrowed only for this call.
pub fn parse(gpa: Allocator, bytes: []const u8, options: Options) Tokenizer.FeedError!Document {
    if (options.max_input_bytes) |limit| if (bytes.len > limit) return error.InputTooLarge;
    var p: Parser = try .init(gpa, options);
    defer p.deinit();
    p.tokenizer.source = bytes;
    return p.finish();
}

/// Parse a fragment in `context`. The document's root is the fragment.
/// The input and context are borrowed only for this call.
pub fn parseFragment(
    gpa: Allocator,
    bytes: []const u8,
    context: Context,
    options: Options,
) Tokenizer.FeedError!Document {
    if (options.max_input_bytes) |limit| if (bytes.len > limit) return error.InputTooLarge;
    var p: Parser = try .initFragment(gpa, context, options);
    defer p.deinit();
    p.tokenizer.source = bytes;
    return p.finish();
}

fn process(self: *Parser, token: Tokenizer.Token) Allocator.Error!void {
    const skip = self.skip;
    self.skip = .none;
    switch (token) {
        .text => |text| {
            var rest = text;
            if (skip == .newline and rest[0] == '\n') rest = rest[1..];
            while (rest.len != 0) {
                const chars = self.nextChars(rest);
                try self.dispatch(.{ .chars = chars });
                rest = rest[chars.data.len..];
            }
        },
        .start_tag => |t| try self.dispatch(.{ .start_tag = try self.startTag(t) }),
        .end_tag => |t| try self.dispatch(.{ .end_tag = .{ .tag = .fromName(t.name), .name = t.name } }),
        .doctype => |d| try self.dispatch(.{ .doctype = d }),
        .comment => |c| try self.dispatch(.{ .comment = c }),
        .processing_instruction => |pi| try self.dispatch(.{ .processing_instruction = pi }),
        .eof => try self.dispatch(.eof),
    }
    self.updateCdata();
}

/// In the body, whitespace differs from other text only in the frameset-ok
/// flag. The modes below can take a run up to the next NULL, even in foreign
/// content. Other modes can change on the first non-whitespace character.
fn nextChars(self: *const Parser, text: []const u8) Chars {
    const first = classOf(text[0]);
    const combine = switch (self.mode) {
        .in_body, .text, .in_caption, .in_cell, .in_template => true,
        .in_table, .in_table_body, .in_row, .in_table_text => true,
        else => false,
    };
    if (first != .null and combine) {
        const end = mem.findScalar(u8, text, 0) orelse text.len;
        return nonNullChars(text[0..end]);
    }
    var n: usize = 1;
    while (n < text.len and classOf(text[n]) == first) n += 1;
    return .{ .class = first, .data = text[0..n] };
}

fn nonNullChars(data: []const u8) Chars {
    assert(mem.findScalar(u8, data, 0) == null);
    for (data) |byte| {
        if (classOf(byte) != .whitespace) return .{ .class = .other, .data = data };
    }
    return .{ .class = .whitespace, .data = data };
}

fn classOf(byte: u8) CharClass {
    return switch (byte) {
        '\t', '\n', 0x0C, '\r', ' ' => .whitespace,
        0 => .null,
        else => .other,
    };
}

fn startTag(self: *Parser, t: Tokenizer.Tag) Allocator.Error!TagToken {
    self.attributes.clearRetainingCapacity();
    try self.attributes.ensureUnusedCapacity(self.gpa, t.attributes.len);
    for (t.attributes) |a| {
        self.attributes.appendAssumeCapacity(.init(a.name, a.value));
    }
    return .{
        .tag = .fromName(t.name),
        .name = t.name,
        .attributes = self.attributes.items,
        .self_closing = t.self_closing,
    };
}

/// A token the rules make up, such as the `tbody` start tag `<tr>` implies.
fn fake(tag: Tag) TagToken {
    return .{ .tag = tag, .name = @tagName(tag) };
}

/// `<![CDATA[` opens a CDATA section only in foreign content.
fn updateCdata(self: *Parser) void {
    const foreign = self.open.items.len != 0 and self.parserNamespace(self.el(self.adjustedCurrent())) != .html;
    self.tokenizer.cdata = if (foreign) .foreign else .html;
}

// The tree construction dispatcher.

fn dispatch(self: *Parser, token: Token) Allocator.Error!void {
    var tok = token;
    while (true) {
        const next = if (self.isForeign(&tok))
            try self.foreignContent(&tok)
        else
            try self.step(self.mode, &tok);
        if (next == .done) return;
    }
}

fn isForeign(self: *Parser, tok: *const Token) bool {
    if (self.open.items.len == 0 or tok.* == .eof) return false;
    const node = self.adjustedCurrent();
    const e = self.el(node);
    if (self.parserNamespace(e) == .html) return false;
    switch (tok.*) {
        .start_tag => |t| {
            if (isMathmlTextIntegrationPoint(e) and t.tag != .mglyph and t.tag != .malignmark) return false;
            if (e.namespace == .mathml and e.tag == .@"annotation-xml" and t.tag == .svg) return false;
            return !isHtmlIntegrationPoint(e);
        },
        .chars => return !isMathmlTextIntegrationPoint(e) and !isHtmlIntegrationPoint(e),
        else => return true,
    }
}

fn isMathmlTextIntegrationPoint(e: *const Element) bool {
    return e.namespace == .mathml and switch (e.tag) {
        .mi, .mo, .mn, .ms, .mtext => true,
        else => false,
    };
}

fn isHtmlIntegrationPoint(e: *const Element) bool {
    return switch (e.namespace) {
        .html => false,
        .svg => e.tag == .foreignObject or e.tag == .desc or e.tag == .title,
        .mathml => {
            if (e.tag != .@"annotation-xml") return false;
            const encoding = e.attribute("encoding") orelse return false;
            return ascii.eqlIgnoreCase(encoding, "text/html") or
                ascii.eqlIgnoreCase(encoding, "application/xhtml+xml");
        },
    };
}

fn step(self: *Parser, mode: Mode, tok: *Token) Allocator.Error!Next {
    return switch (mode) {
        .initial => self.initial(tok),
        .before_html => self.beforeHtml(tok),
        .before_head => self.beforeHead(tok),
        .in_head => self.inHead(tok),
        .in_head_noscript => self.inHeadNoscript(tok),
        .after_head => self.afterHead(tok),
        .in_body => self.inBody(tok),
        .text => self.inText(tok),
        .in_table => self.inTable(tok),
        .in_table_text => self.inTableText(tok),
        .in_caption => self.inCaption(tok),
        .in_column_group => self.inColumnGroup(tok),
        .in_table_body => self.inTableBody(tok),
        .in_row => self.inRow(tok),
        .in_cell => self.inCell(tok),
        .in_template => self.inTemplate(tok),
        .after_body => self.afterBody(tok),
        .in_frameset => self.inFrameset(tok),
        .after_frameset => self.afterFrameset(tok),
        .after_after_body => self.afterAfterBody(tok),
        .after_after_frameset => self.afterAfterFrameset(tok),
    };
}

fn isWhitespace(tok: *const Token) bool {
    return tok.* == .chars and tok.chars.class == .whitespace;
}

fn isStart(tok: *const Token, tags: []const Tag) bool {
    return tok.* == .start_tag and mem.findScalar(Tag, tags, tok.start_tag.tag) != null;
}

fn isEnd(tok: *const Token, tags: []const Tag) bool {
    return tok.* == .end_tag and mem.findScalar(Tag, tags, tok.end_tag.tag) != null;
}

/// Insert a comment or processing instruction and ignore a DOCTYPE. Only
/// the initial mode handles DOCTYPE itself. A parent of `.none` means the
/// appropriate place for inserting a node.
fn commonToken(self: *Parser, tok: *const Token, parent: Node.Index) Allocator.Error!bool {
    const data: Node.Data = switch (tok.*) {
        .comment => |text| .{ .comment = try self.doc.dupe(text) },
        .processing_instruction => |pi| .{ .processing_instruction = .{
            .target = try self.doc.dupe(pi.target),
            .data = try self.doc.dupe(pi.data),
        } },
        .doctype => return true,
        else => return false,
    };
    const place = if (parent == .none) self.appropriatePlace(.none) else self.adjust(.{ .parent = parent });
    const node = try self.doc.create(data);
    self.doc.insertBefore(place.parent, node, place.before);
    return true;
}

// The insertion modes, §13.2.6.4.

fn initial(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (tok.* == .doctype) {
        try self.insertDoctype(tok.doctype);
        self.mode = .before_html;
        return .done;
    }
    if (isWhitespace(tok) or try self.commonToken(tok, .root)) return .done;
    self.doc.mode = .quirks;
    self.mode = .before_html;
    return .reprocess;
}

fn insertDoctype(self: *Parser, d: Tokenizer.Doctype) Allocator.Error!void {
    const node = try self.doc.create(.{ .doctype = .{
        .name = try self.doc.dupe(d.name orelse ""),
        .public_id = try self.doc.dupe(d.public_id orelse ""),
        .system_id = try self.doc.dupe(d.system_id orelse ""),
    } });
    // Only the initial mode inserts a DOCTYPE, before the document element.
    self.doc.append(.root, node);
    self.doc.mode = doctypeMode(d);
}

fn doctypeMode(d: Tokenizer.Doctype) Document.Mode {
    if (d.force_quirks or d.name == null or !mem.eql(u8, d.name.?, "html")) return .quirks;
    const system = d.system_id orelse "";
    if (ascii.eqlIgnoreCase(system, "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd")) return .quirks;
    const public = d.public_id orelse return .no_quirks;
    for (quirks_public_ids) |id| {
        if (ascii.eqlIgnoreCase(public, id)) return .quirks;
    }
    for (quirks_public_prefixes) |prefix| {
        if (startsWithIgnoreCase(public, prefix)) return .quirks;
    }
    for (html401_public_prefixes) |prefix| {
        if (startsWithIgnoreCase(public, prefix)) return if (system.len == 0) .quirks else .limited_quirks;
    }
    for (limited_quirks_public_prefixes) |prefix| {
        if (startsWithIgnoreCase(public, prefix)) return .limited_quirks;
    }
    return .no_quirks;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn beforeHtml(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (isWhitespace(tok) or try self.commonToken(tok, .root)) return .done;
    if (tok.* == .end_tag and !isEnd(tok, &.{ .head, .body, .html, .br })) return .done;
    // This is the only insertion mode that adds an element to the document.
    const explicit = isStart(tok, &.{.html});
    const attributes = if (explicit) tok.start_tag.attributes else &.{};
    const html = try self.createElement(.html, "html", .html, attributes);
    _ = try self.insertElement(html, .{ .parent = .root });
    self.mode = .before_head;
    return if (explicit) .done else .reprocess;
}

fn beforeHead(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (isWhitespace(tok) or try self.commonToken(tok, .none)) return .done;
    if (isStart(tok, &.{.html})) return self.step(.in_body, tok);
    if (tok.* == .end_tag and !isEnd(tok, &.{ .head, .body, .html, .br })) return .done;
    const explicit = isStart(tok, &.{.head});
    self.head = try self.insertHtml(if (explicit) &tok.start_tag else &fake(.head));
    self.mode = .in_head;
    return if (explicit) .done else .reprocess;
}

fn inHead(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (isWhitespace(tok)) {
        try self.insertChars(tok.chars.data);
        return .done;
    }
    if (try self.commonToken(tok, .none)) return .done;
    switch (tok.*) {
        .start_tag => |*t| switch (t.tag) {
            .html => return self.step(.in_body, tok),
            .base, .basefont, .bgsound, .link, .meta => {
                _ = try self.insertHtml(t);
                _ = self.open.pop();
                return .done;
            },
            .title => return self.rawText(t, .rcdata),
            .noscript => if (self.scripting == .enabled) return self.rawText(t, .rawtext) else {
                _ = try self.insertHtml(t);
                self.mode = .in_head_noscript;
                return .done;
            },
            .noframes, .style => return self.rawText(t, .rawtext),
            .script => return self.rawText(t, .script_data),
            .template => {
                try self.startTemplate(t);
                return .done;
            },
            .head => return .done,
            else => {},
        },
        .end_tag => |t| switch (t.tag) {
            .head => {
                _ = self.open.pop();
                self.mode = .after_head;
                return .done;
            },
            .body, .html, .br => {},
            .template => {
                _ = self.endTemplate(.end_tag);
                return .done;
            },
            else => return .done,
        },
        else => {},
    }
    _ = self.open.pop();
    self.mode = .after_head;
    return .reprocess;
}

fn startTemplate(self: *Parser, t: *const TagToken) Allocator.Error!void {
    // Reserve all three entries before a patch can remove any nodes.
    try self.open.ensureUnusedCapacity(self.gpa, 1);
    try self.formatting.ensureUnusedCapacity(self.gpa, 1);
    try self.template_modes.ensureUnusedCapacity(self.gpa, 1);
    const template = try self.createElement(.html, t.name, t.tag, t.attributes);
    const place = self.appropriatePlace(.none);
    const patch = try self.prepareContentPatching(place.parent, self.el(template));
    if (patch == null) self.doc.insertBefore(place.parent, template, place.before);
    self.open.appendAssumeCapacity(template);
    self.formatting.appendAssumeCapacity(marker);
    self.frameset_ok = .not_ok;
    self.mode = if (patch != null and patch.?.namespace != .html) .in_body else .in_template;
    self.template_modes.appendAssumeCapacity(.{ .mode = self.mode, .patch = patch });
}

fn prepareContentPatching(self: *Parser, parent: Node.Index, template: *const Element) Allocator.Error!?Patch {
    const name = template.attribute("for") orelse return null;
    if (name.len == 0) return null;
    // The shadowrootmode branch precedes `for`. With declarative shadow
    // roots disabled it inserts an ordinary template.
    if (template.attribute("shadowrootmode")) |mode| {
        if (ascii.eqlIgnoreCase(mode, "open") or ascii.eqlIgnoreCase(mode, "closed")) return null;
    }

    // The document body can also patch the head. A fragment body or a
    // body detached by an earlier patch cannot.
    const stack = self.open.items;
    const scope = if (self.context == .none and stack.len > 1 and parent == stack[1] and
        self.isHtml(parent, .body) and self.doc.node(parent).parent == stack[0]) stack[0] else parent;
    const markers = try self.patch_markers.find(&self.doc, scope, name) orelse return null;
    const target = self.doc.node(markers.start).parent;
    // A hostless fragment uses the context element. The other fragments
    // hold the contents of ordinary HTML templates.
    const context = if (target == .root) self.context else target;
    var namespace: Namespace = .html;
    if (self.doc.element(context)) |e| {
        if (isMathmlTextIntegrationPoint(e) or (e.namespace == .mathml and e.tag == .@"annotation-xml")) return null;
        if (!isHtmlIntegrationPoint(e)) namespace = e.namespace;
    }
    if (markers.start != markers.end) {
        const start = self.doc.node(markers.start);
        while (start.next_sibling != markers.end) self.doc.remove(start.next_sibling);
    }
    return .{ .target = target, .markers = markers, .namespace = namespace };
}

/// Close one open template, for `</template>` or EOF. The end tag's
/// thoroughly implied end tags are a prefix of the same pops; only the
/// tree construction parse error would distinguish them.
fn endTemplate(self: *Parser, token: enum { end_tag, eof }) bool {
    if (!self.templateOnStack()) return false;
    self.popUntil(.template);
    self.clearToMarker();
    const entry = self.template_modes.pop().?;
    if (token == .end_tag) {
        if (entry.patch) |patch| {
            self.doc.remove(patch.markers.start);
            if (patch.markers.end != .none) self.doc.remove(patch.markers.end);
        }
    }
    self.resetMode();
    return true;
}

fn inHeadNoscript(self: *Parser, tok: *Token) Allocator.Error!Next {
    switch (tok.*) {
        .doctype => return .done,
        .start_tag => |t| switch (t.tag) {
            .html => return self.step(.in_body, tok),
            .basefont, .bgsound, .link, .meta, .noframes, .style => return self.step(.in_head, tok),
            .head, .noscript => return .done,
            else => {},
        },
        .end_tag => |t| switch (t.tag) {
            .noscript => {
                _ = self.open.pop();
                self.mode = .in_head;
                return .done;
            },
            .br => {},
            else => return .done,
        },
        .chars => |c| if (c.class == .whitespace) return self.step(.in_head, tok),
        .comment, .processing_instruction => return self.step(.in_head, tok),
        .eof => {},
    }
    _ = self.open.pop();
    self.mode = .in_head;
    return .reprocess;
}

fn afterHead(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (isWhitespace(tok)) {
        try self.insertChars(tok.chars.data);
        return .done;
    }
    if (try self.commonToken(tok, .none)) return .done;
    switch (tok.*) {
        .start_tag => |*t| switch (t.tag) {
            .html => return self.step(.in_body, tok),
            .body => {
                _ = try self.insertHtml(t);
                self.frameset_ok = .not_ok;
                self.mode = .in_body;
                return .done;
            },
            .frameset => {
                _ = try self.insertHtml(t);
                self.mode = .in_frameset;
                return .done;
            },
            .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => {
                try self.open.append(self.gpa, self.head);
                defer self.removeOpen(self.head);
                return self.step(.in_head, tok);
            },
            .head => return .done,
            else => {},
        },
        .end_tag => |t| switch (t.tag) {
            .template => return self.step(.in_head, tok),
            .body, .html, .br => {},
            else => return .done,
        },
        else => {},
    }
    var body = fake(.body);
    _ = try self.insertHtml(&body);
    self.frameset_ok = .ok;
    self.mode = .in_body;
    return .reprocess;
}

fn inBody(self: *Parser, tok: *Token) Allocator.Error!Next {
    switch (tok.*) {
        .chars => |c| try self.inBodyChars(c),
        .comment, .processing_instruction, .doctype => _ = try self.commonToken(tok, .none),
        .eof => if (self.parsingTemplateContents()) return self.step(.in_template, tok),
        .start_tag => return self.inBodyStartTag(tok),
        .end_tag => return self.inBodyEndTag(tok),
    }
    return .done;
}

fn inBodyChars(self: *Parser, c: Chars) Allocator.Error!void {
    if (c.class == .null) return;
    try self.reconstruct();
    try self.insertChars(c.data);
    if (c.class == .other) self.frameset_ok = .not_ok;
}

fn inBodyStartTag(self: *Parser, tok: *Token) Allocator.Error!Next {
    const t = &tok.start_tag;
    if (t.tag == .p or block_tags.contains(t.tag)) {
        self.closePInButtonScope();
        _ = try self.insertHtml(t);
        return .done;
    }
    switch (t.tag) {
        .html => if (!self.templateOnStack()) try self.mergeAttributes(self.open.items[0], t.attributes),
        .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => {
            return self.step(.in_head, tok);
        },
        .body => try self.bodyStartTag(t),
        .frameset => try self.framesetStartTag(t),
        .h1, .h2, .h3, .h4, .h5, .h6 => {
            self.closePInButtonScope();
            if (self.isHtmlIn(self.current(), headings)) _ = self.open.pop();
            _ = try self.insertHtml(t);
        },
        .pre, .listing => {
            self.closePInButtonScope();
            _ = try self.insertHtml(t);
            self.skip = .newline;
            self.frameset_ok = .not_ok;
        },
        .form => try self.formStartTag(t, .body),
        .li, .dd, .dt => try self.listItemStartTag(t),
        .plaintext => {
            self.closePInButtonScope();
            _ = try self.insertHtml(t);
            self.tokenizer.setState(.plaintext);
        },
        .button => {
            if (self.hasInScope(.button, .default)) {
                self.generateImpliedEndTags(null);
                self.popUntil(.button);
            }
            try self.reconstruct();
            _ = try self.insertHtml(t);
            self.frameset_ok = .not_ok;
        },
        .a, .nobr => try self.formattingStartTag(t),
        .b, .big, .code, .em, .font, .i, .s, .small, .strike, .strong, .tt, .u => {
            try self.formattingStartTag(t);
        },
        .applet, .marquee, .object => {
            try self.reconstruct();
            _ = try self.insertHtml(t);
            try self.formatting.append(self.gpa, marker);
            self.frameset_ok = .not_ok;
        },
        else => return self.inBodyLaterStartTag(tok),
    }
    return .done;
}

/// The "in body" start tag entries from `table` on, in the standard's order.
fn inBodyLaterStartTag(self: *Parser, tok: *Token) Allocator.Error!Next {
    const t = &tok.start_tag;
    switch (t.tag) {
        .table => {
            if (self.doc.mode != .quirks) self.closePInButtonScope();
            _ = try self.insertHtml(t);
            self.frameset_ok = .not_ok;
            self.mode = .in_table;
        },
        .area, .br, .embed, .img, .keygen, .wbr, .image => try self.voidStartTag(t),
        .input => try self.inputStartTag(t),
        .param, .source, .track => {
            _ = try self.insertHtml(t);
            _ = self.open.pop();
        },
        .hr => {
            self.closePInButtonScope();
            if (self.hasInScope(.select, .default)) self.generateImpliedEndTags(null);
            _ = try self.insertHtml(t);
            _ = self.open.pop();
            self.frameset_ok = .not_ok;
        },
        .textarea => {
            _ = try self.insertHtml(t);
            self.skip = .newline;
            self.tokenizer.setState(.rcdata);
            self.original_mode = self.mode;
            self.frameset_ok = .not_ok;
            self.mode = .text;
        },
        .xmp => {
            self.closePInButtonScope();
            try self.reconstruct();
            self.frameset_ok = .not_ok;
            return self.rawText(t, .rawtext);
        },
        .iframe => {
            self.frameset_ok = .not_ok;
            return self.rawText(t, .rawtext);
        },
        .noembed => return self.rawText(t, .rawtext),
        .noscript => if (self.scripting == .enabled) return self.rawText(t, .rawtext) else {
            try self.reconstruct();
            _ = try self.insertHtml(t);
        },
        .select, .option, .optgroup => try self.selectStartTag(t),
        .rb, .rtc, .rp, .rt => {
            if (self.hasInScope(.ruby, .default)) {
                self.generateImpliedEndTags(if (t.tag == .rp or t.tag == .rt) .rtc else null);
            }
            _ = try self.insertHtml(t);
        },
        .math, .svg => {
            try self.reconstruct();
            const namespace: Namespace = if (t.tag == .math) .mathml else .svg;
            adjustAttributes(namespace, t.attributes);
            _ = try self.insertForeign(t, namespace);
            if (t.self_closing) _ = self.open.pop();
        },
        .caption, .col, .colgroup, .frame, .head, .tbody, .td, .tfoot, .th, .thead, .tr => {},
        else => {
            try self.reconstruct();
            _ = try self.insertHtml(t);
        },
    }
    return .done;
}

fn bodyStartTag(self: *Parser, t: *const TagToken) Allocator.Error!void {
    const items = self.open.items;
    if (items.len == 1 or !self.isHtml(items[1], .body) or self.templateOnStack()) return;
    self.frameset_ok = .not_ok;
    try self.mergeAttributes(items[1], t.attributes);
}

fn framesetStartTag(self: *Parser, t: *const TagToken) Allocator.Error!void {
    const items = self.open.items;
    if (items.len == 1 or !self.isHtml(items[1], .body)) return;
    if (self.frameset_ok == .not_ok) return;
    self.doc.remove(items[1]);
    self.open.shrinkRetainingCapacity(1);
    _ = try self.insertHtml(t);
    self.mode = .in_frameset;
}

/// Add the attributes `node` lacks, for a stray `<html>` or `<body>`.
fn mergeAttributes(self: *Parser, node: Node.Index, attributes: []Attribute) Allocator.Error!void {
    if (attributes.len == 0) return;
    const e = &self.doc.nodeMut(node).data.element;
    const merged = switch (e.tag) {
        .html => &self.html_attributes,
        .body => &self.body_attributes,
        else => unreachable,
    };
    const indexed = e.attributes.len >= 32;
    if (indexed and merged.names.count() == 0) {
        for (e.attributes) |a| try merged.names.putNoClobber(self.gpa, a.name, {});
    }
    // The tokenizer already removed duplicates within this tag. Collect
    // the additions in the token's scratch before growing the element.
    var count: usize = 0;
    for (attributes) |a| {
        if (if (indexed) merged.names.contains(a.name) else e.attribute(a.name) != null) continue;
        attributes[count] = .init(try self.doc.dupe(a.name), try self.doc.dupe(a.value));
        if (indexed) try merged.names.putNoClobber(self.gpa, attributes[count].name, {});
        count += 1;
    }
    if (count == 0) return;

    const arena = self.doc.arena.allocator();
    if (merged.list.items.len == 0) try merged.list.appendSlice(arena, e.attributes);
    try merged.list.appendSlice(arena, attributes[0..count]);
    e.attributes = merged.list.items;
}

fn formStartTag(self: *Parser, t: *const TagToken, rule: enum { body, table }) Allocator.Error!void {
    const in_template = self.parsingTemplateContents();
    if (self.form != .none and !in_template) return;
    if (rule == .body) self.closePInButtonScope();
    const form = try self.insertHtml(t);
    if (!in_template) self.form = form;
    if (rule == .table) _ = self.open.pop();
}

fn listItemStartTag(self: *Parser, t: *const TagToken) Allocator.Error!void {
    self.frameset_ok = .not_ok;
    var i = self.open.items.len;
    const bottom = self.searchBottom();
    while (i > bottom) {
        i -= 1;
        const node = self.open.items[i];
        const closes = switch (t.tag) {
            .li => self.isHtml(node, .li),
            else => self.isHtml(node, .dd) or self.isHtml(node, .dt),
        };
        if (closes) {
            const tag = self.el(node).tag;
            self.generateImpliedEndTags(tag);
            self.popUntil(tag);
            break;
        }
        if (self.isSpecial(node) and !self.isHtml(node, .address) and
            !self.isHtml(node, .div) and !self.isHtml(node, .p)) break;
    }
    self.closePInButtonScope();
    _ = try self.insertHtml(t);
}

fn formattingStartTag(self: *Parser, t: *const TagToken) Allocator.Error!void {
    switch (t.tag) {
        .a => if (self.formattingAfterMarker("a")) |a| {
            if (try self.adoptionAgency("a") == .any_other_end_tag) try self.anyOtherEndTag(t);
            if (self.formattingIndex(a)) |i| _ = self.formatting.orderedRemove(i);
            self.removeOpen(a);
        },
        .nobr => {
            try self.reconstruct();
            if (self.hasInScope(.nobr, .default)) {
                // A marker can hide the open `nobr` from the algorithm, which
                // then closes it as an end tag would.
                if (try self.adoptionAgency("nobr") == .any_other_end_tag) try self.anyOtherEndTag(t);
            }
        },
        else => {},
    }
    try self.reconstruct();
    const node = try self.insertHtml(t);
    try self.pushFormatting(node);
}

fn voidStartTag(self: *Parser, t: *TagToken) Allocator.Error!void {
    if (t.tag == .image) {
        t.tag = .img;
        t.name = "img";
    }
    try self.reconstruct();
    _ = try self.insertHtml(t);
    _ = self.open.pop();
    self.frameset_ok = .not_ok;
}

fn inputStartTag(self: *Parser, t: *const TagToken) Allocator.Error!void {
    if (self.contextIs(.select)) return;
    if (self.hasInScope(.select, .default)) self.popUntil(.select);
    try self.reconstruct();
    _ = try self.insertHtml(t);
    _ = self.open.pop();
    if (!isHiddenInput(t)) self.frameset_ok = .not_ok;
}

fn isHiddenInput(t: *const TagToken) bool {
    for (t.attributes) |a| {
        if (mem.eql(u8, a.name, "type")) return ascii.eqlIgnoreCase(a.value, "hidden");
    }
    return false;
}

fn selectStartTag(self: *Parser, t: *const TagToken) Allocator.Error!void {
    const in_select = self.hasInScope(.select, .default);
    switch (t.tag) {
        .select => {
            if (self.contextIs(.select)) return;
            if (in_select) return self.popUntil(.select);
            try self.reconstruct();
            _ = try self.insertHtml(t);
            self.frameset_ok = .not_ok;
            return;
        },
        .option => if (in_select) {
            self.generateImpliedEndTags(.optgroup);
        } else if (self.isHtml(self.current(), .option)) {
            _ = self.open.pop();
        },
        else => if (in_select) {
            self.generateImpliedEndTags(null);
        } else if (self.isHtml(self.current(), .option)) {
            _ = self.open.pop();
        },
    }
    try self.reconstruct();
    _ = try self.insertHtml(t);
}

fn inBodyEndTag(self: *Parser, tok: *Token) Allocator.Error!Next {
    const t = &tok.end_tag;
    if (block_end_tags.contains(t.tag)) {
        if (!self.hasInScope(t.tag, .default)) return .done;
        self.generateImpliedEndTags(null);
        self.popUntil(t.tag);
        return .done;
    }
    switch (t.tag) {
        .template => return self.step(.in_head, tok),
        .body, .html => {
            if (!self.hasInScope(.body, .default)) return .done;
            self.mode = .after_body;
            if (t.tag == .html) return .reprocess;
        },
        .form => self.formEndTag(),
        .p => {
            if (!self.hasInScope(.p, .button)) {
                var p = fake(.p);
                _ = try self.insertHtml(&p);
            }
            self.closeP();
        },
        .li, .dd, .dt => {
            if (!self.hasInScope(t.tag, if (t.tag == .li) .list_item else .default)) return .done;
            self.generateImpliedEndTags(t.tag);
            self.popUntil(t.tag);
        },
        .h1, .h2, .h3, .h4, .h5, .h6 => {
            if (!self.hasAnyInScope(headings)) return .done;
            self.generateImpliedEndTags(null);
            while (!self.isHtmlIn(self.open.pop().?, headings)) {}
        },
        .a, .b, .big, .code, .em, .font, .i, .nobr, .s, .small, .strike, .strong, .tt, .u => {
            if (try self.adoptionAgency(t.name) == .any_other_end_tag) try self.anyOtherEndTag(t);
        },
        .applet, .marquee, .object => {
            if (!self.hasInScope(t.tag, .default)) return .done;
            self.generateImpliedEndTags(null);
            self.popUntil(t.tag);
            self.clearToMarker();
        },
        .br => {
            var br = fake(.br);
            try self.voidStartTag(&br);
        },
        else => try self.anyOtherEndTag(t),
    }
    return .done;
}

fn formEndTag(self: *Parser) void {
    if (!self.parsingTemplateContents()) {
        const node = self.form;
        self.form = .none;
        if (node == .none or !self.hasNodeInScope(node)) return;
        self.generateImpliedEndTags(null);
        self.removeOpen(node);
    } else {
        if (!self.hasInScope(.form, .default)) return;
        self.generateImpliedEndTags(null);
        self.popUntil(.form);
    }
}

fn anyOtherEndTag(self: *Parser, t: *const TagToken) Allocator.Error!void {
    var i = self.open.items.len;
    const bottom = self.searchBottom();
    while (i > bottom) {
        i -= 1;
        const node = self.open.items[i];
        const e = self.el(node);
        if (e.namespace == .html and mem.eql(u8, e.name, t.name)) {
            self.generateImpliedEndTags(t.tag);
            self.open.shrinkRetainingCapacity(i);
            return;
        }
        if (self.isSpecial(node)) return;
        if (self.checkPrefix(i)) {
            if (!self.prefix.tags.contains(t.tag)) return;
            if (t.tag == .other and !try self.prefixHasName(t.name)) return;
        }
    }
}

const Adoption = enum { done, any_other_end_tag };

/// The adoption agency algorithm, for an end tag named `subject`.
fn adoptionAgency(self: *Parser, subject: []const u8) Allocator.Error!Adoption {
    const current_node = self.current();
    if (self.isHtmlNamed(current_node, subject) and self.formattingIndex(current_node) == null) {
        _ = self.open.pop();
        return .done;
    }
    for (0..8) |_| {
        const formatting_element = self.formattingAfterMarker(subject) orelse return .any_other_end_tag;
        const fe_open = self.openIndex(formatting_element) orelse {
            _ = self.formatting.orderedRemove(self.formattingIndex(formatting_element).?);
            return .done;
        };
        if (!self.hasNodeInScope(formatting_element)) return .done;
        const furthest_open = for (self.open.items[fe_open + 1 ..], fe_open + 1..) |node, i| {
            if (self.isSpecial(node)) break i;
        } else {
            self.open.shrinkRetainingCapacity(fe_open);
            _ = self.formatting.orderedRemove(self.formattingIndex(formatting_element).?);
            return .done;
        };
        try self.adoptOnce(formatting_element, fe_open, furthest_open);
    }
    return .done;
}

/// One pass of the adoption agency's outer loop, from the furthest block on.
fn adoptOnce(self: *Parser, formatting_element: Node.Index, fe_open: usize, furthest_open: usize) Allocator.Error!void {
    self.prefix.last = .none;
    const furthest_block = self.open.items[furthest_open];
    const common_ancestor = self.open.items[fe_open - 1];
    // Removing earlier entries can shift the bookmark but never removes
    // the first clone, which the backward walk has already passed.
    var bookmark_after: Node.Index = .none;
    var last_node = furthest_block;
    var node_open = furthest_open;
    var inner: u32 = 0;
    while (true) {
        inner += 1;
        node_open -= 1;
        var node = self.open.items[node_open];
        if (node == formatting_element) break;
        var fi = self.formattingIndex(node);
        if (inner > 3 and fi != null) {
            _ = self.formatting.orderedRemove(fi.?);
            fi = null;
        }
        const i = fi orelse {
            _ = self.open.orderedRemove(node_open);
            continue;
        };
        node = try self.cloneElement(node);
        self.formatting.items[i] = node;
        self.open.items[node_open] = node;
        if (bookmark_after == .none) bookmark_after = node;
        self.doc.remove(last_node);
        self.doc.append(node, last_node);
        last_node = node;
    }
    const place = self.appropriatePlace(common_ancestor);
    self.doc.remove(last_node);
    if (!self.doc.isInclusiveAncestor(last_node, place.parent)) {
        self.doc.insertBefore(place.parent, last_node, place.before);
    }
    const new_element = try self.cloneElement(formatting_element);
    const fe_index = self.formattingIndex(formatting_element).?;
    _ = self.formatting.orderedRemove(fe_index);
    const bookmark = if (bookmark_after == .none) fe_index else self.formattingIndex(bookmark_after).? + 1;
    self.formatting.insertAssumeCapacity(bookmark, new_element);
    _ = self.open.orderedRemove(fe_open);
    self.open.insertAssumeCapacity(self.openIndex(furthest_block).? + 1, new_element);
    while (self.doc.node(furthest_block).first_child != .none) {
        const child = self.doc.node(furthest_block).first_child;
        self.doc.remove(child);
        self.doc.append(new_element, child);
    }
    self.doc.append(furthest_block, new_element);
}

fn inText(self: *Parser, tok: *Token) Allocator.Error!Next {
    switch (tok.*) {
        .chars => |c| try self.insertChars(c.data),
        .eof => {
            _ = self.open.pop();
            self.mode = self.original_mode;
            return .reprocess;
        },
        .end_tag => {
            _ = self.open.pop();
            self.mode = self.original_mode;
        },
        else => {},
    }
    return .done;
}

fn inTable(self: *Parser, tok: *Token) Allocator.Error!Next {
    switch (tok.*) {
        .chars => if (self.isHtmlIn(self.current(), table_text_targets)) {
            self.pending.clearRetainingCapacity();
            self.original_mode = self.mode;
            self.mode = .in_table_text;
            return .reprocess;
        },
        .comment, .processing_instruction, .doctype => {
            _ = try self.commonToken(tok, .none);
            return .done;
        },
        .start_tag => |*t| if (try self.inTableStartTag(tok, t)) |next| return next,
        .end_tag => |t| switch (t.tag) {
            .table => {
                if (self.hasInScope(.table, .table)) {
                    self.popUntil(.table);
                    self.resetMode();
                }
                return .done;
            },
            .body, .caption, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr => return .done,
            .template => return self.step(.in_head, tok),
            else => {},
        },
        .eof => return self.step(.in_body, tok),
    }
    self.foster = .on;
    defer self.foster = .off;
    return self.step(.in_body, tok);
}

/// The start tags "in table" handles itself, or null for "anything else".
fn inTableStartTag(self: *Parser, tok: *Token, t: *TagToken) Allocator.Error!?Next {
    switch (t.tag) {
        .caption, .colgroup, .tbody, .tfoot, .thead => {
            self.clearStackBackTo(table_context);
            if (t.tag == .caption) try self.formatting.append(self.gpa, marker);
            _ = try self.insertHtml(t);
            self.mode = switch (t.tag) {
                .caption => .in_caption,
                .colgroup => .in_column_group,
                else => .in_table_body,
            };
            return .done;
        },
        .col, .td, .th, .tr => {
            self.clearStackBackTo(table_context);
            var implied = fake(if (t.tag == .col) .colgroup else .tbody);
            _ = try self.insertHtml(&implied);
            self.mode = if (t.tag == .col) .in_column_group else .in_table_body;
            return .reprocess;
        },
        .table => {
            if (!self.hasInScope(.table, .table)) return .done;
            self.popUntil(.table);
            self.resetMode();
            return .reprocess;
        },
        .style, .script, .template => return try self.step(.in_head, tok),
        .input => {
            if (!isHiddenInput(t)) return null;
            _ = try self.insertHtml(t);
            _ = self.open.pop();
            return .done;
        },
        .form => {
            try self.formStartTag(t, .table);
            return .done;
        },
        else => return null,
    }
}

fn inTableText(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (tok.* == .chars) {
        const c = tok.chars;
        if (c.class != .null) try self.pending.appendSlice(self.gpa, c.data);
        return .done;
    }
    const pending = nonNullChars(self.pending.items);
    if (pending.class == .whitespace) {
        try self.insertChars(pending.data);
    } else {
        self.foster = .on;
        defer self.foster = .off;
        try self.inBodyChars(pending);
    }
    self.mode = self.original_mode;
    return .reprocess;
}

fn inCaption(self: *Parser, tok: *Token) Allocator.Error!Next {
    const closes = isEnd(tok, &.{ .caption, .table }) or
        isStart(tok, &.{ .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr });
    if (closes) {
        if (!self.hasInScope(.caption, .table)) return .done;
        self.generateImpliedEndTags(null);
        self.popUntil(.caption);
        self.clearToMarker();
        self.mode = .in_table;
        return if (isEnd(tok, &.{.caption})) .done else .reprocess;
    }
    if (isEnd(tok, &.{ .body, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr })) return .done;
    return self.step(.in_body, tok);
}

fn inColumnGroup(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (isWhitespace(tok)) {
        try self.insertChars(tok.chars.data);
        return .done;
    }
    if (try self.commonToken(tok, .none)) return .done;
    switch (tok.*) {
        .start_tag => |*t| switch (t.tag) {
            .html => return self.step(.in_body, tok),
            .col => {
                _ = try self.insertHtml(t);
                _ = self.open.pop();
                return .done;
            },
            .template => return self.step(.in_head, tok),
            else => {},
        },
        .end_tag => |t| switch (t.tag) {
            .colgroup => {
                if (!self.isHtml(self.current(), .colgroup)) return .done;
                _ = self.open.pop();
                self.mode = .in_table;
                return .done;
            },
            .col => return .done,
            .template => return self.step(.in_head, tok),
            else => {},
        },
        .eof => return self.step(.in_body, tok),
        else => {},
    }
    if (!self.isHtml(self.current(), .colgroup)) return .done;
    _ = self.open.pop();
    self.mode = .in_table;
    return .reprocess;
}

fn inTableBody(self: *Parser, tok: *Token) Allocator.Error!Next {
    switch (tok.*) {
        .start_tag => |*t| switch (t.tag) {
            .tr, .th, .td => {
                self.clearStackBackTo(table_body_context);
                if (t.tag == .tr) {
                    _ = try self.insertHtml(t);
                } else {
                    var tr = fake(.tr);
                    _ = try self.insertHtml(&tr);
                }
                self.mode = .in_row;
                return if (t.tag == .tr) .done else .reprocess;
            },
            .caption, .col, .colgroup, .tbody, .tfoot, .thead => return self.leaveTableBody(),
            else => {},
        },
        .end_tag => |t| switch (t.tag) {
            .tbody, .tfoot, .thead => {
                if (!self.hasInScope(t.tag, .table)) return .done;
                self.clearStackBackTo(table_body_context);
                _ = self.open.pop();
                self.mode = .in_table;
                return .done;
            },
            .table => return self.leaveTableBody(),
            .body, .caption, .col, .colgroup, .html, .td, .th, .tr => return .done,
            else => {},
        },
        else => {},
    }
    return self.step(.in_table, tok);
}

fn leaveTableBody(self: *Parser) Next {
    if (!self.hasInScope(.tbody, .table) and !self.hasInScope(.thead, .table) and
        !self.hasInScope(.tfoot, .table)) return .done;
    self.clearStackBackTo(table_body_context);
    _ = self.open.pop();
    self.mode = .in_table;
    return .reprocess;
}

fn inRow(self: *Parser, tok: *Token) Allocator.Error!Next {
    switch (tok.*) {
        .start_tag => |*t| switch (t.tag) {
            .th, .td => {
                self.clearStackBackTo(table_row_context);
                _ = try self.insertHtml(t);
                self.mode = .in_cell;
                try self.formatting.append(self.gpa, marker);
                return .done;
            },
            .caption, .col, .colgroup, .tbody, .tfoot, .thead, .tr => return self.leaveRow(.reprocess),
            else => {},
        },
        .end_tag => |t| switch (t.tag) {
            .tr => return self.leaveRow(.done),
            .table => return self.leaveRow(.reprocess),
            .tbody, .tfoot, .thead => {
                if (!self.hasInScope(t.tag, .table)) return .done;
                return self.leaveRow(.reprocess);
            },
            .body, .caption, .col, .colgroup, .html, .td, .th => return .done,
            else => {},
        },
        else => {},
    }
    return self.step(.in_table, tok);
}

fn leaveRow(self: *Parser, next: Next) Next {
    if (!self.hasInScope(.tr, .table)) return .done;
    self.clearStackBackTo(table_row_context);
    _ = self.open.pop();
    self.mode = .in_table_body;
    return next;
}

fn inCell(self: *Parser, tok: *Token) Allocator.Error!Next {
    switch (tok.*) {
        .end_tag => |t| switch (t.tag) {
            .td, .th => {
                if (!self.hasInScope(t.tag, .table)) return .done;
                self.generateImpliedEndTags(null);
                self.popUntil(t.tag);
                self.clearToMarker();
                self.mode = .in_row;
                return .done;
            },
            .body, .caption, .col, .colgroup, .html => return .done,
            .table, .tbody, .tfoot, .thead, .tr => {
                if (!self.hasInScope(t.tag, .table)) return .done;
                self.closeCell();
                return .reprocess;
            },
            else => {},
        },
        .start_tag => |t| switch (t.tag) {
            .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr => {
                // The cell can be further away than a search goes.
                assert(self.searchBottom() > 0 or self.hasInScope(.td, .table) or self.hasInScope(.th, .table));
                self.closeCell();
                return .reprocess;
            },
            else => {},
        },
        else => {},
    }
    return self.step(.in_body, tok);
}

fn closeCell(self: *Parser) void {
    self.generateImpliedEndTags(null);
    while (true) {
        const node = self.open.pop().?;
        if (self.isHtml(node, .td) or self.isHtml(node, .th)) break;
    }
    self.clearToMarker();
    self.mode = .in_row;
}

fn inTemplate(self: *Parser, tok: *Token) Allocator.Error!Next {
    const mode: Mode = switch (tok.*) {
        .chars, .comment, .processing_instruction, .doctype => return self.step(.in_body, tok),
        .start_tag => |t| switch (t.tag) {
            .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => {
                return self.step(.in_head, tok);
            },
            .caption, .colgroup, .tbody, .tfoot, .thead => .in_table,
            .col => .in_column_group,
            .tr => .in_table_body,
            .td, .th => .in_row,
            else => .in_body,
        },
        .end_tag => |t| return if (t.tag == .template) self.step(.in_head, tok) else .done,
        .eof => return if (self.endTemplate(.eof)) .reprocess else .done,
    };
    self.template_modes.items[self.template_modes.items.len - 1].mode = mode;
    self.mode = mode;
    return .reprocess;
}

fn afterBody(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (tok.* == .eof or try self.commonToken(tok, self.open.items[0])) return .done;
    if (isWhitespace(tok) or isStart(tok, &.{.html})) return self.step(.in_body, tok);
    if (isEnd(tok, &.{.html})) {
        if (self.context == .none) self.mode = .after_after_body;
        return .done;
    }
    self.mode = .in_body;
    return .reprocess;
}

fn inFrameset(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (isWhitespace(tok)) {
        try self.insertChars(tok.chars.data);
        return .done;
    }
    if (try self.commonToken(tok, .none)) return .done;
    switch (tok.*) {
        .start_tag => |*t| switch (t.tag) {
            .html => return self.step(.in_body, tok),
            .frameset => _ = try self.insertHtml(t),
            .frame => {
                _ = try self.insertHtml(t);
                _ = self.open.pop();
            },
            .noframes => return self.step(.in_head, tok),
            else => {},
        },
        .end_tag => |t| if (t.tag == .frameset and self.open.items.len > 1) {
            _ = self.open.pop();
            if (self.context == .none and !self.isHtml(self.current(), .frameset)) {
                self.mode = .after_frameset;
            }
        },
        else => {},
    }
    return .done;
}

fn afterFrameset(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (isWhitespace(tok)) {
        try self.insertChars(tok.chars.data);
        return .done;
    }
    if (try self.commonToken(tok, .none)) return .done;
    if (isStart(tok, &.{.html})) return self.step(.in_body, tok);
    if (isStart(tok, &.{.noframes})) return self.step(.in_head, tok);
    if (isEnd(tok, &.{.html})) self.mode = .after_after_frameset;
    return .done;
}

fn afterAfterBody(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (tok.* == .eof or try self.commonToken(tok, .root)) return .done;
    if (isWhitespace(tok) or isStart(tok, &.{.html})) return self.step(.in_body, tok);
    self.mode = .in_body;
    return .reprocess;
}

fn afterAfterFrameset(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (try self.commonToken(tok, .root)) return .done;
    if (isWhitespace(tok) or isStart(tok, &.{.html})) return self.step(.in_body, tok);
    if (isStart(tok, &.{.noframes})) return self.step(.in_head, tok);
    return .done;
}

// The rules for parsing tokens in foreign content, §13.2.6.5.

fn foreignContent(self: *Parser, tok: *Token) Allocator.Error!Next {
    switch (tok.*) {
        .chars => |c| switch (c.class) {
            .null => for (c.data) |_| try self.insertChars("\u{FFFD}"),
            .whitespace => try self.insertChars(c.data),
            .other => {
                try self.insertChars(c.data);
                self.frameset_ok = .not_ok;
            },
        },
        .comment, .processing_instruction, .doctype => _ = try self.commonToken(tok, .none),
        .start_tag => |*t| {
            if (breaksOut(t)) return self.breakOut(tok);
            try self.foreignStartTag(t);
        },
        .end_tag => |*t| {
            if (t.tag == .br or t.tag == .p) return self.breakOut(tok);
            const node = self.current();
            const e = self.el(node);
            if (t.tag == .script and e.namespace == .svg and e.tag == .script) {
                _ = self.open.pop();
                return .done;
            }
            return self.foreignEndTag(tok);
        },
        .eof => unreachable,
    }
    return .done;
}

fn breaksOut(t: *const TagToken) bool {
    if (t.tag == .font) {
        for (t.attributes) |a| {
            if (mem.eql(u8, a.name, "color") or mem.eql(u8, a.name, "face") or
                mem.eql(u8, a.name, "size")) return true;
        }
        return false;
    }
    return breakout_tags.contains(t.tag);
}

/// An HTML tag cannot break out of a foreign patch. Find the target
/// before popping anything, since in that case we ignore the token.
fn breakOut(self: *Parser, tok: *Token) Allocator.Error!Next {
    var i = self.open.items.len;
    while (true) {
        i -= 1;
        const e = self.el(self.open.items[i]);
        if (e.namespace == .html) {
            if (self.parserNamespace(e) != .html) return .done;
            break;
        }
        if (isMathmlTextIntegrationPoint(e) or isHtmlIntegrationPoint(e)) break;
    }
    self.open.shrinkRetainingCapacity(i + 1);
    return self.step(self.mode, tok);
}

fn foreignStartTag(self: *Parser, t: *TagToken) Allocator.Error!void {
    const namespace = self.parserNamespace(self.el(self.adjustedCurrent()));
    if (namespace == .svg) {
        if (svg_tag_names.get(t.name)) |name| {
            t.name = name;
            t.tag = .fromName(name);
        }
    }
    adjustAttributes(namespace, t.attributes);
    _ = try self.insertForeign(t, namespace);
    if (t.self_closing) _ = self.open.pop();
}

fn foreignEndTag(self: *Parser, tok: *Token) Allocator.Error!Next {
    if (self.open.items.len == 1) return .done; // Fragment case.
    const name = tok.end_tag.name;
    var i = self.open.items.len;
    const bottom = self.searchBottom();
    while (i > bottom) {
        i -= 1;
        const e = self.el(self.open.items[i]);
        if (e.namespace == .html) {
            if (e.tag != .template) return self.step(self.mode, tok);
            if (tok.end_tag.tag == .template) return self.step(.in_head, tok);
            return .done;
        }
        if (e.name.len == name.len and ascii.eqlIgnoreCase(e.name, name)) {
            self.open.shrinkRetainingCapacity(i);
            return .done;
        }
    }
    return .done;
}

/// Adjust MathML or SVG attributes, then foreign attributes, for a token.
fn adjustAttributes(namespace: Namespace, attributes: []Attribute) void {
    for (attributes) |*a| {
        switch (namespace) {
            .mathml => if (mem.eql(u8, a.name, "definitionurl")) {
                a.name = "definitionURL";
            },
            .svg => if (svg_attribute_names.get(a.name)) |name| {
                a.name = name;
            },
            .html => unreachable,
        }
        if (foreign_attributes.get(a.name)) |foreign| {
            a.namespace = foreign.namespace;
            a.name = foreign.name;
        }
    }
}

// Creating and inserting nodes, §13.2.6.1.

fn current(self: *const Parser) Node.Index {
    return self.open.items[self.open.items.len - 1];
}

fn adjustedCurrent(self: *const Parser) Node.Index {
    if (self.context != .none and self.open.items.len == 1) return self.context;
    return self.current();
}

/// For the adjusted current node or the first HTML element encountered
/// walking back up the stack, a template is always the innermost one.
fn parserNamespace(self: *const Parser, e: *const Element) Namespace {
    if (e.namespace == .html and e.tag == .template) {
        if (self.template_modes.getLast().patch) |patch| return patch.namespace;
    }
    return e.namespace;
}

fn el(self: *const Parser, node: Node.Index) *const Element {
    return self.doc.element(node).?;
}

fn isHtml(self: *const Parser, node: Node.Index, tag: Tag) bool {
    const e = self.el(node);
    return e.namespace == .html and e.tag == tag;
}

fn isHtmlIn(self: *const Parser, node: Node.Index, tags: EnumSet(Tag)) bool {
    const e = self.el(node);
    return e.namespace == .html and tags.contains(e.tag);
}

fn isHtmlNamed(self: *const Parser, node: Node.Index, name: []const u8) bool {
    const e = self.el(node);
    return e.namespace == .html and mem.eql(u8, e.name, name);
}

fn contextIs(self: *const Parser, tag: Tag) bool {
    return self.context != .none and self.isHtml(self.context, tag);
}

fn isSpecial(self: *const Parser, node: Node.Index) bool {
    const e = self.el(node);
    return switch (e.namespace) {
        .html => special_html.contains(e.tag),
        .mathml => isMathmlTextIntegrationPoint(e) or e.tag == .@"annotation-xml",
        .svg => e.tag == .foreignObject or e.tag == .desc or e.tag == .title,
    };
}

/// Each open HTML template has one mode. A template fragment context
/// has a mode too, but is not on the stack of open elements.
fn templateOnStack(self: *const Parser) bool {
    return self.template_modes.items.len > @intFromBool(self.contextIs(.template));
}

fn parsingTemplateContents(self: *const Parser) bool {
    return self.template_modes.items.len != 0;
}

/// The appropriate place for inserting a node, adjusted for the fragment
/// case's root. `target` overrides the current node unless it is `.none`.
fn appropriatePlace(self: *const Parser, target: Node.Index) Location {
    var place: Location = .{ .parent = if (target != .none) target else self.current() };
    if (self.foster == .on and self.isHtmlIn(place.parent, foster_targets)) {
        var i = self.open.items.len;
        const bottom = self.searchBottom();
        const last = while (i > bottom) {
            i -= 1;
            const node = self.open.items[i];
            if (self.isHtml(node, .template) or self.isHtml(node, .table)) break node;
        } else return self.adjust(.{ .parent = self.open.items[0] });
        if (self.isHtml(last, .template)) {
            place.parent = last;
        } else if (self.doc.node(last).parent != .none) {
            place = .{ .parent = self.doc.node(last).parent, .before = last };
        } else {
            place.parent = self.open.items[i - 1];
        }
    }
    if (self.isElement(place.parent) and self.isHtml(place.parent, .template)) {
        if (self.template_modes.getLast().patch) |patch| {
            // A nested patch may have removed the end marker.
            const end = patch.markers.end;
            const before = if (end != .none and self.doc.node(end).parent == patch.target) end else .none;
            return .{ .parent = patch.target, .before = before };
        }
        return .{ .parent = self.el(place.parent).template_contents };
    }
    return self.adjust(place);
}

fn isElement(self: *const Parser, node: Node.Index) bool {
    return self.doc.node(node).data == .element;
}

/// The fragment case's root `html` element stands in for the fragment.
fn adjust(self: *const Parser, place: Location) Location {
    if (place.parent == self.fragment_root and place.parent != .none) {
        return .{ .parent = .root, .before = place.before };
    }
    return place;
}

/// `tag` is `Tag.fromName(name)`, which the caller has already looked up.
fn createElement(
    self: *Parser,
    namespace: Namespace,
    name: []const u8,
    tag: Tag,
    attributes: []const Attribute,
) Allocator.Error!Node.Index {
    assert(tag == Tag.fromName(name));
    const arena = self.doc.arena.allocator();
    const copies = try arena.alloc(Attribute, attributes.len);
    // All of the attributes' strings in one allocation, since an arena call
    // costs more than copying a typical attribute.
    var len: usize = 0;
    for (attributes) |a| len += a.name.len + a.value.len;
    var bytes = try arena.alloc(u8, len);
    for (attributes, copies) |a, *copy| {
        @memcpy(bytes[0..a.name.len], a.name);
        @memcpy(bytes[a.name.len..][0..a.value.len], a.value);
        copy.* = .{
            .namespace = a.namespace,
            .name = bytes[0..a.name.len],
            .value = bytes[a.name.len..][0..a.value.len],
        };
        bytes = bytes[a.name.len + a.value.len ..];
    }
    var element: Element = .init(
        namespace,
        if (tag == .other) try self.doc.dupe(name) else @tagName(tag),
        tag,
        copies,
    );
    if (namespace == .html and tag == .template) element.template_contents = try self.doc.create(.fragment);
    return self.doc.create(.{ .element = element });
}

/// Only formatting elements are cloned. They never gain attributes after
/// insertion, so the clone can share the original's attribute slice.
fn cloneElement(self: *Parser, node: Node.Index) Allocator.Error!Node.Index {
    const e = self.el(node).*;
    assert(e.template_contents == .none);
    return self.doc.create(.{ .element = e });
}

fn insertElement(self: *Parser, element: Node.Index, place: Location) Allocator.Error!Node.Index {
    var parent = place.parent;
    // The fragment's root is open but not in the tree.
    const depth = self.open.items.len - @intFromBool(self.fragment_root != .none);
    if (depth >= self.max_depth and parent == self.current()) {
        const outer = self.doc.node(parent).parent;
        if (outer != .none) parent = outer;
    }
    try self.open.append(self.gpa, element);
    self.doc.insertBefore(parent, element, place.before);
    return element;
}

fn insertForeign(self: *Parser, t: *const TagToken, namespace: Namespace) Allocator.Error!Node.Index {
    const element = try self.createElement(namespace, t.name, t.tag, t.attributes);
    return self.insertElement(element, self.appropriatePlace(.none));
}

fn insertHtml(self: *Parser, t: *const TagToken) Allocator.Error!Node.Index {
    return self.insertForeign(t, .html);
}

fn insertChars(self: *Parser, data: []const u8) Allocator.Error!void {
    if (data.len == 0) return;
    const place = self.appropriatePlace(.none);
    if (self.doc.node(place.parent).data == .document) return;
    const prev = if (place.before == .none)
        self.doc.node(place.parent).last_child
    else
        self.doc.node(place.before).prev_sibling;
    const arena = self.doc.arena.allocator();
    if (prev != .none) {
        switch (self.doc.nodeMut(prev).data) {
            .text => |*t| return t.appendSlice(arena, data),
            else => {},
        }
    }
    // Exactly as long as the text: most text nodes never grow, and
    // `appendSlice` on an empty list would reserve half again plus a cache
    // line for each one.
    var t: ArrayList(u8) = try .initCapacity(arena, data.len);
    t.appendSliceAssumeCapacity(data);
    const node = try self.doc.create(.{ .text = t });
    self.doc.insertBefore(place.parent, node, place.before);
}

/// The generic raw text and RCDATA element parsing algorithms, and the
/// same steps for `script`.
fn rawText(self: *Parser, t: *const TagToken, state: Tokenizer.TextState) Allocator.Error!Next {
    _ = try self.insertHtml(t);
    self.tokenizer.setState(state);
    self.original_mode = self.mode;
    self.mode = .text;
    return .done;
}

// The stack of open elements, §13.2.4.2.

/// For each 32 nodes searched from the top, index at most 32 from the
/// bottom. A short search must never rebuild a deep stack. The two walks
/// can overlap: a miss in the prefix still rules out the unsearched part.
fn checkPrefix(self: *Parser, remaining: usize) bool {
    const stack = self.open.items;
    if (remaining < 32 or (stack.len - remaining) % 32 != 0) return false;
    const p = &self.prefix;
    // Pushes use fresh nodes except the temporary head. removeOpen and
    // adoptOnce invalidate middle edits; a pop past the checkpoint followed
    // by regrowth cannot restore the same node at the same position.
    if (p.len > stack.len or (p.len != 0 and stack[p.len - 1] != p.last)) {
        p.tags = .empty;
        p.other.clearAndFree(self.gpa);
        p.indexed = 0;
        p.len = 0;
    }
    if (p.len >= remaining) return true;
    const len = @min(remaining, p.len + 32);
    for (stack[p.len..len]) |node| {
        const e = self.el(node);
        if (e.namespace == .html) p.tags.insert(e.tag);
    }
    p.len = len;
    p.last = stack[len - 1];
    return len == remaining;
}

/// Only unknown names share a tag. Their strings live in the document.
fn prefixHasName(self: *Parser, name: []const u8) Allocator.Error!bool {
    const p = &self.prefix;
    for (self.open.items[p.indexed..p.len]) |node| {
        const e = self.el(node);
        if (e.namespace == .html and e.tag == .other) try p.other.put(self.gpa, e.name, {});
    }
    p.indexed = p.len;
    return p.other.contains(name);
}

/// Where a search of the stack from the top ends. Only what looks for an
/// element stops here: what pops down to one already knows it is there.
fn searchBottom(self: *const Parser) usize {
    return self.open.items.len -| self.max_depth;
}

fn openIndex(self: *const Parser, node: Node.Index) ?usize {
    const bottom = self.searchBottom();
    return bottom + (mem.findScalarLast(Node.Index, self.open.items[bottom..], node) orelse return null);
}

fn removeOpen(self: *Parser, node: Node.Index) void {
    self.prefix.last = .none;
    if (self.openIndex(node)) |i| _ = self.open.orderedRemove(i);
}

/// Pop elements until an HTML element with this tag has been popped.
fn popUntil(self: *Parser, tag: Tag) void {
    while (!self.isHtml(self.open.pop().?, tag)) {}
}

fn clearStackBackTo(self: *Parser, tags: EnumSet(Tag)) void {
    while (!self.isHtmlIn(self.current(), tags)) _ = self.open.pop();
}

/// Generate implied end tags, except for elements with tag `except`.
fn generateImpliedEndTags(self: *Parser, except: ?Tag) void {
    while (true) {
        const e = self.el(self.current());
        if (e.namespace != .html or !implied_end_tags.contains(e.tag)) return;
        if (except) |tag| if (e.tag == tag) return;
        _ = self.open.pop();
    }
}

fn closeP(self: *Parser) void {
    self.generateImpliedEndTags(.p);
    self.popUntil(.p);
}

fn closePInButtonScope(self: *Parser) void {
    if (self.hasInScope(.p, .button)) self.closeP();
}

fn isScopeBoundary(self: *const Parser, node: Node.Index, scope: Scope) bool {
    const e = self.el(node);
    if (scope == .table) return e.namespace == .html and (e.tag == .html or e.tag == .table or e.tag == .template);
    return switch (e.namespace) {
        .html => default_scope.contains(e.tag) or
            (scope == .list_item and (e.tag == .ol or e.tag == .ul)) or
            (scope == .button and e.tag == .button),
        .mathml, .svg => self.isSpecial(node),
    };
}

/// Whether the stack has an HTML element with this tag in the scope.
fn hasInScope(self: *Parser, tag: Tag, scope: Scope) bool {
    var i = self.open.items.len;
    const bottom = self.searchBottom();
    while (i > bottom) {
        i -= 1;
        const node = self.open.items[i];
        if (self.isHtml(node, tag)) return true;
        if (self.isScopeBoundary(node, scope)) return false;
        // Each of these start tags closed any p in its button scope before
        // it went on the stack. Every button-scope boundary is special,
        // so adoption cannot remove a boundary from below the block.
        if (tag == .p and scope == .button and self.isHtmlIn(node, block_tags)) return false;
        if (self.checkPrefix(i) and !self.prefix.tags.contains(tag)) return false;
    }
    return false;
}

fn hasAnyInScope(self: *Parser, tags: EnumSet(Tag)) bool {
    var i = self.open.items.len;
    const bottom = self.searchBottom();
    while (i > bottom) {
        i -= 1;
        const node = self.open.items[i];
        if (self.isHtmlIn(node, tags)) return true;
        if (self.isScopeBoundary(node, .default)) return false;
        if (self.checkPrefix(i) and self.prefix.tags.intersectWith(tags).count() == 0) return false;
    }
    return false;
}

fn hasNodeInScope(self: *const Parser, target: Node.Index) bool {
    var i = self.open.items.len;
    const bottom = self.searchBottom();
    while (i > bottom) {
        i -= 1;
        const node = self.open.items[i];
        if (node == target) return true;
        if (self.isScopeBoundary(node, .default)) return false;
    }
    return false;
}

fn resetMode(self: *Parser) void {
    var i = self.open.items.len;
    const bottom = self.searchBottom();
    while (i > bottom) {
        i -= 1;
        const last = i == 0;
        const node = if (last and self.context != .none) self.context else self.open.items[i];
        const e = self.el(node);
        const mode: ?Mode = if (e.namespace != .html) null else switch (e.tag) {
            .td, .th => if (last) null else .in_cell,
            .tr => .in_row,
            .tbody, .thead, .tfoot => .in_table_body,
            .caption => .in_caption,
            .colgroup => .in_column_group,
            .table => .in_table,
            .template => self.template_modes.getLast().mode,
            .head => if (last) null else .in_head,
            .body => .in_body,
            .frameset => .in_frameset,
            .html => if (self.head == .none) .before_head else .after_head,
            else => null,
        };
        if (mode) |m| {
            self.mode = m;
            return;
        }
    }
    self.mode = .in_body;
}

// The list of active formatting elements, §13.2.4.3.

/// With `max_formatting` set, only that many entries can follow the last
/// marker, and no rule needs one from before it.
fn formattingIndex(self: *const Parser, node: Node.Index) ?usize {
    const bottom = self.formatting.items.len -| self.max_formatting;
    return bottom + (mem.findScalarLast(Node.Index, self.formatting.items[bottom..], node) orelse return null);
}

/// The last element named `name` after the last marker, if any.
fn formattingAfterMarker(self: *const Parser, name: []const u8) ?Node.Index {
    var i = self.formatting.items.len;
    while (i > 0) {
        i -= 1;
        const entry = self.formatting.items[i];
        if (entry == marker) return null;
        if (mem.eql(u8, self.el(entry).name, name)) return entry;
    }
    return null;
}

fn pushFormatting(self: *Parser, node: Node.Index) Allocator.Error!void {
    var count: u32 = 0;
    var i = self.formatting.items.len;
    while (i > 0) {
        const entry = self.formatting.items[i - 1];
        if (entry == marker) break;
        i -= 1;
        if (!self.sameFormatting(entry, node)) continue;
        count += 1;
        // The third match from the end is the earliest (Noah's Ark clause).
        if (count == 3) {
            _ = self.formatting.orderedRemove(i);
            break;
        }
    }
    // Without a third match, `i` is the oldest entry after the marker.
    if (count < 3 and self.formatting.items.len - i >= self.max_formatting) {
        if (self.max_formatting == 0) return;
        _ = self.formatting.orderedRemove(i);
    }
    try self.formatting.append(self.gpa, node);
}

fn sameFormatting(self: *const Parser, a: Node.Index, b: Node.Index) bool {
    const x = self.el(a);
    const y = self.el(b);
    // Formatting elements are HTML tags with unique, unnamespaced attributes.
    if (x.tag != y.tag or x.attributes.len != y.attributes.len) return false;
    for (x.attributes, y.attributes) |attr, paired| {
        const value = if (mem.eql(u8, attr.name, paired.name))
            paired.value
        else
            y.attribute(attr.name) orelse return false;
        if (!mem.eql(u8, attr.value, value)) return false;
    }
    return true;
}

fn reconstruct(self: *Parser) Allocator.Error!void {
    const len = self.formatting.items.len;
    if (len == 0) return;
    const last = self.formatting.items[len - 1];
    if (last == marker or self.openIndex(last) != null) return;
    var i = len - 1;
    while (i > 0) : (i -= 1) {
        const entry = self.formatting.items[i - 1];
        if (entry == marker or self.openIndex(entry) != null) break;
    }
    while (i < len) : (i += 1) {
        const clone = try self.cloneElement(self.formatting.items[i]);
        self.formatting.items[i] = try self.insertElement(clone, self.appropriatePlace(.none));
    }
}

fn clearToMarker(self: *Parser) void {
    while (self.formatting.pop()) |entry| if (entry == marker) return;
}

// Element sets.

fn tagSet(comptime tags: []const Tag) EnumSet(Tag) {
    return .initMany(tags);
}

const special_html = tagSet(&.{
    .address, .applet,     .area,     .article,    .aside,     .base,     .basefont,
    .bgsound, .blockquote, .body,     .br,         .button,    .caption,  .center,
    .col,     .colgroup,   .dd,       .details,    .dir,       .div,      .dl,
    .dt,      .embed,      .fieldset, .figcaption, .figure,    .footer,   .form,
    .frame,   .frameset,   .h1,       .h2,         .h3,        .h4,       .h5,
    .h6,      .head,       .header,   .hgroup,     .hr,        .html,     .iframe,
    .img,     .input,      .keygen,   .li,         .link,      .listing,  .main,
    .marquee, .menu,       .meta,     .nav,        .noembed,   .noframes, .noscript,
    .object,  .ol,         .p,        .param,      .plaintext, .pre,      .script,
    .search,  .section,    .select,   .source,     .style,     .summary,  .table,
    .tbody,   .td,         .template, .textarea,   .tfoot,     .th,       .thead,
    .title,   .tr,         .track,    .ul,         .wbr,       .xmp,
});

const default_scope = tagSet(&.{
    .applet, .caption, .html, .table, .td, .th, .marquee, .object, .select, .template,
});

/// The tags common to the two "address" rules in "in body". The start
/// tag rule also includes p; the end tag rule adds four other tags.
const block_tags = tagSet(&.{
    .address, .article, .aside,    .blockquote, .center, .details, .dialog,  .dir,
    .div,     .dl,      .fieldset, .figcaption, .figure, .footer,  .header,  .hgroup,
    .main,    .menu,    .nav,      .ol,         .search, .section, .summary, .ul,
});
const block_end_tags = block_tags.unionWith(tagSet(&.{ .button, .listing, .pre, .select }));

const implied_end_tags = tagSet(&.{ .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc });

const headings = tagSet(&.{ .h1, .h2, .h3, .h4, .h5, .h6 });
const foster_targets = tagSet(&.{ .table, .tbody, .tfoot, .thead, .tr });
const table_text_targets = tagSet(&.{ .table, .tbody, .template, .tfoot, .thead, .tr });
const table_context = tagSet(&.{ .table, .template, .html });
const table_body_context = tagSet(&.{ .tbody, .tfoot, .thead, .template, .html });
const table_row_context = tagSet(&.{ .tr, .template, .html });

const breakout_tags = tagSet(&.{
    .b,      .big,  .blockquote, .body,  .br,   .center, .code,    .dd,     .div,
    .dl,     .dt,   .em,         .embed, .h1,   .h2,     .h3,      .h4,     .h5,
    .h6,     .head, .hr,         .i,     .img,  .li,     .listing, .menu,   .meta,
    .nobr,   .ol,   .p,          .pre,   .ruby, .s,      .small,   .span,   .strong,
    .strike, .sub,  .sup,        .table, .tt,   .u,      .ul,      .@"var",
});

// Tables from the standard.

const svg_tag_names: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "altglyph", "altGlyph" },
    .{ "altglyphdef", "altGlyphDef" },
    .{ "altglyphitem", "altGlyphItem" },
    .{ "animatecolor", "animateColor" },
    .{ "animatemotion", "animateMotion" },
    .{ "animatetransform", "animateTransform" },
    .{ "clippath", "clipPath" },
    .{ "feblend", "feBlend" },
    .{ "fecolormatrix", "feColorMatrix" },
    .{ "fecomponenttransfer", "feComponentTransfer" },
    .{ "fecomposite", "feComposite" },
    .{ "feconvolvematrix", "feConvolveMatrix" },
    .{ "fediffuselighting", "feDiffuseLighting" },
    .{ "fedisplacementmap", "feDisplacementMap" },
    .{ "fedistantlight", "feDistantLight" },
    .{ "fedropshadow", "feDropShadow" },
    .{ "feflood", "feFlood" },
    .{ "fefunca", "feFuncA" },
    .{ "fefuncb", "feFuncB" },
    .{ "fefuncg", "feFuncG" },
    .{ "fefuncr", "feFuncR" },
    .{ "fegaussianblur", "feGaussianBlur" },
    .{ "feimage", "feImage" },
    .{ "femerge", "feMerge" },
    .{ "femergenode", "feMergeNode" },
    .{ "femorphology", "feMorphology" },
    .{ "feoffset", "feOffset" },
    .{ "fepointlight", "fePointLight" },
    .{ "fespecularlighting", "feSpecularLighting" },
    .{ "fespotlight", "feSpotLight" },
    .{ "fetile", "feTile" },
    .{ "feturbulence", "feTurbulence" },
    .{ "foreignobject", "foreignObject" },
    .{ "glyphref", "glyphRef" },
    .{ "lineargradient", "linearGradient" },
    .{ "radialgradient", "radialGradient" },
    .{ "textpath", "textPath" },
});

const svg_attribute_names: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "attributename", "attributeName" },
    .{ "attributetype", "attributeType" },
    .{ "basefrequency", "baseFrequency" },
    .{ "baseprofile", "baseProfile" },
    .{ "calcmode", "calcMode" },
    .{ "clippathunits", "clipPathUnits" },
    .{ "diffuseconstant", "diffuseConstant" },
    .{ "edgemode", "edgeMode" },
    .{ "filterunits", "filterUnits" },
    .{ "glyphref", "glyphRef" },
    .{ "gradienttransform", "gradientTransform" },
    .{ "gradientunits", "gradientUnits" },
    .{ "kernelmatrix", "kernelMatrix" },
    .{ "kernelunitlength", "kernelUnitLength" },
    .{ "keypoints", "keyPoints" },
    .{ "keysplines", "keySplines" },
    .{ "keytimes", "keyTimes" },
    .{ "lengthadjust", "lengthAdjust" },
    .{ "limitingconeangle", "limitingConeAngle" },
    .{ "markerheight", "markerHeight" },
    .{ "markerunits", "markerUnits" },
    .{ "markerwidth", "markerWidth" },
    .{ "maskcontentunits", "maskContentUnits" },
    .{ "maskunits", "maskUnits" },
    .{ "numoctaves", "numOctaves" },
    .{ "pathlength", "pathLength" },
    .{ "patterncontentunits", "patternContentUnits" },
    .{ "patterntransform", "patternTransform" },
    .{ "patternunits", "patternUnits" },
    .{ "pointsatx", "pointsAtX" },
    .{ "pointsaty", "pointsAtY" },
    .{ "pointsatz", "pointsAtZ" },
    .{ "preservealpha", "preserveAlpha" },
    .{ "preserveaspectratio", "preserveAspectRatio" },
    .{ "primitiveunits", "primitiveUnits" },
    .{ "refx", "refX" },
    .{ "refy", "refY" },
    .{ "repeatcount", "repeatCount" },
    .{ "repeatdur", "repeatDur" },
    .{ "requiredextensions", "requiredExtensions" },
    .{ "requiredfeatures", "requiredFeatures" },
    .{ "specularconstant", "specularConstant" },
    .{ "specularexponent", "specularExponent" },
    .{ "spreadmethod", "spreadMethod" },
    .{ "startoffset", "startOffset" },
    .{ "stddeviation", "stdDeviation" },
    .{ "stitchtiles", "stitchTiles" },
    .{ "surfacescale", "surfaceScale" },
    .{ "systemlanguage", "systemLanguage" },
    .{ "tablevalues", "tableValues" },
    .{ "targetx", "targetX" },
    .{ "targety", "targetY" },
    .{ "textlength", "textLength" },
    .{ "viewbox", "viewBox" },
    .{ "viewtarget", "viewTarget" },
    .{ "xchannelselector", "xChannelSelector" },
    .{ "ychannelselector", "yChannelSelector" },
    .{ "zoomandpan", "zoomAndPan" },
});

const ForeignAttribute = struct { namespace: Document.AttributeNamespace, name: []const u8 };

const foreign_attributes: std.StaticStringMap(ForeignAttribute) = .initComptime(.{
    .{ "xlink:actuate", ForeignAttribute{ .namespace = .xlink, .name = "actuate" } },
    .{ "xlink:arcrole", ForeignAttribute{ .namespace = .xlink, .name = "arcrole" } },
    .{ "xlink:href", ForeignAttribute{ .namespace = .xlink, .name = "href" } },
    .{ "xlink:role", ForeignAttribute{ .namespace = .xlink, .name = "role" } },
    .{ "xlink:show", ForeignAttribute{ .namespace = .xlink, .name = "show" } },
    .{ "xlink:title", ForeignAttribute{ .namespace = .xlink, .name = "title" } },
    .{ "xlink:type", ForeignAttribute{ .namespace = .xlink, .name = "type" } },
    .{ "xml:lang", ForeignAttribute{ .namespace = .xml, .name = "lang" } },
    .{ "xml:space", ForeignAttribute{ .namespace = .xml, .name = "space" } },
    .{ "xmlns", ForeignAttribute{ .namespace = .xmlns, .name = "xmlns" } },
    .{ "xmlns:xlink", ForeignAttribute{ .namespace = .xmlns, .name = "xlink" } },
});

/// The public identifiers that put a document in quirks mode, compared
/// ASCII case-insensitively.
const quirks_public_ids = [_][]const u8{
    "-//w3o//dtd w3 html strict 3.0//en//",
    "-/w3c/dtd html 4.0 transitional/en",
    "html",
};

/// The public identifier prefixes that put a document in quirks mode.
const quirks_public_prefixes = [_][]const u8{
    "+//silmaril//dtd html pro v0r11 19970101//",
    "-//as//dtd html 3.0 aswedit + extensions//",
    "-//advasoft ltd//dtd html 3.0 aswedit + extensions//",
    "-//ietf//dtd html 2.0 level 1//",
    "-//ietf//dtd html 2.0 level 2//",
    "-//ietf//dtd html 2.0 strict level 1//",
    "-//ietf//dtd html 2.0 strict level 2//",
    "-//ietf//dtd html 2.0 strict//",
    "-//ietf//dtd html 2.0//",
    "-//ietf//dtd html 2.1e//",
    "-//ietf//dtd html 3.0//",
    "-//ietf//dtd html 3.2 final//",
    "-//ietf//dtd html 3.2//",
    "-//ietf//dtd html 3//",
    "-//ietf//dtd html level 0//",
    "-//ietf//dtd html level 1//",
    "-//ietf//dtd html level 2//",
    "-//ietf//dtd html level 3//",
    "-//ietf//dtd html strict level 0//",
    "-//ietf//dtd html strict level 1//",
    "-//ietf//dtd html strict level 2//",
    "-//ietf//dtd html strict level 3//",
    "-//ietf//dtd html strict//",
    "-//ietf//dtd html//",
    "-//metrius//dtd metrius presentational//",
    "-//microsoft//dtd internet explorer 2.0 html strict//",
    "-//microsoft//dtd internet explorer 2.0 html//",
    "-//microsoft//dtd internet explorer 2.0 tables//",
    "-//microsoft//dtd internet explorer 3.0 html strict//",
    "-//microsoft//dtd internet explorer 3.0 html//",
    "-//microsoft//dtd internet explorer 3.0 tables//",
    "-//netscape comm. corp.//dtd html//",
    "-//netscape comm. corp.//dtd strict html//",
    "-//o'reilly and associates//dtd html 2.0//",
    "-//o'reilly and associates//dtd html extended 1.0//",
    "-//o'reilly and associates//dtd html extended relaxed 1.0//",
    "-//sq//dtd html 2.0 hotmetal + extensions//",
    "-//softquad software//dtd hotmetal pro 6.0::19990601::extensions to html 4.0//",
    "-//softquad//dtd hotmetal pro 4.0::19971010::extensions to html 4.0//",
    "-//spyglass//dtd html 2.0 extended//",
    "-//sun microsystems corp.//dtd hotjava html//",
    "-//sun microsystems corp.//dtd hotjava strict html//",
    "-//w3c//dtd html 3 1995-03-24//",
    "-//w3c//dtd html 3.2 draft//",
    "-//w3c//dtd html 3.2 final//",
    "-//w3c//dtd html 3.2//",
    "-//w3c//dtd html 3.2s draft//",
    "-//w3c//dtd html 4.0 frameset//",
    "-//w3c//dtd html 4.0 transitional//",
    "-//w3c//dtd html experimental 19960712//",
    "-//w3c//dtd html experimental 970421//",
    "-//w3c//dtd w3 html//",
    "-//w3o//dtd w3 html 3.0//",
    "-//webtechs//dtd mozilla html 2.0//",
    "-//webtechs//dtd mozilla html//",
};

/// The public identifier prefixes that put a document in limited-quirks mode.
const limited_quirks_public_prefixes = [_][]const u8{
    "-//w3c//dtd xhtml 1.0 frameset//",
    "-//w3c//dtd xhtml 1.0 transitional//",
};

/// HTML 4.01 is quirks mode without a system identifier and limited-quirks
/// mode with one.
const html401_public_prefixes = [_][]const u8{
    "-//w3c//dtd html 4.01 frameset//",
    "-//w3c//dtd html 4.01 transitional//",
};

test "whole documents and fragments check the byte limit before allocation" {
    const context: Context = .init(.html, "textarea");
    const options: Options = .{ .max_input_bytes = 0 };
    var buffer: std.heap.FixedBufferAllocator = .init(&.{});
    try testing.expectError(error.InputTooLarge, parse(buffer.allocator(), "x", options));
    try testing.expectError(error.InputTooLarge, parseFragment(buffer.allocator(), "x", context, options));
    try testing.expectError(error.OutOfMemory, parse(buffer.allocator(), "", options));
    var doc = try parse(testing.allocator, "", options);
    defer doc.deinit();
    var fragment = try parseFragment(testing.allocator, "", context, options);
    defer fragment.deinit();
}

test "streaming documents and fragments count raw bytes across feeds" {
    const options: Options = .{ .max_input_bytes = 7 };
    for ([_]bool{ false, true }) |fragment| {
        var p: Parser = if (fragment)
            try .initFragment(testing.allocator, .init(.html, "div"), options)
        else
            try .init(testing.allocator, options);
        defer p.deinit();
        try p.feed("<!--\r\n");
        try testing.expectError(error.InputTooLarge, p.feed("ab"));
        try p.feed("x");
        try testing.expectError(error.InputTooLarge, p.feed("y"));
        var doc = try p.finish();
        defer doc.deinit();
        try testing.expectEqualStrings("\nx", doc.node(doc.node(.root).first_child).data.comment);
    }
}

test "stray html and body tags append only missing attributes in order" {
    var doc = blk: {
        var p = try init(testing.allocator, .{});
        defer p.deinit();
        try p.feed("<html lang=en><body id=a><html dir=rtl><body lang=fr>");
        const capacity = p.doc.arena.queryCapacity();
        for (0..32) |_| try p.feed("<html LANG=es><body id=b><html><body>");
        try testing.expectEqual(capacity, p.doc.arena.queryCapacity());
        try p.feed("<body lang=nl z=1 a=2><html class='a&amp;b' dir=ltr>");
        break :blk try p.finish();
    };
    defer doc.deinit();
    const html = doc.node(.root).first_child;
    const body = doc.node(html).last_child;
    try testing.expectEqualDeep(@as([]const Attribute, &.{
        .init("lang", "en"), .init("dir", "rtl"), .init("class", "a&b"),
    }), doc.element(html).?.attributes);
    try testing.expectEqualDeep(@as([]const Attribute, &.{
        .init("id", "a"), .init("lang", "fr"), .init("z", "1"), .init("a", "2"),
    }), doc.element(body).?.attributes);
}

test "deep end tags find the new ancestor after popping and regrowing the stack" {
    try testing.checkAllAllocationFailures(testing.allocator, deepEndTags, .{});
}

fn deepEndTags(gpa: Allocator) !void {
    var p = try initFragment(gpa, .init(.html, "div"), .{});
    defer p.deinit();
    const names = [_][]const u8{ "x-first", "x-second", "section", "h3" };
    var buf: [64]u8 = undefined;
    for (names) |name| {
        try p.feed(try mem.print(&buf, "<{s}>", .{name}));
        for (0..96) |_| try p.feed("<span>");
        for (0..4) |_| try p.feed("</x-missing></article>");
        try p.feed(try mem.print(&buf, "inside</{s}>outside", .{name}));
    }
    var doc = try p.finish();
    defer doc.deinit();
    var it = doc.children(.root);
    for (names) |name| {
        var node = it.next().?;
        try testing.expectEqualStrings(name, doc.element(node).?.name);
        for (0..96) |_| node = doc.node(node).first_child;
        try testing.expectEqualStrings("inside", doc.node(doc.node(node).first_child).data.text.items);
        try testing.expectEqualStrings("outside", doc.node(it.next().?).data.text.items);
    }
    try testing.expectEqual(null, it.next());
}

test "wide html and body merges keep separate names and first values" {
    try testing.checkAllAllocationFailures(testing.allocator, wideMerges, .{});
}

fn wideMerges(gpa: Allocator) !void {
    var p = try init(gpa, .{});
    defer p.deinit();
    var buf: [64]u8 = undefined;
    for (0..48) |i| {
        try p.feed(try mem.print(&buf, "<html a{d}=h><body a{d}=b>", .{ i, i }));
    }
    try p.feed("<html A31=x a32=y A47=z end=1><body a47=z a0=x end=2>");
    var doc = try p.finish();
    defer doc.deinit();
    const html = doc.node(.root).first_child;
    for ([_]Node.Index{ html, doc.node(html).last_child }, 0..) |id, i| {
        const attrs = doc.element(id).?.attributes;
        try testing.expectEqual(49, attrs.len);
        for (attrs[0..48], 0..) |attr, j| {
            try testing.expectEqualStrings(try mem.print(&buf, "a{d}", .{j}), attr.name);
            try testing.expectEqualStrings(if (i == 0) "h" else "b", attr.value);
        }
        try testing.expectEqualStrings("end", attrs[48].name);
        try testing.expectEqualStrings(if (i == 0) "1" else "2", attrs[48].value);
    }
}

/// The tree as text: `div(x)` is a `div` holding the text x.
fn expectTree(expected: []const u8, input: []const u8, options: Options) !void {
    var doc = try parseFragment(testing.allocator, input, .init(.html, "div"), options);
    defer doc.deinit();
    var actual: ArrayList(u8) = .empty;
    defer actual.deinit(testing.allocator);
    try writeTree(&doc, .root, &actual);
    try testing.expectEqualStrings(expected, actual.items);
}

fn writeTree(doc: *const Document, parent: Node.Index, out: *ArrayList(u8)) !void {
    var children = doc.children(parent);
    while (children.next()) |child| switch (doc.node(child).data) {
        .element => |e| {
            try out.print(testing.allocator, "{s}(", .{e.name});
            try writeTree(doc, if (e.template_contents != .none) e.template_contents else child, out);
            try out.append(testing.allocator, ')');
        },
        .text => |text| try out.appendSlice(testing.allocator, text.items),
        else => {},
    };
}

test "an element past the depth limit follows its parent" {
    const nested = "a<div>b<p>c<i>d<b>e</b>f</i>g</p>h</div>j";
    try expectTree("adiv(bp(ci(db(e)f)g)h)j", nested, .{ .max_depth = 4 });
    // Text after the element's end tag still belongs to its parent.
    try expectTree("adiv(bp(cg)i(df)b(e)h)j", nested, .{ .max_depth = 2 });
}

test "the depth limit counts templates and what misnested tags add" {
    const nested = "<template><template>a<i>x</i>b</template></template>c";
    try expectTree("template(template(ab))c", nested, .{ .max_depth = 2 });
    // The end tag puts a clone of `b` between `p` and its text.
    const misnested = "<div><b>1<p>2</b>3</div>";
    try expectTree("div(b(1)p(b(2)3))", misnested, .{ .max_depth = 3 });
    try expectTree("div(b(1)p(3)b(2))", misnested, .{ .max_depth = 2 });
    try expectTree("table(tbody(tr(td(1)b(2))))", "<table><tr><td>1<b>2</table>", .{ .max_depth = 4 });
}

test "an end tag closes nothing further away than the depth limit" {
    try expectTree("b(1i(2)u(34))", "<b>1<i>2<u>3</b>4", .{ .max_depth = 2, .max_formatting = 0 });
    try expectTree("ul(li(1)i(2)u(34)li(5))", "<ul><li>1<i>2<u>3</li>4<li>5", .{ .max_depth = 2 });
    // A new cell still closes the last one, however far away.
    try expectTree("table(tbody()tr()td(1)i(2)u(3)td(4))", "<table><td>1<i>2<u>3<td>4</table>", .{ .max_depth = 2 });
}

test "the formatting limit drops the oldest elements since the last cell" {
    const unclosed = "<p><b>1<i>2<u>3<p>4<table><td><s>5<p>6</table>";
    try expectTree("p(b(1i(2u(3))))p(b(i(u(4))))table(tbody(tr(td(s(5p(6))))))", unclosed, .{});
    try expectTree("p(b(1i(2u(3))))p(i(u(4)))table(tbody(tr(td(s(5p(6))))))", unclosed, .{ .max_formatting = 2 });
    try expectTree("p(b(1i(2u(3))))p(4)table(tbody(tr(td(s(5p(6))))))", unclosed, .{ .max_formatting = 0 });
    // Three alike are the standard's own limit, and take no room for others.
    try expectTree("p(i(b(b(b(b(1))))))p(i(b(b(b(2)))))", "<p><i><b><b><b><b>1<p>2", .{ .max_formatting = 4 });
}
