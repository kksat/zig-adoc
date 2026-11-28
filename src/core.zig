//! ansible-core version probing and the parity support contract.
//!
//! `--metadata-dump` output is parity-pinned to a specific ansible-core
//! line (see `docs/parity.md`): the `keyword` section is vendored per
//! release (`keywords_data.json`), and loader/doc semantics drift between
//! minors. Embedding consumers should probe the installed core under
//! `ansible_home` and decide whether to proceed or fall back to their own
//! subprocess path — `dump.Env.check_core_version` (default true) does
//! exactly that, failing the dump with `error.UnsupportedCore` instead of
//! silently emitting pinned-line-shaped output for a different release.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fsio = @import("fsio.zig");

/// The ansible-core line zig-adoc is parity-pinned to (requirements.txt /
/// the `zig build compare` gate).
pub const pinned = Version{
    .major = 2,
    .minor = 22,
    .patch = 0,
    .raw = "2.22.0",
};

/// A parsed ansible-core `__version__`.
pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,
    /// The full `__version__` text, e.g. "2.22.0" or "2.23.0.dev0".
    /// Useful for cache fingerprinting (zals's `computeFingerprint`
    /// equivalent of `ansible-doc --version`).
    raw: []const u8,

    /// True for development/pre-release suffixes ("2.23.0.dev0",
    /// "2.18.0a1", "2.18.0rc1"): never eligible for the parity line.
    pub fn isPrerelease(self: Version) bool {
        for (self.raw) |c| {
            if (std.ascii.isAlphabetic(c)) return true;
        }
        return false;
    }
};

/// How an installed core relates to the parity-pinned line.
///
/// - `supported`: same major.minor as `pinned` (patch releases are
///   accepted; they do not change the dump shape).
/// - `untested`: a stable ansible-core release on a different minor of
///   the same major. The plugin/module sections are read live from disk,
///   but the vendored keyword/jinja2 data and any behavior drift are not
///   verified against it.
/// - `unsupported`: pre-release builds or a different major version.
pub const Support = enum { supported, untested, unsupported };

pub fn support(v: Version) Support {
    if (v.isPrerelease()) return .unsupported;
    if (v.major != pinned.major) return .unsupported;
    if (v.minor == pinned.minor) return .supported;
    return .untested;
}

pub fn isSupported(v: Version) bool {
    return support(v) == .supported;
}

pub const ProbeError = error{ NotFound, OutOfMemory };

/// Read the installed ansible-core version from `ansible_home`:
/// `ansible/release.py`'s `__version__` assignment, falling back to the
/// adjacent `ansible_core-*.dist-info`/`ansible-*.dist-info` METADATA
/// (some install methods ship no release.py). Returns error.NotFound when
/// neither is present — treat that as an unusable `ansible_home`.
pub fn probe(a: Allocator, io: std.Io, ansible_home: []const u8) ProbeError!Version {
    const release = fsio.join(a, &.{ ansible_home, "release.py" });
    if (fsio.readFile(a, io, release, 64 << 10)) |text| {
        if (extractVersionAssignment(text)) |raw| {
            return parse(a, raw) orelse error.NotFound;
        }
    }

    const parent = std.fs.path.dirname(ansible_home) orelse return error.NotFound;
    const entries = fsio.listDir(a, io, parent) orelse return error.NotFound;
    for (entries) |e| {
        if (e.kind != .directory) continue;
        if (!std.mem.startsWith(u8, e.name, "ansible_core-") and !std.mem.startsWith(u8, e.name, "ansible-")) continue;
        if (!std.mem.endsWith(u8, e.name, ".dist-info")) continue;
        const meta = fsio.join(a, &.{ fsio.join(a, &.{ parent, e.name }), "METADATA" });
        const text = fsio.readFile(a, io, meta, 1 << 20) orelse continue;
        if (extractMetadataVersion(text)) |raw| {
            return parse(a, raw) orelse error.NotFound;
        }
    }
    return error.NotFound;
}

/// Parse "MAJOR.MINOR[.PATCH]" (patch defaults to 0). Returns null for
/// garbage; the raw text is duplicated into `a`.
pub fn parse(a: Allocator, raw: []const u8) ?Version {
    var it = std.mem.splitScalar(u8, raw, '.');
    const major_s = it.next() orelse return null;
    const minor_s = it.next() orelse return null;
    const patch_s = it.next() orelse "0";
    const major = std.fmt.parseInt(u32, major_s, 10) catch return null;
    const minor = std.fmt.parseInt(u32, minor_s, 10) catch return null;
    const patch = std.fmt.parseInt(u32, patch_s, 10) catch return null;
    return .{
        .major = major,
        .minor = minor,
        .patch = patch,
        .raw = a.dupe(u8, raw) catch return null,
    };
}

