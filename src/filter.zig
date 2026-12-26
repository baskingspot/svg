//! Filter effects on pixels, after the Filter Effects Module Level 1. Nothing
//! here knows about SVG elements: the caller resolves them to a `Graph`.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const blends = @import("filter/blend.zig");
const blur = @import("filter/blur.zig").blur;
const colors = @import("filter/color.zig");
const composites = @import("filter/composite.zig");
const convolutions = @import("filter/convolve.zig");
const lights = @import("filter/light.zig");
const morphologies = @import("filter/morphology.zig");
const pixel = @import("filter/pixel.zig");
const noises = @import("filter/turbulence.zig");
const Layer = @import("Layer.zig");
const Rect = Layer.Rect;

pub const BlendMode = blends.Mode;
pub const hueRotate = colors.hueRotate;
pub const luminance_to_alpha = colors.luminance_to_alpha;
/// `saturate`, `hueRotate` and `luminance_to_alpha` make the matrices that
/// `feColorMatrix` has names for.
pub const ColorMatrix = colors.Matrix;
pub const saturate = colors.saturate;
pub const ColorSpace = colors.Space;
pub const Transfer = colors.Transfer;
pub const CompositeOperator = composites.Operator;
pub const Convolution = convolutions.Convolution;
pub const Lighting = lights.Lighting;
pub const MorphologyOperator = morphologies.Operator;
pub const Turbulence = noises.Turbulence;

pub const Error = error{
    /// An input that is not an earlier effect, a number that is not finite, or
    /// a convolution that contradicts itself.
    InvalidFilter,
    /// More memory or time than allowed.
    LimitExceeded,
} || Allocator.Error;

/// The result is that of the last effect. One without effects is transparent.
pub const Graph = struct {
    effects: []const Effect,
    /// Of the whole filter. Outside it everything becomes transparent.
    region: Rect,
    /// For the results that exist at the same time. Working space adds little.
    bytes_max: u64 = 1 << 30,
};

pub const Input = union(enum) {
    source_graphic,
    /// The alpha of the source, in black.
    source_alpha,
    /// The index of an earlier effect.
    effect: u32,
};

/// Positions are those of the canvas that the layer is a part of. Colors are
/// red, green and blue in sRGB.
pub const Effect = struct {
    kind: Kind,
    /// The effect's subregion. What it paints elsewhere is dropped. Null is empty.
    region: ?Rect,
    /// Where it calculates.
    color_space: ColorSpace = .linear_rgb,

    pub const Kind = union(enum) {
        /// Paints `in` over `in2`.
        blend: struct { in: Input, in2: Input, mode: BlendMode = .normal },
        color_matrix: struct { in: Input, matrix: ColorMatrix },
        /// The functions are for red, green, blue and alpha.
        component_transfer: struct { in: Input, functions: [4]Transfer },
        composite: struct { in: Input, in2: Input, operator: CompositeOperator = .over },
        convolve_matrix: struct { in: Input, convolution: Convolution },
        lighting: struct { in: Input, lighting: Lighting },
        displacement_map: struct {
            in: Input,
            in2: Input,
            /// In each direction.
            scale: [2]f32,
            x_channel: Channel = .alpha,
            y_channel: Channel = .alpha,
        },
        drop_shadow: Shadow,
        flood: struct { color: [3]u8, opacity: f32 = 1 },
        /// In each direction. One that isn't positive does not blur.
        gaussian_blur: struct { in: Input, deviation: [2]f32 },
        /// Something already drawn.
        image: Layer,
        /// The first one is at the bottom.
        merge: struct { in: []const Input },
        /// In each direction. Unless both are positive it changes nothing.
        morphology: struct { in: Input, operator: MorphologyOperator, radius: [2]f32 },
        offset: struct { in: Input, by: [2]f32 },
        /// Repeats the subregion of `in`.
        tile: struct { in: Input },
        turbulence: Turbulence,

        /// The buffer is for the inputs that are not in a list already.
        pub fn inputs(kind: *const Kind, buffer: *[2]Input) []const Input {
            switch (kind.*) {
                .merge => |*e| return e.in,
                .flood, .image, .turbulence => return &.{},
                inline else => |e| {
                    buffer[0] = e.in;
                    if (!@hasField(@TypeOf(e), "in2")) return buffer[0..1];
                    if (@hasField(@TypeOf(e), "in2")) buffer[1] = e.in2;
                    return buffer;
                },
            }
        }
    };

    pub const Channel = enum { red, green, blue, alpha };

    pub const Shadow = struct {
        in: Input,
        offset: [2]f32,
        deviation: [2]f32,
        color: [3]u8 = .{ 0, 0, 0 },
        opacity: f32 = 1,
    };
};

