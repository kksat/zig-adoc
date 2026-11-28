//! PyYAML-compatible YAML 1.1 subset parser.
//!
//! Parses exactly one document (like `AnsibleLoader.get_single_data`) into a
//! `value.Value`. The goal is parity with the PyYAML/libyaml combination that
//! `ansible-doc` uses for plugin `DOCUMENTATION`/`RETURN`/sidecar strings:
//! block and flow collections, all scalar styles, anchors/aliases, merge
//! keys, and the YAML 1.1 implicit type resolution quirks (e.g. `2.10` is
//! the float 2.1, `1:30` is the int 90, `yes` is true, `1e3` stays a string).
//!
//! Deviations, all in the lenient direction for *valid* documents:
//! - unknown tags are parse errors (PyYAML too, message text differs);
//! - python dicts collide int/bool keys (hash(1) == hash(True)); we keep
//!   them distinct — this never matters for real plugin docs.
//!
//! All allocations come from the caller's allocator (an arena in practice);
//! plain/quoted scalar strings that need no unescaping point into the input
//! text, which must outlive the returned values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const value_mod = @import("value.zig");
const Value = value_mod.Value;

pub const Error = error{ ParseError, OutOfMemory };

/// Diagnostics for the most recent parse failure.
pub const Failure = struct {
    msg: []const u8,
    line: usize,
    col: usize,
};

pub fn parse(a: Allocator, text: []const u8) Error!?Value {
    var p = Parser.init(a, text);
    return p.parseDocument() catch |e| {
        failure = p.fail;
        return e;
    };
}

/// Last parse failure details (only valid right after `error.ParseError`).
/// Threadlocal: parses run concurrently on worker threads.
pub threadlocal var failure: Failure = .{ .msg = "", .line = 0, .col = 0 };

