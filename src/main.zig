//! `adoc` CLI — mirrors the `ansible-doc --metadata-dump` surface.

const std = @import("std");
const adoc = @import("adoc");

const usage =
    \\adoc — ansible-doc --metadata-dump reimplementation
    \\
    \\Usage:
    \\  adoc --metadata-dump [options]
    \\  adoc --list-plugins TYPE [options]   (debug: list plugin names)
    \\
    \\Options:
    \\  --metadata-dump          Dump JSON metadata for all entries.
    \\  --collections-path PATH  Collection search path (colon-separated;
    \\                           also ANSIBLE_COLLECTIONS_PATH).
    \\  --ansible-home PATH      Path to the ansible (ansible-core) Python
    \\                           package providing ansible.builtin plugins.
    \\  --no-fail-on-errors      Report errors inside the JSON instead of
    \\                           failing (mirrors the ansible-doc flag).
    \\  --allow-unsupported-core Skip the ansible-core version check
    \\                           (parity is pinned to a specific core line).
    \\  -h, --help               Show this help.
    \\
;

const Options = struct {
    dump: bool = false,
    list_type: ?[]const u8 = null,
    collections_path: ?[]const u8 = null,
    ansible_home: ?[]const u8 = null,
    no_fail_on_errors: bool = false,
    /// Skip the ansible-core version check (for the comparison harness,
    /// which deliberately runs against other core versions).
    allow_unsupported_core: bool = false,
};

const NextArg = enum { collections_path, ansible_home, list_type };

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args.deinit();
    _ = args.next(); // argv0

    var opts = Options{};
    var next: ?NextArg = null;
    var pending_list_type = false;
    while (args.next()) |arg| {
        if (next) |n| {
            switch (n) {
                .collections_path => opts.collections_path = arg,
                .ansible_home => opts.ansible_home = arg,
                .list_type => unreachable,
            }
            next = null;
            continue;
        }
        if (pending_list_type) {
            opts.list_type = arg;
            pending_list_type = false;
        } else if (std.mem.eql(u8, arg, "--collections-path")) {
            next = .collections_path;
        } else if (std.mem.eql(u8, arg, "--ansible-home")) {
            next = .ansible_home;
        } else if (std.mem.eql(u8, arg, "--list-plugins")) {
            pending_list_type = true;
        } else if (std.mem.eql(u8, arg, "--metadata-dump")) {
            opts.dump = true;
        } else if (std.mem.eql(u8, arg, "--no-fail-on-errors")) {
            opts.no_fail_on_errors = true;
        } else if (std.mem.eql(u8, arg, "--allow-unsupported-core")) {
            opts.allow_unsupported_core = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try std.Io.File.stdout().writeStreamingAll(init.io, usage);
            return;
        } else {
            std.debug.print("unknown argument: {s}\n\n{s}", .{ arg, usage });
            std.process.exit(2);
        }
    }

    if (opts.list_type != null) {
        try runList(init, &opts);
        return;
    }
    if (opts.dump) {
        runDump(init, &opts) catch |e| switch (e) {
            // Message already printed; exit like ansible-doc.
            error.DumpFailed => std.process.exit(1),
            else => return e,
        };
        return;
    }
    if (!opts.dump) {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    }

    std.debug.print("error: --metadata-dump is not implemented yet\n", .{});
    std.process.exit(1);
}

fn runList(init: std.process.Init, opts: *Options) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const io = init.io;
    const ptype = adoc.model.PluginType.fromString(opts.list_type.?) orelse {
        std.debug.print("unknown plugin type: {s}\n", .{opts.list_type.?});
        std.process.exit(2);
    };
    const home = opts.ansible_home orelse {
        std.debug.print("error: --ansible-home is required\n", .{});
        std.process.exit(2);
    };
    var roots: std.ArrayList([]const u8) = .empty;
    if (opts.collections_path) |cp| {
        var it = std.mem.splitScalar(u8, cp, ':');
        while (it.next()) |p| {
            if (p.len > 0) try roots.append(a, p);
        }
    }
    const colls = try adoc.collections.discover(a, io, roots.items);
    var registry = adoc.plugins.Registry.init(a, io, home, colls);
    const map = try registry.pluginsFor(ptype);

    var names: std.ArrayList([]const u8) = .empty;
    var it = map.keyIterator();
    while (it.next()) |k| try names.append(a, k.*);
    std.mem.sort([]const u8, names.items, {}, lessThanStr);
    const stdout = std.Io.File.stdout();
    var aw: std.Io.Writer.Allocating = .init(a);
    for (names.items) |n| try aw.writer.print("{s}\n", .{n});
    try stdout.writeStreamingAll(io, aw.written());
}

