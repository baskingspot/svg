//! Runs an effect along every row or column of a layer, several lines at a time.
//! Columns read whole cache lines this way, and rows and columns share their code.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Layer = @import("../Layer.zig");

pub const Axis = enum { x, y };

const count = 8;
pub const lanes = count * 4;
/// The pixels at one position of each line.
pub const Bytes = @Vector(lanes, u8);

pub fn length(layer: Layer, axis: Axis) usize {
    return if (axis == .x) layer.box.width() else layer.box.height();
}

/// Calls `effect.run` with a buffer that holds one position of the lines per
/// item, to change in place.
pub fn run(gpa: Allocator, layer: Layer, axis: Axis, effect: anytype) Allocator.Error!void {
    const buffer = try gpa.alloc(Bytes, length(layer, axis));
    defer gpa.free(buffer);
    const width = layer.box.width();
    const lines = if (axis == .x) layer.box.height() else width;
    const step: usize = if (axis == .x) 1 else width;
    const next_line: usize = if (axis == .x) width else 1;

    var line: usize = 0;
    while (line < lines) : (line += count) {
        const used = @min(count, lines - line);
        for (buffer, 0..) |*out, i| {
            var block: [count]Layer.Pixel = @splat(@splat(0));
            for (block[0..used], 0..) |*p, k| p.* = layer.pixels[(line + k) * next_line + i * step];
            out.* = @bitCast(block);
        }
        effect.run(buffer);
        for (buffer, 0..) |in, i| {
            const block: [count]Layer.Pixel = @bitCast(in);
            for (block[0..used], 0..) |p, k| layer.pixels[(line + k) * next_line + i * step] = p;
        }
    }
}
