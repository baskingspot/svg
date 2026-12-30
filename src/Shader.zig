//! Colors that differ from pixel to pixel. Gradients are the only ones so far.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Transform = @import("Transform.zig");

const Shader = @This();

/// Blue, green, red and alpha from 0 to 1, not premultiplied.
pub const Color = @Vector(4, f32);

/// From pixels to the units of kind.
inverse: Transform,
kind: Kind,
spread: Gradient.Spread,
stops: []const Gradient.Stop,

/// Where a point is between the first stop and the last.
const Kind = union(enum) {
    /// The same color everywhere.
    solid: Color,
    /// Along x.
    linear,
    /// The distance from the origin.
    radial,
    /// The first color within the unit circle and the last one outside.
    ring,
    /// Between a circle around the origin and another one.
    circles: struct { radius: f64, center: [2]f64, growth: f64 },
};

// ast-grep-ignore: public-struct-field-default -- SVG gradient schema: initial values
pub const Gradient = struct {
    line: union(enum) {
        linear: struct { from: [2]f64, to: [2]f64 },
        /// From one circle to another.
        radial: struct { from: [2]f64, from_radius: f64, to: [2]f64, to_radius: f64 },
    },
    spread: Spread = .pad,
    /// From the units of the line to those of the path.
    transform: Transform = .{},
    /// At least two, in order.
    stops: []const Stop,

    pub const Spread = enum { pad, reflect, repeat };
    pub const Stop = struct { offset: f32, color: Color };
};

/// Lengths below it count as zero, as in resvg.
const tiny = 1.0 / 32768.0;

/// Pass the transform from the units of the path to pixels. Null if the gradient draws nothing.
pub fn init(gradient: *const Gradient, transform: Transform) ?Shader {
    var self: Shader = .{
        .inverse = .{},
        .kind = undefined,
        .spread = gradient.spread,
        .stops = gradient.stops,
    };
    var own: Transform = undefined;
    switch (gradient.line) {
        .linear => |line| {
            const dx = line.to[0] - line.from[0];
            const dy = line.to[1] - line.from[1];
            if (!(math.hypot(dx, dy) > tiny)) {
                self.kind = .{ .solid = if (gradient.spread == .pad)
                    self.stops[self.stops.len - 1].color
                else
                    average(self.stops) };
                return self;
            }
            own = .{ .a = dx, .b = dy, .c = -dy, .d = dx, .e = line.from[0], .f = line.from[1] };
            self.kind = .linear;
        },
        .radial => |line| {
            const center: [2]f64 = .{ line.to[0] - line.from[0], line.to[1] - line.from[1] };
            const growth = line.to_radius - line.from_radius;
            own = .{ .e = line.from[0], .f = line.from[1] };
            if (math.hypot(center[0], center[1]) > tiny) {
                self.kind = .{ .circles = .{
                    .radius = line.from_radius,
                    .center = center,
                    .growth = growth,
                } };
            } else if (@abs(growth) > tiny) {
                self.kind = if (line.from_radius <= tiny) .radial else .{ .circles = .{
                    .radius = line.from_radius,
                    .center = .{ 0, 0 },
                    .growth = growth,
                } };
            } else if (gradient.spread == .pad and line.to_radius > tiny) {
                self.kind = .ring;
            } else return null;
            if (self.kind != .circles) {
                own.a = line.to_radius;
                own.d = line.to_radius;
            }
        },
    }
    self.inverse = transform.multiply(gradient.transform).multiply(own).invert() orelse return null;
    return self;
}

/// The colors at the centers of pixels from (x, y) to the right.
pub fn row(self: *const Shader, x: i32, y: i32, colors: []Color) void {
    if (self.kind == .solid) return @memset(colors, self.kind.solid);
    const m = &self.inverse;
    const cy = @as(f64, @floatFromInt(y)) + 0.5;
    var next: usize = 0;
    for (colors, 0..) |*color, i| {
        const cx = @as(f64, @floatFromInt(x)) + @as(f64, @floatFromInt(i)) + 0.5;
        const px = m.a * cx + m.c * cy + m.e;
        const py = m.b * cx + m.d * cy + m.f;
        const position = switch (self.kind) {
            .solid => unreachable,
            .linear => px,
            .radial => @sqrt(px * px + py * py),
            .ring => if (math.hypot(px, py) < 1) -math.inf(f64) else math.inf(f64),
            .circles => |c| between(px, py, c.radius, c.center, c.growth) orelse {
                color.* = @splat(0);
                continue;
            },
        };
        const t: f32 = @floatCast(switch (self.spread) {
            .pad => position,
            .repeat => position - @floor(position),
            .reflect => @abs(position - 2 * @round(position / 2)),
        });
        // Neighbors usually lie between the same stops. Two stops at 0 differ
        // before and after it, so do not clamp.
        if ((next < self.stops.len and self.stops[next].offset <= t) or
            (next > 0 and !(self.stops[next - 1].offset <= t)))
            next = std.sort.partitionPoint(Gradient.Stop, self.stops, t, isBefore);
        color.* = if (next == 0)
            self.stops[0].color
        else if (next == self.stops.len)
            self.stops[next - 1].color
        else blk: {
            const low = &self.stops[next - 1];
            const high = &self.stops[next];
            const part: Color = @splat((t - low.offset) / (high.offset - low.offset));
            break :blk low.color + (high.color - low.color) * part;
        };
    }
}

fn isBefore(t: f32, stop: Gradient.Stop) bool {
    return stop.offset <= t;
}

