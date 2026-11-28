//! `--metadata-dump` orchestration: streams the
//! `{"all": {type: {name: ...}}}` document for every target option
//! (plugin types, role, keyword) directly to a writer — or feeds the same
//! entries, as `adoc.value.Value` trees, to a caller-provided sink
//! (`dumpEntriesTo`) so embedders skip the JSON text round-trip.
//!
//! Nothing is materialized wholesale: plugin docs are extracted on worker
//! threads into per-task arenas borrowed from a small pool, serialized as
//! soon as their turn comes in the (sorted) output order, and released
//! immediately afterwards. Peak memory for plugin docs is therefore bounded
//! by the in-flight window (a few times the worker count) instead of the
//! whole catalog, while extraction still runs in parallel.
//!
//! Both entry points share one pipeline and one entry order, so the values
//! path is a thin wrapper over the parity-tested JSON path (same
//! extraction, same order, same error classification).

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const value_mod = @import("value.zig");
const collections_mod = @import("collections.zig");
const plugins_mod = @import("plugins.zig");
const docs_mod = @import("docs.zig");
const roles = @import("roles.zig");
const keywords = @import("keywords.zig");
const core = @import("core.zig");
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
    /// Extract plugin docs on worker threads (default true). Embedders
    /// that call the dump from their own (possibly bounded) thread pool —
    /// like an LSP server — should pass false: the dump then extracts
    /// each task inline on the calling thread with the same bounded
    /// memory, and the embedding does not pay for threads it cannot
    /// afford.
    parallel: bool = true,
    /// Number of extraction worker threads (null = one per CPU core).
    /// Only meaningful with `parallel = true`; 0 is treated as 1.
    worker_count: ?usize = null,
    /// Cooperative cancellation token, checked between extraction tasks.
    /// Set it (e.g. from an LSP shutdown handler) to abort a running dump
    /// with `error.Cancelled`; cancellation latency is bounded by one
    /// plugin-doc extraction.
    cancel: ?*std.atomic.Value(bool) = null,
    /// Verify that the ansible-core installed under `ansible_home` is on
    /// the parity-supported line, failing with `error.UnsupportedCore`
    /// otherwise (default true). Consumers that implement their own
    /// version policy via `adoc.core.probe` can opt out — see
    /// docs/embedding.md for what drifts between core versions.
    check_core_version: bool = true,
    /// Optional out-parameter receiving the run's `Stats` — including
    /// when the dump fails, so callers can log the first plugin failure
    /// and the listed/errored/skipped counts on error paths.
    stats: ?*Stats = null,
};

pub const Error = error{ OutOfMemory, Failed, UnsupportedCore, Cancelled } || Writer.Error;

/// The first plugin failure (strict mode aborts the dump on it).
pub const Failure = struct {
    /// Section the plugin belongs to ("module", "filter", ...).
    section: []const u8,
    /// Plugin name (FQCN) as listed.
    name: []const u8,
    /// ansible-doc's error entry text.
    message: []const u8,
};

/// Outcome counters for one dump run. With `no_fail_on_errors`, `errored`
/// entries are embedded in the output as `{"error": ...}`; otherwise the
/// first one aborts the dump with `error.Failed` and is reported in
/// `first_failure` (the message is also available in no-fail mode for
/// logging).
pub const Stats = struct {
    /// Plugin tasks queued for extraction.
    listed: usize = 0,
    /// Entries emitted (docs or error entries).
    emitted: usize = 0,
    /// Entries that were plugin errors.
    errored: usize = 0,
    /// Plugins skipped with a warning (unresolvable at doc time, like
    /// ansible-doc's NotFound warnings).
    skipped: usize = 0,
    first_failure: ?Failure = null,
};

