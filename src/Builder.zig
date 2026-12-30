//! Turns the elements of a document into the tree that Renderer.zig draws. It
//! inherits styles from the top down, follows references and resolves every
//! length, so a `<use>` needs no copy of what it repeats. Where SVG leaves a
//! mistake open, do what resvg does.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const build_options = @import("options");
const raster = @import("raster");

const Cycles = @import("Cycles.zig");
const Document = @import("Document.zig");
const Elements = @import("Elements.zig");
const Element = Elements.Element;
const Key = Elements.Key;
const blend = @import("filter/blend.zig");
const FilterBuilder = @import("FilterBuilder.zig");
const FontStyle = @import("FontStyle.zig");
const Image = @import("Image.zig");
const outline = @import("outline.zig");
const path = @import("path.zig");
const Picture = @import("Picture.zig");
const Shader = @import("Shader.zig");
const TextBuilder = @import("TextBuilder.zig");
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");
const Box = Tree.Box;
const Typefaces = @import("Typefaces.zig");
const value = @import("value.zig");
const vertices = @import("vertices.zig");

const Builder = @This();

pub const Error = Allocator.Error || error{LimitExceeded};

/// For the tree.
arena: Allocator,
/// For what the tree does not need.
scratch: Allocator,
elements: *const Elements,
/// Its limits are what is left of them, apart from nodes and depth.
options: *Document.Options,
typefaces: *Typefaces,
/// The id of an element of the root, if the others are not to be drawn.
only: ?[]const u8,
unsupported: Document.Features,
/// Elements drawn, and what else takes as long.
nodes: usize,
/// Elements and references around the one being read.
depth: usize,
/// The greatest depth since the closest definition around began.
deepest: usize,
/// Definitions where they stand, which is what they inherit from.
scopes: std.AutoHashMapUnmanaged(*Element, *const Scope),
gradients: std.AutoHashMapUnmanaged(*Element, Server),
clips: std.AutoHashMapUnmanaged(*Element, Cached),
masks: std.AutoHashMapUnmanaged(*Element, struct {
    view: [2]f64,
    height: usize,
    mask: ?*const Tree.Mask,
}),
/// Elements whose own filter shows them again. They go without it.
circles: std.AutoHashMapUnmanaged(*Element, void),
cycles: Cycles,
/// Of paths with markers, by their commands.
corners: std.AutoHashMapUnmanaged([*]const raster.Command, []const vertices.Vertex),
pictures: Picture.Cache,
/// Room for the path being read.
commands: std.ArrayList(raster.Command),
/// And for its dashes.
dashes: std.ArrayList(f64),

pub fn init(
    arena: Allocator,
    scratch: Allocator,
    elements: *const Elements,
    options: *Document.Options,
    typefaces: *Typefaces,
) Builder {
    return .{
        .arena = arena,
        .scratch = scratch,
        .elements = elements,
        .options = options,
        .typefaces = typefaces,
        .only = null,
        .unsupported = .empty,
        .nodes = 0,
        .depth = 0,
        .deepest = 0,
        .scopes = .empty,
        .gradients = .empty,
        .clips = .empty,
        .masks = .empty,
        .circles = .empty,
        .cycles = .empty,
        .corners = .empty,
        .pictures = .empty,
        .commands = .empty,
        .dashes = .empty,
    };
}

const Cached = struct { view: [2]f64, height: usize, clip: ?*const Tree.Clip };

/// An element that is drawn or that defines something, with what it inherits.
pub const Scope = struct {
    element: *Element,
    up: ?*const Scope,
    style: Style,

    pub fn init(self: *const Builder, element: *Element, up: ?*const Scope) Scope {
        return .{
            .element = element,
            .up = up,
            .style = .init(self, element, if (up) |scope| &scope.style else null),
        };
    }

    /// A property that is not inherited, except by asking for it.
    pub fn get(scope: *const Scope, key: Key) ?[]const u8 {
        var it = scope;
        while (true) {
            const text = it.element.get(key) orelse return null;
            if (!mem.eql(u8, text, "inherit")) return text;
            it = it.up orelse return null;
        }
    }

    fn isWithin(scope: *const Scope, element: *const Element) bool {
        var it: ?*const Scope = scope;
        while (it) |around| : (it = around.up) if (around.element == element) return true;
        return false;
    }
};

/// The inherited properties.
const Style = struct {
    color: value.Color,
    font_size: f64,
    fill: value.Paint = .{ .color = black },
    fill_opacity: f32 = 1,
    fill_rule: raster.Rule = .nonzero,
    clip_rule: raster.Rule = .nonzero,
    stroke: value.Paint = .none,
    stroke_opacity: f32 = 1,
    /// Lengths here are in user units or percent.
    stroke_width: value.Length = .{ .number = 1 },
    cap: raster.Cap = .butt,
    join: raster.Join = .miter,
    miter_limit: f64 = 4,
    /// As written, with the font size where it stands.
    dashes: ?struct { text: []const u8, font_size: f64 } = null,
    dash_offset: value.Length = .{ .number = 0 },
    stroke_first: bool = false,
    /// How many of fill and stroke come before the markers.
    markers_after: usize = 2,
    visible: bool = true,
    smooth: bool = true,
    linear_light: bool = false,
    /// At the start, in the middle and at the end.
    markers: [3]?*Element = @splat(null),
    smoothing: Image.Smoothing = .cubic,
    font: FontStyle = .initial,

    fn init(self: *const Builder, element: *const Element, inherited: ?*const Style) Style {
        const initial: Style = .{
            .color = @bitCast(self.options.current_color),
            .font_size = self.options.font_size,
        };
        var style = if (inherited) |around| around.* else initial;
        if (element.get(.@"font-size")) |text| style.font_size = fontSize(text, style.font_size);
        // An invalid value counts as the initial one instead of being ignored.
        for (element.properties) |property| {
            const text = property.value;
            if (mem.eql(u8, text, "inherit")) continue;
            switch (property.key) {
                .color => style.color = switch (value.color(text) orelse
                    value.ColorValue{ .color = initial.color }) {
                    .current => style.color,
                    .color => |color| color,
                },
                .fill => style.fill = value.paint(text) orelse initial.fill,
                .@"fill-opacity" => style.fill_opacity = opacity(text),
                .@"fill-rule" => style.fill_rule = rule(text),
                .@"clip-rule" => style.clip_rule = rule(text),
                .stroke => style.stroke = value.paint(text) orelse .none,
                .@"stroke-opacity" => style.stroke_opacity = opacity(text),
                .@"stroke-width" => style.stroke_width = style.length(text) orelse
                    initial.stroke_width,
                .@"stroke-linecap" => style.cap = std.meta.stringToEnum(raster.Cap, text) orelse
                    .butt,
                .@"stroke-linejoin" => style.join = joins.get(text) orelse .miter,
                .@"stroke-miterlimit" => style.miter_limit = @max(
                    1,
                    value.number(text) orelse initial.miter_limit,
                ),
                .@"stroke-dasharray" => style.dashes = if (mem.eql(u8, text, "none")) null else .{
                    .text = text,
                    .font_size = style.font_size,
                },
                .@"stroke-dashoffset" => style.dash_offset = style.length(text) orelse
                    initial.dash_offset,
                .@"paint-order" => {
                    const order = value.paintOrder(text);
                    style.stroke_first = mem.findScalar(value.Layer, &order, .stroke).? <
                        mem.findScalar(value.Layer, &order, .fill).?;
                    style.markers_after = mem.findScalar(value.Layer, &order, .markers).?;
                },
                .visibility => style.visible = !isOneOf(text, &.{ "hidden", "collapse" }),
                .@"shape-rendering" => style.smooth = !isOneOf(
                    text,
                    &.{ "optimizeSpeed", "crispEdges" },
                ),
                .@"color-interpolation" => style.linear_light = mem.eql(u8, text, "linearRGB"),
                .@"marker-start" => style.markers[0] = self.linked(text),
                .@"marker-mid" => style.markers[1] = self.linked(text),
                .@"marker-end" => style.markers[2] = self.linked(text),
                .@"image-rendering" => style.smoothing = Image.Smoothing.parse(text) orelse
                    initial.smoothing,
                .kerning => style.font.kerning = if (style.length(text)) |own|
                    own.number != 0
                else
                    true,
                .@"letter-spacing" => style.font.letter_spacing = style.length(text) orelse
                    initial.font.letter_spacing,
                .@"word-spacing" => style.font.word_spacing = style.length(text) orelse
                    initial.font.word_spacing,
                else => |key| style.font.set(key, text),
            }
        }
        return style;
    }

    pub fn length(style: *const Style, text: []const u8) ?value.Length {
        return absolute(value.length(text) orelse return null, style.font_size);
    }
};

