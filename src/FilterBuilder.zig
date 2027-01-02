//! Reads the filter property and the elements that it refers to for Builder.zig.
//! What a file leaves out or gets wrong follows resvg.

const std = @import("std");
const math = std.math;
const mem = std.mem;

const Builder = @import("Builder.zig");
const Error = Builder.Error;
const Scope = Builder.Scope;
const State = Builder.State;
const effects = @import("effects.zig");
const Elements = @import("Elements.zig");
const Element = Elements.Element;
const Key = Elements.Key;
const filter = @import("filter.zig");
const Kind = filter.Effect.Kind;
const Input = filter.Input;
const Picture = @import("Picture.zig");
const Tree = @import("Tree.zig");
const Box = Tree.Box;
const value = @import("value.zig");

const FilterBuilder = @This();

builder: *Builder,
/// Of the element with the filter.
state: *const State,
/// The box of what the filter applies to if the effects take it as their unit.
unit: ?Box,
region: Box,
list: std.ArrayList(effects.Effect),
/// The latest effect with each name.
results: std.StringHashMapUnmanaged(u32),

/// The filters of an element whose children are in the group. Null if it
/// refers to none that works, which hides the element.
pub fn read(
    builder: *Builder,
    scope: *const Scope,
    state: *const State,
    object: *Tree.Group,
) Error!?[]const effects.Filter {
    // A box before the filter lookup measures the same paths once per plain group around them.
    var it: value.Filters = .init(scope.get(.filter) orelse return &.{});
    const box = if (object.box()) |b| (if (b.hasArea()) b else null) else null;
    var result: std.ArrayList(effects.Filter) = .empty;
    var broken = false;
    while (it.next() catch return &.{}) |item| {
        try builder.count(1);
        switch (item) {
            .url => |id| {
                const link = builder.elements.ids.get(id) orelse {
                    broken = true;
                    continue;
                };
                if (isWithin(state, link)) {
                    try builder.circles.put(builder.scratch, scope.element, {});
                    return &.{};
                }
                if (try element(builder, link, state, box)) |found| {
                    try result.append(builder.arena, found);
                } else broken = true;
            },
            else => {
                const around = box orelse continue;
                const margin: f64 = if (item == .blur or item == .drop_shadow) 0.5 else 0.1;
                const region: Box = .{
                    .left = around.left - margin * around.width(),
                    .top = around.top - margin * around.height(),
                    .right = around.right + margin * around.width(),
                    .bottom = around.bottom + margin * around.height(),
                };
                try result.append(builder.arena, .{
                    .region = region,
                    .effects = try builder.arena.dupe(effects.Effect, &.{.{
                        .kind = .{ .pixels = function(scope, item).effect(.source_graphic) },
                        .region = region,
                        .color_space = .srgb,
                    }}),
                });
            },
        }
    }
    if (builder.circles.contains(scope.element)) return &.{};
    return if (broken and result.items.len == 0) null else result.items;
}

fn isWithin(state: *const State, e: *const Element) bool {
    var it = state.within;
    while (it) |around| : (it = around.up) if (around.element == e) return true;
    return false;
}

fn function(scope: *const Scope, item: value.Filter) filter.Function {
    const size = scope.style.font_size;
    switch (item) {
        .url => unreachable,
        .blur => |deviation| {
            const d: f32 = @floatCast(Builder.absolute(deviation, size).number);
            return .{ .blur = .{ d, d } };
        },
        .drop_shadow => |s| {
            const color = colorOf(scope, s.color);
            const d: f32 = @floatCast(Builder.absolute(s.deviation, size).number);
            return .{ .drop_shadow = .{
                .offset = .{
                    @floatCast(Builder.absolute(s.x, size).number),
                    @floatCast(Builder.absolute(s.y, size).number),
                },
                .deviation = .{ d, d },
                .color = .{ color.r, color.g, color.b },
                .opacity = @as(f32, @floatFromInt(color.a)) / 255,
            } };
        },
        inline else => |amount, tag| return @unionInit(
            filter.Function,
            @tagName(tag),
            @floatCast(amount),
        ),
    }
}

