//! Persistent embedding surface: a long-lived query handle over one
//! collection-path context.
//!
//! `dump.writeDumpTo` / `dump.dumpEntriesTo` rebuild collection discovery
//! and the plugin registry per call — right for one-shot dumps, wasteful
//! for a server that keeps a docs library per workspace. `Query` holds the
//! registry (listings, redirect/tombstone resolution, fragment and action
//! caches) for the life of a context and answers the three questions zals
//! used to shell out for:
//!
//! - `moduleCatalog` — `ansible-doc -l --json -t module`
//!   (name -> short_description);
//! - `getModuleDocs` / `getPluginDocs` — `ansible-doc --json -t TYPE NAME`
//!   (single-plugin fetch, no full dump);
//! - `moduleFqcns` / `pluginNames` — the listed plugin set.
//!
//! It also exposes the installed ansible-core version (`coreVersion`) so
//! embedders can implement their fallback policy. A `Query` is
//! single-threaded: call it from one thread (or serialize calls) — the
//! registry mutex protects internal caches, not concurrent fetches.

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const collections_mod = @import("collections.zig");
const plugins_mod = @import("plugins.zig");
const docs_mod = @import("docs.zig");
const core = @import("core.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;

pub const Error = error{OutOfMemory};

pub const Query = struct {
    a: Allocator,
    io: std.Io,
    registry: plugins_mod.Registry,
    /// Transient staging for fetches (file bytes, YAML input text); reset
    /// per call, never survives into returned entries.
    scratch: std.heap.ArenaAllocator,

    pub const InitOptions = struct {
        /// Roles search paths (in addition to collection roles/ dirs).
        roles_paths: []const []const u8 = &.{},
        /// Legacy plugin roots for ansible.legacy.
        legacy_roots: []const []const u8 = &.{},
    };

    /// Build a query handle for one collection-path context. `a` owns the
    /// listings and registry caches for the lifetime of the handle (an
    /// arena owned by the context is a natural choice).
    pub fn init(
        a: Allocator,
        io: std.Io,
        ansible_home: []const u8,
        collections_paths: []const []const u8,
        opts: InitOptions,
    ) Error!Query {
        const colls = collections_mod.discover(a, io, collections_paths) catch return error.OutOfMemory;
        var registry = plugins_mod.Registry.init(a, io, ansible_home, colls);
        registry.legacy_roots = opts.legacy_roots;
        registry.role_paths = opts.roles_paths;
        return .{
            .a = a,
            .io = io,
            .registry = registry,
            .scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        };
    }

    pub fn deinit(self: *Query) void {
        self.scratch.deinit();
    }

    /// The ansible-core version installed at `ansible_home`
    /// (error.NotFound when it cannot be determined — treat as unusable).
    pub fn coreVersion(self: *const Query) core.ProbeError!core.Version {
        return core.probe(self.a, self.io, self.registry.ansible_home);
    }

    /// Whether the installed core is on the parity-supported line.
    pub fn coreSupported(self: *const Query) bool {
        const v = self.coreVersion() catch return false;
        return core.isSupported(v);
    }

    /// Sorted plugin names (FQCNs) listed for one type. The names are
    /// allocated from `out`.
    pub fn pluginNames(self: *Query, out: Allocator, ptype: model.PluginType) Error![][]const u8 {
        const map = self.registry.pluginsFor(ptype) catch return error.OutOfMemory;
        const names = out.alloc([]const u8, map.count()) catch return error.OutOfMemory;
        var i: usize = 0;
        var it = map.keyIterator();
        while (it.next()) |k| : (i += 1) {
            names[i] = out.dupe(u8, k.*) catch return error.OutOfMemory;
        }
        std.mem.sort([]const u8, names, {}, lessThanStr);
        return names;
    }

    /// Sorted module FQCNs (`ansible-doc -l -t module` name set).
    pub fn moduleFqcns(self: *Query, out: Allocator) Error![][]const u8 {
        return self.pluginNames(out, .module);
    }

    /// Fetch one plugin's documentation. Returns null when the plugin is
    /// not listed/resolvable (ansible-doc's NotFound skip). Retained values
    /// (the whole entry tree) are allocated from `out`; transient staging
    /// is recycled automatically, so per-call memory is bounded by the
    /// plugin's own docs.
    pub fn getPluginDocs(self: *Query, out: Allocator, ptype: model.PluginType, name: []const u8) Error!?docs_mod.Entry {
        _ = self.scratch.reset(.retain_capacity);
        return docs_mod.getPluginDocs(out, self.scratch.allocator(), self.io, &self.registry, ptype, name, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotFound => null,
        };
    }

    /// Fetch one module's documentation (FQCN or bare name; bare names
    /// resolve against ansible.builtin, like ansible-doc).
    pub fn getModuleDocs(self: *Query, out: Allocator, name: []const u8) Error!?docs_mod.Entry {
        return self.getPluginDocs(out, .module, name);
    }

    pub const CatalogEntry = struct {
        name: []const u8,
        short_description: []const u8,
    };

    /// Name -> short_description for every listed module — the equivalent
    /// of `ansible-doc -l --json -t module`. Modules whose documentation
    /// fails to load are omitted (fetch them individually with
    /// `getModuleDocs` to see the error). The result is sorted by name and
    /// allocated from `out`.
    pub fn moduleCatalog(self: *Query, out: Allocator) Error![]CatalogEntry {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const names = try self.moduleFqcns(arena.allocator());
        var entries: std.ArrayList(CatalogEntry) = .empty;
        for (names) |name| {
            const entry = (try self.getPluginDocs(arena.allocator(), .module, name)) orelse continue;
            switch (entry) {
                .docs => |v| {
                    const sd = shortDescription(v) orelse "";
                    entries.append(out, .{
                        .name = out.dupe(u8, name) catch return error.OutOfMemory,
                        .short_description = out.dupe(u8, sd) catch return error.OutOfMemory,
                    }) catch return error.OutOfMemory;
                },
                .failed => continue,
            }
        }
        return entries.items;
    }
};

fn shortDescription(combined: Value) ?[]const u8 {
    const doc = combined.asMap().?.get("doc") orelse return null;
    const sd = doc.asMap().?.get("short_description") orelse return null;
    return sd.str();
}

fn lessThanStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

/// Stage the checked-in test collection into an ansible_collections layout
/// under a temp root; returns the root path.
pub fn stageTestFixture(a: Allocator, io: std.Io, tmp: *testing.TmpDir) ![]const u8 {
    const fsio = @import("fsio.zig");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = try a.dupe(u8, buf[0..n]);
    const src = "test/fixtures/testcoll";
    const dst = fsio.join3(a, fsio.join(a, &.{ root, "ansible_collections" }), "adoc_test", "testcoll");
    try copyTree(a, io, src, dst);
    return root;
}

fn copyTree(a: Allocator, io: std.Io, src_dir: []const u8, dst_dir: []const u8) !void {
    const fsio = @import("fsio.zig");
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, dst_dir, .{});
    const entries = fsio.listDir(a, io, src_dir) orelse return;
    for (entries) |e| {
        const s = fsio.join(a, &.{ src_dir, e.name });
        const d = fsio.join(a, &.{ dst_dir, e.name });
        switch (e.kind) {
            .directory => try copyTree(a, io, s, d),
            .file => {
                const data = fsio.readFile(a, io, s, 16 << 20) orelse continue;
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = d, .data = data });
            },
            else => {},
        }
    }
}