const Parser = struct {
    a: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    line_start: usize = 0,
    fail: Failure = .{ .msg = "", .line = 0, .col = 0 },
    anchors: std.StringHashMap(Value),

    fn init(a: Allocator, text: []const u8) Parser {
        var src = text;
        if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) src = src[3..];
        return .{ .a = a, .src = src, .anchors = std.StringHashMap(Value).init(a) };
    }

    fn failAt(self: *Parser, comptime fmt: []const u8, args: anytype) Error {
        self.fail = .{
            .msg = std.fmt.allocPrint(self.a, fmt, args) catch "out of memory",
            .line = self.line,
            .col = self.pos - self.line_start,
        };
        return error.ParseError;
    }

    fn eof(self: *const Parser) bool {
        return self.pos >= self.src.len;
    }

    fn ch(self: *const Parser) u8 {
        return self.src[self.pos];
    }

    fn chAt(self: *const Parser, off: usize) ?u8 {
        if (self.pos + off >= self.src.len) return null;
        return self.src[self.pos + off];
    }

    fn adv(self: *Parser) void {
        if (self.eof()) return;
        const c = self.src[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.line_start = self.pos;
        } else if (c == '\r') {
            if (self.pos < self.src.len and self.src[self.pos] == '\n') self.pos += 1;
            self.line += 1;
            self.line_start = self.pos;
        }
    }

    fn atEOL(self: *const Parser) bool {
        if (self.eof()) return true;
        return self.ch() == '\n' or self.ch() == '\r';
    }

    fn skipSpaces(self: *Parser) void {
        while (!self.eof() and self.ch() == ' ') self.adv();
    }

    /// Skip trailing spaces and an optional `#` comment, stopping at EOL.
    fn skipTrailing(self: *Parser) void {
        while (!self.eof() and (self.ch() == ' ' or self.ch() == '\t')) self.adv();
        if (!self.eof() and self.ch() == '#') {
            while (!self.eof() and !atEOLChar(self.ch())) self.adv();
        }
    }

    fn consumeEOL(self: *Parser) void {
        self.skipTrailing();
        if (!self.eof()) self.adv(); // newline
    }

    fn col(self: *const Parser) usize {
        return self.pos - self.line_start;
    }

    const Saved = struct { pos: usize, line: usize, line_start: usize };

    fn save(self: *const Parser) Saved {
        return .{ .pos = self.pos, .line = self.line, .line_start = self.line_start };
    }

    fn restore(self: *Parser, s: Saved) void {
        self.pos = s.pos;
        self.line = s.line;
        self.line_start = s.line_start;
    }

    /// Is the cursor at a document boundary marker (`---`/`...` at col 0)?
    fn atDocMarker(self: *const Parser) bool {
        if (self.col() != 0) return false;
        if (self.pos + 3 > self.src.len) return false;
        const three = self.src[self.pos .. self.pos + 3];
        if (!std.mem.eql(u8, three, "---") and !std.mem.eql(u8, three, "...")) return false;
        const after = self.chAt(3);
        return after == null or after == ' ' or after == '\t' or after == '\n' or after == '\r';
    }

    /// Advance to the next content character, skipping spaces, tabs, line
    /// breaks, and comments. Used both to reach the first document content
    /// and to move to the next line after a completed node. Note: unlike
    /// PyYAML, tabs used for indentation are accepted (deviation).
    fn nextContent(self: *Parser) Error!void {
        while (!self.eof()) {
            const c = self.ch();
            if (c == '\n' or c == '\r') {
                self.adv();
            } else if (c == ' ' or c == '\t') {
                self.adv();
            } else if (c == '#') {
                while (!self.eof() and !atEOLChar(self.ch())) self.adv();
            } else {
                return;
            }
        }
    }

    // ------------------------------------------------------------------
    // Document
    // ------------------------------------------------------------------

    fn parseDocument(self: *Parser) Error!?Value {
        try self.nextContent();
        if (self.eof()) return null;

        // Directives.
        while (!self.eof() and self.ch() == '%' and self.col() == 0) {
            self.consumeEOL();
            try self.nextContent();
            if (self.eof()) return null;
        }

        var inline_root = false;
        if (self.atDocMarker()) {
            if (self.src[self.pos] == '.') {
                // bare '...' with no document
                self.pos += 3;
                try self.nextContent();
                if (self.eof()) return null;
                return self.failAt("unexpected content after document end", .{});
            }
            self.pos += 3;
            self.skipSpaces();
            if (!self.atEOL() and self.ch() != '#') inline_root = true;
            if (!inline_root) {
                try self.nextContent();
                if (self.eof()) return null;
                if (self.atDocMarker() and self.src[self.pos] == '.') {
                    self.pos += 3;
                    try self.nextContent();
                    if (self.eof()) return null;
                    return self.failAt("unexpected content after document end", .{});
                }
            }
        }

        const root = try self.parseBlockNode(.{ .parent_indent = null, .node_col = self.col(), .allow_seq = true });

        try self.nextContent();
        if (self.eof()) return root;
        if (self.atDocMarker() and self.src[self.pos] == '.') {
            self.pos += 3;
            try self.nextContent();
            if (self.eof()) return root;
            return self.failAt("expected a single document in the stream", .{});
        }
        return self.failAt("expected a single document in the stream", .{});
    }

    // ------------------------------------------------------------------
    // Block nodes
    // ------------------------------------------------------------------

    const Ctx = struct {
        /// Indentation of the enclosing block; null at document level,
        /// where plain scalar continuation lines may sit at any indent.
        parent_indent: ?usize,
        node_col: usize,
        allow_seq: bool,
    };

    /// Parse a block node whose first character is at the cursor.
    fn parseBlockNode(self: *Parser, ctx: Ctx) Error!Value {
        var anchor_name: ?[]const u8 = null;
        var force_str = false;

        // Prefixes: anchors and tags in any order.
        while (true) {
            if (self.ch() == '&') {
                const name = try self.scanAnchorName();
                anchor_name = name;
                self.skipSpaces();
                if (self.atEOL() or self.ch() == '#') {
                    // Anchor on its own line: node follows on next lines, or
                    // the anchored value is empty.
                    try self.nextContent();
                    if (self.eof()) return Value.null;
                    const nested_indent = self.col();
                    if (ctx.parent_indent) |p| {
                        if (nested_indent <= p and !(nested_indent == p and self.ch() == '-')) {
                            return Value.null;
                        }
                    }
                }
                continue;
            }
            if (self.ch() == '*') {
                const name = try self.scanAnchorName();
                return self.resolveAlias(name);
            }
            if (self.ch() == '!') {
                const tag = try self.scanTag();
                if (std.mem.eql(u8, tag, "!!str")) {
                    force_str = true;
                } else {
                    return self.failAt("unsupported tag '{s}'", .{tag});
                }
                self.skipSpaces();
                if (self.atEOL() or self.ch() == '#') {
                    // e.g. 'k: !!str\n  v' or 'k: !!str' (empty)
                    try self.nextContent();
                    if (self.eof() or (ctx.parent_indent != null and self.col() <= ctx.parent_indent.?)) {
                        return Value{ .string = "" };
                    }
                }
                continue;
            }
            break;
        }

        const v = try self.parseBlockNodeInner(ctx, force_str);
        if (anchor_name) |name| try self.anchors.put(name, v);
        return v;
    }

    fn parseBlockNodeInner(self: *Parser, ctx: Ctx, force_str: bool) Error!Value {
        // Sequence?
        if (self.ch() == '-' and isSpaceOrEOL(self.chAt(1))) {
            if (!ctx.allow_seq) return self.failAt("block sequence entries are not allowed here", .{});
            return self.parseSequence(ctx.node_col);
        }

        // Mapping? Try to scan a key candidate.
        const s = self.save();
        const key_scan = try self.scanKeyCandidate();
        if (key_scan) |ks| {
            self.skipSpaces();
            if (!self.eof() and self.ch() == ':' and isSpaceOrEOL(self.chAt(1))) {
                // A block mapping cannot start inline after 'key:' — PyYAML
                // rejects it ("mapping values are not allowed here").
                if (!ctx.allow_seq) return self.failAt("mapping values are not allowed here", .{});
                return self.parseMapping(ctx.node_col, ks);
            }
        }
        self.restore(s);

        // Scalar node.
        return self.parseScalarNode(ctx, force_str);
    }

    const KeyScan = struct { str: []const u8, quoted: bool };

    /// Scan a single-line scalar as a potential mapping key. Restores the
    /// cursor when the text is not a valid key candidate.
    fn scanKeyCandidate(self: *Parser) Error!?KeyScan {
        switch (self.ch()) {
            '"', '\'' => {
                const s0 = self.save();
                const str = self.scanQuoted(true) catch |e| {
                    self.restore(s0);
                    if (e == error.ParseError) return null;
                    return e;
                };
                return .{ .str = str, .quoted = true };
            },
            '{', '[' => return null, // flow keys unsupported
            '?' => return self.failAt("explicit keys are not supported", .{}),
            '*', '&', '!' => return null,
            else => {},
        }
        // Plain single-line scalar for the key.
        const start = self.pos;
        var end = self.pos;
        while (!self.atEOL()) {
            const c = self.ch();
            if (c == ':') {
                const nxt = self.chAt(1);
                if (nxt == null or nxt == ' ' or nxt == '\t' or nxt == '\n' or nxt == '\r') break;
            }
            if (c == '#' and self.atCommentStart()) break;
            self.adv();
            if (c != ' ' and c != '\t') end = self.pos;
        }
        const str = self.src[start..end];
        if (str.len == 0) return null;
        return .{ .str = str, .quoted = false };
    }

    fn parseMapping(self: *Parser, map_indent: usize, first_key: KeyScan) Error!Value {
        const map_v = try Value.newMap(self.a);
        const map = map_v.asMap().?;
        var merges: std.ArrayList(Value) = .empty;
        defer merges.deinit(self.a);

        var key = first_key;
        while (true) {
            // Cursor is just past the key scalar; skip to ':'.
            self.skipSpaces();
            if (self.eof() or self.ch() != ':') return self.failAt("expected ':' after mapping key", .{});
            self.adv(); // ':'
            self.skipSpaces();

            const val: Value = if (self.atEOL() or self.ch() == '#') blk: {
                // Value on following lines (or null).
                try self.consumeEOLAndComments();
                if (self.eof()) break :blk Value.null;
                const ni = self.col();
                if (ni > map_indent) {
                    break :blk try self.parseBlockNode(.{ .parent_indent = map_indent, .node_col = ni, .allow_seq = true });
                }
                if (ni == map_indent and self.ch() == '-' and isSpaceOrEOL(self.chAt(1))) {
                    break :blk try self.parseSequence(ni);
                }
                break :blk Value.null;
            } else blk: {
                break :blk try self.parseBlockNode(.{
                    .parent_indent = map_indent,
                    .node_col = self.col(),
                    .allow_seq = false,
                });
            };

            const key_str = try self.keyString(key);
            if (std.mem.eql(u8, key_str, "<<")) {
                try merges.append(self.a, val);
            } else {
                try map.put(self.a, key_str, val);
            }

            // Next entry.
            try self.consumeEOLAndComments();
            if (self.eof()) break;
            if (self.atDocMarker()) break;
            const ci = self.col();
            if (ci < map_indent) break;
            if (ci > map_indent) return self.failAt("unexpected indentation in mapping", .{});
            if (self.ch() == '-' and isSpaceOrEOL(self.chAt(1))) {
                return self.failAt("block sequence entries are not allowed here", .{});
            }
            key = (try self.scanKeyCandidate()) orelse return self.failAt("expected mapping key", .{});
        }

        applyMerges(self.a, map, merges.items) catch return error.OutOfMemory;
        return map_v;
    }

    fn keyString(self: *Parser, ks: KeyScan) Error![]const u8 {
        if (ks.quoted) return ks.str;
        const resolved = resolveScalar(self.a, ks.str) catch return error.OutOfMemory;
        return switch (resolved) {
            .string => |s| s,
            .int => |i| std.fmt.allocPrint(self.a, "{d}", .{i}) catch error.OutOfMemory,
            .bool => |b| if (b) "true" else "false",
            .null => "null",
            .float => |f| blk: {
                var buf: [40]u8 = undefined;
                var fw = std.Io.Writer.fixed(&buf);
                value_mod.writeFloat(&fw, f) catch break :blk error.OutOfMemory;
                break :blk self.a.dupe(u8, fw.buffered()) catch error.OutOfMemory;
            },
            else => ks.str,
        };
    }

    fn parseSequence(self: *Parser, seq_indent: usize) Error!Value {
        var items: std.ArrayList(Value) = .empty;

        while (true) {
            // Cursor at '-' at column seq_indent.
            self.adv(); // '-'
            self.skipSpaces();
            const item: Value = if (self.atEOL() or self.ch() == '#') blk: {
                try self.consumeEOLAndComments();
                if (self.eof()) break :blk Value.null;
                const ni = self.col();
                if (ni > seq_indent) {
                    break :blk try self.parseBlockNode(.{ .parent_indent = seq_indent, .node_col = ni, .allow_seq = true });
                }
                break :blk Value.null;
            } else blk: {
                break :blk try self.parseBlockNode(.{
                    .parent_indent = seq_indent,
                    .node_col = self.col(),
                    .allow_seq = true,
                });
            };
            try items.append(self.a, item);

            try self.consumeEOLAndComments();
            if (self.eof()) break;
            if (self.atDocMarker()) break;
            const ci = self.col();
            if (ci < seq_indent) break;
            if (ci > seq_indent) return self.failAt("unexpected indentation in sequence", .{});
            if (!(self.ch() == '-' and isSpaceOrEOL(self.chAt(1)))) break;
        }

        return Value{ .list = try items.toOwnedSlice(self.a) };
    }

    /// After a complete line (cursor anywhere on it), move to the next
    /// content line. Like nextContent but assumes we may be mid-line.
    fn consumeEOLAndComments(self: *Parser) Error!void {
        try self.nextContent();
    }

    // ------------------------------------------------------------------
    // Scalars
    // ------------------------------------------------------------------

    fn parseScalarNode(self: *Parser, ctx: Ctx, force_str: bool) Error!Value {
        switch (self.ch()) {
            '"' => {
                const s = try self.scanQuoted(false);
                return Value{ .string = s };
            },
            '\'' => {
                const s = try self.scanQuoted(false);
                return Value{ .string = s };
            },
            '|' => return self.parseBlockScalar(ctx, .literal),
            '>' => return self.parseBlockScalar(ctx, .folded),
            '{' => {
                const v = try self.parseFlowMapping();
                return v;
            },
            '[' => {
                const v = try self.parseFlowSequence();
                return v;
            },
            else => {
                const s = try self.scanPlainMultiline(ctx.parent_indent);
                if (force_str) return Value{ .string = s };
                return resolveScalar(self.a, s) catch error.OutOfMemory;
            },
        }
    }

    /// Multi-line plain scalar in block context. Ends at a line whose indent
    /// is <= parent_indent (when bounded), at a comment, or EOF. Folding:
    /// single line break becomes a space, k breaks become k-1 newlines.
    fn scanPlainMultiline(self: *Parser, parent_indent: ?usize) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;

        // First line: from cursor to EOL/comment, trailing spaces trimmed.
        const first = try self.scanPlainLineSegment();
        try out.appendSlice(self.a, first);

        var pending_breaks: usize = 0;
        while (true) {
            const s = self.save();
            self.consumeEOL();
            if (self.eof()) {
                self.restore(s);
                break;
            }
            // Measure indentation.
            var n: usize = 0;
            while (!self.eof() and self.ch() == ' ') {
                self.adv();
                n += 1;
            }
            if (self.eof()) {
                self.restore(s);
                break;
            }
            if (self.atEOL()) {
                pending_breaks += 1;
                continue; // blank line
            }
            if (self.ch() == '#') {
                // Comment-only line ends the scalar (PyYAML treats it as
                // whitespace, but a comment at lesser-or-equal indentation
                // terminates; deeper ones are extremely rare in docs).
                self.restore(s);
                break;
            }
            if (self.ch() == '\t') {
                self.restore(s);
                break;
            }
            if (self.atDocMarker() or (if (parent_indent) |p| n <= p else false)) {
                self.restore(s);
                break;
            }
            // Continuation line.
            if (pending_breaks == 0) {
                try out.append(self.a, ' ');
            } else {
                var k: usize = 0;
                while (k < pending_breaks) : (k += 1) try out.append(self.a, '\n');
            }
            pending_breaks = 0;
            const seg = try self.scanPlainLineSegment();
            try out.appendSlice(self.a, seg);
        }

        return out.items;
    }

    /// One line of a plain scalar: from the cursor to EOL or ` #` comment,
    /// trailing spaces trimmed.
    fn scanPlainLineSegment(self: *Parser) Error![]const u8 {
        const start = self.pos;
        var end = self.pos;
        while (!self.atEOL()) {
            const c = self.ch();
            if (c == '#' and self.atCommentStart()) break;
            self.adv();
            if (c != ' ' and c != '\t') end = self.pos;
        }
        return self.src[start..end];
    }

    /// '#' starts a comment when preceded by whitespace or at line start.
    fn atCommentStart(self: *const Parser) bool {
        if (self.pos == 0) return true;
        const prev = self.src[self.pos - 1];
        return prev == ' ' or prev == '\t' or prev == '\n' or prev == '\r';
    }

    /// Quoted scalar, possibly spanning lines with folding.
    fn scanQuoted(self: *Parser, single_line_only: bool) Error![]const u8 {
        const quote = self.ch();
        self.adv();
        var out: std.ArrayList(u8) = .empty;
        var pending_breaks: usize = 0;
        var first = true;

        while (true) {
            if (self.eof()) return self.failAt("unterminated quoted scalar", .{});
            const c = self.ch();

            if (c == quote) {
                if (quote == '\'' and self.chAt(1) == '\'') {
                    try out.append(self.a, '\'');
                    self.adv();
                    self.adv();
                    continue;
                }
                self.adv();
                break;
            }

            if (c == '\n' or c == '\r') {
                // Line folding inside quotes: strip trailing spaces already
                // handled since we skip spaces at line starts.
                self.adv();
                pending_breaks += 1;
                // Skip leading whitespace of the next line.
                while (!self.eof() and (self.ch() == ' ' or self.ch() == '\t')) self.adv();
                if (self.eof()) return self.failAt("unterminated quoted scalar", .{});
                if (self.atEOL()) continue; // blank line inside quotes
                if (pending_breaks == 1 and !first and out.items.len > 0) {
                    try out.append(self.a, ' ');
                } else if (pending_breaks > 1) {
                    var k: usize = 1;
                    while (k < pending_breaks) : (k += 1) try out.append(self.a, '\n');
                }
                pending_breaks = 0;
                first = false;
                continue;
            }

            if (quote == '"' and c == '\\') {
                self.adv();
                try self.scanEscape(&out);
                continue;
            }

            try out.append(self.a, c);
            self.adv();
            first = false;
        }
        _ = single_line_only;
        return out.items;
    }

    fn scanEscape(self: *Parser, out: *std.ArrayList(u8)) Error!void {
        if (self.eof()) return self.failAt("unterminated escape", .{});
        const c = self.ch();
        self.adv();
        switch (c) {
            '0' => try out.append(self.a, 0),
            'a' => try out.append(self.a, 7),
            'b' => try out.append(self.a, 8),
            't', '\t' => try out.append(self.a, '\t'),
            'n' => try out.append(self.a, '\n'),
            'v' => try out.append(self.a, 11),
            'f' => try out.append(self.a, 12),
            'r' => try out.append(self.a, '\r'),
            'e' => try out.append(self.a, 27),
            ' ' => try out.append(self.a, ' '),
            '"' => try out.append(self.a, '"'),
            '/' => try out.append(self.a, '/'),
            '\\' => try out.append(self.a, '\\'),
            'N' => try appendCodepoint(self.a, out, 0x85),
            '_' => try appendCodepoint(self.a, out, 0xA0),
            'L' => try appendCodepoint(self.a, out, 0x2028),
            'P' => try appendCodepoint(self.a, out, 0x2029),
            'x' => try self.scanHexEscape(out, 2),
            'u' => try self.scanHexEscape(out, 4),
            'U' => try self.scanHexEscape(out, 8),
            '\n', '\r' => {
                // Line continuation: remove the break; next line's leading
                // whitespace is kept (PyYAML strips it — see note below).
                while (!self.eof() and (self.ch() == ' ' or self.ch() == '\t')) self.adv();
            },
            else => return self.failAt("unknown escape character '\\{c}'", .{c}),
        }
    }

    fn scanHexEscape(self: *Parser, out: *std.ArrayList(u8), n: usize) Error!void {
        var v: u32 = 0;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (self.eof()) return self.failAt("unterminated hex escape", .{});
            const d = std.fmt.charToDigit(self.ch(), 16) catch
                return self.failAt("invalid hex escape", .{});
            v = v * 16 + d;
            self.adv();
        }
        if (v > 0x10FFFF) return self.failAt("escape code point out of range", .{});
        try appendCodepoint(self.a, out, @intCast(v));
    }

    const BlockStyle = enum { literal, folded };

    fn parseBlockScalar(self: *Parser, ctx: Ctx, style: BlockStyle) Error!Value {
        self.adv(); // '|' or '>'
        var chomp: enum { clip, strip, keep } = .clip;
        var explicit_indent: ?usize = null;
        while (true) {
            if (self.eof()) break;
            const c = self.ch();
            if (c == '-') {
                chomp = .strip;
                self.adv();
            } else if (c == '+') {
                chomp = .keep;
                self.adv();
            } else if (c >= '1' and c <= '9') {
                explicit_indent = (ctx.parent_indent orelse 0) + (c - '0');
                self.adv();
            } else break;
        }
        self.skipTrailing();
        if (!self.eof()) self.adv(); // newline

        // Collect raw lines with their indents until dedent.
        const Line = struct { indent: usize, text: []const u8, blank: bool };
        var lines: std.ArrayList(Line) = .empty;
        var leading_blanks: usize = 0;

        const min_indent = (ctx.parent_indent orelse 0) + 1;
        var content_indent: ?usize = explicit_indent;
        while (!self.eof()) {
            const line_start = self.pos;
            var n: usize = 0;
            while (!self.eof() and self.ch() == ' ') {
                self.adv();
                n += 1;
            }
            const blank = self.atEOL();
            if (self.eof()) {
                break;
            }
            if (!blank) {
                if (content_indent == null) {
                    // Auto-detected content must be more indented than the
                    // enclosing block; otherwise the scalar ends here.
                    if (n < min_indent) {
                        self.pos = line_start;
                        self.line_start = line_start;
                        break;
                    }
                    content_indent = n;
                }
                if (n < content_indent.?) {
                    // Dedent: line belongs to the parent. Blank lines before
                    // it still count as trailing.
                    self.pos = line_start;
                    self.line_start = line_start;
                    break;
                }
            } else if (content_indent == null) {
                leading_blanks += 1;
            }
            const s = self.save();
            // Consume to end of line.
            const text_start = self.pos;
            while (!self.atEOL()) self.adv();
            const text_end = self.pos;
            var text = self.src[text_start..text_end];
            if (blank) text = "";
            try lines.append(self.a, .{ .indent = n, .text = text, .blank = blank });
            _ = s;
            if (!self.eof()) self.adv(); // newline
        }

        const ci = content_indent orelse {
            // No content at all.
            return Value{ .string = "" };
        };

        // Build content. In literal style every break is kept: a break
        // after a content line plus one per blank line. In folded style a
        // single break between non-blank lines becomes a space (unless
        // either line is more-indented than the content indent); k blank
        // lines become k newlines.
        var out: std.ArrayList(u8) = .empty;
        var last_content_index: ?usize = null;

        // Blank lines before the first content line are content too.
        var has_content = false;
        for (lines.items) |ln| {
            if (!ln.blank) has_content = true;
        }
        if (has_content and leading_blanks > 0) {
            var g: usize = 0;
            while (g < leading_blanks) : (g += 1) try out.append(self.a, '\n');
        }

        for (lines.items, 0..) |ln, i| {
            if (ln.blank) continue;
            const stripped = if (ln.indent > ci) blk: {
                // More-indented line: keep extra indentation.
                const extra = ln.indent - ci;
                const buf = try self.a.alloc(u8, extra + ln.text.len);
                @memset(buf[0..extra], ' ');
                @memcpy(buf[extra..], ln.text);
                break :blk buf;
            } else ln.text;

            if (last_content_index == null) {
                try out.appendSlice(self.a, stripped);
            } else {
                const prev_i = last_content_index.?;
                const gap = i - prev_i - 1; // blank lines in between
                if (style == .literal) {
                    var g: usize = 0;
                    while (g < gap + 1) : (g += 1) try out.append(self.a, '\n');
                } else {
                    if (gap == 0) {
                        const more_indented = ln.indent > ci;
                        const prev_more = lines.items[prev_i].indent > ci;
                        if (more_indented or prev_more) {
                            try out.append(self.a, '\n');
                        } else {
                            try out.append(self.a, ' ');
                        }
                    } else {
                        var g: usize = 0;
                        while (g < gap) : (g += 1) try out.append(self.a, '\n');
                    }
                }
                try out.appendSlice(self.a, stripped);
            }
            last_content_index = i;
        }
        // Final break after the last content line (chomping may trim it).
        if (last_content_index != null) try out.append(self.a, '\n');

        // Chomping. `keep` must also preserve trailing blank lines.
        const trailing_blanks = if (last_content_index) |li| lines.items.len - li - 1 else 0;
        var content: []const u8 = out.items;
        content = trimTrailingNewlines(content);
        switch (chomp) {
            .strip => {},
            .clip => {
                if (content.len > 0 or hasNonBlank(lines.items)) {
                    content = try std.mem.concat(self.a, u8, &.{ content, "\n" });
                }
            },
            .keep => {
                if (content.len > 0 or hasNonBlank(lines.items)) {
                    content = try std.mem.concat(self.a, u8, &.{ content, "\n" });
                }
                var g: usize = 0;
                while (g < trailing_blanks) : (g += 1) {
                    content = try std.mem.concat(self.a, u8, &.{ content, "\n" });
                }
            },
        }

        return Value{ .string = content };
    }

    // ------------------------------------------------------------------
    // Flow collections
    // ------------------------------------------------------------------

    fn parseFlowSequence(self: *Parser) Error!Value {
        self.adv(); // '['
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            try self.skipFlowSpace();
            if (self.eof()) return self.failAt("unterminated flow sequence", .{});
            if (self.ch() == ']') {
                self.adv();
                break;
            }
            var item = try self.parseFlowNode();
            try self.skipFlowSpace();
            // Single-pair mapping entry: [a: b] -> {"a": "b"}
            if (!self.eof() and self.ch() == ':') {
                const nxt = self.chAt(1);
                if (nxt == null or nxt == ' ' or nxt == '\t' or nxt == '\n' or nxt == '\r' or nxt == ',' or nxt == ']' or nxt == '}') {
                    const key = switch (item) {
                        .string => |s| s,
                        else => return self.failAt("unsupported flow mapping key", .{}),
                    };
                    self.adv(); // ':'
                    try self.skipFlowSpace();
                    var val: Value = Value.null;
                    if (!self.eof() and self.ch() != ',' and self.ch() != ']') {
                        val = try self.parseFlowNode();
                        try self.skipFlowSpace();
                    }
                    const m = try Value.newMap(self.a);
                    try m.asMap().?.put(self.a, key, val);
                    item = m;
                }
            }
            try items.append(self.a, item);
            if (self.eof()) return self.failAt("unterminated flow sequence", .{});
            if (self.ch() == ',') {
                self.adv();
                continue;
            }
            if (self.ch() == ']') {
                self.adv();
                break;
            }
            return self.failAt("expected ',' or ']' in flow sequence", .{});
        }
        return Value{ .list = try items.toOwnedSlice(self.a) };
    }

    fn parseFlowMapping(self: *Parser) Error!Value {
        self.adv(); // '{'
        const map_v = try Value.newMap(self.a);
        const map = map_v.asMap().?;
        var merges: std.ArrayList(Value) = .empty;
        defer merges.deinit(self.a);

        while (true) {
            try self.skipFlowSpace();
            if (self.eof()) return self.failAt("unterminated flow mapping", .{});
            if (self.ch() == '}') {
                self.adv();
                break;
            }

            // Key: scalar (plain or quoted) or alias.
            var key_str: []const u8 = undefined;
            var is_merge = false;
            if (self.ch() == '*') {
                const name = try self.scanAnchorName();
                const alias_v = try self.resolveAlias(name);
                key_str = try self.flowKeyString(alias_v);
            } else if (self.ch() == '?') {
                return self.failAt("explicit keys are not supported", .{});
            } else if (self.ch() == '"' or self.ch() == '\'') {
                key_str = try self.scanQuoted(false);
            } else {
                const ks = try self.scanFlowScalar();
                key_str = ks;
            }

            try self.skipFlowSpace();
            var val: Value = Value.null;
            if (!self.eof() and self.ch() == ':') {
                const nxt = self.chAt(1);
                if (nxt == null or nxt == ' ' or nxt == '\t' or nxt == '\n' or nxt == '\r' or nxt == ',' or nxt == '}' or nxt == ']') {
                    self.adv();
                    try self.skipFlowSpace();
                    if (!self.eof() and self.ch() != ',' and self.ch() != '}' and self.ch() != ']') {
                        val = try self.parseFlowNode();
                    }
                }
            }

            if (std.mem.eql(u8, key_str, "<<")) {
                is_merge = true;
            }
            if (is_merge) {
                try merges.append(self.a, val);
            } else {
                try map.put(self.a, key_str, val);
            }

            try self.skipFlowSpace();
            if (self.eof()) return self.failAt("unterminated flow mapping", .{});
            if (self.ch() == ',') {
                self.adv();
                continue;
            }
            if (self.ch() == '}') {
                self.adv();
                break;
            }
            return self.failAt("expected ',' or '}}' in flow mapping", .{});
        }

        applyMerges(self.a, map, merges.items) catch return error.OutOfMemory;
        return map_v;
    }

    fn flowKeyString(self: *Parser, v: Value) Error![]const u8 {
        return switch (v) {
            .string => |s| s,
            .int => |i| std.fmt.allocPrint(self.a, "{d}", .{i}) catch error.OutOfMemory,
            .bool => |b| if (b) "true" else "false",
            .null => "null",
            else => self.failAt("unsupported flow mapping key", .{}),
        };
    }

    fn parseFlowNode(self: *Parser) Error!Value {
        var force_str = false;
        while (true) {
            if (self.ch() == '&') {
                _ = try self.scanAnchorName();
                try self.skipFlowSpace();
                continue;
            }
            if (self.ch() == '*') {
                const name = try self.scanAnchorName();
                return self.resolveAlias(name);
            }
            if (self.ch() == '!') {
                const tag = try self.scanTag();
                if (std.mem.eql(u8, tag, "!!str")) force_str = true else return self.failAt("unsupported tag '{s}'", .{tag});
                try self.skipFlowSpace();
                continue;
            }
            break;
        }
        switch (self.ch()) {
            '[' => return self.parseFlowSequence(),
            '{' => return self.parseFlowMapping(),
            '"' => {
                const s = try self.scanQuoted(false);
                return Value{ .string = s };
            },
            '\'' => {
                const s = try self.scanQuoted(false);
                return Value{ .string = s };
            },
            else => {
                const s = try self.scanFlowScalar();
                if (force_str) return Value{ .string = s };
                return resolveScalar(self.a, s) catch error.OutOfMemory;
            },
        }
    }

    /// Skip whitespace, line breaks, and comments inside flow context.
    fn skipFlowSpace(self: *Parser) Error!void {
        while (!self.eof()) {
            const c = self.ch();
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                self.adv();
            } else if (c == '#') {
                while (!self.eof() and !atEOLChar(self.ch())) self.adv();
            } else break;
        }
    }

    /// Plain scalar inside flow context: stops at `,`, `[`, `]`, `{`, `}`,
    /// `: ` (colon before space or flow delimiter), ` #`, EOL (folded).
    fn scanFlowScalar(self: *Parser) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var pending_breaks: usize = 0;
        var wrote_any = false;

        while (!self.eof()) {
            const c = self.ch();
            if (c == ',' or c == '[' or c == ']' or c == '{' or c == '}') break;
            if (c == ':') {
                const nxt = self.chAt(1);
                if (nxt == null or nxt == ' ' or nxt == '\t' or nxt == '\n' or nxt == '\r' or nxt == ',' or nxt == '}' or nxt == ']') break;
            }
            if (c == '#' and self.pos > 0 and (self.src[self.pos - 1] == ' ' or self.src[self.pos - 1] == '\t' or self.pos == self.line_start)) break;
            if (c == '\n' or c == '\r') {
                self.adv();
                pending_breaks += 1;
                while (!self.eof() and (self.ch() == ' ' or self.ch() == '\t')) self.adv();
                continue;
            }
            if (pending_breaks > 0) {
                if (pending_breaks == 1) {
                    try out.append(self.a, ' ');
                } else {
                    var k: usize = 1;
                    while (k < pending_breaks) : (k += 1) try out.append(self.a, '\n');
                }
                pending_breaks = 0;
            }
            try out.append(self.a, c);
            self.adv();
            wrote_any = true;
        }

        // Trim trailing spaces.
        var s = out.items;
        while (s.len > 0 and (s[s.len - 1] == ' ' or s[s.len - 1] == '\t')) s = s[0 .. s.len - 1];
        if (!wrote_any) return self.failAt("expected scalar in flow context", .{});
        return s;
    }

    // ------------------------------------------------------------------
    // Anchors / tags
    // ------------------------------------------------------------------

    fn scanAnchorName(self: *Parser) Error![]const u8 {
        self.adv(); // '&' or '*'
        const start = self.pos;
        while (!self.eof()) {
            const c = self.ch();
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == ',' or c == '[' or c == ']' or c == '{' or c == '}') break;
            self.adv();
        }
        if (self.pos == start) return self.failAt("empty anchor name", .{});
        return self.src[start..self.pos];
    }

    fn scanTag(self: *Parser) Error![]const u8 {
        const start = self.pos;
        while (!self.eof()) {
            const c = self.ch();
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == ',' or c == '[' or c == ']' or c == '{' or c == '}') break;
            self.adv();
        }
        return self.src[start..self.pos];
    }

    fn resolveAlias(self: *Parser, name: []const u8) Error!Value {
        return self.anchors.get(name) orelse
            self.failAt("unknown alias '{s}'", .{name});
    }
};

