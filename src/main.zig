//! `adoc` CLI — mirrors the `ansible-doc --metadata-dump` surface.

const std = @import("std");
const adoc = @import("adoc");

const usage =
    \\adoc — ansible-doc --metadata-dump reimplementation
    \\
    \\Usage:
    \\  adoc --metadata-dump [options]
    \\
    \\Options:
    \\  --metadata-dump          Dump JSON metadata for all entries (the default
    \\                           behavior of this tool).
    \\  --collections-path PATH  Collection search path (repeatable; also set
    \\                           via ANSIBLE_COLLECTIONS_PATH / ansible.cfg).
    \\  --ansible-home PATH      Path to the ansible (ansible-core) Python
    \\                           package providing ansible.builtin plugins.
    \\  --no-fail-on-errors      Report errors inside the JSON instead of
    \\                           failing (mirrors the ansible-doc flag).
    \\  -h, --help               Show this help.
    \\
;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.next(); // argv0

    var dump = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--metadata-dump")) {
            dump = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try std.Io.getStdOut().writer().writeAll(usage);
            return;
        } else {
            try std.Io.getStdErr().writer().print("unknown argument: {s}\n\n{s}", .{ arg, usage });
            std.process.exit(2);
        }
    }
    if (!dump) {
        try std.Io.getStdErr().writer().writeAll(usage);
        std.process.exit(2);
    }

    try std.Io.getStdErr().writer().writeAll("error: --metadata-dump is not implemented yet\n", .{});
    _ = adoc;
    std.process.exit(1);
}
