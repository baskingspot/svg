//! The colors of a pattern, taken from the pixels of one tile. The tile has a
//! whole number of pixels per side, so that its edges meet, and about as many
//! as it covers on the canvas.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Layer = @import("Layer.zig");
const Rect = Layer.Rect;
const Shader = @import("Shader.zig");
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");

const Tile = @This();

plan: Plan,
/// Of the size that the plan asks for.
layer: Layer,

/// Most pixels per side that a tile needs. The rasterizer has a limit, and
/// rounding and neighbors add a few to these.
const side_max = 2000;

/// What rounding may change.
const tiny = 1e-6;

/// What to draw of a tile, in its own pixels.
pub const Plan = struct {
    /// All of the tile, or the part that shows where that is smaller.
    box: Rect,
    /// From pixels of the canvas to those of the box.
    inverse: Transform,
    /// From units of the tile to those of the box.
    transform: Transform,
    /// The size of the tile in pixels, and where the box starts in it.
    size: [2]f64,
    start: [2]f64,
    /// Whether the box has the whole width or height, and repeats.
    is_whole: [2]bool,
    /// Whether pixels of the box are those of the canvas somewhere else. As in
    /// resvg, the nearest one then keeps edges sharp.
    is_plain: bool,

    /// Pass the transform from the path to the canvas and the pixels that need
    /// colors. Null if the pattern draws nothing.
    pub fn init(pattern: *const Tree.Pattern, transform: Transform, shown: Rect) ?Plan {
        const own = transform.multiply(pattern.transform);
        const inverse = own.invert() orelse return null;
        const corners: Tree.Box = .{
            .left = @floatFromInt(shown.left),
            .top = @floatFromInt(shown.top),
            .right = @floatFromInt(shown.right),
            .bottom = @floatFromInt(shown.bottom),
        };
        const area = corners.map(inverse);
        const units: [2]f64 = .{ pattern.width, pattern.height };
        const from: [2]f64 = .{ area.left, area.top };
        const to: [2]f64 = .{ area.right, area.bottom };
        const lengths: [2]f64 = .{ math.hypot(own.a, own.b), math.hypot(own.c, own.d) };
        var plan: Plan = undefined;
        var scale: [2]f64 = undefined;
        var offset: [2]f64 = undefined;
        var sides: [2]i32 = undefined;
        for (0..2) |i| {
            const needed = @min(units[i], to[i] - from[i]);
            const size = @round(units[i] * @min(lengths[i], side_max / needed));
            // As in resvg, one of less than half a pixel does not show.
            if (!(size >= 1 and size < math.inf(f64))) return null;
            scale[i] = size / units[i];
            // The filter reaches two pixels around the area.
            const first = @floor(from[i] * scale[i]) - 2;
            const last = @ceil(to[i] * scale[i]) + 2;
            // Far enough away, all of it is at the same number.
            if (!(last > first and last < math.inf(f64))) return null;
            plan.is_whole[i] = last - first >= size;
            plan.size[i] = size;
            plan.start[i] = if (plan.is_whole[i]) 0 else @mod(first, size);
            offset[i] = if (plan.is_whole[i]) 0 else -first;
            sides[i] = @intFromFloat(if (plan.is_whole[i]) size else last - first);
        }
        plan.box = .{ .left = 0, .top = 0, .right = sides[0], .bottom = sides[1] };
        plan.inverse = (Transform{ .a = scale[0], .d = scale[1], .e = offset[0], .f = offset[1] })
            .multiply(inverse);
        plan.transform = .{ .a = scale[0], .d = scale[1] };
        const m = &plan.inverse;
        // In resvg, turning one way and back leaves an error that makes it mix.
        const is_turned = transform.b != 0 or transform.c != 0;
        plan.is_plain = !is_turned and @abs(m.a - 1) < tiny and @abs(m.d - 1) < tiny and
            m.b == 0 and m.c == 0;
        return plan;
    }

    /// The part of the box in the tile where it starts, or in the next ones.
    /// Null if it does not reach that far.
    pub fn cell(plan: *const Plan, right: usize, down: usize) ?struct {
        box: Rect,
        transform: Transform,
    } {
        const x = @as(f64, @floatFromInt(right)) * plan.size[0] - plan.start[0];
        const y = @as(f64, @floatFromInt(down)) * plan.size[1] - plan.start[1];
        const all: Tree.Box = .{
            .left = x,
            .top = y,
            .right = x + plan.size[0],
            .bottom = y + plan.size[1],
        };
        var transform = plan.transform;
        transform.e = x;
        transform.f = y;
        return .{
            .box = plan.box.meet(Rect.around(all) orelse return null) orelse return null,
            .transform = transform,
        };
    }
};

