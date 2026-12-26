//! An SVG icon renderer in Zig: fills, strokes, and gradients to caller-owned pixels, with no C.
//! No resource lookup or scripts. Style sheets inside the file may select classes.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const testing = std.testing;

const raster = @import("raster");

const Gradient = @import("Gradient.zig");
const xml = @import("icon_xml.zig");
const Input = @import("Input.zig");
const path = @import("path.zig");
const shapes = @import("shapes.zig");
const Transform = @import("Transform.zig");

pub const side_max = raster.side_max;

pub const Document = @import("Document.zig");

// Breeze draws whole world maps and screenshots as one path.
const commands_max = 3072;
const edges_max = 8192;
/// Edges to draw in all, as references can repeat a large path.
const work_max = 256 * 1024;
/// What each shape, reference and layer takes of it at least.
const work_min = 800;

pub const Scratch = struct {
    rasterizer: raster.Workspace(commands_max, edges_max, side_max),
    commands: [commands_max]raster.Command,
    coverage: [side_max * side_max]u8,
    canvas: [side_max * side_max * 4]u8,
    /// One layer at the largest size, and more at smaller ones.
    layers: [side_max * side_max * 4]u8,
    /// Clip masks inside each other, likewise.
    clips: [side_max * side_max]u8,
    elements: [1024]Ids.Element,
};

/// Where the elements with an id are. The first reference reads the document
/// to find out, so icons without one don't pay for it.
const Ids = struct {
    document: []const u8,
    buffer: []Element,
    elements: ?[]const Element = null,

    const Element = struct { id: []const u8, source: []const u8 };

    /// Of elements with the same id, the first one counts.
    fn find(self: *Ids, id: []const u8) !?[]const u8 {
        const elements = self.elements orelse try self.collect();
        for (elements) |element| if (eq(element.id, id)) return element.source;
        return null;
    }

    fn collect(self: *Ids) ![]const Element {
        var elements: std.ArrayList(Element) = .initBuffer(self.buffer);
        var reader: xml.Reader = .{ .bytes = self.document };
        while (try reader.next()) |event| {
            if (event != .start) continue;
            const id = event.start.get("id") orelse continue;
            elements.appendBounded(.{
                .id = id,
                .source = event.start.source,
            }) catch return error.SvgCapacity;
        }
        self.elements = elements.items;
        return elements.items;
    }
};

/// Numbers in a pattern of dashes. Icons have two.
const dashes_max = 8;

/// References followed at once, as when an icon repeats a group that repeats a shape.
const nesting_max = 4;

const Paint = union(enum) {
    none,
    current, // The color property at the leaf.
    color: u32,
    /// The id of a gradient.
    reference: []const u8,
};

const Style = struct {
    transform: Transform = .{},
    color: u32,
    /// What currentColor means to the color property itself.
    inherited_color: u32 = 0,
    fill: Paint = .{ .color = 0xff000000 },
    opacity: f32 = 1,
    rule: raster.Rule = .nonzero,
    clip_rule: raster.Rule = .nonzero,
    stroke: Paint = .none,
    stroke_opacity: f32 = 1,
    stroke_first: bool = false,
    // Themes leave these on shapes without a stroke. What we can't read is
    // null, and only matters once there is one.
    width: ?f64 = 1,
    cap: ?raster.Cap = .butt,
    join: ?raster.Join = .miter,
    miter_limit: ?f64 = 4,
    /// As written, or null for a solid line.
    dashes: ?[]const u8 = null,
    dash_offset: ?f64 = 0,
    // Of a gradient's stop.
    stop: Paint = .{ .color = 0xff000000 },
    stop_opacity: f32 = 1,
    hidden: bool = false,
    /// Of the layer that this element paints on, if any. Not inherited.
    layer: ?f32 = null,
    /// The ids of effects on the element, which it doesn't inherit either.
    clip: ?[]const u8 = null,
    mask: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    /// The clip masks in use, and the last one if it applies to what the
    /// element paints. On a layer nothing does until the element ends.
    clips: usize = 0,
    visible: ?[]const u8 = null,

    fn pen(style: *const Style, dashes: *[dashes_max]f64) !raster.Pen {
        const half = (style.width orelse return error.UnsupportedStroke) / 2;
        const t = style.transform;
        return .{
            .matrix = .{ t.a * half, t.b * half, t.c * half, t.d * half },
            .cap = style.cap orelse return error.UnsupportedStroke,
            .join = style.join orelse return error.UnsupportedStroke,
            .miter_limit = style.miter_limit orelse return error.UnsupportedStroke,
            .dashes = if (half > 0) try style.readDashes(half, dashes) else &.{},
            .dash_offset = if (half > 0)
                (style.dash_offset orelse return error.UnsupportedStroke) / half
            else
                0,
        };
    }

    // In halves of the width, as the pen counts.
    fn readDashes(style: *const Style, half: f64, out: *[dashes_max]f64) ![]const f64 {
        var input: Input = .{ .rest = style.dashes orelse return &.{} };
        var count: usize = 0;
        input.space();
        while (input.rest.len != 0) {
            const length = input.number() catch return error.UnsupportedStroke;
            if (length < 0 or count == out.len) return error.UnsupportedStroke;
            out[count] = length / half;
            count += 1;
            if (mem.cutPrefix(u8, input.rest, "px")) |rest| input.rest = rest;
            input.space();
        }
        return out[0..count];
    }
};

/// Render to packed premultiplied BGRA8. current_color is straight 0xAARRGGBB.
/// Pass disjoint input, scratch and output. Errors leave pixels unchanged.
pub fn render(
    bytes: []const u8,
    scratch: *Scratch,
    width: usize,
    height: usize,
    pixels: []u8,
    current_color: u32,
) !void {
    const canvas = try draw(bytes, scratch, width, height, current_color);
    if (pixels.len < canvas.len) return error.OutputTooSmall;
    @memcpy(pixels[0..canvas.len], canvas);
}

/// Render a square symbolic icon as tightly packed A8.
pub fn mask(bytes: []const u8, scratch: *Scratch, side: usize, pixels: []u8) !void {
    const canvas = try draw(bytes, scratch, side, side, 0xff000000);
    if (pixels.len < side * side) return error.OutputTooSmall;
    for (pixels[0 .. side * side], 0..) |*p, i| p.* = canvas[i * 4 + 3];
}

fn draw(
    bytes: []const u8,
    scratch: *Scratch,
    width: usize,
    height: usize,
    current_color: u32,
) ![]const u8 {
    var classes: Classes = .{};
    while (true) return walk(
        bytes,
        scratch,
        width,
        height,
        current_color,
        &classes,
    ) catch |err| switch (err) {
        // One more style sheet is known every time, and their number is limited.
        error.LateStyle => {
            classes.used = false;
            continue;
        },
        else => |other| return other,
    };
}

fn walk(
    bytes: []const u8,
    scratch: *Scratch,
    width: usize,
    height: usize,
    current_color: u32,
    classes: *Classes,
) ![]const u8 {
    if (width == 0 or height == 0 or width > side_max or height > side_max)
        return error.InvalidSize;
    if (bytes.len > 256 * 1024) return error.SvgCapacity;
    var ids: Ids = .{ .document = bytes, .buffer = &scratch.elements };
    var canvas: Canvas = .{
        .pixels = scratch.canvas[0 .. width * height * 4],
        .width = width,
        .height = height,
        .scratch = scratch,
        .ids = &ids,
        .classes = classes,
        .current_color = current_color,
    };
    @memset(canvas.pixels, 0);
    var stack: [2 * xml.max_depth]Style = undefined;
    var depth: usize = 0;
    var leaf = false;
    var skipped: usize = 0;
    // The document, then the elements it refers to.
    var readers: [1 + nesting_max]xml.Reader = undefined;
    readers[0] = .{ .bytes = bytes };
    var level: usize = 0;
    while (true) {
        const reader = &readers[level];
        const event = try reader.next() orelse break;
        if (event == .end) {
            if (skipped != 0) {
                skipped -= 1;
                continue;
            }
            depth -= 1;
            leaf = false;
            canvas.finish(&stack[depth]);
            if (level == 0 or reader.depth != 0) continue;
            // Back to the reference, whose own content draws nothing.
            level -= 1;
            depth -= 1;
            canvas.finish(&stack[depth]);
            skipped = 1;
            continue;
        }
        var tag = event.start;
        tag.name = plain(tag.name);
        const root = level == 0 and reader.depth == 1;
        if (root != eq(tag.name, "svg")) return error.InvalidSvg;
        if (skipped != 0 or drawsNothing(tag.name)) {
            if (level != 0 and reader.depth == 1) return error.UnsupportedReference;
            if (eq(tag.name, "style")) try classes.read(tag, reader);
            skipped += 1;
            continue;
        }
        if (leaf) return error.InvalidSvg;
        const kind: Kind = if (root) .root else if (eq(
            tag.name,
            "g",
        )) .group else if (eq(tag.name, "use"))
            .reference
        else
            .shape;
        leaf = kind == .shape;
        var style: Style = if (root) .{
            .color = current_color,
            .transform = try viewport(tag, width, height),
        } else stack[depth - 1];
        if (style.layer != null) style.visible = null;
        try attributes(tag, &style, classes, kind);
        if (style.hidden) {
            if (level != 0 and reader.depth == 1) return error.UnsupportedReference;
            leaf = false;
            skipped = 1;
            continue;
        }
        try canvas.refuse(&.{ style.mask, style.filter });
        if (style.clip) |id| try canvas.clip(&style, id);
        if (depth == stack.len) return error.SvgCapacity;
        stack[depth] = style;
        depth += 1;
        if (style.layer != null) {
            try canvas.spend(work_min);
            try canvas.begin();
        }
        if (!leaf and kind != .reference) continue;
        try canvas.spend(work_min);
        if (leaf) {
            try canvas.paint(tag, &style);
            continue;
        }
        const source = try ids.find(try fragment(linkOf(tag) orelse "")) orelse {
            // Nothing to draw, as in browsers.
            depth -= 1;
            canvas.finish(&style);
            skipped = 1;
            continue;
        };
        // A reference to an element around it gets here again and again.
        if (level == nesting_max) return error.SvgCapacity;
        level += 1;
        readers[level] = .element(source);
    }
    return canvas.pixels;
}

/// Without a prefix for SVG's own namespace. Other prefixes mark notes.
fn plain(name: []const u8) []const u8 {
    return mem.cutPrefix(u8, name, "svg:") orelse name;
}

/// XLink's prefix is up to the file. No other namespace has such an attribute here.
fn linkOf(tag: xml.Tag) ?[]const u8 {
    if (tag.get("href")) |link| return link;
    for (tag.attributes) |attr| if (mem.endsWith(u8, attr.name, ":href")) return attr.value;
    return null;
}

fn fragment(link: []const u8) ![]const u8 {
    return mem.cutPrefix(u8, link, "#") orelse error.UnsupportedReference;
}

