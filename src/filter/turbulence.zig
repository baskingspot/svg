//! Perlin noise. The standard defines it by a program, down to the random numbers.

const std = @import("std");
const math = std.math;
const testing = std.testing;

const Layer = @import("../Layer.zig");
const pixel = @import("pixel.zig");

/// Red, green, blue and alpha, the order of the random numbers.
const Channels = @Vector(4, f32);

// ast-grep-ignore: public-struct-field-default -- SVG feTurbulence schema defaults
pub const Turbulence = struct {
    kind: enum { turbulence, fractal_noise } = .turbulence,
    /// Per pixel. A negative one makes no noise at all.
    frequency: [2]f64,
    octaves: u32 = 1,
    seed: i32 = 0,
    /// Makes opposite edges of the effect's region meet.
    stitch: bool = false,
    /// Where the origin of user space is.
    origin: [2]f64 = .{ 0, 0 },
};

/// What more of them add rounds to nothing.
pub const octaves_max = 12;

/// Shifts the lattice to keep it positive.
const shift = 4096;

/// Writes to `out`, which is transparent, between the corners `from` and `to`. The numbers in
/// `tile` are x, y, width and height, relative to the layer like the origin.
pub fn turbulence(out: Layer, from: [2]usize, to: [2]usize, tile: [4]f64, t: Turbulence) void {
    if (t.frequency[0] < 0 or t.frequency[1] < 0) return;
    const lattice: Lattice = .init(t.seed);
    var axes: [2]Axis = undefined;
    for (&axes, t.frequency, 0..) |*axis, frequency, i| {
        axis.* = .init(frequency, t.stitch, tile[i] - t.origin[i], tile[i + 2]);
    }
    for (from[1]..to[1]) |y| {
        const point_y = @as(f64, @floatFromInt(y)) - t.origin[1];
        for (from[0]..to[0]) |x| {
            const point_x = @as(f64, @floatFromInt(x)) - t.origin[0];
            var sum: Channels = @splat(0);
            var scale: f32 = 1;
            for (0..@min(t.octaves, octaves_max)) |octave| {
                const cell_x = axes[0].cell(point_x, octave);
                const cell_y = axes[1].cell(point_y, octave);
                const noise = lattice.noise(cell_x, cell_y);
                const part = if (t.kind == .turbulence) @abs(noise) else noise;
                sum += part * @as(Channels, @splat(scale));
                scale *= 0.5;
            }
            const half: Channels = @splat(0.5);
            const color = if (t.kind == .turbulence) sum else sum * half + half;
            const clamped = @min(@max(color, pixel.zero), pixel.one);
            out.pixels[y * out.box.width() + x] = pixel.store(pixel.premultiply(
                .{ clamped[2], clamped[1], clamped[0], clamped[3] },
            ));
        }
    }
}

/// The two lattice lines around a point, and how far it is past the first.
const Cell = struct { first: u8, second: u8, past: f32 };

const Axis = struct {
    frequency: f64,
    stitch: ?struct { width: f64, wrap: f64 },

    fn init(frequency: f64, stitch: bool, start: f64, size: f64) Axis {
        if (!stitch) return .{ .frequency = frequency, .stitch = null };
        // Fit a whole number of cells, by the smaller change in proportion.
        const cells = size * frequency;
        const low = @floor(cells);
        const high = @ceil(cells);
        const width = if (cells == 0) 0 else if (cells / low < high / cells) low else high;
        const adjusted = width / size;
        return .{
            .frequency = adjusted,
            .stitch = .{ .width = width, .wrap = @trunc(start * adjusted + shift + width) },
        };
    }

    fn cell(self: *const Axis, point: f64, octave: usize) Cell {
        const scale: f64 = @floatFromInt(@as(u32, 1) << @intCast(octave));
        const position = point * self.frequency * scale + shift;
        const floor = @floor(position);
        var first = floor;
        var second = floor + 1;
        if (self.stitch) |s| {
            const width = s.width * scale;
            const wrap = (s.wrap - shift) * scale + shift;
            if (first >= wrap) first -= width;
            if (second >= wrap) second -= width;
        }
        return .{
            .first = line(first),
            .second = line(second),
            .past = @floatCast(position - floor),
        };
    }

    fn line(position: f64) u8 {
        return @truncate(@as(u64, @bitCast(math.lossyCast(i64, position))));
    }
};

