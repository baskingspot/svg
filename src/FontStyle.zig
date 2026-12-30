//! The inherited properties of text, apart from its size and paint, and how to
//! read them. A value that is a mistake counts as the initial one, as in resvg.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Key = @import("Elements.zig").Key;
const Fonts = @import("Fonts.zig");
const Family = Fonts.Family;
const value = @import("value.zig");

const FontStyle = @This();

/// As written.
families: []const u8,
weight: f32,
stretch: Fonts.Stretch,
slant: Fonts.Slant,
small_caps: bool,
/// The property of SVG 1.1 and that of CSS. Either can turn kerning off.
kerning: bool,
font_kerning: bool,
optical_sizing: bool,
/// As written.
variations: []const u8,
anchor: Anchor,
baseline: Baseline,
/// In user units or percent.
letter_spacing: value.Length,
word_spacing: value.Length,
vertical: bool,
smooth: bool,

/// The initial values of the SVG and CSS text properties.
pub const initial: FontStyle = .{
    .families = "",
    .weight = 400,
    .stretch = .normal,
    .slant = .normal,
    .small_caps = false,
    .kerning = true,
    .font_kerning = true,
    .optical_sizing = true,
    .variations = "",
    .anchor = .start,
    .baseline = .auto,
    .letter_spacing = .{ .number = 0 },
    .word_spacing = .{ .number = 0 },
    .vertical = false,
    .smooth = true,
};

pub const Anchor = enum { start, middle, end };

/// The values of dominant-baseline and alignment-baseline that mean something.
pub const Baseline = enum {
    auto,
    ascent,
    middle,
    central,
    descent,
    hanging,
    mathematical,

    pub fn parse(text: []const u8) Baseline {
        const names: std.StaticStringMap(Baseline) = comptime .initComptime(.{
            .{ "before-edge", .ascent },
            .{ "text-before-edge", .ascent },
            .{ "middle", .middle },
            .{ "central", .central },
            .{ "after-edge", .descent },
            .{ "text-after-edge", .descent },
            .{ "ideographic", .descent },
            .{ "hanging", .hanging },
            .{ "mathematical", .mathematical },
        });
        return names.get(text) orelse .auto;
    }
};

/// Take the value of a property. Builder.zig reads those with a length.
pub fn set(style: *FontStyle, key: Key, text: []const u8) void {
    switch (key) {
        .@"font-family" => style.families = text,
        .@"font-weight" => style.weight = weightOf(text, style.weight),
        .@"font-stretch" => style.stretch = stretches.get(text) orelse .normal,
        .@"font-style" => style.slant = std.meta.stringToEnum(Fonts.Slant, text) orelse .normal,
        .@"font-variant" => style.small_caps = mem.eql(u8, text, "small-caps"),
        .@"font-kerning" => style.font_kerning = !mem.eql(u8, text, "none"),
        .@"font-optical-sizing" => style.optical_sizing = !mem.eql(u8, text, "none"),
        .@"font-variation-settings" => style.variations = text,
        .@"text-anchor" => style.anchor = std.meta.stringToEnum(Anchor, text) orelse .start,
        .@"dominant-baseline" => if (!mem.eql(u8, text, "no-change")) {
            style.baseline = .parse(text);
        },
        .@"writing-mode" => style.vertical = for ([_][]const u8{
            "tb", "tb-rl", "vertical-rl", "vertical-lr",
        }) |name| {
            if (mem.eql(u8, text, name)) break true;
        } else false,
        .@"text-rendering" => style.smooth = !mem.eql(u8, text, "optimizeSpeed"),
        else => {},
    }
}

