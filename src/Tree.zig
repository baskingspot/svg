//! What a document draws, with nothing left to look up: groups, images and paths whose
//! colors, lengths and references Builder.zig resolved. Renderer.zig draws any
//! group of it, at any size, without changing it. Patterns, masks, markers and
//! glyphs are groups too.

const std = @import("std");
const math = std.math;

const raster = @import("raster");

const effects = @import("effects.zig");
const blend = @import("filter/blend.zig");
const Image = @import("Image.zig");
const outline = @import("outline.zig");
const Gradient = @import("Shader.zig").Gradient;
const Transform = @import("Transform.zig");
const value = @import("value.zig");

/// In user units, `width` by `height` of them.
root: Group,
width: f32,
height: f32,

pub const Node = struct {
    next: ?*Node,
    content: Content,

    pub const Content = union(enum) { group: Group, image: Image, path: Path };

    pub fn init(content: Content) Node {
        return .{ .next = null, .content = content };
    }
};

// ast-grep-ignore: public-struct-field-default -- SVG group schema: initial paint, empty links
pub const Group = struct {
    /// From the units of the children to those of the parent.
    transform: Transform = .{},
    opacity: f32 = 1,
    /// Draw the children on their own before they meet what is below.
    isolate: bool = false,
    clip: ?*const Clip = null,
    mask: ?*const Mask = null,
    blend_mode: blend.Mode = .normal,
    /// They apply in this order, before the clip path.
    filters: []const effects.Filter = &.{},
    first: ?*Node = null,
    last: ?*Node = null,
    /// Around all that the children draw, in their units. Null if that is nothing.
    ink: ?Box = null,
    /// Whether it draws only one color or gradient, so that nothing in it overlaps.
    is_single: bool = false,
    /// Whether something in it blends with what is below the group, unless that is kept apart.
    blends: bool = false,
    /// What box found, once it looked.
    object_box: ??Box = null,

    pub fn append(group: *Group, node: *Node) void {
        if (group.last) |last| last.next = node else group.first = node;
        group.last = node;
    }

    /// Take over the children of another group.
    pub fn adopt(group: *Group, other: *const Group) void {
        const first = other.first orelse return;
        if (group.last) |last| last.next = first else group.first = first;
        group.last = other.last;
    }

    /// Whether the children can meet what is below one at a time.
    pub fn isPlain(group: *const Group) bool {
        return group.opacity == 1 and !group.isolate and group.clip == null and
            group.mask == null and group.blend_mode == .normal and group.filters.len == 0;
    }

    /// Call when all children are there.
    pub fn close(group: *Group) void {
        var it = group.first;
        while (it) |node| : (it = node.next) {
            if (node.content == .group) {
                const inner = &node.content.group;
                if (inner.blend_mode != .normal or (inner.isPlain() and inner.blends))
                    group.blends = true;
            }
            const child = switch (node.content) {
                .image => |*image| image.area.hull,
                .path => |*path| path.ink(),
                .group => |*inner| inner.inkInParent(),
            } orelse continue;
            group.ink = if (group.ink) |ink| ink.join(child) else child;
        }
        const node = group.first orelse return;
        group.is_single = node.next == null and switch (node.content) {
            .image => true,
            .path => |*path| path.fill == null or path.stroke == null,
            .group => |*inner| inner.is_single,
        };
    }

    /// Call after close. A filter can also draw where the children do not.
    pub fn filter(group: *Group, filters: []const effects.Filter) void {
        if (filters.len == 0) return;
        group.filters = filters;
        group.ink = effects.around(filters);
        group.is_single = false;
    }

    fn inkInParent(group: *const Group) ?Box {
        var result = group.ink orelse return null;
        if (group.clip) |clip| {
            const inside = clip.root.ink orelse return null;
            result = result.meet(inside.map(clip.transform)) orelse return null;
        }
        if (group.mask) |mask| result = result.meet(mask.ink() orelse return null) orelse
            return null;
        return result.map(group.transform);
    }

    /// The object bounding box in the units of the children. It ignores strokes,
    /// clip paths and visibility. Null without children that have one.
    pub fn box(group: *Group) ?Box {
        if (group.object_box) |known| return known;
        var result: ?Box = null;
        var it = group.first;
        while (it) |node| : (it = node.next) {
            const child = switch (node.content) {
                .image => |*image| image.area.hull,
                .path => |*path| outline.box(path.commands, .tight),
                .group => |*inner| if (inner.box()) |b| b.map(inner.transform) else null,
            } orelse continue;
            result = if (result) |r| r.join(child) else child;
        }
        group.object_box = result;
        return result;
    }
};

/// Shows what lies in one of the shapes. They ignore their paint.
// ast-grep-ignore: public-struct-field-default -- SVG clip schema: identity, no outer clip
pub const Clip = struct {
    /// From the units of the shapes to those of the children it clips.
    transform: Transform = .{},
    root: Group,
    /// Another one that applies as well.
    clip: ?*const Clip = null,
};

