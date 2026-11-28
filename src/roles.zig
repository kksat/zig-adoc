//! Role argument-spec docs for the `role` section of --metadata-dump.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fsio = @import("fsio.zig");
const value_mod = @import("value.zig");
const yaml = @import("yaml.zig");
const plugins_mod = @import("plugins.zig");
const Value = value_mod.Value;
const Registry = plugins_mod.Registry;

/// ROLE_ARGSPEC_FILES order: argument_specs takes precedence over main.
const argspec_files = [_][]const u8{ "argument_specs.yml", "argument_specs.yaml", "main.yml", "main.yaml" };

pub fn dumpRoles(a: Allocator, io: std.Io, registry: *Registry) !Value {
    const result = try Value.newMap(a);
    const rm = result.asMap().?;

    // Collection roles.
    for (registry.collections.entries.items) |coll| {
        const roles_dir = fsio.join(a, &.{ coll.path, "roles" });
        const entries = fsio.listDir(a, io, roles_dir) orelse continue;
        for (entries) |e| {
            if (e.kind != .directory) continue;
            const role_path = fsio.join(a, &.{ roles_dir, e.name });
            const spec = firstExistingSpec(a, io, role_path) orelse continue;
            const fqcn = try std.fmt.allocPrint(a, "{s}.{s}", .{ coll.fqcn, e.name });
            if (rm.contains(fqcn)) continue;
            const argspec = loadArgspec(a, io, spec) orelse continue;
            // Roles whose spec file exists but defines no argument_specs
            // produce no doc entry (empty entry_points are dropped).
            if (emptyMap(argspec)) continue;
            try rm.put(a, fqcn, try buildDoc(a, coll.path, coll.fqcn, argspec));
        }
    }

    // Standalone roles from the roles path (first found wins).
    for (registry.role_paths) |path| {
        const entries = fsio.listDir(a, io, path) orelse continue;
        for (entries) |e| {
            if (e.kind != .directory) continue;
            const role_path = fsio.join(a, &.{ path, e.name });
            const spec = firstExistingSpec(a, io, role_path) orelse continue;
            if (rm.contains(e.name)) continue;
            const argspec = loadArgspec(a, io, spec) orelse continue;
            if (emptyMap(argspec)) continue;
            try rm.put(a, e.name, try buildDoc(a, role_path, "", argspec));
        }
    }

    return result;
}

fn emptyMap(v: Value) bool {
    const m = v.asMap() orelse return true;
    return m.count() == 0;
}

fn firstExistingSpec(a: Allocator, io: std.Io, role_path: []const u8) ?[]const u8 {
    for (argspec_files) |f| {
        const p = fsio.join3(a, role_path, "meta", f);
        if (fsio.fileExists(io, p)) return p;
    }
    return null;
}

fn loadArgspec(a: Allocator, io: std.Io, spec_path: []const u8) ?Value {
    const text = fsio.readFile(a, io, spec_path, 8 << 20) orelse return null;
    const data = (yaml.parse(a, text) catch return null) orelse return null;
    const m = data.asMap() orelse return Value.newMap(a) catch null;
    return m.get("argument_specs") orelse (Value.newMap(a) catch null);
}

fn buildDoc(a: Allocator, path: []const u8, collection: []const u8, argspec: Value) !Value {
    const doc = try Value.newMap(a);
    const dm = doc.asMap().?;
    try dm.put(a, "path", Value{ .string = path });
    try dm.put(a, "collection", if (collection.len == 0) Value.null else Value{ .string = collection });
    try dm.put(a, "entry_points", argspec);
    return doc;
}