const Canvas = struct {
    /// Of the innermost layer, or of the icon.
    pixels: []u8,
    layer_count: usize = 0,
    work: usize = work_max,
    width: usize,
    height: usize,
    scratch: *Scratch,
    ids: *Ids,
    classes: *Classes,
    current_color: u32,

    fn spend(self: *Canvas, edges: usize) !void {
        if (edges > self.work) return error.SvgCapacity;
        self.work -= edges;
    }

    /// A long edge takes more time than a short one, for each pixel that it goes down.
    fn spendPath(self: *Canvas) !void {
        const drawn = &self.scratch.rasterizer;
        try self.spend((drawn.edge_count + drawn.travel / 4) -| work_min);
    }

    /// Paint on a new layer until its element ends.
    fn begin(self: *Canvas) !void {
        const start = self.layer_count * self.pixels.len;
        if (start + self.pixels.len > self.scratch.layers.len) return error.SvgCapacity;
        self.pixels = self.scratch.layers[start..][0..self.pixels.len];
        self.layer_count += 1;
        @memset(self.pixels, 0);
    }

    /// Put the layer of an element, if it has one, on what is below.
    fn finish(self: *Canvas, style: *const Style) void {
        const opacity = style.layer orelse return;
        const layer = self.pixels;
        self.layer_count -= 1;
        self.pixels = if (self.layer_count == 0)
            self.scratch.canvas[0..layer.len]
        else
            self.scratch.layers[(self.layer_count - 1) * layer.len ..][0..layer.len];
        // The largest unit whose products fit.
        const unit = 65535;
        const whole: u32 = @intFromFloat(@round(opacity * unit));
        for (0..layer.len / 4) |i| {
            const above = layer[i * 4 ..][0..4];
            if (above[3] == 0) continue;
            const part = if (style.visible) |visible| (whole * visible[i] + 127) / 255 else whole;
            // One division, so no channel ends above alpha.
            const rest = 255 * unit - above[3] * part;
            for (self.pixels[i * 4 ..][0..4], above) |*dst, src|
                dst.* = @intCast((src * part * 255 + dst.* * rest + 255 * unit / 2) / (255 * unit));
        }
    }

    /// An effect that leads nowhere does nothing.
    fn refuse(self: *Canvas, effects: []const ?[]const u8) !void {
        for (effects) |effect|
            if (effect) |id| if (try self.ids.find(id) != null) return error.UnsupportedStyle;
    }

    /// Let only the inside of a clip path show, within what already does.
    fn clip(self: *Canvas, style: *Style, id: []const u8) !void {
        const source = try self.ids.find(id) orelse return;
        const len = self.width * self.height;
        const start = style.clips * len;
        if (start + len > self.scratch.clips.len) return error.SvgCapacity;
        const visible = self.scratch.clips[start..][0..len];
        @memset(visible, 0);
        try self.spend(work_min);
        var reader: xml.Reader = .element(source);
        const element = (try reader.next()).?.start;
        if (!eq(plain(element.name), "clipPath")) return error.UnsupportedReference;
        if (!eq(
            element.get("clipPathUnits") orelse "userSpaceOnUse",
            "userSpaceOnUse",
        )) return error.UnsupportedStyle;
        var outside = try self.surroundings(source);
        outside.transform = style.transform;
        try attributes(element, &outside, self.classes, .definition);
        try self.refuse(&.{outside.clip});
        // It only counts for what it draws itself.
        outside.hidden = false;
        while (reader.depth != 0) {
            const event = (try reader.next()).?;
            // Only notes lie deeper.
            if (event == .end or reader.depth != 2) continue;
            var tag = event.start;
            tag.name = plain(tag.name);
            if (drawsNothing(tag.name)) continue;
            var inside = outside;
            try self.clipShape(tag, &inside);
            for (visible, self.scratch.coverage[0..len]) |*v, c| {
                v.* += @intCast((@as(u32, 255 - v.*) * c + 127) / 255);
            }
        }
        if (style.visible) |around| intersect(visible, around);
        style.clips += 1;
        style.visible = visible;
    }

    /// Cover what one element of a clip path adds to it.
    fn clipShape(self: *Canvas, element: xml.Tag, style: *Style) !void {
        try self.spend(work_min);
        var tag = element;
        var reader: xml.Reader = undefined;
        var commands: []const raster.Command = &.{};
        if (eq(tag.name, "use")) {
            try attributes(tag, style, self.classes, .reference);
            try self.refuse(&.{ style.clip, style.mask, style.filter });
            if (try self.ids.find(try fragment(linkOf(tag) orelse ""))) |source| {
                reader = .element(source);
                tag = (try reader.next()).?.start;
                tag.name = plain(tag.name);
            } else style.hidden = true;
        }
        if (!style.hidden) {
            try attributes(tag, style, self.classes, .shape);
            try self.refuse(&.{ style.clip, style.mask, style.filter });
            if (!style.hidden) commands = try self.outline(tag, style.transform, .fill);
        }
        try raster.fill(&self.scratch.rasterizer, commands, style.clip_rule, .{
            .pixels = &self.scratch.coverage,
            .width = self.width,
            .height = self.height,
            .stride = self.width,
        });
        try self.spendPath();
    }

    /// What a definition inherits where it stands. A reference to it passes
    /// nothing on, and icons rarely ask, so read the document again.
    fn surroundings(self: *Canvas, source: []const u8) !Style {
        // Each stop can ask, in every shape. An edge takes longer than 64 bytes.
        try self.spend(self.ids.document.len / 64);
        var sources: [xml.max_depth][]const u8 = undefined;
        var reader: xml.Reader = .{ .bytes = self.ids.document };
        while (try reader.next()) |event| {
            if (event != .start) continue;
            if (event.start.source.ptr == source.ptr) break;
            sources[reader.depth - 1] = event.start.source;
        }
        var style: Style = .{ .color = self.current_color };
        for (sources[0 .. reader.depth - 1], 0..) |around, i| {
            var element: xml.Reader = .element(around);
            try attributes(
                (try element.next()).?.start,
                &style,
                self.classes,
                if (i == 0) .root else .group,
            );
        }
        return style;
    }

    fn paint(self: *Canvas, tag: xml.Tag, style: *const Style) !void {
        const order: [2]path.Use = if (style.stroke_first) .{
            .stroke,
            .fill,
        } else .{ .fill, .stroke };
        for (order) |use| {
            const source = if (use == .fill) style.fill else style.stroke;
            // A path must be valid even where it leaves no ink.
            if (use == .stroke and source == .none) continue;
            var gradient: Gradient = undefined;
            const solid: ?u32 = switch (source) {
                .none => 0,
                .current => style.color,
                .color => |color| color,
                .reference => |id| if (try self.read(
                    &gradient,
                    id,
                    tag,
                    style.transform,
                )) null else 0,
            };
            const commands = try self.outline(tag, style.transform, use);
            var dashes: [dashes_max]f64 = undefined;
            const pen = if (use == .stroke) try style.pen(&dashes) else null;
            const reach: f32 = if (pen) |p| @floatCast(p.reach()) else 0;
            // Without a color only check the geometry.
            const rows: Rows = if (solid == 0) .{} else coveredRows(commands, reach, self.height);
            const coverage = self.scratch.coverage[0 .. self.width * rows.len];
            const mask_rows: raster.Mask = .{
                .pixels = coverage,
                .width = self.width,
                .height = rows.len,
                .stride = self.width,
                .top = @intCast(rows.start),
            };
            // Even an empty clip must validate the path and its edge budget.
            if (pen) |p| {
                try raster.stroke(&self.scratch.rasterizer, commands, p, mask_rows);
            } else {
                try raster.fill(&self.scratch.rasterizer, commands, style.rule, mask_rows);
            }
            try self.spendPath();
            if (style.layer == null) if (style.visible) |visible|
                intersect(coverage, visible[rows.start * self.width ..][0..coverage.len]);
            const opacity = if (use == .fill) style.opacity else style.stroke_opacity;
            if (solid) |color| {
                composite(self.pixels[rows.start * self.width * 4 ..], coverage, color, opacity);
            } else self.shade(&gradient, rows.start, coverage, opacity);
        }
    }

    fn outline(
        self: *const Canvas,
        tag: xml.Tag,
        transform: Transform,
        use: path.Use,
    ) ![]const raster.Command {
        if (!eq(tag.name, "path")) return shapes.emit(tag, transform, use, &self.scratch.commands);
        return path.emit(tag.get("d") orelse "", transform, use, &self.scratch.commands);
    }

    /// False if the gradient leaves no ink.
    fn read(
        self: *Canvas,
        gradient: *Gradient,
        id: []const u8,
        tag: xml.Tag,
        transform: Transform,
    ) !bool {
        var source = try self.ids.find(id) orelse return false;
        // Elements share stops and positions by reference, rarely over two steps.
        for (0..8) |step| {
            var reader: xml.Reader = .element(source);
            const element = (try reader.next()).?.start;
            if (step == 0) gradient.* = try .init(element) else try gradient.merge(element);
            // Reading on overwrites the attributes.
            const link = linkOf(element);
            if (gradient.stop_count == 0) try self.readStops(gradient, &reader, source);
            source = try self.ids.find(try fragment(link orelse break)) orelse break;
        } else return error.SvgCapacity;
        if (gradient.stop_count == 0) return false;
        var box: [4]f64 = @splat(0);
        if (gradient.needsBox()) {
            // Without the stroke, in the shape's units.
            box = Gradient.bounds(try self.outline(tag, .{}, .stroke));
        }
        return gradient.place(transform, box);
    }

    fn readStops(
        self: *Canvas,
        gradient: *Gradient,
        reader: *xml.Reader,
        source: []const u8,
    ) !void {
        while (reader.depth != 0) {
            const event = (try reader.next()).?;
            if (event == .end) continue;
            const tag = event.start;
            if (reader.depth != 2 or !eq(tag.name, "stop")) return error.UnsupportedGradient;
            // Look for the color around the gradient only where a stop asks for it.
            var style: Style = .{ .color = 0 };
            try attributes(tag, &style, self.classes, .stop);
            const color = switch (style.stop) {
                .color => |color| color,
                .current => if (style.color != 0) style.color else try self.colorOf(source),
                .none, .reference => return error.UnsupportedColor,
            };
            try gradient.addStop(tag.get("offset") orelse "0", .{
                @as(f32, @floatFromInt(color & 255)) / 255,
                @as(f32, @floatFromInt(color >> 8 & 255)) / 255,
                @as(f32, @floatFromInt(color >> 16 & 255)) / 255,
                style.stop_opacity * @as(f32, @floatFromInt(color >> 24)) / 255,
            });
        }
    }

    fn colorOf(self: *Canvas, source: []const u8) !u32 {
        var style = try self.surroundings(source);
        var reader: xml.Reader = .element(source);
        try attributes((try reader.next()).?.start, &style, self.classes, .definition);
        return style.color;
    }

    fn shade(
        self: *const Canvas,
        gradient: *const Gradient,
        top: usize,
        coverages: []const u8,
        opacity: f32,
    ) void {
        const pixels = self.pixels[top * self.width * 4 ..];
        for (coverages, 0..) |coverage, i| {
            if (coverage == 0) continue;
            const x: f64 = @floatFromInt(i % self.width);
            const y: f64 = @floatFromInt(top + i / self.width);
            const color = gradient.at(x + 0.5, y + 0.5);
            const alpha = color[3] * opacity * @as(f32, @floatFromInt(coverage)) / 255;
            const pixel = pixels[i * 4 ..][0..4];
            const below: Gradient.Color = @floatFromInt(@as(@Vector(4, u8), pixel.*));
            // All channels round alike, so none ends above alpha.
            const source: Gradient.Color = .{ color[0], color[1], color[2], 1 };
            const result = source * @as(Gradient.Color, @splat(alpha * 255)) +
                below * @as(Gradient.Color, @splat(1 - alpha));
            pixel.* = @as(@Vector(4, u8), @intFromFloat(@round(result)));
        }
    }
};

