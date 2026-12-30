//! Lays out a text element for Builder.zig, as paths with the outlines of its
//! glyphs. It works in the steps of SVG 2, with the choices of resvg:
//!
//! 1. Collect the characters of the element and those in it, and collapse white space.
//! 2. Give each character the positions that the attributes of its elements list.
//! 3. Divide them into chunks, which start at an absolute position, and those
//!    into spans, which share a style.
//! 4. Shape each chunk as a whole, put its glyphs next to each other or along a
//!    path, and move it to its anchor.
//! 5. Paint the spans. They fill the box of the whole text, so this comes last.

const std = @import("std");
const math = std.math;
const mem = std.mem;

const script = @import("font").script;
const raster = @import("raster");
const unicode = @import("text").unicode;

const Builder = @import("Builder.zig");
const Error = Builder.Error;
const Frame = Builder.Frame;
const Scope = Builder.Scope;
const State = Builder.State;
const ColorGlyph = @import("ColorGlyph.zig");
const Elements = @import("Elements.zig");
const Element = Elements.Element;
const Key = Elements.Key;
const FontStyle = @import("FontStyle.zig");
const outline = @import("outline.zig");
const Paragraph = @import("Paragraph.zig");
const path = @import("path.zig");
const Track = @import("Track.zig");
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");
const Box = Tree.Box;
const Typefaces = @import("Typefaces.zig");
const Typeface = Typefaces.Typeface;
const value = @import("value.zig");

const TextBuilder = @This();

builder: *Builder,
state: *const State,
/// How many times larger the area of the text is on the canvas.
scale: f64,
/// Lines go down. As in resvg, they are laid out from left to right, with the
/// middle of the letters at zero, and then turned.
is_vertical: bool,
nodes: std.ArrayList(Node),
ranges: std.ArrayList(Range),
/// Of all characters, even those that do not show.
places: []Place,
/// Only those that show. As in resvg, they take dx, dy and rotate from the
/// places one by one, but x and y with those that do not.
bytes: std.ArrayList(u8),
scalars: std.ArrayList(u21),
spans: std.ArrayList(Span),
chunks: std.ArrayList(Chunk),
/// Text along paths so far. Zero stands for the lines around it.
flows: u32,
box: ?Box,
drawings: std.ArrayList(Drawing),

/// Characters between two tags.
const Node = struct {
    around: Around,
    text: []const u8,
    /// Into places.
    first: u32 = 0,
};

/// What the elements around say about characters.
const Around = struct {
    scope: *const Scope,
    depth: u32 = 0,
    hidden: bool = false,
    preserve: bool,
    flow: u32 = 0,
    rail: ?*const Rail = null,
    /// The elements that each line takes its paint from.
    lines: [3]?*const Scope,
};

const Line = enum { underline, overline, @"line-through" };

/// The nodes in an element.
const Range = struct { scope: *const Scope, first: usize, end: usize };

const Place = struct {
    x: ?f64 = null,
    y: ?f64 = null,
    dx: f64 = 0,
    dy: f64 = 0,
    /// In degrees.
    rotate: f64 = 0,
};

/// Characters in one style.
const Span = struct { around: *const Around, first: u32, end: u32 };

const Chunk = struct {
    x: ?f64,
    y: ?f64,
    anchor: FontStyle.Anchor,
    rail: ?*const Rail,
    /// Into spans and into scalars.
    spans: [2]u32,
    first: u32,
    end: u32,
    bytes: [2]usize,
};

/// A path that text follows, and where on it the text starts.
const Rail = struct { track: Track, start: f64 };

const Drawing = struct {
    scope: *const Scope,
    visible: bool,
    content: union(enum) {
        /// They need only their paint.
        outlines: []const raster.Command,
        glyph: struct { own: *const ColorGlyph, transform: Transform },
    },
};

pub fn add(builder: *Builder, scope: *const Scope, state: *const State, frame: *Frame) Error!void {
    if (builder.options.fonts == null) return builder.unsupported.insert(.text);
    const t = frame.transform;
    var self: TextBuilder = .{
        .builder = builder,
        .state = state,
        .scale = math.hypot(t.a, t.b) * math.hypot(t.c, t.d),
        .is_vertical = scope.style.font.vertical,
        .nodes = .empty,
        .ranges = .empty,
        .places = &.{},
        .bytes = .empty,
        .scalars = .empty,
        .spans = .empty,
        .chunks = .empty,
        .flows = 0,
        .box = null,
        .drawings = .empty,
    };
    var around: Around = .{ .scope = scope, .preserve = false, .lines = @splat(null) };
    // A line of any element around goes on through the text, with the text's paint.
    var it: ?*const Scope = scope;
    while (it) |outer| : (it = outer.up) {
        for (&around.lines, std.enums.values(Line)) |*from, line| if (hasLine(outer, line)) {
            from.* = scope;
        };
    }
    it = scope;
    while (it) |outer| : (it = outer.up) if (outer.element.get(.space)) |space| {
        around.preserve = mem.eql(u8, space, "preserve");
        break;
    };
    try self.collect(around);
    self.trim();
    try self.position();
    try self.divide();
    var pen: [2]f64 = .{ 0, 0 };
    for (self.chunks.items) |*chunk| try self.layOut(chunk, &pen);
    try self.paint(frame);
}

