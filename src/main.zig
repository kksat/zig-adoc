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
    \\  -h, --help               Show this help.
    \\
;

const Options = struct {
    dump: bool = false,
    list_type: ?[]const u8 = null,
    collections_path: ?[]const u8 = null,
    ansible_home: ?[]const u8 = null,
    no_fail_on_errors: bool = false,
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

    const env = adoc.dump.Env{
        .a = a,
        .io = io,
        .ansible_home = home,
        .collections_paths = roots.items,
    };
    const dump_opts = adoc.dump.Options{ .no_fail_on_errors = opts.no_fail_on_errors };

    if (opts.no_fail_on_errors) {
        // Errors are reported inside the JSON, so the dump cannot fail
        // mid-stream: stream straight to stdout. Plugin docs are extracted,
        // serialized, and released as the output is written; peak memory
        // stays bounded by the extraction window instead of the catalog.
        var out_buf: [64 * 1024]u8 = undefined;
        var fw = std.Io.File.stdout().writer(io, &out_buf);
        adoc.dump.writeDumpTo(env, dump_opts, &fw.interface) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.debug.print("error: writing the dump failed\n", .{});
                return error.DumpFailed;
            },
        };
        try fw.interface.flush();
        return;
    }

    // Fail-fast mode: the dump must not emit anything to stdout unless the
    // whole catalog extracts cleanly (ansible-doc builds the structure and
    // only prints at the very end). Stage the stream in a temp file and
    // splice it to stdout on success, so memory stays bounded either way.
    var tmp_buf: [128]u8 = undefined;
    const tmp_path = makeTempPath(io, &tmp_buf);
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
        adoc.dump.writeDumpTo(env, dump_opts, &fw.interface) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => {
                std.debug.print("error: a plugin failed and --no-fail-on-errors was not given\n", .{});
                return error.DumpFailed;
            },
            else => {
                std.debug.print("error: writing the dump failed\n", .{});
                return error.DumpFailed;
            },
        };
        try fw.interface.flush();
    }
    file.close(io);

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
}

/// Unique path under /tmp for the fail-fast staging file.
fn makeTempPath(io: std.Io, buf: []u8) []const u8 {
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    return std.fmt.bufPrint(buf, "/tmp/adoc-dump-{x}.json", .{
        std.mem.readInt(u64, &rnd, .little),
    }) catch "/tmp/adoc-dump.json";
}