const Rows = struct { start: usize = 0, len: usize = 0 };

// Béziers stay inside their control hull and strokes within reach of it. Clip
// whole rows so rasterization keeps the same device-space samples and
// compositing stays contiguous.
fn coveredRows(commands: []const raster.Command, reach: f32, height: usize) Rows {
    const limit: f32 = @floatFromInt(height);
    var low = limit;
    var high: f32 = 0;
    for (commands) |command| {
        const y = switch (command) {
            .move, .line => |p| p.y,
            .quad => |q| blk: {
                low = @min(low, q.control.y);
                high = @max(high, q.control.y);
                break :blk q.to.y;
            },
            .cubic => |c| blk: {
                low = @min(low, c.control1.y, c.control2.y);
                high = @max(high, c.control1.y, c.control2.y);
                break :blk c.to.y;
            },
            .close => continue,
        };
        low = @min(low, y);
        high = @max(high, y);
    }
    const start: usize = @intFromFloat(math.clamp(low - reach, 0, limit));
    const end: usize = @intFromFloat(@ceil(math.clamp(high + reach, 0, limit)));
    return .{ .start = start, .len = end -| start };
}

// A clip path often follows the edge of what it clips. There both cover the same
// part of a pixel, and a product would make the edge too light.
fn intersect(coverage: []u8, other: []const u8) void {
    for (coverage, other) |*c, o| c.* = @min(c.*, o);
}

