//! Glyphs with colors of their own, as pictures: the tables COLR, SVG, sbix and
//! CBDT, the first that has the glyph. COLR becomes an SVG document as in resvg,
//! so what SVG cannot say, such as a sweep gradient, is missing.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const font = @import("font");
const colr = font.colr;

const Builder = @import("Builder.zig");
const Error = Builder.Error;
const Image = @import("Image.zig");
const Layer = @import("Layer.zig");
const Picture = @import("Picture.zig");
const Transform = @import("Transform.zig");
const Typeface = @import("Typefaces.zig").Typeface;

const ColorGlyph = @This();

picture: Picture,
/// To units of the font, from the baseline with y down.
transform: Transform,
/// What drawing it once more counts as.
nodes: usize,

/// The tables of a font, as far as it has them.
pub const Tables = struct {
    colr: ?colr.Table,
    svg: []const u8,
    sbix: ?font.sbix.Strikes,
    cbdt: ?font.color.Strike,

    /// The font must have opened. Its coordinates are from -1 to 1 in 2.14 bits.
    pub fn init(bytes: []const u8, index: u16, face: *const font.Face, axes: []const i16) Tables {
        const layers = colr.Table.open(bytes, index, face.glyph_count, axes);
        return .{
            .colr = layers catch null,
            .svg = face.table("SVG ") catch "",
            .sbix = font.sbix.Strikes.init(bytes, index) catch null,
            .cbdt = font.color.Strike.init(bytes, index) catch null,
        };
    }

    pub fn isEmpty(self: *const Tables) bool {
        return self.colr == null and self.svg.len == 0 and self.sbix == null and self.cbdt == null;
    }
};

/// Null if the glyph has no colors, or none that we can read.
pub fn load(builder: *Builder, typeface: *Typeface, id: u16) Error!?ColorGlyph {
    const before = builder.nodes;
    const tables = &typeface.colors;
    const picture, const transform = found: {
        if (tables.colr) |*table| {
            if (try fromLayers(builder, typeface, table, id)) |own|
                break :found .{ own, Transform{ .d = -1 } };
        }
        if (try fromSvg(builder, tables.svg, id)) |own| break :found .{ own, Transform{} };
        const bitmap = try fromStrikes(builder, typeface, id) orelse return null;
        break :found bitmap;
    };
    return .{ .picture = picture, .transform = transform, .nodes = builder.nodes - before };
}

fn fromStrikes(
    builder: *Builder,
    typeface: *const Typeface,
    id: u16,
) Error!?struct { Picture, Transform } {
    const tables = &typeface.colors;
    if (tables.sbix == null and tables.cbdt == null) return null;
    const room = &builder.typefaces.room;
    if (room.* == null) room.* = try builder.scratch.create(@TypeOf(room.*.?.*));
    const pixels = &room.*.?.pixels;
    const ppem, const bitmap = found: {
        if (tables.sbix) |*strikes| if (strikes.pick(id, math.maxInt(u16))) |picked| {
            if (strikes.render(picked, &room.*.?.rows, pixels)) |bitmap|
                break :found .{ picked.ppem, bitmap }
            else |_| {}
        } else |_| {};
        const strike = tables.cbdt orelse return null;
        const bitmap = strike.render(id, &room.*.?.rows, pixels) catch return null;
        break :found .{ strike.ppem, bitmap };
    };
    const area = @as(usize, bitmap.width) * bitmap.height;
    const left = &builder.options.limits.pixels;
    if (area > left.*) return error.LimitExceeded;
    left.* -= area;
    const copy = try builder.arena.alloc(Layer.Pixel, area);
    @memcpy(mem.sliceAsBytes(copy), bitmap.pixels);
    const source = try builder.arena.create(Image.Source);
    source.* = .{
        .width = @intCast(bitmap.width),
        .height = @intCast(bitmap.height),
        .content = .{ .pixels = copy },
    };
    const scale = typeface.em / @as(f64, @floatFromInt(ppem));
    return .{ .{
        .width = @floatFromInt(bitmap.width),
        .height = @floatFromInt(bitmap.height),
        .depth = 0,
        .content = .{ .image = source },
    }, .{
        .a = scale,
        .d = scale,
        .e = scale * @as(f64, @floatFromInt(bitmap.left)),
        .f = -scale * @as(f64, @floatFromInt(bitmap.top)),
    } };
}

