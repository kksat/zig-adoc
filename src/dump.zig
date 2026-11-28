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
};

pub const Error = error{ OutOfMemory, Failed };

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

    for (model.target_options) |ptype| {
        if (options.types) |wanted| {
            var found = false;
            for (wanted) |w| {
                if (w == ptype) found = true;
            }
            if (!found) continue;
        }
        const type_map = Value.newMap(a) catch return error.OutOfMemory;
        const tm = type_map.asMap().?;

        const listed = registry.pluginsFor(ptype) catch return error.OutOfMemory;
        var it = listed.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            const entry = docs_mod.getPluginDocs(a, env.io, &registry, ptype, name, .{
                .no_fail_on_errors = options.no_fail_on_errors,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound => continue, // warning + skip, like ansible-doc
                error.Failed => return error.Failed,
                error.Removed => return error.Failed,
            };
            switch (entry) {
                .docs => |v| tm.put(a, name, v) catch return error.OutOfMemory,
                .failed => |msg| tm.put(a, name, errorValue(a, msg) catch return error.OutOfMemory) catch return error.OutOfMemory,
            }
        }

        am.put(a, @tagName(ptype), type_map) catch return error.OutOfMemory;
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