/// Null if it is broken.
fn element(b: *Builder, e: *Element, state: *const State, object: ?Box) Error!?effects.Filter {
    var buffer: [64]*Element = undefined;
    var chain = try b.templates(e, &buffer);
    try b.count(chain.len);
    for (chain, 0..) |link, i| if (link.tag != .filter) {
        chain = chain[0..i];
        break;
    };
    const source = for (chain) |link| {
        var it = link.first;
        while (it) |child| : (it = child.next) if (child.tag != .unknown) break;
        if (it != null) break link;
    } else return null;

    const boxed = !hasUnits(chain, .filterUnits, "userSpaceOnUse");
    const line: Builder.Line = .{
        .builder = b,
        .chain = chain,
        .view = if (boxed) .{ 1, 1 } else state.view,
        .boxed = boxed,
    };
    const width = (try line.at(.width, 120)).?;
    const height = (try line.at(.height, 120)).?;
    var region: Box = .{
        .left = (try line.at(.x, -10)).?,
        .top = (try line.at(.y, -10)).?,
        .right = 0,
        .bottom = 0,
    };
    region.right = region.left + width;
    region.bottom = region.top + height;
    if (!region.hasArea()) return null;
    if (boxed) region = region.map((object orelse return null).transform());

    const scaled = hasUnits(chain, .primitiveUnits, "objectBoundingBox");
    const definition: Builder.Definition = .{ .element = e, .up = state.within };
    var inner = state.*;
    inner.within = &definition;
    inner.context = null;
    inner.use_size = .{ null, null };
    var self: FilterBuilder = .{
        .builder = b,
        .state = &inner,
        .unit = if (scaled) object orelse return null else null,
        .region = region,
        .list = .empty,
        .results = .empty,
    };
    defer self.results.deinit(b.scratch);
    const place = try b.place(source);
    var it = source.first;
    while (it) |child| : (it = child.next) try self.add(child, place);
    if (self.list.items.len == 0) return null;
    return .{ .region = region, .effects = self.list.items };
}

fn hasUnits(chain: []const *Element, key: Key, units: []const u8) bool {
    return mem.eql(u8, Builder.attributeOf(chain, key, Builder.isUnits) orelse "", units);
}