fn fromSvg(builder: *Builder, table: []const u8, id: u16) Error!?Picture {
    if (table.len < 6) return null;
    const list = from(table, mem.readInt(u32, table[2..6], .big)) orelse return null;
    if (list.len < 2) return null;
    const count: usize = mem.readInt(u16, list[0..2], .big);
    const records = mem.bytesAsSlice([12]u8, list[2..][0 .. @min(count, (list.len - 2) / 12) * 12]);
    const found = std.sort.binarySearch([12]u8, records, id, struct {
        fn order(glyph: u16, record: [12]u8) math.Order {
            if (glyph < mem.readInt(u16, record[0..2], .big)) return .lt;
            return if (glyph > mem.readInt(u16, record[2..4], .big)) .gt else .eq;
        }
    }.order) orelse return null;
    const record = &records[found];
    const rest = from(list, mem.readInt(u32, record[4..8], .big)) orelse return null;
    const len = mem.readInt(u32, record[8..12], .big);
    if (len > rest.len) return null;
    // A document for several glyphs has one element for each. Else all of it counts, as in resvg.
    const is_alone = mem.eql(u8, record[0..2], record[2..4]);
    const name = if (is_alone) null else try builder.scratch.print("glyph{d}", .{id});
    return Picture.document(builder, rest[0..len], .{ .only = name, .fonts = false });
}

fn from(bytes: []const u8, offset: usize) ?[]const u8 {
    return if (offset <= bytes.len) bytes[offset..] else null;
}

fn fromLayers(
    builder: *Builder,
    typeface: *Typeface,
    table: *const colr.Table,
    id: u16,
) Error!?Picture {
    const root = table.root(id) catch return null;
    if (root == .outline) return null;
    var used = false;
    var writer: Writer = .{
        .builder = builder,
        .typeface = typeface,
        .table = table,
        // The color of the text would be better, but resvg takes black.
        .foreground = .{ .color = .{ 0, 0, 0, 1 }, .used = &used },
        .stops = try builder.scratch.alloc(colr.Stop, 256),
    };
    try writer.print("<svg xmlns='http://www.w3.org/2000/svg'>", .{});
    writer.write(root, .identity, 0) catch |err| switch (err) {
        error.OutOfMemory, error.LimitExceeded => |e| return e,
        else => return null,
    };
    try writer.print("</svg>", .{});
    return Picture.document(builder, writer.out.items, .{ .fonts = false });
}

