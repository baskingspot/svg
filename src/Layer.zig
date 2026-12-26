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
const Wide = @Vector(4, u32);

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
        while (y < other.box.bottom) : (y += 1) {
            const from = other.row(y, other.box.left, width);
            for (mask.row(y, other.box.left, width), from) |*a, b|
                a.* = 255 - times(255 - a.*, 255 - b);
        }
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
    return @intCast((@as(u32, a) * b + 127) / 255);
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
    return @intFromFloat(@min(255, @round(@reduce(.Add, color * weights))));
}

/// Put a color over pixels where the mask shows it.
pub fn blend(pixels: []Pixel, levels: []const u8, color: value.Color, opacity: f32) void {
    const source: Wide = .{ color.b, color.g, color.r, 255 };
    const alpha = @as(f32, @floatFromInt(color.a)) * opacity / 255;
    for (pixels, levels) |*pixel, level| {
        if (level == 0) continue;
        const a: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(level)) * alpha));
        over(pixel, source, a);
    }
}

/// The same with a color for each pixel.
pub fn blendEach(
    pixels: []Pixel,
    levels: []const u8,
    colors: []const Shader.Color,
    opacity: f32,
) void {
    for (pixels, levels, colors) |*pixel, level, color| {
        if (level == 0) continue;
        const a: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(level)) * color[3] * opacity));
        var source: Wide = @intFromFloat(@round(color * @as(Shader.Color, @splat(255))));
        source[3] = 255;
        over(pixel, source, a);
    }
}

inline fn over(pixel: *Pixel, source: Wide, a: u32) void {
    const below: Wide = @as(@Vector(4, u8), pixel.*);
    const sum = source * splat(a) + below * splat(255 - a) + splat(127);
    pixel.* = @as(@Vector(4, u8), @intCast(sum / splat(255)));
}

/// Put pixels of another layer over these where the mask shows them, or everywhere.
pub fn composite(pixels: []Pixel, others: []const Pixel, levels: ?[]const u8, opacity: f32) void {
    for (pixels, others, 0..) |*pixel, other, i| {
        if (other[3] == 0) continue;
        const level: f32 = if (levels) |l| @floatFromInt(l[i]) else 255;
        const a: u32 = @intFromFloat(@round(level * opacity));
        const source: Wide = @as(@Vector(4, u8), other);
        const below: Wide = @as(@Vector(4, u8), pixel.*);
        const one = 255 * 255;
        const sum = source * splat(a * 255) + below * splat(one - source[3] * a) + splat(one / 2);
        pixel.* = @as(@Vector(4, u8), @intCast(sum / splat(one)));
    }
}

inline fn splat(n: u32) Wide {
    return @splat(n);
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

test "boxes round outwards, and those beyond all numbers stay finite" {
    const box: Box = .{ .left = -0.5, .top = 1, .right = 1.5, .bottom = math.inf(f64) };
    const rect = Rect.around(box).?;
    try testing.expectEqual(-1, rect.left);
    try testing.expectEqual(1, rect.top);
    try testing.expectEqual(2, rect.right);
    try testing.expect(rect.bottom > 1 << 28);
    try testing.expectEqual(null, Rect.around(.{ .left = 1, .top = 0, .right = 1, .bottom = 5 }));
}
