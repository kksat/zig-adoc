//! Static extraction of plugin docstrings from Python module source.
//!
//! Mirrors `ansible.parsing.plugin_docs.read_docstring_from_python_file`:
//! module-level `ast.Assign` statements whose target is a bare `Name` in
//! {DOCUMENTATION, EXAMPLES, RETURN, ANSIBLE_METADATA} are evaluated with
//! `ast.literal_eval` semantics. String constants are returned as raw text
//! (the caller YAML-parses them); dict/list/tuple literals are converted to
//! `value.Value` directly.
//!
//! Like the Python original, processing stops at the first assignment that
//! cannot be evaluated (f-strings, names, calls, ...): assignments seen
//! before it keep their values, later ones are never seen (`aborted`).
//!
//! Only the last assignment to a name wins (ordinary module execution
//! order). Annotated assignments (`X: dict = {...}`) do not count — they
//! are `ast.AnnAssign`, not `ast.Assign`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const value_mod = @import("value.zig");
const Value = value_mod.Value;

pub const Error = error{ OutOfMemory, Unsupported };

pub const Entry = struct {
    /// Raw string content when the assignment was a string/bytes constant
    /// (possibly an implicit concatenation of literals).
    text: ?[]const u8 = null,
    /// Parsed value when the assignment was a dict/list/tuple/scalar
    /// literal (the `ast.literal_eval` path).
    literal: ?Value = null,
};

pub const Docstrings = struct {
    documentation: Entry = .{},
    examples: Entry = .{},
    returndocs: Entry = .{},
    metadata: Entry = .{},
    /// Processing stopped early: a matching assignment could not be
    /// evaluated. Entries filled before that point are kept.
    aborted: bool = false,

    fn entryFor(self: *Docstrings, name: []const u8) ?*Entry {
        if (std.mem.eql(u8, name, "DOCUMENTATION")) return &self.documentation;
        if (std.mem.eql(u8, name, "EXAMPLES")) return &self.examples;
        if (std.mem.eql(u8, name, "RETURN")) return &self.returndocs;
        if (std.mem.eql(u8, name, "ANSIBLE_METADATA")) return &self.metadata;
        return null;
    }
};

const names = [_][]const u8{ "DOCUMENTATION", "EXAMPLES", "RETURN", "ANSIBLE_METADATA" };

/// Extract docstrings from Python source text (UTF-8, BOM tolerated).
/// Never fails on unparseable Python — like the Python original, an
/// unparseable module simply yields no docstrings.
pub fn extract(a: Allocator, source: []const u8) Error!Docstrings {
    var src = source;
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) src = src[3..];

    var result = Docstrings{};
    var p = PyParser{ .a = a, .src = src, .pos = 0, .line = 1 };

    while (true) {
        p.skipBlankAndComments() catch return result;
        if (p.eof()) break;

        const indent = p.lineIndent();
        if (indent > 0) {
            // Stray indented line at top level (should not happen in valid
            // Python); skip the logical line.
            p.skipLogicalLine() catch return result;
            continue;
        }

        // Read the statement head: NAME [', ' targets...] '=' expr, or a
        // compound statement header, or an expression statement.
        const name_start = p.pos;
        const name = p.readName() catch {
            // Not a name (e.g. '(' expression, '}' garbage): skip the line.
            p.pos = name_start;
            p.skipLogicalLine() catch return result;
            continue;
        };
        if (name.len == 0) {
            p.skipLogicalLine() catch return result;
            continue;
        }

        p.skipSpaces();
        if (p.peek() == ':') {
            // Annotated assignment or compound header; skip whole statement
            // (and its block for compound keywords).
            if (isCompoundKeyword(name)) {
                p.skipBlock() catch return result;
            } else {
                p.skipLogicalLine() catch return result;
            }
            continue;
        }
        if (p.peek() == '=') {
            // Assignment (possibly chained: a = b = value, possibly with
            // tuple targets, which are ignored like the Python original).
            var targets: std.ArrayList([]const u8) = .empty;
            defer targets.deinit(a);
            var target_name = name;
            while (true) {
                if (target_name.len == 0) break;
                try targets.append(a, target_name);
                // consume '='
                p.adv();
                p.skipSpaces();
                if (p.eof() or p.atEOL()) break;
                const nxt = p.peekNameOrExpr();
                if (nxt) |n2| {
                    // chained target: NAME =
                    target_name = n2;
                    continue;
                }
                break;
            }
            // parse the value expression
            const val = p.parseLiteralValue() catch {
                // Aborted (per Python semantics) — keep partial results.
                if (anyDocName(targets.items)) result.aborted = true;
                return result;
            };
            const is_doc = anyDocName(targets.items);
            if (is_doc and val == .other) {
                result.aborted = true;
                return result;
            }
            if (is_doc) {
                // The expression must be complete: anything other than a
                // comment until end of line means a binop/call/trailing
                // statement, which ast.literal_eval would reject.
                p.skipSpaces();
                if (!p.eof() and p.peek() == '#') {
                    while (!p.eof() and p.peek() != '\n') p.adv();
                }
                if (!p.eof() and !p.atEOL()) {
                    result.aborted = true;
                    return result;
                }
                for (targets.items) |t| {
                    if (result.entryFor(t)) |e| try assignEntry(e, val);
                }
            }
            // finish the logical line (trailing content is skipped for
            // non-doc assignments)
            p.skipLogicalLine() catch return result;
            continue;
        }

        // Some other statement (expression, decorated, etc.): skip; for
        // compound keywords skip the whole block.
        if (isCompoundKeyword(name)) {
            p.skipBlock() catch return result;
        } else {
            p.pos = name_start;
            p.skipLogicalLine() catch return result;
        }
    }

    return result;
}

