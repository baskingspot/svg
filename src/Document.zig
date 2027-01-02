//! An SVG document, ready to draw at any size. It follows resvg where SVG
//! leaves a choice or where files get SVG wrong.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const raster = @import("raster");

const Builder = @import("Builder.zig");
const Elements = @import("Elements.zig");
const gzip = @import("gzip.zig");
const Layer = @import("Layer.zig");
const Memory = @import("Memory.zig");
const Picture = @import("Picture.zig");
const Renderer = @import("Renderer.zig");
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");
const Typefaces = @import("Typefaces.zig");

pub const Fonts = @import("Fonts.zig");

const Document = @This();

arena: std.heap.ArenaAllocator.State,
tree: Tree,
/// The size that the file asks for, in pixels.
width: f32,
height: f32,
/// What the file uses that render leaves out.
unsupported: Features,

pub const Feature = enum {
    foreign_object,
    /// One in a format that this build does not read.
    image,
    /// Vertical text, what the font package cannot shape or draw, and all text
    /// without `Options.fonts` or in a build without the option `text`.
    text,
    vector_effect,
};
pub const Features = std.EnumSet(Feature);

// ast-grep-ignore: public-struct-field-default -- options bag: parse callers override one knob
pub const Options = struct {
    /// What currentColor means outside of the file, as 0xAARRGGBB.
    current_color: u32 = 0xff000000,
    /// In pixels, for lengths relative to it.
    font_size: f32 = 12,
    /// The languages that systemLanguage may name, without a region to mean all.
    languages: []const []const u8 = &.{"en"},
    /// Without it, links that leave the document lead nowhere.
    loader: ?Loader = null,
    fonts: ?Fonts = null,
    limits: Limits = .{},
};

/// Gets the files that a document links to, such as images. svg never opens any itself.
pub const Loader = struct {
    context: ?*anyopaque = null,
    /// Return the bytes behind a link, which is as written but without entities,
    /// or null to draw nothing. They must last until parse returns, as they do
    /// if they come from the arena.
    load: *const fn (
        context: ?*anyopaque,
        arena: Allocator,
        link: []const u8,
    ) Allocator.Error!?[]const u8,
};

/// Files beyond them fail with error.LimitExceeded. SVG images count towards
/// the limits of the document around them.
// ast-grep-ignore: public-struct-field-default -- options bag: callers tighten one resource limit
pub const Limits = struct {
    elements: usize = 1_000_000,
    /// Attributes of one element.
    attributes: usize = 256,
    /// Bytes that entities expand to.
    entities: usize = 8 << 20,
    /// Steps to compare the selectors of style sheets with elements.
    style: u64 = 1 << 28,
    /// Elements to draw, where references repeat some.
    nodes: usize = 1_000_000,
    /// Elements and references inside each other.
    depth: usize = 256,
    /// Pixels of all images.
    pixels: u64 = 1 << 26,
    /// Bytes that compressed SVG files expand to.
    unpacked: usize = 64 << 20,
};

pub const ParseError = Allocator.Error || error{
    InvalidXml,
    InvalidSvg,
    InvalidSize,
    InvalidGzip,
    /// The file is compressed, and the build lacks the option `gzip`.
    UnsupportedGzip,
    LimitExceeded,
};
pub const RenderError = Allocator.Error || error{ InvalidSize, OutputTooSmall, LimitExceeded };

/// The bytes may be compressed with gzip. The document keeps nothing of them or
/// of the options. To use its memory again for
/// the next one, pass the allocator of an arena and reset that instead of deinit.
pub fn parse(gpa: Allocator, bytes: []const u8, options: Options) ParseError!Document {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    // What is left of the limits.
    var own = options;
    const plain = try gzip.unpack(scratch.allocator(), bytes, &own.limits.unpacked);
    const elements: Elements = try .parse(scratch.allocator(), plain, &own.limits);
    var typefaces: Typefaces = .init(gpa);
    defer typefaces.deinit();
    var builder: Builder = .init(
        arena.allocator(),
        scratch.allocator(),
        &elements,
        &own,
        &typefaces,
    );
    const tree = try builder.build();
    return .{
        .arena = arena.state,
        .tree = tree,
        .width = tree.width,
        .height = tree.height,
        .unsupported = builder.unsupported,
    };
}

