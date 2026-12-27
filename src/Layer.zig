//! Pixels of a group while it is drawn on its own, and the masks that decide
//! how much of them shows. Both cover a part of the canvas.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Shader = @import("Shader.zig");
const Tree = @import("Tree.zig");
const Box = Tree.Box;
const value = @import("value.zig");

const Layer = @This();

box: Rect,
/// Rows of the box without gaps. Blue, green, red and alpha, premultiplied.
pixels: []Pixel,

pub const Pixel = [4]u8;

/// Pixels of the canvas. Right and bottom are outside. Never empty.
pub const Rect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn width(rect: Rect) usize {
        return @intCast(rect.right - rect.left);
    }

    pub fn height(rect: Rect) usize {
        return @intCast(rect.bottom - rect.top);
    }

    pub fn area(rect: Rect) usize {
        return rect.width() * rect.height();
    }

    pub fn meet(a: Rect, b: Rect) ?Rect {
        const both: Rect = .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
        return if (both.left < both.right and both.top < both.bottom) both else null;
    }

    pub fn join(a: Rect, b: Rect) Rect {
        return .{
            .left = @min(a.left, b.left),
            .top = @min(a.top, b.top),
            .right = @max(a.right, b.right),
            .bottom = @max(a.bottom, b.bottom),
        };
    }

    /// All pixels that the box touches, up to an edge that is far outside any canvas.
    pub fn around(box: Box) ?Rect {
        const rect: Rect = .{
            .left = bounded(@floor(box.left)),
            .top = bounded(@floor(box.top)),
            .right = bounded(@ceil(box.right)),
            .bottom = bounded(@ceil(box.bottom)),
        };
        return if (rect.left < rect.right and rect.top < rect.bottom) rect else null;
    }

    pub fn bounded(x: f64) i32 {
        return @intFromFloat(@max(-far, @min(far, x)));
    }

    const far = 1 << 29;
};

/// Without any color.
pub fn init(gpa: Allocator, box: Rect) !Layer {
    const pixels = try gpa.alloc(Pixel, box.area());
    @memset(pixels, @splat(0));
    return .{ .box = box, .pixels = pixels };
}

pub fn deinit(layer: *Layer, gpa: Allocator) void {
    gpa.free(layer.pixels);
    layer.* = undefined;
}

pub fn row(layer: *const Layer, y: i32, left: i32, width: usize) []Pixel {
    const start = @as(usize, @intCast(y - layer.box.top)) * layer.box.width() +
        @as(usize, @intCast(left - layer.box.left));
    return layer.pixels[start..][0..width];
}

/// The color between the centers of four pixels, whose own positions are whole
/// numbers here. Outside of the layer it is that of the edge.
pub fn at(layer: *const Layer, x: f64, y: f64) Pixel {
    const box = layer.box;
    const left = @floor(x);
    const top = @floor(y);
    const across: f32 = @floatCast(x - left);
    const down: f32 = @floatCast(y - top);
    var rows: [2]@Vector(4, f32) = undefined;
    for (&rows, 0..) |*out, i| {
        const below: i32 = @intCast(i);
        const py = math.clamp(Rect.bounded(top) + below, box.top, box.bottom - 1);
        var pair: [2]@Vector(4, f32) = undefined;
        for (&pair, 0..) |*color, k| {
            const after: i32 = @intCast(k);
            const px = math.clamp(Rect.bounded(left) + after, box.left, box.right - 1);
            color.* = @floatFromInt(@as(@Vector(4, u8), layer.row(py, px, 1)[0]));
        }
        out.* = pair[0] + (pair[1] - pair[0]) * @as(@Vector(4, f32), @splat(across));
    }
    const color = rows[0] + (rows[1] - rows[0]) * @as(@Vector(4, f32), @splat(down));
    return @as(@Vector(4, u8), @intFromFloat(@round(color)));
}