const CompoundKeyword = std.StaticStringMap(void).initComptime(.{
    .{ "if", {} },      .{ "while", {} },  .{ "for", {} },   .{ "try", {} },
    .{ "with", {} },    .{ "def", {} },    .{ "class", {} },
});

fn isCompoundKeyword(name: []const u8) bool {
    return CompoundKeyword.has(name);
}

fn anyDocName(targets: []const []const u8) bool {
    for (targets) |t| {
        for (names) |n| {
            if (std.mem.eql(u8, t, n)) return true;
        }
    }
    return false;
}

fn assignEntry(e: *Entry, val: ParsedValue) !void {
    switch (val) {
        .string => |s| {
            // Last assignment wins.
            e.text = s;
            e.literal = null;
        },
        .literal => |v| {
            e.literal = v;
            e.text = null;
        },
        .other => unreachable,
    }
}

/// Value of a parsed expression: constant string, literal container, or
/// "other" (not literal_eval-able).
const ParsedValue = union(enum) {
    string: []const u8,
    literal: Value,
    other,
};

const PyParser = struct {
    a: Allocator,
    src: []const u8,
    pos: usize,
    line: usize,

    fn eof(p: *PyParser) bool {
        return p.pos >= p.src.len;
    }

    fn peek(p: *PyParser) u8 {
        return p.src[p.pos];
    }

    fn peekAt(p: *PyParser, off: usize) ?u8 {
        if (p.pos + off >= p.src.len) return null;
        return p.src[p.pos + off];
    }

    fn adv(p: *PyParser) void {
        if (p.eof()) return;
        if (p.src[p.pos] == '\n') p.line += 1;
        p.pos += 1;
    }

    fn atEOL(p: *PyParser) bool {
        return p.eof() or p.peek() == '\n' or p.peek() == '\r';
    }

    fn skipSpaces(p: *PyParser) void {
        while (!p.eof() and (p.peek() == ' ' or p.peek() == '\t')) p.adv();
    }

    fn lineIndent(p: *PyParser) usize {
        var i = p.pos;
        while (i > 0 and p.src[i - 1] != '\n') i -= 1;
        return p.pos - i;
    }

    fn readName(p: *PyParser) ![]const u8 {
        if (p.eof() or !isIdentStart(p.peek())) return p.src[p.pos..p.pos];
        const start = p.pos;
        while (!p.eof() and isIdentChar(p.peek())) p.adv();
        return p.src[start..p.pos];
    }

    /// If the cursor is at `NAME =` (chained assignment target), consume the
    /// name and return it; cursor then sits on the '='. Returns null when
    /// the next tokens are not of that shape (cursor unmoved).
    fn peekNameOrExpr(p: *PyParser) ?[]const u8 {
        const save = p.pos;
        if (p.eof() or !isIdentStart(p.peek())) return null;
        const start = p.pos;
        while (!p.eof() and isIdentChar(p.peek())) p.adv();
        const name = p.src[start..p.pos];
        p.skipSpaces();
        if (!p.eof() and p.peek() == '=' and p.peekAt(1) != '=') {
            return name;
        }
        p.pos = save;
        return null;
    }

    /// Skip whitespace, newlines, and comments until real content.
    fn skipBlankAndComments(p: *PyParser) !void {
        while (!p.eof()) {
            const c = p.peek();
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c) {
                p.adv();
            } else if (c == '\\') {
                // line continuation
                p.adv();
                if (!p.eof() and p.peek() == '\r') p.adv();
                if (!p.eof() and p.peek() == '\n') p.adv();
            } else if (c == '#') {
                while (!p.eof() and p.peek() != '\n') p.adv();
            } else {
                return;
            }
        }
    }

    /// Skip one logical line (statement or expression), honoring strings,
    /// brackets, comments, and continuations. Leaves the cursor at the start
    /// of the next line (or EOF). Returns error on unterminated constructs.
    fn skipLogicalLine(p: *PyParser) error{ Unterminated, OutOfMemory }!void {
        var depth: usize = 0;
        while (!p.eof()) {
            const c = p.peek();
            if (c == '#') {
                while (!p.eof() and p.peek() != '\n') p.adv();
                continue;
            }
            if (c == '"' or c == '\'') {
                _ = p.scanString() catch return error.Unterminated;
                continue;
            }
            // string prefix?
            if (isIdentStart(c)) {
                const save = p.pos;
                const name = p.readName() catch unreachable;
                if (p.stringPrefixKind(name) != null and !p.eof() and (p.peek() == '"' or p.peek() == '\'')) {
                    _ = p.scanString() catch {
                        p.pos = save;
                        return error.Unterminated;
                    };
                } else {
                    p.pos = save;
                    p.adv(); // consume one ident char
                }
                continue;
            }
            if (c == '(' or c == '[' or c == '{') {
                depth += 1;
                p.adv();
                continue;
            }
            if (c == ')' or c == ']' or c == '}') {
                if (depth > 0) depth -= 1;
                p.adv();
                continue;
            }
            if (c == '\\') {
                p.adv();
                if (!p.eof() and p.peek() == '\r') p.adv();
                if (!p.eof() and p.peek() == '\n') p.adv();
                continue;
            }
            if (c == '\n' or c == '\r') {
                p.adv();
                if (depth == 0) return;
                continue;
            }
            p.adv();
        }
    }

    /// Skip a compound statement: header logical line plus its indented
    /// body (any logical line with indent > 0). The cursor is left at the
    /// start of the first line with indent 0 (or EOF).
    fn skipBlock(p: *PyParser) error{ Unterminated, OutOfMemory }!void {
        try p.skipLogicalLine();
        while (!p.eof()) {
            // Cursor is at a line start here.
            var i = p.pos;
            while (i < p.src.len and (p.src[i] == ' ' or p.src[i] == '\t' or p.src[i] == '\r')) i += 1;
            if (i >= p.src.len) return;
            if (p.src[i] == '\n') {
                p.pos = i + 1;
                p.line += 1;
                continue;
            }
            if (p.src[i] == '#') {
                p.pos = i;
                while (!p.eof() and p.peek() != '\n') p.adv();
                continue;
            }
            const indent = i - p.pos;
            if (indent == 0) return;
            p.pos = i;
            try p.skipLogicalLine();
        }
    }

    const PrefixKind = enum { str, bytes, raw, raw_bytes, fstring };

    /// Given an identifier directly followed by a quote, classify it as a
    /// string prefix; null when it is not a prefix.
    fn stringPrefixKind(p: *PyParser, name: []const u8) ?PrefixKind {
        _ = p;
        if (name.len == 0 or name.len > 2) return null;
        var has_r = false;
        var has_b = false;
        var has_f = false;
        var has_u = false;
        for (name) |c0| {
            const c = std.ascii.toLower(c0);
            switch (c) {
                'r' => has_r = true,
                'b' => has_b = true,
                'f' => has_f = true,
                'u' => has_u = true,
                else => return null,
            }
        }
        if (name.len == 2 and has_u) return null; // u cannot combine
        if (has_f) return .fstring;
        if (has_r and has_b) return .raw_bytes;
        if (has_r) return .raw;
        if (has_b) return .bytes;
        if (has_u) return .str;
        return .str; // single 'r'? handled above; single others
    }

    /// Scan a string literal starting at the quote, discarding its
    /// content: advance past the closing quote without materializing
    /// anything (used when skipping statements).
    fn scanString(p: *PyParser) error{ Unterminated, OutOfMemory }!void {
        _ = p.scanStringEnd() catch |e| switch (e) {
            error.Unterminated => return error.Unterminated,
            error.UnsupportedEscape => return error.OutOfMemory,
        };
    }

    /// Advance from the opening quote to just past the closing quote.
    /// Returns the content span and whether any backslash appeared in it
    /// (the caller decides how to decode). Raw-prefix semantics (backslash
    /// kept, quote still escapable) are the caller's concern; here a
    /// backslash always shields the following character.
    fn scanStringEnd(p: *PyParser) error{ Unterminated, UnsupportedEscape }!SpanInfo {
        const quote = p.peek();
        var triple = false;
        if (p.peekAt(1) == quote and p.peekAt(2) == quote) triple = true;
        p.adv();
        if (triple) {
            p.adv();
            p.adv();
        }
        const content_start = p.pos;
        var saw_backslash = false;
        while (true) {
            if (p.eof()) return error.Unterminated;
            const c = p.peek();
            if (c == quote) {
                if (!triple) {
                    p.adv();
                    return .{ .start = content_start, .end = p.pos - 1, .saw_backslash = saw_backslash };
                }
                if (p.peekAt(1) == quote and p.peekAt(2) == quote) {
                    const content_end = p.pos;
                    p.adv();
                    p.adv();
                    p.adv();
                    return .{ .start = content_start, .end = content_end, .saw_backslash = saw_backslash };
                }
                p.adv();
                continue;
            }
            if (!triple and (c == '\n' or c == '\r')) return error.Unterminated;
            if (c == '\\') {
                saw_backslash = true;
                p.adv();
                if (p.eof()) return error.Unterminated;
                // the escaped character never terminates the literal; for
                // span-copy purposes (saw_backslash is then true) the exact
                // newline handling does not matter
                p.adv();
                continue;
            }
            p.adv();
        }
    }

    const SpanInfo = struct { start: usize, end: usize, saw_backslash: bool };

    /// Parse a string literal with an optional prefix, starting at the
    /// prefix or the quote. Handles implicit concatenation of adjacent
    /// literals.
    fn parseStringExpression(p: *PyParser) error{ Unterminated, UnsupportedEscape, MixedTypes, OutOfMemory }!ParsedValue {
        var out: std.ArrayList(u8) = .empty;
        var any_bytes = false;
        var any_str = false;
        while (true) {
            const save = p.pos;
            p.skipSpaces();
            // comments between concatenated literals are allowed
            if (!p.eof() and p.peek() == '#') {
                while (!p.eof() and p.peek() != '\n') p.adv();
                p.skipSpaces();
            }
            if (p.eof() or p.atEOL() or p.peek() == ')') {
                p.pos = save;
                break;
            }
            // prefix?
            var kind: PrefixKind = .str;
            if (isIdentStart(p.peek())) {
                const name = p.readName() catch unreachable;
                if (p.stringPrefixKind(name)) |k| {
                    kind = k;
                } else {
                    p.pos = save;
                    break;
                }
            }
            if (p.eof() or (p.peek() != '"' and p.peek() != '\'')) {
                p.pos = save;
                break;
            }
            const lit = try p.scanStringRaw(kind);
            switch (kind) {
                .fstring => return .other,
                .bytes, .raw_bytes => any_bytes = true,
                .str, .raw => any_str = true,
            }
            try out.appendSlice(p.a, lit);
        }
        if (any_bytes and any_str) return error.MixedTypes;
        if (!any_bytes and !any_str) return .other;
        return .{ .string = out.items };
    }

    /// Scan one string literal, applying prefix semantics and escapes.
    /// Raw and escape-free literals (the overwhelmingly common
    /// `DOCUMENTATION = r'''...'''` shape) are copied in one piece instead
    /// of being rebuilt character by character.
    fn scanStringRaw(p: *PyParser, kind: PrefixKind) error{ Unterminated, UnsupportedEscape, OutOfMemory }![]const u8 {
        const raw = kind == .raw or kind == .raw_bytes;
        const info = try p.scanStringEnd();
        const span = p.src[info.start..info.end];
        if (raw or !info.saw_backslash) {
            return p.a.dupe(u8, span) catch return error.OutOfMemory;
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < span.len) {
            const c = span[i];
            if (c != '\\') {
                try out.append(p.a, c);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= span.len) return error.Unterminated;
            const e = span[i];
            if (e == '\n' or e == '\r') {
                // line continuation: remove the break; the next line's
                // leading whitespace is kept.
                i += 1;
                continue;
            }
            try decodeEscape(p.a, &out, span, &i);
        }
        return out.items;
    }

    /// Decode one escape sequence starting at span[i] (the character after
    /// the backslash); advances `i` past everything consumed.
    fn decodeEscape(a: Allocator, out: *std.ArrayList(u8), span: []const u8, i: *usize) error{ UnsupportedEscape, OutOfMemory }!void {
        const e = span[i.*];
        i.* += 1;
        switch (e) {
            'n' => try out.append(a, '\n'),
            't' => try out.append(a, '\t'),
            'r' => try out.append(a, '\r'),
            'a' => try out.append(a, 7),
            'b' => try out.append(a, 8),
            'f' => try out.append(a, 12),
            'v' => try out.append(a, 11),
            '\\' => try out.append(a, '\\'),
            '\'' => try out.append(a, '\''),
            '"' => try out.append(a, '"'),
            '\n', '\r' => {},
            '0'...'7' => {
                // octal: up to 3 digits total
                var v: u32 = e - '0';
                var n: usize = 1;
                while (n < 3 and i.* < span.len and span[i.*] >= '0' and span[i.*] <= '7') {
                    v = v * 8 + (span[i.*] - '0');
                    i.* += 1;
                    n += 1;
                }
                try out.append(a, @intCast(v & 0xFF));
            },
            'x' => {
                var v: u32 = 0;
                var n: usize = 0;
                while (n < 2) : (n += 1) {
                    if (i.* >= span.len) return error.UnsupportedEscape;
                    const d = std.fmt.charToDigit(span[i.*], 16) catch return error.UnsupportedEscape;
                    v = v * 16 + d;
                    i.* += 1;
                }
                try out.append(a, @intCast(v));
            },
            'u' => try decodeUnicodeEscape(a, out, span, i, 4),
            'U' => try decodeUnicodeEscape(a, out, span, i, 8),
            'N' => return error.UnsupportedEscape, // unicode names unsupported
            else => {
                // Unknown escape: CPython keeps the backslash.
                try out.append(a, '\\');
                try out.append(a, e);
            },
        }
    }

    fn decodeUnicodeEscape(a: Allocator, out: *std.ArrayList(u8), span: []const u8, i: *usize, n: usize) error{ UnsupportedEscape, OutOfMemory }!void {
        var v: u32 = 0;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            if (i.* >= span.len) return error.UnsupportedEscape;
            const d = std.fmt.charToDigit(span[i.*], 16) catch return error.UnsupportedEscape;
            v = v * 16 + d;
            i.* += 1;
        }
        if (v > 0x10FFFF) return error.UnsupportedEscape;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(@intCast(v), &buf) catch return error.UnsupportedEscape;
        try out.appendSlice(a, buf[0..len]);
    }

    /// Parse a literal expression (the ast.literal_eval subset): string
    /// (with concatenation), number, True/False/None, unary +/-, dict,
    /// list, tuple. Returns .other for anything else.
    fn parseLiteralValue(p: *PyParser) error{ Unterminated, UnsupportedEscape, MixedTypes, OutOfMemory }!ParsedValue {
        p.skipSpaces();
        if (p.eof() or p.atEOL()) return .other;

        const c = p.peek();
        if (c == '"' or c == '\'' or (isIdentStart(c) and p.prefixedStringAhead())) {
            return p.parseStringExpression();
        }
        if (c == '{') return p.parseDictLiteral();
        if (c == '[') return p.parseListLiteral(']');
        if (c == '(') return p.parseListLiteral(')');
        if (c == '-' or c == '+') {
            p.adv();
            const inner = try p.parseLiteralValue();
            return switch (inner) {
                .literal => |v| blk: {
                    switch (v) {
                        .int => |i| break :blk .{ .literal = if (c == '-') Value{ .int = -i } else Value{ .int = i } },
                        .float => |f| break :blk .{ .literal = if (c == '-') Value{ .float = -f } else Value{ .float = f } },
                        else => break :blk .other,
                    }
                },
                else => .other,
            };
        }
        if (isDigit(c)) return p.parseNumber();
        // keywords
        if (isIdentStart(c)) {
            const save = p.pos;
            const name = p.readName() catch unreachable;
            if (std.mem.eql(u8, name, "True")) return .{ .literal = Value{ .bool = true } };
            if (std.mem.eql(u8, name, "False")) return .{ .literal = Value{ .bool = false } };
            if (std.mem.eql(u8, name, "None")) return .{ .literal = Value.null };
            p.pos = save;
        }
        return .other;
    }

    fn prefixedStringAhead(p: *PyParser) bool {
        const save = p.pos;
        defer p.pos = save;
        const name = p.readName() catch return false;
        if (p.stringPrefixKind(name) == null) return false;
        return !p.eof() and (p.peek() == '"' or p.peek() == '\'');
    }

    fn parseNumber(p: *PyParser) error{ Unterminated, OutOfMemory }!ParsedValue {
        const start = p.pos;
        var is_float = false;
        while (!p.eof()) {
            const c = p.peek();
            if (isDigit(c) or c == '_') {
                p.adv();
            } else if (c == '.' and !is_float) {
                is_float = true;
                p.adv();
            } else if ((c == 'e' or c == 'E') and !p.eof()) {
                is_float = true;
                p.adv();
                if (!p.eof() and (p.peek() == '+' or p.peek() == '-')) p.adv();
            } else if ((c == 'x' or c == 'X') and p.pos == start + 1 and p.src[start] == '0') {
                p.adv();
                while (!p.eof() and (isHexDigit(p.peek()) or p.peek() == '_')) p.adv();
                const text = p.src[start + 2 .. p.pos];
                var v: i64 = 0;
                for (text) |hc| {
                    if (hc == '_') continue;
                    v = v * 16 + (std.fmt.charToDigit(hc, 16) catch return .other);
                }
                return .{ .literal = Value{ .int = v } };
            } else if ((c == 'o' or c == 'O') and p.pos == start + 1 and p.src[start] == '0') {
                p.adv();
                while (!p.eof() and ((p.peek() >= '0' and p.peek() <= '7') or p.peek() == '_')) p.adv();
                const text = p.src[start + 2 .. p.pos];
                var v: i64 = 0;
                for (text) |hc| {
                    if (hc == '_') continue;
                    v = v * 8 + (hc - '0');
                }
                return .{ .literal = Value{ .int = v } };
            } else if ((c == 'b' or c == 'B') and p.pos == start + 1 and p.src[start] == '0') {
                p.adv();
                while (!p.eof() and (p.peek() == '0' or p.peek() == '1' or p.peek() == '_')) p.adv();
                const text = p.src[start + 2 .. p.pos];
                var v: i64 = 0;
                for (text) |hc| {
                    if (hc == '_') continue;
                    v = v * 2 + (hc - '0');
                }
                return .{ .literal = Value{ .int = v } };
            } else break;
        }
        const text = p.src[start..p.pos];
        if (text.len == 0) return .other;
        if (is_float) {
            var clean: std.ArrayList(u8) = .empty;
            for (text) |tc| {
                if (tc != '_') clean.append(p.a, tc) catch return .other;
            }
            const v = std.fmt.parseFloat(f64, clean.items) catch return .other;
            return .{ .literal = Value{ .float = v } };
        }
        var clean: std.ArrayList(u8) = .empty;
        for (text) |tc| {
            if (tc != '_') clean.append(p.a, tc) catch return .other;
        }
        const v = std.fmt.parseInt(i64, clean.items, 10) catch return .other;
        return .{ .literal = Value{ .int = v } };
    }

    fn parseListLiteral(p: *PyParser, closer: u8) error{ Unterminated, UnsupportedEscape, MixedTypes, OutOfMemory }!ParsedValue {
        p.adv(); // consume opener
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            p.skipListSpace();
            if (p.eof()) return error.Unterminated;
            if (p.peek() == closer) {
                p.adv();
                break;
            }
            const item = try p.parseLiteralValue();
            switch (item) {
                .literal => |v| try items.append(p.a, v),
                .string => |s| try items.append(p.a, Value{ .string = s }),
                .other => return .other,
            }
            p.skipListSpace();
            if (p.eof()) return error.Unterminated;
            if (p.peek() == ',') {
                p.adv();
                p.skipListSpace();
                if (!p.eof() and p.peek() == closer) {
                    p.adv();
                    break;
                }
                continue;
            }
            if (p.peek() == closer) {
                p.adv();
                break;
            }
            return .other;
        }
        return .{ .literal = Value{ .list = try items.toOwnedSlice(p.a) } };
    }

    fn parseDictLiteral(p: *PyParser) error{ Unterminated, UnsupportedEscape, MixedTypes, OutOfMemory }!ParsedValue {
        p.adv(); // '{'
        const map_v = try Value.newMap(p.a);
        const map = map_v.asMap().?;
        while (true) {
            p.skipListSpace();
            if (p.eof()) return error.Unterminated;
            if (p.peek() == '}') {
                p.adv();
                break;
            }
            const key_val = try p.parseLiteralValue();
            const key: []const u8 = switch (key_val) {
                .string => |s| s,
                .literal => |v| switch (v) {
                    .string => |s| s,
                    .int => |i| std.fmt.allocPrint(p.a, "{d}", .{i}) catch return error.OutOfMemory,
                    .bool => |b| if (b) "true" else "false",
                    .null => "null",
                    .float => |f| blk: {
                        var buf: [40]u8 = undefined;
                        var fw = std.Io.Writer.fixed(&buf);
                        value_mod.writeFloat(&fw, f) catch break :blk "?";
                        break :blk p.a.dupe(u8, fw.buffered()) catch break :blk "?";
                    },
                    else => return .other,
                },
                .other => return .other,
            };
            p.skipListSpace();
            if (p.eof() or p.peek() != ':') return .other;
            p.adv();
            p.skipListSpace();
            var val: Value = Value.null;
            if (!p.eof() and p.peek() != ',' and p.peek() != '}') {
                const v = try p.parseLiteralValue();
                switch (v) {
                    .literal => |lv| val = lv,
                    .string => |s| val = Value{ .string = s },
                    .other => return .other,
                }
            }
            try map.put(p.a, key, val);
            p.skipListSpace();
            if (p.eof()) return error.Unterminated;
            if (p.peek() == ',') {
                p.adv();
                continue;
            }
            if (p.peek() == '}') {
                p.adv();
                break;
            }
            return .other;
        }
        return .{ .literal = map_v };
    }

    fn skipListSpace(p: *PyParser) void {
        while (!p.eof()) {
            const c = p.peek();
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                p.adv();
            } else if (c == '#') {
                while (!p.eof() and p.peek() != '\n') p.adv();
            } else break;
        }
    }
};

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or isDigit(c);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isHexDigit(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

test "basic DOCUMENTATION r-string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(),
        \\#!/usr/bin/python
        \\
        \\DOCUMENTATION = r'''
        \\---
        \\module: test
        \\short_description: A test
        \\'''
    );
    try testing.expect(!d.aborted);
    try testing.expectEqualStrings("\n---\nmodule: test\nshort_description: A test\n", d.documentation.text.?);
}