const joins: std.StaticStringMap(raster.Join) = .initComptime(.{
    .{ "bevel", .bevel }, .{ "miter-clip", .miter_clip }, .{ "round", .round },
});

pub const black: value.Color = .{ .r = 0, .g = 0, .b = 0 };

/// What the content of an element depends on besides its style.
pub const State = struct {
    /// Width and height that percentages refer to.
    view: [2]f64,
    /// What a `<use>` asks of the `<svg>` it refers to.
    use_size: [2]?f64,
    /// Whether this is in a clip path, where only the shapes count.
    clipping: bool,
    /// What context-fill and context-stroke refer to.
    context: ?*Context,
    /// Definitions that led here. One of them again is a circle.
    within: ?*const Definition,

    pub fn init(view: [2]f64) State {
        return .{
            .view = view,
            .use_size = .{ null, null },
            .clipping = false,
            .context = null,
            .within = null,
        };
    }
};

/// For a pattern, the element is the one that its content comes from.
pub const Definition = struct { element: *const Element, up: ?*const Definition };

/// The element around content that may take its paint.
pub const Context = struct {
    scope: *const Scope,
    state: *const State,
    transform: Transform,
    /// The element itself if its markers take the paint, and its box once
    /// something asked for it.
    path: ?*const Tree.Path,
    box: ??Box,
    /// Whether a gradient or pattern depends on where the content is.
    placed: bool,
    /// Gradients and patterns in units of the element's box, which only its
    /// content decides, and the transform from the element to the path.
    late: std.ArrayList(struct {
        server: Server,
        transform: Transform,
        path: *Tree.Path,
        use: Use,
    }),

    pub fn init(scope: *const Scope, state: *const State, transform: Transform) Context {
        return .{
            .scope = scope,
            .state = state,
            .transform = transform,
            .path = null,
            .box = null,
            .placed = false,
            .late = .empty,
        };
    }
};

const Use = enum { fill, stroke };

/// A group whose children are still coming.
pub const Frame = struct {
    group: Tree.Group,
    /// From the units of the children to those of the outermost group.
    transform: Transform,

    pub fn init(transform: Transform) Frame {
        return .{ .group = .{}, .transform = transform };
    }
};

pub fn build(self: *Builder) (Error || error{InvalidSize})!Tree {
    const root = self.elements.root;
    const scope: Scope = .init(self, root, null);
    const size = try self.rootSize(&scope);
    const view = viewBox(root) orelse
        value.ViewBox{ .x = 0, .y = 0, .width = size.width, .height = size.height };
    var top: Frame = .init(.{});
    if (self.isShown(&scope)) {
        const around: State = .init(.{ size.width, size.height });
        const state: State = .init(.{ view.width, view.height });
        top.transform = self.transformOf(&scope, .transform, &around)
            .multiply(fit(view, aspectRatio(root), size.width, size.height));
        top.group.transform = top.transform;
        if (scope.get(.@"background-color")) |text| if (value.color(text)) |color| {
            const area: Box = .{
                .left = view.x,
                .top = view.y,
                .right = view.x + view.width,
                .bottom = view.y + view.height,
            };
            const node = try self.pathNode(try outline.rect(self.arena, area, 0, 0), area);
            node.content.path.fill = .{ .paint = .{ .color = switch (color) {
                .current => scope.style.color,
                .color => |own| own,
            } } };
            top.group.append(node);
        };
        var frame: Frame = .init(top.transform);
        if (self.only) |id| {
            if (self.elements.ids.get(id)) |e| if (e != root)
                try self.add(e, try self.place(e.up.?), &state, &frame);
        } else try self.children(&scope, &state, &frame);
        try self.close(&frame, &scope, &state, &top);
        top.group.close();
    }
    var result: Tree = .{
        .root = top.group,
        .width = @floatCast(size.width),
        .height = @floatCast(size.height),
    };
    // Without any size the content decides, as in resvg.
    if (size.open) if (top.group.box()) |box| {
        const all = box.map(top.group.transform);
        if (all.right > 0 and all.bottom > 0) {
            result.width = @floatCast(all.right);
            result.height = @floatCast(all.bottom);
        }
    };
    if (!isSize(result.width) or !isSize(result.height)) return error.InvalidSize;
    return result;
}

const Size = struct { width: f64, height: f64, open: bool = false };

fn rootSize(self: *Builder, scope: *const Scope) !Size {
    const e = scope.element;
    const fallback: [2]f64 = .{ 100, 100 };
    const box = viewBox(e);
    const state: State = .init(if (box) |b| .{ b.width, b.height } else fallback);
    const width = self.lengthOf(scope, .width, &state);
    const height = self.lengthOf(scope, .height, &state);
    var size: Size = .{
        .width = width orelse state.view[0],
        .height = height orelse state.view[1],
    };
    if (box) |b| {
        // The box also has a shape, which decides what the file leaves out.
        if (width != null and height == null) size.height = b.height * size.width / b.width;
        if (width == null and height != null) size.width = b.width * size.height / b.height;
    } else size.open = isRelative(e, .width) or isRelative(e, .height);
    if (!isSize(size.width) or !isSize(size.height)) return error.InvalidSize;
    return size;
}

fn isRelative(element: *const Element, key: Key) bool {
    const length = value.length(element.get(key) orelse return true) orelse return true;
    return length.unit == .percent;
}

fn children(self: *Builder, scope: *const Scope, state: *const State, frame: *Frame) Error!void {
    var it = scope.element.first;
    while (it) |child| : (it = child.next) try self.add(child, scope, state, frame);
}

/// Add what an element draws to the group around it.
pub fn add(
    self: *Builder,
    e: *Element,
    up: *const Scope,
    state: *const State,
    parent: *Frame,
) Error!void {
    switch (e.tag) {
        .a, .g, .image, .svg, .@"switch" => if (state.clipping) return,
        .circle, .ellipse, .line, .path, .polygon, .polyline, .rect, .text, .use => {},
        .foreignObject => {},
        else => return,
    }
    try self.count(e.cost);
    try self.enter();
    defer self.depth -= 1;
    const scope: Scope = .init(self, e, up);
    if (!self.isShown(&scope)) return;
    switch (e.tag) {
        .use => return self.useElement(&scope, state, parent),
        .svg => return self.svgElement(&scope, state, parent),
        .text => if (!build_options.text) return self.unsupported.insert(.text),
        .foreignObject => return self.unsupported.insert(.foreign_object),
        else => {},
    }
    var frame = self.open(&scope, state, parent);
    switch (e.tag) {
        .a, .g => try self.children(&scope, state, &frame),
        .image => try self.image(&scope, state, &frame),
        .text => if (build_options.text) try TextBuilder.add(self, &scope, state, &frame),
        .@"switch" => {
            var it = e.first;
            while (it) |child| : (it = child.next) {
                if (child.tag == .unknown or !self.passes(child)) continue;
                try self.add(child, &scope, state, &frame);
                break;
            }
        },
        else => try self.shape(&scope, state, &frame),
    }
    try self.close(&frame, &scope, state, parent);
}

pub fn count(self: *Builder, nodes: usize) !void {
    self.nodes += nodes;
    if (self.nodes > self.options.limits.nodes) return error.LimitExceeded;
}

pub fn enter(self: *Builder) !void {
    if (self.depth == self.options.limits.depth) return error.LimitExceeded;
    self.depth += 1;
    self.deepest = @max(self.deepest, self.depth);
}

/// Use a definition again that goes this much deeper, as drawing it will.
pub fn reenter(self: *Builder, height: usize) !void {
    if (height > self.options.limits.depth - self.depth) return error.LimitExceeded;
    self.deepest = @max(self.deepest, self.depth + height);
}

