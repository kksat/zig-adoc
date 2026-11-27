//! zig-adoc: a pure-Zig reimplementation of `ansible-doc --metadata-dump`.

const std = @import("std");

pub const value = @import("value.zig");
pub const yaml = @import("yaml.zig");
pub const pydoc = @import("pydoc.zig");
pub const fsio = @import("fsio.zig");
pub const model = @import("model.zig");
pub const collections = @import("collections.zig");
pub const plugins = @import("plugins.zig");

test {
    _ = @import("value.zig");
    _ = @import("yaml.zig");
    _ = @import("pydoc.zig");
    _ = @import("model.zig");
    _ = @import("collections.zig");
    _ = @import("plugins.zig");
}