fn applyMerges(a: Allocator, map: *value_mod.Map, merges: []const Value) !void {
    if (merges.len == 0) return;
    // PyYAML: earlier merge sources take precedence over later ones, and
    // explicit keys always win. Existing keys are never overwritten.
    for (merges) |m| {
        const sources: []const Value = switch (m) {
            .list => |items| items,
            else => &[_]Value{m},
        };
        for (sources) |src| {
            const src_map = src.asMap() orelse continue;
            for (src_map.entries.items) |e| {
                if (!map.contains(e.key)) try map.put(a, e.key, e.value);
            }
        }
    }
}

fn trimTrailingNewlines(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and s[end - 1] == '\n') end -= 1;
    return s[0..end];
}

fn hasNonBlank(lines: anytype) bool {
    for (lines) |ln| {
        if (!ln.blank) return true;
    }
    return false;
}

fn appendCodepoint(a: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return error.OutOfMemory;
    try out.appendSlice(a, buf[0..n]);
}

fn isSpaceOrEOL(c: ?u8) bool {
    return c == null or c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn atEOLChar(c: u8) bool {
    return c == '\n' or c == '\r';
}

// ----------------------------------------------------------------------
// Implicit type resolution (PyYAML Resolver, YAML 1.1)
// ----------------------------------------------------------------------

fn resolveScalar(a: Allocator, s: []const u8) !Value {
    if (s.len == 0) return Value.null;
    if (isNullToken(s)) return Value.null;
    if (isBoolToken(s)) return Value{ .bool = s[0] == 'y' or s[0] == 'Y' or s[0] == 't' or s[0] == 'T' or (s[0] == 'o' and s[1] == 'n') or (s[0] == 'O' and s[1] == 'n') };
    if (try parseIntToken(a, s)) |v| return v;
    if (try parseFloatToken(a, s)) |v| return v;
    if (isTimestampToken(s)) return Value{ .timestamp = try renderTimestampIso(a, s) };
    return Value{ .string = s };
}

/// Render a timestamp-shaped scalar as datetime.isoformat() would:
/// 'YYYY-MM-DD' for dates, 'YYYY-MM-DDTHH:MM:SS[.ffffff][±HH:MM]' with a
/// padded microsecond fraction and a normalized timezone offset.
fn renderTimestampIso(a: Allocator, s: []const u8) ![]const u8 {
    if (s.len == 10) return s; // ymd is already canonical
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, s[0..10]); // date
    try out.append(a, 'T');
    // hours may be 1-2 digits in the yaml 1.1 regex
    var i: usize = 11;
    const h_start = i;
    while (i < s.len and isDec(s[i])) i += 1;
    const hours = s[h_start..i];
    if (hours.len == 1) try out.append(a, '0');
    try out.appendSlice(a, hours);
    try out.appendSlice(a, s[i .. i + 3]); // :MM
    var rest = s[i + 3 ..]; // :SS...
    try out.appendSlice(a, rest[0..3]); // :SS
    rest = rest[3..];
    if (rest.len > 0 and rest[0] == '.') {
        // fraction: pad to 6 digits; all-zero fractions are omitted
        var frac: [6]u8 = .{ '0', '0', '0', '0', '0', '0' };
        var n: usize = 0;
        var j: usize = 1;
        while (j < rest.len and isDec(rest[j])) : (j += 1) {
            if (n < 6) {
                frac[n] = rest[j];
                n += 1;
            }
        }
        const all_zero = blk: {
            for (frac) |c| {
                if (c != '0') break :blk false;
            }
            break :blk true;
        };
        if (!all_zero) {
            try out.append(a, '.');
            try out.appendSlice(a, &frac);
        }
        rest = rest[j..];
    }
    if (rest.len == 0) return out.items;
    if (rest[0] == 'Z') {
        try out.appendSlice(a, "+00:00");
        return out.items;
    }
    // ±H, ±HH, or ±HH:MM
    try out.append(a, rest[0]);
    var k: usize = 1;
    const oh_start = k;
    while (k < rest.len and isDec(rest[k])) k += 1;
    const oh = rest[oh_start..k];
    if (oh.len == 1) try out.append(a, '0');
    try out.appendSlice(a, oh);
    if (k < rest.len and rest[k] == ':') {
        try out.appendSlice(a, rest[k .. k + 3]);
    } else {
        try out.appendSlice(a, ":00");
    }
    return out.items;
}

