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
}
