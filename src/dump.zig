//! `--metadata-dump` orchestration: streams the
//! `{"all": {type: {name: ...}}}` JSON document for every target option
//! (plugin types, role, keyword) directly to a writer.
//!
//! Nothing is materialized wholesale: plugin docs are extracted on worker
//! threads into per-task arenas borrowed from a small pool, serialized as
//! soon as their turn comes in the (sorted) output order, and released
//! immediately afterwards. Peak memory for plugin docs is therefore bounded
//! by the in-flight window (a few times the worker count) instead of the
//! whole catalog, while extraction still runs in parallel.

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
const Writer = std.Io.Writer;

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

pub const Error = error{ OutOfMemory, Failed } || Writer.Error;

/// One plugin-doc extraction task.
const Task = struct {
    ptype: PluginType,
    name: []const u8,
};

/// Result of one task, produced by a worker (or inline in serial mode) and
/// consumed by the writer thread in output order. `arena` owns every value
/// in `entry`; it is recycled once the entry's JSON has been written.
const Result = struct {
    done: bool = false,
    ok: bool = false,
    /// error.Failed / error.Removed from the task: the dump must abort
    /// (mirrors the serial fail-fast behavior once workers join).
    dump_failed: bool = false,
    arena: ?*std.heap.ArenaAllocator = null,
    entry: docs_mod.Entry = .{ .failed = "" },
};

const SectionKind = enum { plugins, role, keyword };

const Section = struct {
    name: []const u8,
    kind: SectionKind,
    ptype: PluginType = undefined,
    first_task: usize = 0,
    task_count: usize = 0,
};

/// Bounded parallel extraction pipeline. Workers claim tasks in list order;
/// the writer consumes them strictly in order, so results are written (and
/// their arenas recycled) as soon as their output position is reached.
const Pipeline = struct {
    registry: *plugins_mod.Registry,
    io: std.Io,
    opts: docs_mod.Options,
    tasks: []const Task,
    results: []Result,
    serial: bool = false,
    /// Serial-mode scratch (reset per task; file bytes and other staging
    /// that never survives into results).
    serial_scratch: std.heap.ArenaAllocator = undefined,
    next: std.atomic.Value(u32) = .init(0),
    oom: std.atomic.Value(bool) = .init(false),
    aborted: std.atomic.Value(bool) = .init(false),
    /// Bounds tasks claimed-but-unwritten: workers acquire a permit before
    /// claiming a task; the writer thread returns it after the entry's JSON
    /// is on the wire and its arena has been recycled. Peak memory for
    /// plugin docs is therefore ~permits x largest entry.
    window: std.Io.Semaphore = .{},
    mutex: std.Io.Mutex = .init,
    /// Signaled whenever a result becomes ready.
    cond: std.Io.Condition = .init,
    /// Arena pool sized to the window; recycled across tasks so warm chunks
    /// are reused instead of paying a fresh mmap + page-fault sequence per
    /// plugin.
    arenas: []std.heap.ArenaAllocator,
    free_arenas: []?*std.heap.ArenaAllocator,
    free_len: usize = 0,
    /// Writer-thread cursor for has_action prewarming (see consume()).
    prewarm_idx: usize = 0,
};

fn popArena(p: *Pipeline) ?*std.heap.ArenaAllocator {
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    if (p.free_len == 0) return null;
    p.free_len -= 1;
    return p.free_arenas[p.free_len];
}

fn pushArena(p: *Pipeline, arena: *std.heap.ArenaAllocator) void {
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    p.free_arenas[p.free_len] = arena;
    p.free_len += 1;
}

fn finishTask(p: *Pipeline, i: usize, ok: bool, dump_failed: bool, entry: docs_mod.Entry) void {
    p.mutex.lockUncancelable(p.io);
    p.results[i].ok = ok;
    p.results[i].dump_failed = dump_failed;
    p.results[i].entry = entry;
    p.results[i].done = true;
    p.mutex.unlock(p.io);
    p.cond.broadcast(p.io);
}