// The last circle through a point, where circles move and grow evenly:
// |p - t c| = r + t g. Null where there is none with a radius.
fn between(px: f64, py: f64, r: f64, c: [2]f64, g: f64) ?f64 {
    const a = c[0] * c[0] + c[1] * c[1] - g * g;
    const b = px * c[0] + py * c[1] + r * g;
    const d = px * px + py * py - r * r;
    if (@abs(a) <= 1e-9 * (c[0] * c[0] + c[1] * c[1] + g * g)) {
        const t = d / (2 * b);
        return if (r + t * g >= 0) t else null;
    }
    const root = @sqrt(b * b - a * d);
    // NaN fails both comparisons.
    const high = (b + math.copysign(root, a)) / a;
    if (r + high * g >= 0) return high;
    const low = (b - math.copysign(root, a)) / a;
    return if (r + low * g >= 0) low else null;
}

fn average(stops: []const Gradient.Stop) Color {
    var sum: Color = @splat(0);
    var from: Gradient.Stop = .{ .offset = 0, .color = stops[0].color };
    for (stops) |stop| {
        sum += (from.color + stop.color) * @as(Color, @splat((stop.offset - from.offset) / 2));
        from = stop;
    }
    return sum + from.color * @as(Color, @splat(1 - from.offset));
}

/// Stops that mix in sRGB as the given ones do in linear light, to half of a level.
pub fn linearStops(arena: Allocator, stops: []const Gradient.Stop) ![]const Gradient.Stop {
    var result: std.ArrayList(Gradient.Stop) = .empty;
    for (stops[0 .. stops.len - 1], stops[1..]) |a, b| {
        try result.append(arena, a);
        if (a.offset < b.offset)
            try split(arena, &result, .{ a, b }, .{ mapped(a.color, toLinear), mapped(
                b.color,
                toLinear,
            ) }, 0);
    }
    try result.append(arena, stops[stops.len - 1]);
    return result.items;
}

fn split(
    arena: Allocator,
    result: *std.ArrayList(Gradient.Stop),
    ends: [2]Gradient.Stop,
    linear: [2]Color,
    depth: usize,
) !void {
    const half: Color = @splat(0.5);
    const middle = (linear[0] + linear[1]) * half;
    const exact = mapped(middle, fromLinear);
    const close = @abs(exact - (ends[0].color + ends[1].color) * half);
    if (depth == 8 or @reduce(.Max, close) <= 0.5 / 255.0) return;
    const stop: Gradient.Stop = .{
        .offset = (ends[0].offset + ends[1].offset) / 2,
        .color = exact,
    };
    try split(arena, result, .{ ends[0], stop }, .{ linear[0], middle }, depth + 1);
    try result.append(arena, stop);
    try split(arena, result, .{ stop, ends[1] }, .{ middle, linear[1] }, depth + 1);
}

fn mapped(color: Color, comptime curve: fn (f32) f32) Color {
    return .{ curve(color[0]), curve(color[1]), curve(color[2]), color[3] };
}

pub fn toLinear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn fromLinear(v: f32) f32 {
    return if (v <= 0.0031308) v * 12.92 else 1.055 * math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

const gray = [_]Gradient.Stop{
    .{ .offset = 0, .color = .{ 0, 0, 0, 1 } },
    .{ .offset = 1, .color = .{ 1, 1, 1, 1 } },
};

test "between circles, the last one with a radius counts" {
    // From a point at the left edge of the circle, as fx and fy allow.
    try testing.expectApproxEqAbs(1, between(2, 0, 0, .{ 1, 0 }, 1).?, 1e-9);
    try testing.expectApproxEqAbs(0.5, between(1, 0, 0, .{ 1, 0 }, 1).?, 1e-9);
    // A cone that opens to the right leaves the left side out.
    try testing.expectEqual(null, between(-1, 0, 0, .{ 2, 0 }, 1));
    // At x = 3 it has two circles: 2t + t = 3 and 2t - t = 3.
    try testing.expectApproxEqAbs(3, between(3, 0, 0, .{ 2, 0 }, 1).?, 1e-9);
    // A strip of equal circles.
    try testing.expectApproxEqAbs(2.5, between(4, 0, 1, .{ 2, 0 }, 0).?, 1e-9);
    try testing.expectEqual(null, between(4, 2, 1, .{ 2, 0 }, 0));
}

test "linear light is brighter halfway, and the ends stay" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = try linearStops(arena.allocator(), &gray);
    const gradient: Gradient = .{
        .line = .{ .linear = .{ .from = .{ 0, 0 }, .to = .{ 1, 0 } } },
        .stops = stops,
    };
    const shader = Shader.init(&gradient, .{ .a = 5, .d = 5 }).?;
    var colors: [5]Color = undefined;
    shader.row(0, 0, &colors);
    // 1.055 * 0.5^(1 / 2.4) - 0.055
    try testing.expectApproxEqAbs(0.7354, colors[2][0], 0.003);
    shader.row(-9, 0, colors[0..1]);
    try testing.expectEqual(0, colors[0][0]);
}

test "a line without length shows the last color, or the average one if it repeats" {
    var gradient: Gradient = .{
        .line = .{ .linear = .{ .from = .{ 1, 1 }, .to = .{ 1, 1 } } },
        .stops = &.{ .{ .offset = 0.5, .color = gray[0].color }, gray[1] },
    };
    var colors: [1]Color = undefined;
    Shader.init(&gradient, .{}).?.row(0, 0, &colors);
    try testing.expectEqual(1, colors[0][0]);
    gradient.spread = .repeat;
    Shader.init(&gradient, .{}).?.row(0, 0, &colors);
    try testing.expectEqual(0.25, colors[0][0]);
}
