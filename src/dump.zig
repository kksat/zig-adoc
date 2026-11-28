//! `--metadata-dump` orchestration: builds the `{"all": {type: {name: ...}}}`
//! structure for every target option (plugin types, role, keyword).

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const value_mod = @import("value.zig");
const collections_mod = @import("collections.zig");
const plugins_mod = @import("plugins.zig");
const docs_mod = @import("docs.zig");
const roles = @import("roles.zig");
const keywords = @import("keywords.zig");
const Value = value_mod.Value;
const PluginType = model.PluginType;

pub const Options = struct {
    /// --no-fail-on-errors: report plugin errors inside the JSON.
    no_fail_on_errors: bool = false,
    /// Restrict the dump to specific plugin types (null = all, like
    /// ansible-doc). Roles and keywords are included only when their
    /// section is selected via `include_roles` / `include_keywords`.
    types: ?[]const model.PluginType = null,
    include_roles: bool = true,
    include_keywords: bool = true,
};

pub const Env = struct {
    a: Allocator,
    io: std.Io,
    /// Path to the ansible (ansible-core) python package.
    ansible_home: []const u8,
    /// Collection search-path roots (each contains ansible_collections/).
    collections_paths: []const []const u8,
    /// Roles search paths (in addition to collection roles/ dirs).
    roles_paths: []const []const u8 = &.{},
    /// Legacy plugin roots for ansible.legacy.
    legacy_roots: []const []const u8 = &.{},
    /// Extract plugin docs on worker threads (default true; disable for
    /// single-threaded embedding or debugging).
    parallel: bool = true,
};

pub const Error = error{ OutOfMemory, Failed };

/// One plugin-doc extraction task.
const Task = struct {
    ptype: PluginType,
    name: []const u8,
};

/// Result of one task. The retained arena owning the entry's values lives
/// here by value; the slice holding results is allocated once and never
/// moves, so arena state pointers stay valid until the caller is done with
/// the dump.
const TaskResult = struct {
    entry: docs_mod.Entry = .{ .failed = "" },
    ok: bool = false,
    /// error.Failed / error.Removed from the task: the dump must abort
    /// (mirrors the serial fail-fast behavior once workers join).
    dump_failed: bool = false,
};

const WorkerCtx = struct {
    registry: *plugins_mod.Registry,
    io: std.Io,
    opts: docs_mod.Options,
    tasks: []const Task,
    results: []TaskResult,
    next: std.atomic.Value(u32) = .init(0),
    oom: std.atomic.Value(bool) = .init(false),
    /// One retained arena per participating worker, owning every value the
    /// worker's results reference; kept alive until the caller is done with
    /// the dump. Warm chunks are reused across the worker's tasks instead
    /// of paying a fresh mmap + page-fault sequence per plugin.
    retained: []std.heap.ArenaAllocator,
};

fn workerMain(ctx: *WorkerCtx, slot: usize) void {
    // Scratch is reset between tasks: file bytes and other staging that
    // never survives into results are not stranded in the retained arenas.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = ctx.retained[slot].allocator();
    while (true) {
        const i = ctx.next.fetchAdd(1, .monotonic);
        if (i >= ctx.tasks.len) break;
        const task = ctx.tasks[i];
        const r = &ctx.results[i];
        _ = scratch.reset(.retain_capacity);
        const entry = docs_mod.getPluginDocs(a, scratch.allocator(), ctx.io, ctx.registry, task.ptype, task.name, ctx.opts) catch |err| switch (err) {
            error.OutOfMemory => {
                ctx.oom.store(true, .release);
                continue;
            },
            // warning + skip, like ansible-doc
            error.NotFound => continue,
            error.Failed, error.Removed => {
                r.dump_failed = true;
                continue;
            },
        };
        r.entry = entry;
        r.ok = true;
    }
}

