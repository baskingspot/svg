//! Where the markers of a path go, and which way they point.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const raster = @import("raster");
const Command = raster.Command;

const Vec = @Vector(2, f64);

pub const Vertex = struct {
    at: Vec,
    /// Halfway between the directions of the path before and after it, in radians.
    angle: f64,
    /// Closing a contour adds no vertex, except at the end of the path.
    is_marked: bool,
};

/// Directions of a segment where it starts and ends. Null if it has no length.
const Ends = struct { start: ?Vec, end: ?Vec };

/// One vertex for the end of each command. It works through the path a fixed
/// number of times.
pub fn find(gpa: Allocator, commands: []const Command) ![]Vertex {
    const vertices = try gpa.alloc(Vertex, commands.len);
    errdefer gpa.free(vertices);
    const segments = try gpa.alloc(Ends, commands.len);
    defer gpa.free(segments);
    var start: usize = 0;
    var from: Vec = @splat(0);
    for (commands, vertices, segments, 0..) |command, *vertex, *segment, i| {
        if (command == .move) {
            if (i != 0) turn(vertices[start..i], segments[start..i], commands[i - 1] == .close);
            start = i;
        }
        const to = switch (command) {
            .move, .line => |p| vec(p),
            .quad => |q| vec(q.to),
            .cubic => |c| vec(c.to),
            .close => vertices[start].at,
        };
        segment.* = switch (command) {
            .move => .{ .start = null, .end = null },
            .line, .close => .{ .start = direction(from, &.{to}), .end = direction(from, &.{to}) },
            .quad => |q| .{
                .start = direction(from, &.{ vec(q.control), to }),
                .end = back(to, &.{ vec(q.control), from }),
            },
            .cubic => |c| .{
                .start = direction(from, &.{ vec(c.control1), vec(c.control2), to }),
                .end = back(to, &.{ vec(c.control2), vec(c.control1), from }),
            },
        };
        vertex.* = .{
            .at = to,
            .angle = 0,
            .is_marked = command != .close or i == commands.len - 1,
        };
        from = to;
    }
    if (commands.len != 0)
        turn(vertices[start..], segments[start..], commands[commands.len - 1] == .close);
    return vertices;
}

fn vec(p: raster.Point) Vec {
    return .{ p.x, p.y };
}

/// To the first of the points that is somewhere else.
fn direction(from: Vec, points: []const Vec) ?Vec {
    for (points) |point| if (!isSame(from, point)) return point - from;
    return null;
}

fn back(to: Vec, points: []const Vec) ?Vec {
    return if (direction(to, points)) |d| -d else null;
}

// Rounding may have separated them.
fn isSame(a: Vec, b: Vec) bool {
    const slack: Vec = @splat(4 * math.floatEps(f32));
    return @reduce(.And, @abs(a - b) <= @max(@abs(a), @abs(b)) * slack);
}

/// Set the angles of one contour. A segment without length starts in the
/// direction before it and ends in the one after it, if there are both.
fn turn(vertices: []Vertex, segments: []Ends, is_closed: bool) void {
    var before: ?Vec = null;
    for (segments[1..]) |*segment| {
        if (segment.end) |end| before = end else segment.start = before;
    }
    var after: ?Vec = null;
    var i = segments.len;
    while (i > 1) {
        i -= 1;
        const segment = &segments[i];
        if (segment.end == null) segment.* = .{
            .start = segment.start orelse after,
            .end = after orelse segment.start,
        } else after = segment.start;
    }
    const last = segments.len - 1;
    for (vertices, 0..) |*vertex, v| {
        // The first and the last vertex of a closed contour are the same.
        const is_seam = is_closed and (v == 0 or v == last);
        const in = if (is_seam) segments[last].end else segments[v].end;
        const next = if (is_seam) 1 else v + 1;
        const out = if (next <= last) segments[next].start else null;
        const known = in orelse out orelse continue;
        vertex.angle = halfway(in orelse known, out orelse known);
    }
}

fn halfway(in: Vec, out: Vec) f64 {
    const a = math.atan2(in[1], in[0]);
    const b = math.atan2(out[1], out[0]);
    // The shorter way around. A path that turns back can go either way, so
    // take the one that resvg does.
    const from = if (a < 0) a + math.tau else a;
    const to = if (b < 0) b + math.tau else b;
    const half = (to - from) / 2;
    return if (@abs(half) > math.pi / 2.0) from + half - math.pi else from + half;
}

fn expectDegrees(expected: []const f64, commands: []const Command) !void {
    const vertices = try find(testing.allocator, commands);
    defer testing.allocator.free(vertices);
    try testing.expectEqual(expected.len, vertices.len);
    for (expected, vertices) |degrees, vertex|
        try testing.expectApproxEqAbs(degrees, math.radiansToDegrees(vertex.angle), 1e-4);
}

test "vertices point halfway between the segments around them" {
    const a: raster.Point = .{ .x = 0, .y = 0 };
    const b: raster.Point = .{ .x = 8, .y = 0 };
    const c: raster.Point = .{ .x = 8, .y = 6 };
    // The corner at c turns by 126.87 degrees and the one at a by 143.13.
    const open = [_]Command{ .{ .move = a }, .{ .line = b }, .{ .line = c } };
    try expectDegrees(&.{ 0, 45, 90 }, &open);
    const seam = -71.565051;
    try expectDegrees(&.{ seam, 45, 153.434949, seam }, &(open ++ [_]Command{.close}));
    // One without length starts like the segment before it and ends like the next one.
    try expectDegrees(&.{ 0, 0, 90, 90 }, &.{
        .{ .move = a }, .{ .line = b }, .{ .line = b }, .{ .line = c },
    });
    try expectDegrees(&.{ 90, 90, 90, 0, 0 }, &.{
        .{ .move = b }, .{ .line = b }, .{ .line = c }, .{ .move = a }, .{ .line = a },
    });
    // A control point on the end leaves the direction to the other one.
    try expectDegrees(&.{ 90, 0 }, &.{
        .{ .move = a },
        .{ .cubic = .{ .control1 = .{ .x = 0, .y = 6 }, .control2 = c, .to = c } },
    });
}
