//! A path that text follows, by the distance along it.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Command = @import("raster").Command;

const Transform = @import("Transform.zig");

const Track = @This();

pieces: []const Piece,
length: f64,

const Vec = @Vector(2, f64);

const Piece = struct {
    curve: [4]Vec,
    /// Along the path.
    start: f64,
    length: f64,
};

pub const Place = struct { x: f64, y: f64, angle: f64 };

pub fn init(arena: Allocator, commands: []const Command, t: Transform) Allocator.Error!Track {
    var pieces: std.ArrayList(Piece) = .empty;
    var length: f64 = 0;
    var start: Vec = @splat(0);
    var from: Vec = @splat(0);
    for (commands) |command| {
        const curve: [4]Vec = switch (command) {
            .move => |p| {
                from = map(t, p);
                start = from;
                continue;
            },
            .line => |p| straight(from, map(t, p)),
            .close => straight(from, start),
            .quad => |q| quad: {
                const middle = map(t, q.control);
                const to = map(t, q.to);
                const part = 2.0 / 3.0;
                break :quad .{ from, mix(from, middle, part), mix(to, middle, part), to };
            },
            .cubic => |c| .{ from, map(t, c.control1), map(t, c.control2), map(t, c.to) },
        };
        const own = lengthTo(curve, 1);
        if (own > 0 and math.isFinite(own)) {
            try pieces.append(arena, .{ .curve = curve, .start = length, .length = own });
            length += own;
        }
        from = curve[3];
    }
    return .{ .pieces = pieces.items, .length = length };
}

/// Null beyond either end. The place is off by at most the tolerance.
pub fn at(track: Track, distance: f64, tolerance: f64) ?Place {
    if (!(distance >= 0 and distance <= track.length) or track.pieces.len == 0) return null;
    var low: usize = 0;
    var high = track.pieces.len;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (track.pieces[middle].start <= distance) low = middle else high = middle;
    }
    const piece = track.pieces[low];
    const p = piece.curve;
    const s: Vec = @splat(find(piece, distance - piece.start, tolerance));
    const a = p[0] + (p[1] - p[0]) * s;
    const b = p[1] + (p[2] - p[1]) * s;
    const c = p[2] + (p[3] - p[2]) * s;
    const ab = a + (b - a) * s;
    const bc = b + (c - b) * s;
    const point = ab + (bc - ab) * s;
    // Controls on an end leave no direction there.
    const direction = if (norm(bc - ab) > 1e-6 * piece.length) bc - ab else p[3] - p[0];
    return .{ .x = point[0], .y = point[1], .angle = math.atan2(direction[1], direction[0]) };
}

/// Find the parameter of a curve at a distance with the ITP method by Oliveira
/// and Takahashi. resvg stops at the same tolerance, half a pixel, and
/// its steps are the same, so the letters are off by as much.
fn find(piece: Piece, distance: f64, tolerance: f64) f64 {
    if (distance <= 0) return 0;
    if (distance >= piece.length) return 1;
    // A bound on the steps for paths of any length.
    const epsilon = @max(tolerance / piece.length, 1e-9);
    var low: f64 = 0;
    var high: f64 = 1;
    var short = -distance;
    var long = piece.length - distance;
    // Bisection would need as many halvings. Allow one more.
    const halvings = @max(0, @ceil(@log2(1 / epsilon)) - 1);
    var slack = epsilon * @exp2(halvings + 1);
    while (high - low > 2 * epsilon) : (slack /= 2) {
        const width = high - low;
        const middle = (low + high) / 2;
        // Where a straight line between both ends would be zero, moved to the middle a bit.
        const guess = (long * low - short * high) / (long - short);
        const nudge = 0.2 * width * width;
        const side = math.copysign(@as(f64, 1), middle - guess);
        const near = if (nudge <= @abs(middle - guess)) guess + side * nudge else middle;
        const radius = slack - width / 2;
        const next = if (@abs(near - middle) <= radius) near else middle - side * radius;
        const off = lengthTo(piece.curve, next) - distance;
        if (off > 0) {
            high = next;
            long = off;
        } else if (off < 0) {
            low = next;
            short = off;
        } else return next;
    }
    return (low + high) / 2;
}

