//! SVG basic shapes in user coordinates. Fills implicitly close open polylines.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const raster = @import("raster");
const Command = raster.Command;

const Attribute = @import("icon_xml.zig").Attribute;
const Tag = @import("icon_xml.zig").Tag;
const Input = @import("Input.zig");
const Use = @import("path.zig").Use;
const Transform = @import("Transform.zig");

const whitespace = " \t\r\n";

/// Returns one contour in out, or an empty slice for a shape without size or points.
/// Only the stroke of a line or polyline stays open. Treat out as scratch on error.
pub fn emit(tag: Tag, t: Transform, use: Use, out: []Command) ![]const Command {
    const Shape = enum { rect, circle, ellipse, line, polygon, polyline };
    const shape = std.meta.stringToEnum(Shape, tag.name) orelse return error.UnsupportedShape;
    switch (shape) {
        .polygon, .polyline => {
            const points = tag.get("points") orelse "";
            const commands = try parsePoints(points, t, out);
            if (shape == .polygon or use == .fill or commands.len == 0) return commands;
            return commands[0 .. commands.len - 1];
        },
        .line => {
            const from = try t.apply(
                try length(tag, "x1") orelse 0,
                try length(tag, "y1") orelse 0,
            );
            const to = try t.apply(try length(tag, "x2") orelse 0, try length(tag, "y2") orelse 0);
            // A line has no inside to fill.
            if (use == .fill) return out[0..0];
            if (out.len < 2) return error.PathCapacity;
            out[0..2].* = .{ .{ .move = from }, .{ .line = to } };
            return out[0..2];
        },
        .rect => {
            const x = try length(tag, "x") orelse 0;
            const y = try length(tag, "y") orelse 0;
            const width = try length(tag, "width") orelse 0;
            const height = try length(tag, "height") orelse 0;
            const rx = try length(tag, "rx");
            const ry = try length(tag, "ry");
            if (width < 0 or height < 0) return error.InvalidShape;
            // Copy the specified radius before clamping each axis independently.
            const radius_x = @min(rx orelse ry orelse 0, width / 2);
            const radius_y = @min(ry orelse rx orelse 0, height / 2);
            return contour(x, y, width, height, radius_x, radius_y, t, out);
        },
        .circle, .ellipse => {
            const x = try length(tag, "cx") orelse 0;
            const y = try length(tag, "cy") orelse 0;
            const rx = try length(tag, if (shape == .circle) "r" else "rx");
            const ry = if (shape == .circle) rx else try length(tag, "ry");
            // A missing radius follows the other one, as for a rounded rect.
            const radius_x = rx orelse ry orelse 0;
            const radius_y = ry orelse radius_x;
            const top = try contour(
                x - radius_x,
                y - radius_y,
                2 * radius_x,
                2 * radius_y,
                radius_x,
                radius_y,
                t,
                out,
            );
            if (use == .fill or top.len == 0) return top;
            // Dashes start on the right, a quarter further than for a rounded rect.
            const quarters = out[1..5];
            out[0] = .{ .move = quarters[0].cubic.to };
            mem.rotate(Command, quarters, 1);
            return top;
        },
    }
}

pub fn length(tag: Tag, name: []const u8) !?f64 {
    const raw = tag.get(name) orelse return null;
    const value = mem.trim(u8, raw, whitespace);
    const result = try number(mem.cutSuffix(u8, value, "px") orelse value);
    return result;
}

fn number(text: []const u8) !f64 {
    const value = Transform.number(text) orelse return error.InvalidShape;
    if (@abs(value) > raster.coordinate_max) return error.InvalidShape;
    return value;
}

fn parsePoints(text: []const u8, t: Transform, out: []Command) ![]const Command {
    var input: Input = .{ .rest = text };
    var count: usize = 0;
    input.space();
    while (input.rest.len != 0) {
        const pair = input.pair() catch return error.InvalidShape;
        if (count >= out.len) return error.PathCapacity;
        const p = try t.apply(pair[0], pair[1]);
        out[count] = if (count == 0) .{ .move = p } else .{ .line = p };
        count += 1;
        input.space();
    }
    if (count == 0) return out[0..0];
    if (count == out.len) return error.PathCapacity;
    out[count] = .close;
    return out[0 .. count + 1];
}

