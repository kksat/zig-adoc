//! Jinja2 builtin filter/test plugin data for `--metadata-dump`.
//!
//! ansible-core 2.19+ lists every Jinja2 builtin filter/test as an
//! `ansible.builtin` plugin and, when real documentation fails to load,
//! synthesizes a stub doc for it (`ansible.cli.doc.DocCLI
//! ._get_plugin_docs_with_jinja2_builtins`). The names and short
//! descriptions come from the docstrings of the jinja2 package the pinned
//! ansible-core runs under; the data is vendored per release (generated
//! with tools/gen_jinja_plugins.py under the pinned version).

const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const value_mod = @import("value.zig");
const yaml = @import("yaml.zig");
const Value = value_mod.Value;
const PluginType = model.PluginType;

const data = @embedFile("jinja_data.json");

/// The parsed `{filter|test: {name: description}}` map for a jinja2 plugin
/// type, or null for other types / parse failures.
fn builtinMap(a: Allocator, ptype: PluginType) ?Value {
    const key = switch (ptype) {
        .filter => "filter",
        .@"test" => "test",
        else => return null,
    };
    const parsed = (yaml.parse(a, data) catch return null) orelse return null;
    const m = parsed.asMap() orelse return null;
    return m.get(key);
}

/// All Jinja2 builtin plugin names (fqcn, `ansible.builtin.X`) for a
/// filter/test type.
pub fn names(a: Allocator, ptype: PluginType) []const []const u8 {
    const map = builtinMap(a, ptype) orelse return &.{};
    const m = map.asMap() orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (m.entries.items) |e| out.append(a, e.key) catch return &.{};
    return out.toOwnedSlice(a) catch &.{};
}

/// Short description for a Jinja2 builtin plugin: the fqcn
/// (`ansible.builtin.abs`) or a bare name (treated as ansible.builtin).
pub fn description(a: Allocator, ptype: PluginType, name: []const u8) ?[]const u8 {
    const map = builtinMap(a, ptype) orelse return null;
    const m = map.asMap() orelse return null;
    if (m.get(name)) |v| return v.str();
    if (std.mem.indexOfScalar(u8, name, '.') == null) {
        const fqcn = std.fmt.allocPrint(a, "ansible.builtin.{s}", .{name}) catch return null;
        if (m.get(fqcn)) |v| return v.str();
    }
    return null;
}

test "jinja data parses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const filters = names(a, .filter);
    try std.testing.expect(filters.len > 40);
    const tests = names(a, .@"test");
    try std.testing.expect(tests.len > 25);

    // Spot checks against the ansible-core 2.22 / jinja2 3.1 vendored data.
    try std.testing.expectEqualStrings(
        "Return the absolute value of the argument.",
        description(a, .filter, "ansible.builtin.abs").?,
    );
    try std.testing.expectEqualStrings(
        "Like :func:`defined` but the other way round.",
        description(a, .@"test", "ansible.builtin.undefined").?,
    );
    // Bare names resolve to ansible.builtin; other collections do not.
    try std.testing.expect(description(a, .filter, "default") != null);
    try std.testing.expect(description(a, .filter, "community.general.abs") == null);
    try std.testing.expect(description(a, .module, "ansible.builtin.abs") == null);
}