const Writer = struct {
    builder: *Builder,
    typeface: *Typeface,
    table: *const colr.Table,
    foreground: colr.Foreground,
    stops: []colr.Stop,
    out: std.ArrayList(u8) = .empty,
    /// For names of gradients and clip paths.
    count: usize = 0,
    clips: usize = 0,

    const depth_max = 32;

    fn print(self: *Writer, comptime format: []const u8, args: anytype) Allocator.Error!void {
        try self.out.print(self.builder.scratch, format, args);
    }

    fn write(self: *Writer, node: colr.Node, to: colr.Affine, depth: usize) !void {
        // References can form a circle.
        if (depth == depth_max) return error.TooDeep;
        try self.builder.count(1);
        switch (node) {
            .outline => |id| try self.fill(id, to, .{ .solid = self.foreground.color }, to),
            .records => |records| for (records.next..records.end) |index| {
                const layer = try self.table.layer(index, self.foreground);
                try self.fill(layer.glyph, to, .{ .solid = layer.color }, to);
            },
            .layers => |layers| for (layers.next..layers.end) |index|
                try self.child(try self.table.listed(@intCast(index)), to, depth),
            .solid, .linear, .radial, .sweep => {
                // Without a clip path it has no end. resvg leaves it out too.
                if (self.clips == 0) return;
                try self.print("<path d='M-99999-99999h199998v199998h-199998z'", .{});
                try self.brush(node, to);
            },
            .glyph => |glyph| {
                var paint = try self.read(glyph.child);
                var inner = to;
                for (0..depth_max) |_| {
                    if (paint != .transform) break;
                    inner = inner.compose(paint.transform.matrix);
                    paint = try self.read(paint.transform.child);
                }
                switch (paint) {
                    .solid, .linear, .radial, .sweep => try self.fill(glyph.id, to, paint, inner),
                    else => {
                        try self.openClip();
                        try self.outline(glyph.id, to);
                        try self.closeClip();
                        try self.child(glyph.child, to, depth);
                        try self.leaveClip();
                    },
                }
            },
            .reference => |glyph| {
                const box = try self.table.clip(glyph.id);
                if (box) |own| {
                    try self.openClip();
                    try self.print("<path d='M{d} {d}H{d}V{d}H{d}z'", .{
                        own.min[0], own.min[1], own.max[0], own.max[1], own.min[0],
                    });
                    try self.matrix("transform", to);
                    try self.print("/>", .{});
                    try self.closeClip();
                }
                try self.child(glyph.child, to, depth);
                if (box != null) try self.leaveClip();
            },
            .transform => |transform| try self.child(
                transform.child,
                to.compose(transform.matrix),
                depth,
            ),
            .composite => |both| {
                try self.print("<g style='isolation:isolate'>", .{});
                try self.child(both.backdrop, to, depth);
                try self.print("<g style='mix-blend-mode:{s}'>", .{blending(both.mode)});
                try self.child(both.source, to, depth);
                try self.print("</g></g>", .{});
            },
        }
    }

    fn read(self: *Writer, at: usize) !colr.Node {
        return self.table.node(at, self.foreground, self.stops);
    }

    fn child(self: *Writer, at: usize, to: colr.Affine, depth: usize) anyerror!void {
        return self.write(try self.read(at), to, depth + 1);
    }

    fn openClip(self: *Writer) !void {
        self.count += 1;
        try self.print("<clipPath id='{d}'>", .{self.count});
    }

    fn closeClip(self: *Writer) !void {
        try self.print("</clipPath><g clip-path='url(#{d})'>", .{self.count});
        self.clips += 1;
    }

    fn leaveClip(self: *Writer) !void {
        try self.print("</g>", .{});
        self.clips -= 1;
    }

    fn outline(self: *Writer, id: u16, to: colr.Affine) !void {
        try self.shape(id, to);
        try self.print("/>", .{});
    }

    fn fill(self: *Writer, id: u16, to: colr.Affine, paint: colr.Node, inner: colr.Affine) !void {
        try self.shape(id, to);
        // Gradients are in the units of the path, which may lie differently.
        const back = to.inverse() orelse colr.Affine.identity;
        try self.brush(paint, back.compose(inner));
    }

    /// Start an element with the outline of a glyph.
    fn shape(self: *Writer, id: u16, to: colr.Affine) !void {
        const builder = self.builder;
        const commands = try self.typeface.outline(
            builder.typefaces.gpa,
            builder.scratch,
            id,
        ) orelse &.{};
        try builder.count(commands.len / 16);
        try self.print("<path d='", .{});
        for (commands) |command| switch (command) {
            .move => |p| try self.print("M{d} {d}", .{ p.x, p.y }),
            .line => |p| try self.print("L{d} {d}", .{ p.x, p.y }),
            .quad => |q| try self.print("Q{d} {d} {d} {d}", .{
                q.control.x, q.control.y, q.to.x, q.to.y,
            }),
            .cubic => |c| try self.print("C{d} {d} {d} {d} {d} {d}", .{
                c.control1.x, c.control1.y, c.control2.x, c.control2.y, c.to.x, c.to.y,
            }),
            .close => try self.print("z", .{}),
        };
        try self.print("'", .{});
        try self.matrix("transform", to);
    }

    fn matrix(self: *Writer, name: []const u8, m: colr.Affine) !void {
        try self.print(" {s}='matrix({d} {d} {d} {d} {d} {d})'", .{
            name, m.xx, m.yx, m.xy, m.yy, m.dx, m.dy,
        });
    }

    /// End an element with its paint, and write a gradient after it.
    fn brush(self: *Writer, paint: colr.Node, to: colr.Affine) !void {
        const line = switch (paint) {
            .solid => |color| {
                try self.print(" fill='{s}' fill-opacity='{d}'/>", .{ hex(color), color[3] });
                return;
            },
            .linear => |own| own.line,
            .radial => |own| own.line,
            // SVG has none, and resvg leaves them out too.
            else => return self.print(" fill='none'/>", .{}),
        };
        self.count += 1;
        try self.print(" fill='url(#{d})'/>", .{self.count});
        const stops = line.stops;
        mem.sort(colr.Stop, stops, {}, earlier);
        // SVG has stops from 0 to 1 only, so move the ends of the gradient to the first and last.
        var first: f64 = 0;
        var last: f64 = 1;
        if (stops.len != 0 and stops[0].offset < stops[stops.len - 1].offset) {
            first = stops[0].offset;
            last = stops[stops.len - 1].offset;
        }
        const tag = switch (paint) {
            .linear => |own| tag: {
                const end = across(own.p0, own.p1, own.p2);
                const a = mix(own.p0, end, first);
                const b = mix(own.p0, end, last);
                try self.print("<linearGradient x1='{d}' y1='{d}' x2='{d}' y2='{d}'", .{
                    a[0], a[1], b[0], b[1],
                });
                break :tag "linearGradient";
            },
            .radial => |own| tag: {
                const a = mix(own.c0, own.c1, first);
                const b = mix(own.c0, own.c1, last);
                try self.print("<radialGradient fx='{d}' fy='{d}' fr='{d}'" ++
                    " cx='{d}' cy='{d}' r='{d}'", .{
                    a[0], a[1], @max(0, own.r0 + (own.r1 - own.r0) * first),
                    b[0], b[1], @max(0, own.r0 + (own.r1 - own.r0) * last),
                });
                break :tag "radialGradient";
            },
            else => unreachable,
        };
        try self.print(" id='{d}' gradientUnits='userSpaceOnUse' spreadMethod='{t}'", .{
            self.count, line.extend,
        });
        try self.matrix("gradientTransform", to);
        try self.print(">", .{});
        for (stops) |stop| try self.print(
            "<stop offset='{d}' stop-color='{s}' stop-opacity='{d}'/>",
            .{ (stop.offset - first) / (last - first), hex(stop.color), stop.color[3] },
        );
        try self.print("</{s}>", .{tag});
    }
};