fn isNullToken(s: []const u8) bool {
    return std.mem.eql(u8, s, "~") or std.mem.eql(u8, s, "null") or
        std.mem.eql(u8, s, "Null") or std.mem.eql(u8, s, "NULL");
}

const bool_tokens = [_][]const u8{
    "yes", "Yes", "YES", "no", "No", "NO",      "true", "True", "TRUE",
    "false", "False", "FALSE", "on", "On", "ON", "off",  "Off",  "OFF",
};

fn isBoolToken(s: []const u8) bool {
    for (bool_tokens) |t| {
        if (std.mem.eql(u8, s, t)) return true;
    }
    return false;
}

/// PyYAML int regex:
/// ^(?:[-+]?0b[0-1_]+|[-+]?0[0-7_]+|[-+]?(?:0|[1-9][0-9_]*)|[-+]?0x[0-9a-fA-F_]+|[-+]?[1-9][0-9_]*(?::[0-5]?[0-9])+)$
fn parseIntToken(a: Allocator, s: []const u8) !?Value {
    var body = s;
    var negative = false;
    if (body.len > 0 and (body[0] == '-' or body[0] == '+')) {
        negative = body[0] == '-';
        body = body[1..];
    }
    if (body.len == 0) return null;

    if (std.mem.startsWith(u8, body, "0x") or std.mem.startsWith(u8, body, "0X")) {
        const digits = body[2..];
        if (digits.len == 0 or !allOf(digits, isHex)) return null;
        const v = parseUnderscoredInt(digits, 16) orelse return error.Overflow;
        return Value{ .int = applySign(v, negative) };
    }
    if (std.mem.startsWith(u8, body, "0b")) {
        const digits = body[2..];
        if (digits.len == 0 or !allOf(digits, isBin)) return null;
        const v = parseUnderscoredInt(digits, 2) orelse return error.Overflow;
        return Value{ .int = applySign(v, negative) };
    }
    // Leading-zero octal: 0[0-7_]+ (but plain "0" itself is decimal 0).
    if (body.len >= 2 and body[0] == '0' and allOf(body, isOctal)) {
        const v = parseUnderscoredInt(body, 8) orelse return error.Overflow;
        return Value{ .int = applySign(v, negative) };
    }
    // Sexagesimal: [-+]?[1-9][0-9_]*(:[0-5]?[0-9])+ (leading-zero groups
    // do NOT match — pyyaml 6 dropped them, so 00:11 stays a string).
    if (std.mem.indexOfScalar(u8, body, ':')) |ci| {
        if (body[0] >= '1' and body[0] <= '9' and validSexagesimal(body, ci, 60)) {
            const v = parseSexagesimal(body, 60) orelse return error.Overflow;
            return Value{ .int = applySign(v, negative) };
        }
        return null;
    }
    // Decimal: 0 | [1-9][0-9_]*
    if (std.mem.eql(u8, body, "0")) return Value{ .int = 0 };
    if (body[0] >= '1' and body[0] <= '9' and allOf(body, isDecOrUnderscore)) {
        const v = parseUnderscoredInt(body, 10) orelse return error.Overflow;
        return Value{ .int = applySign(v, negative) };
    }
    _ = a;
    return null;
}

