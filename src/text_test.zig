//! What a caller sees of text: which fonts it asks for, where the letters are,
//! and that hostile files and broken fonts end well. The suite of resvg covers
//! the many ways to lay text out, see bench/resvg.

const std = @import("std");
const print = std.debug.print;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Document = @import("Document.zig");
const Fonts = Document.Fonts;

/// From fonts/make.py: an em is 16 units, `a` is a full square, `b` its lower
/// half and `א` its left half.
const blocks: Fonts.Face = .{ .bytes = @embedFile("fonts/blocks.ttf") };
/// Here `a` is a quarter of the square, and only this one has `z`, a full square.
/// For vertical text it has `メ`, the lower half, `「`, the left half, `、`, the
/// lower left quarter with a vertical form in the upper right, and U+3099, a mark
/// in the upper left.
const other: Fonts.Face = .{ .bytes = @embedFile("fonts/other.ttf") };

/// Here `c`, `d` and `e` have colors of their own.
const colors: Fonts.Face = .{ .bytes = @embedFile("fonts/colors.ttf") };

const head = "<svg xmlns='http://www.w3.org/2000/svg' ";

/// Gives out both fonts and remembers what for.
const Library = struct {
    first: ?Fonts.Face = blocks,
    second: ?Fonts.Face = other,
    /// For the family `y`.
    colored: ?Fonts.Face = colors,
    requests: std.ArrayList(Fonts.Request) = .empty,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    lost: std.ArrayList(u21) = .empty,

    fn fonts(self: *Library) Fonts {
        return .{ .context = self, .select = select, .fallback = fallback };
    }

    fn select(
        context: ?*anyopaque,
        _: Allocator,
        request: *const Fonts.Request,
    ) Allocator.Error!?Fonts.Face {
        const self: *Library = @ptrCast(@alignCast(context));
        const arena = self.arena.allocator();
        var own = request.*;
        const families = try arena.dupe(Fonts.Family, request.families);
        for (families) |*family| if (family.* == .name) {
            family.name = try arena.dupe(u8, family.name);
        };
        own.families = families;
        try self.requests.append(arena, own);
        const is_colored = families.len == 1 and families[0] == .name and
            std.mem.eql(u8, families[0].name, "y");
        return if (is_colored) self.colored else self.first;
    }

    fn fallback(
        context: ?*anyopaque,
        _: Allocator,
        _: *const Fonts.Request,
        character: u21,
        tried: []const Fonts.Face,
    ) Allocator.Error!?Fonts.Face {
        const self: *Library = @ptrCast(@alignCast(context));
        try self.lost.append(self.arena.allocator(), character);
        return if (tried.len == 1) self.second else null;
    }
};

/// Compare pixels, as 0xAARRGGBB and not premultiplied, row by row.
fn expectPixels(
    library: *Library,
    comptime body: []const u8,
    width: usize,
    expected: []const u32,
) !void {
    var document: Document = try .parse(testing.allocator, head ++ body ++ "</svg>", .{
        .fonts = library.fonts(),
    });
    defer document.deinit(testing.allocator);
    try testing.expectEqualDeep(Document.Features.empty, document.unsupported);
    var pixels: [64]u32 = undefined;
    try document.render(testing.allocator, .{
        .pixels = @ptrCast(pixels[0..expected.len]),
        .width = width,
        .height = expected.len / width,
        .format = .bgra8,
    });
    try testing.expectEqualSlices(u32, expected, pixels[0..expected.len]);
}

const black = 0xff000000;
const red = 0xffff0000;
const blue = 0xff0000ff;

test "text asks for each font once, with the families in order" {
    var library: Library = .{};
    defer library.arena.deinit();
    try expectPixels(&library,
        \\viewBox='0 0 1 1' font-size='1'><text y='1'>a</text><text y='1'>a</text>
        \\<g font-family="'A B', c  d, sans-serif" font-weight='bold'>
        \\<text y='1' font-style='italic' font-stretch='condensed'>a<tspan font-weight='bolder'>a
        \\</tspan></text></g>
    , 1, &.{black});
    const families: []const Fonts.Family = &.{
        .{ .name = "A B" }, .{ .name = "c d" }, .sans_serif,
    };
    try testing.expectEqualDeep(@as([]const Fonts.Request, &.{
        .{ .families = &.{} },
        .{ .families = families, .weight = 700, .stretch = .condensed, .slant = .italic },
        .{ .families = families, .weight = 900, .stretch = .condensed, .slant = .italic },
    }), library.requests.items);
}

