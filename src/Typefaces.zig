//! The fonts of a document, opened once for each place on their axes. Sizes
//! here are in units of the font. Nothing in it needs the build option `text`
//! until something asks for a face.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const font = @import("font");
const features = @import("options");
const raster = @import("raster");

const Builder = @import("Builder.zig");
const Error = Builder.Error;
const Fonts = @import("Fonts.zig");
const Face = Fonts.Face;
const FontStyle = @import("FontStyle.zig");

const Typefaces = @This();

/// The shaper frees memory in any order, so this must not be an arena.
gpa: Allocator,
opened: std.ArrayList(*Typeface) = .empty,
sources: std.ArrayList(*Source) = .empty,
choices: std.HashMapUnmanaged(Key, *const Choice, Key.Context, 80) = .empty,

pub fn deinit(self: *Typefaces) void {
    if (features.text) for (self.opened.items) |typeface| {
        typeface.shaper.deinit(self.gpa);
        typeface.points.deinit(self.gpa);
        typeface.shaped.deinit(self.gpa);
    };
    self.* = undefined;
}

/// What the caller chose for a request.
pub const Choice = struct { request: Fonts.Request, face: ?Face };

/// A request with the families as written, which are quicker to compare.
const Key = struct {
    families: []const u8,
    weight: u16,
    stretch: Fonts.Stretch,
    slant: Fonts.Slant,

    const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHashStrat(&hasher, key, .Deep);
            return hasher.final();
        }

        pub fn eql(_: Context, a: Key, b: Key) bool {
            return a.weight == b.weight and a.stretch == b.stretch and a.slant == b.slant and
                mem.eql(u8, a.families, b.families);
        }
    };
};

/// Ask the caller for a font, once per request.
pub fn choose(
    self: *Typefaces,
    arena: Allocator,
    fonts: Fonts,
    style: *const FontStyle,
) !*const Choice {
    const key: Key = .{
        .families = style.families,
        .weight = @intFromFloat(@round(style.weight)),
        .stretch = style.stretch,
        .slant = style.slant,
    };
    if (self.choices.get(key)) |known| return known;
    const choice = try arena.create(Choice);
    choice.request = .{
        .families = try FontStyle.parseFamilies(arena, key.families),
        .weight = key.weight,
        .stretch = key.stretch,
        .slant = key.slant,
    };
    choice.face = try fonts.select(fonts.context, arena, &choice.request);
    try self.choices.put(arena, key, choice);
    return choice;
}

/// Axes in units of the font. Those that it lacks have no effect.
pub const Axis = font.Shaper.Axis;

/// A face and what the document asked of its axes so far.
const Source = struct {
    face: Face,
    /// Null if the package cannot read the font.
    plain: ?*Typeface,
    /// By where they stand on the axes.
    varied: std.StringHashMapUnmanaged(?*Typeface) = .empty,
};

/// Null if the font package cannot read the font. The arena must outlive this.
pub fn open(self: *Typefaces, builder: *Builder, face: Face, axes: []const Axis) Error!?*Typeface {
    const arena = builder.scratch;
    const source = for (self.sources.items) |source| {
        if (source.face.eql(face)) break source;
    } else new: {
        const source = try arena.create(Source);
        source.* = .{ .face = face, .plain = try self.load(builder, face, &.{}) };
        try self.sources.append(arena, source);
        break :new source;
    };
    const plain = source.plain orelse return null;
    const place = font.variation.resolve(&plain.shaper.face, 0, axes) catch return null;
    if (!place.non_default) return plain;
    const key = mem.sliceAsBytes(place.design[0..place.count]);
    if (source.varied.get(key)) |known| return known;
    const varied = try self.load(builder, face, axes);
    try source.varied.put(arena, try arena.dupe(u8, key), varied);
    return varied;
}

fn load(self: *Typefaces, builder: *Builder, face: Face, axes: []const Axis) Error!?*Typeface {
    // It checks every glyph, and with opsz each size of the text is a font of its own.
    try builder.count(64);
    const arena = builder.scratch;
    try self.opened.ensureUnusedCapacity(arena, 1);
    var shaper = font.Shaper.initWithAxes(face.bytes, face.index, axes) catch return null;
    const typeface = arena.create(Typeface) catch |err| {
        shaper.deinit(self.gpa);
        return err;
    };
    const em = shaper.face.units_per_em;
    const colr = font.colr.Table.open(face.bytes, face.index, shaper.face.glyph_count, &.{});
    const metrics = shaper.unitMetrics() catch return null;
    typeface.* = .{
        .face = face,
        .shaper = shaper,
        // A font can have pictures instead.
        .outlines = font.Outlines.init(face.bytes, face.index, axes) catch null,
        .em = @floatFromInt(em),
        .metrics = .init(&metrics, @floatFromInt(em)),
        .pictures = .{
            .colr = colr catch null,
            .svg = shaper.face.table("SVG ") catch "",
            .sbix = font.sbix.Strikes.init(face.bytes, face.index) catch null,
        },
    };
    self.opened.appendAssumeCapacity(typeface);
    return typeface;
}