pub fn deinit(self: *Document, gpa: Allocator) void {
    self.arena.promote(gpa).deinit();
    self.* = undefined;
}

pub const Format = enum {
    rgba8,
    rgba8_premul,
    bgra8,
    bgra8_premul,
    /// Only alpha.
    a8,

    pub fn bytesPerPixel(format: Format) usize {
        return if (format == .a8) 1 else 4;
    }
};

// ast-grep-ignore: public-struct-field-default -- options bag: render callers override one knob
pub const Target = struct {
    pixels: []u8,
    width: usize,
    height: usize,
    /// Bytes from one row to the next. The rows follow each other by default.
    stride: ?usize = null,
    format: Format = .rgba8,
    /// About how many pixels and edges to draw in all before it fails with
    /// error.LimitExceeded. By default, a billion and 1,024 times all pixels,
    /// which takes seconds.
    work_max: ?u64 = null,
    /// Bytes to have allocated at a time before it fails with error.LimitExceeded.
    /// By default, 1 GiB and 64 times what a layer as large as the image takes.
    memory_max: ?usize = null,
};

/// The side of an image.
pub const side_max = raster.GrowingScratch.side_max;

/// Replace the pixels with the document, as large as fits and in the middle. An
/// error leaves them undefined, since it draws straight into them. It also reads
/// them back, which is slow in memory mapped from a GPU. Threads may draw the same
/// document at once.
pub fn render(self: *const Document, gpa: Allocator, target: Target) RenderError!void {
    const width = target.width;
    const height = target.height;
    if (width == 0 or height == 0 or width > side_max or height > side_max)
        return error.InvalidSize;
    _ = math.mul(usize, width, height) catch return error.InvalidSize;
    const row_len = width * target.format.bytesPerPixel();
    const stride = target.stride orelse row_len;
    if (stride < row_len or target.pixels.len < row_len or
        (target.pixels.len - row_len) / stride < height - 1) return error.OutputTooSmall;
    var memory: Memory = .{
        .child = gpa,
        .left = target.memory_max orelse
            (1 << 30) + 64 * @sizeOf(Layer.Pixel) * width * height,
        .exceeded = false,
    };
    self.renderWithin(memory.allocator(), target, stride) catch |err|
        return if (err == error.OutOfMemory and memory.exceeded) error.LimitExceeded else err;
}

fn renderWithin(
    self: *const Document,
    gpa: Allocator,
    target: Target,
    stride: usize,
) RenderError!void {
    const width = target.width;
    const height = target.height;
    const row_len = width * target.format.bytesPerPixel();
    const box: Layer.Rect = .{
        .left = 0,
        .top = 0,
        .right = @intCast(width),
        .bottom = @intCast(height),
    };
    // Only pixels of four bytes without gaps can be drawn on.
    const in_place = target.format != .a8 and stride == row_len;
    var canvas: Layer = if (in_place)
        .{ .box = box, .pixels = @ptrCast(target.pixels[0 .. row_len * height]) }
    else
        try .init(gpa, box);
    defer if (!in_place) canvas.deinit(gpa);
    if (in_place) @memset(canvas.pixels, @splat(0));
    var renderer: Renderer = .init(
        gpa,
        target.work_max orelse (1 << 30) + 1024 * @as(u64, canvas.box.area()),
        canvas.box,
    );
    defer renderer.deinit();
    try renderer.draw(&self.tree.root, self.fit(width, height), .{
        .layer = &canvas,
        .box = canvas.box,
    });
    if (in_place and target.format == .bgra8_premul) return;
    for (0..height) |y| write(
        target.format,
        target.pixels[y * stride ..][0..row_len],
        canvas.pixels[y * width ..][0..width],
    );
}