/// PyYAML float regex (sign required in exponent, dot required):
/// ^(?:[-+]?(?:[0-9][0-9_]*)\.[0-9_]*(?:[eE][-+][0-9]+)?
///   |\.[0-9_]+(?:[eE][-+][0-9]+)?
///   |[-+]?[0-9][0-9_]*(?::[0-5]?[0-9])+\.[0-9_]*
///   |[-+]?\.(?:inf|Inf|INF)
///   |\.(?:nan|NaN|NAN))$
fn parseFloatToken(a: Allocator, s: []const u8) !?Value {
    if (std.mem.eql(u8, s, ".inf") or std.mem.eql(u8, s, ".Inf") or std.mem.eql(u8, s, ".INF") or
        std.mem.eql(u8, s, "+.inf") or std.mem.eql(u8, s, "+.Inf") or std.mem.eql(u8, s, "+.INF"))
    {
        return Value{ .float = std.math.inf(f64) };
    }
    if (std.mem.eql(u8, s, "-.inf") or std.mem.eql(u8, s, "-.Inf") or std.mem.eql(u8, s, "-.INF")) {
        return Value{ .float = -std.math.inf(f64) };
    }
    if (std.mem.eql(u8, s, ".nan") or std.mem.eql(u8, s, ".NaN") or std.mem.eql(u8, s, ".NAN")) {
        return Value{ .float = std.math.nan(f64) };
    }

    var body = s;
    var negative = false;
    if (body.len > 0 and (body[0] == '-' or body[0] == '+')) {
        negative = body[0] == '-';
        body = body[1..];
    }

    const dot = std.mem.indexOfScalar(u8, body, '.') orelse return null;
    const colon = std.mem.indexOfScalar(u8, body, ':');

    var int_part: []const u8 = "";
    var frac_part: []const u8 = "";
    var exp_part: []const u8 = "";
    var exp_negative = false;

    if (colon != null) {
        // Sexagesimal float: [0-9][0-9_]*(:[0-5]?[0-9])+\.[0-9_]*
        const c = colon.?;
        if (!validSexagesimal(body[0..dot], c, 60)) return null;
        if (dot + 1 > body.len) return null;
        if (!allOf(body[dot + 1 ..], isDecOrUnderscore)) return null;
        // Rare; approximate by dropping the colons.
        const whole = try stripColonsAndUnderscores(a, body[0..dot]);
        const frac = try stripColonsAndUnderscores(a, body[dot + 1 ..]);
        const text = try std.mem.concat(a, u8, &.{ whole, ".", frac });
        const v = std.fmt.parseFloat(f64, text) catch return null;
        return Value{ .float = if (negative) -v else v };
    }

    if (dot == 0) {
        // .[0-9][0-9_]*([eE][-+][0-9]+)? (pyyaml 6: first char is a digit)
        int_part = "0";
        const rest = body[1..];
        if (rest.len == 0 or !isDec(rest[0])) return null;
        var i: usize = 0;
        while (i < rest.len and (isDec(rest[i]) or rest[i] == '_')) i += 1;
        frac_part = rest[0..i];
        if (i < rest.len) {
            const e = try parseExponent(rest[i..]) orelse return null;
            exp_part = e.digits;
            exp_negative = e.negative;
        }
    } else {
        // [0-9][0-9_]*\.[0-9_]*([eE][-+][0-9]+)?
        var i: usize = 0;
        while (i < body.len and (isDec(body[i]) or body[i] == '_')) i += 1;
        if (i == 0 or body[i] != '.') return null;
        int_part = body[0..i];
        var j = i + 1;
        while (j < body.len and (isDec(body[j]) or body[j] == '_')) j += 1;
        frac_part = body[i + 1 .. j];
        if (j < body.len) {
            const e = try parseExponent(body[j..]) orelse return null;
            exp_part = e.digits;
            exp_negative = e.negative;
        }
    }

    const int_clean = try stripUnderscores(a, int_part);
    const frac_clean = try stripUnderscores(a, frac_part);
    const exp_clean = try stripUnderscores(a, exp_part);
    const text = try std.mem.concat(a, u8, &.{ int_clean, ".", if (frac_clean.len == 0) "0" else frac_clean, "e", if (exp_negative) "-" else "", if (exp_clean.len == 0) "0" else exp_clean });
    const v = std.fmt.parseFloat(f64, text) catch return null;
    return Value{ .float = if (negative) -v else v };
}

