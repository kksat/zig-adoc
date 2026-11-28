//! Documentation values and Python-compatible JSON serialization.
//!
//! `ansible-doc --metadata-dump` prints its output with
//! `json.dumps(structure, sort_keys=True, indent=4)` (see
//! `ansible.module_utils.common.json.json_dump`). This module provides the
//! value model parsed out of YAML/Python docstrings plus a serializer that
//! reproduces that exact JSON shape: sorted keys, 4-space indent, and
//! `ensure_ascii=True` escapes.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// An ordered string-keyed map. Key order is insertion order; the JSON writer
/// sorts keys, and callers that need stable iteration sort explicitly.
pub const Map = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct { key: []const u8, value: Value };

    pub fn get(self: *const Map, key: []const u8) ?Value {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn getPtr(self: *Map, key: []const u8) ?*Value {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.key, key)) return &e.value;
        }
        return null;
    }

    pub fn contains(self: *const Map, key: []const u8) bool {
        return self.get(key) != null;
    }

    /// Insert or replace. `key` and `value` must outlive the map (arena).
    pub fn put(self: *Map, a: Allocator, key: []const u8, value: Value) !void {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.key, key)) {
                e.value = value;
                return;
            }
        }
        try self.entries.append(a, .{ .key = key, .value = value });
    }

    /// Insert only when absent (YAML duplicate keys keep the first insertion
    /// point but the last value; `put` already covers that).
    pub fn remove(self: *Map, key: []const u8) void {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.key, key)) {
                _ = self.entries.orderedRemove(i);
                return;
            }
        }
    }

    pub fn count(self: *const Map) usize {
        return self.entries.items.len;
    }
};

/// A documentation value. Mirrors what PyYAML's safe constructor produces for
/// plugin docs: null, bool, int, float, str, list, string-keyed dict, and
/// datetime (carrying its canonical ISO-8601 rendering, matching
/// AnsibleJSONEncoder). All storage is caller-owned (typically an arena);
/// nothing is freed.
pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    float: f64,
    string: []const u8,
    list: []const Value,
    map: *Map,
    /// Canonical ISO-8601 text (see AnsibleJSONEncoder: datetime values
    /// serialize via .isoformat(), not as errors).
    timestamp: []const u8,

    pub fn newMap(a: Allocator) !Value {
        const m = try a.create(Map);
        m.* = .{};
        return .{ .map = m };
    }

    pub fn isNull(self: Value) bool {
        return self == .null;
    }

    pub fn asMap(self: Value) ?*Map {
        return switch (self) {
            .map => |m| m,
            else => null,
        };
    }

    pub fn str(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    /// Render as JSON exactly like `json.dumps(v, sort_keys=True, indent=4)`.
    pub fn toJson(self: Value, a: Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        try writeJson(&aw.writer, self, 0);
        return aw.toOwnedSlice();
    }
};

/// Serialize a value as Python's `json.dumps(..., sort_keys=True, indent=4,
/// ensure_ascii=True)` would. The caller must append a trailing newline if
/// `print()` semantics are desired.
pub fn writeJson(writer: *std.Io.Writer, v: Value, depth: usize) std.Io.Writer.Error!void {
    switch (v) {
        .null => try writer.writeAll("null"),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .int => |i| try writer.printInt(i, 10, .lower, .{ .fill = ' ', .width = 0 }),
        .float => |f| try writeFloat(writer, f),
        .timestamp => |iso| try writeJsonString(writer, iso),
        .string => |s| try writeJsonString(writer, s),
        .list => |items| {
            if (items.len == 0) {
                try writer.writeAll("[]");
                return;
            }
            try writer.writeAll("[\n");
            for (items, 0..) |item, i| {
                try writeIndent(writer, depth + 1);
                try writeJson(writer, item, depth + 1);
                if (i + 1 < items.len) try writer.writeAll(",");
                try writer.writeAll("\n");
            }
            try writeIndent(writer, depth);
            try writer.writeAll("]");
        },
        .map => |m| {
            if (m.entries.items.len == 0) {
                try writer.writeAll("{}");
                return;
            }
            try writer.writeAll("{\n");
            var sorted = SortedEntries{ .map = m };
            sorted.sort();
            if (sorted.failed) return error.WriteFailed;
            for (sorted.items(), 0..) |e, i| {
                try writeIndent(writer, depth + 1);
                try writeJsonString(writer, e.key);
                try writer.writeAll(": ");
                try writeJson(writer, e.value, depth + 1);
                if (i + 1 < sorted.items().len) try writer.writeAll(",");
                try writer.writeAll("\n");
            }
            try writeIndent(writer, depth);
            try writer.writeAll("}");
        },
    }
}