fn fit(self: *const Document, width: usize, height: usize) Transform {
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const x = w / self.width;
    const y = h / self.height;
    const scale = @min(x, y);
    const left = w - self.width * scale;
    const top = h - self.height * scale;
    // Whoever rounded the size of the image wants no gap for the rest of a pixel.
    if (left < 1 and top < 1) return .{ .a = x, .d = y };
    return .{ .a = scale, .d = scale, .e = left / 2, .f = top / 2 };
}

/// The pixels may be the same memory, except for `.bgra8_premul`.
fn write(format: Format, out: []u8, pixels: []const Layer.Pixel) void {
    switch (format) {
        .a8 => for (out, pixels) |*o, p| {
            o.* = p[3];
        },
        .bgra8_premul => @memcpy(out, @as([]const u8, @ptrCast(pixels))),
        inline else => |f| for (pixels, 0..) |p, i| {
            var q = p;
            if (f == .rgba8 or f == .bgra8) {
                // Premultiplied channels are zero at alpha 0 and unchanged at 255.
                const alpha: u32 = p[3];
                if (alpha != 0 and alpha != 255) for (q[0..3]) |*channel| {
                    channel.* = @intCast((@as(u32, channel.*) * 255 + alpha / 2) / alpha);
                };
            }
            if (f == .rgba8 or f == .rgba8_premul) std.mem.swap(u8, &q[0], &q[2]);
            out[i * 4 ..][0..4].* = q;
        },
    }
}

const head = "<svg xmlns='http://www.w3.org/2000/svg' ";

/// Compare pixels, as 0xAARRGGBB and not premultiplied, row by row.
fn expectPixels(comptime body: []const u8, width: usize, expected: []const u32) !void {
    var document: Document = try .parse(testing.allocator, head ++ body ++ "</svg>", .{});
    defer document.deinit(testing.allocator);
    const pixels = try testing.allocator.alloc(u32, expected.len);
    defer testing.allocator.free(pixels);
    try document.render(testing.allocator, .{
        .pixels = @ptrCast(pixels),
        .width = width,
        .height = expected.len / width,
        .format = .bgra8,
    });
    try testing.expectEqualSlices(u32, expected, pixels);
}

test "a group's opacity counts once where its children overlap" {
    try expectPixels(
        \\viewBox='0 0 3 1'><g opacity='.6'>
        \\<rect width='2' height='1' fill='red'/><rect x='1' width='2' height='1' fill='blue'/></g>
    , 3, &.{ 0x99ff0000, 0x990000ff, 0x990000ff });
}

test "a reference gives its own style and size to what it repeats" {
    try expectPixels(
        \\viewBox='0 0 4 1'><defs><symbol id='a' viewBox='0 0 2 1' fill='red'>
        \\<rect width='1' height='1'/><rect x='1' width='50%' height='1' style='fill:currentColor'/>
        \\</symbol></defs><use href='#a' width='2' height='1' color='blue'/>
        \\<use href='#a' x='3' width='2' height='1' color='lime'/>
    , 4, &.{ 0xffff0000, 0xff0000ff, 0, 0xffff0000 });
}

test "important declarations, then the style attribute, then sheets win over attributes" {
    try expectPixels(
        \\viewBox='0 0 4 1'><style>rect{fill:red} #b{fill:lime} #d{fill:lime !important}</style>
        \\<g fill='blue'><path d='M0 0h1v1h-1'/><rect id='b' x='1' width='1' height='1'/>
        \\<rect x='2' width='1' height='1' fill='blue'/>
        \\<rect id='d' x='3' width='1' height='1' style='fill:blue'/></g>
    , 4, &.{ 0xff0000ff, 0xff00ff00, 0xffff0000, 0xff00ff00 });
}