fn add(self: *FilterBuilder, e: *Element, around: *const Scope) Error!void {
    const b = self.builder;
    try self.charge(e);
    const scope: Scope = .init(b, e, around);
    const wide: f32 = if (self.unit) |unit| @floatCast(unit.width()) else 1;
    const high: f32 = if (self.unit) |unit| @floatCast(unit.height()) else 1;
    const kind: Kind = switch (e.tag) {
        .feBlend => .{ .blend = .{
            .in = self.input(e, "in"),
            .in2 = self.input(e, "in2"),
            .mode = mode: {
                const name = text(e, "mode") orelse "";
                const mode = std.meta.stringToEnum(filter.BlendMode, name) orelse .normal;
                break :mode if (mode == .@"plus-lighter") .normal else mode;
            },
        } },
        .feColorMatrix => .{ .color_matrix = .{
            .in = self.input(e, "in"),
            .matrix = try self.matrix(e),
        } },
        .feComponentTransfer => .{ .component_transfer = .{
            .in = self.input(e, "in"),
            .functions = try self.transfers(e),
        } },
        .feComposite => .{ .composite = .{
            .in = self.input(e, "in"),
            .in2 = self.input(e, "in2"),
            .operator = operator(e),
        } },
        .feConvolveMatrix => try self.convolution(e),
        .feDiffuseLighting, .feSpecularLighting => try self.lighting(e, &scope),
        .feDisplacementMap => map: {
            // With a unit for each direction this would be hard to define.
            const scale = numberOf(e, "scale", 0) * (wide + high) / 2;
            break :map .{ .displacement_map = .{
                .in = self.input(e, "in"),
                .in2 = self.input(e, "in2"),
                .scale = .{ scale, scale },
                .x_channel = channel(text(e, "xChannelSelector")),
                .y_channel = channel(text(e, "yChannelSelector")),
            } };
        },
        .feDropShadow => shadow: {
            const deviation = pair(e, "stdDeviation") orelse .{ 2, 2 };
            const color, const opacity = flood(&scope);
            break :shadow .{ .drop_shadow = .{
                .in = self.input(e, "in"),
                .offset = .{ numberOf(e, "dx", 2) * wide, numberOf(e, "dy", 2) * high },
                .deviation = .{ deviation[0] * wide, deviation[1] * high },
                .color = color,
                .opacity = opacity,
            } };
        },
        .feFlood => flood: {
            const color, const opacity = flood(&scope);
            break :flood .{ .flood = .{ .color = color, .opacity = opacity } };
        },
        .feGaussianBlur => blur: {
            const deviation = pair(e, "stdDeviation") orelse .{ 0, 0 };
            break :blur .{ .gaussian_blur = .{
                .in = self.input(e, "in"),
                .deviation = .{ deviation[0] * wide, deviation[1] * high },
            } };
        },
        // A picture replaces this below.
        .feImage => .{ .merge = .{ .in = &.{} } },
        .feMerge => .{ .merge = .{ .in = try self.inputs(e) } },
        .feMorphology => morphology: {
            const radius = pair(e, "radius") orelse .{ 0, 0 };
            break :morphology .{ .morphology = .{
                .in = self.input(e, "in"),
                .operator = if (is(e, "operator", "dilate")) .dilate else .erode,
                .radius = .{ radius[0] * wide, radius[1] * high },
            } };
        },
        .feOffset => .{ .offset = .{
            .in = self.input(e, "in"),
            .by = .{ numberOf(e, "dx", 0) * wide, numberOf(e, "dy", 0) * high },
        } },
        .feTile => .{ .tile = .{ .in = self.input(e, "in") } },
        .feTurbulence => turbulence(e),
        else => return,
    };
    var result: effects.Effect = .{
        .kind = .{ .pixels = kind },
        .region = self.subregion(&scope, &kind),
        .color_space = colorSpace(&scope),
    };
    if (e.tag == .feImage) if (try self.picture(&scope, result.region)) |group| {
        result.kind = .{ .picture = group };
    };
    const index: u32 = @intCast(self.list.items.len);
    try self.list.append(b.arena, result);
    if (text(e, "result")) |name| try self.results.put(b.scratch, name, index);
}

/// Every reference to a filter reads all of its text again.
fn charge(self: *FilterBuilder, e: *const Element) Error!void {
    var bytes: usize = 0;
    for (e.attributes) |attr| {
        // Picture.zig reads a link to an image only once.
        if (mem.eql(u8, attr.name, "href") and value.href(attr.value) == null) continue;
        bytes += attr.value.len;
    }
    try self.builder.count(1 + bytes / 256);
}

/// Without a name, and for one that nothing has, this is the previous result.
fn input(self: *const FilterBuilder, e: *const Element, name: []const u8) Input {
    if (text(e, name)) |wanted| {
        if (mem.eql(u8, wanted, "SourceAlpha")) return .source_alpha;
        // Nobody draws the others, whose place the element takes.
        const names = [_][]const u8{
            "SourceGraphic",   "BackgroundImage",
            "BackgroundAlpha", "FillPaint",
            "StrokePaint",
        };
        for (names) |known| if (mem.eql(u8, wanted, known)) return .source_graphic;
        if (self.results.get(wanted)) |index| return .{ .effect = index };
    }
    const count = self.list.items.len;
    return if (count == 0) .source_graphic else .{ .effect = @intCast(count - 1) };
}

fn inputs(self: *FilterBuilder, e: *const Element) Error![]const Input {
    var list: std.ArrayList(Input) = .empty;
    var it = e.first;
    while (it) |child| : (it = child.next) {
        if (child.tag == .unknown) continue;
        try self.charge(child);
        try list.append(self.builder.arena, self.input(child, "in"));
    }
    return list.items;
}