fn earlier(_: void, a: colr.Stop, b: colr.Stop) bool {
    return a.offset < b.offset;
}

fn mix(a: colr.Point, b: colr.Point, part: f64) colr.Point {
    return a + (b - a) * @as(colr.Point, @splat(part));
}

/// The colors of a linear gradient lie along the line from the first to the
/// third point. SVG wants them across, so go from the first one to that line
/// through the second.
fn across(p0: colr.Point, p1: colr.Point, p2: colr.Point) colr.Point {
    const along = p2 - p0;
    const len = @reduce(.Add, along * along);
    if (len == 0) return p1;
    const part = @reduce(.Add, (p1 - p0) * along) / len;
    return p1 - along * @as(colr.Point, @splat(part));
}

fn hex(color: colr.Color) [7]u8 {
    var result: [7]u8 = undefined;
    const n: @Vector(4, u8) = @intFromFloat(@round(color * @as(colr.Color, @splat(255))));
    return (mem.print(&result, "#{x:0>2}{x:0>2}{x:0>2}", .{ n[2], n[1], n[0] }) catch
        unreachable)[0..7].*;
}

/// SVG has no word for the first modes, and resvg blends normally instead.
fn blending(mode: colr.Mode) []const u8 {
    return switch (mode) {
        .screen => "screen",
        .overlay => "overlay",
        .darken => "darken",
        .lighten => "lighten",
        .color_dodge => "color-dodge",
        .color_burn => "color-burn",
        .hard_light => "hard-light",
        .soft_light => "soft-light",
        .difference => "difference",
        .exclusion => "exclusion",
        .multiply => "multiply",
        .hue => "hue",
        .saturation => "saturation",
        .color => "color",
        .luminosity => "luminosity",
        else => "normal",
    };
}