test "class rules keep cascade order and charge the full selector cost once" {
    const bytes = head ++
        \\viewBox='0 0 1 1'><style>.a{fill:red} [class]{fill:blue} .b{fill:url(#none) lime}
        \\.b{stroke:none} .c,.d,.e,.f,.g{fill:red} rect.no,g.no{fill:black}</style>
        \\<rect class='b&#x9;a b' width='1' height='1'/></svg>
    ;
    // Eight class tests on three elements and the five bytes of the rectangle's list.
    // Only rect.no reaches .no. Four declarations match.
    const cost = 8 * (3 * 2 + 5) + 3 + (3 + 3 + 5) + 3 + 4 * 4;
    const gpa = testing.allocator;
    try testing.expectError(error.LimitExceeded, parse(gpa, bytes, .{
        .limits = .{ .style = cost - 1 },
    }));
    var document: Document = try .parse(gpa, bytes, .{ .limits = .{ .style = cost } });
    defer document.deinit(gpa);
    var pixel: [4]u8 = undefined;
    try document.render(gpa, .{ .pixels = &pixel, .width = 1, .height = 1 });
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, &pixel);
}

test "far offsets and extreme scales stay sharp, and a path beyond all numbers is left out" {
    try expectPixels(
        \\viewBox='524288 0 4 1'><path d='M524288 0h1v1h-1'/>
        \\<g transform='translate(524289) scale(1e23)'><g transform='scale(1e-3)'>
        \\<rect width='1e-20' height='1e-20' fill='red'/></g></g>
        \\<path d='M524290 0H524291V1H524290V0H3.5e38'/>
        \\<path d='M524291 0H3e38V1H524291' fill='blue'/>
    , 4, &.{ 0xff000000, 0xffff0000, 0, 0xff0000ff });
}

test "the first element with an id counts, even if it is hidden, inherits or comes later" {
    try expectPixels(
        \\viewBox='0 0 5 1'><use href='#a' x='1' fill='lime'/><use href='#none'/>
        \\<rect id='b' width='1' height='1' fill='blue'/>
        \\<g display='none'><use href='#b' x='4'/><rect id='a' width='1' height='1'/></g>
        \\<grid><rect id='c' width='5' height='1'/></grid>
        \\<g fill='red'><use href='#b' x='2'/><use href='#a' x='3'/></g>
        \\<rect id='a' width='9' height='1' display='none'/>
    , 5, &.{ 0xff0000ff, 0xff00ff00, 0xff0000ff, 0xffff0000, 0 });
}

test "currentColor in a stop is the color where the gradient stands" {
    try expectPixels(
        \\viewBox='0 0 3 1' color='red'><g color='lime'>
        \\<rect width='1' height='1' fill='url(#a)'/>
        \\<rect x='1' width='1' height='1' fill='url(#b)'/>
        \\<rect x='2' width='1' height='1' fill='url(#c)'/></g>
        \\<linearGradient id='a'><stop stop-color='currentColor'/></linearGradient>
        \\<g color='blue'><linearGradient id='b'><stop stop-color='currentColor'/></linearGradient>
        \\<linearGradient id='c' href='#a'/></g>
    , 3, &.{ 0xffff0000, 0xff0000ff, 0xffff0000 });
}

test "clip paths inside each other multiply" {
    try expectPixels(
        \\viewBox='0 0 2 2'>
        \\<clipPath id='a'><path d='M0 0H1.5V2H0'/></clipPath>
        \\<clipPath id='b' clip-path='url(#a)'><path d='M0 1H2V2H0'/></clipPath>
        \\<g clip-path='url(#b)'><rect width='2' height='2'/><rect width='2' height='2'/></g>
    , 2, &.{ 0, 0, 0xff000000, 0x80000000 });
}

test "a mask shows as much as its paint is bright and opaque, within its region" {
    try expectPixels(
        \\viewBox='0 0 4 1'>
        \\<mask id='a' maskUnits='userSpaceOnUse' x='0' y='0' width='3' height='1'>
        \\<g fill='white'><rect width='1' height='1'/>
        \\<rect x='1' width='1' height='1' opacity='.5'/>
        \\<rect x='2' width='1' height='1' fill='red'/><rect x='3' width='1' height='1'/></g></mask>
        \\<rect width='4' height='1' fill='blue' mask='url(#a)'/>
    , 4, &.{ 0xff0000ff, 0x800000ff, 0x360000ff, 0 });
}

test "a mask applies to another one, each with its own kind" {
    try expectPixels(
        \\viewBox='0 0 3 1'><mask id='a' mask-type='alpha'><rect width='2' height='1'/></mask>
        \\<mask id='b' mask='url(#a)' color-interpolation='linearRGB'>
        \\<rect x='1' width='2' height='1' fill='gray'/></mask>
        \\<rect width='3' height='1' mask='url(#b)'/>
    , 3, &.{ 0, 0x37000000, 0 });
}

test "a circle of masks opens at the same reference from wherever it is entered" {
    try expectPixels(
        \\viewBox='0 0 2 1'>
        \\<mask id='a'><rect width='9' height='9' fill='red' mask='url(#b)'/></mask>
        \\<mask id='b'><rect width='9' height='9' fill='lime' mask='url(#a)'/></mask>
        \\<rect width='1' height='1' mask='url(#a)'/>
        \\<rect x='1' width='1' height='1' mask='url(#b)'/>
    , 2, &.{ 0x27000000, 0xb6000000 });
}

test "a pattern repeats its tile from the corner of its area, in either kind of units" {
    try expectPixels(
        \\viewBox='0 0 6 2'>
        \\<pattern id='a' patternUnits='userSpaceOnUse' x='1' width='3' height='1'>
        \\<rect width='1' height='1' fill='red'/></pattern>
        \\<pattern id='b' href='#a' patternUnits='objectBoundingBox' x='0' width='.5' height='1'
        \\viewBox='-1 0 3 1'/>
        \\<rect width='6' height='1' fill='url(#a)'/>
        \\<rect y='1' width='6' height='1' fill='url(#b)'/>
    , 6, &.{
        0, 0xffff0000, 0, 0, 0xffff0000, 0,
        0, 0xffff0000, 0, 0, 0xffff0000, 0,
    });
}

test "markers turn with the path, stay within their size and take its paint" {
    try expectPixels(
        \\viewBox='0 0 3 2'>
        \\<marker id='m' markerUnits='userSpaceOnUse' markerWidth='1' markerHeight='1'
        \\orient='auto'>
        \\<rect width='9' height='9' fill='context-fill'/></marker>
        \\<path d='M0 0H2V1' fill='red' fill-opacity='0' marker-start='url(#m)'
        \\marker-end='url(#m)'/>
    , 3, &.{ 0xffff0000, 0, 0, 0, 0xffff0000, 0 });
}

test "blending reaches through plain groups and stops at those that are drawn on their own" {
    try expectPixels(
        \\viewBox='0 0 3 1' fill='blue'><style>.m{mix-blend-mode:multiply}</style>
        \\<rect width='3' height='1' fill='red'/>
        \\<g transform='scale(1)'><rect class='m' width='1' height='1'/></g>
        \\<g opacity='.5'><rect class='m' x='1' width='1' height='1'/></g>
        \\<g style='isolation:isolate'><rect class='m' x='2' width='1' height='1'/></g>
    , 3, &.{ 0xff000000, 0xff7f0080, 0xff0000ff });
}

test "a group without a filter leaves its object box until needed" {
    const gpa = testing.allocator;
    var document: Document = try .parse(gpa, head ++
        \\viewBox='0 0 6 4'><g transform='translate(1 0)'>
        \\<g><path d='M0 0C0 4 4 4 4 0Z'/></g></g></svg>
    , .{});
    defer document.deinit(gpa);
    // The transform keeps the group in the tree. Its ink box includes the control points.
    const group = &document.tree.root.first.?.content.group;
    try testing.expectEqual(4, group.ink.?.bottom);
    try testing.expect(group.object_box == null);
    try testing.expectEqual(3, group.box().?.bottom);
}

test "a filter works on a group as a whole, in its units, and before its clip path" {
    // One unit is the width of the group, two pixels.
    try expectPixels(
        \\viewBox='0 0 4 1'><clipPath id='c'><path d='M0 0H3V1H0'/></clipPath>
        \\<filter id='f' primitiveUnits='objectBoundingBox' width='3'><feOffset dx='1'/></filter>
        \\<filter id='g' href='#f' x='0' width='1'/>
        \\<g filter='url(#f)' clip-path='url(#c)'><rect width='1' height='1' fill='red'/>
        \\<rect x='1' width='1' height='1' fill='blue'/></g>
        \\<g filter='url(#g)'><path d='M0 0H4V1'/></g>
    , 4, &.{ 0, 0, 0xffff0000, 0 });
}

test "effects follow the axes of a group that is turned" {
    try expectPixels(
        \\viewBox='0 0 2 2'><filter id='f' x='0' y='0' width='2' height='1'>
        \\<feOffset dx='1' result='a'/><feFlood flood-color='blue' width='1'/>
        \\<feMerge><feMergeNode/><feMergeNode in='a'/></feMerge></filter>
        \\<rect transform='matrix(0 1 -1 0 2 0)' width='1' height='1' fill='red' filter='url(#f)'/>
    , 2, &.{ 0, 0xff0000ff, 0, 0xffff0000 });
}

test "a filter shows other elements from the corner of its part, but itself only once" {
    try expectPixels(
        \\viewBox='0 0 4 1'><defs><rect id='a' width='1' height='1' fill='lime'/></defs>
        \\<filter id='f' x='0' y='0' width='3'><feImage href='#a' x='2'/></filter>
        \\<filter id='g' x='0'><feImage href='#b'/></filter>
        \\<rect width='1' height='1' filter='url(#f)'/>
        \\<rect id='b' x='3' width='1' height='1' fill='red' filter='url(#g)'/>
    , 4, &.{ 0, 0, 0xff00ff00, 0xffff0000 });
}

test "filter functions apply in turn, and a filter that is missing hides its element" {
    try expectPixels(
        \\viewBox='0 0 4 1'><rect width='1' height='1' fill='red' filter='invert(1) opacity(.6)'/>
        \\<rect x='1' width='1' height='1' filter='url(#none)'/>
        \\<rect x='2' width='1' height='1' fill='red' filter='url(#none) invert(1)'/>
        \\<rect x='3' width='1' height='1' fill='red' filter='invert(1) blur'/>
    , 4, &.{ 0x9900ffff, 0, 0xff00ffff, 0xffff0000 });
}

test "an image of another shape has the document in its middle, and rows keep their padding" {
    const bytes = head ++ "viewBox='0 0 1 1'><rect width='1' height='1' fill='#102030'/></svg>";
    var document: Document = try .parse(testing.allocator, bytes, .{});
    defer document.deinit(testing.allocator);
    var pixels: [11]u8 = @splat(7);
    try document.render(testing.allocator, .{
        .pixels = &pixels,
        .width = 3,
        .height = 1,
        .stride = 11,
        .format = .a8,
    });
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 7, 7, 7, 7, 7, 7, 7, 7 }, &pixels);
    try document.render(testing.allocator, .{ .pixels = pixels[0..4], .width = 1, .height = 1 });
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0x30, 255 }, pixels[0..4]);
    try testing.expectError(error.OutputTooSmall, document.render(testing.allocator, .{
        .pixels = pixels[0..7],
        .width = 1,
        .height = 2,
    }));
}

