//! Lights a surface whose height is the alpha of a picture.

const std = @import("std");
const math = std.math;
const testing = std.testing;

const Layer = @import("../Layer.zig");
const pixel = @import("pixel.zig");
const Color = pixel.Color;

const Vector = @Vector(3, f32);

pub const Source = union(enum) {
    /// Angles are in degrees.
    distant: struct { azimuth: f32 = 0, elevation: f32 = 0 },
    /// Across and down in pixels, and the height above it like `surface_scale`.
    point: [3]f32,
    spot: struct {
        position: [3]f32,
        points_at: [3]f32,
        exponent: f32 = 1,
        /// In degrees from the axis.
        cone: ?f32 = null,
    },
};

pub const Reflection = union(enum) {
    /// The constant.
    diffuse: f32,
    specular: struct { constant: f32 = 1, exponent: f32 = 1 },
};

// ast-grep-ignore: public-struct-field-default -- SVG lighting schema defaults
pub const Lighting = struct {
    source: Source,
    reflection: Reflection,
    /// The height where alpha is 1.
    surface_scale: f32 = 1,
    /// Pixels per unit of height, across and down. They differ on a
    /// layer that is stretched.
    scale: [2]f32 = .{ 1, 1 },
    /// Red, green and blue, in sRGB.
    color: [3]u8 = .{ 255, 255, 255 },
};

/// Writes to `out` between the corners `from` and `to`.
pub fn light(in: Layer, out: Layer, from: [2]usize, to: [2]usize, lighting: Lighting) void {
    const color = pixel.load(.{ lighting.color[2], lighting.color[1], lighting.color[0], 255 });
    const heights: Heights = .{
        .pixels = in.pixels,
        .width = in.box.width(),
        .height = in.box.height(),
        .scale = lighting.surface_scale / 255,
        .across = lighting.scale[0],
        .down = lighting.scale[1],
    };
    // From here on lengths are in units of height.
    const units: Vector = .{ 1 / lighting.scale[0], 1 / lighting.scale[1], 1 };
    const lamp: Lamp = .init(lighting.source, units);
    for (from[1]..to[1]) |y| {
        for (from[0]..to[0]) |x| {
            const height = heights.at(x, y) * heights.scale;
            const surface = Vector{ @floatFromInt(x), @floatFromInt(y), height } * units;
            const toward = lamp.toward(surface);
            const strength = lamp.strength(surface, toward);
            const normal = heights.normal(x, y);
            const result = switch (lighting.reflection) {
                .diffuse => |constant| diffuse: {
                    const amount = constant * dot(normal, toward) * strength;
                    break :diffuse color * @as(Color, @splat(amount));
                },
                .specular => |s| specular: {
                    const between = normalize(toward + Vector{ 0, 0, 1 });
                    const cosine = @max(dot(normal, between), 0);
                    const amount = s.constant * math.pow(f32, cosine, s.exponent) * strength;
                    break :specular color * @as(Color, @splat(amount));
                },
            };
            const alpha = switch (lighting.reflection) {
                .diffuse => 1,
                .specular => @max(result[0], result[1], result[2]),
            };
            const lit: Color = .{ result[0], result[1], result[2], alpha };
            out.pixels[y * out.box.width() + x] = pixel.store(lit);
        }
    }
}

const Lamp = struct {
    source: Source,
    units: Vector,
    position: Vector,
    /// Toward a distant light, or along a spot light's axis.
    direction: Vector,
    cone: f32,

    fn init(source: Source, units: Vector) Lamp {
        return .{
            .source = source,
            .units = units,
            .position = switch (source) {
                .distant => undefined,
                .point => |position| @as(Vector, position) * units,
                .spot => |s| @as(Vector, s.position) * units,
            },
            .direction = switch (source) {
                .distant => |d| direction: {
                    const azimuth = math.degreesToRadians(d.azimuth);
                    const elevation = math.degreesToRadians(d.elevation);
                    break :direction .{
                        @cos(azimuth) * @cos(elevation),
                        @sin(azimuth) * @cos(elevation),
                        @sin(elevation),
                    };
                },
                .point => undefined,
                .spot => |s| normalize(
                    (@as(Vector, s.points_at) - @as(Vector, s.position)) * units,
                ),
            },
            .cone = switch (source) {
                .spot => |s| if (s.cone) |angle| @cos(math.degreesToRadians(@abs(angle))) else -1,
                else => undefined,
            },
        };
    }

    fn toward(self: *const Lamp, surface: Vector) Vector {
        return switch (self.source) {
            .distant => self.direction,
            .point, .spot => normalize(self.position - surface),
        };
    }

    fn strength(self: *const Lamp, surface: Vector, to_light: Vector) f32 {
        const spot = switch (self.source) {
            .spot => |s| s,
            else => return 1,
        };
        const cosine = -dot(to_light, self.direction);
        if (cosine <= 0) return 0;
        const full = math.pow(f32, cosine, spot.exponent);
        if (spot.cone == null) return full;
        // How fast the cosine changes from pixel to pixel tells how many of
        // them lie between this one and the edge, which smooths it.
        const across = (self.direction + to_light * @as(Vector, @splat(cosine))) * self.units;
        const distance = self.position - surface;
        const slope = across[0] * across[0] + across[1] * across[1];
        const change = @sqrt(slope / dot(distance, distance));
        const inside = (cosine - self.cone) / @max(change, 1e-12);
        return full * @min(@max(inside + 0.5, 0), 1);
    }
};