fn weightOf(text: []const u8, around: f32) f32 {
    const Name = enum { normal, bold, bolder, lighter };
    const name = std.meta.stringToEnum(Name, text) orelse {
        const own = value.number(text) orelse return around;
        return if (own >= 1 and own <= 1000) @floatCast(own) else around;
    };
    return switch (name) {
        .normal => 400,
        .bold => 700,
        .bolder => if (around < 350) 400 else if (around < 550) 700 else @max(around, 900),
        .lighter => if (around < 550) @min(around, 100) else if (around < 750) 400 else 700,
    };
}

const stretches: std.StaticStringMap(Fonts.Stretch) = .initComptime(.{
    .{ "ultra-condensed", .ultra_condensed },
    .{ "extra-condensed", .extra_condensed },
    .{ "condensed", .condensed },
    .{ "narrower", .condensed },
    .{ "semi-condensed", .semi_condensed },
    .{ "semi-expanded", .semi_expanded },
    .{ "expanded", .expanded },
    .{ "wider", .expanded },
    .{ "extra-expanded", .extra_expanded },
    .{ "ultra-expanded", .ultra_expanded },
});

/// The names in font-family. A mistake makes the list empty.
pub fn parseFamilies(arena: Allocator, text: []const u8) Allocator.Error![]const Family {
    var list: std.ArrayList(Family) = .empty;
    var rest = mem.trim(u8, text, space);
    while (rest.len != 0) {
        if (rest[0] == '"' or rest[0] == '\'') {
            const end = mem.findScalarPos(u8, rest, 1, rest[0]) orelse return &.{};
            if (end > 1) try list.append(arena, .{ .name = rest[1..end] });
            rest = mem.trimStart(u8, rest[end + 1 ..], space);
            if (rest.len != 0 and rest[0] != ',') return &.{};
        } else {
            const end = mem.findScalar(u8, rest, ',') orelse rest.len;
            var name: std.ArrayList(u8) = .empty;
            var words = mem.tokenizeAny(u8, rest[0..end], space);
            while (words.next()) |word| {
                if (!isName(word)) return &.{};
                if (name.items.len != 0) try name.append(arena, ' ');
                try name.appendSlice(arena, word);
            }
            if (name.items.len != 0) try list.append(arena, generic(name.items) orelse
                .{ .name = name.items });
            rest = rest[end..];
        }
        if (rest.len != 0) rest = mem.trimStart(u8, rest[1..], space);
    }
    return list.items;
}

const space = " \t\r\n";

fn generic(name: []const u8) ?Family {
    const names = [_]struct { []const u8, Family }{
        .{ "serif", .serif },     .{ "sans-serif", .sans_serif }, .{ "cursive", .cursive },
        .{ "fantasy", .fantasy }, .{ "monospace", .monospace },
    };
    for (names) |known| if (std.ascii.eqlIgnoreCase(name, known[0])) return known[1];
    return null;
}

/// Whether a word can be part of a name without quotes.
fn isName(word: []const u8) bool {
    const first: usize = if (word[0] == '-') 1 else 0;
    if (word.len == first or std.ascii.isDigit(word[first]) or word[first] == '-') return false;
    for (word) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c < 0x80)
        return false;
    return true;
}

pub const Variation = struct { tag: [4]u8, value: f32 };

/// The items of font-variation-settings. It skips those that are mistakes.
pub const Variations = struct {
    items: mem.SplitIterator(u8, .scalar),

    pub fn init(text: []const u8) Variations {
        return .{ .items = mem.splitScalar(u8, text, ',') };
    }

    pub fn next(self: *Variations) ?Variation {
        while (self.items.next()) |part| {
            const item = mem.trim(u8, part, space);
            if (item.len < 7 or item[5] != item[0]) continue;
            if (item[0] != '"' and item[0] != '\'') continue;
            const number = value.number(mem.trim(u8, item[6..], space)) orelse continue;
            return .{ .tag = item[1..5].*, .value = @floatCast(number) };
        }
        return null;
    }
};