/// Callback sink for `dumpEntriesTo`: receive the dump's entries as
/// `adoc.value.Value` trees instead of JSON text. Entries arrive in dump
/// order (sections sorted by name, entries sorted by name within each
/// section) — the same order the JSON document is written in.
pub const Sink = struct {
    ctx: *anyopaque,
    /// A section opened: `name` is the plugin type name, "role", or
    /// "keyword".
    onSection: *const fn (ctx: *anyopaque, name: []const u8) anyerror!void,
    /// One entry of the current section. `entry`'s values (and `name`)
    /// are only valid until the callback returns: the extraction arena is
    /// recycled immediately afterwards. Copy out whatever must survive.
    /// `.failed` entries are delivered only in no-fail mode; in strict
    /// mode the dump aborts with `error.Failed` before delivering them
    /// (see `Stats.first_failure`).
    onEntry: *const fn (ctx: *anyopaque, name: []const u8, entry: docs_mod.Entry) anyerror!void,
};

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
    /// Cancellation was observed: the dump must unwind.
    cancelled: bool = false,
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
    /// that never survive into results).
    serial_scratch: std.heap.ArenaAllocator = undefined,
    next: std.atomic.Value(u32) = .init(0),
    oom: std.atomic.Value(bool) = .init(false),
    aborted: std.atomic.Value(bool) = .init(false),
    /// Cooperative cancellation token (null = never cancelled).
    cancel: ?*std.atomic.Value(bool) = null,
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

fn finishTask(p: *Pipeline, i: usize, ok: bool, entry: docs_mod.Entry) void {
    p.mutex.lockUncancelable(p.io);
    p.results[i].ok = ok;
    p.results[i].entry = entry;
    p.results[i].done = true;
    p.mutex.unlock(p.io);
    p.cond.broadcast(p.io);
}

/// Flag the pipeline aborted (workers exit, blocked consumers wake) —
/// used by a worker that observes the cancellation token.
fn requestAbort(p: *Pipeline) void {
    p.mutex.lockUncancelable(p.io);
    p.aborted.store(true, .release);
    p.mutex.unlock(p.io);
    p.cond.broadcast(p.io);
}

fn cancelRequested(p: *Pipeline) bool {
    const c = p.cancel orelse return false;
    return c.load(.acquire);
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
        if (cancelRequested(p)) {
            requestAbort(p);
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
                finishTask(p, i, false, .{ .failed = "" });
                continue;
            },
            // warning + skip, like ansible-doc
            error.NotFound => {
                finishTask(p, i, false, .{ .failed = "" });
                continue;
            },
        };
        finishTask(p, i, true, entry);
    }
}