test "escapes processed for non-raw strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "DOCUMENTATION = \"a\\tb\\x41\\u00e9\\n\\\\d\\q\"");
    try testing.expectEqualStrings("a\tbA\u{e9}\n\\d\\q", d.documentation.text.?);
}

test "raw strings keep backslashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "DOCUMENTATION = r'keep \\d here'");
    try testing.expectEqualStrings("keep \\d here", d.documentation.text.?);
}

test "implicit concatenation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "DOCUMENTATION = 'foo' \"bar\" 'baz'");
    try testing.expectEqualStrings("foobarbaz", d.documentation.text.?);
}

test "bytes literal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "DOCUMENTATION = b\"\"\"bytes doc\"\"\"");
    try testing.expectEqualStrings("bytes doc", d.documentation.text.?);
}

test "line continuation escape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "DOCUMENTATION = \"a\\\n  b\"");
    try testing.expectEqualStrings("a  b", d.documentation.text.?);
}

test "last assignment wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(),
        \\DOCUMENTATION = "first"
        \\DOCUMENTATION = "second"
    );
    try testing.expectEqualStrings("second", d.documentation.text.?);
}

test "nested assignments ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(),
        \\DOCUMENTATION = "real"
        \\if True:
        \\    DOCUMENTATION = "fake1"
        \\try:
        \\    import foo
        \\except ImportError:
        \\    DOCUMENTATION = "fake2"
        \\class C:
        \\    DOCUMENTATION = "fake3"
        \\def f():
        \\    DOCUMENTATION = "fake4"
        \\    return 1
        \\DOCUMENTATION = "final"
    );
    try testing.expectEqualStrings("final", d.documentation.text.?);
}

