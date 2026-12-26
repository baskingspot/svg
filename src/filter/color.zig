//! Color spaces, matrices and transfer functions.

const std = @import("std");
const math = std.math;
const testing = std.testing;

const Pixel = @import("../Layer.zig").Pixel;
const pixel = @import("pixel.zig");
const Color = pixel.Color;

pub const Space = enum { srgb, linear_rgb };

/// Entries per step of a byte, for colors that are not whole once their alpha is out.
const table_steps = 2;
const table_last = 255 * table_steps;

/// What each color becomes in the space, from 0 to 255, with straight lines between.
const to_srgb = table(.srgb);
const to_linear = table(.linear_rgb);

fn table(comptime space: Space) [table_last + 1]f32 {
    @setEvalBranchQuota(1_000_000);
    var result: [table_last + 1]f32 = undefined;
    for (&result, 0..) |*out, i|
        out.* = @floatCast(255 * exact(space, @as(f64, @floatFromInt(i)) / table_last));
    return result;
}

fn exact(space: Space, c: f64) f64 {
    return switch (space) {
        .linear_rgb => if (c <= 0.04045) c / 12.92 else math.pow(f64, (c + 0.055) / 1.055, 2.4),
        .srgb => if (c <= 0.0031308) c * 12.92 else 1.055 * math.pow(f64, c, 1.0 / 2.4) - 0.055,
    };
}

pub fn convert(pixels: []Pixel, from: Space, to: Space) void {
    if (from == to) return;
    const map = if (to == .srgb) &to_srgb else &to_linear;
    const Channels = @Vector(3, f32);
    const Entries = @Vector(3, u32);
    for (pixels) |*p| {
        if (p[3] == 0) continue;
        const part = @as(f32, @floatFromInt(p[3])) / 255;
        const c: Channels = @floatFromInt(@as(@Vector(3, u8), p[0..3].*));
        const steps = c * @as(Channels, @splat(table_steps / part));
        const at = @min(steps, @as(Channels, @splat(table_last)));
        const i = @min(@as(Entries, @trunc(at)), @as(Entries, @splat(table_last - 1)));
        const low: Channels = .{ map[i[0]], map[i[1]], map[i[2]] };
        const high: Channels = .{ map[i[0] + 1], map[i[1] + 1], map[i[2] + 1] };
        const plain = low + (high - low) * (at - @as(Channels, @floatFromInt(i)));
        const rounded = plain * @as(Channels, @splat(part)) + @as(Channels, @splat(0.5));
        p[0..3].* = @as(@Vector(3, u8), @trunc(rounded));
    }
}

/// Replaces each channel, taken without the alpha in it, by its table's entry.
fn lookup(pixels: []Pixel, tables: [4]*const [256]u8) void {
    const clear = pixel.store(pixel.premultiply(pixel.load(.{
        tables[0][0], tables[1][0], tables[2][0], tables[3][0],
    })));
    for (pixels) |*p| {
        const a: u32 = p[3];
        if (a == 0) {
            p.* = clear;
            continue;
        }
        const alpha: u32 = tables[3][a];
        for (p[0..3], tables[0..3]) |*c, map| {
            const plain = if (a == 255) c.* else @min(255, (@as(u32, c.*) * 255 + a / 2) / a);
            c.* = if (alpha == 255) map[plain] else @intCast((map[plain] * alpha + 127) / 255);
        }
        p[3] = @intCast(alpha);
    }
}

/// Four rows of red, green, blue, alpha and a constant, as in an SVG file.
pub const Matrix = [20]f32;

pub fn saturate(s: f32) Matrix {
    return .{
        0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s, 0, 0,
        0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s, 0, 0,
        0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s, 0, 0,
        0,                 0,                 0,                 1, 0,
    };
}

pub fn hueRotate(degrees: f32) Matrix {
    const radians = math.degreesToRadians(degrees);
    const c = @cos(radians);
    const s = @sin(radians);
    return .{
        0.213 + c * 0.787 - s * 0.213, 0.715 - c * 0.715 - s * 0.715,
        0.072 - c * 0.072 + s * 0.928, 0,
        0,                             0.213 - c * 0.213 + s * 0.143,
        0.715 + c * 0.285 + s * 0.140, 0.072 - c * 0.072 - s * 0.283,
        0,                             0,
        0.213 - c * 0.213 - s * 0.787, 0.715 - c * 0.715 + s * 0.715,
        0.072 + c * 0.928 + s * 0.072, 0,
        0,                             0,
        0,                             0,
        1,                             0,
    };
}

pub const luminance_to_alpha: Matrix = .{
    0,      0,      0,      0, 0,
    0,      0,      0,      0, 0,
    0,      0,      0,      0, 0,
    0.2125, 0.7154, 0.0721, 0, 0,
};

