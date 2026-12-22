const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The HTTP transport this package speaks through.
    const kabelweb = b.dependency("kabelweb", .{
        .target = target,
        .optimize = optimize,
    }).module("kabelweb");

    const mod = b.addModule("llm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kabelweb", .module = kabelweb },
        },
    });

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run the llm package tests");
    test_step.dependOn(&run_mod_tests.step);
}