fn composite(canvas: []u8, coverages: []const u8, color: u32, opacity: f32) void {
    const alpha: f32 = @floatFromInt(color >> 24);
    const channels = [4]u32{ color & 255, (color >> 8) & 255, (color >> 16) & 255, 255 };
    for (coverages, 0..) |coverage, i| {
        if (coverage == 0) continue;
        const a: u32 = @intFromFloat(@round(@as(
            f32,
            @floatFromInt(coverage),
        ) * alpha * opacity / 255));
        for (canvas[i * 4 ..][0..4], channels) |*dst, src| {
            dst.* = @intCast((src * a + dst.* * (255 - a) + 127) / 255);
        }
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return mem.eql(u8, a, b);
}

fn viewport(tag: xml.Tag, width: usize, height: usize) !Transform {
    if (tag.get("viewBox")) |box| return Transform.viewport(box, width, height);
    const w = try dimension(tag.get("width") orelse return error.MissingViewport);
    const h = try dimension(tag.get("height") orelse return error.MissingViewport);
    return Transform.meet(.{ 0, 0, w, h }, width, height);
}

fn dimension(value: []const u8) !f64 {
    return Transform.number(mem.cutSuffix(u8, value, "px") orelse value) orelse error.InvalidSize;
}

/// Definitions, notes, what editors store about their own state, and the text
/// that Inkscape wrote for a draft of SVG 1.2. Whatever uses a definition is
/// refused where it does.
fn drawsNothing(name: []const u8) bool {
    const names = "defs metadata title desc style linearGradient radialGradient clipPath mask " ++
        "filter namedview";
    if (oneOf(name, names) or eq(name, "flowRoot")) return true;
    return mem.findScalar(u8, name, ':') != null;
}

/// The rules of style sheets that select a class, such as KDE's
/// `.ColorScheme-Text { color:#232629; }`. No other selector is supported.
const Classes = struct {
    /// In the order of the document.
    sheets: [4][]const u8 = undefined,
    count: usize = 0,
    used: bool = false,
    /// Bytes of sheets and names to compare in all. No icon theme comes close.
    work: usize = 32 * 1024 * 1024,

    fn read(self: *Classes, tag: xml.Tag, reader: *xml.Reader) !void {
        for (tag.attributes) |attr| {
            if (eq(
                attr.name,
                "id",
            ) or (eq(attr.name, "type") and eq(attr.value, "text/css"))) continue;
            return error.UnsupportedStyle;
        }
        const rules = mem.trim(u8, reader.text(), " \t\r\n");
        // A comment would split the rules.
        if (mem.startsWith(u8, reader.bytes, "<!")) return error.UnsupportedStyle;
        if (rules.len == 0) return;
        for (self.sheets[0..self.count]) |sheet| if (sheet.ptr == rules.ptr) return;
        if (rules.len > 4096 or self.count == self.sheets.len) return error.SvgCapacity;
        // A reference can lead to a later one first.
        if (self.count != 0 and
            @intFromPtr(self.sheets[self.count - 1].ptr) > @intFromPtr(rules.ptr))
            return error.UnsupportedStyle;
        self.sheets[self.count] = rules;
        self.count += 1;
        var it: Rules = .{ .rest = rules };
        while (try it.next()) |_| {}
        // Rules also count for what comes before them.
        if (self.used) return error.LateStyle;
    }

    // Later rules win, however the element orders its classes.
    fn apply(self: *Classes, names: []const u8, style: *Style, opacity: *f32) !void {
        self.used = true;
        for (self.sheets[0..self.count]) |sheet| {
            try self.spend(sheet.len);
            var it: Rules = .{ .rest = sheet };
            while (try it.next()) |rule| {
                try self.spend(names.len);
                var it_names = mem.tokenizeAny(u8, names, " \t\r\n");
                while (it_names.next()) |name| if (eq(name, rule.class))
                    break try declarations(style, opacity, rule.body);
            }
        }
    }

    fn spend(self: *Classes, bytes: usize) !void {
        if (bytes > self.work) return error.SvgCapacity;
        self.work -= bytes;
    }

    const Rules = struct {
        rest: []const u8,

        fn next(self: *Rules) !?struct { class: []const u8, body: []const u8 } {
            const rest = mem.trimStart(u8, self.rest, " \t\r\n");
            if (rest.len == 0) return null;
            const open = mem.findScalar(u8, rest, '{') orelse return error.UnsupportedStyle;
            const selector = mem.trimEnd(u8, rest[0..open], " \t\r\n");
            const class = mem.cutPrefix(u8, selector, ".") orelse return error.UnsupportedStyle;
            for (class) |c|
                if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_')
                    return error.UnsupportedStyle;
            const close = mem.findScalarPos(
                u8,
                rest,
                open,
                '}',
            ) orelse return error.UnsupportedStyle;
            self.rest = rest[close + 1 ..];
            return .{ .class = class, .body = rest[open + 1 .. close] };
        }
    };
};

const Kind = enum { root, group, reference, shape, definition, stop };

fn attributes(tag: xml.Tag, style: *Style, classes: *Classes, kind: Kind) !void {
    const own = switch (kind) {
        .root => "x y width height viewBox",
        .group => "",
        .reference => "x y width height href",
        .shape => "x y width height rx ry cx cy r d points x1 y1 x2 y2",
        .definition => "x1 y1 x2 y2 cx cy r fx fy href gradientUnits gradientTransform " ++
            "spreadMethod clipPathUnits",
        .stop => "offset",
    };
    var opacity: f32 = 1;
    style.inherited_color = style.color;
    style.layer = null;
    style.clip = null;
    style.mask = null;
    style.filter = null;
    for (tag.attributes) |attr| {
        const key = attr.name;
        const value = attr.value;
        if (eq(key, "xmlns")) {
            if (!eq(value, "http://www.w3.org/2000/svg")) return error.UnsupportedNamespace;
            continue;
        }
        // Elements with another prefix would count as notes and vanish.
        if (mem.startsWith(u8, key, "xmlns:") and
            eq(
                key,
                "xmlns:svg",
            ) != eq(value, "http://www.w3.org/2000/svg")) return error.UnsupportedNamespace;
        // Editors, build tools and screen readers leave notes that draw nothing.
        if (mem.findScalar(u8, key, ':') != null) continue;
        if (mem.startsWith(u8, key, "data-") or mem.startsWith(u8, key, "aria-")) continue;
        // Two of Breeze's icons lost the first letter of a second style.
        if (oneOf(key, "id class version style role focusable label tyle")) continue;
        if (oneOf(key, own)) continue;
        if (kind == .root and eq(key, "preserveAspectRatio") and
            (eq(value, "xMidYMid") or eq(value, "xMidYMid meet"))) continue;
        if (eq(key, "transform") and kind != .root) {
            style.transform = try style.transform.compose(try Transform.parse(value));
            continue;
        }
        try property(style, &opacity, key, value);
    }
    if (kind == .reference) {
        // A size would only matter to a symbol, which we don't support.
        const x = try shapes.length(tag, "x") orelse 0;
        const y = try shapes.length(tag, "y") orelse 0;
        style.transform = try style.transform.compose(.{ .e = x, .f = y });
    }
    if (tag.get("class")) |names| try classes.apply(names, style, &opacity);
    if (tag.get("style")) |css| try declarations(style, &opacity, css);
    if (opacity == 1) return;
    // Where children overlap, or a stroke covers part of its fill, only one of
    // them shows. So paint them on a layer first.
    if (kind != .shape or (style.fill != .none and style.stroke != .none)) {
        style.layer = opacity;
        return;
    }
    style.opacity *= opacity;
    style.stroke_opacity *= opacity;
}

fn declarations(style: *Style, opacity: *f32, css: []const u8) !void {
    var it = mem.tokenizeScalar(u8, css, ';');
    while (it.next()) |decl| {
        if (mem.trim(u8, decl, " \t\r\n").len == 0) continue;
        const colon = mem.findScalar(u8, decl, ':') orelse return error.InvalidStyle;
        const key = mem.trim(u8, decl[0..colon], " \t\r\n");
        try property(style, opacity, key, mem.trim(u8, decl[colon + 1 ..], " \t\r\n"));
    }
}

fn oneOf(value: []const u8, options: []const u8) bool {
    var it = mem.tokenizeScalar(u8, options, ' ');
    while (it.next()) |option| if (eq(value, option)) return true;
    return false;
}

fn property(style: *Style, opacity: *f32, key: []const u8, value: []const u8) !void {
    if (oneOf(key, "fill stroke stop-color")) {
        const source = try parsePaint(value);
        const target = if (eq(
            key,
            "fill",
        )) &style.fill else if (eq(key, "stroke")) &style.stroke else &style.stop;
        target.* = source;
    } else if (eq(key, "color")) {
        style.color = if (std.ascii.eqlIgnoreCase(value, "currentColor"))
            style.inherited_color
        else
            try parseColor(value);
    } else if (eq(key, "display")) {
        if (!oneOf(value, "none inline block")) return error.UnsupportedStyle;
        style.hidden = eq(value, "none");
    } else if (oneOf(key, "fill-rule clip-rule")) {
        if (!oneOf(value, "evenodd nonzero")) return error.InvalidStyle;
        const target = if (eq(key, "fill-rule")) &style.rule else &style.clip_rule;
        target.* = if (eq(value, "evenodd")) .even_odd else .nonzero;
    } else if (oneOf(key, "fill-opacity stroke-opacity stop-opacity opacity")) {
        const n: f32 = @floatCast(Transform.number(value) orelse return error.InvalidStyle);
        if (n < 0 or n > 1) return error.InvalidStyle;
        const target = if (eq(key, "fill-opacity"))
            &style.opacity
        else if (eq(key, "stroke-opacity"))
            &style.stroke_opacity
        else if (eq(key, "stop-opacity")) &style.stop_opacity else opacity;
        target.* = n;
    } else if (eq(key, "stroke-width")) {
        const n = Transform.number(mem.cutSuffix(u8, value, "px") orelse value);
        style.width = if ((n orelse -1) >= 0) n else null;
    } else if (eq(key, "stroke-linecap")) {
        style.cap = std.meta.stringToEnum(raster.Cap, value);
    } else if (eq(key, "stroke-linejoin")) {
        style.join = std.meta.stringToEnum(raster.Join, value);
    } else if (eq(key, "stroke-miterlimit")) {
        // Below 1 no corner is sharp enough, which old Inkscape files rely on.
        style.miter_limit = if (Transform.number(value)) |n| @max(1, n) else null;
    } else if (eq(key, "stroke-dasharray")) {
        style.dashes = if (oneOf(value, "none 0")) null else value;
    } else if (eq(key, "stroke-dashoffset")) {
        style.dash_offset = Transform.number(mem.cutSuffix(u8, value, "px") orelse value);
    } else if (oneOf(key, "clip-path mask filter")) {
        const target = if (eq(
            key,
            "clip-path",
        )) &style.clip else if (eq(key, "mask")) &style.mask else &style.filter;
        target.* = if (eq(
            value,
            "none",
        )) null else try reference(value) orelse return error.UnsupportedStyle;
    } else if (eq(key, "paint-order")) {
        // Whatever the value leaves out follows in the usual order.
        const stroke = mem.find(u8, value, "stroke") orelse value.len;
        style.stroke_first = stroke < mem.find(u8, value, "fill") orelse value.len;
    } else {
        // We draw no text, and rendering hints leave the choice to us.
        // No property begins with filter-, but Inkscape wrote some.
        const prefixes = "stroke- font- text- letter- word- solid- -inkscape- filter-";
        var it = mem.tokenizeScalar(u8, prefixes, ' ');
        while (it.next()) |prefix| if (mem.startsWith(u8, key, prefix)) return;
        if (oneOf(
            key,
            "line-height white-space inline-size direction writing-mode block-progression",
        )) return;
        if (oneOf(key, "baseline-shift dominant-baseline shape-padding shape-margin")) return;
        if (oneOf(key, "enable-background color-rendering shape-rendering image-rendering")) return;
        if (oneOf(
            key,
            "color-interpolation-filters flood-color flood-opacity lighting-color",
        )) return;
        // Others draw as usual only with the right value.
        const harmless = [_]struct { []const u8, []const u8 }{
            .{ "marker marker-start marker-mid marker-end vector-effect", "none" },
            .{ "mix-blend-mode", "normal" },
            .{ "isolation", "auto isolate" },
            .{ "overflow visibility", "visible" },
            .{ "color-interpolation", "auto sRGB" },
        };
        for (harmless) |pair| if (oneOf(key, pair[0]) and oneOf(value, pair[1])) return;
        return error.UnsupportedStyle;
    }
}

/// The names of CSS level 1. Icons hardly use the other 130.
const basic_colors: std.StaticStringMap(u24) = .initComptime(.{
    .{ "black", 0x000000 },
    .{ "white", 0xffffff },
    .{ "gray", 0x808080 },
    .{ "silver", 0xc0c0c0 },
    .{ "red", 0xff0000 },
    .{ "maroon", 0x800000 },
    .{ "yellow", 0xffff00 },
    .{ "olive", 0x808000 },
    .{ "lime", 0x00ff00 },
    .{ "green", 0x008000 },
    .{ "aqua", 0x00ffff },
    .{ "teal", 0x008080 },
    .{ "blue", 0x0000ff },
    .{ "navy", 0x000080 },
    .{ "fuchsia", 0xff00ff },
    .{ "purple", 0x800080 },
});

fn parsePaint(value: []const u8) !Paint {
    if (eq(value, "none")) return .none;
    if (std.ascii.eqlIgnoreCase(value, "currentColor")) return .current;
    // A color may follow for when there is no such gradient. No icon has one.
    if (try reference(value)) |id| return .{ .reference = id };
    return .{ .color = try parseColor(value) };
}

fn reference(value: []const u8) !?[]const u8 {
    const link = mem.cutPrefix(u8, value, "url(") orelse return null;
    const inside = mem.cutSuffix(u8, link, ")") orelse return error.UnsupportedReference;
    const id = try fragment(mem.trim(u8, inside, " \t\r\n'\""));
    return id;
}

fn parseColor(value: []const u8) !u32 {
    if (basic_colors.get(value)) |rgb| return 0xff000000 | @as(u32, rgb);
    if (mem.cutPrefix(u8, value, "rgb(")) |list| return parseChannels(list);
    if (value.len == 0 or value[0] != '#') return error.UnsupportedColor;
    const digits = value[1..];
    if (digits.len != 3 and digits.len != 6 and digits.len != 8) return error.UnsupportedColor;
    var result: u32 = 0xff;
    for (digits) |ch| {
        const n: u32 = try std.fmt.charToDigit(ch, 16);
        result = if (digits.len == 3) result * 256 + n * 17 else result << 4 | n;
    }
    // Eight digits end with the opacity, and have pushed out the first one.
    return if (digits.len == 8) math.rotr(u32, result, 8) else result;
}

// Three numbers up to 255, or percentages.
fn parseChannels(list: []const u8) !u32 {
    var it = mem.splitScalar(
        u8,
        mem.cutSuffix(u8, list, ")") orelse return error.UnsupportedColor,
        ',',
    );
    var result: u32 = 0xff;
    for (0..3) |_| {
        const text = mem.trim(u8, it.next() orelse return error.UnsupportedColor, " \t\r\n");
        const digits = mem.cutSuffix(u8, text, "%") orelse text;
        const n = Transform.number(digits) orelse return error.UnsupportedColor;
        const channel: u8 = @intFromFloat(@round(math.clamp(
            if (digits.len == text.len) n else n * 2.55,
            0,
            255,
        )));
        result = result * 256 + channel;
    }
    return if (it.next() == null) result else error.UnsupportedColor;
}

test "colors in digits, with and without opacity, and in lists" {
    for ([_]struct { []const u8, ?u32 }{
        .{ "#1af", 0xff11aaff },            .{ "#01aBfe", 0xff01abfe },
        .{ "#12345678", 0x78123456 },       .{ "#fedcba00", 0x00fedcba },
        .{ "rgb(1,20 , 255)", 0xff0114ff }, .{ "rgb( 25.882353%,-3%,200% )", 0xff4200ff },
        .{ "rgb(0,0)", null },              .{ "rgb(0,0,0,0)", null },
        .{ "rgb(0,0,0", null },             .{ "rgb(0 0 0)", null },
        .{ "#12345", null },                .{ "#1234567", null },
        .{ "#123456789", null },            .{ "", null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const found = parseColor(case[0]);
        if (case[1]) |want| {
            try testing.expectEqual(want, try found);
        } else try testing.expectError(error.UnsupportedColor, found);
    }
    // The opacity in a color multiplies with the others.
    var scratch: Scratch = undefined;
    var pixels: [2 * 4]u8 = undefined;
    try render("<svg viewBox='0 0 2 1'><linearGradient id='g'><stop stop-color='#ff000080' " ++
        "stop-opacity='.5'/>" ++
        "</linearGradient><rect fill='#0000ff80' fill-opacity='.5' width='1' height='1'/>" ++
        "<rect fill='url(#g)' x='1' width='1' height='1'/></svg>", &scratch, 2, 1, &pixels, 0);
    try testing.expectEqualSlices(u8, &.{ 64, 0, 0, 64, 0, 0, 64, 64 }, &pixels);
}

test "clipping leaf rows preserves curve extrema and validates offscreen paths" {
    var scratch: Scratch = undefined;
    var expected: [16 * 16]u8 = undefined;
    var actual: [16 * 16]u8 = undefined;
    const start = "<svg viewBox='0 0 16 16'><path d='M1 8Q4 1.5 8 8C9 14.5 14 14.5 15 8Z";
    const end = "'/></svg>";
    // A zero-area contour forces a full-height mask without adding ink.
    try mask(start ++ "M0 0V16Z" ++ end, &scratch, 16, &expected);
    try mask(start ++ end, &scratch, 16, &actual);
    try testing.expect(expected[4 * 16 + 4] > 0);
    try testing.expect(expected[12 * 16 + 11] > 0);
    try testing.expectEqualSlices(u8, &expected, &actual);
    try testing.expectError(error.InvalidPath, mask(
        "<svg viewBox='0 0 16 16'><path d='M0 20H2000000Z'/></svg>",
        &scratch,
        16,
        &actual,
    ));
    try testing.expectEqualSlices(u8, &expected, &actual);
}

test "inherited fill, leaf opacity, transforms and sibling restoration" {
    var scratch: Scratch = undefined;
    var pixels: [12]u8 = undefined;
    try render(
        \\<svg width="3px" height="1" fill="currentColor">
        \\<rect width="2" height="1"/>
        \\<g transform="translate(1 0)" fill="#f00">
        \\<path style="fill-opacity:0.5" d="M0 0h1v1H0Z"/></g>
        \\<rect x="2" width="1" height="1"/></svg>
    , &scratch, 3, 1, &pixels, 0xff0000ff);
    try testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255, 127, 0, 128, 255, 255, 0, 0, 255 },
        &pixels,
    );
}

test "translated viewBox retains narrow features before scaling" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = undefined;
    const expected = &[_]u8{ 255, 0, 255, 0 };
    try mask(
        "<svg viewBox='0 0 .0625 .0625'><rect width='.03125' height='.0625'/></svg>",
        &scratch,
        2,
        &pixels,
    );
    try testing.expectEqualSlices(u8, expected, &pixels);
    inline for (.{
        "<rect x='524288' width='.03125' height='.0625'/>",
        "<path d='M524288 0H524288.03125V.0625H524288Z'/>",
        "<polygon points='524288,0 524288.03125,0 524288.03125,.0625 524288,.0625'/>",
    }) |shape| {
        try mask("<svg viewBox='524288 0 .0625 .0625'>" ++ shape ++ "</svg>", &scratch, 2, &pixels);
        try testing.expectEqualSlices(u8, expected, &pixels);
    }
}

const magnify = "<svg viewBox='0 0 2 2'><g transform='scale(1e23)'><g transform='scale(1e23)'>";