pub fn transform(pixels: []Pixel, m: Matrix) void {
    const from_red: Color = .{ m[10], m[5], m[0], m[15] };
    const from_green: Color = .{ m[11], m[6], m[1], m[16] };
    const from_blue: Color = .{ m[12], m[7], m[2], m[17] };
    const from_alpha: Color = .{ m[13], m[8], m[3], m[18] };
    const constant: Color = .{ m[14], m[9], m[4], m[19] };
    for (pixels) |*p| {
        const c = pixel.unpremultiply(pixel.load(p.*));
        const result = from_blue * @as(Color, @splat(c[0])) +
            from_green * @as(Color, @splat(c[1])) +
            from_red * @as(Color, @splat(c[2])) +
            from_alpha * @as(Color, @splat(c[3])) + constant;
        p.* = pixel.store(pixel.premultiply(@min(@max(result, pixel.zero), pixel.one)));
    }
}

/// What one channel becomes.
pub const Transfer = union(enum) {
    identity,
    /// Values with straight lines between them. None is the identity.
    table: []const f32,
    /// Steps of equal width. None is the identity.
    discrete: []const f32,
    linear: struct { slope: f32 = 1, intercept: f32 = 0 },
    gamma: struct { amplitude: f32 = 1, exponent: f32 = 1, offset: f32 = 0 },

    fn at(self: Transfer, c: f32) f32 {
        switch (self) {
            .identity => return c,
            .table => |values| {
                if (values.len == 0) return c;
                const last = values.len - 1;
                const position = c * @as(f32, @floatFromInt(last));
                const k: usize = @min(@as(usize, @trunc(position)), last);
                const next = values[@min(k + 1, last)];
                return values[k] + (position - @as(f32, @floatFromInt(k))) * (next - values[k]);
            },
            .discrete => |values| {
                if (values.len == 0) return c;
                const k: usize = @trunc(c * @as(f32, @floatFromInt(values.len)));
                return values[@min(k, values.len - 1)];
            },
            .linear => |f| return f.slope * c + f.intercept,
            .gamma => |f| return f.amplitude * math.pow(f32, c, f.exponent) + f.offset,
        }
    }
};

/// The functions are for red, green, blue and alpha.
pub fn transfer(pixels: []Pixel, functions: [4]Transfer) void {
    var tables: [4][256]u8 = undefined;
    for (&tables, [4]usize{ 2, 1, 0, 3 }) |*out, channel| {
        for (out, 0..) |*value, i| {
            const c = functions[channel].at(@as(f32, @floatFromInt(i)) / 255);
            value.* = pixel.store(@splat(c))[0];
        }
    }
    lookup(pixels, .{ &tables[0], &tables[1], &tables[2], &tables[3] });
}

test "color spaces convert below the alpha" {
    var pixels = [_][4]u8{ .{ 188, 0, 255, 255 }, .{ 94, 0, 128, 128 }, .{ 0, 0, 0, 0 } };
    convert(&pixels, .srgb, .linear_rgb);
    try testing.expectEqual([4]u8{ 128, 0, 255, 255 }, pixels[0]);
    try testing.expectEqual([4]u8{ 64, 0, 128, 128 }, pixels[1]);
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pixels[2]);
}

test "every color converts to the nearest byte or almost" {
    for ([_]Space{ .linear_rgb, .srgb }) |to| {
        const from: Space = if (to == .srgb) .linear_rgb else .srgb;
        for (1..256) |alpha| for (0..alpha + 1) |c| {
            var pixels = [_][4]u8{.{ @intCast(c), 0, 0, @intCast(alpha) }};
            convert(&pixels, from, to);
            const a: f64 = @floatFromInt(alpha);
            const expected = exact(to, @as(f64, @floatFromInt(c)) / a) * a;
            const actual: f64 = @floatFromInt(pixels[0][0]);
            // A whole color is in the table.
            const tolerance: f64 = if (alpha == 255) 0.5001 else 0.6;
            try testing.expectApproxEqAbs(expected, actual, tolerance);
        };
    }
}

test "a matrix takes its rows in the order red, green, blue, alpha" {
    var pixels = [_][4]u8{.{ 0, 0, 100, 200 }};
    // Red becomes blue at half strength, and green is always on.
    transform(&pixels, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0.5, 0, 0, 0, 0, 0, 0, 0, 1, 0 });
    try testing.expectEqual([4]u8{ 50, 200, 0, 200 }, pixels[0]);
}

test "transfer functions at their ends and between" {
    const values = [_]f32{ 1, 0, 0.5 };
    const steps: Transfer = .{ .discrete = &values };
    const lines: Transfer = .{ .table = &values };
    try testing.expectEqual(1, steps.at(0.33));
    try testing.expectEqual(0, steps.at(0.34));
    try testing.expectEqual(0.5, steps.at(1));
    try testing.expectEqual(0.5, lines.at(0.25));
    try testing.expectEqual(0.25, lines.at(0.75));
    try testing.expectEqual(0.5, lines.at(1));
    // Alpha can appear where there was none.
    var pixels = [_][4]u8{.{ 0, 0, 0, 0 }};
    transfer(&pixels, .{
        .{ .linear = .{ .intercept = 1 } },
        .identity,
        .identity,
        .{ .linear = .{ .intercept = 0.2 } },
    });
    try testing.expectEqual([4]u8{ 0, 0, 51, 51 }, pixels[0]);
}
