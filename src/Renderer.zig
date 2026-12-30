//! Draws groups of a tree to layers. Every transform leads to the pixels of the
//! canvas, whichever layer they are on, so a group looks the same on its own
//! layer as directly on the canvas.

const std = @import("std");
const Allocator = std.mem.Allocator;

const raster = @import("raster");

const effects = @import("effects.zig");
const filter = @import("filter.zig");
const blend = @import("filter/blend.zig");
const Image = @import("Image.zig");
const Layer = @import("Layer.zig");
const Mask = Layer.Mask;
const Rect = Layer.Rect;
const Shader = @import("Shader.zig");
const Tile = @import("Tile.zig");
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");

const Renderer = @This();

pub const Error = Allocator.Error || error{LimitExceeded};

/// Counts what is allocated at a time, so use no other one.
gpa: Allocator,
/// What drawing may still cost, as about one unit per pixel and per edge.
work: u64,
/// Filters see and draw nothing beyond it, however large their regions are.
far: Rect,
scratch: raster.GrowingScratch,
/// Of the path being drawn.
commands: std.ArrayList(raster.Command),
/// Files that were decoded for this image, as one can show many times. Null for
/// a broken one.
pictures: std.AutoHashMapUnmanaged(*const Image.Source, ?Layer),

pub fn init(gpa: Allocator, work: u64, canvas: Rect) Renderer {
    // As far as resvg goes.
    const x: i32 = @intCast(2 * canvas.width());
    const y: i32 = @intCast(2 * canvas.height());
    const far: Rect = .{
        .left = canvas.left - x,
        .top = canvas.top - y,
        .right = canvas.right + x,
        .bottom = canvas.bottom + y,
    };
    return .{
        .gpa = gpa,
        .work = work,
        .far = far,
        .scratch = .init(gpa, .{}),
        .commands = .empty,
        .pictures = .empty,
    };
}

pub fn deinit(self: *Renderer) void {
    var it = self.pictures.valueIterator();
    while (it.next()) |picture| if (picture.*) |*layer| layer.deinit(self.gpa);
    self.pictures.deinit(self.gpa);
    self.commands.deinit(self.gpa);
    self.scratch.deinit();
    self.* = undefined;
}

/// What going to another node costs at least.
const step = 64;
/// What the rasterizer counts as one takes as long as this many pixels.
const edge = 16;
/// What it may count for the dashes of one path.
const dashes_max = 1 << 21;

/// Where to draw, and how much of it shows.
// ast-grep-ignore: public-struct-field-default -- options: unmasked full opacity
pub const Target = struct {
    layer: *const Layer,
    /// Pixels that may change, all of them on the layer.
    box: Rect,
    /// It covers at least the box.
    mask: ?*const Mask = null,
    opacity: f32 = 1,
};

