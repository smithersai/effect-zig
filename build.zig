const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lib = b.addModule("effect", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{ .root_module = lib });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    const demo = b.addExecutable(.{
        .name = "effect-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "effect", .module = lib }},
        }),
    });
    b.installArtifact(demo);
    b.step("example", "Run a typed sequence").dependOn(&b.addRunArtifact(demo).step);

    const runner = b.addExecutable(.{
        .name = "effect-batch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/parity.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "effect", .module = lib }},
        }),
    });
    const compare = b.addSystemCommand(&.{ "node", "tests/parity.mjs" });
    compare.addArtifactArg(runner);
    b.step("parity", "Compare against the pinned Node implementation").dependOn(&compare.step);
}