/// The CSS filter functions. They calculate in sRGB, and each is one effect.
/// Amounts are 1 for 100%, and those above it count as 1 where CSS says so.
pub const Function = union(enum) {
    /// The standard deviation in each direction, as pixels may be stretched.
    blur: [2]f32,
    brightness: f32,
    contrast: f32,
    drop_shadow: struct {
        offset: [2]f32,
        deviation: [2]f32 = .{ 0, 0 },
        color: [3]u8,
        opacity: f32 = 1,
    },
    grayscale: f32,
    /// In degrees.
    hue_rotate: f32,
    invert: f32,
    opacity: f32,
    saturate: f32,
    sepia: f32,

    /// To apply in sRGB.
    pub fn effect(self: Function, in: Input) Effect.Kind {
        return switch (self) {
            .blur => |deviation| .{ .gaussian_blur = .{ .in = in, .deviation = deviation } },
            .brightness => |amount| onColors(in, amount, 0),
            .contrast => |amount| onColors(in, amount, 0.5 - 0.5 * amount),
            .drop_shadow => |s| .{ .drop_shadow = .{
                .in = in,
                .offset = s.offset,
                .deviation = s.deviation,
                .color = s.color,
                .opacity = s.opacity,
            } },
            .grayscale => |amount| toward(in, amount, .{
                0.2126, 0.7152, 0.0722, 0.2126, 0.7152, 0.0722, 0.2126, 0.7152, 0.0722,
            }),
            .hue_rotate => |degrees| .{ .color_matrix = .{
                .in = in,
                .matrix = hueRotate(degrees),
            } },
            .invert => |amount| onColors(in, 1 - 2 * @min(amount, 1), @min(amount, 1)),
            .opacity => |amount| .{ .component_transfer = .{ .in = in, .functions = .{
                .identity,
                .identity,
                .identity,
                .{ .linear = .{ .slope = @min(amount, 1) } },
            } } },
            .saturate => |amount| .{ .color_matrix = .{ .in = in, .matrix = saturate(amount) } },
            .sepia => |amount| toward(in, amount, .{
                0.393, 0.769, 0.189, 0.349, 0.686, 0.168, 0.272, 0.534, 0.131,
            }),
        };
    }

    fn onColors(in: Input, slope: f32, intercept: f32) Effect.Kind {
        const f: Transfer = .{ .linear = .{ .slope = slope, .intercept = intercept } };
        return .{ .component_transfer = .{ .in = in, .functions = .{ f, f, f, .identity } } };
    }

    /// Part of the way from the colors as they are to those of a matrix.
    fn toward(in: Input, amount: f32, full: [9]f32) Effect.Kind {
        const part = @min(amount, 1);
        var matrix: ColorMatrix = @splat(0);
        matrix[18] = 1;
        for (full, 0..) |value, i| {
            const own: f32 = if (i % 4 == 0) 1 else 0;
            matrix[i / 3 * 5 + i % 3] = own + (value - own) * part;
        }
        return .{ .color_matrix = .{ .in = in, .matrix = matrix } };
    }
};

