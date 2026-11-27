//! Filesystem access helpers over the Zig 0.17 Io interface. All functions
//! take an explicit `std.Io` so tests can inject a fake.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn readFile(a: Allocator, io: std.Io, path: []const u8, max_bytes: usize) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes)) catch null;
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

/// Join path components with '/'.
pub fn join(a: Allocator, parts: []const []const u8) []const u8 {
    return std.mem.concat(a, u8, &.{
        parts[0], "/", parts[1],
    }) catch "";
}

pub fn join3(a: Allocator, p1: []const u8, p2: []const u8, p3: []const u8) []const u8 {
    return std.mem.concat(a, u8, &.{ p1, "/", p2, "/", p3 }) catch "";
}
