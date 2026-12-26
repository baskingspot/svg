//! Basic shapes as paths, and what one can measure on a path.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const raster = @import("raster");
const Command = raster.Command;
const Point = raster.Point;

const Box = @import("Tree.zig").Box;
const value = @import("value.zig");

const Vec = @Vector(2, f64);

/// Four quarters of an ellipse, clockwise from the right, where dashes start.
pub fn ellipse(arena: Allocator, x: f64, y: f64, rx: f64, ry: f64) ![]const Command {
    return arena.dupe(Command, &.{
        .{ .move = point(x + rx, y) },
        corner(.{ x + rx, y }, .{ x + rx, y + ry }, .{ x, y + ry }),
        corner(.{ x, y + ry }, .{ x - rx, y + ry }, .{ x - rx, y }),
        corner(.{ x - rx, y }, .{ x - rx, y - ry }, .{ x, y - ry }),
        corner(.{ x, y - ry }, .{ x + rx, y - ry }, .{ x + rx, y }),
        .close,
    });
}

/// A rectangle, whose corners may be round. Keep the radii within half of the size.
pub fn rect(arena: Allocator, box_: Box, rx: f64, ry: f64) ![]const Command {
    const l, const t = .{ box_.left, box_.top };
    const r, const b = .{ box_.right, box_.bottom };
    if (rx == 0 or ry == 0) return arena.dupe(Command, &.{
        .{ .move = point(l, t) },
        .{ .line = point(r, t) },
        .{ .line = point(r, b) },
        .{ .line = point(l, b) },
        .close,
    });
    return arena.dupe(Command, &.{
        .{ .move = point(l + rx, t) },
        .{ .line = point(r - rx, t) },
        corner(.{ r - rx, t }, .{ r, t }, .{ r, t + ry }),
        .{ .line = point(r, b - ry) },
        corner(.{ r, b - ry }, .{ r, b }, .{ r - rx, b }),
        .{ .line = point(l + rx, b) },
        corner(.{ l + rx, b }, .{ l, b }, .{ l, b - ry }),
        .{ .line = point(l, t + ry) },
        corner(.{ l, t + ry }, .{ l, t }, .{ l + rx, t }),
        .close,
    });
}

/// Lines between points, up to the first mistake in their list. Empty for less than two.
pub fn points(arena: Allocator, text: []const u8, closed: bool) ![]const Command {
    var commands: std.ArrayList(Command) = .empty;
    var numbers: value.Numbers = .init(text);
    while (numbers.next() catch null) |x| {
        const y = (numbers.next() catch null) orelse break;
        const p = point(x, y);
        try commands.append(arena, if (commands.items.len == 0) .{ .move = p } else .{ .line = p });
    }
    if (commands.items.len < 2) return &.{};
    if (closed) try commands.append(arena, .close);
    return commands.items;
}

pub fn line(arena: Allocator, x1: f64, y1: f64, x2: f64, y2: f64) ![]const Command {
    return arena.dupe(Command, &.{ .{ .move = point(x1, y1) }, .{ .line = point(x2, y2) } });
}

fn point(x: f64, y: f64) Point {
    return .{ .x = @floatCast(x), .y = @floatCast(y) };
}

// A quarter of an ellipse in the corner between two points on it.
fn corner(from: Vec, at: Vec, to: Vec) Command {
    // Handles of 4/3 tan(π/8) put the middle of the cubic on the ellipse.
    const reach: Vec = @splat(4.0 / 3.0 * (@sqrt(2.0) - 1));
    const a = from + (at - from) * reach;
    const b = to + (at - to) * reach;
    return .{ .cubic = .{
        .control1 = point(a[0], a[1]),
        .control2 = point(b[0], b[1]),
        .to = point(to[0], to[1]),
    } };
}

