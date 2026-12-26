const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("svg", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "raster", .module = raster(b, target, optimize) }},
    });
    if (b.pkg_hash.len != 0) return;

    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);

    const seed = b.option(u64, "seed", "Replay one campaign seed");
    const campaign = b.addRunArtifact(b.addTest(.{
        .root_module = module,
        .filters = &.{"campaign-svg:"},
    }));
    campaign.setEnvironmentVariable("SVG_CAMPAIGN", if (seed) |s| b.fmt("{d}", .{s}) else "all");
    b.step("campaign", "Compare many seeded SVGs with their geometry").dependOn(&campaign.step);

    // blank replaces the rasterizer's output with empty masks, so its time is the front end's.
    const bench = b.step("bench", "Build the programs that bench/run.py and bench/perf.py run");
    const blank = b.createModule(.{
        .root_source_file = b.path("bench/blank.zig"),
        .target = target,
        .optimize = .fast,
        .imports = &.{.{ .name = "real", .module = raster(b, target, .fast) }},
    });
    adapter(b, bench, "adapter", target, .safe, raster(b, target, .safe));
    adapter(b, bench, "full", target, .fast, raster(b, target, .fast));
    adapter(b, bench, "blank", target, .fast, blank);
}

fn raster(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    return b.dependency("raster", .{ .target = target, .optimize = optimize }).module("raster");
}

fn adapter(
    b: *std.Build,
    step: *std.Build.Step,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    rasterizer: *std.Build.Module,
) void {
    const svg = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "raster", .module = rasterizer }},
    });
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/adapter.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "svg", .module = svg }},
        }),
    });
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);
}