/// Draw a group with its effects. The transform is that of the group's parent.
pub fn draw(
    self: *Renderer,
    group: *const Tree.Group,
    around: Transform,
    target: Target,
) Error!void {
    const transform = around.multiply(group.transform);
    const ink = group.ink orelse return;
    if (group.opacity == 0) return;
    var inner = target;
    inner.box = target.box.meet(Rect.around(ink.map(transform)) orelse return) orelse return;
    if (group.isPlain()) return self.children(group, transform, inner);
    if (group.mask) |source| {
        const shown = (source.ink() orelse return).map(transform);
        inner.box = inner.box.meet(Rect.around(shown) orelse return) orelse return;
    }

    var mask: ?Mask = null;
    defer if (mask) |*m| m.deinit(self.gpa);
    if (group.clip) |clip| {
        inner.box = pixels: {
            // Most clip paths are viewports, and many of those end between pixels.
            const own = transform.multiply(clip.transform);
            if (clip.clip == null) if (alignedBox(&clip.root, own)) |box|
                break :pixels inner.box.meet(box) orelse return;
            const shown = (clip.root.ink orelse return).map(own);
            const box = inner.box.meet(Rect.around(shown) orelse return) orelse return;
            mask = try self.clipMask(clip, transform, box);
            break :pixels box;
        };
    }
    if (group.mask) |source| {
        var other = try self.maskOf(source, transform, inner.box);
        if (mask) |*m| {
            defer other.deinit(self.gpa);
            m.intersect(&other);
        } else mask = other;
    }
    // A child that is alone cannot show through another one, and a mask without
    // partly covered pixels cuts all children alike. Blending depends on what is below.
    const is_direct = group.blend_mode == .normal and !group.blends and
        (group.is_single or (group.opacity == 1 and !group.isolate and
            group.filters.len == 0 and (mask == null or mask.?.isCrisp())));
    if (mask) |*m| {
        if (inner.mask) |outer| m.intersect(outer);
        inner.mask = m;
    }
    inner.opacity *= group.opacity;
    if (is_direct) return self.children(group, transform, inner);

    var layer = if (group.filters.len == 0)
        try self.content(group, transform, inner.box)
    else
        try self.filtered(group, transform, inner.box) orelse return;
    defer layer.deinit(self.gpa);
    inner.box = inner.box.meet(layer.box) orelse return;
    // Blending takes longer than the rest.
    const cost: u64 = if (group.blend_mode == .normal) 1 else 4;
    try self.spend(cost * inner.box.area());
    const width = inner.box.width();
    var y = inner.box.top;
    while (y < inner.box.bottom) : (y += 1) {
        const below = inner.layer.row(y, inner.box.left, width);
        const own = layer.row(y, inner.box.left, width);
        const levels = if (inner.mask) |m| m.row(y, inner.box.left, width) else null;
        if (group.blend_mode == .normal)
            Layer.composite(below, own, levels, inner.opacity)
        else
            blend.blend(group.blend_mode, below, own, levels, inner.opacity);
    }
}

/// What the children of a group draw in a box, on a layer of its own and
/// without the effects of the group. The transform is that of the children.
pub fn content(
    self: *Renderer,
    group: *const Tree.Group,
    transform: Transform,
    box: Rect,
) Error!Layer {
    try self.spend(box.area());
    var layer: Layer = try .init(self.gpa, box);
    errdefer layer.deinit(self.gpa);
    try self.children(group, transform, .{ .layer = &layer, .box = box });
    return layer;
}

/// The same after the filters of the group. The layer can be larger or smaller
/// than the box, and is null if nothing shows.
fn filtered(
    self: *Renderer,
    group: *const Tree.Group,
    transform: Transform,
    box: Rect,
) Error!?Layer {
    // Effects work in the directions of the group's own axes. Draw it upright
    // at its final size, and turn, skew or mirror the result.
    const x = std.math.hypot(transform.a, transform.b);
    const y = std.math.hypot(transform.c, transform.d);
    if (!(x > 0 and y > 0)) return null;
    const turn: Transform = .{
        .a = transform.a / x,
        .b = transform.b / x,
        .c = transform.c / y,
        .d = transform.d / y,
    };
    const trace = 1e-9;
    if (turn.a > 0 and turn.d > 0 and @abs(turn.b) < trace and @abs(turn.c) < trace)
        return self.upright(group, transform);
    const back = turn.invert() orelse return null;
    var own = back.multiply(transform);
    own.b = 0;
    own.c = 0;
    const far = self.far;
    defer self.far = far;
    self.far = Rect.around(boxOf(far).map(back)) orelse return null;
    var layer = try self.upright(group, own) orelse return null;
    defer layer.deinit(self.gpa);
    return self.turned(&layer, turn, back, box);
}