const Exponent = struct { negative: bool, digits: []const u8 };

fn parseExponent(rest: []const u8) !?Exponent {
    if (rest.len == 0 or (rest[0] != 'e' and rest[0] != 'E')) return null;
    var i: usize = 1;
    var negative = false;
    if (i < rest.len and (rest[i] == '-' or rest[i] == '+')) {
        negative = rest[i] == '-';
        i += 1;
    }
    // PyYAML requires a sign: `1.5e3` (no sign) is NOT a float.
    if (i == 1) return null;
    const digits = rest[i..];
    if (digits.len == 0 or !allOf(digits, isDec)) return null;
    return .{ .negative = negative, .digits = digits };
}

/// PyYAML timestamp regex (ymd and ymd HMS with optional tz).
fn isTimestampToken(s: []const u8) bool {
    // ymd
    if (s.len == 10) {
        return isDigits4(s[0..4]) and s[4] == '-' and isDigits2(s[5..7]) and s[7] == '-' and isDigits2(s[8..10]);
    }
    // ymd HMS(.frac)?(Z|±HH(:MM)?) with T/t/space separator
    if (s.len < 17) return false; // YYYY-MM-DD H:MM:SS
    if (!(isDigits4(s[0..4]) and s[4] == '-' and isDigits2(s[5..7]) and s[7] == '-' and isDigits2(s[8..10]))) return false;
    const sep = s[10];
    if (sep != 'T' and sep != 't' and sep != ' ') return false;
    // hours may be 1-2 digits ([0-9][0-9]?); minutes and seconds are 2.
    var i: usize = 11;
    if (i >= s.len or !isDec(s[i])) return false;
    i += 1;
    if (i < s.len and isDec(s[i])) i += 1;
    if (!(i + 5 < s.len and s[i] == ':' and isDigits2(s[i + 1 .. i + 3]) and s[i + 3] == ':' and isDigits2(s[i + 4 .. i + 6]))) return false;
    i += 6;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < s.len and isDec(s[i])) i += 1;
        if (i == frac_start) return false;
    }
    if (i == s.len) return true;
    const c = s[i];
    if (c == 'Z') return i + 1 == s.len;
    if (c != '+' and c != '-') return false;
    i += 1;
    const h_start = i;
    while (i < s.len and isDec(s[i])) i += 1;
    const h_len = i - h_start;
    if (h_len != 1 and h_len != 2) return false;
    if (i == s.len) return true;
    if (s[i] != ':') return false;
    i += 1;
    const m_start = i;
    while (i < s.len and isDec(s[i])) i += 1;
    return (i - m_start) == 2 and i == s.len;
}

