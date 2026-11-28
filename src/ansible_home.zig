//! `ansible_home` discovery: locating the installed `ansible` python
//! package from a virtualenv root or an `ansible-doc` executable path.
//!
//! Subprocess-based consumers never need this (the venv's PATH puts
//! `ansible-doc` first); in-process consumers do, so zig-adoc ships the
//! platform-specific site-packages resolution instead of making every
//! embedding re-implement (and mis-maintain) it:
//!
//! - venvs: `<root>/lib/python3.X/site-packages` (POSIX, plus `lib64`),
//!   `<root>/Lib/site-packages` (Windows);
//! - system installs reached from `<prefix>/bin`: additionally
//!   `lib/python3/dist-packages` (Debian), `lib/python3.X/{site,dist}-
//!   packages` (Fedora/other), and `/usr/local` prefixes.
//!
//! All functions are pure filesystem lookups — no python is executed.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const fsio = @import("fsio.zig");

pub const Error = error{OutOfMemory};

const is_windows = builtin.os.tag == .windows;

/// Locate the `ansible` package inside a virtualenv (or any prefix with a
/// venv-shaped layout) rooted at `venv_root` (the directory containing
/// `bin/` + `pyvenv.cfg`, or `Scripts/` on Windows). Returns the
/// `.../site-packages/ansible` path, or null when no ansible package is
/// installed there.
pub fn fromVenv(a: Allocator, io: std.Io, venv_root: []const u8) Error!?[]const u8 {
    // Windows venv layout.
    if (try ansibleAt(a, io, fsio.join(a, &.{ venv_root, "Lib/site-packages" }))) |p| return p;

    for ([_][]const u8{ "lib", "lib64" }) |libname| {
        const libdir = fsio.join(a, &.{ venv_root, libname });
        const entries = fsio.listDir(a, io, libdir) orelse continue;
        // Collect python3.X directories, newest version first.
        var pys: std.ArrayList([]const u8) = .empty;
        for (entries) |e| {
            if (e.kind != .directory) continue;
            if (!std.mem.startsWith(u8, e.name, "python3")) continue;
            pys.append(a, e.name) catch return error.OutOfMemory;
        }
        std.mem.sort([]const u8, pys.items, {}, descStr);
        for (pys.items) |py| {
            const sp = fsio.join(a, &.{ libdir, py, "site-packages" });
            if (try ansibleAt(a, io, sp)) |p| return p;
        }
        // Unversioned fallback for distro-shaped prefixes.
        if (try ansibleAt(a, io, fsio.join(a, &.{ libdir, "python3/site-packages" }))) |p| return p;
    }
    return null;
}

/// Locate the `ansible` package from a path to an ansible CLI executable
/// (e.g. `<venv>/bin/ansible-doc` or `C:\venv\Scripts\ansible-doc.exe`).
///
/// `path_env` is the PATH environment variable; it is used to resolve a
/// bare executable name ("ansible-doc") and may be null to skip PATH
/// resolution. Both venv layouts and system installs (`/usr/bin`,
/// `/usr/local/bin`) are handled; the executable itself is never run.
pub fn fromExecutable(a: Allocator, io: std.Io, exe_path: []const u8, path_env: ?[]const u8) Error!?[]const u8 {
    var exe: []const u8 = exe_path;
    if (std.mem.indexOfAny(u8, exe, "/\\") == null) {
        const resolved = try resolveOnPath(a, io, exe, path_env) orelse return null;
        exe = resolved;
    }

    const bin_dir = parentDir(exe) orelse return null;
    const root = parentDir(bin_dir) orelse return null;
    if (std.mem.eql(u8, root, bin_dir)) return null;

    // Venv-shaped prefix (<root>/bin or <root>/Scripts).
    if (try fromVenv(a, io, root)) |p| return p;

    // System-shaped prefixes: dist-packages and unversioned site-packages
    // next to the bin directory.
    if (try fromSystemPrefix(a, io, root)) |p| return p;

    // /usr/bin executables may belong to a /usr/local install.
    if (std.mem.endsWith(u8, root, "/usr") or std.mem.endsWith(u8, root, "\\usr")) {
        const local = siblingOf(a, root, "local") orelse return null;
        if (try fromVenv(a, io, local)) |p| return p;
        if (try fromSystemPrefix(a, io, local)) |p| return p;
    }
    return null;
}

fn fromSystemPrefix(a: Allocator, io: std.Io, root: []const u8) Error!?[]const u8 {
    for ([_][]const u8{ "lib", "lib64" }) |libname| {
        const libdir = fsio.join(a, &.{ root, libname });
        // Debian: lib/python3/dist-packages (and python3.X variants).
        if (try ansibleAt(a, io, fsio.join(a, &.{ libdir, "python3/dist-packages" }))) |p| return p;
        const entries = fsio.listDir(a, io, libdir) orelse continue;
        var pys: std.ArrayList([]const u8) = .empty;
        for (entries) |e| {
            if (e.kind != .directory) continue;
            if (!std.mem.startsWith(u8, e.name, "python3")) continue;
            pys.append(a, e.name) catch return error.OutOfMemory;
        }
        std.mem.sort([]const u8, pys.items, {}, descStr);
        for (pys.items) |py| {
            if (try ansibleAt(a, io, fsio.join(a, &.{ libdir, py, "dist-packages" }))) |p| return p;
            if (try ansibleAt(a, io, fsio.join(a, &.{ libdir, py, "site-packages" }))) |p| return p;
        }
    }
    return null;
}

