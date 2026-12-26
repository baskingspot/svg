//! Porter and Duff's operators, and the arithmetic one.

const std = @import("std");
const testing = std.testing;

const Pixel = @import("../Layer.zig").Pixel;
const pixel = @import("pixel.zig");
const Color = pixel.Color;

pub const Operator = union(enum) {
    over,
    in,
    out,
    atop,
    xor,
    lighter,
    /// k1 * in * in2 + k2 * in + k3 * in2 + k4
    arithmetic: [4]f32,
};

/// Replaces the pixels of `below`, which is `in2`.
pub fn composite(operator: Operator, above: []const Pixel, below: []Pixel) void {
    switch (operator) {
        inline else => |k, tag| for (above, below) |s, *b| {
            const one = pixel.load(s);
            const two = pixel.load(b.*);
            const not_one = pixel.one - pixel.alpha(one);
            const not_two = pixel.one - pixel.alpha(two);
            const result = switch (tag) {
                .over => one + two * not_one,
                .in => one * pixel.alpha(two),
                .out => one * not_two,
                .atop => one * pixel.alpha(two) + two * not_one,
                .xor => one * not_two + two * not_one,
                .lighter => one + two,
                .arithmetic => arithmetic: {
                    const sum = @as(Color, @splat(k[0])) * one * two +
                        @as(Color, @splat(k[1])) * one +
                        @as(Color, @splat(k[2])) * two + @as(Color, @splat(k[3]));
                    // A color can't be brighter than its alpha.
                    const alpha = @min(@max(sum[3], 0), 1);
                    break :arithmetic @min(sum, @as(Color, @splat(alpha)));
                },
            };
            b.* = pixel.store(result);
        },
    }
}

test "operators on half covered pixels" {
    const above = [_][4]u8{.{ 0, 0, 128, 128 }};
    const cases = [_]struct { Operator, [4]u8 }{
        .{ .over, .{ 102, 0, 128, 230 } },
        .{ .in, .{ 0, 0, 102, 102 } },
        .{ .out, .{ 0, 0, 26, 26 } },
        .{ .atop, .{ 102, 0, 102, 204 } },
        .{ .xor, .{ 102, 0, 26, 127 } },
        .{ .lighter, .{ 204, 0, 128, 255 } },
        .{ .{ .arithmetic = .{ 0, 1, 0.5, 0 } }, .{ 102, 0, 128, 230 } },
        .{ .{ .arithmetic = .{ 1, 0, 0, 0 } }, .{ 0, 0, 0, 102 } },
        .{ .{ .arithmetic = .{ 0, 2, 0, -0.75 } }, .{ 0, 0, 65, 65 } },
    };
    for (cases) |case| {
        var below = [_][4]u8{.{ 204, 0, 0, 204 }};
        composite(case[0], &above, &below);
        try testing.expectEqual(case[1], below[0]);
    }
}
