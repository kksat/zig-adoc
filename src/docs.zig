//! Per-plugin documentation assembly: docstring reading, YAML parsing,
//! doc-fragment resolution and merging, version/collection decoration, and
//! the `{"doc", "examples", "return", "metadata"}` combination — mirroring
//! `ansible.utils.plugin_docs` and `DocCLI._combine_plugin_doc`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fsio = @import("fsio.zig");
const model = @import("model.zig");
const value_mod = @import("value.zig");
const yaml = @import("yaml.zig");
const pydoc = @import("pydoc.zig");
const plugins_mod = @import("plugins.zig");
const jinja = @import("jinja.zig");
const Value = value_mod.Value;
const Map = value_mod.Map;
const PluginType = model.PluginType;
const Registry = plugins_mod.Registry;

pub const Error = error{
    OutOfMemory,
    /// Plugin resolution failed (missing): the plugin is skipped from the
    /// dump with a warning, like ansible-doc.
    NotFound,
    /// Plugin was removed (tombstoned).
    Removed,
    /// A plugin failed and --no-fail-on-errors was not given: the whole
    /// dump fails, like ansible-doc.
    Failed,
};

pub const Entry = union(enum) {
    /// Full docs for the plugin.
    docs: Value,
    /// Error description (--no-fail-on-errors mode).
    failed: []const u8,
};

pub const Options = struct {
    /// Mirror of ansible-doc --no-fail-on-errors: report errors inside the
    /// JSON instead of failing the dump.
    no_fail_on_errors: bool = false,
};