/// For a transform that only moves and scales up or down.
fn upright(self: *Renderer, group: *const Tree.Group, transform: Transform) Error!?Layer {
    var region: ?Rect = null;
    for (group.filters) |*f| if (f.pixels(transform)) |own| {
        region = if (region) |known| known.join(own) else own;
    };
    const box = (region orelse return null).meet(self.far) orelse return null;
    var layer = try self.content(group, transform, box);
    errdefer layer.deinit(self.gpa);
    for (group.filters) |*f| try self.applyFilter(f, transform, &layer);
    return layer;
}

fn applyFilter(
    self: *Renderer,
    source: *const effects.Filter,
    transform: Transform,
    layer: *const Layer,
) Error!void {
    try self.spend(step * @as(u64, source.effects.len));
    const region = source.pixels(transform) orelse return @memset(layer.pixels, @splat(0));
    var pictures: std.ArrayList(Layer) = .empty;
    defer {
        for (pictures.items) |*picture| picture.deinit(self.gpa);
        pictures.deinit(self.gpa);
    }
    const list = try self.gpa.alloc(filter.Effect, source.effects.len);
    defer self.gpa.free(list);
    for (list, source.effects) |*out, *effect| {
        const own = effect.pixels(transform);
        out.* = .{
            .region = own,
            .color_space = effect.color_space,
            .kind = switch (effect.kind) {
                .pixels => |kind| effects.scaled(kind, transform),
                .picture => |group| picture: {
                    const shown = (own orelse region).meet(layer.box) orelse
                        break :picture .{ .merge = .{ .in = &.{} } };
                    try pictures.ensureUnusedCapacity(self.gpa, 1);
                    const corner: Transform = .{ .e = effect.region.left, .f = effect.region.top };
                    const picture = try self.content(group, transform.multiply(corner), shown);
                    pictures.appendAssumeCapacity(picture);
                    break :picture .{ .image = picture };
                },
            },
        };
    }
    const graph: filter.Graph = .{ .effects = list, .region = region };
    filter.apply(self.gpa, graph, layer.*, &self.work) catch |err| switch (err) {
        // Numbers beyond all bounds.
        error.InvalidFilter => @memset(layer.pixels, @splat(0)),
        else => |e| return e,
    };
}

/// Take a part of the canvas from a layer whose pixels lie elsewhere.
fn turned(
    self: *Renderer,
    layer: *const Layer,
    turn: Transform,
    back: Transform,
    box: Rect,
) Error!?Layer {
    const sides = boxOf(layer.box);
    const seen = box.meet(Rect.around(sides.map(turn)) orelse return null) orelse return null;
    const corners = [_]raster.Command{
        .{ .move = .{ .x = @floatCast(sides.left), .y = @floatCast(sides.top) } },
        .{ .line = .{ .x = @floatCast(sides.right), .y = @floatCast(sides.top) } },
        .{ .line = .{ .x = @floatCast(sides.right), .y = @floatCast(sides.bottom) } },
        .{ .line = .{ .x = @floatCast(sides.left), .y = @floatCast(sides.bottom) } },
        .close,
    };
    const path: Tree.Path = .{ .commands = &corners, .hull = sides };
    try self.spend(4 * @as(u64, seen.area()));
    const result: Layer = try .init(self.gpa, seen);
    errdefer self.gpa.free(result.pixels);
    var shape = try self.cover(&path, turn, .{ .fill = .nonzero }, seen) orelse return result;
    while (shape.next()) |row| {
        const pixels = result.row(row.y, row.left, row.levels.len);
        const y = @as(f64, @floatFromInt(row.y)) + 0.5;
        for (pixels, row.levels, 0..) |*pixel, level, i| {
            const x = @as(f64, @floatFromInt(row.left)) + @as(f64, @floatFromInt(i)) + 0.5;
            const color = layer.at(back.a * x + back.c * y - 0.5, back.b * x + back.d * y - 0.5);
            for (pixel, color) |*channel, own| channel.* = Layer.times(own, level);
        }
    }
    return result;
}