/// How much shows of each pixel in a box, from 0 to 255.
pub const Mask = struct {
    box: Rect,
    levels: []u8,

    /// Shows nothing.
    pub fn init(gpa: Allocator, box: Rect) !Mask {
        const levels = try gpa.alloc(u8, box.area());
        @memset(levels, 0);
        return .{ .box = box, .levels = levels };
    }

    pub fn deinit(mask: *Mask, gpa: Allocator) void {
        gpa.free(mask.levels);
        mask.* = undefined;
    }

    pub fn row(mask: *const Mask, y: i32, left: i32, width: usize) []u8 {
        const start = @as(usize, @intCast(y - mask.box.top)) * mask.box.width() +
            @as(usize, @intCast(left - mask.box.left));
        return mask.levels[start..][0..width];
    }

    /// Show only what the other mask, of a box at least as large, shows too.
    pub fn intersect(mask: *Mask, other: *const Mask) void {
        const width = mask.box.width();
        var y = mask.box.top;
        while (y < mask.box.bottom) : (y += 1)
            scale(mask.row(y, mask.box.left, width), other.row(y, mask.box.left, width));
    }

    /// Show what the other mask, of a box no larger, shows as well.
    pub fn unite(mask: *Mask, other: *const Mask) void {
        const width = other.box.width();
        var y = other.box.top;
        while (y < other.box.bottom) : (y += 1)
            uniteRow(mask.row(y, other.box.left, width), other.row(y, other.box.left, width));
    }

    pub fn uniteRow(levels: []u8, others: []const u8) void {
        for (levels, others) |*a, b| a.* = 255 - times(255 - a.*, 255 - b);
    }

    /// Whether every pixel shows or does not, with nothing between.
    pub fn isCrisp(mask: *const Mask) bool {
        for (mask.levels) |level| if (level != 0 and level != 255) return false;
        return true;
    }
};

pub fn scale(levels: []u8, others: []const u8) void {
    for (levels, others) |*a, b| a.* = times(a.*, b);
}

pub fn times(a: u8, b: u8) u8 {
    return @intCast(byByte(@as(u16, a) * b + 127));
}

/// Divide numbers below 65,535 by 255, rounded down, or a vector of them.
inline fn byByte(n: anytype) @TypeOf(n) {
    const T = @TypeOf(n);
    const one: T = if (T == u16) 1 else @splat(1);
    const eight: T = if (T == u16) 8 else @splat(8);
    return (n + one + (n >> @intCast(eight))) >> @intCast(eight);
}

/// Only for numbers from zero. The rounding of the language calls a function on
/// processors without an instruction for it.
inline fn rounded(comptime T: type, x: anytype) T {
    return @trunc(x + @as(@TypeOf(x), if (@TypeOf(x) == f32) 0.5 else @splat(0.5)));
}

/// Levels of sRGB in linear light, from 0 to 1.
const linear: [256]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*light, i| light.* = Shader.toLinear(@as(f32, @floatFromInt(i)) / 255);
    break :blk table;
};

/// How much a mask with this pixel shows.
pub fn brightness(pixel: Pixel, comptime kind: Tree.Mask.Kind) u8 {
    if (kind == .alpha or pixel[3] == 0) return pixel[3];
    var color: Shader.Color = @floatFromInt(@as(@Vector(4, u8), pixel));
    if (kind == .linear_luminance) inline for (0..3) |i| {
        const own = (@as(u32, pixel[i]) * 255 + pixel[3] / 2) / pixel[3];
        color[i] = linear[own] * color[3];
    };
    const weights: Shader.Color = .{ 0.0722, 0.7152, 0.2126, 0 };
    return rounded(u8, @min(255, @reduce(.Add, color * weights)));
}

/// How many pixels to blend at a time. What is left of a row goes one by one.
const lanes = 8;