/// Replaces the layer by the result, or leaves it unchanged if this fails.
/// Effects see and keep nothing outside the layer. If one of them can bring
/// something in from there, as an offset can, the layer should hold the whole
/// region of the filter. The work counts reads of a pixel, about ten seconds
/// for 1 << 32 of them, and what the graph costs is taken from it.
pub fn apply(gpa: Allocator, graph: Graph, layer: Layer, work: *u64) Error!void {
    std.debug.assert(layer.pixels.len == layer.box.area());
    // Offsets need room to reach past a side.
    if (@max(layer.box.width(), layer.box.height()) > 1 << 24) return error.LimitExceeded;
    const area = graph.region.meet(layer.box);
    if (graph.effects.len == 0 or area == null) return @memset(layer.pixels, @splat(0));

    const states = try gpa.alloc(Engine.State, graph.effects.len);
    defer gpa.free(states);
    @memset(states, .{});
    var engine: Engine = .{
        .gpa = gpa,
        .area = area.?,
        .filter_region = graph.region,
        .effects = graph.effects,
        .source = layer,
        .states = states,
        .bytes_left = graph.bytes_max,
    };
    defer for (states) |state| if (state.result) |result| gpa.free(result.layer.pixels);
    work.* -= try engine.plan(work.*);
    for (graph.effects, states) |*effect, *state| {
        if (state.uses != 0) state.result = try engine.draw(effect);
    }

    const last = states[states.len - 1].result.?;
    colors.convert(last.layer.pixels, last.space, .srgb);
    @memset(layer.pixels, @splat(0));
    copy(last.layer, layer);
}

