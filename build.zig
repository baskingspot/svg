const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Icons need none of these, so only the tests here have them by default.
    const is_root = b.pkg_hash.len == 0;
    const features: Features = .{
        .image = b.option(bool, "image", "Draw PNG, JPEG, GIF and WebP images") orelse is_root,
        .gzip = b.option(bool, "gzip", "Read compressed files (.svgz)") orelse is_root,
        .text = b.option(bool, "text", "Draw text in the fonts of the caller") orelse is_root,
    };
    const module = b.addModule("svg", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "raster", .module = raster(b, target, optimize) }},
    });
    addFeatures(b, module, target, optimize, features);
    if (!is_root) return;

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    const bare = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "raster", .module = raster(b, target, optimize) }},
    });
    addFeatures(b, bare, target, optimize, .{});
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "bare",
        .root_module = bare,
        .filters = &.{"without decoders"},
    })).step);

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

const Features = struct { image: bool = false, gzip: bool = false, text: bool = false };

/// The build fetches a package only if an option asks for it, and then configures again.
fn addFeatures(
    b: *std.Build,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    features: Features,
) void {
    const options = b.addOptions();
    options.addOption(bool, "image", features.image);
    options.addOption(bool, "gzip", features.gzip);
    options.addOption(bool, "text", features.text);
    module.addOptions("options", options);
    const args = .{ .target = target, .optimize = optimize };
    if (features.image) if (b.dependencyLazy("image", args)) |image| {
        module.addImport("image", image.module("image"));
    } else |_| {};
    if (features.gzip) if (b.dependencyLazy("compress", args)) |compress| {
        module.addImport("compress", compress.module("compress"));
    } else |_| {};
    if (features.text) {
        if (b.dependencyLazy("font", args)) |font| {
            module.addImport("font", font.module("font"));
        } else |_| {}
        if (b.dependencyLazy("text", args)) |text| {
            module.addImport("text", text.module("text"));
        } else |_| {}
    }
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
    addFeatures(b, svg, target, optimize, .{});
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