fn boxOf(rect: Rect) Tree.Box {
    return .{
        .left = @floatFromInt(rect.left),
        .top = @floatFromInt(rect.top),
        .right = @floatFromInt(rect.right),
        .bottom = @floatFromInt(rect.bottom),
    };
}

fn children(
    self: *Renderer,
    group: *const Tree.Group,
    transform: Transform,
    target: Target,
) Error!void {
    var it = group.first;
    while (it) |node| : (it = node.next) {
        try self.spend(step);
        switch (node.content) {
            .group => |*inner| try self.draw(inner, transform, target),
            .image => |*shown| try self.image(shown, transform, target),
            .path => |*path| {
                if (path.stroke_first) try self.stroke(path, transform, target);
                try self.fill(path, transform, target);
                if (!path.stroke_first) try self.stroke(path, transform, target);
            },
        }
    }
}

fn fill(
    self: *Renderer,
    path: *const Tree.Path,
    transform: Transform,
    target: Target,
) Error!void {
    const how = path.fill orelse return;
    const box = target.box.meet(fillBox(path, transform) orelse return) orelse return;
    try self.paint(how.paint, how.opacity, path, .{ .fill = how.rule }, transform, box, target);
}

fn stroke(
    self: *Renderer,
    path: *const Tree.Path,
    transform: Transform,
    target: Target,
) Error!void {
    const how = if (path.stroke) |*s| s else return;
    const all = Rect.around(path.ink().?.map(transform)) orelse return;
    const box = target.box.meet(all) orelse return;
    try self.paint(how.paint, how.opacity, path, .{ .stroke = how }, transform, box, target);
}

fn image(self: *Renderer, shown: *const Image, transform: Transform, target: Target) Error!void {
    const box = target.box.meet(fillBox(&shown.area, transform) orelse return) orelse return;
    const picture = try self.pictureOf(shown.source) orelse return;
    const sampler = Image.Sampler.init(shown, &picture, transform) orelse return;
    var shape = try self.cover(&shown.area, transform, .{ .fill = .nonzero }, box) orelse return;
    try self.spend(box.area() * sampler.cost());
    while (shape.next()) |row| {
        const pixels = row.place(target);
        var colors: [64]Layer.Pixel = undefined;
        var x: usize = 0;
        while (x < pixels.len) {
            const count = @min(colors.len, pixels.len - x);
            defer x += count;
            const levels = row.levels[x..][0..count];
            if (std.mem.allEqual(u8, levels, 0)) continue;
            sampler.row(row.left + @as(i32, @intCast(x)), row.y, colors[0..count]);
            Layer.composite(pixels[x..][0..count], colors[0..count], levels, target.opacity);
        }
    }
}

/// Null for a broken file.
fn pictureOf(self: *Renderer, source: *const Image.Source) Error!?Layer {
    switch (source.content) {
        .pixels => |pixels| return .{ .pixels = pixels, .box = .{
            .left = 0,
            .top = 0,
            .right = source.width,
            .bottom = source.height,
        } },
        .file => {},
    }
    const known = try self.pictures.getOrPut(self.gpa, source);
    if (known.found_existing) return known.value_ptr.*;
    known.value_ptr.* = null;
    // Decoding a pixel takes longer than blending one.
    try self.spend(4 * source.area());
    known.value_ptr.* = source.decode(self.gpa) catch |err| switch (err) {
        error.OutOfMemory, error.LimitExceeded => |e| return e,
        error.InvalidImage, error.Unsupported => null,
    };
    return known.value_ptr.*;
}

fn fillBox(path: *const Tree.Path, transform: Transform) ?Rect {
    // A line has no inside.
    return if (path.hull.hasArea()) .around(path.hull.map(transform)) else null;
}

