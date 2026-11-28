//! Offline golden test: run the full `--metadata-dump` pipeline over the
//! checked-in edge-case collection (staged into a temp
//! `ansible_collections/` layout, with an empty `ansible_home`) and compare
//! the normalized JSON byte-for-byte against `test/golden/metadata-dump.json`.
//!
//! This is the cheap, network-free parity canary for downstream CI — the
//! live `zig build compare` gate against real ansible-doc remains the
//! authoritative (heavier) check. Regenerate the golden file with
//! `zig build test -Dregen-golden=true` after an intentional output change.

const std = @import("std");
const adoc = @import("adoc");
const options = @import("golden_options");

const testing = std.testing;

const golden_path = "test/golden/metadata-dump.json";

test "golden metadata dump" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try adoc.query.stageTestFixture(a, io, &tmp);
    const home = adoc.fsio.join(a, &.{ root, "core" });
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, home, .{});

    // no_fail_on_errors: the fixture collection deliberately contains
    // broken plugins (bad YAML, missing docs) whose error entries are part
    // of the golden output. Serial extraction keeps the run deterministic.
    var aw: std.Io.Writer.Allocating = .init(a);
    const stats = try adoc.dump.writeDumpTo(.{
        .a = a,
        .io = io,
        .ansible_home = home,
        .collections_paths = &.{root},
        .check_core_version = false,
        .parallel = false,
    }, .{ .no_fail_on_errors = true }, &aw.writer);

    // Sanity: the fixture must exercise the error and skip paths.
    try testing.expect(stats.errored > 0);
    try testing.expect(stats.first_failure != null);

    // Normalize the temp root out of embedded file paths.
    const raw = aw.written();
    const normalized = try normalizeRoot(a, root, raw);

    if (options.regen_golden) {
        _ = try std.Io.Dir.cwd().createDirPathOpen(io, "test/golden", .{});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = golden_path, .data = normalized });
        std.debug.print("regenerated {s} ({d} bytes)\n", .{ golden_path, normalized.len });
        return;
    }

    const want = adoc.fsio.readFile(a, io, golden_path, 64 << 20) orelse {
        std.debug.print("missing {s}; regenerate with: zig build test -Dregen-golden=true\n", .{golden_path});
        return error.GoldenFileMissing;
    };
    if (!std.mem.eql(u8, want, normalized)) {
        // Find the first divergence for the failure message.
        const n = @min(want.len, normalized.len);
        var at: usize = 0;
        while (at < n and want[at] == normalized[at]) at += 1;
        const ctx_start = at - @min(at, 160);
        std.debug.print(
            "golden mismatch at byte {d} of {d}/{d}:\n  want: {s}\n  mine: {s}\nregenerate with: zig build test -Dregen-golden=true\n",
            .{
                at,
                want.len,
                normalized.len,
                want[ctx_start..@min(want.len, at + 80)],
                normalized[ctx_start..@min(normalized.len, at + 80)],
            },
        );
        return error.GoldenMismatch;
    }
}

/// Replace every occurrence of the temp root with "<ROOT>" (the dump
/// embeds absolute file paths in `filename` and role `path` values).
/// Paths live inside JSON strings, so the root may appear JSON-escaped
/// (Windows roots contain backslashes → `D:\\a\\...`); replace both
/// the raw and the escaped form.
fn normalizeRoot(a: std.mem.Allocator, root: []const u8, text: []const u8) ![]const u8 {
    var out: []u8 = try a.dupe(u8, text);
    out = try replaceAll(a, out, root, "<ROOT>");

    // Render the root exactly as writeJsonString would inside a string
    // literal (minus the surrounding quotes).
    var esc: std.Io.Writer.Allocating = .init(a);
    try adoc.value.writeJsonString(&esc.writer, root);
    const escaped = esc.written();
    out = try replaceAll(a, out, escaped[1 .. escaped.len - 1], "<ROOT>");
    return out;
}

fn replaceAll(a: std.mem.Allocator, text: []u8, needle: []const u8, replacement: []const u8) ![]u8 {
    const size = std.mem.replacementSize(u8, text, needle, replacement);
    const out = try a.alloc(u8, size);
    _ = std.mem.replace(u8, text, needle, replacement, out);
    return out;
}

test "golden values sink matches the JSON text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try adoc.query.stageTestFixture(a, io, &tmp);
    const home = adoc.fsio.join(a, &.{ root, "core" });
    _ = try std.Io.Dir.cwd().createDirPathOpen(io, home, .{});

    const env = adoc.dump.Env{
        .a = a,
        .io = io,
        .ansible_home = home,
        .collections_paths = &.{root},
        .check_core_version = false,
        .parallel = false,
    };
    const dump_options = adoc.dump.Options{ .no_fail_on_errors = true };

    // The values sink must receive exactly the JSON text's entries: same
    // sections, same names, same re-serialized bytes per entry.
    var aw: std.Io.Writer.Allocating = .init(a);
    const json_stats = try adoc.dump.writeDumpTo(env, dump_options, &aw.writer);

    const Json = struct {
        a: std.mem.Allocator,
        sections: std.ArrayList([]const u8) = .empty,
        entries: std.ArrayList(Entry) = .empty,

        const Entry = struct {
            section: []const u8,
            name: []const u8,
            json: []const u8,
            failed: bool,
        };

        fn onSection(ctx: *anyopaque, name: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.sections.append(self.a, try self.a.dupe(u8, name));
        }

        fn onEntry(ctx: *anyopaque, name: []const u8, entry: adoc.docs.Entry) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var aw2: std.Io.Writer.Allocating = .init(self.a);
            switch (entry) {
                // Depth 3: the same indentation the dump's JSON writer
                // uses for entry values, so the bytes match verbatim.
                .docs => |v| try adoc.value.writeJson(&aw2.writer, v, 3),
                .failed => |msg| try aw2.writer.print("<failed:{s}>", .{msg}),
            }
            try self.entries.append(self.a, .{
                .section = self.sections.items[self.sections.items.len - 1],
                .name = try self.a.dupe(u8, name),
                .json = try aw2.toOwnedSlice(),
                .failed = entry == .failed,
            });
        }
    };

    var sink = Json{ .a = a };
    const sink_stats = try adoc.dump.dumpEntriesTo(env, dump_options, .{
        .ctx = &sink,
        .onSection = Json.onSection,
        .onEntry = Json.onEntry,
    });

    try testing.expectEqual(json_stats.listed, sink_stats.listed);
    try testing.expectEqual(json_stats.emitted, sink_stats.emitted);
    try testing.expectEqual(json_stats.errored, sink_stats.errored);
    try testing.expectEqual(json_stats.skipped, sink_stats.skipped);
    try testing.expectEqual(json_stats.first_failure != null, sink_stats.first_failure != null);

    // The sink must see the JSON text's sections and entries: same
    // section keys, same entry keys, and each entry's re-serialized bytes
    // present verbatim in the JSON document.
    try testing.expect(sink.sections.items.len > 0);
    for (sink.sections.items) |s| {
        const quoted = try std.fmt.allocPrint(a, "\"{s}\": ", .{s});
        try testing.expect(std.mem.indexOf(u8, aw.written(), quoted) != null);
    }
    for (sink.entries.items) |e| {
        const key = try std.fmt.allocPrint(a, "\"{s}\": ", .{e.name});
        try testing.expect(std.mem.indexOf(u8, aw.written(), key) != null);
        if (!e.failed) {
            try testing.expect(std.mem.indexOf(u8, aw.written(), e.json) != null);
        }
    }
}