fn hasLine(scope: *const Scope, line: Line) bool {
    var words = mem.tokenizeAny(u8, scope.get(.@"text-decoration") orelse return false, " \t\r\n");
    while (words.next()) |word| if (mem.eql(u8, word, @tagName(line))) return true;
    return false;
}

// Characters and white space.

fn collect(self: *TextBuilder, around: Around) Error!void {
    const e = around.scope.element;
    const range = self.ranges.items.len;
    try self.ranges.append(self.builder.scratch, .{
        .scope = around.scope,
        .first = self.nodes.items.len,
        .end = undefined,
    });
    if (e.tag == .tref) {
        try self.referred(around);
    } else {
        try self.append(around, e.text);
        var it = e.first;
        while (it) |child| : (it = child.next) {
            try self.inner(around, child);
            try self.append(around, child.tail);
        }
    }
    self.ranges.items[range].end = self.nodes.items.len;
}

fn inner(self: *TextBuilder, outer: Around, e: *Element) Error!void {
    switch (e.tag) {
        .a, .tref, .tspan => {},
        .textPath => if (outer.scope.element.tag != .text) return,
        else => return,
    }
    const builder = self.builder;
    try builder.count(e.cost);
    try builder.enter();
    defer builder.depth -= 1;
    const scope = try builder.scratch.create(Scope);
    scope.* = .init(builder, e, outer.scope);
    var around = outer;
    around.scope = scope;
    around.depth += 1;
    around.hidden = outer.hidden or !builder.isShown(scope);
    if (e.get(.space)) |space| around.preserve = mem.eql(u8, space, "preserve");
    for (&around.lines, std.enums.values(Line)) |*from, line| if (hasLine(scope, line)) {
        from.* = scope;
    };
    if (e.tag == .textPath) {
        around.rail = try self.railOf(scope);
        if (around.rail == null) around.hidden = true;
        self.flows += 1;
        around.flow = self.flows;
    }
    try self.collect(around);
}

/// All characters in the element that a tref names.
fn referred(self: *TextBuilder, around: Around) Error!void {
    const builder = self.builder;
    const id = value.href(around.scope.element.get(.href) orelse return) orelse return;
    const target = builder.elements.ids.get(id) orelse return;
    if (target.tag == .unknown) return;
    var all: std.ArrayList(u8) = .empty;
    try all.appendSlice(builder.scratch, target.text);
    const end = Elements.after(target);
    var next = target.first orelse end;
    while (next != end) {
        const e = next.?;
        try builder.count(1 + (e.text.len + e.tail.len) / 64);
        try all.appendSlice(builder.scratch, e.text);
        next = e.first orelse end: {
            // Add what follows each element that ends here.
            var last = e;
            while (true) {
                try all.appendSlice(builder.scratch, last.tail);
                if (last.next) |sibling| break :end sibling;
                last = last.up.?;
                if (last == target) break :end end;
            }
        };
    }
    try self.append(around, all.items);
}

fn append(self: *TextBuilder, around: Around, text: []const u8) Error!void {
    if (text.len == 0) return;
    // Layout keeps about 500 bytes for each character.
    try self.builder.count(text.len / 4);
    const own = try self.builder.scratch.alloc(u8, text.len);
    var len: usize = 0;
    for (text) |c| {
        const plain = switch (c) {
            '\t', '\r', '\n' => ' ',
            else => c,
        };
        if (plain == ' ' and !around.preserve and len != 0 and own[len - 1] == ' ') continue;
        own[len] = plain;
        len += 1;
    }
    try self.nodes.append(self.builder.scratch, .{ .around = around, .text = own[0..len] });
}

/// Collapse white space across elements, and leave none at the start and end.
fn trim(self: *TextBuilder) void {
    var previous: ?*Node = null;
    for (self.nodes.items) |*node| {
        if (!node.around.preserve and node.text[0] == ' ') {
            if (previous) |before| {
                if (before.text[before.text.len - 1] == ' ') {
                    // Like Chrome and resvg, keep the space of the outer element.
                    if (before.around.preserve or before.around.depth < node.around.depth)
                        node.text = node.text[1..]
                    else
                        before.text = before.text[0 .. before.text.len - 1];
                }
            } else node.text = node.text[1..];
        }
        if (node.text.len != 0) previous = node;
    }
    const last = previous orelse return;
    if (!last.around.preserve and last.text[last.text.len - 1] == ' ')
        last.text = last.text[0 .. last.text.len - 1];
}

// Positions, chunks and spans.

