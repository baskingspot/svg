//! Convolution with a matrix from the file. Its time grows with the matrix.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Layer = @import("../Layer.zig");
const pixel = @import("pixel.zig");
const Color = pixel.Color;

pub const EdgeMode = enum { duplicate, wrap, mirror, none };

// ast-grep-ignore: public-struct-field-default -- SVG feConvolveMatrix schema defaults
pub const Convolution = struct {
    columns: u32,
    rows: u32,
    /// `columns` * `rows` numbers in the order of the file. The last one is
    /// for the top left pixel, as the standard has it.
    kernel: []const f32,
    /// Not zero. The default is the sum of the kernel, or 1 if that is zero.
    divisor: f32,
    bias: f32 = 0,
    /// Where the pixel itself is, less than `columns` and `rows`.
    target_x: u32,
    target_y: u32,
    edge_mode: EdgeMode = .duplicate,
    preserve_alpha: bool = false,

    pub fn valid(self: Convolution) bool {
        return self.columns != 0 and self.rows != 0 and
            self.kernel.len == @as(u64, self.columns) * self.rows and
            self.divisor != 0 and
            self.target_x < self.columns and self.target_y < self.rows;
    }
};

const outside = std.math.maxInt(u32);

pub fn convolve(gpa: Allocator, in: Layer, out: Layer, c: Convolution) Allocator.Error!void {
    const width = in.box.width();
    const xs = try positions(gpa, width, c.columns, c.target_x, c.edge_mode);
    defer gpa.free(xs);
    const ys = try positions(gpa, in.box.height(), c.rows, c.target_y, c.edge_mode);
    defer gpa.free(ys);
    const divisor: Color = @splat(c.divisor);
    for (out.pixels, in.pixels, 0..) |*to, from, i| {
        const x = i % width;
        const y = i / width;
        var sum = pixel.zero;
        var weight = c.kernel.len;
        for (ys[y..][0..c.rows]) |sy| {
            for (xs[x..][0..c.columns]) |sx| {
                weight -= 1;
                if (sx == outside or sy == outside) continue;
                const color = pixel.load(in.pixels[@as(usize, sy) * width + sx]);
                const plain = if (c.preserve_alpha) pixel.unpremultiply(color) else color;
                sum += plain * @as(Color, @splat(c.kernel[weight]));
            }
        }
        const own = pixel.load(from)[3];
        const alpha = if (c.preserve_alpha) own else sum[3] / c.divisor + c.bias;
        const a = @min(@max(alpha, 0), 1);
        const color = sum / divisor + @as(Color, @splat(c.bias * a));
        const straight = if (c.preserve_alpha)
            @min(@max(color, pixel.zero), pixel.one) * @as(Color, @splat(a))
        else
            @min(color, @as(Color, @splat(a)));
        to.* = pixel.store(.{ straight[0], straight[1], straight[2], a });
    }
}

/// The source of each kernel column at the first pixel, followed by those that
/// come in with each further pixel.
fn positions(
    gpa: Allocator,
    size: usize,
    order: u32,
    target: u32,
    edge_mode: EdgeMode,
) Allocator.Error![]u32 {
    const result = try gpa.alloc(u32, size + order - 1);
    const last = @as(i64, @intCast(size)) - 1;
    for (result, 0..) |*out, i| {
        const position = @as(i64, @intCast(i)) - target;
        out.* = switch (edge_mode) {
            .duplicate => @intCast(std.math.clamp(position, 0, last)),
            .wrap => @intCast(@mod(position, last + 1)),
            .mirror => mirror: {
                const turned = @mod(position, 2 * (last + 1));
                break :mirror @intCast(@min(turned, 2 * last + 1 - turned));
            },
            .none => if (position < 0 or position > last) outside else @intCast(position),
        };
    }
    return result;
}

test "the kernel is turned around, and edges follow their mode" {
    // Alpha only. The first number of the kernel picks the pixel to the right.
    var in = [_]Layer.Pixel{ .{ 0, 0, 0, 10 }, .{ 0, 0, 0, 20 }, .{ 0, 0, 0, 30 } };
    const cases = [_]struct { EdgeMode, [3]u8 }{
        .{ .duplicate, .{ 20, 30, 30 } },
        .{ .wrap, .{ 20, 30, 10 } },
        .{ .mirror, .{ 20, 30, 30 } },
        .{ .none, .{ 20, 30, 0 } },
    };
    for (cases) |case| {
        var out: [3]Layer.Pixel = undefined;
        try convolve(
            testing.allocator,
            pixel.testLayer(&in, 3),
            pixel.testLayer(&out, 3),
            .{
                .columns = 3,
                .rows = 1,
                .kernel = &.{ 2, 0, 0 },
                .divisor = 2,
                .target_x = 1,
                .target_y = 0,
                .edge_mode = case[0],
            },
        );
        for (case[1], out) |expected, p| try testing.expectEqual(expected, p[3]);
    }
}