test "docstring containing fake top-level code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(),
        \\DOCUMENTATION = '''
        \\---
        \\description: |
        \\    This is a doc.
        \\
        \\    if x:
        \\        DOCUMENTATION = "fake"
        \\'''
        \\EXAMPLES = "real examples"
    );
    try testing.expect(!d.aborted);
    try testing.expect(std.mem.indexOf(u8, d.documentation.text.?, "DOCUMENTATION = \"fake\"") != null);
    try testing.expectEqualStrings("real examples", d.examples.text.?);
}

test "f-string aborts with partial results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(),
        \\DOCUMENTATION = "kept"
        \\EXAMPLES = f"nope {x}"
        \\RETURN = "never seen"
    );
    try testing.expect(d.aborted);
    try testing.expectEqualStrings("kept", d.documentation.text.?);
    try testing.expect(d.examples.text == null);
    try testing.expect(d.returndocs.text == null);
}

test "dict literal DOCUMENTATION" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(),
        \\DOCUMENTATION = {
        \\    'module': 'test',
        \\    'options': {'path': {'type': 'str', 'required': True}},
        \\    'count': 3,
        \\    'ratio': 1.5,
        \\    'missing': None,
        \\}
    );
    const m = d.documentation.literal.?.asMap().?;
    try testing.expectEqualStrings("test", m.get("module").?.str().?);
    const opts = m.get("options").?.asMap().?;
    try testing.expectEqualStrings("str", opts.get("path").?.asMap().?.get("type").?.str().?);
    try testing.expectEqual(@as(i64, 3), m.get("count").?.int);
    try testing.expectEqual(@as(f64, 1.5), m.get("ratio").?.float);
    try testing.expect(m.get("missing").? == .null);
}