/// Blends `n` pixels at a time, and rounds each channel once.
fn Block(comptime n: usize) type {
    return struct {
        const Levels = @Vector(n, u8);
        /// The channels of the pixels.
        const Bytes = @Vector(4 * n, u8);
        const Sums = @Vector(4 * n, u16);
        const Floats = @Vector(4 * n, f32);

        const pixel_of: [4 * n]i32 = indices(0);
        const alpha_of: [4 * n]i32 = indices(3);

        /// For each channel its pixel, or one channel of that.
        fn indices(comptime channel: usize) [4 * n]i32 {
            var result: [4 * n]i32 = undefined;
            for (&result, 0..) |*out, i| out.* = if (channel == 0) i / 4 else i / 4 * 4 + channel;
            return result;
        }

        inline fn spread(levels: Levels) Sums {
            return @as(Bytes, @shuffle(u8, levels, undefined, pixel_of));
        }

        inline fn scaled(levels: Levels, opacity: f32) Levels {
            if (opacity == 1) return levels;
            const Each = @Vector(n, f32);
            return rounded(Levels, @as(Each, @floatFromInt(levels)) * @as(Each, @splat(opacity)));
        }

        /// Put opaque colors over pixels as far as the levels say.
        inline fn over(pixels: *[n]Pixel, colors: [n]Pixel, levels: Levels) void {
            const part = spread(levels);
            const above: Sums = @as(Bytes, @bitCast(colors));
            const below: Sums = @as(Bytes, @bitCast(pixels.*));
            const rest = @as(Sums, @splat(255)) - part;
            const sum = above * part + below * rest + @as(Sums, @splat(127));
            pixels.* = @bitCast(@as(Bytes, @intCast(byByte(sum))));
        }

        inline fn blend(pixels: *[n]Pixel, levels: Levels, color: Pixel, alpha: f32) void {
            if (@reduce(.And, levels == @as(Levels, @splat(0)))) return;
            // Most of a large shape.
            if (alpha == 1 and @reduce(.And, levels == @as(Levels, @splat(255)))) {
                pixels.* = @splat(color);
            } else over(pixels, @splat(color), scaled(levels, alpha));
        }

        inline fn blendEach(
            pixels: *[n]Pixel,
            levels: [n]u8,
            colors: *const [n]Shader.Color,
            opacity: f32,
        ) void {
            var part: [n]u8 = undefined;
            var own: [n]Pixel = undefined;
            for (&part, &own, levels, colors) |*level, *bytes, shown, color| {
                level.* = rounded(u8, @as(f32, @floatFromInt(shown)) * color[3] * opacity);
                bytes.* = rounded(@Vector(4, u8), color * @as(Shader.Color, @splat(255)));
                bytes[3] = 255;
            }
            over(pixels, own, part);
        }

        /// Put premultiplied colors over pixels.
        inline fn cover(pixels: *[n]Pixel, others: [n]Pixel) void {
            const above: Bytes = @bitCast(others);
            const rest: Sums = ~@as(Bytes, @shuffle(u8, above, undefined, alpha_of));
            const below: Sums = @as(Bytes, @bitCast(pixels.*));
            const seen = byByte(below * rest + @as(Sums, @splat(127)));
            // A premultiplied color is at most its alpha, so this never wraps. A checked add of
            // bytes panics for no reason on aarch64 in Zig 0.17.1.
            pixels.* = @bitCast(above +% @as(Bytes, @intCast(seen)));
        }

        /// The same as far as the levels say.
        inline fn mix(pixels: *[n]Pixel, others: [n]Pixel, levels: Levels) void {
            if (@reduce(.And, levels == @as(Levels, @splat(0)))) return;
            const one = 255 * 255;
            const above = @as(Sums, @as(Bytes, @bitCast(others))) * spread(levels);
            const alphas = @shuffle(u16, above, undefined, alpha_of);
            const rest = @as(Sums, @splat(one)) - alphas;
            const below: Bytes = @bitCast(pixels.*);
            // All of these are whole numbers that a float can hold.
            const sum = @as(Floats, @floatFromInt(above)) * @as(Floats, @splat(255)) +
                @as(Floats, @floatFromInt(below)) * @as(Floats, @floatFromInt(rest));
            const unit: Floats = @splat(1.0 / @as(comptime_float, one));
            pixels.* = @bitCast(rounded(Bytes, sum * unit));
        }
    };
}

/// Put a color over pixels where the mask shows it.
pub fn blend(pixels: []Pixel, levels: []const u8, color: value.Color, opacity: f32) void {
    const alpha = @as(f32, @floatFromInt(color.a)) * opacity / 255;
    const own: Pixel = .{ color.b, color.g, color.r, 255 };
    var i: usize = 0;
    inline for (.{ lanes, 1 }) |n| while (i + n <= pixels.len) : (i += n)
        Block(n).blend(pixels[i..][0..n], levels[i..][0..n].*, own, alpha);
}

/// The same with a color for each pixel.
pub fn blendEach(
    pixels: []Pixel,
    levels: []const u8,
    colors: []const Shader.Color,
    opacity: f32,
) void {
    var i: usize = 0;
    inline for (.{ lanes, 1 }) |n| while (i + n <= pixels.len) : (i += n)
        Block(n).blendEach(pixels[i..][0..n], levels[i..][0..n].*, colors[i..][0..n], opacity);
}

/// Put pixels of another layer over these where the mask shows them, or everywhere.
pub fn composite(pixels: []Pixel, others: []const Pixel, levels: ?[]const u8, opacity: f32) void {
    const is_whole = levels == null and opacity == 1;
    var i: usize = 0;
    inline for (.{ lanes, 1 }) |n| while (i + n <= pixels.len) : (i += n) {
        const block = Block(n);
        const below = pixels[i..][0..n];
        const above = others[i..][0..n].*;
        if (is_whole) {
            block.cover(below, above);
            continue;
        }
        const shown: [n]u8 = if (levels) |l| l[i..][0..n].* else @splat(255);
        block.mix(below, above, block.scaled(shown, opacity));
    };
}

test "a group over a color rounds once and never above its alpha" {
    var pixels = [_]Pixel{ .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 255 }, .{ 9, 9, 9, 9 } };
    const others = [_]Pixel{ .{ 10, 20, 30, 40 }, .{ 0, 0, 255, 255 }, .{ 0, 0, 0, 0 } };
    composite(&pixels, &others, null, 1);
    try testing.expectEqual(others[0], pixels[0]);
    try testing.expectEqual(others[1], pixels[1]);
    try testing.expectEqual([4]u8{ 9, 9, 9, 9 }, pixels[2]);
    pixels[1] = @splat(255);
    composite(pixels[1..2], others[1..2], &.{128}, 0.5);
    try testing.expectEqual([4]u8{ 191, 191, 255, 255 }, pixels[1]);
}