test "letters follow each other until a list moves them, and the anchor moves each part" {
    var library: Library = .{};
    defer library.arena.deinit();
    try expectPixels(&library,
        \\viewBox='0 0 5 2' font-size='1'><text x='0 2' y='1' dy='0 0 1'>
        \\a<tspan fill='red'>aa</tspan></text>
        \\<text x='5' y='2' text-anchor='end' fill='blue'>a a</text>
    , 5, &.{ black, 0, red, 0, 0, 0, 0, blue, red, blue });
    // Letters from right to left keep the order of the file only in the file.
    try expectPixels(&library,
        \\viewBox='0 0 6 2' font-size='2'>
        \\<text y='2' fill='red'>א<tspan fill='blue'>א</tspan>b</text>
    , 6, &.{ blue, 0, red, 0, 0, 0, blue, 0, red, 0, red, red });
}

test "a gradient spans all of the text, up to the height that the font gives" {
    var library: Library = .{};
    defer library.arena.deinit();
    try expectPixels(&library,
        \\viewBox='0 0 4 2' font-size='2'><linearGradient id='g' x2='0' y2='1'>
        \\<stop offset='.5' stop-color='red'/><stop offset='.5' stop-color='blue'/></linearGradient>
        \\<text y='2' fill='url(#g)'>ba</text>
    , 4, &.{ 0, 0, red, red, blue, blue, blue, blue });
}

test "characters that a font lacks come from the next one, or are a box" {
    var library: Library = .{};
    defer library.arena.deinit();
    const body = "viewBox='0 0 8 2' font-size='2'><text y='2'>azb</text>";
    try expectPixels(&library, body, 8, &.{
        black, black, black, black, 0,     0,     0, 0,
        black, black, black, black, black, black, 0, 0,
    });
    // The only one that has all of the text draws all of it.
    try expectPixels(&library, "viewBox='0 0 4 2' font-size='2'><text y='2'>az</text>", 4, &.{
        0, 0, black, black, black, 0, black, black,
    });
    library.second = null;
    try expectPixels(&library, "viewBox='0 0 8 4' font-size='4'><text y='4'>az</text>", 8, &.{
        black, black, black, black, 0,     0, 0, 0,
        black, black, black, black, 0,     0, 0, 0,
        black, black, black, black, 0,     0, 0, 0,
        black, black, black, black, black, 0, 0, 0,
    });
    try testing.expectEqualSlices(u21, &.{ 'z', 'z', 'z' }, library.lost.items);
    library.first = null;
    try expectPixels(&library, "viewBox='0 0 1 1' font-size='1'><text y='1'>a</text>", 1, &.{0});
}

test "glyphs with colors ignore the fill, and one of many in a document is alone" {
    var library: Library = .{ .first = colors };
    defer library.arena.deinit();
    try expectPixels(&library,
        \\viewBox='0 0 6 2' font-size='2'><text y='2' fill='lime'>cde</text>
        \\<text x='1e39' y='2'>c</text><text x='1e300' y='1e300'>cde</text>
    , 6, &.{ red, red, 0, 0, red, blue, red, red, blue, blue, blue, blue });
}

test "vertical text turns what has no upright form" {
    var library: Library = .{ .first = other };
    defer library.arena.deinit();
    // The font moves the mark with `vert`, but it must stay on its letter.
    try expectPixels(&library,
        \\viewBox='0 0 2 8' font-size='2' writing-mode='tb'><text x='1'>メ゙、「a</text>
    , 2, &.{
        black, 0,     black, black, 0,     black, 0, 0,
        black, black, 0,     0,     black, 0,     0, 0,
    });
    // After a shift to the right the text goes on there.
    try expectPixels(&library,
        \\viewBox='0 0 4 4' font-size='2' writing-mode='tb'>
        \\<text x='1' dx='2'>メ<tspan y='2' fill='red'>メ</tspan></text>
    , 4, &.{
        0, 0, 0, 0, 0, 0, black, black,
        0, 0, 0, 0, 0, 0, red,   red,
    });
}

test "text without fonts is reported" {
    const text = head ++ "viewBox='0 0 1 1'><text>a</text></svg>";
    var document: Document = try .parse(testing.allocator, text, .{});
    defer document.deinit(testing.allocator);
    try testing.expectEqualDeep(Document.Features.initOne(.text), document.unsupported);
}

