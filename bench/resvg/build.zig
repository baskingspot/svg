//! A package of its own, so that nobody who uses or tests svg downloads the suite.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Safety checks turn undefined behavior into a crash that the score reports.
    const optimize: std.lang.Optimize = .safe;
    const options = .{ .target = target, .optimize = optimize };
    // Document needs only `const svg = b.dependency("svg", options).module("svg");`.
    const old = b.dependency("svg", options);
    const svg = b.createModule(.{
        .root_source_file = old.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "raster", .module = b.createModule(.{
            .root_source_file = b.path("old_raster.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{
                .name = "real",
                .module = old.module("svg").import_table.get("raster").?,
            }},
        }) }},
    });
    const exe = b.addExecutable(.{
        .name = "score",
        .root_module = b.createModule(.{
            .root_source_file = b.path("score.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "svg", .module = svg },
                .{ .name = "image", .module = b.dependency("image", options).module("image") },
            },
        }),
    });
    const run = b.addRunArtifact(exe);
    run.addDirectoryArg(b.dependency("resvg", .{}).path("crates/resvg/tests/tests"));
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    // The lists it reads and writes are not inputs that the build knows.
    run.has_side_effects = true;
    b.getInstallStep().dependOn(&run.step);
}
