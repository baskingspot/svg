//! Pixels from a file that a document shows. Decoding needs the build option
//! `image`, and sampling follows resvg, down to which edges stay sharp.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const image = @import("image");
const options = @import("options");

const Layer = @import("Layer.zig");
const Pixel = Layer.Pixel;
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");

const Image = @This();

/// Where it shows, a rectangle without paint.
area: Tree.Path,
source: *const Source,
/// From pixels of the picture to the units of the area.
transform: Transform,
// ast-grep-ignore: public-struct-field-default -- SVG image schema: cubic smoothing
smoothing: Smoothing = .cubic,

pub const Smoothing = enum {
    /// Each pixel is a square with one color.
    none,
    linear,
    cubic,

    /// The value of image-rendering.
    pub fn parse(text: []const u8) ?Smoothing {
        const names: std.StaticStringMap(Smoothing) = comptime .initComptime(.{
            .{ "auto", .cubic },
            .{ "optimizeQuality", .cubic },
            .{ "high-quality", .cubic },
            .{ "smooth", .linear },
            .{ "optimizeSpeed", .none },
            .{ "crisp-edges", .none },
            .{ "pixelated", .none },
        });
        return names.get(text);
    }
};

/// The files that decode reads, by the names that the image package has for them.
pub const Format = enum {
    png,
    jpeg,
    gif,
    webp,

    pub fn detect(bytes: []const u8) ?Format {
        if (mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
        if (mem.startsWith(u8, bytes, "\xff\xd8\xff")) return .jpeg;
        if (mem.startsWith(u8, bytes, "GIF8")) return .gif;
        if (bytes.len >= 12 and mem.eql(u8, bytes[0..4], "RIFF") and
            mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
        return null;
    }
};

pub const Error = Allocator.Error || error{
    /// The build has no decoders, or the file needs what they lack.
    Unsupported,
    InvalidImage,
    LimitExceeded,
};

/// A small file can ask to go over all its pixels again for every few bytes.
const scans_max = 100;

/// What an image shows, before it has pixels.
pub const Source = struct {
    width: u31,
    height: u31,
    content: union(enum) {
        pixels: []Pixel,
        file: struct { format: Format, bytes: []const u8 },
    },

    /// Read the size of a file and keep the bytes, which have to last. The pixels
    /// count towards the limit even if they are broken.
    pub fn open(
        scratch: Allocator,
        format: Format,
        bytes: []const u8,
        pixels_max: *u64,
    ) Error!Source {
        if (!options.image) return error.Unsupported;
        if (format == .jpeg and mem.count(u8, bytes, "\xff\xda") > scans_max)
            return error.LimitExceeded;
        switch (format) {
            inline else => |f| {
                const Decoder = @field(image, @tagName(f)).Decoder;
                const decoder = try scratch.create(Decoder);
                defer scratch.destroy(decoder);
                var reader: Io.Reader = .fixed(bytes);
                decoder.* = .init(&reader, .{ .limits = .{ .max_pixels = pixels_max.* } });
                const config = decoder.decodeConfig() catch |err| return failure(err);
                if (config.width == 0 or config.height == 0) return error.InvalidImage;
                pixels_max.* -= @as(u64, config.width) * config.height;
                return .{
                    .width = math.cast(u31, config.width) orelse return error.InvalidImage,
                    .height = math.cast(u31, config.height) orelse return error.InvalidImage,
                    .content = .{ .file = .{ .format = format, .bytes = bytes } },
                };
            },
        }
    }

    pub fn area(source: *const Source) u64 {
        return @as(u64, source.width) * source.height;
    }

    /// Decode the first frame of a file. The caller frees the layer.
    pub fn decode(source: *const Source, gpa: Allocator) Error!Layer {
        if (!options.image) return error.Unsupported;
        const file = &source.content.file;
        switch (file.format) {
            inline else => |f| {
                const Decoder = @field(image, @tagName(f)).Decoder;
                // Free in reverse order, so that a fixed buffer can use the memory again.
                var layer: Layer = try .init(gpa, .{
                    .left = 0,
                    .top = 0,
                    .right = source.width,
                    .bottom = source.height,
                });
                errdefer layer.deinit(gpa);
                const decoder = try gpa.create(Decoder);
                defer gpa.destroy(decoder);
                var reader: Io.Reader = .fixed(file.bytes);
                decoder.* = .init(&reader, .{ .limits = .{ .max_pixels = source.area() } });
                const config = decoder.decodeConfig() catch |err| return failure(err);
                const work = try gpa.alloc(u8, config.work_len);
                defer gpa.free(work);
                const target = image.PixelBuffer.init(
                    mem.sliceAsBytes(layer.pixels),
                    .bgra8_premul,
                    config.width,
                    config.height,
                ) catch unreachable;
                const frame = decoder.decodeFrame(target, work) catch |err| return failure(err);
                if (frame == null) return error.InvalidImage;
                return layer;
            },
        }
    }
};

fn failure(err: anyerror) Error {
    return switch (err) {
        error.ImageTooLarge, error.TooManyFrames, error.WorkTooLarge => error.LimitExceeded,
        error.Unsupported => error.Unsupported,
        else => error.InvalidImage,
    };
}

/// Finds the colors for pixels of the canvas.
pub const Sampler = struct {
    picture: *const Layer,
    /// From the canvas to the picture.
    inverse: Transform,
    smoothing: Smoothing,

    /// The transform is that of the area, and the box of the picture starts at the
    /// origin. Null if the transform flattens the picture.
    pub fn init(shown: *const Image, picture: *const Layer, transform: Transform) ?Sampler {
        const inverse = transform.multiply(shown.transform).invert() orelse return null;
        // Without this a picture in its own size would blur.
        const slack = 1e-6;
        const is_moved = @abs(inverse.a - 1) < slack and @abs(inverse.b) < slack and
            @abs(inverse.c) < slack and @abs(inverse.d - 1) < slack;
        return .{
            .picture = picture,
            .inverse = inverse,
            .smoothing = if (is_moved) .none else shown.smoothing,
        };
    }

    /// About how much longer a pixel takes than one of a plain color, as measured.
    pub fn cost(self: *const Sampler) usize {
        return switch (self.smoothing) {
            .none => 3,
            .linear => 7,
            .cubic => 15,
        };
    }

    /// The colors from a pixel of the canvas to the right.
    pub fn row(self: *const Sampler, left: i32, y: i32, out: []Pixel) void {
        const t = self.inverse;
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        for (out, 0..) |*pixel, i| {
            const px = @as(f64, @floatFromInt(left)) + 0.5 + @as(f64, @floatFromInt(i));
            const u = t.a * px + t.c * py + t.e;
            const v = t.b * px + t.d * py + t.f;
            pixel.* = switch (self.smoothing) {
                .none => self.at(@floor(u), @floor(v)),
                .linear => self.mix(2, u, v),
                .cubic => self.mix(4, u, v),
            };
        }
    }

    fn at(self: *const Sampler, x: f64, y: f64) Pixel {
        const box = self.picture.box;
        return self.picture.pixels[inside(y, box.bottom) * box.width() + inside(x, box.right)];
    }

    /// The edge goes on outside.
    fn inside(x: f64, end: i32) usize {
        return @intFromFloat(@max(0, @min(x, @as(f64, @floatFromInt(end - 1)))));
    }

    /// Weigh `n` by `n` pixels around a point.
    fn mix(self: *const Sampler, comptime n: usize, u: f64, v: f64) Pixel {
        const Row = @Vector(4 * n, f32);
        const box = self.picture.box;
        const x, const across = span(n, u, box.right);
        const y, const down = span(n, v, box.bottom);
        const width = box.width();
        const is_within = x >= 0 and x + @as(i32, n) <= box.right;
        var rows: Row = @splat(0);
        for (down, 0..) |weight, j| {
            const line = clamped(y + @as(i32, @intCast(j)), box.bottom) * width;
            var pixels: [n]Pixel = undefined;
            if (is_within) {
                pixels = self.picture.pixels[line + @as(usize, @intCast(x)) ..][0..n].*;
            } else for (&pixels, 0..) |*pixel, i| {
                pixel.* = self.picture.pixels[line + clamped(x + @as(i32, @intCast(i)), box.right)];
            }
            const channels: @Vector(4 * n, u8) = @bitCast(pixels);
            rows += @as(Row, @floatFromInt(channels)) * @as(Row, @splat(weight));
        }
        const columns: [n]Color = @bitCast(rows);
        var sum: Color = @splat(0);
        for (across, columns) |weight, column| sum += column * @as(Color, @splat(weight));
        // The cubic goes beyond the colors that it mixes.
        const alpha: Color = @splat(@min(255, sum[3]));
        const color = @max(@as(Color, @splat(0)), @min(sum, alpha)) + @as(Color, @splat(0.5));
        return @as(@Vector(4, u8), @intFromFloat(color));
    }

    /// The first of `n` pixels around a point on one axis, and how much each counts.
    fn span(comptime n: usize, at_point: f64, end: i32) struct { i32, [n]f32 } {
        // Farther outside, all of them are the pixel at the edge. The conversion
        // only rounds down from numbers above zero.
        const margin = 3;
        const last: f64 = @floatFromInt(end + 2 * margin);
        const point = @max(0, @min(at_point - 0.5 + margin, last));
        const whole: i32 = @intFromFloat(point);
        const t: f32 = @floatCast(point - @as(f64, @floatFromInt(whole)));
        return .{ whole - margin - (@as(i32, n) / 2 - 1), weights(n, t) };
    }

    fn clamped(i: i32, end: i32) usize {
        return @intCast(@max(0, @min(i, end - 1)));
    }
};

const Color = @Vector(4, f32);

/// How much each pixel counts at a distance between the middle two.
fn weights(comptime n: usize, t: f32) [n]f32 {
    if (n == 2) return .{ 1 - t, t };
    const s = 1 - t;
    return .{ far(s), near(s), near(t), far(t) };
}

// Mitchell and Netravali's filter with B and C of 1/3. The distance to the
// pixel is 1 - t for the near ones and 2 - t for the far ones.

fn near(t: f32) f32 {
    return (1 + t * (9 + t * (27 - 21 * t))) / 18;
}

fn far(t: f32) f32 {
    return t * t * (7 * t - 6) / 18;
}

test "weights add up to one and are the same from both sides" {
    for ([_]f32{ 0, 0.25, 0.5, 0.9 }) |t| {
        const cubic: [4]f32 = weights(4, t);
        const back: [4]f32 = weights(4, 1 - t);
        try testing.expectApproxEqAbs(1, @reduce(.Add, @as(Color, cubic)), 1e-6);
        for (0..4) |i| try testing.expectApproxEqAbs(cubic[i], back[3 - i], 1e-6);
    }
    // Mitchell and Netravali, 1988: k(0) = 8/9, k(1) = 1/18, k(3/2) = -5/144.
    try testing.expectApproxEqAbs(8.0 / 9.0, weights(4, 0)[1], 1e-6);
    try testing.expectApproxEqAbs(1.0 / 18.0, weights(4, 0)[2], 1e-6);
    try testing.expectApproxEqAbs(-5.0 / 144.0, weights(4, 0.5)[0], 1e-6);
}
