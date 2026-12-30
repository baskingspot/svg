//! Turns text into glyphs, as one paragraph that may change fonts. It finds the
//! visual order and shapes with a face, or with others where that one lacks a
//! character. Where the glyphs go is up to TextBuilder.zig.

const std = @import("std");
const mem = std.mem;

const font = @import("font");
const bidi = @import("text").bidi;
const segment = @import("text").segment;
const unicode = @import("text").unicode;

const Builder = @import("Builder.zig");
const Error = Builder.Error;
const Fonts = @import("Fonts.zig");
const Typefaces = @import("Typefaces.zig");
const Typeface = Typefaces.Typeface;

const Paragraph = @This();

builder: *Builder,
bytes: []const u8,
scalars: []const u21,
/// Where each character starts, and the end.
offsets: []const u32,
/// Where each character is from left to right.
ranks: []const u32,
/// In one script and direction each, and all upright or none.
runs: []const Run,
glyphs: std.ArrayList(Glyph),
known: std.ArrayList(struct { font: Font, clusters: []const Cluster }),

const Run = struct {
    first: u32,
    end: u32,
    /// Where the text in this direction starts. Letters in it join across scripts.
    context: [2]u32,
    is_rtl: bool,
    script: font.Shaper.Script,
    complex: bool,
    /// In vertical text, and shaped with the forms that the font has for it.
    is_upright: bool,
};

/// What text is shaped with.
pub const Font = struct {
    typeface: *Typeface,
    small_caps: bool,
    kerning: bool,
    /// For other faces.
    request: *const Fonts.Request,
    axes: []const Typefaces.Axis,

    fn eql(a: Font, b: Font) bool {
        return a.typeface == b.typeface and a.small_caps == b.small_caps and
            a.kerning == b.kerning and a.request == b.request;
    }
};

/// In units of the font, from where the glyph's cluster starts, with y up.
pub const Glyph = struct { id: u16, x: f64, y: f64 };

/// Glyphs that stand for some characters together.
pub const Cluster = struct {
    first: u32,
    end: u32,
    typeface: *Typeface,
    /// Into Paragraph.glyphs.
    glyphs: [2]u32,
    /// Of its widest glyph and of all, in units of the font.
    width: f64,
    advance: f64,
    /// Vertical text turns the others by 90 degrees.
    is_upright: bool,
    state: enum {
        found,
        /// The font has no glyph for some character.
        missing,
        /// The font package cannot shape it with this font.
        refused,
    },
};

/// The characters must be valid UTF-8, and at least one.
pub fn init(
    builder: *Builder,
    bytes: []const u8,
    scalars: []const u21,
    is_vertical: bool,
) Error!Paragraph {
    const scratch = builder.scratch;
    const len = scalars.len;
    const offsets = try scratch.alloc(u32, len + 1);
    var offset: u32 = 0;
    for (scalars, offsets[0..len]) |scalar, *own| {
        own.* = offset;
        offset += std.unicode.utf8CodepointSequenceLength(scalar) catch unreachable;
    }
    offsets[len] = offset;

    const levels = try scratch.alloc(u8, len);
    const room = try scratch.alloc(bidi.Scratch, len);
    const order = try scratch.alloc(usize, len);
    const level = bidi.resolve(scalars, .ltr, room, levels);
    bidi.reorder(scalars, level, levels, order);
    const ranks = try scratch.alloc(u32, len);
    for (order, 0..) |at, rank| ranks[at] = @intCast(rank);

    var runs: std.ArrayList(Run) = .empty;
    var first: u32 = 0;
    while (first < len) {
        var end = first + 1;
        while (end < len and levels[end] == levels[first]) end += 1;
        const text = bytes[offsets[first]..offsets[end]];
        var scripts = font.script.Iterator.init(text) catch unreachable;
        var at = first;
        while (scripts.next()) |found| {
            while (offsets[at] - offsets[first] < found.end) {
                // Fonts for a script rarely have emoji, and those for emoji no script.
                const start = at;
                const is_emoji = @min(end, emojiEnd(bytes, scalars, offsets, at)) != at;
                var is_upright = false;
                while (offsets[at] - offsets[first] < found.end) {
                    const next = @min(end, emojiEnd(bytes, scalars, offsets, at));
                    if ((next != at) != is_emoji) break;
                    const after = if (is_vertical)
                        @min(end, clusterEnd(bytes, offsets, at))
                    else if (is_emoji) next else at + 1;
                    const own = is_vertical and isUpright(scalars[at..after]);
                    if (at != start and own != is_upright) break;
                    is_upright = own;
                    at = after;
                }
                try runs.append(scratch, .{
                    .first = start,
                    .end = at,
                    .context = .{ first, end },
                    .is_rtl = levels[first] % 2 == 1,
                    .script = if (is_emoji) .Common else found.script,
                    .complex = !is_emoji and found.complex,
                    .is_upright = is_upright,
                });
            }
        }
        first = end;
    }
    return .{
        .builder = builder,
        .bytes = bytes,
        .scalars = scalars,
        .offsets = offsets,
        .ranks = ranks,
        .runs = runs.items,
        .glyphs = .empty,
        .known = .empty,
    };
}