pub fn getPluginDocs(
    a: Allocator,
    /// Transient allocator for file reads and other staging buffers that
    /// never survive into the returned entry; reset by the caller per
    /// plugin. Retained values (docstrings, parsed YAML) are copied into or
    /// allocated from `a`.
    scratch: Allocator,
    io: std.Io,
    registry: *Registry,
    ptype: PluginType,
    name: []const u8,
    opts: Options,
) Error!Entry {
    const resolve_result = registry.resolveResult(ptype, name) catch |e| switch (e) {
        error.NotFound => return error.NotFound,
        else => return error.OutOfMemory,
    };
    const resolved = switch (resolve_result) {
        .resolved => |r| r,
        .removed => |msg| return errEntry(a, opts, ptype, name, "{s}", .{msg}),
    };

    // Jinja2-builtin-only plugins have no backing file: ansible resolves
    // them inside the jinja2 package, finds no DOCUMENTATION there, and
    // falls back to the synthesized stub doc.
    if (resolved.path.len == 0) {
        if (jinja.description(a, ptype, resolved.fqcn)) |desc| {
            return jinjaStub(a, ptype, resolved.fqcn, desc);
        }
        return error.NotFound;
    }

    // Docfile: the plugin file, or an adjacent sidecar for non-doc
    // extensions (e.g. .ps1 modules documented in .yml).
    var docfile = resolved.path;
    const ext = std.fs.path.extension(docfile);
    if (!std.mem.eql(u8, ext, ".py") and !std.mem.eql(u8, ext, ".yml") and !std.mem.eql(u8, ext, ".yaml")) {
        const base = lastSegment(resolved.fqcn);
        const adjacent = adjacentDocfile(a, io, docfile, base) orelse {
            return errEntry(a, opts, ptype, name, "{s} cannot contain DOCUMENTATION nor does it have a companion documentation file", .{resolved.fqcn});
        };
        docfile = adjacent;
    }

    // Read docstrings.
    var strings: pydoc.Docstrings = blk: {
        const r = readDocstrings(a, scratch, io, docfile) catch {
            return errEntry(a, opts, ptype, name, "Unable to read documentation file '{s}'", .{docfile});
        };
        switch (r) {
            .strings => |s| break :blk s,
            .tokenize_error => |tok_err| {
                return errEntry(a, opts, ptype, name, "{s} plugin '{s}' did not contain a DOCUMENTATION attribute in '{s}': Unable to parse documentation in python file '{s}': {s}", .{ @tagName(ptype), name, docfile, docfile, tok_err });
            },
        }
    };

    // DOCUMENTATION: literal or YAML-parsed text. YAML parse failures are
    // errors (get_docstring runs with ignore_errors=False), not silently
    // dropped.
    var doc: ?Value = null;
    if (strings.documentation.literal) |lit| {
        doc = lit;
    } else if (strings.documentation.text) |text| {
        doc = yaml.parse(a, text) catch {
            return errEntry(a, opts, ptype, name, "{s} plugin '{s}' did not contain a DOCUMENTATION attribute in '{s}': Unable to parse documentation in python file '{s}': {s}", .{ @tagName(ptype), name, docfile, docfile, yamlFailureText() });
        };
    }

    // No doc in the primary file: try adjacent docfiles (jinja2 plugins
    // document functions in <name>.yml sidecars next to the source file).
    if (doc == null or doc.? == .null) {
        const base = lastSegment(resolved.fqcn);
        if (adjacentDocfiles(a, io, docfile, base)) |candidates| {
            for (candidates) |cand| {
                const adj_r = readDocstrings(a, scratch, io, cand) catch continue;
                const adj_strings = switch (adj_r) {
                    .strings => |s| s,
                    .tokenize_error => continue,
                };
                var adj_doc: ?Value = null;
                if (adj_strings.documentation.literal) |lit| {
                    adj_doc = lit;
                } else if (adj_strings.documentation.text) |text| {
                    adj_doc = yaml.parse(a, text) catch null;
                }
                if (adj_doc != null and adj_doc.? != .null) {
                    doc = adj_doc;
                    docfile = cand;
                    strings = adj_strings;
                    break;
                }
            }
        }
    }

    if (doc == null or doc.? == .null) {
        return errEntry(a, opts, ptype, name, "No documentation available for {s} plugin '{s}' in '{s}'.", .{ @tagName(ptype), resolved.fqcn, docfile });
    }
    if (doc.?.asMap() == null) {
        return errEntry(a, opts, ptype, name, "DOCUMENTATION for {s} is not a mapping", .{resolved.fqcn});
    }

    const is_module = ptype == .module;

    // Decorate with the plugin's collection, then merge fragments.
    decorateVersions(a, doc.?, resolved.collection, is_module, false) catch return error.OutOfMemory;
    addFragments(a, scratch, io, registry, doc.?, docfile, is_module) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errEntry(a, opts, ptype, name, "{s}", .{fragError(e)}),
    };

    // RETURN.
    var returndocs: Value = Value.null;
    if (strings.returndocs.literal) |lit| {
        returndocs = lit;
    } else if (strings.returndocs.text) |text| {
        if (yaml.parse(a, text) catch null) |v| {
            returndocs = v;
            if (returndocs.asMap() != null) {
                decorateVersions(a, returndocs, resolved.collection, is_module, true) catch return error.OutOfMemory;
            }
        }
    }

    // METADATA (ANSIBLE_METADATA).
    var metadata: Value = Value.null;
    if (strings.metadata.literal) |lit| {
        metadata = lit;
    } else if (strings.metadata.text) |text| {
        if (yaml.parse(a, text) catch null) |v| metadata = v;
    }

    // examples: raw text.
    var examples: Value = Value.null;
    if (strings.examples.text) |t| examples = Value{ .string = t };
    if (strings.examples.literal) |lit| examples = lit;

    // Extra data on the doc.
    const dm = doc.?.asMap().?;
    dm.put(a, "filename", Value{ .string = docfile }) catch return error.OutOfMemory;
    dm.put(a, "collection", Value{ .string = resolved.collection }) catch return error.OutOfMemory;
    dm.put(a, "plugin_name", Value{ .string = resolved.fqcn }) catch return error.OutOfMemory;
    if (is_module) {
        const has_action = registry.hasAction(resolved.fqcn);
        dm.put(a, "has_action", Value{ .bool = has_action }) catch return error.OutOfMemory;
    }

    // Combine.
    const combined = try Value.newMap(a);
    const cm = combined.asMap().?;
    try cm.put(a, "doc", doc.?);
    try cm.put(a, "examples", examples);
    try cm.put(a, "return", returndocs);
    try cm.put(a, "metadata", metadata);

    // JSON serialization check (mirrors the json_dump try in ansible-doc;
    // only performed in no-fail mode, otherwise the caller's write fails).
    // The check only observes serializability, so it writes into a
    // discarding writer instead of materializing megabytes of JSON that
    // would be stranded in the arena.
    if (opts.no_fail_on_errors) {
        var discard_buf: [4096]u8 = undefined;
        var dw: std.Io.Writer.Discarding = .init(&discard_buf);
        value_mod.writeJson(&dw.writer, combined, 0) catch {
            const msg = std.fmt.allocPrint(a, "Cannot serialize documentation as JSON: Object of type {s} is not JSON serializable", .{"timestamp"}) catch return error.OutOfMemory;
            return .{ .failed = msg };
        };
    }

    return .{ .docs = combined };
}