/// What the element leaves out comes from its inputs, or from the whole filter
/// if one of them is the source.
fn subregion(self: *const FilterBuilder, scope: *const Scope, kind: *const Kind) Box {
    var box: ?Box = null;
    var buffer: [2]Input = undefined;
    if (kind.* != .tile) for (kind.inputs(&buffer)) |in| {
        if (in != .effect) {
            box = null;
            break;
        }
        const other = self.list.items[in.effect].region;
        box = if (box) |known| known.join(other) else other;
    };
    var result = box orelse self.region;
    const width = self.length(scope, .width) orelse result.width();
    const height = self.length(scope, .height) orelse result.height();
    const x = self.length(scope, .x);
    const y = self.length(scope, .y);
    const unit = self.unit orelse Box{ .left = 0, .top = 0, .right = 1, .bottom = 1 };
    if (x) |own| result.left = unit.left + own;
    if (y) |own| result.top = unit.top + own;
    result.right = result.left + width;
    result.bottom = result.top + height;
    return result;
}

fn length(self: *const FilterBuilder, scope: *const Scope, key: Key) ?f64 {
    const own = scope.style.length(scope.element.get(key) orelse return null) orelse return null;
    const unit = self.unit orelse return Builder.resolve(own, key, self.state.view);
    const part = if (own.unit == .percent) own.number / 100 else own.number;
    return part * switch (key) {
        .x, .width => unit.width(),
        else => unit.height(),
    };
}

fn colorSpace(scope: *const Scope) filter.ColorSpace {
    var it: ?*const Scope = scope;
    while (it) |around| : (it = around.up) {
        const name = around.element.get(.@"color-interpolation-filters") orelse continue;
        if (mem.eql(u8, name, "inherit")) continue;
        return if (mem.eql(u8, name, "sRGB")) .srgb else .linear_rgb;
    }
    return .linear_rgb;
}

fn colorOf(scope: *const Scope, color: value.ColorValue) value.Color {
    return switch (color) {
        .current => scope.style.color,
        .color => |own| own,
    };
}

fn flood(scope: *const Scope) struct { [3]u8, f32 } {
    const written = value.color(scope.get(.@"flood-color") orelse "") orelse
        value.ColorValue{ .color = .{ .r = 0, .g = 0, .b = 0 } };
    const color = colorOf(scope, written);
    const opacity = if (scope.get(.@"flood-opacity")) |t| Builder.opacity(t) else 1;
    return .{
        .{ color.r, color.g, color.b },
        opacity * @as(f32, @floatFromInt(color.a)) / 255,
    };
}

fn matrix(self: *FilterBuilder, e: *const Element) Error!filter.ColorMatrix {
    const identity = comptime filter.saturate(1);
    if (is(e, "type", "luminanceToAlpha")) return filter.luminance_to_alpha;
    const values = try self.numbers(e, "values") orelse return identity;
    if (is(e, "type", "saturate")) return filter.saturate(if (values.len == 0) 1 else values[0]);
    if (is(e, "type", "hueRotate")) return filter.hueRotate(if (values.len == 0) 0 else values[0]);
    return if (values.len == 20) values[0..20].* else identity;
}

fn transfers(self: *FilterBuilder, e: *const Element) Error![4]filter.Transfer {
    var result: [4]filter.Transfer = @splat(.identity);
    var it = e.first;
    while (it) |child| : (it = child.next) {
        const i: usize = switch (child.tag) {
            .feFuncR => 0,
            .feFuncG => 1,
            .feFuncB => 2,
            .feFuncA => 3,
            else => continue,
        };
        try self.charge(child);
        const Name = std.meta.Tag(filter.Transfer);
        const name = std.meta.stringToEnum(Name, text(child, "type") orelse "") orelse continue;
        result[i] = switch (name) {
            .identity => .identity,
            .table => .{ .table = try self.numbers(child, "tableValues") orelse &.{} },
            .discrete => .{ .discrete = try self.numbers(child, "tableValues") orelse &.{} },
            .linear => .{ .linear = .{
                .slope = numberOf(child, "slope", 1),
                .intercept = numberOf(child, "intercept", 0),
            } },
            .gamma => .{ .gamma = .{
                .amplitude = numberOf(child, "amplitude", 1),
                .exponent = numberOf(child, "exponent", 1),
                .offset = numberOf(child, "offset", 0),
            } },
        };
    }
    return result;
}

