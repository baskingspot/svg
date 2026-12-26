//! The filters of a group in the tree. Their lengths are in the units of the
//! group's children until a size to draw at is known. FilterBuilder.zig reads them
//! from a document and Renderer.zig applies them.

const std = @import("std");
const math = std.math;
const testing = std.testing;

const filter = @import("filter.zig");
const Rect = @import("Layer.zig").Rect;
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");
const Box = Tree.Box;

pub const Filter = struct {
    /// It shows nothing outside of this.
    region: Box,
    effects: []const Effect,

    /// The pixels of the region at an upright scale. As in resvg, the corner
    /// rounds down and the size up, which can lose the last column it touches.
    pub fn pixels(self: *const Filter, t: Transform) ?Rect {
        const x: f64 = @floor(near(t.a * self.region.left + t.e));
        const y: f64 = @floor(near(t.d * self.region.top + t.f));
        return .around(.{
            .left = x,
            .top = y,
            .right = x + near(t.a * self.region.width()),
            .bottom = y + near(t.d * self.region.height()),
        });
    }
};

pub const Effect = struct {
    kind: union(enum) {
        /// With lengths in user units, but without an image.
        pixels: filter.Effect.Kind,
        /// Part of the document, with its origin at the corner of the region.
        picture: *const Tree.Group,
    },
    region: Box,
    color_space: filter.ColorSpace,

    pub fn pixels(self: *const Effect, t: Transform) ?Rect {
        const box = self.region.map(t);
        if (!(self.region.hasArea())) return null;
        return .around(.{
            .left = near(box.left),
            .top = near(box.top),
            .right = near(box.right),
            .bottom = near(box.bottom),
        });
    }
};

/// Without the traces that calculations leave in the last digits, which would
/// push an edge between two pixels into the next one.
fn near(x: f64) f64 {
    return @as(f32, @floatCast(x));
}

/// Around what a list of filters can show. It has at least one.
pub fn around(filters: []const Filter) Box {
    var box = filters[0].region;
    for (filters[1..]) |f| box = box.join(f.region);
    return box;
}

/// An effect in user units as one in pixels. The transform neither turns nor mirrors.
pub fn scaled(kind: filter.Effect.Kind, t: Transform) filter.Effect.Kind {
    const x: f32 = @floatCast(t.a);
    const y: f32 = @floatCast(t.d);
    var result = kind;
    switch (result) {
        .blend, .color_matrix, .component_transfer, .composite, .convolve_matrix => {},
        .flood, .image, .merge, .tile => {},
        .lighting => |*e| {
            // Heights have no direction on the canvas, so they stay as they are.
            const lighting = &e.lighting;
            lighting.scale = .{ x, y };
            switch (lighting.source) {
                .distant => {},
                .point => |*p| place(p, t),
                .spot => |*spot| {
                    place(&spot.position, t);
                    place(&spot.points_at, t);
                },
            }
        },
        .displacement_map => |*e| stretch(&e.scale, x, y),
        .drop_shadow => |*e| {
            stretch(&e.offset, x, y);
            stretch(&e.deviation, x, y);
        },
        .gaussian_blur => |*e| stretch(&e.deviation, x, y),
        .morphology => |*e| stretch(&e.radius, x, y),
        .offset => |*e| stretch(&e.by, x, y),
        .turbulence => |*e| {
            e.frequency = .{ e.frequency[0] / t.a, e.frequency[1] / t.d };
            e.origin = .{ t.e, t.f };
        },
    }
    return result;
}

fn stretch(pair: *[2]f32, x: f32, y: f32) void {
    pair.* = .{ pair[0] * x, pair[1] * y };
}

fn place(point: *[3]f32, t: Transform) void {
    point[0] = @floatCast(t.a * point[0] + t.e);
    point[1] = @floatCast(t.d * point[1] + t.f);
}

test "regions ignore traces of rounding" {
    const region: Box = .{
        .left = 3.9999999999,
        .top = 0.5,
        .right = 20.0000000001,
        .bottom = 2.6,
    };
    const whole: Filter = .{ .region = region, .effects = &.{} };
    const part: Effect = .{
        .kind = .{ .pixels = .{ .flood = .{ .color = @splat(0) } } },
        .region = region,
        .color_space = .srgb,
    };
    const down: Transform = .{ .f = 0.45 };
    var expected: Rect = .{ .left = 4, .top = 0, .right = 20, .bottom = 3 };
    try testing.expectEqual(expected, whole.pixels(.{}));
    try testing.expectEqual(expected, whole.pixels(down));
    // Only a subregion covers all pixels that it touches.
    expected.bottom = 4;
    try testing.expectEqual(expected, part.pixels(down));
}
