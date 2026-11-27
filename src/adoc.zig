//! zig-adoc: a pure-Zig reimplementation of `ansible-doc --metadata-dump`.

const std = @import("std");

pub const value = @import("value.zig");
pub const yaml = @import("yaml.zig");
pub const pydoc = @import("pydoc.zig");

test {
    _ = @import("value.zig");
    _ = @import("yaml.zig");
    _ = @import("pydoc.zig");
}