pub fn deinit(self: *Tile, gpa: Allocator) void {
    self.layer.deinit(gpa);
    self.* = undefined;
}

/// How many pixels of one color take as long as one of the tile.
pub fn cost(self: *const Tile) usize {
    return if (self.plan.is_plain) 4 else 16;
}

/// The colors at the centers of pixels from (x, y) to the right.
pub fn row(self: *const Tile, x: i32, y: i32, colors: []Shader.Color) void {
    const m = &self.plan.inverse;
    const cy = @as(f64, @floatFromInt(y)) + 0.5;
    for (colors, 0..) |*color, i| {
        const cx = @as(f64, @floatFromInt(x)) + @as(f64, @floatFromInt(i)) + 0.5;
        const across = m.a * cx + m.c * cy + m.e;
        const down = m.b * cx + m.d * cy + m.f;
        var sum: Shader.Color = @splat(0);
        if (self.plan.is_plain) {
            sum = self.at(self.wrap(0, @floor(across + tiny)), self.wrap(1, @floor(down + tiny)));
        } else {
            const left = self.near(0, across);
            const top = self.near(1, down);
            for (top.pixels, top.weights) |py, wy| {
                var line: Shader.Color = @splat(0);
                for (left.pixels, left.weights) |px, wx|
                    line += self.at(px, py) * @as(Shader.Color, @splat(wx));
                sum += line * @as(Shader.Color, @splat(wy));
            }
        }
        // The filter overshoots a little next to edges.
        const alpha = math.clamp(sum[3], 0, 255);
        const all: Shader.Color = @splat(@max(alpha, 1.0 / 255.0));
        color.* = math.clamp(sum / all, @as(Shader.Color, @splat(0)), @as(Shader.Color, @splat(1)));
        color.*[3] = alpha / 255;
    }
}

const Near = struct { pixels: [4]usize, weights: [4]f32 };

/// The pixels around a position and how much of each it shows.
fn near(self: *const Tile, axis: usize, position: f64) Near {
    const low = @floor(position - 0.5);
    const t: f32 = @floatCast(position - 0.5 - low);
    var result: Near = undefined;
    result.weights = .{ outer(1 - t), inner(1 - t), inner(t), outer(t) };
    const last = self.side(axis) - 1;
    var pixel = self.wrap(axis, low - 1);
    for (&result.pixels) |*p| {
        p.* = pixel;
        pixel = if (pixel < last) pixel + 1 else if (self.plan.is_whole[axis]) 0 else last;
    }
    return result;
}

/// The index of a pixel along an axis of the box, which may repeat.
fn wrap(self: *const Tile, axis: usize, position: f64) usize {
    const size: f64 = @floatFromInt(self.side(axis));
    // The same as @mod, but fast.
    const own = if (self.plan.is_whole[axis])
        position - size * @floor(position / size)
    else
        position;
    // Rounding must not leave the box.
    return @intFromFloat(@max(0, @min(size - 1, own)));
}

fn side(self: *const Tile, axis: usize) usize {
    return if (axis == 0) self.layer.box.width() else self.layer.box.height();
}

fn at(self: *const Tile, x: usize, y: usize) Shader.Color {
    const pixel: @Vector(4, u8) = self.layer.pixels[y * self.layer.box.width() + x];
    return @floatFromInt(pixel);
}

// The filter of Mitchell and Netravali with B and C of a third, as resvg uses,
// for a pixel next to the position and for the one behind it.

fn inner(t: f32) f32 {
    return (((-21 * t + 27) * t + 9) * t + 1) / 18;
}

fn outer(t: f32) f32 {
    return (7 * t - 6) * t * t / 18;
}