fn operator(e: *const Element) filter.CompositeOperator {
    const Name = std.meta.Tag(filter.CompositeOperator);
    switch (std.meta.stringToEnum(Name, text(e, "operator") orelse "") orelse .over) {
        .arithmetic => return .{ .arithmetic = .{
            numberOf(e, "k1", 0),
            numberOf(e, "k2", 0),
            numberOf(e, "k3", 0),
            numberOf(e, "k4", 0),
        } },
        inline else => |name| return name,
    }
}

fn convolution(self: *FilterBuilder, e: *const Element) Error!Kind {
    const in = self.input(e, "in");
    const kernel = try self.numbers(e, "kernelMatrix") orelse &.{};
    var order: [2]u32 = .{ 3, 3 };
    if (pair(e, "order")) |sides| if (sides[0] >= 1 and sides[1] >= 1) {
        order = .{ math.lossyCast(u32, sides[0]), math.lossyCast(u32, sides[1]) };
    };
    // One that contradicts itself does nothing.
    if (kernel.len != @as(u64, order[0]) * order[1])
        return .{ .offset = .{ .in = in, .by = .{ 0, 0 } } };
    var divisor = numberOf(e, "divisor", 0);
    if (divisor == 0) {
        var size: f32 = 0;
        for (kernel) |k| {
            divisor += k;
            size += @abs(k);
        }
        // Numbers such as 0.1 are not exact, so a sum of zero leaves a trace.
        if (@abs(divisor) < 1e-6 * size) divisor = 0;
    }
    const Mode = @FieldType(filter.Convolution, "edge_mode");
    return .{ .convolve_matrix = .{ .in = in, .convolution = .{
        .columns = order[0],
        .rows = order[1],
        .kernel = kernel,
        .divisor = if (divisor == 0) 1 else divisor,
        .bias = numberOf(e, "bias", 0),
        .target_x = target(e, "targetX", order[0]),
        .target_y = target(e, "targetY", order[1]),
        .edge_mode = std.meta.stringToEnum(Mode, text(e, "edgeMode") orelse "") orelse .duplicate,
        .preserve_alpha = is(e, "preserveAlpha", "true"),
    } } };
}

fn target(e: *const Element, name: []const u8, order: u32) u32 {
    const middle = order / 2;
    const own = @trunc(numberOf(e, name, @floatFromInt(middle)));
    return if (own >= 0 and own < @as(f32, @floatFromInt(order))) @trunc(own) else middle;
}

fn lighting(self: *FilterBuilder, e: *const Element, scope: *const Scope) Error!Kind {
    const in = self.input(e, "in");
    var it = e.first;
    const source: @FieldType(filter.Lighting, "source") = while (it) |light| : (it = light.next) {
        try self.charge(light);
        switch (light.tag) {
            .feDistantLight => break .{ .distant = .{
                .azimuth = numberOf(light, "azimuth", 0),
                .elevation = numberOf(light, "elevation", 0),
            } },
            .fePointLight => break .{ .point = point(light, .{ "x", "y", "z" }) },
            .feSpotLight => break .{ .spot = .{
                .position = point(light, .{ "x", "y", "z" }),
                .points_at = point(light, .{ "pointsAtX", "pointsAtY", "pointsAtZ" }),
                .exponent = numberOf(light, "specularExponent", 1),
                .cone = number(light, "limitingConeAngle"),
            } },
            else => {},
        }
        // In the dark nothing shows.
    } else return .{ .color_matrix = .{ .in = in, .matrix = @splat(0) } };
    const written = value.color(scope.get(.@"lighting-color") orelse "") orelse
        value.ColorValue{ .color = .{ .r = 255, .g = 255, .b = 255 } };
    const color = colorOf(scope, written);
    return .{ .lighting = .{ .in = in, .lighting = .{
        .source = source,
        .reflection = if (e.tag == .feDiffuseLighting)
            .{ .diffuse = numberOf(e, "diffuseConstant", 1) }
        else
            .{ .specular = .{
                .constant = numberOf(e, "specularConstant", 1),
                .exponent = numberOf(e, "specularExponent", 1),
            } },
        .surface_scale = numberOf(e, "surfaceScale", 1),
        .color = .{ color.r, color.g, color.b },
    } } };
}

