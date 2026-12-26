//! Draws groups of a tree to layers. Every transform leads to the pixels of the
//! canvas, whichever layer they are on, so a group looks the same on its own
//! layer as directly on the canvas.

const std = @import("std");
const Allocator = std.mem.Allocator;

const raster = @import("raster");

const blend = @import("filter/blend.zig");
const Layer = @import("Layer.zig");
const Mask = Layer.Mask;
const Rect = Layer.Rect;
const Shader = @import("Shader.zig");
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");

const Renderer = @This();

pub const Error = Allocator.Error || error{LimitExceeded};

gpa: Allocator,
/// What drawing may still cost, as about one unit per pixel and per edge.
work: u64,
scratch: Scratch,
/// Of the path being drawn.
commands: std.ArrayList(raster.Command) = .empty,
levels: std.ArrayList(u8) = .empty,

pub fn init(gpa: Allocator, work: u64) !Renderer {
    return .{ .gpa = gpa, .work = work, .scratch = try .init(gpa) };
}

pub fn deinit(self: *Renderer) void {
    self.levels.deinit(self.gpa);
    self.commands.deinit(self.gpa);
    self.scratch.deinit(self.gpa);
    self.* = undefined;
}

/// What going to another node costs at least.
const step = 64;

/// Where to draw, and how much of it shows.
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
            (mask == null or mask.?.isCrisp())));
    if (mask) |*m| {
        if (inner.mask) |outer| m.intersect(outer);
        inner.mask = m;
    }
    inner.opacity *= group.opacity;
    if (is_direct) return self.children(group, transform, inner);

    var layer = try self.content(group, transform, inner.box);
    defer layer.deinit(self.gpa);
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
    const levels = try self.cover(path, transform, .{ .fill = how.rule }, box) orelse return;
    try self.paint(how.paint, how.opacity, transform, .{ .box = box, .levels = levels }, target);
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
    const levels = try self.cover(path, transform, .{ .stroke = how }, box) orelse return;
    try self.paint(how.paint, how.opacity, transform, .{ .box = box, .levels = levels }, target);
}

fn fillBox(path: *const Tree.Path, transform: Transform) ?Rect {
    // A line has no inside.
    return if (path.hull.hasArea()) .around(path.hull.map(transform)) else null;
}

/// Show paint where the shape is. Patterns join gradients here.
fn paint(
    self: *Renderer,
    source: Tree.Paint,
    own_opacity: f32,
    transform: Transform,
    shape: Mask,
    target: Target,
) Error!void {
    const opacity = own_opacity * target.opacity;
    const shader: ?Shader = switch (source) {
        .color => null,
        .gradient => |gradient| Shader.init(gradient, transform) orelse return,
    };
    const box = shape.box;
    const width = box.width();
    try self.spend(box.area());
    var y = box.top;
    while (y < box.bottom) : (y += 1) {
        const levels = shape.row(y, box.left, width);
        if (target.mask) |mask| Layer.scale(levels, mask.row(y, box.left, width));
        const pixels = target.layer.row(y, box.left, width);
        if (shader) |*s| {
            var colors: [64]Shader.Color = undefined;
            var x: usize = 0;
            while (x < width) {
                const count = @min(colors.len, width - x);
                defer x += count;
                if (std.mem.allEqual(u8, levels[x..][0..count], 0)) continue;
                s.row(box.left + @as(i32, @intCast(x)), y, colors[0..count]);
                Layer.blendEach(
                    pixels[x..][0..count],
                    levels[x..][0..count],
                    colors[0..count],
                    opacity,
                );
            }
        } else Layer.blend(pixels, levels, source.color, opacity);
    }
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
                const levels = try self.cover(path, transform, part, box) orelse continue;
                mask.unite(&.{ .box = box, .levels = levels });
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

/// How much of each pixel in the box a path covers. Valid until the next call.
/// Null for a path that cannot be drawn.
fn cover(
    self: *Renderer,
    path: *const Tree.Path,
    transform: Transform,
    part: Part,
    box: Rect,
) Error!?[]u8 {
    // Numbers near zero are the most precise ones.
    var own = transform;
    own.e -= @floatFromInt(box.left);
    own.f -= @floatFromInt(box.top);
    // Even the smallest path takes as long as some pixels.
    try self.spend(64 + box.area() + path.commands.len);
    try self.place(path.commands, own, part == .fill);
    if (self.levels.capacity < box.area()) {
        self.levels.clearRetainingCapacity();
        try self.levels.ensureTotalCapacity(self.gpa, box.area());
    }
    self.levels.items.len = box.area();
    const levels = self.levels.items;
    const mask: raster.Mask = .{
        .pixels = levels,
        .width = box.width(),
        .height = box.height(),
        .stride = box.width(),
    };
    const result = switch (part) {
        .fill => |rule| self.scratch.fill(self.commands.items, rule, mask),
        .stroke => |s| self.scratch.stroke(self.commands.items, s.pen(own), mask),
    };
    result catch |err| switch (err) {
        error.InvalidPath => return null,
        error.OutOfMemory => |e| return e,
        // As in resvg, one that falls into too many dashes draws nothing.
        error.PathCapacity => if (part == .stroke and part.stroke.dashes.len != 0) {
            return null;
        } else return error.LimitExceeded,
        error.InvalidMask => return error.LimitExceeded,
    };
    try self.spend(self.scratch.cost());
    // Without smoothing a pixel is part of the shape or not.
    if (!path.smooth) for (levels) |*level| {
        level.* = if (level.* >= 128) 255 else 0;
    };
    return levels;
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

/// The rasterizer with its memory. raster's GrowingScratch takes this place.
const Scratch = struct {
    const Workspace = raster.Workspace(1 << 20, 65535, 2047);

    workspace: *Workspace,

    fn init(gpa: Allocator) !Scratch {
        return .{ .workspace = try gpa.create(Workspace) };
    }

    fn deinit(self: *Scratch, gpa: Allocator) void {
        gpa.destroy(self.workspace);
        self.* = undefined;
    }

    const Failure = Allocator.Error || error{ InvalidPath, InvalidMask, PathCapacity };

    fn fill(
        self: *Scratch,
        commands: []const raster.Command,
        rule: raster.Rule,
        mask: raster.Mask,
    ) Failure!void {
        try raster.fill(self.workspace, commands, rule, mask);
    }

    fn stroke(
        self: *Scratch,
        commands: []const raster.Command,
        pen: raster.Pen,
        mask: raster.Mask,
    ) Failure!void {
        try raster.stroke(self.workspace, commands, pen, mask);
    }

    fn cost(self: *const Scratch) u64 {
        return self.workspace.edge_count + self.workspace.travel;
    }
};
