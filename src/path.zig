//! SVG path data. Positions are f64 until a command holds them.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const raster = @import("raster");

const Input = @import("Input.zig");
const Vec = Input.Vec;

const zero: Vec = @splat(0);

/// Add the contours of path data, up to the last segment before a mistake in
/// it, as SVG asks. Those that the path does not close stay open.
pub fn append(
    gpa: Allocator,
    commands: *std.ArrayList(raster.Command),
    data: []const u8,
) !void {
    var path: Path = .{ .gpa = gpa, .commands = commands };
    var input: Input = .{ .rest = data, .comma_allowed = false };
    var repeat: u8 = 0;
    input.space();
    if (input.rest.len != 0 and std.ascii.toUpper(input.rest[0]) != 'M') return;
    while (input.rest.len != 0) {
        const first = input.rest[0];
        var command = repeat;
        if (std.ascii.isAlphabetic(first)) {
            command = first;
            input.rest = input.rest[1..];
            input.comma_allowed = false;
        }
        path.segment(command, &input) catch |err| switch (err) {
            error.InvalidNumber, error.InvalidCommand => break,
            error.Overflow => return error.InvalidPath,
            else => |other| return other,
        };
        repeat = switch (command) {
            'M' => 'L',
            'm' => 'l',
            'Z', 'z' => 0,
            else => command,
        };
        input.space();
    }
}

const Path = struct {
    gpa: Allocator,
    commands: *std.ArrayList(raster.Command),
    current: Vec = zero,
    start: Vec = zero,
    open: bool = false,
    moved: bool = false,
    cubic_control: ?Vec = null,
    quad_control: ?Vec = null,

    fn point(v: Vec) !raster.Point {
        if (!@reduce(.And, @abs(v) < scale(Input.overflow))) return error.InvalidPath;
        return .{ .x = @floatCast(v[0]), .y = @floatCast(v[1]) };
    }

    fn draw(path: *Path, command: raster.Command) !void {
        path.moved = false;
        if (!path.open) {
            try path.commands.append(path.gpa, .{ .move = try point(path.start) });
            path.open = true;
        }
        try path.commands.append(path.gpa, command);
    }

    fn segment(path: *Path, command: u8, in: *Input) !void {
        const from = path.current;
        const origin = if (std.ascii.isLower(command)) from else zero;
        const kind = std.ascii.toUpper(command);
        var cubic: ?Vec = null;
        var quad: ?Vec = null;
        switch (kind) {
            'M' => {
                path.open = false;
                path.start = origin + try in.pair();
                path.current = path.start;
                path.moved = true;
            },
            'Z' => {
                // A contour without length shows as a dot between round caps.
                if (path.moved)
                    try path.draw(.{ .line = try point(path.start) });
                path.moved = false;
                if (path.open) try path.commands.append(path.gpa, .close);
                path.open = false;
                path.current = path.start;
            },
            'L', 'H', 'V' => {
                path.current = switch (kind) {
                    'H' => .{ origin[0] + try in.coordinate(), from[1] },
                    'V' => .{ from[0], origin[1] + try in.coordinate() },
                    else => origin + try in.pair(),
                };
                try path.draw(.{ .line = try point(path.current) });
            },
            'C', 'S' => {
                const first = if (kind == 'C')
                    origin + try in.pair()
                else
                    from + (from - (path.cubic_control orelse from));
                cubic = origin + try in.pair();
                path.current = origin + try in.pair();
                try path.draw(.{ .cubic = .{
                    .control1 = try point(first),
                    .control2 = try point(cubic.?),
                    .to = try point(path.current),
                } });
            },
            'Q', 'T' => {
                quad = if (kind == 'Q')
                    origin + try in.pair()
                else
                    from + (from - (path.quad_control orelse from));
                path.current = origin + try in.pair();
                try path.draw(.{ .quad = .{
                    .control = try point(quad.?),
                    .to = try point(path.current),
                } });
            },
            'A' => {
                const radii = @abs(try in.pair());
                const degrees = try in.coordinate();
                const large = try in.flag();
                const sweep = try in.flag();
                const to = origin + try in.pair();
                try path.arc(radii, degrees, large, sweep, to);
                path.current = to;
            },
            else => return error.InvalidCommand,
        }
        path.cubic_control = cubic;
        path.quad_control = quad;
    }

    // SVG endpoint-to-center conversion in unit-circle space. Use offsets from
    // the start instead of adding a distant center back to a tiny arc.
    fn arc(path: *Path, radii: Vec, degrees: f64, large: bool, sweep: bool, to: Vec) !void {
        if (@reduce(.And, path.current == to)) return;
        if (radii[0] == 0 or radii[1] == 0) return path.draw(.{ .line = try point(to) });
        const angle = @mod(degrees, 360) * (math.pi / 180.0);
        const rotation: Vec = .{ @cos(angle), @sin(angle) };
        const inverse: Vec = .{ rotation[0], -rotation[1] };
        const half = rotate(path.current - to, inverse) / radii * scale(0.5);
        const length = math.hypot(half[0], half[1]);
        // A subnormal chord can lose its direction in unit-circle space.
        if (!math.isNormal(length)) return error.InvalidPath;
        const size = radii * scale(@max(1, length));
        if (!math.isFinite(size[0]) or !math.isFinite(size[1])) return error.InvalidPath;
        const distance = @min(length, 1);
        const height = @sqrt(1 - distance * distance);
        const direction = half / scale(length);
        const start = direction * scale(distance) + perpendicular(direction) *
            scale(if (large == sweep) -height else height);
        const minor = 2 * math.asin(distance);
        const span = if (large) 2 * math.pi - minor else minor;
        // Near a diameter asin magnifies a one-ulp error. Round the segment
        // count there, keeping the original angle for the curve itself.
        const turns = if (1 - distance <= math.floatEps(f64)) 2 else span / (math.pi / 2.0);
        const count: usize = @intFromFloat(@max(1, @ceil(turns - 1e-12)));
        assert(count >= 1);
        assert(count <= 4);
        const step = (if (sweep) span else -span) / @as(f64, @floatFromInt(count));
        const tangent = scale(4.0 / 3.0 * @tan(step / 4));
        var previous = path.current;
        var control = rotate(perpendicular(start) * tangent * size, rotation);
        for (1..count + 1) |i| {
            const theta = step * @as(f64, @floatFromInt(i));
            const unit = rotate(start, .{ @cos(theta), @sin(theta) });
            const stop = if (i == count) to else path.current + rotate(
                (unit - start) * size,
                rotation,
            );
            const next = rotate(perpendicular(unit) * tangent * size, rotation);
            try path.draw(.{ .cubic = .{
                .control1 = try point(previous + control),
                .control2 = try point(stop - next),
                .to = try point(stop),
            } });
            previous = stop;
            control = next;
        }
    }
};