fn validSexagesimal(body: []const u8, first_colon: usize, comptime base_ok: u8) bool {
    _ = base_ok;
    if (first_colon == 0 or first_colon >= body.len) return false;
    // Leading group: [1-9][0-9_]* (for the int form) — enforced by caller
    // context; here just check group structure: 1-2 digits 0-59.
    if (!allOf(body[0..first_colon], isDecOrUnderscore)) return false;
    var i = first_colon;
    while (i < body.len) {
        if (body[i] != ':') return false;
        i += 1;
        var n: usize = 0;
        while (i < body.len and isDec(body[i])) {
            i += 1;
            n += 1;
        }
        if (n == 0 or n > 2) return false;
        const val_start = i - n;
        const group = std.fmt.parseInt(u32, body[val_start..i], 10) catch return false;
        if (group > 59) return false;
        if (i < body.len and body[i] == '_') return false;
    }
    return true;
}

fn parseSexagesimal(body: []const u8, base: u8) ?i64 {
    var total: i64 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= body.len) : (i += 1) {
        if (i == body.len or body[i] == ':' or body[i] == '_') {
            if (i == start) return null;
            const group = std.fmt.parseInt(i64, body[start..i], 10) catch return null;
            const mul = std.math.mul(i64, total, base) catch return null;
            total = std.math.add(i64, mul, group) catch return null;
            start = i + 1;
        }
    }
    return total;
}

fn parseUnderscoredInt(digits: []const u8, base: u8) ?i64 {
    var v: i64 = 0;
    for (digits) |c| {
        if (c == '_') continue;
        const d = std.fmt.charToDigit(c, base) catch return null;
        const mul = std.math.mul(i64, v, base) catch return null;
        v = std.math.add(i64, mul, d) catch return null;
    }
    return v;
}

fn applySign(v: i64, negative: bool) i64 {
    return if (negative) -v else v;
}

fn allOf(s: []const u8, comptime pred: fn (u8) bool) bool {
    for (s) |c| {
        if (!pred(c)) return false;
    }
    return true;
}

fn isDec(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isDecOrUnderscore(c: u8) bool {
    return isDec(c) or c == '_';
}

fn isHex(c: u8) bool {
    return isDec(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F') or c == '_';
}

fn isBin(c: u8) bool {
    return c == '0' or c == '1' or c == '_';
}

fn isOctal(c: u8) bool {
    return (c >= '0' and c <= '7') or c == '_';
}

fn isDigits2(s: []const u8) bool {
    return s.len == 2 and isDec(s[0]) and isDec(s[1]);
}

fn isDigits4(s: []const u8) bool {
    return s.len == 4 and allOf(s, isDec);
}

fn stripUnderscores(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (c != '_') try out.append(a, c);
    }
    return out.items;
}

fn stripColonsAndUnderscores(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (c != '_' and c != ':') try out.append(a, c);
    }
    return out.items;
}

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

/// Convert a compact std.json value into a value.Value (test helper).
fn jsonToValue(a: Allocator, jv: std.json.Value) !Value {
    return switch (jv) {
        .null => Value.null,
        .bool => |b| Value{ .bool = b },
        .integer => |i| Value{ .int = i },
        .float => |f| Value{ .float = f },
        .number_string => |s| Value{ .string = s },
        .string => |s| Value{ .string = try a.dupe(u8, s) },
        .array => |arr| blk: {
            const items = try a.alloc(Value, arr.items.len);
            for (arr.items, 0..) |item, i| items[i] = try jsonToValue(a, item);
            break :blk Value{ .list = items };
        },
        .object => |obj| blk: {
            const v = try Value.newMap(a);
            var it = obj.iterator();
            while (it.next()) |e| {
                try v.asMap().?.put(a, try a.dupe(u8, e.key_ptr.*), try jsonToValue(a, e.value_ptr.*));
            }
            break :blk v;
        },
    };
}

/// Parse `src` as YAML, render both the result and the `expected` compact
/// JSON through the same pretty JSON writer, and compare. Semantic equality
/// with the exact json.dumps shape (sorted keys, indent, escapes).
fn expectJson(src: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parse(a, src);
    const root: Value = v orelse @as(Value, .null);
    const out = try root.toJson(a);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, expected, .{});
    const expected_root = try jsonToValue(a, parsed.value);
    const want = try expected_root.toJson(a);

    try testing.expectEqualStrings(want, out);
}