test "tuple literal RETURN" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "RETURN = ('a', 'b', 3)");
    const items = d.returndocs.literal.?.list;
    try testing.expectEqual(@as(usize, 3), items.len);
    try testing.expectEqualStrings("a", items[0].str().?);
}

test "annotated assignment ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "DOCUMENTATION: dict = {'a': 1}\nEXAMPLES = 'x'");
    try testing.expect(d.documentation.text == null);
    try testing.expect(d.documentation.literal == null);
    try testing.expectEqualStrings("x", d.examples.text.?);
}

test "chained assignment targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "EXAMPLES = DOCUMENTATION = \"shared\"");
    try testing.expectEqualStrings("shared", d.examples.text.?);
    try testing.expectEqualStrings("shared", d.documentation.text.?);
}

test "tuple targets skipped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "a, b = \"x\"\nEXAMPLES = 'ok'");
    try testing.expect(!d.aborted);
    try testing.expectEqualStrings("ok", d.examples.text.?);
}

test "name value aborts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(), "EXAMPLES = SOME_CONSTANT");
    try testing.expect(d.aborted);
}

test "comments and continuations between statements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const d = try extract(arena.allocator(),
        \\# header comment
        \\
        \\from __future__ import annotations  # trailing
        \\
        \\x = 1 + \
        \\    2
        \\
        \\DOCUMENTATION = """
        \\doc here
        \\"""
    );
    try testing.expect(!d.aborted);
    try testing.expectEqualStrings("\ndoc here\n", d.documentation.text.?);
}