fn open(self: *Builder, scope: *const Scope, state: *const State, parent: *const Frame) Frame {
    const transform = self.transformOf(scope, .transform, state);
    return within(parent, transform);
}

pub fn within(parent: *const Frame, transform: Transform) Frame {
    return .{
        .group = .{ .transform = transform },
        .transform = parent.transform.multiply(transform),
    };
}

/// Apply the effects of an element to all that it draws, and add that to its parent.
fn close(
    self: *Builder,
    frame: *Frame,
    scope: *const Scope,
    state: *const State,
    parent: *Frame,
) Error!void {
    const group = &frame.group;
    group.close();
    if (!state.clipping) {
        if (scope.get(.opacity)) |text| group.opacity = opacity(text);
        group.isolate = mem.eql(u8, scope.get(.isolation) orelse "", "isolate");
        if (scope.get(.@"mix-blend-mode")) |mode|
            group.blend_mode = std.meta.stringToEnum(blend.Mode, mode) orelse .normal;
        group.filter(try FilterBuilder.read(self, scope, state, group) orelse return);
    }
    // A clip path that is not there does nothing, but a broken one hides the element.
    if (self.clipOf(scope, state)) |definition|
        group.clip = try self.clip(definition, state, group) orelse return;
    if (!state.clipping) if (try self.maskOf(scope, state)) |definition| {
        group.mask = try self.mask(definition, state, group) orelse return;
    };
    if (group.isPlain() and group.transform.isIdentity()) return parent.group.adopt(group);
    if (group.first == null and group.filters.len == 0) return;
    const node = try self.arena.create(Tree.Node);
    node.* = .init(.{ .group = group.* });
    parent.group.append(node);
}

pub fn linked(self: *const Builder, text: ?[]const u8) ?*Element {
    return self.elements.ids.get(value.url(text orelse return null) orelse return null);
}

fn clipOf(self: *const Builder, scope: *const Scope, state: *const State) ?*Element {
    const definition = self.linked(scope.get(.@"clip-path")) orelse return null;
    if (definition.tag != .clipPath) return null;
    var it = state.within;
    while (it) |around| : (it = around.up) if (around.element == definition) return null;
    return definition;
}

/// Null if the clip path is broken or lets nothing through.
fn clip(self: *Builder, e: *Element, around: *const State, object: *Tree.Group) Error!?*Tree.Clip {
    try self.count(e.cost);
    try self.enter();
    defer self.depth -= 1;
    const scope = try self.place(e);
    const definition: Definition = .{ .element = e, .up = around.within };
    var state: State = .init(around.view);
    state.clipping = true;
    state.within = &definition;
    var result: Tree.Clip = .{ .root = .{} };
    if (e.get(.transform)) |text| {
        if (!isRegular(value.transform(text) orelse return null)) return null;
        result.transform = self.transformOf(scope, .transform, around);
    }
    const boxed = mem.eql(u8, e.get(.clipPathUnits) orelse "", "objectBoundingBox");
    if (boxed) {
        const box = object.box() orelse return null;
        if (!box.hasArea()) return null;
        result.transform = result.transform.multiply(box.transform());
    }
    const next = self.clipOf(scope, &state);
    if (next) |other| result.clip = try self.clip(other, &state, object) orelse return null;
    // Many shapes often share one.
    const shared = !boxed and next == null;
    if (shared) if (self.clips.get(e)) |known| if (mem.eql(f64, &known.view, &state.view)) {
        try self.reenter(known.height);
        return @constCast(known.clip);
    };
    const around_deepest = self.deepest;
    self.deepest = self.depth;
    defer self.deepest = @max(self.deepest, around_deepest);
    var frame: Frame = .init(.{});
    try self.children(scope, &state, &frame);
    frame.group.close();
    result.root = frame.group;
    var found: ?*Tree.Clip = null;
    if (result.root.first != null) {
        found = try self.arena.create(Tree.Clip);
        found.?.* = result;
    }
    if (shared) try self.clips.put(self.scratch, e, .{
        .view = state.view,
        .height = self.deepest - self.depth,
        .clip = found,
    });
    return found;
}

fn maskOf(self: *Builder, scope: *const Scope, state: *const State) Error!?*Element {
    const definition = self.linked(scope.get(.mask)) orelse return null;
    return if (try self.isCircular(state, definition)) null else definition;
}

/// Null if the mask is broken or lets nothing through.
fn mask(
    self: *Builder,
    e: *Element,
    around: *const State,
    object: *Tree.Group,
) Error!?*const Tree.Mask {
    if (e.tag != .mask) return null;
    try self.count(e.cost);
    try self.enter();
    defer self.depth -= 1;
    const scope = try self.place(e);
    const definition: Definition = .{ .element = e, .up = around.within };
    var state: State = .init(around.view);
    state.within = &definition;
    const region_boxed = !mem.eql(u8, e.get(.maskUnits) orelse "", "userSpaceOnUse");
    const content_boxed = mem.eql(u8, e.get(.maskContentUnits) orelse "", "objectBoundingBox");
    const next = try self.maskOf(scope, &state);
    // Many shapes often share one.
    const shared = !region_boxed and !content_boxed and next == null;
    if (shared) if (self.masks.get(e)) |known| if (mem.eql(f64, &known.view, &state.view)) {
        try self.reenter(known.height);
        return known.mask;
    };
    const around_deepest = self.deepest;
    self.deepest = self.depth;
    defer self.deepest = @max(self.deepest, around_deepest);

    var box: Box = undefined;
    if (region_boxed or content_boxed) {
        box = object.box() orelse return null;
        if (!box.hasArea()) return null;
    }
    const units: State = if (region_boxed) .init(.{ 1, 1 }) else state;
    var x = self.lengthOf(scope, .x, &units) orelse -0.1 * units.view[0];
    var y = self.lengthOf(scope, .y, &units) orelse -0.1 * units.view[1];
    var width = self.lengthOf(scope, .width, &units) orelse 1.2 * units.view[0];
    var height = self.lengthOf(scope, .height, &units) orelse 1.2 * units.view[1];
    if (region_boxed) {
        x = box.left + x * box.width();
        y = box.top + y * box.height();
        width *= box.width();
        height *= box.height();
    }
    if (!isSize(width) or !isSize(height)) return null;
    var result: Tree.Mask = .{
        .region = try self.viewport(boxAt(x, y, .{ width, height })),
        .root = .{},
    };
    if (content_boxed) result.transform = box.transform();
    if (next) |other| result.mask = try self.mask(other, &state, object) orelse return null;
    if (mem.eql(u8, scope.get(.@"mask-type") orelse "", "alpha")) {
        result.kind = .alpha;
    } else if (scope.style.linear_light) result.kind = .linear_luminance;
    var frame: Frame = .init(.{});
    try self.children(scope, &state, &frame);
    frame.group.close();
    result.root = frame.group;
    var found: ?*Tree.Mask = null;
    if (result.root.first != null) {
        found = try self.arena.create(Tree.Mask);
        found.?.* = result;
    }
    if (shared) try self.masks.put(self.scratch, e, .{
        .view = state.view,
        .height = self.deepest - self.depth,
        .mask = found,
    });
    return found;
}

/// A definition inherits from the elements around it, not from what refers to it.
pub fn place(self: *Builder, e: *Element) Error!*const Scope {
    if (self.scopes.get(e)) |known| return known;
    // Go down again from the closest element that is known.
    var unknown: std.ArrayList(*Element) = .empty;
    defer unknown.deinit(self.scratch);
    var known: ?*const Scope = null;
    var it: ?*Element = e;
    while (it) |around| : (it = around.up) {
        known = self.scopes.get(around);
        if (known != null) break;
        try unknown.append(self.scratch, around);
    }
    while (unknown.pop()) |next| {
        const scope = try self.scratch.create(Scope);
        scope.* = .init(self, next, known);
        try self.scopes.put(self.scratch, next, scope);
        known = scope;
    }
    return known.?;
}

// References and viewports.

