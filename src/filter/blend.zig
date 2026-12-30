//! The blend modes of Compositing and Blending Level 1.

const std = @import("std");
const print = std.debug.print;
const testing = std.testing;

const Pixel = @import("../Layer.zig").Pixel;
const pixel = @import("pixel.zig");
const Color = pixel.Color;

/// With the names that CSS gives them.
pub const Mode = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    @"color-dodge",
    @"color-burn",
    @"hard-light",
    @"soft-light",
    difference,
    exclusion,
    hue,
    saturation,
    color,
    luminosity,
    /// Only for mix-blend-mode. feBlend does not have it.
    @"plus-lighter",
};

/// Put pixels over others in a blend mode where the mask shows them, or
/// everywhere, like Layer.composite.
pub fn blend(
    mode: Mode,
    backdrop: []Pixel,
    source: []const Pixel,
    levels: ?[]const u8,
    opacity: f32,
) void {
    switch (mode) {
        inline else => |m| for (backdrop, source, 0..) |*b, s, i| {
            const level = if (levels) |l| l[i] else 255;
            if (s[3] == 0 or level == 0) continue;
            const shown: Color = @splat(@as(f32, @floatFromInt(level)) / 255 * opacity);
            const color = pixel.load(s) * shown;
            b.* = pixel.store(if (b[3] == 0) color else over(m, pixel.load(b.*), color));
        },
    }
}

/// One pixel of the source over one of the backdrop, premultiplied like the result.
pub fn over(comptime mode: Mode, backdrop: Color, source: Color) Color {
    if (mode == .@"plus-lighter") return @min(backdrop + source, pixel.one);
    const plain = source + backdrop * (pixel.one - pixel.alpha(source));
    if (mode == .normal) return plain;
    const both = pixel.alpha(source) * pixel.alpha(backdrop);
    const mixed = mix(mode, pixel.unpremultiply(backdrop), pixel.unpremultiply(source));
    // Where both are opaque the mixed color replaces the source's.
    const result = plain + both * mixed - source * pixel.alpha(backdrop);
    return .{ result[0], result[1], result[2], plain[3] };
}

/// B(Cb, Cs) of the standard, on colors that are not premultiplied. Alpha is meaningless.
fn mix(comptime mode: Mode, b: Color, s: Color) Color {
    const two: Color = @splat(2);
    const half: Color = @splat(0.5);
    return switch (mode) {
        .normal, .@"plus-lighter" => comptime unreachable,
        .multiply => b * s,
        .screen => b + s - b * s,
        .overlay => mix(.@"hard-light", s, b),
        .darken => @min(b, s),
        .lighten => @max(b, s),
        .@"color-dodge" => @select(
            f32,
            b <= pixel.zero,
            pixel.zero,
            @select(f32, s >= pixel.one, pixel.one, @min(pixel.one, b / (pixel.one - s))),
        ),
        .@"color-burn" => @select(
            f32,
            b >= pixel.one,
            pixel.one,
            @select(
                f32,
                s <= pixel.zero,
                pixel.zero,
                pixel.one - @min(pixel.one, (pixel.one - b) / s),
            ),
        ),
        .@"hard-light" => @select(
            f32,
            s <= half,
            b * two * s,
            mix(.screen, b, two * s - pixel.one),
        ),
        .@"soft-light" => soft: {
            const four: Color = @splat(4);
            const low = ((@as(Color, @splat(16)) * b - @as(Color, @splat(12))) * b + four) * b;
            const d = @select(f32, b <= @as(Color, @splat(0.25)), low, @sqrt(b));
            break :soft @select(
                f32,
                s <= half,
                b - (pixel.one - two * s) * b * (pixel.one - b),
                b + (two * s - pixel.one) * (d - b),
            );
        },
        .difference => @abs(b - s),
        .exclusion => b + s - two * b * s,
        .hue => withLuminosity(withSaturation(s, saturation(b)), luminosity(b)),
        .saturation => withLuminosity(withSaturation(b, saturation(s)), luminosity(b)),
        .color => withLuminosity(s, luminosity(b)),
        .luminosity => withLuminosity(b, luminosity(s)),
    };
}