const Heights = struct {
    pixels: []const Layer.Pixel,
    width: usize,
    height: usize,
    scale: f32,
    across: f32,
    down: f32,

    fn at(self: *const Heights, x: usize, y: usize) f32 {
        return @floatFromInt(self.pixels[y * self.width + x][3]);
    }

    /// By Sobel's filter. At the edges it takes the rows and columns that
    /// exist, which gives the kernels that the standard lists for them.
    fn normal(self: *const Heights, x: usize, y: usize) Vector {
        const left = x -| 1;
        const right = @min(x + 1, self.width - 1);
        const top = y -| 1;
        const bottom = @min(y + 1, self.height - 1);
        const above: f32 = if (top < y) 1 else 0;
        const below: f32 = if (bottom > y) 1 else 0;
        const before: f32 = if (left < x) 1 else 0;
        const after: f32 = if (right > x) 1 else 0;
        const dx = above * (self.at(right, top) - self.at(left, top)) +
            2 * (self.at(right, y) - self.at(left, y)) +
            below * (self.at(right, bottom) - self.at(left, bottom));
        const dy = before * (self.at(left, bottom) - self.at(left, top)) +
            2 * (self.at(x, bottom) - self.at(x, top)) +
            after * (self.at(right, bottom) - self.at(right, top));
        if (dx == 0 and dy == 0) return .{ 0, 0, 1 };
        // Twice the slope, as the standard has it.
        const rows = 2 + above + below;
        const columns = 2 + before + after;
        const across = 2 * self.across * self.scale / (rows * @max(before + after, 1));
        const down = 2 * self.down * self.scale / (columns * @max(above + below, 1));
        return normalize(.{ -dx * across, -dy * down, 1 });
    }
};

fn dot(a: Vector, b: Vector) f32 {
    return @reduce(.Add, a * b);
}

fn normalize(v: Vector) Vector {
    const length = @sqrt(dot(v, v));
    if (length == 0) return v;
    return v / @as(Vector, @splat(length));
}

test "a flat surface reflects by elevation, and a slope faces its light" {
    var flat: [9]Layer.Pixel = @splat(@splat(255));
    var out: [9]Layer.Pixel = undefined;
    const target = pixel.testLayer(&out, 3);
    light(pixel.testLayer(&flat, 3), target, .{ 0, 0 }, .{ 3, 3 }, .{
        .source = .{ .distant = .{ .azimuth = 77, .elevation = 30 } },
        .reflection = .{ .diffuse = 1 },
        .color = .{ 255, 0, 100 },
    });
    for (out) |p| try testing.expectEqual([4]u8{ 50, 0, 128, 255 }, p);

    // It rises to the right by one pixel each, so it faces left.
    var slope: [9]Layer.Pixel = undefined;
    for (&slope, 0..) |*p, i| p[3] = @intCast(i % 3);
    for ([_]f32{ 0, 180 }, [_]u8{ 0, 228 }) |azimuth, expected| {
        light(pixel.testLayer(&slope, 3), target, .{ 0, 0 }, .{ 3, 3 }, .{
            .source = .{ .distant = .{ .azimuth = azimuth } },
            .reflection = .{ .diffuse = 1 },
            .surface_scale = 255,
        });
        // 2 / sqrt(5) of the light at every pixel, edges and corners included.
        for (out) |p| try testing.expectEqual(expected, p[0]);
    }
}