pub fn useTarget(self: *const Builder, scope: *const Scope) ?*Element {
    const link = value.href(scope.element.get(.href) orelse return null) orelse return null;
    const target = self.elements.ids.get(link) orelse return null;
    return if (scope.isWithin(target)) null else target;
}

fn useElement(self: *Builder, scope: *const Scope, state: *const State, parent: *Frame) Error!void {
    const target = self.useTarget(scope) orelse return;
    var inner = state.*;
    inner.use_size = .{ null, null };
    const x = self.lengthOf(scope, .x, state) orelse 0;
    const y = self.lengthOf(scope, .y, state) orelse 0;
    var frame = self.open(scope, state, parent);
    var context: Context = .init(scope, state, frame.transform);
    if (target.tag == .symbol) {
        if (state.clipping) return;
        const symbol: Scope = .init(self, target, scope);
        var size: [2]f64 = undefined;
        for (&size, [_]Key{ .width, .height }, state.view) |*side, key, all| {
            const own = if (scope.element.has(key)) scope else &symbol;
            side.* = self.lengthOf(own, key, state) orelse all;
        }
        const left = x + (self.lengthOf(&symbol, .x, state) orelse 0);
        const top = y + (self.lengthOf(&symbol, .y, state) orelse 0);
        inner.context = &context;
        if (isSize(size[0]) and isSize(size[1])) {
            inner.view = size;
            if (clipsContent(&symbol)) frame.group.clip = try self.viewport(boxAt(left, top, size));
        }
        // The viewport goes around the effects of the reference, and those of
        // the symbol are inside.
        var middle = within(&frame, .{});
        var content = within(&middle, (Transform{ .e = left, .f = top })
            .multiply(viewTransform(target, size)));
        context.transform = middle.transform;
        try self.children(&symbol, &inner, &content);
        try self.close(&content, &symbol, &inner, &middle);
        try self.finish(&context, &middle.group);
        try self.close(&middle, scope, state, &frame);
        return self.wrap(&frame, parent);
    }
    frame = within(parent, frame.group.transform.multiply(.{ .e = x, .f = y }));
    context.transform = frame.transform;
    inner.context = &context;
    for (&inner.use_size, [_]Key{ .width, .height }) |*side, key|
        side.* = self.lengthOf(scope, key, state);
    try self.add(target, scope, &inner, &frame);
    try self.finish(&context, &frame.group);
    try self.close(&frame, scope, state, parent);
}

fn svgElement(self: *Builder, scope: *const Scope, state: *const State, parent: *Frame) Error!void {
    const e = scope.element;
    const x = self.lengthOf(scope, .x, state) orelse 0;
    const y = self.lengthOf(scope, .y, state) orelse 0;
    var size: [2]f64 = undefined;
    for (&size, state.use_size, [_]Key{ .width, .height }, state.view) |*side, use, key, all|
        side.* = use orelse self.lengthOf(scope, key, state) orelse all;
    var inner = state.*;
    inner.use_size = .{ null, null };
    const valid = isSize(size[0]) and isSize(size[1]);
    if (viewBox(e)) |view| {
        inner.view = .{ view.width, view.height };
    } else if (valid) inner.view = size;
    var frame = self.open(scope, state, parent);
    // One without a size is as large as the viewport around it, which clips already.
    const sized = state.use_size[0] != null or state.use_size[1] != null or
        (e.has(.width) and e.has(.height));
    if (valid and sized and clipsContent(scope))
        frame.group.clip = try self.viewport(boxAt(x, y, size));
    var content = within(&frame, (Transform{ .e = x, .f = y }).multiply(viewTransform(e, size)));
    try self.children(scope, &inner, &content);
    try self.close(&content, scope, &inner, &frame);
    try self.wrap(&frame, parent);
}

// Close a group that no element stands for.
pub fn wrap(self: *Builder, frame: *Frame, parent: *Frame) Error!void {
    if (frame.group.first == null) return;
    frame.group.close();
    const node = try self.arena.create(Tree.Node);
    node.* = .init(.{ .group = frame.group });
    parent.group.append(node);
}

/// A clip path that shows one rectangle.
pub fn viewport(self: *Builder, box: Box) Error!*const Tree.Clip {
    const node = try self.pathNode(try outline.rect(self.arena, box, 0, 0), box);
    node.content.path.is_rect = true;
    node.content.path.fill = .{ .paint = .{ .color = black } };
    const result = try self.arena.create(Tree.Clip);
    result.* = .{ .root = .{} };
    result.root.append(node);
    result.root.close();
    return result;
}

fn boxAt(x: f64, y: f64, size: [2]f64) Box {
    return .{ .left = x, .top = y, .right = x + size[0], .bottom = y + size[1] };
}

fn clipsContent(scope: *const Scope) bool {
    return !isOneOf(scope.get(.overflow) orelse return true, &.{ "visible", "auto" });
}

fn viewTransform(e: *const Element, size: [2]f64) Transform {
    if (!isSize(size[0]) or !isSize(size[1])) return .{};
    return fit(viewBox(e) orelse return .{}, aspectRatio(e), size[0], size[1]);
}

fn viewBox(e: *const Element) ?value.ViewBox {
    const box = value.viewBox(e.get(.viewBox) orelse return null) orelse return null;
    return if (isSize(box.width) and isSize(box.height)) box else null;
}

pub fn aspectRatio(e: *const Element) value.AspectRatio {
    return value.aspectRatio(e.get(.preserveAspectRatio) orelse "") orelse .{};
}

/// From a view box to a viewport of the given size at the origin.
pub fn fit(box: value.ViewBox, aspect: value.AspectRatio, width: f64, height: f64) Transform {
    var x = width / box.width;
    var y = height / box.height;
    switch (aspect.fit) {
        .none => {},
        .meet => x = @min(x, y),
        .slice => x = @max(x, y),
    }
    if (aspect.fit != .none) y = x;
    const left = (width - box.width * x) * share(aspect.x);
    const top = (height - box.height * y) * share(aspect.y);
    const offset: [2]f64 = if (aspect.fit == .none) .{ 0, 0 } else .{ left, top };
    return .{ .a = x, .d = y, .e = offset[0] - box.x * x, .f = offset[1] - box.y * y };
}

fn share(alignment: value.Align) f64 {
    return switch (alignment) {
        .min => 0,
        .mid => 0.5,
        .max => 1,
    };
}

// Images, and shapes with their paint.

fn image(self: *Builder, scope: *const Scope, state: *const State, frame: *Frame) Error!void {
    const picture = try Picture.load(self, scope.element) orelse return;
    const width = self.lengthOf(scope, .width, state);
    const height = self.lengthOf(scope, .height, state);
    // A missing side keeps the shape of the picture.
    const size: [2]f64 = .{
        width orelse if (height) |h| picture.width * h / picture.height else picture.width,
        height orelse if (width) |w| picture.height * w / picture.width else picture.height,
    };
    if (!isSize(size[0]) or !isSize(size[1])) return;
    const x = self.lengthOf(scope, .x, state) orelse 0;
    const y = self.lengthOf(scope, .y, state) orelse 0;
    try picture.add(self, &frame.group, .{
        .box = boxAt(x, y, size),
        .aspect = aspectRatio(scope.element),
        .smoothing = scope.style.smoothing,
        .visible = scope.style.visible,
    });
}

fn shape(self: *Builder, scope: *const Scope, state: *const State, frame: *Frame) Error!void {
    const style = &scope.style;
    if (state.clipping and (!style.visible or scope.element.tag == .line)) return;
    const commands = try self.outlineOf(scope, state);
    if (commands.len < 2) return;
    // References measure a path again.
    try self.count(commands.len / 64);
    // A path beyond all numbers draws nothing.
    const hull = outline.box(commands, .hull) orelse return;
    const node = try self.pathNode(commands, hull);
    const p = &node.content.path;
    p.smooth = style.smooth;
    p.stroke_first = style.stroke_first;
    if (state.clipping) {
        frame.group.append(node);
        p.fill = .{ .paint = .{ .color = black }, .rule = style.clip_rule };
        return;
    }
    if (!style.visible) return frame.group.append(node);
    var filled = p;
    var stroked = p;
    const marked = !mem.allEqual(?*Element, &style.markers, null);
    if (marked and style.markers_after == 0) try self.markers(scope, state, p, frame);
    frame.group.append(node);
    if (marked and style.markers_after == 1) {
        try self.markers(scope, state, p, frame);
        const other = try self.pathNode(commands, hull);
        other.content.path.smooth = style.smooth;
        frame.group.append(other);
        (if (style.stroke_first) &filled else &stroked).* = &other.content.path;
    }
    if (marked and style.markers_after == 2) try self.markers(scope, state, p, frame);
    try self.dress(
        scope,
        state,
        .{ .path = filled, .transform = frame.transform },
        .{ .path = stroked, .transform = frame.transform },
    );
}

