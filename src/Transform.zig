//! SVG affine matrices in column-vector order. Keep f64 precision until rasterization.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const testing = std.testing;

const raster = @import("raster");

const Input = @import("Input.zig");

const Transform = @This();

a: f64 = 1,
b: f64 = 0,
c: f64 = 0,
d: f64 = 1,
e: f64 = 0,
f: f64 = 0,

const attribute_bytes_max = 4096;
const whitespace = " \t\r\n";
const Operation = enum { matrix, translate, scale, rotate, skewX, skewY };

/// An empty transform list leaves the current coordinate system unchanged.
pub fn parse(bytes: []const u8) !Transform {
    if (bytes.len > attribute_bytes_max) return error.TransformCapacity;
    var rest = mem.trimStart(u8, bytes, whitespace);
    var result: Transform = .{};
    while (rest.len != 0) {
        const open = mem.findScalar(u8, rest, '(') orelse return error.InvalidTransform;
        const name = mem.trimEnd(u8, rest[0..open], whitespace);
        const op = std.meta.stringToEnum(Operation, name) orelse return error.InvalidTransform;
        rest = rest[open + 1 ..];
        const close = mem.findScalar(u8, rest, ')') orelse return error.InvalidTransform;
        var buffer: [6]f64 = undefined;
        const args = try numbers(rest[0..close], &buffer);
        result = try result.compose(try operation(op, args));
        // CSS Transforms makes the separator optional, but a comma must have a successor.
        rest = mem.trimStart(u8, rest[close + 1 ..], whitespace);
        if (mem.cutPrefix(u8, rest, ",")) |tail| {
            rest = mem.trimStart(u8, tail, whitespace);
            if (rest.len == 0) return error.InvalidTransform;
        }
    }
    return result;
}

/// The child acts on the point first, then the parent.
pub fn compose(parent: Transform, child: Transform) !Transform {
    return checked(parent.multiply(child));
}

/// The same without a check for overflow.
pub fn multiply(parent: Transform, child: Transform) Transform {
    return .{
        .a = parent.a * child.a + parent.c * child.b,
        .b = parent.b * child.a + parent.d * child.b,
        .c = parent.a * child.c + parent.c * child.d,
        .d = parent.b * child.c + parent.d * child.d,
        .e = parent.a * child.e + parent.c * child.f + parent.e,
        .f = parent.b * child.e + parent.d * child.f + parent.f,
    };
}

pub fn apply(self: Transform, x: f64, y: f64) !raster.Point {
    const point: raster.Point = .{
        .x = @floatCast(self.a * x + self.c * y + self.e),
        .y = @floatCast(self.b * x + self.d * y + self.f),
    };
    if (!math.isFinite(point.x) or !math.isFinite(point.y)) return error.InvalidTransform;
    return point;
}

/// Null where it flattens the plane, or nearly so.
pub fn invert(self: Transform) ?Transform {
    const area = self.a * self.d - self.b * self.c;
    // Rounding can leave a trace of area where a scale by zero took it all.
    const largest = @max(@abs(self.a), @abs(self.b), @abs(self.c), @abs(self.d));
    if (!(@abs(area) > 1e-12 * largest * largest)) return null;
    const m: Transform = .{
        .a = self.d / area,
        .b = -self.b / area,
        .c = -self.c / area,
        .d = self.a / area,
    };
    return m.compose(.{ .e = -self.e, .f = -self.f }) catch null;
}

/// Default preserveAspectRatio: xMidYMid meet.
pub fn viewport(view_box: []const u8, width: usize, height: usize) !Transform {
    if (view_box.len > attribute_bytes_max) return error.TransformCapacity;
    if (width == 0 or height == 0) return error.InvalidViewBox;
    var buffer: [4]f64 = undefined;
    const box = numbers(view_box, &buffer) catch return error.InvalidViewBox;
    if (box.len != 4) return error.InvalidViewBox;
    return meet(buffer, width, height);
}

/// The box is x, y, width and height. Pass a nonempty output.
pub fn meet(box: [4]f64, width: usize, height: usize) !Transform {
    if (box[2] <= 0 or box[3] <= 0) return error.InvalidViewBox;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const scale = @min(w / box[2], h / box[3]);
    return checked(.{
        .a = scale,
        .d = scale,
        .e = (w - scale * box[2]) / 2 - scale * box[0],
        .f = (h - scale * box[3]) / 2 - scale * box[1],
    }) catch return error.InvalidViewBox;
}

pub fn isFinite(self: Transform) bool {
    return if (self.checked()) |_| true else |_| false;
}

/// Whether it leaves the plane as large as it is and in place.
pub fn isIdentity(self: Transform) bool {
    return std.meta.eql(self, .{});
}

fn checked(self: Transform) !Transform {
    for ([_]f64{ self.a, self.b, self.c, self.d, self.e, self.f }) |value| {
        if (!math.isFinite(value)) return error.InvalidTransform;
    }
    return self;
}

