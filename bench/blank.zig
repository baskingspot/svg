//! Estimate front-end cost without modifying the production parser. The caller
//! still clears and copies the canvas and walks an empty mask for each leaf.

const std = @import("std");

const raster = @import("real");

pub const Cap = raster.Cap;
pub const Command = raster.Command;
pub const coordinate_max = raster.coordinate_max;
pub const Join = raster.Join;
pub const Mask = raster.Mask;
pub const Pen = raster.Pen;
pub const Point = raster.Point;
pub const Rule = raster.Rule;
pub const side_max = raster.side_max;
pub const Workspace = raster.Workspace;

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