/// Give a path the fill of an element, and the same or another one its stroke.
pub fn dress(
    self: *Builder,
    scope: *const Scope,
    state: *const State,
    fill_mark: Mark,
    stroke_mark: Mark,
) Error!void {
    const style = &scope.style;
    if (try self.paint(scope, state, fill_mark, .fill)) |found| fill_mark.path.fill = .{
        .paint = found,
        .opacity = style.fill_opacity,
        .rule = style.fill_rule,
    };
    const stroked = stroke_mark.path;
    if (try self.stroke(scope, state, stroked.commands)) |pen| {
        stroked.stroke = if (try self.paint(scope, state, stroke_mark, .stroke)) |found| blk: {
            var result = pen;
            result.paint = found;
            break :blk result;
        } else null;
    }
    if (scope.get(.@"vector-effect")) |effect|
        if (stroked.stroke != null and !mem.eql(u8, effect, "none"))
            self.unsupported.insert(.vector_effect);
}

/// Add the markers of a path. The path only needs to have an outline yet.
fn markers(
    self: *Builder,
    scope: *const Scope,
    state: *const State,
    p: *const Tree.Path,
    frame: *Frame,
) Error!void {
    const all = self.corners.get(p.commands.ptr) orelse blk: {
        const found = try vertices.find(self.scratch, p.commands);
        try self.corners.put(self.scratch, p.commands.ptr, found);
        break :blk found;
    };
    var context: Context = .init(scope, state, frame.transform);
    context.path = p;
    var inner = state.*;
    inner.use_size = .{ null, null };
    inner.context = &context;
    for (scope.style.markers, [_][]const vertices.Vertex{
        all[0..1],
        all[1 .. all.len - 1],
        all[all.len - 1 ..],
    }, 0..) |found, places, i| {
        const e = found orelse continue;
        if (e.tag != .marker or try self.isCircular(state, e)) continue;
        try self.marker(e, &inner, places, i == 0, frame);
    }
}

fn marker(
    self: *Builder,
    e: *Element,
    around: *const State,
    places: []const vertices.Vertex,
    is_start: bool,
    frame: *Frame,
) Error!void {
    try self.enter();
    defer self.depth -= 1;
    const context = around.context.?;
    const scope = try self.place(e);
    const definition: Definition = .{ .element = e, .up = around.within };
    var state = around.*;
    state.within = &definition;
    // Without a stroke, its width still counts.
    const scale = if (mem.eql(u8, e.get(.markerUnits) orelse "", "userSpaceOnUse"))
        1
    else
        resolve(context.scope.style.stroke_width, .@"stroke-width", state.view);
    const width = self.lengthOf(scope, .markerWidth, &state) orelse 3;
    const height = self.lengthOf(scope, .markerHeight, &state) orelse 3;
    if (!isSize(scale) or !isSize(width) or !isSize(height)) return;
    const view = viewTransform(e, .{ width, height });
    const offset: Transform = .{
        .e = -(self.lengthOf(scope, .refX, &state) orelse 0),
        .f = -(self.lengthOf(scope, .refY, &state) orelse 0),
    };
    const orient = e.get(.orient) orelse "";
    const is_reversed = is_start and mem.eql(u8, orient, "auto-start-reverse");
    const angle: ?f64 = if (isOneOf(orient, &.{ "auto", "auto-start-reverse" }))
        null
    else
        math.degreesToRadians(@rem(value.angle(orient) orelse 0, 360));
    const shown = if (hidesOverflow(scope)) (Box{
        .left = 0,
        .top = 0,
        .right = width,
        .bottom = height,
    }).map(view.invert() orelse return) else null;

    // All look the same, unless they show a part of a gradient or pattern.
    var shared: ?Tree.Group = null;
    var cost: usize = 0;
    for (places) |vertex| {
        if (!vertex.is_marked) continue;
        const own = angle orelse if (is_reversed) vertex.angle + math.pi else vertex.angle;
        const transform = (Transform{ .e = vertex.at[0], .f = vertex.at[1] })
            .multiply(if (own == 0) .{} else .{
                .a = @cos(own),
                .b = @sin(own),
                .c = -@sin(own),
                .d = @cos(own),
            })
            .multiply(.{ .a = view.a * scale, .d = view.d * scale })
            .multiply(offset);
        var inner = within(frame, transform);
        if (shared) |group| {
            inner.group = group;
            inner.group.transform = transform;
            try self.count(cost);
        } else {
            const before = self.nodes;
            context.placed = false;
            try self.children(scope, &state, &inner);
            if (inner.group.first == null) return;
            inner.group.close();
            if (shown) |box| if (inner.group.ink) |ink| if (!std.meta.eql(box, box.join(ink))) {
                inner.group.clip = try self.viewport(box);
            };
            if (!context.placed) shared = inner.group;
            cost = self.nodes - before;
        }
        const node = try self.arena.create(Tree.Node);
        node.* = .init(.{ .group = inner.group });
        frame.group.append(node);
    }
}

// Unlike a viewport, a marker does so only for these values.
fn hidesOverflow(scope: *const Scope) bool {
    const text = scope.get(.overflow) orelse return !scope.element.has(.overflow);
    return isOneOf(text, &.{ "hidden", "scroll" });
}

pub fn pathNode(self: *Builder, commands: []const raster.Command, hull: Box) Error!*Tree.Node {
    const node = try self.arena.create(Tree.Node);
    node.* = .init(.{ .path = .{ .commands = commands, .hull = hull } });
    return node;
}

pub fn outlineOf(
    self: *Builder,
    scope: *const Scope,
    state: *const State,
) Error![]const raster.Command {
    const e = scope.element;
    switch (e.tag) {
        .path, .polygon, .polyline => {
            // The same in every place, however often a reference repeats it.
            if (e.commands) |known| return known;
            if (e.tag == .path) {
                self.commands.clearRetainingCapacity();
                const data = e.get(.d) orelse "";
                const read = path.append(self.scratch, &self.commands, data);
                read catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => self.commands.clearRetainingCapacity(),
                };
                e.commands = try self.arena.dupe(raster.Command, self.commands.items);
            } else {
                const text = e.get(.points) orelse "";
                e.commands = try outline.points(self.arena, text, e.tag == .polygon);
            }
            return e.commands.?;
        },
        .line => return outline.line(
            self.arena,
            self.lengthOf(scope, .x1, state) orelse 0,
            self.lengthOf(scope, .y1, state) orelse 0,
            self.lengthOf(scope, .x2, state) orelse 0,
            self.lengthOf(scope, .y2, state) orelse 0,
        ),
        .rect => {
            const width = self.lengthOf(scope, .width, state) orelse 0;
            const height = self.lengthOf(scope, .height, state) orelse 0;
            if (!isSize(width) or !isSize(height)) return &.{};
            const x = self.lengthOf(scope, .x, state) orelse 0;
            const y = self.lengthOf(scope, .y, state) orelse 0;
            const box: Box = .{ .left = x, .top = y, .right = x + width, .bottom = y + height };
            const rx, const ry = self.radii(scope, state);
            return outline.rect(self.arena, box, @min(rx, width / 2), @min(ry, height / 2));
        },
        .circle, .ellipse => {
            const x = self.lengthOf(scope, .cx, state) orelse 0;
            const y = self.lengthOf(scope, .cy, state) orelse 0;
            var rx, var ry = self.radii(scope, state);
            if (e.tag == .circle) {
                rx = self.lengthOf(scope, .r, state) orelse 0;
                ry = rx;
            }
            if (!isSize(rx) or !isSize(ry)) return &.{};
            return outline.ellipse(self.arena, x, y, rx, ry);
        },
        else => unreachable,
    }
}