fn scale(value: f64) Vec {
    return @splat(value);
}

fn perpendicular(v: Vec) Vec {
    return .{ -v[1], v[0] };
}

fn rotate(v: Vec, rotation: Vec) Vec {
    return v * scale(rotation[0]) + perpendicular(v) * scale(rotation[1]);
}

fn parse(data: []const u8, out: []raster.Command) ![]const raster.Command {
    var commands: std.ArrayList(raster.Command) = .empty;
    defer commands.deinit(testing.allocator);
    try append(testing.allocator, &commands, data);
    @memcpy(out[0..commands.items.len], commands.items);
    return out[0..commands.items.len];
}

test "implicit lines, open and closed contours, and current position after close" {
    var out: [10]raster.Command = undefined;
    const commands = try parse(" m.5.25 1e1-2 H4,5 v+3 m2 1 3 4 Zz l5 6 M9 9", &out);
    try testing.expectEqual(10, commands.len);
    try testing.expectEqual(raster.Point{ .x = 10.5, .y = -1.75 }, commands[1].line);
    try testing.expectEqual(raster.Point{ .x = 5, .y = 1.25 }, commands[4].line);
    try testing.expectEqual(raster.Point{ .x = 7, .y = 2.25 }, commands[5].move);
    try testing.expectEqual(raster.Point{ .x = 10, .y = 6.25 }, commands[6].line);
    try testing.expect(commands[7] == .close);
    try testing.expectEqual(commands[5].move, commands[8].move);
    try testing.expectEqual(raster.Point{ .x = 12, .y = 8.25 }, commands[9].line);
    // The first contour is a dot.
    try testing.expectEqual(3, (try parse("M0 0z m1 2", &out)).len);
    try testing.expectEqual(0, (try parse("\t\r\n", &.{})).len);
}