/// Sorted view over a map's entries, by key, with Python `str` comparison
/// semantics (UTF-8 byte order equals code point order). Uses a stack buffer
/// for typical entry counts and a page-allocated fallback for huge maps.
const SortedEntries = struct {
    map: *const Map,
    stack: [512]Map.Entry = undefined,
    heap: ?[]Map.Entry = null,
    n: usize = 0,
    failed: bool = false,

    fn sort(self: *SortedEntries) void {
        const entries = self.map.entries.items;
        self.n = entries.len;
        if (entries.len <= self.stack.len) {
            @memcpy(self.stack[0..entries.len], entries);
            if (entries.len > 32) {
                std.sort.pdq(Map.Entry, self.stack[0..entries.len], {}, lessThanEntry);
            } else {
                std.sort.insertion(Map.Entry, self.stack[0..entries.len], {}, lessThanEntry);
            }
        } else {
            self.heap = std.heap.page_allocator.alloc(Map.Entry, entries.len) catch {
                self.failed = true;
                return;
            };
            @memcpy(self.heap.?, entries);
            std.sort.pdq(Map.Entry, self.heap.?, {}, lessThanEntry);
        }
    }

    fn items(self: *const SortedEntries) []const Map.Entry {
        if (self.heap) |h| return h;
        return self.stack[0..self.n];
    }
};

fn lessThanEntry(_: void, a: Map.Entry, b: Map.Entry) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn writeIndent(writer: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < depth) : (i += 1) try writer.writeAll("    ");
}

/// Write a JSON string with `ensure_ascii=True` semantics: every non-ASCII
/// code point becomes `\uXXXX` (lowercase hex, surrogate pair above BMP),
/// and the standard short escapes apply.
pub fn writeJsonString(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll("\"");
    var i: usize = 0;
    var run_start: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            switch (c) {
                '"', '\\', '\n', '\r', '\t', 0x08, 0x0c => {
                    // Flush the plain run before this escape.
                    if (i > run_start) try writer.writeAll(s[run_start..i]);
                    run_start = i + 1;
                    switch (c) {
                        '"' => try writer.writeAll("\\\""),
                        '\\' => try writer.writeAll("\\\\"),
                        '\n' => try writer.writeAll("\\n"),
                        '\r' => try writer.writeAll("\\r"),
                        '\t' => try writer.writeAll("\\t"),
                        0x08 => try writer.writeAll("\\b"),
                        0x0c => try writer.writeAll("\\f"),
                        else => unreachable,
                    }
                    i += 1;
                },
                else => {
                    if (c < 0x20) {
                        if (i > run_start) try writer.writeAll(s[run_start..i]);
                        run_start = i + 1;
                        try writer.print("\\u{x:0>4}", .{c});
                    }
                    i += 1;
                },
            }
        } else {
            if (i > run_start) try writer.writeAll(s[run_start..i]);
            // Decode one UTF-8 code point; invalid bytes use U+FFFD like
            // Python's surrogatepass-free text handling would reject, but we
            // keep content lossless with the replacement character.
            const len = std.unicode.utf8ByteSequenceLength(c) catch {
                try writeUnicodeEscape(writer, 0xFFFD);
                run_start = i + 1;
                i += 1;
                continue;
            };
            if (i + len > s.len) {
                try writeUnicodeEscape(writer, 0xFFFD);
                run_start = i + 1;
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
                try writeUnicodeEscape(writer, 0xFFFD);
                run_start = i + 1;
                i += 1;
                continue;
            };
            try writeUnicodeEscape(writer, cp);
            run_start = i + len;
            i += len;
        }
    }
    if (i > run_start) try writer.writeAll(s[run_start..i]);
    try writer.writeAll("\"");
}