// One that is missing or negative follows the other.
fn radii(self: *Builder, scope: *const Scope, state: *const State) [2]f64 {
    var result: [2]?f64 = undefined;
    for (&result, [_]Key{ .rx, .ry }) |*radius, key| {
        radius.* = self.lengthOf(scope, key, state);
        if (radius.*) |r| if (r < 0) {
            radius.* = null;
        };
    }
    return .{ result[0] orelse result[1] orelse 0, result[1] orelse result[0] orelse 0 };
}

/// All but the paint. Null if there is nothing to stroke.
fn stroke(
    self: *Builder,
    scope: *const Scope,
    state: *const State,
    commands: []const raster.Command,
) Error!?Tree.Stroke {
    const style = &scope.style;
    if (style.stroke == .none) return null;
    const width = resolve(style.stroke_width, .@"stroke-width", state.view);
    if (!isSize(width)) return null;
    const radius = width / 2;
    var result: Tree.Stroke = .{
        .paint = undefined,
        .opacity = style.stroke_opacity,
        .radius = radius,
        .cap = style.cap,
        .join = style.join,
        .miter_limit = style.miter_limit,
    };
    const written = style.dashes orelse return result;
    const dashes = &self.dashes;
    dashes.clearRetainingCapacity();
    var lengths: value.Lengths = .init(written.text);
    var sum: f64 = 0;
    while (lengths.next() catch null) |item| {
        const length = resolve(
            absolute(item, written.font_size),
            .@"stroke-dasharray",
            state.view,
        ) / radius;
        if (length < 0) return result;
        sum += length;
        try dashes.append(self.scratch, length);
    }
    if (sum == 0 or !math.isFinite(sum)) return result;
    result.dash_offset = resolve(style.dash_offset, .@"stroke-dashoffset", state.view) / radius;
    if (scope.element.get(.pathLength)) |text| if (value.number(text)) |own| if (own >= 0) {
        const actual = outline.length(commands) / radius;
        if (own == 0) {
            // Everything in the pattern gets infinitely long, so the first part covers the path.
            result.dash_offset = 0;
            for (dashes.items, 0..) |dash, i| if (dash > 0) {
                if (i % 2 == 0) return result;
                break;
            };
            dashes.clearRetainingCapacity();
            try dashes.appendSlice(self.scratch, &.{ 0, actual + 1 });
        } else {
            const scale = actual * radius / own;
            for (dashes.items) |*dash| dash.* *= scale;
            result.dash_offset *= scale;
        }
    };
    try self.count(dashes.items.len / 16);
    result.dashes = try self.arena.dupe(f64, dashes.items);
    return result;
}

/// A path that takes paint, and where it is.
pub const Mark = struct {
    path: *Tree.Path,
    transform: Transform,
    /// Instead of the path's own box, that of the text it is a part of.
    box: ?Box = null,

    // A line has no box to fill.
    fn area(mark: Mark) ?Box {
        const box = mark.box orelse return areaOf(mark.path);
        return if (box.hasArea()) box else null;
    }
};

/// Null leaves the path without a fill or stroke.
fn paint(
    self: *Builder,
    scope: *const Scope,
    state: *const State,
    mark: Mark,
    use: Use,
) Error!?Tree.Paint {
    var source = scope;
    var around = state;
    var kind = use;
    var context: ?*Context = null;
    // Take the paint of an element around, which may take it from another.
    const found = while (true) {
        const own = if (kind == .fill) source.style.fill else source.style.stroke;
        switch (own) {
            .context_fill, .context_stroke => {
                const next = around.context orelse return null;
                // Boxes and units are those of the closest one.
                if (context == null) context = next;
                source = next.scope;
                around = next.state;
                kind = if (own == .context_fill) .fill else .stroke;
                const width = source.style.stroke_width;
                if (kind == .stroke and !isSize(resolve(width, .@"stroke-width", around.view)))
                    return null;
            },
            else => break own,
        }
    };
    const server = switch (found) {
        .none => return null,
        .current => return .{ .color = source.style.color },
        .color => |color| return .{ .color = color },
        .context_fill, .context_stroke => unreachable,
        .server => |server| server,
    };
    const fallback: ?Tree.Paint = if (server.fallback) |other| switch (other) {
        .none => null,
        .current => .{ .color = source.style.color },
        .color => |color| .{ .color = color },
    } else null;
    const e = self.elements.ids.get(server.id) orelse return fallback;
    switch (e.tag) {
        .linearGradient, .radialGradient => {},
        .pattern => if (try self.isCircular(around, e)) return null,
        else => return null,
    }
    const own = try self.gradientOf(e, around);
    const boxed = switch (own.result) {
        .none => return fallback,
        .color => |color| return .{ .color = color },
        .gradient => |gradient| gradient.boxed,
        .pattern => |pattern| pattern.boxed or pattern.content_boxed,
    };
    var transform: Transform = .{};
    var known: ??Box = null;
    if (context) |c| {
        // Undo what lies between the context and the path.
        const inverse = c.transform.invert() orelse return null;
        transform = inverse.multiply(mark.transform).invert() orelse return null;
        c.placed = true;
        known = c.box;
        const around_path = c.path orelse {
            if (!boxed) {
                const ready = try self.painted(own, null, transform);
                return ready;
            }
            try c.late.append(self.scratch, .{
                .server = own,
                .transform = transform,
                .path = mark.path,
                .use = use,
            });
            // Something for finish to replace.
            return .{ .color = black };
        };
        if (boxed and known == null) known = areaOf(around_path);
        c.box = known;
    }
    const box = if (boxed) known orelse mark.area() else null;
    if (!boxed or box != null) {
        const ready = try self.painted(own, box, transform);
        return ready;
    }
    return if (own.result == .pattern and !own.result.pattern.boxed) null else fallback;
}

fn areaOf(p: *const Tree.Path) ?Box {
    if (!p.hull.hasArea()) return null;
    const box = outline.box(p.commands, .tight) orelse return null;
    return if (box.hasArea()) box else null;
}

/// A gradient or pattern in the units of a path. Those that need the box of
/// what they fill get it, and the transform leads from there to the path.
fn painted(self: *Builder, server: Server, box: ?Box, transform: Transform) Error!Tree.Paint {
    switch (server.result) {
        .none, .color => unreachable,
        .gradient => |gradient| {
            const result = try self.arena.create(Shader.Gradient);
            result.* = gradient.shared;
            if (gradient.boxed) result.transform = box.?.transform().multiply(result.transform);
            result.transform = transform.multiply(result.transform);
            return .{ .gradient = result };
        },
        .pattern => |pattern| {
            const area = if (pattern.boxed) pattern.area.map(box.?.transform()) else pattern.area;
            const result = try self.arena.create(Tree.Pattern);
            result.* = .{
                .root = pattern.content,
                .width = area.width(),
                .height = area.height(),
                .transform = transform.multiply(pattern.transform)
                    .multiply(.{ .e = area.left, .f = area.top }),
            };
            if (pattern.view) |view| {
                result.root.transform = fit(view, pattern.aspect, area.width(), area.height());
            } else if (pattern.content_boxed)
                result.root.transform = .{ .a = box.?.width(), .d = box.?.height() };
            return .{ .pattern = result };
        },
    }
}

/// Now that the element around is complete, its box is known.
fn finish(self: *Builder, context: *Context, group: *Tree.Group) Error!void {
    defer context.late.deinit(self.scratch);
    if (context.late.items.len == 0) return;
    const box = group.box();
    for (context.late.items) |late| {
        const found = if (box != null and box.?.hasArea())
            try self.painted(late.server, box, late.transform)
        else
            null;
        switch (late.use) {
            .fill => if (found) |paint_| {
                late.path.fill.?.paint = paint_;
            } else {
                late.path.fill = null;
            },
            .stroke => if (found) |paint_| {
                late.path.stroke.?.paint = paint_;
            } else {
                late.path.stroke = null;
            },
        }
    }
}