test "blending rounds each channel to the nearest level, however many pixels there are" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..3000) |i| {
        // Around the number of pixels that blend at a time.
        const count = 1 + i % 19;
        const opacity: f32 = if (i % 3 == 0) 1 else random.float(f32);
        var pixels: [19]Pixel = undefined;
        var others: [19]Pixel = undefined;
        var levels: [19]u8 = undefined;
        var colors: [19]Shader.Color = undefined;
        for (&pixels, &others, &levels, &colors) |*pixel, *other, *level, *color| {
            inline for (.{ pixel, other }) |p| {
                p[3] = random.int(u8);
                for (p[0..3]) |*c| c.* = random.uintAtMost(u8, p[3]);
            }
            const extreme = random.uintLessThan(u8, 4);
            level.* = if (extreme == 0) 0 else if (extreme == 1) 255 else random.int(u8);
            color.* = .{ random.float(f32), random.float(f32), random.float(f32), 1 };
        }
        const flat: value.Color = .{ .r = 200, .g = 9, .b = 77, .a = if (i % 2 == 0) 255 else 80 };
        const before = pixels;
        blend(pixels[0..count], levels[0..count], flat, opacity);
        for (before, pixels, levels, 0..) |old, new, level, at_x| {
            const alpha = @as(f32, @floatFromInt(flat.a)) * opacity / 255;
            const part = @round(@as(f32, @floatFromInt(level)) * alpha);
            const own: Pixel = .{ flat.b, flat.g, flat.r, 255 };
            try expectMix(if (at_x < count) part / 255 else 0, own, old, new);
        }

        pixels = before;
        blendEach(pixels[0..count], levels[0..count], colors[0..count], opacity);
        for (before, pixels, levels, colors, 0..) |old, new, level, color, at_x| {
            const part = @round(@as(f32, @floatFromInt(level)) * opacity);
            var own: Pixel = undefined;
            for (&own, @as([4]f32, color)) |*c, k| c.* = @intFromFloat(@round(255 * k));
            try expectMix(if (at_x < count) part / 255 else 0, own, old, new);
        }

        pixels = before;
        composite(pixels[0..count], others[0..count], null, 1);
        for (before, others, pixels, 0..) |old, other, new, at_x| for (old, other, new) |a, b, c| {
            const rest = 1 - @as(f64, @floatFromInt(other[3])) / 255;
            const expected = @as(f64, @floatFromInt(a)) * rest + @as(f64, @floatFromInt(b));
            const wanted = if (at_x < count) expected else @as(f64, @floatFromInt(a));
            try testing.expectApproxEqAbs(wanted, @as(f64, @floatFromInt(c)), 0.501);
        };

        pixels = before;
        composite(pixels[0..count], others[0..count], levels[0..count], opacity);
        for (before, others, pixels, levels, 0..) |old, other, new, level, at_x| {
            var part = @round(@as(f32, @floatFromInt(level)) * opacity) / 255.0;
            if (at_x >= count) part = 0;
            const rest = 1 - @as(f64, part) * @as(f64, @floatFromInt(other[3])) / 255;
            for (old, other, new) |a, b, c| {
                const under = @as(f64, @floatFromInt(a)) * rest;
                const wanted = under + @as(f64, @floatFromInt(b)) * part;
                try testing.expectApproxEqAbs(wanted, @as(f64, @floatFromInt(c)), 0.501);
            }
        }
    }
}

fn expectMix(part: f64, above: Pixel, below: Pixel, actual: Pixel) !void {
    for (above, below, actual) |a, b, c| {
        const mixed = @as(f64, @floatFromInt(a)) * part + @as(f64, @floatFromInt(b)) * (1 - part);
        try testing.expectApproxEqAbs(mixed, @as(f64, @floatFromInt(c)), 0.501);
    }
}

test "boxes round outwards, and those beyond all numbers stay finite" {
    const box: Box = .{ .left = -0.5, .top = 1, .right = 1.5, .bottom = math.inf(f64) };
    const rect = Rect.around(box).?;
    try testing.expectEqual(-1, rect.left);
    try testing.expectEqual(1, rect.top);
    try testing.expectEqual(2, rect.right);
    try testing.expect(rect.bottom > 1 << 28);
    try testing.expectEqual(null, Rect.around(.{ .left = 1, .top = 0, .right = 1, .bottom = 5 }));
}
