//! Gaussian blur by Deriche's recursive filter. It costs the same at any
//! deviation and stays close to the curve, where box blurs come out too narrow.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Layer = @import("../Layer.zig");
const lines = @import("lines.zig");
const Bytes = lines.Bytes;
const testLayer = @import("pixel.zig").testLayer;

/// Colors that go through the sums together. With twice what a register holds,
/// all sums stay in registers and none has to wait for the one before.
const together = @min(lines.lanes, 2 * (std.simd.suggestVectorLength(f32) orelse 4));
const Floats = @Vector(together, f32);
const Complex = math.Complex(f64);

/// Deviations are in pixels. One that isn't positive leaves its axis alone.
pub fn blur(gpa: Allocator, layer: Layer, x: f32, y: f32) Allocator.Error!void {
    for ([_]lines.Axis{ .x, .y }, [_]f32{ x, y }) |axis, deviation| {
        if (!(deviation > 0)) continue;
        const n = lines.length(layer, axis);
        // The curve's peak is 0.4 / deviation, so a whole line adds up to nothing.
        if (deviation > 256 * @as(f32, @floatFromInt(n))) return @memset(layer.pixels, @splat(0));
        const buffer = try gpa.alloc(Floats, n);
        defer gpa.free(buffer);
        try lines.run(gpa, layer, axis, Recursion.init(deviation, buffer));
    }
}

/// Half of the curve is the real part of a sum of two terms, each a complex
/// factor times a power of a complex number. A running sum adds up each term.
/// What lies outside the layer is transparent, so the sums start from zero.
const Recursion = struct {
    terms: [2]Term,
    /// What comes from the start of the line up to each position.
    before: []Floats,
    /// How far a color can show.
    reach: usize,

    const Term = struct { factor: [2]f32, power: [2]f32 };

    fn init(deviation: f32, before: []Floats) Recursion {
        // Deriche's fit of the fourth order to exp(-x² / 2).
        const factors = [2]Complex{ .init(1.68, -3.735), .init(-0.6803, 0.2598) };
        const rates = [2]Complex{ .init(-1.783, 0.6318), .init(-1.723, 1.997) };
        var powers: [2]Complex = undefined;
        var sum: f64 = 0;
        for (&powers, factors, rates) |*power, factor, rate| {
            const scale = 1 / @as(f64, deviation);
            const size = @exp(rate.re * scale);
            power.* = .init(size * @cos(rate.im * scale), size * @sin(rate.im * scale));
            sum += 2 * factor.div(Complex.init(1, 0).sub(power.*)).re - factor.re;
        }
        // At 5 deviations less than a fifth of a level is left of a line full of light.
        const reach = @min(@ceil(5 * deviation), @as(f32, @floatFromInt(before.len)));
        var self: Recursion = .{
            .terms = undefined,
            .before = before,
            .reach = @intFromFloat(reach),
        };
        for (&self.terms, powers, factors) |*term, power, factor| term.* = .{
            .factor = .{ @floatCast(factor.re / sum), @floatCast(factor.im / sum) },
            .power = .{ @floatCast(power.re), @floatCast(power.im) },
        };
        return self;
    }

    pub fn run(self: *const Recursion, line: []Bytes) void {
        // What is far from all colors stays transparent.
        const none: Bytes = @splat(0);
        const first = for (line, 0..) |in, i| {
            if (@reduce(.Or, in != none)) break i;
        } else return;
        var last = line.len - 1;
        while (@reduce(.And, line[last] == none)) last -= 1;
        const bytes = line[first -| self.reach..@min(line.len, last + 1 + self.reach)];

        var i: usize = 0;
        while (i < lines.lanes) : (i += together) self.sweep(bytes, i);
    }

    /// Blur the colors from this one on in each item.
    fn sweep(self: *const Recursion, bytes: []Bytes, from: usize) void {
        const Some = @Vector(together, u8);
        const before = self.before[0..bytes.len];
        const zero: Floats = @splat(0);
        // Keeps the sums from fading into denormal numbers, which are slow.
        const trace: Floats = @splat(1e-15);
        var sums: [2][2]Floats = @splat(@splat(zero));
        for (before, bytes) |*out, *in| {
            const own: Some = @as(*const [lines.lanes]u8, @ptrCast(in))[from..][0..together].*;
            const item = @as(Floats, @floatFromInt(own)) + trace;
            var result = zero;
            inline for (self.terms, &sums) |term, *sum| {
                sum.* = times(sum.*, term.power);
                sum[0] += item;
                result += part(sum.*, term.factor);
            }
            out.* = result;
        }

        sums = @splat(@splat(zero));
        var i = bytes.len;
        while (i > 0) {
            i -= 1;
            const own = @as(*[lines.lanes]u8, @ptrCast(&bytes[i]))[from..][0..together];
            const item = @as(Floats, @floatFromInt(@as(Some, own.*))) + trace;
            var result = before[i] + @as(Floats, @splat(0.5));
            inline for (self.terms, &sums) |term, *sum| {
                result += part(sum.*, term.factor);
                sum[0] += item;
                sum.* = times(sum.*, term.power);
            }
            const clamped = @min(@max(result, zero), @as(Floats, @splat(255)));
            const rounded: Some = @trunc(clamped);
            // Rounding must not leave a color brighter than its alpha.
            own.* = @min(rounded, @shuffle(u8, rounded, undefined, alphas));
        }
    }

    /// The real part of a product.
    inline fn part(a: [2]Floats, b: [2]f32) Floats {
        return a[0] * @as(Floats, @splat(b[0])) - a[1] * @as(Floats, @splat(b[1]));
    }

    inline fn times(a: [2]Floats, b: [2]f32) [2]Floats {
        const re: Floats = @splat(b[0]);
        const im: Floats = @splat(b[1]);
        return .{ a[0] * re - a[1] * im, a[0] * im + a[1] * re };
    }

    const alphas: [together]i32 = alphas: {
        var result: [together]i32 = undefined;
        for (&result, 0..) |*out, i| out.* = i / 4 * 4 + 3;
        break :alphas result;
    };
};

