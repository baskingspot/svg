//! Estimate front-end cost without modifying the renderer. It still clears and
//! copies the canvas and walks an empty mask for each path.

const std = @import("std");

const raster = @import("real");

pub const Cap = raster.Cap;
pub const Command = raster.Command;
pub const GrowingScratch = raster.GrowingScratch;
pub const Join = raster.Join;
pub const Mask = raster.Mask;
pub const Pen = raster.Pen;
pub const Point = raster.Point;
pub const Rule = raster.Rule;

pub fn fill(_: anytype, commands: []const Command, rule: Rule, mask: Mask) !void {
    std.mem.doNotOptimizeAway(commands.ptr);
    std.mem.doNotOptimizeAway(commands.len);
    std.mem.doNotOptimizeAway(rule);
    @memset(mask.pixels, 0);
}

pub fn stroke(_: anytype, commands: []const Command, pen: Pen, mask: Mask) !void {
    std.mem.doNotOptimizeAway(commands.ptr);
    std.mem.doNotOptimizeAway(commands.len);
    std.mem.doNotOptimizeAway(pen);
    @memset(mask.pixels, 0);
}