/// Past the emoji that starts at a character, or that character if none does.
fn emojiEnd(bytes: []const u8, scalars: []const u21, offsets: []const u32, first: u32) u32 {
    const is_emoji = switch (scalars[first]) {
        0x1f000...0x1faff => true,
        // The next one asks for the picture of this.
        else => first + 1 < scalars.len and scalars[first + 1] == 0xfe0f,
    };
    return if (is_emoji) clusterEnd(bytes, offsets, first) else first;
}

fn clusterEnd(bytes: []const u8, offsets: []const u32, first: u32) u32 {
    const end = segment.graphemeEnd(bytes, offsets[first]);
    var next = first + 1;
    while (offsets[next] < end) next += 1;
    return next;
}

/// Whether a letter with its marks stands upright in vertical text, if the font
/// has a form for that where it needs one. From UAX #50.
fn isUpright(cluster: []const u21) bool {
    if (unicode.verticalOrientation(cluster[0]) != .rotated) return true;
    for (cluster[1..]) |mark| if (unicode.category(mark) == .Me) return true;
    return false;
}

/// All of the text in one font, and in others where it lacks a character. The
/// clusters are in the order of the characters.
pub fn shape(self: *Paragraph, own: Font) Error![]const Cluster {
    for (self.known.items) |known| if (known.font.eql(own)) return known.clusters;
    const scratch = self.builder.scratch;
    var clusters = try self.shapeWith(own, own.typeface);
    var tried: std.ArrayList(Fonts.Face) = .empty;
    try tried.append(scratch, own.typeface.face);
    const fonts = self.builder.options.fonts.?;
    if (fonts.fallback) |fallback| while (firstMissing(clusters)) |lost| {
        // The caller may look into many fonts.
        try self.builder.count(16);
        const face = try fallback(
            fonts.context,
            scratch,
            own.request,
            self.scalars[lost.first],
            tried.items,
        ) orelse break;
        for (tried.items) |other| {
            if (other.eql(face)) break;
        } else {
            try tried.append(scratch, face);
            const typeface = try self.builder.typefaces.open(self.builder, face, own.axes) orelse
                continue;
            const others = try self.shapeWith(own, typeface);
            // As in resvg, a font that has it all draws it all.
            clusters = if (firstMissing(others) == null)
                others
            else
                try self.fill(clusters, others);
            continue;
        }
        break;
    };
    try self.known.append(scratch, .{ .font = own, .clusters = clusters });
    return clusters;
}

fn firstMissing(clusters: []const Cluster) ?*const Cluster {
    for (clusters) |*cluster| if (cluster.state != .found) return cluster;
    return null;
}

/// Replace what is missing by what another font has for the same characters.
fn fill(self: *Paragraph, clusters: []const Cluster, others: []const Cluster) Error![]Cluster {
    var result: std.ArrayList(Cluster) = .empty;
    var other: usize = 0;
    var i: usize = 0;
    while (i < clusters.len) {
        if (clusters[i].state == .found) {
            try result.append(self.builder.scratch, clusters[i]);
            i += 1;
            continue;
        }
        var stop = i + 1;
        while (stop < clusters.len and clusters[stop].state != .found) stop += 1;
        const end = clusters[stop - 1].end;
        var at = clusters[i].first;
        while (at < end) {
            while (other < others.len and others[other].first < at) other += 1;
            while (i < stop and clusters[i].first < at) i += 1;
            const new: ?*const Cluster = if (other < others.len) &others[other] else null;
            if (new != null and new.?.first == at and new.?.end <= end and new.?.state == .found) {
                try result.append(self.builder.scratch, new.?.*);
                at = new.?.end;
            } else if (i < stop and clusters[i].first == at) {
                // Take a part of what the first font left out as a whole.
                var part = clusters[i];
                if (part.state == .refused and new != null) {
                    if (new.?.first > at) part.end = @min(part.end, new.?.first);
                    if (new.?.first == at) part.end = @min(part.end, new.?.end);
                }
                try result.append(self.builder.scratch, part);
                at = part.end;
            } else {
                const next = if (new != null and new.?.first == at) new.?.end else at + 1;
                try result.append(self.builder.scratch, .{
                    .first = at,
                    .end = @min(next, end),
                    .typeface = clusters[stop - 1].typeface,
                    .glyphs = .{ 0, 0 },
                    .width = 0,
                    .advance = 0,
                    .is_upright = false,
                    .state = .refused,
                });
                at = @min(next, end);
            }
        }
        i = stop;
    }
    return result.items;
}