/// Show paint in a part of a path.
fn paint(
    self: *Renderer,
    source: Tree.Paint,
    own_opacity: f32,
    path: *const Tree.Path,
    part: Part,
    transform: Transform,
    box: Rect,
    target: Target,
) Error!void {
    const opacity = own_opacity * target.opacity;
    const shader: ?Shader = switch (source) {
        .color, .pattern => null,
        .gradient => |gradient| Shader.init(gradient, transform) orelse return,
    };
    // Drawing a tile rasterizes paths too, so do it before this one.
    var tile: ?Tile = null;
    defer if (tile) |*t| t.deinit(self.gpa);
    if (source == .pattern) {
        tile = try self.drawTile(source.pattern, transform, box) orelse return;
        try self.spend(box.area() * tile.?.cost());
    }
    var shape = try self.cover(path, transform, part, box) orelse return;
    try self.spend(box.area());
    while (shape.next()) |row| {
        const pixels = row.place(target);
        if (source == .color) {
            Layer.blend(pixels, row.levels, source.color, opacity);
            continue;
        }
        var colors: [64]Shader.Color = undefined;
        var x: usize = 0;
        while (x < pixels.len) {
            const count = @min(colors.len, pixels.len - x);
            defer x += count;
            const levels = row.levels[x..][0..count];
            if (std.mem.allEqual(u8, levels, 0)) continue;
            const left = row.left + @as(i32, @intCast(x));
            if (shader) |*s| s.row(left, row.y, colors[0..count]);
            if (tile) |*t| t.row(left, row.y, colors[0..count]);
            Layer.blendEach(pixels[x..][0..count], levels, colors[0..count], opacity);
        }
    }
}

/// Draw a tile of a pattern, or the part of it that shows in a box.
fn drawTile(
    self: *Renderer,
    pattern: *const Tree.Pattern,
    transform: Transform,
    box: Rect,
) Error!?Tile {
    const plan = Tile.Plan.init(pattern, transform, box) orelse return null;
    try self.spend(plan.box.area());
    var layer: Layer = try .init(self.gpa, plan.box);
    errdefer layer.deinit(self.gpa);
    const far = self.far;
    defer self.far = far;
    self.far = far.join(plan.box);
    // The part may go on in the tile to the right and in the one below.
    for (0..2) |down| for (0..2) |right| {
        const cell = plan.cell(right, down) orelse continue;
        try self.draw(&pattern.root, cell.transform, .{ .layer = &layer, .box = cell.box });
    };
    return .{ .plan = plan, .layer = layer };
}

/// What a clip path shows of a box, for children with this transform.
fn clipMask(self: *Renderer, clip: *const Tree.Clip, transform: Transform, box: Rect) Error!Mask {
    try self.spend(box.area());
    var mask: Mask = try .init(self.gpa, box);
    errdefer mask.deinit(self.gpa);
    try self.unite(&clip.root, transform.multiply(clip.transform), &mask);
    // The outer clip path is not in the units of this one.
    if (clip.clip) |outer| {
        var other = try self.clipMask(outer, transform, box);
        defer other.deinit(self.gpa);
        mask.intersect(&other);
    }
    return mask;
}

/// What a mask and those that it refers to show of a box, for children with this transform.
fn maskOf(
    self: *Renderer,
    source: *const Tree.Mask,
    transform: Transform,
    box: Rect,
) Error!Mask {
    var result: Mask = .{ .box = box, .levels = try self.gpa.alloc(u8, box.area()) };
    errdefer result.deinit(self.gpa);
    @memset(result.levels, 255);
    var it: ?*const Tree.Mask = source;
    while (it) |mask| : (it = mask.mask) {
        try self.spend(step + box.area());
        {
            var layer = try self.content(&mask.root, transform.multiply(mask.transform), box);
            defer layer.deinit(self.gpa);
            switch (mask.kind) {
                inline else => |kind| for (result.levels, layer.pixels) |*level, pixel| {
                    level.* = Layer.times(level.*, Layer.brightness(pixel, kind));
                },
            }
        }
        // Many regions reach far around, some too far for the rasterizer.
        if (contains(&mask.region.root, transform, box)) continue;
        var region = try self.clipMask(mask.region, transform, box);
        defer region.deinit(self.gpa);
        result.intersect(&region);
    }
    return result;
}