/// The box around the control points, or the smallest one around the path. Null
/// for a path that is empty or not finite.
pub fn box(commands: []const Command, kind: enum { hull, tight }) ?Box {
    var low: Vec = @splat(math.inf(f64));
    var high: Vec = @splat(-math.inf(f64));
    var from: Vec = undefined;
    for (commands) |command| {
        var hull: [3]Vec = undefined;
        switch (command) {
            .move, .line => |p| hull = @splat(.{ p.x, p.y }),
            .quad => |q| {
                const control: Vec = .{ q.control.x, q.control.y };
                const third: Vec = @splat(1.0 / 3.0);
                hull[2] = .{ q.to.x, q.to.y };
                hull[0] = from + (control - from) * (third + third);
                hull[1] = hull[2] + (control - hull[2]) * (third + third);
            },
            .cubic => |c| hull = .{
                .{ c.control1.x, c.control1.y },
                .{ c.control2.x, c.control2.y },
                .{ c.to.x, c.to.y },
            },
            .close => continue,
        }
        low = @min(low, hull[2]);
        high = @max(high, hull[2]);
        if (command == .quad or command == .cubic) {
            // Where the hull adds nothing the curve cannot either.
            const outer_low = @min(low, hull[0], hull[1]);
            const outer_high = @max(high, hull[0], hull[1]);
            if (kind == .hull) {
                low = outer_low;
                high = outer_high;
            } else if (@reduce(.Or, outer_low != low) or @reduce(.Or, outer_high != high)) {
                inline for (0..2) |axis| {
                    const p = [4]f64{ from[axis], hull[0][axis], hull[1][axis], hull[2][axis] };
                    for (turns(p)) |t| {
                        const u = 1 - t;
                        const v = u * u * u * p[0] + 3 * u * t * (u * p[1] + t * p[2]) +
                            t * t * t * p[3];
                        low[axis] = @min(low[axis], v);
                        high[axis] = @max(high[axis], v);
                    }
                }
            }
        }
        from = hull[2];
    }
    const size = high - low;
    if (!(size[0] >= 0 and size[1] >= 0 and size[0] + size[1] < math.inf(f64))) return null;
    return .{ .left = low[0], .top = low[1], .right = high[0], .bottom = high[1] };
}

// Where a cubic turns back along one axis. Its ends stand for no turn.
fn turns(p: [4]f64) [2]f64 {
    const a = p[3] - 3 * p[2] + 3 * p[1] - p[0];
    const b = p[2] - 2 * p[1] + p[0];
    const c = p[1] - p[0];
    const root = b * b - a * c;
    if (!(root >= 0)) return .{ 0, 1 };
    // Avoid the difference of close numbers, and a near zero.
    const q = -(b + math.copysign(@sqrt(root), b));
    var result: [2]f64 = .{ q / a, c / q };
    for (&result) |*t| t.* = if (t.* > 0 and t.* < 1) t.* else 0;
    return result;
}

/// The length of all contours together.
pub fn length(commands: []const Command) f64 {
    var sum: f64 = 0;
    var start: Vec = undefined;
    var from: Vec = undefined;
    for (commands) |command| {
        const to: Vec = switch (command) {
            .close => start,
            .move, .line => |p| .{ p.x, p.y },
            .quad => |q| .{ q.to.x, q.to.y },
            .cubic => |c| .{ c.to.x, c.to.y },
        };
        switch (command) {
            .move => start = to,
            .line, .close => sum += norm(to - from),
            .quad => |q| {
                const control: Vec = .{ q.control.x, q.control.y };
                const two_thirds: Vec = @splat(2.0 / 3.0);
                sum += curve(.{
                    from,
                    from + (control - from) * two_thirds,
                    to + (control - to) * two_thirds,
                    to,
                }, 0);
            },
            .cubic => |c| sum += curve(.{
                from,
                .{ c.control1.x, c.control1.y },
                .{ c.control2.x, c.control2.y },
                to,
            }, 0),
        }
        from = to;
    }
    return sum;
}

// A cubic is between its chord and its hull in length. Halve it until they are close.
fn curve(p: [4]Vec, depth: usize) f64 {
    const chord = norm(p[3] - p[0]);
    const hull = norm(p[1] - p[0]) + norm(p[2] - p[1]) + norm(p[3] - p[2]);
    if (depth == 8 or !(hull - chord > 1e-3 * hull)) return (chord + hull) / 2;
    const half: Vec = @splat(0.5);
    const a = (p[0] + p[1]) * half;
    const b = (p[1] + p[2]) * half;
    const c = (p[2] + p[3]) * half;
    const ab = (a + b) * half;
    const bc = (b + c) * half;
    const middle = (ab + bc) * half;
    return curve(.{ p[0], a, ab, middle }, depth + 1) + curve(.{ middle, bc, c, p[3] }, depth + 1);
}

fn norm(v: Vec) f64 {
    return math.hypot(v[0], v[1]);
}

test "the length of lines, of the closing one and of a circle" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const triangle = try points(arena.allocator(), "0,0 3,0 3,4 9", true);
    try testing.expectEqual(12, length(triangle));
    const open = try points(arena.allocator(), "0,0 3,0 3,4 9", false);
    try testing.expectEqual(7, length(open));
    const circle = try ellipse(arena.allocator(), 5, 6, 10, 10);
    try testing.expectApproxEqRel(20 * math.pi, length(circle), 1e-3);
}

test "a tight box holds the curve, and the hull its control points" {
    const commands = [_]Command{
        .{ .move = .{ .x = 0, .y = 0 } },
        .{ .cubic = .{
            .control1 = .{ .x = 0, .y = 4 },
            .control2 = .{ .x = 4, .y = 4 },
            .to = .{ .x = 4, .y = 0 },
        } },
    };
    try testing.expectEqual(3, box(&commands, .tight).?.bottom);
    try testing.expectEqual(4, box(&commands, .hull).?.bottom);
    try testing.expectEqual(null, box(&.{}, .hull));
}