/// The parts of the font property. Those that are null get their initial value.
pub const Shorthand = struct {
    style: ?[]const u8 = null,
    variant: ?[]const u8 = null,
    weight: ?[]const u8 = null,
    stretch: ?[]const u8 = null,
    size: []const u8,
    family: []const u8,

    /// Null for a mistake.
    pub fn parse(text: []const u8) ?Shorthand {
        var result: Shorthand = .{ .size = undefined, .family = undefined };
        var rest = mem.trim(u8, text, space);
        for (0..4) |_| {
            const word = rest[0 .. mem.findAny(u8, rest, space) orelse return null];
            if (mem.eql(u8, word, "small-caps")) {
                result.variant = word;
            } else if (mem.eql(u8, word, "italic") or mem.eql(u8, word, "oblique")) {
                result.style = word;
            } else if (stretches.has(word)) {
                result.stretch = word;
            } else if (isWeight(word)) {
                result.weight = word;
            } else if (!mem.eql(u8, word, "normal")) break;
            rest = mem.trimStart(u8, rest[word.len..], space);
        }
        var end = mem.findAny(u8, rest, space ++ "/") orelse return null;
        result.size = rest[0..end];
        if (value.length(result.size) == null and !isSizeName(result.size)) return null;
        rest = mem.trimStart(u8, rest[end..], space);
        if (rest[0] == '/') {
            // The height of a line means nothing in SVG.
            rest = mem.trimStart(u8, rest[1..], space);
            end = mem.findAny(u8, rest, space) orelse return null;
            rest = mem.trimStart(u8, rest[end..], space);
        }
        result.family = rest;
        return result;
    }

    fn isWeight(word: []const u8) bool {
        for ([_][]const u8{ "bold", "bolder", "lighter" }) |name|
            if (mem.eql(u8, word, name)) return true;
        return word.len == 3 and word[0] >= '1' and word[0] <= '9' and mem.eql(u8, word[1..], "00");
    }

    fn isSizeName(word: []const u8) bool {
        for ([_][]const u8{
            "xx-small", "x-small",  "small",  "medium",  "large",
            "x-large",  "xx-large", "larger", "smaller",
        }) |name| if (mem.eql(u8, word, name)) return true;
        return false;
    }
};

test "font families, with and without quotes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualDeep(@as([]const Family, &.{
        .{ .name = "Times New Roman" }, .sans_serif, .{ .name = "serif" },
        .{ .name = "日本語" },
    }), try parseFamilies(
        arena.allocator(),
        " Times   New Roman ,sans-serif,, 'serif', 日本語",
    ));
    for ([_][]const u8{ "", "Red/Black, serif", "'A' B, serif", "Hawaii 5-0", "'A" }) |text|
        try testing.expectEqual(0, (try parseFamilies(arena.allocator(), text)).len);
}

test "the font property needs a size and a family" {
    try testing.expectEqualDeep(Shorthand{
        .style = "italic",
        .weight = "500",
        .size = "2em",
        .family = "serif, 'A B'",
    }, Shorthand.parse("italic normal 500 2em / 110%  serif, 'A B'").?);
    try testing.expectEqualDeep(
        Shorthand{ .size = "large", .family = "A" },
        Shorthand.parse("large A").?,
    );
    for ([_][]const u8{ "", "12px", "bold A", "12px/2", "caption", "bold 12px" }) |text|
        try testing.expectEqual(null, Shorthand.parse(text));
}

test "variation settings keep what is well formed" {
    var it: Variations = .init("\"wght\" 700, wdth 50, 'opsz'  1.5,'abc' 1,'slnt' x,,'slnt' -3");
    try testing.expectEqualDeep(Variation{ .tag = "wght".*, .value = 700 }, it.next().?);
    try testing.expectEqualDeep(Variation{ .tag = "opsz".*, .value = 1.5 }, it.next().?);
    try testing.expectEqualDeep(Variation{ .tag = "slnt".*, .value = -3 }, it.next().?);
    try testing.expectEqual(null, it.next());
}