/// Show what the shapes in a group cover too.
fn unite(self: *Renderer, group: *const Tree.Group, transform: Transform, mask: *Mask) Error!void {
    var it = group.first;
    while (it) |node| : (it = node.next) {
        try self.spend(step);
        switch (node.content) {
            .path => |*path| {
                const all = fillBox(path, transform) orelse continue;
                const box = mask.box.meet(all) orelse continue;
                const part: Part = .{ .fill = path.fill.?.rule };
                var shape = try self.cover(path, transform, part, box) orelse continue;
                while (shape.next()) |row|
                    Mask.uniteRow(mask.row(row.y, row.left, row.levels.len), row.levels);
            },
            .group => |*inner| {
                const own = transform.multiply(inner.transform);
                const clip = inner.clip orelse {
                    try self.unite(inner, own, mask);
                    continue;
                };
                const all = Rect.around((inner.ink orelse continue).map(own)) orelse continue;
                const box = mask.box.meet(all) orelse continue;
                try self.spend(box.area());
                var part: Mask = try .init(self.gpa, box);
                defer part.deinit(self.gpa);
                try self.unite(inner, own, &part);
                var shown = try self.clipMask(clip, own, box);
                defer shown.deinit(self.gpa);
                part.intersect(&shown);
                mask.unite(&part);
            },
            // Only shapes clip.
            .image => {},
        }
    }
}

/// The pixels of a group that is one rectangle along their edges.
fn alignedBox(group: *const Tree.Group, transform: Transform) ?Rect {
    const node = group.first orelse return null;
    if (node.next != null or node.content != .path) return null;
    const path = &node.content.path;
    if (!path.is_rect or (transform.b != 0 or transform.c != 0)) return null;
    const box = path.hull.map(transform);
    const near: Tree.Box = .{
        .left = @round(box.left),
        .top = @round(box.top),
        .right = @round(box.right),
        .bottom = @round(box.bottom),
    };
    // An error this small changes no level.
    const slack = 1.0 / 1024.0;
    if (@abs(near.left - box.left) > slack or @abs(near.top - box.top) > slack or
        @abs(near.right - box.right) > slack or @abs(near.bottom - box.bottom) > slack) return null;
    return .around(near);
}

/// Whether a group that is one rectangle covers all of a box.
fn contains(group: *const Tree.Group, transform: Transform, box: Rect) bool {
    if (alignedBox(group, transform)) |region|
        return if (region.meet(box)) |both| std.meta.eql(both, box) else false;
    const inverse = transform.invert() orelse return false;
    const pixels: Tree.Box = .{
        .left = @floatFromInt(box.left),
        .top = @floatFromInt(box.top),
        .right = @floatFromInt(box.right),
        .bottom = @floatFromInt(box.bottom),
    };
    const own = pixels.map(inverse);
    const region = group.ink orelse return false;
    return region.left <= own.left and region.top <= own.top and
        region.right >= own.right and region.bottom >= own.bottom;
}

const Part = union(enum) { fill: raster.Rule, stroke: *const Tree.Stroke };

/// How much of each pixel a path covers, one row at a time.
const Coverage = struct {
    rows: raster.Rows,
    box: Rect,
    smooth: bool,

    const Row = struct {
        left: i32,
        y: i32,
        /// Of the pixels from there. Nothing else in the row is covered.
        levels: []u8,

        /// The pixels of the target, after its mask took its part of the levels.
        fn place(row: *const Row, target: Target) []Layer.Pixel {
            const width = row.levels.len;
            if (target.mask) |mask| Layer.scale(row.levels, mask.row(row.y, row.left, width));
            return target.layer.row(row.y, row.left, width);
        }
    };

    fn next(self: *Coverage) ?Row {
        const row = self.rows.next() orelse return null;
        // Without smoothing a pixel is part of the shape or not.
        if (!self.smooth) for (row.levels) |*level| {
            level.* = if (level.* >= 128) 255 else 0;
        };
        return .{
            .left = self.box.left + @as(i32, @intCast(row.x)),
            .y = self.box.top + @as(i32, @intCast(row.y)),
            .levels = row.levels,
        };
    }
};