fn workerMain(p: *Pipeline) void {
    // Scratch is reset between tasks: file bytes and other staging that
    // never survives into results are not stranded in the task arenas.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    while (true) {
        p.window.waitUncancelable(p.io);
        const i = p.next.fetchAdd(1, .monotonic);
        if (i >= p.tasks.len or p.aborted.load(.acquire)) {
            p.window.post(p.io);
            return;
        }
        const task = p.tasks[i];

        // A (non-abort) permit guarantees a free arena: permits are only
        // issued after the writer recycles the arena it was holding.
        const arena = popArena(p).?;
        _ = arena.reset(.retain_capacity);
        _ = scratch.reset(.retain_capacity);
        p.mutex.lockUncancelable(p.io);
        p.results[i].arena = arena;
        p.mutex.unlock(p.io);

        const entry = docs_mod.getPluginDocs(arena.allocator(), scratch.allocator(), p.io, p.registry, task.ptype, task.name, p.opts) catch |err| switch (err) {
            error.OutOfMemory => {
                p.oom.store(true, .release);
                finishTask(p, i, false, false, .{ .failed = "" });
                continue;
            },
            // warning + skip, like ansible-doc
            error.NotFound => {
                finishTask(p, i, false, false, .{ .failed = "" });
                continue;
            },
            error.Failed, error.Removed => {
                finishTask(p, i, false, true, .{ .failed = "" });
                continue;
            },
        };
        finishTask(p, i, true, false, entry);
    }
}

/// Wait for task `i`'s result (or extract it inline in serial mode).
fn consume(p: *Pipeline, i: usize) Result {
    if (p.serial) {
        const task = p.tasks[i];
        const arena = &p.arenas[0];
        _ = arena.reset(.retain_capacity);
        _ = p.serial_scratch.reset(.retain_capacity);
        const entry = docs_mod.getPluginDocs(arena.allocator(), p.serial_scratch.allocator(), p.io, p.registry, task.ptype, task.name, p.opts) catch |err| switch (err) {
            error.OutOfMemory => {
                p.oom.store(true, .release);
                return .{};
            },
            error.NotFound => return .{},
            error.Failed, error.Removed => return .{ .dump_failed = true },
        };
        return .{ .ok = true, .entry = entry, .arena = arena };
    }

    p.mutex.lockUncancelable(p.io);
    while (!p.results[i].done) {
        // While the head-of-line task is still being extracted, prewarm the
        // has_action cache for upcoming modules so workers stop performing
        // file-existence syscalls under the registry mutex.
        p.mutex.unlock(p.io);
        prewarmAhead(p, i);
        p.mutex.lockUncancelable(p.io);
        if (p.results[i].done) break;
        p.cond.waitUncancelable(p.io, &p.mutex);
    }
    const r = p.results[i];
    p.results[i].arena = null;
    p.mutex.unlock(p.io);
    return r;
}

/// Prewarm has_action for module tasks up to 64 positions ahead of the
/// writer cursor. Runs without the pipeline mutex held.
fn prewarmAhead(p: *Pipeline, head: usize) void {
    const limit = @min(head + 64, p.tasks.len);
    while (p.prewarm_idx < limit) {
        const j = p.prewarm_idx;
        p.prewarm_idx += 1;
        const t = p.tasks[j];
        if (t.ptype == .module) _ = p.registry.hasAction(t.name);
    }
}

/// Release a consumed result: recycle its arena and hand the window permit
/// back so a worker can pick up the next task.
fn recycle(p: *Pipeline, r: Result) void {
    if (p.serial) return;
    if (r.arena) |arena| {
        _ = arena.reset(.retain_capacity);
        pushArena(p, arena);
    }
    p.window.post(p.io);
}

fn writeIndent(w: *Writer, depth: usize) Writer.Error!void {
    var i: usize = 0;
    while (i < depth) : (i += 1) try w.writeAll("    ");
}

fn lessThanStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn sectionLess(_: void, x: Section, y: Section) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

