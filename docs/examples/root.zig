//! Examples for the guide, compiled as a separate consumer of the svg package.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const svg = @import("svg");
const Document = svg.Document;

const head = "<svg xmlns='http://www.w3.org/2000/svg' ";
/// From src/fonts/make.py: an em is 16 units, and `a` is a full square.
const regular: []const u8 = @embedFile("fixtures/blocks.ttf");
const bold: []const u8 = regular;
const icon =
    "<svg xmlns='http://www.w3.org/2000/svg' width='1' height='1'>" ++
    "<rect width='1' height='1' fill='red'/></svg>";

fn select(
    _: ?*anyopaque,
    _: Allocator,
    request: *const Document.Fonts.Request,
) Allocator.Error!?Document.Fonts.Face {
    return .{ .bytes = if (request.weight >= 600) bold else regular };
}

fn load(
    _: ?*anyopaque,
    arena: Allocator,
    link: []const u8,
) Allocator.Error!?[]const u8 {
    if (!mem.eql(u8, link, "icon.svg")) return null;
    const bytes = try arena.dupe(u8, icon);
    return bytes;
}

test "rasterize a simple SVG" {
    const gpa = testing.allocator;
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">
        \\  <rect width="8" height="8" fill="#336699"/>
        \\</svg>
    ;
    var document: Document = try .parse(gpa, source, .{});
    defer document.deinit(gpa);
    var pixels: [8 * 8 * 4]u8 = undefined;
    try document.render(gpa, .{ .pixels = &pixels, .width = 8, .height = 8 });
    try testing.expectEqualSlices(u8, &.{ 0x33, 0x66, 0x99, 0xff }, pixels[0..4]);
}

test "parse options set current color and languages" {
    const gpa = testing.allocator;
    const source = head ++
        "width='2' height='1'><switch>" ++
        "<rect systemLanguage='fr' width='1' height='1' fill='currentColor'/>" ++
        "<rect width='1' height='1' fill='blue'/></switch></svg>";
    var document: Document = try .parse(gpa, source, .{
        .current_color = 0xff336699,
        .font_size = 16,
        .languages = &.{ "en", "fr" },
    });
    defer document.deinit(gpa);
    var pixels: [2 * 4]u8 = undefined;
    try document.render(gpa, .{ .pixels = &pixels, .width = 2, .height = 1 });
    try testing.expectEqualSlices(u8, &.{ 0x33, 0x66, 0x99, 0xff }, pixels[0..4]);
}

test "render an a8 mask with padded rows" {
    const gpa = testing.allocator;
    const source = head ++
        "width='4' height='4'><rect width='4' height='4' fill='black'/></svg>";
    var document: Document = try .parse(gpa, source, .{});
    defer document.deinit(gpa);
    var alpha: [4 * 8]u8 = @splat(7);
    try document.render(gpa, .{
        .pixels = &alpha,
        .width = 4,
        .height = 4,
        .stride = 8,
        .format = .a8,
    });
    for (0..4) |y| {
        try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, alpha[y * 8 ..][0..4]);
        try testing.expectEqualSlices(u8, &.{ 7, 7, 7, 7 }, alpha[y * 8 + 4 ..][0..4]);
    }
}

test "unsupported names foreign objects and vector effects" {
    const gpa = testing.allocator;
    const source = head ++
        "width='1' height='1'><foreignObject width='1' height='1'/></svg>";
    var document: Document = try .parse(gpa, source, .{});
    defer document.deinit(gpa);
    try testing.expect(document.unsupported.contains(.foreign_object));

    const stroked = head ++
        "width='1' height='1'><path d='M0 0h1' stroke='black' " ++
        "vector-effect='non-scaling-stroke'/></svg>";
    var other: Document = try .parse(gpa, stroked, .{});
    defer other.deinit(gpa);
    try testing.expect(other.unsupported.contains(.vector_effect));
}

test "draw text with a selected face" {
    const gpa = testing.allocator;
    const source = head ++ "viewBox='0 0 1 1'><text y='1' font-size='1'>a</text></svg>";
    var document: Document = try .parse(gpa, source, .{ .fonts = .{ .select = select } });
    defer document.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), document.unsupported.count());
    var pixels: [4]u8 = undefined;
    try document.render(gpa, .{ .pixels = &pixels, .width = 1, .height = 1 });
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, &pixels);
}

test "text without fonts sets the text feature" {
    const gpa = testing.allocator;
    const source = head ++ "viewBox='0 0 1 1'><text y='1'>a</text></svg>";
    var document: Document = try .parse(gpa, source, .{});
    defer document.deinit(gpa);
    try testing.expect(document.unsupported.contains(.text));
}

test "load a linked SVG file" {
    const gpa = testing.allocator;
    const source = head ++
        "width='8' height='8'><image href='icon.svg' width='8' height='8'/></svg>";
    var document: Document = try .parse(gpa, source, .{ .loader = .{ .load = load } });
    defer document.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), document.unsupported.count());
    var pixels: [8 * 8 * 4]u8 = undefined;
    try document.render(gpa, .{ .pixels = &pixels, .width = 8, .height = 8 });
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[0..4]);
}

test "bound a parse" {
    const gpa = testing.allocator;
    const bytes = head ++
        "width='1' height='1'><rect width='1' height='1'/><rect width='1' height='1'/></svg>";
    var document: Document = try .parse(gpa, bytes, .{
        .limits = .{ .nodes = 10_000, .depth = 64, .pixels = 4 << 20 },
    });
    document.deinit(gpa);
    try testing.expectError(error.LimitExceeded, Document.parse(gpa, bytes, .{
        .limits = .{ .nodes = 1 },
    }));
}

test "bound a render" {
    const gpa = testing.allocator;
    const source = head ++
        "width='8' height='8'><g opacity='.5'><rect width='8' height='8'/></g></svg>";
    var document: Document = try .parse(gpa, source, .{});
    defer document.deinit(gpa);
    var pixels: [64 * 64 * 4]u8 = undefined;
    try document.render(gpa, .{
        .pixels = &pixels,
        .width = 64,
        .height = 64,
        .work_max = 10_000_000,
        .memory_max = 16 << 20,
    });
    try testing.expectError(error.LimitExceeded, document.render(gpa, .{
        .pixels = &pixels,
        .width = 64,
        .height = 64,
        .work_max = 1,
    }));
    try testing.expectError(error.LimitExceeded, document.render(gpa, .{
        .pixels = &pixels,
        .width = 64,
        .height = 64,
        .memory_max = 1,
    }));
}