fn point(e: *const Element, names: [3][]const u8) [3]f32 {
    var result: [3]f32 = undefined;
    for (&result, names) |*out, name| out.* = numberOf(e, name, 0);
    return result;
}

fn turbulence(e: *const Element) Kind {
    const frequency = pair(e, "baseFrequency") orelse .{ 0, 0 };
    const octaves = @round(numberOf(e, "numOctaves", 1));
    return .{ .turbulence = .{
        .kind = if (is(e, "type", "fractalNoise")) .fractal_noise else .turbulence,
        .frequency = .{ frequency[0], frequency[1] },
        .octaves = if (octaves < 0) 1 else math.lossyCast(u32, octaves),
        .seed = math.lossyCast(i32, @trunc(numberOf(e, "seed", 0))),
        .stitch = is(e, "stitchTiles", "stitch"),
    } };
}

fn channel(name: ?[]const u8) filter.Effect.Channel {
    const letter = name orelse return .alpha;
    if (letter.len != 1) return .alpha;
    return switch (letter[0]) {
        'R' => .red,
        'G' => .green,
        'B' => .blue,
        else => .alpha,
    };
}

/// The element or image that an feImage shows. Null if that draws nothing.
fn picture(self: *FilterBuilder, scope: *const Scope, region: Box) Error!?*const Tree.Group {
    const b = self.builder;
    const link = scope.element.get(.href) orelse return null;
    try b.enter();
    defer b.depth -= 1;
    const id = value.href(link) orelse return self.file(scope, region);
    const shown = b.elements.ids.get(id) orelse return null;
    var frame: Builder.Frame = .init(.{});
    try b.add(shown, try b.place(shown.up orelse return null), self.state, &frame);
    if (frame.group.first == null) return null;
    frame.group.close();
    const group = try b.arena.create(Tree.Group);
    group.* = frame.group;
    return group;
}

/// The image that an feImage links to, fitted to the region.
fn file(self: *FilterBuilder, scope: *const Scope, region: Box) Error!?*const Tree.Group {
    const b = self.builder;
    if (!region.hasArea()) return null;
    const found = try Picture.load(b, scope.element) orelse return null;
    const group = try b.arena.create(Tree.Group);
    group.* = .{};
    try found.add(b, group, .{
        .box = .{ .left = 0, .top = 0, .right = region.width(), .bottom = region.height() },
        .aspect = Builder.aspectRatio(scope.element),
        .smoothing = scope.style.smoothing,
    });
    group.close();
    return group;
}

// Attributes that only these elements have.

fn text(e: *const Element, name: []const u8) ?[]const u8 {
    for (e.attributes) |attr|
        if (attr.namespace == .none and mem.eql(u8, attr.name, name)) return attr.value;
    return null;
}

fn is(e: *const Element, name: []const u8, wanted: []const u8) bool {
    return mem.eql(u8, text(e, name) orelse return false, wanted);
}

fn number(e: *const Element, name: []const u8) ?f32 {
    return @floatCast(value.number(text(e, name) orelse return null) orelse return null);
}

fn numberOf(e: *const Element, name: []const u8, default: f32) f32 {
    return number(e, name) orelse default;
}

/// One number stands for both.
fn pair(e: *const Element, name: []const u8) ?[2]f32 {
    var it: value.Numbers = .init(text(e, name) orelse return null);
    const first = (it.next() catch return null) orelse return null;
    const second = (it.next() catch return null) orelse first;
    if ((it.next() catch return null) != null) return null;
    return .{ @floatCast(first), @floatCast(second) };
}

/// Null if one of them is not a number.
fn numbers(self: *FilterBuilder, e: *const Element, name: []const u8) Error!?[]const f32 {
    var list: std.ArrayList(f32) = .empty;
    var it: value.Numbers = .init(text(e, name) orelse return null);
    while (it.next() catch return null) |n| {
        try list.append(self.builder.arena, @floatCast(n));
    }
    try self.builder.count(list.items.len / 16);
    return list.items;
}
