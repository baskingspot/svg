//! A package of its own, so that nobody who uses or tests svg downloads the suite.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Safety checks turn undefined behavior into a crash that the score reports.
    const optimize: std.lang.Optimize = .safe;
    const options = .{ .target = target, .optimize = optimize };
    const package = b.dependency("svg", .{
        .target = target,
        .optimize = optimize,
        .image = true,
        .gzip = true,
        .text = true,
    });
    const svg = package.module("svg");
    const exe = b.addExecutable(.{
        .name = "score",
        .root_module = b.createModule(.{
            .root_source_file = b.path("score.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "svg", .module = svg },
                .{ .name = "font", .module = svg.import_table.get("font") orelse return },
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