test "straight alpha writes transparent black and rounds partial colors in both byte orders" {
    const gpa = testing.allocator;
    var document: Document = try .parse(gpa, head ++
        \\viewBox='0 0 3 1'><rect width='1' height='1' fill='#abcdef00'/>
        \\<rect x='1' width='1' height='1' fill='#ff400002'/>
        \\<rect x='2' width='1' height='1' fill='#0a141e'/></svg>
    , .{});
    defer document.deinit(gpa);
    // The middle pixel stores green as 1 at alpha 2, so it rounds back to 128.
    var pixels: [12]u8 = @splat(7);
    var target: Target = .{ .pixels = &pixels, .width = 3, .height = 1 };
    try document.render(gpa, target);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 255, 128, 0, 2, 10, 20, 30, 255 }, &pixels);
    target.format = .bgra8;
    try document.render(gpa, target);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 128, 255, 2, 30, 20, 10, 255 }, &pixels);
}

test "rows without padding give the same pixels for less memory" {
    const gpa = testing.allocator;
    var document: Document = try .parse(gpa, everything, .{});
    defer document.deinit(gpa);
    for (std.enums.values(Format)) |format| {
        var pixels: [2][35 * 8]u8 = @splat(@splat(7));
        var most: [2]usize = undefined;
        const row_len = 8 * format.bytesPerPixel();
        for (&pixels, &most, [_]usize{ 0, 3 }) |*out, *bytes, gap| {
            // As little memory as it takes.
            bytes.* = 0;
            while (true) : (bytes.* += 64) if (document.render(gpa, .{
                .pixels = out,
                .width = 8,
                .height = 8,
                .stride = row_len + gap,
                .format = format,
                .memory_max = bytes.*,
            })) |_| break else |err| try testing.expectEqual(error.LimitExceeded, err);
        }
        for (0..8) |y| {
            const tight = pixels[0][y * row_len ..][0..row_len];
            const padded = pixels[1][y * (row_len + 3) ..][0 .. row_len + 3];
            try testing.expectEqualSlices(u8, tight, padded[0..row_len]);
            try testing.expectEqualSlices(u8, &.{ 7, 7, 7 }, padded[row_len..]);
        }
        const saved: usize = if (format == .a8) 0 else 4 * 8 * 8;
        try testing.expectEqual(saved, most[1] - most[0]);
    }
}