const Lattice = struct {
    selector: [512]u8,
    x: [256][4]f32,
    y: [256][4]f32,

    fn init(seed: i32) Lattice {
        var random: Random = .init(seed);
        var self: Lattice = undefined;
        for (0..4) |channel| {
            var i: usize = 0;
            while (i < 256) {
                const x = random.offset();
                const y = random.offset();
                const length = @sqrt(x * x + y * y);
                // The standard now also redraws vectors longer than 1. SVG 1.1
                // did not, and resvg and the browsers still draw its noise.
                if (length == 0) continue;
                self.x[i][channel] = @floatCast(x / length);
                self.y[i][channel] = @floatCast(y / length);
                i += 1;
            }
        }
        const selector = self.selector[0..256];
        for (selector, 0..) |*out, i| out.* = @intCast(i);
        var i: usize = 255;
        while (i > 0) : (i -= 1) {
            std.mem.swap(u8, &selector[i], &selector[@intCast(@mod(random.next(), 256))]);
        }
        @memcpy(self.selector[256..], selector);
        return self;
    }

    fn noise(self: *const Lattice, x: Cell, y: Cell) Channels {
        const i: usize = self.selector[x.first];
        const j: usize = self.selector[x.second];
        const top = mix(
            curve(x.past),
            self.slope(self.selector[i + y.first], x.past, y.past),
            self.slope(self.selector[j + y.first], x.past - 1, y.past),
        );
        const bottom = mix(
            curve(x.past),
            self.slope(self.selector[i + y.second], x.past, y.past - 1),
            self.slope(self.selector[j + y.second], x.past - 1, y.past - 1),
        );
        return mix(curve(y.past), top, bottom);
    }

    fn slope(self: *const Lattice, i: u8, x: f32, y: f32) Channels {
        return @as(Channels, self.x[i]) * @as(Channels, @splat(x)) +
            @as(Channels, self.y[i]) * @as(Channels, @splat(y));
    }

    fn curve(t: f32) f32 {
        return t * t * (3 - 2 * t);
    }

    fn mix(t: f32, a: Channels, b: Channels) Channels {
        return a + @as(Channels, @splat(t)) * (b - a);
    }
};

/// Park and Miller's generator.
const Random = struct {
    state: i64,

    const modulus = math.maxInt(i32);

    fn init(seed: i32) Random {
        const s: i64 = seed;
        return .{ .state = if (s <= 0) -@rem(s, modulus - 1) + 1 else @min(s, modulus - 1) };
    }

    fn next(self: *Random) i64 {
        self.state = @mod(self.state * 16807, modulus);
        return self.state;
    }

    fn offset(self: *Random) f64 {
        return @as(f64, @floatFromInt(@mod(self.next(), 512) - 256)) / 256;
    }
};

test "the generator passes the standard's check" {
    var random: Random = .init(1);
    for (0..9999) |_| _ = random.next();
    try testing.expectEqual(1043618065, random.next());
}

test "stitched noise continues across the opposite edge" {
    // Tiles are drawn alone, so the last column of one meets the first of the next.
    const width = 40;
    var pixels: [width * 8]Layer.Pixel = undefined;
    const out = pixel.testLayer(&pixels, width);
    var worst: [2]u32 = @splat(0);
    for ([_]bool{ false, true }, &worst) |stitch, *difference| {
        turbulence(out, .{ 0, 0 }, .{ width, 8 }, .{ 0, 0, width, 8 }, .{
            .kind = .fractal_noise,
            .frequency = .{ 0.06, 0.06 },
            .octaves = 2,
            .stitch = stitch,
        });
        for (0..8) |y| {
            const last = pixels[y * width + width - 1][3];
            const first = pixels[y * width][3];
            difference.* = @max(difference.*, @abs(@as(i32, last) - first));
        }
    }
    try testing.expect(worst[1] < 20);
    try testing.expect(worst[0] > 30);
}

test "extreme numbers are harmless" {
    var pixels: [4 * 4]Layer.Pixel = undefined;
    const out = pixel.testLayer(&pixels, 4);
    for ([_]f64{ 0, 1e-300, 1e300 }) |frequency| {
        for ([_]bool{ false, true }) |stitch| {
            turbulence(out, .{ 0, 0 }, .{ 4, 4 }, .{ -1e9, 0, 4e9, 1 }, .{
                .frequency = .{ frequency, 0.1 },
                .octaves = math.maxInt(u32),
                .seed = math.minInt(i32),
                .stitch = stitch,
                .origin = .{ 1e300, -1e9 },
            });
        }
    }
}