fn corner(t: Transform, a: [2]f64, b: [2]f64, end: [2]f64) !Command {
    return .{ .cubic = .{
        .control1 = try t.apply(a[0], a[1]),
        .control2 = try t.apply(b[0], b[1]),
        .to = try t.apply(end[0], end[1]),
    } };
}

fn contour(
    left: f64,
    top: f64,
    width: f64,
    height: f64,
    rx: f64,
    ry: f64,
    t: Transform,
    out: []Command,
) ![]const Command {
    if (rx < 0 or ry < 0) return error.InvalidShape;
    const right = left + width;
    const bottom = top + height;
    if (@max(@abs(left), @abs(right), @abs(top), @abs(bottom)) > raster.coordinate_max)
        return error.InvalidShape;
    if (left == right or top == bottom) return out[0..0];
    if (rx == 0 or ry == 0) {
        if (out.len < 5) return error.PathCapacity;
        out[0..5].* = .{
            .{ .move = try t.apply(left, top) },     .{ .line = try t.apply(right, top) },
            .{ .line = try t.apply(right, bottom) }, .{ .line = try t.apply(left, bottom) },
            .close,
        };
        return out[0..5];
    }

    // Tangent handles of length 4/3 tan(pi/8) put each cubic midpoint on the ellipse.
    const inset = 1 - 4.0 / 3.0 * (@sqrt(2.0) - 1);
    const dx = rx * inset;
    const dy = ry * inset;
    const x0 = left + rx;
    const x1 = x0 + (width - 2 * rx);
    const y0 = top + ry;
    const y1 = y0 + (height - 2 * ry);
    const horizontal: usize = @intFromBool(x0 < x1);
    const vertical: usize = @intFromBool(y0 < y1);
    const count = 6 + 2 * (horizontal + vertical);
    if (out.len < count) return error.PathCapacity;
    var path: std.ArrayList(Command) = .initBuffer(out);
    path.appendAssumeCapacity(.{ .move = try t.apply(x0, top) });
    if (x0 < x1) path.appendAssumeCapacity(.{ .line = try t.apply(x1, top) });
    path.appendAssumeCapacity(try corner(
        t,
        .{ right - dx, top },
        .{ right, top + dy },
        .{ right, y0 },
    ));
    if (y0 < y1) path.appendAssumeCapacity(.{ .line = try t.apply(right, y1) });
    path.appendAssumeCapacity(try corner(
        t,
        .{ right, bottom - dy },
        .{ right - dx, bottom },
        .{ x1, bottom },
    ));
    if (x0 < x1) path.appendAssumeCapacity(.{ .line = try t.apply(x0, bottom) });
    path.appendAssumeCapacity(try corner(
        t,
        .{ left + dx, bottom },
        .{ left, bottom - dy },
        .{ left, y1 },
    ));
    if (y0 < y1) path.appendAssumeCapacity(.{ .line = try t.apply(left, y0) });
    path.appendAssumeCapacity(try corner(
        t,
        .{ left, top + dy },
        .{ left + dx, top },
        .{ x0, top },
    ));
    path.appendAssumeCapacity(.close);
    std.debug.assert(path.items.len == count);
    return path.items;
}

fn parse(name: []const u8, attributes: []const Attribute, out: []Command) ![]const Command {
    return emit(.{ .name = name, .attributes = attributes }, .{}, .fill, out);
}

fn point(x: f32, y: f32) raster.Point {
    return .{ .x = x, .y = y };
}

test "rect copies ry before clamping, and explicit zero makes square corners" {
    var out: [10]Command = undefined;
    var attrs = [_]Attribute{
        .{ .name = "width", .value = "12px" },
        .{ .name = "height", .value = "4" },
        .{ .name = "ry", .value = "3" },
        .{ .name = "rx", .value = "0" },
    };
    const rounded = try parse("rect", attrs[0..3], &out);
    try testing.expectEqual(8, rounded.len);
    try testing.expectEqual(point(3, 0), rounded[0].move);
    try testing.expectEqual(point(12, 2), rounded[2].cubic.to);
    const square = try parse("rect", &attrs, out[0..5]);
    try testing.expectEqual(point(12, 4), square[2].line);
    try testing.expect(square[4] == .close);
    attrs[3].value = "1";
    attrs[2].value = "1.5";
    try testing.expectError(error.PathCapacity, parse("rect", &attrs, out[0..9]));
    try testing.expectEqual(10, (try parse("rect", &attrs, &out)).len);
}