fn operation(op: Operation, v: []const f64) !Transform {
    switch (op) {
        .matrix => {
            if (v.len != 6) return error.InvalidTransform;
            return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
        },
        .translate, .scale => {
            if (v.len != 1 and v.len != 2) return error.InvalidTransform;
            if (op == .translate) return .{ .e = v[0], .f = if (v.len == 2) v[1] else 0 };
            return .{ .a = v[0], .d = if (v.len == 2) v[1] else v[0] };
        },
        .rotate => {
            if (v.len != 1 and v.len != 3) return error.InvalidTransform;
            const radians = math.degreesToRadians(@rem(v[0], 360));
            const cos = @cos(radians);
            const sin = @sin(radians);
            const rotation: Transform = .{ .a = cos, .b = sin, .c = -sin, .d = cos };
            if (v.len == 1) return rotation;
            const pivot: Transform = .{ .e = v[1], .f = v[2] };
            return (try pivot.compose(rotation)).compose(.{ .e = -v[1], .f = -v[2] });
        },
        .skewX, .skewY => {
            if (v.len != 1) return error.InvalidTransform;
            const degrees = @rem(v[0], 180);
            if (@abs(degrees) == 90) return error.InvalidTransform;
            const slope = @tan(math.degreesToRadians(degrees));
            return if (op == .skewX) .{ .c = slope } else .{ .b = slope };
        },
    }
}

/// One finite SVG number and nothing else.
pub fn number(text: []const u8) ?f64 {
    // parseFloat also accepts Zig literals such as 0x10, 1_000 and nan.
    if (mem.findNone(u8, text, "0123456789.+-eE") != null) return null;
    const value = std.fmt.parseFloat(f64, text) catch return null;
    return if (math.isFinite(value)) value else null;
}

fn numbers(bytes: []const u8, buffer: []f64) ![]const f64 {
    var input: Input = .{ .rest = bytes };
    var count: usize = 0;
    input.space();
    while (input.rest.len != 0) {
        if (count == buffer.len) return error.InvalidTransform;
        buffer[count] = input.number() catch return error.InvalidTransform;
        count += 1;
        input.space();
    }
    return buffer[0..count];
}

fn expectPoint(transform: Transform, x: f32, y: f32, want_x: f32, want_y: f32) !void {
    const point = try transform.apply(x, y);
    try testing.expectApproxEqAbs(want_x, point.x, 0.00001);
    try testing.expectApproxEqAbs(want_y, point.y, 0.00001);
}

test "SVG list order, number forms and matrix columns" {
    try expectPoint(try parse(" \t"), 3, -1, 3, -1);
    try expectPoint(try parse(" translate (+1e1 , -2) , scale(.5 3) rotate(90) "), 2, 4, 8, 4);
    try expectPoint(try parse("scale(2) translate(3)"), 1, 5, 8, 10);
    try expectPoint(try parse("matrix(1 2 3 4 5 6)"), 2, 3, 16, 22);
    try expectPoint(try parse("translate(10-2)scale(.5.25)rotate(90 1-1)"), 1, 1, 9.5, -2.25);
}

test "pivot stays fixed and skews change only their named axis" {
    const rotation = try parse("rotate(-90 3 7)");
    try expectPoint(rotation, 3, 7, 3, 7);
    try expectPoint(rotation, 4, 9, 5, 6);
    try expectPoint(try parse("skewX(45)"), 2, 3, 5, 3);
    try expectPoint(try parse("skewY(-45)"), 2, 3, 2, 1);
}

test "meet centers the translated viewBox on either axis" {
    const wide = try viewport("-10,5 20 10", 100, 30);
    try expectPoint(wide, -10, 5, 20, 0);
    try expectPoint(wide, 10, 15, 80, 30);
    const tall = try viewport("4 -2 20 10", 40, 50);
    try expectPoint(tall, 4, -2, 0, 15);
    try expectPoint(tall, 24, 8, 40, 35);
}

test "reject malformed lists, invalid dimensions and nonfinite arithmetic" {
    for ([_][]const u8{
        "move(1)",                  "scale()",         "scale(1",
        "scale(1)junk",             "scale(1),",       "rotate(1,2)",
        "translate(,2)",            "translate(1,,2)", "scale(3, )",
        "scale(2-3-4)",             "skewX(90)",       "matrix(1 2 3 4 5 6 7)",
        "scale(1e+)",               "scale(0x10)",     "rotate(1_0)",
        "scale(nan)",               "rotate(inf)",     "translate(1e999)",
        "scale(1e300) scale(1e20)",
    }) |bytes| try testing.expectError(error.InvalidTransform, parse(bytes));
    for ([_][]const u8{ "", "1 2 3", "1 2 3 4 5", "0 0 0 1", "0 0 1 -2", "0 0 1e999 2" }) |box|
        try testing.expectError(error.InvalidViewBox, viewport(box, 10, 20));
    try testing.expectError(error.InvalidViewBox, viewport("0 0 1 1", 0, 20));
    const huge = try parse("scale(1e30)");
    try testing.expectError(error.InvalidTransform, huge.apply(1e20, 0));
    try testing.expectError(error.InvalidTransform, huge.apply(0, math.nan(f32)));
}

test "attribute size bound includes whitespace" {
    const bytes: [attribute_bytes_max + 1]u8 = @splat(' ');
    _ = try parse(bytes[0..attribute_bytes_max]);
    try testing.expectError(error.TransformCapacity, parse(&bytes));
    try testing.expectError(error.TransformCapacity, viewport(&bytes, 1, 1));
}