/// How much of each pixel in the box a path covers. Valid until the next call.
/// Null for a path that cannot be drawn.
fn cover(
    self: *Renderer,
    path: *const Tree.Path,
    transform: Transform,
    part: Part,
    box: Rect,
) Error!?Coverage {
    // Numbers near zero are the most precise ones.
    var own = transform;
    own.e -= @floatFromInt(box.left);
    own.f -= @floatFromInt(box.top);
    if (!path.smooth) {
        // Edges through the centers of pixels count as just past them, by more
        // than the distance between two samples of the rasterizer.
        own.e += 3.0 / 64.0;
        own.f += 3.0 / 64.0;
    }
    // Even the smallest path takes as long as some pixels.
    try self.spend(64 + box.area() + path.commands.len);
    try self.place(path.commands, own, part == .fill);
    const area: raster.Box = .{ .width = box.width(), .height = box.height() };
    const is_dashed = part == .stroke and part.stroke.dashes.len != 0;
    const limits: raster.GrowingScratch.Limits = .{};
    self.scratch.limits.work = @min(
        if (is_dashed) dashes_max else limits.work,
        self.work / edge,
    );
    const result = switch (part) {
        .fill => |rule| raster.fillRows(&self.scratch, self.commands.items, rule, area),
        .stroke => |s| raster.strokeRows(&self.scratch, self.commands.items, s.pen(own), area),
    };
    const rows = result catch |err| switch (err) {
        error.InvalidPath => return null,
        error.OutOfMemory => |e| return e,
        // As in resvg, one that falls into too many dashes draws nothing.
        error.PathCapacity => {
            if (!is_dashed) return error.LimitExceeded;
            try self.spend(edge * dashes_max);
            return null;
        },
        error.InvalidMask => return error.LimitExceeded,
    };
    try self.spend(edge * @as(u64, self.scratch.edge_count + self.scratch.travel));
    return .{ .rows = rows, .box = box, .smooth = path.smooth };
}

/// Transform a path into self.commands.
fn place(self: *Renderer, commands: []const raster.Command, t: Transform, closed: bool) !void {
    self.commands.clearRetainingCapacity();
    // At worst each contour is a point that needs to be closed.
    try self.commands.ensureTotalCapacity(self.gpa, commands.len * 2);
    var open = false;
    for (commands) |command| {
        // The rasterizer fills only contours that are closed.
        if (command == .move and open and closed) self.commands.appendAssumeCapacity(.close);
        open = command != .close;
        self.commands.appendAssumeCapacity(switch (command) {
            .move => |p| .{ .move = at(t, p) },
            .line => |p| .{ .line = at(t, p) },
            .quad => |q| .{ .quad = .{ .control = at(t, q.control), .to = at(t, q.to) } },
            .cubic => |c| .{ .cubic = .{
                .control1 = at(t, c.control1),
                .control2 = at(t, c.control2),
                .to = at(t, c.to),
            } },
            .close => .close,
        });
    }
    if (open and closed) self.commands.appendAssumeCapacity(.close);
}

fn at(t: Transform, p: raster.Point) raster.Point {
    const x: f64 = p.x;
    const y: f64 = p.y;
    return .{
        .x = @floatCast(t.a * x + t.c * y + t.e),
        .y = @floatCast(t.b * x + t.d * y + t.f),
    };
}

fn spend(self: *Renderer, units: u64) error{LimitExceeded}!void {
    self.work = std.math.sub(u64, self.work, units) catch return error.LimitExceeded;
}