test "query handle over the test collection" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try stageTestFixture(a, io, &tmp);
    const fsio = @import("fsio.zig");
    const home = fsio.join(a, &.{ root, "core" });
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, home, .{});

    var q = try Query.init(a, io, home, &.{root}, .{});
    defer q.deinit();

    // No ansible package under the empty core home.
    try testing.expectError(error.NotFound, q.coreVersion());
    try testing.expect(!q.coreSupported());

    const fqcns = try q.moduleFqcns(a);
    try testing.expect(fqcns.len > 0);
    var found_simple = false;
    for (fqcns) |n| {
        if (std.mem.eql(u8, n, "adoc_test.testcoll.simple")) found_simple = true;
    }
    try testing.expect(found_simple);

    // Single-plugin fetch (redirect resolution included).
    const entry = (try q.getModuleDocs(a, "adoc_test.testcoll.redirect_src")).?;
    const doc = entry.docs.asMap().?.get("doc").?.asMap().?;
    // redirect_src redirects to redirect_target.
    try testing.expectEqualStrings("adoc_test.testcoll.redirect_target", doc.get("plugin_name").?.str().?);
    try testing.expectEqualStrings("Redirect target", doc.get("short_description").?.str().?);

    // Tombstoned module reports its removal message.
    const removed = (try q.getModuleDocs(a, "adoc_test.testcoll.removed_module")).?;
    try testing.expect(removed == .failed);

    // Catalog: name -> short_description, sorted.
    const catalog = try q.moduleCatalog(a);
    try testing.expect(catalog.len > 0);
    var sorted = true;
    for (catalog[1..], catalog[0 .. catalog.len - 1]) |x, prev| {
        if (std.mem.order(u8, prev.name, x.name) == .gt) sorted = false;
    }
    try testing.expect(sorted);
    var sd_found = false;
    for (catalog) |c| {
        if (std.mem.eql(u8, c.name, "adoc_test.testcoll.simple")) {
            try testing.expectEqualStrings("A simple test module", c.short_description);
            sd_found = true;
        }
    }
    try testing.expect(sd_found);

    // Missing plugin: null.
    try testing.expectEqual(@as(?docs_mod.Entry, null), try q.getModuleDocs(a, "adoc_test.testcoll.no_such_module"));
}