const Server = struct {
    view: [2]f64,
    height: usize,
    result: union(enum) {
        none,
        color: value.Color,
        gradient: struct {
            shared: Shader.Gradient,
            /// Whether its units are those of the box that it fills.
            boxed: bool,
        },
        pattern: *const Tiles,
    },
};

/// What all that a pattern fills shares.
const Tiles = struct {
    content: Tree.Group,
    /// The tile that the others repeat.
    area: Box,
    /// Whether the area is in units of the box that the pattern fills.
    boxed: bool,
    /// The same for the content. A view box replaces its units.
    content_boxed: bool,
    view: ?value.ViewBox,
    aspect: value.AspectRatio,
    transform: Transform,
};

fn gradientOf(self: *Builder, e: *Element, state: *const State) Error!Server {
    if (self.gradients.get(e)) |known|
        if (mem.eql(f64, &known.view, &state.view)) {
            try self.reenter(known.height);
            return known;
        };
    const around_deepest = self.deepest;
    self.deepest = self.depth;
    defer self.deepest = @max(self.deepest, around_deepest);
    const result = if (e.tag == .pattern)
        try self.readPattern(e, state)
    else
        try self.readGradient(e, state);
    const server: Server = .{
        .view = state.view,
        .height = self.deepest - self.depth,
        .result = result,
    };
    try self.gradients.put(self.scratch, e, server);
    return server;
}

fn readGradient(
    self: *Builder,
    e: *Element,
    state: *const State,
) Error!@FieldType(Server, "result") {
    var buffer: [64]*Element = undefined;
    var chain = try self.templates(e, &buffer);
    const source = for (chain) |link| {
        if (link.tag != .linearGradient and link.tag != .radialGradient) return .none;
        var it = link.first;
        while (it) |child| : (it = child.next) if (child.tag == .stop) break;
        if (it != null) break link;
    } else return .none;
    var stops = try self.readStops(source);
    if (stops.len == 1) return .{ .color = colorOf(stops[0].color) };

    // Another kind of element after that has nothing to pass on.
    for (chain, 0..) |link, i| if (link.tag != .linearGradient and link.tag != .radialGradient) {
        chain = chain[0..i];
        break;
    };
    const boxed = !mem.eql(
        u8,
        attributeOf(chain, .gradientUnits, isUnits) orelse "",
        "userSpaceOnUse",
    );
    var shared: Shader.Gradient = .{ .line = undefined, .stops = undefined };
    if (attributeOf(chain, .spreadMethod, isSpread)) |text|
        shared.spread = std.meta.stringToEnum(Shader.Gradient.Spread, text).?;
    for (chain) |link| if (value.transform(link.get(.gradientTransform) orelse continue) != null) {
        shared.transform = self.transformOf(try self.place(link), .gradientTransform, state);
        break;
    };
    // Only a gradient of the same kind passes on its line.
    var same: usize = 1;
    while (same < chain.len and chain[same].tag == e.tag) same += 1;
    const line: Line = .{
        .builder = self,
        .chain = chain[0..same],
        .view = if (boxed) .{ 1, 1 } else state.view,
        .boxed = boxed,
    };
    if (e.tag == .linearGradient) {
        shared.line = .{ .linear = .{
            .from = .{ try line.at(.x1, 0) orelse 0, try line.at(.y1, 0) orelse 0 },
            .to = .{ try line.at(.x2, 100) orelse 0, try line.at(.y2, 0) orelse 0 },
        } };
    } else {
        const r = (try line.at(.r, 50)).?;
        // The last color fills the outside of a circle, and so all.
        if (!isSize(r)) return .{ .color = colorOf(stops[stops.len - 1].color) };
        const center: [2]f64 = .{ (try line.at(.cx, 50)).?, (try line.at(.cy, 50)).? };
        shared.line = .{ .radial = .{
            .from = .{
                try line.at(.fx, null) orelse center[0],
                try line.at(.fy, null) orelse center[1],
            },
            .from_radius = @max(0, (try line.at(.fr, 0)).?),
            .to = center,
            .to_radius = r,
        } };
    }
    if ((try self.place(e)).style.linear_light) stops = try Shader.linearStops(self.arena, stops);
    shared.stops = stops;
    return .{ .gradient = .{ .shared = shared, .boxed = boxed } };
}

fn readPattern(
    self: *Builder,
    e: *Element,
    state: *const State,
) Error!@FieldType(Server, "result") {
    var buffer: [64]*Element = undefined;
    var chain = try self.templates(e, &buffer);
    for (chain, 0..) |link, i| if (link.tag != .pattern) {
        chain = chain[0..i];
        break;
    };
    const source = for (chain) |link| {
        if (link.hasContent()) break link;
    } else return .none;
    const units = attributeOf(chain, .patternUnits, isUnits) orelse "";
    const content_units = attributeOf(chain, .patternContentUnits, isUnits) orelse "";
    var tiles: Tiles = .{
        .content = undefined,
        .area = undefined,
        .boxed = !mem.eql(u8, units, "userSpaceOnUse"),
        .content_boxed = mem.eql(u8, content_units, "objectBoundingBox"),
        .view = for (chain) |link| {
            if (link.has(.viewBox) and value.viewBox(link.get(.viewBox).?) != null)
                break viewBox(link);
        } else null,
        .aspect = for (chain) |link| {
            if (value.aspectRatio(link.get(.preserveAspectRatio) orelse continue)) |aspect|
                break aspect;
        } else .{},
        .transform = .{},
    };
    const sides: Line = .{
        .builder = self,
        .chain = chain,
        .view = state.view,
        .boxed = tiles.boxed,
    };
    const width = (try sides.at(.width, 0)).?;
    const height = (try sides.at(.height, 0)).?;
    if (!isSize(width) or !isSize(height)) return .none;
    const x = (try sides.at(.x, 0)).?;
    const y = (try sides.at(.y, 0)).?;
    tiles.area = .{ .left = x, .top = y, .right = x + width, .bottom = y + height };
    for (chain) |link| if (value.transform(link.get(.patternTransform) orelse continue) != null) {
        tiles.transform = self.transformOf(try self.place(link), .patternTransform, state);
        break;
    };

    try self.enter();
    defer self.depth -= 1;
    const definition: Definition = .{ .element = source, .up = state.within };
    var inner: State = .init(state.view);
    inner.within = &definition;
    var frame: Frame = .init(.{});
    try self.children(try self.place(source), &inner, &frame);
    if (frame.group.first == null) return .none;
    frame.group.close();
    tiles.content = frame.group;
    const result = try self.scratch.create(Tiles);
    result.* = tiles;
    return .{ .pattern = result };
}

/// Whether a reference from what is being drawn starts a circle. It does nothing then.
pub fn isCircular(self: *Builder, state: *const State, target: *Element) Error!bool {
    const around = state.within orelse return false;
    if (try self.cycles.has(self, around.element, target)) return true;
    // Circles through a filter end here, because the search does not follow filters.
    const content = try Cycles.contentOf(self, target);
    var it: ?*const Definition = around;
    while (it) |definition| : (it = definition.up) if (definition.element == content) return true;
    return false;
}

/// The attributes for the line of a gradient, or for the sides of a tile.
pub const Line = struct {
    builder: *Builder,
    chain: []const *Element,
    view: [2]f64,
    boxed: bool,

    /// The default is in percent.
    pub fn at(line: Line, key: Key, default: ?f64) Error!?f64 {
        for (line.chain) |link| {
            const length = value.length(link.get(key) orelse continue) orelse continue;
            const font_size = switch (length.unit) {
                .em, .ex => (try line.builder.place(link)).style.font_size,
                else => 0,
            };
            const own = absolute(length, font_size);
            // Without a direction, as a box has one unit in each.
            if (line.boxed and own.unit == .percent) return own.number / 100;
            return resolve(own, key, line.view);
        }
        const percent = default orelse return null;
        return resolve(.{ .number = percent, .unit = .percent }, key, line.view);
    }
};

/// An element and those that it takes missing attributes from, in order.
pub fn templates(self: *Builder, start: *Element, buffer: *[64]*Element) Error![]const *Element {
    var chain: std.ArrayList(*Element) = .initBuffer(buffer);
    var next: ?*Element = start;
    while (next) |e| {
        if (mem.findScalar(*Element, chain.items, e) != null) break;
        chain.appendBounded(e) catch return error.LimitExceeded;
        next = self.elements.ids.get(value.href(e.get(.href) orelse break) orelse break);
    }
    return chain.items;
}