/// `<site_packages>/ansible` when it looks like the ansible package
/// (directory with an `__init__.py`).
fn ansibleAt(a: Allocator, io: std.Io, site_packages: []const u8) Error!?[]const u8 {
    const home = fsio.join(a, &.{ site_packages, "ansible" });
    if (!fsio.isDir(io, home)) return null;
    if (!fsio.fileExists(io, fsio.join(a, &.{ home, "__init__.py" }))) return null;
    return home;
}

/// Resolve a bare executable name against a PATH value.
fn resolveOnPath(a: Allocator, io: std.Io, name: []const u8, path_env: ?[]const u8) Error!?[]const u8 {
    const pe = path_env orelse return null;
    const sep: u8 = if (is_windows) ';' else ':';
    var it = std.mem.splitScalar(u8, pe, sep);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = fsio.join(a, &.{ dir, name });
        if (fsio.fileExists(io, candidate)) return candidate;
        if (is_windows and !std.mem.endsWith(u8, name, ".exe")) {
            const with_exe = std.fmt.allocPrint(a, "{s}.exe", .{candidate}) catch return error.OutOfMemory;
            if (fsio.fileExists(io, with_exe)) return with_exe;
        }
    }
    return null;
}

fn parentDir(path: []const u8) ?[]const u8 {
    var i: usize = path.len;
    while (i > 0) : (i -= 1) {
        const c = path[i - 1];
        if (c == '/' or c == '\\') {
            if (i == 1) return path[0..1]; // root
            return path[0 .. i - 1];
        }
    }
    return null;
}

/// Sibling directory of `path` (same parent, basename `name`).
fn siblingOf(a: Allocator, path: []const u8, name: []const u8) ?[]const u8 {
    const parent = parentDir(path) orelse return null;
    return fsio.join(a, &.{ parent, name });
}

fn descStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .gt;
}

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

fn writeFakeExe(a: Allocator, io: std.Io, root: []const u8) ![]const u8 {
    const exe = fsio.join(a, &.{ root, "bin", "ansible-doc" });
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, fsio.join(a, &.{ root, "bin" }), .{});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "#!/bin/sh\n" });
    return exe;
}

fn makeAnsible(a: Allocator, io: std.Io, site_packages: []const u8) !void {
    const home = fsio.join(a, &.{ site_packages, "ansible" });
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, home, .{});
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = fsio.join(a, &.{ home, "__init__.py" }),
        .data = "",
    });
}

test "fromVenv posix layout" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    const sp = fsio.join(a, &.{ root, "lib", "python3.99", "site-packages" });
    try makeAnsible(a, io, sp);

    const home = (try fromVenv(a, io, root)).?;
    try testing.expect(std.mem.endsWith(u8, home, "site-packages/ansible"));
}

test "fromVenv picks newest python with ansible" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    // ansible only under the older python.
    try makeAnsible(a, io, fsio.join(a, &.{ root, "lib", "python3.11", "site-packages" }));
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, fsio.join(a, &.{ root, "lib", "python3.99", "site-packages" }), .{});

    const home = (try fromVenv(a, io, root)).?;
    try testing.expect(std.mem.indexOf(u8, home, "python3.11") != null);
}

test "fromVenv without ansible" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    try testing.expectEqual(@as(?[]const u8, null), try fromVenv(arena.allocator(), testing.io, buf[0..n]));
}

test "fromExecutable venv bin" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try makeAnsible(a, io, fsio.join(a, &.{ root, "lib", "python3.12", "site-packages" }));
    const exe = try writeFakeExe(a, io, root);

    const home = (try fromExecutable(a, io, exe, null)).?;
    try testing.expect(std.mem.endsWith(u8, home, "site-packages/ansible"));
}

test "fromExecutable system dist-packages" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    // Fake a /usr-shaped prefix: <root>/bin + <root>/lib/python3/dist-packages.
    try makeAnsible(a, io, fsio.join(a, &.{ root, "lib", "python3", "dist-packages" }));
    const exe = try writeFakeExe(a, io, root);

    const home = (try fromExecutable(a, io, exe, null)).?;
    try testing.expect(std.mem.endsWith(u8, home, "dist-packages/ansible"));
}

test "fromExecutable resolves bare name via PATH" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try makeAnsible(a, io, fsio.join(a, &.{ root, "lib", "python3.12", "site-packages" }));
    _ = try writeFakeExe(a, io, root);

    const path_env = std.fmt.allocPrint(a, "/nonexistent:{s}/bin", .{root}) catch return error.OutOfMemory;
    const home = (try fromExecutable(a, io, "ansible-doc", path_env)).?;
    try testing.expect(std.mem.endsWith(u8, home, "site-packages/ansible"));

    try testing.expectEqual(@as(?[]const u8, null), try fromExecutable(a, io, "ansible-doc", "/nonexistent"));
}
