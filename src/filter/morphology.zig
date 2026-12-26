//! Thickens or thins a picture with a rectangle. By van Herk's method each
//! pixel takes three comparisons per axis, whatever the radius.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Layer = @import("../Layer.zig");
const lines = @import("lines.zig");
const Bytes = lines.Bytes;
const testLayer = @import("pixel.zig").testLayer;

pub const Operator = enum { erode, dilate };

/// How far the rectangle reaches from its pixel, in pixels. Outside the layer
/// everything is transparent.
pub fn morphology(
    gpa: Allocator,
    layer: Layer,
    operator: Operator,
    x: u32,
    y: u32,
) Allocator.Error!void {
    for ([_]lines.Axis{ .x, .y }, [_]u32{ x, y }) |axis, radius| {
        const n = lines.length(layer, axis);
        // From here on every pixel sees all others, and the outside.
        const reach = @min(radius, n);
        if (reach == 0) continue;
        const padded = n + 2 * reach;
        const buffer = try gpa.alloc(Bytes, 2 * padded);
        defer gpa.free(buffer);
        switch (operator) {
            inline else => |op| try lines.run(gpa, layer, axis, Window(op){
                .reach = reach,
                .forward = buffer[0..padded],
                .backward = buffer[padded..],
            }),
        }
    }
}

fn Window(comptime operator: Operator) type {
    return struct {
        const Self = @This();

        reach: usize,
        /// The extreme of each item and those before it, back to the start of its block.
        forward: []Bytes,
        /// The same of those after it, up to the end of its block.
        backward: []Bytes,

        fn pick(a: Bytes, b: Bytes) Bytes {
            return if (operator == .erode) @min(a, b) else @max(a, b);
        }

        // A block is as long as the window, so the window covers the end of
        // one and the start of the next.
        pub fn run(self: *const Self, bytes: []Bytes) void {
            const size = 2 * self.reach + 1;
            const forward = self.forward;
            const backward = self.backward;
            @memset(backward, @splat(0));
            @memcpy(backward[self.reach..][0..bytes.len], bytes);
            var start: usize = 0;
            while (start < forward.len) : (start += size) {
                const end = @min(start + size, forward.len);
                forward[start] = backward[start];
                for (start + 1..end) |i| forward[i] = pick(forward[i - 1], backward[i]);
                var i = end - 1;
                while (i > start) : (i -= 1) backward[i - 1] = pick(backward[i - 1], backward[i]);
            }
            for (bytes, 0..) |*out, i| out.* = pick(backward[i], forward[i + size - 1]);
        }
    };
}

test "the window matches a direct search" {
    const width = 13;
    const height = 9;
    var random: std.Random.DefaultPrng = .init(7);
    var source: [width * height]Layer.Pixel = undefined;
    random.random().bytes(@ptrCast(&source));
    const radii = [_][2]u32{ .{ 1, 0 }, .{ 0, 2 }, .{ 3, 1 }, .{ 6, 9 }, .{ 40, 1 }, .{ 1, 4e9 } };
    for ([_]Operator{ .erode, .dilate }) |operator| {
        for (radii) |radius| {
            var actual = source;
            const layer = testLayer(&actual, width);
            try morphology(testing.allocator, layer, operator, radius[0], radius[1]);
            for (0..height) |y| for (0..width) |x| for (0..4) |c| {
                const left = @as(i64, @intCast(x)) - radius[0];
                const top = @as(i64, @intCast(y)) - radius[1];
                const right = @as(i64, @intCast(x)) + radius[0];
                const bottom = @as(i64, @intCast(y)) + radius[1];
                const outside = left < 0 or top < 0 or right >= width or bottom >= height;
                var expected: u8 = if (operator == .erode and !outside) 255 else 0;
                if (operator == .dilate or !outside) {
                    for (@intCast(@max(top, 0))..@intCast(@min(bottom + 1, height))) |sy| {
                        for (@intCast(@max(left, 0))..@intCast(@min(right + 1, width))) |sx| {
                            const value = source[sy * width + sx][c];
                            expected = if (operator == .erode)
                                @min(expected, value)
                            else
                                @max(expected, value);
                        }
                    }
                }
                try testing.expectEqual(expected, actual[y * width + x][c]);
            };
        }
    }
}