/// Shows as much as the paint in the group is bright, or opaque.
// ast-grep-ignore: public-struct-field-default -- SVG mask schema: luminance and identity
pub const Mask = struct {
    /// A rectangle in the units of the children it masks. Outside it nothing shows.
    region: *const Clip,
    /// From the units of the group to those of the children it masks.
    transform: Transform = .{},
    root: Group,
    kind: Kind = .luminance,
    /// Another one that applies as well.
    mask: ?*const Mask = null,

    pub const Kind = enum { luminance, linear_luminance, alpha };

    /// Around all that shows, in the units of the children it masks.
    pub fn ink(mask: *const Mask) ?Box {
        const paint = mask.root.ink orelse return null;
        return paint.map(mask.transform).meet(mask.region.root.ink orelse return null);
    }
};

// ast-grep-ignore: public-struct-field-default -- SVG path schema: initial fill and stroke
pub const Path = struct {
    /// Contours stay open where the file does not close them.
    commands: []const raster.Command,
    /// Around the control points.
    hull: Box,
    fill: ?Fill = null,
    stroke: ?Stroke = null,
    stroke_first: bool = false,
    smooth: bool = true,
    /// Whether this is a rectangle with sharp corners and the size of the hull.
    is_rect: bool = false,

    /// A box around all ink. Null without any.
    pub fn ink(path: *const Path) ?Box {
        const stroke = path.stroke orelse return if (path.fill == null) null else path.hull;
        const reach: f64 = stroke.reach();
        return .{
            .left = path.hull.left - reach,
            .top = path.hull.top - reach,
            .right = path.hull.right + reach,
            .bottom = path.hull.bottom + reach,
        };
    }
};

pub const Paint = union(enum) {
    color: value.Color,
    gradient: *const Gradient,
    pattern: *const Pattern,
};

/// Copies of a tile next to each other that cover the plane.
pub const Pattern = struct {
    /// What each tile shows of it lies between the origin and its size.
    root: Group,
    width: f64,
    height: f64,
    /// From the units of the tile at the origin to those of the path.
    transform: Transform,
};

// ast-grep-ignore: public-struct-field-default -- SVG fill schema: opaque nonzero
pub const Fill = struct {
    paint: Paint,
    opacity: f32 = 1,
    rule: raster.Rule = .nonzero,
};

// ast-grep-ignore: public-struct-field-default -- SVG stroke schema: initial paint
pub const Stroke = struct {
    paint: Paint,
    opacity: f32 = 1,
    /// Half of the width.
    radius: f64,
    cap: raster.Cap = .butt,
    join: raster.Join = .miter,
    miter_limit: f64 = 4,
    /// Lengths of dashes and gaps in turn, and where to start, in radii.
    dashes: []const f64 = &.{},
    dash_offset: f64 = 0,

    pub fn pen(stroke: *const Stroke, t: Transform) raster.Pen {
        const r = stroke.radius;
        return .{
            .matrix = .{ t.a * r, t.b * r, t.c * r, t.d * r },
            .cap = stroke.cap,
            .join = stroke.join,
            .miter_limit = stroke.miter_limit,
            .dashes = stroke.dashes,
            .dash_offset = stroke.dash_offset,
        };
    }

    fn reach(stroke: *const Stroke) f64 {
        return stroke.pen(.{}).reach();
    }
};

/// Never empty in the sense of null, but it may have no width or height.
pub const Box = struct {
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,

    pub fn width(box: Box) f64 {
        return box.right - box.left;
    }

    pub fn height(box: Box) f64 {
        return box.bottom - box.top;
    }

    /// Whether it has an area, as a unit for lengths needs.
    pub fn hasArea(box: Box) bool {
        return box.width() > 0 and box.height() > 0 and
            math.isFinite(box.width()) and math.isFinite(box.height());
    }

    /// Maps the unit square to the box.
    pub fn transform(box: Box) Transform {
        return .{ .a = box.width(), .d = box.height(), .e = box.left, .f = box.top };
    }

    pub fn join(a: Box, b: Box) Box {
        return .{
            .left = @min(a.left, b.left),
            .top = @min(a.top, b.top),
            .right = @max(a.right, b.right),
            .bottom = @max(a.bottom, b.bottom),
        };
    }

    pub fn meet(a: Box, b: Box) ?Box {
        const both: Box = .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
        return if (both.left <= both.right and both.top <= both.bottom) both else null;
    }

    /// The box around the transformed corners.
    pub fn map(box: Box, t: Transform) Box {
        const x: [2]f64 = .{ box.left, box.right };
        const y: [2]f64 = .{ box.top, box.bottom };
        var result: ?Box = null;
        for (x) |px| for (y) |py| {
            const qx = t.a * px + t.c * py + t.e;
            const qy = t.b * px + t.d * py + t.f;
            const corner: Box = .{ .left = qx, .top = qy, .right = qx, .bottom = qy };
            result = if (result) |r| r.join(corner) else corner;
        };
        return result.?;
    }
};