fn lessThanStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn runDump(init: std.process.Init, opts: *Options) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;

    const home = opts.ansible_home orelse {
        std.debug.print("error: --ansible-home is required\n", .{});
        std.process.exit(2);
    };
    var roots: std.ArrayList([]const u8) = .empty;
    if (opts.collections_path) |cp| {
        var it = std.mem.splitScalar(u8, cp, ':');
        while (it.next()) |p| {
            if (p.len > 0) try roots.append(a, p);
        }
    }

    var stats_out: adoc.dump.Stats = .{};
    const env = adoc.dump.Env{
        .a = a,
        .io = io,
        .ansible_home = home,
        .collections_paths = roots.items,
        .check_core_version = !opts.allow_unsupported_core,
        .stats = &stats_out,
    };
    const dump_opts = adoc.dump.Options{ .no_fail_on_errors = opts.no_fail_on_errors };

    if (opts.no_fail_on_errors) {
        // Errors are reported inside the JSON, so the dump cannot fail
        // mid-stream: stream straight to stdout. Plugin docs are extracted,
        // serialized, and released as the output is written; peak memory
        // stays bounded by the extraction window instead of the catalog.
        var out_buf: [64 * 1024]u8 = undefined;
        var fw = std.Io.File.stdout().writer(io, &out_buf);
        const stats = adoc.dump.writeDumpTo(env, dump_opts, &fw.interface) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedCore => {
                printUnsupportedCore(a, io, home);
                return error.DumpFailed;
            },
            error.Cancelled => {
                std.debug.print("error: dump cancelled\n", .{});
                return error.DumpFailed;
            },
            else => {
                std.debug.print("error: writing the dump failed\n", .{});
                return error.DumpFailed;
            },
        };
        try fw.interface.flush();
        reportStats(stats);
        return;
    }

    // Fail-fast mode: the dump must not emit anything to stdout unless the
    // whole catalog extracts cleanly (ansible-doc builds the structure and
    // only prints at the very end). Stage the stream in a temp file and
    // splice it to stdout on success, so memory stays bounded either way.
    var tmp_buf: [128]u8 = undefined;
    const tmp_path = makeTempPath(io, init.environ_map, &tmp_buf);
    const file = std.Io.Dir.createFileAbsolute(io, tmp_path, .{}) catch |e| switch (e) {
        else => {
            std.debug.print("error: cannot create temp file {s}: {s}\n", .{ tmp_path, @errorName(e) });
            return error.DumpFailed;
        },
    };
    defer std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};
    {
        var out_buf: [64 * 1024]u8 = undefined;
        var fw = file.writer(io, &out_buf);
        const stats = adoc.dump.writeDumpTo(env, dump_opts, &fw.interface) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => {
                if (stats_out.first_failure) |f| {
                    std.debug.print("error: {s} plugin '{s}' failed: {s}\n", .{ f.section, f.name, f.message });
                    std.debug.print("error: --no-fail-on-errors was not given\n", .{});
                } else {
                    std.debug.print("error: a plugin failed and --no-fail-on-errors was not given\n", .{});
                }
                return error.DumpFailed;
            },
            error.UnsupportedCore => {
                printUnsupportedCore(a, io, home);
                return error.DumpFailed;
            },
            error.Cancelled => {
                std.debug.print("error: dump cancelled\n", .{});
                return error.DumpFailed;
            },
            else => {
                std.debug.print("error: writing the dump failed\n", .{});
                return error.DumpFailed;
            },
        };
        try fw.interface.flush();
        _ = stats;
    }    file.close(io);

    // Success: splice the staged file to stdout.
    const rf = std.Io.Dir.openFileAbsolute(io, tmp_path, .{}) catch |e| switch (e) {
        else => {
            std.debug.print("error: cannot reopen temp file {s}: {s}\n", .{ tmp_path, @errorName(e) });
            return error.DumpFailed;
        },
    };
    defer rf.close(io);
    var in_buf: [64 * 1024]u8 = undefined;
    var fr = rf.reader(io, &in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &out_buf);
    _ = fr.interface.streamRemaining(&fw.interface) catch {
        std.debug.print("error: copying the dump to stdout failed\n", .{});
        return error.DumpFailed;
    };
    try fw.interface.flush();
    reportStats(stats_out);
}

/// Unique path in the platform temp directory for the fail-fast staging
/// file (TMPDIR/TEMP/TMP, falling back to /tmp — the old hardcoded /tmp
/// made manual verification impossible on Windows).
fn makeTempPath(io: std.Io, environ: *std.process.Environ.Map, buf: []u8) []const u8 {
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const base = tempDir(environ);
    return std.fmt.bufPrint(buf, "{s}/adoc-dump-{x}.json", .{
        base,
        std.mem.readInt(u64, &rnd, .little),
    }) catch "/tmp/adoc-dump.json";
}

fn tempDir(environ: *std.process.Environ.Map) []const u8 {
    for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| {
        if (environ.get(name)) |v| {
            if (v.len > 0) return v;
        }
    }
    return "/tmp";
}

fn printUnsupportedCore(a: std.mem.Allocator, io: std.Io, home: []const u8) void {
    if (adoc.core.probe(a, io, home) catch null) |v| {
        std.debug.print("error: ansible-core {s} at '{s}' is not on the parity-supported line (ansible-core {d}.{d}.x); pass --allow-unsupported-core to override\n", .{ v.raw, home, adoc.core.pinned.major, adoc.core.pinned.minor });
    } else {
        std.debug.print("error: cannot determine the ansible-core version at '{s}'; pass --allow-unsupported-core to override\n", .{home});
    }
}

/// Warn about skipped/errored plugins like ansible-doc's stderr output
/// (counts only — the per-plugin warning lines are a documented
/// deviation).
fn reportStats(stats: adoc.dump.Stats) void {
    if (stats.errored > 0 or stats.skipped > 0) {
        std.debug.print("warning: {d} plugins errored, {d} skipped, {d} emitted\n", .{ stats.errored, stats.skipped, stats.emitted });
    }
}