const Engine = struct {
    gpa: Allocator,
    /// What the results cover, inside the layer. They all have its size.
    area: Rect,
    filter_region: Rect,
    effects: []const Effect,
    source: Layer,
    states: []State,
    bytes_left: u64,

    const State = struct {
        uses: u32 = 0,
        result: ?Picture = null,
    };

    const Picture = struct {
        layer: Layer,
        space: ColorSpace,
    };

    /// Finds which effects matter and what they cost, before the work starts.
    fn plan(self: *Engine, work_max: u64) Error!u64 {
        self.states[self.states.len - 1].uses = 1;
        const size = @as(u64, self.area.area());
        var work: u64 = 0;
        var i = self.effects.len;
        while (i > 0) {
            i -= 1;
            const effect = &self.effects[i];
            if (self.states[i].uses == 0) continue;
            if (!finite(effect.kind)) return error.InvalidFilter;
            const cost: u64 = switch (effect.kind) {
                .convolve_matrix => |e| cost: {
                    if (!e.convolution.valid()) return error.InvalidFilter;
                    break :cost e.convolution.kernel.len;
                },
                .turbulence => |t| 8 * @as(u64, @min(t.octaves, noises.octaves_max)),
                .merge => |m| 4 * @as(u64, m.in.len),
                .lighting => 20,
                .blend, .drop_shadow, .gaussian_blur, .morphology => 8,
                else => 4,
            };
            var buffer: [2]Input = undefined;
            for (effect.kind.inputs(&buffer)) |input| {
                if (input != .effect) continue;
                if (input.effect >= i) return error.InvalidFilter;
                self.states[input.effect].uses += 1;
            }
            // Tables and random numbers to prepare.
            const setup: u64 = switch (effect.kind) {
                .component_transfer => 1024,
                .turbulence => 4096,
                else => 0,
            };
            work = work +| setup +| (cost + 1) *| size;
            if (work > work_max) return error.LimitExceeded;
        }
        return work;
    }

    fn draw(self: *Engine, effect: *const Effect) Error!Picture {
        const width = self.area.width();
        const from: [2]usize, const to: [2]usize = if (effect.region) |region| corners: {
            const part = region.meet(self.area) orelse break :corners .{ .{ 0, 0 }, .{ 0, 0 } };
            const x: usize = @intCast(part.left - self.area.left);
            const y: usize = @intCast(part.top - self.area.top);
            break :corners .{ .{ x, y }, .{ x + part.width(), y + part.height() } };
        } else .{ .{ 0, 0 }, .{ 0, 0 } };
        const space = effect.color_space;
        const picture: Picture = switch (effect.kind) {
            .blend => |e| blend: {
                const above = try self.take(e.in, space);
                defer self.release(above);
                const below = try self.take(e.in2, space);
                blends.blend(e.mode, below.layer.pixels, above.layer.pixels, null, 1);
                break :blend below;
            },
            .color_matrix => |e| matrix: {
                const picture = try self.take(e.in, space);
                colors.transform(picture.layer.pixels, e.matrix);
                break :matrix picture;
            },
            .component_transfer => |e| transfer: {
                const picture = try self.take(e.in, space);
                colors.transfer(picture.layer.pixels, e.functions);
                break :transfer picture;
            },
            .composite => |e| composite: {
                const above = try self.take(e.in, space);
                defer self.release(above);
                const below = try self.take(e.in2, space);
                composites.composite(e.operator, above.layer.pixels, below.layer.pixels);
                break :composite below;
            },
            .convolve_matrix => |e| convolve: {
                const in = try self.take(e.in, space);
                defer self.release(in);
                const out = try self.create(space);
                errdefer self.release(out);
                try convolutions.convolve(self.gpa, in.layer, out.layer, e.convolution);
                break :convolve out;
            },
            .lighting => |e| light: {
                const in = try self.take(e.in, space);
                defer self.release(in);
                const out = try self.create(space);
                lights.light(in.layer, out.layer, from, to, self.moved(e.lighting, space));
                break :light out;
            },
            .displacement_map => |e| displace: {
                const map = try self.take(e.in2, space);
                defer self.release(map);
                // The color space of the effect is for the map alone.
                const in = try self.take(e.in, null);
                defer self.release(in);
                const out = try self.create(in.space);
                displace(in.layer, map.layer, out.layer, e.scale, .{ e.x_channel, e.y_channel });
                break :displace out;
            },
            .drop_shadow => |e| try self.dropShadow(e, space),
            .flood => |e| flood: {
                const out = try self.create(.srgb);
                const color = premultiplied(e.color, e.opacity);
                for (from[1]..to[1]) |y|
                    @memset(out.layer.pixels[y * width ..][from[0]..to[0]], color);
                break :flood out;
            },
            .gaussian_blur => |e| blur: {
                const picture = try self.take(e.in, space);
                errdefer self.release(picture);
                try blur(self.gpa, picture.layer, e.deviation[0], e.deviation[1]);
                break :blur picture;
            },
            .image => |layer| image: {
                const out = try self.create(.srgb);
                copy(layer, out.layer);
                break :image out;
            },
            .merge => |e| merge: {
                if (e.in.len == 0) break :merge try self.create(space);
                const below = try self.take(e.in[0], space);
                errdefer self.release(below);
                for (e.in[1..]) |input| {
                    const above = try self.take(input, space);
                    defer self.release(above);
                    blends.blend(.normal, below.layer.pixels, above.layer.pixels, null, 1);
                }
                break :merge below;
            },
            .morphology => |e| morphology: {
                const picture = try self.take(e.in, space);
                errdefer self.release(picture);
                const x, const y = e.radius;
                if (x > 0 and y > 0) {
                    const layer = picture.layer;
                    try morphologies.morphology(self.gpa, layer, e.operator, reach(x), reach(y));
                }
                break :morphology picture;
            },
            .offset => |e| offset: {
                const in = try self.take(e.in, null);
                defer self.release(in);
                break :offset try self.shifted(in, e.by);
            },
            .tile => |e| tile: {
                const in = try self.take(e.in, null);
                defer self.release(in);
                const out = try self.create(in.space);
                // The part of a tile outside the area is missing, but keeps its place.
                const whole = switch (e.in) {
                    .effect => |i| self.effects[i].region,
                    else => self.filter_region,
                } orelse break :tile out;
                const left = @as(i64, whole.left) - self.area.left;
                const top = @as(i64, whole.top) - self.area.top;
                for (from[1]..to[1]) |y| {
                    const in_y = wrap(y, top, whole.height());
                    if (in_y < 0 or in_y >= self.area.height()) continue;
                    const row = in.layer.pixels[@as(usize, @intCast(in_y)) * width ..][0..width];
                    for (from[0]..to[0]) |x| {
                        const in_x = wrap(x, left, whole.width());
                        if (in_x < 0 or in_x >= width) continue;
                        out.layer.pixels[y * width + x] = row[@intCast(in_x)];
                    }
                }
                break :tile out;
            },
            .turbulence => |e| turbulence: {
                const out = try self.create(space);
                const region = effect.region orelse break :turbulence out;
                var local = e;
                local.origin[0] -= @floatFromInt(self.area.left);
                local.origin[1] -= @floatFromInt(self.area.top);
                noises.turbulence(out.layer, from, to, .{
                    @floatFromInt(@as(i64, region.left) - self.area.left),
                    @floatFromInt(@as(i64, region.top) - self.area.top),
                    @floatFromInt(region.width()),
                    @floatFromInt(region.height()),
                }, local);
                break :turbulence out;
            },
        };
        crop(picture.layer, from, to);
        return picture;
    }

    fn dropShadow(self: *Engine, e: Effect.Shadow, space: ColorSpace) Error!Picture {
        const above = try self.take(e.in, space);
        defer self.release(above);
        const shadow = shadow: {
            const flat = try self.create(space);
            defer self.release(flat);
            const color = pixel.load(premultiplied(inSpace(e.color, space), 1));
            const opacity: pixel.Color = @splat(@min(@max(e.opacity, 0), 1));
            for (flat.layer.pixels, above.layer.pixels) |*out, in| {
                out.* = pixel.store(color * opacity * pixel.alpha(pixel.load(in)));
            }
            try blur(self.gpa, flat.layer, e.deviation[0], e.deviation[1]);
            break :shadow try self.shifted(flat, e.offset);
        };
        blends.blend(.normal, shadow.layer.pixels, above.layer.pixels, null, 1);
        return shadow;
    }

    /// The caller owns the result. A null space leaves it as it is.
    fn take(self: *Engine, input: Input, space: ?ColorSpace) Error!Picture {
        var picture: Picture = undefined;
        switch (input) {
            .source_graphic, .source_alpha => {
                picture = try self.create(.srgb);
                copy(self.source, picture.layer);
                if (input == .source_alpha) {
                    for (picture.layer.pixels) |*p| p.* = .{ 0, 0, 0, p[3] };
                }
            },
            .effect => |i| {
                const state = &self.states[i];
                state.uses -= 1;
                if (state.uses == 0) {
                    picture = state.result.?;
                    state.result = null;
                } else {
                    picture = try self.create(state.result.?.space);
                    @memcpy(picture.layer.pixels, state.result.?.layer.pixels);
                }
            },
        }
        const wanted = space orelse picture.space;
        colors.convert(picture.layer.pixels, picture.space, wanted);
        picture.space = wanted;
        return picture;
    }

    /// Transparent, with the size of the area.
    fn create(self: *Engine, space: ColorSpace) Error!Picture {
        const size = @as(u64, self.area.area()) * @sizeOf(Layer.Pixel);
        if (size > self.bytes_left) return error.LimitExceeded;
        const layer: Layer = try .init(self.gpa, self.area);
        self.bytes_left -= size;
        return .{ .layer = layer, .space = space };
    }

    fn release(self: *Engine, picture: Picture) void {
        self.bytes_left += picture.layer.pixels.len * @sizeOf(Layer.Pixel);
        self.gpa.free(picture.layer.pixels);
    }

    /// The lights where the area is, and their color in the space of the effect.
    fn moved(self: *const Engine, lighting: Lighting, space: ColorSpace) Lighting {
        const corner = [3]f32{ @floatFromInt(self.area.left), @floatFromInt(self.area.top), 0 };
        var result = lighting;
        result.color = inSpace(lighting.color, space);
        switch (result.source) {
            .distant => {},
            .point => |*position| for (position, corner) |*p, c| {
                p.* -= c;
            },
            .spot => |*spot| for (&spot.position, &spot.points_at, corner) |*p, *q, c| {
                p.* -= c;
                q.* -= c;
            },
        }
        return result;
    }

    fn shifted(self: *Engine, in: Picture, by: [2]f32) Error!Picture {
        const out = try self.create(in.space);
        const x = distance(by[0]);
        const y = distance(by[1]);
        copy(.{ .pixels = in.layer.pixels, .box = .{
            .left = in.layer.box.left + x,
            .top = in.layer.box.top + y,
            .right = in.layer.box.right + x,
            .bottom = in.layer.box.bottom + y,
        } }, out.layer);
        return out;
    }

    /// Clears what is not between the corners.
    fn crop(layer: Layer, from: [2]usize, to: [2]usize) void {
        const width = layer.box.width();
        for (0..layer.box.height()) |y| {
            const row = layer.pixels[y * width ..][0..width];
            if (y < from[1] or y >= to[1]) {
                @memset(row, @splat(0));
            } else {
                @memset(row[0..from[0]], @splat(0));
                @memset(row[to[0]..], @splat(0));
            }
        }
    }
};

