//! Plugin enumeration and routing resolution.
//!
//! Mirrors `ansible.plugins.list.list_plugins` (directory scanning with the
//! synthetic `ansible.builtin`/`ansible.legacy` collections) and the
//! `plugin_routing` redirect/tombstone resolution from `meta/runtime.yml`
//! (collections) and `config/ansible_builtin_runtime.yml` (ansible.builtin).

const std = @import("std");
const Allocator = std.mem.Allocator;
const fsio = @import("fsio.zig");
const model = @import("model.zig");
const collections_mod = @import("collections.zig");
const value_mod = @import("value.zig");
const yaml = @import("yaml.zig");
const jinja = @import("jinja.zig");
const Value = value_mod.Value;
const PluginType = model.PluginType;

pub const Listed = struct {
    name: []const u8,
    path: []const u8,
    collection: []const u8,
};

pub const ResolveError = error{
    NotFound,
    Removed,
    RecursiveRedirect,
    InvalidRedirect,
    OutOfMemory,
};

pub const Resolved = struct {
    /// FQCN after following redirects (doc.plugin_name).
    fqcn: []const u8,
    /// Collection of the resolved plugin (doc.collection).
    collection: []const u8,
    path: []const u8,
};

/// Result of name resolution: either a resolved plugin or a tombstone
/// removal message (the text ansible-doc reports in error entries).
pub const ResolveResult = union(enum) {
    resolved: Resolved,
    removed: []const u8,
};