fn errEntry(a: Allocator, opts: Options, ptype: PluginType, name: []const u8, comptime fmt: []const u8, args: anytype) Error!Entry {
    // ansible-doc (2.19+) falls back to a synthesized stub doc for Jinja2
    // builtin filter/test names whenever loading real documentation raises,
    // before any error reporting (DocCLI._get_plugin_docs_with_jinja2_builtins).
    if (ptype.isJinja2()) {
        if (jinja.description(a, ptype, name)) |desc| {
            return jinjaStub(a, ptype, name, desc);
        }
    }
    if (!opts.no_fail_on_errors) return error.Failed;
    // doc.py: {'error': f"Missing documentation (or could not parse
    // documentation): {ex}."}
    const inner = std.fmt.allocPrint(a, fmt, args) catch return error.OutOfMemory;
    const msg = std.fmt.allocPrint(a, "Missing documentation (or could not parse documentation): {s}.", .{inner}) catch return error.OutOfMemory;
    return .{ .failed = msg };
}

/// Synthesized stub doc for a Jinja2 builtin filter/test plugin
/// (DocCLI._get_plugin_docs_with_jinja2_builtins): short description from
/// the jinja2 docstrings, no examples/return/metadata.
fn jinjaStub(a: Allocator, ptype: PluginType, name: []const u8, desc: []const u8) Error!Entry {
    const short = lastSegment(name);
    const long_name = if (std.mem.startsWith(u8, name, "ansible.builtin."))
        name
    else
        std.fmt.allocPrint(a, "ansible.builtin.{s}", .{short}) catch return error.OutOfMemory;
    const type_word = @tagName(ptype);
    const doc = Value.newMap(a) catch return error.OutOfMemory;
    const dm = doc.asMap().?;
    dm.put(a, "collection", Value{ .string = "ansible.builtin" }) catch return error.OutOfMemory;
    dm.put(a, "plugin_name", Value{ .string = long_name }) catch return error.OutOfMemory;
    dm.put(a, "filename", Value{ .string = "" }) catch return error.OutOfMemory;
    dm.put(a, "short_description", Value{ .string = desc }) catch return error.OutOfMemory;
    const note = std.fmt.allocPrint(a, "This is the Jinja builtin {s} plugin '{s}'.", .{ type_word, short }) catch return error.OutOfMemory;
    const see = std.fmt.allocPrint(a, "See: U(https://jinja.palletsprojects.com/en/stable/templates/#jinja-{s}s.{s})", .{ type_word, short }) catch return error.OutOfMemory;
    const list = a.alloc(Value, 3) catch return error.OutOfMemory;
    list[0] = Value{ .string = desc };
    list[1] = Value{ .string = note };
    list[2] = Value{ .string = see };
    dm.put(a, "description", Value{ .list = list }) catch return error.OutOfMemory;

    const combined = Value.newMap(a) catch return error.OutOfMemory;
    const cm = combined.asMap().?;
    cm.put(a, "doc", doc) catch return error.OutOfMemory;
    cm.put(a, "examples", Value.null) catch return error.OutOfMemory;
    cm.put(a, "return", Value.null) catch return error.OutOfMemory;
    cm.put(a, "metadata", Value.null) catch return error.OutOfMemory;
    return .{ .docs = combined };
}

/// Text for the most recent yaml parse failure (approximates PyYAML's
/// error reprs; message detail is a documented deviation).
fn yamlFailureText() []const u8 {
    return yaml.failure.msg;
}

fn lastSegment(fqcn: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, fqcn, '.')) |i| return fqcn[i + 1 ..];
    return fqcn;
}

fn adjacentDocfile(a: Allocator, io: std.Io, path: []const u8, base: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirname(path) orelse ".";
    const yml = std.fmt.allocPrint(a, "{s}/{s}.yml", .{ dir, base }) catch return null;
    if (fsio.fileExists(io, yml)) return yml;
    const yaml_p = std.fmt.allocPrint(a, "{s}/{s}.yaml", .{ dir, base }) catch return null;
    if (fsio.fileExists(io, yaml_p)) return yaml_p;
    return null;
}