const everything = head ++
    \\width='50%' viewBox='0 0 9 9'><style>.a{stroke:red}</style>
    \\<linearGradient id='g' color-interpolation='linearRGB'><stop stop-color='red'/>
    \\<stop offset='1'/></linearGradient><clipPath id='c'><circle r='7'/></clipPath>
    \\<g clip-path='url(#c)' opacity='.5'><rect id='r' width='9' height='5' fill='url(#g)'/>
    \\<path class='a' d='M0 0L9 9' stroke-dasharray='1 2' pathLength='20'/></g>
    \\<mask id='m'><circle r='7' fill='red'/></mask><mask id='n' mask='url(#m)'>
    \\<circle r='5' fill='red' mask='url(#n)'/></mask>
    \\<g clip-path='url(#c)' mask='url(#n)' style='mix-blend-mode:screen'><use href='#r'/></g>
    \\<use href='#r' fill='context-fill'/><svg x='1' width='5' height='5'><use href='#r'/></svg>
    \\<filter id='f' x='-1'><feImage href='#r'/><feConvolveMatrix order='1' kernelMatrix='1'/>
    \\<feMerge><feMergeNode/></feMerge><feComponentTransfer><feFuncR type='table'
    \\tableValues='0 1'/></feComponentTransfer></filter>
    \\<rect width='5' height='5' transform='rotate(9)' filter='url(#f) blur(1px)'/>
    \\<marker id='k'><path d='M0 0h1v1' fill='context-fill'/></marker>
    \\<pattern id='p' width='.5' height='.5'><use href='#r'/><path d='M0 0h1' stroke='url(#p)'/>
    \\</pattern><path d='M1 1h4v4' fill='url(#p)' marker-mid='url(#k)'/>
    \\<text>a</text></svg>