fn luminosity(c: Color) f32 {
    return 0.11 * c[0] + 0.59 * c[1] + 0.3 * c[2];
}

fn largest(c: Color) f32 {
    return @max(c[0], c[1], c[2]);
}

fn smallest(c: Color) f32 {
    return @min(c[0], c[1], c[2]);
}

fn saturation(c: Color) f32 {
    return largest(c) - smallest(c);
}

fn withLuminosity(c: Color, target: f32) Color {
    const moved = c + @as(Color, @splat(target - luminosity(c)));
    const gray: Color = @splat(target);
    const low = smallest(moved);
    const high = largest(moved);
    // Pull a color that left the range toward its gray.
    if (low < 0) return gray + (moved - gray) * @as(Color, @splat(target / (target - low)));
    if (high > 1) return gray + (moved - gray) * @as(Color, @splat((1 - target) / (high - target)));
    return moved;
}

fn withSaturation(c: Color, target: f32) Color {
    const range = saturation(c);
    if (range == 0) return pixel.zero;
    return (c - @as(Color, @splat(smallest(c)))) * @as(Color, @splat(target / range));
}

test "each mode mixes opaque colors as the standard defines" {
    // Blue, green, red: 0.8, 0.4, 0.2 below 0.2, 0.6, 1.
    const backdrop = [_]Pixel{.{ 204, 102, 51, 255 }};
    const source = [_]Pixel{.{ 51, 153, 255, 255 }};
    const cases = [_]struct { Mode, [3]u8 }{
        .{ .normal, .{ 51, 153, 255 } },
        .{ .multiply, .{ 41, 61, 51 } },
        .{ .screen, .{ 214, 194, 255 } },
        .{ .overlay, .{ 173, 122, 102 } },
        .{ .darken, .{ 51, 102, 51 } },
        .{ .lighten, .{ 204, 153, 255 } },
        .{ .@"color-dodge", .{ 255, 255, 255 } },
        .{ .@"color-burn", .{ 0, 0, 51 } },
        .{ .@"hard-light", .{ 82, 133, 255 } },
        .{ .@"soft-light", .{ 180, 114, 114 } },
        .{ .@"plus-lighter", .{ 255, 255, 255 } },
        .{ .difference, .{ 153, 51, 204 } },
        .{ .exclusion, .{ 173, 133, 204 } },
        // Worked out by hand from Lum, Sat, SetSat and ClipColor.
        .{ .color, .{ 0, 82, 165 } },
        .{ .luminosity, .{ 255, 176, 136 } },
    };
    for (cases) |case| {
        var result = backdrop;
        blend(case[0], &result, &source, null, 1);
        errdefer print("{t}\n", .{case[0]});
        for (case[1], result[0][0..3]) |expected, actual| {
            try testing.expect(@abs(@as(i32, expected) - actual) <= 1);
        }
    }
}

test "a transparent side leaves the other one alone in every mode" {
    for (std.enums.values(Mode)) |mode| {
        var backdrop = [_]Pixel{ .{ 10, 20, 30, 40 }, .{ 0, 0, 0, 0 } };
        blend(mode, &backdrop, &.{ .{ 0, 0, 0, 0 }, .{ 1, 2, 3, 4 } }, null, 1);
        try testing.expectEqual([_]Pixel{ .{ 10, 20, 30, 40 }, .{ 1, 2, 3, 4 } }, backdrop);
    }
}

test "a mask and an opacity show part of the source" {
    var backdrop = [_]Pixel{ .{ 0, 0, 200, 255 }, .{ 0, 0, 200, 255 }, .{ 0, 0, 0, 0 } };
    const source: [3]Pixel = @splat(.{ 0, 0, 0, 255 });
    blend(.multiply, &backdrop, &source, &.{ 0, 255, 128 }, 0.5);
    try testing.expectEqual([_]Pixel{
        .{ 0, 0, 200, 255 }, .{ 0, 0, 100, 255 }, .{ 0, 0, 0, 64 },
    }, backdrop);
}
