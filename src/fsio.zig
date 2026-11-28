//! Filesystem access helpers over the Zig 0.17 Io interface. All functions
//! take an explicit `std.Io` so tests can inject a fake.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn readFile(a: Allocator, io: std.Io, path: []const u8, max_bytes: usize) ?[]u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var fr = file.reader(io, &.{});
    // Size the buffer up front from the file metadata and read in one go:
    // std.Io.Dir.readFileAlloc instead streams through a zero-buffer
    // reader into a doubling writer, costing several syscalls and realloc
    // copies per file.
    const size = fr.getSize() catch return readAllGrowing(a, io, &fr, max_bytes);
    if (size > max_bytes) return null;
    const buf = a.alloc(u8, @intCast(size)) catch return null;
    fr.interface.readSliceAll(buf) catch return null;
    return buf;
}

/// Fallback for non-regular files (getSize fails): bounded chunked reads.
fn readAllGrowing(a: Allocator, io: std.Io, fr: *std.Io.File.Reader, max_bytes: usize) ?[]u8 {
    _ = io;
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    var chunk: [64 * 1024]u8 = undefined;
    while (aw.written().len <= max_bytes) {
        const n = fr.interface.readSliceShort(&chunk) catch return null;
        if (n == 0) return aw.toOwnedSlice() catch null;
        aw.writer.writeAll(chunk[0..n]) catch return null;
    }
    return null;
}

pub fn fileExists(io: std.Io, path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

pub fn isDir(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

pub const DirEntry = struct {
    name: []const u8,
    kind: std.Io.File.Kind,
};

/// List the direct entries of a directory (names allocated from `a`).
/// Returns null when the directory cannot be opened.
pub fn listDir(a: Allocator, io: std.Io, path: []const u8) ?[]DirEntry {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var entries: std.ArrayList(DirEntry) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        entries.append(a, .{ .name = a.dupe(u8, e.name) catch continue, .kind = e.kind }) catch continue;
    }
    return entries.toOwnedSlice(a) catch null;
}

/// Join path components with '/'. Accepts any number of parts (callers
/// historically passed exactly two; three-part joins used `join3`, which
/// remains for compatibility).
pub fn join(a: Allocator, parts: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts, 0..) |p, i| {
        if (i > 0) out.append(a, '/') catch return "";
        out.appendSlice(a, p) catch return "";
    }
    return out.items;
}

pub fn join3(a: Allocator, p1: []const u8, p2: []const u8, p3: []const u8) []const u8 {
    return std.mem.concat(a, u8, &.{ p1, "/", p2, "/", p3 }) catch "";
}