/// Stream the full metadata dump as `json.dumps(..., sort_keys=True,
/// indent=4)` + trailing newline (print() semantics). With
/// `options.no_fail_on_errors`, plugin failures become {"error": ...}
/// entries; otherwise any failure aborts with error.Failed — note that
/// output already written to `w` cannot be unwound, so callers that must
/// not emit partial output on failure (like the CLI) need to stage the
/// stream (see main.zig).
pub fn writeDumpTo(env: Env, options: Options, w: *Writer) Error!void {
    const a = env.a;
    const colls = collections_mod.discover(a, env.io, env.collections_paths) catch return error.OutOfMemory;
    var registry = plugins_mod.Registry.init(a, env.io, env.ansible_home, colls);
    registry.legacy_roots = env.legacy_roots;

    // Collect sections serially: plugin listing populates the registry
    // caches workers only read (under its mutex). Sections are sorted by
    // name first (json.dumps(sort_keys=True) dictates the byte order) and
    // tasks are appended in that same emission order: workers claim tasks
    // sequentially and the writer consumes them sequentially, so the
    // bounded window can never run ahead of the write position.
    var sections: std.ArrayList(Section) = .empty;
    var tasks: std.ArrayList(Task) = .empty;
    for (model.target_options) |ptype| {
        if (options.types) |wanted| {
            var found = false;
            for (wanted) |wv| {
                if (wv == ptype) found = true;
            }
            if (!found) continue;
        }
        sections.append(a, .{
            .name = @tagName(ptype),
            .kind = .plugins,
            .ptype = ptype,
        }) catch return error.OutOfMemory;
    }
    if (options.include_roles) {
        sections.append(a, .{ .name = "role", .kind = .role }) catch return error.OutOfMemory;
    }
    if (options.include_keywords) {
        sections.append(a, .{ .name = "keyword", .kind = .keyword }) catch return error.OutOfMemory;
    }
    std.mem.sort(Section, sections.items, {}, sectionLess);

    for (sections.items) |*sec| {
        if (sec.kind != .plugins) continue;
        const listed = registry.pluginsFor(sec.ptype) catch return error.OutOfMemory;
        var names: std.ArrayList([]const u8) = .empty;
        var it = listed.iterator();
        while (it.next()) |e| names.append(a, e.key_ptr.*) catch return error.OutOfMemory;
        // The output sorts keys, so stream entries in sorted order.
        std.mem.sort([]const u8, names.items, {}, lessThanStr);
        sec.first_task = tasks.items.len;
        sec.task_count = names.items.len;
        for (names.items) |n| tasks.append(a, .{ .ptype = sec.ptype, .name = n }) catch return error.OutOfMemory;
    }

    const results = a.alloc(Result, tasks.items.len) catch return error.OutOfMemory;
    for (results) |*r| r.* = .{};

    const worker_count = if (tasks.items.len > 1 and env.parallel)
        @min(tasks.items.len, @max(1, std.Thread.getCpuCount() catch 1))
    else
        1;
    // The window bounds completed-but-unwritten entries; keep workers busy
    // across a slow head-of-line task without letting them run far ahead.
    const window_size = if (env.parallel and tasks.items.len > 0)
        @min(tasks.items.len, @max(8, worker_count * 3))
    else
        1;

    var p = Pipeline{
        .registry = &registry,
        .io = env.io,
        .opts = .{ .no_fail_on_errors = options.no_fail_on_errors },
        .tasks = tasks.items,
        .results = results,
        .window = .{ .permits = window_size },
        .arenas = a.alloc(std.heap.ArenaAllocator, window_size) catch return error.OutOfMemory,
        .free_arenas = a.alloc(?*std.heap.ArenaAllocator, window_size) catch return error.OutOfMemory,
    };
    for (p.arenas) |*arena| arena.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    p.free_len = window_size;
    for (p.arenas, 0..) |*arena, k| p.free_arenas[k] = arena;

    var threads: std.ArrayList(std.Thread) = .empty;
    var spawned: usize = 0;
    if (env.parallel and tasks.items.len > 1) {
        while (spawned < worker_count) : (spawned += 1) {
            const t = std.Thread.spawn(.{}, workerMain, .{&p}) catch break;
            threads.append(a, t) catch {
                t.join();
                break;
            };
        }
    }
    if (spawned == 0) {
        // Single-threaded mode (or thread spawning failed): extract each
        // task inline as its output position is reached.
        p.serial = true;
        p.serial_scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    }
    defer {
        if (spawned > 0) {
            for (threads.items) |t| t.join();
        } else {
            p.serial_scratch.deinit();
        }
    }

    try w.writeAll("{\n    \"all\": {\n");

    for (sections.items, 0..) |*sec, si| {
        try writeIndent(w, 2);
        try value_mod.writeJsonString(w, sec.name);
        try w.writeAll(": ");

        switch (sec.kind) {
            .keyword => {
                // Small, vendored data: parse into a scratch arena and let
                // writeJson emit the section body (it sorts keys).
                var kw_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer kw_arena.deinit();
                const kw = keywords.dumpKeywords(kw_arena.allocator()) catch return error.OutOfMemory;
                try value_mod.writeJson(w, kw, 2);
            },
            .role => {
                // Roles are collected (paths only), then each spec is
                // parsed and written one at a time.
                const role_list = roles.collectRoles(a, env.io, &registry) catch return error.OutOfMemory;
                var role_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer role_arena.deinit();
                var emitted: usize = 0;
                for (role_list) |role| {
                    _ = role_arena.reset(.retain_capacity);
                    const doc = roles.buildRoleDoc(role_arena.allocator(), env.io, role) catch continue orelse continue;
                    if (emitted == 0) {
                        try w.writeAll("{\n");
                    } else {
                        try w.writeAll(",\n");
                    }
                    try writeIndent(w, 3);
                    try value_mod.writeJsonString(w, role.name);
                    try w.writeAll(": ");
                    try value_mod.writeJson(w, doc, 3);
                    emitted += 1;
                }
                if (emitted == 0) {
                    try w.writeAll("{}");
                } else {
                    try w.writeAll("\n");
                    try writeIndent(w, 2);
                    try w.writeAll("}");
                }
            },
            .plugins => {
                // Staging for {"error": msg} entries (--no-fail-on-errors).
                var err_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer err_arena.deinit();
                var emitted: usize = 0;
                var ti = sec.first_task;
                const end = sec.first_task + sec.task_count;
                while (ti < end) : (ti += 1) {
                    const r = consume(&p, ti);
                    if (p.oom.load(.acquire)) return abortPipeline(&p, spawned, error.OutOfMemory);
                    if (r.dump_failed) return abortPipeline(&p, spawned, error.Failed);
                    if (!r.ok) {
                        recycle(&p, r);
                        continue;
                    }
                    if (emitted == 0) {
                        try w.writeAll("{\n");
                    } else {
                        try w.writeAll(",\n");
                    }
                    try writeIndent(w, 3);
                    try value_mod.writeJsonString(w, p.tasks[ti].name);
                    try w.writeAll(": ");
                    const entry_val: Value = switch (r.entry) {
                        .docs => |v| v,
                        .failed => |msg| blk: {
                            _ = err_arena.reset(.retain_capacity);
                            break :blk errorValue(err_arena.allocator(), msg) catch return error.OutOfMemory;
                        },
                    };
                    try value_mod.writeJson(w, entry_val, 3);
                    emitted += 1;
                    // The arena's values are on the wire: recycle now.
                    recycle(&p, r);
                }
                if (emitted == 0) {
                    try w.writeAll("{}");
                } else {
                    try w.writeAll("\n");
                    try writeIndent(w, 2);
                    try w.writeAll("}");
                }
            },
        }

        try w.writeAll(if (si + 1 < sections.items.len) ",\n" else "\n");
    }

    try w.writeAll("    }\n}\n");
}

/// Abort the pipeline: flag workers, wake anyone blocked on the window, and
/// let the scope exit join them before propagating the error.
fn abortPipeline(p: *Pipeline, worker_count: usize, err: Error) Error {
    if (worker_count > 0) {
        p.aborted.store(true, .release);
        // Wake workers blocked on the window so they observe the abort.
        var k: usize = 0;
        while (k < worker_count) : (k += 1) p.window.post(p.io);
    }
    return err;
}

fn errorValue(a: Allocator, msg: []const u8) !Value {
    const v = try Value.newMap(a);
    try v.asMap().?.put(a, "error", Value{ .string = msg });
    return v;
}