test "circle and asymmetric ellipse fill in user coordinates" {
    var out: [6]Command = undefined;
    const attrs = [_]Attribute{
        .{ .name = "cx", .value = " 4px " },
        .{ .name = "cy", .value = "+3" },
        .{ .name = "r", .value = "3" },
        .{ .name = "rx", .value = "4" },
        .{ .name = "ry", .value = "2" },
        .{ .name = "transform", .value = "scale(2)" },
    };
    const circle = try parse("circle", &attrs, &out);
    try testing.expectEqual(point(7, 3), circle[1].cubic.to);
    try testing.expectApproxEqAbs(@as(f32, 5.65685), circle[1].cubic.control1.x, 0.00001);
    // Without ry, an ellipse is a circle, as in SVG 2.
    const round = try parse("ellipse", attrs[0..4], &out);
    try testing.expectEqual(point(4, 7), round[2].cubic.to);
    const ellipse = try parse("ellipse", &attrs, &out);
    var scratch: raster.Scratch = undefined;
    var pixels: [48]u8 = undefined;
    try raster.fill(
        &scratch,
        ellipse,
        .nonzero,
        .{ .width = 8, .height = 6, .stride = 8, .pixels = &pixels },
    );
    try testing.expectEqual(0, pixels[3]);
    try testing.expectEqual(255, pixels[2 * 8 + 3]);
    try testing.expect(pixels[2 * 8 + 7] > 200);
}

test "polygon and polyline accept comma-wsp and reserve a close command" {
    var out: [4]Command = undefined;
    const attrs = [_]Attribute{.{ .name = "points", .value = " -.5,2  3 ,\t4,5e1\n+6 " }};
    for ([_][]const u8{ "polygon", "polyline" }) |name| {
        try testing.expectError(error.PathCapacity, parse(name, &attrs, out[0..3]));
        const path = try parse(name, &attrs, &out);
        try testing.expectEqual(point(-0.5, 2), path[0].move);
        try testing.expectEqual(point(3, 4), path[1].line);
        try testing.expectEqual(point(50, 6), path[2].line);
        try testing.expect(path[3] == .close);
    }
    const joined = [_]Attribute{.{ .name = "points", .value = "10-5.5.5-1e1+2,3" }};
    const tight = try parse("polygon", &joined, &out);
    try testing.expectEqual(point(10, -5.5), tight[0].move);
    try testing.expectEqual(point(0.5, -10), tight[1].line);
    try testing.expectEqual(point(2, 3), tight[2].line);
    for ([_][]const u8{ ",1 2", "1,,2", "1 2,", "1 2 3", "1 2 , ,3 4", "1-2-3", "1 2e" }) |bad| {
        const invalid = [_]Attribute{.{ .name = "points", .value = bad }};
        try testing.expectError(error.InvalidShape, parse("polygon", &invalid, &out));
    }
}

test "reject invalid lengths and out-of-range extrema even with bounded inputs" {
    var out: [6]Command = undefined;
    for ([_][]const u8{
        "-1",
        "1%",
        "2em",
        "4 px",
        "NaN",
        "1e999",
        "0x1",
        "1_0",
        "1048577",
    }) |bad| {
        const invalid = [_]Attribute{.{ .name = "r", .value = bad }};
        try testing.expectError(error.InvalidShape, parse("circle", &invalid, &out));
    }
    var attrs = [_]Attribute{
        .{ .name = "cx", .value = "1048575" },
        .{ .name = "r", .value = "2" },
    };
    try testing.expectError(error.InvalidShape, parse("circle", &attrs, &out));
    attrs[1].value = "1";
    try testing.expectEqual(6, (try parse("circle", &attrs, &out)).len);
    attrs[1].value = "0";
    try testing.expectEqual(0, (try parse("circle", &attrs, out[0..0])).len);
}