fn position(self: *TextBuilder) Error!void {
    const builder = self.builder;
    var count: u32 = 0;
    for (self.nodes.items) |*node| {
        node.first = count;
        // Validated with the document.
        count += @intCast(std.unicode.utf8CountCodepoints(node.text) catch unreachable);
    }
    self.places = try builder.scratch.alloc(Place, count);
    @memset(self.places, .{});
    var last: f64 = 0;
    for (self.ranges.items) |range| {
        const e = range.scope.element;
        const places = self.places[self.placeOf(range.first)..self.placeOf(range.end)];
        if (places.len == 0) continue;
        if (e.tag != .textPath) inline for (.{ .x, .y, .dx, .dy }) |key| {
            var lengths: value.Lengths = .init(e.get(key) orelse "");
            for (places) |*place| {
                const length = (lengths.next() catch null) orelse break;
                @field(place, @tagName(key)) = Builder.resolve(
                    Builder.absolute(length, range.scope.style.font_size),
                    key,
                    self.state.view,
                );
            }
        };
        const text = e.get(.rotate) orelse continue;
        var angles: value.Numbers = .init(text);
        while (angles.next() catch continue) |_| {}
        angles = .init(text);
        try builder.count(places.len / 64);
        // The last angle goes on for the rest.
        for (places) |*place| {
            if (angles.next() catch null) |angle| last = angle;
            place.rotate = last;
        }
    }
}

fn placeOf(self: *const TextBuilder, node: usize) usize {
    return if (node < self.nodes.items.len) self.nodes.items[node].first else self.places.len;
}

fn divide(self: *TextBuilder) Error!void {
    const scratch = self.builder.scratch;
    var flow: u32 = 0;
    for (self.nodes.items) |*node| {
        const around = &node.around;
        const size = around.scope.style.font_size;
        if (around.hidden or !(size > 0) or !math.isFinite(size)) continue;
        var starts_span = true;
        var it = std.unicode.Utf8View.initUnchecked(node.text).iterator();
        var at = node.first;
        while (it.nextCodepoint()) |scalar| : (at += 1) {
            const place = self.places[at];
            const index: u32 = @intCast(self.scalars.items.len);
            // A mark stays on its letter, whatever the lists say.
            const is_placed = (place.x != null or place.y != null) and
                (at == node.first or !script.isMark(scalar));
            if (is_placed or index == 0 or flow != around.flow) {
                flow = around.flow;
                starts_span = true;
                try self.chunks.append(scratch, .{
                    .x = place.x,
                    .y = place.y,
                    .anchor = around.scope.style.font.anchor,
                    .rail = around.rail,
                    .spans = @splat(@intCast(self.spans.items.len)),
                    .first = index,
                    .end = index,
                    .bytes = @splat(self.bytes.items.len + it.i),
                });
                // The iterator is past this character.
                const len = std.unicode.utf8CodepointSequenceLength(scalar) catch unreachable;
                self.chunks.items[self.chunks.items.len - 1].bytes[0] -= len;
            }
            const chunk = &self.chunks.items[self.chunks.items.len - 1];
            if (starts_span) {
                starts_span = false;
                try self.spans.append(scratch, .{ .around = around, .first = index, .end = index });
                chunk.spans[1] += 1;
            }
            try self.scalars.append(scratch, scalar);
            self.spans.items[self.spans.items.len - 1].end += 1;
            chunk.end += 1;
            chunk.bytes[1] = self.bytes.items.len + it.i;
        }
        try self.bytes.appendSlice(scratch, node.text);
    }
}