const everything = head ++
    \\viewBox='0 0 9 9' font-size='3'><path id='p' d='M0 5Q4 0 9 5'/><linearGradient id='g'>
    \\<stop stop-color='red'/><stop offset='1'/></linearGradient>
    \\<clipPath id='c'><text y='3' font-weight='bold'>ab</text></clipPath>
    \\<text id='t' y='3' fill='url(#g)' stroke='red' text-decoration='underline overline'>a
    \\<tspan dx='1 1' rotate='9' font-family="'x', serif">zbא<tspan baseline-shift='sub'>b</tspan>
    \\</tspan><textPath href='#p' startOffset='1'>aאz</textPath></text>
    \\<text y='6' font-family='y'>cde</text>
    \\<text x='8' writing-mode='tb' text-decoration='underline'>メ、「a<textPath href='#p'>メa
    \\</textPath></text>
    \\<text y='9' clip-path='url(#c)' textLength='9' letter-spacing='1'><tref href='#t'/></text>
    \\</svg>
;

fn drawAll(gpa: Allocator, pixels: []u8) !void {
    var library: Library = .{};
    defer library.arena.deinit();
    var document: Document = try .parse(gpa, everything, .{ .fonts = library.fonts() });
    defer document.deinit(gpa);
    try document.render(gpa, .{ .pixels = pixels, .width = 8, .height = 8 });
}

test "running out of memory in text leaks nothing" {
    var pixels: [256]u8 = undefined;
    var allowed: usize = 0;
    while (true) : (allowed += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{
            .fail_index = allowed,
        });
        if (drawAll(failing.allocator(), &pixels)) |_| break else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "broken fonts end in some image" {
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    errdefer print("seed {d}\n", .{testing.random_seed});
    const random = prng.random();
    var pixels: [256]u8 = undefined;
    for (0..2000) |_| {
        var bytes: [3][2048]u8 = undefined;
        var library: Library = .{};
        defer library.arena.deinit();
        for ([_]*?Fonts.Face{
            &library.first, &library.second, &library.colored,
        }, &bytes) |face, *copy| {
            const all = face.*.?.bytes;
            @memcpy(copy[0..all.len], all);
            const is_cut = random.uintLessThan(u8, 8) == 0;
            const len = if (is_cut) random.uintAtMost(usize, all.len) else all.len;
            for (0..random.uintAtMost(usize, 4)) |_| {
                const damage: u8 = if (random.boolean()) random.int(u8) else 0xff;
                copy[random.uintLessThan(usize, all.len)] = damage;
            }
            face.* = .{ .bytes = copy[0..len] };
        }
        var document: Document = try .parse(testing.allocator, everything, .{
            .fonts = library.fonts(),
        });
        defer document.deinit(testing.allocator);
        document.render(testing.allocator, .{
            .pixels = &pixels,
            .width = 8,
            .height = 8,
        }) catch |err| try testing.expectEqual(error.LimitExceeded, err);
    }
}

test "a small file with text cannot ask for endless work" {
    const gpa = testing.allocator;
    const limits: Document.Limits = .{ .nodes = 20_000 };
    var library: Library = .{};
    defer library.arena.deinit();
    // Each part shapes all of the text again in a font of its own.
    var fonts: std.ArrayList(u8) = .empty;
    defer fonts.deinit(gpa);
    try fonts.appendSlice(gpa, head ++ "viewBox='0 0 9 9'><text>");
    for (0..900) |i| try fonts.print(gpa, "<tspan font-weight='{d}'>abab</tspan>", .{i + 1});
    try fonts.appendSlice(gpa, "</text></svg>");
    // Each text copies all of the first.
    var copies: std.ArrayList(u8) = .empty;
    defer copies.deinit(gpa);
    try copies.appendSlice(gpa, head ++ "viewBox='0 0 9 9'><text id='t'>");
    try copies.appendNTimes(gpa, 'a', 5000);
    try copies.appendSlice(gpa, "</text>");
    for (0..900) |_| try copies.appendSlice(gpa, "<text><tref href='#t'/></text>");
    try copies.appendSlice(gpa, "</svg>");
    for ([_][]const u8{ fonts.items, copies.items }) |bytes|
        try testing.expectError(error.LimitExceeded, Document.parse(gpa, bytes, .{
            .fonts = library.fonts(),
            .limits = limits,
        }));
}