/// The length of a curve up to a parameter, by Gauss-Legendre quadrature.
fn lengthTo(p: [4]Vec, end: f64) f64 {
    const parts = 8;
    const nodes = [_][2]f64{
        .{ 0, 128.0 / 225.0 },
        .{ 0.5384693101056831, 0.47862867049936647 },
        .{ -0.5384693101056831, 0.47862867049936647 },
        .{ 0.9061798459386640, 0.23692688505618908 },
        .{ -0.9061798459386640, 0.23692688505618908 },
    };
    const a = p[1] - p[0];
    const b = p[2] - p[1];
    const c = p[3] - p[2];
    const half = end / parts / 2;
    var sum: f64 = 0;
    for (0..parts) |i| for (nodes) |node| {
        const t = half * (@as(f64, @floatFromInt(2 * i + 1)) + node[0]);
        const s = 1 - t;
        const speed = a * splat(s * s) + b * splat(2 * s * t) + c * splat(t * t);
        sum += norm(speed) * node[1];
    };
    return 3 * half * sum;
}

fn splat(n: f64) Vec {
    return @splat(n);
}

fn straight(from: Vec, to: Vec) [4]Vec {
    // As in resvg, which shows where the search ends.
    return .{ from, mix(from, to, 0.33), mix(from, to, 0.66), to };
}

fn map(t: Transform, p: anytype) Vec {
    const x: f64 = p.x;
    const y: f64 = p.y;
    return .{ t.a * x + t.c * y + t.e, t.b * x + t.d * y + t.f };
}

fn mix(a: Vec, b: Vec, part: f64) Vec {
    return a + (b - a) * @as(Vec, @splat(part));
}

fn norm(v: Vec) f64 {
    return @sqrt(@reduce(.Add, v * v));
}

test "a track goes along lines and curves, over gaps, and ends" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Half of a circle around (0, 0), then two sides of a triangle and the closing one.
    const h = 4.0 / 3.0 * (@sqrt(2.0) - 1) * 3;
    const track: Track = try .init(arena.allocator(), &.{
        .{ .move = .{ .x = -3, .y = 0 } },
        .{ .cubic = .{
            .control1 = .{ .x = -3, .y = -h },
            .control2 = .{ .x = -h, .y = -3 },
            .to = .{ .x = 0, .y = -3 },
        } },
        .{ .cubic = .{
            .control1 = .{ .x = h, .y = -3 },
            .control2 = .{ .x = 3, .y = -h },
            .to = .{ .x = 3, .y = 0 },
        } },
        .{ .move = .{ .x = 10, .y = 0 } },
        .{ .line = .{ .x = 13, .y = 0 } },
        .{ .line = .{ .x = 13, .y = 4 } },
        .close,
    }, .{ .e = 1 });
    const half = 3 * math.pi;
    try testing.expectApproxEqAbs(half + 12, track.length, 5e-3);
    for ([_]struct { f64, Place }{
        .{ 0, .{ .x = -2, .y = 0, .angle = -math.pi / 2.0 } },
        .{ half / 4.0, .{ .x = 1 - 4.5 / @sqrt(4.5), .y = -@sqrt(4.5), .angle = -math.pi / 4.0 } },
        .{ half / 2.0, .{ .x = 1, .y = -3, .angle = 0 } },
        .{ half + 1, .{ .x = 12, .y = 0, .angle = 0 } },
        .{ half + 5, .{ .x = 14, .y = 2, .angle = math.pi / 2.0 } },
        .{ half + 9.5, .{ .x = 12.5, .y = 2, .angle = math.atan2(@as(f64, -4), -3) } },
    }) |case| {
        const place = track.at(case[0], 1e-6).?;
        try testing.expectApproxEqAbs(case[1].x, place.x, 5e-3);
        try testing.expectApproxEqAbs(case[1].y, place.y, 5e-3);
        try testing.expectApproxEqAbs(case[1].angle, place.angle, 5e-3);
    }
    try testing.expectEqual(null, track.at(-0.01, 1));
    try testing.expectEqual(null, track.at(track.length + 0.01, 1));
}