pub const Registry = struct {
    a: Allocator,
    io: std.Io,
    ansible_home: []const u8,
    collections: collections_mod.List,
    /// Legacy plugin directory roots for ansible.legacy; each root is
    /// expected to contain type-specific subdirs (e.g. `library/`,
    /// `filter_plugins/`). Usually absent in clean environments.
    legacy_roots: []const []const u8 = &.{},
    /// Standalone roles search paths.
    role_paths: []const []const u8 = &.{},

    by_type: [target_count]?std.StringHashMap(Listed) = blk: {
        var arr: [target_count]?std.StringHashMap(Listed) = undefined;
        for (&arr) |*slot| slot.* = null;
        break :blk arr;
    },
    runtimes: std.StringHashMap(?Value),
    builtin_runtime: ?Value = null,
    builtin_runtime_loaded: bool = false,
    /// Memoized has_action results (module fqcn -> bool), and memoized doc
    /// fragment lookups (slug -> found path or null). Populated under the
    /// registry mutex so worker threads never repeat the underlying
    /// file-existence syscalls.
    action_cache: std.StringHashMap(bool),
    fragment_cache: std.StringHashMap(?FragmentFound),
    /// Guards the lazily-populated caches above (and every allocation from
    /// `a`) so plugin-doc extraction can run on worker threads. All heavy
    /// per-plugin work (file reads, YAML parsing) happens outside the lock.
    mutex: std.Io.Mutex = .init,

    const target_count = std.enums.values(PluginType).len;

    pub fn init(a: Allocator, io: std.Io, ansible_home: []const u8, colls: collections_mod.List) Registry {
        return .{
            .a = a,
            .io = io,
            .ansible_home = ansible_home,
            .collections = colls,
            .runtimes = std.StringHashMap(?Value).init(a),
            .action_cache = std.StringHashMap(bool).init(a),
            .fragment_cache = std.StringHashMap(?FragmentFound).init(a),
        };
    }

    /// All listed plugins for a type: name -> Listed.
    pub fn pluginsFor(self: *Registry, ptype: PluginType) !*std.StringHashMap(Listed) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pluginsForLocked(ptype);
    }

    fn pluginsForLocked(self: *Registry, ptype: PluginType) !*std.StringHashMap(Listed) {
        const idx = @intFromEnum(ptype);
        if (self.by_type[idx]) |*map| return map;
        var map = std.StringHashMap(Listed).init(self.a);

        // ansible.builtin: internal loader paths for the type.
        const builtin_dir = switch (ptype) {
            .module => fsio.join(self.a, &.{ self.ansible_home, "modules" }),
            else => fsio.join3(self.a, self.ansible_home, "plugins", ptype.dirName()),
        };
        const builtin_dirs = try self.a.alloc([]const u8, 1);
        builtin_dirs[0] = builtin_dir;
        try self.scanPluginsDir(&map, ptype, builtin_dirs, "ansible.builtin", true, &.{});

        // ansible.legacy (configured legacy paths; type-specific subdirs).
        if (self.legacy_roots.len > 0) {
            var legacy_dirs: std.ArrayList([]const u8) = .empty;
            for (self.legacy_roots) |root| {
                try legacy_dirs.append(self.a, fsio.join(self.a, &.{ root, ptype.dirName() }));
            }
            try self.scanPluginsDir(&map, ptype, legacy_dirs.items, "ansible.legacy", true, &.{});
        }

        // collections
        for (self.collections.entries.items) |coll| {
            const dir = fsio.join3(self.a, coll.path, "plugins", ptype.dirName());
            const dirs = try self.a.alloc([]const u8, 1);
            dirs[0] = dir;
            try self.scanPluginsDir(&map, ptype, dirs, coll.fqcn, false, &.{});
        }

        // ansible.plugins.list: "Add in any builtin Jinja2 plugins that have
        // not been shadowed in Ansible" — every Jinja2 builtin filter/test
        // is listed as an ansible.builtin plugin even without a backing
        // file. Such plugins have no path; their docs are the synthesized
        // jinja2 stub (see docs.zig).
        if (ptype.isJinja2()) {
            for (jinja.names(self.a, ptype)) |n| {
                if (!map.contains(n)) {
                    try map.put(n, .{ .name = n, .path = "", .collection = "ansible.builtin" });
                }
            }
        }

        self.by_type[idx] = map;
        return &self.by_type[idx].?;
    }

    fn scanPluginsDir(
        self: *Registry,
        map: *std.StringHashMap(Listed),
        ptype: PluginType,
        dirs: []const []const u8,
        collection: []const u8,
        synthetic: bool,
        prefix: []const []const u8,
    ) !void {
        for (dirs) |dir_path| {
            const base_name = std.fs.path.basename(dir_path);
            if (base_name.len > 0 and (base_name[0] == '.' or std.mem.startsWith(u8, base_name, "__"))) continue;
            const entries = fsio.listDir(self.a, self.io, dir_path) orelse continue;
            for (entries) |e| {
                if (e.name.len > 0 and (e.name[0] == '.' or std.mem.startsWith(u8, e.name, "__"))) continue;

                const full = fsio.join(self.a, &.{ dir_path, e.name });
                switch (e.kind) {
                    .directory => {
                        if (synthetic and !fsio.fileExists(self.io, fsio.join(self.a, &.{ full, "__init__.py" }))) continue;
                        var sub_prefix: std.ArrayList([]const u8) = .empty;
                        try sub_prefix.appendSlice(self.a, prefix);
                        try sub_prefix.append(self.a, e.name);
                        const sub_dirs = try self.a.alloc([]const u8, 1);
                        sub_dirs[0] = full;
                        try self.scanPluginsDir(map, ptype, sub_dirs, collection, synthetic, sub_prefix.items);
                    },
                    .sym_link => continue, // aliases must be documented via 'aliases'
                    .file => {
                        const ext = std.fs.path.extension(e.name);
                        const base = e.name[0 .. e.name.len - ext.len];
                        if (base.len == 0) continue;
                        if (isIgnoredName(base)) continue;
                        if (isRejectedExt(ext)) continue;
                        if (model.typeIgnoreName(ptype, base)) continue;

                        if (ptype.isJinja2()) {
                            const source = fsio.readFile(self.a, self.io, full, 8 << 20) orelse continue;
                            const names = extractJ2Names(self.a, source, ptype) orelse continue;
                            for (names) |n| {
                                if (std.mem.indexOfScalar(u8, n, '.') != null) continue;
                                const name = try composeName(self.a, collection, prefix, n);
                                try map.put(name, .{ .name = name, .path = full, .collection = collection });
                            }
                        } else {
                            const name = try composeName(self.a, collection, prefix, base);
                            try map.put(name, .{ .name = name, .path = full, .collection = collection });
                        }
                    },
                    else => {},
                }
            }
        }
    }

    /// Resolve a plugin name through plugin_routing redirects, reporting
    /// tombstones with ansible-doc's deprecation message text.
    pub fn resolveResult(self: *Registry, ptype: PluginType, name_arg: []const u8) ResolveError!ResolveResult {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const msg = self.tombstoneMessage(ptype, name_arg) catch return error.OutOfMemory;
        if (msg) |m| return .{ .removed = m };
        return .{ .resolved = try self.resolveLocked(ptype, name_arg) };
    }

    /// Build display.get_deprecation_message text for a tombstoned plugin,
    /// or null when the name is not tombstoned.
    fn tombstoneMessage(self: *Registry, ptype: PluginType, name_arg: []const u8) ResolveError!?[]const u8 {
        var name = name_arg;
        if (std.mem.startsWith(u8, name, "ansible.legacy.")) name = name["ansible.legacy.".len..];
        var key: []const u8 = name;
        if (std.mem.indexOfScalar(u8, name, '.') == null) {
            key = std.fmt.allocPrint(self.a, "ansible.builtin.{s}", .{name}) catch return error.OutOfMemory;
        }
        const collection = collectionOf(key) orelse return null;
        const leaf = lastSegment(key);
        const ts = try self.runtimeMetadataLocked(collection);
        const meta = ts orelse return null;
        const m = meta.asMap() orelse return null;
        const pr_v = m.get("plugin_routing") orelse return null;
        const pr = pr_v.asMap() orelse return null;
        const type_v = pr.get(ptype.dirName()) orelse return null;
        const type_map = type_v.asMap() orelse return null;
        const entry_v = type_map.get(leaf) orelse return null;
        const entry = entry_v.asMap() orelse return null;
        const tombstone = entry.get("tombstone") orelse return null;
        const ts_map = tombstone.asMap() orelse return null;

        // loader.py: warning_text = f'The {fq_name!r} {warning_plugin_type}
        // has been removed.{sep}{warning_text}' — "module" for modules,
        // "{type} plugin" otherwise.
        const type_word = if (ptype == .module) "module" else ptype.dirName();
        const type_suffix: []const u8 = if (ptype == .module) "" else " plugin";
        var warning: []const u8 = "";
        if (ts_map.get("warning_text")) |w| {
            if (w.str()) |ws| warning = ws;
        }
        var msg: std.ArrayList(u8) = .empty;
        const head = std.fmt.allocPrint(self.a, "The '{s}' {s}{s} has been removed.", .{ key, type_word, type_suffix }) catch return error.OutOfMemory;
        msg.appendSlice(self.a, head) catch return error.OutOfMemory;
        if (warning.len > 0) {
            msg.append(self.a, ' ') catch return error.OutOfMemory;
            msg.appendSlice(self.a, warning) catch return error.OutOfMemory;
        }

        // _display_utils.get_deprecation_message_with_plugin_info for a
        // collection deprecator (removed=True): fragments joined with
        // spaces and terminated with '.'.
        var dep: std.ArrayList(u8) = .empty;
        dep.appendSlice(self.a, "This feature was removed from") catch return error.OutOfMemory;
        const coll_name = collection;
        if (std.mem.eql(u8, coll_name, "ansible.builtin")) {
            dep.appendSlice(self.a, " ansible-core") catch return error.OutOfMemory;
        } else {
            const cf = std.fmt.allocPrint(self.a, " collection '{s}'", .{coll_name}) catch return error.OutOfMemory;
            dep.appendSlice(self.a, cf) catch return error.OutOfMemory;
        }
        if (ts_map.get("removal_date")) |d| {
            if (d.str()) |ds| {
                const when = std.fmt.allocPrint(self.a, " in a release after {s}", .{ds}) catch return error.OutOfMemory;
                dep.appendSlice(self.a, when) catch return error.OutOfMemory;
                return joinSentences(self.a, msg.items, dep.items) catch return error.OutOfMemory;
            }
        }
        if (ts_map.get("removal_version")) |v| {
            if (v.str()) |vs| {
                const when = std.fmt.allocPrint(self.a, " version {s}", .{vs}) catch return error.OutOfMemory;
                dep.appendSlice(self.a, when) catch return error.OutOfMemory;
            }
        }
        return joinSentences(self.a, msg.items, dep.items) catch return error.OutOfMemory;
    }

    /// _display_utils.join_sentences: terminate both sentences with '.'
    /// when needed and join with a single space.
    fn joinSentences(a: Allocator, first: []const u8, second: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, first);
        if (first.len > 0) {
            const last = first[first.len - 1];
            if (last != '!' and last != '?' and last != '.') try out.append(a, '.');
        }
        if (second.len > 0) {
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, second);
            const last = second[second.len - 1];
            if (last != '!' and last != '?' and last != '.') try out.append(a, '.');
        }
        return out.items;
    }

    /// Resolve a plugin name through plugin_routing redirects.
    pub fn resolve(self: *Registry, ptype: PluginType, name_arg: []const u8) ResolveError!Resolved {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.resolveLocked(ptype, name_arg);
    }

    fn resolveLocked(self: *Registry, ptype: PluginType, name_arg: []const u8) ResolveError!Resolved {
        var name = name_arg;
        // ansible.legacy.X behaves like the builtin name X (legacy search
        // paths are handled at listing time).
        if (std.mem.startsWith(u8, name, "ansible.legacy.")) {
            name = name["ansible.legacy.".len..];
        }

        // Expand bare names to ansible.builtin.
        var key: []const u8 = name;
        if (std.mem.indexOfScalar(u8, name, '.') == null) {
            key = std.fmt.allocPrint(self.a, "ansible.builtin.{s}", .{name}) catch return error.OutOfMemory;
        }

        var seen = std.StringHashMap(void).init(self.a);
        var iterations: usize = 0;
        while (true) {
            iterations += 1;
            if (iterations > 32) return error.RecursiveRedirect;
            if (seen.contains(key)) return error.RecursiveRedirect;
            seen.put(key, {}) catch return error.OutOfMemory;

            const collection = collectionOf(key) orelse return error.NotFound;
            const leaf = lastSegment(key);
            const ts = try self.runtimeMetadataLocked(collection);

            // plugin_routing uses the loader type name (modules, not module).
            if (ts) |meta| {
                if (meta.asMap()) |m| {
                    if (m.get("plugin_routing")) |pr_v| {
                        if (pr_v.asMap()) |pr| {
                            if (pr.get(ptype.dirName())) |type_v| {
                                if (type_v.asMap()) |type_map| {
                                    if (type_map.get(leaf)) |entry_v| {
                                        if (entry_v.asMap()) |entry| {
                                            if (entry.get("tombstone") != null) return error.Removed;
                                            if (entry.get("redirect")) |redir_v| {
                                                const redir = redir_v.str() orelse return error.InvalidRedirect;
                                                if (countDots(redir) < 2) {
                                                    key = std.fmt.allocPrint(self.a, "{s}.{s}", .{ collection, redir }) catch return error.OutOfMemory;
                                                } else {
                                                    key = redir;
                                                }
                                                continue;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // No redirect: resolve the file from the listing.
            const map = self.pluginsForLocked(ptype) catch return error.OutOfMemory;
            if (map.get(key)) |listed| {
                return .{ .fqcn = key, .collection = listed.collection, .path = listed.path };
            }
            return error.NotFound;
        }
    }

    /// Parsed meta/runtime.yml for a collection (null when absent).
    pub fn runtimeMetadata(self: *Registry, fqcn: []const u8) ResolveError!?Value {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.runtimeMetadataLocked(fqcn);
    }

    fn runtimeMetadataLocked(self: *Registry, fqcn: []const u8) ResolveError!?Value {
        if (std.mem.eql(u8, fqcn, "ansible.builtin")) {
            if (!self.builtin_runtime_loaded) {
                self.builtin_runtime_loaded = true;
                const path = fsio.join3(self.a, self.ansible_home, "config", "ansible_builtin_runtime.yml");
                if (fsio.readFile(self.a, self.io, path, 16 << 20)) |text| {
                    if (yaml.parse(self.a, text) catch null) |v| self.builtin_runtime = v;
                }
            }
            return self.builtin_runtime;
        }
        if (std.mem.eql(u8, fqcn, "ansible.legacy")) return null;
        if (self.runtimes.get(fqcn)) |cached| return cached;
        var result: ?Value = null;
        if (self.collections.find(fqcn)) |coll| {
            const path = fsio.join(self.a, &.{ coll.path, "meta/runtime.yml" });
            if (fsio.readFile(self.a, self.io, path, 16 << 20)) |text| {
                result = yaml.parse(self.a, text) catch null;
            }
        }
        self.runtimes.put(fqcn, result) catch return error.OutOfMemory;
        return result;
    }

    pub const FragmentFound = struct { path: []const u8, collection: []const u8, var_name: []const u8 };

    /// Find a doc fragment plugin file by name. Handles the `name.VAR`
    /// suffix (non-DOCUMENTATION attribute of the fragment module).
    pub fn findFragment(self: *Registry, name: []const u8) ?FragmentFound {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.findFragmentLocked(name);
    }

    pub fn findFragmentLocked(self: *Registry, name: []const u8) ?FragmentFound {
        if (self.fragment_cache.get(name)) |cached| return cached;
        const found = self.findFragmentUncached(name);
        // The cache must outlive the caller's arena: `name` (and the
        // collection inside `found`) can point into a per-task DOCUMENTATION
        // value that is recycled once its JSON has been written.
        if (found) |f| {
            const key = self.a.dupe(u8, name) catch return found;
            const coll = self.a.dupe(u8, f.collection) catch return found;
            self.fragment_cache.put(key, .{ .path = f.path, .collection = coll, .var_name = f.var_name }) catch return found;
        } else {
            const key = self.a.dupe(u8, name) catch return found;
            self.fragment_cache.put(key, null) catch return found;
        }
        return found;
    }

    fn findFragmentUncached(self: *Registry, name: []const u8) ?FragmentFound {
        if (self.findFragmentFile(name)) |found| return found;
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
            const base = name[0..dot];
            const var_raw = name[dot + 1 ..];
            if (var_raw.len > 0) {
                const var_name = std.ascii.allocUpperString(self.a, var_raw) catch return null;
                if (self.findFragmentFile(base)) |found| {
                    return .{ .path = found.path, .collection = found.collection, .var_name = var_name };
                }
            }
        }
        return null;
    }

    fn findFragmentFile(self: *Registry, name: []const u8) ?FragmentFound {
        if (std.mem.indexOfScalar(u8, name, '.') == null) {
            // builtin doc fragment by short name
            return self.builtinFragment(name);
        }
        if (std.mem.startsWith(u8, name, "ansible.builtin.")) {
            return self.builtinFragment(name["ansible.builtin.".len..]);
        }
        if (std.mem.startsWith(u8, name, "ansible.legacy.")) {
            return self.builtinFragment(name["ansible.legacy.".len..]);
        }
        if (countDots(name) < 2) return null;
        const coll = collectionOf(name) orelse return null;
        const rest = name[coll.len + 1 ..];
        const coll_entry = self.collections.find(coll) orelse return null;
        const p = std.fmt.allocPrint(self.a, "{s}/plugins/doc_fragments/{s}.py", .{ coll_entry.path, rest }) catch return null;
        if (fsio.fileExists(self.io, p)) return .{ .path = p, .collection = coll, .var_name = "DOCUMENTATION" };
        return null;
    }

    fn builtinFragment(self: *Registry, name: []const u8) ?FragmentFound {
        const p = std.fmt.allocPrint(self.a, "{s}/plugins/doc_fragments/{s}.py", .{ self.ansible_home, name }) catch return null;
        if (fsio.fileExists(self.io, p)) return .{ .path = p, .collection = "ansible.builtin", .var_name = "DOCUMENTATION" };
        return null;
    }

    /// Does an action plugin exist for a module name (doc.has_action)?
    pub fn hasAction(self: *Registry, module_fqcn: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.hasActionLocked(module_fqcn);
    }

    fn hasActionLocked(self: *Registry, module_fqcn: []const u8) bool {
        if (self.action_cache.get(module_fqcn)) |cached| return cached;
        const found = self.hasActionUncached(module_fqcn);
        self.action_cache.put(module_fqcn, found) catch {};
        return found;
    }

    fn hasActionUncached(self: *Registry, module_fqcn: []const u8) bool {
        const r = self.resolveLocked(.module, module_fqcn) catch return false;
        if (std.mem.eql(u8, r.collection, "ansible.builtin")) {
            const leaf = lastSegment(r.fqcn);
            const p = std.fmt.allocPrint(self.a, "{s}/plugins/action/{s}.py", .{ self.ansible_home, leaf }) catch return false;
            if (fsio.fileExists(self.io, p)) return true;
            // action plugin routing for builtin modules
            if (self.runtimeMetadataLocked("ansible.builtin") catch null) |meta| {
                if (meta.asMap()) |m| {
                    if (m.get("plugin_routing")) |pr_v| {
                        if (pr_v.asMap()) |pr| {
                            if (pr.get("action")) |act_v| {
                                if (act_v.asMap()) |act| {
                                    if (act.get(leaf)) |entry_v| {
                                        if (entry_v.asMap()) |entry| {
                                            if (entry.get("redirect")) |redir_v| {
                                                if (redir_v.str()) |redir| {
                                                    return self.actionFileExists(redir);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return false;
        }
        return self.actionFileExists(r.fqcn);
    }

    fn actionFileExists(self: *Registry, fqcn: []const u8) bool {
        const coll_name = collectionOf(fqcn) orelse return false;
        const leaf = lastSegment(fqcn);
        if (std.mem.eql(u8, coll_name, "ansible.builtin")) {
            const p = std.fmt.allocPrint(self.a, "{s}/plugins/action/{s}.py", .{ self.ansible_home, leaf }) catch return false;
            return fsio.fileExists(self.io, p);
        }
        const coll = self.collections.find(coll_name) orelse return false;
        const p = std.fmt.allocPrint(self.a, "{s}/plugins/action/{s}.py", .{ coll.path, leaf }) catch return false;
        return fsio.fileExists(self.io, p);
    }
};

fn collectionOf(fqcn: []const u8) ?[]const u8 {
    var first: ?usize = null;
    for (fqcn, 0..) |c, i| {
        if (c == '.') {
            if (first == null) {
                first = i;
            } else {
                return fqcn[0..i];
            }
        }
    }
    return null;
}

fn lastSegment(fqcn: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, fqcn, '.')) |i| return fqcn[i + 1 ..];
    return fqcn;
}

fn countDots(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if (c == '.') n += 1;
    }
    return n;
}

fn isIgnoredName(base: []const u8) bool {
    for (model.ignore_files) |n| {
        if (std.mem.eql(u8, base, n)) return true;
    }
    return false;
}

fn isRejectedExt(ext: []const u8) bool {
    if (std.mem.eql(u8, ext, ".yml") or std.mem.eql(u8, ext, ".yaml") or std.mem.eql(u8, ext, ".json")) return true;
    for (model.reject_exts) |e| {
        if (std.mem.eql(u8, ext, e)) return true;
    }
    return false;
}

/// get_composite_name: [collection, subdirs..., resource].
fn composeName(a: Allocator, collection: []const u8, prefix: []const []const u8, resource: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, collection);
    for (prefix) |p| {
        try out.append(a, '.');
        try out.appendSlice(a, p);
    }
    try appendResource(a, &out, collection, resource);
    return out.items;
}

/// get_composite_name resource handling: strip an `ansible.builtin.` prefix
/// for legacy names, strip a redundant collection prefix.
fn appendResource(a: Allocator, out: *std.ArrayList(u8), collection: []const u8, resource: []const u8) !void {
    var res = resource;
    if (std.mem.eql(u8, collection, "ansible.legacy") and std.mem.startsWith(u8, res, "ansible.builtin.")) {
        // resolved_collection becomes ansible.builtin; resource drops the
        // ansible.builtin prefix. The collection part of the name was already
        // emitted; replace it.
        out.clearRetainingCapacity();
        try out.appendSlice(a, "ansible.builtin");
        res = res["ansible.builtin.".len..];
    } else if (std.mem.indexOfScalar(u8, res, '.') != null) {
        // strip "<collection>." prefix from a dotted resource
        if (std.mem.indexOf(u8, res, collection)) |ci| {
            if (ci == 0) res = res[collection.len + 1 ..];
        }
    }
    try out.append(a, '.');
    try out.appendSlice(a, res);
}

/// Statically extract Jinja2 plugin names (filters()/tests() dict keys) from
/// a plugin file. Returns null when the structure cannot be understood
/// statically (the Python loader would import the module; we skip instead).
pub fn extractJ2Names(a: Allocator, source: []const u8, ptype: PluginType) ?[]const []const u8 {
    const method: []const u8 = switch (ptype) {
        .filter => "filters",
        .@"test" => "tests",
        else => return null,
    };

    const d = findDef(source, method) orelse return null;

    // Body starts after the def header line; scan for the dict literal.
    var i = d;
    while (i < source.len and source[i] != '\n') i += 1;
    if (i >= source.len) return null;

    var cursor = i;
    while (cursor < source.len) {
        const ret = std.mem.indexOfPos(u8, source, cursor, "return") orelse break;
        if (ret > 0 and isIdentChar(source[ret - 1])) {
            cursor = ret + 6;
            continue;
        }
        var j = ret + 6;
        while (j < source.len and (source[j] == ' ' or source[j] == '\t')) j += 1;
        if (j < source.len and source[j] == '{') {
            return parseDictKeys(a, source, j);
        }
        if (j < source.len and isIdentStart(source[j])) {
            const id_start = j;
            while (j < source.len and isIdentChar(source[j])) j += 1;
            const ident = source[id_start..j];
            const assign_pattern = std.fmt.allocPrint(a, "{s} = ", .{ident}) catch return null;
            if (std.mem.indexOf(u8, source[i..ret], assign_pattern)) |ap| {
                var k = i + ap + assign_pattern.len;
                while (k < source.len and (source[k] == ' ' or source[k] == '\t')) k += 1;
                if (k < source.len and source[k] == '{') {
                    if (parseDictKeys(a, source, k)) |names| return names;
                }
            }
        }
        cursor = ret + 6;
    }
    return null;
}

fn findDef(source: []const u8, method: []const u8) ?usize {
    var i: usize = 0;
    while (i < source.len) {
        const line_end = std.mem.indexOfScalarPos(u8, source, i, '\n') orelse source.len;
        const line = source[i..line_end];
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "def ")) {
            const rest = trimmed[4..];
            if (std.mem.startsWith(u8, rest, method)) {
                const after = rest[method.len..];
                if (after.len > 0 and (after[0] == '(' or after[0] == ' ')) return i;
            }
        }
        i = line_end + 1;
    }
    return null;
}

/// Parse the top-level string keys of a python dict literal starting at the
/// '{'. Values are skipped with a bracket/string-aware scanner.
fn parseDictKeys(a: Allocator, source: []const u8, open: usize) ?[]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var i = open + 1;
    var expecting_value = false;

    while (i < source.len) {
        const c = source[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            i += 1;
            continue;
        }
        if (c == '#') {
            while (i < source.len and source[i] != '\n') i += 1;
            continue;
        }
        if (c == '}') return names.toOwnedSlice(a) catch null;

        if (!expecting_value) {
            if (c == '\'' or c == '"') {
                const key_end = scanStringLiteral(source, i) orelse return null;
                const key = unquote(source[i..key_end]);
                i = key_end;
                while (i < source.len and (source[i] == ' ' or source[i] == '\t')) i += 1;
                if (i >= source.len or source[i] != ':') return null;
                i += 1;
                expecting_value = true;
                names.append(a, key) catch return null;
                continue;
            }
            return null; // non-literal or '**' key
        }

        const val_end = skipExpr(source, i) orelse return null;
        i = val_end;
        expecting_value = false;
        while (i < source.len and (source[i] == ' ' or source[i] == '\t' or source[i] == '\n' or source[i] == '\r')) i += 1;
        if (i < source.len and source[i] == ',') {
            i += 1;
            continue;
        }
        if (i < source.len and source[i] == '}') return names.toOwnedSlice(a) catch null;
        return null;
    }
    return null;
}

/// Scan a python string literal from the opening quote; returns the index
/// just past the closing quote.
fn scanStringLiteral(source: []const u8, open: usize) ?usize {
    const quote = source[open];
    var triple = false;
    if (open + 2 < source.len and source[open + 1] == quote and source[open + 2] == quote) triple = true;
    var i = if (triple) open + 3 else open + 1;
    while (i < source.len) {
        const c = source[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (c == quote) {
            if (triple) {
                if (i + 2 < source.len and source[i + 1] == quote and source[i + 2] == quote) return i + 3;
                i += 1;
                continue;
            }
            return i + 1;
        }
        if (!triple and c == '\n') return null;
        i += 1;
    }
    return null;
}

fn unquote(lit: []const u8) []const u8 {
    if (lit.len >= 6 and std.mem.startsWith(u8, lit, "'''") and std.mem.endsWith(u8, lit, "'''")) return lit[3 .. lit.len - 3];
    if (lit.len >= 6 and std.mem.startsWith(u8, lit, "\"\"\"") and std.mem.endsWith(u8, lit, "\"\"\"")) return lit[3 .. lit.len - 3];
    if (lit.len >= 2 and lit[0] == lit[lit.len - 1] and (lit[0] == '\'' or lit[0] == '"')) return lit[1 .. lit.len - 1];
    return lit;
}

/// Skip a python expression until a top-level ',' or '}' (dict value).
fn skipExpr(source: []const u8, start: usize) ?usize {
    var depth: usize = 0;
    var i = start;
    while (i < source.len) {
        const c = source[i];
        if (c == '\'' or c == '"') {
            const end = scanStringLiteral(source, i) orelse return null;
            i = end;
            continue;
        }
        if (c == '#') {
            while (i < source.len and source[i] != '\n') i += 1;
            continue;
        }
        if (c == '(' or c == '[' or c == '{') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')' or c == ']') {
            if (depth == 0) return i;
            depth -= 1;
            i += 1;
            continue;
        }
        if (c == '}') {
            if (depth == 0) return i;
            depth -= 1;
            i += 1;
            continue;
        }
        if (c == ',' and depth == 0) return i;
        if (c == '\n' and depth == 0) return i;
        i += 1;
    }
    return null;
}

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

test "extractJ2Names return dict" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\class FilterModule(object):
        \\    def filters(self):
        \\        return {
        \\            'to_seconds': to_seconds,
        \\            'to_days': to_days,  # a comment
        \\            'path_join': path_join,
        \\        }
    ;
    const names = extractJ2Names(arena.allocator(), src, .filter).?;
    try testing.expectEqual(@as(usize, 3), names.len);
    try testing.expectEqualStrings("to_seconds", names[0]);
    try testing.expectEqualStrings("to_days", names[1]);
    try testing.expectEqualStrings("path_join", names[2]);
}

test "extractJ2Names named dict" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\    def filters(self):
        \\        filters = {
        \\            'counter': counter,
        \\        }
        \\
        \\        return filters
    ;
    const names = extractJ2Names(arena.allocator(), src, .filter).?;
    try testing.expectEqual(@as(usize, 1), names.len);
    try testing.expectEqualStrings("counter", names[0]);
}

test "extractJ2Names values with nested calls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\    def filters(self):
        \\        return {
        \\            'basename': partial(unicode_wrap, os.path.basename),
        \\            'x': f(a, {b: 1}),
        \\            'str': 'literal',
        \\        }
    ;
    const names = extractJ2Names(arena.allocator(), src, .filter).?;
    try testing.expectEqual(@as(usize, 3), names.len);
}

test "extractJ2Names non-literal key gives null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\    def filters(self):
        \\        return {SOME_KEY: f}
    ;
    try testing.expect(extractJ2Names(arena.allocator(), src, .filter) == null);
}

test "composeName with subdirs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try composeName(a, "ns.coll", &.{"sub"}, "mod");
    try testing.expectEqualStrings("ns.coll.sub.mod", n);
    const n2 = try composeName(a, "ns.coll", &.{}, "mod");
    try testing.expectEqualStrings("ns.coll.mod", n2);
}