fn writeUnicodeEscape(writer: *std.Io.Writer, cp: u21) std.Io.Writer.Error!void {
    if (cp >= 0x10000) {
        const v: u32 = cp - 0x10000;
        const hi: u16 = 0xD800 + @as(u16, @intCast(v >> 10));
        const lo: u16 = 0xDC00 + @as(u16, @intCast(v & 0x3FF));
        try writer.print("\\u{x:0>4}\\u{x:0>4}", .{ hi, lo });
    } else {
        try writer.print("\\u{x:0>4}", .{cp});
    }
}

/// Format a float exactly like CPython's `repr()` (which `json.dumps` uses):
/// shortest round-trip digits, scientific notation only when the decimal
/// point position is below -4 or above 16, always a fractional part in
/// decimal form, and at least two exponent digits with sign in scientific.
pub fn writeFloat(writer: *std.Io.Writer, f: f64) std.Io.Writer.Error!void {
    if (std.math.isNan(f)) return writer.writeAll("NaN");
    if (std.math.isPositiveInf(f)) return writer.writeAll("Infinity");
    if (std.math.isNegativeInf(f)) return writer.writeAll("-Infinity");

    // Zig's {e} prints shortest round-trip scientific, e.g. "2.1e0", "5e-1",
    // with a leading "-" for negative values (including -0.0).
    var buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&buf, "{e}", .{f}) catch unreachable;
    try writePythonFloat(writer, sci);
}

/// `sci` is a shortest scientific form "[-]M[.MMM]eX" from Zig.
pub fn writePythonFloat(writer: *std.Io.Writer, sci: []const u8) std.Io.Writer.Error!void {
    var negative = false;
    var body = sci;
    if (body.len > 0 and body[0] == '-') {
        negative = true;
        body = body[1..];
    }
    if (negative) try writer.writeAll("-");

    const e_pos = std.mem.indexOfScalar(u8, body, 'e') orelse unreachable;
    const mantissa = body[0..e_pos];
    const exp = std.fmt.parseInt(i32, body[e_pos + 1 ..], 10) catch unreachable;

    // Digits without the decimal point; strip a single leading zero for 0.0.
    var digits_buf: [32]u8 = undefined;
    var ndigits: usize = 0;
    for (mantissa) |ch| {
        if (ch == '.') continue;
        digits_buf[ndigits] = ch;
        ndigits += 1;
    }
    var digits = digits_buf[0..ndigits];

    // Value == 0.DIGITS * 10^decpt, so the decimal point sits after the
    // first digit at offset decpt = exp + 1.
    const decpt: i32 = exp + 1;

    if (std.mem.eql(u8, digits, "0")) {
        // Zero: repr(0.0) == "0.0", repr(-0.0) == "-0.0" (sign above).
        try writer.writeAll("0.0");
        return;
    }

    // CPython repr switches to scientific when decpt <= -4 or decpt > 16.
    if (decpt <= -4 or decpt > 16) {
        // d[.ddd]e±XX
        if (digits.len == 1) {
            try writer.writeAll(digits);
        } else {
            try writer.writeAll(digits[0..1]);
            try writer.writeAll(".");
            try writer.writeAll(digits[1..]);
        }
        try writer.writeAll("e");
        const e10: i32 = decpt - 1;
        if (e10 < 0) {
            try writer.writeAll("-");
        } else {
            try writer.writeAll("+");
        }
        const abs_exp: u32 = @intCast(if (e10 < 0) -e10 else e10);
        if (abs_exp < 10) try writer.writeAll("0");
        try writer.printInt(abs_exp, 10, .lower, .{});
        return;
    }

    // Decimal form.
    if (decpt <= 0) {
        // 0.000ddd
        try writer.writeAll("0.");
        var z: i32 = 0;
        while (z < -decpt) : (z += 1) try writer.writeAll("0");
        try writer.writeAll(digits);
    } else if (@as(usize, @intCast(decpt)) >= digits.len) {
        // ddd000.0
        try writer.writeAll(digits);
        var z: usize = digits.len;
        while (z < @as(usize, @intCast(decpt))) : (z += 1) try writer.writeAll("0");
        try writer.writeAll(".0");
    } else {
        // dd.dd
        const dp: usize = @intCast(decpt);
        try writer.writeAll(digits[0..dp]);
        try writer.writeAll(".");
        try writer.writeAll(digits[dp..]);
    }
}