pub fn attributeOf(
    chain: []const *Element,
    key: Key,
    comptime isValid: fn ([]const u8) bool,
) ?[]const u8 {
    for (chain) |e| if (e.get(key)) |text| if (isValid(text)) return text;
    return null;
}

pub fn isUnits(text: []const u8) bool {
    return isOneOf(text, &.{ "userSpaceOnUse", "objectBoundingBox" });
}

fn isSpread(text: []const u8) bool {
    return std.meta.stringToEnum(Shader.Gradient.Spread, text) != null;
}

/// At least one, with offsets that never go back.
fn readStops(self: *Builder, e: *Element) Error![]const Shader.Gradient.Stop {
    const around = try self.place(e);
    var stops: std.ArrayList(Shader.Gradient.Stop) = .empty;
    var it = e.first;
    var previous: f64 = 0;
    while (it) |child| : (it = child.next) {
        if (child.tag != .stop) continue;
        try self.count(child.cost);
        const scope: Scope = .init(self, child, around);
        if (value.length(child.get(.offset) orelse "")) |offset| switch (offset.unit) {
            .none => previous = offset.number,
            .percent => previous = offset.number / 100,
            else => {},
        };
        const color: value.Color = switch (value.color(scope.get(.@"stop-color") orelse "") orelse
            value.ColorValue{ .color = black }) {
            .current => scope.style.color,
            .color => |own| own,
        };
        const alpha = if (scope.get(.@"stop-opacity")) |text| opacity(text) else 1;
        const last = if (stops.last()) |stop| stop.offset else 0;
        const own: f32 = @floatCast(math.clamp(previous, 0, 1));
        try stops.append(self.arena, .{
            .offset = @max(own, last),
            .color = .{ level(color.b), level(color.g), level(color.r), level(color.a) * alpha },
        });
    }
    return stops.items;
}

fn level(channel: u8) f32 {
    return @as(f32, @floatFromInt(channel)) / 255;
}

fn colorOf(color: Shader.Color) value.Color {
    const levels: [4]u8 = @as(@Vector(4, u8), @intFromFloat(@round(color * @as(
        Shader.Color,
        @splat(255),
    ))));
    return .{ .b = levels[0], .g = levels[1], .r = levels[2], .a = levels[3] };
}

// Conditions and values.

pub fn isShown(self: *const Builder, scope: *const Scope) bool {
    if (mem.eql(u8, scope.get(.display) orelse "", "none")) return false;
    if (scope.element.get(.transform)) |text|
        if (value.transform(text)) |transform| if (!isRegular(transform)) return false;
    return self.passes(scope.element);
}

fn passes(self: *const Builder, e: *const Element) bool {
    if (e.has(.requiredExtensions)) return false;
    if (e.get(.requiredFeatures)) |features| {
        var it = mem.splitScalar(u8, features, ' ');
        while (it.next()) |feature| {
            const name = mem.cutPrefix(u8, feature, "http://www.w3.org/TR/SVG11/feature#") orelse
                return false;
            if (!isOneOf(name, &supported)) return false;
        }
    }
    var languages = mem.splitScalar(u8, e.get(.systemLanguage) orelse return true, ',');
    while (languages.next()) |item| {
        const language = mem.trim(u8, item, " \t\r\n");
        const prefix = language[0 .. mem.findScalar(u8, language, '-') orelse language.len];
        if (isOneOf(language, self.options.languages) or isOneOf(prefix, self.options.languages))
            return true;
    }
    return false;
}

/// The features of SVG 1.1 that resvg claims.
const supported = [_][]const u8{
    "SVGDOM-static",     "SVG-static",         "CoreAttribute",          "Structure",
    "BasicStructure",    "Style",              "ConditionalProcessing",  "Image",
    "GraphicsAttribute", "Shape",              "Text",                   "BasicText",
    "PaintAttribute",    "Marker",             "BasicPaintAttribute",    "OpacityAttribute",
    "Gradient",          "Pattern",            "BasicGraphicsAttribute", "Clip",
    "BasicClip",         "Mask",               "Filter",                 "BasicFilter",
    "XlinkAttribute",    "ContainerAttribute",
};

/// A transform attribute with its origin. One that flattens the plane counts as none.
pub fn transformOf(self: *Builder, scope: *const Scope, key: Key, state: *const State) Transform {
    const text = scope.element.get(key);
    const is_root = scope.element == self.elements.root;
    const own = value.transform(text orelse return .{}) orelse return .{};
    if (!isRegular(own)) return .{};
    var origin: value.Origin = .{ .x = .{ .number = 0 }, .y = .{ .number = 0 } };
    if (is_root) for ([_]*value.Length{ &origin.x, &origin.y }) |length| {
        length.* = .{ .number = 50, .unit = .percent };
    };
    if (scope.get(.@"transform-origin")) |written| origin = value.transformOrigin(written) orelse
        origin;
    const size = scope.style.font_size;
    const x = resolve(absolute(origin.x, size), .width, state.view);
    const y = resolve(absolute(origin.y, size), .height, state.view);
    if (x == 0 and y == 0) return own;
    return (Transform{ .e = x, .f = y }).multiply(own).multiply(.{ .e = -x, .f = -y });
}

fn isRegular(t: Transform) bool {
    return t.isFinite() and math.hypot(t.a, t.b) > math.floatEps(f32) and
        math.hypot(t.c, t.d) > math.floatEps(f32);
}

/// Null if it is missing or not a length.
fn lengthOf(self: *const Builder, scope: *const Scope, key: Key, state: *const State) ?f64 {
    _ = self;
    const own = scope.style.length(scope.element.get(key) orelse return null) orelse return null;
    return resolve(own, key, state.view);
}

/// In user units, or percent as before.
pub fn absolute(length: value.Length, font_size: f64) value.Length {
    const n = length.number;
    return .{ .number = switch (length.unit) {
        .percent => return length,
        .none, .px => n,
        .em => n * font_size,
        .ex => n * font_size / 2,
        .in => n * 96,
        .cm => n * 96 / 2.54,
        .mm => n * 96 / 25.4,
        .pt => n * 96 / 72,
        .pc => n * 16,
    } };
}

pub fn resolve(length: value.Length, key: Key, view: [2]f64) f64 {
    if (length.unit != .percent) return length.number;
    const all = switch (key) {
        .cx, .dx, .fx, .markerWidth, .refX, .rx, .width, .x, .x1, .x2 => view[0],
        .cy, .dy, .fy, .markerHeight, .refY, .ry, .height, .y, .y1, .y2 => view[1],
        else => math.hypot(view[0], view[1]) / math.sqrt2,
    };
    return length.number * all / 100;
}

fn fontSize(text: []const u8, around: f64) f64 {
    if (value.length(text)) |length| {
        const own = absolute(length, around);
        return if (own.unit == .percent) own.number * around / 100 else own.number;
    }
    const Name = enum {
        @"xx-small",
        @"x-small",
        small,
        medium,
        large,
        @"x-large",
        @"xx-large",
        smaller,
        larger,
    };
    // Relative to the font size around, as in resvg.
    return around * switch (std.meta.stringToEnum(Name, text) orelse return around) {
        .@"xx-small" => @as(f64, 1.0 / 1.728),
        .@"x-small" => 1.0 / 1.44,
        .small, .smaller => 1.0 / 1.2,
        .medium => 1,
        .large, .larger => 1.2,
        .@"x-large" => 1.44,
        .@"xx-large" => 1.728,
    };
}

pub fn opacity(text: []const u8) f32 {
    return @floatCast(value.opacity(text) orelse 1);
}

fn rule(text: []const u8) raster.Rule {
    return if (mem.eql(u8, text, "evenodd")) .even_odd else .nonzero;
}

pub fn isSize(n: f64) bool {
    return n > 0 and n <= math.floatMax(f32);
}

fn isOneOf(text: []const u8, options: []const []const u8) bool {
    for (options) |option| if (mem.eql(u8, text, option)) return true;
    return false;
}