fn adjacentDocfiles(a: Allocator, io: std.Io, path: []const u8, base: []const u8) ?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const dir = std.fs.path.dirname(path) orelse ".";
    const yml = std.fmt.allocPrint(a, "{s}/{s}.yml", .{ dir, base }) catch return null;
    if (fsio.fileExists(io, yml)) out.append(a, yml) catch {};
    const yaml_p = std.fmt.allocPrint(a, "{s}/{s}.yaml", .{ dir, base }) catch return null;
    if (fsio.fileExists(io, yaml_p)) out.append(a, yaml_p) catch {};
    if (out.items.len == 0) return null;
    return out.items;
}

const ReadResult = union(enum) {
    strings: pydoc.Docstrings,
    /// Python tokenize-level failure (unterminated string literal): the
    /// TokenError message text python would report.
    tokenize_error: []const u8,
};

/// read_docstring: python files via pydoc extraction, yml sidecars parsed as
/// whole YAML documents with the four top-level keys. File bytes are read
/// into `scratch`; everything retained is copied into or allocated from
/// `a` (pydoc extraction always copies; the yml path parses from a retained
/// duplicate because YAML scalars point into the input text).
fn readDocstrings(a: Allocator, scratch: Allocator, io: std.Io, path: []const u8) !ReadResult {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".yml") or std.mem.eql(u8, ext, ".yaml")) {
        const raw = fsio.readFile(scratch, io, path, 16 << 20) orelse return error.ReadFailed;
        const text = try a.dupe(u8, raw);
        var result = pydoc.Docstrings{};
        if (yaml.parse(a, text) catch null) |v| {
            if (v.asMap()) |m| {
                if (m.get("DOCUMENTATION")) |d| {
                    if (d == .string) {
                        result.documentation.text = d.str();
                    } else {
                        result.documentation.literal = d;
                    }
                }
                if (m.get("EXAMPLES")) |e| {
                    if (e == .string) {
                        result.examples.text = e.str();
                    } else {
                        result.examples.literal = e;
                    }
                }
                if (m.get("RETURN")) |r| {
                    if (r == .string) {
                        result.returndocs.text = r.str();
                    } else {
                        result.returndocs.literal = r;
                    }
                }
                if (m.get("ANSIBLE_METADATA")) |md| {
                    if (md == .string) {
                        result.metadata.text = md.str();
                    } else {
                        result.metadata.literal = md;
                    }
                }
            }
        }
        return .{ .strings = result };
    }
    const text = fsio.readFile(scratch, io, path, 16 << 20) orelse return error.ReadFailed;
    if (pydoc.scanTokenizeError(a, text)) |tok_err| {
        return .{ .tokenize_error = tok_err };
    }
    return .{ .strings = try pydoc.extract(a, text) };
}

// ----------------------------------------------------------------------
// add_collection_to_versions_and_dates
// ----------------------------------------------------------------------

fn decorateVersions(a: Allocator, fragment: Value, collection_name: []const u8, is_module: bool, return_docs: bool) !void {
    const m = fragment.asMap() orelse return;
    if (return_docs) {
        for (m.entries.items) |e| {
            try decorateReturnValue(a, e.value, collection_name);
        }
        return;
    }

    if (m.get("version_added") != null) {
        if (!m.contains("version_added_collection")) {
            try m.put(a, "version_added_collection", Value{ .string = collection_name });
        }
    }
    if (m.get("deprecated")) |dep| {
        try decorateDeprecation(a, dep, collection_name, true, is_module);
    }
    if (m.get("options")) |options| {
        try decorateOptions(a, options, collection_name, is_module);
    }
    if (m.get("attributes")) |attributes| {
        if (attributes.asMap()) |am| {
            for (am.entries.items) |e| {
                try decorateSpecifier(a, e.value, collection_name);
            }
        }
    }
}

fn decorateReturnValue(a: Allocator, v: Value, collection_name: []const u8) !void {
    const m = v.asMap() orelse return;
    if (m.get("version_added") != null and !m.contains("version_added_collection")) {
        try m.put(a, "version_added_collection", Value{ .string = collection_name });
    }
    if (m.get("contains")) |contains| {
        if (contains.asMap()) |cm| {
            for (cm.entries.items) |e| {
                try decorateReturnValue(a, e.value, collection_name);
            }
        }
    }
}