test "json object shape matches python json.dumps" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();

    const root = try Value.newMap(al);
    const m = root.asMap().?;
    try m.put(al, "zebra", .{ .int = 1 });
    try m.put(al, "apple", .{ .string = "red" });
    const inner = try Value.newMap(al);
    try inner.asMap().?.put(al, "k", .{ .bool = true });
    try m.put(al, "nested", inner);
    const list = try al.alloc(Value, 2);
    list[0] = .{ .float = 2.1 };
    list[1] = .null;
    try m.put(al, "items", .{ .list = list });

    const out = try root.toJson(al);
    try std.testing.expectEqualStrings(
        \\{
        \\    "apple": "red",
        \\    "items": [
        \\        2.1,
        \\        null
        \\    ],
        \\    "nested": {
        \\        "k": true
        \\    },
        \\    "zebra": 1
        \\}
    , out);
}

test "json string escapes are ensure_ascii compatible" {
    const a = std.testing.allocator;
    const out = try (Value{ .string = "café \u{1F600} \"quoted\" \t" }).toJson(a);
    defer a.free(out);
    try std.testing.expectEqualStrings("\"caf\\u00e9 \\ud83d\\ude00 \\\"quoted\\\" \\t\"", out);
}

test "python repr float formatting" {
    const cases = [_]struct { f: f64, want: []const u8 }{
        .{ .f = 0.5, .want = "0.5" },
        .{ .f = 2.1, .want = "2.1" },
        .{ .f = 1.0, .want = "1.0" },
        .{ .f = 100.0, .want = "100.0" },
        .{ .f = 1e15, .want = "1000000000000000.0" },
        .{ .f = 1e16, .want = "1e+16" },
        .{ .f = 1e-4, .want = "0.0001" },
        .{ .f = 1e-5, .want = "1e-05" },
        .{ .f = 3.14, .want = "3.14" },
        .{ .f = 123456789.123, .want = "123456789.123" },
        .{ .f = 0.0, .want = "0.0" },
        .{ .f = -0.0, .want = "-0.0" },
        .{ .f = 2.1e20, .want = "2.1e+20" },
        .{ .f = -42.5, .want = "-42.5" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var fw = std.Io.Writer.fixed(&buf);
        try writeFloat(&fw, c.f);
        try std.testing.expectEqualStrings(c.want, fw.buffered());
    }
}

test "map put replaces and remove deletes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try Value.newMap(a);
    const m = v.asMap().?;
    try m.put(a, "x", .{ .int = 1 });
    try m.put(a, "x", .{ .int = 2 });
    try std.testing.expectEqual(@as(i64, 2), m.get("x").?.int);
    m.remove("x");
    try std.testing.expect(!m.contains("x"));
    try std.testing.expectEqual(@as(usize, 0), m.count());
}