/// Extract string-literal class attributes (e.g. `DOCUMENTATION = r"""..."""`
/// inside `class ModuleDocFragment:`). Doc fragments keep their YAML in
/// class attributes; the fragment loader reads them with getattr.
pub fn extractClassStringAttrs(a: Allocator, source: []const u8, class_name: []const u8) Error!std.StringHashMap([]const u8) {
    var result = std.StringHashMap([]const u8).init(a);
    var src = source;
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) src = src[3..];
    var p = PyParser{ .a = a, .src = src, .pos = 0, .line = 1 };

    // Find the class definition line.
    var class_indent: ?usize = null;
    while (true) {
        p.skipBlankAndComments() catch return result;
        if (p.eof()) return result;
        const indent = p.lineIndent();
        const line_start = p.pos;
        const line_end = std.mem.indexOfScalarPos(u8, p.src, p.pos, '\n') orelse p.src.len;
        const line = std.mem.trim(u8, p.src[line_start..line_end], " \t\r");
        if (std.mem.startsWith(u8, line, "class ")) {
            const rest = line[6..];
            const name_end = std.mem.indexOfScalar(u8, rest, '(') orelse (std.mem.indexOfScalar(u8, rest, ':') orelse rest.len);
            const cname = std.mem.trim(u8, rest[0..name_end], " \t");
            if (std.mem.eql(u8, cname, class_name)) {
                class_indent = indent;
                p.pos = line_end;
                if (p.pos < p.src.len) p.adv();
                break;
            }
        }
        p.skipLogicalLine() catch return result;
    }
    const c_indent = class_indent.?;

    // Scan the class body: statements at exactly the body's base indent.
    var body_indent: ?usize = null;
    while (true) {
        p.skipBlankAndComments() catch return result;
        if (p.eof()) return result;
        const indent = p.lineIndent();
        if (indent <= c_indent) return result;
        if (body_indent == null) body_indent = indent;
        if (indent != body_indent.?) {
            p.skipLogicalLine() catch return result;
            continue;
        }

        // NAME = <string literal> at body indent?
        const save = p.pos;
        if (p.eof() or !isIdentStart(p.peek())) {
            p.skipLogicalLine() catch return result;
            continue;
        }
        const name = p.readName() catch unreachable;
        p.skipSpaces();
        if (!p.eof() and p.peek() == '=' and p.peekAt(1) != '=') {
            p.adv();
            p.skipSpaces();
            const val = p.parseStringExpression() catch {
                p.pos = save;
                p.skipLogicalLine() catch return result;
                continue;
            };
            switch (val) {
                .string => |s| try result.put(name, s),
                else => {},
            }
        } else {
            p.pos = save;
        }
        p.skipLogicalLine() catch return result;
    }
}