fn shapeWith(self: *Paragraph, own: Font, typeface: *Typeface) Error![]const Cluster {
    const Setting = font.Shaper.Setting;
    var settings: std.ArrayList(Setting) = .initBuffer(try self.builder.scratch.alloc(Setting, 3));
    if (own.small_caps) settings.appendAssumeCapacity(.{ .tag = "smcp".* });
    if (!own.kerning) settings.appendAssumeCapacity(.{ .tag = "kern".*, .value = 0 });
    const plain = settings.items;
    settings.appendAssumeCapacity(.{ .tag = "vert".* });
    var result: std.ArrayList(Cluster) = .empty;
    for (self.runs) |*run| {
        // The rules of a script with joined letters take several times as long.
        const cost: u32 = if (run.complex or run.is_rtl) 1 else 4;
        try self.builder.count(1 + (run.end - run.first) / cost);
        if (!run.is_upright) {
            try self.shapeRun(run, typeface, plain, &result);
            continue;
        }
        const before = result.items.len;
        try self.shapeRun(run, typeface, settings.items, &result);
        // The same without vertical forms tells where they go and which letters have none.
        try self.builder.count(1 + (run.end - run.first) / cost);
        var others: std.ArrayList(Cluster) = .empty;
        try self.shapeRun(run, typeface, plain, &others);
        var next: usize = 0;
        for (result.items[before..]) |*cluster| {
            while (next < others.items.len and others.items[next].first < cluster.first) next += 1;
            const differs = next == others.items.len or
                self.placeLike(cluster, &others.items[next]);
            cluster.is_upright = differs or
                unicode.verticalOrientation(self.scalars[cluster.first]) != .transformed_rotated;
        }
    }
    return result.items;
}

/// Put the glyphs of a cluster where those of another shaping are, since a font
/// can move marks with `vert` as only lines that really go down need it. Return
/// whether the glyphs differ.
fn placeLike(self: *Paragraph, cluster: *const Cluster, other: *const Cluster) bool {
    const own = self.glyphs.items[cluster.glyphs[0]..cluster.glyphs[1]];
    const others = self.glyphs.items[other.glyphs[0]..other.glyphs[1]];
    if (cluster.first != other.first or own.len != others.len) return true;
    var differs = false;
    for (own, others) |*glyph, from| {
        differs = differs or glyph.id != from.id;
        glyph.* = .{ .id = glyph.id, .x = from.x, .y = from.y };
    }
    return differs;
}

fn shapeRun(
    self: *Paragraph,
    run: *const Run,
    typeface: *Typeface,
    settings: []const font.Shaper.Setting,
    result: *std.ArrayList(Cluster),
) Error!void {
    const scratch = self.builder.scratch;
    const gpa = self.builder.typefaces.gpa;
    const start = self.offsets[run.context[0]];
    const text = self.bytes[start..self.offsets[run.context[1]]];
    const room = &typeface.shaped;
    // It says only at the end that it needed more.
    const usual = 2 * (run.end - run.first);
    if (room.items.len < usual) try room.resize(gpa, usual);
    const found = while (true) {
        break typeface.shaper.shapeRange(gpa, text, .{
            .start = self.offsets[run.first] - start,
            .end = self.offsets[run.end] - start,
        }, .{
            .script = run.script,
            .complex = run.complex,
            .direction = if (run.is_rtl) .rtl else .ltr,
            .ppem = typeface.shaper.face.units_per_em,
            .style = .{ .features = settings },
        }, room.items) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.OutputTooSmall => {
                try room.resize(gpa, 2 * room.items.len);
                continue;
            },
            else => return result.append(scratch, .{
                .first = run.first,
                .end = run.end,
                .typeface = typeface,
                .glyphs = .{ 0, 0 },
                .width = 0,
                .advance = 0,
                .is_upright = false,
                .state = .refused,
            }),
        };
    };
    const before = result.items.len;
    var i: usize = 0;
    while (i < found.len) {
        const offset = found[i].cluster;
        const first = self.glyphs.items.len;
        var cluster: Cluster = .{
            .first = self.characterAt(start + offset),
            .end = undefined,
            .typeface = typeface,
            .glyphs = undefined,
            .width = 0,
            .advance = 0,
            .is_upright = false,
            .state = .found,
        };
        while (i < found.len and found[i].cluster == offset) : (i += 1) {
            const glyph = found[i];
            const advance = units(glyph.x_advance);
            try self.glyphs.append(scratch, .{
                .id = @intCast(glyph.id),
                .x = cluster.advance + units(glyph.x_offset),
                .y = units(glyph.y_offset),
            });
            cluster.advance += advance;
            cluster.width = @max(cluster.width, advance);
            if (glyph.id == 0) cluster.state = .missing;
        }
        cluster.glyphs = .{ @intCast(first), @intCast(self.glyphs.items.len) };
        try result.append(scratch, cluster);
    }
    const added = result.items[before..];
    if (run.is_rtl) mem.reverse(Cluster, added);
    for (added, 1..) |*cluster, next|
        cluster.end = if (next < added.len) added[next].first else run.end;
}

/// The shaper counts in 26.6 pixels, of which it has as many as the font units.
fn units(n: i32) f64 {
    return @as(f64, @floatFromInt(n)) / 64;
}

fn characterAt(self: *const Paragraph, offset: u32) u32 {
    return @intCast(std.sort.lowerBound(u32, self.offsets, offset, struct {
        fn order(a: u32, b: u32) std.math.Order {
            return std.math.order(a, b);
        }
    }.order));
}
