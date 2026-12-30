//! Estimate front-end cost without modifying the renderer. It still clears and
//! copies the canvas and walks an empty mask for each path.

const std = @import("std");

const raster = @import("real");

pub const Box = raster.Box;
pub const Cap = raster.Cap;
pub const Command = raster.Command;
pub const GrowingScratch = raster.GrowingScratch;
pub const Join = raster.Join;
pub const Mask = raster.Mask;
pub const Pen = raster.Pen;
pub const Point = raster.Point;
pub const Rule = raster.Rule;

pub const Error = error{ InvalidPath, OutOfMemory, PathCapacity, InvalidMask };

pub const Rows = struct {
    pub const Row = raster.Rows.Row;

    pub fn next(_: *Rows) ?Row {
        return null;
    }
};

pub fn fillRows(
    scratch: *GrowingScratch,
    commands: []const Command,
    rule: Rule,
    box: Box,
) Error!Rows {
    std.mem.doNotOptimizeAway(rule);
    return empty(scratch, commands, box);
}

pub fn strokeRows(
    scratch: *GrowingScratch,
    commands: []const Command,
    pen: Pen,
    box: Box,
) Error!Rows {
    std.mem.doNotOptimizeAway(pen);
    return empty(scratch, commands, box);
}

fn empty(scratch: *GrowingScratch, commands: []const Command, box: Box) Rows {
    std.mem.doNotOptimizeAway(commands.ptr);
    std.mem.doNotOptimizeAway(commands.len);
    std.mem.doNotOptimizeAway(box);
    scratch.edge_count = 0;
    scratch.travel = 0;
    return .{};
}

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
