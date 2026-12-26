//! Premultiplied BGRA8 pixels as numbers from 0 to 1.

const Layer = @import("../Layer.zig");
const Pixel = Layer.Pixel;

/// Blue, green, red, alpha.
pub const Color = @Vector(4, f32);

pub const zero: Color = @splat(0);
pub const one: Color = @splat(1);

pub fn load(bytes: Pixel) Color {
    return @as(Color, @floatFromInt(@as(@Vector(4, u8), bytes))) / @as(Color, @splat(255));
}

/// Clamps, and takes NaN for zero.
pub fn store(color: Color) Pixel {
    const clamped = @min(@max(color, zero), one);
    return @as(@Vector(4, u8), @trunc(clamped * @as(Color, @splat(255)) + @as(Color, @splat(0.5))));
}

pub fn alpha(color: Color) Color {
    return @splat(color[3]);
}

pub fn premultiply(color: Color) Color {
    return .{ color[0] * color[3], color[1] * color[3], color[2] * color[3], color[3] };
}

pub fn unpremultiply(color: Color) Color {
    if (color[3] == 0) return zero;
    return .{ color[0] / color[3], color[1] / color[3], color[2] / color[3], color[3] };
}

pub fn testLayer(pixels: []Pixel, width: usize) Layer {
    return .{ .pixels = pixels, .box = .{
        .left = 0,
        .top = 0,
        .right = @intCast(width),
        .bottom = @intCast(pixels.len / width),
    } };
}
