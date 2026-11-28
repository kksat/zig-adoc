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
        try runDump(init, &opts);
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

    const value = adoc.dump.dump(.{
        .a = a,
        .io = io,
        .ansible_home = home,
        .collections_paths = roots.items,
    }, .{ .no_fail_on_errors = opts.no_fail_on_errors }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Failed => {
            std.debug.print("error: a plugin failed and --no-fail-on-errors was not given\n", .{});
            std.process.exit(1);
        },
    };

    // Stream the JSON directly to stdout: no full-document buffer is
    // materialized, so peak memory stays at the dump value itself.
    var out_buf: [64 * 1024]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &out_buf);
    try adoc.value.writeJson(&fw.interface, value, 0);
    try fw.interface.writeAll("\n");
    try fw.interface.flush();
}