/// Copies the pixels that the two have in common.
fn copy(in: Layer, out: Layer) void {
    const common = in.box.meet(out.box) orelse return;
    var y = common.top;
    while (y < common.bottom) : (y += 1) @memcpy(
        out.row(y, common.left, common.width()),
        in.row(y, common.left, common.width()),
    );
}

fn displace(
    in: Layer,
    map: Layer,
    out: Layer,
    scale: [2]f32,
    channels: [2]Effect.Channel,
) void {
    const width = in.box.width();
    for (out.pixels, map.pixels, 0..) |*to, m, i| {
        const color = pixel.unpremultiply(pixel.load(m));
        var at: [2]i64 = .{ @intCast(i % width), @intCast(i / width) };
        for (&at, scale, channels) |*position, factor, channel| {
            position.* += distance(factor * (switch (channel) {
                .red => color[2],
                .green => color[1],
                .blue => color[0],
                .alpha => color[3],
            } - 0.5));
        }
        const x, const y = at;
        if (x < 0 or y < 0 or x >= width or y >= in.box.height()) continue;
        to.* = in.pixels[@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))];
    }
}

/// Where `position` falls in the first tile, when that one starts at `start`.
fn wrap(position: usize, start: i64, size: usize) i64 {
    return start + @mod(@as(i64, @intCast(position)) - start, @as(i64, @intCast(size)));
}