fn decorateOptions(a: Allocator, options: Value, collection_name: []const u8, is_module: bool) !void {
    const m = options.asMap() orelse return;
    for (m.entries.items) |e| {
        const om = e.value.asMap() orelse continue;
        if (om.get("version_added") != null and !om.contains("version_added_collection")) {
            try om.put(a, "version_added_collection", Value{ .string = collection_name });
        }
        if (!is_module) {
            for ([_][]const u8{ "env", "ini", "vars" }) |key| {
                if (om.get(key)) |list| {
                    if (list == .list) {
                        for (list.list) |item| {
                            try decorateSpecifier(a, item, collection_name);
                        }
                    }
                }
            }
            if (om.get("deprecated")) |dep| {
                try decorateDeprecation(a, dep, collection_name, false, is_module);
            }
        }
        if (om.get("suboptions")) |sub| {
            try decorateOptions(a, sub, collection_name, is_module);
        }
    }
}

/// An option / attribute / env-ini-vars specifier map.
fn decorateSpecifier(a: Allocator, v: Value, collection_name: []const u8) !void {
    const m = v.asMap() orelse return;
    if (m.get("version_added") != null and !m.contains("version_added_collection")) {
        try m.put(a, "version_added_collection", Value{ .string = collection_name });
    }
    if (m.get("deprecated")) |dep| {
        try decorateDeprecation(a, dep, collection_name, false, false);
    }
}

fn decorateDeprecation(a: Allocator, dep: Value, collection_name: []const u8, top_level: bool, is_module: bool) !void {
    const m = dep.asMap() orelse return;
    if ((is_module or top_level) and m.get("removed_in") != null) {
        if (!m.contains("removed_from_collection")) {
            try m.put(a, "removed_from_collection", Value{ .string = collection_name });
        }
    }
    if (m.get("removed_at_date") != null) {
        if (!m.contains("removed_from_collection")) {
            try m.put(a, "removed_from_collection", Value{ .string = collection_name });
        }
    }
    if (!(is_module or top_level) and m.get("version") != null) {
        if (!m.contains("collection_name")) {
            try m.put(a, "collection_name", Value{ .string = collection_name });
        }
    }
}

// ----------------------------------------------------------------------
// add_fragments
// ----------------------------------------------------------------------

pub const FragmentError = error{
    UnknownFragment,
    MissingOptionsOrAttributes,
    MergeTypeMismatch,
    OutOfMemory,
};

fn fragError(e: FragmentError) []const u8 {
    return switch (e) {
        error.UnknownFragment => "unknown doc_fragment(s)",
        error.MissingOptionsOrAttributes => "missing options or attributes in fragment, possibly misformatted",
        error.MergeTypeMismatch => "attempt to extend a documentation fragment, invalid type",
        error.OutOfMemory => "out of memory",
    };
}