test "absolute and relative paths retain tiny coordinates until scaled" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = undefined;
    inline for (.{
        "<rect width='1e-46' height='2e-46'/>",
        "<path d='M0 0H1e-46V2e-46H0Z'/>",
        "<path d='m0 0h1e-46v2e-46h-1e-46z'/>",
        "<path d='M1e-40 0m-9.99999e-41 0v2e-46H0V0Z'/>",
    }) |shape| {
        try mask(magnify ++ shape ++ "</g></g></svg>", &scratch, 2, &pixels);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 255, 0 }, &pixels);
    }
}

test "scaled semicircles cover a unit circle" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = undefined;
    var expected: [4]u8 = undefined;
    try mask("<svg viewBox='0 0 2 2'><circle cx='1' cy='1' r='1'/></svg>", &scratch, 2, &expected);
    try mask(magnify ++ "<path d='M0 1e-46A1e-46 1e-46 0 01 2e-46 1e-46a1e-46 1e-46 0 " ++
        "01-2e-46 0Z'/>" ++
        "</g></g></svg>", &scratch, 2, &pixels);
    try testing.expectEqualSlices(u8, &expected, &pixels);
    try mask("<svg viewBox='0 0 2 2'><path transform='scale(1e300 1e-38)' " ++
        "d='M0 1e38A1e-300 1e38 0 01 2e-300 1e38a1e-300 1e38 0 01-2e-300 0Z'/>" ++
        "</svg>", &scratch, 2, &pixels);
    try testing.expectEqualSlices(u8, &expected, &pixels);
}

test "decimal rounding to the largest finite f32 remains valid" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = undefined;
    inline for (.{ "3.4028235e38", "340282356779733661637539395458142568447" }) |width| {
        const svg = "<svg viewBox='0 0 2 2'><path transform='scale(1e-38 1)' d='M0 0H" ++
            width ++ "V2H0Z'/></svg>";
        try mask(svg, &scratch, 2, &pixels);
        try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, &pixels);
    }
}

test "path overflow and unrepresentable arc arithmetic leave the mask untouched" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = @splat(42);
    inline for (.{
        "M0 0H3.4028236e38",
        "M0 0H340282356779733661637539395458142568448",
        "M0 0A1e-320 1e38 0 01 1 0",
        "M0 0A1e-300 1e38 0 01 1 0",
        "M0 0A1e38 1 0 01 1e-310 0",
    }) |data| {
        const svg = "<svg viewBox='0 0 2 2'><rect width='2' height='2'/><path d='" ++ data ++
            "'/></svg>";
        try testing.expectError(error.InvalidPath, mask(svg, &scratch, 2, &pixels));
        try testing.expectEqualSlices(u8, &.{ 42, 42, 42, 42 }, &pixels);
    }
    const tiny = "<svg viewBox='-2 -2 4 4'><path transform='scale(1e-38)' " ++
        "d='M0 0A1e38 1e38 0 11 1e-285 1e-285Z'/></svg>";
    try testing.expectError(error.InvalidPath, mask(tiny, &scratch, 2, &pixels));
    try testing.expectEqualSlices(u8, &.{ 42, 42, 42, 42 }, &pixels);
}

test "meet centers the group, clips to output and inherits styled paint" {
    var scratch: Scratch = undefined;
    var pixels: [4 * 2 * 4]u8 = undefined;
    inline for (.{ "", ";  " }) |suffix| {
        const bytes = "<svg viewBox='-1 3 2 2' fill='currentColor' fill-opacity='.5'>" ++
            "<g transform='translate(-1 3) scale(2 1)' style='color:#f00" ++ suffix ++ "'>" ++
            "<rect transform='translate(-1 -1)' width='2' height='2'/></g>" ++
            "<rect x='0' y='4' width='1' height='1' fill-opacity='1'/></svg>";
        try render(bytes, &scratch, 4, 2, &pixels, 0xff0000ff);
        try testing.expectEqualSlices(u8, &.{
            0, 0, 128, 128, 0, 0, 128, 128, 0,   0, 128, 128, 0, 0, 0, 0,
            0, 0, 0,   0,   0, 0, 0,   0,   255, 0, 0,   255, 0, 0, 0, 0,
        }, &pixels);
    }
}

test "an icon with many curves fits at the largest side" {
    var scratch: Scratch = undefined;
    var pixels: [side_max * side_max]u8 = undefined;
    // Rings such as a gear or a dial has them, about 1,500 edges in all.
    const ring = "M15 8A7 7 0 01 1 8A7 7 0 01 15 8Z";
    try mask("<svg viewBox='0 0 16 16'><path fill-rule='evenodd' d='" ++ ring ++ ring ++ ring ++
        ring ++ ring ++
        "'/></svg>", &scratch, side_max, &pixels);
    try testing.expectEqual(255, pixels[128 * side_max + 128]);
    try testing.expectEqual(0, pixels[0]);
}

test "a clip rule and shapes without geometry leave the rest of an icon alone" {
    var scratch: Scratch = undefined;
    var pixels: [9]u8 = undefined;
    const ring = "d='M0 0H3V3H0ZM1 1H2V2H1Z'";
    const empty = "<path/><path d=''/><polygon/><polyline points=' '/><rect/><circle/><ellipse/>";
    try mask("<svg viewBox='0 0 3 3' clip-rule='nonzero'>" ++ empty ++
        "<path fill-rule='evenodd' clip-rule='nonzero' " ++ ring ++
        "/></svg>", &scratch, 3, &pixels);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 0, 255, 255, 255, 255 }, &pixels);
    try mask(
        "<svg viewBox='0 0 3 3'><path clip-rule='evenodd' " ++ ring ++ "/></svg>",
        &scratch,
        3,
        &pixels,
    );
    try testing.expect(mem.allEqual(u8, &pixels, 255));
    const unknown = "<svg viewBox='0 0 3 3' clip-rule='odd'/>";
    try testing.expectError(error.InvalidStyle, mask(unknown, &scratch, 3, &pixels));
}

test "notes of tools do not matter, nor how to draw a stroke until there is one" {
    var scratch: Scratch = undefined;
    var pixels: [1]u8 = undefined;
    const notes = "<svg role='img' focusable='false' aria-hidden='true' data-icon='x' " ++
        "xml:space='preserve' " ++
        "viewBox='0 0 1 1'><g stroke='none' stroke-width='1' inkscape:label='a'>";
    for ([_][]const u8{
        "stroke-width='1em'",         "stroke-width='-1'",       "stroke-linecap='flat'",
        "stroke-linejoin='arcs'",     "stroke-miterlimit='4px'", "stroke-dasharray='1 5%'",
        "style='stroke-width:10%;;'",
    }) |unreadable| {
        var buffer: [512]u8 = undefined;
        for ([_][]const u8{ "none", "red" }) |color| {
            const bytes = try mem.print(&buffer, "{s}<rect {s} stroke='{s}' width='1' " ++
                "height='1'/></g></svg>", .{
                notes, unreadable, color,
            });
            const result = mask(bytes, &scratch, 1, &pixels);
            if (eq(color, "none")) try result else try testing.expectError(
                error.UnsupportedStroke,
                result,
            );
            try testing.expectEqual(255, pixels[0]);
        }
    }
}

test "a miter limit below 1 cuts off every corner" {
    var scratch: Scratch = undefined;
    var found: [3][64]u8 = undefined;
    for (&found, [_][]const u8{ "1", "0", "4" }) |*pixels, limit| {
        var buffer: [256]u8 = undefined;
        const bytes = try mem.print(&buffer, "<svg viewBox='0 0 8 8'><path fill='none' " ++
            "stroke='red' " ++
            "stroke-width='2' stroke-miterlimit='{s}' d='M1 7L4 2L7 7'/></svg>", .{limit});
        try mask(bytes, &scratch, 8, pixels);
    }
    try testing.expectEqualSlices(u8, &found[0], &found[1]);
    try testing.expect(!mem.eql(u8, &found[0], &found[2]));
}

test "definitions and notes draw nothing, wherever an editor puts them" {
    var scratch: Scratch = undefined;
    var pixels: [8]u8 = undefined;
    const open = "<svg xmlns:dc='x' viewBox='0 0 2 1'><title>A &amp; B</title>" ++
        "<metadata>a<!--b-->c<dc:title><rect width='2' height='1'/></dc:title></metadata><desc/>" ++
        "<defs id='d'><g><rect width='2' height='1'/></g><linearGradient id='l'/></defs>" ++
        "<path d='M0 0H1V1H0Z'><title>left</title></path>";
    // Neither does what remains of a tag or a comment.
    try render(
        open ++ "/&gt;<g>0,2 z\"/> --><!-- --> a</g></svg>",
        &scratch,
        2,
        1,
        &pixels,
        0xff000000,
    );
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 0, 0, 0, 0 }, &pixels);
    for ([_][]const u8{
        "</svg>text",
        "<path><rect/></path></svg>",
        "<title></svg>",
        "<text>text</text></svg>",
    }) |end| {
        var buffer: [1024]u8 = undefined;
        const bytes = try mem.print(&buffer, "{s}{s}", .{ open, end });
        if (render(bytes, &scratch, 2, 1, &pixels, 0)) return error.Accepted else |_| {}
    }
}

test "a style sheet selects classes, between attributes and inline style" {
    var scratch: Scratch = undefined;
    var pixels: [5 * 4]u8 = undefined;
    const open = "<svg viewBox='0 0 5 1'><defs><style id='current-color-scheme' " ++
        "type='text/css'>\n" ++
        ".a { color:#f00; fill:#0f0 }\n.b{fill:#00f;}.a-b { fill:#fff }</style></defs>";
    // Each square is one unit wide. The order of the names does not count.
    try render(open ++ "<rect class='a' fill='#000' width='1' height='1'/>" ++
        "<rect class='b a' x='1' width='1' height='1'/>" ++
        "<rect class='b' style='fill:#0f0' x='2' width='1' height='1'/>" ++
        "<g class='a'><rect fill='currentColor' x='3' width='1' height='1'/></g>" ++
        "<rect class='c' x='4' width='1' height='1'/></svg>", &scratch, 5, 1, &pixels, 0xff00ff00);
    try testing.expectEqualSlices(u8, &.{
        0, 255, 0, 255, 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 255,
    }, &pixels);
    // Rules reach what comes before them, and the last sheet wins.
    const late = "<rect class='a b' opacity='.5' width='4' " ++
        "height='1'/><style>.a{fill:#f00}</style>" ++
        "<style/><g><style>.a{fill:#0f0} .b{fill:#0f0}</style></g><rect class='c' x='1' " ++
        "width='1' height='1'/>" ++
        "<style>.b{fill:#00f}</style>";
    try render("<svg viewBox='0 0 5 1'>" ++ late ++ "</svg>", &scratch, 5, 1, &pixels, 0);
    const half_blue = [_]u8{ 128, 0, 0, 128 };
    try testing.expectEqualSlices(u8, &(half_blue ++ [_]u8{ 0, 0, 0, 255 } ++ half_blue ++
        half_blue ++
        [_]u8{ 0, 0, 0, 0 }), &pixels);
    // Every reference would compare all these names with all these rules again.
    const costly = "<svg viewBox='0 0 5 1'><style>" ++ @as(
        [1000 * 4]u8,
        @bitCast(@as([1000][4]u8, @splat(".a{}".*))),
    ) ++
        "</style><rect id='r' width='1' height='1' class='" ++
        @as([40_000]u8, @splat('b')) ++ "'/>";
    try testing.expectError(
        error.SvgCapacity,
        render(costly ++ "</svg>", &scratch, 5, 1, &pixels, 0),
    );
    const many = "<svg viewBox='0 0 5 1'>" ++ late ++
        "<style>.d{}</style><style>.e{}</style></svg>";
    try testing.expectError(error.SvgCapacity, render(many, &scratch, 5, 1, &pixels, 0));
    for ([_][]const u8{
        "rect{fill:#f00}",     "#a{fill:#f00}",           ".a .b{fill:#f00}", ".a,.b{fill:#f00}",
        ".a:hover{fill:#f00}", "@media x{.a{fill:#f00}}", ".a{fill:#f00",     ".a{}/* note */",
        ".a{}<!--note-->",
    }) |rules| {
        var buffer: [256]u8 = undefined;
        const bytes = try mem.print(
            &buffer,
            "<svg viewBox='0 0 5 1'><style>{s}</style></svg>",
            .{rules},
        );
        try testing.expectError(error.UnsupportedStyle, render(bytes, &scratch, 5, 1, &pixels, 0));
    }
}

