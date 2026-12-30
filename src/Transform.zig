//! SVG affine matrices in column-vector order. Keep f64 precision until rasterization.

const std = @import("std");
const math = std.math;

const Transform = @This();

// ast-grep-ignore: public-struct-field-default -- affine options: identity coefficients
a: f64 = 1,
// ast-grep-ignore: public-struct-field-default -- affine options: identity coefficients
b: f64 = 0,
// ast-grep-ignore: public-struct-field-default -- affine options: identity coefficients
c: f64 = 0,
// ast-grep-ignore: public-struct-field-default -- affine options: identity coefficients
d: f64 = 1,
// ast-grep-ignore: public-struct-field-default -- affine options: identity coefficients
e: f64 = 0,
// ast-grep-ignore: public-struct-field-default -- affine options: identity coefficients
f: f64 = 0,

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