fn addFragments(a: Allocator, scratch: Allocator, io: std.Io, registry: *Registry, doc: Value, filename: []const u8, is_module: bool) FragmentError!void {
    const dm = doc.asMap() orelse return;
    const edf = dm.get("extends_documentation_fragment") orelse return;
    dm.remove("extends_documentation_fragment");

    var slugs: std.ArrayList([]const u8) = .empty;
    switch (edf) {
        .string => |s| {
            var it = std.mem.splitScalar(u8, s, ',');
            while (it.next()) |part| {
                slugs.append(a, std.mem.trim(u8, part, " \t")) catch return error.OutOfMemory;
            }
        },
        .list => |items| {
            for (items) |item| {
                if (item.str()) |s| {
                    slugs.append(a, s) catch return error.OutOfMemory;
                }
            }
        },
        .null => return,
        else => return,
    }

    for (slugs.items) |slug| {
        const frag_info = registry.findFragment(slug) orelse return error.UnknownFragment;

        // Read the fragment module's docstrings: fragments keep their YAML
        // in class attributes of ModuleDocFragment. `name.VAR` references
        // pick a specific attribute (uppercased).
        var fragment: ?Value = null;
        var have_attr = false;
        if (fsio.readFile(scratch, io, frag_info.path, 8 << 20)) |source| {
            var attrs = pydoc.extractClassStringAttrs(a, source, "ModuleDocFragment") catch return error.OutOfMemory;
            if (attrs.get(frag_info.var_name)) |text| {
                have_attr = true;
                fragment = yaml.parse(a, text) catch return error.UnknownFragment;
            }
        }
        if (!have_attr and !std.mem.eql(u8, frag_info.var_name, "DOCUMENTATION")) {
            return error.UnknownFragment;
        }
        const frag = fragment orelse blk: {
            // '{}' fallback: fails the options/attributes check below
            break :blk try Value.newMap(a);
        };
        const fm = frag.asMap() orelse return error.MissingOptionsOrAttributes;

        // Decorate with the fragment's own collection.
        decorateVersions(a, frag, frag_info.collection, is_module, false) catch return error.OutOfMemory;

        // notes / seealso are appended, not merged.
        if (fm.get("notes")) |notes| {
            fm.remove("notes");
            if (notes != .null and !(notes == .list and notes.list.len == 0)) {
                const existing = dm.get("notes") orelse Value{ .list = &.{} };
                var merged: std.ArrayList(Value) = .empty;
                if (existing == .list) {
                    merged.appendSlice(a, existing.list) catch return error.OutOfMemory;
                }
                if (notes == .list) {
                    merged.appendSlice(a, notes.list) catch return error.OutOfMemory;
                }
                dm.put(a, "notes", Value{ .list = merged.items }) catch return error.OutOfMemory;
            }
        }
        if (fm.get("seealso")) |seealso| {
            fm.remove("seealso");
            if (seealso != .null and !(seealso == .list and seealso.list.len == 0)) {
                const existing = dm.get("seealso") orelse Value{ .list = &.{} };
                var merged: std.ArrayList(Value) = .empty;
                if (existing == .list) {
                    merged.appendSlice(a, existing.list) catch return error.OutOfMemory;
                }
                if (seealso == .list) {
                    merged.appendSlice(a, seealso.list) catch return error.OutOfMemory;
                }
                dm.put(a, "seealso", Value{ .list = merged.items }) catch return error.OutOfMemory;
            }
        }

        if (fm.get("options") == null and fm.get("attributes") == null) {
            return error.MissingOptionsOrAttributes;
        }

        for ([_][]const u8{ "options", "attributes" }) |doc_key| {
            if (fm.get(doc_key)) |frag_part| {
                fm.remove(doc_key);
                if (dm.get(doc_key)) |doc_part| {
                    mergeFragment(a, doc_part.asMap() orelse return error.MergeTypeMismatch, frag_part) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.MergeTypeMismatch,
                    };
                } else {
                    dm.put(a, doc_key, frag_part) catch return error.OutOfMemory;
                }
            }
        }

        mergeFragment(a, dm, frag) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.MergeTypeMismatch,
        };
    }
    _ = filename;
}

/// merge_fragment(target, source): nested maps merge with target winning,
/// lists union+sort, scalars collide (error).
fn mergeFragment(a: Allocator, target: *Map, source: Value) !void {
    const sm = source.asMap() orelse return error.TypeMismatch;
    for (sm.entries.items) |e| {
        if (target.get(e.key)) |tval| {
            if (tval.asMap() != null) {
                // value.update(target[key]): nested target entries win.
                const sv = e.value;
                const svm = sv.asMap() orelse return error.TypeMismatch;
                // copy target's entries over the source's
                const tm = tval.asMap().?;
                for (tm.entries.items) |te| {
                    try svm.put(a, te.key, te.value);
                }
                try target.put(a, e.key, sv);
            } else if (tval == .list) {
                const sv = e.value;
                if (sv != .list) return error.TypeMismatch;
                const merged = try sortedUnion(a, sv.list, tval.list);
                try target.put(a, e.key, merged);
            } else {
                return error.TypeMismatch;
            }
        } else {
            try target.put(a, e.key, e.value);
        }
    }
}

/// sorted(frozenset(a + b)) with python string ordering.
fn sortedUnion(a: Allocator, xs: []const Value, ys: []const Value) !Value {
    var out: std.ArrayList(Value) = .empty;
    outer: for (xs) |x| {
        const xs_ = x.str() orelse continue;
        for (out.items) |seen| {
            if (std.mem.eql(u8, seen.str() orelse "", xs_)) continue :outer;
        }
        try out.append(a, x);
    }
    outer2: for (ys) |y| {
        const ys_ = y.str() orelse continue;
        for (out.items) |seen| {
            if (std.mem.eql(u8, seen.str() orelse "", ys_)) continue :outer2;
        }
        try out.append(a, y);
    }
    std.sort.insertion(Value, out.items, {}, struct {
        fn lt(_: void, x: Value, y: Value) bool {
            return std.mem.order(u8, x.str() orelse "", y.str() orelse "") == .lt;
        }
    }.lt);
    return Value{ .list = out.items };
}