test "references draw a shape or group where they are, with what they pass on" {
    var scratch: Scratch = undefined;
    var pixels: [6 * 4]u8 = undefined;
    // Each square is one unit wide. The first has its own color, the second
    // takes one from its reference. An id counts at its first element.
    try render("<svg xmlns:ns1='http://www.w3.org/1999/xlink' viewBox='0 0 6 1' fill='#00f'>" ++
        "<g id='both'><rect id='a' fill='#f00' width='1' " ++
        "height='1'/><use href='#b' x='1'/></g><use ns1:href='#both' transform='translate(2)' " ++
        "fill='#0f0'>" ++
        "<title>t</title></use><g transform='translate(1 9)'><use href='#a' x='3' " ++
        "y='-9'/></g><use href='#none'/>" ++
        "<defs fill='#fff'><rect id='b' width='1' height='1'/><rect id='a' width='9' " ++
        "height='9'/>" ++
        "</defs></svg>", &scratch, 6, 1, &pixels, 0);
    const blue = [_]u8{ 255, 0, 0, 255 };
    const green = [_]u8{ 0, 255, 0, 255 };
    const red = [_]u8{ 0, 0, 255, 255 };
    try testing.expectEqualSlices(
        u8,
        &(red ++ blue ++ red ++ green ++ red ++ .{ 0, 0, 0, 0 }),
        &pixels,
    );
}

const gray_stops = "<stop offset='0' stop-color='#000'/><stop offset='1' stop-color='#fff'/></";

test "gradients run along the shape's box or its units, and take from others what they lack" {
    var scratch: Scratch = undefined;
    var pixels: [8 * 3 * 4]u8 = undefined;
    // The first row of an 8 by 3 icon, from black to white over the rest.
    const linear = gray_stops ++ "linearGradient>";
    const radial = gray_stops ++ "radialGradient>";
    for ([_]struct { []const u8, [8]u8 }{
        // At x + 0.5, from 0 to 8 in the box.
        .{ "<linearGradient id='g'>" ++ linear, .{ 16, 48, 80, 112, 143, 175, 207, 239 } },
        .{
            "<linearGradient id='g' x1='25%' x2='.75'>" ++ linear,
            .{ 0, 0, 32, 96, 159, 223, 255, 255 },
        },
        .{
            "<linearGradient id='g' gradientUnits='userSpaceOnUse' x2='2' " ++
                "spreadMethod='repeat'>" ++ linear,
            .{ 64, 191, 64, 191, 64, 191, 64, 191 },
        },
        // From 1 to 4, where it turns back.
        .{
            "<linearGradient id='g' x2='.375' gradientTransform='translate(.125)' " ++
                "spreadMethod='reflect'>" ++ linear,
            .{ 43, 43, 128, 213, 213, 128, 43, 43 },
        },
        // Units, spread and stops come from below, two steps down, but not x2.
        .{
            "<linearGradient id='g' x2='4' xlink:href='#h'/><linearGradient id='h' href='#i' " ++
                "x2='9' " ++
                "gradientUnits='userSpaceOnUse'/><radialGradient id='i' spreadMethod='repeat' " ++
                "gradientUnits='objectBoundingBox'>" ++ radial,
            .{ 32, 96, 159, 223, 32, 96, 159, 223 },
        },
        // From the focus at 2 the circle around 4 by 4 is 2 away to the left and 6 to the right.
        .{
            "<radialGradient id='g' gradientUnits='userSpaceOnUse' cx='4' cy='.5' r='4' " ++
                "fx='2'>" ++ radial,
            .{ 191, 64, 21, 64, 106, 149, 191, 234 },
        },
        // A circle becomes an ellipse in the box, 8 wide around (4, 0.5).
        .{
            "<radialGradient id='g' cy='16.667%' fy='16.667%'>" ++ radial,
            .{ 223, 159, 96, 32, 32, 96, 159, 223 },
        },
        // The attributes of a circle do not become those of a line.
        .{
            "<linearGradient id='g' href='#i'/><radialGradient id='i' x2='.5'>" ++ radial,
            .{ 16, 48, 80, 112, 143, 175, 207, 239 },
        },
        // Offsets never go back, and stay within 0 and 1.
        .{
            "<linearGradient id='g'><stop offset='-1' stop-color='#fff'/><stop offset='50%' " ++
                "stop-color='#fff'/>" ++
                "<stop stop-color='#000'/><stop offset='7' stop-color='#000'/></linearGradient>",
            .{ 255, 255, 255, 255, 0, 0, 0, 0 },
        },
        // At the very offset of two stops the later one counts.
        .{
            "<linearGradient id='g' gradientUnits='userSpaceOnUse' x1='.5' x2='4.5'>" ++
                "<stop offset='.5' stop-color='#fff'/><stop offset='.5' " ++
                "stop-color='#000'/></linearGradient>",
            .{ 255, 255, 0, 0, 0, 0, 0, 0 },
        },
    }) |case| {
        var buffer: [1024]u8 = undefined;
        const open = "<svg viewBox='0 0 8 3'><rect fill='url(#g)' width='8' height='3'/>";
        const bytes = try mem.print(&buffer, "{s}{s}</svg>", .{ open, case[0] });
        try render(bytes, &scratch, 8, 3, &pixels, 0);
        for (case[1], 0..) |want, x| {
            errdefer std.debug.print("{s} at {d}\n", .{ case[0], x });
            const found = pixels[x * 4 ..][0..4];
            try testing.expectApproxEqAbs(
                @as(f32, @floatFromInt(want)),
                @as(f32, @floatFromInt(found[0])),
                1,
            );
            try testing.expectEqualSlices(u8, &.{ found[0], found[0], found[0], 255 }, found);
        }
    }
}

test "the box of a gradient holds the curve, not its control points or the stroke" {
    var scratch: Scratch = undefined;
    var pixels: [4 * 4 * 4]u8 = undefined;
    // The curve rises to 3, so rows are 1/6 and 1/2 along. It would be 1/8 and 3/8 of the hull.
    const gradient = "<linearGradient id='g' x2='0' y2='1'><stop stop-color='#000'/>" ++
        "<stop offset='1' stop-color='#0000f0'/></linearGradient>";
    for ([_][]const u8{
        "<path fill='url(#g)' d='M0 0C0 4 4 4 4 0Z'/>",
        "<path fill='url(#g)' transform='scale(2 .5)' d='M0 0Q0 8 1 8T2 0Z' opacity='1'/>",
    }, [_][2]u8{ .{ 40, 120 }, .{ 30, 90 } }) |shape, want| {
        var buffer: [512]u8 = undefined;
        const bytes = try mem.print(
            &buffer,
            "<svg viewBox='0 0 4 4'>{s}{s}</svg>",
            .{ gradient, shape },
        );
        try render(bytes, &scratch, 4, 4, &pixels, 0);
        for (want, 0..) |blue, y|
            try testing.expectEqualSlices(
                u8,
                &.{ blue, 0, 0, 255 },
                pixels[(y * 4 + 2) * 4 ..][0..4],
            );
    }
    // Twice as wide as the stroke, whose box is still 2 high around it.
    try render("<svg viewBox='0 0 4 4'>" ++ gradient ++ "<rect x='1' y='1' width='2' " ++
        "height='2' fill='none' " ++
        "stroke='url(#g)' stroke-width='2'/></svg>", &scratch, 4, 4, &pixels, 0);
    for ([_]u8{ 0, 60, 180, 240 }, 0..) |blue, y|
        try testing.expectEqualSlices(u8, &.{ blue, 0, 0, 255 }, pixels[y * 16 ..][0..4]);
}

test "stops mix straight colors, and opacities multiply" {
    var scratch: Scratch = undefined;
    var pixels: [2 * 4]u8 = undefined;
    // Transparent red at 0, white at 1. At 1/4 that is a quarter white in alpha and in color.
    try render("<svg viewBox='0 0 2 1'><style>.a{stop-color:#fff}</style><linearGradient id='g'>" ++
        "<stop stop-color='red' stop-opacity='0'/><stop offset='1' class='a'/></linearGradient>" ++
        "<rect fill='url(#g)' fill-opacity='.8' width='2' height='1'/>" ++
        "</svg>", &scratch, 2, 1, &pixels, 0);
    try testing.expectEqualSlices(u8, &.{ 13, 13, 51, 51, 115, 115, 153, 153 }, &pixels);
}

test "currentColor in a stop is the color where the gradient stands" {
    var scratch: Scratch = undefined;
    var pixels: [3 * 4]u8 = undefined;
    // Not the color of the shape. The third stop has its own, by a class.
    try render("<svg viewBox='0 0 3 1'><style>.a{color:#00f}</style><g color='#0f0'>" ++
        "<rect color='red' fill='url(#a)' width='1' height='1'/><rect fill='url(#b)' x='1' " ++
        "width='1' height='1'/>" ++
        "<rect fill='url(#c)' x='2' width='1' height='1'/></g><linearGradient id='a'><stop " ++
        "stop-color='currentColor'/></linearGradient><g display='none' class='a'><g " ++
        "color='currentColor'>" ++
        "<linearGradient id='b' x2='0' y2='1' href='#d'/><linearGradient id='c'><stop " ++
        "color='red' " ++
        "stop-color='currentColor'/></linearGradient></g><linearGradient id='d' " ++
        "style='color:#fff'><stop " ++
        "stop-color='currentColor'/></linearGradient></g>" ++
        "</svg>", &scratch, 3, 1, &pixels, 0x80102030);
    try testing.expectEqualSlices(
        u8,
        &.{ 24, 16, 8, 128, 255, 255, 255, 255, 0, 0, 255, 255 },
        &pixels,
    );
    // Every stop reads the document up to its gradient, which few shapes can repeat.
    const stop = "<stop stop-color='currentColor'/>".*;
    const stops: [64][stop.len]u8 = @splat(stop);
    const spaces: [64 * 1024]u8 = @splat(' ');
    const shape = "<rect fill='url(#g)' width='1' height='1'/>";
    const long = "<svg viewBox='0 0 3 1'>" ++ spaces ++ "<linearGradient id='g'>" ++
        @as([]const u8, @ptrCast(&stops)) ++ "</linearGradient>" ++ shape;
    try render(long ++ "</svg>", &scratch, 3, 1, &pixels, 0xff000000);
    const more = long ++ shape ++ shape ++ shape ++ shape ++ "</svg>";
    try testing.expectError(error.SvgCapacity, render(more, &scratch, 3, 1, &pixels, 0));
}