fn railOf(self: *TextBuilder, scope: *const Scope) Error!?*const Rail {
    const builder = self.builder;
    const e = scope.element;
    var transform: Transform = .{};
    var author: ?f64 = null;
    const commands = commands: {
        // Its own path wins over a link.
        if (e.get(.path)) |data| {
            var own: std.ArrayList(raster.Command) = .empty;
            try builder.count(data.len / 256);
            if (path.append(builder.scratch, &own, data)) |_| {
                if (own.items.len > 1) break :commands own.items;
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        const id = value.href(e.get(.href) orelse return null) orelse return null;
        const target = builder.elements.ids.get(id) orelse return null;
        switch (target.tag) {
            .circle, .ellipse, .line, .path, .polygon, .polyline, .rect => {},
            else => return null,
        }
        const place = try builder.place(target);
        transform = builder.transformOf(place, .transform, self.state);
        if (target.get(.pathLength)) |text| author = value.number(text);
        break :commands try builder.outlineOf(place, self.state);
    };
    if (commands.len < 2) return null;
    try builder.count(commands.len);
    const rail = try builder.scratch.create(Rail);
    rail.* = .{ .track = try .init(builder.scratch, commands, transform), .start = 0 };
    const length = scope.style.length(e.get(.startOffset) orelse return rail) orelse return rail;
    if (length.unit == .percent) {
        rail.start = length.number / 100 * rail.track.length;
    } else if (author != null and author.? >= 0) {
        // Nowhere on the path if the author says that it has no length.
        if (length.number != 0) rail.start = length.number * rail.track.length / author.?;
    } else rail.start = length.number;
    return rail;
}

// Layout.

/// A cluster with its size and place, in user units.
const Glyphs = struct {
    first: u32,
    rank: u32,
    /// Into Chunk.spans.
    span: u32,
    typeface: *Typeface,
    glyphs: []const Paragraph.Glyph,
    /// User units per unit of the font.
    scale: f64,
    width: f64,
    advance: f64,
    is_upright: bool,
    /// What textLength adds after it.
    gap: f64 = 0,
    /// From its own units, which are user units at the origin, to where it goes.
    transform: Transform = .{},
    /// Turns the glyphs of upright letters back.
    upright: Transform = .{},
    /// Of its box, above the origin.
    ascent: f64,
    descent: f64,
    /// Whether a line next to the text cannot go on from the cluster before it.
    is_apart: bool = false,
    visible: bool = true,

    fn before(_: void, a: *Glyphs, b: *Glyphs) bool {
        return a.rank < b.rank;
    }

    /// Put the middle of the letter on a vertical line.
    fn center(self: *Glyphs) void {
        const middle = (self.ascent + self.descent) / 2;
        if (!self.is_upright) {
            self.transform.f = middle;
            return;
        }
        const half = self.width / 2;
        self.upright = (Transform{ .a = 0, .b = -1, .c = 1, .d = 0, .e = half })
            .multiply(.{ .e = -half, .f = middle });
        self.ascent = half;
        self.descent = -half;
    }
};

/// Move the pen to the end of a chunk after laying it out.
fn layOut(self: *TextBuilder, chunk: *const Chunk, pen: *[2]f64) Error!void {
    const scratch = self.builder.scratch;
    const spans = self.spans.items[chunk.spans[0]..chunk.spans[1]];
    const typefaces = try scratch.alloc(?*Typeface, spans.len);
    const clusters = try self.shape(chunk, spans, typefaces);
    const origin: [2]f64 = if (chunk.rail != null) .{ 0, 0 } else .{
        chunk.x orelse pen[0],
        chunk.y orelse pen[1],
    };
    if (clusters.len == 0) return;
    const visual = try scratch.alloc(*Glyphs, clusters.len);
    for (visual, clusters) |*v, *cluster| v.* = cluster;
    mem.sort(*Glyphs, visual, {}, Glyphs.before);

    if (self.is_vertical) for (clusters) |*cluster| cluster.center();
    self.spread(spans, clusters, visual[visual.len - 1]);
    self.fitLengths(chunk, spans, clusters);
    const shifts = try scratch.alloc([2]f64, clusters.len);
    var shift: [2]f64 = .{ 0, 0 };
    for (shifts, clusters) |*own, *cluster| {
        const place = self.places[cluster.first];
        shift = .{ shift[0] + place.dx, shift[1] + place.dy };
        own.* = if (self.is_vertical and chunk.rail == null) .{ shift[1], -shift[0] } else shift;
    }
    const raised = try scratch.alloc(f64, spans.len);
    for (raised, spans, typefaces) |*own, *span, typeface|
        own.* = if (typeface) |t| self.baseline(span.around.scope, t) else 0;
    const end = if (chunk.rail) |rail|
        self.follow(chunk, rail, clusters, visual, shifts, raised)
    else
        self.arrange(chunk, clusters, visual, shifts);
    var line: Transform = .{ .e = origin[0], .f = origin[1] };
    if (self.is_vertical and chunk.rail == null)
        line = line.multiply(.{ .a = 0, .b = 1, .c = -1, .d = 0 });
    const after = line.multiply(.{ .e = end[0], .f = end[1] });
    pen.* = .{ after.e, after.f };

    // The box comes from the font's metrics, whatever the glyphs look like.
    var around: ?Box = null;
    for (clusters) |*cluster| {
        if (!cluster.visible) continue;
        const own = (Box{
            .left = 0,
            .top = -cluster.ascent,
            .right = if (cluster.advance > 0) cluster.advance else 1,
            .bottom = -cluster.descent,
        }).map(cluster.transform);
        around = if (around) |box| box.join(own) else own;
    }
    const lines = try self.linesOf(spans, visual);
    var next_line: usize = 0;
    var next: usize = 0;
    for (spans, raised, typefaces, 0..) |*span, rise, typeface, i| {
        const start = next;
        while (next < clusters.len and clusters[next].span == i) next += 1;
        const first_line = next_line;
        while (next_line < lines.len and lines[next_line].span == i) next_line += 1;
        const face = typeface orelse continue;
        // Text on a path is raised across the path instead.
        const to = line.multiply(.{ .f = if (chunk.rail == null) rise else 0 });
        if (around) |box| self.join(box.map(to));
        const own_lines = lines[first_line..next_line];
        const size = span.around.scope.style.font_size / face.em;
        try self.draw(span, .overline, own_lines, face, size, to);
        try self.draw(span, .underline, own_lines, face, size, to);
        try self.outlines(span, clusters[start..next], to);
        try self.draw(span, .@"line-through", own_lines, face, size, to);
    }
}

fn join(self: *TextBuilder, box: Box) void {
    self.box = if (self.box) |all| all.join(box) else box;
}

/// The clusters of all spans in the order of the characters, without places.
/// Also find the font that each span asks for.
fn shape(
    self: *TextBuilder,
    chunk: *const Chunk,
    spans: []const Span,
    typefaces: []?*Typeface,
) Error![]Glyphs {
    const builder = self.builder;
    const scratch = builder.scratch;
    const scalars = self.scalars.items[chunk.first..chunk.end];
    const bytes = self.bytes.items[chunk.bytes[0]..chunk.bytes[1]];
    var paragraph: Paragraph = try .init(builder, bytes, scalars, self.is_vertical);

    var result: std.ArrayList(Glyphs) = .empty;
    var parts: std.ArrayList(struct { cluster: *const Paragraph.Cluster, span: u32 }) = .empty;
    var covered: u32 = 0;
    var previous: []const Paragraph.Cluster = &.{};
    for (spans, typefaces, 0..) |*span, *typeface, i| {
        const own = try self.fontOf(span.around.scope) orelse {
            typeface.* = null;
            continue;
        };
        typeface.* = own.typeface;
        const all = try paragraph.shape(own);
        const first = span.first - chunk.first;
        const end = span.end - chunk.first;
        const mine = between(all, @max(covered, first), end);
        // A font can join letters across the start of a span that the one before leaves apart.
        const start = if (mine.len == 0) end else mine[0].first;
        for ([_][]const Paragraph.Cluster{
            between(previous, @max(covered, first), start), mine,
        }) |found| for (found) |*cluster| {
            try parts.append(scratch, .{ .cluster = cluster, .span = @intCast(i) });
            covered = cluster.end;
        };
        previous = all;
    }
    for (parts.items) |part| {
        const cluster = part.cluster;
        if (cluster.state == .refused) {
            builder.unsupported.insert(.text);
            continue;
        }
        const scale = spans[part.span].around.scope.style.font_size / cluster.typeface.em;
        try result.append(scratch, .{
            .first = chunk.first + cluster.first,
            .rank = paragraph.ranks[cluster.first],
            .span = part.span,
            .typeface = cluster.typeface,
            .glyphs = paragraph.glyphs.items[cluster.glyphs[0]..cluster.glyphs[1]],
            .scale = scale,
            .width = cluster.width * scale,
            .advance = cluster.advance * scale,
            .is_upright = cluster.is_upright,
            .ascent = cluster.typeface.metrics.ascent * scale,
            .descent = cluster.typeface.metrics.descent * scale,
        });
    }
    return result.items;
}

/// The clusters that start in a range of characters.
fn between(
    clusters: []const Paragraph.Cluster,
    first: u32,
    end: u32,
) []const Paragraph.Cluster {
    const Search = struct {
        fn order(at: u32, cluster: Paragraph.Cluster) math.Order {
            return math.order(at, cluster.first);
        }
    };
    if (first >= end) return &.{};
    const from = std.sort.lowerBound(Paragraph.Cluster, clusters, first, Search.order);
    const to = std.sort.lowerBound(Paragraph.Cluster, clusters, end, Search.order);
    return clusters[from..to];
}

fn fontOf(self: *TextBuilder, scope: *const Scope) Error!?Paragraph.Font {
    const builder = self.builder;
    const scratch = builder.scratch;
    const style = &scope.style.font;
    const choice = try builder.typefaces.choose(scratch, builder.options.fonts.?, style);
    const face = choice.face orelse return null;
    var axes: std.ArrayList(Typefaces.Axis) = .empty;
    // The last value of an axis counts, so the file can override each of these.
    if (style.optical_sizing)
        try axes.append(scratch, .{ .tag = "opsz".*, .value = @floatCast(scope.style.font_size) });
    try axes.append(scratch, .{ .tag = "wght".*, .value = style.weight });
    if (style.stretch != .normal)
        try axes.append(scratch, .{ .tag = "wdth".*, .value = style.stretch.percent() });
    switch (style.slant) {
        .normal => {},
        .italic => try axes.append(scratch, .{ .tag = "ital".*, .value = 1 }),
        .oblique => try axes.append(scratch, .{ .tag = "slnt".*, .value = -12 }),
    }
    var variations: FontStyle.Variations = .init(style.variations);
    while (variations.next()) |own| {
        try builder.count(1);
        if (math.isFinite(own.value))
            try axes.append(scratch, .{ .tag = own.tag, .value = own.value });
    }
    const typeface = try builder.typefaces.open(builder, face, axes.items) orelse {
        builder.unsupported.insert(.text);
        return null;
    };
    return .{
        .typeface = typeface,
        .small_caps = style.small_caps,
        .kerning = style.kerning and style.font_kerning,
        .request = &choice.request,
        .axes = axes.items,
    };
}

/// Apply letter-spacing and word-spacing.
fn spread(
    self: *const TextBuilder,
    spans: []const Span,
    clusters: []Glyphs,
    last: *const Glyphs,
) void {
    for (clusters) |*cluster| {
        const style = &spans[cluster.span].around.scope.style.font;
        const scalar = self.scalars.items[cluster.first];
        const letter = Builder.resolve(style.letter_spacing, .@"letter-spacing", self.state.view);
        if (letter != 0 and !isCursive(unicode.script(scalar))) {
            // The one after the last letter would only move the anchor.
            if (cluster != last) cluster.advance += letter;
            if (!(cluster.advance > 0)) {
                // As in Chrome, nothing shows then.
                cluster.advance = 0;
                cluster.width = 0;
                cluster.glyphs = &.{};
            }
        }
        const word = Builder.resolve(style.word_spacing, .@"word-spacing", self.state.view);
        if (isWordSeparator(scalar)) cluster.advance += word;
    }
}

/// Scripts whose letters lose their meaning or their line when they are apart.
fn isCursive(own: unicode.Script) bool {
    return switch (own) {
        .Arabic, .Syriac, .Nko, .Manichaean, .Psalter_Pahlavi, .Mandaic, .Mongolian => true,
        .Phags_Pa, .Devanagari, .Bengali, .Gurmukhi, .Modi, .Sharada, .Syloti_Nagri => true,
        .Tirhuta, .Ogham => true,
        else => false,
    };
}

fn isWordSeparator(scalar: u21) bool {
    return switch (scalar) {
        ' ', 0xa0, 0x1361, 0x10100, 0x10101, 0x1039f, 0x1091f => true,
        else => false,
    };
}

/// Apply textLength. It replaces other spacing.
fn fitLengths(
    self: *const TextBuilder,
    chunk: *const Chunk,
    spans: []const Span,
    clusters: []Glyphs,
) void {
    var next: usize = 0;
    while (next < clusters.len) {
        const start = next;
        while (next < clusters.len and clusters[next].span == clusters[start].span) next += 1;
        const own = clusters[start..next];
        const scope = spans[own[0].span].around.scope;
        const length = scope.style.length(scope.element.get(.textLength) orelse continue) orelse
            continue;
        const target = Builder.resolve(length, .textLength, self.state.view);
        if (!(target >= 0)) continue;
        var width: f64 = 0;
        for (own) |*cluster| width += cluster.width;
        const adjust = scope.element.get(.lengthAdjust) orelse
            if (scope.up) |up| up.element.get(.lengthAdjust) orelse "" else "";
        if (mem.eql(u8, adjust, "spacingAndGlyphs")) {
            const factor = target / width;
            if (!(factor >= 0.001) or !math.isFinite(factor)) continue;
            for (own) |*cluster| {
                cluster.transform.a = factor;
                if (chunk.rail == null) continue;
                cluster.width *= factor;
                cluster.advance *= factor;
            }
        } else {
            const count: f64 = @floatFromInt(own.len);
            const gap = if (own.len > 1) (target - width) / (count - 1) else 0;
            for (own) |*cluster| {
                cluster.advance = cluster.width + gap;
                cluster.gap = gap;
            }
        }
    }
}

/// How far the anchor moves text of a width.
fn anchored(anchor: FontStyle.Anchor, width: f64) f64 {
    return switch (anchor) {
        .start => 0,
        .middle => -width / 2,
        .end => -width,
    };
}

/// Put clusters on a line that starts at the origin. The shifts are in the
/// order of the clusters. Returns where the text after them starts.
fn arrange(
    self: *const TextBuilder,
    chunk: *const Chunk,
    clusters: []Glyphs,
    visual: []const *Glyphs,
    shifts: []const [2]f64,
) [2]f64 {
    var left = math.inf(f64);
    var right = -math.inf(f64);
    var advance: f64 = 0;
    for (visual) |cluster| {
        const from = advance + shifts[cluster - clusters.ptr][0];
        const to = from + cluster.advance - cluster.gap;
        left = @min(left, from, to);
        right = @max(right, from, to);
        advance += cluster.advance;
    }
    var x = shifts[0][0] - left + anchored(chunk.anchor, right - left);
    var previous = shifts[visual[0] - clusters.ptr];
    for (visual) |cluster| {
        const shift = shifts[cluster - clusters.ptr];
        const angle = self.places[cluster.first].rotate;
        cluster.is_apart = angle != 0 or !mem.eql(f64, &shift, &previous);
        previous = shift;
        // As in resvg, lengthAdjust stretches the line with what is on it.
        cluster.transform = cluster.transform
            .multiply(.{ .e = x + shift[0], .f = shift[1] })
            .multiply(turn(math.degreesToRadians(angle)));
        x += cluster.advance;
    }
    const last = shifts[shifts.len - 1];
    return .{ x + last[0], last[1] };
}

/// Put clusters on a path, each with its middle on it. Those beyond it do not show.
fn follow(
    self: *const TextBuilder,
    chunk: *const Chunk,
    rail: *const Rail,
    clusters: []Glyphs,
    visual: []const *Glyphs,
    shifts: []const [2]f64,
    raised: []const f64,
) [2]f64 {
    var length: f64 = 0;
    for (clusters) |*cluster| length += cluster.advance;
    const from = if (self.is_vertical) chunk.y else chunk.x;
    var distance = (from orelse 0) + rail.start + anchored(chunk.anchor, length);
    var end: [2]f64 = .{ 0, 0 };
    const tolerance = 0.5 / @max(1, @sqrt(self.scale));
    for (visual) |cluster| {
        defer distance += cluster.advance;
        const shift = shifts[cluster - clusters.ptr];
        const half = cluster.width / 2;
        cluster.is_apart = true;
        const place = rail.track.at(distance + shift[0] + half, tolerance) orelse {
            cluster.visible = false;
            continue;
        };
        const angle = math.degreesToRadians(self.places[cluster.first].rotate);
        cluster.transform = (Transform{ .e = place.x, .f = place.y })
            .multiply(turn(place.angle))
            .multiply(.{ .e = -half, .f = shift[1] + raised[cluster.span] })
            .multiply(turn(angle))
            .multiply(cluster.transform);
        end = .{ place.x + cluster.advance, place.y };
    }
    return end;
}

/// Clockwise, as y points down.
fn turn(angle: f64) Transform {
    if (angle == 0) return .{};
    return .{ .a = @cos(angle), .b = @sin(angle), .c = -@sin(angle), .d = @cos(angle) };
}

/// How far down the baseline properties move a span. The numbers for the
/// baselines are Chrome's, as in resvg.
fn baseline(self: *const TextBuilder, scope: *const Scope, typeface: *const Typeface) f64 {
    const metrics = &typeface.metrics;
    const size = scope.style.font_size;
    const em = size / typeface.em;
    var result: f64 = 0;
    var it = scope;
    // The shifts of the elements in the text add up.
    while (it.element.tag != .text) : (it = it.up.?) {
        const text = it.get(.@"baseline-shift") orelse continue;
        if (value.length(text)) |length| {
            const own = Builder.absolute(length, it.style.font_size);
            result -= if (own.unit == .percent)
                own.number / 100 * it.style.font_size
            else
                own.number;
        } else if (mem.eql(u8, text, "sub")) {
            result -= metrics.subscript * em;
        } else if (mem.eql(u8, text, "super")) {
            result -= metrics.superscript * em;
        }
    }
    // As in resvg, a vertical line has one baseline, in the middle.
    if (self.is_vertical) return result;
    const alignment = scope.get(.@"alignment-baseline") orelse
        if (scope.up) |up| up.get(.@"alignment-baseline") orelse "" else "";
    const own: FontStyle.Baseline = if (alignment.len == 0 or
        mem.eql(u8, alignment, "auto") or mem.eql(u8, alignment, "baseline"))
        scope.style.font.baseline
    else
        .parse(alignment);
    return result + em * switch (own) {
        .auto => 0,
        .ascent => metrics.ascent,
        .middle => metrics.x_height / 2,
        .central => (metrics.ascent + metrics.descent) / 2,
        .descent => metrics.descent,
        .hanging => metrics.ascent * 0.8,
        .mathematical => metrics.ascent * 0.5,
    };
}

// Lines and outlines.

/// A part of a span without a break, as long as its glyphs.
const Stretch = struct {
    span: u32,
    width: f64,
    transform: Transform,

    fn before(_: void, a: Stretch, b: Stretch) bool {
        return a.span < b.span;
    }
};

fn linesOf(self: *TextBuilder, spans: []const Span, visual: []const *Glyphs) Error![]Stretch {
    for (spans) |*span| {
        if (!mem.allEqual(?*const Scope, &span.around.lines, null)) break;
    } else return &.{};
    var result: std.ArrayList(Stretch) = .empty;
    for (visual, 0..) |cluster, i| {
        if (!cluster.visible) continue;
        if (i != 0 and visual[i - 1].visible and visual[i - 1].span == cluster.span and
            !cluster.is_apart)
        {
            result.items[result.items.len - 1].width += cluster.advance;
        } else try result.append(self.builder.scratch, .{
            .span = cluster.span,
            .width = cluster.advance,
            .transform = cluster.transform,
        });
    }
    mem.sort(Stretch, result.items, {}, Stretch.before);
    return result.items;
}

fn draw(
    self: *TextBuilder,
    span: *const Span,
    kind: Line,
    lines: []const Stretch,
    typeface: *const Typeface,
    em: f64,
    to: Transform,
) Error!void {
    const scope = span.around.lines[@backingInt(kind)] orelse return;
    const metrics = &typeface.metrics;
    const middle = -em * if (self.is_vertical) switch (kind) {
        .underline => (metrics.descent - metrics.ascent) / 2,
        .overline => (metrics.ascent - metrics.descent) / 2,
        .@"line-through" => 0,
    } else switch (kind) {
        .underline => metrics.underline,
        .overline => metrics.ascent,
        .@"line-through" => metrics.strikeout,
    };
    const half = em * metrics.thickness / 2;
    const commands = &self.builder.commands;
    commands.clearRetainingCapacity();
    for (lines) |own| {
        if (!(own.width > 0)) continue;
        const t = to.multiply(own.transform);
        const corners = [_][2]f64{
            .{ 0, middle - half },         .{ own.width, middle - half },
            .{ own.width, middle + half }, .{ 0, middle + half },
        };
        for (corners, 0..) |corner, i| {
            const p = map(t, corner[0], corner[1]);
            const command: raster.Command = if (i == 0) .{ .move = p } else .{ .line = p };
            try commands.append(self.builder.scratch, command);
        }
        try commands.append(self.builder.scratch, .close);
    }
    try self.keep(scope, span.around.scope.style.visible);
    if (commands.items.len != 0) if (outline.box(commands.items, .hull)) |box| self.join(box);
}

fn outlines(
    self: *TextBuilder,
    span: *const Span,
    clusters: []const Glyphs,
    to: Transform,
) Error!void {
    const builder = self.builder;
    const scope = span.around.scope;
    const commands = &builder.commands;
    commands.clearRetainingCapacity();
    for (clusters) |*cluster| {
        if (!cluster.visible) continue;
        const own = to.multiply(cluster.transform).multiply(cluster.upright)
            .multiply(.{ .a = cluster.scale, .d = -cluster.scale });
        for (cluster.glyphs) |glyph| {
            const shapes = switch (try cluster.typeface.glyph(builder, glyph.id)) {
                .outline => |own_shapes| own_shapes,
                .colored => |colored| {
                    // Later letters go over it.
                    try self.keep(scope, scope.style.visible);
                    commands.clearRetainingCapacity();
                    try self.drawings.append(builder.scratch, .{
                        .scope = scope,
                        .visible = scope.style.visible,
                        .content = .{ .glyph = .{
                            .own = colored,
                            .transform = own.multiply(.{ .e = glyph.x, .f = glyph.y })
                                .multiply(.{ .d = -1 }).multiply(colored.transform),
                        } },
                    });
                    continue;
                },
                .unknown => {
                    if (!unicode.isWhiteSpace(self.scalars.items[cluster.first]))
                        builder.unsupported.insert(.text);
                    continue;
                },
            };
            const before = commands.items.len;
            // Letters repeat what is once in the font, so this is what fills the memory.
            try builder.count((before + shapes.len) / 16 - before / 16);
            const t = own.multiply(.{ .e = glyph.x, .f = glyph.y });
            try commands.ensureUnusedCapacity(builder.scratch, shapes.len);
            for (shapes) |command| commands.appendAssumeCapacity(switch (command) {
                .move => |p| .{ .move = map(t, p.x, p.y) },
                .line => |p| .{ .line = map(t, p.x, p.y) },
                .quad => |q| .{ .quad = .{
                    .control = map(t, q.control.x, q.control.y),
                    .to = map(t, q.to.x, q.to.y),
                } },
                .cubic => |c| .{ .cubic = .{
                    .control1 = map(t, c.control1.x, c.control1.y),
                    .control2 = map(t, c.control2.x, c.control2.y),
                    .to = map(t, c.to.x, c.to.y),
                } },
                .close => .close,
            });
        }
    }
    try self.keep(scope, scope.style.visible);
}

fn map(t: Transform, x: f64, y: f64) raster.Point {
    return .{
        .x = @floatCast(t.a * x + t.c * y + t.e),
        .y = @floatCast(t.b * x + t.d * y + t.f),
    };
}

/// Paint the commands at hand later.
fn keep(self: *TextBuilder, scope: *const Scope, visible: bool) Error!void {
    const commands = self.builder.commands.items;
    if (commands.len == 0) return;
    try self.drawings.append(self.builder.scratch, .{
        .scope = scope,
        .visible = visible,
        .content = .{ .outlines = try self.builder.arena.dupe(raster.Command, commands) },
    });
}

fn paint(self: *TextBuilder, frame: *Frame) Error!void {
    const box = self.box orelse return;
    // Whatever refers to the box of the text gets the one from the metrics.
    var own = Builder.within(frame, .{});
    own.group.object_box = @as(?Box, box);
    const smooth = self.ranges.items[0].scope.style.font.smooth;
    for (self.drawings.items) |*drawing| {
        const scope = drawing.scope;
        const commands = switch (drawing.content) {
            .outlines => |commands| commands,
            .glyph => |glyph| {
                // A clip path has only shapes.
                if (self.state.clipping or !drawing.visible) continue;
                try self.builder.count(glyph.own.nodes);
                try self.builder.reenter(glyph.own.picture.depth);
                try glyph.own.picture.addPlain(self.builder, &own.group, glyph.transform);
                continue;
            },
        };
        // Glyphs beyond all numbers draw nothing.
        const hull = outline.box(commands, .hull) orelse continue;
        if (self.state.clipping and !drawing.visible) continue;
        const node = try self.builder.pathNode(commands, hull);
        const p = &node.content.path;
        own.group.append(node);
        p.smooth = smooth;
        p.stroke_first = scope.style.stroke_first;
        if (self.state.clipping) {
            p.fill = .{ .paint = .{ .color = Builder.black } };
            continue;
        }
        if (!drawing.visible) continue;
        const mark: Builder.Mark = .{ .path = p, .transform = own.transform, .box = box };
        try self.builder.dress(scope, self.state, mark, mark);
        if (p.fill) |*fill| fill.rule = .nonzero;
    }
    try self.builder.wrap(&own, frame);
}