;

fn drawAll(gpa: Allocator, pixels: []u8) !void {
    var document: Document = try .parse(gpa, everything, .{});
    defer document.deinit(gpa);
    try testing.expectEqualDeep(Features.initOne(.text), document.unsupported);
    try document.render(gpa, .{ .pixels = pixels, .width = 8, .height = 8 });
}

test "running out of memory leaks nothing" {
    var pixels: [256]u8 = undefined;
    var allowed: usize = 0;
    while (true) : (allowed += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{
            .fail_index = allowed,
        });
        @memset(&pixels, 7);
        if (drawAll(failing.allocator(), &pixels)) |_| break else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(!std.mem.allEqual(u8, &pixels, 7));
}

test "a small file cannot ask for endless work" {
    const gpa = testing.allocator;
    var laughs: std.ArrayList(u8) = .empty;
    defer laughs.deinit(gpa);
    try laughs.appendSlice(gpa, head ++ "viewBox='0 0 9 9'><rect id='a0' width='9' height='9'/>");
    for (0..9) |i| {
        try laughs.print(gpa, "<g id='a{d}'>", .{i + 1});
        for (0..10) |_| try laughs.print(gpa, "<use href='#a{d}'/>", .{i});
        try laughs.appendSlice(gpa, "</g>");
    }
    try laughs.appendSlice(gpa, "</svg>");
    const limits: Limits = .{ .nodes = 10_000 };
    try testing.expectError(error.LimitExceeded, parse(gpa, laughs.items, .{
        .limits = limits,
    }));

    // Every definition here knows the one it needs already, but drawing nests them all.
    inline for (.{
        .{ "mask", "mask" },
        .{ "clipPath", "clip-path" },
        .{ "pattern", "fill" },
    }) |names| {
        var deep: std.ArrayList(u8) = .empty;
        defer deep.deinit(gpa);
        try deep.appendSlice(gpa, head ++ "viewBox='0 0 9 9'>");
        for (0..300) |i| try deep.print(gpa, "<" ++ names[0] ++
            " maskUnits='userSpaceOnUse' width='9' height='9' id='a{d}'>" ++
            "<rect width='9' height='9' " ++
            names[1] ++ "='url(#a{d})'/></" ++ names[0] ++ "><rect width='1' height='1' " ++
            names[1] ++ "='url(#a{d})'/>", .{ i + 1, i, i + 1 });
        try deep.appendSlice(gpa, "</svg>");
        try testing.expectError(error.LimitExceeded, parse(gpa, deep.items, .{}));
    }

    var document: Document = try .parse(gpa, everything, .{});
    defer document.deinit(gpa);
    var pixels: [256]u8 = undefined;
    try testing.expectError(error.LimitExceeded, document.render(gpa, .{
        .pixels = &pixels,
        .width = 8,
        .height = 8,
        .work_max = 500,
    }));
    try testing.expectError(error.LimitExceeded, document.render(gpa, .{
        .pixels = &pixels,
        .width = 8,
        .height = 8,
        .memory_max = 500,
    }));
}

test "however large a filter is, it cannot ask for endless work" {
    const gpa = testing.allocator;
    var document: Document = try .parse(gpa, head ++
        \\viewBox='0 0 9 9'><filter id='f' x='-1e9' y='-1e9' width='2e9' height='2e9'
        \\filterUnits='userSpaceOnUse'><feTurbulence baseFrequency='9' numOctaves='1e9'/>
        \\<feMorphology radius='1e9'/><feGaussianBlur stdDeviation='1e9'/></filter>
        \\<rect width='9' height='9' filter='url(#f)'/></svg>
    , .{});
    defer document.deinit(gpa);
    var pixels: [324]u8 = undefined;
    // The region ends at five times the image, so this is about 2,000 pixels.
    var target: Target = .{ .pixels = &pixels, .width = 9, .height = 9, .work_max = 1_000_000 };
    try document.render(gpa, target);
    target.work_max = 100_000;
    try testing.expectError(error.LimitExceeded, document.render(gpa, target));
}

test {
    _ = Elements;
    _ = @import("FontStyle.zig");
    _ = Layer;
    _ = Memory;
    _ = @import("outline.zig");
    _ = Picture;
    _ = @import("Shader.zig");
    _ = @import("Track.zig");
    _ = @import("vertices.zig");
}