test "clip paths let through what lies in one of their shapes" {
    var scratch: Scratch = undefined;
    var pixels: [4 * 4]u8 = undefined;
    const all = "<rect width='4' height='1'/>";
    const clipped = "<g clip-path='url(#c)'>" ++ all ++ "</g>";
    // Alpha of four squares, each one unit wide.
    for ([_]struct { []const u8, []const u8, anyerror![4]u8 }{
        .{ "<rect width='1.5' height='1'/>", clipped, .{ 255, 128, 0, 0 } },
        .{ "", clipped, .{ 0, 0, 0, 0 } },
        // Neither paint nor opacity counts, but display does.
        .{
            "<title>t</title><svg:rect fill='none' stroke='red' opacity='0' width='1' " ++
                "height='1'/>" ++
                "<circle cx='2.5' cy='.5' r='9' display='none'/>",
            clipped,
            .{ 255, 0, 0, 0 },
        },
        // Two shapes that overlap, with their own rules and transforms.
        .{
            "<path clip-rule='evenodd' d='M0 0H3V1H0ZM1 0H2V1H1Z'/>" ++
                "<rect transform='translate(2)' width='2' height='1'/>",
            clipped,
            .{ 255, 0, 255, 255 },
        },
        // In the units of the element, after its transform and position.
        .{
            "<rect width='1' height='1'/>",
            "<rect transform='translate(1)' width='4' height='1' clip-path='url(#c)'/>",
            .{ 0, 255, 0, 0 },
        },
        .{
            "<rect width='1' height='1'/>",
            "<defs><g id='g'>" ++ all ++ "</g></defs><use href='#g' x='2' " ++
                "style='clip-path:url(#c)'/>",
            .{ 0, 0, 255, 0 },
        },
        .{
            "<use href='#s' x='1'/>",
            "<defs><rect id='s' width='1' height='1'/></defs>" ++ clipped,
            .{ 0, 255, 0, 0 },
        },
        // One inside another, then what comes after both.
        .{
            "<rect width='2' height='1'/>",
            "<g clip-path='url(#c)'><g transform='translate(1)' clip-path='url(#c)'>" ++ all ++
                "</g></g>" ++
                "<rect clip-path='url(#c)' width='.5' height='1'/><rect x='3' width='1' " ++
                "height='1'/>",
            .{ 128, 255, 0, 255 },
        },
        // The same edge in both covers its pixel once.
        .{
            "<rect width='1.5' height='1'/>",
            "<g clip-path='url(#c)'><rect clip-path='url(#c)' width='1.5' height='1'/></g>",
            .{ 255, 128, 0, 0 },
        },
        // Where shapes overlap on a layer, the clip applies to both at once.
        .{
            "<rect width='1.5' height='1'/>",
            "<g clip-path='url(#c)' opacity='.6'>" ++ all ++ all ++ "</g>",
            .{ 153, 77, 0, 0 },
        },
        .{
            "<rect width='1.5' height='1'/>",
            "<g clip-path='url(#c)'><g opacity='.6'>" ++ all ++ all ++ "</g></g>",
            .{ 153, 77, 0, 0 },
        },
        .{ "", "<g clip-path='url(#none)'>" ++ all ++ "</g>", .{ 255, 255, 255, 255 } },
        .{ "<g/>", "<g clip-path='url(#c)'/>", error.UnsupportedShape },
        .{ "<text/>", "<g clip-path='url(#c)'/>", error.UnsupportedShape },
        .{ "<rect clip-path='url(#c)'/>", "<g clip-path='url(#c)'/>", error.UnsupportedStyle },
        .{ "", "<g id='g' clip-path='url(#g)'/>", error.UnsupportedReference },
    }) |case| {
        var buffer: [1024]u8 = undefined;
        for ([_][2][]const u8{ .{ case[1], "" }, .{ "", case[1] } }) |order| {
            errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
            const bytes = try mem.print(&buffer, "<svg viewBox='0 0 4 1'>{s}<clipPath id='c' " ++
                "display='none'>{s}" ++
                "</clipPath>{s}</svg>", .{ order[0], case[0], order[1] });
            const result = render(bytes, &scratch, 4, 1, &pixels, 0);
            const want = case[2] catch |failure| {
                try testing.expectError(failure, result);
                continue;
            };
            try result;
            for (want, 0..) |alpha, x| try testing.expectEqual(alpha, pixels[x * 4 + 3]);
        }
    }
    // The rule may come from around the definition, but not from the clipped element.
    try render("<svg viewBox='0 0 4 1'><g clip-rule='evenodd'><clipPath id='c'><path d='M0 " ++
        "0H3V1H0ZM1 0H2V1H1Z'/>" ++
        "</clipPath></g><g clip-rule='nonzero'>" ++ clipped ++
        "</g></svg>", &scratch, 4, 1, &pixels, 0);
    try testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 255, 0 },
        &.{ pixels[3], pixels[7], pixels[11], pixels[15] },
    );
}

test "gradients without colors or area draw nothing, and unclear ones are refused" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = undefined;
    const open = "<svg viewBox='0 0 1 1'><path d='M0 0H1V1H0Z' fill='url(#g)'/>";
    const rest = gray_stops ++ "linearGradient>";
    const radial = gray_stops ++ "radialGradient>";
    const units = " gradientUnits='userSpaceOnUse'>";
    for ([_]struct { []const u8, ?anyerror }{
        .{ "", null },
        .{ "<linearGradient id='g'/>", null },
        .{ "<linearGradient id='g' href='#none'/>", null },
        .{ "<linearGradient id='g' gradientTransform='scale(0 1)'>" ++ rest, null },
        .{ "<linearGradient id='g' gradientTransform='matrix(.3 .1 .9 .3 0 0)'>" ++ rest, null },
        .{
            "<linearGradient id='g' x1='.1' y1='.3' x2='0' gradientTransform='matrix(.3 .1 .9 " ++
                ".3 0 0)'>" ++ rest,
            null,
        },
        .{ "<linearGradient id='g' x2='0'>" ++ rest, error.UnsupportedGradient },
        .{ "<linearGradient id='g'" ++ units ++ rest, error.UnsupportedGradient },
        .{ "<linearGradient id='g' x2='50%'" ++ units ++ rest, error.UnsupportedGradient },
        .{ "<linearGradient id='g' x2='1em'>" ++ rest, error.UnsupportedGradient },
        .{ "<linearGradient id='g' spreadMethod='none'>" ++ rest, error.UnsupportedGradient },
        .{ "<linearGradient id='g'><animate/>" ++ rest, error.UnsupportedGradient },
        .{ "<radialGradient id='g' r='0'>" ++ radial, error.UnsupportedGradient },
        .{ "<radialGradient id='g' fx='0'>" ++ radial, error.UnsupportedGradient },
        .{ "<radialGradient id='g' fr='.1'>" ++ radial, error.UnsupportedGradient },
        .{ "<defs><pattern id='g'/></defs>", error.UnsupportedGradient },
        .{
            "<linearGradient id='g'><stop stop-color='url(#h)'/></linearGradient>",
            error.UnsupportedColor,
        },
        .{ "<linearGradient id='g' href='#g'/>", error.SvgCapacity },
    }) |case| {
        var buffer: [512]u8 = undefined;
        const bytes = try mem.print(&buffer, "{s}{s}</svg>", .{ open, case[0] });
        pixels = @splat(42);
        errdefer std.debug.print("{s}\n", .{case[0]});
        if (case[1]) |failure| {
            try testing.expectError(failure, render(bytes, &scratch, 1, 1, &pixels, 0));
            try testing.expectEqual(42, pixels[0]);
        } else {
            try render(bytes, &scratch, 1, 1, &pixels, 0);
            try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &pixels);
        }
    }
    var many: [1024]u8 = undefined;
    for ([_]usize{ Gradient.stops_max, Gradient.stops_max + 1 }) |count| {
        var writer: std.Io.Writer = .fixed(&many);
        try writer.print("{s}<linearGradient id='g'>", .{open});
        try writer.splatBytesAll("<stop/>", count);
        try writer.writeAll("</linearGradient></svg>");
        const result = render(writer.buffered(), &scratch, 1, 1, &pixels, 0);
        if (count > Gradient.stops_max) try testing.expectError(error.SvgCapacity, result) else {
            try result;
            try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, &pixels);
        }
    }
}

test "references that lead nowhere, around in circles or to definitions are refused" {
    var scratch: Scratch = undefined;
    var pixels: [1]u8 = .{42};
    const chain = "<g id='a'><use href='#b'/></g><g id='b'><use href='#c'/></g><g id='c'><use " ++
        "href='#d'/></g>" ++
        "<g id='d'><use href='#e'/></g><rect id='e' width='1' height='1'/>";
    const open = "<svg viewBox='0 0 1 1'><defs>" ++ chain ++
        "<symbol id='s'/><linearGradient id='l'/><style id='css'>.a{}</style></defs>";
    // Six times as many references with every step, and nothing in the end.
    const doubling = comptime blk: {
        var text: []const u8 = "";
        for ([_]*const [2]u8{ "gh", "hi", "ij" }) |step| {
            text = text ++ "<g id='" ++ step[0..1] ++ "'>";
            for (0..6) |_| text = text ++ "<use href='#" ++ step[1..2] ++ "'/>";
            text = text ++ "</g>";
        }
        break :blk text ++ "<g id='j'/><use href='#g'/>";
    };
    for ([_]struct { []const u8, anyerror }{
        .{ "<use href='#a'/>", error.SvgCapacity },
        .{ "<g id='x'><use href='#x'/></g>", error.SvgCapacity },
        .{ doubling, error.SvgCapacity },
        .{ "<use/>", error.UnsupportedReference },
        .{ "<use href='other.svg#a'/>", error.UnsupportedReference },
        .{ "<use href='#l'/>", error.UnsupportedReference },
        .{ "<use href='#css'/>", error.UnsupportedReference },
        .{ "<use href='#s'/>", error.UnsupportedShape },
    }) |case| {
        var buffer: [4096]u8 = undefined;
        const bytes = try mem.print(&buffer, "{s}{s}</svg>", .{ open, case[0] });
        try testing.expectError(case[1], mask(bytes, &scratch, 1, &pixels));
        try testing.expectEqual(42, pixels[0]);
    }
    try mask(open ++ "<use href='#b'/></svg>", &scratch, 1, &pixels);
    try testing.expectEqual(255, pixels[0]);
}

