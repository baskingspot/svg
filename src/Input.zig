//! Lists of numbers as SVG writes them, in paths, points, transforms and view boxes.
//! Numbers can run together (1.2.3, 1e-2-3), and each arc flag takes one byte.

const std = @import("std");
const math = std.math;

const Input = @This();

pub const Vec = @Vector(2, f64);
/// Half an ulp above floatMax(f32) is the first magnitude that rounds to infinity.
pub const overflow: f64 = 0x1.ffffffp127;

rest: []const u8,
comma_allowed: bool = false,

pub fn space(in: *Input) void {
    in.rest = std.mem.trimStart(u8, in.rest, " \t\r\n");
}

pub fn take(in: *Input, bytes: []const u8) bool {
    if (in.rest.len == 0 or std.mem.findScalar(u8, bytes, in.rest[0]) == null) return false;
    in.rest = in.rest[1..];
    return true;
}

pub fn separator(in: *Input) void {
    in.space();
    if (in.comma_allowed and in.take(",")) in.space();
    in.comma_allowed = true;
}

pub fn flag(in: *Input) !bool {
    in.separator();
    if (in.take("0")) return false;
    if (in.take("1")) return true;
    return error.InvalidNumber;
}

fn digits(in: *Input) usize {
    const before = in.rest.len;
    while (in.rest.len != 0 and std.ascii.isDigit(in.rest[0])) in.rest = in.rest[1..];
    return before - in.rest.len;
}

// Bytes of one number, without checking its size.
fn token(in: *Input) ![]const u8 {
    in.separator();
    const start = in.rest;
    _ = in.take("+-");
    var count = in.digits();
    if (in.take(".")) count += in.digits();
    if (count == 0) return error.InvalidNumber;
    if (in.take("eE")) {
        _ = in.take("+-");
        if (in.digits() == 0) return error.InvalidNumber;
    }
    return start[0 .. start.len - in.rest.len];
}

pub fn number(in: *Input) !f64 {
    const value = std.fmt.parseFloat(f64, try in.token()) catch return error.InvalidNumber;
    return if (math.isFinite(value)) value else error.InvalidNumber;
}

/// A number that fits an f32 too, as positions must. One that doesn't is well
/// written, so tell it from a mistake.
pub fn coordinate(in: *Input) !f64 {
    const bytes = try in.token();
    const value = std.fmt.parseFloat(f64, bytes) catch return error.InvalidNumber;
    // Decimals on both sides of the f32 cutoff round to the same f64.
    // Resolve that tie directly and keep the nearest in-range coordinate.
    if (@abs(value) == overflow) {
        const rounded = std.fmt.parseFloat(f32, bytes) catch return error.InvalidNumber;
        if (math.isFinite(rounded)) return math.nextAfter(f64, value, 0);
    }
    if (!(@abs(value) < overflow)) return error.Overflow;
    return value;
}

pub fn pair(in: *Input) !Vec {
    const x = try in.coordinate();
    return .{ x, try in.coordinate() };
}