/// Find `__version__ = '...'` in release.py source.
fn extractVersionAssignment(text: []const u8) ?[]const u8 {
    const key = "__version__";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, key)) |at| {
        var j = at + key.len;
        while (j < text.len and (text[j] == ' ' or text[j] == '\t')) j += 1;
        if (j >= text.len or text[j] != '=') {
            i = at + key.len;
            continue;
        }
        j += 1;
        while (j < text.len and (text[j] == ' ' or text[j] == '\t')) j += 1;
        if (j >= text.len or (text[j] != '\'' and text[j] != '"')) {
            i = at + key.len;
            continue;
        }
        const quote = text[j];
        j += 1;
        const end = std.mem.indexOfScalarPos(u8, text, j, quote) orelse return null;
        return text[j..end];
    }
    return null;
}

/// Find "Version: X" in a METADATA file (first match wins).
fn extractMetadataVersion(text: []const u8) ?[]const u8 {
    const prefix = "Version:";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) {
            return std.mem.trim(u8, line[prefix.len..], " \t\r");
        }
    }
    return null;
}

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

test "parse versions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const v = parse(a, "2.22.0").?;
    try testing.expectEqual(@as(u32, 2), v.major);
    try testing.expectEqual(@as(u32, 22), v.minor);
    try testing.expectEqual(@as(u32, 0), v.patch);
    try testing.expect(!v.isPrerelease());

    const dev = parse(a, "2.23.0.dev0").?;
    try testing.expect(dev.isPrerelease());

    const no_patch = parse(a, "2.22").?;
    try testing.expectEqual(@as(u32, 0), no_patch.patch);

    try testing.expect(parse(a, "devel") == null);
    try testing.expect(parse(a, "") == null);
}

test "support matrix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(Support.supported, support(parse(a, "2.22.0").?));
    try testing.expectEqual(Support.supported, support(parse(a, "2.22.3").?));
    try testing.expectEqual(Support.untested, support(parse(a, "2.18.20").?));
    try testing.expectEqual(Support.untested, support(parse(a, "2.23.0").?));
    try testing.expectEqual(Support.unsupported, support(parse(a, "2.23.0.dev0").?));
    try testing.expectEqual(Support.unsupported, support(parse(a, "3.0.0").?));
}

test "extract version assignment" {
    const src =
        \\"""..."""
        \\__version__ = '2.22.0'
        \\__author__ = "..."
    ;
    try testing.expectEqualStrings("2.22.0", extractVersionAssignment(src).?);
    const src2 = "__version__=\"2.19.1a1\"\n";
    try testing.expectEqualStrings("2.19.1a1", extractVersionAssignment(src2).?);
    try testing.expect(extractVersionAssignment("no version here") == null);
}

test "extract metadata version" {
    const src = "Metadata-Version: 2.1\nName: ansible-core\nVersion: 2.22.0\n";
    try testing.expectEqualStrings("2.22.0", extractMetadataVersion(src).?);
}

test "probe reads release.py" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    const home = fsio.join(a, &.{ root, "ansible" });
    _ = std.Io.Dir.cwd().createDirPathOpen(io, home, .{}) catch unreachable;
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = fsio.join(a, &.{ home, "release.py" }),
        .data = "__version__ = '2.22.0'\n",
    });

    const v = try probe(a, io, home);
    try testing.expect(isSupported(v));
    try testing.expectEqualStrings("2.22.0", v.raw);
}

test "probe falls back to dist-info" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    const home = fsio.join(a, &.{ root, "ansible" });
    _ = std.Io.Dir.cwd().createDirPathOpen(io, home, .{}) catch unreachable;
    const dist = fsio.join(a, &.{ root, "ansible_core-2.18.20.dist-info" });
    _ = std.Io.Dir.cwd().createDirPathOpen(io, dist, .{}) catch unreachable;
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = fsio.join(a, &.{ dist, "METADATA" }),
        .data = "Name: ansible-core\nVersion: 2.18.20\n",
    });

    const v = try probe(a, io, home);
    try testing.expectEqualStrings("2.18.20", v.raw);
    try testing.expectEqual(Support.untested, support(v));
}

test "probe not found" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    try testing.expectError(error.NotFound, probe(arena.allocator(), testing.io, buf[0..n]));
}
