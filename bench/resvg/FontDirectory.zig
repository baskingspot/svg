//! The fonts next to resvg's test suite, chosen as resvg does it with the crate
//! fontdb: by CSS Fonts, and among equals the first by file name.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const font = @import("font");
const Fonts = @import("svg").Document.Fonts;

const FontDirectory = @This();

io: Io,
path: []const u8,
/// Null until text needs one.
faces: ?[]const Member = null,
/// A mistake in here must not pass for a font that is missing.
failure: ?anyerror = null,

const Member = struct {
    face: Fonts.Face,
    shaper: font.Shaper,
    families: []const []const u8,
    weight: u16,
    /// From 1 to 9.
    width: u16,
    slant: Fonts.Slant,
};

pub fn fonts(self: *FontDirectory) Fonts {
    return .{ .context = self, .select = select, .fallback = fallback };
}

fn select(
    context: ?*anyopaque,
    arena: Allocator,
    request: *const Fonts.Request,
) Allocator.Error!?Fonts.Face {
    const self: *FontDirectory = @ptrCast(@alignCast(context));
    const all = try self.members(arena);
    for (request.families) |family| if (best(all, family, request)) |face| return face;
    return best(all, .serif, request);
}

fn best(all: []const Member, family: Fonts.Family, request: *const Fonts.Request) ?Fonts.Face {
    const name = switch (family) {
        .serif => "Noto Serif",
        .sans_serif => "Noto Sans",
        .cursive => "Yellowtail",
        .fantasy => "Sedgwick Ave Display",
        .monospace => "Noto Mono",
        .name => |name| name,
    };
    var found: ?*const Member = null;
    var lowest: [3]u16 = undefined;
    for (all) |*member| {
        for (member.families) |own| {
            if (mem.eql(u8, own, name)) break;
        } else continue;
        const rank = rankOf(member, request);
        if (found != null and mem.order(u16, &rank, &lowest) != .lt) continue;
        found = member;
        lowest = rank;
    }
    return if (found) |member| member.face else null;
}

/// How far a face is from a request: by width, then by slant, then by weight.
fn rankOf(member: *const Member, request: *const Fonts.Request) [3]u16 {
    const far = 1000;
    const width: u16 = @backingInt(request.stretch) + @as(u16, 1);
    const wrong_width = if (width <= 5) member.width > width else member.width < width;
    const slants: [3]Fonts.Slant = switch (request.slant) {
        .normal => .{ .normal, .oblique, .italic },
        .italic => .{ .italic, .oblique, .normal },
        .oblique => .{ .oblique, .italic, .normal },
    };
    const weight = request.weight;
    const own = member.weight;
    const is_next = weight >= 400 and weight < 450 and own == 500 or
        weight >= 450 and weight <= 500 and own == 400;
    const wrong_weight = if (weight <= 500) own > weight else own < weight;
    return .{
        @abs(@as(i16, @intCast(member.width)) - @as(i16, @intCast(width))) +
            if (wrong_width) @as(u16, far) else 0,
        @intCast(mem.findScalar(Fonts.Slant, &slants, member.slant).?),
        if (own == weight)
            0
        else if (is_next)
            1
        else
            1 + @as(u16, @abs(@as(i16, @intCast(own)) - @as(i16, @intCast(weight)))) +
                if (wrong_weight) @as(u16, far) else 0,
    };
}

fn fallback(
    context: ?*anyopaque,
    arena: Allocator,
    _: *const Fonts.Request,
    character: u21,
    tried: []const Fonts.Face,
) Allocator.Error!?Fonts.Face {
    const self: *FontDirectory = @ptrCast(@alignCast(context));
    const all = try self.members(arena);
    const first = for (all) |*member| {
        if (member.face.eql(tried[0])) break member;
    } else return null;
    next: for (all) |*member| {
        for (tried) |face| if (member.face.eql(face)) continue :next;
        if (member.slant != first.slant and member.weight != first.weight and
            member.width != first.width) continue;
        const glyph = member.shaper.face.glyphIndex(character) catch 0;
        if (glyph != 0) return member.face;
    }
    return null;
}

fn members(self: *FontDirectory, arena: Allocator) Allocator.Error![]const Member {
    if (self.faces == null) self.faces = self.read(arena) catch |err| blk: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        self.failure = err;
        break :blk &.{};
    };
    return self.faces.?;
}

fn read(self: *FontDirectory, arena: Allocator) ![]const Member {
    var names: std.ArrayList([]const u8) = .empty;
    var dir = try Io.Dir.cwd().openDir(self.io, self.path, .{ .iterate = true });
    defer dir.close(self.io);
    var it = dir.iterate();
    while (try it.next(self.io)) |entry| {
        if (mem.endsWith(u8, entry.name, ".ttf") or mem.endsWith(u8, entry.name, ".otf"))
            try names.append(arena, try arena.dupe(u8, entry.name));
    }
    mem.sort([]const u8, names.items, {}, before);
    const result = try arena.alloc(Member, names.items.len);
    for (result, names.items) |*member, name| {
        const bytes = try dir.readFileAlloc(self.io, name, arena, .unlimited);
        const shaper: font.Shaper = try .init(bytes, 0);
        const post = try shaper.face.table("post");
        member.* = .{
            .face = .{ .bytes = bytes },
            .shaper = shaper,
            .families = try familiesOf(arena, try shaper.face.table("name")),
            .weight = 400,
            .width = 5,
            .slant = .normal,
        };
        if (shaper.face.table("OS/2")) |os2| {
            member.weight = number(os2, 4);
            member.width = number(os2, 6);
            const flags = number(os2, 62);
            if (flags & 1 != 0) {
                member.slant = .italic;
            } else if (number(os2, 0) >= 4 and flags & 1 << 9 != 0) member.slant = .oblique;
        } else |_| {}
        if (member.slant == .normal and mem.readInt(u32, post[4..8], .big) != 0)
            member.slant = .italic;
    }
    return result;
}

fn before(_: void, a: []const u8, b: []const u8) bool {
    return mem.lessThan(u8, a, b);
}

/// Every name in the font's name table that stands for its family.
fn familiesOf(arena: Allocator, table: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    const count = number(table, 2);
    const text = table[number(table, 4)..];
    // Families with more than four styles have a name of their own for all of them.
    for ([_]u16{ 16, 1 }) |id| {
        for (0..count) |i| {
            const record = table[6 + 12 * i ..][0..12];
            if (number(record, 6) != id) continue;
            const own = text[number(record, 10)..][0..number(record, 8)];
            switch (number(record, 0)) {
                0, 3 => {
                    const units = try arena.alloc(u16, own.len / 2);
                    for (units, 0..) |*unit, at|
                        unit.* = mem.nativeToLittle(u16, number(own, 2 * at));
                    try result.append(arena, try std.unicode.utf16LeToUtf8Alloc(arena, units));
                },
                // The suite's fonts have only ASCII here.
                1 => try result.append(arena, own),
                else => {},
            }
        }
        if (result.items.len != 0) break;
    }
    return result.items;
}

fn number(bytes: []const u8, offset: usize) u16 {
    return mem.readInt(u16, bytes[offset..][0..2], .big);
}
