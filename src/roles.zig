//! Role argument-spec docs for the `role` section of --metadata-dump.
//!
//! Split into collection (names/paths only, sorted, deduped) and per-role
//! doc building so the dump can stream one role at a time instead of
//! materializing every argument spec up front.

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

/// A role with an argument-spec file, ready for doc building.
pub const RoleEntry = struct {
    /// Map key in the role section (FQCN for collection roles).
    name: []const u8,
    /// `path` value of the doc: the collection path for collection roles,
    /// the role directory for standalone roles.
    doc_path: []const u8,
    /// Collection FQCN, or "" for standalone roles (serialized as null).
    collection: []const u8,
    /// meta/<argspec file> to parse.
    spec: []const u8,
};

/// Collect roles that have an argument-spec file: collection roles first,
/// then standalone roles from the roles path (first found wins). The result
/// is sorted by name so the dump can stream entries in output order.
pub fn collectRoles(a: Allocator, io: std.Io, registry: *Registry) ![]const RoleEntry {
    var seen: std.StringHashMap(void) = std.StringHashMap(void).init(a);
    var out: std.ArrayList(RoleEntry) = .empty;

    // Collection roles.
    for (registry.collections.entries.items) |coll| {
        const roles_dir = fsio.join(a, &.{ coll.path, "roles" });
        const entries = fsio.listDir(a, io, roles_dir) orelse continue;
        for (entries) |e| {
            if (e.kind != .directory) continue;
            const role_path = fsio.join(a, &.{ roles_dir, e.name });
            const spec = firstExistingSpec(a, io, role_path) orelse continue;
            const fqcn = try std.fmt.allocPrint(a, "{s}.{s}", .{ coll.fqcn, e.name });
            if (seen.contains(fqcn)) continue;
            try seen.put(fqcn, {});
            try out.append(a, .{ .name = fqcn, .doc_path = coll.path, .collection = coll.fqcn, .spec = spec });
        }
    }

    // Standalone roles from the roles path (first found wins).
    for (registry.role_paths) |path| {
        const entries = fsio.listDir(a, io, path) orelse continue;
        for (entries) |e| {
            if (e.kind != .directory) continue;
            const role_path = fsio.join(a, &.{ path, e.name });
            const spec = firstExistingSpec(a, io, role_path) orelse continue;
            if (seen.contains(e.name)) continue;
            try seen.put(e.name, {});
            try out.append(a, .{ .name = e.name, .doc_path = role_path, .collection = "", .spec = spec });
        }
    }

    std.mem.sort(RoleEntry, out.items, {}, roleLess);
    return out.items;
}

fn roleLess(_: void, x: RoleEntry, y: RoleEntry) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

/// Build one role's doc entry. Returns null when the spec cannot be parsed
/// or defines no argument_specs: those roles produce no doc entry (empty
/// entry_points are dropped), like ansible-doc. The returned value is
/// allocated from `a` and valid until the caller recycles it.
pub fn buildRoleDoc(a: Allocator, io: std.Io, role: RoleEntry) !?Value {
    const argspec = loadArgspec(a, io, role.spec) orelse return null;
    if (emptyMap(argspec)) return null;
    return try buildDoc(a, role.doc_path, role.collection, argspec);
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
