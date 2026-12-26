//! A package of its own, so that nobody who uses or tests svg downloads the suite.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Safety checks turn undefined behavior into a crash that the score reports.
    const optimize: std.lang.Optimize = .safe;
    const options = .{ .target = target, .optimize = optimize };
    const svg = svgFor(b, target, optimize);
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

    const fast = b.option(std.lang.Optimize, "optimize", "For speed.zig") orelse .fast;
    const quick = svgFor(b, target, fast);
    const speed = b.addExecutable(.{
        .name = "speed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("speed.zig"),
            .target = target,
            .optimize = fast,
            // For the same malloc as resvg.
            .link_libc = true,
            .imports = &.{
                .{ .name = "svg", .module = quick },
                .{ .name = "font", .module = quick.import_table.get("font") orelse return },
            },
        }),
    });
    b.step("speed", "Build the program that speed.py runs")
        .dependOn(&b.addInstallArtifact(speed, .{}).step);
}

/// svg with all it can do.
fn svgFor(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    return b.dependency("svg", .{
        .target = target,
        .optimize = optimize,
        .image = true,
        .gzip = true,
        .text = true,
    }).module("svg");
}