/// Build the full metadata dump value. With `options.no_fail_on_errors`,
/// plugin failures become {"error": ...} entries; otherwise any failure
/// aborts the dump with error.Failed (like ansible-doc).
pub fn dump(env: Env, options: Options) Error!Value {
    const a = env.a;
    const colls = collections_mod.discover(a, env.io, env.collections_paths) catch return error.OutOfMemory;
    var registry = plugins_mod.Registry.init(a, env.io, env.ansible_home, colls);
    registry.legacy_roots = env.legacy_roots;

    const root = Value.newMap(a) catch return error.OutOfMemory;
    const all = Value.newMap(a) catch return error.OutOfMemory;
    root.asMap().?.put(a, "all", all) catch return error.OutOfMemory;
    const am = all.asMap().?;

    // Collect tasks and create the per-type maps serially: plugin listing
    // populates the registry caches workers only read (under its mutex).
    var tasks: std.ArrayList(Task) = .empty;
    var type_maps: std.ArrayList(*value_mod.Map) = .empty;
    var type_names: std.ArrayList([]const u8) = .empty;
    var type_indices: std.ArrayList(usize) = .empty;
    for (model.target_options) |ptype| {
        if (options.types) |wanted| {
            var found = false;
            for (wanted) |w| {
                if (w == ptype) found = true;
            }
            if (!found) continue;
        }
        const type_map = Value.newMap(a) catch return error.OutOfMemory;
        type_maps.append(a, type_map.asMap().?) catch return error.OutOfMemory;
        type_names.append(a, @tagName(ptype)) catch return error.OutOfMemory;

        const listed = registry.pluginsFor(ptype) catch return error.OutOfMemory;
        var it = listed.iterator();
        while (it.next()) |e| {
            tasks.append(a, .{ .ptype = ptype, .name = e.key_ptr.* }) catch return error.OutOfMemory;
            type_indices.append(a, type_maps.items.len - 1) catch return error.OutOfMemory;
        }
    }

    // Extract plugin docs on worker threads. Each worker appends retained
    // values to its own arena (kept alive for the dump's lifetime); workers
    // merge nothing, so the shared maps are only touched from this thread
    // afterwards.
    const results = a.alloc(TaskResult, tasks.items.len) catch return error.OutOfMemory;
    const worker_count = if (tasks.items.len > 1 and env.parallel)
        @min(tasks.items.len, @max(1, std.Thread.getCpuCount() catch 1))
    else
        1;
    const retained = a.alloc(std.heap.ArenaAllocator, worker_count) catch return error.OutOfMemory;
    for (retained) |*arena| arena.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    var ctx = WorkerCtx{
        .registry = &registry,
        .io = env.io,
        .opts = .{ .no_fail_on_errors = options.no_fail_on_errors },
        .tasks = tasks.items,
        .results = results,
        .retained = retained,
    };
    var threads: std.ArrayList(std.Thread) = .empty;
    var spawned: usize = 0;
    while (worker_count > 1 and spawned < worker_count) : (spawned += 1) {
        const t = std.Thread.spawn(.{}, workerMain, .{ &ctx, spawned }) catch break;
        threads.append(a, t) catch {
            t.join();
            break;
        };
    }
    if (spawned > 0) {
        // Prewarm the has_action cache for modules on this thread while the
        // workers run, so they stop performing file-existence syscalls under
        // the registry mutex once entries are warm (resolveResult still runs
        // per task, but only touches cached runtime metadata).
        for (tasks.items) |t| {
            if (t.ptype == .module) _ = registry.hasAction(t.name);
        }
        for (threads.items) |t| t.join();
    } else {
        // Single worker (or thread spawning failed): run everything here.
        workerMain(&ctx, 0);
    }
    if (ctx.oom.load(.acquire)) return error.OutOfMemory;

    // Merge results into the per-type maps (JSON output sorts keys, so
    // merge order does not affect the bytes).
    for (results, 0..) |*r, i| {
        if (r.dump_failed) return error.Failed;
        if (!r.ok) continue;
        const tm = type_maps.items[type_indices.items[i]];
        switch (r.entry) {
            .docs => |v| tm.put(a, tasks.items[i].name, v) catch return error.OutOfMemory,
            .failed => |msg| tm.put(a, tasks.items[i].name, errorValue(a, msg) catch return error.OutOfMemory) catch return error.OutOfMemory,
        }
    }
    for (type_maps.items, type_names.items) |tm, tag_name| {
        am.put(a, tag_name, .{ .map = tm }) catch return error.OutOfMemory;
    }

    // role
    if (options.include_roles) {
        const role_map = roles.dumpRoles(a, env.io, &registry) catch return error.OutOfMemory;
        am.put(a, "role", role_map) catch return error.OutOfMemory;
    }

    // keyword
    if (options.include_keywords) {
        const keyword_map = keywords.dumpKeywords(a) catch return error.OutOfMemory;
        am.put(a, "keyword", keyword_map) catch return error.OutOfMemory;
    }

    return root;
}

fn errorValue(a: Allocator, msg: []const u8) !Value {
    const v = try Value.newMap(a);
    try v.asMap().?.put(a, "error", Value{ .string = msg });
    return v;
}