test "opacity applies to all that an element paints at once" {
    var scratch: Scratch = undefined;
    var pixels: [3 * 4]u8 = undefined;
    const none = [_]u8{ 0, 0, 0, 0 };
    const blue = [_]u8{ 255, 0, 0, 255 };
    const half_red = [_]u8{ 0, 0, 128, 128 };
    const half_lime = [_]u8{ 0, 128, 0, 128 };
    // Red in two squares, with white on top in the second.
    const pair = "<rect fill='red' width='2' height='1'/><rect fill='#fff' x='1' width='1' " ++
        "height='1'/>";
    const both = "fill='red' stroke='lime' stroke-width='2' d='M0 0H1V1H0Z'";
    for ([_]struct { []const u8, [3 * 4]u8 }{
        // Blue shines through the white, but no red does.
        .{
            "<rect fill='blue' x='1' width='2' height='1'/><g opacity='.5'>" ++ pair ++ "</g>",
            half_red ++ [_]u8{ 255, 128, 128, 255 } ++ blue,
        },
        // The stroke covers this fill, and then its own opacity shows it.
        .{ "<path style='opacity:.5' " ++ both ++ "/>", half_lime ++ half_lime ++ none },
        .{
            "<path opacity='.5' stroke-opacity='.4' " ++ both ++ "/>",
            [_]u8{ 0, 51, 77, 128 } ++ [_]u8{ 0, 51, 0, 51 } ++ none,
        },
        // Half of a half, and what comes next is whole again.
        .{
            "<g opacity='.5'><g opacity='.5'><rect fill='red' width='1' height='1'/></g><rect " ++
                "fill='red' x='1' " ++
                "width='1' height='1'/></g><rect fill='blue' x='2' width='1' height='1'/>",
            [_]u8{ 0, 0, 64, 64 } ++ half_red ++ blue,
        },
        // With the element's own on top of the reference's.
        .{
            "<defs><g id='a' opacity='.5'>" ++ pair ++ "</g></defs><use opacity='.4' href='#a'/>" ++
                "<use opacity='.5' href='#none'/><rect fill='blue' x='2' width='1' height='1'/>",
            [_]u8{ 0, 0, 51, 51 } ++ [_]u8{ 51, 51, 51, 51 } ++ blue,
        },
        .{ "<g opacity='0'>" ++ pair ++ "</g>", none ++ none ++ none },
    }) |case| {
        var buffer: [1024]u8 = undefined;
        const bytes = try mem.print(&buffer, "<svg viewBox='0 0 3 1'>{s}</svg>", .{case[0]});
        try render(bytes, &scratch, 3, 1, &pixels, 0);
        try testing.expectEqualSlices(u8, &case[1], &pixels);
    }
    try render(
        "<svg viewBox='0 0 3 1' opacity='.4'>" ++ pair ++ "</svg>",
        &scratch,
        3,
        1,
        &pixels,
        0,
    );
    try testing.expectEqualSlices(
        u8,
        &([_]u8{ 0, 0, 102, 102 } ++ [_]u8{ 102, 102, 102, 102 } ++ none),
        &pixels,
    );
}

test "nested layers fit as their size allows, and they count as shapes" {
    var scratch: Scratch = undefined;
    var pixels: [side_max * side_max]u8 = undefined;
    for ([_]struct { usize, usize, usize, bool }{
        // The side, layers in each other, times in a row, and whether they fit.
        .{ side_max, 1, 326, true },
        .{ side_max, 1, 327, false },
        .{ side_max, 2, 1, false },
        .{ side_max / 2, 4, 1, true },
        .{ side_max / 2, 5, 1, false },
        .{ side_max / 8, 30, 1, true },
    }) |case| {
        const side, const depth, const times, const fits = case;
        var buffer: [8192]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("<svg viewBox='0 0 1 1'>");
        for (0..times) |_| {
            try writer.splatBytesAll("<g opacity='.9'>", depth);
            try writer.splatBytesAll("</g>", depth);
        }
        try writer.writeAll("<rect width='1' height='1'/></svg>");
        const result = mask(writer.buffered(), &scratch, side, &pixels);
        if (fits) {
            try result;
            try testing.expect(mem.allEqual(u8, pixels[0 .. side * side], 255));
        } else try testing.expectError(error.SvgCapacity, result);
    }
}

test "references may repeat a long path, but only so often" {
    var scratch: Scratch = undefined;
    var pixels: [1]u8 = undefined;
    const lines = 2900;
    for ([_]struct { usize, bool }{ .{ 70, true }, .{ 71, false } }) |case| {
        const times, const fits = case;
        var buffer: [16 * 1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("<svg viewBox='0 0 1 1'><path id='a' d='M0 0H1V1");
        try writer.splatBytesAll("H0H1", lines / 2);
        try writer.writeAll("H0'/>");
        // Every reference also counts for itself.
        try writer.splatBytesAll("<use href='#a'/>", times - 1);
        try writer.writeAll("</svg>");
        const result = mask(writer.buffered(), &scratch, 1, &pixels);
        if (fits) {
            try result;
            try testing.expectEqual(255, pixels[0]);
        } else try testing.expectError(error.SvgCapacity, result);
    }
}

test "edges that cross many pixels count for more than short ones" {
    var scratch: Scratch = undefined;
    var pixels: [64 * 64]u8 = undefined;
    // 1,000 edges of 64 pixels in height and as many flat ones take 18,000 of the
    // budget, and 800 more for a reference. It has room for 13 such paths.
    const loops: [500]["V1H1V0H0".len]u8 = @splat("V1H1V0H0".*);
    const first = "<svg viewBox='0 0 1 1'><path id='a' d='M0 0" ++ @as(
        []const u8,
        @ptrCast(&loops),
    ) ++ "'/>";
    const use = "<use href='#a'/>";
    const uses: [12][use.len]u8 = @splat(use.*);
    try mask(first ++ @as([]const u8, @ptrCast(&uses)) ++ "</svg>", &scratch, 64, &pixels);
    try testing.expect(mem.allEqual(u8, &pixels, 255));
    const more = first ++ @as([]const u8, @ptrCast(&uses)) ++ use ++ "</svg>";
    try testing.expectError(error.SvgCapacity, mask(more, &scratch, 64, &pixels));
}

test "hidden elements and what editors add to the SVG namespace draw nothing" {
    var scratch: Scratch = undefined;
    var pixels: [4 * 4]u8 = undefined;
    // Neither does the root's position count, nor a color of its own color.
    // Each square is one unit wide.
    try render("<svg:svg xmlns:svg='http://www.w3.org/2000/svg' viewBox='0 0 4 1' x='1' " ++
        "y='0px' color='blue'>" ++
        "<namedview pagecolor='#fff'><grid/><rect width='4' height='1'/></namedview>" ++
        "<flowRoot><flowRegion><rect width='4' height='1'/></flowRegion></flowRoot>" ++
        "<g display='none'><use href='#none' filter='url(#f)'/><path d='?'/><rect id='a' " ++
        "width='1' height='1'/></g>" ++
        "<svg:rect style='display:none' width='4' height='1'/>" ++
        "<svg:g style='display:block' display='none'><svg:rect fill='red' width='1' " ++
        "height='1'/></svg:g>" ++
        "<use href='#a' x='1' fill='lime'/>" ++
        "<rect color='red' fill='currentColor' style='filter-blend-mode:normal;" ++
        "filter-gaussianBlur-deviation:0;color:currentColor' x='2' width='1' height='1'/>" ++
        "</svg:svg>", &scratch, 4, 1, &pixels, 0xff000000);
    const none = [_]u8{ 0, 0, 0, 0 };
    try testing.expectEqualSlices(
        u8,
        &([_]u8{ 0, 0, 255, 255 } ++ [_]u8{ 0, 255, 0, 255 } ++ [_]u8{ 255, 0, 0, 255 } ++ none),
        &pixels,
    );
    try render(
        "<svg viewBox='0 0 4 1' display='none'><rect width='4' height='1'/></svg>",
        &scratch,
        4,
        1,
        &pixels,
        0,
    );
    try testing.expectEqualSlices(u8, &(none ++ none ++ none ++ none), &pixels);
    inline for (.{
        // We could go on without the element, but nothing refers to such ones.
        .{
            "<use href='#a'/><rect id='a' display='none' width='1' height='1'/>",
            error.UnsupportedReference,
        },
        .{ "<g xmlns:svg='other'/>", error.UnsupportedNamespace },
        .{ "<g xmlns:s='http://www.w3.org/2000/svg'/>", error.UnsupportedNamespace },
    }) |case| {
        const bytes = "<svg viewBox='0 0 4 1'>" ++ case[0] ++ "</svg>";
        try testing.expectError(case[1], render(bytes, &scratch, 4, 1, &pixels, 0));
    }
}

test "properties without effect on a filled shape are fine, and values with one are not" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = undefined;
    const open = "<svg viewBox='0 0 1 1'><rect width='1' height='1' ";
    try render(open ++
        "style='fill:gray;paint-order:stroke;white-space:normal;-inkscape-stroke:none;" ++
        "display:inline;visibility:visible;clip-path:none;stop-color:#000'/>" ++
        "</svg>", &scratch, 1, 1, &pixels, 0);
    try testing.expectEqualSlices(u8, &.{ 128, 128, 128, 255 }, &pixels);
    for ([_][]const u8{
        "display='flex'",
        "visibility='hidden'",
        "clip-path='circle()'",
        "mask='url(m.svg#m)'",
        "filter='blur(2px)'",
        "fill='url(#g'",
        "fill='rebeccapurple'",
        "stroke='url(a#g)'",
        "mix-blend-mode='hue'",
    }) |effect| {
        var buffer: [256]u8 = undefined;
        const bytes = try mem.print(&buffer, "{s}{s}/></svg>", .{ open, effect });
        if (render(bytes, &scratch, 1, 1, &pixels, 0)) return error.Accepted else |_| {}
    }
}

test "unsupported effects after valid artwork leave caller pixels untouched" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = @splat(42);
    const prefix = "<svg viewBox='0 0 1 1'><rect width='1' height='1'/>";
    inline for (.{ "filter", "mask" }) |effect| {
        const input = prefix ++ "<g " ++ effect ++ "='url(#f)'/>";
        const definition = "<" ++ effect ++ " id='f'/></svg>";
        try testing.expectError(
            error.UnsupportedStyle,
            render(input ++ definition, &scratch, 1, 1, &pixels, 0),
        );
        try testing.expectEqualSlices(u8, &.{ 42, 42, 42, 42 }, &pixels);
        // One that isn't there does nothing.
        try render(input ++ "</svg>", &scratch, 1, 1, &pixels, 0);
        try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, &pixels);
        pixels = @splat(42);
    }
}

test {
    _ = Document;
    _ = @import("css.zig");
    _ = @import("filter/blend.zig");
    _ = @import("search_test.zig");
    _ = @import("value.zig");
    _ = @import("xml.zig");
}