/// Python-tokenizer-level error scan: unterminated string literals raise
/// TokenError before any docstring processing, producing the message
/// "('<reason>', (row, col))" pointing at the opening quote. Returns null
/// when the file has no such errors.
pub fn scanTokenizeError(a: Allocator, source: []const u8) ?[]const u8 {
    var src = source;
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) src = src[3..];
    var p = PyParser{ .a = a, .src = src, .pos = 0, .line = 1 };
    while (!p.eof()) {
        const c = p.peek();
        if (c == '#') {
            while (!p.eof() and p.peek() != '\n') p.adv();
            continue;
        }
        if (c == '\\' and p.peekAt(1) == '\n') {
            p.adv();
            p.adv();
            continue;
        }
        if (c == '\'' or c == '"') {
            if (scanLiteralForTokenize(&p)) |err| return err;
            continue;
        }
        if (isIdentStart(c)) {
            const save_pos = p.pos;
            const save_line = p.line;
            const name = p.readName() catch unreachable;
            var has_r = false;
            var has_b = false;
            var has_f = false;
            var has_u = false;
            var valid_prefix = true;
            for (name) |c0| {
                switch (std.ascii.toLower(c0)) {
                    'r' => has_r = true,
                    'b' => has_b = true,
                    'f' => has_f = true,
                    'u' => has_u = true,
                    else => valid_prefix = false,
                }
            }
            if (valid_prefix and name.len <= 2 and !p.eof() and (p.peek() == '\'' or p.peek() == '"')) {
                if (scanLiteralForTokenize(&p)) |err| return err;
                continue;
            }
            p.pos = save_pos;
            p.line = save_line;
            p.adv();
            continue;
        }
        p.adv();
    }
    return null;
}