test "smooth controls reflect only the previous curve of the same family" {
    var out: [10]raster.Command = undefined;
    const commands = try parse("M1 2c1 3 4 5 6 7s3 4 5 6T2 3q1 2 4 5t2 4 3 1S1 2 3 4", &out);
    try testing.expectEqual(raster.Point{ .x = 9, .y = 11 }, commands[2].cubic.control1);
    try testing.expectEqual(raster.Point{ .x = 10, .y = 13 }, commands[2].cubic.control2);
    try testing.expectEqual(raster.Point{ .x = 12, .y = 15 }, commands[3].quad.control);
    try testing.expectEqual(raster.Point{ .x = 9, .y = 11 }, commands[5].quad.control);
    try testing.expectEqual(raster.Point{ .x = 7, .y = 13 }, commands[6].quad.control);
    try testing.expectEqual(raster.Point{ .x = 11, .y = 13 }, commands[7].cubic.control1);
}

test "packed flags, rotated ellipse, opposite sweep and large arc" {
    var out: [6]raster.Command = undefined;
    const commands = try parse("M0 2a2 1 90 01-1-2 2 1 90 000 2", &out);
    try testing.expectEqual(3, commands.len);
    try testing.expectApproxEqAbs(-0.552285, commands[1].cubic.control1.x, 1e-5);
    try testing.expectApproxEqAbs(1.10457, commands[1].cubic.control2.y, 1e-5);
    try testing.expectEqual(raster.Point{ .x = -1, .y = 0 }, commands[1].cubic.to);
    try testing.expect(commands[2].cubic.control1.x < -1);
    const large = try parse("M1 0A1 1 0 10 0 1", &out);
    try testing.expectEqual(4, large.len);
    try testing.expectApproxEqAbs(-1, large[1].cubic.to.y, 1e-6);
    try testing.expectApproxEqAbs(-1, large[2].cubic.to.x, 1e-6);
    try testing.expectEqual(raster.Point{ .x = 0, .y = 1 }, large[3].cubic.to);
}

test "coincident arc ends, zero radius and radii correction" {
    var out: [5]raster.Command = undefined;
    const commands = try parse("M1 2A1 2 0 011 2 0 4 0 010 0 -1 2 0 014 0", &out);
    try testing.expectEqual(raster.Point{ .x = 0, .y = 0 }, commands[1].line);
    try testing.expectApproxEqAbs(2, commands[2].cubic.to.x, 1e-6);
    try testing.expectApproxEqAbs(-4, commands[2].cubic.to.y, 1e-6);
    try testing.expectEqual(raster.Point{ .x = 4, .y = 0 }, commands[3].cubic.to);
}

test "a path ends before a mistake, and only finite output is valid" {
    var out: [10]raster.Command = undefined;
    for ([_][]const u8{
        "L1 2",
        "z",
        "M,1 2",
        "M1,,2",
        "M1",
        "M. 2",
        "M1e- 2",
        "M1_0 2",
        "?",
        "1 2 3",
    }) |mistake|
        try testing.expectEqual(0, (try parse(mistake, &out)).len);
    // A line leads to each pair, up to the last whole one. Only z closes a stroke.
    for ([_]struct { []const u8, usize }{
        .{ "M1 2H5V9", 3 },         .{ "M1 2H5V9,", 3 },          .{ "M1 2H5V9,L3 4", 3 },
        .{ "M1 2H5V9X", 3 },        .{ "M1 2H5V9l", 3 },          .{ "M1 2H5V9L3 4 5", 4 },
        .{ "M1 2H5V9z1 2", 4 },     .{ "M1 2H5V9C1 2 3 4 5", 3 },
        .{
            "M1 2H5V9A3 4 0 21 5 6L1 1",
            3,
        },
        .{ "M1 2H5V9h1e L1 1", 3 }, .{ "M1 2H5V9Q3 4zL1 1", 3 },  .{ "M1 2H5V9M3M4 4L5 5", 3 },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        const commands = try parse(case[0], &out);
        try testing.expectEqual(case[1], commands.len);
        try testing.expectEqual(raster.Point{ .x = 5, .y = 9 }, commands[2].line);
    }
    for ([_][]const u8{ "M1e99 0", "M3e38 0h3e38", "M0 0L1e999 0?" }) |infinite|
        try testing.expectError(error.InvalidPath, parse(infinite, &out));
}

test "a decimal semicircle still fits two cubic segments" {
    var out: [5]raster.Command = undefined;
    try testing.expectEqual(4, (try parse("M.2 .5A.05 .05 0 11 .3 .5Z", &out)).len);
    try testing.expectEqual(5, (try parse("M.2 .5A.05 .05 0 11 .299 .5Z", &out)).len);
}