fn distance(length: f32) i32 {
    // No layer is this large, and sums with positions can't overflow.
    return @trunc(math.clamp(@round(length), -(1 << 25), 1 << 25));
}

fn reach(radius: f32) u32 {
    return math.lossyCast(u32, @round(radius));
}

fn premultiplied(color: [3]u8, opacity: f32) [4]u8 {
    const alpha: pixel.Color = @splat(@min(@max(opacity, 0), 1));
    return pixel.store(pixel.load(.{ color[2], color[1], color[0], 255 }) * alpha);
}

fn inSpace(color: [3]u8, space: ColorSpace) [3]u8 {
    var result = [1][4]u8{.{ color[0], color[1], color[2], 255 }};
    colors.convert(&result, .srgb, space);
    return result[0][0..3].*;
}

fn finite(value: anytype) bool {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .float => return math.isFinite(value),
        .optional => return if (value) |v| finite(v) else true,
        .array => {
            for (value) |v| if (!finite(v)) return false;
        },
        .pointer => {
            if (@typeInfo(@typeInfo(T).pointer.child) != .float) return true;
            for (value) |v| if (!finite(v)) return false;
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| if (!finite(@field(value, name))) return false;
        },
        .@"union" => switch (value) {
            inline else => |v| return finite(v),
        },
        else => {},
    }
    return true;
}

const test_region: Rect = .{ .left = 0, .top = 0, .right = 6, .bottom = 4 };

test "a tile repeats its input's subregion, even the part that the filter's region cuts" {
    var pixels: [6 * 4]Layer.Pixel = @splat(@splat(255));
    var work: u64 = 1000;
    // One red pixel at 3, 1, the last of a tile of three by one that starts at 1.
    try apply(testing.allocator, .{
        .region = .{ .left = 2, .top = -5, .right = 92, .bottom = 3 },
        .effects = &.{
            .{
                .kind = .{ .flood = .{ .color = .{ 255, 0, 0 } } },
                .region = .{ .left = 2, .top = 1, .right = 3, .bottom = 2 },
            },
            .{
                .kind = .{ .offset = .{ .in = .{ .effect = 0 }, .by = .{ 1, 0 } } },
                .region = .{ .left = 1, .top = 1, .right = 4, .bottom = 2 },
            },
            .{ .kind = .{ .tile = .{ .in = .{ .effect = 1 } } }, .region = test_region },
        },
    }, pixel.testLayer(&pixels, 6), &work);
    for (0..4) |y| for (0..6) |x| {
        const red = x == 3 and y < 3;
        const expected: [4]u8 = if (red) .{ 0, 0, 255, 255 } else @splat(0);
        try testing.expectEqual(expected, pixels[y * 6 + x]);
    };
}