test "a line becomes the integral of the curve, in one axis only" {
    const width = 90;
    for ([_]f32{ 0.01, 0.8, 1.9, 5, 9, 60, 900 }) |deviation| {
        // The colors of the two rows, and a bar from 30 to 50 on the first.
        var pixels: [2 * width]Layer.Pixel = @splat(.{ 0, 0, 0, 0 });
        for (pixels[30..50]) |*p| p.* = .{ 0, 100, 0, 200 };
        try blur(testing.allocator, testLayer(&pixels, width), deviation, 0);
        for (pixels[0..width], 0..) |p, x| {
            var sum: f64 = 0;
            var all: f64 = 0;
            for (0..20 * width) |i| {
                const from = @as(f64, @floatFromInt(i)) - 10 * width;
                const distance = (from - @as(f64, @floatFromInt(x))) / deviation;
                const weight = @exp(-0.5 * distance * distance);
                all += weight;
                if (from >= 30 and from < 50) sum += weight;
            }
            // The window above is too short for the widest curve.
            if (deviation == 900) all = @sqrt(2 * math.pi) * 900.0;
            try testing.expectApproxEqAbs(200 * sum / all, @as(f64, @floatFromInt(p[3])), 0.7);
            try testing.expectApproxEqAbs(100 * sum / all, @as(f64, @floatFromInt(p[1])), 0.7);
            try testing.expectEqual(0, p[0]);
        }
        for (pixels[width..]) |p| try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, p);
    }
}

test "any deviation leaves small layers valid" {
    for ([_]f32{ -1, 1e-30, 1, 200, 1e10, math.floatMax(f32) }) |deviation| {
        for ([_][2]usize{ .{ 1, 1 }, .{ 2, 9 }, .{ 17, 1 } }) |size| {
            var pixels: [18]Layer.Pixel = @splat(@splat(255));
            const layer = testLayer(pixels[0 .. size[0] * size[1]], size[0]);
            try blur(testing.allocator, layer, deviation, deviation);
            // Near nothing and the whole line are both fine, but not a wrapped number.
            if (deviation <= 0 or deviation == 1e-30) try testing.expect(pixels[0][3] == 255);
            if (deviation > 1e9) try testing.expect(pixels[0][3] == 0);
        }
    }
}
