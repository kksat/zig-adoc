//! zig-adoc: a pure-Zig reimplementation of `ansible-doc --metadata-dump`.

const std = @import("std");

pub const value = @import("value.zig");
pub const yaml = @import("yaml.zig");
pub const pydoc = @import("pydoc.zig");
pub const fsio = @import("fsio.zig");
pub const model = @import("model.zig");
pub const collections = @import("collections.zig");
pub const plugins = @import("plugins.zig");
pub const docs = @import("docs.zig");
pub const roles = @import("roles.zig");
pub const keywords = @import("keywords.zig");
pub const jinja = @import("jinja.zig");
pub const dump = @import("dump.zig");
pub const query = @import("query.zig");
pub const core = @import("core.zig");
pub const ansible_home = @import("ansible_home.zig");

test {
    _ = @import("value.zig");
    _ = @import("yaml.zig");
    _ = @import("pydoc.zig");
    _ = @import("model.zig");
    _ = @import("collections.zig");
    _ = @import("plugins.zig");
    _ = @import("docs.zig");
    _ = @import("roles.zig");
    _ = @import("keywords.zig");
    _ = @import("jinja.zig");
    _ = @import("dump.zig");
    _ = @import("query.zig");
    _ = @import("core.zig");
    _ = @import("ansible_home.zig");
}