pub const Drawing = union(enum) {
    /// In units of the font with y up.
    outline: []const raster.Command,
    /// It has colors of its own. We cannot draw these yet.
    picture,
};

/// The tables with colors, as far as a font has them.
const Pictures = struct {
    colr: ?font.colr.Table,
    svg: []const u8,
    sbix: ?font.sbix.Strikes,

    fn has(self: *const Pictures, id: u16) bool {
        if (self.colr) |*table| if (table.root(id)) |root| {
            if (root != .outline) return true;
        } else |_| {};
        if (self.sbix) |*strikes| if (strikes.pick(id, 0xffff)) |_| return true else |_| {};
        return self.hasSvg(id);
    }

    fn hasSvg(self: *const Pictures, id: u16) bool {
        if (self.svg.len < 6) return false;
        const start = mem.readInt(u32, self.svg[2..6], .big);
        if (start > self.svg.len - 2) return false;
        const count: usize = mem.readInt(u16, self.svg[start..][0..2], .big);
        const all = self.svg[start + 2 ..];
        const records = mem.bytesAsSlice([12]u8, all[0 .. @min(count, all.len / 12) * 12]);
        return std.sort.binarySearch([12]u8, records, id, struct {
            fn order(glyph: u16, record: [12]u8) std.math.Order {
                if (glyph < mem.readInt(u16, record[0..2], .big)) return .lt;
                return if (glyph > mem.readInt(u16, record[2..4], .big)) .gt else .eq;
            }
        }.order) != null;
    }
};

pub const Typeface = struct {
    face: Face,
    shaper: font.Shaper,
    outlines: ?font.Outlines,
    /// Units per em.
    em: f64,
    metrics: Metrics,
    pictures: Pictures,
    glyphs: std.AutoHashMapUnmanaged(u16, Drawing) = .empty,
    points: std.ArrayList(font.Point) = .empty,
    /// Room for what the shaper returns.
    shaped: std.ArrayList(font.Shaper.Glyph) = .empty,

    pub fn glyph(self: *Typeface, gpa: Allocator, arena: Allocator, id: u16) !Drawing {
        if (self.glyphs.get(id)) |known| return known;
        const found: Drawing = if (self.pictures.has(id))
            .picture
        else
            .{ .outline = try self.outline(gpa, arena, id) orelse
                if (self.outlines == null) return .picture else &.{} };
        try self.glyphs.put(arena, id, found);
        return found;
    }

    fn outline(
        self: *Typeface,
        gpa: Allocator,
        arena: Allocator,
        id: u16,
    ) !?[]const raster.Command {
        const outlines = self.outlines orelse return null;
        const found = outlines.load(gpa, id, &self.points) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // As in resvg, a broken glyph is empty.
            else => return null,
        };
        var commands: std.ArrayList(raster.Command) = .empty;
        var segments = found.segments();
        while (segments.next()) |segment| try commands.append(arena, switch (segment) {
            .move => |p| .{ .move = at(p) },
            .line => |p| .{ .line = at(p) },
            .quad => |q| .{ .quad = .{ .control = at(q.control), .to = at(q.to) } },
            .cubic => |c| .{ .cubic = .{
                .control1 = at(c.control1),
                .control2 = at(c.control2),
                .to = at(c.to),
            } },
            .close => .close,
        });
        return commands.items;
    }

    fn at(p: font.Outlines.Vec) raster.Point {
        return .{ .x = p[0], .y = p[1] };
    }
};

/// Heights above the baseline.
pub const Metrics = struct {
    ascent: f64,
    descent: f64,
    x_height: f64,
    underline: f64,
    /// Of every line.
    thickness: f64,
    strikeout: f64,
    subscript: f64,
    superscript: f64,

    fn init(from: *const font.Shaper.UnitMetrics, em: f64) Metrics {
        const line = from.line;
        const x_height = positive(from.x_height) orelse
            // As in Firefox.
            @round((line.ascender - line.descender) * 0.45);
        return .{
            .ascent = line.ascender,
            .descent = line.descender,
            .x_height = x_height,
            .underline = if (from.underline) |own| own.position else -@trunc(em / 9),
            .thickness = positive(if (from.underline) |own| own.thickness else null) orelse
                @trunc(em / 12),
            .strikeout = if (from.strikeout) |own| own.position else @trunc(x_height / 2),
            // The defaults of CSS.
            .subscript = -(if (from.subscript) |own| own.y else @round(em / 5)),
            .superscript = if (from.superscript) |own| own.y else @round(em / 3),
        };
    }

    fn positive(n: ?f32) ?f64 {
        const own = n orelse return null;
        return if (own > 0) own else null;
    }
};
