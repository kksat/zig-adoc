//! Plugin type model mirroring ansible-core's DOCUMENTABLE_PLUGINS and the
//! `--metadata-dump` target order.

pub const PluginType = enum {
    become,
    cache,
    callback,
    cliconf,
    connection,
    httpapi,
    inventory,
    lookup,
    netconf,
    shell,
    vars,
    module,
    strategy,
    @"test",
    filter,

    /// Directory name inside a collection's plugins/ tree
    /// (COLLECTION_PTYPE_COMPAT: module -> modules).
    pub fn dirName(self: PluginType) []const u8 {
        return switch (self) {
            .module => "modules",
            else => @tagName(self),
        };
    }

    pub fn isJinja2(self: PluginType) bool {
        return self == .@"test" or self == .filter;
    }

    pub fn fromString(s: []const u8) ?PluginType {
        inline for (std.enums.values(PluginType)) |v| {
            if (std.mem.eql(u8, s, @tagName(v))) return v;
        }
        return null;
    }
};

/// TARGET_OPTIONS order used by --metadata-dump.
pub const target_options = [_]PluginType{
    .become,     .cache,    .callback, .cliconf,  .connection, .httpapi,
    .inventory,  .lookup,   .netconf,  .shell,    .vars,       .module,
    .strategy,   .@"test",  .filter,
};

/// Files ignored during module/plugin scans (C.IGNORE_FILES).
pub const ignore_files = [_][]const u8{
    "COPYING", "CONTRIBUTING", "LICENSE", "README", "VERSION", "GUIDELINES", "MANIFEST", "Makefile",
};

/// Extensions rejected during scans (C.REJECT_EXTS).
pub const reject_exts = [_][]const u8{
    ".pyc", ".pyo", ".swp", ".bak", "~", ".rpm", ".md", ".txt", ".rst",
};

/// Per-type plugin name ignore lists (plugins/list.py IGNORE).
pub fn typeIgnoreName(ptype: PluginType, name: []const u8) bool {
    const mod = [_][]const u8{"async_wrapper"};
    const cache = [_][]const u8{"base"};
    const list: []const []const u8 = switch (ptype) {
        .module => &mod,
        .cache => &cache,
        else => &.{},
    };
    for (list) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

const std = @import("std");