test "effects work in their color space, and unused ones cost nothing" {
    const matrix: ColorMatrix = .{ 0.5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0 };
    for ([_]ColorSpace{ .srgb, .linear_rgb }, [_]u8{ 128, 188 }) |space, expected| {
        var pixels = [_]Layer.Pixel{.{ 0, 0, 255, 255 }};
        var work: u64 = 10;
        try apply(testing.allocator, .{
            .region = test_region,
            .effects = &.{
                .{
                    .kind = .{ .turbulence = .{ .frequency = .{ 1, 1 }, .octaves = 99 } },
                    .region = test_region,
                },
                .{
                    .kind = .{ .color_matrix = .{ .in = .source_graphic, .matrix = matrix } },
                    .region = test_region,
                    .color_space = space,
                },
            },
        }, pixel.testLayer(&pixels, 1), &work);
        try testing.expectEqual([4]u8{ 0, 0, expected, 255 }, pixels[0]);
        try testing.expectEqual(5, work);
    }
}

test "CSS functions" {
    const cases = [_]struct { Function, [4]u8 }{
        .{ .{ .brightness = 2 }, .{ 0, 200, 255, 255 } },
        .{ .{ .contrast = 0 }, .{ 128, 128, 128, 255 } },
        .{ .{ .grayscale = 7 }, .{ 114, 114, 114, 255 } },
        .{ .{ .grayscale = 0 }, .{ 0, 100, 200, 255 } },
        .{ .{ .hue_rotate = 360 }, .{ 0, 100, 200, 255 } },
        .{ .{ .invert = 1 }, .{ 255, 155, 55, 255 } },
        .{ .{ .opacity = 0.5 }, .{ 0, 50, 100, 128 } },
        .{ .{ .saturate = 0 }, .{ 114, 114, 114, 255 } },
        .{ .{ .sepia = 1 }, .{ 108, 138, 156, 255 } },
        .{ .{ .blur = .{ 0, 0 } }, .{ 0, 100, 200, 255 } },
        .{
            .{ .drop_shadow = .{ .offset = .{ 0, 0 }, .color = .{ 9, 9, 9 } } },
            .{ 0, 100, 200, 255 },
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("{t}\n", .{case[0]});
        var pixels = [_]Layer.Pixel{.{ 0, 100, 200, 255 }};
        var work: u64 = 2000;
        try apply(testing.allocator, .{
            .region = test_region,
            .effects = &.{.{
                .kind = case[0].effect(.source_graphic),
                .region = test_region,
                .color_space = .srgb,
            }},
        }, pixel.testLayer(&pixels, 1), &work);
        for (case[1], pixels[0]) |expected, actual| {
            try testing.expect(@abs(@as(i32, expected) - actual) <= 1);
        }
    }
}

test "bad graphs and exceeded limits leave the layer alone" {
    const flood: Effect = .{
        .kind = .{ .flood = .{ .color = .{ 1, 2, 3 } } },
        .region = test_region,
    };
    const source: Input = .source_graphic;
    const first: Input = .{ .effect = 0 };
    const kernel: Convolution = .{
        .columns = 1 << 31,
        .rows = 2,
        .kernel = &.{},
        .divisor = 1,
        .target_x = 0,
        .target_y = 0,
    };
    const cases = [_]struct { Error, Effect.Kind }{
        .{ error.InvalidFilter, .{ .offset = .{ .in = .{ .effect = 1 }, .by = .{ 0, 0 } } } },
        .{ error.InvalidFilter, .{ .offset = .{ .in = source, .by = .{ 0, math.nan(f32) } } } },
        .{ error.InvalidFilter, .{ .convolve_matrix = .{ .in = source, .convolution = kernel } } },
        .{ error.LimitExceeded, .{ .turbulence = .{ .frequency = .{ 1, 1 }, .octaves = 99 } } },
        .{ error.LimitExceeded, .{ .merge = .{ .in = &.{ first, first } } } },
    };
    for (cases) |case| {
        var pixels: [6 * 4]Layer.Pixel = @splat(@splat(7));
        var work: u64 = 1000;
        try testing.expectError(case[0], apply(testing.allocator, .{
            .region = test_region,
            .effects = &.{ flood, .{ .kind = case[1], .region = test_region } },
            .bytes_max = 6 * 4 * 4,
        }, pixel.testLayer(&pixels, 6), &work));
        for (pixels) |p| try testing.expectEqual([4]u8{ 7, 7, 7, 7 }, p);
    }
}

test "every effect takes extreme numbers and survives a failing allocator" {
    try testing.checkAllAllocationFailures(testing.allocator, testEveryEffect, .{0});
    for ([_]f32{ -1e38, -3, 0.5, 3, 1e38 }) |number| {
        try testEveryEffect(testing.allocator, number);
    }
}

fn testEveryEffect(gpa: Allocator, number: f32) !void {
    var pixels: [6 * 4]Layer.Pixel = @splat(@splat(100));
    var picture = [_]Layer.Pixel{@splat(255)};
    var work: u64 = 1 << 20;
    const pair = [2]f32{ number, number };
    const point = [3]f32{ number, -number, number };
    const inputs = [_]Input{ .source_graphic, .{ .effect = 0 }, .{ .effect = 5 } };
    const kinds = [_]Effect.Kind{
        .{ .flood = .{ .color = .{ 1, 2, 3 }, .opacity = number } },
        .{ .image = pixel.testLayer(&picture, 1) },
        .{ .turbulence = .{
            .frequency = .{ number, 0 },
            .stitch = true,
            .origin = .{ number, 0 },
        } },
        .{ .offset = .{ .in = .source_graphic, .by = pair } },
        .{ .gaussian_blur = .{ .in = .source_graphic, .deviation = pair } },
        .{ .morphology = .{ .in = .{ .effect = 4 }, .operator = .dilate, .radius = pair } },
        .{ .drop_shadow = .{ .in = .{ .effect = 5 }, .offset = pair, .deviation = pair } },
        .{ .tile = .{ .in = .{ .effect = 6 } } },
        .{ .color_matrix = .{ .in = .{ .effect = 7 }, .matrix = @splat(number) } },
        .{ .component_transfer = .{ .in = .{ .effect = 8 }, .functions = .{
            .{ .gamma = .{ .amplitude = number, .exponent = number, .offset = number } },
            .{ .table = &pair },
            .{ .discrete = &pair },
            .{ .linear = .{ .slope = number, .intercept = number } },
        } } },
        .{ .convolve_matrix = .{ .in = .{ .effect = 9 }, .convolution = .{
            .columns = 2,
            .rows = 1,
            .kernel = &pair,
            .divisor = 1e-30,
            .bias = number,
            .target_x = 1,
            .target_y = 0,
            .preserve_alpha = true,
        } } },
        .{ .displacement_map = .{
            .in = .{ .effect = 10 },
            .in2 = .{ .effect = 2 },
            .scale = pair,
        } },
        .{ .lighting = .{ .in = .{ .effect = 11 }, .lighting = .{
            .source = .{ .spot = .{
                .position = point,
                .points_at = pair ++ .{0},
                .exponent = number,
                .cone = number,
            } },
            .reflection = .{ .specular = .{ .constant = number, .exponent = number } },
            .surface_scale = number,
        } } },
        .{ .lighting = .{ .in = .{ .effect = 12 }, .lighting = .{
            .source = .{ .point = point },
            .reflection = .{ .diffuse = number },
        } } },
        .{ .composite = .{
            .in = .{ .effect = 13 },
            .in2 = .{ .effect = 3 },
            .operator = .{ .arithmetic = @splat(number) },
        } },
        .{ .blend = .{ .in = .{ .effect = 14 }, .in2 = .{ .effect = 1 }, .mode = .hue } },
        .{ .merge = .{ .in = &inputs } },
        .{ .blend = .{
            .in = .{ .effect = 15 },
            .in2 = .{ .effect = 16 },
            .mode = .@"soft-light",
        } },
    };
    var effects: [kinds.len]Effect = undefined;
    for (&effects, kinds, 0..) |*effect, kind, i| effect.* = .{
        .kind = kind,
        .region = if (i % 3 == 0) test_region else .around(.{
            .left = number,
            .top = 1,
            .right = 1e30,
            .bottom = 3,
        }),
        .color_space = if (i % 2 == 0) .srgb else .linear_rgb,
    };
    const graph: Graph = .{ .effects = &effects, .region = test_region };
    try apply(gpa, graph, pixel.testLayer(&pixels, 6), &work);
}
