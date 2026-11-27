//! Collection discovery: `<root>/ansible_collections/<namespace>/<name>/`
//! layout, deduped by FQCN (first search path wins), mirroring
//! `ansible.collections.list.list_collections` / `find_existing_collections`.
//! Directories without galaxy.yml/MANIFEST.json are still accepted as
//! "implicit" collections (FQCN from the last two path components).

const std = @import("std");
const Allocator = std.mem.Allocator;
const fsio = @import("fsio.zig");

pub const Collection = struct {
    fqcn: []const u8,
    path: []const u8,
};

pub const List = struct {
    entries: std.ArrayList(Collection) = .empty,

    pub fn find(self: *const List, fqcn: []const u8) ?Collection {
        for (self.entries.items) |c| {
            if (std.mem.eql(u8, c.fqcn, fqcn)) return c;
        }
        return null;
    }
};

pub fn discover(a: Allocator, io: std.Io, roots: []const []const u8) !List {
    var list = List{};
    var seen = std.StringHashMap(void).init(a);

    for (roots) |root| {
        const colls_path = fsio.join(a, &.{ root, "ansible_collections" });
        const ns_entries = fsio.listDir(a, io, colls_path) orelse continue;
        for (ns_entries) |ns| {
            if (ns.kind != .directory) continue;
            const ns_path = fsio.join(a, &.{ colls_path, ns.name });
            const coll_entries = fsio.listDir(a, io, ns_path) orelse continue;
            for (coll_entries) |coll| {
                if (coll.kind != .directory) continue;
                const fqcn = std.fmt.allocPrint(a, "{s}.{s}", .{ ns.name, coll.name }) catch continue;
                if (seen.contains(fqcn)) continue;
                seen.put(fqcn, {}) catch continue;
                const path = fsio.join(a, &.{ ns_path, coll.name });
                try list.entries.append(a, .{ .fqcn = fqcn, .path = path });
            }
        }
    }
    return list;
}