/// Wait for task `i`'s result (or extract it inline in serial mode).
fn consume(p: *Pipeline, i: usize) Result {
    if (p.serial) {
        if (cancelRequested(p)) return .{ .cancelled = true };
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
        if (p.aborted.load(.acquire)) {
            p.mutex.unlock(p.io);
            return .{ .cancelled = true };
        }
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

/// JSON emitter for `writeDumpTo`: reproduces
/// `json.dumps(..., sort_keys=True, indent=4)` section framing exactly.
const JsonSink = struct {
    w: *Writer,
    emitted: usize = 0,
    /// Staging for {"error": msg} entries (--no-fail-on-errors).
    err_arena: std.heap.ArenaAllocator,

    fn beginSection(self: *JsonSink, name: []const u8) Writer.Error!void {
        try writeIndent(self.w, 2);
        try value_mod.writeJsonString(self.w, name);
        try self.w.writeAll(": ");
        self.emitted = 0;
    }

    fn entry(self: *JsonSink, name: []const u8, e: docs_mod.Entry) Writer.Error!void {
        if (self.emitted == 0) {
            try self.w.writeAll("{\n");
        } else {
            try self.w.writeAll(",\n");
        }
        try writeIndent(self.w, 3);
        try value_mod.writeJsonString(self.w, name);
        try self.w.writeAll(": ");
        const v: Value = switch (e) {
            .docs => |v| v,
            .failed => |msg| blk: {
                _ = self.err_arena.reset(.retain_capacity);
                break :blk errorValue(self.err_arena.allocator(), msg) catch |oom| switch (oom) {
                    // errorValue only fails on allocation; surface it as a
                    // write failure since JsonSink cannot return OOM.
                    error.OutOfMemory => return error.WriteFailed,
                };
            },
        };
        try value_mod.writeJson(self.w, v, 3);
        self.emitted += 1;
    }

    fn endSection(self: *JsonSink, more: bool) Writer.Error!void {
        if (self.emitted == 0) {
            try self.w.writeAll("{}");
        } else {
            try self.w.writeAll("\n");
            try writeIndent(self.w, 2);
            try self.w.writeAll("}");
        }
        // Section separator: ",\n" before the next section, "\n" before
        // the closing "all" brace.
        try self.w.writeAll(if (more) ",\n" else "\n");
    }
};

/// Vtable adapter for `dumpEntriesTo`.
const VtableSink = struct {
    sink: Sink,

    fn beginSection(self: *VtableSink, name: []const u8) anyerror!void {
        try self.sink.onSection(self.sink.ctx, name);
    }

    fn entry(self: *VtableSink, name: []const u8, e: docs_mod.Entry) anyerror!void {
        try self.sink.onEntry(self.sink.ctx, name, e);
    }

    fn endSection(self: *VtableSink, more: bool) anyerror!void {
        _ = self;
        _ = more;
    }
};

/// Stream the full metadata dump as `json.dumps(..., sort_keys=True,
/// indent=4)` + trailing newline (print() semantics), returning outcome
/// counters (first plugin failure, listed/errored/skipped counts — see
/// `Stats`). With `options.no_fail_on_errors`, plugin failures become
/// {"error": ...} entries; otherwise any failure aborts with error.Failed —
/// note that output already written to `w` cannot be unwound, so callers
/// that must not emit partial output on failure (like the CLI) need to
/// stage the stream (see main.zig).
pub fn writeDumpTo(env: Env, options: Options, w: *Writer) Error!Stats {
    try w.writeAll("{\n    \"all\": {\n");
    var sink = JsonSink{ .w = w, .err_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    defer sink.err_arena.deinit();
    const stats = run(env, options, &sink) catch |err| {
        // JsonSink only produces Writer.Error plus the pipeline's own
        // error set; anything else is unreachable but still mapped.
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Failed => error.Failed,
            error.UnsupportedCore => error.UnsupportedCore,
            error.Cancelled => error.Cancelled,
            error.WriteFailed => error.WriteFailed,
            else => error.Failed,
        };
    };
    try w.writeAll("    }\n}\n");
    return stats;
}

/// Feed the dump's entries to a callback sink as `Value` trees — the same
/// pipeline, order, and error classification as `writeDumpTo`, without the
/// JSON text round-trip. Errors returned by the sink callbacks abort the
/// dump (propagated as-is after the pipeline is unwound); the returned
/// `Stats` mirror writeDumpTo's.
pub fn dumpEntriesTo(env: Env, options: Options, sink: Sink) anyerror!Stats {
    var vs = VtableSink{ .sink = sink };
    return run(env, options, &vs);
}

/// Shared walker: sections in sorted order, entries in sorted order within
/// each section, plugin extraction through the bounded pipeline.
fn run(env: Env, options: Options, sink: anytype) anyerror!Stats {
    const a = env.a;
    var stats = Stats{};
    // Copy (partial) stats to the caller's out-param even when the dump
    // unwinds with an error, so failure diagnostics survive.
    defer {
        if (env.stats) |out| out.* = stats;
    }

    // Version contract: refuse to emit pinned-line-shaped output for a
    // different ansible-core unless the consumer opted out (and probed
    // itself, or accepts the drift — see docs/embedding.md).
    if (env.check_core_version) {
        const v = core.probe(a, env.io, env.ansible_home) catch return error.UnsupportedCore;
        if (!core.isSupported(v)) return error.UnsupportedCore;
    }

    const colls = collections_mod.discover(a, env.io, env.collections_paths) catch return error.OutOfMemory;
    var registry = plugins_mod.Registry.init(a, env.io, env.ansible_home, colls);
    registry.legacy_roots = env.legacy_roots;
    registry.role_paths = env.roles_paths;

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
    stats.listed = tasks.items.len;

    const results = a.alloc(Result, tasks.items.len) catch return error.OutOfMemory;
    for (results) |*r| r.* = .{};

    const requested_workers = env.worker_count orelse (@max(1, std.Thread.getCpuCount() catch 1));
    const worker_count = if (tasks.items.len > 1 and env.parallel)
        @min(tasks.items.len, @max(1, requested_workers))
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
        .cancel = env.cancel,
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

    for (sections.items, 0..) |*sec, si| {
        if (cancelRequested(&p)) return abortPipeline(&p, spawned, error.Cancelled);
        try sink.beginSection(sec.name);

        switch (sec.kind) {
            .keyword => {
                // Small, vendored data: parse into a scratch arena and
                // emit entries one at a time (same order writeJson would
                // sort them into).
                var kw_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer kw_arena.deinit();
                const kw = keywords.dumpKeywords(kw_arena.allocator()) catch return error.OutOfMemory;
                const m = kw.asMap() orelse {
                    try sink.endSection(si + 1 < sections.items.len);
                    continue;
                };
                var names: std.ArrayList([]const u8) = .empty;
                for (m.entries.items) |e| names.append(a, e.key) catch return error.OutOfMemory;
                std.mem.sort([]const u8, names.items, {}, lessThanStr);
                for (names.items) |n| {
                    try sink.entry(n, .{ .docs = m.get(n).? });
                    stats.emitted += 1;
                }
            },
            .role => {
                // Roles are collected (paths only), then each spec is
                // parsed and emitted one at a time.
                const role_list = roles.collectRoles(a, env.io, &registry) catch return error.OutOfMemory;
                var role_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer role_arena.deinit();
                for (role_list) |role| {
                    if (cancelRequested(&p)) return abortPipeline(&p, spawned, error.Cancelled);
                    _ = role_arena.reset(.retain_capacity);
                    const doc = roles.buildRoleDoc(role_arena.allocator(), env.io, role) catch continue orelse continue;
                    try sink.entry(role.name, .{ .docs = doc });
                    stats.emitted += 1;
                }
            },
            .plugins => {
                var ti = sec.first_task;
                const end = sec.first_task + sec.task_count;
                while (ti < end) : (ti += 1) {
                    if (cancelRequested(&p)) return abortPipeline(&p, spawned, error.Cancelled);
                    const r = consume(&p, ti);
                    if (r.cancelled) return error.Cancelled; // workers already unwound
                    if (p.oom.load(.acquire)) return abortPipeline(&p, spawned, error.OutOfMemory);
                    if (!r.ok) {
                        // resolution failed (NotFound): skip with a
                        // warning, like ansible-doc
                        stats.skipped += 1;
                        recycle(&p, r);
                        continue;
                    }
                    if (r.entry == .failed) {
                        stats.errored += 1;
                        if (stats.first_failure == null) {
                            stats.first_failure = dupeFailure(a, sec.name, p.tasks[ti].name, r.entry.failed) catch return error.OutOfMemory;
                        }
                        if (!options.no_fail_on_errors) {
                            return abortPipeline(&p, spawned, error.Failed);
                        }
                    }
                    try sink.entry(p.tasks[ti].name, r.entry);
                    stats.emitted += 1;
                    // The arena's values are on the wire: recycle now.
                    recycle(&p, r);
                }
            },
        }

        try sink.endSection(si + 1 < sections.items.len);
    }

    return stats;
}

/// Copy a failure record out of the recycled task arenas into the dump
/// allocator so it survives the run.
fn dupeFailure(a: Allocator, section: []const u8, name: []const u8, message: []const u8) !Failure {
    return .{
        .section = try a.dupe(u8, section),
        .name = try a.dupe(u8, name),
        .message = try a.dupe(u8, message),
    };
}

/// Abort the pipeline: flag workers, wake anyone blocked on the window, and
/// let the scope exit join them before propagating the error.
fn abortPipeline(p: *Pipeline, worker_count: usize, err: anyerror) anyerror {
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

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

test "cancel token aborts a dump" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testing.io;

    // Empty collection root + empty core home: the dump is tiny, so we
    // cancel before it starts and check the error contract propagates.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    const home = @import("fsio.zig").join(a, &.{ root, "core" });
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, home, .{});

    var cancel = std.atomic.Value(bool).init(true);
    var aw: std.Io.Writer.Allocating = .init(a);
    const err = writeDumpTo(.{
        .a = a,
        .io = io,
        .ansible_home = home,
        .collections_paths = &.{root},
        .check_core_version = false,
        .parallel = false,
        .cancel = &cancel,
    }, .{ .no_fail_on_errors = true }, &aw.writer);
    try testing.expectError(error.Cancelled, err);
}