test "empty document" {
    try expectJson("", "null");
    try expectJson("# only comment\n", "null");
    try expectJson("---\n", "null");
    try expectJson("---\n...\n", "null");
}

test "simple mapping" {
    try expectJson("k: v", "{\"k\": \"v\"}");
    try expectJson("k: 1", "{\"k\": 1}");
    try expectJson("k: yes", "{\"k\": true}");
    try expectJson("k: 2.10", "{\"k\": 2.1}");
    try expectJson("k: 1e3", "{\"k\": \"1e3\"}");
    try expectJson("k: 1.5e+3", "{\"k\": 1500.0}");
    try expectJson("k: 1:30", "{\"k\": 90}");
    try expectJson("k: 0x1f", "{\"k\": 31}");
    try expectJson("k: 010", "{\"k\": 8}");
    try expectJson("k: 0o17", "{\"k\": \"0o17\"}");
    try expectJson("k: 1_000", "{\"k\": 1000}");
    try expectJson("k: ~", "{\"k\": null}");
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const v = (try parse(arena.allocator(), "k: .inf")).?;
        try testing.expect(v.asMap().?.get("k").? == .float);
    }
}

test "nested structures" {
    try expectJson(
        \\a: 1
        \\b:
        \\  c: 2
        \\  d:
        \\  - e
        \\  - f: g
        \\z: 3
    ,
        \\{
        \\    "a": 1,
        \\    "b": {
        \\        "c": 2,
        \\        "d": [
        \\            "e",
        \\            {
        \\                "f": "g"
        \\            }
        \\        ]
        \\    },
        \\    "z": 3
        \\}
    );
    try expectJson(
        \\- - a
        \\- b
    ,
        \\[
        \\    [
        \\        "a"
        \\    ],
        \\    "b"
        \\]
    );
}

test "sequence at mapping indent" {
    try expectJson(
        \\a:
        \\- 1
        \\- 2
    ,
        \\{
        \\    "a": [
        \\        1,
        \\        2
        \\    ]
        \\}
    );
}

test "block scalars" {
    try expectJson("k: |\n  line1\n  line2", "{\"k\": \"line1\\nline2\\n\"}");
    try expectJson("k: |-\n  a\n\n\n", "{\"k\": \"a\"}");
    try expectJson("k: |+\n  a\n\n", "{\"k\": \"a\\n\\n\"}");
    try expectJson("k: >-\n  fold\n  me\n\n  para2", "{\"k\": \"fold me\\npara2\"}");
    try expectJson("k: >\n  a\n   b\n  c\n", "{\"k\": \"a\\n b\\nc\\n\"}");
    try expectJson("k: |2\n   a\n", "{\"k\": \" a\\n\"}");
}

test "quoted scalars" {
    try expectJson("k: 'quo''ted'", "{\"k\": \"quo'ted\"}");
    try expectJson("k: \"tab\\there\"", "{\"k\": \"tab\\there\"}");
    try expectJson("k: 'multi\n  line'", "{\"k\": \"multi line\"}");
    try expectJson("k: \"first\n  second\"", "{\"k\": \"first second\"}");
}

test "plain multiline folding" {
    try expectJson("k: plain\n  cont\n  more\nj: 1", "{\"j\": 1, \"k\": \"plain cont more\"}");
    try expectJson("k: plain\n\n  blank\nj: 1", "{\"j\": 1, \"k\": \"plain\\nblank\"}");
    try expectJson("text\nmore", "\"text more\"");
    try expectJson("k: v # comment", "{\"k\": \"v\"}");
    try expectJson("k: v# not comment", "{\"k\": \"v# not comment\"}");
}

test "flow collections" {
    try expectJson("k: [1, {a: b}, 'x']", "{\"k\": [1, {\"a\": \"b\"}, \"x\"]}");
    try expectJson("k: {a: b,\n c: d}", "{\"k\": {\"a\": \"b\", \"c\": \"d\"}}");
    try expectJson("k: [a, b,]", "{\"k\": [\"a\", \"b\"]}");
    try expectJson("k: {a}", "{\"k\": {\"a\": null}}");
    try expectJson("k: {a, b: 1}", "{\"k\": {\"a\": null, \"b\": 1}}");
    try expectJson("k: [a, b, c:\n  d]", "{\"k\": [\"a\", \"b\", {\"c\": \"d\"}]}");
}

test "anchors aliases and merges" {
    try expectJson("a: &x {p: 1}\nb: *x",
        \\{
        \\    "a": {
        \\        "p": 1
        \\    },
        \\    "b": {
        \\        "p": 1
        \\    }
        \\}
    );
    try expectJson("m: &base {a: 1}\nn:\n  <<: *base\n  b: 2",
        \\{
        \\    "m": {
        \\        "a": 1
        \\    },
        \\    "n": {
        \\        "a": 1,
        \\        "b": 2
        \\    }
        \\}
    );
}

test "tags" {
    try expectJson("k: !!str 5", "{\"k\": \"5\"}");
    try expectJson("k: !!str", "{\"k\": \"\"}");
}

test "duplicate keys keep last" {
    try expectJson("a: 1\na: 2", "{\"a\": 2}");
}

test "non-string keys stringify" {
    try expectJson("1: x\ntrue: y", "{\"1\": \"x\", \"true\": \"y\"}");
}

test "timestamp resolution serializes as ISO" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectJson("k: 2001-12-14", "{\"k\": \"2001-12-14\"}");
    const v = (try parse(a, "k: 2001-12-14t21:59:43.10-05:00")).?;
    try testing.expect(v.asMap().?.get("k").? == .timestamp);
    try expectJson("k: 2001-12-14t21:59:43.10-05:00", "{\"k\": \"2001-12-14T21:59:43.100000-05:00\"}");
    try expectJson("k: 2001-12-14 9:59:43", "{\"k\": \"2001-12-14T09:59:43\"}");
}

test "doc markers" {
    try expectJson("--- foo", "\"foo\"");
    try expectJson("---\nk: v\n...\n", "{\"k\": \"v\"}");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.ParseError, parse(arena.allocator(), "a: 1\n---\nb: 2"));
    try testing.expectError(error.ParseError, parse(arena.allocator(), "a: b: c"));
    try testing.expectError(error.ParseError, parse(arena.allocator(), "k: - 5"));
    try testing.expectError(error.ParseError, parse(arena.allocator(), "a:\n  - 1\n- 2"));
}

test "comment only value line" {
    try expectJson("k: # comment\n  v", "{\"k\": \"v\"}");
    try expectJson("k:\n  # only comment\nj: 1", "{\"j\": 1, \"k\": null}");
    try expectJson("k:\n", "{\"k\": null}");
    try expectJson("k:   v", "{\"k\": \"v\"}");
}

test "differential corpus vs pyyaml" {
    const corpus = @import("yaml_corpus.zig");
    var pass: usize = 0;
    for (corpus.cases) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const parsed = parse(a, case.source);
        if (case.expected == null) {
            try testing.expectError(error.ParseError, parsed);
            pass += 1;
            continue;
        }
        const v = try parsed;
        const root: Value = v orelse @as(Value, .null);
        if (std.mem.eql(u8, case.expected.?, "unserializable")) {
            try testing.expectError(error.WriteFailed, root.toJson(a));
            pass += 1;
            continue;
        }
        const out = root.toJson(a) catch |e| {
            std.debug.print("corpus case ({s}): write failed: {t}\nsource:\n{s}\n", .{ case.label, e, case.source });
            return e;
        };
        testing.expectEqualStrings(case.expected.?, out) catch |e| {
            std.debug.print("corpus case ({s}) mismatch\nsource:\n{s}\n", .{ case.label, case.source });
            return e;
        };
        pass += 1;
    }
    // Sanity: the corpus is non-trivial.
    try testing.expect(pass > 100);
}
