//! Keyword docs for the `keyword` section of --metadata-dump.
//!
//! The data is vendored per ansible-core release (generated with
//! tools/gen_keywords.py under the pinned version): it combines
//! ansible/keyword_desc.yml with the playbook field-attribute metadata
//! (applies_to/type/template/alias/priority), which only exists as Python
//! class attributes in ansible-core.

const std = @import("std");
const Allocator = std.mem.Allocator;
const value_mod = @import("value.zig");
const yaml = @import("yaml.zig");
const Value = value_mod.Value;

const data = @embedFile("keywords_data.json");

pub fn dumpKeywords(a: Allocator) !Value {
    const parsed = yaml.parse(a, data) catch return error.OutOfMemory;
    return parsed orelse error.OutOfMemory;
}

test "keywords data parses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try dumpKeywords(arena.allocator());
    const m = v.asMap().?;
    try std.testing.expect(m.count() > 50);
    // Spot checks against the ansible-core 2.22 vendored data.
    const any_err = m.get("any_errors_fatal").?.asMap().?;
    try std.testing.expectEqualStrings("Force any un-handled task errors on any host to propagate to all hosts and end the play.", any_err.get("description").?.str().?);
    try std.testing.expectEqualStrings("bool", any_err.get("type").?.str().?);
}
