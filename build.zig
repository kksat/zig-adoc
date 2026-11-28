const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Library: ansible-doc --metadata-dump reimplementation. The module is
    // registered under the name "adoc" so dependents can use
    // `dep.module("adoc")` and import it as `@import("adoc")`.
    const adoc_mod = b.addModule("adoc", .{
        .root_source_file = b.path("src/adoc.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addLibrary(.{
        .name = "adoc",
        .root_module = adoc_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    // CLI tool: `adoc --metadata-dump` (mirrors `ansible-doc --metadata-dump`).
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("adoc", adoc_mod);
    const exe = b.addExecutable(.{ .name = "adoc", .root_module = exe_mod });
    b.installArtifact(exe);

    // Unit tests.
    const lib_tests = b.addTest(.{ .root_module = adoc_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_tests.step);

    // Offline golden test: full dump over the checked-in edge-case
    // collection, compared byte-for-byte against test/golden/. Regenerate
    // the golden file with -Dregen-golden=true after an intentional
    // output change.
    const golden_mod = b.createModule(.{
        .root_source_file = b.path("src/golden_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    golden_mod.addImport("adoc", adoc_mod);
    const golden_options = b.addOptions();
    golden_options.addOption(
        bool,
        "regen_golden",
        b.option(bool, "regen-golden", "Regenerate the golden dump fixture") orelse false,
    );
    golden_mod.addOptions("golden_options", golden_options);
    const golden_tests = b.addTest(.{ .root_module = golden_mod });
    const run_golden_tests = b.addRunArtifact(golden_tests);
    // The golden test reads test/fixtures and test/golden at runtime
    // (relative to the package root); declare them as file inputs so the
    // cached run re-executes when they change — run-step caching only
    // tracks the binary by default.
    addTreeInputs(run_golden_tests, b, "test/fixtures");
    addTreeInputs(run_golden_tests, b, "test/golden");
    run_golden_tests.setCwd(b.path("."));
    test_step.dependOn(&run_golden_tests.step);
    run_lib_tests.setCwd(b.path("."));

    // Parity gate: byte-compare --metadata-dump against pinned ansible-doc
    // (community.general + the generated test collection). Requires network
    // on the first run to build .compare-env/.
    const compare_cmd = b.addSystemCommand(&.{ "bash", "tools/compare-all.sh" });
    compare_cmd.setCwd(b.path("."));
    const compare_step = b.step("compare", "Compare against pinned ansible-doc");
    compare_step.dependOn(&compare_cmd.step);
    compare_cmd.step.dependOn(b.getInstallStep());
}

/// Declare every file under `root_path` (recursively) as a run-step input,
/// so cached runs invalidate when the tree changes.
fn addTreeInputs(run: *std.Build.Step.Run, b: *std.Build, root_path: []const u8) void {
    const io = b.graph.io;
    var dir = std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(b.allocator) catch return;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const p = std.fmt.allocPrint(b.allocator, "{s}/{s}", .{ root_path, entry.path }) catch continue;
        run.addFileInput(b.path(p));
    }
}