/// Line-start offset of `pos` within the source.
fn lineStartOf(p: *const PyParser, pos: usize) usize {
    var i = pos;
    while (i > 0 and p.src[i - 1] != '\n') i -= 1;
    return i;
}

/// Scan one string literal (cursor at the opening quote); on unterminated
/// literals returns the SyntaxError message text python's ast.parse would
/// report: "unterminated ... string literal (detected at line N)
/// (<unknown>, line M)" — M is the line of the opening quote, N the line
/// where the problem was detected (the final source line for EOF, the line
/// of the terminating EOL for single-quoted strings).
fn scanLiteralForTokenize(p: *PyParser) ?[]const u8 {
    const quote_row = p.line;
    const quote = p.peek();
    var triple = false;
    if (p.peekAt(1) == quote and p.peekAt(2) == quote) triple = true;
    p.adv();
    if (triple) {
        p.adv();
        p.adv();
    }
    while (true) {
        if (p.eof()) {
            // EOF: detected on the line of the last character of the source.
            const last_line = 1 + std.mem.count(u8, p.src[0 .. p.src.len - 1], "\n");
            return std.fmt.allocPrint(p.a, "unterminated triple-quoted string literal (detected at line {d}) (<unknown>, line {d})", .{ last_line, quote_row }) catch null;
        }
        const c = p.peek();
        if (c == '\n' or c == '\r') {
            if (!triple) {
                return std.fmt.allocPrint(p.a, "unterminated string literal (detected at line {d}) (<unknown>, line {d})", .{ p.line, quote_row }) catch null;
            }
            p.adv();
            continue;
        }
        if (c == '\\') {
            p.adv();
            if (!p.eof()) p.adv();
            continue;
        }
        if (c == quote) {
            if (!triple) {
                p.adv();
                return null;
            }
            if (p.peekAt(1) == quote and p.peekAt(2) == quote) {
                p.adv();
                p.adv();
                p.adv();
                return null;
            }
            p.adv();
            continue;
        }
        p.adv();
    }
}
